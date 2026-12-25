#!/usr/bin/env bash
# Test: example hooks key tasks by the native id from the TaskCreate result, so
# a TaskCreate that a hook blocked does not shift later ids (#59). Also: an
# async launch is not a report and a deleted blocker releases (#60).
# Deterministic, no LLM.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HOOKS="$REPO_ROOT/hooks/examples"
WORK=$(mktemp -d)
FAILED=0
# shellcheck disable=SC2064
trap "rm -rf '$WORK'" EXIT
export SUPERPOWERS_USERGATE_TRACE_LOG="$WORK/trace.log"

echo "=== Test: example hooks task ids ==="
echo ""

use() { # $1=tool_use id $2=tool $3=input JSON
    jq -nc --arg i "$1" --arg n "$2" --argjson inp "$3" \
        '{type:"assistant",message:{content:[{type:"tool_use",id:$i,name:$n,input:$inp}]}}'
}
result() { # $1=tool_use id $2=text $3=string|list $4=is_error
    jq -nc --arg i "$1" --arg t "$2" --arg f "${3:-string}" --argjson e "${4:-false}" \
        '{type:"user",message:{content:[{type:"tool_result",tool_use_id:$i,is_error:$e,
          content:(if $f == "list" then [{type:"text",text:$t}] else $t end)}]}}'
}
text() { jq -nc --arg t "$1" '{type:"assistant",message:{content:[{type:"text",text:$t}]}}'; }
create() { # $1=tool_use id $2=subject $3=description
    use "$1" TaskCreate "$(jq -nc --arg s "$2" --arg d "$3" '{subject:$s,description:$d}')"
}
update() { use "$1" TaskUpdate "$2"; }
fence() { printf '**Goal:** x.\n\n```json:metadata\n%s\n```' "$1"; }

# Task #N with a successful result, unless the form is "none" (legacy fixture).
task() { # $1=form $2=N $3=subject $4=description
    create "c$2" "$3" "$4"
    [[ "$1" == none ]] || result "c$2" "Task #$2 created successfully: $3" "$1"
}
draft() { # $1=form $2=tool_use id $3=error text
    create "$2" "rejected draft" "first try, no modelTier"
    result "$2" "${3:-PreToolUse:TaskCreate hook error: PLAN TASK MISSING MODEL TIER}" "$1" true
}
# Blocked drafts, placed by MODE at one of three slots in a scenario.
MODE=none
gap() { # $1=form $2=slot
    case "$MODE:$2" in
        front:front|between:mid) draft "$1" b1 ;;
        double:front) draft "$1" b1; draft "$1" b2 ;;
        quoting:end) draft "$1" b1 'hook error: the draft says "Task #2 created successfully"' ;;
    esac
}

# Two good tasks; the one under test is #2.
pair() { # $1=form $2=subject of #2 $3=description of #2
    gap "$1" front
    task "$1" 1 "Task 1: warmup" "x"
    gap "$1" mid
    task "$1" 2 "$2" "$3"
    gap "$1" end
}

# Scenarios. Each takes the result form and prints a transcript body.
gate_open() {
    pair "$1" "Task 2: UI check" "$(fence '{"userGate":true,"acceptanceCriteria":["user saw it"]}')"
    update u1 '{"taskId":"2","status":"in_progress"}'
}
gate_closed() {
    gate_open "$1"
    update u2 '{"taskId":"2","status":"completed"}'
    text "plan complete"
}
dispatch() {
    pair "$1" "Task 2: measure" "$(fence '{"model":"haiku"}')"
    update u1 '{"taskId":"2","status":"in_progress"}'
}
abcompare() {
    pair "$1" "Task 2: A/B perf" "$(fence '{"requireABCompare":true}')"
    update u1 '{"taskId":"2","status":"in_progress"}'
}
blockedby() {
    pair "$1" "Task 2: build" "y"
    update u1 '{"taskId":"2","addBlockedBy":["1"]}'
}

# Runs a hook; sets DECISION to "<exit> <stderr>". HOME is isolated so a real
# ~/.claude/tasks on the machine cannot leak into the task-store reading.
decide() { # $1=hook file $2=payload JSON without transcript_path $3=transcript
    local rc
    mkdir -p "$WORK/home"
    jq -c --arg p "$3" '. + {transcript_path:$p}' <<<"$2" \
        | env HOME="$WORK/home" bash "$HOOKS/$1" >/dev/null 2>"$WORK/stderr"
    rc=$?
    DECISION="$rc $(cat "$WORK/stderr")"
}

