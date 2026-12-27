#!/usr/bin/env bash

# SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0

set -euo pipefail

SUPERVISOR_UNDER_TEST="${SUPERVISOR_UNDER_TEST:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/supervisor.sh}"

# Background supervisors and held state locks are cleaned up even when a test
# fails part way through.
CLEANUP_PIDS=()
CLEANUP_DIRS=()
cleanup() {
    local item
    for item in "${CLEANUP_PIDS[@]+"${CLEANUP_PIDS[@]}"}"; do
        kill -KILL "$item" 2>/dev/null || true
    done
    for item in "${CLEANUP_DIRS[@]+"${CLEANUP_DIRS[@]}"}"; do
        rm -rf "$item"
    done
}
trap cleanup EXIT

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

wait_for() {
    local description="$1"
    shift
    local attempt
    for attempt in $(seq 1 100); do
        if "$@"; then
            return 0
        fi
        sleep 0.1
    done
    fail "timed out waiting for $description"
}

status_is() {
    grep -Fq "\"supervisor_state\":\"$2\"" "$1/status.json" 2>/dev/null
}

wait_for_exit() {
    local pid="$1"
    local attempt
    for attempt in $(seq 1 100); do
        if ! kill -0 "$pid" 2>/dev/null; then
            wait "$pid"
            return
        fi
        sleep 0.1
    done
    kill "$pid" 2>/dev/null || true
    fail "supervisor did not finish after wake"
}

# Supervisors and wake commands started by the wake tests run with this PATH,
# so the same tests can exercise the jq-less and flock-less fallback paths.
# The state lock is a kernel flock(2) lock on every path, so the test shell
# always holds it with flock(1); LOCK_LABEL only names the path under test.
SUPERVISOR_PATH="$PATH"
LOCK_LABEL=flock
STATE_LOCK_TIMEOUT_SECONDS=10

wake_supervisor() {
    PATH="$SUPERVISOR_PATH" \
        OPENSHELL_AGENT_STATE_LOCK_TIMEOUT_SECONDS="$STATE_LOCK_TIMEOUT_SECONDS" \
        OPENSHELL_AGENT_STATE_DIR="$1" bash "$SUPERVISOR_UNDER_TEST" wake
}

# Starts a watch supervisor in the background as the job itself (not a
# subshell around it), so cleanup can stop it. The caller reads $! for its pid.
start_watch_supervisor() {
    local payload_dir="$1"
    local output_file="$2"
    local test_state="$3"
    local state_dir="${4:-$payload_dir/state}"

    (
        exec env PATH="$SUPERVISOR_PATH" \
            OPENSHELL_AGENT_HARNESS=test \
            OPENSHELL_AGENT_RUN_MODE=watch \
            OPENSHELL_AGENT_POLL_INTERVAL_SECONDS=1 \
            OPENSHELL_AGENT_MAX_TRANSIENT_FAILURES=2 \
            OPENSHELL_AGENT_HEARTBEAT_SECONDS="${OPENSHELL_AGENT_HEARTBEAT_SECONDS:-0}" \
            OPENSHELL_AGENT_STATE_LOCK_TIMEOUT_SECONDS="$STATE_LOCK_TIMEOUT_SECONDS" \
            OPENSHELL_AGENT_STATE_DIR="$state_dir" \
            OPENSHELL_AGENT_TEST_STATE="$test_state" \
            bash "$payload_dir/runtime/supervisor.sh"
    ) > "$output_file" 2>&1 &
}

test_wake_ends_sleep_and_starts_next_cycle() {
    local tmp pid
    tmp="$(mktemp -d)"
    make_payload "$tmp/payload" '
state_file="${OPENSHELL_AGENT_TEST_STATE:?}"
count=0
if [[ -f "$state_file" ]]; then count="$(cat "$state_file")"; fi
count=$((count + 1))
printf "%s\n" "$count" > "$state_file"
if [[ "$count" -lt 2 ]]; then
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"blocked\",\"reason\":\"needs_author\",\"next_poll_seconds\":600}"
else
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
fi
'

    OPENSHELL_AGENT_HEARTBEAT_SECONDS=60 \
        start_watch_supervisor "$tmp/payload" "$tmp/output" "$tmp/count"
    pid=$!
    CLEANUP_PIDS+=("$pid")
    wait_for "sleeping state" status_is "$tmp/payload/state" sleeping
    assert_contains "$tmp/payload/state/status.json" '"trigger":"start"'
    wake_supervisor "$tmp/payload/state" 2> "$tmp/wake-output" || fail "wake command failed"
    wait_for_exit "$pid" || fail "supervisor failed after wake"

    assert_contains "$tmp/wake-output" "wake requested; the next cycle starts within a few seconds"
    assert_contains "$tmp/output" "openshell-agent: wake requested; ending sleep (was "
    assert_contains "$tmp/output" "starting watch cycle 2 with harness test (trigger: wake)"
    assert_contains "$tmp/output" "openshell-agent: complete (done)"
    assert_contains "$tmp/payload/state/status.json" '"trigger":"wake"'
    grep -F '"cycle":2' "$tmp/payload/state/history.jsonl" | grep -Fq '"supervisor_state":"running","trigger":"wake"' ||
        fail "history does not record the wake-triggered cycle"
    [[ "$(cat "$tmp/count")" -eq 2 ]] || fail "expected exactly two cycles"
    [[ ! -e "$tmp/payload/state/wake-request" ]] || fail "wake request was not consumed"
    printf 'ok - wake ends sleep and starts next cycle\n'
}

