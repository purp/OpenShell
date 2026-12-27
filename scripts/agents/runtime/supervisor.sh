#!/usr/bin/env bash

# SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0

set -euo pipefail

require_env() {
    local name="$1"
    [[ -n "${!name:-}" ]] || { echo "missing required env: $name" >&2; exit 1; }
}

STATE_DIR="${OPENSHELL_AGENT_STATE_DIR:-/sandbox/.openshell-agent}"

# Wake requests. Each watch-mode supervisor owns a fresh random instance
# directory under $WAKE_DIR/instances and publishes its ID in $WAKE_DIR/current.
# A waker publishes a request into that instance's requests/ directory with an
# atomic rename; the supervisor consumes it by renaming it into acks/ when the
# next cycle starts. No PIDs, signals, or locks are involved, so a crashed or
# restarted watcher can neither receive a predecessor's requests nor leave a
# stale lock behind: startup discards every other instance directory.
WAKE_DIR="$STATE_DIR/wake"
WAKE_MAX_TIMEOUT_SECONDS=600
WAKE_ACK_RETENTION_MINUTES=60

wake_usage() {
    cat >&2 <<'EOF'
usage: supervisor.sh wake [--timeout SECONDS] [--no-wait]

Ask the running watch-mode agent in this sandbox to start its next cycle now.
A sleeping agent starts its next cycle within a few seconds. An agent whose
cycle is running finishes that cycle and then runs one more without sleeping.

  --timeout SECONDS  Wait up to SECONDS (0-600, default 15) for the agent to
                     start the requested cycle.
  --no-wait          Queue the request and return without waiting.

Exit status: 0 the request was acknowledged or queued behind a running cycle;
2 usage error; 3 no running watch-mode agent accepted the request; 4 the
agent did not acknowledge the request in time (it stays queued).
EOF
}

valid_wake_instance_id() {
    [[ "$1" =~ ^[0-9a-f]{32}$ ]]
}

read_wake_instance_id() {
    local id=""
    [[ -f "$WAKE_DIR/current" ]] || return 1
    IFS= read -r id 2>/dev/null < "$WAKE_DIR/current" || [[ -n "$id" ]] || return 1
    valid_wake_instance_id "$id" || return 1
    printf '%s\n' "$id"
}

random_hex() {
    local bytes="$1"
    od -An -N"$bytes" -tx1 /dev/urandom | tr -d ' \n'
}

