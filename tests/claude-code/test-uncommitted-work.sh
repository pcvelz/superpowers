#!/usr/bin/env bash
# Tests for work that stays uncommitted (#56): scripts/worktree-snapshot names
# the working tree as a git tree without touching index, HEAD or branches,
# scripts/review-package --uncommitted packages the changes since a BASE, and
# executing-plans' task-done never records a range without commits.
set -euo pipefail

# A session's own project and config folders must not leak into the test.
unset CLAUDE_PROJECT_DIR CLAUDE_CONFIG_DIR
# Nor may git's own variables: a pre-commit hook runs this suite with
# GIT_INDEX_FILE set, which would point the repos below at another index.
# shellcheck disable=SC2046 # one word per variable name
unset $(git rev-parse --local-env-vars)

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SDD_SCRIPTS="$REPO_ROOT/skills/subagent-driven-development/scripts"
EP_SCRIPTS="$REPO_ROOT/skills/executing-plans/scripts"

FAILURES=0
TEST_ROOT=""

pass() { echo "  [PASS] $1"; }
fail() {
    echo "  [FAIL] $1"
    FAILURES=$((FAILURES + 1))
}

cleanup() {
    if [[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]]; then
        rm -rf "$TEST_ROOT"
    fi
}

# Run a command in the repo; sets rc, out (stdout) and err (stderr).
run() {
    rc=0
    out="$(cd "$repo" && "$@" 2>"$TEST_ROOT/stderr")" || rc=$?
    err="$(cat "$TEST_ROOT/stderr")"
}

# check DESCRIPTION COMMAND... : pass when the command succeeds.
check() {
    local description="$1"
    shift
    if "$@"; then
        pass "$description"
    else
        fail "$description"
        echo "    exit: ${rc:-}"
        echo "    stdout: ${out:-}"
        echo "    stderr: ${err:-}"
    fi
}

has() { [[ -f "$1" ]] && grep -qF -- "$2" "$1"; }
lacks() { [[ -f "$1" ]] && ! grep -qF -- "$2" "$1"; }

