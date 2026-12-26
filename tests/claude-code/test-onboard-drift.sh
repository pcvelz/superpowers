#!/usr/bin/env bash
# Fixtures hold a literal ${CLAUDE_PLUGIN_ROOT}, and some are read by name.
# shellcheck disable=SC2016,SC2034
# Test: session-start runs hooks/check-onboard-drift when the user has
# marketplace auto-update on, or still carries the settings entry an earlier
# /onboard wrote - synthetic inputs, no LLM.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK=$(mktemp -d)
BASH_BIN=$(command -v bash)
FAILED=0
# shellcheck disable=SC2064
trap "chmod -R u+rw '$WORK' 2>/dev/null; rm -rf '$WORK'" EXIT

echo "=== Test: onboard drift check ==="
echo ""

# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

# A copy of the plugin whose check can be replaced without touching the repo.
# make_plugin NAME [check-script-body] sets PLUGIN. Without a body the copy
# has no check script at all.
make_plugin() {
    PLUGIN="$WORK/plugins/$1"
    mkdir -p "$PLUGIN/skills"
    cp -R "$REPO_ROOT/hooks" "$PLUGIN/hooks"
    cp -R "$REPO_ROOT/skills/using-superpowers" "$PLUGIN/skills/using-superpowers"
    rm -f "$PLUGIN/hooks/check-onboard-drift"
    if [ $# -gt 1 ]; then
        printf '#!/bin/sh\n%s\n' "$2" > "$PLUGIN/hooks/check-onboard-drift"
    fi
}

make_plugin marker ': > "$HOME/check-ran"'
MARKER_PLUGIN="$PLUGIN"

# new_case NAME sets CASE_HOME and CASE_DIR, both empty and outside any repo.
new_case() {
    CASE_HOME="$WORK/$1/home"
    CASE_DIR="$WORK/$1/project"
    mkdir -p "$CASE_HOME/.claude/superpowers" "$CASE_DIR"
}

user_settings() { printf '%s\n' "$1" > "$CASE_HOME/.claude/settings.json"; }
user_workflow() { printf '%s\n' "$1" > "$CASE_HOME/.claude/superpowers/workflow.json"; }

SOURCE='"source":{"source":"github","repo":"pcvelz/superpowers"}'
AUTO_ON='{"extraKnownMarketplaces":{"superpowers-extended-cc-marketplace":{'"$SOURCE"',"autoUpdate":true}}}'
AUTO_ON_PRETTY='{
  "extraKnownMarketplaces": {
    "superpowers-extended-cc-marketplace": {
      "source": {
        "source": "github",
        "repo": "pcvelz/superpowers"
      },
      "autoUpdate" : true
    }
  }
}'
AUTO_ON_FIRST='{"extraKnownMarketplaces":{"superpowers-extended-cc-marketplace":{"autoUpdate":true,'"$SOURCE"'}}}'
AUTO_OFF='{"extraKnownMarketplaces":{"superpowers-extended-cc-marketplace":{'"$SOURCE"',"autoUpdate":false}}}'
OTHER_ON='{"enabledPlugins":{"superpowers-extended-cc@superpowers-extended-cc-marketplace":true},"extraKnownMarketplaces":{"superpowers-extended-cc-marketplace":{'"$SOURCE"'},"other-marketplace":{'"$SOURCE"',"autoUpdate":true}}}'
OTHER_ON_PRETTY='{
  "extraKnownMarketplaces": {
    "superpowers-extended-cc-marketplace": {
      "source": {
        "source": "github"
      }
    },
    "other-marketplace": {
      "source": {
        "source": "github"
      },
      "autoUpdate": true
    }
  }
}'
DEAD='{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"\"${CLAUDE_PLUGIN_ROOT}/hooks/check-onboard-drift\""}]}]}}'
ABSOLUTE='{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"/opt/plugin/hooks/check-onboard-drift"}]}]}}'

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

pass() { echo "  [PASS] $1"; }

fail() {
    echo "  [FAIL] $1"
    echo "         exit=$RC stderr: $(head -3 "$WORK/stderr" | tr '\n' ' ')"
    FAILED=$((FAILED + 1))
}

