#!/usr/bin/env bash
# Test: pre-agent-model-routing hook — synthetic transcripts, no LLM.
# Covers all decision branches: no routing file, no task, allowed-set matching
# (task tier + reviewer "standard" tier), "inherit" semantics on both members,
# unknown tier, model pin deference, kill switch, non-Agent tool.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="$REPO_ROOT/hooks/pre-agent-model-routing"
WORK=$(mktemp -d)
export SUPERPOWERS_USERGATE_TRACE_LOG="$WORK/trace.log"
FAILED=0
# shellcheck disable=SC2064
trap "rm -rf '$WORK'" EXIT

echo "=== Test: pre-agent-model-routing ==="
echo ""

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

assert() {
    local label="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        echo "  [PASS] $label"
    else
        echo "  [FAIL] $label — expected exit=$expected, got exit=$actual"
        echo "         stderr: $(head -2 "$WORK/stderr" 2>/dev/null | tr '\n' ' ')"
        FAILED=$((FAILED + 1))
    fi
}

assert_stderr_contains() {
    local label="$1" needle="$2"
    if grep -qF "$needle" "$WORK/stderr" 2>/dev/null; then
        echo "  [PASS] $label"
    else
        echo "  [FAIL] $label — stderr missing: $needle"
        FAILED=$((FAILED + 1))
    fi
}

run_hook() {
    # Usage: run_hook <json-input> [env-overrides...]
    # Runs hook, discards stdout (ALLOW JSON), captures stderr.
    # Prints the hook's exit code on stdout so callers can rc=$(run_hook ...).
    # HOME is isolated by default so a real ~/.claude/superpowers/model-routing.json
    # on the machine can't pollute "no routing file" tests; later env-overrides
    # ("$@") win because env applies the last assignment.
    local input="$1" _rc; shift
    env HOME="$ISOLATED_HOME" "$@" bash "$HOOK" >/dev/null 2>"$WORK/stderr" <<< "$input" && _rc=$? || _rc=$?
    echo "$_rc"
}
ISOLATED_HOME="$WORK/isolated-home"
mkdir -p "$ISOLATED_HOME"

# Routing file used by most tests: mechanical→haiku, standard→sonnet, frontier→inherit.
ROUTING_DIR="$WORK/project/docs/superpowers"
mkdir -p "$ROUTING_DIR"
cat > "$ROUTING_DIR/model-routing.json" <<'EOF'
{"mechanical":"haiku","standard":"sonnet","frontier":"inherit"}
EOF

# Routing file where the reviewer tier ("standard") maps to inherit (wildcard).
WILDCARD_DIR="$WORK/wildcardproject/docs/superpowers"
mkdir -p "$WILDCARD_DIR"
cat > "$WILDCARD_DIR/model-routing.json" <<'EOF'
{"mechanical":"haiku","standard":"inherit","frontier":"inherit"}
EOF

# ---------------------------------------------------------------------------
# Transcripts
# ---------------------------------------------------------------------------

# Transcript: one in_progress task with modelTier=mechanical.
cat > "$WORK/tier-mechanical.jsonl" <<'EOF'
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskCreate","input":{"subject":"Bulk processing","description":"**Goal:** crunch data.\n\n```json:metadata\n{\"modelTier\":\"mechanical\",\"files\":[],\"verifyCommand\":\"true\",\"acceptanceCriteria\":[]}\n```"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskUpdate","input":{"taskId":"1","status":"in_progress"}}]}}
EOF

# Transcript: in_progress task with modelTier=standard.
cat > "$WORK/tier-standard.jsonl" <<'EOF'
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskCreate","input":{"subject":"Standard work","description":"**Goal:** regular.\n\n```json:metadata\n{\"modelTier\":\"standard\",\"files\":[],\"verifyCommand\":\"true\",\"acceptanceCriteria\":[]}\n```"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskUpdate","input":{"taskId":"1","status":"in_progress"}}]}}
EOF

# Transcript: in_progress task with modelTier=frontier ("inherit").
cat > "$WORK/tier-frontier.jsonl" <<'EOF'
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskCreate","input":{"subject":"Frontier reasoning task","description":"**Goal:** heavy reasoning.\n\n```json:metadata\n{\"modelTier\":\"frontier\",\"files\":[],\"verifyCommand\":\"true\",\"acceptanceCriteria\":[]}\n```"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskUpdate","input":{"taskId":"1","status":"in_progress"}}]}}
EOF

# Transcript: in_progress task with a concrete model pin (no modelTier).
cat > "$WORK/model-pin.jsonl" <<'EOF'
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskCreate","input":{"subject":"Pinned model task","description":"**Goal:** pinned.\n\n```json:metadata\n{\"model\":\"haiku\",\"files\":[],\"verifyCommand\":\"true\",\"acceptanceCriteria\":[]}\n```"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskUpdate","input":{"taskId":"1","status":"in_progress"}}]}}
EOF

# Transcript: in_progress task with BOTH a model pin and a modelTier. The pin
# must win: the gate defers to pre-agent-task-dispatch-validate even though the
# tier alone would forbid the pinned model. This is the contract that prevents
# contradictory blocks when both hooks are registered (pin says haiku,
# tier=standard says sonnet — without deference the two gates would deadlock).
cat > "$WORK/pin-and-tier.jsonl" <<'EOF'
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskCreate","input":{"subject":"Pinned and tiered task","description":"**Goal:** pinned+tiered.\n\n```json:metadata\n{\"model\":\"haiku\",\"modelTier\":\"standard\",\"files\":[],\"verifyCommand\":\"true\",\"acceptanceCriteria\":[]}\n```"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskUpdate","input":{"taskId":"1","status":"in_progress"}}]}}
EOF

# Transcript: in_progress task with unknown tier.
cat > "$WORK/tier-unknown.jsonl" <<'EOF'
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskCreate","input":{"subject":"Typo tier task","description":"**Goal:** something.\n\n```json:metadata\n{\"modelTier\":\"superduper\",\"files\":[],\"verifyCommand\":\"true\",\"acceptanceCriteria\":[]}\n```"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskUpdate","input":{"taskId":"1","status":"in_progress"}}]}}
EOF

