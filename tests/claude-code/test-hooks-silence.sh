#!/usr/bin/env bash
# Test: hooks stay silent when they have no objection.
#
# A PreToolUse hook that prints {"hookSpecificOutput": ... "allow"} APPROVES
# the call — Claude Code then skips its own safety checks (measured with
# 2.1.358: a subagent's task safety check did not run with an "allow"-printing
# hook, and did run with a silent one). "Exit code 0 with no output" is the
# only no-objection that does not approve. Every gating hook must therefore
# print NOTHING on stdout on every path without an objection (kill switch,
# skip paths, ERR trap included). Blocks stay exit 2 + stderr.
#
# session-start is out of scope on purpose: its stdout IS the user-facing
# startup notice, never a permission decision.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HOOKS="$REPO_ROOT/hooks"
WORK=$(mktemp -d)
FAILED=0
# shellcheck disable=SC2064
trap "rm -rf '$WORK'" EXIT
export SUPERPOWERS_USERGATE_TRACE_LOG="$WORK/trace.log"
export SUPERPOWERS_BLOCKEDBY_RETRIES=0

echo "=== Test: hooks stay silent when they have no objection ==="

ISOLATED_HOME="$WORK/home"
mkdir -p "$ISOLATED_HOME"
ROUTING_DIR="$WORK/project/docs/superpowers"
mkdir -p "$ROUTING_DIR"
echo '{"mechanical":"haiku","standard":"sonnet","frontier":"inherit"}' > "$ROUTING_DIR/model-routing.json"
echo '{"commitStrategy":"at-end"}' > "$WORK/project/docs/superpowers/workflow.json"

# --- fixtures ---
# Settled in_progress mechanical task (routing hook accept path).
cat > "$WORK/tier-mechanical.jsonl" <<'EOF'
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskCreate","input":{"subject":"Bulk processing","description":"**Goal:** crunch data.\n\n```json:metadata\n{\"modelTier\":\"mechanical\"}\n```"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu1","name":"TaskUpdate","input":{"taskId":"1","status":"in_progress"}}]}}
{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"tu1","content":"Updated task"}]}}
EOF
# Armed handoff transcript: writing-plans Skill, then a TaskCreate, nothing after.
cat > "$WORK/armed.jsonl" <<'EOF'
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"s1","name":"Skill","input":{"skill":"superpowers-extended-cc:writing-plans"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskCreate","input":{"subject":"Task 1: x","description":"d"}}]}}
EOF
# Task with a pinned model, in progress (dispatch-validate accept path).
cat > "$WORK/pinned.jsonl" <<'EOF'
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"c2","name":"TaskCreate","input":{"subject":"Task 2: measure","description":"**Goal:** x.\n\n```json:metadata\n{\"model\":\"haiku\"}\n```"}}]}}
{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"c2","content":"Task #2 created successfully: Task 2: measure"}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"u1","name":"TaskUpdate","input":{"taskId":"2","status":"in_progress"}}]}}
EOF
# One plain task in progress, no blockers (blockedby accept path).
cat > "$WORK/unblocked.jsonl" <<'EOF'
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"c1","name":"TaskCreate","input":{"subject":"Task 1: spike","description":"x"}}]}}
{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"c1","content":"Task #1 created successfully: Task 1: spike"}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"u1","name":"TaskUpdate","input":{"taskId":"1","status":"in_progress"}}]}}
{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"u1","content":"Updated task"}]}}
EOF
# Last assistant text without an excuse phrase (stop-deflection accept path).
cat > "$WORK/plain-text.jsonl" <<'EOF'
{"type":"assistant","message":{"content":[{"type":"text","text":"All tests pass, continuing."}]}}
EOF
# No tasks, no completion claim (stop-revalidate accept path).
cat > "$WORK/empty-ish.jsonl" <<'EOF'
{"type":"user","message":{"content":"hi"}}
EOF
# Non-gate task closed with assessment words on record (accept path).
cat > "$WORK/plain-close.jsonl" <<'EOF'
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"c1","name":"TaskCreate","input":{"subject":"Plain task","description":"no gate here"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"u1","name":"TaskUpdate","input":{"taskId":"1","status":"completed"}}]}}
{"type":"assistant","message":{"content":[{"type":"text","text":"Verified: file created, tests pass 12/12"}]}}
EOF