# run_start PLUGIN-ROOT SHELL [env-overrides...] runs that plugin's
# session-start in CASE_DIR; sets RC, writes $WORK/stdout and $WORK/stderr.
run_start() {
    local root="$1" shell="$2"; shift 2
    (cd "$CASE_DIR" && env -i PATH="$PATH" HOME="$CASE_HOME" CLAUDE_PLUGIN_ROOT="$root" "$@" \
        "$shell" "$root/hooks/session-start") >"$WORK/stdout" 2>"$WORK/stderr" </dev/null && RC=0 || RC=$?
}

# The bytes session-start prints with no optional config file, built here and
# not by the hook.
python3 - "$REPO_ROOT/skills/using-superpowers/SKILL.md" "$WORK/expected" <<'PY'
import sys
with open(sys.argv[1], "rb") as f:
    skill = f.read().rstrip(b"\n")
for old, new in ((b"\\", b"\\\\"), (b'"', b'\\"'), (b"\n", b"\\n"), (b"\r", b"\\r"), (b"\t", b"\\t")):
    skill = skill.replace(old, new)
context = (rb"<EXTREMELY_IMPORTANT>\nYou have superpowers.\n\n**Below is the full content of your "
           rb"'superpowers-extended-cc:using-superpowers' skill - your introduction to using skills. "
           rb"For all other skills, use the 'Skill' tool:**\n\n" + skill + rb"\n\n\n</EXTREMELY_IMPORTANT>")
with open(sys.argv[2], "wb") as f:
    f.write(b'{\n  "hookSpecificOutput": {\n    "hookEventName": "SessionStart",\n    "additionalContext": "'
            + context + b'"\n  }\n}\n')
PY

# Writes the injected context to $WORK/context; fails on invalid JSON.
read_context() {
    python3 -c 'import json, sys
sys.stdout.write(json.load(sys.stdin)["hookSpecificOutput"]["additionalContext"])' \
        <"$WORK/stdout" >"$WORK/context" 2>/dev/null
}

assert_plain() {
    if [ "$RC" -eq 0 ] && [ ! -s "$WORK/stderr" ] && cmp -s "$WORK/expected" "$WORK/stdout"; then
        pass "$1"
    else
        fail "$1 - output differs from the plain envelope"
    fi
}

assert_no_marker() {
    if [ -e "$CASE_HOME/check-ran" ]; then fail "$1 - check was started"; else pass "$1"; fi
}

assert_valid() {
    if [ "$RC" -eq 0 ] && read_context; then pass "$1"; else fail "$1"; fi
}

# assert_context LABEL NEEDLE / assert_context_lacks LABEL NEEDLE
assert_context() {
    if [ "$RC" -eq 0 ] && read_context && grep -qF -- "$2" "$WORK/context"; then
        pass "$1"
    else
        fail "$1 - context missing: $2"
    fi
}

assert_context_lacks() {
    if [ "$RC" -eq 0 ] && read_context && ! grep -qF -- "$2" "$WORK/context"; then
        pass "$1"
    else
        fail "$1 - context must not hold: $2"
    fi
}

# Plain output from the real plugin, and no check started in the marker copy.
assert_untriggered() {
    run_start "$REPO_ROOT" "$BASH_BIN"
    assert_plain "$1: plain output"
    run_start "$MARKER_PLUGIN" "$BASH_BIN"
    assert_no_marker "$1: check not started"
}

CLEANUP='<onboarding-cleanup-available>'
UPDATE='<onboarding-update-available>'

# ---------------------------------------------------------------------------
# No trigger
# ---------------------------------------------------------------------------

new_case no-settings
user_workflow '{"commitStrategy":"per-task"}'
assert_untriggered "no settings file"

new_case other-min
user_settings "$OTHER_ON"
user_workflow '{"commitStrategy":"per-task"}'
assert_untriggered "only another marketplace auto-updates (minified)"

new_case other-pretty
user_settings "$OTHER_ON_PRETTY"
user_workflow '{"commitStrategy":"per-task"}'
assert_untriggered "only another marketplace auto-updates (pretty)"

new_case auto-off
user_settings "$AUTO_OFF"
user_workflow '{"commitStrategy":"per-task"}'
assert_untriggered "our marketplace with autoUpdate false"