wake_command() {
    local timeout_seconds=15
    local wait_for_ack=true

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --timeout)
                [[ $# -ge 2 ]] || { echo "openshell-agent: --timeout requires a value" >&2; wake_usage; return 2; }
                timeout_seconds="$2"
                shift 2
                ;;
            --timeout=*)
                timeout_seconds="${1#--timeout=}"
                shift
                ;;
            --no-wait)
                wait_for_ack=false
                shift
                ;;
            -h|--help)
                wake_usage
                return 0
                ;;
            *)
                echo "openshell-agent: unknown wake argument: $1" >&2
                wake_usage
                return 2
                ;;
        esac
    done
    if [[ ! "$timeout_seconds" =~ ^[0-9]+$ ]] || [[ "${#timeout_seconds}" -gt 4 ]] ||
        [[ "$timeout_seconds" -gt "$WAKE_MAX_TIMEOUT_SECONDS" ]]; then
        echo "openshell-agent: --timeout must be an integer from 0 to $WAKE_MAX_TIMEOUT_SECONDS" >&2
        return 2
    fi

    local instance instance_dir tmp name
    if ! instance="$(read_wake_instance_id)"; then
        echo "openshell-agent: no running watch-mode agent found (no wake instance under $WAKE_DIR)" >&2
        return 3
    fi
    instance_dir="$WAKE_DIR/instances/$instance"
    if [[ ! -d "$instance_dir/requests" ]]; then
        echo "openshell-agent: no running watch-mode agent found (the last watcher exited)" >&2
        return 3
    fi

    name="wake-$(date -u +%Y%m%dT%H%M%SZ)-$(random_hex 8)"
    # Publish atomically: the supervisor only considers wake-* names, and the
    # rename fails if the instance was discarded after we read its ID.
    if ! tmp="$(mktemp "$instance_dir/requests/.pending.XXXXXX" 2>/dev/null)"; then
        echo "openshell-agent: could not queue wake request (the watcher exited or restarted); retry" >&2
        return 3
    fi
    printf 'requested_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$tmp" 2>/dev/null || true
    if ! mv -f -- "$tmp" "$instance_dir/requests/$name" 2>/dev/null; then
        rm -f -- "$tmp" 2>/dev/null || true
        echo "openshell-agent: could not queue wake request (the watcher exited or restarted); retry" >&2
        return 3
    fi

    if [[ "$wait_for_ack" != "true" ]]; then
        echo "openshell-agent: wake request queued"
        return 0
    fi

    local deadline=$((SECONDS + timeout_seconds))
    local current phase=""
    while true; do
        if [[ -e "$instance_dir/acks/$name" ]]; then
            rm -f -- "$instance_dir/acks/$name" 2>/dev/null || true
            echo "openshell-agent: wake acknowledged; the next cycle has started"
            return 0
        fi
        current="$(read_wake_instance_id || true)"
        if [[ "$current" != "$instance" ]]; then
            if [[ -n "$current" ]]; then
                # The replacement published its ID after this wake began, so
                # its startup cycle begins after the request.
                echo "openshell-agent: the watcher restarted; its startup cycle covers this wake"
                return 0
            fi
            echo "openshell-agent: the watcher exited before acknowledging the wake" >&2
            return 3
        fi
        if [[ ! -d "$instance_dir/requests" ]]; then
            echo "openshell-agent: the watcher exited before acknowledging the wake" >&2
            return 3
        fi
        [[ "$SECONDS" -lt "$deadline" ]] || break
        sleep 1
    done

    IFS= read -r phase 2>/dev/null < "$instance_dir/phase" || true
    if [[ -e "$instance_dir/acks/$name" ]]; then
        rm -f -- "$instance_dir/acks/$name" 2>/dev/null || true
        echo "openshell-agent: wake acknowledged; the next cycle has started"
        return 0
    fi
    if [[ "$phase" == running* ]]; then
        echo "openshell-agent: wake queued; a cycle is running, and one more cycle will start when it finishes"
        return 0
    fi
    echo "openshell-agent: the watcher did not acknowledge the wake within ${timeout_seconds}s; the request stays queued" >&2
    return 4
}

if [[ "${1:-}" == "wake" ]]; then
    shift
    status=0
    wake_command "$@" || status=$?
    exit "$status"
fi

require_env OPENSHELL_AGENT_HARNESS

RUNTIME_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PAYLOAD_DIR="$(cd "$RUNTIME_DIR/.." && pwd)"
PROMPT_FILE="$PAYLOAD_DIR/agent-prompt.md"
ADAPTER="$PAYLOAD_DIR/runtime/harnesses/$OPENSHELL_AGENT_HARNESS/exec.sh"
RUN_MODE="${OPENSHELL_AGENT_RUN_MODE:-once}"
POLL_INTERVAL_SECONDS="${OPENSHELL_AGENT_POLL_INTERVAL_SECONDS:-900}"
MAX_TRANSIENT_FAILURES="${OPENSHELL_AGENT_MAX_TRANSIENT_FAILURES:-5}"
HEARTBEAT_SECONDS="${OPENSHELL_AGENT_HEARTBEAT_SECONDS:-60}"
WAKE_POLL_SECONDS="${OPENSHELL_AGENT_WAKE_POLL_SECONDS:-1}"
STATE_HISTORY_LIMIT="${OPENSHELL_AGENT_STATE_HISTORY_LIMIT:-100}"
MAX_NOTES_LENGTH="${OPENSHELL_AGENT_MAX_NOTES_LENGTH:-2048}"
MAX_SLEEP_SECONDS=86400

