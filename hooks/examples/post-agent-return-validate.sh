#!/usr/bin/env bash
# PostToolUse hook on Agent: validate the subagent's return content against
# the currently in_progress task's evidence axes. Fires right after Agent
# tool_result arrives — before the coordinator absorbs and reports upward.
#
# If the in_progress task carries metadata `requireEvidenceTokens` (or the
# `requireABCompare: true` shortcut) and the subagent's report lacks tokens
# from one or more axes, this hook blocks with a stderr that names the
# missing axes. Forces the coordinator to re-dispatch on the spot rather
# than grind through "looks good" at task-close time.
#
# Opt in; SUPERPOWERS_AGENT_RETURN_GUARD=0 disables.

TRACE_LOG="${SUPERPOWERS_USERGATE_TRACE_LOG:-/tmp/claude-hooks/user-gate-trace.log}"
mkdir -p "$(dirname "$TRACE_LOG")" 2>/dev/null || true
trace() {
    local tid="${1:-?}" event="${2:-?}" reason="${3:-}"
    printf '%s | post-agent | task=%s | %s%s\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$tid" "$event" \
        "${reason:+ | $reason}" >> "$TRACE_LOG" 2>/dev/null || true
}

if [[ "${SUPERPOWERS_AGENT_RETURN_GUARD:-1}" == "0" ]]; then
    trace "?" "skip" "guard=0"
    exit 0
fi

trap 'trace "?" "error" "trap-ERR"; exit 0' ERR

INPUT=$(cat)