new_case absolute
user_settings "$ABSOLUTE"
assert_untriggered "entry with an absolute script path"
run_start "$REPO_ROOT" "$BASH_BIN"
assert_context_lacks "entry with an absolute script path: no cleanup sentence" "$CLEANUP"

# ---------------------------------------------------------------------------
# Auto-update on
# ---------------------------------------------------------------------------

for form in AUTO_ON AUTO_ON_PRETTY AUTO_ON_FIRST; do
    new_case "$form"
    user_settings "${!form}"
    user_workflow '{"commitStrategy":"per-task"}'
    run_start "$REPO_ROOT" "$BASH_BIN"
    assert_context "$form: missing key is named" "workflow.json: visualCompanion"
    assert_context_lacks "$form: no cleanup sentence" "$CLEANUP"
    run_start "$MARKER_PLUGIN" "$BASH_BIN"
    if [ -e "$CASE_HOME/check-ran" ]; then pass "$form: check started"; else fail "$form: check not started"; fi
done

new_case auto-absolute
user_settings "${AUTO_ON%\}},${ABSOLUTE#\{}"
user_workflow '{"commitStrategy":"per-task"}'
run_start "$REPO_ROOT" "$BASH_BIN"
assert_context "auto-update and absolute entry: missing key is named" "workflow.json: visualCompanion"
assert_context_lacks "auto-update and absolute entry: no cleanup sentence" "$CLEANUP"

new_case auto-complete
user_settings "$AUTO_ON"
user_workflow '{"commitStrategy":"per-task","visualCompanion":"just-in-time"}'
run_start "$REPO_ROOT" "$BASH_BIN"
assert_plain "auto-update with both keys on their defaults: plain output"

new_case auto-project
git init -q "$CASE_DIR"
mkdir -p "$CASE_DIR/.claude" "$CASE_DIR/frontend/src"
printf '%s\n' "$AUTO_ON" > "$CASE_DIR/.claude/settings.json"
user_workflow '{"commitStrategy":"per-task"}'
CASE_DIR="$CASE_DIR/frontend/src"
run_start "$REPO_ROOT" "$BASH_BIN"
assert_context "auto-update only in the repo settings, from a subfolder: key is named" "workflow.json: visualCompanion"

# ---------------------------------------------------------------------------
# Dead entry
# ---------------------------------------------------------------------------

new_case dead
user_settings "$DEAD"
run_start "$REPO_ROOT" "$BASH_BIN"
assert_context "dead entry: cleanup sentence" "check-onboard-drift"
assert_context "dead entry: names the command" "/superpowers-extended-cc:onboard"
assert_context_lacks "dead entry without config files: no update sentence" "onboarding-update-available"

new_case dead-and-drift
user_settings "$DEAD"
user_workflow '{"commitStrategy":"per-task"}'
run_start "$REPO_ROOT" "$BASH_BIN"
assert_context "dead entry with drift: update sentence" "$UPDATE"
assert_context "dead entry with drift: cleanup sentence" "$CLEANUP"

new_case dead-no-manifest
user_settings "$DEAD"
make_plugin no-manifest
cp "$REPO_ROOT/hooks/check-onboard-drift" "$PLUGIN/hooks/"
rm "$PLUGIN/hooks/onboard-features.json"
run_start "$PLUGIN" "$BASH_BIN"
assert_context "dead entry without a manifest: cleanup sentence" "$CLEANUP"

new_case config-dir
mkdir -p "$WORK/config-dir/claude-config"
printf '%s\n' "$DEAD" > "$WORK/config-dir/claude-config/settings.json"
run_start "$REPO_ROOT" "$BASH_BIN" CLAUDE_CONFIG_DIR="$WORK/config-dir/claude-config"
assert_context "dead entry only in CLAUDE_CONFIG_DIR: cleanup sentence" "$CLEANUP"

# ---------------------------------------------------------------------------
# Failing check and unreadable settings
# ---------------------------------------------------------------------------

new_case check-missing
user_settings "$AUTO_ON"
make_plugin missing
run_start "$PLUGIN" "$BASH_BIN"
assert_plain "check script missing: plain output"