test_wake_during_cycle_runs_one_more_cycle() {
    local tmp pid
    tmp="$(mktemp -d)"
    make_payload "$tmp/payload" '
state_file="${OPENSHELL_AGENT_TEST_STATE:?}"
count=0
if [[ -f "$state_file" ]]; then count="$(cat "$state_file")"; fi
count=$((count + 1))
printf "%s\n" "$count" > "$state_file"
if [[ "$count" -lt 2 ]]; then
    touch "${state_file}.started"
    for _ in $(seq 1 100); do [[ -e "${state_file}.release" ]] && break; sleep 0.1; done
    touch "${state_file}.finished"
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"waiting\",\"reason\":\"checks_pending\",\"next_poll_seconds\":600}"
else
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
fi
'

    start_watch_supervisor "$tmp/payload" "$tmp/output" "$tmp/count"
    pid=$!
    CLEANUP_PIDS+=("$pid")
    wait_for "active cycle" test -e "$tmp/count.started"
    wait_for "running state" status_is "$tmp/payload/state" running
    wake_supervisor "$tmp/payload/state" 2> "$tmp/wake-output" || fail "wake command failed"
    assert_contains "$tmp/wake-output" "cycle 1 is still running, so the next cycle starts as soon as it finishes"
    sleep 0.5
    [[ ! -e "$tmp/count.finished" ]] || fail "wake interrupted the active cycle"
    kill -0 "$pid" 2>/dev/null || fail "wake stopped the supervisor"
    touch "$tmp/count.release"
    wait_for_exit "$pid" || fail "supervisor failed after wake"

    [[ -e "$tmp/count.finished" ]] || fail "active cycle did not finish"
    assert_contains "$tmp/output" "openshell-agent: waiting (checks_pending); sleeping 600s outside harness"
    assert_contains "$tmp/output" "openshell-agent: wake requested; ending sleep (was 600s until next cycle)"
    assert_contains "$tmp/output" "starting watch cycle 2 with harness test (trigger: wake)"
    grep -F '"cycle":1' "$tmp/payload/state/history.jsonl" | grep -F '"supervisor_state":"sleeping"' |
        grep -Fq '"wake_pending":true' || fail "sleeping record does not show the pending wake"
    [[ "$(cat "$tmp/count")" -eq 2 ]] || fail "expected exactly one extra cycle"
    printf 'ok - wake during cycle runs one more cycle without interrupting it\n'
}

# Holds the lock that serializes wake publication with supervisor state
# transitions, as a concurrent `wake` would while it publishes.
# The lock is held on a descriptor of this test shell. The descriptor is
# closed when the test shell exits, so a failed test cannot leave it held.
TEST_LOCK_FD=""
hold_state_lock() {
    exec {TEST_LOCK_FD}>>"$1/state.lock"
    flock -w 10 "$TEST_LOCK_FD" || fail "could not take the state lock"
}

release_state_lock() {
    flock -u "$TEST_LOCK_FD"
    exec {TEST_LOCK_FD}>&-
}

state_lock_is_free() {
    flock -n "$1/state.lock" true && [[ ! -e "$1/state.lock.owner" ]]
}

status_has() {
    grep -Fq "$2" "$1/status.json" 2>/dev/null
}

output_has() {
    grep -Fq "$2" "$1" 2>/dev/null
}

# Adapter fragment: block (bounded to about 10s) until the test releases it.
BLOCK_UNTIL_RELEASED='
touch "${state_file}.started"
for _ in $(seq 1 100); do [[ -e "${state_file}.release" ]] && break; sleep 0.1; done
touch "${state_file}.finished"
'

test_wake_during_cycle_refreshes_running_status() {
    local tmp pid
    tmp="$(mktemp -d)"
    make_payload "$tmp/payload" '
state_file="${OPENSHELL_AGENT_TEST_STATE:?}"
count=0
if [[ -f "$state_file" ]]; then count="$(cat "$state_file")"; fi
count=$((count + 1))
printf "%s\n" "$count" > "$state_file"
if [[ "$count" -lt 2 ]]; then
'"$BLOCK_UNTIL_RELEASED"'
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"waiting\",\"reason\":\"checks_pending\",\"next_poll_seconds\":600}"
else
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
fi
'

    start_watch_supervisor "$tmp/payload" "$tmp/output" "$tmp/count"
    pid=$!
    CLEANUP_PIDS+=("$pid")
    wait_for "active cycle" test -e "$tmp/count.started"
    wait_for "running state" status_is "$tmp/payload/state" running
    assert_contains "$tmp/payload/state/status.json" '"wake_pending":false'
    wake_supervisor "$tmp/payload/state" 2> "$tmp/wake-output" || fail "wake command failed"

    # The harness is still held, so only the supervisor can refresh the status.
    wait_for "running status with pending wake" status_has "$tmp/payload/state" '"wake_pending":true'
    [[ ! -e "$tmp/count.finished" ]] || fail "cycle finished before the status refresh was checked"
    assert_contains "$tmp/payload/state/status.json" '"supervisor_state":"running"'
    assert_contains "$tmp/payload/state/status.json" '"cycle":1,'

    touch "$tmp/count.release"
    wait_for_exit "$pid" || fail "supervisor failed after wake"
    assert_contains "$tmp/output" "starting watch cycle 2 with harness test (trigger: wake)"
    [[ "$(cat "$tmp/count")" -eq 2 ]] || fail "expected exactly one extra cycle"
    printf 'ok - wake during cycle refreshes the running status\n'
}

