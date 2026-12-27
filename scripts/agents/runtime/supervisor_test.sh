#!/usr/bin/env bash

# SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0

set -euo pipefail

SUPERVISOR_UNDER_TEST="${SUPERVISOR_UNDER_TEST:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/supervisor.sh}"

fail() {
    printf 'not ok - %s\n' "$*" >&2
    exit 1
}

assert_contains() {
    local file="$1"
    local expected="$2"
    if ! grep -Fq "$expected" "$file"; then
        printf 'missing expected text: %s\n' "$expected" >&2
        printf '%s\n' '--- output ---' >&2
        sed -n '1,200p' "$file" >&2
        fail "assert_contains failed"
    fi
}

make_payload() {
    local dir="$1"
    local adapter_body="$2"

    mkdir -p "$dir/runtime/harnesses/test"
    printf 'test prompt\n' > "$dir/agent-prompt.md"
    cp "$SUPERVISOR_UNDER_TEST" "$dir/runtime/supervisor.sh"
    cat > "$dir/runtime/harnesses/test/exec.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
$adapter_body
EOF
    chmod +x "$dir/runtime/harnesses/test/exec.sh"
}

run_supervisor() {
    local payload_dir="$1"
    local mode="$2"
    local output_file="$3"

    set +e
    OPENSHELL_AGENT_HARNESS=test \
        OPENSHELL_AGENT_RUN_MODE="$mode" \
        OPENSHELL_AGENT_POLL_INTERVAL_SECONDS="${OPENSHELL_AGENT_POLL_INTERVAL_SECONDS:-1}" \
        OPENSHELL_AGENT_MAX_TRANSIENT_FAILURES=2 \
        OPENSHELL_AGENT_HEARTBEAT_SECONDS="${OPENSHELL_AGENT_HEARTBEAT_SECONDS:-0}" \
        OPENSHELL_AGENT_STATE_DIR="${OPENSHELL_AGENT_TEST_STATE_DIR:-$payload_dir/state}" \
        OPENSHELL_AGENT_STATE_HISTORY_LIMIT="${OPENSHELL_AGENT_STATE_HISTORY_LIMIT:-100}" \
        OPENSHELL_AGENT_TEST_STATE="${OPENSHELL_AGENT_TEST_STATE:-}" \
        bash "$payload_dir/runtime/supervisor.sh" > "$output_file" 2>&1
    local status=$?
    set -e
    return "$status"
}

test_once_requires_sentinel() {
    local tmp
    tmp="$(mktemp -d)"
    make_payload "$tmp/payload" "exit 0"

    if run_supervisor "$tmp/payload" once "$tmp/output"; then
        fail "once mode succeeded without sentinel"
    fi
    printf 'ok - once requires sentinel\n'
}

test_watch_retries_missing_sentinel_until_complete() {
    local tmp
    tmp="$(mktemp -d)"
    make_payload "$tmp/payload" '
state_file="${OPENSHELL_AGENT_TEST_STATE:?}"
count=0
if [[ -f "$state_file" ]]; then
    count="$(cat "$state_file")"
fi
count=$((count + 1))
printf "%s\n" "$count" > "$state_file"
if [[ "$count" -lt 3 ]]; then
    printf "%s\n" "ERROR: stream disconnected before completion" >&2
    exit 1
fi
printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
'

    OPENSHELL_AGENT_TEST_STATE="$tmp/state" run_supervisor "$tmp/payload" watch "$tmp/output"
    assert_contains "$tmp/output" "transient watch failure 1"
    assert_contains "$tmp/output" "transient watch failure 2"
    assert_contains "$tmp/output" "openshell-agent: complete (done)"
    printf 'ok - watch retries missing sentinel until complete\n'
}