# Transcript: no in_progress task (task was completed).
cat > "$WORK/no-inprogress.jsonl" <<'EOF'
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskCreate","input":{"subject":"Completed task","description":"**Goal:** done.\n\n```json:metadata\n{\"modelTier\":\"mechanical\",\"files\":[],\"verifyCommand\":\"true\",\"acceptanceCriteria\":[]}\n```"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskUpdate","input":{"taskId":"1","status":"in_progress"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskUpdate","input":{"taskId":"1","status":"completed"}}]}}
EOF

# Transcript: no tasks at all.
cat > "$WORK/empty.jsonl" <<'EOF'
{"type":"user","message":{"content":"Hello"}}
EOF

# Transcript: in_progress mechanical task, update STILL RUNNING (tool_use id,
# no tool_result). Rule 1: this status is newer than the store.
cat > "$WORK/tier-mechanical-inflight.jsonl" <<'EOF'
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskCreate","input":{"subject":"Bulk processing","description":"**Goal:** crunch data.\n\n```json:metadata\n{\"modelTier\":\"mechanical\",\"files\":[],\"verifyCommand\":\"true\",\"acceptanceCriteria\":[]}\n```"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu1","name":"TaskUpdate","input":{"taskId":"1","status":"in_progress"}}]}}
EOF

# Transcript: same, but the update FINISHED with a normal result. The store
# may now be the newer source.
cat > "$WORK/tier-mechanical-resolved.jsonl" <<'EOF'
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskCreate","input":{"subject":"Bulk processing","description":"**Goal:** crunch data.\n\n```json:metadata\n{\"modelTier\":\"mechanical\",\"files\":[],\"verifyCommand\":\"true\",\"acceptanceCriteria\":[]}\n```"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu1","name":"TaskUpdate","input":{"taskId":"1","status":"in_progress"}}]}}
{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"tu1","content":"Updated task status"}]}}
EOF

# Transcript: same, but the update FAILED (error result): it never happened
# and cannot count (kept not counting, as #60 made it).
cat > "$WORK/tier-mechanical-failed.jsonl" <<'EOF'
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskCreate","input":{"subject":"Bulk processing","description":"**Goal:** crunch data.\n\n```json:metadata\n{\"modelTier\":\"mechanical\",\"files\":[],\"verifyCommand\":\"true\",\"acceptanceCriteria\":[]}\n```"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu1","name":"TaskUpdate","input":{"taskId":"1","status":"in_progress"}}]}}
{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"tu1","is_error":true,"content":"PreToolUse:TaskUpdate hook error: BLOCKED"}]}}
EOF

# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

echo "Test 1: no routing file in cwd → allow"
# Point cwd at a dir without the routing file.
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"opus","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK")
rc=$(run_hook "$INPUT")
assert "exit code" "0" "$rc"
echo ""

echo "Test 2: routing file present + no in_progress task → allow"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"opus","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/no-inprogress.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "exit code" "0" "$rc"
echo ""

echo "Test 3: no tasks at all → allow"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"opus","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/empty.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "exit code" "0" "$rc"
echo ""

echo "Test 4: tier=mechanical, dispatch model=haiku → allow (implementer tier match)"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"haiku","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "exit code" "0" "$rc"
echo ""

echo "Test 5: tier=mechanical, dispatch model=sonnet → allow (reviewer 'standard' tier)"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"sonnet","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "exit code" "0" "$rc"
echo ""

echo "Test 6: tier=mechanical, dispatch model=opus → block (outside allowed set)"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"opus","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "exit code" "2" "$rc"
assert_stderr_contains "headline present" "AGENT DISPATCH DOES NOT MATCH TASK MODEL TIER"
assert_stderr_contains "names the task" "Bulk processing"
assert_stderr_contains "names got model" "model='opus'"
assert_stderr_contains "roles header" "Allowed per docs/superpowers/model-routing.json:"
assert_stderr_contains "implementer role line" "implementer / fix dispatches → the model of the task they serve"
assert_stderr_contains "allowed set names haiku" "one of: haiku"
assert_stderr_contains "reviewer role line" "spec & code-quality reviewers → model: sonnet"
assert_stderr_contains "final reviewer role line" "final whole-plan reviewer (runs after all tasks complete) → no in_progress task, this gate won't fire"
echo ""

echo "Test 7: tier=mechanical, no model param → block (missing model counts as mismatch)"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "exit code" "2" "$rc"
assert_stderr_contains "shows (none) for missing model" "model='(none)'"
echo ""

echo "Test 8: tier=frontier (maps to inherit), any model → allow"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"opus","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-frontier.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "exit code" "0" "$rc"
echo ""

echo "Test 9: tier=frontier (maps to inherit), no model param → allow"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-frontier.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "exit code" "0" "$rc"
echo ""

echo "Test 10: unknown tier → allow (fail-open, typos must not brick dispatches)"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"opus","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-unknown.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "exit code" "0" "$rc"
echo ""

echo "Test 11: task has concrete model pin → allow (deferred to dispatch-validate hook)"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"opus","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/model-pin.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "exit code" "0" "$rc"
echo ""

echo "Test 12: SUPERPOWERS_ROUTING_GUARD=0 → allow (kill switch)"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"opus","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT" SUPERPOWERS_ROUTING_GUARD=0)
assert "exit code" "0" "$rc"
echo ""

echo "Test 13: non-Agent tool → allow (hook only applies to Agent)"
INPUT=$(printf '{"tool_name":"Bash","tool_input":{"command":"ls"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "exit code" "0" "$rc"
echo ""

echo "Test 14: unparseable routing file → allow (fail-open)"
BADROUTING_DIR="$WORK/badproject/docs/superpowers"
mkdir -p "$BADROUTING_DIR"
echo "this is not json" > "$BADROUTING_DIR/model-routing.json"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"opus","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/badproject")
rc=$(run_hook "$INPUT")
assert "exit code" "0" "$rc"
echo ""