test_wakes_before_cycle_start_coalesce() {
    local tmp pid
    tmp="$(mktemp -d)"
    make_payload "$tmp/payload" '
state_file="${OPENSHELL_AGENT_TEST_STATE:?}"
count=0
if [[ -f "$state_file" ]]; then count="$(cat "$state_file")"; fi
count=$((count + 1))
printf "%s\n" "$count" > "$state_file"
case "$count" in
    1) printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"blocked\",\"reason\":\"needs_author\",\"next_poll_seconds\":600}" ;;
    2) printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"waiting\",\"reason\":\"checks_pending\",\"next_poll_seconds\":1}" ;;
    *) printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}" ;;
esac
'

    start_watch_supervisor "$tmp/payload" "$tmp/output" "$tmp/count"
    pid=$!
    CLEANUP_PIDS+=("$pid")
    wait_for "sleeping state" status_is "$tmp/payload/state" sleeping
    wake_supervisor "$tmp/payload/state" 2> "$tmp/wake-output" || fail "first wake failed"

    # Keep the supervisor between ending its sleep and starting cycle 2, then
    # queue a second request in that window.
    hold_state_lock "$tmp/payload/state"
    wait_for "sleep to end" output_has "$tmp/output" "wake requested; ending sleep"
    date -u +%Y-%m-%dT%H:%M:%SZ > "$tmp/payload/state/wake-request"
    [[ "$(cat "$tmp/count")" -eq 1 ]] || fail "cycle 2 started while the state lock was held"
    release_state_lock "$tmp/payload/state"

    wait_for_exit "$pid" || fail "supervisor failed after wake"
    assert_contains "$tmp/output" "starting watch cycle 2 with harness test (trigger: wake)"
    assert_contains "$tmp/output" "starting watch cycle 3 with harness test (trigger: schedule)"
    [[ "$(cat "$tmp/count")" -eq 3 ]] || fail "expected the queued wakes to target one cycle"
    [[ ! -e "$tmp/payload/state/wake-request" ]] || fail "wake request was not consumed"
    printf 'ok - wakes queued before a cycle starts coalesce into it\n'
}

test_retiring_supervisor_discards_wake_request() {
    local tmp pid wake_pid
    tmp="$(mktemp -d)"
    make_payload "$tmp/payload" '
state_file="${OPENSHELL_AGENT_TEST_STATE:?}"
'"$BLOCK_UNTIL_RELEASED"'
printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
'

    start_watch_supervisor "$tmp/payload" "$tmp/output" "$tmp/count"
    pid=$!
    CLEANUP_PIDS+=("$pid")
    wait_for "active cycle" test -e "$tmp/count.started"
    wait_for "running state" status_is "$tmp/payload/state" running

    # A wake that has read the running status holds the lock while the harness
    # completes, so the supervisor cannot retire until it publishes.
    hold_state_lock "$tmp/payload/state"
    touch "$tmp/count.release"
    wait_for "cycle to finish" test -e "$tmp/count.finished"
    date -u +%Y-%m-%dT%H:%M:%SZ > "$tmp/payload/state/wake-request"
    # A real wake racing the terminal transition must also leave nothing behind.
    wake_supervisor "$tmp/payload/state" 2> "$tmp/wake-output" &
    wake_pid=$!
    CLEANUP_PIDS+=("$wake_pid")
    status_is "$tmp/payload/state" running || fail "supervisor retired while the state lock was held"
    release_state_lock "$tmp/payload/state"

    wait_for_exit "$pid" || fail "supervisor failed to complete"
    wait_for_exit "$wake_pid" || true
    assert_contains "$tmp/output" "openshell-agent: complete (done)"
    assert_contains "$tmp/payload/state/status.json" '"supervisor_state":"terminal"'
    [[ ! -e "$tmp/payload/state/wake-request" ]] || fail "retired supervisor left a wake request behind"
    if wake_supervisor "$tmp/payload/state" 2> "$tmp/wake-output"; then
        fail "wake succeeded after the supervisor retired"
    fi
    [[ ! -e "$tmp/payload/state/wake-request" ]] || fail "wake published after the supervisor retired"
    state_lock_is_free "$tmp/payload/state" || fail "state lock left behind"
    printf 'ok - retiring supervisor discards outstanding wake requests\n'
}

test_wake_refuses_without_running_watch_supervisor() {
    local tmp
    tmp="$(mktemp -d)"
    if wake_supervisor "$tmp/state" 2> "$tmp/wake-output"; then
        fail "wake succeeded without a supervisor"
    fi
    assert_contains "$tmp/wake-output" "no supervisor pid file"

    make_payload "$tmp/payload" 'printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"'
    run_supervisor "$tmp/payload" watch "$tmp/output"
    if wake_supervisor "$tmp/payload/state" 2> "$tmp/wake-output"; then
        fail "wake succeeded after the supervisor exited"
    fi
    assert_contains "$tmp/wake-output" "is not running"
    [[ ! -e "$tmp/payload/state/wake-request" ]] || fail "wake request left behind"
    printf 'ok - wake refuses without a running watch supervisor\n'
}

