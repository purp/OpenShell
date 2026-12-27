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
        OPENSHELL_AGENT_WAKE_POLL_SECONDS="${OPENSHELL_AGENT_WAKE_POLL_SECONDS:-5}" \
        timeout -k 5 "${SUPERVISOR_TEST_TIMEOUT_SECONDS:-60}" \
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

# Adapter preamble shared by the wake tests: counts cycles and locates the
# payload's supervisor so a cycle can act as the operator's wake command.
WAKE_ADAPTER_PREAMBLE='
state_file="${OPENSHELL_AGENT_TEST_STATE:?}"
supervisor="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/supervisor.sh"
count=0
if [[ -f "$state_file" ]]; then count="$(cat "$state_file")"; fi
count=$((count + 1))
printf "%s\n" "$count" > "$state_file"
'

assert_history_trigger() {
    local history="$1"
    local cycle="$2"
    local trigger="$3"
    grep -F "\"cycle\":$cycle," "$history" | grep -Fq "\"trigger\":\"$trigger\"" ||
        { sed -n '1,50p' "$history" >&2; fail "cycle $cycle not recorded with trigger $trigger"; }
}

test_wake_ends_sleep() {
    local tmp start elapsed
    tmp="$(mktemp -d)"
    make_payload "$tmp/payload" "$WAKE_ADAPTER_PREAMBLE"'
if [[ "$count" -eq 1 ]]; then
    # Fire the wake after this cycle ends, while the supervisor sleeps. Detach
    # from the cycle output pipe so the cycle itself is not held open.
    (sleep 2; bash "$supervisor" wake) > "${state_file}.wake" 2>&1 < /dev/null &
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"blocked\",\"reason\":\"needs_author\",\"next_poll_seconds\":600}"
    exit 0
fi
printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
'

    start=$SECONDS
    OPENSHELL_AGENT_TEST_STATE="$tmp/count" SUPERVISOR_TEST_TIMEOUT_SECONDS=30 \
        run_supervisor "$tmp/payload" watch "$tmp/output" || fail "woken watcher did not complete"
    elapsed=$((SECONDS - start))
    [[ "$elapsed" -lt 20 ]] || fail "wake did not end the 600s sleep promptly (${elapsed}s)"
    assert_contains "$tmp/output" "sleeping 600s outside harness"
    assert_contains "$tmp/output" "openshell-agent: wake requested; ending sleep (was "
    assert_contains "$tmp/output" "starting watch cycle 2 with harness test (trigger: wake)"
    assert_contains "$tmp/output" "openshell-agent: complete (done)"
    assert_contains "$tmp/count.wake" "the next cycle starts within a few seconds"
    assert_history_trigger "$tmp/payload/state/history.jsonl" 1 initial
    assert_history_trigger "$tmp/payload/state/history.jsonl" 2 wake
    assert_contains "$tmp/payload/state/status.json" '"trigger":"wake"'
    [[ ! -e "$tmp/payload/state/supervisor.pid" ]] || fail "pid file left after completion"
    [[ ! -e "$tmp/payload/state/wake.request" ]] || fail "wake request not consumed"
    printf 'ok - wake ends a watch sleep and records the wake trigger\n'
}

test_wake_during_cycle_runs_one_more_cycle() {
    local tmp start elapsed
    tmp="$(mktemp -d)"
    make_payload "$tmp/payload" "$WAKE_ADAPTER_PREAMBLE"'
if [[ "$count" -eq 1 ]]; then
    bash "$supervisor" wake > "${state_file}.wake" 2>&1
    # The wake must not interrupt the running cycle.
    sleep 1
    printf "%s\n" "cycle-one-finished"
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"waiting\",\"reason\":\"checks_pending\",\"next_poll_seconds\":600}"
    exit 0
fi
printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
'

    start=$SECONDS
    OPENSHELL_AGENT_TEST_STATE="$tmp/count" SUPERVISOR_TEST_TIMEOUT_SECONDS=30 \
        run_supervisor "$tmp/payload" watch "$tmp/output" || fail "mid-cycle wake broke the watcher"
    elapsed=$((SECONDS - start))
    [[ "$elapsed" -lt 20 ]] || fail "mid-cycle wake still slept (${elapsed}s)"
    assert_contains "$tmp/count.wake" "cycle 1 is running, so one more cycle starts when it finishes"
    assert_contains "$tmp/output" "cycle-one-finished"
    assert_contains "$tmp/output" "wake requested during cycle 1; starting next cycle without sleeping"
    assert_contains "$tmp/output" "starting watch cycle 2 with harness test (trigger: wake)"
    [[ "$(cat "$tmp/count")" -eq 2 ]] || fail "expected exactly one extra cycle"
    assert_history_trigger "$tmp/payload/state/history.jsonl" 1 initial
    assert_history_trigger "$tmp/payload/state/history.jsonl" 2 wake
    printf 'ok - wake during an active cycle runs one more cycle without interrupting it\n'
}