test_watch_retries_invalid_status_until_complete() {
    local tmp
    tmp="$(mktemp -d)"
    make_payload "$tmp/payload" '
state_file="${OPENSHELL_AGENT_TEST_STATE:?}"
count=0
if [[ -f "$state_file" ]]; then
    count="$(cat "$state_file")"
fi
count=$((count + 1))
printf "%s\n" "$count" > "$state_file"
if [[ "$count" -lt 2 ]]; then
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"nonsense\",\"reason\":\"bad\"}"
    exit 0
fi
printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
'

    OPENSHELL_AGENT_TEST_STATE="$tmp/state" run_supervisor "$tmp/payload" watch "$tmp/output"
    assert_contains "$tmp/output" "invalid OPENSHELL_AGENT_RESULT status: nonsense"
    assert_contains "$tmp/output" "openshell-agent: complete (done)"
    printf 'ok - watch retries invalid status until complete\n'
}

test_watch_retries_malformed_terminal_json_until_complete() {
    local tmp
    tmp="$(mktemp -d)"
    make_payload "$tmp/payload" '
state_file="${OPENSHELL_AGENT_TEST_STATE:?}"
count=0
if [[ -f "$state_file" ]]; then
    count="$(cat "$state_file")"
fi
count=$((count + 1))
printf "%s\n" "$count" > "$state_file"
if [[ "$count" -lt 2 ]]; then
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\""
    exit 0
fi
printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
'

    OPENSHELL_AGENT_TEST_STATE="$tmp/state" run_supervisor "$tmp/payload" watch "$tmp/output"
    assert_contains "$tmp/output" "malformed OPENSHELL_AGENT_RESULT JSON"
    assert_contains "$tmp/output" "openshell-agent: complete (done)"
    printf 'ok - watch retries malformed terminal JSON until complete\n'
}

test_watch_retries_failed_alias_until_complete() {
    local tmp
    tmp="$(mktemp -d)"
    make_payload "$tmp/payload" '
state_file="${OPENSHELL_AGENT_TEST_STATE:?}"
count=0
if [[ -f "$state_file" ]]; then
    count="$(cat "$state_file")"
fi
count=$((count + 1))
printf "%s\n" "$count" > "$state_file"
if [[ "$count" -lt 2 ]]; then
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"failed\",\"reason\":\"legacy\"}"
    exit 0
fi
printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
'

    OPENSHELL_AGENT_TEST_STATE="$tmp/state" run_supervisor "$tmp/payload" watch "$tmp/output"
    assert_contains "$tmp/output" "invalid OPENSHELL_AGENT_RESULT status: failed"
    assert_contains "$tmp/output" "openshell-agent: complete (done)"
    printf 'ok - watch retries failed alias until complete\n'
}

test_watch_terminal_failure_exits() {
    local tmp
    tmp="$(mktemp -d)"
    make_payload "$tmp/payload" 'printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"terminal_failure\",\"reason\":\"fatal\"}"'

    if run_supervisor "$tmp/payload" watch "$tmp/output"; then
        fail "watch mode succeeded after terminal failure"
    fi
    assert_contains "$tmp/output" "openshell-agent: terminal failure (fatal)"
    printf 'ok - watch terminal failure exits\n'
}

test_watch_transient_failure_honors_next_poll_seconds() {
    local tmp
    tmp="$(mktemp -d)"
    make_payload "$tmp/payload" '
state_file="${OPENSHELL_AGENT_TEST_STATE:?}"
count=0
if [[ -f "$state_file" ]]; then
    count="$(cat "$state_file")"
fi
count=$((count + 1))
printf "%s\n" "$count" > "$state_file"
if [[ "$count" -lt 2 ]]; then
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"transient_failure\",\"reason\":\"github_transport_eof\",\"next_poll_seconds\":1}"
    exit 0
fi
printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
'

    OPENSHELL_AGENT_TEST_STATE="$tmp/state" \
        OPENSHELL_AGENT_POLL_INTERVAL_SECONDS=10 \
        run_supervisor "$tmp/payload" watch "$tmp/output"
    assert_contains "$tmp/output" "transient watch failure 1 (github_transport_eof); retrying in 1s"
    assert_contains "$tmp/output" "openshell-agent: complete (done)"
    printf 'ok - watch transient failure honors next_poll_seconds\n'
}