[[ -f "$PROMPT_FILE" ]] || { echo "missing agent prompt: $PROMPT_FILE" >&2; exit 1; }
[[ -x "$ADAPTER" ]] || { echo "missing harness adapter: $ADAPTER" >&2; exit 1; }

# Capture the run assignment once in supervisor memory. Do not write it to the
# image or a writable prompt file that a review cycle could alter for later
# cycles. Replacement is single-pass: task text is data, not another template.
AGENT_PROMPT_CONTENT="$(node - "$PROMPT_FILE" <<'NODE'
const fs = require("fs");
const values = {
  HARNESS: process.env.OPENSHELL_AGENT_HARNESS,
  RUN_MODE: process.env.OPENSHELL_AGENT_RUN_MODE || "once",
  POLL_INTERVAL_SECONDS: process.env.OPENSHELL_AGENT_POLL_INTERVAL_SECONDS || "900",
  USER_PROMPT: process.env.OPENSHELL_AGENT_TASK,
};
for (const [name, value] of Object.entries(process.env)) {
  if (name.startsWith("OPENSHELL_AGENT_OPTION_")) {
    values[name.slice("OPENSHELL_AGENT_".length)] = value;
  }
}
const template = fs.readFileSync(process.argv[2], "utf8");
const prompt = template.replace(/\{\{([A-Z0-9_]+)\}\}/g, (_, key) => {
  if (!Object.hasOwn(values, key) || !values[key]) {
    throw new Error(`Missing or unsupported runtime prompt variable: ${key}`);
  }
  return values[key];
});
process.stdout.write(prompt);
NODE
)"
readonly AGENT_PROMPT_CONTENT
# The harness receives the assembled instructions on stdin, not through its
# environment. The long-lived supervisor retains the original assignment.
unset OPENSHELL_AGENT_TASK

case "$RUN_MODE" in
    once|watch) ;;
    *) echo "unsupported agent run mode: $RUN_MODE" >&2; exit 2 ;;
esac
[[ "$POLL_INTERVAL_SECONDS" =~ ^[0-9]+$ ]] || { echo "OPENSHELL_AGENT_POLL_INTERVAL_SECONDS must be an integer" >&2; exit 2; }
[[ "$MAX_TRANSIENT_FAILURES" =~ ^[0-9]+$ ]] || { echo "OPENSHELL_AGENT_MAX_TRANSIENT_FAILURES must be an integer" >&2; exit 2; }
[[ "$HEARTBEAT_SECONDS" =~ ^[0-9]+$ ]] || { echo "OPENSHELL_AGENT_HEARTBEAT_SECONDS must be an integer" >&2; exit 2; }
[[ "$STATE_HISTORY_LIMIT" =~ ^[0-9]+$ ]] || { echo "OPENSHELL_AGENT_STATE_HISTORY_LIMIT must be an integer" >&2; exit 2; }
[[ "$MAX_NOTES_LENGTH" =~ ^[0-9]+$ ]] || { echo "OPENSHELL_AGENT_MAX_NOTES_LENGTH must be an integer" >&2; exit 2; }
[[ "$POLL_INTERVAL_SECONDS" -gt 0 ]] || { echo "OPENSHELL_AGENT_POLL_INTERVAL_SECONDS must be greater than zero" >&2; exit 2; }
[[ "$STATE_HISTORY_LIMIT" -gt 0 ]] || { echo "OPENSHELL_AGENT_STATE_HISTORY_LIMIT must be greater than zero" >&2; exit 2; }
[[ "$MAX_NOTES_LENGTH" -gt 0 ]] || { echo "OPENSHELL_AGENT_MAX_NOTES_LENGTH must be greater than zero" >&2; exit 2; }
[[ "$WAKE_POLL_SECONDS" =~ ^[0-9]+$ ]] || { echo "OPENSHELL_AGENT_WAKE_POLL_SECONDS must be an integer" >&2; exit 2; }
[[ "$WAKE_POLL_SECONDS" -gt 0 && "$WAKE_POLL_SECONDS" -le 60 ]] || { echo "OPENSHELL_AGENT_WAKE_POLL_SECONDS must be from 1 to 60" >&2; exit 2; }

