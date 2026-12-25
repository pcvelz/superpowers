#!/usr/bin/env bash
# Test: hooks/project-lookup and the six hooks that use it - synthetic inputs,
# no LLM. Every hook must find the project's settings from any folder inside
# the repo, or through CLAUDE_PROJECT_DIR.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HOOKS="$REPO_ROOT/hooks"
LOOKUP="$HOOKS/project-lookup"
WORK=$(mktemp -d)
export SUPERPOWERS_USERGATE_TRACE_LOG="$WORK/trace.log"
unset CLAUDE_PROJECT_DIR CLAUDE_CONFIG_DIR CLAUDE_PLUGIN_ROOT CURSOR_PLUGIN_ROOT COPILOT_CLI
unset SUPERPOWERS_ROUTING_GUARD SUPERPOWERS_WORKFLOW_GUARD
FAILED=0
# shellcheck disable=SC2064
trap "rm -rf '$WORK'" EXIT

echo "=== Test: project-lookup ==="
echo ""

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

assert() {
    local label="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        echo "  [PASS] $label"
    else
        echo "  [FAIL] $label - expected=$expected, got=$actual"
        echo "         stderr: $(head -3 "$WORK/stderr" 2>/dev/null | tr '\n' ' ')"
        FAILED=$((FAILED + 1))
    fi
}

assert_stdout_contains() {
    local label="$1" needle="$2"
    if grep -qF "$needle" "$WORK/stdout" 2>/dev/null; then
        echo "  [PASS] $label"
    else
        echo "  [FAIL] $label - stdout missing: $needle"
        FAILED=$((FAILED + 1))
    fi
}

run_hook() {
    # Usage: run_hook <hook-path> <json-input> [env-overrides...]
    # HOME is isolated by default so real user-level files cannot leak in.
    local hook="$1" input="$2" _rc; shift 2
    env HOME="$ISOLATED_HOME" "$@" bash "$hook" >"$WORK/stdout" 2>"$WORK/stderr" <<< "$input" && _rc=$? || _rc=$?
    echo "$_rc"
}

run_start_hook() {
    # Usage: run_start_hook <shell> <hook-path> <start-folder> [env-overrides...]
    local shell="$1" hook="$2" dir="$3" _rc; shift 3
    (cd "$dir" && env HOME="$ISOLATED_HOME" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" "$@" "$shell" "$hook") \
        >"$WORK/stdout" 2>"$WORK/stderr" </dev/null && _rc=$? || _rc=$?
    echo "$_rc"
}

ISOLATED_HOME="$WORK/isolated-home"
mkdir -p "$ISOLATED_HOME"

# make_input <tool> <cwd> <tool_input-json> [transcript]
make_input() {
    python3 -c '
import json, sys
print(json.dumps({"tool_name": sys.argv[1], "cwd": sys.argv[2],
                  "tool_input": json.loads(sys.argv[3]), "transcript_path": sys.argv[4]}))
' "$1" "$2" "$3" "${4:-}"
}

# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

# Init from inside the folder: Git Bash on Windows does not translate an
# argument that holds brackets, so git would create the repo somewhere else.
init_repo() { (cd "$1" && git init -q); }

# Space and brackets on purpose.
REPO="$WORK/my repo [x]"
mkdir -p "$REPO/docs/superpowers" "$REPO/frontend/src" "$REPO/.claude/agents"
init_repo "$REPO"
echo '{"mechanical":"haiku","standard":"sonnet","frontier":"opus"}' > "$REPO/docs/superpowers/model-routing.json"
echo '{"commitStrategy":"at-end"}' > "$REPO/docs/superpowers/workflow.json"
printf -- '---\nname: pinned\nmodel: opus\n---\nPinned agent.\n' > "$REPO/.claude/agents/pinned.md"
SUB="$REPO/frontend/src"

# A linked worktree as the lookup sees it: its .git is a file, not a folder.
LINKED="$WORK/linked"
mkdir -p "$LINKED/src"
printf 'gitdir: %s/.git/worktrees/linked\n' "$REPO" > "$LINKED/.git"

mkdir -p "$WORK/elsewhere" "$WORK/norepo/child" "$WORK/norepo/docs/superpowers"
cp "$REPO/docs/superpowers/model-routing.json" "$WORK/norepo/docs/superpowers/"

NESTED="$REPO/vendor/nested"
mkdir -p "$NESTED/docs/superpowers"
init_repo "$NESTED"
echo '{"commitStrategy":"per-task"}' > "$NESTED/docs/superpowers/workflow.json"

# A folder named like a settings file, below a repo root that holds the real one.
SHADOW="$WORK/shadow"
mkdir -p "$SHADOW/docs/superpowers" "$SHADOW/frontend/docs/superpowers/model-routing.json"
init_repo "$SHADOW"
cp "$REPO/docs/superpowers/model-routing.json" "$SHADOW/docs/superpowers/"

# Two candidates inside one repo: billing has its own file, search does not.
mkdir -p "$REPO/services/billing/docs/superpowers" "$REPO/services/search"
echo '{"commitStrategy":"per-task"}' > "$REPO/services/billing/docs/superpowers/workflow.json"

# A second repo that disagrees with the first one.
OTHER="$WORK/other"
mkdir -p "$OTHER/docs/superpowers"
init_repo "$OTHER"
echo '{"commitStrategy":"per-task"}' > "$OTHER/docs/superpowers/workflow.json"

USERHOME="$WORK/userhome"
mkdir -p "$USERHOME/.claude/superpowers"
cp "$REPO/docs/superpowers/model-routing.json" "$USERHOME/.claude/superpowers/"
echo '{"commitStrategy":"per-task"}' > "$USERHOME/.claude/superpowers/workflow.json"

# shellcheck disable=SC2016 # literal backticks in the JSON
TIER_TASK='{"subject":"Task 1: Widget","description":"**Goal:** x\n\n```json:metadata\n{\"files\":[]}\n```"}'
COMMIT_TASK='{"subject":"Task 1: Widget","description":"**Goal:** x\n\n- [ ] **Step 5: Commit**"}'
QUESTION='{"questions":[{"question":"Which colour?","options":[{"label":"Red"},{"label":"Blue"}]}]}'
OPUS_AGENT='{"subagent_type":"general-purpose","model":"opus","prompt":"x"}'
PINNED_AGENT='{"subagent_type":"pinned","prompt":"x"}'

HANDOFF_T="$WORK/handoff.jsonl"
cat > "$HANDOFF_T" <<'EOF'
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"s1","name":"Skill","input":{"skill":"superpowers-extended-cc:writing-plans"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"TaskCreate","input":{"subject":"Task 1: Widget"}}]}}
EOF

