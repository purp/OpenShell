#!/usr/bin/env bash

# SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0

set -euo pipefail

SUPERVISOR_UNDER_TEST="${SUPERVISOR_UNDER_TEST:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/supervisor.sh}"

# Every test works under one root that is removed on any exit, including a
# failed assertion.
TEST_TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_TMP_ROOT"' EXIT

new_tmp() {
    mktemp -d "$TEST_TMP_ROOT/test.XXXXXX"
}

# The test shell doubles as a recording notifier: wake tests register its pid
# under fake process identities and count the USR1 signals it receives.
WAKE_NOTIFY_LOG="$TEST_TMP_ROOT/notifications"
trap 'printf "%s\n" usr1 >> "$WAKE_NOTIFY_LOG"' USR1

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

assert_not_contains() {
    local file="$1"
    local unexpected="$2"
    if grep -Fq "$unexpected" "$file"; then
        printf 'unexpected text: %s\n' "$unexpected" >&2
        printf '%s\n' '--- output ---' >&2
        sed -n '1,200p' "$file" >&2
        fail "assert_not_contains failed"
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
    tmp="$(new_tmp)"
    make_payload "$tmp/payload" "exit 0"

    if run_supervisor "$tmp/payload" once "$tmp/output"; then
        fail "once mode succeeded without sentinel"
    fi
    printf 'ok - once requires sentinel\n'
}

test_watch_retries_missing_sentinel_until_complete() {
    local tmp
    tmp="$(new_tmp)"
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
    tmp="$(new_tmp)"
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
    tmp="$(new_tmp)"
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
    tmp="$(new_tmp)"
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
    tmp="$(new_tmp)"
    make_payload "$tmp/payload" 'printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"terminal_failure\",\"reason\":\"fatal\"}"'

    if run_supervisor "$tmp/payload" watch "$tmp/output"; then
        fail "watch mode succeeded after terminal failure"
    fi
    assert_contains "$tmp/output" "openshell-agent: terminal failure (fatal)"
    printf 'ok - watch terminal failure exits\n'
}

test_watch_transient_failure_honors_next_poll_seconds() {
    local tmp
    tmp="$(new_tmp)"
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
    tmp="$(new_tmp)"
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
    tmp="$(new_tmp)"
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
    tmp="$(new_tmp)"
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
    tmp="$(new_tmp)"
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
    tmp="$(new_tmp)"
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
    tmp="$(new_tmp)"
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
registration="$OPENSHELL_AGENT_STATE_DIR/supervisor.pid"
# Deliver only the request file, addressed to the given (default: current)
# watcher instance, as a wake would when USR1 cannot be delivered.
write_wake_request() {
    local owner="${1:-$(sed -n 2p "$registration")}"
    printf "%s\n" "$owner" > "$OPENSHELL_AGENT_STATE_DIR/.wake.test"
    mv -f "$OPENSHELL_AGENT_STATE_DIR/.wake.test" "$OPENSHELL_AGENT_STATE_DIR/wake.request"
}
# Deliver only the notification, with no request file.
signal_supervisor() {
    kill -USR1 "$(head -n 1 "$registration")"
}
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
    tmp="$(new_tmp)"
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
    # A live watcher's identity is verifiable, so it is signalled directly.
    assert_not_contains "$tmp/count.wake" "did not signal"
    assert_history_trigger "$tmp/payload/state/history.jsonl" 1 initial
    assert_history_trigger "$tmp/payload/state/history.jsonl" 2 wake
    assert_contains "$tmp/payload/state/status.json" '"trigger":"wake"'
    [[ ! -e "$tmp/payload/state/supervisor.pid" ]] || fail "pid file left after completion"
    [[ ! -e "$tmp/payload/state/wake.request" ]] || fail "wake request not consumed"
    # A retired watcher rejects later wakes and queues nothing.
    if OPENSHELL_AGENT_STATE_DIR="$tmp/payload/state" timeout -k 5 10 \
        bash "$tmp/payload/runtime/supervisor.sh" wake > "$tmp/late-wake" 2>&1; then
        fail "retired watcher accepted a wake"
    fi
    assert_contains "$tmp/late-wake" "no running watch-mode supervisor"
    [[ ! -e "$tmp/payload/state/wake.request" ]] || fail "wake request queued for a retired watcher"
    printf 'ok - wake ends a watch sleep and records the wake trigger\n'
}