echo "Test 15: standard maps to inherit → wildcard, any model allowed"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"opus","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/wildcardproject")
rc=$(run_hook "$INPUT")
assert "exit code (model=opus)" "0" "$rc"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/wildcardproject")
rc=$(run_hook "$INPUT")
assert "exit code (no model param)" "0" "$rc"
echo ""

echo "Test 16: block message includes options and footer"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"opus","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/project")
run_hook "$INPUT" >/dev/null
assert_stderr_contains "option 1 text" "Re-issue the Agent call with the model matching the task this"
assert_stderr_contains "option 2 text" "TaskUpdate transparently"
assert_stderr_contains "option 3 text" "AskUserQuestion"
assert_stderr_contains "footer tier rules" "Tier rules: docs/model-routing-flow.md"
assert_stderr_contains "footer kill switch" "SUPERPOWERS_ROUTING_GUARD=0"
echo ""

echo "Test 17: hook writes trace log entries on block"
: > "$SUPERPOWERS_USERGATE_TRACE_LOG"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"opus","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/project")
run_hook "$INPUT" >/dev/null
grep -q "pre-routing" "$SUPERPOWERS_USERGATE_TRACE_LOG" \
    && echo "  [PASS] trace log contains pre-routing events" \
    || { echo "  [FAIL] trace log missing pre-routing entries"; FAILED=$((FAILED + 1)); cat "$SUPERPOWERS_USERGATE_TRACE_LOG" | head -5; }
grep -q "block" "$SUPERPOWERS_USERGATE_TRACE_LOG" \
    && echo "  [PASS] trace log records block decision" \
    || { echo "  [FAIL] trace log missing block decision"; FAILED=$((FAILED + 1)); }
echo ""

echo "Test 18: tier=standard, dispatch model=sonnet → allow (deduped set, tier match)"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"sonnet","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-standard.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "exit code" "0" "$rc"
echo ""

echo "Test 19: tier=standard, dispatch model=haiku → block (haiku is neither task tier nor standard)"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"haiku","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-standard.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "exit code" "2" "$rc"
assert_stderr_contains "names resolved model sonnet" "model 'sonnet'"
assert_stderr_contains "names got model haiku" "model='haiku'"
echo ""

echo "Test 20: pin AND tier in metadata → pin wins, gate defers (no double-block deadlock)"
# tier=standard resolves to sonnet; the pinned model haiku is OUTSIDE the tier's
# allowed set. Dispatching the pinned model MUST be allowed by this gate —
# dispatch-validate owns pins. A regression here makes the two hooks demand
# different models for the same dispatch.
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"haiku","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/pin-and-tier.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "exit code (dispatch pinned model outside tier set)" "0" "$rc"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"opus","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/pin-and-tier.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "exit code (any model defers when pin present)" "0" "$rc"
echo ""

echo "Test 21: cwd containing spaces → routing file still found, violation still blocks"
SPACED_DIR="$WORK/space project/docs/superpowers"
mkdir -p "$SPACED_DIR"
cp "$ROUTING_DIR/model-routing.json" "$SPACED_DIR/model-routing.json"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"opus","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/space project")
rc=$(run_hook "$INPUT")
assert "exit code" "2" "$rc"
echo ""

echo "Test 22: custom subagent_type exempt — llama/Explore dispatches never gated"
# Same violating scenario as Test 6 (tier=mechanical, model=opus) but with a
# custom agent type: must allow. Free local tiers carry no meaningful model
# param; only implementer/reviewer-grade (general-purpose) dispatches route.
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"llama","prompt":"llama 35 do thing"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "llama type, no model param → allow" "0" "$rc"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"Explore","model":"opus","prompt":"scan"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "Explore type, violating model → still allow" "0" "$rc"
# Absent subagent_type = general-purpose default: must still block.
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"model":"opus","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "absent type treated as general-purpose → block" "2" "$rc"
echo ""

echo "Test 23: user-level routing file (no project file) → enforce; project wins when both"
FAKEHOME="$WORK/fakehome"
mkdir -p "$FAKEHOME/.claude/superpowers"
cp "$ROUTING_DIR/model-routing.json" "$FAKEHOME/.claude/superpowers/model-routing.json"
NOPROJ="$WORK/noproject"
mkdir -p "$NOPROJ"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"opus","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$NOPROJ")
rc=$(run_hook "$INPUT" HOME="$FAKEHOME")
assert "violation blocks via user-level file" "2" "$rc"
# shellcheck disable=SC2088 # asserting the literal tilde label in the message
assert_stderr_contains "block message names user-level file" "~/.claude/superpowers/model-routing.json"
rc=$(run_hook "$INPUT" HOME="$WORK")   # HOME without the file, no project file → dormant
assert "dormant when neither file exists" "0" "$rc"
# Project file wins entirely: wildcard user file must NOT relax a project block.
WILDHOME="$WORK/wildhome"
mkdir -p "$WILDHOME/.claude/superpowers"
cp "$WILDCARD_DIR/model-routing.json" "$WILDHOME/.claude/superpowers/model-routing.json"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"opus","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT" HOME="$WILDHOME")
assert "project file wins over wildcard user file" "2" "$rc"
echo ""

echo "Test 24: TWO tasks in_progress (standard most recent + mechanical older) → union allowed"
# Bounded parallel dispatch: a dispatch may serve ANY in_progress task, so the
# allowed set is the union of their tiers. Pre-fix behavior validated only the
# most recent task and falsely blocked the older task's implementer.
cat > "$WORK/parallel-two-tiers.jsonl" <<'EOF'
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskCreate","input":{"subject":"Mechanical export task","description":"**Goal:** export.\n\n```json:metadata\n{\"modelTier\":\"mechanical\",\"files\":[\"a.py\"],\"verifyCommand\":\"true\",\"acceptanceCriteria\":[]}\n```"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskCreate","input":{"subject":"Standard audit task","description":"**Goal:** audit.\n\n```json:metadata\n{\"modelTier\":\"standard\",\"files\":[\"b.py\"],\"verifyCommand\":\"true\",\"acceptanceCriteria\":[]}\n```"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskUpdate","input":{"taskId":"1","status":"in_progress"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskUpdate","input":{"taskId":"2","status":"in_progress"}}]}}
EOF
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"haiku","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/parallel-two-tiers.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "haiku (older mechanical task's tier) → allow" "0" "$rc"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"sonnet","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/parallel-two-tiers.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "sonnet (recent standard task's tier) → allow" "0" "$rc"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"opus","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/parallel-two-tiers.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "opus (in no in_progress tier) → block" "2" "$rc"
assert_stderr_contains "block names both tiers" "mechanical,standard"
echo ""

