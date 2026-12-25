#!/usr/bin/env bash
# PreToolUse hook: block TaskUpdate(status=in_progress) when the task's
# blockedBy list still points at uncompleted tasks. Skill prose that says
# "respect dependencies" is not enforcement — this hook is.
#
# ## What it does
#
# Fires on PreToolUse with matcher=TaskUpdate. When status=in_progress:
#   1. Walk the transcript, build {id → {status, blockedBy}}.
#   2. If the target taskId has any blockedBy entry whose current status
#      is not "completed" or "deleted", refuse with exit=2 and stderr listing blockers.
#   3. All other TaskUpdate shapes (status=pending|deleted|
#      completed, description/priority updates) pass through.
#
# ## Why PreToolUse (not Post)
#
# Starting work on a task without its prerequisites is the actual damage.
# PreToolUse refuses the transition; the coordinator has to close the
# blockers first or explain why they're irrelevant and delete them
# (status=deleted).
#
# ## Escape hatch
#
# Set SUPERPOWERS_BLOCKEDBY_GUARD=0 to disable at runtime. Useful when
# plans are hand-reordered or when a coordinator explicitly wants to
# parallelize past a declared dependency.
#
# ## Trace log
#
# Every decision writes a line to
# /tmp/claude-hooks/user-gate-trace.log (override via
# SUPERPOWERS_USERGATE_TRACE_LOG). Tail with:
#   tail -F /tmp/claude-hooks/user-gate-trace.log

TRACE_LOG="${SUPERPOWERS_USERGATE_TRACE_LOG:-/tmp/claude-hooks/user-gate-trace.log}"
mkdir -p "$(dirname "$TRACE_LOG")" 2>/dev/null || true
trace() {
    local tid="${1:-?}" event="${2:-?}" reason="${3:-}"
    printf '%s | pre-blockedby | task=%s | %s%s\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$tid" "$event" \
        "${reason:+ | $reason}" >> "$TRACE_LOG" 2>/dev/null || true
}

# shellcheck disable=SC2089 # literal JSON constant, no expansions
ALLOW='{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "allow"}}'

if [[ "${SUPERPOWERS_BLOCKEDBY_GUARD:-1}" == "0" ]]; then
    trace "?" "skip" "guard=0"
    echo "$ALLOW"; exit 0
fi

# Fail-open.
# shellcheck disable=SC2090 # $ALLOW is the literal JSON constant above
trap 'trace "?" "error" "trap-ERR"; echo "$ALLOW"; exit 0' ERR

INPUT=$(cat)