test_wake_during_cycle_runs_one_more_cycle() {
    local tmp start elapsed
    tmp="$(new_tmp)"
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
    tmp="$(new_tmp)"
    make_payload "$tmp/payload" "$WAKE_ADAPTER_PREAMBLE"'
if [[ "$count" -eq 1 ]]; then
    # Simulate an undeliverable USR1: only the request file appears.
    (sleep 2; write_wake_request) > /dev/null 2>&1 < /dev/null &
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
    tmp="$(new_tmp)"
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
    tmp="$(new_tmp)"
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

test_delayed_notification_runs_one_early_cycle() {
    local tmp start elapsed
    tmp="$(new_tmp)"
    make_payload "$tmp/payload" "$WAKE_ADAPTER_PREAMBLE"'
case "$count" in
    1)
        # The request file arrives, but its notification is held back.
        write_wake_request
        printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"waiting\",\"reason\":\"checks_pending\",\"next_poll_seconds\":600}"
        ;;
    2)
        # The held notification lands only after the woken cycle started.
        signal_supervisor
        printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"waiting\",\"reason\":\"checks_pending\",\"next_poll_seconds\":3}"
        ;;
    *)
        printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
        ;;
esac
'
    start=$SECONDS
    OPENSHELL_AGENT_TEST_STATE="$tmp/count" OPENSHELL_AGENT_WAKE_POLL_SECONDS=1 \
        SUPERVISOR_TEST_TIMEOUT_SECONDS=30 \
        run_supervisor "$tmp/payload" watch "$tmp/output" || fail "delayed notification broke the watcher"
    elapsed=$((SECONDS - start))
    [[ "$(cat "$tmp/count")" -eq 3 ]] || fail "expected three cycles"
    assert_history_trigger "$tmp/payload/state/history.jsonl" 2 wake
    assert_history_trigger "$tmp/payload/state/history.jsonl" 3 schedule
    assert_not_contains "$tmp/output" "wake requested during cycle 2"
    [[ "$elapsed" -ge 3 ]] || fail "stale notification skipped the poll wait (${elapsed}s)"
    printf 'ok - a delayed notification after the claim causes no second early cycle\n'
}

test_notification_without_request_keeps_deadline() {
    local tmp start elapsed
    tmp="$(new_tmp)"
    make_payload "$tmp/payload" "$WAKE_ADAPTER_PREAMBLE"'
if [[ "$count" -eq 1 ]]; then
    # A notification with no pending request interrupts the sleep slice.
    (sleep 1; signal_supervisor) > /dev/null 2>&1 < /dev/null &
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"waiting\",\"reason\":\"checks_pending\",\"next_poll_seconds\":4}"
    exit 0
fi
printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
'
    start=$SECONDS
    OPENSHELL_AGENT_TEST_STATE="$tmp/count" OPENSHELL_AGENT_WAKE_POLL_SECONDS=10 \
        SUPERVISOR_TEST_TIMEOUT_SECONDS=30 \
        run_supervisor "$tmp/payload" watch "$tmp/output" || fail "notification broke the watcher"
    elapsed=$((SECONDS - start))
    [[ "$elapsed" -ge 4 ]] || fail "notification without a request ended the sleep early (${elapsed}s)"
    [[ "$elapsed" -lt 10 ]] || fail "notification extended the poll deadline (${elapsed}s)"
    assert_history_trigger "$tmp/payload/state/history.jsonl" 2 schedule
    assert_not_contains "$tmp/output" "wake requested"
    printf 'ok - a notification without a request keeps the poll deadline\n'
}

