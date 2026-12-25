#!/usr/bin/env bash
# Test: hooks run under bash proper when the harness starts them with sh (#48).
# Claude Code passes a shell-form hook command to `sh -c`. On macOS /bin/sh is
# bash 3.2 in POSIX mode and sets $BASH=/bin/sh, so run-hook.cmd used to re-exec
# the hook under /bin/sh again. There echo expands the escapes in the JSON
# payload ("\n" turns into a raw newline), jq fails, and every PreToolUse gate
# logged trap-ERR and allowed the call.
# On Linux with dash, $BASH is unset and the wrapper finds bash on PATH; the
# test then passes trivially and guards against a regression.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HOOKS_JSON="$REPO_ROOT/hooks/hooks.json"
WORK=$(mktemp -d)
FAILED=0
# shellcheck disable=SC2064
trap "rm -rf '$WORK'" EXIT

echo "=== Test: run-hook.cmd under /bin/sh ==="

pass() { echo "  [PASS] $1"; }
fail() { echo "  [FAIL] $1"; FAILED=$((FAILED + 1)); }

# --- 1. The wrapper leaves POSIX mode ---------------------------------------
mkdir -p "$WORK/probe"
cp "$REPO_ROOT/hooks/run-hook.cmd" "$WORK/probe/run-hook.cmd"
printf '%s\n' 'if shopt -oq posix; then echo posix-on; else echo posix-off; fi' > "$WORK/probe/probe"

out=$(PROBE_DIR="$WORK/probe" /bin/sh -c '"${PROBE_DIR}/run-hook.cmd" probe' 2>&1 || true)
if [ "$out" = "posix-off" ]; then
    pass "sh -c run-hook.cmd: hook runs outside POSIX mode"
else
    fail "sh -c run-hook.cmd: expected posix-off, got '$out'"
fi

# Empty PATH (anthropics/claude-code#43127): only meaningful when /bin/sh is
# bash, since dash with no PATH has no way to find bash.
if [ -n "$(/bin/sh -c 'printf %s "${BASH:-}"')" ]; then
    out=$(env PATH= PROBE_DIR="$WORK/probe" /bin/sh -c '"${PROBE_DIR}/run-hook.cmd" probe' 2>&1 || true)
    if [ "$out" = "posix-off" ]; then
        pass "sh -c run-hook.cmd with empty PATH: hook runs outside POSIX mode"
    else
        fail "sh -c run-hook.cmd with empty PATH: expected posix-off, got '$out'"
    fi
fi

# --- 2. Every registered PreToolUse hook parses an escaped payload ----------
# HOME is an empty dir and the project opts in to both features, so the result
# does not depend on the developer's own ~/.claude/superpowers files and each
# hook reads past the tool-name check. trap-ERR means the payload never
# parsed; "skip | tool=" means it parsed into empty fields.
# The second pass exports POSIXLY_CORRECT, which puts bash proper back in
# POSIX mode: the hooks must not depend on echo to hand JSON to jq.
mkdir -p "$WORK/home" "$WORK/project/docs/superpowers"
printf '%s\n' '{"mechanical": "haiku", "standard": "sonnet", "frontier": "inherit"}' \
    > "$WORK/project/docs/superpowers/model-routing.json"
printf '%s\n' '{"commitStrategy": "at-end"}' > "$WORK/project/docs/superpowers/workflow.json"
HOOKS=$(jq -r '.hooks.PreToolUse[] | .matcher as $m | .hooks[] | select(.type == "command") | "\($m)\t\(.command)"' "$HOOKS_JSON")
[ -n "$HOOKS" ] || fail "no PreToolUse command hooks found in hooks.json"

for mode in default POSIXLY_CORRECT; do
    while IFS=$'\t' read -r tool command; do
        [ -n "$tool" ] || continue
        name="${command##* }"
        label="$name ($tool, $mode)"
        trace="$WORK/trace-$mode-$name.log"
        payload=$(jq -cn --arg tool "$tool" --arg cwd "$WORK/project" '{
            session_id: "posix-sh", transcript_path: "/nonexistent.jsonl", cwd: $cwd,
            hook_event_name: "PreToolUse", tool_name: $tool,
            tool_input: {
                description: "line1\nline2\ta \\ b", prompt: "line1\nline2", subject: "s\nt",
                subagent_type: "general-purpose",
                questions: [{question: "q1\nq2", options: [{label: "a\nb"}, {label: "c"}]}]
            }
        }')
        rc=0
        if [ "$mode" = POSIXLY_CORRECT ]; then
            printf '%s' "$payload" | POSIXLY_CORRECT=1 HOME="$WORK/home" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" \
                SUPERPOWERS_USERGATE_TRACE_LOG="$trace" /bin/sh -c "$command" >/dev/null 2>"$WORK/stderr" || rc=$?
        else
            printf '%s' "$payload" | HOME="$WORK/home" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" \
                SUPERPOWERS_USERGATE_TRACE_LOG="$trace" /bin/sh -c "$command" >/dev/null 2>"$WORK/stderr" || rc=$?
        fi
        if [ ! -s "$trace" ]; then
            fail "$label: no trace line (exit=$rc, stderr: $(head -2 "$WORK/stderr" | tr '\n' ' '))"
        elif grep -q 'trap-ERR' "$trace"; then
            fail "$label: payload did not parse: $(tail -1 "$trace")"
        elif grep -q ' | skip | tool=' "$trace"; then
            fail "$label: payload parsed into empty fields: $(tail -1 "$trace")"
        else
            pass "$label: $(tail -1 "$trace" | awk -F' [|] ' '{print $(NF-1)" | "$NF}')"
        fi
    done <<< "$HOOKS"
done

# --- 3. Neither bash nor zsh installed --------------------------------------
# session-start runs in plain sh. The gates need bash syntax: started in sh they
# would end with exit code 2, and that blocks the tool call.
if dash_bin=$(command -v dash); then
    mkdir -p "$WORK/only-sh"
    ln -s "$dash_bin" "$WORK/only-sh/sh"
    while IFS=$'\t' read -r tool command; do
        [ -n "$tool" ] || continue
        name="${command##* }"
        rc=0
        out=$(printf '{"tool_name":"%s"}' "$tool" | env -i PATH="$WORK/only-sh" HOME="$WORK/home" \
            "$dash_bin" "$REPO_ROOT/hooks/run-hook.cmd" "$name" 2>&1) || rc=$?
        if [ "$rc" -eq 0 ] && [ -z "$out" ]; then
            pass "$name ($tool): allows the call when only sh is installed"
        else
            fail "$name ($tool), only sh installed: expected a silent exit 0, got exit=$rc '$(printf '%s' "$out" | head -1)'"
        fi
    done <<< "$HOOKS"
else
    echo "  [SKIP] only sh installed: dash not found"
fi

echo "=== Summary: $FAILED failure(s) ==="
exit "$FAILED"