# The package path and snapshot id from the last review-package run.
package() { local p=${out#wrote }; printf '%s' "${p%%: uncommitted work*}"; }
snapshot_id() { printf '%s\n' "$out" | sed -n 's/^snapshot: //p'; }

# Index checksum first: git status may refresh the index itself.
state() {
    cksum < "$repo/.git/index"
    git -C "$repo" status --porcelain
    git -C "$repo" rev-parse HEAD
    git -C "$repo" for-each-ref
}

main() {
    echo "=== Test: uncommitted work ==="

    TEST_ROOT="$(mktemp -d)"
    trap cleanup EXIT

    git init -q -b main "$TEST_ROOT/a repo"
    repo="$(cd "$TEST_ROOT/a repo" && git rev-parse --show-toplevel)"
    # Same spelling as the scripts print: C:/... from cygpath -m on Windows,
    # plain pwd elsewhere.
    repo="$(cd "$repo" && if command -v cygpath >/dev/null 2>&1; then cygpath -m "$PWD"; else pwd; fi)"
    local git_id=(-c user.email=t@example.com -c user.name=t -c commit.gpgsign=false)

    printf '# Plan\n\n## Task 1: First thing\n\nDo it.\n' > "$repo/plan.md"
    echo keep > "$repo/keep.txt"
    echo gone > "$repo/gone.txt"
    echo ignored.log > "$repo/.gitignore"
    ( cd "$repo" && git add plan.md keep.txt gone.txt .gitignore && git "${git_id[@]}" commit -qm fixture )
    local base
    base="$(git -C "$repo" rev-parse HEAD)"

    # --- issue #56: uncommitted work on the commit-range path ---
    echo a > "$repo/a.txt"
    run "$SDD_SCRIPTS/review-package" plan.md "$base" HEAD
    check "empty range exits 3 and names --uncommitted and the working tree" \
        test "$rc:$([[ "$err" == *"empty commit range"*"--uncommitted"*"working tree"* ]] && echo named)" = "3:named"

    run "$SDD_SCRIPTS/review-package" --uncommitted plan.md "$base"
    check "--uncommitted packages the new file" has "$(package)" "+a"
    local printed="^wrote .*: uncommitted work, [0-9]+ bytes"$'\n'"snapshot: ([0-9a-f]{40}|[0-9a-f]{64})\$"
    check "--uncommitted prints the package line and the full snapshot id" \
        test "$rc:$([[ "$out" =~ $printed ]] && echo ok)" = "0:ok"
    check "a commit BASE without commits since says so" has "$(package)" "(none - everything is uncommitted)"

    # --- a snapshot as BASE holds only the later changes ---
    run "$SDD_SCRIPTS/worktree-snapshot"
    local s1=$out
    check "worktree-snapshot exits 0 and prints a tree id" \
        test "$rc:$(git -C "$repo" cat-file -t "$s1" 2>/dev/null)" = "0:tree"
    echo changed >> "$repo/keep.txt"
    rm "$repo/gone.txt"
    echo b > "$repo/b.txt"
    echo secret > "$repo/ignored.log"
    run "$SDD_SCRIPTS/review-package" --uncommitted plan.md "$s1"
    local first
    first="$(package)"
    check "snapshot BASE: changed file is in the package" has "$first" "+++ b/keep.txt"
    check "snapshot BASE: deleted file is in the package" has "$first" "--- a/gone.txt"
    check "snapshot BASE: new file is in the package" has "$first" "+++ b/b.txt"
    check "snapshot BASE: earlier task's file is not in the package" lacks "$first" "a.txt"
    check "ignored files never appear" lacks "$first" "ignored.log"

    # --- re-review from the printed snapshot ---
    local s2
    s2="$(snapshot_id)"
    echo fix >> "$repo/b.txt"
    run "$SDD_SCRIPTS/review-package" --uncommitted plan.md "$s2"
    local second
    second="$(package)"
    check "re-review gets a different file" test "$rc:$([[ "$second" != "$first" ]] && echo new)" = "0:new"
    check "re-review holds the edit" has "$second" "+fix"
    check "re-review holds only that edit" test "$(grep -c '^diff --git' "$second")" = 1

    # --- commit BASE with one commit and one uncommitted file ---
    ( cd "$repo" && git add keep.txt && git "${git_id[@]}" commit -qm "committed half" )
    run "$SDD_SCRIPTS/review-package" --uncommitted plan.md "$base"
    check "mixed: the package lists the commit" has "$(package)" "committed half"
    check "mixed: the committed change is in the diff" has "$(package)" "+changed"
    check "mixed: the uncommitted file is in the diff" has "$(package)" "+++ b/b.txt"

    # --- refusals ---
    local stray
    stray="$(echo stray | git -C "$repo" "${git_id[@]}" commit-tree "HEAD^{tree}")"
    run "$SDD_SCRIPTS/review-package" --uncommitted plan.md "$stray"
    check "a commit BASE that is no ancestor of HEAD exits 3" test "$rc" = 3

    run "$SDD_SCRIPTS/worktree-snapshot"
    local now=$out
    run "$SDD_SCRIPTS/review-package" --uncommitted plan.md "$now"
    check "nothing changed since BASE exits 3 and says no changes" \
        test "$rc:$([[ "$err" == *"no changes"* ]] && echo said)" = "3:said"

    run "$SDD_SCRIPTS/review-package" --uncommitted plan.md nonsense
    check "a bad BASE exits 2" test "$rc:$([[ "$err" == *"bad BASE"* ]] && echo said)" = "2:said"

    # --- a snapshot BASE with a commit after it ---
    run "$SDD_SCRIPTS/worktree-snapshot"
    local s3=$out
    echo later > "$repo/later.txt"
    ( cd "$repo" && git add later.txt && git "${git_id[@]}" commit -qm "after the snapshot" )
    run "$SDD_SCRIPTS/review-package" --uncommitted plan.md "$s3"
    check "snapshot BASE: commits are reported as not listed" has "$(package)" "(not listed - BASE is a snapshot)"
    check "snapshot BASE: no claim that everything is uncommitted" lacks "$(package)" "everything is uncommitted"
    check "snapshot BASE: a change committed since is in the diff" has "$(package)" "+++ b/later.txt"

    # --- an explicit relative OUTFILE ---
    run "$SDD_SCRIPTS/review-package" --uncommitted plan.md "$base" out.diff
    check "a relative OUTFILE is written there and printed as given" \
        test "$rc:$(package):$([[ -s "$repo/out.diff" ]] && echo written)" = "0:out.diff:written"
    rm -f "$repo/out.diff"

    # --- -C DIR from another folder, options in either order ---
    mkdir "$TEST_ROOT/elsewhere"
    rc=0
    out="$(cd "$TEST_ROOT/elsewhere" && "$SDD_SCRIPTS/review-package" -C "$repo" --uncommitted plan.md "$base" 2>&1)" || rc=$?
    check "-C DIR --uncommitted works from another folder" test "$rc" = 0
    rc=0
    out="$(cd "$TEST_ROOT/elsewhere" && "$SDD_SCRIPTS/review-package" --uncommitted -C "$repo" plan.md "$base" 2>&1)" || rc=$?
    check "--uncommitted -C DIR works from another folder" test "$rc" = 0
    rc=0
    out="$(cd "$TEST_ROOT/elsewhere" && "$SDD_SCRIPTS/worktree-snapshot" 2>&1)" || rc=$?
    check "worktree-snapshot outside a repository exits 2" test "$rc" = 2

    # --- index, status, HEAD and refs stay as they were ---
    echo staged > "$repo/staged.txt"
    git -C "$repo" add staged.txt
    local before
    before="$(state)"
    run "$SDD_SCRIPTS/worktree-snapshot"
    check "a snapshot changes neither index, status, HEAD nor refs" test "$rc:$(state)" = "0:$before"
    run "$SDD_SCRIPTS/review-package" --uncommitted plan.md "$base"
    check "a package changes neither index, status, HEAD nor refs" test "$rc:$(state)" = "0:$before"

    # --- a failing git add ---
    git init -q "$repo/nested"
    echo n > "$repo/nested/n.txt"
    run "$SDD_SCRIPTS/worktree-snapshot"
    check "a nested repository without commits fails with git's message" \
        test "$([[ "$rc" -ne 0 && -z "$out" && "$err" == *"nested"* ]] && echo ok)" = ok
    rm -rf "$repo/nested"

    # --- a linked worktree packages its own changes only ---
    local wt="$TEST_ROOT/a worktree" wt_index indexes
    git -C "$repo" worktree add -q "$wt" -b wt-feature
    wt_index="$(git -C "$wt" rev-parse --git-path index)"
    echo in-worktree > "$wt/wt.txt"
    echo in-main > "$repo/main-only.txt"
    indexes="$(cksum < "$repo/.git/index"; cksum < "$wt_index")"
    rc=0
    out="$(cd "$wt" && "$SDD_SCRIPTS/review-package" --uncommitted plan.md HEAD 2>&1)" || rc=$?
    check "worktree: its change is in the package" has "$(package)" "+++ b/wt.txt"
    check "worktree: the main checkout's change is not" lacks "$(package)" "main-only.txt"
    check "worktree: both index files stay as they were" \
        test "$(cksum < "$repo/.git/index"; cksum < "$wt_index")" = "$indexes"
    rm -f "$repo/main-only.txt"

    # --- a same-size edit in the second the index was written ---
    # git rereads such a file only while the index is no newer than the file,
    # so the temporary index has to keep the real one's timestamp.
    # core.trustctime=false leaves mtime and size as the only hints.
    git init -q -b main "$TEST_ROOT/racy"
    ( cd "$TEST_ROOT/racy" && git config core.trustctime false \
        && echo one > f && touch -t 202001010000 f && git add f \
        && git "${git_id[@]}" commit -qm fixture \
        && echo two > f && touch -t 202001010000 f .git/index )
    rc=0
    out="$(cd "$TEST_ROOT/racy" && "$SDD_SCRIPTS/worktree-snapshot" 2>&1)" || rc=$?
    check "a same-size edit with an unchanged timestamp is in the snapshot" \
        test "$(git -C "$TEST_ROOT/racy" show "$out:f" 2>/dev/null)" = two

    # --- task-done: the ledger line ---
    local ledger="$repo/.superpowers/sdd/plan/progress.md" head
    head="$(git -C "$repo" rev-parse HEAD)"
    run "$EP_SCRIPTS/task-done" plan.md 1 "$head" -- true
    check "task-done with HEAD still at BASE records the working tree" \
        has "$ledger" "Task 1: complete (working tree, tests: true → exit 0 (no output), log: task-1-tests.log)"

    run "$SDD_SCRIPTS/worktree-snapshot"
    run "$EP_SCRIPTS/task-done" plan.md 2 "$out" -- true
    check "task-done with a snapshot as BASE records the working tree" \
        has "$ledger" "Task 2: complete (working tree, tests: true → exit 0 (no output), log: task-2-tests.log)"

    ( cd "$repo" && git "${git_id[@]}" commit -qm "task 3" )
    local head2
    head2="$(git -C "$repo" rev-parse HEAD)"
    run "$EP_SCRIPTS/task-done" plan.md 3 "$head" -- true
    check "task-done after a commit records the commit range" \
        has "$ledger" "Task 3: complete (commits ${head:0:7}..${head2:0:7}, tests: true → exit 0 (no output), log: task-3-tests.log)"

    echo
    if [[ "$FAILURES" -eq 0 ]]; then
        echo "PASS"
    else
        echo "FAIL ($FAILURES)"
        exit 1
    fi
}

main "$@"
