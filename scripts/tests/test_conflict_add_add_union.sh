#!/usr/bin/env bash
# Harness for conflict_is_pure_add_add / resolve_pure_add_add_union.
# The tracking script runs main() on source, so extract the functions via sed.
# Usage: bash scripts/tests/test_conflict_add_add_union.sh
set -u

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/hummingbot-branch-tracking.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

for fn in _modular_f_diagnostics conflict_is_pure_add_add resolve_pure_add_add_union; do
    # shellcheck disable=SC1090
    source <(sed -n "/^${fn}() {/,/^}/p" "$SCRIPT")
    declare -F "$fn" >/dev/null || { echo "FAIL: $fn not extracted from $SCRIPT"; exit 1; }
done

fail=0
check() {  # check <name> <expected rc> <actual rc>
    if [ "$2" -eq "$3" ]; then echo "PASS $1"; else echo "FAIL $1 (expected rc=$2 got rc=$3)"; fail=1; fi
}

bash -n "$SCRIPT"; check "bash -n hummingbot-branch-tracking.sh" 0 $?

# mkconflict <dir> <file> <base> <ours> <theirs>   (contents via printf %b)
# Leaves <dir> mid-merge (ours = modular side checked out) with real conflict stages.
mkconflict() {
    local dir="$1" file="$2"
    git init -q -b main "$dir"
    (
        cd "$dir" || exit 1
        git config user.email t@t; git config user.name t; git config commit.gpgsign false
        printf '%b' "$3" > "$file"; git add "$file"; git commit -q -m base
        git checkout -q -b theirs; printf '%b' "$5" > "$file"; git commit -q -am theirs
        git checkout -q main; git checkout -q -b ours; printf '%b' "$4" > "$file"; git commit -q -am ours
        git merge --no-edit theirs >/dev/null 2>&1
        exit 0
    )
}

classify() {  # classify <case-dir> <file>
    ( cd "$1" || exit 9; conflict_is_pure_add_add "$2" )
}

# --- dict: two different entries after the same line ---
DICT_HEAD='class LPExecutor: pass\nclass PositionOnExchangeExecutor: pass\nclass LPAmmExecutor: pass\nclass Other: pass\n\nREGISTRY = {\n    "lp_executor": LPExecutor,\n'
DICT_TAIL='    "other": Other,\n}\n'
D="$TMP/dict"
mkconflict "$D" executor_orchestrator.py \
    "${DICT_HEAD}${DICT_TAIL}" \
    "${DICT_HEAD}    \"position_on_exchange_executor\": PositionOnExchangeExecutor,\n${DICT_TAIL}" \
    "${DICT_HEAD}    \"lp_amm_executor\": LPAmmExecutor,\n${DICT_TAIL}"
classify "$D" executor_orchestrator.py; check "dict: two different entries after same line -> 0" 0 $?
( cd "$D" && resolve_pure_add_add_union executor_orchestrator.py ); check "dict: resolver rc" 0 $?
f="$D/executor_orchestrator.py"
mod_ln=$(grep -n 'position_on_exchange_executor' "$f" | head -1 | cut -d: -f1)
ci_ln=$(grep -n 'lp_amm_executor' "$f" | head -1 | cut -d: -f1)
if [ -n "$mod_ln" ] && [ -n "$ci_ln" ] && [ "$mod_ln" -lt "$ci_ln" ] && ! grep -qE '^(<<<<<<<|=======|>>>>>>>)' "$f"; then
    check "dict: both entries present, modular first, no markers" 0 0
else
    check "dict: both entries present, modular first, no markers" 0 1
fi

# --- one side modifies an existing line (base non-empty) ---
D="$TMP/modify"
mkconflict "$D" m.py "a = 1\nb = 1\n" "a = 2\nb = 1\n" "a = 3\nb = 1\n"
classify "$D" m.py; check "modify: base non-empty hunk -> 1" 1 $?

# --- identical line on both sides plus one different line ---
D="$TMP/identical"
mkconflict "$D" i.py "x = 1\n" "x = 1\nshared = 0\nmine = 1\n" "x = 1\nshared = 0\ntheirs = 1\n"
classify "$D" i.py; check "identical shared line + different line -> 1" 1 $?

# --- non-.py file ---
D="$TMP/txt"
mkconflict "$D" foo.txt "x\n" "x\nmine\n" "x\ntheirs\n"
classify "$D" foo.txt; check "non-.py pure add/add -> 1" 1 $?

# --- union result is invalid Python ---
D="$TMP/syntax"
mkconflict "$D" s.py "x = 1\n" "x = 1\ny = (\n" "x = 1\nz = 1\n)\n"
classify "$D" s.py; check "invalid Python union (split parens) -> 1" 1 $?

# --- union introduces a NEW F811 ---
D="$TMP/f811"
mkconflict "$D" f.py "x = 1\n" "x = 1\ndef f(): return 1\n" "x = 1\ndef f(): return 2\n"
classify "$D" f.py; check "new F811 (same def name, different bodies) -> 1" 1 $?

exit $fail