check() { # $1=label $2=expected exit
    if [[ "${DECISION%% *}" == "$2" ]]; then
        echo "  [PASS] $1"
    else
        echo "  [FAIL] $1 (want exit $2, got: $(head -1 <<<"$DECISION"))"
        FAILED=1
    fi
}

same() { # $1=hook $2=payload $3=scenario $4=expected exit
    local form mode clean
    for form in string list; do
        MODE=none; "$3" "$form" > "$WORK/clean.jsonl"
        decide "$1" "$2" "$WORK/clean.jsonl"; clean="$DECISION"
        check "$1 $3 ($form content)" "$4"
        for mode in front double between quoting; do
            MODE=$mode; "$3" "$form" > "$WORK/blocked.jsonl"
            decide "$1" "$2" "$WORK/blocked.jsonl"
            if [[ "$DECISION" == "$clean" ]]; then
                echo "  [PASS] $1 $3 ($form, blocked $mode): same decision"
            else
                echo "  [FAIL] $1 $3 ($form, blocked $mode): changed (got: $(head -1 <<<"$DECISION"))"
                FAILED=1
            fi
        done
    done
    MODE=none; "$3" none > "$WORK/legacy.jsonl"
    decide "$1" "$2" "$WORK/legacy.jsonl"
    check "$1 $3 (no results, legacy 1..N)" "$4"
}

# Groups of cases run in parallel to stay well under the runner's time limit,
# each in its own WORK dir. Output is replayed in start order.
PIDS=()
job() { # $@=function and arguments
    local dir="$WORK/job${#PIDS[@]}"
    mkdir "$dir"
    ( WORK="$dir"; "$@"; exit "$FAILED" ) >"$dir/out" 2>&1 &
    PIDS+=($!)
}

CLOSE='{"tool_name":"TaskUpdate","tool_input":{"taskId":"2","status":"completed"}'
job same post-task-complete-revalidate.sh "$CLOSE,\"hook_event_name\":\"PreToolUse\"}"  gate_open 2
job same post-task-complete-revalidate.sh "$CLOSE,\"hook_event_name\":\"PostToolUse\"}" gate_open 2
job same stop-revalidate-user-gates.sh '{}' gate_closed 2
job same pre-agent-task-dispatch-validate.sh '{"tool_name":"Agent","tool_input":{"model":"opus","prompt":"go"}}' dispatch 2
job same post-agent-return-validate.sh '{"tool_name":"Agent","tool_response":"Looks great!"}' abcompare 2
job same pre-task-blockedby-enforce.sh '{"tool_name":"TaskUpdate","tool_input":{"taskId":"2","status":"in_progress"}}' blockedby 2

# --- async launches and deleted blockers (#60) ---

agent() { # $1=label $2=expected exit $3=tool_response JSON
    decide post-agent-return-validate.sh \
        "$(jq -nc --argjson r "$3" '{tool_name:"Agent",tool_input:{},tool_response:$r}')" "$WORK/ab.jsonl"
    check "$1" "$2"
}
launch() { jq -nc --arg p "$1" '{status:"async_launched",agentId:"a1",prompt:$p}'; }
report() { # $1=prompt $2=report text
    jq -nc --arg p "$1" --arg t "$2" '{status:"completed",prompt:$p,content:[{type:"text",text:$t}]}'
}
report_cases() {
abcompare string > "$WORK/ab.jsonl"
agent "launch without evidence words is not a report" 0 "$(launch 'Run the perf comparison')"
agent "launch with evidence words is not a report"    0 "$(launch 'Measure baseline vs new')"
agent "report missing axes, words only in prompt"     2 "$(report 'Measure baseline vs new' 'Looks great!')"
agent "report covering both axes"                     0 "$(report 'go' 'baseline 8s, new 5s')"
agent "block-list report covering both axes"          0 '[{"type":"text","text":"baseline 8s, new 5s"}]'
agent "completed report with no text"                 2 '{"status":"completed","prompt":"baseline vs new","content":[]}'
}
job report_cases

