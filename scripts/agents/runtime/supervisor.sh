#!/usr/bin/env bash

# SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0

set -euo pipefail

# `supervisor.sh wake` is an operator command, not a second supervisor. It is
# run inside the sandbox (for example through `openshell sandbox exec`) and
# asks the running watch-mode supervisor to start its next cycle now. The
# request is a file in the state directory rather than a signal so that it can
# never terminate a supervisor that does not handle it.
wake_state_field() {
    local file="$1"
    local key="$2"

    if command -v jq >/dev/null 2>&1; then
        jq -r --arg key "$key" '.[$key] // empty | tostring' "$file" 2>/dev/null || true
        return
    fi
    if command -v python3 >/dev/null 2>&1; then
        python3 -c '
import json
import sys
try:
    value = json.load(open(sys.argv[1])).get(sys.argv[2])
except Exception:
    sys.exit(0)
if value is not None:
    print(value)
' "$file" "$key" 2>/dev/null || true
        return
    fi
    sed -nE "s/^\{.*\"$key\"[[:space:]]*:[[:space:]]*\"?([^\",}]*)\"?.*/\1/p" "$file" | head -n 1
}

# Wake publication and supervisor state transitions are serialized by a
# kernel-managed flock(2) lock on `state.lock` in the state directory. The
# kernel releases it when its holder exits, however it exits, so a killed wake
# or supervisor can never leave a lock behind and no process ever has to
# reclaim one. flock(1) takes the lock where it is installed; otherwise
# Python's fcntl.flock takes the same lock on the same open file description.
# Without either, the lock fails closed rather than falling back to an
# advisory scheme that a stale-lock reclaim could break.
#
# wake_lock_acquire returns 0 when it holds the lock, 1 only when the lock
# stayed held by another process for OPENSHELL_AGENT_STATE_LOCK_TIMEOUT_SECONDS,
# and any other status when the lock cannot be taken at all (for example
# `state.lock` is not a regular file), so callers never retry a permanent error.
STATE_LOCK_FD=""

wake_lock_acquire() {
    local lock_file="$1"
    local timeout="${OPENSHELL_AGENT_STATE_LOCK_TIMEOUT_SECONDS:-10}"
    local rc=0

    [[ "$timeout" =~ ^[0-9]+$ ]] && [[ "$timeout" -gt 0 ]] || timeout=10
    if ! command -v flock >/dev/null 2>&1 && ! command -v python3 >/dev/null 2>&1; then
        echo "openshell-agent: neither flock nor python3 is available to lock $lock_file" >&2
        return 2
    fi
    if ! exec {STATE_LOCK_FD}>>"$lock_file"; then
        STATE_LOCK_FD=""
        return 2
    fi
    if command -v flock >/dev/null 2>&1; then
        flock -w "$timeout" "$STATE_LOCK_FD" || rc=$?
    else
        python3 -I -c '
import sys
try:
    import errno, fcntl, time
    fd, deadline = int(sys.argv[1]), time.monotonic() + float(sys.argv[2])
    while True:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            sys.exit(0)
        except OSError as error:
            if error.errno not in (errno.EAGAIN, errno.EACCES, errno.EWOULDBLOCK):
                raise
        if time.monotonic() >= deadline:
            sys.exit(1)
        time.sleep(0.05)
except SystemExit:
    raise
except BaseException as error:
    print("openshell-agent: cannot lock %s: %s" % (sys.argv[3], error), file=sys.stderr)
    sys.exit(2)
' "$STATE_LOCK_FD" "$timeout" "$lock_file" || rc=$?
    fi
    if [[ "$rc" -ne 0 ]]; then
        exec {STATE_LOCK_FD}>&-
        STATE_LOCK_FD=""
    fi
    return "$rc"
}

wake_lock_release() {
    [[ -n "$STATE_LOCK_FD" ]] || return 0
    # Closing the only descriptor of the open file description releases the
    # lock; flock -u also releases it if a child still holds a duplicate.
    if command -v flock >/dev/null 2>&1; then
        flock -u "$STATE_LOCK_FD" 2>/dev/null || true
    fi
    exec {STATE_LOCK_FD}>&-
    STATE_LOCK_FD=""
}