AGENT_T="$WORK/agent.jsonl"
cat > "$AGENT_T" <<'EOF'
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"TaskCreate","input":{"subject":"Task 1: Widget","description":"```json:metadata\n{\"modelTier\":\"mechanical\"}\n```"}}]}}
{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"Task #1 created successfully"}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"u1","name":"TaskUpdate","input":{"taskId":"1","status":"in_progress"}}]}}
EOF

# ---------------------------------------------------------------------------
# Hooks started in a subfolder of the repo
# ---------------------------------------------------------------------------

echo "Subfolder of a git repo"
rc=$(run_hook "$HOOKS/pre-taskcreate-model-tier" "$(make_input TaskCreate "$SUB" "$TIER_TASK")")
assert "model-tier gate blocks a task without modelTier" 2 "$rc"
rc=$(run_hook "$HOOKS/pre-taskcreate-commit-strategy" "$(make_input TaskCreate "$SUB" "$COMMIT_TASK")")
assert "commit-strategy gate blocks a commit step" 2 "$rc"
rc=$(run_hook "$HOOKS/pre-askuser-handoff-guard" "$(make_input AskUserQuestion "$SUB" "$QUESTION" "$HANDOFF_T")")
assert "handoff guard blocks a non-handoff question" 2 "$rc"
rc=$(run_hook "$HOOKS/pre-agent-model-routing" "$(make_input Agent "$SUB" "$OPUS_AGENT" "$AGENT_T")")
assert "agent gate blocks the wrong model" 2 "$rc"
rc=$(run_hook "$HOOKS/pre-agent-model-routing" "$(make_input Agent "$SUB" "$PINNED_AGENT" "$AGENT_T")")
assert "agent gate reads the repo's agent definition" 2 "$rc"
if command -v cygpath >/dev/null 2>&1; then
    # The form Claude Code sends on Windows: C:\Users\...
    rc=$(run_hook "$HOOKS/pre-taskcreate-model-tier" "$(make_input TaskCreate "$(cygpath -w "$SUB")" "$TIER_TASK")")
    assert "model-tier gate walks up from a Windows path" 2 "$rc"
fi
rc=$(run_start_hook bash "$HOOKS/session-start" "$SUB")
assert "session-start exit code" 0 "$rc"
assert_stdout_contains "session-start announces model routing" "<model-routing-active>"
assert_stdout_contains "session-start announces workflow config" "<workflow-config-active>"
rc=$(run_start_hook sh "$HOOKS/check-onboard-drift" "$SUB")
assert "check-onboard-drift exit code" 0 "$rc"
assert_stdout_contains "check-onboard-drift reads the project file" "workflow.json: visualCompanion"
echo ""

# ---------------------------------------------------------------------------
# Worktrees, CLAUDE_PROJECT_DIR, boundaries
# ---------------------------------------------------------------------------