json_string_field() {
    local json="$1"
    local key="$2"
    printf '%s' "$json" | sed -nE "s/.*\"$key\"[[:space:]]*:[[:space:]]*\"([^\"]*)\".*/\1/p"
}

json_number_field() {
    local json="$1"
    local key="$2"
    printf '%s' "$json" | sed -nE "s/.*\"$key\"[[:space:]]*:[[:space:]]*([0-9]+).*/\1/p"
}

valid_result_json() {
    local json="$1"

    if command -v jq >/dev/null 2>&1; then
        printf '%s' "$json" | jq -e 'type == "object"' >/dev/null 2>&1
        return
    fi
    if command -v python3 >/dev/null 2>&1; then
        printf '%s' "$json" | python3 -c '
import json
import sys

try:
    value = json.load(sys.stdin)
except Exception:
    sys.exit(1)

sys.exit(0 if isinstance(value, dict) else 1)
' >/dev/null 2>&1
        return
    fi
    return 1
}

normalize_result_json() {
    local json="$1"

    if command -v jq >/dev/null 2>&1; then
        printf '%s' "$json" | jq -c --argjson max "$MAX_NOTES_LENGTH" '
            .notes = if (.notes | type) == "string" then .notes[:$max]
                     else "No cycle notes were provided by the agent." end
        '
        return
    fi
    printf '%s' "$json" | python3 -c '
import json
import sys

maximum = int(sys.argv[1])
value = json.load(sys.stdin)
notes = value.get("notes")
value["notes"] = notes[:maximum] if isinstance(notes, str) else "No cycle notes were provided by the agent."
print(json.dumps(value, separators=(",", ":")))
' "$MAX_NOTES_LENGTH"
}

state_record_json() {
    local supervisor_state="$1"
    local harness_status="$2"
    local result_json="$3"
    local recorded_at
    recorded_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

    if command -v jq >/dev/null 2>&1; then
        jq -cn \
            --arg recorded_at "$recorded_at" \
            --arg agent_id "${OPENSHELL_AGENT_ID:-unknown}" \
            --arg harness "$OPENSHELL_AGENT_HARNESS" \
            --arg run_mode "$RUN_MODE" \
            --argjson cycle "$cycle" \
            --arg trigger "$cycle_trigger" \
            --argjson wake_requests "$cycle_wake_requests" \
            --arg supervisor_state "$supervisor_state" \
            --arg harness_status "$harness_status" \
            --argjson result "$result_json" \
            '{schema_version:1, recorded_at:$recorded_at, agent_id:$agent_id,
              harness:$harness, run_mode:$run_mode, cycle:$cycle,
              trigger:$trigger, wake_requests:$wake_requests,
              supervisor_state:$supervisor_state,
              harness_exit_code:(if $harness_status == "" then null else ($harness_status | tonumber) end),
              result:$result}'
        return
    fi
    python3 -c '
import json
import sys

(recorded_at, agent_id, harness, run_mode, cycle, trigger, wake_requests,
 state, harness_status, result) = sys.argv[1:]
print(json.dumps({
    "schema_version": 1,
    "recorded_at": recorded_at,
    "agent_id": agent_id,
    "harness": harness,
    "run_mode": run_mode,
    "cycle": int(cycle),
    "trigger": trigger,
    "wake_requests": int(wake_requests),
    "supervisor_state": state,
    "harness_exit_code": int(harness_status) if harness_status else None,
    "result": json.loads(result),
}, separators=(",", ":")))
' "$recorded_at" "${OPENSHELL_AGENT_ID:-unknown}" "$OPENSHELL_AGENT_HARNESS" \
        "$RUN_MODE" "$cycle" "$cycle_trigger" "$cycle_wake_requests" \
        "$supervisor_state" "$harness_status" "$result_json"
}

