#!/usr/bin/env bash
# Helper functions for Claude Code skill tests

# Pin the headless model when a test file runs on its own (run-skill-tests.sh
# does the same): never inherit the machine's default from ~/.claude/settings.json.
export ANTHROPIC_MODEL="${ANTHROPIC_MODEL:-sonnet}"

# Only a test file may opt in (see run_claude): drop anything the caller exported.
unset PLUGIN_UNDER_TEST PLUGIN_DEBUG_FILE

# Run Claude Code with a prompt and capture output
# Usage: run_claude "prompt text" [timeout_seconds] [allowed_tools]
run_claude() {
    local prompt="$1"
    local timeout="${2:-60}"
    local allowed_tools="${3:-}"
    local output_file=$(mktemp)

    # Build command as an argv array so timeout wraps claude directly.
    local cmd=(claude -p "$prompt")
    if [ -n "$allowed_tools" ]; then
        cmd+=(--allowed-tools="$allowed_tools")
    fi
    # Opt-in: load the plugin from this tree and skip the machine's user
    # settings (their hooks and their installed copy of the plugin). --add-dir
    # keeps the skill's own files readable without the user's permission rules.
    if [ -n "${PLUGIN_UNDER_TEST:-}" ]; then
        cmd+=(--plugin-dir "$PLUGIN_UNDER_TEST" --setting-sources project --add-dir "$PLUGIN_UNDER_TEST")
        if [ -n "${PLUGIN_DEBUG_FILE:-}" ]; then
            cmd+=(--debug-file "$PLUGIN_DEBUG_FILE")
        fi
    fi

    # Run Claude in headless mode with timeout
    if timeout "$timeout" "${cmd[@]}" < /dev/null > "$output_file" 2>&1; then
        cat "$output_file"
        rm -f "$output_file"
        return 0
    else
        local exit_code=$?
        cat "$output_file" >&2
        rm -f "$output_file"
        return $exit_code
    fi
}

# Check if output contains a pattern (case-insensitive)
# Usage: assert_contains "output" "pattern" "test name"
# Matching is case-insensitive: patterns are prose keywords, and models
# freely capitalize skill terms ("Do Not Trust", "Spec Compliance").
assert_contains() {
    local output="$1"
    local pattern="$2"
    local test_name="${3:-test}"

    if echo "$output" | grep -qi "$pattern"; then
        echo "  [PASS] $test_name"
        return 0
    else
        echo "  [FAIL] $test_name"
        echo "  Expected to find: $pattern"
        echo "  In output:"
        echo "$output" | sed 's/^/    /'
        return 1
    fi
}

# Check if output does NOT contain a pattern (case-insensitive)
# Usage: assert_not_contains "output" "pattern" "test name"
assert_not_contains() {
    local output="$1"
    local pattern="$2"
    local test_name="${3:-test}"

    if echo "$output" | grep -qi "$pattern"; then
        echo "  [FAIL] $test_name"
        echo "  Did not expect to find: $pattern"
        echo "  In output:"
        echo "$output" | sed 's/^/    /'
        return 1
    else
        echo "  [PASS] $test_name"
        return 0
    fi
}

# Check if output matches a count
# Usage: assert_count "output" "pattern" expected_count "test name"
assert_count() {
    local output="$1"
    local pattern="$2"
    local expected="$3"
    local test_name="${4:-test}"

    local actual=$(echo "$output" | grep -ci "$pattern" || echo "0")

    if [ "$actual" -eq "$expected" ]; then
        echo "  [PASS] $test_name (found $actual instances)"
        return 0
    else
        echo "  [FAIL] $test_name"
        echo "  Expected $expected instances of: $pattern"
        echo "  Found $actual instances"
        echo "  In output:"
        echo "$output" | sed 's/^/    /'
        return 1
    fi
}