test_multiple_requests_before_claim_run_one_cycle() {
    local tmp
    tmp="$(new_tmp)"
    make_payload "$tmp/payload" "$WAKE_ADAPTER_PREAMBLE"'
case "$count" in
    1)
        for _ in 1 2 3; do bash "$supervisor" wake >> "${state_file}.wake" 2>&1; done
        printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"waiting\",\"reason\":\"checks_pending\",\"next_poll_seconds\":600}"
        ;;
    2)
        printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"waiting\",\"reason\":\"checks_pending\",\"next_poll_seconds\":2}"
        ;;
    *)
        printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
        ;;
esac
'
    OPENSHELL_AGENT_TEST_STATE="$tmp/count" SUPERVISOR_TEST_TIMEOUT_SECONDS=30 \
        run_supervisor "$tmp/payload" watch "$tmp/output" || fail "repeated wakes broke the watcher"
    [[ "$(grep -Fc "cycle 1 is running" "$tmp/count.wake")" -eq 3 ]] || fail "expected three accepted wakes"
    [[ "$(cat "$tmp/count")" -eq 3 ]] || fail "expected three cycles"
    assert_history_trigger "$tmp/payload/state/history.jsonl" 2 wake
    assert_history_trigger "$tmp/payload/state/history.jsonl" 3 schedule
    printf 'ok - several requests before a claim run one extra cycle\n'
}

test_request_file_wakes_retry_wait() {
    local tmp start elapsed
    tmp="$(new_tmp)"
    make_payload "$tmp/payload" "$WAKE_ADAPTER_PREAMBLE"'
if [[ "$count" -eq 1 ]]; then
    (sleep 2; write_wake_request) > /dev/null 2>&1 < /dev/null &
    exit 1
fi
printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
'
    start=$SECONDS
    OPENSHELL_AGENT_TEST_STATE="$tmp/count" OPENSHELL_AGENT_WAKE_POLL_SECONDS=1 \
        OPENSHELL_AGENT_POLL_INTERVAL_SECONDS=600 SUPERVISOR_TEST_TIMEOUT_SECONDS=25 \
        run_supervisor "$tmp/payload" watch "$tmp/output" || fail "request file did not wake the retry wait"
    elapsed=$((SECONDS - start))
    [[ "$elapsed" -lt 20 ]] || fail "retry wait not ended promptly (${elapsed}s)"
    assert_contains "$tmp/output" "retrying in 30s"
    assert_contains "$tmp/output" "openshell-agent: wake requested; ending sleep (was "
    assert_history_trigger "$tmp/payload/state/history.jsonl" 2 wake
    printf 'ok - a request file alone ends a retry wait\n'
}

test_fresh_request_during_follow_up_runs_another_cycle() {
    local tmp
    tmp="$(new_tmp)"
    make_payload "$tmp/payload" "$WAKE_ADAPTER_PREAMBLE"'
if [[ "$count" -le 2 ]]; then
    bash "$supervisor" wake >> "${state_file}.wake" 2>&1
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"waiting\",\"reason\":\"checks_pending\",\"next_poll_seconds\":600}"
    exit 0
fi
printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
'
    OPENSHELL_AGENT_TEST_STATE="$tmp/count" SUPERVISOR_TEST_TIMEOUT_SECONDS=30 \
        run_supervisor "$tmp/payload" watch "$tmp/output" || fail "follow-up wake was lost"
    [[ "$(cat "$tmp/count")" -eq 3 ]] || fail "expected three cycles"
    assert_history_trigger "$tmp/payload/state/history.jsonl" 2 wake
    assert_history_trigger "$tmp/payload/state/history.jsonl" 3 wake
    printf 'ok - a fresh request during the follow-up cycle runs another cycle\n'
}

