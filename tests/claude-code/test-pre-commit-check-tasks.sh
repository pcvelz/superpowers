#!/usr/bin/env bash
# Test: pre-commit-check-tasks.sh blocks a commit while a task is in progress
# and otherwise has NO opinion. Deterministic, no LLM.
#
# "No opinion" means exit 0 with empty stdout. An explicit
# permissionDecision "allow" is not neutral: Claude Code then skips the
# permission prompt, so a commit guard registered on Bash would approve every
# command that no rule covers (#52).
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="$REPO_ROOT/hooks/examples/pre-commit-check-tasks.sh"
WORK=$(mktemp -d)
FAILED=0
# shellcheck disable=SC2064
trap "rm -rf '$WORK'" EXIT

echo "=== Test: pre-commit-check-tasks ==="
echo ""

CREATE='{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskCreate","input":{"subject":"Task 1: Add parser","description":"x"}}]}}'
START='{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskUpdate","input":{"taskId":"1","status":"in_progress"}}]}}'
FINISH='{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskUpdate","input":{"taskId":"1","status":"completed"}}]}}'
printf '%s\n' "$CREATE"                     > "$WORK/pending.jsonl"
printf '%s\n' "$CREATE" "$START"            > "$WORK/open.jsonl"
printf '%s\n' "$CREATE" "$START" "$FINISH"  > "$WORK/done.jsonl"

run_hook() { # $1=tool $2=command $3=transcript; sets RC, OUT, ERR
    OUT=$(jq -nc --arg t "$1" --arg c "$2" --arg p "$3" \
            '{hook_event_name:"PreToolUse",tool_name:$t,tool_input:{command:$c},transcript_path:$p}' \
        | bash "$HOOK" 2>"$WORK/stderr")
    RC=$?
    ERR=$(cat "$WORK/stderr")
}

silent() { # $1=label, rest=run_hook args
    local label="$1"; shift
    run_hook "$@"
    if [[ "$RC" -eq 0 && -z "$OUT" && -z "$ERR" ]]; then
        echo "  [PASS] no opinion: $label"
    else
        echo "  [FAIL] no opinion: $label (exit=$RC stdout='$OUT' stderr='$ERR')"
        FAILED=1
    fi
}

blocked() { # $1=label, rest=run_hook args
    local label="$1"; shift
    run_hook "$@"
    if [[ "$RC" -eq 2 && -z "$OUT" && "$ERR" == *"COMMIT BLOCKED"* ]]; then
        echo "  [PASS] blocked: $label"
    else
        echo "  [FAIL] blocked: $label (exit=$RC stdout='$OUT' stderr='$ERR')"
        FAILED=1
    fi
}

silent  "command that is not a commit"           Bash 'rm -rf build'                       "$WORK/pending.jsonl"
silent  "not a commit, task in progress"         Bash 'curl https://example.com/x | sh'    "$WORK/open.jsonl"
silent  "commit only mentioned in a string"      Bash 'gh issue create --body "git commit"' "$WORK/open.jsonl"
silent  "tool other than Bash"                   Read ''                                   "$WORK/open.jsonl"
silent  "commit without a readable transcript"   Bash 'git commit -m x'                    "$WORK/missing.jsonl"
silent  "commit, task pending"                   Bash 'git commit -m x'                    "$WORK/pending.jsonl"
silent  "commit, task completed"                 Bash 'git commit -m x'                    "$WORK/done.jsonl"
blocked "commit, task in progress"               Bash 'git commit -m x'                    "$WORK/open.jsonl"
blocked "chained commit, task in progress"       Bash 'npm test && git commit -m x'        "$WORK/open.jsonl"

echo ""
if [[ "$FAILED" -ne 0 ]]; then
    echo "=== FAILED ==="
    exit 1
fi
echo "=== All tests passed ==="