persist_state() {
    local supervisor_state="$1"
    local harness_status="${2:-}"
    local result_json="${3:-}"
    local record snapshot_tmp history_tmp

    [[ -n "$result_json" ]] || result_json='{}'

    mkdir -p "$STATE_DIR"
    record="$(state_record_json "$supervisor_state" "$harness_status" "$result_json")"

    snapshot_tmp="$(mktemp "$STATE_DIR/.status.XXXXXX")"
    printf '%s\n' "$record" > "$snapshot_tmp"
    mv "$snapshot_tmp" "$STATE_DIR/status.json"

    printf '%s\n' "$record" >> "$STATE_DIR/history.jsonl"
    history_tmp="$(mktemp "$STATE_DIR/.history.XXXXXX")"
    tail -n "$STATE_HISTORY_LIMIT" "$STATE_DIR/history.jsonl" > "$history_tmp"
    mv "$history_tmp" "$STATE_DIR/history.jsonl"
}

diagnostic_result_json() {
    local status="$1"
    local reason="$2"
    local notes="$3"

    if command -v jq >/dev/null 2>&1; then
        jq -cn --arg status "$status" --arg reason "$reason" --arg notes "$notes" \
            '{status:$status, reason:$reason, notes:$notes}'
        return
    fi
    python3 -c '
import json
import sys
print(json.dumps({"status": sys.argv[1], "reason": sys.argv[2], "notes": sys.argv[3]}, separators=(",", ":")))
' "$status" "$reason" "$notes"
}

classify_transient_failure() {
    local output_file="$1"
    grep -Eiq 'stream disconnected before completion|failed to connect to websocket|Reconnecting\.\.\.|Broken pipe|Connection to sandbox closed by remote host|peer closed connection without sending TLS close_notify' "$output_file"
}

safe_sleep_seconds() {
    local value="$1"

    if [[ ! "$value" =~ ^[0-9]+$ ]] || [[ "$value" -le 0 ]]; then
        printf '%s\n' "$POLL_INTERVAL_SECONDS"
        return
    fi
    if [[ "$value" -gt "$MAX_SLEEP_SECONDS" ]]; then
        printf '%s\n' "$MAX_SLEEP_SECONDS"
        return
    fi
    printf '%s\n' "$value"
}

wake_instance_dir=""

write_wake_phase() {
    local phase="$1"
    local tmp

    [[ -n "$wake_instance_dir" ]] || return 0
    # Advisory only: the waker uses it to word its report.
    tmp="$(mktemp "$wake_instance_dir/.phase.XXXXXX" 2>/dev/null)" || return 0
    if printf '%s\n' "$phase" > "$tmp" 2>/dev/null; then
        mv -f -- "$tmp" "$wake_instance_dir/phase" 2>/dev/null || rm -f -- "$tmp" 2>/dev/null || true
    else
        rm -f -- "$tmp" 2>/dev/null || true
    fi
}

cleanup_wake_instance() {
    # Remove only this watcher's own directory. $WAKE_DIR/current is left in
    # place so a concurrent replacement's ID is never clobbered; wakers treat a
    # current ID without a directory as "watcher exited".
    if [[ -n "$wake_instance_dir" ]]; then
        rm -rf -- "$wake_instance_dir" 2>/dev/null || true
    fi
}