echo "Worktree, CLAUDE_PROJECT_DIR and boundaries"
rc=$(run_hook "$HOOKS/pre-taskcreate-model-tier" "$(make_input TaskCreate "$LINKED/src" "$TIER_TASK")" CLAUDE_PROJECT_DIR="$REPO")
assert "linked worktree falls through to CLAUDE_PROJECT_DIR" 2 "$rc"
mkdir -p "$LINKED/docs/superpowers"
cp "$REPO/docs/superpowers/model-routing.json" "$LINKED/docs/superpowers/"
rc=$(run_hook "$HOOKS/pre-taskcreate-model-tier" "$(make_input TaskCreate "$LINKED/src" "$TIER_TASK")")
assert "linked worktree (.git is a file) finds its own settings" 2 "$rc"
rc=$(run_hook "$HOOKS/pre-taskcreate-model-tier" "$(make_input TaskCreate "$WORK/elsewhere" "$TIER_TASK")" CLAUDE_PROJECT_DIR="$REPO/frontend")
assert "cwd outside the project uses CLAUDE_PROJECT_DIR" 2 "$rc"
rc=$(run_hook "$HOOKS/pre-taskcreate-model-tier" "$(make_input TaskCreate "$WORK/norepo/child" "$TIER_TASK")")
assert "outside a repo a parent's config is ignored" 0 "$rc"
rc=$(run_hook "$HOOKS/pre-taskcreate-commit-strategy" "$(make_input TaskCreate "$NESTED" "$COMMIT_TASK")")
assert "a nested repo's own file wins" 0 "$rc"
rc=$(run_hook "$HOOKS/pre-taskcreate-commit-strategy" "$(make_input TaskCreate "$REPO/services/billing" "$COMMIT_TASK")")
assert "the nearer file wins over the root's" 0 "$rc"
rc=$(run_hook "$HOOKS/pre-taskcreate-commit-strategy" "$(make_input TaskCreate "$REPO/services/search" "$COMMIT_TASK")")
assert "a sibling folder gets the root's file" 2 "$rc"
rc=$(run_hook "$HOOKS/pre-taskcreate-commit-strategy" "$(make_input TaskCreate "$REPO" "$COMMIT_TASK")" CLAUDE_PROJECT_DIR="$OTHER")
assert "cwd comes before CLAUDE_PROJECT_DIR (cwd says at-end)" 2 "$rc"
rc=$(run_hook "$HOOKS/pre-taskcreate-commit-strategy" "$(make_input TaskCreate "$OTHER" "$COMMIT_TASK")" CLAUDE_PROJECT_DIR="$REPO")
assert "cwd comes before CLAUDE_PROJECT_DIR (cwd says per-task)" 0 "$rc"
rc=$(run_hook "$HOOKS/pre-taskcreate-model-tier" "$(make_input TaskCreate "$SHADOW/frontend" "$TIER_TASK")")
assert "a folder named like the file does not hide the real one" 2 "$rc"
rc=$(run_hook "$HOOKS/pre-taskcreate-commit-strategy" "$(make_input TaskCreate "$SUB" "$COMMIT_TASK")" HOME="$USERHOME")
assert "the project file wins over the user-level file" 2 "$rc"
echo ""

# ---------------------------------------------------------------------------
# hooks/project-lookup missing
# ---------------------------------------------------------------------------

echo "Without hooks/project-lookup"
BARE="$WORK/bare-plugin"
mkdir -p "$BARE/skills/using-superpowers"
cp -R "$HOOKS" "$BARE/hooks"
cp "$REPO_ROOT/skills/using-superpowers/SKILL.md" "$BARE/skills/using-superpowers/"
rm -f "$BARE/hooks/project-lookup"
PLAIN="$WORK/elsewhere"

# same_without <label> <hook> <tool> <tool_input> [transcript]
same_without() {
    local label="$1" hook="$2" input rc
    input=$(make_input "$3" "$PLAIN" "$4" "${5:-}")
    rc=$(run_hook "$HOOKS/$hook" "$input")
    cp "$WORK/stdout" "$WORK/expected"
    rc=$(run_hook "$BARE/hooks/$hook" "$input")
    assert "$label exit code" 0 "$rc"
    assert "$label stderr empty" "" "$(cat "$WORK/stderr")"
    assert "$label stdout unchanged" "$(cat "$WORK/expected")" "$(cat "$WORK/stdout")"
}
same_without "model-tier gate" pre-taskcreate-model-tier TaskCreate "$TIER_TASK"
same_without "commit-strategy gate" pre-taskcreate-commit-strategy TaskCreate "$COMMIT_TASK"
same_without "handoff guard" pre-askuser-handoff-guard AskUserQuestion "$QUESTION" "$HANDOFF_T"
same_without "agent gate" pre-agent-model-routing Agent "$PINNED_AGENT" "$AGENT_T"