test_wake_request_file_without_signal() {
    local tmp
    tmp="$(mktemp -d)"
    make_payload "$tmp/payload" "$WAKE_ADAPTER_PREAMBLE"'
if [[ "$count" -eq 1 ]]; then
    # Simulate an undeliverable USR1: only the request file appears.
    (sleep 2; date > "$OPENSHELL_AGENT_STATE_DIR/wake.request") > /dev/null 2>&1 < /dev/null &
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"waiting\",\"reason\":\"checks_pending\",\"next_poll_seconds\":600}"
    exit 0
fi
printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
'

    OPENSHELL_AGENT_TEST_STATE="$tmp/count" OPENSHELL_AGENT_WAKE_POLL_SECONDS=1 \
        SUPERVISOR_TEST_TIMEOUT_SECONDS=20 \
        run_supervisor "$tmp/payload" watch "$tmp/output" || fail "request-file wake was not noticed"
    assert_contains "$tmp/output" "openshell-agent: wake requested; ending sleep (was "
    assert_history_trigger "$tmp/payload/state/history.jsonl" 2 wake
    printf 'ok - wake request file is noticed without a signal\n'
}

test_scheduled_cycles_record_schedule_trigger() {
    local tmp
    tmp="$(mktemp -d)"
    make_payload "$tmp/payload" "$WAKE_ADAPTER_PREAMBLE"'
if [[ "$count" -eq 1 ]]; then
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"waiting\",\"reason\":\"checks_pending\",\"next_poll_seconds\":1}"
    exit 0
fi
printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
'
    OPENSHELL_AGENT_TEST_STATE="$tmp/count" run_supervisor "$tmp/payload" watch "$tmp/output"
    assert_history_trigger "$tmp/payload/state/history.jsonl" 2 schedule
    printf 'ok - scheduled cycles record the schedule trigger\n'
}

test_wake_without_running_watcher_fails() {
    local tmp
    tmp="$(mktemp -d)"
    make_payload "$tmp/payload" 'exit 0'
    mkdir -p "$tmp/state"

    if OPENSHELL_AGENT_STATE_DIR="$tmp/state" timeout -k 5 10 \
        bash "$tmp/payload/runtime/supervisor.sh" wake > "$tmp/output" 2>&1; then
        fail "wake succeeded without a supervisor"
    fi
    assert_contains "$tmp/output" "no running watch-mode supervisor"

    # A PID file left by an unclean exit must not be trusted.
    printf '%s\n' "$$" > "$tmp/state/supervisor.pid"
    if OPENSHELL_AGENT_STATE_DIR="$tmp/state" timeout -k 5 10 \
        bash "$tmp/payload/runtime/supervisor.sh" wake > "$tmp/output" 2>&1; then
        fail "wake trusted a stale pid file"
    fi
    assert_contains "$tmp/output" "watch-mode supervisor is not running"
    [[ ! -e "$tmp/state/wake.request" ]] || fail "wake request written for a stopped watcher"
    printf 'ok - wake fails clearly without a running watcher\n'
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
test_scheduled_cycles_record_schedule_trigger
test_wake_ends_sleep
test_wake_during_cycle_runs_one_more_cycle
test_wake_request_file_without_signal
test_wake_without_running_watcher_fails