# silence HOOK "don't-care input" "checked-and-accepted input" [accept-trace-reason]
# Both must exit 0 with EMPTY stdout. Inputs are jq-built where quoting
# matters; %s in the format string is the transcript path. When
# accept-trace-reason is given, the accepted run must also leave that
# reason in the trace log — proof it reached the hook's real accept path
# and did not leave early through a skip.
silence() {
    local hook="$1" dontcare="$2" accepted="$3" reason="${4:-}" rc out
    for label in "don't-care" "accepted"; do
        if [[ "$label" == "don't-care" ]]; then
            out=$(env HOME="$ISOLATED_HOME" SUPERPOWERS_TASKS_DIR="$WORK/no-tasks" bash "$HOOKS/$hook" <<< "$dontcare") && rc=$? || rc=$?
        else
            [[ -n "$reason" ]] && : > "$SUPERPOWERS_USERGATE_TRACE_LOG"
            out=$(env HOME="$ISOLATED_HOME" SUPERPOWERS_TASKS_DIR="$WORK/no-tasks" bash "$HOOKS/$hook" <<< "$accepted") && rc=$? || rc=$?
        fi
        if [[ "$rc" -ne 0 ]]; then
            echo "  [FAIL] $hook ($label): exit=$rc, want 0"
            FAILED=$((FAILED + 1))
        elif [[ -n "$out" ]]; then
            echo "  [FAIL] $hook ($label): stdout not empty: $(printf '%s' "$out" | head -c 120)"
            FAILED=$((FAILED + 1))
        elif [[ "$label" == "accepted" && -n "$reason" ]]; then
            if grep -q "$reason" "$SUPERPOWERS_USERGATE_TRACE_LOG" 2>/dev/null; then
                echo "  [PASS] $hook ($label): exit 0, silent, accept path reached ($reason)"
            else
                echo "  [FAIL] $hook ($label): accept path not reached (want trace reason '$reason')"
                FAILED=$((FAILED + 1))
            fi
        else
            echo "  [PASS] $hook ($label): exit 0, silent"
        fi
    done
}

EX='examples'

# Registered PreToolUse hooks (hooks.json).
silence pre-agent-model-routing \
    '{"tool_name":"Bash","tool_input":{"command":"ls"},"transcript_path":"'$WORK'/tier-mechanical.jsonl","cwd":"'$WORK'/project"}' \
    '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"haiku","prompt":"go"},"transcript_path":"'$WORK'/tier-mechanical.jsonl","cwd":"'$WORK'/project"}' \
    tier-match
silence pre-taskcreate-model-tier \
    '{"tool_name":"Bash","tool_input":{"command":"ls"},"cwd":"'$WORK'/project"}' \
    '{"tool_name":"TaskCreate","tool_input":{"subject":"Ad hoc fix","description":"**Goal:** x.\n\n```json:metadata\n{\"modelTier\":\"mechanical\"}\n```"},"cwd":"'$WORK'/project"}' \
    tier-ok
silence pre-taskcreate-commit-strategy \
    '{"tool_name":"Bash","tool_input":{"command":"ls"},"cwd":"'$WORK'/project"}' \
    '{"tool_name":"TaskCreate","tool_input":{"subject":"Commit the full implementation","description":"**Goal:** x."},"cwd":"'$WORK'/project"}' \
    final-commit-task
silence pre-askuser-handoff-guard \
    '{"tool_name":"Bash","tool_input":{"command":"ls"},"cwd":"'$WORK'/project","transcript_path":"'$WORK'/armed.jsonl"}' \
    '{"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Plan complete and saved to docs/plans/x.md. How would you like to execute it?","options":[{"label":"Subagent-Driven (this session)"},{"label":"Parallel Session (separate)"}]}]},"cwd":"'$WORK'/project","transcript_path":"'$WORK'/armed.jsonl"}' \
    handoff-compliant

# Example hooks.
silence "$EX/pre-agent-task-dispatch-validate.sh" \
    '{"tool_name":"Bash","tool_input":{"command":"ls"},"transcript_path":"'$WORK'/pinned.jsonl"}' \
    '{"tool_name":"Agent","tool_input":{"model":"haiku","prompt":"go"},"transcript_path":"'$WORK'/pinned.jsonl"}' \
    dispatch-matches-requirement
silence "$EX/pre-task-blockedby-enforce.sh" \
    '{"tool_name":"Bash","tool_input":{"command":"ls"},"transcript_path":"'$WORK'/unblocked.jsonl"}' \
    '{"tool_name":"TaskUpdate","tool_input":{"taskId":"2","status":"in_progress"},"transcript_path":"'$WORK'/unblocked.jsonl"}' \
    blockers-cleared-or-none
silence "$EX/post-agent-return-validate.sh" \
    '{"tool_name":"Bash","tool_input":{"command":"ls"},"transcript_path":"'$WORK'/unblocked.jsonl"}' \
    '{"tool_name":"Agent","tool_input":{},"tool_response":"{\"status\":\"async_launched\",\"agentId\":\"a1\",\"prompt\":\"go\"}","transcript_path":"'$WORK'/unblocked.jsonl"}'