wake_main() {
    local state_dir="${OPENSHELL_AGENT_STATE_DIR:-/sandbox/.openshell-agent}"
    local pid_file="$state_dir/supervisor.pid"
    local lock_dir="$state_dir/state.lock"

    if [[ ! -s "$pid_file" ]]; then
        echo "openshell-agent: no supervisor pid file at $pid_file; the agent is not running or predates wake support" >&2
        return 1
    fi
    # Hold the lock across the status check and publication so the supervisor
    # cannot start a cycle or retire between the two.
    local rc=0
    wake_lock_acquire "$lock_dir" || rc=$?
    if [[ "$rc" -eq 1 ]]; then
        echo "openshell-agent: timed out waiting for the supervisor state lock at $lock_dir" >&2
        return 1
    elif [[ "$rc" -ne 0 ]]; then
        echo "openshell-agent: cannot take the supervisor state lock at $lock_dir (status $rc)" >&2
        return "$rc"
    fi
    trap wake_lock_release EXIT
    wake_publish "$state_dir"
}

wake_publish() {
    local state_dir="$1"
    local pid_file="$state_dir/supervisor.pid"
    local status_file="$state_dir/status.json"
    local wake_file="$state_dir/wake-request"
    local pid run_mode state cycle tmp

    pid="$(head -n 1 "$pid_file")"
    if [[ ! "$pid" =~ ^[0-9]+$ ]]; then
        echo "openshell-agent: invalid supervisor pid file at $pid_file" >&2
        return 1
    fi
    if [[ -d /proc ]] && { [[ ! -d "/proc/$pid" ]] || { [[ -r "/proc/$pid/cmdline" ]] && ! tr '\0' ' ' < "/proc/$pid/cmdline" | grep -q 'supervisor\.sh'; }; }; then
        echo "openshell-agent: supervisor process $pid is not running" >&2
        return 1
    fi

    if [[ -f "$status_file" ]]; then
        run_mode="$(wake_state_field "$status_file" run_mode)"
        state="$(wake_state_field "$status_file" supervisor_state)"
        cycle="$(wake_state_field "$status_file" cycle)"
    fi
    if [[ "${run_mode:-}" == "once" ]]; then
        echo "openshell-agent: agent is in once mode; wake only applies to watch mode" >&2
        return 2
    fi
    if [[ "${state:-}" == "terminal" ]]; then
        echo "openshell-agent: agent reached a terminal state; nothing to wake" >&2
        return 1
    fi

    tmp="$(mktemp "$state_dir/.wake-request.XXXXXX")"
    date -u +%Y-%m-%dT%H:%M:%SZ > "$tmp"
    mv "$tmp" "$wake_file"

    case "${state:-}" in
        running)
            echo "openshell-agent: wake requested; cycle ${cycle:-?} is still running, so the next cycle starts as soon as it finishes" >&2
            ;;
        *)
            echo "openshell-agent: wake requested; the next cycle starts within a few seconds" >&2
            ;;
    esac
}

if [[ "${1:-}" == "wake" ]]; then
    wake_main
    exit $?
fi

require_env() {
    local name="$1"
    [[ -n "${!name:-}" ]] || { echo "missing required env: $name" >&2; exit 1; }
}

require_env OPENSHELL_AGENT_HARNESS