init_wake_instance() {
    local instance_id instance_dir current_tmp entry

    [[ "$RUN_MODE" == "watch" ]] || return 0
    instance_id="$(random_hex 16 2>/dev/null || true)"
    if ! valid_wake_instance_id "$instance_id"; then
        echo "openshell-agent: wake requests disabled (could not generate an instance ID)" >&2
        return 0
    fi
    instance_dir="$WAKE_DIR/instances/$instance_id"
    if ! mkdir -p "$instance_dir/requests" "$instance_dir/acks" 2>/dev/null ||
        ! current_tmp="$(mktemp "$WAKE_DIR/.current.XXXXXX" 2>/dev/null)"; then
        rm -rf -- "$instance_dir" 2>/dev/null || true
        echo "openshell-agent: wake requests disabled (cannot write $WAKE_DIR)" >&2
        return 0
    fi
    wake_instance_dir="$instance_dir"
    trap cleanup_wake_instance EXIT
    write_wake_phase starting
    if ! printf '%s\n' "$instance_id" > "$current_tmp" 2>/dev/null ||
        ! mv -f -- "$current_tmp" "$WAKE_DIR/current" 2>/dev/null; then
        rm -f -- "$current_tmp" 2>/dev/null || true
        cleanup_wake_instance
        wake_instance_dir=""
        echo "openshell-agent: wake requests disabled (cannot publish wake instance)" >&2
        return 0
    fi
    # Discard every earlier watcher's directory, including requests queued for a
    # watcher that crashed, so they can never trigger a cycle in this lifetime.
    for entry in "$WAKE_DIR/instances"/* "$WAKE_DIR"/.current.*; do
        [[ -e "$entry" && "$entry" != "$instance_dir" ]] || continue
        rm -rf -- "$entry" 2>/dev/null || true
    done
}

wake_request_pending() {
    local entry

    [[ -n "$wake_instance_dir" ]] || return 1
    for entry in "$wake_instance_dir/requests"/wake-*; do
        [[ -f "$entry" ]] && return 0
    done
    return 1
}

# Consume every pending request at the start of a cycle. The cycle has not yet
# observed any external state, so it satisfies them all. Requests published
# after this point stay in requests/ and end the following sleep at once, so a
# request racing a cycle transition can cost one extra cycle but is never lost.
consume_wake_requests() {
    local entry name

    cycle_wake_requests=0
    [[ -n "$wake_instance_dir" ]] || return 0
    for entry in "$wake_instance_dir/requests"/wake-*; do
        [[ -f "$entry" ]] || continue
        name="${entry##*/}"
        [[ "$name" =~ ^wake-[A-Za-z0-9-]+$ ]] || continue
        if mv -f -- "$entry" "$wake_instance_dir/acks/$name" 2>/dev/null; then
            cycle_wake_requests=$((cycle_wake_requests + 1))
        fi
    done
    # Bound leftovers from wakers that stopped waiting or died mid-publish.
    find "$wake_instance_dir/acks" -type f -mmin "+$WAKE_ACK_RETENTION_MINUTES" -delete 2>/dev/null || true
    find "$wake_instance_dir/requests" -type f -name '.pending.*' -mmin +10 -delete 2>/dev/null || true
}

sleep_with_heartbeat() {
    local total_seconds="$1"
    local reason="$2"
    local remaining="$total_seconds"
    local since_heartbeat=0

    write_wake_phase sleeping
    while [[ "$remaining" -gt 0 ]]; do
        if wake_request_pending; then
            if [[ "$remaining" -eq "$total_seconds" ]]; then
                echo "openshell-agent: wake requested during cycle $cycle; skipping ${remaining}s sleep" >&2
            else
                echo "openshell-agent: wake requested; ending sleep (was ${remaining}s until next cycle)" >&2
            fi
            return 0
        fi

        local chunk="$remaining"
        if [[ -n "$wake_instance_dir" && "$chunk" -gt "$WAKE_POLL_SECONDS" ]]; then
            chunk="$WAKE_POLL_SECONDS"
        fi
        if [[ "$HEARTBEAT_SECONDS" -gt 0 && "$chunk" -gt $((HEARTBEAT_SECONDS - since_heartbeat)) ]]; then
            chunk=$((HEARTBEAT_SECONDS - since_heartbeat))
        fi

        sleep "$chunk"
        remaining=$((remaining - chunk))
        since_heartbeat=$((since_heartbeat + chunk))

        if [[ "$HEARTBEAT_SECONDS" -gt 0 && "$since_heartbeat" -ge "$HEARTBEAT_SECONDS" ]]; then
            since_heartbeat=0
            if [[ "$remaining" -gt 0 ]]; then
                echo "openshell-agent: still waiting ($reason); next cycle in ${remaining}s" >&2
            fi
        fi
    done
}