test_watch_prints_active_cycle_heartbeat() {
    local tmp
    tmp="$(mktemp -d)"
    make_payload "$tmp/payload" '
sleep 2
printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
'

    OPENSHELL_AGENT_HEARTBEAT_SECONDS=1 run_supervisor "$tmp/payload" watch "$tmp/output"
    assert_contains "$tmp/output" "openshell-agent: still running watch cycle 1 with harness test after 1s"
    assert_contains "$tmp/output" "openshell-agent: complete (done)"
    printf 'ok - watch prints active cycle heartbeat\n'
}

test_persists_agent_notes_and_terminal_state() {
    local tmp
    tmp="$(mktemp -d)"
    make_payload "$tmp/payload" 'printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\",\"notes\":\"The current head is ready. No further action is needed.\"}"'

    run_supervisor "$tmp/payload" once "$tmp/output"
    assert_contains "$tmp/payload/state/status.json" '"supervisor_state":"terminal"'
    assert_contains "$tmp/payload/state/status.json" '"notes":"The current head is ready. No further action is needed."'
    assert_contains "$tmp/payload/state/status.json" '"harness_exit_code":0'
    [[ "$(wc -l < "$tmp/payload/state/history.jsonl")" -eq 2 ]] || fail "expected running and terminal history records"
    printf 'ok - persists agent notes and terminal state\n'
}

test_bounds_state_history() {
    local tmp
    tmp="$(mktemp -d)"
    make_payload "$tmp/payload" '
state_file="${OPENSHELL_AGENT_TEST_STATE:?}"
count=0
if [[ -f "$state_file" ]]; then count="$(cat "$state_file")"; fi
count=$((count + 1))
printf "%s\n" "$count" > "$state_file"
if [[ "$count" -lt 2 ]]; then
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"waiting\",\"reason\":\"checks_pending\",\"next_poll_seconds\":1,\"notes\":\"Checks are still running. Gator will inspect them next cycle.\"}"
else
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\",\"notes\":\"The work is complete.\"}"
fi
'

    OPENSHELL_AGENT_TEST_STATE="$tmp/count" \
        OPENSHELL_AGENT_STATE_HISTORY_LIMIT=2 \
        run_supervisor "$tmp/payload" watch "$tmp/output"
    [[ "$(wc -l < "$tmp/payload/state/history.jsonl")" -eq 2 ]] || fail "expected bounded history"
    assert_contains "$tmp/payload/state/history.jsonl" '"cycle":2'
    assert_contains "$tmp/payload/state/status.json" '"notes":"The work is complete."'
    printf 'ok - bounds state history\n'
}

test_runtime_prompt_is_literal_and_stable() {
    local tmp
    tmp="$(mktemp -d)"
    make_payload "$tmp/payload" '
[[ -z "${OPENSHELL_AGENT_TASK+x}" ]] || exit 20
cat "$1" > "${OPENSHELL_AGENT_TEST_STATE}.prompt"
state_file="${OPENSHELL_AGENT_TEST_STATE}"
if [[ ! -f "$state_file" ]]; then
    cp "${state_file}.prompt" "${state_file}.first"
    touch "$state_file"
    # Even if a cycle could alter the template, it must not change the captured
    # instructions for the next cycle.
    printf "tampered prompt" > "$(dirname "${BASH_SOURCE[0]}")/../../../agent-prompt.md"
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"waiting\",\"reason\":\"checks_pending\",\"next_poll_seconds\":1}"
else
    cmp "${state_file}.first" "${state_file}.prompt"
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
fi
'
    printf '%s\n' '{{HARNESS}}/{{RUN_MODE}}/{{POLL_INTERVAL_SECONDS}}' '{{USER_PROMPT}}' > "$tmp/payload/agent-prompt.md"
    # Shell syntax, template tokens, and sentinel-like text in the assignment
    # must all remain literal instruction data.
    local task='Review PR #123; $(exit 99) `exit 98` {{RUN_MODE}} & /ok to test'
    OPENSHELL_AGENT_TASK="$task" OPENSHELL_AGENT_TEST_STATE="$tmp/count" \
        run_supervisor "$tmp/payload" watch "$tmp/output"
    assert_contains "$tmp/count.prompt" 'test/watch/1'
    assert_contains "$tmp/count.prompt" "$task"
    [[ "$(grep -Fc "$task" "$tmp/count.prompt")" -eq 1 ]] || fail "task duplicated"
    printf 'ok - runtime prompt is literal and stable across cycles\n'
}