rc=$(run_start_hook bash "$HOOKS/session-start" "$PLAIN")
cp "$WORK/stdout" "$WORK/expected"
rc=$(run_start_hook bash "$BARE/hooks/session-start" "$PLAIN" CLAUDE_PLUGIN_ROOT="$BARE")
assert "session-start exit code" 0 "$rc"
assert "session-start stderr empty" "" "$(cat "$WORK/stderr")"
assert "session-start stdout unchanged" "$(cat "$WORK/expected")" "$(cat "$WORK/stdout")"

# Every script still honours the user-level file.
BAREHOME="$WORK/barehome"
mkdir -p "$BAREHOME/.claude/superpowers"
cp "$REPO/docs/superpowers/model-routing.json" "$REPO/docs/superpowers/workflow.json" "$BAREHOME/.claude/superpowers/"
CLEAN_TASK='{"subject":"Task 1: Widget","description":"**Goal:** x","metadata":{"modelTier":"mechanical"}}'
CLARIFY='{"questions":[{"question":"CLARIFICATION: which colour?","options":[{"label":"Red"}]}]}'
HAIKU_AGENT='{"subagent_type":"general-purpose","model":"haiku","prompt":"x"}'

# user_level <label> <hook> <tool> <blocked-tool_input> <allowed-tool_input> [transcript]
user_level() {
    local label="$1" hook="$BARE/hooks/$2" rc
    rc=$(run_hook "$hook" "$(make_input "$3" "$PLAIN" "$4" "${6:-}")" HOME="$BAREHOME")
    assert "$label blocks by the user-level file" 2 "$rc"
    rc=$(run_hook "$hook" "$(make_input "$3" "$PLAIN" "$5" "${6:-}")" HOME="$BAREHOME")
    assert "$label allows by the user-level file" 0 "$rc"
    assert "$label stderr empty when allowing" "" "$(cat "$WORK/stderr")"
}
user_level "model-tier gate" pre-taskcreate-model-tier TaskCreate "$TIER_TASK" "$CLEAN_TASK"
user_level "commit-strategy gate" pre-taskcreate-commit-strategy TaskCreate "$COMMIT_TASK" "$CLEAN_TASK"
user_level "handoff guard" pre-askuser-handoff-guard AskUserQuestion "$QUESTION" "$CLARIFY" "$HANDOFF_T"
user_level "agent gate" pre-agent-model-routing Agent "$OPUS_AGENT" "$HAIKU_AGENT" "$AGENT_T"

rc=$(run_start_hook bash "$BARE/hooks/session-start" "$PLAIN" HOME="$BAREHOME" CLAUDE_PLUGIN_ROOT="$BARE")
assert "session-start with user-level files exit code" 0 "$rc"
assert "session-start with user-level files stderr empty" "" "$(cat "$WORK/stderr")"
assert_stdout_contains "session-start honours the user-level routing file" "<model-routing-active>"
assert_stdout_contains "session-start honours the user-level workflow file" "<workflow-config-active>"
rc=$(run_start_hook sh "$BARE/hooks/check-onboard-drift" "$PLAIN" HOME="$BAREHOME")
assert "check-onboard-drift exit code" 0 "$rc"
assert "check-onboard-drift stderr empty" "" "$(cat "$WORK/stderr")"
assert_stdout_contains "check-onboard-drift honours the user-level file" "workflow.json: visualCompanion"
echo ""

# ---------------------------------------------------------------------------
# list_project_dirs in every supported shell
# ---------------------------------------------------------------------------

echo "list_project_dirs"
list_dirs() {
    # Usage: list_dirs <shell> <start>...
    local shell="$1"; shift
    # shellcheck disable=SC2016
    "$shell" -c 'set -eu; . "$1"; shift; list_project_dirs "$@"; printf %s "$project_dirs"' \
        _ "$LOOKUP" "$@" 2>"$WORK/stderr" || echo "exit $?"
}

for shell in /bin/bash bash zsh dash; do
    command -v "$shell" >/dev/null 2>&1 || continue
    assert "$shell: walks up to the repo root" \
        "$(printf '%s\n' "$SUB" "$REPO/frontend" "$REPO")" "$(list_dirs "$shell" "$SUB")"
    assert "$shell: no repo, only the start folder" \
        "$WORK/norepo/child" "$(list_dirs "$shell" "$WORK/norepo/child")"
    assert "$shell: Windows path terminates" 'C:\r\a' "$(list_dirs "$shell" 'C:\r\a')"
    assert "$shell: trailing slash" \
        "$(printf '%s\n' "$REPO/frontend/" "$REPO/frontend" "$REPO")" "$(list_dirs "$shell" "$REPO/frontend/")"
done
echo ""

echo "=== Summary: $FAILED failure(s) ==="
exit "$FAILED"