TOOL_NAME=$(echo "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null | tr -d '\r')
[[ "$TOOL_NAME" != "TaskUpdate" ]] && { trace "?" "skip" "tool=$TOOL_NAME"; echo "$ALLOW"; exit 0; }

STATUS=$(echo "$INPUT" | jq -r '.tool_input.status // empty' 2>/dev/null | tr -d '\r')
[[ "$STATUS" != "in_progress" ]] && { trace "?" "skip" "status=$STATUS"; echo "$ALLOW"; exit 0; }

TASK_ID=$(echo "$INPUT" | jq -r '.tool_input.taskId // empty' 2>/dev/null | tr -d '\r')
[[ -z "$TASK_ID" ]] && { trace "?" "skip" "no-task-id"; echo "$ALLOW"; exit 0; }

TRANSCRIPT_PATH=$(echo "$INPUT" | jq -r '.transcript_path // empty' 2>/dev/null | tr -d '\r')
[[ -z "$TRANSCRIPT_PATH" || ! -f "$TRANSCRIPT_PATH" ]] && { trace "$TASK_ID" "skip" "no-transcript"; echo "$ALLOW"; exit 0; }

# The task store (same convention as stop-wait-guard.sh) is already current
# when this hook fires; the transcript lags behind — a blocker completed in
# the same message as this call is invisible in the transcript. Same rule as
# pre-agent-model-routing: a store file is the truth for its task id, here
# for status and blockedBy. Only a plainly safe session id may become a path
# component; anything else (e.g. "../..") skips the store.
SESSION_ID=$(echo "$INPUT" | jq -r '.session_id // empty' 2>/dev/null | tr -d '\r')
if [[ -z "$SESSION_ID" && -n "$TRANSCRIPT_PATH" ]]; then
    SESSION_ID="${TRANSCRIPT_PATH##*/}"
    SESSION_ID="${SESSION_ID%.jsonl}"
fi
TASKS_DIR=""
TASKS_DIR_FULL=""
if [[ -n "$SESSION_ID" && "$SESSION_ID" =~ ^[A-Za-z0-9_-]+$ ]]; then
    TASKS_BASE="${SUPERPOWERS_TASKS_DIR:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/tasks}"
    # Read both layouts: interactive sessions use session-<sid8>, headless the full id.
    TASKS_DIR="$TASKS_BASE/session-${SESSION_ID:0:8}"
    TASKS_DIR_FULL="$TASKS_BASE/$SESSION_ID"
fi

trace "$TASK_ID" "enter" "status=in_progress"

# Walk the transcript: reconstruct {id → {subject, status, blockedBy}}.
PY_SCAN='
import json, glob, os, re, sys

path = sys.argv[1]
target = str(sys.argv[2])

tasks = {}     # tid -> {subject, status, blockedBy: set[str]}
next_id = 1

def get(tid):
    if tid not in tasks:
        tasks[tid] = {"subject": "", "status": "pending", "blockedBy": set()}
    return tasks[tid]

try:
    # errors="replace": one bad byte must harm only its own line, never
    # poison the whole read (a text-mode UnicodeDecodeError would fail-open
    # the hook for the rest of the session).
    with open(path, encoding="utf-8", errors="replace") as f:
        lines = f.readlines()
except Exception:
    print(json.dumps({"target": target, "missing": []}))
    sys.exit(0)

# Native ids come from the "Task #N created successfully" result: a TaskCreate
# that a hook blocked has none and created no task. With no such result at all
# (synthetic fixtures), ids are 1..N in creation order.
create_uses, real_id = set(), {}
failed = set()  # tool_use ids with an error result: those calls did not happen
for line in lines:
    if ("TaskCreate" not in line and "created successfully" not in line
            and "is_error" not in line):
        continue
    try:
        for c in json.loads(line)["message"]["content"]:
            if not isinstance(c, dict):
                continue
            if c.get("type") == "tool_result" and c.get("is_error"):
                failed.add(c.get("tool_use_id"))
            if c.get("type") == "tool_use" and c.get("name") == "TaskCreate":
                create_uses.add(c.get("id"))
            elif (c.get("type") == "tool_result" and not c.get("is_error")
                  and c.get("tool_use_id") in create_uses):
                body = c.get("content")
                if isinstance(body, list):
                    body = " ".join(b.get("text", "") for b in body if isinstance(b, dict))
                m = re.search(r"Task #(\d+) created successfully", str(body))
                if m:
                    real_id[c.get("tool_use_id")] = m.group(1)
    except Exception:
        continue

for line in lines:
    try:
        e = json.loads(line)
    except Exception:
        continue
    if e.get("type") != "assistant":
        continue
    msg = e.get("message") or {}
    for c in msg.get("content") or []:
        if not isinstance(c, dict) or c.get("type") != "tool_use":
            continue
        name = c.get("name", "")
        inp = c.get("input") or {}
        if name == "TaskCreate":
            tid = real_id.get(c.get("id")) if real_id else str(next_id)
            if tid is None:
                continue
            t = get(tid)
            t["subject"] = inp.get("subject", "") or ""
            next_id += 1
        elif name == "TaskUpdate" and c.get("id") not in failed:
            tid = str(inp.get("taskId", ""))
            if not tid:
                continue
            t = get(tid)
            if inp.get("status"):
                t["status"] = inp.get("status")
            add_bb = inp.get("addBlockedBy") or []
            for b in add_bb:
                t["blockedBy"].add(str(b))
            set_bb = inp.get("blockedBy")
            if isinstance(set_bb, list):
                t["blockedBy"] = set(str(b) for b in set_bb)
            try:
                if int(tid) >= next_id:
                    next_id = int(tid) + 1
            except (ValueError, TypeError):
                pass

# Merge the task store (folders handed in as argv[3:], session-<sid8> then
# the full id; either may not exist): a store file is the truth for its
# task id — status and blockedBy — so a blocker closed in the same message
# as this call still counts as closed. Tasks without a file keep the
# transcript; a broken file (unreadable, not an object, no "id") is skipped
# — a broken store must never raise.
store = {}
for d in sys.argv[3:]:
    if not d or not os.path.isdir(d):
        continue
    for fp in glob.glob(os.path.join(glob.escape(d), "*.json")):
        try:
            tk = json.load(open(fp, encoding="utf-8", errors="replace"))
        except Exception:
            continue
        if not isinstance(tk, dict) or not tk.get("id"):
            continue
        store[str(tk["id"])] = tk

for tid, tk in store.items():
    t = get(tid)
    if "status" in tk:
        t["status"] = tk["status"]
    bb = tk.get("blockedBy")
    if isinstance(bb, list):
        t["blockedBy"] = set(str(b) for b in bb)

# Check target
t = tasks.get(target, {})
blockers = sorted(t.get("blockedBy") or [], key=lambda x: int(x) if x.isdigit() else 0)
missing = []
for b in blockers:
    bt = tasks.get(b)
    if not bt or bt.get("status") not in ("completed", "deleted"):
        missing.append({
            "id": b,
            "subject": (bt or {}).get("subject", "?"),
            "status": (bt or {}).get("status", "unknown"),
        })

print(json.dumps({
    "target": target,
    "target_subject": t.get("subject", "?"),
    "all_blockers": blockers,
    "missing": missing,
}))
'

RESULT=$({ python3 -c "$PY_SCAN" "$TRANSCRIPT_PATH" "$TASK_ID" "$TASKS_DIR" "$TASKS_DIR_FULL" 2>/dev/null || echo "{}"; } | tr -d '\r')
MISSING_COUNT=$(echo "$RESULT" | jq -r '.missing | length // 0' 2>/dev/null | tr -d '\r')
ALL_BLOCKERS=$(echo "$RESULT" | jq -r '.all_blockers // [] | join(",")' 2>/dev/null | tr -d '\r')
TARGET_SUBJECT=$(echo "$RESULT" | jq -r '.target_subject // "?"' 2>/dev/null | tr -d '\r')

trace "$TASK_ID" "scanned" "blockers=[$ALL_BLOCKERS] missing=$MISSING_COUNT subject='$TARGET_SUBJECT'"

if [[ "${MISSING_COUNT:-0}" -le 0 ]]; then
    trace "$TASK_ID" "pass" "blockers-cleared-or-none"
    echo "$ALLOW"; exit 0
fi

trace "$TASK_ID" "block" "missing=$MISSING_COUNT"

{
    echo "BLOCKED-BY DEPENDENCY NOT COMPLETED — SELF-ASSESS BEFORE PROCEEDING"
    echo
    echo "You tried to move Task #$TASK_ID ('$TARGET_SUBJECT') into in_progress,"
    echo "but its blockedBy list still points at tasks that are not completed:"
    echo
    echo "$RESULT" | jq -r '.missing[] | "  - Task #" + .id + " [" + .status + "]: " + .subject' 2>/dev/null || true
    echo
    echo "This is not an automatic refusal. Before reacting, pause and ASSESS."
    echo
    echo "STEP 1 — Check your own read. Is this a real blocker or did you miss"
    echo "something?"
    echo "  • Did you actually need the blocker's output for THIS task? Re-read"
    echo "    this task's Goal/AC — are you sure the output of the listed"
    echo "    blocker(s) is genuinely required as input?"
    echo "  • Did the blocker's work get done informally in a previous turn"
    echo "    (e.g. you ran the same investigation inline without closing the"
    echo "    task)? If yes, close the blocker properly with TaskUpdate"
    echo "    status=completed AND post the evidence for it — then retry."
    echo "  • Did a recent plan revision render the blocker obsolete? If yes,"
    echo "    TaskUpdate the blocker to status=deleted and state the one-line"
    echo "    reason in your reply - then retry. A user gate is never deleted to get"
    echo "    past this hook: ask the user instead."
    echo
    echo "STEP 2 — If it IS a real blocker, choose one:"
    echo "  (a) Do the blocker's work first, close it with evidence, then"
    echo "      retry THIS task. This is the default."
    echo "  (b) If the blocker genuinely cannot be done right now (missing"
    echo "      input, waiting on external data), RAISE IT TO THE USER with"
    echo "      AskUserQuestion — describe the blocker, what you'd need, and"
    echo "      offer options (wait / skip with justification / remove from"
    echo "      plan). Let the user decide the plan reshape."
    echo "  (c) If you're certain the plan's declared ordering is wrong for"
    echo "      this situation, state that explicitly — quote the reasoning"
    echo "      and ask the user to confirm removing the blockedBy link."
    echo
    echo "What NOT to do: do NOT close the blocker with status=completed"
    echo "without actually doing its work just to bypass this hook."
    echo
    echo "Hallucination check: if you are surprised this task has a blockedBy"
    echo "at all, verify with TaskList — your mental model may have drifted"
    echo "from the persisted state."
    echo
    echo "(Runtime disable: SUPERPOWERS_BLOCKEDBY_GUARD=0. Trace log:"
    echo " $TRACE_LOG)"
} >&2

exit 2