test_missing_runtime_task_fails_closed() {
    local tmp
    tmp="$(mktemp -d)"
    make_payload "$tmp/payload" 'touch "${OPENSHELL_AGENT_TEST_STATE}"'
    printf '%s\n' '{{USER_PROMPT}}' > "$tmp/payload/agent-prompt.md"
    if OPENSHELL_AGENT_TASK='' OPENSHELL_AGENT_TEST_STATE="$tmp/started" \
        run_supervisor "$tmp/payload" once "$tmp/output"; then
        fail "missing task accepted"
    fi
    [[ ! -e "$tmp/started" ]] || fail "harness started without task"
    assert_contains "$tmp/output" 'Missing or unsupported runtime prompt variable: USER_PROMPT'
    printf 'ok - missing runtime task fails closed\n'
}

test_renders_runtime_options() {
    local tmp
    tmp="$(mktemp -d)"
    make_payload "$tmp/payload" '
cat "$1" > "${OPENSHELL_AGENT_TEST_STATE}.prompt"
printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
'
    printf '%s\n' 'Reviewer: {{OPTION_REVIEWER}}' '{{USER_PROMPT}}' > "$tmp/payload/agent-prompt.md"
    OPENSHELL_AGENT_OPTION_REVIEWER=team OPENSHELL_AGENT_TASK=task \
        OPENSHELL_AGENT_TEST_STATE="$tmp/state" run_supervisor "$tmp/payload" once "$tmp/output" ||
        fail "runtime option prompt failed"
    assert_contains "$tmp/state.prompt" 'Reviewer: team'
    # A template that uses an option the launcher did not pass fails closed.
    if OPENSHELL_AGENT_TASK=task OPENSHELL_AGENT_TEST_STATE="$tmp/missing" \
        run_supervisor "$tmp/payload" once "$tmp/output"; then
        fail "missing runtime option accepted"
    fi
    assert_contains "$tmp/output" 'Missing or unsupported runtime prompt variable: OPTION_REVIEWER'
    printf 'ok - runtime options render into the prompt and fail closed when missing\n'
}

# Like run_supervisor, but every run is bounded so a missed wake fails the test
# instead of sleeping through a long poll interval.
run_supervisor_bounded() {
    local limit="$1"
    shift
    local payload_dir="$1"
    local mode="$2"
    local output_file="$3"

    set +e
    OPENSHELL_AGENT_HARNESS=test \
        OPENSHELL_AGENT_RUN_MODE="$mode" \
        OPENSHELL_AGENT_POLL_INTERVAL_SECONDS="${OPENSHELL_AGENT_POLL_INTERVAL_SECONDS:-600}" \
        OPENSHELL_AGENT_MAX_TRANSIENT_FAILURES=2 \
        OPENSHELL_AGENT_HEARTBEAT_SECONDS="${OPENSHELL_AGENT_HEARTBEAT_SECONDS:-0}" \
        OPENSHELL_AGENT_STATE_DIR="$payload_dir/state" \
        OPENSHELL_AGENT_TEST_STATE="${OPENSHELL_AGENT_TEST_STATE:-}" \
        timeout -k 2 "$limit" bash "$payload_dir/runtime/supervisor.sh" > "$output_file" 2>&1
    local status=$?
    set -e
    return "$status"
}