RUNTIME_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PAYLOAD_DIR="$(cd "$RUNTIME_DIR/.." && pwd)"
PROMPT_FILE="$PAYLOAD_DIR/agent-prompt.md"
ADAPTER="$PAYLOAD_DIR/runtime/harnesses/$OPENSHELL_AGENT_HARNESS/exec.sh"
RUN_MODE="${OPENSHELL_AGENT_RUN_MODE:-once}"
POLL_INTERVAL_SECONDS="${OPENSHELL_AGENT_POLL_INTERVAL_SECONDS:-900}"
MAX_TRANSIENT_FAILURES="${OPENSHELL_AGENT_MAX_TRANSIENT_FAILURES:-5}"
HEARTBEAT_SECONDS="${OPENSHELL_AGENT_HEARTBEAT_SECONDS:-60}"
STATE_DIR="${OPENSHELL_AGENT_STATE_DIR:-/sandbox/.openshell-agent}"
STATE_HISTORY_LIMIT="${OPENSHELL_AGENT_STATE_HISTORY_LIMIT:-100}"
MAX_NOTES_LENGTH="${OPENSHELL_AGENT_MAX_NOTES_LENGTH:-2048}"
WAKE_POLL_SECONDS="${OPENSHELL_AGENT_WAKE_POLL_SECONDS:-1}"
MAX_SLEEP_SECONDS=86400
WAKE_FILE="$STATE_DIR/wake-request"
WAKE_LOCK_DIR="$STATE_DIR/state.lock"
holds_wake_lock=false

# Identifies this supervisor process instance (its kernel start time) so its
# helper processes can tell when it is gone, even if it became a zombie or its
# pid was reused. Empty where /proc is unavailable; then only kill -0 is used.
process_start_time() {
    local stat=""
    local -a fields
    read -r stat < "/proc/$1/stat" 2>/dev/null || return 0
    stat="${stat##*) }"
    read -ra fields <<< "$stat"
    [[ "${fields[0]:-Z}" != "Z" ]] && [[ "${fields[0]}" != "X" ]] || return 0
    printf '%s\n' "${fields[19]:-}"
}
SUPERVISOR_START_TIME="$(process_start_time "$$")"

supervisor_alive() {
    kill -0 "$$" 2>/dev/null || return 1
    [[ -z "$SUPERVISOR_START_TIME" ]] || [[ "$(process_start_time "$$")" == "$SUPERVISOR_START_TIME" ]]
}

# One live owner per state directory. A supervisor claims the directory by
# writing its pid and a unique generation to supervisor.pid under the state
# lock. Before every state write or wake marker removal, it re-reads the file
# under the same lock; once a replacement has claimed the directory, the old
# supervisor exits without touching the replacement's state or wake requests.
SUPERVISOR_GENERATION="$$-${SUPERVISOR_START_TIME:-0}-$(date +%s)-$RANDOM$RANDOM"
SUPERVISOR_PID_RECORD="$$"$'\n'"$SUPERVISOR_GENERATION"
superseded=false

owns_state_dir() {
    [[ "$(cat "$STATE_DIR/supervisor.pid" 2>/dev/null || true)" == "$SUPERVISOR_PID_RECORD" ]]
}

exit_superseded() {
    superseded=true
    echo "openshell-agent: supervisor $$ was replaced by a newer supervisor for $STATE_DIR; exiting without changing its state" >&2
    exit 0
}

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
[[ "$WAKE_POLL_SECONDS" =~ ^[0-9]+$ ]] && [[ "$WAKE_POLL_SECONDS" -gt 0 ]] || { echo "OPENSHELL_AGENT_WAKE_POLL_SECONDS must be an integer greater than zero" >&2; exit 2; }
[[ "$POLL_INTERVAL_SECONDS" -gt 0 ]] || { echo "OPENSHELL_AGENT_POLL_INTERVAL_SECONDS must be greater than zero" >&2; exit 2; }
[[ "$STATE_HISTORY_LIMIT" -gt 0 ]] || { echo "OPENSHELL_AGENT_STATE_HISTORY_LIMIT must be greater than zero" >&2; exit 2; }
[[ "$MAX_NOTES_LENGTH" -gt 0 ]] || { echo "OPENSHELL_AGENT_MAX_NOTES_LENGTH must be greater than zero" >&2; exit 2; }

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
    local recorded_at wake_pending=false
    recorded_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    [[ -e "$WAKE_FILE" ]] && wake_pending=true

    if command -v jq >/dev/null 2>&1; then
        jq -cn \
            --arg recorded_at "$recorded_at" \
            --arg agent_id "${OPENSHELL_AGENT_ID:-unknown}" \
            --arg harness "$OPENSHELL_AGENT_HARNESS" \
            --arg run_mode "$RUN_MODE" \
            --argjson cycle "$cycle" \
            --arg supervisor_state "$supervisor_state" \
            --arg trigger "$cycle_trigger" \
            --argjson wake_pending "$wake_pending" \
            --arg harness_status "$harness_status" \
            --argjson result "$result_json" \
            '{schema_version:1, recorded_at:$recorded_at, agent_id:$agent_id,
              harness:$harness, run_mode:$run_mode, cycle:$cycle,
              supervisor_state:$supervisor_state, trigger:$trigger,
              wake_pending:$wake_pending,
              harness_exit_code:(if $harness_status == "" then null else ($harness_status | tonumber) end),
              result:$result}'
        return
    fi
    python3 -c '