# Check if pattern A appears before pattern B
# Usage: assert_order "output" "pattern_a" "pattern_b" "test name"
# Matches patterns case-insensitively. When both patterns first appear on the
# same line, falls back to column-position comparison so single-sentence answers
# like "A comes first, then B" are judged correctly.
assert_order() {
    local output="$1"
    local pattern_a="$2"
    local pattern_b="$3"
    local test_name="${4:-test}"

    # Get first line number where each pattern appears (case-insensitive).
    local line_a=$(echo "$output" | grep -in "$pattern_a" | head -1 | cut -d: -f1)
    local line_b=$(echo "$output" | grep -in "$pattern_b" | head -1 | cut -d: -f1)

    if [ -z "$line_a" ]; then
        echo "  [FAIL] $test_name: pattern A not found: $pattern_a"
        echo "  In output:"
        echo "$output" | sed 's/^/    /'
        return 1
    fi

    if [ -z "$line_b" ]; then
        echo "  [FAIL] $test_name: pattern B not found: $pattern_b"
        echo "  In output:"
        echo "$output" | sed 's/^/    /'
        return 1
    fi

    if [ "$line_a" -lt "$line_b" ]; then
        echo "  [PASS] $test_name (A at line $line_a, B at line $line_b)"
        return 0
    elif [ "$line_a" -eq "$line_b" ]; then
        # Both first-occurrences landed on the same line — compare column positions.
        local line_content=$(echo "$output" | sed -n "${line_a}p")
        local positions=$(PAT_A="$pattern_a" PAT_B="$pattern_b" LINE="$line_content" python3 -c '
import os, re
line = os.environ["LINE"]
pa = os.environ["PAT_A"]
pb = os.environ["PAT_B"]
ma = re.search(pa, line, re.IGNORECASE)
mb = re.search(pb, line, re.IGNORECASE)
print(f"{ma.start() if ma else -1} {mb.start() if mb else -1}")
')
        local col_a=${positions% *}
        local col_b=${positions#* }
        if [ "$col_a" -ge 0 ] && [ "$col_b" -ge 0 ] && [ "$col_a" -lt "$col_b" ]; then
            echo "  [PASS] $test_name (same line $line_a; A@col$col_a, B@col$col_b)"
            return 0
        fi
        echo "  [FAIL] $test_name"
        echo "  Expected '$pattern_a' before '$pattern_b'"
        echo "  Same line $line_a — A@col$col_a, B@col$col_b"
        return 1
    else
        echo "  [FAIL] $test_name"
        echo "  Expected '$pattern_a' before '$pattern_b'"
        echo "  But found A at line $line_a, B at line $line_b"
        return 1
    fi
}

# Create a temporary test project directory
# Usage: test_project=$(create_test_project)
create_test_project() {
    local test_dir=$(mktemp -d)
    echo "$test_dir"
}

# Cleanup test project
# Usage: cleanup_test_project "$test_dir"
cleanup_test_project() {
    local test_dir="$1"
    if [ -d "$test_dir" ]; then
        rm -rf "$test_dir"
    fi
}

# Create a simple plan file for testing
# Usage: create_test_plan "$project_dir" "$plan_name"
create_test_plan() {
    local project_dir="$1"
    local plan_name="${2:-test-plan}"
    local plan_file="$project_dir/docs/superpowers/plans/$plan_name.md"

    mkdir -p "$(dirname "$plan_file")"

    cat > "$plan_file" <<'EOF'
# Test Implementation Plan

## Task 1: Create Hello Function

Create a simple hello function that returns "Hello, World!".

**File:** `src/hello.js`

**Implementation:**
```javascript
export function hello() {
  return "Hello, World!";
}
```

**Tests:** Write a test that verifies the function returns the expected string.

**Verification:** `npm test`

## Task 2: Create Goodbye Function

Create a goodbye function that takes a name and returns a goodbye message.

**File:** `src/goodbye.js`

**Implementation:**
```javascript
export function goodbye(name) {
  return `Goodbye, ${name}!`;
}
```

**Tests:** Write tests for:
- Default name
- Custom name
- Edge cases (empty string, null)

**Verification:** `npm test`
EOF

    echo "$plan_file"
}

# Export functions for use in tests
export -f run_claude
export -f assert_contains
export -f assert_not_contains
export -f assert_count
export -f assert_order
export -f create_test_project
export -f cleanup_test_project
export -f create_test_plan