TOOL_NAME=$(echo "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null | tr -d '\r')
[[ "$TOOL_NAME" != "Agent" ]] && { trace "?" "skip" "tool=$TOOL_NAME"; exit 0; }

RESPONSE=$(echo "$INPUT" | jq -r '.tool_response // .tool_result // empty' 2>/dev/null | tr -d '\r')
[[ -z "$RESPONSE" ]] && { trace "?" "skip" "no-response"; exit 0; }

# Only a completed response carries a report. Any other status is a launch or a
# spawn. A string, or an object without status, is judged as a report.
AGENT_STATUS=$(echo "$INPUT" | jq -r '(.tool_response // .tool_result) | objects | .status // empty' 2>/dev/null | tr -d '\r')
[[ -n "$AGENT_STATUS" && "$AGENT_STATUS" != "completed" ]] && { trace "?" "skip" "status=$AGENT_STATUS"; exit 0; }

# Scan the report text only: the response object also echoes the prompt.
REPORT=$(echo "$INPUT" | jq -r '(.tool_response // .tool_result)
    | if type == "object" then (if has("content") then .content else del(.prompt) end) else . end
    | if type == "array" then map(if type == "object" then .text // empty else . end) | join("\n") else . end' 2>/dev/null | tr -d '\r')

# Auto mode: a report sent through SubagentHandback leaves only this note here.
# Skip when the note is the whole text (wording from Claude Code 2.1.358).
HANDBACK_RE='\AThis agent\x27s report was delivered to you as a message from "[^"\n]*" \(its SubagentHandback call\)(\.|, under a SECURITY WARNING from auto mode \x{2014} the warning above the report says why\.) Read it there; it is not repeated here\.\s*\z'
if printf '%s' "$REPORT" | jq -Rse --arg re "$HANDBACK_RE" 'test($re)' >/dev/null 2>&1; then
    trace "?" "skip" "handback-note"
    exit 0
fi

TRANSCRIPT_PATH=$(echo "$INPUT" | jq -r '.transcript_path // empty' 2>/dev/null | tr -d '\r')
[[ -z "$TRANSCRIPT_PATH" || ! -f "$TRANSCRIPT_PATH" ]] && { trace "?" "skip" "no-transcript"; exit 0; }

PY_SCAN='
import json, re, sys
path = sys.argv[1]

tasks = {}
next_id = 1
current_inprogress = None

try:
    # errors="replace": one bad byte must harm only its own line, never
    # poison the whole read (a text-mode UnicodeDecodeError would fail-open
    # the hook for the rest of the session).
    with open(path, encoding="utf-8", errors="replace") as f:
        lines = f.readlines()
except Exception:
    print(json.dumps({}))
    sys.exit(0)

# Native ids come from the "Task #N created successfully" result: a TaskCreate
# that a hook blocked has none and created no task. With no such result at all
# (synthetic fixtures), ids are 1..N in creation order.
create_uses, real_id = set(), {}
for line in lines:
    if "TaskCreate" not in line and "created successfully" not in line:
        continue
    try:
        for c in json.loads(line)["message"]["content"]:
            if not isinstance(c, dict):
                continue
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
    for c in (e.get("message") or {}).get("content") or []:
        if not isinstance(c, dict) or c.get("type") != "tool_use":
            continue
        name = c.get("name", "")
        inp = c.get("input") or {}
        if name == "TaskCreate":
            tid = real_id.get(c.get("id")) if real_id else str(next_id)
            if tid is None:
                continue
            tasks[tid] = {"subject": inp.get("subject", ""),
                          "description": inp.get("description", "") or ""}
            next_id += 1
        elif name == "TaskUpdate":
            tid = str(inp.get("taskId", ""))
            if not tid:
                continue
            if tid not in tasks:
                tasks[tid] = {"subject": "", "description": ""}
            if inp.get("description"):
                tasks[tid]["description"] = inp["description"]
            status = inp.get("status")
            if status == "in_progress":
                current_inprogress = tid
            elif status in ("completed", "cancelled", "deleted") and current_inprogress == tid:
                current_inprogress = None
            try:
                if int(tid) >= next_id:
                    next_id = int(tid) + 1
            except (ValueError, TypeError):
                pass

out = {"task_id": current_inprogress, "subject": "", "axes": []}

if current_inprogress and current_inprogress in tasks:
    t = tasks[current_inprogress]
    out["subject"] = t["subject"]
    m = re.search(r"```json:metadata\s*\n(.*?)\n```", t["description"], re.DOTALL)
    if m:
        try:
            meta = json.loads(m.group(1))
            raw = meta.get("requireEvidenceTokens")
            if isinstance(raw, list) and all(isinstance(a, list) for a in raw):
                out["axes"] = [a for a in raw if a]
            elif meta.get("requireABCompare") is True:
                out["axes"] = [
                    ["baseline", "old", "before", "v0", "v1", "iter-0", "iter0",
                     "original", "pre"],
                    ["new", "refactored", "after", "v2", "iter-1", "iter1",
                     "post", "updated", "replacement"],
                ]
        except Exception:
            pass

print(json.dumps(out))
'

RESULT=$({ python3 -c "$PY_SCAN" "$TRANSCRIPT_PATH" 2>/dev/null || echo "{}"; } | tr -d '\r')
TASK_ID=$(echo "$RESULT" | jq -r '.task_id // "?"' 2>/dev/null | tr -d '\r')
SUBJECT=$(echo "$RESULT" | jq -r '.subject // "?"' 2>/dev/null | tr -d '\r')
AXES_JSON=$(echo "$RESULT" | jq -c '.axes // []' 2>/dev/null | tr -d '\r')
AXES_COUNT=$(echo "$AXES_JSON" | jq -r 'length // 0' 2>/dev/null | tr -d '\r')

# No in_progress task with axes → nothing to enforce.
[[ "${AXES_COUNT:-0}" -le 0 ]] && { trace "$TASK_ID" "pass" "no-axes-for-inprogress"; exit 0; }

trace "$TASK_ID" "parsed" "axes=$AXES_COUNT subject='$SUBJECT'"

# Check the subagent return against each axis.
MISSING_JSON=$({ python3 -c '
import json, re, sys
response = sys.argv[1]
axes = json.loads(sys.argv[2])
missing = []
for i, tokens in enumerate(axes):
    if not tokens:
        continue
    pattern = r"\b(" + "|".join(re.escape(str(t)) for t in tokens if t) + r")\b"
    if not re.search(pattern, response, re.IGNORECASE):
        missing.append({"index": i, "tokens": tokens})
print(json.dumps(missing))
' "$REPORT" "$AXES_JSON" 2>/dev/null || echo "[]"; } | tr -d '\r')

MISSING_COUNT=$(echo "$MISSING_JSON" | jq -r 'length // 0' 2>/dev/null | tr -d '\r')

if [[ "${MISSING_COUNT:-0}" -le 0 ]]; then
    trace "$TASK_ID" "pass" "subagent-return-covers-axes"
    exit 0
fi

trace "$TASK_ID" "block" "subagent-return-missing-axes count=$MISSING_COUNT"

{
    echo "SUBAGENT RETURN DOES NOT COVER DECLARED EVIDENCE AXES"
    echo
    echo "Task #$TASK_ID ('$SUBJECT') is in_progress and its metadata declares"
    echo "evidence axes the subagent's report was expected to cover. The"
    echo "returned content is missing a token from these axes:"
    echo
    echo "$MISSING_JSON" | jq -r '.[] | "  axis #\(.index): none of " + (.tokens | join(" | ")) + " appeared"' 2>/dev/null || true
    echo
    echo "This is not a task close — this is the subagent's report you were"
    echo "about to absorb. Either:"
    echo "  1. Re-dispatch the subagent with an explicit instruction to report"
    echo "     observations from every missing axis."
    echo "  2. If the subagent genuinely did not observe one side (e.g. the"
    echo "     baseline run failed and no output exists), dispatch a SECOND"
    echo "     subagent to specifically produce the missing observation."
    echo "  3. If the axis set is wrong for this task (bad plan metadata),"
    echo "     update requireEvidenceTokens via TaskUpdate before continuing —"
    echo "     transparently, not as a bypass."
    echo
    echo "Do NOT proceed to absorb this report and close the task on partial"
    echo "evidence. post-task-complete-revalidate will catch it at close time,"
    echo "but a re-dispatch now is cheaper than a reopen later."
    echo
    echo "(Runtime disable: SUPERPOWERS_AGENT_RETURN_GUARD=0. Trace: $TRACE_LOG)"
} >&2

exit 2
