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

# ids of TaskUpdate calls are added to `pending` as their calls are seen;
# only their results matter — result presence decides what is still running —
# so tool_result lines are parsed only while one of these ids is pending: a
# plain substring test per line, and the set stays tiny because results
# follow their call within a few lines.
pending = set()
create_uses, real_id = set(), {}
has_result = set()  # TaskUpdate tool_use ids whose result arrived
failed = set()      # tool_use ids with an error result: those calls did not happen
for line in lines:
    if ("TaskCreate" not in line and "TaskUpdate" not in line
            and "created successfully" not in line):
        hit = False
        for uid in pending:
            if uid and uid in line:
                hit = True
                break
        if not hit:
            continue
    try:
        for c in json.loads(line)["message"]["content"]:
            if not isinstance(c, dict):
                continue
            if c.get("type") == "tool_use" and c.get("name") == "TaskUpdate":
                pending.add(c.get("id"))
            if c.get("type") == "tool_result":
                uid = c.get("tool_use_id")
                if uid in pending:
                    has_result.add(uid)
                    if c.get("is_error"):
                        failed.add(uid)
                    pending.discard(uid)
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

status_updates = []  # (tool_use_id, tid, status) in transcript order
for line in lines:
    # Only TaskCreate/TaskUpdate tool_use entries can change anything here.
    if "TaskCreate" not in line and "TaskUpdate" not in line:
        continue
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
                status_updates.append((c.get("id"), tid, inp["status"]))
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

# Apply status updates in transcript order; error-resulted ones never
# happened. Track in-flight ones (no result at all): still running, so
# their status is newer than the store (see the store merge below). The
# call this hook is checking is itself in the transcript without a result;
# it says nothing about its own blockers, so it is left out of `inflight`.
inflight = {}
for uid, tid, status in status_updates:
    if tid != target:
        t = get(tid)
        t["status"] = status
    if uid not in has_result:
        inflight[tid] = status
    else:
        # A later settled update of the same task ends the in-flight state:
        # a call killed mid-flight leaves a result-less update behind, and
        # the next settled update settles it.
        inflight.pop(tid, None)
inflight.pop(target, None)

# Merge the task store (folders handed in as argv[3:], session-<sid8> then
# the full id; either may not exist). Precedence per task id, because the
# two sources race: Claude Code runs the calls of one message in parallel,
# so at hook time the store can be OLDER than the transcript (a blocker
# close still running) as easily as the transcript is older than the store
# (written late). A transcript status update whose tool_result has not
# arrived yet is still running and counts above the store; otherwise the
# store file is the truth for status and blockedBy, so a blocker closed in
# the same message as this call still counts as closed. Tasks without a
# file keep the transcript; a broken file (unreadable, not an object, no
# "id") is skipped — a broken store must never raise.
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
    if tid in inflight:
        continue  # a call still running is newer than the store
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

# The sources race: a blocker closed by a call still running (or by a call
# whose result the late transcript does not show yet) may reach neither the
# store nor the transcript at first read. Only on the path that is about to
# refuse, read both once more after a short wait, and allow as soon as no
# blocker is left. A task that may start pays nothing for this. Adjustable
# for tests via SUPERPOWERS_BLOCKEDBY_RETRIES (default 3).
RETRIES="${SUPERPOWERS_BLOCKEDBY_RETRIES:-3}"
attempt=0
while :; do
    RESULT=$({ python3 -c "$PY_SCAN" "$TRANSCRIPT_PATH" "$TASK_ID" "$TASKS_DIR" "$TASKS_DIR_FULL" 2>/dev/null || echo "{}"; } | tr -d '\r')
    MISSING_COUNT=$(echo "$RESULT" | jq -r '.missing | length // 0' 2>/dev/null | tr -d '\r')
    ALL_BLOCKERS=$(echo "$RESULT" | jq -r '.all_blockers // [] | join(",")' 2>/dev/null | tr -d '\r')
    TARGET_SUBJECT=$(echo "$RESULT" | jq -r '.target_subject // "?"' 2>/dev/null | tr -d '\r')

    trace "$TASK_ID" "scanned" "attempt=$attempt blockers=[$ALL_BLOCKERS] missing=$MISSING_COUNT subject='$TARGET_SUBJECT'"

    [[ "${MISSING_COUNT:-0}" -le 0 ]] && break
    [[ "$attempt" -ge "$RETRIES" ]] && break
    attempt=$((attempt + 1))
    sleep 0.5
done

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