silence "$EX/post-task-complete-revalidate.sh" \
    '{"tool_name":"Bash","tool_input":{"command":"ls"},"transcript_path":"'$WORK'/plain-close.jsonl"}' \
    '{"hook_event_name":"PostToolUse","tool_name":"TaskUpdate","tool_input":{"taskId":"1","status":"completed"},"transcript_path":"'$WORK'/plain-close.jsonl"}'
silence "$EX/pre-commit-check-tasks.sh" \
    '{"hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{},"transcript_path":"'$WORK'/plain-close.jsonl"}' \
    '{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"ls"},"transcript_path":"'$WORK'/plain-close.jsonl"}'
silence "$EX/stop-deflection-guard.sh" \
    '{"transcript_path":"'$WORK'/missing.jsonl"}' \
    '{"transcript_path":"'$WORK'/plain-text.jsonl"}'
silence "$EX/stop-revalidate-user-gates.sh" \
    '{"transcript_path":"'$WORK'/missing.jsonl"}' \
    '{"transcript_path":"'$WORK'/empty-ish.jsonl"}'
silence "$EX/stop-wait-guard.sh" \
    '{"transcript_path":"'$WORK'/missing.jsonl"}' \
    '{"transcript_path":"'$WORK'/plain-text.jsonl"}'

# --- the Python parts of the hooks must be plain ASCII ---
# The hooks hand their Python code to `python3 -c`. Under PYTHONUTF8=0 with
# LC_ALL=C (native Windows stand-in, and Linux containers), python3 cannot
# even DECODE a non-ASCII command line: it errors out and the hook's fail-open
# silently stops checking (measured: 4 cases of test-example-hooks-task-ids
# failed in a Debian 12 container for one curly quote / long dash in a python
# comment). Shell comments, block messages and everything user-visible are out
# of scope — only python bodies (PY_* variables, heredocs handed to python3,
# inline `python3 -c '...'` / `python3 -c "..."` spans) must be ASCII.
ASCII_REPORT=$(python3 - "$HOOKS" <<'PYEOF'
import glob, os, re, sys

base = sys.argv[1]
files = sorted(p for p in glob.glob(os.path.join(base, "*")) + glob.glob(os.path.join(base, "examples", "*")) if os.path.isfile(p))

def python_segments(lines):
    segs = []
    n = len(lines)
    i = 0
    while i < n:
        l = lines[i]
        # PY_* variable body: opening line is  VAR='  with nothing after the quote
        if re.match(r"^(?:[A-Za-z_]+ *= *)?PY_[A-Za-z_0-9]*='\s*$", l):
            j = i + 1
            while j < n and lines[j] != "'":
                j += 1
            segs.append((i + 2, j + 1))  # 1-based body range, closing quote at j
            i = j + 1
            continue
        # heredoc handed to python3
        if "python3" in l and re.search(r"<<'[A-Za-z_]+'", l):
            delim = re.search(r"<<'([A-Za-z_]+)'", l).group(1)
            j = i + 1
            while j < n and lines[j] != delim:
                j += 1
            segs.append((i + 2, j + 1))
            i = j + 1
            continue
        # inline python3 -c ' ... ' (possibly multiline)
        m = re.search(r"python3 -c '(.*)$", l)
        if m:
            if "'" in m.group(1):
                i += 1
                continue
            j = i + 1
            while j < n and "'" not in lines[j]:
                j += 1
            segs.append((i + 2, j + 1))
            i = j + 1
            continue
        # inline python3 -c " ... " (possibly multiline)
        m = re.search(r'python3 -c "(.*)$', l)
        if m:
            if '"' in m.group(1):
                i += 1
                continue
            j = i + 1
            while j < n and not lines[j].startswith('"'):
                j += 1
            segs.append((i + 2, j + 1))
            i = j + 1
            continue
        i += 1
    return segs

bad = []
for path in files:
    lines = open(path, encoding="utf-8").read().split("\n")
    for start, end in python_segments(lines):
        for ln in range(start, end + 1):
            for ch in lines[ln - 1]:
                if ord(ch) > 127:
                    rel = os.path.relpath(path, base)
                    bad.append(f"hooks/{rel}:{ln}: U+{ord(ch):04X}")
                    break
if bad:
    print("\n".join(bad))
PYEOF
)
if [[ -n "$ASCII_REPORT" ]]; then
    echo "  [FAIL] non-ASCII characters inside hook python bodies:"
    while IFS= read -r line; do
        echo "         $line"
    done <<< "$ASCII_REPORT"
    FAILED=$((FAILED + 1))
else
    echo "  [PASS] all python bodies in hooks/ are plain ASCII"
fi

echo ""
echo "=== Summary: $FAILED failure(s) ==="
exit "$FAILED"