blocker() { # $1=label $2=expected exit $3=blocker status, empty = id not in transcript
    {
        [[ -z "$3" ]] || task string 1 "Task 1: spike" "x"
        task string 2 "Task 2: build" "y"
        update u1 '{"taskId":"2","addBlockedBy":["1"]}'
        [[ -z "$3" ]] || update u2 "{\"taskId\":\"1\",\"status\":\"$3\"}"
    } > "$WORK/blocker.jsonl"
    decide pre-task-blockedby-enforce.sh \
        '{"tool_name":"TaskUpdate","tool_input":{"taskId":"2","status":"in_progress"}}' "$WORK/blocker.jsonl"
    check "$1" "$2"
}
blocker_cases() {
blocker "deleted blocker releases"               0 deleted
blocker "pending blocker blocks"                 2 pending
if [[ "$DECISION" == *"status=deleted"* && "$DECISION" != *cancelled* ]]; then
    echo "  [PASS] block message suggests status=deleted, not cancelled"
else
    echo "  [FAIL] block message suggests status=deleted, not cancelled"
    FAILED=1
fi
blocker "in_progress blocker blocks"             2 in_progress
blocker "blocker id not in transcript blocks"    2 ""
}
job blocker_cases

# Only a completed (or status-less) response is a report.
status_cases() {
abcompare string > "$WORK/ab.jsonl"
for status in remote_launched teammate_spawned; do
    agent "$status is not a report" 0 "{\"status\":\"$status\",\"prompt\":\"go\"}"
done
agent "object without status is judged" 2 '{"content":[{"type":"text","text":"Looks great!"}]}'

# Auto mode: the report went through SubagentHandback, content holds only a note.
note='This agent'\''s report was delivered to you as a message from "a1b2c3" (its SubagentHandback call)'
tail='Read it there; it is not repeated here.'
flagged="$note, under a SECURITY WARNING from auto mode $(jq -nr '"\u2014"') the warning above the report says why. $tail"
agent "hand-back note passes"                 0 "$(report go "$note. $tail")"
agent "flagged hand-back note passes"         0 "$(report go "$flagged")"
agent "note plus other text is still judged"  2 "$(report go "$note. $tail Looks great!")"
agent "report that quotes the note is judged" 2 "$(report go "I saw: $note. $tail")"
}
job status_cases

# A TaskUpdate whose result is an error did not happen.
failed_update() { # $1=label $2=expected exit $3=first update or empty $4=rejected update
    {
        task string 1 "Task 1: spike" "x"
        task string 2 "Task 2: build" "y"
        [[ -z "$3" ]] || { update u1 "$3"; result u1 "Updated task" string; }
        update u2 "$4"
        result u2 "PreToolUse:TaskUpdate hook error: BLOCKED" string true
    } > "$WORK/blocker.jsonl"
    decide pre-task-blockedby-enforce.sh \
        '{"tool_name":"TaskUpdate","tool_input":{"taskId":"2","status":"in_progress"}}' "$WORK/blocker.jsonl"
    check "$1" "$2"
}
update_cases() {
LINK='{"taskId":"2","addBlockedBy":["1"]}'
failed_update "rejected completed does not release"  2 "$LINK" '{"taskId":"1","status":"completed"}'
failed_update "rejected deleted does not release"    2 "$LINK" '{"taskId":"1","status":"deleted"}'
failed_update "rejected unlink does not release"     2 "$LINK" '{"taskId":"2","blockedBy":[]}'
failed_update "rejected link does not block"         0 ""      "$LINK"

blocker "block message keeps user gates" 2 pending
if [[ "$DECISION" == *"user gate is never deleted"* && "$DECISION" == *"ask the user instead"* ]]; then
    echo "  [PASS] block message: a user gate is never deleted"
else
    echo "  [FAIL] block message: a user gate is never deleted"
    FAILED=1
fi

{
    task string 1 "Task 1: plain" "x"
    update u1 '{"taskId":"1","status":"in_progress"}'
} > "$WORK/silent.jsonl"
decide post-task-complete-revalidate.sh \
    '{"hook_event_name":"PostToolUse","tool_name":"TaskUpdate","tool_input":{"taskId":"1","status":"completed"}}' "$WORK/silent.jsonl"
check "silent close still flagged" 2
if [[ "$DECISION" == *"status=deleted"* && "$DECISION" != *cancelled* ]]; then
    echo "  [PASS] silent-close message suggests status=deleted"
else
    echo "  [FAIL] silent-close message suggests status=deleted"
    FAILED=1
fi
}
job update_cases

# --- task store: the transcript lags, store files are current ---