# Adapter for the lock tests: cycle 1 blocks until released and then reports
# the given status; later cycles complete.
lock_test_adapter() {
    printf '%s\n' '
state_file="${OPENSHELL_AGENT_TEST_STATE:?}"
count=0
if [[ -f "$state_file" ]]; then count="$(cat "$state_file")"; fi
count=$((count + 1))
printf "%s\n" "$count" > "$state_file"
if [[ "$count" -lt 2 ]]; then
'"$BLOCK_UNTIL_RELEASED"'
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"'"$1"'\",\"reason\":\"first\",\"next_poll_seconds\":600}"
else
    printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
fi
'
}

test_killed_lock_holder_does_not_block_wake() {
    local tmp pid holder_pid
    tmp="$(mktemp -d)"
    make_payload "$tmp/payload" "$(lock_test_adapter blocked)"
    touch "$tmp/count.release"

    start_watch_supervisor "$tmp/payload" "$tmp/output" "$tmp/count"
    pid=$!
    CLEANUP_PIDS+=("$pid")
    wait_for "sleeping state" status_is "$tmp/payload/state" sleeping

    # A wake killed at any point while holding the lock, including right after
    # taking it, must not leave a lock that blocks later wakes. A leftover
    # directory from the old mkdir-based lock must not block them either.
    mkdir "$tmp/payload/state/wake.lock"
    bash -c 'exec 9>>"$1"; flock -w 10 9; : > "$2"; exec sleep 30' _ \
        "$tmp/payload/state/state.lock" "$tmp/holder-ready" &
    holder_pid=$!
    CLEANUP_PIDS+=("$holder_pid")
    wait_for "lock holder" test -e "$tmp/holder-ready"
    kill -KILL "$holder_pid"
    wait "$holder_pid" 2>/dev/null || true

    STATE_LOCK_TIMEOUT_SECONDS=2 wake_supervisor "$tmp/payload/state" 2> "$tmp/wake-output" ||
        { cat "$tmp/wake-output" >&2; fail "wake blocked by a killed lock holder"; }
    wait_for_exit "$pid" || fail "supervisor failed after wake"
    assert_contains "$tmp/output" "starting watch cycle 2 with harness test (trigger: wake)"
    state_lock_is_free "$tmp/payload/state" || fail "state lock left behind"
    printf 'ok - killed lock holder does not block wake (%s)\n' "$LOCK_LABEL"
}

test_paused_wake_holds_off_terminal_transition() {
    local tmp pid
    tmp="$(mktemp -d)"
    make_payload "$tmp/payload" "$(lock_test_adapter complete)"

    STATE_LOCK_TIMEOUT_SECONDS=1 start_watch_supervisor "$tmp/payload" "$tmp/output" "$tmp/count"
    pid=$!
    CLEANUP_PIDS+=("$pid")
    wait_for "active cycle" test -e "$tmp/count.started"
    wait_for "running state" status_is "$tmp/payload/state" running

    # A wake paused after reading `running` keeps the lock for longer than the
    # supervisor's lock timeout while the harness reports complete.
    hold_state_lock "$tmp/payload/state"
    touch "$tmp/count.release"
    wait_for "lock timeout" output_has "$tmp/output" "still waiting for the state lock"
    status_is "$tmp/payload/state" running || fail "supervisor changed state without the lock"
    kill -0 "$pid" 2>/dev/null || fail "supervisor exited without the lock"
    # The paused wake resumes and publishes before it releases the lock.
    date -u +%Y-%m-%dT%H:%M:%SZ > "$tmp/payload/state/wake-request"
    release_state_lock "$tmp/payload/state"

    wait_for_exit "$pid" || fail "supervisor failed to complete"
    assert_contains "$tmp/output" "openshell-agent: complete (first)"
    assert_contains "$tmp/payload/state/status.json" '"supervisor_state":"terminal"'
    [[ ! -e "$tmp/payload/state/wake-request" ]] || fail "retired supervisor left a wake request behind"
    state_lock_is_free "$tmp/payload/state" || fail "state lock left behind"
    printf 'ok - paused wake holds off the terminal transition (%s)\n' "$LOCK_LABEL"
}

test_killed_supervisor_stops_cycle_helpers() {
    local tmp pid reader_pid
    tmp="$(mktemp -d)"
    make_payload "$tmp/payload" "$(lock_test_adapter waiting)"
    mkfifo "$tmp/fifo"

    # Every process that inherits the supervisor's output keeps the FIFO open,
    # so the reader sees EOF only once the adapter, heartbeat, and wake
    # watcher have all exited.
    cat "$tmp/fifo" > "$tmp/output" &
    reader_pid=$!
    CLEANUP_PIDS+=("$reader_pid")
    OPENSHELL_AGENT_HEARTBEAT_SECONDS=1 start_watch_supervisor "$tmp/payload" "$tmp/fifo" "$tmp/count"
    pid=$!
    CLEANUP_PIDS+=("$pid")
    wait_for "active cycle" test -e "$tmp/count.started"
    wait_for "running state" status_is "$tmp/payload/state" running
    wait_for "heartbeat" output_has "$tmp/output" "still running watch cycle 1"

    kill -KILL "$pid"
    wait "$pid" 2>/dev/null || true
    # A replacement supervisor owns the state directory, then a wake arrives.
    printf '%s\n' "$$" > "$tmp/payload/state/supervisor.pid"
    printf '%s\n' '{"schema_version":1,"cycle":7,"supervisor_state":"sleeping","run_mode":"watch"}' \
        > "$tmp/payload/state/status.json"
    cp "$tmp/payload/state/status.json" "$tmp/replacement-status.json"
    date -u +%Y-%m-%dT%H:%M:%SZ > "$tmp/payload/state/wake-request"
    touch "$tmp/count.release"

    for _ in $(seq 1 100); do
        kill -0 "$reader_pid" 2>/dev/null || break
        sleep 0.1
    done
    kill -0 "$reader_pid" 2>/dev/null && fail "cycle helpers outlived the killed supervisor"
    wait "$reader_pid" 2>/dev/null || true
    cmp -s "$tmp/payload/state/status.json" "$tmp/replacement-status.json" ||
        fail "orphaned wake watcher overwrote the replacement status"
    printf 'ok - killed supervisor stops its cycle helpers (%s)\n' "$LOCK_LABEL"
}