import json
import sys

recorded_at, agent_id, harness, run_mode, cycle, state, trigger, wake_pending, harness_status, result = sys.argv[1:]
print(json.dumps({
    "schema_version": 1,
    "recorded_at": recorded_at,
    "agent_id": agent_id,
    "harness": harness,
    "run_mode": run_mode,
    "cycle": int(cycle),
    "supervisor_state": state,
    "trigger": trigger,
    "wake_pending": wake_pending == "true",
    "harness_exit_code": int(harness_status) if harness_status else None,
    "result": json.loads(result),
}, separators=(",", ":")))
' "$recorded_at" "${OPENSHELL_AGENT_ID:-unknown}" "$OPENSHELL_AGENT_HARNESS" \
        "$RUN_MODE" "$cycle" "$supervisor_state" "$cycle_trigger" "$wake_pending" \
        "$harness_status" "$result_json"
}

# Checks every step explicitly, because callers may run it where errexit is
# suppressed: a failed write (for example a full state filesystem) removes the
# temporary file and leaves the previous status.json in place.
write_status_snapshot() {
    local record="$1"
    local snapshot_tmp

    [[ -n "$record" ]] || return 1
    snapshot_tmp="$(mktemp "$STATE_DIR/.status.XXXXXX")" || return 1
    if ! printf '%s\n' "$record" > "$snapshot_tmp" || ! mv -f "$snapshot_tmp" "$STATE_DIR/status.json"; then
        rm -f "$snapshot_tmp"
        return 1
    fi
}

# The supervisor never changes state or clears a wake request without the
# lock: a wake that has read the status must publish before the supervisor
# acts on it. Only a live holder can keep the lock, so this cannot deadlock on
# a killed wake; a paused one delays the supervisor until it resumes. Only a
# contention timeout is retried: a lock that cannot be taken at all returns
# its error so the supervisor exits instead of spinning.
supervisor_lock() {
    local rc
    while true; do
        rc=0
        wake_lock_acquire "$WAKE_LOCK_DIR" || rc=$?
        [[ "$rc" -eq 1 ]] || break
        echo "openshell-agent: still waiting for the state lock at $WAKE_LOCK_DIR held by a wake command" >&2
    done
    if [[ "$rc" -ne 0 ]]; then
        echo "openshell-agent: cannot take the state lock at $WAKE_LOCK_DIR (status $rc); stopping" >&2
        return "$rc"
    fi
    holds_wake_lock=true
}

supervisor_unlock() {
    if [[ "$holds_wake_lock" == "true" ]]; then
        wake_lock_release
        holds_wake_lock=false
    fi
}

# Takes the state lock and confirms this supervisor still owns the state
# directory, exiting if the lock is unavailable or a replacement owns it.
supervisor_lock_owned() {
    supervisor_lock || exit $?
    if ! owns_state_dir; then
        supervisor_unlock
        exit_superseded
    fi
}

