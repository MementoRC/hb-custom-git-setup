#!/usr/bin/env bash
# Harness for run_tests (extracted from hummingbot-branch-tracking.sh): a missing
# select_tests.py must be NOT RUN (return 3), never a vacuous pass (return 0).
# Usage: pixi run bt-test test_gate_selector_missing_not_run
set -u

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/hummingbot-branch-tracking.sh"

TMPDIR_T="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_T"' EXIT

fails=0
pass() { echo "PASS $1"; }
fail() { echo "FAIL $1"; fails=$((fails + 1)); }

BLUE=""
log_section() { :; }
colorize() { echo "$2"; }
log_step() { echo "STEP $*"; }
LOGGED=""
log_result() { LOGGED="$LOGGED|$1 $2"; }

# shellcheck disable=SC1090
source <(sed -n "/^run_tests() {/,/^}/p" "$SCRIPT")
if ! declare -F run_tests >/dev/null; then
    echo "FAIL could not load run_tests from $SCRIPT"
    exit 1
fi

REPO_PATH="$TMPDIR_T/repo"
mkdir -p "$REPO_PATH"
LOG_PATH="$TMPDIR_T/logs"
SCRIPT_DIR="$TMPDIR_T/scripts"
REBUILD_MODE=false

rc=0
run_tests "overlay" || rc=$?
if [ "$rc" -eq 3 ]; then pass "missing selector returns 3"; else fail "missing selector returned $rc"; fi
case "$LOGGED" in
    *"false Tests NOT RUN"*) pass "logged as NOT RUN failure" ;;
    *) fail "log was '$LOGGED'" ;;
esac

[ "$fails" -eq 0 ]