store_dispatch_cases() {
    local sid="deadbeef12345678"
    local dir="$WORK/tasks/session-deadbeef"
    mkdir -p "$dir"
    export SUPERPOWERS_TASKS_DIR="$WORK/tasks"

    # Case 1: transcript without any task, store has a pinned task in progress.
    text "just chatting" > "$WORK/store1.jsonl"
    cat > "$dir/3.json" <<'EOF'
{"id":"3","subject":"Store pinned task","description":"**Goal:** x.\n\n```json:metadata\n{\"model\":\"haiku\"}\n```","status":"in_progress","blocks":[],"blockedBy":[]}
EOF
    decide pre-agent-task-dispatch-validate.sh \
        "{\"tool_name\":\"Agent\",\"tool_input\":{\"model\":\"opus\",\"prompt\":\"go\"},\"session_id\":\"$sid\"}" "$WORK/store1.jsonl"
    check "store task unseen by transcript, opus vs pin haiku → block" 2
    decide pre-agent-task-dispatch-validate.sh \
        "{\"tool_name\":\"Agent\",\"tool_input\":{\"model\":\"haiku\",\"prompt\":\"go\"},\"session_id\":\"$sid\"}" "$WORK/store1.jsonl"
    check "store task, haiku matches pin → allow" 0

    # Case 3: transcript's pinned task completed in the store, another store
    # task (newest) is in progress with a different pin.
    dispatch string > "$WORK/store3.jsonl"
    cat > "$dir/2.json" <<'EOF'
{"id":"2","subject":"Task 2: measure","description":"x","status":"completed","blocks":[],"blockedBy":[]}
EOF
    cat > "$dir/3.json" <<'EOF'
{"id":"3","subject":"Store opus task","description":"**Goal:** x.\n\n```json:metadata\n{\"model\":\"opus\"}\n```","status":"in_progress","blocks":[],"blockedBy":[]}
EOF
    decide pre-agent-task-dispatch-validate.sh \
        "{\"tool_name\":\"Agent\",\"tool_input\":{\"model\":\"opus\",\"prompt\":\"go\"},\"session_id\":\"$sid\"}" "$WORK/store3.jsonl"
    check "store supersedes transcript pin: opus task in progress, opus → allow" 0
    rm -f "$dir/2.json" "$dir/3.json"

    # Case 5: transcript shows a pinned task in progress, store folder absent
    # (HOME is isolated, so the default store path does not exist either).
    decide pre-agent-task-dispatch-validate.sh \
        "{\"tool_name\":\"Agent\",\"tool_input\":{\"model\":\"opus\",\"prompt\":\"go\"},\"session_id\":\"$sid\"}" "$WORK/store3.jsonl"
    check "no store folder → transcript rules, opus vs pin haiku → block" 2
}
job store_dispatch_cases

# --- text-mode transcript reads: one bad byte must not switch a hook off ---

decide_c() { # like decide, but as a native-Windows-locale stand-in
    local rc
    mkdir -p "$WORK/home"
    jq -c --arg p "$3" '. + {transcript_path:$p}' <<<"$2" \
        | env HOME="$WORK/home" PYTHONUTF8=0 LC_ALL=C bash "$HOOKS/$1" >/dev/null 2>"$WORK/stderr"
    rc=$?
    DECISION="$rc $(cat "$WORK/stderr")"
}

corrupt_cases() {
    local report_payload
    report_payload=$(jq -nc --arg p 'Measure baseline vs new' --arg t 'Looks great!' \
        '{tool_name:"Agent",tool_input:{},tool_response:{status:"completed",prompt:$p,content:[{type:"text",text:$t}]}}')

    # $1=label $2=hook $3=payload $4=transcript $5=expected(blocking) exit
    corrupt() {
        decide "$2" "$3" "$4"; check "$1 (clean transcript)" "$5"
        { printf '\xff\xfe corrupt line\n'; cat "$4"; } > "$WORK/corrupt.jsonl"
        decide "$2" "$3" "$WORK/corrupt.jsonl"; check "$1 (raw bad bytes first)" "$5"
        { printf 'curly \xe2\x80\x99 quote line\n'; cat "$4"; } > "$WORK/curly.jsonl"
        decide_c "$2" "$3" "$WORK/curly.jsonl"; check "$1 (curly quote, LC_ALL=C)" "$5"
    }

    CLOSE_PRE='{"tool_name":"TaskUpdate","tool_input":{"taskId":"2","status":"completed"},"hook_event_name":"PreToolUse"}'
    gate_open string > "$WORK/c1.jsonl"
    corrupt "post-task-complete-revalidate blocks" post-task-complete-revalidate.sh "$CLOSE_PRE" "$WORK/c1.jsonl" 2

    gate_closed string > "$WORK/c2.jsonl"
    corrupt "stop-revalidate-user-gates blocks" stop-revalidate-user-gates.sh '{}' "$WORK/c2.jsonl" 2

    dispatch string > "$WORK/c3.jsonl"
    corrupt "pre-agent-task-dispatch-validate blocks" pre-agent-task-dispatch-validate.sh \
        '{"tool_name":"Agent","tool_input":{"model":"opus","prompt":"go"}}' "$WORK/c3.jsonl" 2

    abcompare string > "$WORK/c4.jsonl"
    corrupt "post-agent-return-validate blocks" post-agent-return-validate.sh "$report_payload" "$WORK/c4.jsonl" 2

    { task string 1 "Task 1: spike" "x"; task string 2 "Task 2: build" "y";
      update u1 '{"taskId":"2","addBlockedBy":["1"]}'; update u2 '{"taskId":"1","status":"pending"}'; } > "$WORK/c5.jsonl"
    corrupt "pre-task-blockedby-enforce blocks" pre-task-blockedby-enforce.sh \
        '{"tool_name":"TaskUpdate","tool_input":{"taskId":"2","status":"in_progress"}}' "$WORK/c5.jsonl" 2

    text 'We should stop now: the context is full.' > "$WORK/c6.jsonl"
    corrupt "stop-deflection-guard blocks" stop-deflection-guard.sh '{}' "$WORK/c6.jsonl" 2
}
job corrupt_cases