active_cycle_heartbeat() {
    local active_cycle="$1"
    local elapsed=0
    local sleep_pid=""

    trap 'if [[ -n "${sleep_pid:-}" ]]; then kill "$sleep_pid" 2>/dev/null || true; wait "$sleep_pid" 2>/dev/null || true; fi; exit 0' TERM INT EXIT

    while true; do
        sleep "$HEARTBEAT_SECONDS" &
        sleep_pid=$!
        wait "$sleep_pid" || exit 0
        sleep_pid=""
        elapsed=$((elapsed + HEARTBEAT_SECONDS))
        echo "openshell-agent: still running $RUN_MODE cycle $active_cycle with harness $OPENSHELL_AGENT_HARNESS after ${elapsed}s" >&2
    done
}

retry_watch_cycle() {
    local reason="$1"
    local retry_seconds="${2:-$transient_backoff_seconds}"
    local advance_backoff="${3:-true}"
    transient_failures=$((transient_failures + 1))

    if [[ "$MAX_TRANSIENT_FAILURES" -gt 0 ]]; then
        if [[ $((transient_failures % MAX_TRANSIENT_FAILURES)) -eq 0 ]]; then
            echo "openshell-agent: transient watch failure $transient_failures ($reason); still retrying in ${retry_seconds}s" >&2
        else
            echo "openshell-agent: transient watch failure $transient_failures ($reason); retrying in ${retry_seconds}s" >&2
        fi
    else
        echo "openshell-agent: transient watch failure $transient_failures ($reason); retrying in ${retry_seconds}s" >&2
    fi
    sleep_with_heartbeat "$retry_seconds" "$reason"
    if [[ "$advance_backoff" == "true" ]]; then
        transient_backoff_seconds=$((transient_backoff_seconds * 2))
        cap_transient_backoff
    fi
}

cap_transient_backoff() {
    if [[ "$transient_backoff_seconds" -gt "$POLL_INTERVAL_SECONDS" ]]; then
        transient_backoff_seconds="$POLL_INTERVAL_SECONDS"
    fi
    if [[ "$transient_backoff_seconds" -gt "$MAX_SLEEP_SECONDS" ]]; then
        transient_backoff_seconds="$MAX_SLEEP_SECONDS"
    fi
}

run_cycle() {
    local output_file="$1"
    local heartbeat_pid=""

    if [[ "$HEARTBEAT_SECONDS" -gt 0 ]]; then
        active_cycle_heartbeat "$cycle" &
        heartbeat_pid=$!
    fi

    set +e
    bash "$ADAPTER" /dev/stdin <<< "$AGENT_PROMPT_CONTENT" 2>&1 | tee "$output_file"
    local status=${PIPESTATUS[0]}
    set -e

    if [[ -n "$heartbeat_pid" ]]; then
        kill "$heartbeat_pid" 2>/dev/null || true
        wait "$heartbeat_pid" 2>/dev/null || true
    fi

    return "$status"
}

cycle=0
transient_failures=0
transient_backoff_seconds=30
cap_transient_backoff
# Why the next cycle starts: startup, schedule (after a normal poll sleep),
# retry (after a failure backoff), or wake (an operator wake request).
next_cycle_trigger=startup
cycle_trigger=startup
cycle_wake_requests=0
init_wake_instance