echo "Test 25: parallel with a frontier (inherit) member → allow any"
cat > "$WORK/parallel-with-frontier.jsonl" <<'EOF'
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskCreate","input":{"subject":"Mechanical task","description":"**Goal:** m.\n\n```json:metadata\n{\"modelTier\":\"mechanical\",\"files\":[],\"verifyCommand\":\"true\",\"acceptanceCriteria\":[]}\n```"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskCreate","input":{"subject":"Frontier task","description":"**Goal:** f.\n\n```json:metadata\n{\"modelTier\":\"frontier\",\"files\":[],\"verifyCommand\":\"true\",\"acceptanceCriteria\":[]}\n```"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskUpdate","input":{"taskId":"1","status":"in_progress"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskUpdate","input":{"taskId":"2","status":"in_progress"}}]}}
EOF
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"opus","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/parallel-with-frontier.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "frontier member in progress → any model allowed" "0" "$rc"
echo ""

echo "Test 26: parallel completion — older task closed, only recent constrains"
cat > "$WORK/parallel-one-closed.jsonl" <<'EOF'
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskCreate","input":{"subject":"Mechanical export task","description":"**Goal:** export.\n\n```json:metadata\n{\"modelTier\":\"mechanical\",\"files\":[],\"verifyCommand\":\"true\",\"acceptanceCriteria\":[]}\n```"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskCreate","input":{"subject":"Standard audit task","description":"**Goal:** audit.\n\n```json:metadata\n{\"modelTier\":\"standard\",\"files\":[],\"verifyCommand\":\"true\",\"acceptanceCriteria\":[]}\n```"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskUpdate","input":{"taskId":"1","status":"in_progress"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskUpdate","input":{"taskId":"2","status":"in_progress"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskUpdate","input":{"taskId":"1","status":"completed"}}]}}
EOF
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"haiku","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/parallel-one-closed.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "closed mechanical task no longer legitimizes haiku → block" "2" "$rc"
echo ""

echo "Test 27: invalid-UTF-8 byte in transcript poisons only its own line"
# Regression: text-mode readlines() threw UnicodeDecodeError for the WHOLE
# file on one bad byte, silently disabling the gate for the session.
{ printf '\x80 corrupt line\n'; cat "$WORK/tier-mechanical.jsonl"; } > "$WORK/badutf8.jsonl"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"opus","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/badutf8.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "violating dispatch with bad byte in transcript → still block" "2" "$rc"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"haiku","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/badutf8.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "matching dispatch with bad byte in transcript → allow" "0" "$rc"
echo ""

echo "Test 28: garbage (non-JSON) hook stdin → allow (ERR-trap fail-open)"
rc=$(run_hook "this is not json input at all")
assert "exit code" "0" "$rc"
echo ""

echo "Test 29: /bin/bash canary — block path must work on stock macOS bash 3.2"
# Claude Code invokes hooks through run-hook.cmd (exec bash), which on a
# stock Mac is 3.2 — where e.g. an IFS of \\x01 silently fails to split (CTLESC).
# One block scenario under /bin/bash catches any always-allow regression there.
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"opus","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/project")
_rc=0
env HOME="$ISOLATED_HOME" /bin/bash "$HOOK" >/dev/null 2>"$WORK/stderr" <<< "$INPUT" && _rc=$? || _rc=$?
assert "violating dispatch blocks under /bin/bash" "2" "$_rc"
echo ""

echo "Test 30: real native-session transcript format — gate must parse tiers from live records"
# Regression: synthetic transcripts omit fields that Claude Code writes in real
# sessions (model, id, stop_reason, usage, diagnostics, context_management,
# caller, session_id, uuid, request_id at top level). This test uses a fixture
# captured from an actual headless session to prove the Python scan handles the
# full-fidelity record structure.
FIXTURE="$REPO_ROOT/tests/claude-code/fixtures/native-task-transcript.jsonl"
NATIVE_DIR="$WORK/nativeproject/docs/superpowers"
mkdir -p "$NATIVE_DIR"
# Fixture tier is "standard" → maps to sonnet in the routing file.
cat > "$NATIVE_DIR/model-routing.json" <<'EOF'
{"mechanical":"haiku","standard":"sonnet","frontier":"inherit"}
EOF
# (a) dispatch with the mapped model (sonnet) → allow.
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"sonnet","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$FIXTURE" "$WORK/nativeproject")
rc=$(run_hook "$INPUT")
assert "native format, tier=standard, model=sonnet → allow" "0" "$rc"
# (b) dispatch with a different model (haiku) → block (haiku is not standard's
#     mapped model nor is it the reviewer model in this routing config).
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"haiku","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$FIXTURE" "$WORK/nativeproject")
rc=$(run_hook "$INPUT")
assert "native format, tier=standard, model=haiku → block" "2" "$rc"
assert_stderr_contains "native format block names resolved tier model" "model 'sonnet'"
assert_stderr_contains "native format block names got model" "model='haiku'"
echo ""

