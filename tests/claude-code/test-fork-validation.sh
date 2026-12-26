#!/usr/bin/env bash
# Test: Fork-specific invariants (deterministic, no LLM)
# Catches upstream drift: wrong plugin names, TodoWrite leaks, missing native tasks
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
FAILED=0

echo "=== Test: Fork Validation ==="
echo ""

# 1. Plugin name must be superpowers-extended-cc in metadata
echo "Test 1: Plugin name consistency..."
NAME_FAIL=0
for f in .claude-plugin/plugin.json .claude-plugin/marketplace.json; do
    if ! grep -q "superpowers-extended-cc" "$REPO_ROOT/$f"; then
        echo "  [FAIL] $f missing superpowers-extended-cc"
        NAME_FAIL=$((NAME_FAIL + 1))
    fi
done
if [ $NAME_FAIL -gt 0 ]; then
    FAILED=$((FAILED + NAME_FAIL))
else
    echo "  [PASS] Plugin name consistent"
fi

# 2. No TodoWrite/TodoRead references in skills (must be TaskCreate/TaskList)
#    Excludes references/ dirs (cross-platform tool mapping tables mention TodoWrite legitimately)
echo "Test 2: No legacy task references in skills..."
LEGACY=$(grep -rn "TodoWrite\|TodoRead" "$REPO_ROOT/skills/" --include="*.md" \
    | grep -v "/references/" \
    || true)
if [ -n "$LEGACY" ]; then
    echo "  [FAIL] Found TodoWrite/TodoRead in skills:"
    echo "$LEGACY"
    FAILED=$((FAILED + 1))
else
    echo "  [PASS] No legacy task references"
fi

# 3. Skill references use superpowers-extended-cc: prefix (not bare superpowers:)
echo "Test 3: Skill prefix consistency..."
BARE=$(grep -rn "superpowers:" "$REPO_ROOT/skills/" "$REPO_ROOT/commands/" "$REPO_ROOT/hooks/" 2>/dev/null \
    | grep -v "superpowers-extended-cc:" \
    | grep -v "superpowers-extended-cc" \
    | grep -v "obra/superpowers" \
    | grep -v "github.com" \
    | grep -v "\.git" \
    || true)
if [ -n "$BARE" ]; then
    echo "  [FAIL] Found bare 'superpowers:' prefix (should be superpowers-extended-cc:):"
    echo "$BARE"
    FAILED=$((FAILED + 1))
else
    echo "  [PASS] All skill refs use correct prefix"
fi

# 4. No RELEASE-NOTES.md (we use GitHub releases)
echo "Test 4: No RELEASE-NOTES.md..."
if [ -f "$REPO_ROOT/RELEASE-NOTES.md" ]; then
    echo "  [FAIL] RELEASE-NOTES.md should not exist in our fork"
    FAILED=$((FAILED + 1))
else
    echo "  [PASS] No RELEASE-NOTES.md"
fi

# 5. Native task sections exist in key skills
echo "Test 5: Native task integration present..."
NATIVE_FAIL=0
for skill in writing-plans brainstorming dispatching-parallel-agents; do
    if ! grep -q "Native Task" "$REPO_ROOT/skills/$skill/SKILL.md" 2>/dev/null; then
        echo "  [FAIL] skills/$skill/SKILL.md missing Native Task section"
        NATIVE_FAIL=$((NATIVE_FAIL + 1))
    fi
done
if [ $NATIVE_FAIL -gt 0 ]; then
    FAILED=$((FAILED + NATIVE_FAIL))
else
    echo "  [PASS] Native task sections present"
fi

# 6. No docs/plans/ in tracked files (development artifacts)
echo "Test 6: No docs/plans/ in tracked files..."
if git -C "$REPO_ROOT" ls-files | grep -q "^docs/plans/"; then
    echo "  [FAIL] docs/plans/ contains tracked files (should be excluded):"
    git -C "$REPO_ROOT" ls-files | grep "^docs/plans/"
    FAILED=$((FAILED + 1))
else
    echo "  [PASS] No docs/plans/ in tracked files"
fi