run_wake() {
    local state_dir="$1"
    shift
    OPENSHELL_AGENT_STATE_DIR="$state_dir" timeout -k 2 30 bash "$SUPERVISOR_UNDER_TEST" wake "$@"
}

wait_for_text() {
    local file="$1"
    local expected="$2"
    local attempts=0
    while ! grep -Fq "$expected" "$file" 2>/dev/null; do
        attempts=$((attempts + 1))
        [[ "$attempts" -le 100 ]] || { sed -n '1,200p' "$file" >&2 || true; fail "timed out waiting for: $expected"; }
        sleep 0.2
    done
}

# Shared adapter preamble: count cycles and locate the waker inside the payload.
WAKE_ADAPTER_PREAMBLE='
state_file="${OPENSHELL_AGENT_TEST_STATE:?}"
supervisor="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/supervisor.sh"
count=0
if [[ -f "$state_file" ]]; then count="$(cat "$state_file")"; fi
count=$((count + 1))
printf "%s\n" "$count" > "$state_file"
'

test_wake_ends_sleep_and_records_trigger() {
    local tmp start pid wake_status=0 supervisor_status=0
    tmp="$(mktemp -d)"
    make_payload "$tmp/payload" "$WAKE_ADAPTER_PREAMBLE"'
if [[ "$count" -eq 1 ]]; then
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"blocked\",\"reason\":\"awaiting_author\",\"next_poll_seconds\":900}"
else
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
fi
'
    start="$SECONDS"
    OPENSHELL_AGENT_POLL_INTERVAL_SECONDS=900 OPENSHELL_AGENT_TEST_STATE="$tmp/count" \
        run_supervisor_bounded 40 "$tmp/payload" watch "$tmp/output" &
    pid=$!
    wait_for_text "$tmp/output" "sleeping 900s outside harness"

    run_wake "$tmp/payload/state" --timeout 20 > "$tmp/wake.out" 2>&1 || wake_status=$?
    wait "$pid" || supervisor_status=$?
    [[ "$wake_status" -eq 0 ]] || { cat "$tmp/wake.out" >&2; fail "wake exited $wake_status"; }
    [[ "$supervisor_status" -eq 0 ]] || { cat "$tmp/output" >&2; fail "supervisor exited $supervisor_status"; }
    [[ $((SECONDS - start)) -lt 30 ]] || fail "wake did not end the sleep promptly"
    assert_contains "$tmp/wake.out" "wake acknowledged; the next cycle has started"
    assert_contains "$tmp/output" "openshell-agent: starting watch cycle 1 with harness test (trigger: startup)"
    assert_contains "$tmp/output" "openshell-agent: wake requested; ending sleep (was "
    assert_contains "$tmp/output" "openshell-agent: starting watch cycle 2 with harness test (trigger: wake)"
    assert_contains "$tmp/payload/state/history.jsonl" '"cycle":1,"trigger":"startup","wake_requests":0,"supervisor_state":"sleeping"'
    assert_contains "$tmp/payload/state/history.jsonl" '"cycle":2,"trigger":"wake","wake_requests":1,"supervisor_state":"running"'
    assert_contains "$tmp/payload/state/status.json" '"cycle":2,"trigger":"wake","wake_requests":1,"supervisor_state":"terminal"'
    [[ "$(cat "$tmp/count")" -eq 2 ]] || fail "expected exactly two cycles"

    # Lifecycle: the exited watcher removes its instance, so a later wake
    # reports that nothing is running instead of queueing a stale request.
    local instance
    instance="$(cat "$tmp/payload/state/wake/current")"
    [[ ! -e "$tmp/payload/state/wake/instances/$instance" ]] || fail "exited watcher left its wake instance"
    wake_status=0
    run_wake "$tmp/payload/state" --timeout 1 > "$tmp/wake2.out" 2>&1 || wake_status=$?
    [[ "$wake_status" -eq 3 ]] || fail "wake after exit returned $wake_status"
    assert_contains "$tmp/wake2.out" "no running watch-mode agent found (the last watcher exited)"
    printf 'ok - wake ends a watch sleep and records the trigger\n'
}