while true; do
    cycle=$((cycle + 1))
    consume_wake_requests
    cycle_trigger="$next_cycle_trigger"
    if [[ "$cycle_wake_requests" -gt 0 ]]; then
        cycle_trigger=wake
    fi
    next_cycle_trigger=retry
    write_wake_phase "running $cycle"
    echo "openshell-agent: starting $RUN_MODE cycle $cycle with harness $OPENSHELL_AGENT_HARNESS (trigger: $cycle_trigger)" >&2
    persist_state "running"
    output_file="$(mktemp /tmp/openshell-agent-cycle.XXXXXX)"

    if run_cycle "$output_file"; then
        harness_status=0
    else
        harness_status=$?
    fi

    result_line="$(grep -E '^OPENSHELL_AGENT_RESULT[[:space:]]+' "$output_file" | tail -n 1 || true)"
    result_json="${result_line#OPENSHELL_AGENT_RESULT }"

    if [[ -z "$result_line" ]]; then
        retry_reason="missing OPENSHELL_AGENT_RESULT after harness exit $harness_status"
        if classify_transient_failure "$output_file"; then
            retry_reason="$retry_reason; upstream transport failure detected"
        fi
        diagnostic_json="$(diagnostic_result_json transient_failure missing_agent_result "$retry_reason")"
        persist_state "$([[ "$RUN_MODE" == "once" ]] && printf terminal || printf sleeping)" "$harness_status" "$diagnostic_json"
        if [[ "$RUN_MODE" == "once" ]]; then
            rm -f "$output_file"
            if [[ "$harness_status" -ne 0 ]]; then
                exit "$harness_status"
            fi
            exit 1
        fi
        rm -f "$output_file"
        retry_watch_cycle "$retry_reason"
        continue
    fi

    if ! valid_result_json "$result_json"; then
        diagnostic_json="$(diagnostic_result_json transient_failure malformed_agent_result "The harness returned malformed result JSON; the supervisor will retry.")"
        persist_state "$([[ "$RUN_MODE" == "once" ]] && printf terminal || printf sleeping)" "$harness_status" "$diagnostic_json"
        rm -f "$output_file"
        if [[ "$RUN_MODE" == "once" ]]; then
            echo "openshell-agent: malformed OPENSHELL_AGENT_RESULT JSON" >&2
            exit 1
        fi
        retry_watch_cycle "malformed OPENSHELL_AGENT_RESULT JSON"
        continue
    fi

    result_json="$(normalize_result_json "$result_json")"

    status="$(json_string_field "$result_json" status)"
    reason="$(json_string_field "$result_json" reason)"
    next_poll_seconds="$(json_number_field "$result_json" next_poll_seconds)"
    next_poll_seconds="$(safe_sleep_seconds "$next_poll_seconds")"
    [[ -n "$reason" ]] || reason="unspecified"

    rm -f "$output_file"

    case "$status" in
        complete)
            persist_state "terminal" "$harness_status" "$result_json"
            echo "openshell-agent: complete ($reason)" >&2
            exit 0
            ;;
        waiting|blocked)
            persist_state "$([[ "$RUN_MODE" == "once" ]] && printf terminal || printf sleeping)" "$harness_status" "$result_json"
            if [[ "$RUN_MODE" == "once" ]]; then
                echo "openshell-agent: $status ($reason)" >&2
                exit 0
            fi
            transient_failures=0
            transient_backoff_seconds=30
            echo "openshell-agent: $status ($reason); sleeping ${next_poll_seconds}s outside harness" >&2
            next_cycle_trigger=schedule
            sleep_with_heartbeat "$next_poll_seconds" "$reason"
            ;;
        transient_failure)
            persist_state "$([[ "$RUN_MODE" == "once" ]] && printf terminal || printf sleeping)" "$harness_status" "$result_json"
            if [[ "$RUN_MODE" == "once" ]]; then
                echo "openshell-agent: transient failure ($reason)" >&2
                exit 1
            fi
            retry_watch_cycle "$reason" "$next_poll_seconds" false
            ;;
        terminal_failure)
            persist_state "terminal" "$harness_status" "$result_json"
            echo "openshell-agent: terminal failure ($reason)" >&2
            exit 1
            ;;
        *)
            persist_state "$([[ "$RUN_MODE" == "once" ]] && printf terminal || printf sleeping)" "$harness_status" "$result_json"
            if [[ "$RUN_MODE" == "once" ]]; then
                echo "openshell-agent: invalid OPENSHELL_AGENT_RESULT status: ${status:-<missing>}" >&2
                exit 1
            fi
            retry_watch_cycle "invalid OPENSHELL_AGENT_RESULT status: ${status:-<missing>}"
            ;;
    esac
done