test_replacement_ignores_predecessor_request() {
    local tmp start elapsed
    tmp="$(new_tmp)"
    make_payload "$tmp/payload" "$WAKE_ADAPTER_PREAMBLE"'
if [[ "$count" -eq 1 ]]; then
    # A wake that read the previous registration lands after this watcher started.
    write_wake_request predecessor-instance
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"waiting\",\"reason\":\"checks_pending\",\"next_poll_seconds\":3}"
    exit 0
fi
printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
'
    start=$SECONDS
    OPENSHELL_AGENT_TEST_STATE="$tmp/count" OPENSHELL_AGENT_WAKE_POLL_SECONDS=1 \
        SUPERVISOR_TEST_TIMEOUT_SECONDS=30 \
        run_supervisor "$tmp/payload" watch "$tmp/output" || fail "foreign request broke the watcher"
    elapsed=$((SECONDS - start))
    [[ "$elapsed" -ge 3 ]] || fail "predecessor request ended the sleep (${elapsed}s)"
    assert_contains "$tmp/output" "ignored a wake request addressed to another watcher instance"
    assert_not_contains "$tmp/output" "wake requested"
    assert_history_trigger "$tmp/payload/state/history.jsonl" 2 schedule
    [[ ! -e "$tmp/payload/state/wake.request" ]] || fail "foreign request left pending"
    printf 'ok - a replacement watcher cannot claim its predecessor request\n'
}

# Unit-level wake helpers: a fake /proc and a registration that points at the
# test shell, which records any USR1 it receives.
fake_proc_stat() {
    local proc_root="$1" pid="$2" start="$3"
    mkdir -p "$proc_root/$pid"
    printf '%s (supervisor.sh) S %s%s\n' "$pid" "$(printf '0 %.0s' {1..18})" "$start" > "$proc_root/$pid/stat"
}

register_watcher() {
    local state="$1" pid="$2" instance="$3" start="$4"
    mkdir -p "$state"
    printf '%s\n%s\n%s\n' "$pid" "$instance" "$start" > "$state/supervisor.pid"
}

notification_count() {
    if [[ -f "$WAKE_NOTIFY_LOG" ]]; then wc -l < "$WAKE_NOTIFY_LOG"; else printf '0\n'; fi
}

# run_wake PAYLOAD STATE PROC_ROOT OUTPUT [PATH]
run_wake() {
    local status
    rm -f "$WAKE_NOTIFY_LOG"
    set +e
    OPENSHELL_AGENT_STATE_DIR="$2" OPENSHELL_AGENT_PROC_ROOT="$3" timeout -k 5 10 \
        env PATH="${5:-$PATH}" "$BASH" "$1/runtime/supervisor.sh" wake > "$4" 2>&1
    status=$?
    set -e
    return "$status"
}

assert_request_for() {
    local state="$1" instance="$2"
    [[ -f "$state/wake.request" ]] || fail "no wake request queued in $state"
    [[ "$(head -n 1 "$state/wake.request")" == "$instance" ]] || fail "wake request not bound to $instance"
}

