#!/usr/bin/env bash
# PreToolUse hook on Agent: enforce per-task LLM/dispatch requirements.
#
# Plans can now encode dispatch requirements in a task's json:metadata fence:
#   {
#     "subagentType": "general-purpose",
#     "model": "haiku",
#     "dispatchBrief": "required prompt substring"
#   }
#
# When a task is in_progress and the coordinator calls Agent, this hook:
#   1. Finds the most recent in_progress task.
#   2. Reads its metadata.subagentType / .model / .dispatchBrief.
#   3. Compares against the Agent tool_input.subagent_type / .model / .prompt.
#   4. Blocks on mismatch; passes when metadata is absent or matches.
#
# Rationale: coordinators frequently dispatch the wrong tier (e.g. Sonnet
# where the plan spec'd Haiku for empirical measurement). Skill prose is not
# enforcement; this hook is. Opt-in — most projects do not need it.
#
# Escape hatch: SUPERPOWERS_DISPATCH_GUARD=0 to disable.

TRACE_LOG="${SUPERPOWERS_USERGATE_TRACE_LOG:-/tmp/claude-hooks/user-gate-trace.log}"
mkdir -p "$(dirname "$TRACE_LOG")" 2>/dev/null || true
trace() {
    local tid="${1:-?}" event="${2:-?}" reason="${3:-}"
    printf '%s | pre-dispatch | task=%s | %s%s\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$tid" "$event" \
        "${reason:+ | $reason}" >> "$TRACE_LOG" 2>/dev/null || true
}

# shellcheck disable=SC2089 # literal JSON constant, no expansions
ALLOW='{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "allow"}}'

if [[ "${SUPERPOWERS_DISPATCH_GUARD:-1}" == "0" ]]; then
    trace "?" "skip" "guard=0"
    echo "$ALLOW"; exit 0
fi

# shellcheck disable=SC2090 # $ALLOW is the literal JSON constant above
trap 'trace "?" "error" "trap-ERR"; echo "$ALLOW"; exit 0' ERR

INPUT=$(cat)