echo "Test 31: native IDs offset from creation order (the e8c703dc collision) → bind by real id"
# Reproduces the false-block: 4 tasks were created+closed earlier in the session,
# so this plan's tasks get native ids 5..9 (visible only in the TaskCreate
# results). The FRONTIER task is native #5; the standard harness is native #9 —
# but it is the 5th TaskCreate, so the old creation-order counter resolved
# taskId=5 to it (standard) and blocked the legitimate frontier (opus) dispatch.
cat > "$WORK/preseeded-ids.jsonl" <<'EOF'
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tc1","name":"TaskCreate","input":{"subject":"Root-cause frontier task","description":"**Goal:** root cause.\n\n```json:metadata\n{\"modelTier\":\"frontier\",\"files\":[],\"verifyCommand\":\"true\",\"acceptanceCriteria\":[]}\n```"}}]}}
{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"tc1","content":"Task #5 created successfully: Root-cause frontier task"}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tc2","name":"TaskCreate","input":{"subject":"Filler mechanical 2","description":"**Goal:** m.\n\n```json:metadata\n{\"modelTier\":\"mechanical\",\"files\":[],\"verifyCommand\":\"true\",\"acceptanceCriteria\":[]}\n```"}}]}}
{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"tc2","content":"Task #6 created successfully: Filler mechanical 2"}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tc3","name":"TaskCreate","input":{"subject":"Filler mechanical 3","description":"**Goal:** m.\n\n```json:metadata\n{\"modelTier\":\"mechanical\",\"files\":[],\"verifyCommand\":\"true\",\"acceptanceCriteria\":[]}\n```"}}]}}
{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"tc3","content":"Task #7 created successfully: Filler mechanical 3"}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tc4","name":"TaskCreate","input":{"subject":"Filler mechanical 4","description":"**Goal:** m.\n\n```json:metadata\n{\"modelTier\":\"mechanical\",\"files\":[],\"verifyCommand\":\"true\",\"acceptanceCriteria\":[]}\n```"}}]}}
{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"tc4","content":"Task #8 created successfully: Filler mechanical 4"}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tc5","name":"TaskCreate","input":{"subject":"Eviction test harness","description":"**Goal:** harness.\n\n```json:metadata\n{\"modelTier\":\"standard\",\"files\":[],\"verifyCommand\":\"true\",\"acceptanceCriteria\":[]}\n```"}}]}}
{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"tc5","content":"Task #9 created successfully: Eviction test harness"}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu1","name":"TaskUpdate","input":{"taskId":"5","status":"in_progress"}}]}}
EOF
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"opus","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/preseeded-ids.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "frontier task (native #5) in_progress, opus dispatch → allow (was wrongly blocked)" "0" "$rc"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/preseeded-ids.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "frontier task (native #5) in_progress, no model param → allow" "0" "$rc"
echo ""

echo "Test 32: authoritative path still BLOCKS a genuine mismatch + names the real id"
# Single task, native #5, mechanical, in_progress, result present → authoritative
# path. opus is neither the task tier (haiku) nor reviewer (sonnet) → block, and
# the message must reference the real id (#5), not a creation-order index (#1).
cat > "$WORK/bound-mismatch.jsonl" <<'EOF'
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tc1","name":"TaskCreate","input":{"subject":"Bound mechanical task","description":"**Goal:** m.\n\n```json:metadata\n{\"modelTier\":\"mechanical\",\"files\":[],\"verifyCommand\":\"true\",\"acceptanceCriteria\":[]}\n```"}}]}}
{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"tc1","content":"Task #5 created successfully: Bound mechanical task"}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu1","name":"TaskUpdate","input":{"taskId":"5","status":"in_progress"}}]}}
EOF
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"opus","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/bound-mismatch.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "genuine mismatch on authoritative path → block" "2" "$rc"
assert_stderr_contains "block names the real native id" "Task #5"
assert_stderr_contains "block names the bound task subject" "Bound mechanical task"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"haiku","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/bound-mismatch.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "mechanical task, haiku dispatch on authoritative path → allow" "0" "$rc"
echo ""

echo "Test 33: custom agent type - frontmatter model resolution"
# Agent definitions: project-level under $WORK/project/.claude/agents/.
PROJ_AGENTS="$WORK/project/.claude/agents"
mkdir -p "$PROJ_AGENTS"
cat > "$PROJ_AGENTS/sonnet-medium-executor.md" <<'EOF'
---
name: sonnet-medium-executor
description: Implementation worker on Sonnet pinned at medium effort.
model: sonnet
effort: medium
tools: [Read, Write, Edit, Bash]
---

You are an implementation worker.
EOF
cat > "$PROJ_AGENTS/opus-deep-designer.md" <<'EOF'
---
name: opus-deep-designer
description: Design worker on Opus.
model: opus
---

You are a designer.
EOF
cat > "$PROJ_AGENTS/no-model-helper.md" <<'EOF'
---
name: no-model-helper
description: Helper with no model pin.
---

You help.
EOF

echo "Test 33a: custom type, frontmatter model=sonnet, mechanical task → allow (reviewer member)"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"sonnet-medium-executor","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "exit code" "0" "$rc"
echo ""

echo "Test 33b: custom type, frontmatter model=opus, mechanical task → block (resolved, outside allowed set)"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"opus-deep-designer","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "exit code" "2" "$rc"
assert_stderr_contains "headline present" "AGENT DISPATCH DOES NOT MATCH TASK MODEL TIER"
assert_stderr_contains "names got model" "model='opus'"
echo ""

echo "Test 33c: custom type, no def file anywhere → allow (exempt, fail-open)"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"ghost-agent","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "exit code" "0" "$rc"
echo ""

echo "Test 33d: custom type, def without model: key → allow (exempt)"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"no-model-helper","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "exit code" "0" "$rc"
echo ""

echo "Test 33e: custom type + explicit model param → exempt (param present, old contract)"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"sonnet-medium-executor","model":"haiku","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "param haiku on mechanical task → allow" "0" "$rc"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"sonnet-medium-executor","model":"opus","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "param opus on mechanical task → allow (explicit param keeps custom-type exemption)" "0" "$rc"
echo ""

echo "Test 33f: project def wins over user-level def"
DEFHOME="$WORK/defhome/.claude/agents"
mkdir -p "$DEFHOME"
cat > "$DEFHOME/sonnet-medium-executor.md" <<'EOF'
---
name: sonnet-medium-executor
model: opus
---

Shadow def that must NOT win.
EOF
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"sonnet-medium-executor","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT" HOME="$WORK/defhome")
assert "project frontmatter sonnet used (user opus def ignored) → allow" "0" "$rc"
echo ""

