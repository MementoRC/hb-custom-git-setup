#!/usr/bin/env bash
# Harness for resolve_overlay_infra_pyproject_deps (D3). Extracts the function
# from the tracking script via sed (the script runs main() on source).
# Usage: bash scripts/tests/test_overlay_infra_pyproject_deps.sh
set -u

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/hummingbot-branch-tracking.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

LOG="$TMP/log.txt"
log_operation() { echo "$*" >> "$LOG"; }
log_error() { echo "ERR $*" >> "$LOG"; }
# shellcheck disable=SC1090
source <(sed -n "/^resolve_overlay_infra_pyproject_deps() {/,/^}/p" "$SCRIPT")

fail=0
check() {  # check <name> <expected rc> <actual rc>
    if [ "$2" -eq "$3" ]; then echo "PASS $1"; else echo "FAIL $1 (expected rc=$2 got rc=$3)"; fail=1; fi
}

BASE='[project]
name = "x"
requires-python = ">=3.10"
dependencies = [
    "aaa",
    "bbb",
]

[tool.foo]
level = 1
'
# infra: deps list replaced by comments
INFRA='[project]
name = "x"
requires-python = ">=3.10"
# deps owned by pixi
# (conda)
# see pixi.toml

[tool.foo]
level = 1
'

# make_case <dir> <upstream pyproject body>: overlay branch = upstream edit,
# infra branch = INFRA; leaves a merge of infra into overlay in progress.
make_case() {
    local d="$1" upstream="$2" infra="${3:-$INFRA}"
    git init -q -b overlay "$d"
    (
        cd "$d" || exit 1
        git config user.email t@t; git config user.name t; git config commit.gpgsign false
        printf '%s' "$BASE" > pyproject.toml
        git add pyproject.toml; git commit -q -m base
        git checkout -q -b _for_overlay/infra
        printf '%s' "$infra" > pyproject.toml
        git commit -q -am infra
        git checkout -q overlay
        printf '%s' "$upstream" > pyproject.toml
        git commit -q -am upstream
        git merge -q --no-ff --no-edit _for_overlay/infra >/dev/null 2>&1
        true
    )
}

# 1. both sides edit the dependencies list -> resolved to infra, merge committed
UP1="${BASE/\"bbb\",/\"bbb\",
    \"ccc\",}"
make_case "$TMP/c1" "$UP1"
( cd "$TMP/c1" && resolve_overlay_infra_pyproject_deps overlay _for_overlay/infra ); rc=$?
check "deps_only: resolver rc" 0 "$rc"
( cd "$TMP/c1"
  [ ! -f .git/MERGE_HEAD ] && ! grep -q '^<<<<<<<' pyproject.toml \
    && grep -q 'deps owned by pixi' pyproject.toml && ! grep -q 'ccc' pyproject.toml \
    && python3 -c 'import tomllib;tomllib.load(open("pyproject.toml","rb"))' \
    && [ "$(git rev-list --parents -n1 HEAD | wc -w)" -eq 3 ] ); check "deps_only: result committed, infra side" 0 $?
grep -q 'AUTO-RESOLVED overlay infra pyproject deps hunk (D3)' "$LOG"; check "deps_only: logged" 0 $?

# 2. conflict outside dependencies (requires-python) -> not resolved
UP2="${BASE/>=3.10/>=3.11}"
make_case "$TMP/c2" "$UP2" "${INFRA/>=3.10/>=3.12}"
( cd "$TMP/c2" && resolve_overlay_infra_pyproject_deps overlay _for_overlay/infra ); rc=$?
check "outside_deps: resolver rc" 1 "$rc"
( cd "$TMP/c2" && [ -f .git/MERGE_HEAD ] && grep -q '^<<<<<<<' pyproject.toml ); check "outside_deps: merge state untouched" 0 $?

# 3. deps hunk AND a second conflict elsewhere in the file -> not resolved
UP3="${UP1/level = 1/level = 2}"
make_case "$TMP/c3" "$UP3" "${INFRA/level = 1/level = 3}"
( cd "$TMP/c3" && resolve_overlay_infra_pyproject_deps overlay _for_overlay/infra ); rc=$?
check "deps_plus_other_hunk: resolver rc" 1 "$rc"

# 4. wrong target/branch -> not applicable
( cd "$TMP/c1" && resolve_overlay_infra_pyproject_deps modular _for_overlay/infra ); check "wrong_target" 1 $?

exit $fail