TOOL_NAME=$(echo "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null | tr -d '\r')
[[ "$TOOL_NAME" != "Agent" ]] && { trace "?" "skip" "tool=$TOOL_NAME"; echo "$ALLOW"; exit 0; }

AGENT_SUBTYPE=$(echo "$INPUT" | jq -r '.tool_input.subagent_type // empty' 2>/dev/null | tr -d '\r')
AGENT_MODEL=$(echo "$INPUT" | jq -r '.tool_input.model // empty' 2>/dev/null | tr -d '\r')
AGENT_PROMPT=$(echo "$INPUT" | jq -r '.tool_input.prompt // empty' 2>/dev/null | tr -d '\r')

TRANSCRIPT_PATH=$(echo "$INPUT" | jq -r '.transcript_path // empty' 2>/dev/null | tr -d '\r')
[[ -z "$TRANSCRIPT_PATH" || ! -f "$TRANSCRIPT_PATH" ]] && { trace "?" "skip" "no-transcript"; echo "$ALLOW"; exit 0; }

# The task store (same convention as stop-wait-guard.sh) is already current
# when this hook fires; the transcript lags behind. Same rule as
# pre-agent-model-routing: a store file is the truth for its task id. Only a
# plainly safe session id may become a path component; anything else (e.g.
# "../..") means the store lookup is skipped entirely.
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

# Walk the transcript: find the most recent in_progress task + its metadata.
PY_SCAN='
import json, glob, os, re, sys
path = sys.argv[1]

tasks = {}         # tid -> {"subject", "description"}
next_id = 1
current_inprogress = None  # most recent in_progress tid

try:
    # errors="replace": one bad byte must harm only its own line, never
    # poison the whole read (a text-mode UnicodeDecodeError would fail-open
    # the hook for the rest of the session).
    with open(path, encoding="utf-8", errors="replace") as f:
        lines = f.readlines()
except Exception:
    print(json.dumps({}))
    sys.exit(0)

# ids of TaskUpdate calls are added to `pending` as their calls are seen;
# only their results matter — result presence decides what is still running —
# so tool_result lines are parsed only while one of these ids is pending: a
# plain substring test per line, and the set stays tiny because results
# follow their call within a few lines.
pending = set()
create_uses, real_id = set(), {}
has_result = set()  # TaskUpdate tool_use ids whose result arrived
failed = set()      # TaskUpdate tool_use ids with an error result: never happened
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
    for c in (e.get("message") or {}).get("content") or []:
        if not isinstance(c, dict) or c.get("type") != "tool_use":
            continue
        name = c.get("name", "")
        inp = c.get("input") or {}
        if name == "TaskCreate":
            tid = real_id.get(c.get("id")) if real_id else str(next_id)
            if tid is None:
                continue
            tasks[tid] = {
                "subject": inp.get("subject", "") or "",
                "description": inp.get("description", "") or "",
            }
            next_id += 1
        elif name == "TaskUpdate" and c.get("id") not in failed:
            tid = str(inp.get("taskId", ""))
            if not tid:
                continue
            if tid not in tasks:
                tasks[tid] = {"subject": "", "description": ""}
            if inp.get("description"):
                tasks[tid]["description"] = inp["description"]
            status = inp.get("status")
            if status:
                status_updates.append((c.get("id"), tid, status))
            try:
                if int(tid) >= next_id:
                    next_id = int(tid) + 1
            except (ValueError, TypeError):
                pass

# Apply status updates in transcript order; error-resulted ones never
# happened. Track in-flight ones (no result at all): still running, so
# their status is newer than the store (see the store merge below). A later
# update of the same task WITH a result ends the in-flight state — a call
# killed mid-flight leaves a result-less update behind, and the next settled
# update settles it.
inflight = {}
for uid, tid, status in status_updates:
    if status == "in_progress":
        current_inprogress = tid
    elif status in ("completed", "cancelled", "deleted") and current_inprogress == tid:
        current_inprogress = None
    if uid not in has_result:
        inflight[tid] = status
    else:
        inflight.pop(tid, None)

out = {"task_id": current_inprogress, "subject": "",
       "subagentType": None, "model": None, "dispatchBrief": None}

# Merge the task store: a file is the truth for its task id (status, subject,
# description); a broken file (unreadable, not an object, no "id") is skipped —
# a broken store must never raise. Precedence races: a transcript TaskUpdate
# whose tool_result has not arrived yet is still running and its status counts
# above the store; an error-resulted update never counted (#60). Otherwise,
# when the store says the transcript task that was in progress moved on (or
# there is none), the in-progress store task with the newest file modification
# time takes over.
store = {}
for d in sys.argv[2:]:
    if not d or not os.path.isdir(d):
        continue
    for fp in glob.glob(os.path.join(glob.escape(d), "*.json")):
        try:
            tk = json.load(open(fp, encoding="utf-8"))
        except Exception:
            continue
        if isinstance(tk, dict) and tk.get("id"):
            store[str(tk["id"])] = (tk, fp)

if store:
    if current_inprogress and current_inprogress not in inflight \
            and current_inprogress in store \
            and store[current_inprogress][0].get("status") != "in_progress":
        current_inprogress = None
    if not current_inprogress:
        def mtime(item):
            try:
                return os.path.getmtime(item[1][1])
            except OSError:
                return 0.0
        cands = [it for it in store.items()
                 if it[0] not in inflight
                 and it[1][0].get("status") == "in_progress"]
        if cands:
            current_inprogress = max(cands, key=mtime)[0]
    if current_inprogress and current_inprogress in store \
            and current_inprogress not in inflight:
        tk = store[current_inprogress][0]
        t = tasks.setdefault(current_inprogress, {"subject": "", "description": ""})
        t["subject"] = tk.get("subject", "") or ""
        t["description"] = tk.get("description", "") or ""

out["task_id"] = current_inprogress

if current_inprogress and current_inprogress in tasks:
    t = tasks[current_inprogress]
    out["subject"] = t["subject"]
    m = re.search(r"```json:metadata\s*\n(.*?)\n```", t["description"], re.DOTALL)
    if m:
        try:
            meta = json.loads(m.group(1))
            for k in ("subagentType", "model", "dispatchBrief"):
                v = meta.get(k)
                if v:
                    out[k] = v
        except Exception:
            pass

print(json.dumps(out))
'

RESULT=$({ python3 -c "$PY_SCAN" "$TRANSCRIPT_PATH" "$TASKS_DIR" "$TASKS_DIR_FULL" 2>/dev/null || echo "{}"; } | tr -d '\r')
TASK_ID=$(echo "$RESULT" | jq -r '.task_id // "?"' 2>/dev/null | tr -d '\r')
REQ_SUBTYPE=$(echo "$RESULT" | jq -r '.subagentType // empty' 2>/dev/null | tr -d '\r')
REQ_MODEL=$(echo "$RESULT" | jq -r '.model // empty' 2>/dev/null | tr -d '\r')
REQ_BRIEF=$(echo "$RESULT" | jq -r '.dispatchBrief // empty' 2>/dev/null | tr -d '\r')
SUBJECT=$(echo "$RESULT" | jq -r '.subject // "?"' 2>/dev/null | tr -d '\r')

# Nothing required → pass.
if [[ -z "$REQ_SUBTYPE" && -z "$REQ_MODEL" && -z "$REQ_BRIEF" ]]; then
    trace "$TASK_ID" "pass" "no-dispatch-requirement"
    echo "$ALLOW"; exit 0
fi

trace "$TASK_ID" "parsed" "req_subtype=$REQ_SUBTYPE req_model=$REQ_MODEL req_brief_len=${#REQ_BRIEF}"

MISMATCHES=()
if [[ -n "$REQ_SUBTYPE" && "$AGENT_SUBTYPE" != "$REQ_SUBTYPE" ]]; then
    MISMATCHES+=("subagent_type: required='$REQ_SUBTYPE', got='$AGENT_SUBTYPE'")
fi
if [[ -n "$REQ_MODEL" && "$AGENT_MODEL" != "$REQ_MODEL" ]]; then
    MISMATCHES+=("model: required='$REQ_MODEL', got='$AGENT_MODEL'")
fi
if [[ -n "$REQ_BRIEF" && "$AGENT_PROMPT" != *"$REQ_BRIEF"* ]]; then
    MISMATCHES+=("dispatchBrief: prompt missing required substring '$REQ_BRIEF'")
fi

if [[ ${#MISMATCHES[@]} -eq 0 ]]; then
    trace "$TASK_ID" "pass" "dispatch-matches-requirement"
    echo "$ALLOW"; exit 0
fi

trace "$TASK_ID" "block" "dispatch-mismatch count=${#MISMATCHES[@]}"

{
    echo "AGENT DISPATCH DOES NOT MATCH TASK REQUIREMENT"
    echo
    echo "Task #$TASK_ID ('$SUBJECT') is in_progress and its metadata specifies"
    echo "how subagents for this task MUST be dispatched. Your Agent call"
    echo "disagrees on:"
    echo
    for m in "${MISMATCHES[@]}"; do
        echo "  - $m"
    done
    echo
    echo "Options:"
    echo "  1. Re-issue the Agent call with the required parameters. This is"
    echo "     the default — the plan author chose these for a reason"
    echo "     (cost, capability, parallelism)."
    echo "  2. If you are certain the requirement is wrong for this specific"
    echo "     dispatch, update the task's metadata via TaskUpdate to relax or"
    echo "     remove the constraint — then retry. Do this transparently, not"
    echo "     as a workaround."
    echo "  3. Escalate to the user via AskUserQuestion if you think the plan"
    echo "     spec'd the wrong tier."
    echo
    echo "(Runtime disable: SUPERPOWERS_DISPATCH_GUARD=0. Trace log: $TRACE_LOG)"
} >&2

exit 2