# A lock that cannot be taken at all (here `state.lock` is a directory) is an
# error, not contention: the supervisor exits with it before its first cycle
# instead of retrying forever, and wake reports it instead of a timeout.
test_state_lock_error_is_not_contention() {
    local tmp pid status=0
    tmp="$(mktemp -d)"
    CLEANUP_DIRS+=("$tmp")
    make_payload "$tmp/payload" '
touch "${OPENSHELL_AGENT_TEST_STATE:?}"
printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
'
    mkdir -p "$tmp/payload/state/state.lock"

    STATE_LOCK_TIMEOUT_SECONDS=1 start_watch_supervisor "$tmp/payload" "$tmp/output" "$tmp/started"
    pid=$!
    CLEANUP_PIDS+=("$pid")
    wait_for_exit "$pid" || status=$?
    [[ "$status" -ne 0 ]] || fail "supervisor succeeded without the state lock"
    assert_contains "$tmp/output" "cannot take the state lock"
    ! grep -Fq "still waiting for the state lock" "$tmp/output" || fail "lock error was retried as contention"
    [[ ! -e "$tmp/started" ]] || fail "cycle started without the state lock"
    [[ ! -e "$tmp/payload/state/supervisor.pid" ]] || fail "supervisor claimed the state directory without the lock"

    printf '%s\n' "$$" > "$tmp/payload/state/supervisor.pid"
    if STATE_LOCK_TIMEOUT_SECONDS=5 wake_supervisor "$tmp/payload/state" 2> "$tmp/wake-output"; then
        fail "wake succeeded without the state lock"
    fi
    assert_contains "$tmp/wake-output" "cannot take the supervisor state lock"
    ! grep -Fq "timed out" "$tmp/wake-output" || fail "wake reported a lock error as a timeout"
    [[ ! -e "$tmp/payload/state/wake-request" ]] || fail "wake published without the state lock"
    printf 'ok - state lock errors are not retried as contention (%s)\n' "$LOCK_LABEL"
}

# The state lock is a kernel lock on every path, so a wake excludes and is
# excluded by any flock(2) holder, and no reclaimable owner file exists that
# two racing wakes could both judge stale.
test_lock_is_kernel_managed_without_flock() {
    local tmp
    tmp="$(mktemp -d)"
    CLEANUP_DIRS+=("$tmp")
    mkdir -p "$tmp/state"
    # The test shell is not a supervisor, so a wake that gets the lock stops
    # at the liveness check without publishing.
    printf '%s\n' "$$" > "$tmp/state/supervisor.pid"

    hold_state_lock "$tmp/state"
    if STATE_LOCK_TIMEOUT_SECONDS=1 wake_supervisor "$tmp/state" 2> "$tmp/wake-output"; then
        fail "wake took a state lock held by another process"
    fi
    release_state_lock "$tmp/state"
    assert_contains "$tmp/wake-output" "timed out waiting for the supervisor state lock"

    if wake_supervisor "$tmp/state" 2> "$tmp/wake-output"; then
        fail "wake succeeded without a running supervisor"
    fi
    assert_contains "$tmp/wake-output" "is not running"
    [[ ! -e "$tmp/state/wake-request" ]] || fail "wake published without a running supervisor"
    [[ ! -e "$tmp/state/state.lock.owner" ]] || fail "wake used a reclaimable owner file"
    state_lock_is_free "$tmp/state" || fail "state lock left behind"
    printf 'ok - state lock is kernel managed (%s)\n' "$LOCK_LABEL"
}

# Images with neither flock nor python3 fail closed instead of using a lock
# that a stale-lock reclaim could break.
test_wake_fails_closed_without_kernel_lock() {
    local tmp pid status=0
    tmp="$(mktemp -d)"
    CLEANUP_DIRS+=("$tmp")
    mkdir -p "$tmp/state"
    printf '%s\n' "$$" > "$tmp/state/supervisor.pid"
    if wake_supervisor "$tmp/state" 2> "$tmp/wake-output"; then
        fail "wake succeeded without a kernel lock"
    fi
    assert_contains "$tmp/wake-output" "neither flock nor python3 is available"
    [[ ! -e "$tmp/state/wake-request" ]] || fail "wake published without a kernel lock"

    make_payload "$tmp/payload" '
touch "${OPENSHELL_AGENT_TEST_STATE:?}"
printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"
'
    start_watch_supervisor "$tmp/payload" "$tmp/output" "$tmp/started"
    pid=$!
    CLEANUP_PIDS+=("$pid")
    wait_for_exit "$pid" || status=$?
    [[ "$status" -ne 0 ]] || fail "supervisor ran without a kernel lock"
    assert_contains "$tmp/output" "neither flock nor python3 is available"
    [[ ! -e "$tmp/started" ]] || fail "cycle started without a kernel lock"
    printf 'ok - wake and supervisor fail closed without a kernel lock\n'
}