echo "Test 33g: user-level def resolves when no project def"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"sonnet-medium-executor","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/wildcardproject")
rc=$(run_hook "$INPUT" HOME="$WORK/defhome")
assert "user def opus resolved; wildcard project (standard=inherit) → allow any" "0" "$rc"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"sonnet-medium-executor","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-standard.jsonl" "$WORK/project")
# project def (sonnet) present in $WORK/project → use a cwd whose project has
# routing but no agents dir: copy routing to a bare project.
BARE="$WORK/bareproject"
mkdir -p "$BARE/docs/superpowers"
cp "$WORK/project/docs/superpowers/model-routing.json" "$BARE/docs/superpowers/model-routing.json"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"sonnet-medium-executor","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$BARE")
rc=$(run_hook "$INPUT" HOME="$WORK/defhome")
assert "user def opus resolved, mechanical task → block" "2" "$rc"
echo ""

echo "Test 33h: YAML-quoted frontmatter model - quotes stripped, pin honored"
cat > "$PROJ_AGENTS/quoted-sonnet-auditor.md" <<'EOF'
---
name: quoted-sonnet-auditor
description: Auditor with a double-quoted model pin.
model: "sonnet"
---

You audit.
EOF
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"quoted-sonnet-auditor","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "double-quoted \"sonnet\" resolves like bare sonnet → allow" "0" "$rc"
cat > "$PROJ_AGENTS/quoted-opus-designer.md" <<'EOF'
---
name: quoted-opus-designer
model: 'opus'
---

You design.
EOF
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"quoted-opus-designer","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "single-quoted 'opus' resolves like bare opus → block" "2" "$rc"
echo ""

echo "Test 33i: CRLF-fenced def file → unresolved, exempt (accepted fail-open)"
printf -- '---\r\nname: crlf-agent\r\nmodel: opus\r\n---\r\n\r\nCRLF body.\r\n' > "$PROJ_AGENTS/crlf-agent.md"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"crlf-agent","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
# awk under Git Bash on Windows drops the CR, so there the pin is found.
if [[ -n "$(printf -- '---\r\n' | awk '/^---$/')" ]]; then
    assert "CRLF fences: this awk drops the CR, so the pin is honored" "2" "$rc"
else
    assert "CRLF fences never match /^---$/ → exempt/allow" "0" "$rc"
fi
echo ""

echo "Test 33j: trailing YAML comment on model line - stripped, pin honored"
cat > "$PROJ_AGENTS/commented-sonnet.md" <<'EOF'
---
name: commented-sonnet
model: sonnet   # pinned per team convention
---

You work.
EOF
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"commented-sonnet","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "model: sonnet # comment resolves like bare sonnet → allow" "0" "$rc"
echo ""

echo "Test 33k: model: line between a LATER '---' pair in the body - no phantom pin"
cat > "$PROJ_AGENTS/body-fence-agent.md" <<'EOF'
---
name: body-fence-agent
description: frontmatter has NO model key
---

Example config for authors:

---
model: opus
---

More body text.
EOF
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"body-fence-agent","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "body '---' pair cannot mint a model pin → exempt/allow" "0" "$rc"
echo ""

echo "Test 34: tier only in native TaskCreate.metadata (no fence) → routing still applies"
# Mirrors tier-standard.jsonl but the tier lives in tool_input.metadata instead
# of a json:metadata fence in the description — the shape a restored session
# writes on TaskCreate.
cat > "$WORK/native-metadata-tier.jsonl" <<'EOF'
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskCreate","input":{"subject":"Task 1: Stub subject","description":"Short pointer. Plan: docs/superpowers/plans/stub.md (Task 1)","metadata":{"verifyCommand":"echo ok","acceptanceCriteria":["a"],"modelTier":"standard"}}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskUpdate","input":{"taskId":"1","status":"in_progress"}}]}}
EOF
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"sonnet","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/native-metadata-tier.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "native-metadata tier=standard, model=sonnet → allow" "0" "$rc"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"haiku","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/native-metadata-tier.jsonl" "$WORK/project")
rc=$(run_hook "$INPUT")
assert "native-metadata tier=standard, model=haiku → block" "2" "$rc"
assert_stderr_contains "names resolved model sonnet" "model 'sonnet'"
echo ""

echo "Test 35: routing file with parallelSession key present → other gate branches unaffected"
# Regression pin: the optional parallelSession key (consumed by the
# handoff-guard hook for the writing-plans menu) must not perturb this
# hook's tier-matching decisions when present in the same routing file.
PARALLEL_DIR="$WORK/parallelsessionproject/docs/superpowers"
mkdir -p "$PARALLEL_DIR"
cat > "$PARALLEL_DIR/model-routing.json" <<'EOF'
{"mechanical":"haiku","standard":"sonnet","frontier":"inherit","parallelSession":"executing-plans"}
EOF
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"haiku","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/parallelsessionproject")
rc=$(run_hook "$INPUT")
assert "tier=mechanical, model=haiku, parallelSession key present → still allow" "0" "$rc"
INPUT=$(printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"opus","prompt":"go"},"transcript_path":"%s","cwd":"%s"}' \
    "$WORK/tier-mechanical.jsonl" "$WORK/parallelsessionproject")
rc=$(run_hook "$INPUT")
assert "tier=mechanical, model=opus, parallelSession key present → still block" "2" "$rc"
echo ""

# ---------------------------------------------------------------------------
# Task-store tests: the transcript is written late, the per-task store files
# are current. Same rule as the hook: a store file is the truth for its task
# id; tasks without a file keep the transcript; no store folder changes nothing.
# ---------------------------------------------------------------------------

SID="deadbeef12345678"   # full session id; sid8 = deadbeef
SID8="deadbeef"
STORE="$WORK/tasks"
export SUPERPOWERS_TASKS_DIR="$STORE"
mkdir -p "$STORE/session-$SID8"

