#!/usr/bin/env bash
# bump_tracked_subpackages must skip a sub-package that is not a registered
# submodule on the current tier (nested repo in the shared working tree, but no
# gitlink in HEAD and/or no .gitmodules entry), never adding an orphan gitlink,
# while a registered submodule is still bumped. No network; gh is not needed
# (subpackage_tracking_require_ci: false).
# Usage: bash custom_git_setup/scripts/tests/test_autotrack_skips_unregistered_submodule.sh
set -u

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/hummingbot-branch-tracking.sh"

log_operation() { echo "$*"; }
log_warning() { echo "$*"; }
log_error() { echo "$*"; }
log_section() { echo "$*"; }
log_result() { echo "$*"; }

# shellcheck disable=SC1090
for fn in read_subpackage_tracking bump_tracked_subpackages; do
    source <(sed -n "/^${fn}() {/,/^}/p" "$SCRIPT")
    if ! declare -F "$fn" >/dev/null; then
        echo "FAIL could not load $fn from $SCRIPT"
        exit 1
    fi
done
COMMON="$(dirname "$SCRIPT")/common.sh"
source <(sed -n "/^git_lock_retry() {/,/^}/p" "$COMMON")
sleep() { :; }
wait_for_index_lock() { return 1; }

TMPDIR_T="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_T"' EXIT

fails=0
pass() { echo "PASS $1"; }
fail() { echo "FAIL $1"; fails=$((fails + 1)); }

export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
export GIT_CONFIG_COUNT=2
export GIT_CONFIG_KEY_0=protocol.file.allow GIT_CONFIG_VALUE_0=always
export GIT_CONFIG_KEY_1=commit.gpgsign GIT_CONFIG_VALUE_1=false

git() {
    if [ "${1:-}" = "commit" ]; then
        local a=() x
        for x in "$@"; do [ "$x" = "--gpg-sign" ] || a+=("$x"); done
        command git "${a[@]}"
        return
    fi
    command git "$@"
}

# make_origin <name>: bare origin with one commit on main; sets ORIG_<name>_C1 via echo.
make_origin() {
    command git init -q -b main --bare "$TMPDIR_T/$1.git"
    command git clone -q "$TMPDIR_T/$1.git" "$TMPDIR_T/$1.work" 2>/dev/null
    (cd "$TMPDIR_T/$1.work" && echo 1 > f.txt && command git add f.txt \
        && command git commit -q -m c1 && command git push -q origin main)
}
advance_origin() {
    (cd "$TMPDIR_T/$1.work" && echo 2 >> f.txt && command git commit -q -am c2 \
        && command git push -q origin main)
}

make_origin reg
make_origin orph

# Superproject: "reg" is a registered submodule; "orph" is a nested clone in the
# working tree with no gitlink in HEAD and no .gitmodules entry.
command git init -q -b main "$TMPDIR_T/parent"
cd "$TMPDIR_T/parent" || exit 1
echo p > p.txt
command git add p.txt
command git commit -q -m init
command git submodule add -q -b main "$TMPDIR_T/reg.git" sub-packages/reg
command git commit -q -m "pin reg"
command git clone -q "$TMPDIR_T/orph.git" sub-packages/orph 2>/dev/null
advance_origin reg
advance_origin orph

BRANCH_CONFIG="$TMPDIR_T/branches.yaml"
printf 'subpackage_tracking_require_ci: false\nsubpackage_tracking:\n  orph: main\n  reg: main\n' > "$BRANCH_CONFIG"

before_orph_head="$(command git -C sub-packages/orph rev-parse HEAD)"
out="$(bump_tracked_subpackages overlay 2>&1)"
rc=$?
reg_new="$(command git -C "$TMPDIR_T/reg.work" rev-parse HEAD)"

if [ "$rc" -eq 0 ] \
    && printf '%s' "$out" | grep -q "auto-track: skip sub-packages/orph on overlay: not a registered submodule on this tier"; then
    pass "unregistered sub-package skipped with log line"
else
    fail "skip log rc=$rc out='$out'"
fi

if ! command git rev-parse --verify -q HEAD:sub-packages/orph >/dev/null \
    && ! command git ls-files --stage -- sub-packages/orph | grep -q . \
    && ! printf '%s' "$out" | grep -q "HEAD:su"; then
    pass "no orphan gitlink added or committed"
else
    fail "orphan gitlink present: $(command git ls-files --stage -- sub-packages/orph)"
fi

if [ "$(command git -C sub-packages/orph rev-parse HEAD)" = "$before_orph_head" ]; then
    pass "unregistered nested repo left untouched"
else
    fail "unregistered nested repo was modified"
fi

if [ "$(command git rev-parse HEAD:sub-packages/reg)" = "$reg_new" ]; then
    pass "registered submodule still bumped"
else
    fail "registered submodule not bumped (want $reg_new, got $(command git rev-parse HEAD:sub-packages/reg))"
fi

# Gitlink in HEAD but .gitmodules entry missing: also skipped.
command git rm -q --cached -f .gitmodules 2>/dev/null
rm -f .gitmodules
command git commit -q -m "drop .gitmodules"
advance_origin reg
head_before="$(command git rev-parse HEAD)"
out="$(bump_tracked_subpackages overlay 2>&1)"
if printf '%s' "$out" | grep -q "skip sub-packages/reg on overlay" \
    && [ "$(command git rev-parse HEAD)" = "$head_before" ]; then
    pass "gitlink without .gitmodules entry skipped, no commit"
else
    fail "missing .gitmodules case out='$out'"
fi

[ "$fails" -eq 0 ]