# Wakes requested while a cycle runs never interrupt it; they collapse into one
# extra cycle that starts without sleeping. Arguments: payload root, then an
# optional PATH override used to exercise the Python JSON fallback.
run_wake_during_cycle_scenario() {
    local tmp="$1"
    local path_override="${2:-$PATH}"
    make_payload "$tmp/payload" "$WAKE_ADAPTER_PREAMBLE"'
if [[ "$count" -eq 1 ]]; then
    wake_status=0
    bash "$supervisor" wake --timeout 1 > "${state_file}.wait" 2>&1 || wake_status=$?
    printf "%s\n" "$wake_status" > "${state_file}.wait-status"
    bash "$supervisor" wake --no-wait > /dev/null
    bash "$supervisor" wake --no-wait > /dev/null
    sleep 1
    touch "${state_file}.cycle1-finished"
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"waiting\",\"reason\":\"checks_pending\",\"next_poll_seconds\":900}"
elif [[ "$count" -eq 2 ]]; then
    [[ -f "${state_file}.cycle1-finished" ]] || exit 30
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"waiting\",\"reason\":\"checks_pending\",\"next_poll_seconds\":1}"
else
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
fi
'
    PATH="$path_override" OPENSHELL_AGENT_POLL_INTERVAL_SECONDS=900 OPENSHELL_AGENT_TEST_STATE="$tmp/count" \
        run_supervisor_bounded 40 "$tmp/payload" watch "$tmp/output" ||
        { cat "$tmp/output" >&2; fail "watch run with mid-cycle wakes failed"; }

    [[ "$(cat "$tmp/count.wait-status")" -eq 0 ]] || { cat "$tmp/count.wait" >&2; fail "mid-cycle wake failed"; }
    assert_contains "$tmp/count.wait" "wake queued; a cycle is running, and one more cycle will start when it finishes"
    assert_contains "$tmp/output" "openshell-agent: wake requested during cycle 1; skipping 900s sleep"
    assert_contains "$tmp/output" "openshell-agent: starting watch cycle 2 with harness test (trigger: wake)"
    assert_contains "$tmp/output" "openshell-agent: starting watch cycle 3 with harness test (trigger: schedule)"
    assert_contains "$tmp/payload/state/history.jsonl" '"cycle":1,"trigger":"startup","wake_requests":0,"supervisor_state":"sleeping","harness_exit_code":0'
    assert_contains "$tmp/payload/state/history.jsonl" '"cycle":2,"trigger":"wake","wake_requests":3,"supervisor_state":"sleeping","harness_exit_code":0'
    assert_contains "$tmp/payload/state/history.jsonl" '"cycle":3,"trigger":"schedule","wake_requests":0,"supervisor_state":"terminal"'
    [[ "$(cat "$tmp/count")" -eq 3 ]] || fail "expected exactly three cycles"
}

test_wake_during_active_cycle_runs_one_more_cycle() {
    local tmp
    tmp="$(mktemp -d)"
    run_wake_during_cycle_scenario "$tmp"
    printf 'ok - wake during an active cycle runs one more cycle without interrupting it\n'
}