# Every state transition holds the wake lock, so `wake` always reads a status
# that matches what the supervisor will do with its marker. Starting a cycle
# consumes every request queued before it, and retiring discards any request.
#
# The first transition also claims the state directory under the same lock
# acquisition, so a wake never sees this supervisor's pid without its status
# (or with a previous supervisor's status, such as once mode or terminal).
transition_state() {
    local supervisor_state="$1"
    shift

    if [[ "$state_dir_claimed" == "true" ]]; then
        supervisor_lock_owned
    else
        supervisor_lock || exit $?
        claim_state_dir
    fi
    case "$supervisor_state" in
        running)
            if [[ -e "$WAKE_FILE" ]] && [[ "$cycle_trigger" != "start" ]]; then
                cycle_trigger=wake
            fi
            rm -f "$WAKE_FILE"
            ;;
        terminal)
            rm -f "$WAKE_FILE"
            ;;
    esac
    persist_state "$supervisor_state" "$@"
    supervisor_unlock
}

claim_state_dir() {
    local pid_tmp
    pid_tmp="$(mktemp "$STATE_DIR/.supervisor.pid.XXXXXX")"
    if ! printf '%s\n' "$SUPERVISOR_PID_RECORD" > "$pid_tmp" || ! mv -f "$pid_tmp" "$STATE_DIR/supervisor.pid"; then
        rm -f "$pid_tmp"
        echo "openshell-agent: cannot claim the state directory $STATE_DIR" >&2
        exit 1
    fi
    state_dir_claimed=true
}

# Runs on every exit, including a superseded exit, so a cycle's harness
# output never outlives the supervisor.
retire_supervisor() {
    [[ -z "${output_file:-}" ]] || rm -f "$output_file"
    [[ "$superseded" == "false" ]] || return 0
    [[ "$state_dir_claimed" == "true" ]] || { supervisor_unlock; return 0; }
    [[ "$holds_wake_lock" == "true" ]] || supervisor_lock || return 0
    if owns_state_dir; then
        rm -f "$WAKE_FILE"
    fi
    supervisor_unlock
}