test_wake_addresses_current_instance() {
    local tmp
    tmp="$(new_tmp)"
    make_payload "$tmp/payload" 'exit 0'
    fake_proc_stat "$tmp/proc" "$$" 4242

    # Verified instance: queue a bound request and notify exactly once.
    register_watcher "$tmp/verified" "$$" inst-a 4242
    run_wake "$tmp/payload" "$tmp/verified" "$tmp/proc" "$tmp/out" || fail "verified watcher rejected"
    assert_request_for "$tmp/verified" inst-a
    [[ "$(notification_count)" -eq 1 ]] || fail "verified watcher not notified exactly once"

    # Replaced instance: same pid, different start time. No request, no signal.
    register_watcher "$tmp/replaced" "$$" inst-a 1111
    if run_wake "$tmp/payload" "$tmp/replaced" "$tmp/proc" "$tmp/out"; then
        fail "wake accepted a replaced process"
    fi
    assert_contains "$tmp/out" "now belongs to another process"
    [[ ! -e "$tmp/replaced/wake.request" ]] || fail "request queued for a replaced process"
    [[ "$(notification_count)" -eq 0 ]] || fail "replaced process was notified"

    # Unknown identity (no recorded start time): queue for polling, never signal.
    register_watcher "$tmp/unrecorded" "$$" inst-b ""
    run_wake "$tmp/payload" "$tmp/unrecorded" "$tmp/proc" "$tmp/out" || fail "unrecorded watcher rejected"
    assert_contains "$tmp/out" "did not signal supervisor pid $$"
    assert_contains "$tmp/out" "wake queued for watcher instance inst-b but not confirmed"
    assert_not_contains "$tmp/out" "wake requested"
    assert_request_for "$tmp/unrecorded" inst-b
    [[ "$(notification_count)" -eq 0 ]] || fail "unverified process was notified"

    # Unknown identity (malformed recorded start time): same fallback.
    register_watcher "$tmp/malformed" "$$" inst-e "12x"
    run_wake "$tmp/payload" "$tmp/malformed" "$tmp/proc" "$tmp/out" || fail "malformed start rejected"
    assert_contains "$tmp/out" "but not confirmed"
    assert_request_for "$tmp/malformed" inst-e
    [[ "$(notification_count)" -eq 0 ]] || fail "malformed-identity process was notified"

    # Unknown identity (process table unavailable): same fallback.
    mkdir -p "$tmp/empty-proc"
    register_watcher "$tmp/unavailable" "$$" inst-c 4242
    run_wake "$tmp/payload" "$tmp/unavailable" "$tmp/empty-proc" "$tmp/out" || fail "unavailable identity rejected"
    assert_contains "$tmp/out" "but not confirmed"
    assert_not_contains "$tmp/out" "wake requested"
    assert_request_for "$tmp/unavailable" inst-c
    [[ "$(notification_count)" -eq 0 ]] || fail "unverifiable process was notified"

    # Stale pid (beyond any pid_max): rejected.
    register_watcher "$tmp/stale" 99999999 inst-d 4242
    if run_wake "$tmp/payload" "$tmp/stale" "$tmp/proc" "$tmp/out"; then
        fail "wake accepted a stale pid"
    fi
    assert_contains "$tmp/out" "stale pid 99999999"
    [[ ! -e "$tmp/stale/wake.request" ]] || fail "request queued for a stale pid"
    [[ "$(notification_count)" -eq 0 ]] || fail "stale pid notification reached a process"
    printf 'ok - wake addresses only the current watcher instance\n'
}