test_wake_records_match_without_jq() {
    local tmp shim cmd target
    tmp="$(mktemp -d)"
    command -v jq > /dev/null || fail "jq is required to compare JSON writers"
    command -v python3 > /dev/null || fail "python3 is required for the JSON fallback"
    shim="$tmp/bin"
    mkdir -p "$shim"
    for cmd in bash node python3 sed grep tail head mktemp mv rm date mkdir tee sleep od tr \
        find cat dirname touch timeout cp chmod wc cmp ls; do
        target="$(command -v "$cmd" || true)"
        [[ -n "$target" ]] && ln -s "$target" "$shim/$cmd"
    done
    if PATH="$shim" command -v jq > /dev/null 2>&1; then
        fail "jq still reachable through shim PATH"
    fi

    run_wake_during_cycle_scenario "$tmp/jq"
    run_wake_during_cycle_scenario "$tmp/python" "$shim"
    sed -E 's/"recorded_at":"[^"]*"//' "$tmp/jq/payload/state/history.jsonl" > "$tmp/jq.history"
    sed -E 's/"recorded_at":"[^"]*"//' "$tmp/python/payload/state/history.jsonl" > "$tmp/python.history"
    cmp "$tmp/jq.history" "$tmp/python.history" || fail "jq and Python state records differ"
    printf 'ok - wake state records match with and without jq\n'
}

test_stale_wake_requests_do_not_cross_watcher_lifetimes() {
    local tmp state old_id
    tmp="$(mktemp -d)"
    state="$tmp/payload/state"
    make_payload "$tmp/payload" "$WAKE_ADAPTER_PREAMBLE"'
if [[ "$count" -eq 1 ]]; then
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"waiting\",\"reason\":\"checks_pending\",\"next_poll_seconds\":1}"
else
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
fi
'
    # Simulate a watcher that crashed mid-cycle with wake requests queued: its
    # instance remains published and was never cleaned up.
    old_id=0123456789abcdef0123456789abcdef
    mkdir -p "$state/wake/instances/$old_id/requests" "$state/wake/instances/$old_id/acks"
    printf '%s\n' "$old_id" > "$state/wake/current"
    printf 'running 7\n' > "$state/wake/instances/$old_id/phase"
    run_wake "$state" --no-wait > /dev/null || fail "could not queue a request for the crashed watcher"
    touch "$state/wake/instances/$old_id/requests/wake-stale-1"
    touch "$state/wake/.current.leftover"

    OPENSHELL_AGENT_TEST_STATE="$tmp/count" run_supervisor_bounded 30 "$tmp/payload" watch "$tmp/output" ||
        { cat "$tmp/output" >&2; fail "replacement watcher failed"; }
    assert_contains "$state/history.jsonl" '"cycle":1,"trigger":"startup","wake_requests":0,'
    assert_contains "$state/history.jsonl" '"cycle":2,"trigger":"schedule","wake_requests":0,'
    if grep -Fq '"trigger":"wake"' "$state/history.jsonl"; then
        fail "a previous watcher's wake request triggered a cycle"
    fi
    [[ ! -e "$state/wake/instances/$old_id" ]] || fail "stale wake instance survived restart"
    [[ ! -e "$state/wake/.current.leftover" ]] || fail "stale publication temp file survived restart"
    [[ "$(cat "$state/wake/current")" != "$old_id" ]] || fail "replacement did not publish a new instance"
    printf 'ok - stale wake requests do not cross watcher lifetimes\n'
}