# Store file shapes (single-quoted heredoc keeps the literal \n sequences).
read -r -d '' STORE_MECH <<'EOF' || true
{"id":"3","subject":"Store mechanical task","description":"**Goal:** x.\n\n```json:metadata\n{\"modelTier\":\"mechanical\",\"files\":[],\"verifyCommand\":\"true\",\"acceptanceCriteria\":[]}\n```","status":"in_progress","blocks":[],"blockedBy":[]}
EOF
read -r -d '' STORE_FRONTIER <<'EOF' || true
{"id":"3","subject":"Store frontier task","description":"**Goal:** x.\n\n```json:metadata\n{\"modelTier\":\"frontier\",\"files\":[],\"verifyCommand\":\"true\",\"acceptanceCriteria\":[]}\n```","status":"in_progress","blocks":[],"blockedBy":[]}
EOF
read -r -d '' STORE_DONE1 <<'EOF' || true
{"id":"1","subject":"Transcript task 1","description":"x","status":"completed","blocks":[],"blockedBy":[]}
EOF
read -r -d '' STORE_NATIVE_STANDARD <<'EOF' || true
{"id":"1","subject":"Store native standard","description":"Short pointer, no fence.","status":"in_progress","blocks":[],"blockedBy":[],"metadata":{"modelTier":"standard"}}
EOF

store_input() { # $1=model $2=transcript $3=session-id field (JSON fragment)
    printf '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"%s","prompt":"go"},"transcript_path":"%s","cwd":"%s"%s}' \
        "$1" "$2" "$WORK/project" "$3"
}
SIDFIELD=",\"session_id\":\"$SID\""

echo "Test 36: transcript has no task, store (session-<sid8>) has mechanical task in progress"
printf '%s\n' "$STORE_MECH" > "$STORE/session-$SID8/3.json"
INPUT=$(store_input opus "$WORK/empty.jsonl" "$SIDFIELD")
rc=$(run_hook "$INPUT")
assert "store-only in_progress task, opus → block" "2" "$rc"
INPUT=$(store_input haiku "$WORK/empty.jsonl" "$SIDFIELD")
rc=$(run_hook "$INPUT")
assert "store-only in_progress task, haiku → allow" "0" "$rc"
echo ""

echo "Test 37: same, store under the full session id folder"
mkdir -p "$STORE/$SID"
mv "$STORE/session-$SID8/3.json" "$STORE/$SID/3.json"
INPUT=$(store_input opus "$WORK/empty.jsonl" "$SIDFIELD")
rc=$(run_hook "$INPUT")
assert "full-id folder store task, opus → block" "2" "$rc"
INPUT=$(store_input haiku "$WORK/empty.jsonl" "$SIDFIELD")
rc=$(run_hook "$INPUT")
assert "full-id folder store task, haiku → allow" "0" "$rc"
rm -f "$STORE/$SID/3.json"
rmdir "$STORE/$SID"
echo ""

echo "Test 38: transcript shows mechanical in progress, store says completed + frontier in progress"
printf '%s\n' "$STORE_DONE1" > "$STORE/session-$SID8/1.json"
printf '%s\n' "$STORE_FRONTIER" > "$STORE/session-$SID8/3.json"
INPUT=$(store_input opus "$WORK/tier-mechanical.jsonl" "$SIDFIELD")
rc=$(run_hook "$INPUT")
assert "store supersedes: frontier in progress now, opus → allow" "0" "$rc"
echo ""

echo "Test 39: transcript shows mechanical in progress, store says completed, nothing else"
# The transcript update carries a normal result: it is DONE, so the store
# (which is newer than a settled call) wins. A result-less update would be
# a call still running, and rule 1 makes the transcript win (Test 47).
rm -f "$STORE/session-$SID8/3.json"
printf '%s\n' "$STORE_DONE1" > "$STORE/session-$SID8/1.json"
INPUT=$(store_input opus "$WORK/tier-mechanical-resolved.jsonl" "$SIDFIELD")
rc=$(run_hook "$INPUT")
assert "store closed the only task, no in_progress anywhere → allow" "0" "$rc"
rm -f "$STORE/session-$SID8/1.json"
echo ""

echo "Test 40: transcript shows mechanical in progress, store folder does not exist"
INPUT=$(store_input opus "$WORK/tier-mechanical.jsonl" "$SIDFIELD")
rc=$(run_hook "$INPUT" SUPERPOWERS_TASKS_DIR="$WORK/no-such-tasks-dir")
assert "no store folder → transcript rules, opus → block" "2" "$rc"
echo ""

echo "Test 41: broken store entries are skipped, good task still gates"
echo 'this is { not json' > "$STORE/session-$SID8/broken.json"
echo '["a","json","list"]' > "$STORE/session-$SID8/list.json"
printf '%s\n' "$STORE_MECH" > "$STORE/session-$SID8/3.json"
INPUT=$(store_input opus "$WORK/empty.jsonl" "$SIDFIELD")
rc=$(run_hook "$INPUT")
assert "broken + list files skipped, mechanical in progress, opus → block" "2" "$rc"
echo ""

echo "Test 42: native metadata in the store file (no fence), tier standard"
rm -f "$STORE/session-$SID8/broken.json" "$STORE/session-$SID8/list.json" "$STORE/session-$SID8/3.json"
printf '%s\n' "$STORE_NATIVE_STANDARD" > "$STORE/session-$SID8/1.json"
INPUT=$(store_input haiku "$WORK/empty.jsonl" "$SIDFIELD")
rc=$(run_hook "$INPUT")
assert "native-metadata tier=standard, haiku → block" "2" "$rc"
assert_stderr_contains "names resolved model sonnet" "model 'sonnet'"
rm -f "$STORE/session-$SID8/1.json"
echo ""

echo "Test 43: session id '../../etc' is rejected, store not read"
printf '%s\n' "$STORE_DONE1" > "$STORE/session-$SID8/1.json"
# If the store were read, task 1 would be completed → nothing in progress →
# allow. The block proves the traversal-shaped id was skipped.
INPUT=$(store_input opus "$WORK/tier-mechanical.jsonl" ",\"session_id\":\"../../etc\"")
rc=$(run_hook "$INPUT")
assert "traversal session id ignored, transcript rules, opus → block" "2" "$rc"
rm -f "$STORE/session-$SID8/1.json"
echo ""