# --- task store: a blocker completed in the same message is invisible in the
# transcript; the store file is the truth for status/blockedBy ---

store_blockedby_cases() {
    local sid="deadbeef12345678"
    local dir="$WORK/tasks/session-deadbeef"
    mkdir -p "$dir"
    export SUPERPOWERS_TASKS_DIR="$WORK/tasks"
    PAYLOAD='{"tool_name":"TaskUpdate","tool_input":{"taskId":"2","status":"in_progress"},"session_id":"deadbeef12345678"}'

    # Transcript: task 1 in progress, task 2 blocked by 1.
    { task string 1 "Task 1: spike" "x"; task string 2 "Task 2: build" "y";
      update u1 '{"taskId":"2","addBlockedBy":["1"]}'; update u2 '{"taskId":"1","status":"in_progress"}'; } > "$WORK/bb.jsonl"

    decide pre-task-blockedby-enforce.sh "$PAYLOAD" "$WORK/bb.jsonl"
    check "case 3: no store → transcript rules, pending blocker blocks" 2
    rm -rf "$WORK/tasks"

    mkdir -p "$dir"
    echo 'not json at all {{{' > "$dir/broken.json"
    decide pre-task-blockedby-enforce.sh "$PAYLOAD" "$WORK/bb.jsonl"
    check "case 5: broken store file → no error, transcript rules, blocks" 2
    rm -f "$dir/broken.json"

    printf '%s\n' '{"id":"1","subject":"Task 1: spike","status":"in_progress","blocks":[],"blockedBy":[]}' > "$dir/1.json"
    decide pre-task-blockedby-enforce.sh "$PAYLOAD" "$WORK/bb.jsonl"
    check "case 2: store says blocker still in progress → block" 2

    printf '%s\n' '{"id":"1","subject":"Task 1: spike","status":"completed","blocks":[],"blockedBy":[]}' > "$dir/1.json"
    decide pre-task-blockedby-enforce.sh "$PAYLOAD" "$WORK/bb.jsonl"
    check "case 1: store says blocker completed → allow" 0

    # Case 4: transcript knows no blocker; the store declares it.
    { task string 1 "Task 1: spike" "x"; task string 2 "Task 2: build" "y"; } > "$WORK/bb2.jsonl"
    printf '%s\n' '{"id":"1","subject":"Task 1: spike","status":"pending","blocks":[],"blockedBy":[]}' > "$dir/1.json"
    printf '%s\n' '{"id":"2","subject":"Task 2: build","status":"pending","blocks":[],"blockedBy":["1"]}' > "$dir/2.json"
    decide pre-task-blockedby-enforce.sh "$PAYLOAD" "$WORK/bb2.jsonl"
    check "case 4: store-only blockedBy, blocker pending → block" 2
}
job store_blockedby_cases

for i in "${!PIDS[@]}"; do
    wait "${PIDS[$i]}" || FAILED=1
    cat "$WORK/job$i/out"
done

echo ""
if [[ "$FAILED" -ne 0 ]]; then
    echo "=== FAILED ==="
    exit 1
fi
echo "=== All tests passed ==="