new_case check-half
user_settings "$AUTO_ON"
make_plugin half 'printf "<onboarding-upd"; exit 1'
run_start "$PLUGIN" "$BASH_BIN"
assert_plain "check prints half a line and fails: plain output"

new_case check-noisy
user_settings "$AUTO_ON"
make_plugin noisy 'echo LINE-FROM-CHECK; echo noise >&2'
run_start "$PLUGIN" "$BASH_BIN"
assert_context "check also writes to stderr: line is used" "LINE-FROM-CHECK"
if [ -s "$WORK/stderr" ]; then fail "check also writes to stderr: hook stderr empty"; else pass "check also writes to stderr: hook stderr empty"; fi

new_case settings-folder
mkdir "$CASE_HOME/.claude/settings.json"
run_start "$REPO_ROOT" "$BASH_BIN"
assert_plain "settings file is a folder: plain output"

new_case settings-unreadable
user_settings "$DEAD"
chmod 000 "$CASE_HOME/.claude/settings.json"
if [ -r "$CASE_HOME/.claude/settings.json" ]; then
    echo "  [SKIP] unreadable settings file (root, or Windows, can still read it)"
else
    run_start "$REPO_ROOT" "$BASH_BIN"
    assert_plain "settings file unreadable: plain output"
fi

# ---------------------------------------------------------------------------
# HOME unset
# ---------------------------------------------------------------------------

new_case no-home
git init -q "$CASE_DIR"
mkdir -p "$CASE_DIR/docs/superpowers"
echo '{"mechanical":"haiku","standard":"sonnet","frontier":"inherit"}' > "$CASE_DIR/docs/superpowers/model-routing.json"
echo '{"commitStrategy":"per-task"}' > "$CASE_DIR/docs/superpowers/workflow.json"
(cd "$CASE_DIR" && env -i PATH="$PATH" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" \
    "$BASH_BIN" "$REPO_ROOT/hooks/session-start") >"$WORK/stdout" 2>"$WORK/stderr" </dev/null && RC=0 || RC=$?
assert_valid "HOME unset with project config files: valid JSON"
if [ -s "$WORK/stderr" ]; then fail "HOME unset: stderr empty"; else pass "HOME unset: stderr empty"; fi

# With both keys in the project file the check has nothing to say.
echo '{"commitStrategy":"per-task","visualCompanion":"just-in-time"}' > "$CASE_DIR/docs/superpowers/workflow.json"
(cd "$CASE_DIR" && env -i PATH="$PATH" "$BASH_BIN" "$REPO_ROOT/hooks/check-onboard-drift") \
    >"$WORK/stdout" 2>"$WORK/stderr" </dev/null && RC=0 || RC=$?
if [ "$RC" -eq 0 ] && [ ! -s "$WORK/stdout" ] && [ ! -s "$WORK/stderr" ]; then
    pass "HOME unset: check is silent, exit 0"
else
    fail "HOME unset: check is silent, exit 0"
fi

# ---------------------------------------------------------------------------
# Empty PATH and zsh
# ---------------------------------------------------------------------------

new_case no-path
user_settings "$DEAD"
run_start "$REPO_ROOT" "$BASH_BIN" PATH=/nonexistent
assert_valid "dead entry with an empty PATH: valid JSON"
if [ -s "$WORK/stderr" ]; then fail "dead entry with an empty PATH: stderr empty"; else pass "dead entry with an empty PATH: stderr empty"; fi

if ZSH_BIN=$(command -v zsh); then
    new_case zsh-dead
    user_settings "$DEAD"
    run_start "$REPO_ROOT" "$ZSH_BIN"
    assert_valid "dead entry under zsh: valid JSON"

    new_case zsh-auto
    user_settings "$AUTO_ON_PRETTY"
    user_workflow '{"commitStrategy":"per-task"}'
    run_start "$REPO_ROOT" "$ZSH_BIN"
    assert_context "auto-update under zsh: missing key is named" "workflow.json: visualCompanion"
else
    echo "  [SKIP] zsh not installed"
fi

echo ""
if [ "$FAILED" -ne 0 ]; then
    echo "=== $FAILED test(s) failed ==="
    exit 1
fi
echo "=== all tests passed ==="
