#!/usr/bin/env bash
# Test: example hooks key tasks by the native id from the TaskCreate result, so
# a TaskCreate that a hook blocked does not shift later ids (#59).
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

# Runs a hook; sets DECISION to "<exit> <stderr>".
decide() { # $1=hook file $2=payload JSON without transcript_path $3=transcript
    local rc
    jq -c --arg p "$3" '. + {transcript_path:$p}' <<<"$2" \
        | bash "$HOOKS/$1" >/dev/null 2>"$WORK/stderr"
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

CLOSE='{"tool_name":"TaskUpdate","tool_input":{"taskId":"2","status":"completed"}'
same post-task-complete-revalidate.sh "$CLOSE,\"hook_event_name\":\"PreToolUse\"}"  gate_open 2
same post-task-complete-revalidate.sh "$CLOSE,\"hook_event_name\":\"PostToolUse\"}" gate_open 2
same stop-revalidate-user-gates.sh '{}' gate_closed 2
same pre-agent-task-dispatch-validate.sh '{"tool_name":"Agent","tool_input":{"model":"opus","prompt":"go"}}' dispatch 2
same post-agent-return-validate.sh '{"tool_name":"Agent","tool_response":"Looks great!"}' abcompare 2
same pre-task-blockedby-enforce.sh '{"tool_name":"TaskUpdate","tool_input":{"taskId":"2","status":"in_progress"}}' blockedby 2

echo ""
if [[ "$FAILED" -ne 0 ]]; then
    echo "=== FAILED ==="
    exit 1
fi
echo "=== All tests passed ==="
