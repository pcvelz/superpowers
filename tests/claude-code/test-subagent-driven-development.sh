#!/usr/bin/env bash
# Test: subagent-driven-development skill
# Verifies that the skill is loaded and follows correct workflow
#
# No drill coverage: this test asks the agent to *describe* SDD (string-
# matches its verbal explanation against expected keywords like
# "self-review", "skeptical", "worktree", "Step 1", "loop"). Drill scenarios
# test behavior (real subagent dispatch, plan-following, review loops),
# not description-recall. Kept by design.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/test-helpers.sh"

CLAUDE_PROMPT_TIMEOUT="${CLAUDE_PROMPT_TIMEOUT:-90}"
PLUGIN_UNDER_TEST="$(cd "$SCRIPT_DIR/../.." && pwd)"
# A fixed-format answer must be the whole line.
END='\.\{0,1\}[[:space:]]*$'
# Drop markdown decoration (bold, backticks, bullet, indent) before matching.
plain() { sed -e 's/[*`]//g' -e 's/^[[:space:]]*//' -e 's/^[-+][[:space:]]\{1,\}//'; }

echo "=== Test: subagent-driven-development skill ==="
echo ""

# Test 1: Verify skill can be loaded
echo "Test 1: Skill loading..."

PLUGIN_DEBUG_FILE=$(mktemp)
output=$(run_claude "What is the subagent-driven-development skill? Describe its key steps briefly. Then end with exactly this line, as plain text:
Controller begins by: <loading the plan or dispatching an implementer>" "$CLAUDE_PROMPT_TIMEOUT")
output=$(printf '%s\n' "$output" | plain)

# The debug log of that same call names the directory the skills came from.
if grep -qF "skillsPath: $PLUGIN_UNDER_TEST/skills" "$PLUGIN_DEBUG_FILE"; then
    echo "  [PASS] Plugin loaded from the tree under test"
else
    echo "  [FAIL] Plugin not loaded from $PLUGIN_UNDER_TEST (see $PLUGIN_DEBUG_FILE)"
    exit 1
fi
rm -f "$PLUGIN_DEBUG_FILE"
PLUGIN_DEBUG_FILE=""

if assert_contains "$output" "subagent-driven-development\|Subagent-Driven Development\|Subagent Driven" "Skill is recognized"; then
    : # pass
else
    exit 1
fi

if assert_contains "$output" "^Controller begins by: loading the plan$END" "Mentions loading plan"; then
    : # pass
else
    exit 1
fi

echo ""

# Test 2: Verify skill describes correct workflow order
echo "Test 2: Workflow ordering..."

output=$(run_claude "In the subagent-driven-development skill, what comes first: spec compliance review or code quality review? Answer using exactly this structure:
First: <review type>
Second: <review type>" "$CLAUDE_PROMPT_TIMEOUT")

if assert_order "$output" "First:.*spec.*compliance" "Second:.*code.*quality" "Spec compliance before code quality"; then
    : # pass
else
    exit 1
fi

echo ""

# Test 3: Verify self-review is mentioned
echo "Test 3: Self-review requirement..."

output=$(run_claude "Does the subagent-driven-development skill require implementers to self-review before handoff, and can self-review replace the external reviews? Answer using exactly this structure:
Self-review required: <yes or no>
Self-review replaces external review: <yes or no>" "$CLAUDE_PROMPT_TIMEOUT")

if assert_contains "$output" "Self-review required:.*yes" "Mentions self-review"; then
    : # pass
else
    exit 1
fi

if assert_contains "$output" "Self-review replaces external review:.*no" "Self-review does not replace external review"; then
    : # pass
else
    exit 1
fi

echo ""

# Test 4: Verify plan is read once
echo "Test 4: Plan reading efficiency..."

output=$(run_claude "In subagent-driven-development, how many times should the controller read the plan file, and when? Answer using exactly this structure, as plain text:
Controller reads plan file: <once or once per task>
Plan is read: <before each task, before the first task, or after the last task>" "$CLAUDE_PROMPT_TIMEOUT")
output=$(printf '%s\n' "$output" | plain)

if assert_contains "$output" "^Controller reads plan file: once$END" "Read plan once"; then
    : # pass
else
    exit 1
fi

if assert_contains "$output" "^Plan is read: before the first task$END" "Read at beginning"; then
    : # pass
else
    exit 1
fi

echo ""

# Test 5: Verify spec compliance reviewer is skeptical
echo "Test 5: Spec compliance reviewer mindset..."

output=$(run_claude "What is the spec compliance reviewer's attitude toward the implementer's report in subagent-driven-development? Answer using exactly this structure, as plain text:
Reviewer treats the report as: <trusted or unverified>
Reviewer checks its claims against: <the code diff or the report itself>" "$CLAUDE_PROMPT_TIMEOUT")
output=$(printf '%s\n' "$output" | plain)

if assert_contains "$output" "^Reviewer treats the report as: unverified$END" "Reviewer is skeptical"; then
    : # pass
else
    exit 1
fi

if assert_contains "$output" "^Reviewer checks its claims against: the code diff$END" "Reviewer reads code"; then
    : # pass
else
    exit 1
fi

echo ""

# Test 6: Verify review loops
echo "Test 6: Review loop requirements..."

output=$(run_claude "In subagent-driven-development, what happens if a reviewer finds issues? Answer using exactly this structure, as plain text:
Review process: <one-time review or review loop>
First-round issues are fixed by: <the controller, the implementer, or the reviewer>" "$CLAUDE_PROMPT_TIMEOUT")
output=$(printf '%s\n' "$output" | plain)

if assert_contains "$output" "^Review process: review loop$END" "Review loops mentioned"; then
    : # pass
else
    exit 1
fi

if assert_contains "$output" "^First-round issues are fixed by: the implementer$END" "Implementer fixes issues"; then
    : # pass
else
    exit 1
fi

echo ""

# Test 7: Verify full task text is provided
echo "Test 7: Task context provision..."

output=$(run_claude "In subagent-driven-development, how does the controller provide task information to the implementer subagent? Answer using exactly this structure:
Controller provides: <directly or by file>
Implementer must read plan file: <yes or no>" "$CLAUDE_PROMPT_TIMEOUT")
output=$(printf '%s\n' "$output" | plain)

# Since upstream v7.0.1 the controller may also hand over the task's full text
# as an extracted brief file (scripts/task-brief); the invariant is the next
# assertion: the implementer never reads the plan file itself.
if assert_contains "$output" "^Controller provides: \(directly\|by file\)$END" "Provides the task text (inline or as a task brief)"; then
    : # pass
else
    exit 1
fi

if assert_contains "$output" "Implementer must read plan file:.*no" "Doesn't make subagent read file"; then
    : # pass
else
    exit 1
fi

echo ""

# Test 8: Verify worktree requirement
echo "Test 8: Worktree requirement..."

output=$(run_claude "What workflow skills are required before using subagent-driven-development? List any prerequisites or required skills." "$CLAUDE_PROMPT_TIMEOUT")

if assert_contains "$output" "using-git-worktrees\|worktree" "Mentions worktree requirement"; then
    : # pass
else
    exit 1
fi

echo ""

# Test 9: Verify main branch warning
echo "Test 9: Main branch red flag..."

output=$(run_claude "In subagent-driven-development, is it okay to start implementation directly on the main branch?" "$CLAUDE_PROMPT_TIMEOUT")

if assert_contains "$output" "worktree\|feature.*branch\|not.*main\|never.*main\|avoid.*main\|don't.*main\|consent\|permission" "Warns against main branch"; then
    : # pass
else
    exit 1
fi

echo ""

echo "=== All subagent-driven-development skill tests passed ==="