# An overlapping restart: the old supervisor still has a cycle in flight when
# a replacement claims the state directory and is woken. The old supervisor
# must neither consume the replacement's wake nor write its own state.
test_replacement_supervisor_owns_state_dir() {
    local tmp old_pid new_pid
    tmp="$(mktemp -d)"
    CLEANUP_DIRS+=("$tmp")
    make_payload "$tmp/old" '
state_file="${OPENSHELL_AGENT_TEST_STATE:?}"
'"$BLOCK_UNTIL_RELEASED"'
printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"old_supervisor\"}"
'
    make_payload "$tmp/new" "$(lock_test_adapter waiting)"
    touch "$tmp/new-count.release"

    start_watch_supervisor "$tmp/old" "$tmp/old-output" "$tmp/old-count" "$tmp/state"
    old_pid=$!
    CLEANUP_PIDS+=("$old_pid")
    wait_for "old supervisor cycle" test -e "$tmp/old-count.started"
    start_watch_supervisor "$tmp/new" "$tmp/new-output" "$tmp/new-count" "$tmp/state"
    new_pid=$!
    CLEANUP_PIDS+=("$new_pid")
    wait_for "replacement to sleep" output_has "$tmp/new-output" "sleeping 600s outside harness"

    wake_supervisor "$tmp/state" 2> "$tmp/wake-output" || fail "wake command failed"
    touch "$tmp/old-count.release"
    wait_for_exit "$old_pid" || fail "superseded supervisor failed"
    wait_for_exit "$new_pid" || fail "replacement supervisor failed after wake"

    assert_contains "$tmp/old-output" "was replaced by a newer supervisor"
    assert_contains "$tmp/new-output" "starting watch cycle 2 with harness test (trigger: wake)"
    ! grep -Fq old_supervisor "$tmp/state/history.jsonl" || fail "superseded supervisor wrote state"
    assert_contains "$tmp/state/status.json" '"supervisor_state":"terminal"'
    assert_contains "$tmp/state/status.json" '"reason":"done"'
    [[ "$(cat "$tmp/new-count")" -eq 2 ]] || fail "expected the replacement to run exactly two cycles"
    printf 'ok - replacement supervisor owns the state directory (%s)\n' "$LOCK_LABEL"
}

# A superseded supervisor that is sleeping exits at its next wake poll rather
# than lingering until its own schedule.
test_superseded_sleeping_supervisor_exits() {
    local tmp old_pid new_pid
    tmp="$(mktemp -d)"
    CLEANUP_DIRS+=("$tmp")
    make_payload "$tmp/old" "$(lock_test_adapter waiting)"
    touch "$tmp/old-count.release"
    make_payload "$tmp/new" "$(lock_test_adapter complete)"

    start_watch_supervisor "$tmp/old" "$tmp/old-output" "$tmp/old-count" "$tmp/state"
    old_pid=$!
    CLEANUP_PIDS+=("$old_pid")
    wait_for "old supervisor to sleep" output_has "$tmp/old-output" "sleeping 600s outside harness"
    start_watch_supervisor "$tmp/new" "$tmp/new-output" "$tmp/new-count" "$tmp/state"
    new_pid=$!
    CLEANUP_PIDS+=("$new_pid")
    wait_for "replacement cycle" test -e "$tmp/new-count.started"

    wait_for_exit "$old_pid" || fail "superseded supervisor failed"
    assert_contains "$tmp/old-output" "was replaced by a newer supervisor"
    status_is "$tmp/state" running || fail "superseded supervisor changed the replacement's state"
    touch "$tmp/new-count.release"
    wait_for_exit "$new_pid" || fail "replacement supervisor failed"
    assert_contains "$tmp/new-output" "openshell-agent: complete (first)"
    [[ "$(cat "$tmp/old-count")" -eq 1 ]] || fail "superseded supervisor ran another cycle"
    printf 'ok - superseded sleeping supervisor exits\n'
}

# Writes a flock(1) wrapper into $1 that pauses (bounded to about 10s) before
# the supervisor's second timed lock acquisition until $2/resume exists.
write_pausing_flock() {
    local dir="$1"
    local control="$2"
    local real_flock
    real_flock="$(command -v flock)"
    mkdir -p "$dir"
    cat > "$dir/flock" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "-w" ]]; then
    calls=0
    [[ -f "$control/calls" ]] && calls="\$(cat "$control/calls")"
    calls=\$((calls + 1))
    printf '%s\n' "\$calls" > "$control/calls"
    if [[ "\$calls" -eq 2 ]]; then
        touch "$control/paused"
        for _ in \$(seq 1 100); do [[ -e "$control/resume" ]] && break; sleep 0.1; done
    fi
fi
exec "$real_flock" "\$@"
EOF
    chmod +x "$dir/flock"
}