test_wake_failure_cases() {
    local tmp state status id
    tmp="$(mktemp -d)"
    state="$tmp/state"

    status=0; run_wake "$state" > "$tmp/out" 2>&1 || status=$?
    [[ "$status" -eq 3 ]] || fail "wake without a watcher returned $status"
    assert_contains "$tmp/out" "no running watch-mode agent found"

    mkdir -p "$state/wake"
    printf '../../etc\n' > "$state/wake/current"
    status=0; run_wake "$state" > "$tmp/out" 2>&1 || status=$?
    [[ "$status" -eq 3 ]] || fail "wake accepted a malformed instance ID ($status)"

    for args in "--timeout abc" "--timeout 601" "--timeout" "--bogus"; do
        status=0
        # shellcheck disable=SC2086
        run_wake "$state" $args > "$tmp/out" 2>&1 || status=$?
        [[ "$status" -eq 2 ]] || fail "wake $args returned $status"
    done

    # A live-looking but unresponsive sleeping watcher: the bounded wait gives
    # up and reports the request as still queued.
    id=fedcba9876543210fedcba9876543210
    mkdir -p "$state/wake/instances/$id/requests" "$state/wake/instances/$id/acks"
    printf '%s\n' "$id" > "$state/wake/current"
    printf 'sleeping\n' > "$state/wake/instances/$id/phase"
    status=0; run_wake "$state" --timeout 1 > "$tmp/out" 2>&1 || status=$?
    [[ "$status" -eq 4 ]] || fail "unacknowledged wake returned $status"
    assert_contains "$tmp/out" "did not acknowledge the wake within 1s"
    compgen -G "$state/wake/instances/$id/requests/wake-*" > /dev/null || fail "unacknowledged request was dropped"
    if compgen -G "$state/wake/instances/$id/requests/.pending.*" > /dev/null; then
        fail "wake left an unpublished temp file"
    fi

    # The watcher restarts while a waker waits: the replacement's startup
    # cycle covers the request.
    local replacement=00112233445566778899aabbccddeeff
    mkdir -p "$state/wake/instances/$replacement/requests"
    run_wake "$state" --timeout 10 > "$tmp/restart.out" 2>&1 &
    local waker=$!
    sleep 1
    printf '%s\n' "$replacement" > "$state/wake/current.tmp"
    mv -f "$state/wake/current.tmp" "$state/wake/current"
    status=0; wait "$waker" || status=$?
    [[ "$status" -eq 0 ]] || { cat "$tmp/restart.out" >&2; fail "wake across restart returned $status"; }
    assert_contains "$tmp/restart.out" "the watcher restarted; its startup cycle covers this wake"

    # Once mode publishes no wake instance, so a wake cannot target it.
    make_payload "$tmp/payload" '
status=0
bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/supervisor.sh" wake --no-wait > /dev/null 2>&1 || status=$?
printf "%s\n" "$status" > "${OPENSHELL_AGENT_TEST_STATE:?}"
printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"waiting\",\"reason\":\"checks_pending\"}"
'
    OPENSHELL_AGENT_TEST_STATE="$tmp/once" run_supervisor_bounded 30 "$tmp/payload" once "$tmp/once.out" ||
        fail "once run failed"
    [[ "$(cat "$tmp/once")" -eq 3 ]] || fail "wake targeted a once-mode agent"
    [[ ! -e "$tmp/payload/state/wake" ]] || fail "once mode published a wake instance"
    assert_contains "$tmp/payload/state/status.json" '"trigger":"startup","wake_requests":0'

    # An invalid poll setting is rejected like the other integer settings.
    status=0
    OPENSHELL_AGENT_WAKE_POLL_SECONDS=0 run_supervisor_bounded 30 "$tmp/payload" watch "$tmp/bad.out" || status=$?
    [[ "$status" -eq 2 ]] || fail "zero wake poll interval accepted ($status)"
    printf 'ok - wake failure cases are reported with distinct exit codes\n'
}

test_once_requires_sentinel
test_renders_runtime_options
test_watch_retries_missing_sentinel_until_complete
test_watch_retries_invalid_status_until_complete
test_watch_retries_malformed_terminal_json_until_complete
test_watch_retries_failed_alias_until_complete
test_watch_terminal_failure_exits
test_watch_transient_failure_honors_next_poll_seconds
test_watch_prints_active_cycle_heartbeat
test_persists_agent_notes_and_terminal_state
test_bounds_state_history
test_runtime_prompt_is_literal_and_stable
test_missing_runtime_task_fails_closed
test_wake_ends_sleep_and_records_trigger
test_wake_during_active_cycle_runs_one_more_cycle
test_wake_records_match_without_jq
test_stale_wake_requests_do_not_cross_watcher_lifetimes
test_wake_failure_cases