# 7. Issue #57: SDD loads the plan's existing tasks before creating any, and
#    the plan template carries the Interfaces block.
echo "Test 7: SDD task loading order and Interfaces block..."
SDD_SKILL="$REPO_ROOT/skills/subagent-driven-development/SKILL.md"
WP_SKILL="$REPO_ROOT/skills/writing-plans/SKILL.md"
ISSUE57_FAIL=0
sdd_setup="$(awk '/^## Setup/{in_setup=1; next} /^## /{in_setup=0} in_setup{print}' "$SDD_SKILL")"
first_taskcreate="$(printf '%s\n' "$sdd_setup" | grep -n 'TaskCreate' | head -1 | cut -d: -f1 || true)"
first_tasklist="$(printf '%s\n' "$sdd_setup" | grep -n 'TaskList' | head -1 | cut -d: -f1 || true)"
if [ -n "$first_tasklist" ] && { [ -z "$first_taskcreate" ] || [ "$first_tasklist" -lt "$first_taskcreate" ]; } \
   && printf '%s\n' "$sdd_setup" | grep -q '.tasks.json'; then
    echo "  [PASS] SDD Setup names TaskList before any TaskCreate and names .tasks.json"
else
    echo "  [FAIL] SDD Setup must name TaskList before any TaskCreate and name .tasks.json"
    ISSUE57_FAIL=$((ISSUE57_FAIL + 1))
fi
if grep -q '\*\*Interfaces:\*\*' "$WP_SKILL"; then
    echo "  [PASS] writing-plans task template has **Interfaces:**"
else
    echo "  [FAIL] writing-plans task template missing **Interfaces:**"
    ISSUE57_FAIL=$((ISSUE57_FAIL + 1))
fi
FAILED=$((FAILED + ISSUE57_FAIL))

# 8. Yeses up front: brainstorming asks for them before approval, writing-plans
#    carries them into the header and Self-Review, and both build skills honor
#    a yes the plan already records.
echo "Test 8: Yeses asked up front and honored by build skills..."
YES_FAIL=0
BRAINSTORM_SKILL="$REPO_ROOT/skills/brainstorming/SKILL.md"
SUBAGENT_SKILL="$REPO_ROOT/skills/subagent-driven-development/SKILL.md"
EXEC_SKILL="$REPO_ROOT/skills/executing-plans/SKILL.md"
if awk '/^## Size the Work/{in_size=1; next} /^## The Written Design/{in_size=0} in_size{print}' \
       "$BRAINSTORM_SKILL" | grep -q '\*\*Needs your yes\*\*'; then
    echo "  [PASS] brainstorming Size the Work names **Needs your yes**"
else
    echo "  [FAIL] brainstorming Size the Work must name **Needs your yes**"
    YES_FAIL=$((YES_FAIL + 1))
fi
if grep -q '\*\*User decisions (already made):\*\*.*Needs your yes' "$WP_SKILL"; then
    echo "  [PASS] writing-plans header points at the design's Needs your yes"
else
    echo "  [FAIL] writing-plans header must point at the design's Needs your yes"
    YES_FAIL=$((YES_FAIL + 1))
fi
if grep -q '\*\*6\. Yeses:\*\*' "$WP_SKILL"; then
    echo "  [PASS] writing-plans Self-Review has item 6 Yeses"
else
    echo "  [FAIL] writing-plans Self-Review must have item 6 Yeses"
    YES_FAIL=$((YES_FAIL + 1))
fi
if awk '/Do NOT ask the user questions during write-plan/{found=1} found && /Self-Review, item 6/{ok=1; exit} END{exit !ok}' "$WP_SKILL"; then
    echo "  [PASS] write-plan question ban names the item 6 exception"
else
    echo "  [FAIL] write-plan question ban must name the item 6 exception"
    YES_FAIL=$((YES_FAIL + 1))
fi
YES_PARA_A="$(awk '/^A step the plan already has/{p=1} p{printf "%s ", $0} p && /^$/{exit}' "$SUBAGENT_SKILL")"
YES_PARA_B="$(awk '/^A step the plan already has/{p=1} p{printf "%s ", $0} p && /^$/{exit}' "$EXEC_SKILL")"
if [ -n "$YES_PARA_A" ] && [ "$YES_PARA_A" = "$YES_PARA_B" ] \
   && printf '%s' "$YES_PARA_A" | grep -q 'Yes used:' \
   && printf '%s' "$YES_PARA_A" | grep -q 'A step that only describes the action is not a yes.'; then
    echo "  [PASS] build skills share the recorded-yes paragraph after the stop list"
else
    echo "  [FAIL] both build skills need the same recorded-yes paragraph right after the stop list"
    YES_FAIL=$((YES_FAIL + 1))
fi
FAILED=$((FAILED + YES_FAIL))

# Summary
echo ""
if [ $FAILED -eq 0 ]; then
    echo "=== All fork validation tests passed ==="
    exit 0
else
    echo "=== FAILED: $FAILED fork validation checks ==="
    exit 1
fi