echo "Test 44: no session_id in input → id taken from the transcript file name"
printf '%s\n' "$STORE_MECH" > "$STORE/session-$SID8/3.json"
cp "$WORK/empty.jsonl" "$WORK/${SID}.jsonl"
INPUT=$(store_input opus "$WORK/${SID}.jsonl" "")
rc=$(run_hook "$INPUT")
assert "session id from file name, store task found, opus → block" "2" "$rc"
rm -f "$STORE/session-$SID8/3.json"
echo ""

echo "Test 45: store says the in-progress task went back to pending → allow"
# Not just completed/cancelled/deleted: ANY store status other than
# in_progress takes the task out (parity with pre-agent-task-dispatch-validate).
# The transcript update has a normal result, so the store is the newer
# source; a result-less update would still be running and win (Test 47).
printf '%s\n' '{"id":"1","subject":"Transcript task 1","description":"x","status":"pending","blocks":[],"blockedBy":[]}' > "$STORE/session-$SID8/1.json"
INPUT=$(store_input opus "$WORK/tier-mechanical-resolved.jsonl" "$SIDFIELD")
rc=$(run_hook "$INPUT")
assert "store put the task back to pending, nothing in progress → allow" "0" "$rc"
rm -f "$STORE/session-$SID8/1.json"
echo ""

echo "Test 46: store file without a metadata key keeps the transcript metadata"
# Transcript task 1 carries native metadata tier=standard; the store file
# (truth for status/subject/description) has no metadata key at all, so the
# transcript's tier must still apply.
printf '%s\n' '{"id":"1","subject":"Store short desc","description":"Short pointer, no metadata key.","status":"in_progress","blocks":[],"blockedBy":[]}' > "$STORE/session-$SID8/1.json"
INPUT=$(store_input haiku "$WORK/native-metadata-tier.jsonl" "$SIDFIELD")
rc=$(run_hook "$INPUT")
assert "transcript native tier=standard survives, haiku → block" "2" "$rc"
assert_stderr_contains "names resolved model sonnet" "model 'sonnet'"
rm -f "$STORE/session-$SID8/1.json"
echo ""

echo "Test 47: update still running (no tool_result) beats the store"
# Claude Code runs the calls of one message in parallel: at hook time the
# store can be OLDER than the transcript. The in-flight in_progress update
# is newer than the store's stale pending.
printf '%s\n' '{"id":"1","subject":"Transcript task 1","description":"x","status":"pending","blocks":[],"blockedBy":[]}' > "$STORE/session-$SID8/1.json"
INPUT=$(store_input opus "$WORK/tier-mechanical-inflight.jsonl" "$SIDFIELD")
rc=$(run_hook "$INPUT")
assert "in-flight in_progress update counts, opus → block" "2" "$rc"
INPUT=$(store_input haiku "$WORK/tier-mechanical-inflight.jsonl" "$SIDFIELD")
rc=$(run_hook "$INPUT")
assert "in-flight in_progress update counts, haiku → allow" "0" "$rc"
rm -f "$STORE/session-$SID8/1.json"
echo ""

echo "Test 48: update with a normal result: the store wins (as before)"
printf '%s\n' '{"id":"1","subject":"Transcript task 1","description":"x","status":"completed","blocks":[],"blockedBy":[]}' > "$STORE/session-$SID8/1.json"
INPUT=$(store_input opus "$WORK/tier-mechanical-resolved.jsonl" "$SIDFIELD")
rc=$(run_hook "$INPUT")
assert "settled update, store says completed → allow" "0" "$rc"
rm -f "$STORE/session-$SID8/1.json"
echo ""

echo "Test 49: update with an error result never counted: the store wins"
printf '%s\n' '{"id":"1","subject":"Transcript task 1","description":"x","status":"completed","blocks":[],"blockedBy":[]}' > "$STORE/session-$SID8/1.json"
INPUT=$(store_input opus "$WORK/tier-mechanical-failed.jsonl" "$SIDFIELD")
rc=$(run_hook "$INPUT")
assert "failed update does not count, store says completed → allow" "0" "$rc"
rm -f "$STORE/session-$SID8/1.json"
echo ""

echo "Test 50: a later settled update ends the in-flight state"
# A call killed mid-flight leaves a result-less update in the transcript for
# good. A LATER update of the same task with a normal result ends that — even
# when it carries the same status (the stale in-flight entry would otherwise
# keep the store out forever).
cat > "$WORK/killed-then-settled.jsonl" <<'EOF'
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskCreate","input":{"subject":"Bulk processing","description":"**Goal:** crunch data.\n\n```json:metadata\n{\"modelTier\":\"mechanical\",\"files\":[],\"verifyCommand\":\"true\",\"acceptanceCriteria\":[]}\n```"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu1","name":"TaskUpdate","input":{"taskId":"1","status":"in_progress"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu2","name":"TaskUpdate","input":{"taskId":"1","status":"completed"}}]}}
{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"tu2","content":"Updated task status"}]}}
EOF
cat > "$WORK/killed-then-same-status.jsonl" <<'EOF'
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskCreate","input":{"subject":"Bulk processing","description":"**Goal:** crunch data.\n\n```json:metadata\n{\"modelTier\":\"mechanical\",\"files\":[],\"verifyCommand\":\"true\",\"acceptanceCriteria\":[]}\n```"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu1","name":"TaskUpdate","input":{"taskId":"1","status":"in_progress"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu2","name":"TaskUpdate","input":{"taskId":"1","status":"in_progress"}}]}}
{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"tu2","content":"Updated task status"}]}}
EOF
printf '%s\n' '{"id":"1","subject":"Transcript task 1","description":"x","status":"completed","blocks":[],"blockedBy":[]}' > "$STORE/session-$SID8/1.json"
INPUT=$(store_input opus "$WORK/killed-then-settled.jsonl" "$SIDFIELD")
rc=$(run_hook "$INPUT")
assert "settled later update ends in-flight, store completed → allow" "0" "$rc"
INPUT=$(store_input opus "$WORK/killed-then-same-status.jsonl" "$SIDFIELD")
rc=$(run_hook "$INPUT")
assert "settled later update ends in-flight even with same status → allow" "0" "$rc"
rm -f "$STORE/session-$SID8/1.json"
echo ""

echo "=== Summary: $FAILED failure(s) ==="
exit "$FAILED"