persist_state() {
    local supervisor_state="$1"
    local harness_status="${2:-}"
    local result_json="${3:-}"
    local record snapshot_tmp history_tmp

    [[ -n "$result_json" ]] || result_json='{}'

    mkdir -p "$STATE_DIR"
    record="$(state_record_json "$supervisor_state" "$harness_status" "$result_json")"
    write_status_snapshot "$record"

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

wake_requested() {
    [[ -e "$WAKE_FILE" ]]
}

# Sleeps between cycles in short ticks so an operator wake request ends the
# sleep within WAKE_POLL_SECONDS. A request made while a cycle was running is
# still pending here, so the next cycle starts without sleeping. The marker is
# removed when the next cycle starts, so requests coalesce into that cycle.
sleep_with_heartbeat() {
    local total_seconds="$1"
    local reason="$2"
    local remaining="$total_seconds"
    local since_heartbeat=0
    local chunk

    while [[ "$remaining" -gt 0 ]]; do
        # A replacement may have claimed the state directory; its wake
        # requests are not ours to act on. supervisor.pid is replaced
        # atomically, so this read needs no lock.
        owns_state_dir || exit_superseded
        if wake_requested; then
            echo "openshell-agent: wake requested; ending sleep (was ${remaining}s until next cycle)" >&2
            next_cycle_trigger=wake
            return
        fi

        chunk="$remaining"
        if [[ "$chunk" -gt "$WAKE_POLL_SECONDS" ]]; then
            chunk="$WAKE_POLL_SECONDS"
        fi
        if [[ "$HEARTBEAT_SECONDS" -gt 0 ]] && [[ "$chunk" -gt $((HEARTBEAT_SECONDS - since_heartbeat)) ]]; then
            chunk=$((HEARTBEAT_SECONDS - since_heartbeat))
        fi

        sleep "$chunk"
        remaining=$((remaining - chunk))
        since_heartbeat=$((since_heartbeat + chunk))

        if [[ "$HEARTBEAT_SECONDS" -gt 0 ]] && [[ "$since_heartbeat" -ge "$HEARTBEAT_SECONDS" ]]; then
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

    while supervisor_alive; do
        sleep "$HEARTBEAT_SECONDS" &
        sleep_pid=$!
        wait "$sleep_pid" || exit 0
        sleep_pid=""
        supervisor_alive || exit 0
        elapsed=$((elapsed + HEARTBEAT_SECONDS))
        echo "openshell-agent: still running $RUN_MODE cycle $active_cycle with harness $OPENSHELL_AGENT_HARNESS after ${elapsed}s" >&2
    done
}

# Refreshes the running snapshot once a wake request arrives during an active
# cycle, so status.json reports wake_pending while the harness keeps running.
# The snapshot is replaced atomically, and the supervisor waits for this
# process to exit before persisting the cycle result, so it cannot be stale.
# The watcher exits once its supervisor is gone (even if it was SIGKILLed),
# and publishes only under the state lock after confirming that its own
# supervisor instance still owns the state directory and is running its cycle.
active_cycle_wake_watch() {
    local stopping=false
    local sleep_pid=""

    trap - EXIT
    trap 'stopping=true; if [[ -n "${sleep_pid:-}" ]]; then kill "$sleep_pid" 2>/dev/null || true; fi' TERM INT

    while [[ "$stopping" == "false" ]] && supervisor_alive; do
        if wake_requested && publish_wake_pending_snapshot; then
            return 0
        fi
        sleep "$WAKE_POLL_SECONDS" &
        sleep_pid=$!
        wait "$sleep_pid" 2>/dev/null || true
        sleep_pid=""
    done
}

# Returns non-zero when the lock was contended or the snapshot could not be
# generated or written, so the watcher retries while the cycle is active.
publish_wake_pending_snapshot() {
    local status_file="$STATE_DIR/status.json"
    local rc=0 record

    wake_lock_acquire "$WAKE_LOCK_DIR" || rc=$?
    # Retry contention; a lock that cannot be taken at all is left to the
    # supervisor, which stops at its next transition.
    [[ "$rc" -ne 1 ]] || return 1
    [[ "$rc" -eq 0 ]] || return 0
    rc=0
    if [[ "$stopping" == "false" ]] && supervisor_alive && owns_state_dir &&
        [[ "$(wake_state_field "$status_file" cycle)" == "$cycle" ]] &&
        [[ "$(wake_state_field "$status_file" supervisor_state)" == "running" ]]; then
        if ! record="$(state_record_json running "" '{}')" || ! write_status_snapshot "$record"; then
            echo "openshell-agent: could not refresh $status_file for the pending wake; retrying" >&2
            rc=1
        fi
    fi
    wake_lock_release
    return "$rc"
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
    next_cycle_trigger=retry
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
    local wake_watch_pid=""

    if [[ "$HEARTBEAT_SECONDS" -gt 0 ]]; then
        active_cycle_heartbeat "$cycle" &
        heartbeat_pid=$!
    fi
    if [[ "$RUN_MODE" == "watch" ]]; then
        active_cycle_wake_watch &
        wake_watch_pid=$!
    fi

    set +e
    bash "$ADAPTER" /dev/stdin <<< "$AGENT_PROMPT_CONTENT" 2>&1 | tee "$output_file"
    local status=${PIPESTATUS[0]}
    set -e

    if [[ -n "$heartbeat_pid" ]]; then
        kill "$heartbeat_pid" 2>/dev/null || true
        wait "$heartbeat_pid" 2>/dev/null || true
    fi
    # Wait for the watcher so its snapshot cannot overwrite the next state.
    if [[ -n "$wake_watch_pid" ]]; then
        kill "$wake_watch_pid" 2>/dev/null || true
        wait "$wake_watch_pid" 2>/dev/null || true
    fi

    return "$status"
}

cycle=0
cycle_trigger=start
next_cycle_trigger=start
transient_failures=0
transient_backoff_seconds=30
cap_transient_backoff

# The first cycle starts immediately, which satisfies any stale wake request.
# Its running transition claims the state directory under the state lock so
# `supervisor.sh wake` can tell this supervisor is running and any older
# supervisor stops writing state. Any outstanding request is discarded and
# the cycle output removed whenever this supervisor exits.
mkdir -p "$STATE_DIR"
state_dir_claimed=false
output_file=""
trap retire_supervisor EXIT

while true; do
    cycle=$((cycle + 1))
    cycle_trigger="$next_cycle_trigger"
    next_cycle_trigger=schedule
    transition_state "running"
    echo "openshell-agent: starting $RUN_MODE cycle $cycle with harness $OPENSHELL_AGENT_HARNESS (trigger: $cycle_trigger)" >&2
    output_file="$(mktemp /tmp/openshell-agent-cycle.XXXXXX)"

    if run_cycle "$output_file"; then
        harness_status=0
    else
        harness_status=$?
    fi

    result_line="$(grep -E '^OPENSHELL_AGENT_RESULT[[:space:]]+' "$output_file" | tail -n 1 || true)"
    result_json="${result_line#OPENSHELL_AGENT_RESULT }"
    transport_failure=false
    if [[ -z "$result_line" ]] && classify_transient_failure "$output_file"; then
        transport_failure=true
    fi
    # Remove the harness output before any transition, which can exit.
    rm -f "$output_file"
    output_file=""

    if [[ -z "$result_line" ]]; then
        retry_reason="missing OPENSHELL_AGENT_RESULT after harness exit $harness_status"
        if [[ "$transport_failure" == "true" ]]; then
            retry_reason="$retry_reason; upstream transport failure detected"
        fi
        diagnostic_json="$(diagnostic_result_json transient_failure missing_agent_result "$retry_reason")"
        transition_state "$([[ "$RUN_MODE" == "once" ]] && printf terminal || printf sleeping)" "$harness_status" "$diagnostic_json"
        if [[ "$RUN_MODE" == "once" ]]; then
            if [[ "$harness_status" -ne 0 ]]; then
                exit "$harness_status"
            fi
            exit 1
        fi
        retry_watch_cycle "$retry_reason"
        continue
    fi

    if ! valid_result_json "$result_json"; then
        diagnostic_json="$(diagnostic_result_json transient_failure malformed_agent_result "The harness returned malformed result JSON; the supervisor will retry.")"
        transition_state "$([[ "$RUN_MODE" == "once" ]] && printf terminal || printf sleeping)" "$harness_status" "$diagnostic_json"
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

    case "$status" in
        complete)
            transition_state "terminal" "$harness_status" "$result_json"
            echo "openshell-agent: complete ($reason)" >&2
            exit 0
            ;;
        waiting|blocked)
            transition_state "$([[ "$RUN_MODE" == "once" ]] && printf terminal || printf sleeping)" "$harness_status" "$result_json"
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
            transition_state "$([[ "$RUN_MODE" == "once" ]] && printf terminal || printf sleeping)" "$harness_status" "$result_json"
            if [[ "$RUN_MODE" == "once" ]]; then
                echo "openshell-agent: transient failure ($reason)" >&2
                exit 1
            fi
            retry_watch_cycle "$reason" "$next_poll_seconds" false
            ;;
        terminal_failure)
            transition_state "terminal" "$harness_status" "$result_json"
            echo "openshell-agent: terminal failure ($reason)" >&2
            exit 1
            ;;
        *)
            transition_state "$([[ "$RUN_MODE" == "once" ]] && printf terminal || printf sleeping)" "$harness_status" "$result_json"
            if [[ "$RUN_MODE" == "once" ]]; then
                echo "openshell-agent: invalid OPENSHELL_AGENT_RESULT status: ${status:-<missing>}" >&2
                exit 1
            fi
            retry_watch_cycle "invalid OPENSHELL_AGENT_RESULT status: ${status:-<missing>}"
            ;;
    esac
done