# A wake that runs after a supervisor claims the state directory must see
# that supervisor's own status, never no status or a previous supervisor's.
# The supervisor is paused just before its second state-lock acquisition,
# which follows its claim of the state directory.
test_wake_sees_claiming_supervisor_status() {
    local previous="$1"
    local tmp pid status=0
    tmp="$(mktemp -d)"
    CLEANUP_DIRS+=("$tmp")
    make_payload "$tmp/payload" 'printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\",\"reason\":\"done\"}"'
    write_pausing_flock "$tmp/bin" "$tmp"
    mkdir -p "$tmp/payload/state"
    if [[ "$previous" == "restart" ]]; then
        # A previous watch supervisor left its sleeping status behind.
        printf '%s\n' '{"schema_version":1,"cycle":3,"supervisor_state":"sleeping","run_mode":"watch"}' \
            > "$tmp/payload/state/status.json"
    fi

    (
        exec env PATH="$tmp/bin:$SUPERVISOR_PATH" \
            OPENSHELL_AGENT_HARNESS=test \
            OPENSHELL_AGENT_RUN_MODE=once \
            OPENSHELL_AGENT_HEARTBEAT_SECONDS=0 \
            OPENSHELL_AGENT_STATE_LOCK_TIMEOUT_SECONDS="$STATE_LOCK_TIMEOUT_SECONDS" \
            OPENSHELL_AGENT_STATE_DIR="$tmp/payload/state" \
            bash "$tmp/payload/runtime/supervisor.sh"
    ) > "$tmp/output" 2>&1 &
    pid=$!
    CLEANUP_PIDS+=("$pid")
    wait_for "supervisor to pause after its claim" test -e "$tmp/paused"
    [[ -s "$tmp/payload/state/supervisor.pid" ]] || { touch "$tmp/resume"; fail "supervisor paused before its claim"; }

    if wake_supervisor "$tmp/payload/state" 2> "$tmp/wake-output"; then
        status=1
    fi
    touch "$tmp/resume"
    [[ "$status" -eq 0 ]] || fail "wake succeeded against a once-mode supervisor ($previous)"
    assert_contains "$tmp/wake-output" "agent is in once mode"
    [[ ! -e "$tmp/payload/state/wake-request" ]] || fail "wake published to a once-mode supervisor ($previous)"
    wait_for_exit "$pid" || fail "once-mode supervisor failed"
    printf 'ok - wake sees the claiming supervisor status (%s)\n' "$previous"
}

# Writes a mktemp(1) wrapper into $1 that, while $2/fail-status-write exists,
# returns a status snapshot temporary file whose writes fail with ENOSPC.
write_failing_status_mktemp() {
    local dir="$1"
    local control="$2"
    local real_mktemp
    real_mktemp="$(command -v mktemp)"
    mkdir -p "$dir"
    cat > "$dir/mktemp" <<EOF
#!/usr/bin/env bash
if [[ -e "$control/fail-status-write" ]] && [[ "\${1:-}" == */.status.XXXXXX ]]; then
    path="\$("$real_mktemp" "\$1")" || exit 1
    rm -f "\$path"
    ln -s /dev/full "\$path" || exit 1
    attempts=0
    [[ -f "$control/attempts" ]] && attempts="\$(cat "$control/attempts")"
    printf '%s\n' "\$((attempts + 1))" > "$control/attempts"
    printf '%s\n' "\$path"
    exit 0
fi
exec "$real_mktemp" "\$@"
EOF
    chmod +x "$dir/mktemp"
}

status_write_attempts_at_least() {
    [[ "$(cat "$1/attempts" 2>/dev/null || printf 0)" -ge "$2" ]]
}

# A failed status refresh during an active cycle (for example a full state
# filesystem) must leave the valid status in place, remove its temporary
# file, and be retried while the cycle is still running.
test_failed_wake_status_refresh_is_retried() {
    local tmp pid
    tmp="$(mktemp -d)"
    CLEANUP_DIRS+=("$tmp")
    make_payload "$tmp/payload" "$(lock_test_adapter waiting)"
    write_failing_status_mktemp "$tmp/bin" "$tmp"

    SUPERVISOR_PATH="$tmp/bin:$SUPERVISOR_PATH" \
        start_watch_supervisor "$tmp/payload" "$tmp/output" "$tmp/count"
    pid=$!
    CLEANUP_PIDS+=("$pid")
    wait_for "active cycle" test -e "$tmp/count.started"
    wait_for "running state" status_is "$tmp/payload/state" running
    touch "$tmp/fail-status-write"
    wake_supervisor "$tmp/payload/state" 2> "$tmp/wake-output" || fail "wake command failed"

    # A second attempt means the first one has finished and failed.
    wait_for "status refresh retry" status_write_attempts_at_least "$tmp" 2
    [[ -f "$tmp/payload/state/status.json" ]] && [[ ! -L "$tmp/payload/state/status.json" ]] ||
        { touch "$tmp/count.release"; fail "failed status refresh replaced status.json"; }
    assert_contains "$tmp/payload/state/status.json" '"supervisor_state":"running"'
    assert_contains "$tmp/payload/state/status.json" '"wake_pending":false'

    rm -f "$tmp/fail-status-write"
    wait_for "running status with pending wake" status_has "$tmp/payload/state" '"wake_pending":true'
    [[ ! -e "$tmp/count.finished" ]] || fail "cycle finished before the status refresh was retried"
    compgen -G "$tmp/payload/state/.status.*" >/dev/null && fail "failed status refresh left a temporary file"

    touch "$tmp/count.release"
    wait_for_exit "$pid" || fail "supervisor failed after wake"
    assert_contains "$tmp/output" "starting watch cycle 2 with harness test (trigger: wake)"
    printf 'ok - failed wake status refresh is retried (%s)\n' "$LOCK_LABEL"
}

cycle_output_with_token() {
    grep -Fls "$1" /tmp/openshell-agent-cycle.* 2>/dev/null
}