test_wake_status_is_diagnostic_only() {
    local tmp tool bin_jqless bin_bare nested
    tmp="$(new_tmp)"
    make_payload "$tmp/payload" 'exit 0'
    fake_proc_stat "$tmp/proc" "$$" 4242
    nested='{"supervisor_state":"sleeping","cycle":4,"result":{"status":"waiting","detail":{"supervisor_state":"terminal","cycle":9}}}'

    # Nested terminal metadata must not be mistaken for the supervisor state.
    register_watcher "$tmp/nested" "$$" inst-a 4242
    printf '%s\n' "$nested" > "$tmp/nested/status.json"
    run_wake "$tmp/payload" "$tmp/nested" "$tmp/proc" "$tmp/out" || fail "nested terminal metadata refused a wake"
    assert_contains "$tmp/out" "the next cycle starts within a few seconds"
    assert_request_for "$tmp/nested" inst-a

    register_watcher "$tmp/running" "$$" inst-a 4242
    printf '%s\n' '{"supervisor_state":"running","cycle":4,"result":{"supervisor_state":"terminal"}}' > "$tmp/running/status.json"
    run_wake "$tmp/payload" "$tmp/running" "$tmp/proc" "$tmp/out" || fail "running watcher refused a wake"
    assert_contains "$tmp/out" "cycle 4 is running, so one more cycle starts when it finishes"

    # A previous run's terminal snapshot does not block the live watcher.
    register_watcher "$tmp/older" "$$" inst-a 4242
    printf '%s\n' '{"supervisor_state":"terminal","cycle":7}' > "$tmp/older/status.json"
    run_wake "$tmp/payload" "$tmp/older" "$tmp/proc" "$tmp/out" || fail "older terminal snapshot refused a wake"
    assert_contains "$tmp/out" "the watcher starts one more cycle"
    assert_request_for "$tmp/older" inst-a

    # An unreadable snapshot gets a generic acknowledgment.
    register_watcher "$tmp/unreadable" "$$" inst-a 4242
    mkdir "$tmp/unreadable/status.json"
    run_wake "$tmp/payload" "$tmp/unreadable" "$tmp/proc" "$tmp/out" || fail "unreadable status refused a wake"
    assert_contains "$tmp/out" "the watcher starts one more cycle"
    assert_request_for "$tmp/unreadable" inst-a

    # Python fallback without jq, then the generic path with neither tool.
    bin_jqless="$tmp/bin-jqless"
    bin_bare="$tmp/bin-bare"
    mkdir -p "$bin_jqless" "$bin_bare"
    for tool in cat date head mktemp mv rm sed; do
        ln -s "$(command -v "$tool")" "$bin_jqless/$tool"
        ln -s "$(command -v "$tool")" "$bin_bare/$tool"
    done
    if command -v python3 >/dev/null 2>&1; then
        ln -s "$(command -v python3)" "$bin_jqless/python3"
        register_watcher "$tmp/python" "$$" inst-a 4242
        printf '%s\n' "$nested" > "$tmp/python/status.json"
        run_wake "$tmp/payload" "$tmp/python" "$tmp/proc" "$tmp/out" "$bin_jqless" ||
            fail "python fallback refused a wake"
        assert_contains "$tmp/out" "the next cycle starts within a few seconds"
        assert_request_for "$tmp/python" inst-a
        [[ "$(notification_count)" -eq 1 ]] || fail "python fallback did not notify the verified watcher once"
    fi
    register_watcher "$tmp/bare" "$$" inst-a 4242
    printf '%s\n' "$nested" > "$tmp/bare/status.json"
    run_wake "$tmp/payload" "$tmp/bare" "$tmp/proc" "$tmp/out" "$bin_bare" ||
        fail "wake without jq or python3 refused"
    assert_contains "$tmp/out" "the watcher starts one more cycle"
    assert_request_for "$tmp/bare" inst-a
    [[ "$(notification_count)" -eq 1 ]] || fail "bare path did not notify the verified watcher once"
    printf 'ok - wake eligibility ignores diagnostic status\n'
}

# Real process table: a registration whose pid is now held by a different
# process lifetime (start time mismatch) is rejected and never notified.
test_wake_checks_real_process_identity() {
    local tmp stat rest real_start
    local -a fields
    if ! stat="$(cat "/proc/$$/stat" 2>/dev/null)" || [[ "$stat" != *") "* ]]; then
        printf 'ok - wake checks the real process identity # SKIP no /proc\n'
        return
    fi
    rest="${stat##*) }"
    read -r -a fields <<< "$rest"
    real_start="${fields[19]:-}"
    [[ "$real_start" =~ ^[0-9]+$ ]] || fail "cannot read test shell start time"
    tmp="$(new_tmp)"
    make_payload "$tmp/payload" 'exit 0'

    register_watcher "$tmp/live" "$$" inst-live "$real_start"
    run_wake "$tmp/payload" "$tmp/live" /proc "$tmp/out" || fail "live watcher rejected"
    assert_request_for "$tmp/live" inst-live
    [[ "$(notification_count)" -eq 1 ]] || fail "live watcher not notified exactly once"

    register_watcher "$tmp/reused" "$$" inst-old $((real_start + 1))
    if run_wake "$tmp/payload" "$tmp/reused" /proc "$tmp/out"; then
        fail "wake accepted a reused pid"
    fi
    assert_contains "$tmp/out" "now belongs to another process"
    [[ ! -e "$tmp/reused/wake.request" ]] || fail "request queued for a reused pid"
    [[ "$(notification_count)" -eq 0 ]] || fail "reused pid was notified"
    printf 'ok - wake checks the real process identity\n'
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
test_delayed_notification_runs_one_early_cycle
test_notification_without_request_keeps_deadline
test_multiple_requests_before_claim_run_one_cycle
test_request_file_wakes_retry_wait
test_fresh_request_during_follow_up_runs_another_cycle
test_replacement_ignores_predecessor_request
test_wake_addresses_current_instance
test_wake_status_is_diagnostic_only
test_wake_checks_real_process_identity