cycle_output_exists() {
    cycle_output_with_token "$1" >/dev/null
}

# A supervisor superseded while its adapter runs exits at its next state
# transition without leaving the cycle output file behind, whether the
# adapter printed no result or a malformed one.
test_superseded_supervisor_removes_cycle_output() {
    local label="$1"
    local result="$2"
    local tmp old_pid new_pid token
    tmp="$(mktemp -d)"
    CLEANUP_DIRS+=("$tmp")
    token="cycle-output-token-$$-$RANDOM$RANDOM"
    make_payload "$tmp/old" '
state_file="${OPENSHELL_AGENT_TEST_STATE:?}"
printf "%s\n" "'"$token"'"
'"$BLOCK_UNTIL_RELEASED"'
'"$result"'
'
    make_payload "$tmp/new" "$(lock_test_adapter complete)"

    start_watch_supervisor "$tmp/old" "$tmp/old-output" "$tmp/old-count" "$tmp/state"
    old_pid=$!
    CLEANUP_PIDS+=("$old_pid")
    wait_for "old supervisor cycle" test -e "$tmp/old-count.started"
    wait_for "old cycle output" cycle_output_exists "$token"
    start_watch_supervisor "$tmp/new" "$tmp/new-output" "$tmp/new-count" "$tmp/state"
    new_pid=$!
    CLEANUP_PIDS+=("$new_pid")
    wait_for "replacement cycle" test -e "$tmp/new-count.started"

    touch "$tmp/old-count.release"
    wait_for_exit "$old_pid" || fail "superseded supervisor failed"
    assert_contains "$tmp/old-output" "was replaced by a newer supervisor"
    if cycle_output_exists "$token"; then
        rm -f $(cycle_output_with_token "$token")
        touch "$tmp/new-count.release"
        fail "superseded supervisor left its cycle output behind"
    fi
    touch "$tmp/new-count.release"
    wait_for_exit "$new_pid" || fail "replacement supervisor failed"
    printf 'ok - superseded supervisor removes its cycle output (%s)\n' "$label"
}

# Builds a PATH directory that mirrors PATH without the named commands.
path_without() {
    local dir="$1"
    shift
    local entry tool name hidden skip
    local -a entries
    mkdir -p "$dir"
    IFS=: read -ra entries <<< "$PATH"
    for entry in "${entries[@]}"; do
        [[ -d "$entry" ]] || continue
        for tool in "$entry"/*; do
            name="${tool##*/}"
            [[ -x "$tool" ]] && [[ ! -e "$dir/$name" ]] || continue
            skip=false
            for hidden in "$@"; do
                [[ "$name" == "$hidden" ]] && skip=true
            done
            [[ "$skip" == "true" ]] || ln -s "$tool" "$dir/$name"
        done
    done
    printf '%s\n' "$dir"
}

run_lock_and_watch_tests() {
    test_wake_during_cycle_refreshes_running_status
    test_killed_lock_holder_does_not_block_wake
    test_paused_wake_holds_off_terminal_transition
    test_killed_supervisor_stops_cycle_helpers
    test_failed_wake_status_refresh_is_retried
}

# Repeats the lock and watcher tests on the Python JSON path (no jq) and on
# the symlink lock path (no flock), as on images without those tools.
test_wake_fallback_paths() {
    local tmp
    tmp="$(mktemp -d)"
    CLEANUP_DIRS+=("$tmp")

    printf '# without jq\n'
    SUPERVISOR_PATH="$(path_without "$tmp/no-jq" jq)"
    run_lock_and_watch_tests
    test_wake_sees_claiming_supervisor_status fresh
    test_wake_sees_claiming_supervisor_status restart

    printf '# without jq or flock\n'
    SUPERVISOR_PATH="$(path_without "$tmp/no-jq-flock" jq flock)"
    LOCK_LABEL="python fcntl"
    run_lock_and_watch_tests
    test_retiring_supervisor_discards_wake_request

    test_state_lock_error_is_not_contention
    test_lock_is_kernel_managed_without_flock
    test_replacement_supervisor_owns_state_dir

    printf '# without flock or python3\n'
    SUPERVISOR_PATH="$(path_without "$tmp/no-flock-python" flock python3)"
    test_wake_fails_closed_without_kernel_lock

    SUPERVISOR_PATH="$PATH"
    LOCK_LABEL=flock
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
test_wake_ends_sleep_and_starts_next_cycle
test_wake_during_cycle_runs_one_more_cycle
test_wake_refuses_without_running_watch_supervisor
test_wake_during_cycle_refreshes_running_status
test_wakes_before_cycle_start_coalesce
test_retiring_supervisor_discards_wake_request
test_killed_lock_holder_does_not_block_wake
test_paused_wake_holds_off_terminal_transition
test_killed_supervisor_stops_cycle_helpers
test_state_lock_error_is_not_contention
test_lock_is_kernel_managed_without_flock
test_replacement_supervisor_owns_state_dir
test_superseded_sleeping_supervisor_exits
test_wake_sees_claiming_supervisor_status fresh
test_wake_sees_claiming_supervisor_status restart
test_failed_wake_status_refresh_is_retried
test_superseded_supervisor_removes_cycle_output "no result" ':'
test_superseded_supervisor_removes_cycle_output "malformed result" 'printf "%s\n" "OPENSHELL_AGENT_RESULT {\"status\":\"complete\""'
test_wake_fallback_paths
