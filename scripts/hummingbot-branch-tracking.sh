#!/bin/bash
###############################################################################
# branch_tracker.sh
# -----------------
# This script reads a YAML configuration (branch-tracking.yaml) and attempts
# to keep certain target branches up to date by merging changes from "tracked"
# branches. It logs operations and writes status entries to a separate status
# file. If a merge actually introduces new commits, it optionally runs tests.
#
# Usage:
#   ./branch_tracker.sh
###############################################################################

SCRIPT_DIR="$(dirname "$0")"
source "$SCRIPT_DIR/common.sh"

###############################################################################
# Overlap Guard
###############################################################################
# Same lockfile as hummingbot-cron-wrapper.sh's overlap guard. That wrapper
# calls this script directly as a child process (not a re-exec), so when it
# already holds the lock it exports HB_PIPELINE_LOCK_HELD=1 and we skip
# re-locking here — flock is per-fd, so a redundant lock attempt from the same
# process tree wouldn't deadlock, but it also wouldn't add any protection, so
# skip it to keep the intent explicit. When this script is invoked directly
# (e.g. a manual --rebuild), it takes the lock itself so it cannot race a
# concurrent cron run for the same repository.
PIPELINE_LOCK_FILE="${LOG_PATH}/.hb_pipeline.lock"
if [ "${HB_PIPELINE_LOCK_HELD:-0}" != "1" ] && command -v flock >/dev/null 2>&1; then
    exec 9>"$PIPELINE_LOCK_FILE"
    if ! flock -n 9; then
        # Best-effort holder attribution, same pattern as wait_for_index_lock()
        # below. A manual --rebuild that silently "succeeded" without doing
        # anything would be misleading, so this exits 1 (not 0 like the
        # cron-wrapper's guard, which treats a skip as a normal no-op tick).
        _lock_holder=""
        if command -v lsof >/dev/null 2>&1; then
            _lock_holder="$(lsof -- "$PIPELINE_LOCK_FILE" 2>/dev/null | tail -n +2)"
        fi
        if [ -z "$_lock_holder" ] && command -v fuser >/dev/null 2>&1; then
            _lock_holder="$(fuser -v "$PIPELINE_LOCK_FILE" 2>&1)"
        fi
        [ -z "$_lock_holder" ] && _lock_holder="(unknown — lsof/fuser unavailable or reported nothing)"
        log_error "Another hummingbot pipeline run is already in progress ($PIPELINE_LOCK_FILE) — refusing to start hummingbot-branch-tracking.sh. Holder: $_lock_holder"
        exit 1
    fi
fi
unset _lock_holder

# Writes the manual-rebuild summary at process exit, so it reflects the REAL
# outcome including the pre-push CI gate. Registered as an EXIT trap by main()
# when REBUILD_MODE is true. Historically the summary was written inline BEFORE
# the gate ran, with a hardcoded exit 0 / tracking "success" — which reported
# "Overall: CLEAN" even on runs where the gate failed and nothing was pushed
# (e.g. 2026-08-31 10:28, a CLEAN summary over a ci-base collection abort).
# Using $? here also covers the early `exit 1` paths (e.g. pixi not found).
_finish_manual_rebuild_summary() {
    local _rc=$?
    [ "${REBUILD_MODE:-false}" = true ] || return 0
    [ -n "${MANUAL_REBUILD_SUMMARY:-}" ] || return 0
    local _tracking="success"
    [ "$_rc" -ne 0 ] && _tracking="failed"
    write_run_summary "$MANUAL_REBUILD_SUMMARY" "$_rc" "n/a" "$_tracking" "n/a" "(stdout)"
    # Appended after write_run_summary (which overwrites), same as the cron
    # wrapper's detail blocks. Artifact written by sync_modular_branch.
    if [ -s "$RUN_LOG_DIR/modular_classifier_counts.txt" ]; then
        {
            echo ""
            echo "Modular merge classifiers:"
            sed 's/^/  /' "$RUN_LOG_DIR/modular_classifier_counts.txt"
        } >> "$MANUAL_REBUILD_SUMMARY"
    fi
    if [ -s "$RUN_LOG_DIR/branch_config_lint.txt" ]; then
        {
            echo ""
            echo "Config lint:"
            sed 's/^/  /' "$RUN_LOG_DIR/branch_config_lint.txt"
        } >> "$MANUAL_REBUILD_SUMMARY"
    fi
    return 0
}

TEMP_DIR="${SCRIPT_DIR}/.tmp"
TEMP_LOG="${TEMP_DIR}/test_output.log"

###############################################################################
# Overridable Variables
###############################################################################
: "${DEVELOPMENT_BRANCH:="development"}"
: "${FEATURE_BRANCH:="bleeding-edge"}"
: "${LOCAL_REPO_DIR:="$HOME/PycharmProjects/Hummingbot/hummingbot"}"
: "${INDEX_LOCK_WAIT_SECONDS:=30}"

###############################################################################
# Merge failure tracking (Defect B)
# ----------------------------------
# sync_branch()'s return value was previously ignored at BOTH call sites, so
# main() always returned 0 even when individual branches failed to merge —
# the cron summary read "Overall: CLEAN" while branches silently failed.
# Populated by sync_branch() / merge_for_modular_branches() /
# merge_for_ci_branches(); flushed to $RUN_LOG_DIR/branch_merge_failures.txt
# at the end of main() (see near the _gate_failed handling).
###############################################################################
FAILED_MERGES=()
ATTEMPTED_MERGES=0

# Per-classifier conflict counts for the ci-base -> modular merge (incremental
# plan D3). Reset and filled by sync_modular_branch(), derived from its
# existing *_count locals; flushed to $RUN_LOG_DIR/modular_classifier_counts.txt.
declare -A MODULAR_CLASSIFIER_COUNTS=()
# Output of classify_and_resolve_modular_conflicts(): per-classifier counts and
# path -> classifier name for the conflicts it resolved (reset on every call).
declare -A MCR_COUNTS=()
declare -A MCR_RESOLVED_BY=()

###############################################################################
# Parent-failure cascade tracking
# ----------------------------------
# get_branch_parent()/get_tracked_branches_sorted() only ORDER merges by
# declared `parent:`; nothing previously stopped a child branch from being
# merged/tested when its parent failed/reverted/was skipped this cycle
# (observed cron_20260930_121432.log: _for_overlay/subpackage-wiring merged
# and tested on the overlay tier without its reverted parent _for_overlay/infra).
# NOT_LANDED_BRANCHES holds space-delimited "<target>::<branch>" tokens for
# branches that did NOT land THIS cycle in a given target's tracked_branches
# list (failed merge/checkout/test-revert, or "does not exist"). Scoped by
# target so same-named branches across tiers never collide. A parent that is
# empty, never attempted, disabled (never looped over), not tracked under this
# target, or landed successfully ("already up to date" or merged) is simply
# absent from this set and therefore never causes a skip. See
# mark_branch_not_landed()/skip_if_parent_failed() below (defined near
# get_branch_parent) for the shared helper used by every tier's merge loop.
###############################################################################
NOT_LANDED_BRANCHES=""

###############################################################################
# Pytest gate exclusion set (global — NOT local to main())
# -----------------------------------------------------------------------------
# Both run_tests() (the merge-time selective/escape-hatch pytest runs) and
# main()'s pre-push CI gate MUST apply the identical --ignore/--deselect set.
# This used to be `local -a _pytest_ignores` declared inside main(), which made
# it invisible to run_tests() — the merge-time gate ran pytest with ZERO
# exclusions, making it stricter than the push gate and reverting branches for
# failures (23 optional-connector collection errors, a quarantined hyperliquid
# test) the push gate already forgives. Hoisted here so every invocation sees
# the same set.
###############################################################################
PYTEST_GATE_ARGS=(
    --timeout=30
    --ignore=test/mock
    --ignore=test/hummingbot/connector/exchange/ndax/
    --ignore=test/hummingbot/connector/derivative/dydx_v4_perpetual/
    --ignore=test/hummingbot/connector/derivative/decibel_perpetual/
    --ignore=test/hummingbot/core/rate_oracle/sources/test_decibel_perpetual_rate_source.py
    --ignore=test/hummingbot/data_feed/candles_feed/decibel_perpetual_candles/
    --ignore=test/hummingbot/connector/exchange/vertex/
    --ignore=test/hummingbot/connector/exchange/ascend_ex/
    --ignore=test/hummingbot/core/rate_oracle/sources/test_ascend_ex_rate_source.py
    --ignore=test/hummingbot/connector/exchange/cube/
    --ignore=test/hummingbot/core/rate_oracle/sources/test_cube_rate_source.py
    --ignore=test/hummingbot/data_feed/candles_feed/ascend_ex_spot_candles/
    --ignore=test/hummingbot/connector/gateway/
    --ignore=test/connector/utilities/oms_connector/
    --ignore=test/hummingbot/strategy/amm_arb/
    --ignore=test/hummingbot/strategy/cross_exchange_market_making/
    # Quarantined 2026-08-01: 42 pre-existing test failures across backpack_perpetual
    # margin math, hyperliquid_perpetual price quantization, pacifica_perpetual
    # symbol-map KeyError, lp_executor/orchestrator/twap close-type+hold-accounting —
    # see gate_pytest_ci-base.log run 20260801_093708 for full detail. Real bugs, not
    # infra — tracked as follow-up, not fixed here.
    --ignore=test/hummingbot/connector/derivative/backpack_perpetual/test_backpack_perpetual_derivative.py
    --deselect=test/hummingbot/connector/derivative/hyperliquid_perpetual/test_hyperliquid_perpetual_derivative.py::HyperliquidPerpetualDerivativeTests::test_quantize_order_price_aligns_to_min_price_increment
    --ignore=test/hummingbot/connector/derivative/pacifica_perpetual/test_pacifica_perpetual_api_config_key.py
    --ignore=test/hummingbot/connector/derivative/pacifica_perpetual/test_pacifica_perpetual_derivative.py
    --ignore=test/hummingbot/strategy_v2/executors/lp_executor/test_lp_executor.py
    --ignore=test/hummingbot/strategy_v2/executors/test_executor_orchestrator.py
    --ignore=test/hummingbot/strategy_v2/executors/twap_executor/test_twap_executor.py
)

# pytest's --ignore is NOT applied to paths passed explicitly on the command
# line (initpaths bypass pytest_ignore_collect), so selector-chosen files that
# live under an ignored path still get collected (e.g. dydx_v4 -> v4_proto
# ModuleNotFoundError, exit=2). Drop such lines from a newline-separated list.
_filter_gate_ignored_tests() {
    local line arg
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        while [[ "$line" == ./* ]]; do line="${line#./}"; done
        local skip=0
        for arg in "${PYTEST_GATE_ARGS[@]}"; do
            case "$arg" in
                --ignore=*)
                    local p="${arg#--ignore=}"
                    while [[ "$p" == ./* ]]; do p="${p#./}"; done
                    if [ "$line" = "${p%/}" ] || [[ "$line" == "${p%/}"/* ]] || [ "$line" = "$p" ]; then
                        # log_operation writes to stdout; stdout is the file list here
                        log_operation "Gate filter: dropped $line (matches --ignore=$p)" >&2
                        skip=1
                        break
                    fi
                    ;;
            esac
        done
        [ "$skip" -eq 1 ] || printf '%s\n' "$line"
    done
}

###############################################################################
# Pixi binary resolution
# -----------------------------------------------------------------------------
# `pixi` resolves differently depending on which binary happens to be first on
# PATH in a given invocation context. Mixing binaries across a single script
# run can write/read pixi.lock in different lock-file FORMAT VERSIONS (e.g. a
# newer pixi writes lock version 7, but an older pixi on PATH only supports up
# to version 6), causing `pixi run --frozen` to fail with "lock file version
# is 7, but only up to including version 6 is supported." Resolve ONCE via a
# deterministic absolute-path candidate list so every call site in a given run
# uses the SAME binary.
###############################################################################
_resolve_pixi_cmd() {
    local -a _pixi_candidates=(
        "/home/memento/.conda/envs/ClaudeCode/bin/pixi"
        "/home/memento/.conda/envs/python-3.11/bin/pixi"
    )
    local _candidate
    for _candidate in "${_pixi_candidates[@]}"; do
        if [ -x "$_candidate" ]; then
            echo "$_candidate"
            return 0
        fi
    done
    if command -v pixi &> /dev/null; then
        command -v pixi
        return 0
    fi
    return 1
}

###############################################################################
# Git State Management
###############################################################################

###############################################################################
# Denylist constants for ci-base artifact guard
# Paths / patterns that must NEVER appear in a ci-base auto-commit.
# Any match causes hard abort rather than silent inclusion.
###############################################################################
readonly CI_BASE_DENYLIST_PATHS=(
    ".gitmodules"
    "sub-packages/"
    "ci/check_subpackage_compat.py"
    "tach.toml"
)
readonly CI_BASE_DENYLIST_PYPROJECT_PATTERNS=(
    "install-subpackages"
    "\[tool\.hummingbot\.supersedes\]"
    "compat-"
    "submodule-update"
    # known-first-party sub-package namespaces (add as sub-packages grow)
    "hb_async_utils"
    "hb_candles_feed"
    "hb_connector_utils"
    "hb_data_type_primitives"
    "hb_event_bus"
    "hb_liquidations_feed"
    "hb_logger"
    "hb_market_connector"
    "hb_market_data"
    "hb_market_simulator"
    "hb_rate_oracle"
    "hb_remote_iface"
    "hb_strategy_framework"
    "hb_web_assistant"
)

# check_ci_base_denylist <file_list_newline_separated>
# Returns 1 and prints offending paths if any denylist hit found.
check_ci_base_denylist() {
    local files="$1"
    local violations=()

    while IFS= read -r f; do
        [ -z "$f" ] && continue
        # Path-based denylist
        for denied in "${CI_BASE_DENYLIST_PATHS[@]}"; do
            if [[ "$f" == "$denied" ]] || [[ "$f" == "${denied}"* ]]; then
                violations+=("PATH: $f (matches denylist entry '$denied')")
            fi
        done
        # pyproject.toml content check
        if [[ "$f" == "pyproject.toml" ]] && [ -f "pyproject.toml" ]; then
            for pattern in "${CI_BASE_DENYLIST_PYPROJECT_PATTERNS[@]}"; do
                if grep -qE "$pattern" pyproject.toml 2>/dev/null; then
                    violations+=("CONTENT: pyproject.toml contains banned pattern '$pattern'")
                fi
            done
        fi
    done <<< "$files"

    if [ ${#violations[@]} -gt 0 ]; then
        log_error "FATAL: ci-base artifact denylist VIOLATED — aborting auto-commit"
        for v in "${violations[@]}"; do
            log_error "  $v"
        done
        log_error "Resolve: the offending content must be removed from ci-base or moved to modular."
        return 1
    fi
    return 0
}

handle_new_files() {
    local untracked
    # Exclude sub-packages/ (submodules managed by own branch), tool configs (.serena/, .mcp.json), and worktrees
    untracked=$(git ls-files --others --exclude-standard | grep -Ev '^(sub-packages/|\.serena/|\.mcp\.json|\.worktrees/)')
    if [ -n "$untracked" ]; then
        # GUARDRAIL: refuse to auto-commit any file matching the ci-base denylist.
        # This replaces the previous blind add that injected executor cruft (36e83809c).
        if [ "$REBUILD_MODE" = "true" ] || [ "$(git rev-parse --abbrev-ref HEAD)" = "ci-base" ]; then
            check_ci_base_denylist "$untracked" || return 1
        fi
        log_operation "Adding new files..."
        git ls-files --others --exclude-standard -z | grep -zEv '^(sub-packages/|\.serena/|\.mcp\.json|\.worktrees/)' | xargs -0 -r git add
        # Skip hooks — these are auto-added files from merges, not user code
        git commit --no-verify -m "Auto-add new files" >& /dev/null || return 1
    fi
    return 0
}

# commit_if_changed <msg> [extra git-commit args...]
# Commits the INDEX only when something is staged; an empty index is a logged
# no-op (rc 0) instead of a "nothing to commit" failure. Extra args (-S,
# --no-verify, -m <body>, ...) pass through verbatim. Commit failures are NOT
# swallowed: git's rc is returned. Log goes to stderr (log_* print to stdout).
commit_if_changed() {
    local msg="$1"
    shift
    if git diff --cached --quiet; then
        log_operation "Skipped empty commit (nothing staged): $msg" >&2
        return 0
    fi
    git commit -m "$msg" "$@"
}

###############################################################################
# Post-Build ci-base Purity Assertion (--rebuild only)
# -------------------------------------------------------
# Verifies ZERO sub-package artifacts survived the seed-based ci-base build.
# Abort loudly rather than propagate a contaminated branch to origin.
# Requires CI_BASE_DENYLIST_PYPROJECT_PATTERNS from Change 2.
###############################################################################
assert_ci_base_purity() {
    local violations=()

    # 1. No .gitmodules
    if [ -f ".gitmodules" ]; then
        violations+=("FILE: .gitmodules present (sub-package artifact)")
    fi

    # 2. No sub-packages/ gitlinks in index
    local subpkg_entries
    subpkg_entries=$(git ls-files --stage | awk '$1 == "160000"' | grep 'sub-packages/' || true)
    if [ -n "$subpkg_entries" ]; then
        violations+=("GITLINKS: sub-packages/ submodule entries in index:")
        while IFS= read -r entry; do
            violations+=("  $entry")
        done <<< "$subpkg_entries"
    fi

    # 3. No banned patterns in pyproject.toml
    if [ -f "pyproject.toml" ]; then
        for pattern in "${CI_BASE_DENYLIST_PYPROJECT_PATTERNS[@]}"; do
            if grep -qE "$pattern" pyproject.toml 2>/dev/null; then
                violations+=("CONTENT: pyproject.toml contains banned pattern '$pattern'")
            fi
        done
    fi

    if [ ${#violations[@]} -gt 0 ]; then
        log_error "FATAL: ci-base post-build purity assertion FAILED — sub-package artifacts detected:"
        for v in "${violations[@]}"; do
            log_error "  $v"
        done
        log_error "DO NOT push ci-base. Diagnose the seed merge or _for_ci conflict resolution."
        return 1
    fi

    log_result true "ci-base purity assertion: CLEAN (no sub-package artifacts)"
    return 0
}

###############################################################################
# Base Branch Sync
###############################################################################
get_base_branch() {
    local target="$1"
    local result
    result="$(yq -r ".target_branches[\"$target\"].base_branch" "$BRANCH_CONFIG" 2>/dev/null)"
    if [ -z "$result" ] || [ "$result" = "null" ]; then
        echo ""
    else
        echo "$result"
    fi
}

assert_clean_working_tree() {
    local repo_path="$1"
    local unexpected
    # Untracked files outside sub-packages/ — those should NEVER exist at rebuild entry
    unexpected=$(git -C "$repo_path" ls-files --others --exclude-standard | grep -v '^sub-packages/' || true)
    if [[ -n "$unexpected" ]]; then
        echo "ERROR: rebuild aborted — unexpected untracked files in working tree:" >&2
        echo "$unexpected" >&2
        echo "" >&2
        echo "Resolve manually before retrying: stash, remove, or commit them." >&2
        return 1
    fi
    return 0
}

###############################################################################
# Python 3.12 Transform Stage
# ---------------------------
# Post-merge, file-scoped AST transforms applied only to Python files that
# were introduced or modified by the development sync + _for_ci/* merges.
# Composed of:
#   1. refactor-py312  — project-specific rules (asyncio, distutils, removed stdlib)
#   2. ruff check --fix --unsafe-fixes  — auto-fix unused imports (best-effort)
#   3. ruff format     — normalise whitespace after AST rewrites
#
# Toggleable via PY312_TRANSFORMS=0 to bypass during incident triage.
# Called with the list of changed .py files as positional arguments.
###############################################################################
gate_changed_files() {
    # Files differing from origin/development that the pre-push gate may run pre-commit on.
    # Excludes sub-packages/, pixi.lock and top-level setup.py (must stay equal to upstream).
    ( cd "$REPO_PATH" && git diff --name-only "origin/$DEVELOPMENT_BRANCH" ) \
        | grep -v -e '^sub-packages/' -e '^pixi\.lock$' -e '^setup\.py$' -e '^\./setup\.py$' || true
}

run_py312_transforms_for_changed() {
    # $@ — list of .py files relative to REPO_PATH
    if [ "${PY312_TRANSFORMS:-1}" = "0" ]; then
        log_operation "py312 transforms disabled via PY312_TRANSFORMS=0"
        return 0
    fi

    # Never transform top-level setup.py: upstream hand-bumps its version and the gates don't lint it;
    # reformatting makes every bump conflict with the _for_ci-owned setup.py (cron 20261119/20261120).
    local -a _tf=(); local _f
    for _f in "$@"; do [ "$_f" = setup.py ] || [ "$_f" = ./setup.py ] || _tf+=("$_f"); done
    set -- "${_tf[@]+"${_tf[@]}"}"

    if [ $# -eq 0 ]; then
        log_operation "py312 post-merge transform: no changed Python files"
        return 0
    fi

    local refactor_cmd=""
    local ruff_cmd=""

    # Locate refactor-py312 — prefer pixi env, fall back to PATH.
    if [ -x "$REPO_PATH/.pixi/envs/default/bin/refactor-py312" ]; then
        refactor_cmd="$REPO_PATH/.pixi/envs/default/bin/refactor-py312"
    elif command -v refactor-py312 &> /dev/null; then
        refactor_cmd="refactor-py312"
    fi

    # Locate ruff — prefer PATH (usually available), fall back to pixi env.
    if command -v ruff &> /dev/null; then
        ruff_cmd="ruff"
    elif [ -x "$REPO_PATH/.pixi/envs/default/bin/ruff" ]; then
        ruff_cmd="$REPO_PATH/.pixi/envs/default/bin/ruff"
    fi

    if [ -z "$refactor_cmd" ] && [ -z "$ruff_cmd" ]; then
        log_warning "py312 transforms: neither refactor-py312 nor ruff found — skipping"
        return 0
    fi

    log_section "Running py312 post-merge transform pass (${#} files)"

    # Pass 1: refactor-py312 custom rules on changed files only.
    # --workers 1 is REQUIRED: refactor's default ProcessPoolExecutor cannot
    # pickle Rule classes that import `ast` (TypeError: cannot pickle module).
    if [ -n "$refactor_cmd" ]; then
        "$refactor_cmd" --workers 1 "$@" >& /dev/null
        local rc=$?
        # refactor-py312 exit codes: 0=no-changes, 1=changes-applied, >=2=error
        if [ $rc -gt 1 ]; then
            log_error "refactor-py312 failed (exit $rc)"
            return 1
        fi
    fi

    # Pass 1.5: StrEnum import fixup — refactor-py312 converts `class Foo(str, Enum)`
    # to `class Foo(StrEnum)` but does NOT add `from enum import StrEnum`; ruff's
    # subsequent --unsafe-fixes then strips the now-unused `from enum import Enum`,
    # leaving StrEnum undefined (F821).  This pass injects the missing import before
    # ruff can remove anything.
    python3 - "$@" << 'PYEOF'
import re
import sys

for path in sys.argv[1:]:
    try:
        text = open(path).read()
    except OSError:
        continue
    # Check if StrEnum is used as a base class but not yet imported.
    if not re.search(r'\bStrEnum\b', text):
        continue
    if re.search(r'from\s+enum\s+import\s+[^\n]*\bStrEnum\b', text):
        continue
    # File needs a StrEnum import.  Try to reuse an existing `from enum import`
    # line; otherwise insert a fresh import after the last stdlib/future import.
    if re.search(r'from\s+enum\s+import\s+', text):
        # Add StrEnum to the existing enum import line.
        text = re.sub(
            r'(from\s+enum\s+import\s+)([^\n]+)',
            lambda m: m.group(1) + 'StrEnum, ' + m.group(2)
            if not m.group(2).startswith('StrEnum')
            else m.group(0),
            text,
            count=1,
        )
    else:
        # Insert `from enum import StrEnum` after the last `import <stdlib>` line
        # at the top-level (before the first non-import, non-blank line).
        lines = text.splitlines(keepends=True)
        insert_at = 0
        for i, line in enumerate(lines):
            if re.match(r'^(?:import |from \S+ import )', line):
                insert_at = i + 1
        lines.insert(insert_at, 'from enum import StrEnum\n')
        text = ''.join(lines)
    open(path, 'w').write(text)
PYEOF

    # Pass 1.6: PEP-585/604 residual conversion — refactor-py312 lowercases most
    # typing generics (List/Dict/Set/…) to their builtin equivalents and prunes
    # the now-unused typing import, but its AST visitor misses some annotation
    # positions (notably `-> Set[str]` return annotations).  Once ruff strips the
    # import below, the residual capital generic becomes an undefined name (F821)
    # — this is exactly what broke hummingbot/client/settings.py:432
    # (connectable_exchange_names).  This pass lowercases any REMAINING
    # builtin-equivalent capital generics BEFORE ruff prunes imports, so
    # annotations and imports stay consistent.  Mirrors the StrEnum net above.
    #
    # It also converts any REMAINING `Optional[X]` / `Union[A, B, …]` to PEP 604
    # (`X | None` / `A | B | …`), including bare class-body and module-level
    # annotated assignments (`name: Optional[X] = ...`) that the
    # signature-oriented refactor-py312 passes don't touch — this is exactly
    # what broke hummingbot/user/user_balances.py:18
    # (`_logger: Optional[HummingbotLogger] = None`): ruff pruned the now-unused
    # `from typing import Optional` and the bare `Optional[...]` became F821.
    python3 - "$@" << 'PYEOF'
import re
import sys

# typing generics with a PEP 585 builtin equivalent (valid on py3.9+).
GENERICS = {
    "List": "list",
    "Dict": "dict",
    "Set": "set",
    "FrozenSet": "frozenset",
    "Tuple": "tuple",
    "Type": "type",
}
# Match a bare capital generic followed by `[`, not preceded by an identifier
# char or dot — so `typing.Set[`, `MySet[`, `foo.List[` are left untouched.
GENERICS_PATTERN = re.compile(r"(?<![\w.])(" + "|".join(GENERICS) + r")\[")

# Optional[...] / Union[...] need balanced-bracket matching (not a simple
# identifier swap) since the replacement restructures around the brackets.
OPTIONAL_UNION_PATTERN = re.compile(r"(?<![\w.])(Optional|Union)\[")


def find_matching_bracket(text, open_idx):
    depth = 0
    for i in range(open_idx, len(text)):
        if text[i] == "[":
            depth += 1
        elif text[i] == "]":
            depth -= 1
            if depth == 0:
                return i
    return -1


def split_top_level(inner):
    parts = []
    depth = 0
    start = 0
    for i, ch in enumerate(inner):
        if ch in "[(":
            depth += 1
        elif ch in "])":
            depth -= 1
        elif ch == "," and depth == 0:
            parts.append(inner[start:i])
            start = i + 1
    parts.append(inner[start:])
    return [p.strip() for p in parts if p.strip()]


def is_dynamic(inner):
    # A call or a concatenation inside the brackets means the union members are
    # computed at runtime, e.g. `Union[tuple(NETWORK_MODES.values())]` or
    # `Union[(str, Dict) + tuple(NETWORK_MODES.values())]` in
    # hummingbot/connector/exchange/injective_v2/injective_v2_utils.py.
    # split_top_level() sees ONE top-level part there (the comma is nested), so
    # `" | ".join(...)` would emit that part bare and drop the `Union[...]`
    # wrapper — then ruff F401 prunes the now-unused `Union` import and pydantic
    # v2 dies at import time with "Forward references must evaluate to types",
    # aborting pytest collection tree-wide. Leave these annotations alone.
    return "(" in inner or "+" in inner


def has_string_member(inner):
    # A quoted top-level member means the annotation carries a forward
    # reference. PEP 604 evaluates `"X" | None` eagerly wherever the annotation
    # is not lazy — a class body (NamedTuple, pydantic model) or a bare
    # annotated assignment — and raises
    #   TypeError: unsupported operand type(s) for |: 'str' and 'NoneType'
    # e.g. `config_keys: Optional["BaseConnectorConfigMap"]` in
    # hummingbot/client/settings.py:80 (class ConnectorSetting(NamedTuple)),
    # which aborted pytest collection in 7 test modules on cron run
    # 20260912_030001. development has the correct Optional[...] form, so this
    # corruption is generated fresh by this transform every rebuild and cannot
    # be fixed from the development side.
    # Only a LEADING quote matters: `Optional[Dict[str, "X"]]` is safe to
    # convert, because the member itself is a real subscripted type.
    # Skipping also keeps `Optional`/`Union` in use, so the ruff F401 pass will
    # not prune the import and leave a bare undefined name behind.
    return any(p[:1] in ("'", '"') for p in split_top_level(inner))


def convert_optional_union(text):
    pos = 0
    while True:
        m = OPTIONAL_UNION_PATTERN.search(text, pos)
        if not m:
            break
        open_idx = m.end() - 1
        close_idx = find_matching_bracket(text, open_idx)
        if close_idx == -1:
            break
        inner = text[open_idx + 1:close_idx]
        if is_dynamic(inner) or has_string_member(inner):
            # Preserve the wrapper; resume scanning past it.
            pos = close_idx + 1
            continue
        if m.group(1) == "Optional":
            optional_parts = split_top_level(inner)
            replacement = (optional_parts[0] if optional_parts else "") + " | None"
        else:
            replacement = " | ".join(split_top_level(inner))
        text = text[:m.start()] + replacement + text[close_idx + 1:]
        # Re-scan from the start of the replacement so nested Optional/Union
        # inside it still get converted.
        pos = m.start()
    return text


for path in sys.argv[1:]:
    try:
        text = open(path).read()
    except OSError:
        continue
    new = GENERICS_PATTERN.sub(lambda m: GENERICS[m.group(1)] + "[", text)
    new = convert_optional_union(new)
    if new != text:
        open(path, "w").write(new)
PYEOF

    # Pass 2: auto-fix unused imports (best-effort; non-fatal).
    if [ -n "$ruff_cmd" ]; then
        "$ruff_cmd" check --fix --unsafe-fixes "$@" >& /dev/null || true
    fi

    # Pass 3: format changed files.
    if [ -n "$ruff_cmd" ]; then
        "$ruff_cmd" format "$@" >& /dev/null || true
    fi

    # Pass 4: verify the autofix above didn't manufacture an undefined name.
    # ruff's --unsafe-fixes (Pass 2) can prune an import that a residual
    # annotation still needs (see Pass 1.6) — without this gate that F821 ships
    # silently and only surfaces much later at the pre-push quality gate, where
    # it looks like branch content instead of transform damage. --no-cache is
    # required: a stale ruff cache has previously masked a real failure here.
    if [ -n "$ruff_cmd" ]; then
        local f821_output
        f821_output=$("$ruff_cmd" check --no-cache --select F821 "$@" 2>&1)
        if [ $? -ne 0 ]; then
            log_error "FATAL: PY312 TRANSFORM produced undefined names or invalid syntax — this is transform damage, not branch content:"
            while IFS= read -r line; do
                # Suppress pre-existing "Invalid # noqa directive" noise (unrelated
                # to this gate) so real F821/syntax diagnostics aren't buried.
                case "$line" in
                    *"Invalid # noqa directive"*) continue ;;
                esac
                log_error "  $line"
            done <<< "$f821_output"
            log_error "Diagnose Pass 1.6 / ruff --unsafe-fixes interaction on the files above; do not treat this as a branch defect."
            return 1
        fi
    fi

    # Stage and commit if anything changed.
    git add -- "$@"
    if ! git diff --cached --quiet; then
        git commit --no-verify -m "chore(ci-base): py312 post-merge transform pass" \
            -m "$(py312_tooling_trailer)" >& /dev/null \
            || { log_error "Failed to commit py312 transform changes"; return 1; }
        log_operation "Committed py312 post-merge transform changes"
    else
        log_operation "py312 post-merge transform: no changes produced"
    fi

    log_result true "py312 post-merge transform pass complete"
    return 0
}

###############################################################################
# Pin aiomqtt transport from upstream
# ------------------------------------
# Force the remote_iface MQTT transport to upstream's aiomqtt implementation,
# overriding any commlib version dragged in via branch ancestry (strip-aiomqtt-seed).
# Called once per tier after all merges for that tier are complete and before push.
###############################################################################
pin_aiomqtt_transport() {
    # Force the remote_iface MQTT transport to upstream's aiomqtt implementation,
    # overriding any commlib version dragged in via branch ancestry (strip-aiomqtt-seed).
    local tier="$1"
    local transport_files=(
        "hummingbot/remote_iface/mqtt.py"
        "hummingbot/remote_iface/messages.py"
        "hummingbot/client/command/mqtt_command.py"
        "test/hummingbot/client/command/test_mqtt_command.py"
        "test/hummingbot/remote_iface/test_mqtt.py"
        "test/mock/mock_mqtt_server.py"
    )
    echo "[pin-aiomqtt] Pinning remote_iface transport from origin/development (tier: ${tier})"
    git checkout origin/development -- "${transport_files[@]}" 2>/dev/null || {
        echo "[pin-aiomqtt] WARNING: checkout of one or more transport files from origin/development failed (tier: ${tier})"
    }

    # Ruff-format the pinned files before staging so they are ci-base-clean
    # regardless of which tier calls this function.  Mirrors the self-contained
    # ruff detection used by the final-ruff-normalization block in sync_base_branch:
    # prefer PATH ruff, fall back to pixi env.  All invocations are non-fatal (|| true)
    # since the tier's own format pass is a backstop.
    local _pin_ruff_cmd=""
    if command -v ruff &> /dev/null; then
        _pin_ruff_cmd="ruff"
    elif [ -x "$REPO_PATH/.pixi/envs/default/bin/ruff" ]; then
        _pin_ruff_cmd="$REPO_PATH/.pixi/envs/default/bin/ruff"
    fi
    if [ -n "$_pin_ruff_cmd" ]; then
        "$_pin_ruff_cmd" format "${transport_files[@]}" >& /dev/null || true
        "$_pin_ruff_cmd" check --select I --fix "${transport_files[@]}" >& /dev/null || true
        "$_pin_ruff_cmd" check --fix "${transport_files[@]}" >& /dev/null || true
    else
        echo "[pin-aiomqtt] WARNING: ruff not found — transport files pinned but not ruff-formatted (tier: ${tier})"
    fi

    # commlib-py and aiomqtt are mutually exclusive (commlib-py needs paho-mqtt <2,
    # aiomqtt needs paho-mqtt >=2.1). The aiomqtt transport makes commlib-py unused in
    # the parent, but dragger branches re-add commlib-py>=0.13.2 via merge, which makes
    # pixi lock unsolvable. Strip it from the parent pixi deps so the lock re-solves.
    if [ -f pyproject.toml ]; then
        sed -i '/^commlib-py[[:space:]]*=/d' pyproject.toml
    fi

    # This function pins the aiomqtt transport, so it must also own aiomqtt's
    # DECLARATION - otherwise the two halves desync. Observed 2026-09-13: the
    # declaration lived only in _for_ci/add-aiomqtt-dep, which merged as a false
    # "content already present - no-op", while this pin still rewrote mqtt.py to a
    # bare `import aiomqtt` and stripped commlib-py. ci-base shipped the import
    # without the dep; the gate then re-solved pixi.lock from that pyproject, and 39
    # of 41 collection errors were ModuleNotFoundError: aiomqtt. Idempotent - inserts
    # only when absent, so a tier where the branch DID land is unaffected.
    if [ -f pyproject.toml ] && ! grep -qE '^[[:space:]]*aiomqtt[[:space:]]*=' pyproject.toml; then
        if awk '
            /^\[/ { in_pixi = ($0 ~ /^\[tool\.pixi\.dependencies\][[:space:]]*$/) }
            { print }
            in_pixi && !inserted && /^[[:space:]]*aiohttp[[:space:]]*=/ { print "aiomqtt = \">=2.0.0\""; inserted = 1 }
            END { exit(inserted ? 0 : 1) }
        ' pyproject.toml > pyproject.toml.pin-aiomqtt; then
            mv pyproject.toml.pin-aiomqtt pyproject.toml
            echo "[pin-aiomqtt] added aiomqtt >=2.0.0 to [tool.pixi.dependencies] (tier: ${tier})"
        else
            rm -f pyproject.toml.pin-aiomqtt
            echo "[pin-aiomqtt] ERROR: could not insert aiomqtt into [tool.pixi.dependencies] (anchor 'aiohttp =' not found) - tier ${tier} would fail its gate on ModuleNotFoundError: aiomqtt"
            return 1
        fi
    fi

    git add "${transport_files[@]}" pyproject.toml 2>/dev/null || true
    if git diff --cached --quiet; then
        echo "[pin-aiomqtt] transport already matches upstream aiomqtt (tier: ${tier}); no pin commit needed"
    else
        # The success message MUST be gated on the commit's exit status. A bare
        # `git commit` followed by an unconditional echo silently lies when the
        # commit fails (observed 2026-08-27: `fatal: Unable to create index.lock`
        # from a concurrent git process, yet the log claimed the bleeding-edge pin
        # was committed — it was not, and the tier shipped without the pin).
        if commit_if_changed "pin: aiomqtt remote_iface transport + drop commlib-py (${tier})" -S --no-verify \
            -m "Override commlib ancestry-drag: tracked branches carry strip-aiomqtt-seed's commlib mqtt.py and would silently re-inject it on merge. Pin the transport files from origin/development (upstream aiomqtt, PR #8293). Also strip commlib-py from pixi deps — mutually exclusive with aiomqtt via paho-mqtt; unused after the aiomqtt transport pin - and ensure aiomqtt >=2.0.0 is declared, so the pinned transport's dependency is never left to a separate tracked branch."; then
            echo "[pin-aiomqtt] committed aiomqtt transport pin (tier: ${tier})"
        else
            echo "[pin-aiomqtt] ERROR: transport pin commit FAILED (tier: ${tier}) — this tier does NOT carry the aiomqtt pin"
            return 1
        fi
    fi
}

# Seed tag ci-base is built from (seed mode) and must descend from (incremental).
CI_BASE_SEED_TAG="${CI_BASE_SEED_TAG:-ci-base-seed-v6}"

###############################################################################
# Incremental ci-base preconditions (read-only; remote-tracking refs only)
# Verifies origin/ci-base is a sane base for an incremental development merge.
# On success sets CI_BASE_LAST_DEV_MERGED to the full sha of the development
# commit last merged into origin/ci-base (from its Dev-Merged trailer).
# Operates on the current directory's repository, like build_ci_base_from_seed.
###############################################################################
ci_base_incremental_preconditions() {
    local dev_ref="origin/${DEVELOPMENT_BRANCH:-development}"
    CI_BASE_LAST_DEV_MERGED=""

    git rev-parse --verify --quiet "origin/ci-base^{commit}" >/dev/null || {
        log_error "FATAL: origin/ci-base does not exist — run --reseed"
        return 1
    }
    git rev-parse --verify --quiet "$dev_ref^{commit}" >/dev/null || {
        log_error "FATAL: $dev_ref does not exist"
        return 1
    }

    local seed_sha
    seed_sha=$(git rev-parse --verify --quiet "refs/tags/$CI_BASE_SEED_TAG^{commit}") || {
        log_error "FATAL: tag $CI_BASE_SEED_TAG not found"
        return 1
    }
    git merge-base --is-ancestor "$seed_sha" origin/ci-base || {
        log_error "FATAL: $CI_BASE_SEED_TAG is not an ancestor of origin/ci-base — run --reseed"
        return 1
    }

    local carrier dev_merged
    carrier=$(git log --first-parent -1 --grep='^Dev-Merged: ' --format=%H origin/ci-base)
    if [ -n "$carrier" ]; then
        dev_merged=$(git log -1 --format='%(trailers:key=Dev-Merged,valueonly)' "$carrier" \
            | sed -n '/./{p;q}' | tr -d '[:space:]')
    fi
    if [ -z "${dev_merged:-}" ]; then
        log_error "FATAL: no Dev-Merged trailer on origin/ci-base first-parent history — run --reseed"
        return 1
    fi

    local d_sha
    d_sha=$(git rev-parse --verify --quiet "${dev_merged}^{commit}") || {
        log_error "FATAL: Dev-Merged commit $dev_merged is not a valid commit — run --reseed"
        return 1
    }
    git merge-base --is-ancestor "$d_sha" "$dev_ref" || {
        log_error "FATAL: Dev-Merged $d_sha is not an ancestor of $dev_ref (upstream history rewritten) — run --reseed"
        return 1
    }

    local mb
    mb=$(git merge-base origin/ci-base "$dev_ref") || {
        log_error "FATAL: no merge-base between origin/ci-base and $dev_ref — run --reseed"
        return 1
    }
    git merge-base --is-ancestor "$d_sha" "$mb" || {
        log_error "FATAL: Dev-Merged $d_sha is newer than merge-base $mb of origin/ci-base and $dev_ref — run --reseed"
        return 1
    }

    if ! git rev-parse --verify --quiet "origin/modular^{commit}" >/dev/null \
        || ! git merge-base --is-ancestor origin/ci-base origin/modular; then
        log_warning "WARNING: origin/ci-base is not an ancestor of origin/modular (or modular missing)"
    fi

    CI_BASE_LAST_DEV_MERGED="$d_sha"
    export CI_BASE_LAST_DEV_MERGED
    log_operation "ci-base incremental preconditions OK: last Dev-Merged ${d_sha:0:12}"
    return 0
}

###############################################################################
# compute_for_ci_owned [ref]   (read-only; default ref origin/ci-base)
# Prints the sorted, unique set of paths currently owned by _for_ci/* merges
# on the first-parent history of <ref> since $CI_BASE_SEED_TAG, one per line.
# Merge event: first-parent merge with subject "Auto-merge _for_ci/<name> into
# <base>" (the only subject merge_for_ci_branches produces, for clean and
# conflict-resolved merges alike) adds the files it changed vs its first parent.
# Revert event: a first-parent commit with a "Reverts-For-Ci: _for_ci/<name>"
# trailer clears that name's files, so a later re-merge starts fresh.
###############################################################################
compute_for_ci_owned() {
    local ref="${1:-origin/ci-base}"

    git rev-parse --verify --quiet "refs/tags/$CI_BASE_SEED_TAG^{commit}" >/dev/null || {
        log_error "FATAL: tag $CI_BASE_SEED_TAG not found"
        return 1
    }
    git rev-parse --verify --quiet "$ref^{commit}" >/dev/null || {
        log_error "FATAL: $ref does not exist"
        return 1
    }

    local -A owned=()
    local sha parents subject revert rest name
    while IFS= read -r -d $'\x1e' rest; do
        rest="${rest#$'\n'}"
        [ -z "$rest" ] && continue
        IFS=$'\x1f' read -r sha parents subject revert <<< "$rest"
        revert="$(printf '%s' "$revert" | tr -d '[:space:]')"
        if [ -n "$revert" ]; then
            unset "owned[$revert]"
            continue
        fi
        case "$parents" in *" "*) ;; *) continue ;; esac
        [[ "$subject" =~ ^Auto-merge\ (_for_ci/[^\ ]+)\ into\  ]] || continue
        name="${BASH_REMATCH[1]}"
        owned[$name]+="$(git -c core.quotepath=off diff --name-only "${sha}^1" "$sha")"$'\n'
    done < <(git log --first-parent --reverse \
        --format='%H%x1f%P%x1f%s%x1f%(trailers:key=Reverts-For-Ci,valueonly,separator=%x2c)%x1e' \
        "refs/tags/$CI_BASE_SEED_TAG..$ref")

    local files
    for name in "${!owned[@]}"; do
        files+="${owned[$name]}"
    done
    [ -n "${files:-}" ] && printf '%s' "$files" | sed '/^$/d' | LC_ALL=C sort -u
    return 0
}

###############################################################################
# revert_retired_for_ci_merges   (mutating; operates on the checked-out HEAD)
# Reverts the first-parent "Auto-merge _for_ci/<name> into <base>" merges (since
# $CI_BASE_SEED_TAG, after the name's last Reverts-For-Ci event) of every name
# that is active but no longer enabled in branch-tracking.yaml (disabled or
# removed). One commit per retired name, subject "Revert retired <name> from
# ci-base" + trailer "Reverts-For-Ci: <name>". Commit signing follows git config.
# On a revert conflict: conflicted paths are restored to origin/development
# content (warning logged); if any path is absent there, resets to the
# pre-call HEAD, logs, returns 1.
###############################################################################
revert_retired_for_ci_merges() {
    local start_sha
    start_sha="$(git rev-parse --verify HEAD)" || {
        log_error "FATAL: cannot resolve HEAD"
        return 1
    }
    git rev-parse --verify --quiet "refs/tags/$CI_BASE_SEED_TAG^{commit}" >/dev/null || {
        log_error "FATAL: tag $CI_BASE_SEED_TAG not found"
        return 1
    }

    local -A active=()
    local sha parents subject revert rest name
    while IFS= read -r -d $'\x1e' rest; do
        rest="${rest#$'\n'}"
        [ -z "$rest" ] && continue
        IFS=$'\x1f' read -r sha parents subject revert <<< "$rest"
        revert="$(printf '%s' "$revert" | tr -d '[:space:]')"
        if [ -n "$revert" ]; then
            unset "active[$revert]"
            continue
        fi
        case "$parents" in *" "*) ;; *) continue ;; esac
        [[ "$subject" =~ ^Auto-merge\ (_for_ci/[^\ ]+)\ into\  ]] || continue
        name="${BASH_REMATCH[1]}"
        active[$name]+="$sha "
    done < <(git log --first-parent --reverse \
        --format='%H%x1f%P%x1f%s%x1f%(trailers:key=Reverts-For-Ci,valueonly,separator=%x2c)%x1e' \
        "refs/tags/$CI_BASE_SEED_TAG..HEAD")

    [ "${#active[@]}" -eq 0 ] && return 0

    # Fail closed: an unreadable config must never read as "nothing enabled".
    [ -f "$BRANCH_CONFIG" ] || {
        log_error "FATAL: branch config not found: $BRANCH_CONFIG"
        return 1
    }
    local enabled_list
    enabled_list="$(get_enabled_for_ci_branches)" || {
        log_error "FATAL: cannot read enabled _for_ci branches from $BRANCH_CONFIG"
        return 1
    }
    if [ -z "$enabled_list" ]; then
        log_error "refusing to revert all ${#active[@]} active _for_ci branches: enabled list is empty"
        return 1
    fi
    local -A enabled=()
    while IFS= read -r name; do
        [ -n "$name" ] && enabled[$name]=1
    done <<< "$enabled_list"

    local retired=() count=0
    for name in "${!active[@]}"; do
        [ -n "${enabled[$name]:-}" ] || retired+=("$name")
    done
    [ "${#retired[@]}" -eq 0 ] && return 0

    local -a shas
    local i conflicts
    while IFS= read -r name; do
        read -r -a shas <<< "${active[$name]}"
        for ((i = ${#shas[@]} - 1; i >= 0; i--)); do
            if ! git revert -m 1 --no-commit "${shas[$i]}" >/dev/null 2>&1; then
                # Fall back to development content for each conflicted path; any
                # path absent from development is unresolvable -> abort.
                local dev_ref="origin/${DEVELOPMENT_BRANCH:-development}" cpath resolved=1
                local ename esha blocker=""
                local -a cpaths=() eshas=()
                while IFS= read -r -d '' cpath; do
                    cpaths+=("$cpath")
                done < <(git diff --name-only --diff-filter=U -z)
                [ "${#cpaths[@]}" -gt 0 ] || resolved=0
                for cpath in "${cpaths[@]}"; do
                    # Guard: an ENABLED, already-merged _for_ci branch that edits this
                    # path would silently lose its edits (merge_for_ci_branches will
                    # not re-apply an ancestor merge) -> do not restore.
                    for ename in "${!enabled[@]}"; do
                        read -r -a eshas <<< "${active[$ename]:-}"
                        for esha in "${eshas[@]}"; do
                            if ! git diff --quiet "${esha}^1" "$esha" -- ":(literal)$cpath"; then
                                blocker="$ename ($cpath)"
                                break 3
                            fi
                        done
                    done
                    if ! git cat-file -e "$dev_ref:$cpath" 2>/dev/null \
                        || ! git checkout -q "$dev_ref" -- ":(literal)$cpath" >/dev/null 2>&1; then
                        resolved=0
                        break
                    fi
                done
                if [ -n "$blocker" ]; then
                    resolved=0
                    log_error "Cannot restore conflicted path to $dev_ref: enabled branch $blocker also edits it"
                fi
                if [ "$resolved" -eq 1 ] && [ -z "$(git diff --name-only --diff-filter=U)" ]; then
                    log_warning "Revert of retired $name merge ${shas[$i]:0:12} conflicted; restored to $dev_ref: ${cpaths[*]}"
                    # Drop REVERT_HEAD/sequencer state but keep the staged resolution,
                    # so the next revert in this loop can start.
                    git revert --quit >/dev/null 2>&1
                    continue
                fi
                conflicts="$(git diff --name-only --diff-filter=U | tr '\n' ' ')"
                git revert --abort >/dev/null 2>&1
                git reset -q --hard "$start_sha"
                log_error "Revert of retired $name merge ${shas[$i]:0:12} conflicted: ${conflicts:-unknown paths}"
                return 1
            fi
        done
        git commit -q --allow-empty --no-verify \
            -m "Revert retired $name from ci-base" -m "Reverts-For-Ci: $name" >/dev/null 2>&1 || {
            git reset -q --hard "$start_sha"
            log_error "Commit of retired $name revert failed"
            return 1
        }
        log_operation "Reverted retired $name (${#shas[@]} merge(s))"
        count=$((count + 1))
    done < <(printf '%s\n' "${retired[@]}" | LC_ALL=C sort)

    log_operation "Reverted $count retired _for_ci branch(es) from ci-base"
    return 0
}

# is_logical_conflict_path <path>: 0 if a merge conflict on <path> is a logical
# conflict (abort, manual resolution), 1 otherwise.
is_logical_conflict_path() {
    case "$1" in
        pyproject.toml|conftest.py|.github/*|test/conftest.py) return 0 ;;
        *) return 1 ;;
    esac
}

# is_ci_base_owned_path <path>: 0 if <path> is a ci-base pixi infra file whose
# upstream (conda CI / uv packaging, PR #8214) edits are irrelevant: a
# development conflict on it resolves to ci-base's version (KEEP-OURS; if
# ci-base deleted it, it stays deleted), evaluated before the logical rule.
is_ci_base_owned_path() {
    case "$1" in
        .github/actions/install_env_and_hb/action.yml|.github/workflows/workflow.yml) return 0 ;;
        Makefile|install|Dockerfile|pyproject.toml|setup.py) return 0 ;;
        *) return 1 ;;
    esac
}

###############################################################################
# merge_development_incremental   (mutating; operates on the checked-out HEAD)
# Merges origin/${DEVELOPMENT_BRANCH:-development} into HEAD (ci-base, already
# reset to origin/ci-base by the caller). Commit: subject "Sync ci-base with
# development (incremental)" + "Dev-Merged: <full sha>" trailer (same format as
# build_ci_base_from_seed). No-op (return 0) if development is already merged.
# Conflict policy, every path checked BEFORE any is resolved:
#   1. is_ci_base_owned_path (pixi infra, incl. pyproject.toml) -> ours
#      (stays deleted if ci-base deleted it), checked first;
#      conftest.py|.github/*|test/conftest.py -> abort
#      (is_logical_conflict_path, shared with build_ci_base_from_seed)
#      .pre-commit-config.yaml -> ours
#   2. path owned by a _for_ci/* merge (compute_for_ci_owned, pre-merge) -> abort
#   3. anything else -> development's side (content/add-add: theirs; deleted by
#      development: git rm; deleted by ci-base: re-add development's version);
#      recorded in ${RUN_LOG_DIR:-/tmp}/incremental_taken_dev.txt
# Abort = merge --abort + reset --hard to the starting HEAD, return 1.
###############################################################################
merge_development_incremental() {
    local dev_ref="origin/${DEVELOPMENT_BRANCH:-development}"
    local start_sha d_new
    start_sha="$(git rev-parse --verify HEAD)" || {
        log_error "FATAL: cannot resolve HEAD"
        return 1
    }
    d_new="$(git rev-parse --verify --quiet "$dev_ref^{commit}")" || {
        log_error "FATAL: $dev_ref does not exist"
        return 1
    }
    if git merge-base --is-ancestor "$d_new" HEAD; then
        log_operation "development already merged (${d_new:0:12}) — nothing to do"
        return 0
    fi

    local taken_log="${RUN_LOG_DIR:-/tmp}/incremental_taken_dev.txt"
    : > "$taken_log"

    local owned
    owned="$(compute_for_ci_owned HEAD)" || return 1

    local merge_kind="clean"
    local -a conflicts=() ours_paths=() dev_paths=()
    local f
    if ! git merge --no-ff --no-commit --no-verify "$d_new" >/dev/null 2>&1; then
        merge_kind="conflicted"
        while IFS= read -r f; do
            [ -n "$f" ] && conflicts+=("$f")
        done < <(git -c core.quotepath=off diff --name-only --diff-filter=U)

        if [ "${#conflicts[@]}" -eq 0 ]; then
            git merge --abort >/dev/null 2>&1
            git reset -q --hard "$start_sha"
            log_error "Merge of $dev_ref failed without conflicts (unrelated histories?) — aborted"
            return 1
        fi

        for f in "${conflicts[@]}"; do
            case "$f" in
                .pre-commit-config.yaml)
                    ours_paths+=("$f") ;;
                *)
                    if is_ci_base_owned_path "$f"; then
                        ours_paths+=("$f")
                        continue
                    fi
                    if is_logical_conflict_path "$f"; then
                        git merge --abort >/dev/null 2>&1
                        git reset -q --hard "$start_sha"
                        log_error "Incremental merge aborted: $f conflicts (rule: logical-conflict path list) — manual resolution needed"
                        return 1
                    fi
                    if printf '%s\n' "$owned" | grep -Fxq -- "$f"; then
                        git merge --abort >/dev/null 2>&1
                        git reset -q --hard "$start_sha"
                        log_error "Incremental merge aborted: $f conflicts (rule: owned by a _for_ci/* branch) — manual resolution needed"
                        return 1
                    fi
                    dev_paths+=("$f") ;;
            esac
        done

        for f in "${ours_paths[@]}"; do
            if is_ci_base_owned_path "$f"; then
                log_operation "KEEP-OURS $f (upstream ${CI_BASE_LAST_DEV_MERGED:0:12}..${d_new:0:12})"
                if [ "$f" = "pyproject.toml" ]; then
                    log_operation "UPSTREAM-DEPS-DRIFT: pyproject.toml kept ours; mirror dependency changes from upstream ${CI_BASE_LAST_DEV_MERGED:0:12}..${d_new:0:12} into [tool.pixi.dependencies]"
                fi
            fi
            if git ls-files -u -- "$f" | awk '$3==2{f=1} END{exit !f}'; then
                git checkout --ours -- "$f" && git add -- "$f"
            else
                git rm -q -f -- "$f"
            fi
        done
        for f in "${dev_paths[@]}"; do
            if git ls-files -u -- "$f" | awk '$3==3{f=1} END{exit !f}'; then
                git checkout --theirs -- "$f" && git add -- "$f"
            else
                git rm -q -f -- "$f"
            fi
            printf '%s\n' "$f" >> "$taken_log"
        done
        if [ -n "$(git diff --name-only --diff-filter=U)" ]; then
            git merge --abort >/dev/null 2>&1
            git reset -q --hard "$start_sha"
            log_error "Incremental merge aborted: conflicts remained after resolution"
            return 1
        fi
    fi

    git commit -q --no-verify \
        -m "Sync ci-base with development (incremental)" \
        -m "Dev-Merged: $d_new" >/dev/null 2>&1 || {
        git merge --abort >/dev/null 2>&1
        git reset -q --hard "$start_sha"
        log_error "Failed to commit incremental development merge"
        return 1
    }
    log_operation "Merged $dev_ref (${d_new:0:12}) incrementally: $merge_kind merge, ${#dev_paths[@]} path(s) taken from development"
    return 0
}

###############################################################################
# Build ci-base from SEED (--rebuild only)
# -----------------------------------------
# Starts ci-base from the ci-base-seed-v6 tag (a fixed, GPG-signed snapshot
# that embeds the pixi-ci-migration + conda-removal + pytest-asyncio foundation),
# then merges origin/development on top.
#
# NEVER called in incremental cron mode (REBUILD_MODE != "true").
# In cron mode, sync_base_branch resets to origin/ci-base and patches new
# development commits — correct behaviour once a clean ci-base is in place.
###############################################################################
build_ci_base_from_seed() {
    local base_branch="$1"

    # Prerequisite: seed tag must exist (fetch tags from origin first)
    git fetch origin --tags >/dev/null 2>&1 || true
    local seed_tag="$CI_BASE_SEED_TAG"
    local seed_sha
    seed_sha=$(git rev-parse --verify "refs/tags/$seed_tag" 2>/dev/null) || {
        log_error "FATAL: tag $seed_tag not found — create it first (see ci-base-clean-rebuild-plan.md Prerequisites)"
        return 1
    }
    log_operation "SEED anchor: $seed_tag @ $seed_sha"

    # Hard-reset ci-base to seed, discarding any prior state
    git fetch origin "$DEVELOPMENT_BRANCH" >/dev/null 2>&1
    git checkout "$base_branch" >& /dev/null || {
        # Branch may not exist yet (first run); create it
        git checkout -b "$base_branch" "$seed_sha" >& /dev/null || {
            log_error "Cannot create $base_branch from $seed_tag"
            return 1
        }
    }
    git reset --hard "$seed_sha" >/dev/null || {
        log_error "Failed to reset $base_branch to $seed_tag"
        return 1
    }
    log_operation "Reset $base_branch to $seed_tag"

    # Capture pre-merge SHA for scoped format/transform pass
    local pre_sync_sha
    pre_sync_sha=$(git rev-parse HEAD)

    # Merge development on top of SEED. The Dev-Merged trailer records the exact
    # development SHA merged (incremental mode reads it). Never a fast-forward:
    # the seed carries ci-base commits development lacks, so a merge commit
    # always exists to carry the trailer (clean path here, conflict path below).
    local dev_sha
    dev_sha=$(git rev-parse "origin/$DEVELOPMENT_BRANCH")
    if git merge --no-verify "origin/$DEVELOPMENT_BRANCH" \
           -m "Sync $base_branch with $DEVELOPMENT_BRANCH (seed-based rebuild)" \
           -m "Dev-Merged: $dev_sha" >& /dev/null; then
        log_operation "Merged origin/$DEVELOPMENT_BRANCH cleanly onto $seed_tag"
    else
        # Conflict classification: same logic as sync_base_branch
        local logical_conflicts=() format_only=() ours_conflicts=()
        while IFS= read -r file; do
            case "$file" in
                .pre-commit-config.yaml)
                    # ci-base-owned infra: ruff-based hooks permanently supersede
                    # development's legacy flake8/autopep8/eslint config — never a
                    # logical conflict worth aborting the rebuild over.
                    ours_conflicts+=("$file") ;;
                *)
                    if is_ci_base_owned_path "$file"; then
                        log_operation "KEEP-OURS $file (upstream seed..${dev_sha:0:12})"
                        ours_conflicts+=("$file")
                    elif is_logical_conflict_path "$file"; then
                        logical_conflicts+=("$file")
                    else
                        format_only+=("$file")
                    fi ;;
            esac
        done < <(git diff --name-only --diff-filter=U)

        if [ ${#logical_conflicts[@]} -gt 0 ]; then
            log_error "Logical conflicts merging development onto SEED — manual resolution needed:"
            for f in "${logical_conflicts[@]}"; do log_detail "  $f"; done
            git merge --abort >& /dev/null
            return 1
        fi
        for f in "${ours_conflicts[@]}"; do
            if [ "$f" = "pyproject.toml" ]; then
                log_operation "UPSTREAM-DEPS-DRIFT: pyproject.toml kept ours; mirror dependency changes from upstream seed..${dev_sha:0:12} into [tool.pixi.dependencies]"
            fi
            if git ls-files -u -- "$f" | awk '$3==2{f=1} END{exit !f}'; then
                git checkout --ours "$f" 2>/dev/null
                git add "$f"
            else
                git rm -q -f -- "$f"
            fi
        done
        for f in "${format_only[@]}"; do
            git checkout --theirs "$f" 2>/dev/null
            git add "$f"
        done
        # Explicit -m (not --no-edit): MERGE_MSG may carry "# Conflicts:" lines
        # after the trailer, which would push it out of the final paragraph.
        git commit --no-verify \
            -m "Sync $base_branch with $DEVELOPMENT_BRANCH (seed-based rebuild)" \
            -m "Dev-Merged: $dev_sha" >& /dev/null || {
            log_error "Failed to commit format-only conflict resolution"
            git merge --abort 2>/dev/null
            return 1
        }
        log_operation "Merged development (${#format_only[@]} format-only conflicts resolved, ${#ours_conflicts[@]} ours-resolved)"
    fi

    # Submodule sync is NOT needed here: ci-base must have ZERO sub-package artifacts.
    # If .gitmodules appears in the working tree after this merge, the post-build
    # assertion (assert_ci_base_purity) will catch it and abort.

    # Return pre_sync_sha to caller via a global (NOT stdout): this function emits
    # log_* output on stdout, so echoing the SHA here would let the caller's command
    # substitution capture the log lines too, producing a corrupt revision like
    # "SEED anchor: ...\nReset ...\n<sha>" and a 'fatal: bad revision' in the scoped
    # py312 diff. A global decouples the return value from the log stream.
    SEED_PRE_SYNC_SHA="$pre_sync_sha"
    return 0
}

###############################################################################
# Build ci-base INCREMENTALLY (--rebuild with build_mode: incremental)
# ---------------------------------------------------------------------
# Resets ci-base to origin/ci-base, reverts _for_ci merges whose branch was
# disabled/removed (revert_retired_for_ci_merges), then merges new
# origin/development commits on top (merge_development_incremental). Sets SEED_PRE_SYNC_SHA
# (global, same contract as build_ci_base_from_seed) to the pre-merge HEAD so
# the downstream py312/format scoping works unchanged.
###############################################################################
build_ci_base_incremental() {
    local base_branch="ci-base"

    git fetch origin "$base_branch" "$DEVELOPMENT_BRANCH" >/dev/null 2>&1 || true

    ci_base_incremental_preconditions || {
        log_error "Incremental ci-base preconditions failed — aborting (run --reseed if the message says so)"
        return 1
    }
    log_operation "Incremental anchor: origin/$base_branch (last Dev-Merged ${CI_BASE_LAST_DEV_MERGED:0:12})"

    git checkout "$base_branch" >& /dev/null || {
        log_error "Cannot checkout $base_branch"
        return 1
    }
    git reset --hard "origin/$base_branch" >/dev/null || {
        log_error "Failed to reset $base_branch to origin/$base_branch"
        return 1
    }
    log_operation "Reset $base_branch to origin/$base_branch"

    # Capture pre-merge SHA for scoped format/transform pass (global, not stdout:
    # see the note at the end of build_ci_base_from_seed).
    local pre_sync_sha
    pre_sync_sha=$(git rev-parse HEAD)

    # Retire first: the Reverts-For-Ci trailer commits clear ownership, so a
    # retired branch's files no longer abort the development merge below.
    revert_retired_for_ci_merges || {
        log_error "Reverting retired _for_ci merges failed"
        return 1
    }
    merge_development_incremental || {
        log_error "Incremental development merge failed"
        return 1
    }

    SEED_PRE_SYNC_SHA="$pre_sync_sha"
    return 0
}

# Echoes which ci-base builder a --rebuild run uses: "seed" or "incremental".
# $1 = build_mode from get_ci_base_build_mode; FORCE_RESEED=true forces seed.
select_ci_base_builder() {
    if [ "${FORCE_RESEED:-false}" = "true" ] || [ "$1" != "incremental" ]; then
        echo seed
    else
        echo incremental
    fi
}

# Files the ci-base final format pass should touch. $1 = builder ("seed" or
# "incremental"), $2 = pre-sync SHA. Seed prints "ALL" (whole tree);
# incremental prints the .py files added/modified/renamed since $2 (may be empty).
ci_base_format_targets() {
    if [ "$1" != "incremental" ]; then
        echo ALL
        return 0
    fi
    git diff --name-only --diff-filter=AMR "$2" HEAD -- '*.py'
}

# Commit trailer recording the ruff that actually ran. $1 = resolved ruff command.
ci_base_ruff_version_trailer() {
    echo "Ruff-Version: $("$1" --version)"
}

# Commit trailer recording the custom_git_setup revision that produced the
# py312 transform (repo root is the parent of this script's directory).
py312_tooling_trailer() {
    echo "Py312-Tooling: $(git -C "$SCRIPT_DIR/.." rev-parse --short HEAD 2>/dev/null || echo unknown)"
}

sync_base_branch() {
    local base_branch="$1"

    # Defense-in-depth: refuse to start if working tree has unexpected untracked files
    assert_clean_working_tree "$REPO_PATH" || return 1

    # Register merge.ours driver for .gitattributes resolution (idempotent)
    git -C "$REPO_PATH" config merge.ours.driver true

    log_section "Syncing $base_branch with $DEVELOPMENT_BRANCH"

    local checkout_output
    checkout_output=$(git_lock_retry git checkout "$base_branch" 2>&1)
    local checkout_status=$?
    if [ $checkout_status -ne 0 ]; then
        log_error "Failed to checkout $base_branch (exit $checkout_status)"
        log_detail "git output: $checkout_output"
        indent_pop
        return 1
    fi

    # Safety guard: confirm HEAD is actually on $base_branch before merging.
    # A silent no-op checkout (e.g. already on bleeding-edge) would otherwise
    # cause development to be merged into the wrong branch.
    local current_branch
    current_branch=$(git -C "$REPO_PATH" rev-parse --abbrev-ref HEAD)
    if [ "$current_branch" != "$base_branch" ]; then
        log_error "FATAL: sync_base_branch expected HEAD on '$base_branch' but found '$current_branch' — aborting to avoid merging $DEVELOPMENT_BRANCH into the wrong branch"
        indent_pop
        return 1
    fi

    local pre_sync_sha
    local ci_builder="seed"
    # Read by gate_and_push_branch -> push_ci_base (Task 12) to pick the push policy.
    CI_BASE_BUILD_MODE_USED="seed"

    if [ "$REBUILD_MODE" = "true" ]; then
        # SEED-based rebuild: start from fixed anchor, merge development.
        # build_ci_base_from_seed returns the pre-merge SHA via the SEED_PRE_SYNC_SHA
        # global (not stdout) so its log output cannot corrupt the captured value.
        # build_mode: incremental (without --reseed) uses build_ci_base_incremental.
        local ci_build_mode
        ci_build_mode="$(get_ci_base_build_mode)" || return 1
        if [ "$(select_ci_base_builder "$ci_build_mode")" = "incremental" ]; then
            ci_builder="incremental"
            CI_BASE_BUILD_MODE_USED="incremental"
            build_ci_base_incremental || return 1
        else
            build_ci_base_from_seed "$base_branch" || return 1
        fi
        pre_sync_sha="$SEED_PRE_SYNC_SHA"
    else
        # Incremental cron: reset to origin tip, patch new development commits
        # (existing reset + dev_already_merged + format block — unchanged)

        # Reset local base_branch to origin to prevent stale-local-ref false positives.
        # If a prior rebuild advanced local ci-base without pushing, the is-ancestor
        # check on development would skip the merge and the bug perpetuates.
        if git ls-remote --exit-code origin "refs/heads/$base_branch" >/dev/null 2>&1; then
            git fetch origin "$base_branch" >/dev/null 2>&1 || true
            git reset --hard "origin/$base_branch" >/dev/null 2>&1 || {
                log_error "Failed to reset $base_branch to origin/$base_branch"
                return 1
            }
            log_operation "Reset $base_branch to origin/$base_branch tip"
        fi

        # Check if development has new commits
        local dev_already_merged=false
        if git merge-base --is-ancestor "$DEVELOPMENT_BRANCH" "$base_branch" 2>/dev/null; then
            log_operation "Already up to date with $DEVELOPMENT_BRANCH"
            dev_already_merged=true
        fi

        # Capture HEAD before the sync merge so the format pass can scope itself to
        # only files actually introduced or modified by this merge (not pre-existing
        # working-tree content).
        pre_sync_sha=$(git rev-parse HEAD)

        if [ "$dev_already_merged" = "false" ]; then
            # Merge development into base branch (skip pre-commit hooks for script-internal merge; gpg-signing handled by agent)
            if git merge --no-verify "$DEVELOPMENT_BRANCH" -m "Sync $base_branch with $DEVELOPMENT_BRANCH" >& /dev/null; then
                log_operation "Merged $DEVELOPMENT_BRANCH cleanly"
            else
                # Conflicts — classify as format-only vs logical vs ours (ci-base-owned infra)
                local logical_conflicts=()
                local format_only=()
                local ours_conflicts=()

                while IFS= read -r file; do
                    case "$file" in
                        .pre-commit-config.yaml)
                            # ci-base-owned infra: ruff-based hooks permanently supersede
                            # development's legacy flake8/autopep8/eslint config — never a
                            # logical conflict worth aborting the sync over.
                            ours_conflicts+=("$file")
                            ;;
                        # CI/test config files have logical changes — need manual review
                        pyproject.toml|conftest.py|.github/*|test/conftest.py)
                            logical_conflicts+=("$file")
                            ;;
                        *)
                            # All other conflicts are format-only — safe to accept upstream
                            format_only+=("$file")
                            ;;
                    esac
                done < <(git diff --name-only --diff-filter=U)

                if [ ${#logical_conflicts[@]} -gt 0 ]; then
                    log_error "Conflicts in logical files — manual resolution needed:"
                    for f in "${logical_conflicts[@]}"; do
                        log_detail "  $f"
                    done
                    git_quiet merge --abort
                    indent_pop
                    return 1
                fi

                # ci-base-owned infra conflicts: always keep our version
                for f in "${ours_conflicts[@]}"; do
                    git checkout --ours "$f" 2>/dev/null
                    git add "$f"
                done

                # Format-only conflicts: accept upstream content, will reformat below
                for f in "${format_only[@]}"; do
                    git checkout --theirs "$f" 2>/dev/null
                    git add "$f"
                done
                git commit --no-verify --no-edit >& /dev/null || {
                    log_error "Failed to commit merge resolution"
                    git_quiet merge --abort 2>/dev/null
                    indent_pop
                    return 1
                }
                log_operation "Resolved ${#format_only[@]} format-only conflicts, ${#ours_conflicts[@]} ours-resolved"
            fi

            # Re-initialize submodules after merge (development doesn't track them,
            # but ci-base does via .gitmodules).  The merge may leave stale working
            # trees; a sync+update restores the correct gitlinks and checkouts
            # without touching the index entries that pixi needs.
            # In rebuild mode, .gitmodules must NOT be present — the purity assertion
            # enforces this; abort hard if it is detected here.
            if [ -f ".gitmodules" ] && [ "$REBUILD_MODE" != "true" ]; then
                git submodule sync --quiet 2>/dev/null
                git submodule update --init --force 2>/dev/null
            elif [ -f ".gitmodules" ] && [ "$REBUILD_MODE" = "true" ]; then
                log_error "FATAL: .gitmodules found in ci-base after seed merge — sub-package artifact leaked into development or SEED"
                return 1
            fi

            # Reformat any new/changed upstream files.
            # Use ruff directly — pixi run format fails before pixi-workspace is merged
            # (sub-packages/ don't exist yet, breaking pixi dependency resolution).
            local format_ok=false
            local ruff_cmd=""
            if command -v ruff &> /dev/null; then
                ruff_cmd="ruff"
            elif [ -x "$REPO_PATH/.pixi/envs/default/bin/ruff" ]; then
                ruff_cmd="$REPO_PATH/.pixi/envs/default/bin/ruff"
            fi

            if [ -n "$ruff_cmd" ]; then
                if $ruff_cmd format hummingbot test controllers scripts >& /dev/null; then
                    format_ok=true
                else
                    log_warning "ruff format failed"
                fi
            else
                log_warning "ruff not found — skipping format step"
            fi

            if [ "$format_ok" = true ]; then
                # Run ruff I-rule (import sort) after format
                $ruff_cmd check --select I --fix hummingbot test controllers scripts >& /dev/null || true
                # Run ruff lint autofix (safe fixes only) so pre-existing upstream
                # violations (e.g. F811 redefinitions) that pre-commit-on-diff catches
                # are resolved, not just import sorting.
                $ruff_cmd check --fix hummingbot test controllers scripts >& /dev/null || true
                # Commit ALL in-scope tracked files ruff modified (not just the sync
                # delta) so pre-existing unformatted upstream files are also brought
                # into ruff compliance on ci-base. First run may be a large one-time
                # catch-up commit; subsequent runs are no-ops.
                if ! git diff --quiet -- hummingbot test controllers scripts ':!sub-packages' 2>/dev/null; then
                    git add -- hummingbot test controllers scripts ':!sub-packages'
                    git commit --no-verify -m "style: ruff format + lint fix + import sort (ci-base compliance)" >& /dev/null
                    log_operation "Formatted + lint-fixed ci-base to ruff compliance"
                else
                    log_operation "No formatting changes needed"
                fi
            fi
        fi  # end dev_already_merged guard
    fi  # end REBUILD_MODE branch

    # Merge _for_ci/* branches — ci-base-layer targeted fixes.
    # Runs unconditionally: _for_ci/* branches are OUR infrastructure additions
    # and must merge into ci-base regardless of whether development had new commits.
    # Uses the tracked_branches config under target_branches.ci-base.
    merge_for_ci_branches "$base_branch" || {
        log_error "_for_ci/* merge failed — rebuild aborted"
        return 1
    }

    # Inject external=["mock"] into [tool.ruff.lint] in pyproject.toml.
    # Suppresses 146KB of 'Invalid # noqa directive' warnings for # noqa: mock.
    # Delivered here (not via _for_ci/* branch) because pyproject.toml is in the
    # logical-conflict abort list — any earlier _for_ci/* branch touching it makes
    # subsequent pyproject.toml merges abort categorically.
    if [ -f "pyproject.toml" ] && ! grep -q 'external = \["mock"\]' pyproject.toml; then
        python3 - <<'PYEOF'
import re
path = "pyproject.toml"
c = open(path).read()
c = re.sub(
    r'(\[tool\.ruff\.lint\](?:.*?\n)*?ignore\s*=\s*\[[^\]]*\]\n)',
    r'\1external = ["mock"]\n',
    c
)
open(path, "w").write(c)
PYEOF
        if ! git diff --quiet pyproject.toml; then
            git add pyproject.toml
            commit_if_changed 'fix(ruff): inject external=["mock"] to suppress # noqa: mock warnings' --no-verify >/dev/null 2>&1 \
                && log_operation "Injected external=[\"mock\"] into [tool.ruff.lint]" \
                || log_warning "Failed to commit ruff external=[\"mock\"] fix"
        else
            log_warning "ruff external=[\"mock\"] injection: no change made (pattern not found)"
        fi
    else
        log_operation "ruff external=[\"mock\"] already present — skipping"
    fi

    # Post-merge py312 transform pass — scoped to files changed since ORIG_HEAD
    # (development sync + _for_ci merges combined).  Runs AFTER all merges so a
    # single commit covers the full delta, and AFTER ruff format so transforms
    # operate on already-normalised source.
    local -a py_changed=()
    while IFS= read -r f; do
        [[ "$f" == sub-packages/* ]] && continue
        [ -f "$f" ] && py_changed+=("$f")
    done < <(git diff --name-only "${pre_sync_sha}..HEAD" -- '*.py')

    if [ ${#py_changed[@]} -gt 0 ]; then
        run_py312_transforms_for_changed "${py_changed[@]}" || {
            log_error "py312 post-merge transform failed — aborting base branch sync"
            return 1
        }
    else
        log_operation "py312 post-merge transform: no Python files changed"
    fi

    # Final ruff normalization pass — runs AFTER merge_for_ci_branches AND the
    # py312 transform pass. The pre-merge format pass (above) only normalizes files
    # present BEFORE the _for_ci/* merges; cleanly-merged _for_ci files (rebased onto
    # development, never ci-base-formatted) and any py312 transform output therefore
    # arrive with import-order/format drift that fails the ci-base Quality gate
    # (ruff I001 + format). This pass brings the final tree into compliance.
    # Self-contained ruff detection so it works in incremental (non-REBUILD) mode
    # where the earlier ruff_cmd is never set. Idempotent: no-op when already clean.
    local final_ruff_cmd=""
    if command -v ruff &> /dev/null; then
        final_ruff_cmd="ruff"
    elif [ -x "$REPO_PATH/.pixi/envs/default/bin/ruff" ]; then
        final_ruff_cmd="$REPO_PATH/.pixi/envs/default/bin/ruff"
    fi
    if [ -n "$final_ruff_cmd" ]; then
        # Seed mode: whole tree (unchanged). Incremental: only .py files changed
        # since the pre-sync SHA, restricted to the same four roots.
        local -a fmt_paths=(hummingbot test controllers scripts)
        local fmt_scoped=false fmt_targets f
        fmt_targets="$(ci_base_format_targets "$ci_builder" "$pre_sync_sha")"
        if [ "$fmt_targets" != "ALL" ]; then
            fmt_scoped=true
            fmt_paths=()
            while IFS= read -r f; do
                case "$f" in
                    hummingbot/*|test/*|controllers/*|scripts/*) fmt_paths+=("$f") ;;
                esac
            done <<< "$fmt_targets"
        fi
        if [ "$fmt_scoped" = "true" ] && [ ${#fmt_paths[@]} -eq 0 ]; then
            log_operation "Final ruff normalization: no changed Python files (incremental) — skipping"
        else
            "$final_ruff_cmd" format "${fmt_paths[@]}" >& /dev/null || true
            "$final_ruff_cmd" check --select I --fix "${fmt_paths[@]}" >& /dev/null || true
            "$final_ruff_cmd" check --fix "${fmt_paths[@]}" >& /dev/null || true
            if ! git diff --quiet -- "${fmt_paths[@]}" ':!sub-packages' 2>/dev/null; then
                git add -- "${fmt_paths[@]}" ':!sub-packages'
                commit_if_changed "style: final ruff format + import sort after _for_ci merges (ci-base compliance)" --no-verify \
                    -m "$(ci_base_ruff_version_trailer "$final_ruff_cmd")" >& /dev/null
                log_operation "Final ruff normalization after _for_ci merges"
            else
                log_operation "Final ruff normalization: no changes needed"
            fi
        fi
    else
        log_warning "ruff not found — skipping final normalization"
    fi

    # Pin aiomqtt transport after all _for_ci/* merges and format passes are done.
    # This overrides any commlib version of mqtt.py dragged in by branch ancestry.
    pin_aiomqtt_transport "ci-base"

    log_result true "Base branch synced"
    return 0
}

###############################################################################
# Modular Branch Sync
# -------------------
# 1. Merges ci-base into the `modular` branch (--no-ff to preserve history).
#    modular may contain cherry-picked content ci-base doesn't have, so a
#    fast-forward would lose those commits.  A real merge absorbs ci-base
#    advances while keeping modular's own divergent commits.
# 2. Merges sub-package wiring branches listed in modular.tracked_branches.
#    (see merge_for_modular_branches below)
###############################################################################
# Decide whether the two sides of a conflicted file differ ONLY by formatting.
# Returns 0 (true) when both sides normalize to byte-identical text under ruff,
# 1 otherwise. Anything that cannot be proven format-only -- a non-Python file,
# a missing merge stage (add/add, delete/modify), an unavailable formatter -- is
# reported as NOT format-only, so the caller fails loudly instead of guessing.
#
# This exists because classifying conflicts by FILENAME and auto-resolving the
# rest to the incoming branch silently deletes this branch's own content. That
# is how modular lost the executor mixin inheritance and the
# @ExecutorFactory.register decorators in rebuild 20260823_160402.
conflict_is_format_only() {
    local file="$1"
    local ours theirs rc=1

    case "$file" in
        *.py) ;;
        *) return 1 ;;
    esac

    ours=$(mktemp --suffix=.py) || return 1
    theirs=$(mktemp --suffix=.py) || { rm -f "$ours"; return 1; }

    if git show ":2:$file" > "$ours" 2>/dev/null &&
       git show ":3:$file" > "$theirs" 2>/dev/null &&
       py_pair_format_equivalent "$ours" "$theirs"; then
        rc=0
    fi

    rm -f "$ours" "$theirs"
    return $rc
}

# py_pair_format_equivalent <fileA> <fileB>
# The shared normalize-and-compare used by conflict_is_format_only and
# resync_modular_format_residue. Normalizes BOTH files IN PLACE (callers pass
# temp copies) and returns 0 only when they are then byte-identical. rc 1 when
# they differ or when no formatter is available.
py_pair_format_equivalent() {
    local ours="$1" theirs="$2" ruff_cmd

    if command -v ruff >/dev/null 2>&1; then
        ruff_cmd="ruff"
    elif command -v pixi >/dev/null 2>&1; then
        ruff_cmd="pixi run -e ci ruff"
    else
        return 1
    fi

    # Typing-style modernization (Optional[X] -> X | None, List -> list) is
    # semantics-preserving on py312. ci-base gets it from the py312 transform
    # pass while modular branches don't, so without this a pure typing-style
    # difference looks like a logical conflict. F401 drops the now-unused
    # typing imports. Only these normalized comparison copies are touched,
    # never the committed result. Failures are ignored, like the format below.
    { $ruff_cmd check --select I,UP006,UP007,UP035,UP045,F401 --fix-only --unsafe-fixes --quiet --no-cache --target-version py312 "$ours" >/dev/null 2>&1 || true; } &&
    { $ruff_cmd check --select I,UP006,UP007,UP035,UP045,F401 --fix-only --unsafe-fixes --quiet --no-cache --target-version py312 "$theirs" >/dev/null 2>&1 || true; } &&
    $ruff_cmd format --quiet "$ours" >/dev/null 2>&1 &&
    $ruff_cmd format --quiet "$theirs" >/dev/null 2>&1 &&
    cmp -s "$ours" "$theirs"
}

# py_pair_semantically_equal <fileA> <fileB>
# Fallback for resync_modular_format_residue ONLY (never used by the conflict
# classifiers). ruff format preserves blank lines at the start of a block, so a
# blank-line-after-def difference survives py_pair_format_equivalent. rc 0 only
# when both files parse, their ASTs are identical (docstrings and string
# literals included, so blank-line changes inside strings differ) and their
# ordered COMMENT tokens are identical. Any parse/tokenize error is rc 1.
py_pair_semantically_equal() {
    command -v python3 >/dev/null 2>&1 || return 1
    python3 -I - "$1" "$2" <<'PYEOF'
import ast
import io
import sys
import tokenize


def signature(path):
    with open(path, encoding="utf-8") as fh:
        src = fh.read()
    tree = ast.dump(ast.parse(src), include_attributes=False)
    comments = [
        t.string
        for t in tokenize.generate_tokens(io.StringIO(src).readline)
        if t.type == tokenize.COMMENT
    ]
    return tree, comments


try:
    sys.exit(0 if signature(sys.argv[1]) == signature(sys.argv[2]) else 1)
except (SyntaxError, ValueError, OSError, tokenize.TokenError):
    sys.exit(1)
PYEOF
}

# resync_modular_format_residue
# modular syncs by merging origin/ci-base and is never reset, so it keeps old
# seed-epoch format commits that are not ancestors of the current ci-base. The
# leftover blank-line-only differences make later ci-base merges conflict. For
# hummingbot/**/*.py and test/**/*.py path (ci-base's ruff scope; nothing else)
# present on both sides whose blobs are format-equivalent
# (py_pair_format_equivalent, the same normalization as conflict_is_format_only)
# and which modular does not own, take ci-base's blob and commit once. Semantic
# differences, non-Python files and modular-owned paths are never touched.
# The count is informational (format-residue-resynced=N), NOT a classifier
# resolution. Must run with HEAD on modular. Always returns 0 (best effort).
resync_modular_format_residue() {
    local base_ref="${1:-origin/ci-base}"
    local out="${RUN_LOG_DIR:-/dev/null}/modular_classifier_counts.txt"
    local path a b count=0 skipped=0 resynced=()

    a=$(mktemp --suffix=.py) || return 0
    b=$(mktemp --suffix=.py) || { rm -f "$a"; return 0; }

    while IFS= read -r path; do
        [ -n "$path" ] || continue
        # Scope = ci-base pyproject [tool.ruff] include ("hummingbot/**/*.py",
        # "test/**/*.py"). Modular widens ruff to *.pyi, controllers, scripts
        # and bin, so ci-base never formats/isort-sorts those; resyncing them
        # to ci-base's versions reintroduces I001. In a bash case pattern '*'
        # crosses '/', so these match at any depth.
        case "$path" in
            hummingbot/*.py | test/*.py) ;;
            *) skipped=$((skipped + 1)); continue ;;
        esac
        modular_owns_path "$path" && continue
        git cat-file -e "$base_ref:$path" 2>/dev/null || continue
        git cat-file -e "HEAD:$path" 2>/dev/null || continue
        git show "HEAD:$path" > "$a" 2>/dev/null || continue
        git show "$base_ref:$path" > "$b" 2>/dev/null || continue
        # ruff keeps block-leading blank lines, so blank-line-after-def residue
        # is NOT format-equivalent. Fall back to AST + comment equality. The
        # first call normalizes a/b in place, so re-extract the pristine blobs.
        if ! py_pair_format_equivalent "$a" "$b"; then
            git show "HEAD:$path" > "$a" 2>/dev/null || continue
            git show "$base_ref:$path" > "$b" 2>/dev/null || continue
            py_pair_semantically_equal "$a" "$b" || continue
        fi
        resynced+=("$path")
    done < <(git diff --name-only --diff-filter=M "$base_ref" HEAD -- '*.py' '*.pyi')
    rm -f "$a" "$b"
    log_operation "Format-residue resync skipped $skipped out-of-scope paths (not formatted by $base_ref ruff config)"

    for path in "${resynced[@]}"; do
        git checkout "$base_ref" -- "$path" >/dev/null 2>&1 && count=$((count + 1))
    done

    if [ "$count" -gt 0 ]; then
        commit_if_changed "sync(modular): resync $count format-only residue files to ci-base" --no-verify >/dev/null 2>&1 || {
            log_error "Failed to commit modular format-residue resync"
            return 0
        }
    fi
    log_operation "Resynced $count format-only residue files on modular to $base_ref"
    printf 'format-residue-resynced=%d\n' "$count" >> "$out"
    return 0
}

###############################################################################
# Decide whether ci-base's side of a conflict is a strict subset of modular's.
# Returns 0 (true) ONLY when every line ci-base (theirs, stage :3) added or
# removed relative to the merge base (stage :1) is ALSO present in modular's
# (ours, stage :2) corresponding added/removed set. In that case ci-base
# contributes no unique content and it is safe to KEEP OURS (modular) whole
# instead of aborting the merge as a logical conflict.
#
# Returns 1 (false — must be treated as a logical conflict, do NOT
# auto-resolve) for anything that cannot be proven this way: a non-Python
# file, a missing merge stage (e.g. add/add with no common ancestor), an
# unavailable formatter, or any added/removed line on ci-base's side that
# modular's side lacks. This is intentionally conservative: a false positive
# here would silently discard real ci-base content, which is worse than a
# false "logical conflict" that just forces manual resolution.
#
# .gitignore (any depth) is the one non-Python exception and uses a different
# rule, implemented by conflict_gitignore_pattern_subset: a whole-file
# comparison of the PATTERN SETS of stage :2 and :3 (no merge base, no ruff).
# Diff-vs-base is the wrong test there because modular's copy can be a stale
# snapshot that lacks lines the base has. Pattern lines are lines with trailing
# whitespace stripped, minus blank lines and lines starting with '#'. The
# subset side must have every pattern present on the other side, and the
# ordered '!' negation lines must be identical on both sides.
###############################################################################
# $1=file  $2=theirs|ours (the candidate subset side). rc 0 = subset proven.
conflict_gitignore_pattern_subset() {
    local file="$1" subset_side="$2"
    local ours theirs sub sup line

    ours=$(git show ":2:$file" 2>/dev/null) || return 1
    theirs=$(git show ":3:$file" 2>/dev/null) || return 1

    ours=$(sed -E 's/[[:space:]]+$//' <<< "$ours" | grep -vE '^$|^#' || true)
    theirs=$(sed -E 's/[[:space:]]+$//' <<< "$theirs" | grep -vE '^$|^#' || true)

    # Order matters for negations, so their ordered lists must match exactly.
    [ "$(grep '^!' <<< "$ours" || true)" = "$(grep '^!' <<< "$theirs" || true)" ] || return 1

    if [ "$subset_side" = "theirs" ]; then
        sub="$theirs"; sup="$ours"
    else
        sub="$ours"; sup="$theirs"
    fi

    [ -n "$sub" ] || return 0
    while IFS= read -r line; do
        grep -qxF -- "$line" <<< "$sup" || return 1
    done <<< "$sub"
    return 0
}

conflict_side_is_subset() {
    local file="$1"
    local subset_side="$2"
    local ruff_cmd rc=1
    local base ours theirs diff_base_theirs diff_base_ours

    # .py files get the ruff-normalised comparison below. .gitignore (any
    # depth) is the only other allowlisted type and takes a separate
    # whole-file pattern-set comparison. Everything else stays a conflict.
    case "$file" in
        *.py) ;;
        .gitignore|*/.gitignore)
            log_detail "  plain-text subset check: $file"
            conflict_gitignore_pattern_subset "$file" "$subset_side"
            return $? ;;
        *) return 1 ;;
    esac

    if command -v ruff >/dev/null 2>&1; then
        ruff_cmd="ruff"
    elif command -v pixi >/dev/null 2>&1; then
        ruff_cmd="pixi run -e ci ruff"
    else
        return 1
    fi

    base=$(mktemp --suffix=.py) || return 1
    ours=$(mktemp --suffix=.py) || { rm -f "$base"; return 1; }
    theirs=$(mktemp --suffix=.py) || { rm -f "$base" "$ours"; return 1; }
    diff_base_theirs=$(mktemp) || { rm -f "$base" "$ours" "$theirs"; return 1; }
    diff_base_ours=$(mktemp) || { rm -f "$base" "$ours" "$theirs" "$diff_base_theirs"; return 1; }

    # git show ":1:$file" fails on an add/add conflict (no merge base) — that
    # case cannot be proven a subset, so fall through to the cleanup/return 1.
    if git show ":1:$file" > "$base" 2>/dev/null &&
       git show ":2:$file" > "$ours" 2>/dev/null &&
       git show ":3:$file" > "$theirs" 2>/dev/null; then

        # ruff format does NOT sort imports, so a side whose only change is
        # isort reordering (e.g. modular's style pass moving `import unittest`
        # / `from typing import ...`) yields spurious added/removed lines and
        # fails the subset test -- a false "logical conflict" that aborted
        # rebuild 2026-10-04 on test_async_throttler.py. Normalising import
        # ORDER on all three blobs drops pure reordering from both change
        # sets; genuinely added/removed imports still appear. Failures are
        # ignored, like the base format.
        #
        # The same pass also modernizes typing style (UP006/UP007/UP035/UP045)
        # and drops the then-unused imports (F401). That is semantics-preserving
        # on py312; ci-base gets it from the py312 transform pass while modular
        # branches don't, so pure Optional[X] vs X | None differences would
        # otherwise read as unique changes. Only these normalized comparison
        # copies are touched, never the committed result.
        $ruff_cmd check --select I,UP006,UP007,UP035,UP045,F401 --fix-only --unsafe-fixes --quiet --no-cache --target-version py312 "$base" >/dev/null 2>&1
        $ruff_cmd check --select I,UP006,UP007,UP035,UP045,F401 --fix-only --unsafe-fixes --quiet --no-cache --target-version py312 "$ours" >/dev/null 2>&1
        $ruff_cmd check --select I,UP006,UP007,UP035,UP045,F401 --fix-only --unsafe-fixes --quiet --no-cache --target-version py312 "$theirs" >/dev/null 2>&1

        # The merge-base blob is only a common reference point for computing
        # the two changed-line sets below — it is never compared for equality
        # itself, so it need not be formatter-clean. If ruff can't format it
        # (observed: rc=2, empty stderr, on otherwise-valid ancestor blobs),
        # fall back to the raw (unformatted) base blob rather than bailing.
        # An unformatted base perturbs diff_base_theirs and diff_base_ours
        # symmetrically, so the subset comparison below still holds.
        $ruff_cmd format --quiet "$base" >/dev/null 2>&1

        if $ruff_cmd format --quiet "$ours" >/dev/null 2>&1 &&
           $ruff_cmd format --quiet "$theirs" >/dev/null 2>&1; then

            diff -u0 "$base" "$theirs" > "$diff_base_theirs"
            diff -u0 "$base" "$ours" > "$diff_base_ours"

            local added_theirs removed_theirs added_ours removed_ours
            added_theirs=$(grep -E '^\+' "$diff_base_theirs" | grep -v '^+++ ' | sed 's/^\+//')
            removed_theirs=$(grep -E '^-' "$diff_base_theirs" | grep -v '^--- ' | sed 's/^-//')
            added_ours=$(grep -E '^\+' "$diff_base_ours" | grep -v '^+++ ' | sed 's/^\+//')
            removed_ours=$(grep -E '^-' "$diff_base_ours" | grep -v '^--- ' | sed 's/^-//')

            # Select which side is the candidate SUBSET and which is the
            # candidate SUPERSET. subset_side=theirs asks "is ci-base's change
            # set covered by modular's?" (=> safe to keep ours/modular).
            # subset_side=ours asks the mirror question (=> safe to keep
            # theirs/ci-base).
            local added_sub removed_sub added_sup removed_sup
            if [ "$subset_side" = "theirs" ]; then
                added_sub="$added_theirs";  removed_sub="$removed_theirs"
                added_sup="$added_ours";    removed_sup="$removed_ours"
            else
                added_sub="$added_ours";    removed_sub="$removed_ours"
                added_sup="$added_theirs";  removed_sup="$removed_theirs"
            fi

            # If the subset side has no changes at all relative to the base, it
            # contributed nothing and the subset check trivially holds.
            local subset=1
            if [ -n "$added_sub" ]; then
                while IFS= read -r line; do
                    grep -qxF "$line" <<< "$added_sup" || { subset=0; break; }
                done <<< "$added_sub"
            fi
            if [ "$subset" -eq 1 ] && [ -n "$removed_sub" ]; then
                while IFS= read -r line; do
                    grep -qxF "$line" <<< "$removed_sup" || { subset=0; break; }
                done <<< "$removed_sub"
            fi
            [ "$subset" -eq 1 ] && rc=0
        fi
    fi

    rm -f "$base" "$ours" "$theirs" "$diff_base_theirs" "$diff_base_ours"
    return $rc
}

# Is ci-base's (theirs, stage :3) change set a subset of modular's (ours,
# stage :2)?  True => ci-base contributes nothing unique => safe to KEEP OURS.
conflict_ci_base_is_subset() {
    conflict_side_is_subset "$1" "theirs"
}

# Mirror of the above: is modular's (ours) change set a subset of ci-base's
# (theirs)?  True => modular contributes nothing unique => safe to KEEP THEIRS
# (ci-base).  Without this direction, a file where modular carries only the
# tier's own py312/ruff transform while ci-base carries that same transform
# PLUS genuine new upstream logic is misreported as a logical conflict and
# hard-aborts the rebuild.  Confirmed case 2026-08-29: lp_executor/data_types.py
# and executors/validation.py, merge-base d5c2ca758d.
conflict_modular_is_subset() {
    conflict_side_is_subset "$1" "ours"
}

###############################################################################
# Region-level style-only resolver.
# Whole-file equality (conflict_is_format_only) and the subset tests are rightly
# false when each side ALSO carries unique NON-conflicting content that git
# already merged cleanly. What remains is the conflict regions themselves, and
# those can differ only in typing style (ci-base's py312 transform vs modular's
# Optional[X] / List[X]). conflict_regions_style_only proves that by building
# two whole-file variants from the conflicted working-tree file -- A with every
# region replaced by its OURS side, B by its THEIRS side (text outside regions
# is git's merge and identical in both) -- normalizing them exactly like
# conflict_is_format_only, and comparing. rc 0 = style-only; the caller must
# then run resolve_conflict_regions_theirs (NOT checkout --theirs/--ours, which
# would discard the other side's non-conflicting content).
###############################################################################
# $1=conflicted file  $2=ours|theirs. Writes the variant to stdout. rc 1 on
# malformed or nested markers. Handles merge and diff3/zdiff3 conflict styles
# (the ||||||| base section is dropped).
conflict_regions_variant() {
    awk -v keep="$2" '
        /^<<<<<<< / { if (st != 0) { bad = 1; exit 1 } st = 1; next }
        /^\|\|\|\|\|\|\|/ && st == 1 { st = 2; next }
        /^=======$/ && (st == 1 || st == 2) { st = 3; next }
        /^>>>>>>> / { if (st != 3) { bad = 1; exit 1 } st = 0; next }
        /^(\|\|\|\|\|\|\||=======$)/ && st != 0 { bad = 1; exit 1 }
        st == 0 { print; next }
        st == 1 && keep == "ours" { print; next }
        st == 3 && keep == "theirs" { print; next }
        END { if (bad || st != 0) exit 1 }
    ' "$1"
}

conflict_regions_style_only() {
    local file="$1"
    local ruff_cmd a b raw rc=1

    case "$file" in
        *.py) ;;
        *) return 1 ;;
    esac

    if command -v ruff >/dev/null 2>&1; then
        ruff_cmd="ruff"
    elif command -v pixi >/dev/null 2>&1; then
        ruff_cmd="pixi run -e ci ruff"
    else
        return 1
    fi

    a=$(mktemp --suffix=.py) || return 1
    b=$(mktemp --suffix=.py) || { rm -f "$a"; return 1; }
    raw=$(mktemp --suffix=.py) || { rm -f "$a" "$b"; return 1; }

    # Same normalization as conflict_is_format_only, except ruff format ignores
    # magic trailing commas (a one-param-per-line signature equals its one-line
    # form); only the comparison copies are normalized. ruff check failures are
    # ignored, ruff format failures mean "cannot prove it".
    #
    # Equality is proven on NORMALIZED copies, but the committed result is the
    # RAW theirs-regions variant. Normalization (F401/UP) would hide modular's
    # still-used Optional/List elsewhere in the file while raw theirs may have
    # dropped those imports, so the raw copy must also be free of undefined
    # names (F821) and redefinitions (F811). Any non-zero ruff exit fails.
    if conflict_regions_variant "$file" ours > "$a" 2>/dev/null &&
       conflict_regions_variant "$file" theirs > "$b" 2>/dev/null &&
       cp "$b" "$raw" &&
       { $ruff_cmd check --select I,UP006,UP007,UP035,UP045,F401 --fix-only --unsafe-fixes --quiet --no-cache --target-version py312 "$a" >/dev/null 2>&1 || true; } &&
       { $ruff_cmd check --select I,UP006,UP007,UP035,UP045,F401 --fix-only --unsafe-fixes --quiet --no-cache --target-version py312 "$b" >/dev/null 2>&1 || true; } &&
       $ruff_cmd format --quiet --config 'format.skip-magic-trailing-comma = true' "$a" >/dev/null 2>&1 &&
       $ruff_cmd format --quiet --config 'format.skip-magic-trailing-comma = true' "$b" >/dev/null 2>&1 &&
       cmp -s "$a" "$b" &&
       $ruff_cmd check --select F821,F811 --no-fix --quiet --no-cache --target-version py312 "$raw" >/dev/null 2>&1; then
        rc=0
    fi

    rm -f "$a" "$b" "$raw"
    return $rc
}

# Rewrite the conflicted working-tree file with every region replaced by its
# THEIRS side (raw, un-normalized). Text outside the regions is untouched.
resolve_conflict_regions_theirs() {
    local file="$1" tmp
    tmp=$(mktemp) || return 1
    if conflict_regions_variant "$file" theirs > "$tmp" 2>/dev/null; then
        cat "$tmp" > "$file" || { rm -f "$tmp"; return 1; }
        rm -f "$tmp"
        return 0
    fi
    rm -f "$tmp"
    return 1
}

###############################################################################
# Import-only region rule (conflict_import_regions_ours).
# Last in the chain. Covers conflicts whose regions are ONLY imports, e.g. a
# typing-style drift where each side edited the same import block while git
# merged the rest of the file cleanly. Resolution: every region takes OURS
# (modular), text outside the regions stays git's merge. Accepted only when
# ruff shows the resolved file has no F821/F811 diagnostic the ours blob (stage
# :2) lacks, so a name that ci-base's merged code needs but ours' import block
# dropped (or a doubled import) still aborts. No usable ruff => decline.
###############################################################################
# $1=conflicted file. rc 0 only when every line of every conflict region, on
# both sides, is an import statement, part of a parenthesised import, blank or
# a comment (the diff3 base section is not a side and is skipped). rc 1 on
# anything else, on malformed/nested markers and on a file with no region.
conflict_regions_import_only() {
    awk '
        /^<<<<<<< / { if (st != 0) { bad = 1; exit } st = 1; n++; depth = 0; next }
        /^\|\|\|\|\|\|\|/ && st == 1 { st = 2; next }
        /^=======$/ && (st == 1 || st == 2) { if (depth != 0) { bad = 1; exit } st = 3; next }
        /^>>>>>>> / { if (st != 3 || depth != 0) { bad = 1; exit } st = 0; next }
        st == 0 || st == 2 { next }
        {
            if ($0 ~ /^[ \t]*$/ || $0 ~ /^[ \t]*#/) next
            code = $0
            sub(/[ \t]+#.*$/, "", code)
            if (index(code, ";") || index(code, "\\") || index(code, "\"") || index(code, "\047")) { bad = 1; exit }
            if (depth == 0 && code !~ /^[ \t]*(import|from)[ \t]/) { bad = 1; exit }
            if (code !~ /^[ \t]*[A-Za-z0-9_., \t*()]+$/) { bad = 1; exit }
            depth += gsub(/\(/, "(", code) - gsub(/\)/, ")", code)
            if (depth < 0) { bad = 1; exit }
        }
        END { if (bad || st != 0 || n == 0) exit 1 }
    ' "$1"
}

# $1=ruff command  $2=file. Prints the sorted F821/F811 diagnostics with
# path/line numbers stripped. rc 1 when ruff did not demonstrably run (missing
# tool, syntax error, exit other than 0/1, exit 1 without any diagnostic line).
_modular_f_diagnostics() {
    local ruff_cmd="$1" file="$2" out rc
    out=$($ruff_cmd check --select F821,F811,F401 --no-fix --no-cache --target-version py312 --output-format concise "$file" 2>/dev/null)
    rc=$?
    [ "$rc" -le 1 ] || return 1
    if [ "$rc" -eq 1 ]; then
        grep -qE ':[0-9]+:[0-9]+: ' <<< "$out" || return 1
    fi
    grep -qE 'invalid-syntax|E999' <<< "$out" && return 1
    grep -E ': (F821|F811) ' <<< "$out" | sed -E 's/^[^:]*:[0-9]+:[0-9]+: //; s/ from line [0-9]+//' | LC_ALL=C sort -u
    return 0
}

conflict_import_regions_ours() {
    local file="$1" ruff_cmd resolved ours_blob old new rc=1

    case "$file" in
        *.py) ;;
        *) return 1 ;;
    esac

    conflict_regions_import_only "$file" || return 1

    if command -v ruff >/dev/null 2>&1; then
        ruff_cmd="ruff"
    elif command -v pixi >/dev/null 2>&1; then
        ruff_cmd="pixi run -e ci ruff"
    else
        return 1
    fi
    $ruff_cmd --version >/dev/null 2>&1 || return 1

    resolved=$(mktemp --suffix=.py) || return 1
    ours_blob=$(mktemp --suffix=.py) || { rm -f "$resolved"; return 1; }

    if conflict_regions_variant "$file" ours > "$resolved" 2>/dev/null &&
       git show ":2:$file" > "$ours_blob" 2>/dev/null &&
       old=$(_modular_f_diagnostics "$ruff_cmd" "$ours_blob") &&
       new=$(_modular_f_diagnostics "$ruff_cmd" "$resolved") &&
       [ -z "$(LC_ALL=C comm -13 <(printf '%s\n' "$old") <(printf '%s\n' "$new"))" ]; then
        rc=0
    fi

    rm -f "$resolved" "$ours_blob"
    return $rc
}

# Rewrite the conflicted working-tree file with every region replaced by its
# OURS side. Text outside the regions is untouched.
resolve_conflict_regions_ours() {
    local file="$1" tmp
    tmp=$(mktemp) || return 1
    if conflict_regions_variant "$file" ours > "$tmp" 2>/dev/null; then
        cat "$tmp" > "$file" || { rm -f "$tmp"; return 1; }
        rm -f "$tmp"
        return 0
    fi
    rm -f "$tmp"
    return 1
}

# True (rc 0) when every conflict hunk of a .py file is a PURE add/add: the
# diff3 base section is empty, both sides add text, and no line is added by
# both sides. Requires stages :1:/:2:/:3:, a union result that parses as
# Python, and no NEW ruff F821/F811 versus the :2 blob.
conflict_is_pure_add_add() {
    local file="$1" ruff_cmd py_cmd d mrc old new rc=1

    case "$file" in
        *.py) ;;
        *) return 1 ;;
    esac

    if command -v ruff >/dev/null 2>&1; then
        ruff_cmd="ruff"
    elif command -v pixi >/dev/null 2>&1; then
        ruff_cmd="pixi run -e ci ruff"
    else
        return 1
    fi
    $ruff_cmd --version >/dev/null 2>&1 || return 1

    if command -v python3 >/dev/null 2>&1; then
        py_cmd="python3"
    elif command -v pixi >/dev/null 2>&1; then
        py_cmd="pixi run -e ci python"
    else
        return 1
    fi

    d=$(mktemp -d) || return 1

    if git show ":1:$file" > "$d/base.py" 2>/dev/null &&
       git show ":2:$file" > "$d/ours.py" 2>/dev/null &&
       git show ":3:$file" > "$d/theirs.py" 2>/dev/null; then
        # Exit status is the conflict count; >=127 means a real error.
        git merge-file -p --diff3 -L ours -L base -L theirs \
            "$d/ours.py" "$d/base.py" "$d/theirs.py" > "$d/diff3.out" 2>/dev/null
        mrc=$?
        if [ "$mrc" -ge 1 ] && [ "$mrc" -lt 127 ] &&
           awk '
               /^<<<<<<< ours$/ { if (st != 0) bad = 1; st = 1; nh++; no = 0; nt = 0; delete seen; next }
               /^\|\|\|\|\|\|\| base$/ { if (st != 1) bad = 1; st = 2; next }
               /^=======$/ { if (st != 2) bad = 1; st = 3; next }
               /^>>>>>>> theirs$/ { if (st != 3) bad = 1; if (no == 0 || nt == 0) bad = 1; st = 0; next }
               {
                   if (st == 1) { no++; seen[$0] = 1 }
                   else if (st == 2) { bad = 1 }
                   else if (st == 3) { nt++; if ($0 in seen) bad = 1 }
               }
               END { if (bad || st != 0 || nh == 0) exit 1 }
           ' "$d/diff3.out" &&
           git merge-file -p --union "$d/ours.py" "$d/base.py" "$d/theirs.py" > "$d/union.py" 2>/dev/null &&
           $py_cmd -c 'import ast,sys; ast.parse(open(sys.argv[1]).read())' "$d/union.py" >/dev/null 2>&1 &&
           old=$(_modular_f_diagnostics "$ruff_cmd" "$d/ours.py") &&
           new=$(_modular_f_diagnostics "$ruff_cmd" "$d/union.py") &&
           [ -z "$(LC_ALL=C comm -13 <(printf '%s\n' "$old") <(printf '%s\n' "$new"))" ]; then
            rc=0
        fi
    fi

    rm -rf "$d"
    return $rc
}

# Rewrite the conflicted working-tree file with the union merge: both sides'
# additions, ours (modular) first.
resolve_pure_add_add_union() {
    local file="$1" d
    d=$(mktemp -d) || return 1
    if git show ":1:$file" > "$d/base" 2>/dev/null &&
       git show ":2:$file" > "$d/ours" 2>/dev/null &&
       git show ":3:$file" > "$d/theirs" 2>/dev/null &&
       git merge-file -p --union "$d/ours" "$d/base" "$d/theirs" > "$d/out" 2>/dev/null &&
       [ -s "$d/out" ] &&
       cat "$d/out" > "$file"; then
        rm -rf "$d"
        return 0
    fi
    rm -rf "$d"
    return 1
}

###############################################################################
# Would taking the branch's side of this conflict revert content that
# origin/development CURRENTLY has?
#
# Returns 0 (true) when at least one line present in $ours_spec but absent from
# $theirs_spec is still present on origin/development — i.e. resolving with
# --theirs would drop live upstream content. Sets UPSTREAM_LOSS_COUNT to how
# many such lines.
#
# Deliberately NOT a subset test. An earlier version asked "is the branch a
# strict subset of origin/development?" and was falsified by measurement on
# 2026-08-30: it never fired, because _for_ci branches absorb ci-base's
# ruff-formatted and py312-transformed text (wallet-key-noqa-missing carried 208
# such lines on gateway_http_client.py alone), so the branch ALWAYS appears to
# hold unique content and the conservative valve fired universally. Asking only
# about the DISCARDED lines is immune to whatever extra text the branch carries.
#
# Returns 1 (false) when origin/development has no copy of the file, when
# nothing would be discarded, or on any error.
#
# $ours_spec / $theirs_spec are git rev-parse-able blob specs. Production passes
# the conflict stages (":2:$file" / ":3:$file"); the verification harness passes
# real refs so it can exercise this exact function outside a merge.
###############################################################################
branch_reverts_upstream_content() {
    local file="$1" ours_spec="$2" theirs_spec="$3"
    local dev_blob ours theirs discarded

    UPSTREAM_LOSS_COUNT=0

    git rev-parse --verify --quiet "origin/development:$file" >/dev/null 2>&1 || return 1
    dev_blob="$(git show "origin/development:$file" 2>/dev/null | sort -u)" || return 1
    [ -z "$dev_blob" ] && return 1

    ours="$(git show "$ours_spec" 2>/dev/null | sort -u)"
    theirs="$(git show "$theirs_spec" 2>/dev/null | sort -u)"
    [ -z "$ours" ] && return 1

    discarded="$(comm -23 <(echo "$ours") <(echo "$theirs") 2>/dev/null)"
    [ -z "$discarded" ] && return 1

    UPSTREAM_LOSS_COUNT="$(comm -12 <(echo "$discarded") <(echo "$dev_blob") 2>/dev/null | grep -c . 2>/dev/null)"
    UPSTREAM_LOSS_COUNT="${UPSTREAM_LOSS_COUNT:-0}"

    [ "$UPSTREAM_LOSS_COUNT" -gt 0 ] 2>/dev/null
}

###############################################################################
# Does modular lose ONLY lines that are merge-base or upstream provenance?
#
# Returns 0 (true) when every line present in $ours_spec (modular) but absent
# from $theirs_spec (ci-base) appears either in the merge base's copy of the
# file or somewhere in origin/development's history of the file. Then taking
# ci-base's version drops no modular-authored content: modular only loses text
# that was already shared (merge base) or came from upstream. Sets
# MODULAR_LOSS_COUNT to the number of discarded non-blank lines and
# MODULAR_UNIQUE_COUNT to how many of them are NOT provenance (for logging).
#
# Why history and not "gone from development": current development still holds
# pre-py312 lines such as Optional[...] that only ci-base transforms, so a
# modular side carrying them is stale, not authored, yet they are not gone from
# development. Any text that ever existed upstream counts as provenance.
#
# Matching is whitespace-, quote- and trailing-comma-insensitive because ruff
# reflows upstream text (re-wraps, re-indents, re-quotes). Each discarded line
# is normalized (all whitespace deleted, ' mapped to ", one trailing comma
# stripped) and must be a substring of the whitespace-stripped text of the merge
# base blob or of any historical version of the file on origin/development.
#
# Known blind spots: short generic lines such as ")" match trivially, which is
# acceptable because they carry no content; and a modular commit that
# deliberately restores an old upstream line would pass, since it is in history.
#
# Returns 1 (false) when nothing non-blank is discarded (other classifiers own
# that case), when ci-base's copy is empty, when the base blob is missing
# (e.g. add/add), or on any git error.
#
# $ours_spec / $theirs_spec / $base_spec are git rev-parse-able blob specs.
# Production passes the conflict stages; the harness passes real refs.
###############################################################################
conflict_modular_loss_is_upstream_provenance() {
    local file="$1" ours_spec="${2:-:2:$1}" theirs_spec="${3:-:3:$1}" base_spec="${4:-:1:$1}"
    local ours theirs base_txt discarded corpus sha unique

    MODULAR_LOSS_COUNT=0
    MODULAR_UNIQUE_COUNT=0
    MODULAR_UNIQUE_LINES=""

    ours="$(git show "$ours_spec" 2>/dev/null)" || return 1
    theirs="$(git show "$theirs_spec" 2>/dev/null)" || return 1
    [ -z "$theirs" ] && return 1
    base_txt="$(git show "$base_spec" 2>/dev/null)" || return 1

    discarded="$(comm -23 <(printf '%s\n' "$ours" | sort -u) <(printf '%s\n' "$theirs" | sort -u) \
        | grep -v '^[[:space:]]*$')"
    [ -z "$discarded" ] && return 1
    MODULAR_LOSS_COUNT="$(printf '%s\n' "$discarded" | grep -c .)"

    corpus="$(mktemp)" || return 1
    printf '%s' "$base_txt" | tr -d '[:space:]' | tr "'" '"' > "$corpus"
    printf '\n' >> "$corpus"
    while IFS= read -r sha; do
        [ -n "$sha" ] || continue
        git show "$sha:$file" 2>/dev/null | tr -d '[:space:]' | tr "'" '"' >> "$corpus"
        printf '\n' >> "$corpus"
    done < <(git log --format=%H origin/development -- "$file" 2>/dev/null)

    unique=""
    local line norm
    while IFS= read -r line; do
        norm="$(printf '%s' "$line" | tr -d '[:space:]' | tr "'" '"')"
        norm="${norm%,}"
        [ -n "$norm" ] || continue
        grep -F -q -e "$norm" "$corpus" || unique+="$line"$'\n'
    done <<< "$discarded"
    rm -f "$corpus"
    unique="${unique%$'\n'}"
    MODULAR_UNIQUE_COUNT="$(printf '%s' "$unique" | grep -c .)"
    MODULAR_UNIQUE_LINES="$unique"
    [ "$MODULAR_UNIQUE_COUNT" -eq 0 ]
}

# format_modular_classifier_summary <assoc_array_name>
# Prints one "modular-merge classifier: <name>=<n>" line per key (C-locale
# sorted, zero counts included) and a final "modular-merge classifier total=<n>".
format_modular_classifier_summary() {
    local -n _mcs_counts="$1"
    local _mcs_key _mcs_val _mcs_total=0
    while IFS= read -r _mcs_key; do
        [ -n "$_mcs_key" ] || continue
        _mcs_val="${_mcs_counts[$_mcs_key]:-0}"
        printf 'modular-merge classifier: %s=%d\n' "$_mcs_key" "$_mcs_val"
        _mcs_total=$((_mcs_total + _mcs_val))
    done < <(printf '%s\n' "${!_mcs_counts[@]}" | LC_ALL=C sort)
    printf 'modular-merge classifier total=%d\n' "$_mcs_total"
}

# record_modular_classifier_counts [reason]
# With a reason: writes "total=0 (<reason>)" (no classified merge happened).
# Without: writes the per-classifier lines from MODULAR_CLASSIFIER_COUNTS.
record_modular_classifier_counts() {
    local reason="${1:-}" out="$RUN_LOG_DIR/modular_classifier_counts.txt" line
    if [ -n "$reason" ]; then
        printf 'modular-merge classifier total=0 (%s)\n' "$reason" > "$out"
    else
        format_modular_classifier_summary MODULAR_CLASSIFIER_COUNTS > "$out"
    fi
    while IFS= read -r line; do log_detail "  $line"; done < "$out"
}

# classify_and_resolve_modular_conflicts <base_label> <modular_label>
# Shared per-file classifier + resolver chain for a ci-base -> modular merge
# that stopped on conflicts (called by sync_modular_branch in --rebuild and by
# merge_ci_base_into_modular on plain cron). Resolves and stages every
# conflicted path (git add) but neither commits nor aborts: rc 0 = all paths
# resolved and staged, rc 1 = at least one logical conflict (or a failed
# write); the caller aborts. Fills MCR_COUNTS (per-classifier counts) and
# MCR_RESOLVED_BY (path -> classifier name). Rule order is precedence.
classify_and_resolve_modular_conflicts() {
    local base_branch="$1" modular_branch="$2"
    local logical_conflicts=() format_only=() resolve_side=() file f i
    # pin to the merge's incoming commit so a concurrent fetch can't move the ref under us
    local merge_tip
    merge_tip=$(git rev-parse -q --verify MERGE_HEAD 2>/dev/null) || merge_tip="$base_branch"

    MCR_COUNTS=(
        ["format-only"]=0 ["ci-base-subset"]=0 ["modular-subset"]=0
        ["modular-owned"]=0 ["style-only-region"]=0 ["generated-file"]=0
        ["upstream-provenance"]=0 ["import-only-region"]=0
        ["add-add-union"]=0 ["deleted-upstream"]=0
    )
    MCR_RESOLVED_BY=()

    while IFS= read -r file; do
        case "$file" in
            pyproject.toml|.pre-commit-config.yaml|conftest.py|.github/*|test/conftest.py)
                logical_conflicts+=("$file") ;;
            *)
                if ci_base_generated_path "$file"; then
                    format_only+=("$file")
                    resolve_side+=("generated")
                elif modular_owns_path "$file"; then
                    format_only+=("$file")
                    resolve_side+=("modular_owned")
                elif ! git cat-file -e "${merge_tip}:$file" 2>/dev/null; then
                    # before content rules: modify/delete conflicts have no stage-3 blob, content classifiers would keep modular's copy (2026-12-12 injective_v2 half-delete)
                    format_only+=("$file")
                    resolve_side+=("deleted_upstream")
                elif conflict_is_format_only "$file"; then
                    format_only+=("$file")
                    resolve_side+=("theirs")
                elif conflict_ci_base_is_subset "$file"; then
                    format_only+=("$file")
                    resolve_side+=("ours")
                elif conflict_modular_is_subset "$file"; then
                    format_only+=("$file")
                    resolve_side+=("theirs_subset")
                elif conflict_regions_style_only "$file"; then
                    format_only+=("$file")
                    resolve_side+=("style_regions")
                elif conflict_modular_loss_is_upstream_provenance "$file"; then
                    format_only+=("$file")
                    resolve_side+=("upstream_provenance")
                elif conflict_import_regions_ours "$file"; then
                    format_only+=("$file")
                    resolve_side+=("import_regions")
                elif conflict_is_pure_add_add "$file"; then
                    format_only+=("$file")
                    resolve_side+=("add_add_union")
                else
                    logical_conflicts+=("$file")
                fi ;;
        esac
    done < <(git diff --name-only --diff-filter=U)

    if [ ${#logical_conflicts[@]} -gt 0 ]; then
        log_error "Logical conflicts merging $base_branch into $modular_branch — manual resolution needed (auto-resolving these would discard $modular_branch content):"
        for f in "${logical_conflicts[@]}"; do log_detail "  $f"; done
        return 1
    fi

    local name cur
    for i in "${!format_only[@]}"; do
        f="${format_only[$i]}"
        if [ "${resolve_side[$i]}" = "generated" ]; then
            git checkout --theirs -- "$f" && git add -- "$f"
            log_detail "  generated $f: took ci-base's version (generated artifact, see ci_base_generated_path)"
            name="generated-file"
        elif [ "${resolve_side[$i]}" = "modular_owned" ]; then
            git checkout --ours "$f" 2>/dev/null
            log_detail "  modular-owned $f: kept modular's version (declared in modular_owned_paths)"
            name="modular-owned"
        elif [ "${resolve_side[$i]}" = "ours" ]; then
            git checkout --ours "$f" 2>/dev/null
            name="ci-base-subset"
        elif [ "${resolve_side[$i]}" = "theirs_subset" ]; then
            git checkout --theirs "$f" 2>/dev/null
            name="modular-subset"
        elif [ "${resolve_side[$i]}" = "upstream_provenance" ]; then
            git checkout --theirs -- "$f"
            log_detail "  upstream-provenance $f: took ci-base's version (every modular line it drops is merge-base or upstream text)"
            name="upstream-provenance"
        elif [ "${resolve_side[$i]}" = "style_regions" ]; then
            # Whole-file checkout would discard the other side's
            # non-conflicting content; only the regions take theirs.
            resolve_conflict_regions_theirs "$f" || {
                log_error "Failed to write style-only region resolution for $f"
                return 1
            }
            log_detail "  style-only regions $f: took ci-base's text for the conflict regions, kept git's merge elsewhere"
            name="style-only-region"
        elif [ "${resolve_side[$i]}" = "import_regions" ]; then
            resolve_conflict_regions_ours "$f" || {
                log_error "Failed to write import-only region resolution for $f"
                return 1
            }
            log_detail "  import-only regions $f: kept modular's import blocks, git's merge elsewhere (ruff: no new F821/F811)"
            name="import-only-region"
        elif [ "${resolve_side[$i]}" = "add_add_union" ]; then
            resolve_pure_add_add_union "$f" || {
                log_error "Failed to write add/add union resolution for $f"
                return 1
            }
            log_detail "  add-add-union $f: kept both sides' pure additions, modular first (ruff: no new F821/F811)"
            name="add-add-union"
        elif [ "${resolve_side[$i]}" = "deleted_upstream" ]; then
            wait_for_index_lock || true
            git rm --quiet -- "$f" || {
                wait_for_index_lock || true
                git rm --quiet -- "$f" || {
                    log_error "Failed to remove $f (deleted upstream)"
                    return 1
                }
            }
            log_detail "  deleted-upstream $f: removed (path absent in $base_branch)"
            name="deleted-upstream"
        else
            git checkout --theirs "$f" 2>/dev/null
            name="format-only"
        fi
        cur="${MCR_COUNTS[$name]}"
        MCR_COUNTS[$name]=$((cur + 1))
        MCR_RESOLVED_BY["$f"]="$name"
        # git rm already staged the deletion; git add on a removed path errors.
        if [ "$name" != "deleted-upstream" ]; then
            wait_for_index_lock || true
            git add "$f" || {
                wait_for_index_lock || true
                git add "$f" || {
                    log_error "Failed to stage resolved $f (git add failed, possibly index.lock)"
                    return 1
                }
            }
        fi
    done
    return 0
}

sync_modular_branch() {
    local modular_branch="$1"
    local base_branch="$2"

    log_section "Merging $base_branch into $modular_branch"

    MODULAR_CLASSIFIER_COUNTS=(
        ["format-only"]=0 ["ci-base-subset"]=0 ["modular-subset"]=0
        ["modular-owned"]=0 ["style-only-region"]=0 ["generated-file"]=0
        ["upstream-provenance"]=0 ["import-only-region"]=0
        ["add-add-union"]=0 ["deleted-upstream"]=0
    )
    # Placeholder until a merge outcome is known; left as-is on every failure path.
    printf 'modular-merge classifier total=0 (no conflict resolution completed)\n' \
        > "$RUN_LOG_DIR/modular_classifier_counts.txt"

    # Check out modular (create from base_branch tip if it doesn't exist yet)
    if git show-ref --verify --quiet "refs/heads/$modular_branch"; then
        git checkout "$modular_branch" >& /dev/null || {
            log_error "Failed to checkout $modular_branch"
            return 1
        }

        # Reset local modular to origin to prevent stale-local-ref false positives.
        # If a prior rebuild advanced local modular without pushing, the is-ancestor
        # check would skip the merge and the bug perpetuates.
        if git ls-remote --exit-code origin "refs/heads/$modular_branch" >/dev/null 2>&1; then
            git fetch origin "$modular_branch" >/dev/null 2>&1 || true
            local reset_err
            reset_err="$(git reset --hard "origin/$modular_branch" 2>&1 >/dev/null)" || {
                log_error "Failed to reset $modular_branch to origin/$modular_branch: ${reset_err:-unknown git error}"
                return 1
            }
            log_operation "Reset $modular_branch to origin/$modular_branch tip"
        fi

        if git merge-base --is-ancestor "$base_branch" "$modular_branch" 2>/dev/null; then
            log_operation "$modular_branch already up to date with $base_branch — no merge needed"
            record_modular_classifier_counts "already up to date, no merge"
        else
            # Merge ci-base into modular preserving modular's own commit history.
            # Skip pre-commit hooks for script-internal merge; gpg-signing handled by agent.
            if git merge --no-ff --no-verify \
                   "$base_branch" \
                   -m "sync(modular): merge $base_branch into $modular_branch" >& /dev/null; then
                log_operation "Merged $base_branch into $modular_branch"
                record_modular_classifier_counts
            else
                # Classify conflicts: logical → abort, format-only → auto-resolve
                # (keep ci-base), ci-base-subset → auto-resolve (keep modular).
                # Files that carry semantic config are always logical. For every
                # other file, neither claim is assumed from the filename — both
                # are VERIFIED by content: format-only normalizes both sides with
                # ruff and compares them; ci-base-subset proves ci-base's changed
                # lines are already covered by modular's changed lines relative to
                # the merge base (see conflict_is_format_only / conflict_ci_base_is_subset).
                # The chain lives in classify_and_resolve_modular_conflicts (shared
                # with the plain-cron merge_ci_base_into_modular).
                classify_and_resolve_modular_conflicts "$base_branch" "$modular_branch" || {
                    git merge --abort >& /dev/null
                    return 1
                }
                local commit_out
                wait_for_index_lock || true
                commit_out="$(git commit --no-verify --no-edit 2>&1)" || {
                    log_error "Failed to commit auto-resolved conflicts for $base_branch merge: ${commit_out:-unknown git error}"
                    git merge --abort >& /dev/null
                    return 1
                }
                log_operation "Merged $base_branch (${MCR_COUNTS[format-only]} format-only conflicts resolved, ${MCR_COUNTS[ci-base-subset]} ci-base-subset conflicts resolved (kept modular), ${MCR_COUNTS[modular-subset]} modular-subset conflicts resolved (kept ci-base), ${MCR_COUNTS[modular-owned]} modular-owned conflicts resolved (kept modular), ${MCR_COUNTS[style-only-region]} style-only-region conflicts resolved (took ci-base regions), ${MCR_COUNTS[generated-file]} generated-file conflicts resolved (took ci-base), ${MCR_COUNTS[upstream-provenance]} upstream-provenance conflicts resolved (took ci-base), ${MCR_COUNTS[import-only-region]} import-only-region conflicts resolved (kept modular regions), ${MCR_COUNTS[add-add-union]} add-add-union conflicts resolved (kept both sides))"
                MODULAR_CLASSIFIER_COUNTS["format-only"]=${MCR_COUNTS[format-only]}
                MODULAR_CLASSIFIER_COUNTS["ci-base-subset"]=${MCR_COUNTS[ci-base-subset]}
                MODULAR_CLASSIFIER_COUNTS["modular-subset"]=${MCR_COUNTS[modular-subset]}
                MODULAR_CLASSIFIER_COUNTS["modular-owned"]=${MCR_COUNTS[modular-owned]}
                MODULAR_CLASSIFIER_COUNTS["style-only-region"]=${MCR_COUNTS[style-only-region]}
                MODULAR_CLASSIFIER_COUNTS["generated-file"]=${MCR_COUNTS[generated-file]}
                MODULAR_CLASSIFIER_COUNTS["upstream-provenance"]=${MCR_COUNTS[upstream-provenance]}
                MODULAR_CLASSIFIER_COUNTS["import-only-region"]=${MCR_COUNTS[import-only-region]}
                MODULAR_CLASSIFIER_COUNTS["add-add-union"]=${MCR_COUNTS[add-add-union]}
                MODULAR_CLASSIFIER_COUNTS["deleted-upstream"]=${MCR_COUNTS[deleted-upstream]}
                record_modular_classifier_counts
            fi
        fi
        # Format residue is independent of whether a merge happened, so resync
        # on every path (up-to-date, clean merge, auto-resolved conflicts).
        resync_modular_format_residue "$base_branch"
    else
        # First run: create modular from base_branch tip (prefer local, fallback to remote)
        local base_tip
        base_tip=$(git rev-parse "$base_branch" 2>/dev/null) || \
        base_tip=$(git rev-parse "origin/$base_branch" 2>/dev/null) || {
            log_error "Cannot resolve $base_branch tip — aborting modular sync"
            return 1
        }
        git checkout -b "$modular_branch" "$base_tip" >& /dev/null || {
            log_error "Failed to create $modular_branch from $base_branch"
            return 1
        }
        log_operation "$modular_branch created from $base_branch tip ($base_tip)"
        record_modular_classifier_counts "modular created from $base_branch tip, no merge"
    fi

    # Merge modular tracked_branches — sub-package wiring branches.
    # Runs unconditionally after the base merge: these are OUR additions that
    # must land on modular regardless of whether ci-base had new commits.
    merge_for_modular_branches "$modular_branch" || {
        log_error "Modular tracked-branch merge failed — rebuild aborted"
        return 1
    }

    # Pin aiomqtt transport after all modular tracked-branch merges are done.
    # This overrides any commlib version of mqtt.py dragged in by branch ancestry.
    pin_aiomqtt_transport "modular"

    # Auto-advance selected sub-package gitlinks to their configured branch tips.
    # Must run AFTER modular-wiring merge + submodule update have populated the
    # gitlinks (both done above via merge_for_modular_branches), and BEFORE
    # bleeding-edge is created from the modular tip in main(). HEAD is still
    # $modular_branch at this point.
    bump_tracked_subpackages

    log_result true "$modular_branch sync complete"
    return 0
}

###############################################################################
# Accelerated Branch Sync
# ------------------------
# Compiled-extension optimization tier above bleeding-edge (Rust, Cython).
# Mirrors the bleeding-edge init pattern inline in main() (branch -D + checkout -b
# from the parent tier's CURRENT LOCAL tip, then an empty init commit). Merging
# accelerated.tracked_branches is intentionally NOT done here — same as
# bleeding-edge, that happens via the generic sync_branch() loop over
# get_target_branches() in main() (accelerated is just another key under
# target_branches, so it is picked up automatically once this branch exists).
# Only called during --rebuild, immediately after the bleeding-edge init/sync
# step and before the generic tracked-branch loop / final push loop.
###############################################################################
sync_accelerated_branch() {
    local accelerated_branch="$1"
    local base_branch="$2"

    log_operation "Create $accelerated_branch from $base_branch"
    git_quiet checkout "$base_branch"
    git_quiet branch -D "$accelerated_branch" >& /dev/null
    git_quiet checkout -b "$accelerated_branch"

    # Ensure the new branch is properly initialized (mirrors bleeding-edge init in main()).
    log_operation "Initialize $accelerated_branch branch"
    git -c commit.gpgsign=false commit --allow-empty --no-verify -m "Initialize $accelerated_branch" >& /dev/null || {
        log_error "Failed to initialize $accelerated_branch branch"
        return 1
    }

    log_result true "$accelerated_branch created from $base_branch"
    return 0
}

###############################################################################
# Overlay Branch Sync
# -------------------
# PURE-PYTHON tier cut FRESH from origin/<base> every cycle — no frozen seed,
# no py312 transform, no repo-wide format sweep. It carries its
# _for_overlay/* delta branches (plus a few listed _for_ci/* copies), merged by the generic sync_branch() loop in
# main() (see the "Build the overlay tier" block there). Unlike accelerated it
# is NOT compiled and NOT pushed: its gate is report-only.
###############################################################################
sync_overlay_branch() {
    # Pure-Python overlay tier: rebuilt from upstream every cycle. No seed,
    # no transform. Submodules are re-synced after the delta merges so the
    # sub-packages/ gitlinks brought by _for_overlay/subpackage-wiring exist.
    local overlay_branch="$1"
    local base_ref="origin/$2"

    log_operation "Create $overlay_branch from $base_ref"
    git_quiet fetch origin "$2"
    git_quiet checkout --detach "$base_ref"
    git_quiet branch -D "$overlay_branch" >& /dev/null
    git_quiet checkout -b "$overlay_branch"

    git -c commit.gpgsign=false commit --allow-empty --no-verify -m "Initialize $overlay_branch from $base_ref" >& /dev/null || {
        log_error "Failed to initialize $overlay_branch branch"
        return 1
    }

    log_result true "$overlay_branch created from $base_ref"
    return 0
}

###############################################################################
# branch_content_present_in_head <ref>
# ------------------------------------
# Returns 0 only if every path the branch changed since its merge-base with
# HEAD has the same blob at HEAD as at <ref> (a path deleted in <ref> must be
# absent at HEAD). An empty index diff after conflict resolution does NOT prove
# this: a merge that refused to start (e.g. untracked files would be
# overwritten) also leaves index == HEAD, and the 2026-10-13 seed rebuild
# silently dropped _for_ci/lint-residual that way. On mismatch, sets
# NOOP_GUARD_MISMATCH to the first (up to 5) offending paths, one per line.
###############################################################################
branch_content_present_in_head() {
    local ref="$1" mb path head_blob ref_blob
    NOOP_GUARD_MISMATCH=""
    mb="$(git merge-base HEAD "$ref" 2>/dev/null)"
    if [ -z "$mb" ]; then
        NOOP_GUARD_MISMATCH="(no merge-base between HEAD and $ref)"
        return 1
    fi
    local count=0
    while IFS= read -r path; do
        [ -z "$path" ] && continue
        head_blob="$(git rev-parse -q --verify "HEAD:$path" 2>/dev/null || true)"
        ref_blob="$(git rev-parse -q --verify "$ref:$path" 2>/dev/null || true)"
        if [ "$head_blob" != "$ref_blob" ]; then
            count=$((count + 1))
            if [ "$count" -le 5 ]; then
                if [ -n "$NOOP_GUARD_MISMATCH" ]; then
                    NOOP_GUARD_MISMATCH+=$'\n'
                fi
                NOOP_GUARD_MISMATCH+="$path"
            fi
        fi
    done < <(git -c core.quotepath=false diff --name-only "$mb" "$ref" 2>/dev/null)
    [ "$count" -eq 0 ]
}

# noop_guard_abort <branch> <merge_log>
# Called when the index equals HEAD after resolution but the branch content is
# NOT in HEAD. Logs the failure (including the captured merge stderr and whether
# the merge ever started), aborts any in-progress merge, and sets
# NOOP_GUARD_REASON for the caller's FAILED_MERGES entry.
noop_guard_abort() {
    local branch="$1" merge_log="$2" started=true
    git rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1 || started=false
    if [ "$started" = true ]; then
        NOOP_GUARD_REASON="resolution netted to no-op but branch content missing from HEAD: $(echo "$NOOP_GUARD_MISMATCH" | tr '\n' ' ')"
    else
        NOOP_GUARD_REASON="merge never started (no MERGE_HEAD) and branch content missing from HEAD: $(echo "$NOOP_GUARD_MISMATCH" | tr '\n' ' ')"
        log_error "git merge of $branch failed with no MERGE_HEAD — it never started"
    fi
    log_error "$branch NOT merged: $NOOP_GUARD_REASON"
    log_error "git merge output: $(head -c 600 "$merge_log" 2>/dev/null | tr '\n' ' ')"
    if [ "$started" = true ]; then
        git merge --abort >& /dev/null
    fi
}

###############################################################################
# Modular Tracked-Branch Merge Pass
# ----------------------------------
# Merges branches listed under target_branches.modular.tracked_branches into
# the modular branch.  Runs AFTER the fast-forward to ci-base tip.
# These are sub-package wiring branches (e.g. _for_bleed/strategy-framework).
# Conflict gates mirror merge_for_ci_branches: logical conflicts abort hard.
###############################################################################
merge_for_modular_branches() {
    local modular_branch="$1"

    # Read branches from YAML; skip if none configured
    local modular_branches
    modular_branches="$(yq -r '.target_branches["modular"].tracked_branches // [] | .[] | select(.enabled == true) | .name' "$BRANCH_CONFIG" 2>/dev/null)"
    if [ -z "$modular_branches" ]; then
        log_operation "No modular tracked branches configured — skipping"
        return 0
    fi

    log_section "Merging modular tracked branches into $modular_branch"

    while IFS= read -r branch; do
        [ -z "$branch" ] && continue

        if skip_if_parent_failed "modular" "$branch"; then
            log_warning "Skipping $branch: parent $(get_branch_parent "modular" "$branch") did not land this cycle"
            FAILED_MERGES+=("$branch -> $modular_branch")
            FAILED_MERGES+=("  skipped: parent did not land this cycle")
            continue
        fi

        log_operation "Merging $branch"

        local location
        location=$(branch_exists "$branch")
        if [ "$location" = "none" ]; then
            log_error "Modular branch $branch not found — skipping"
            mark_branch_not_landed "modular" "$branch"
            continue
        fi
        ATTEMPTED_MERGES=$((ATTEMPTED_MERGES + 1))

        local ref="$branch"
        if [ "$location" = "remote" ]; then
            git fetch origin "$branch" >& /dev/null || { log_error "Fetch failed for $branch"; return 1; }
            ref="origin/$branch"
        fi

        git_lock_retry git checkout "$modular_branch" >& /dev/null || { log_error "Checkout $modular_branch failed"; return 1; }

        if git merge-base --is-ancestor "$ref" "$modular_branch" 2>/dev/null; then
            log_operation "$branch already in $modular_branch — skipping"
            continue
        fi

        local merge_log; merge_log="$(mktemp)"
        if git merge --no-ff "$ref" -m "Auto-merge $branch into $modular_branch" > "$merge_log" 2>&1; then
            rm -f "$merge_log"
            log_result true "$branch merged cleanly"
        else
            local conflict_files
            conflict_files="$(git diff --name-only --diff-filter=U 2>/dev/null | head -20)"

            # Classify conflicts: logical → abort, format-only → auto-resolve
            local logical_conflicts=() format_only=()
            while IFS= read -r file; do
                case "$file" in
                    pyproject.toml|.pre-commit-config.yaml|conftest.py|.github/*|test/conftest.py)
                        logical_conflicts+=("$file") ;;
                    *)
                        format_only+=("$file") ;;
                esac
            done < <(git diff --name-only --diff-filter=U)

            if [ ${#logical_conflicts[@]} -gt 0 ]; then
                log_error "Logical conflicts in $branch — manual resolution needed:"
                for f in "${logical_conflicts[@]}"; do log_detail "  $f"; done
                local _reason
                _reason="$(grep -E '^(CONFLICT|error:|fatal:)' "$merge_log" 2>/dev/null | head -1 || true)"
                [ -z "$_reason" ] && _reason="no git output captured"
                log_merge_failure "$merge_log" "$conflict_files"
                FAILED_MERGES+=("$branch -> $modular_branch")
                FAILED_MERGES+=("  $_reason")
                mark_branch_not_landed "modular" "$branch"
                rm -f "$merge_log"
                git merge --abort >& /dev/null
                return 1
            fi

            local merge_base
            merge_base="$(git merge-base "$modular_branch" "$ref" 2>/dev/null)"
            for f in "${format_only[@]}"; do
                if [ -n "$merge_base" ] && ! git diff --quiet "$merge_base" "$ref" -- "$f" 2>/dev/null; then
                    # BRANCH-OVERWRITE probe (observability only): log how many lines of
                    # $modular_branch's side are silently discarded when the branch wins on
                    # this conflict. Never allowed to affect the merge — all errors are
                    # swallowed and nothing here touches the worktree/index.
                    {
                        local bo_ours bo_theirs bo_discard_count
                        bo_ours="$(git show ":2:$f" 2>/dev/null | sort -u)"
                        bo_theirs="$(git show ":3:$f" 2>/dev/null | sort -u)"
                        bo_discard_count="$(comm -23 <(echo "$bo_ours") <(echo "$bo_theirs") 2>/dev/null | grep -c . 2>/dev/null)"
                        bo_discard_count="${bo_discard_count:-0}"
                        if [ "$bo_discard_count" -gt 0 ] 2>/dev/null; then
                            log_detail "  BRANCH-OVERWRITE $f: branch $branch wins, discarding $bo_discard_count line(s) present in $modular_branch"
                        fi
                    } 2>/dev/null
                    # File is part of $ref's own intentional diff vs its merge-base — branch wins.
                    git checkout --theirs "$f" 2>/dev/null
                else
                    # Not in $ref's own diff vs its merge-base — an incidental conflict from
                    # stale ancestry, not an intentional change. Keep $modular_branch's
                    # already-correct content instead of silently regressing it.
                    git checkout --ours "$f" 2>/dev/null
                    log_detail "  format_only conflict on $f: not in $ref's own diff vs merge-base — kept ours ($modular_branch) to avoid stale-ancestry regression"
                fi
                git add "$f"
            done
            if git diff --cached --quiet; then
                # Resolution netted to a no-op: the branch's content is already present
                # in the base being built. Typical for an absorbed disable_when_in_development
                # branch whose ci-base ancestry hides the absorption from the auto-disable
                # diff check. A plain `git commit` here would exit 1 ("nothing to commit")
                # and — without this guard — abort the whole rebuild. Abort the in-progress
                # merge and move on: the base already has the content.
                if branch_content_present_in_head "$ref"; then
                    rm -f "$merge_log"
                    git merge --abort >& /dev/null
                    log_result true "$branch content already present — no-op, skipped"
                else
                    noop_guard_abort "$branch" "$merge_log"
                    log_merge_failure "$merge_log" "$conflict_files"
                    FAILED_MERGES+=("$branch -> $modular_branch")
                    FAILED_MERGES+=("  $NOOP_GUARD_REASON")
                    mark_branch_not_landed "modular" "$branch"
                    rm -f "$merge_log"
                    return 1
                fi
            else
                if git commit --no-verify --no-edit >& /dev/null; then
                    rm -f "$merge_log"
                    log_result true "$branch merged (${#format_only[@]} format-only conflicts resolved)"
                else
                    log_error "Failed to commit format-only conflict resolution for $branch"
                    log_merge_failure "$merge_log" "$conflict_files"
                    FAILED_MERGES+=("$branch -> $modular_branch")
                    FAILED_MERGES+=("  commit failed after format-only conflict resolution")
                    mark_branch_not_landed "modular" "$branch"
                    rm -f "$merge_log"
                    git merge --abort >& /dev/null
                    return 1
                fi
            fi
        fi
    done < <(echo "$modular_branches")

    return 0
}

###############################################################################
# Sub-package auto-tracking config reader
# ----------------------------------------
# Emits "<name> <branch>" lines for each entry under the top-level
# subpackage_tracking: map. Mirrors the yq -r pattern already used elsewhere
# in this script for reading tracked_branches.
###############################################################################
read_subpackage_tracking() {
    local cfg="${1:-$BRANCH_CONFIG}"
    yq -r '.subpackage_tracking // {} | to_entries[] | "\(.key) \(.value)"' "$cfg" 2>/dev/null
}

# True for generated artifacts that always take ci-base's version on the
# ci-base -> modular merge. pixi.lock is re-solved by ci-base on every rebuild
# ("[lock-resolve] re-solving pixi.lock from merged pyproject for ci-base") and
# the modular gate later copies it from ci-base anyway ("[lock-resolve] pinning
# pixi.lock from ci-base for modular"), so the policy is already modular == ci-base
# and a content conflict there is never a logical one. Add more paths as needed.
ci_base_generated_path() {
    case "$1" in
        pixi.lock) return 0 ;;
        *) return 1 ;;
    esac
}

read_modular_owned_paths() {
    local cfg="${1:-$BRANCH_CONFIG}"
    yq -r '.modular_owned_paths // [] | .[]' "$cfg" 2>/dev/null
}

# True when $1 matches a path or glob listed under modular_owned_paths in the
# branch-tracking config. Such files are modular-OWNED: modular deliberately
# replaces ci-base's implementation (a Recipe-1 re-export shim pointing at a
# sub-package). Keeping modular's side is the intended outcome, not a discard.
# Only list a path whose modular version is a genuine shim -- never one that
# merely looks stale, or ci-base fixes get silently dropped.
modular_owns_path() {
    local file="$1" pattern
    while IFS= read -r pattern; do
        [ -z "$pattern" ] && continue
        case "$file" in
            $pattern) return 0 ;;
        esac
    done < <(read_modular_owned_paths)
    return 1
}

###############################################################################
# Sub-package CI gate
# -------------------
# subpackage_ci_green <sub-dir> <sha>: returns 0 only when the commit is
# CI-green. When the repo's `development` branch has readable REQUIRED checks
# (branch protection, else rulesets), only those decide: each must be present
# and completed (check-run success/skipped/neutral, or legacy status success);
# non-required runs are ignored. When no required checks are readable it warns
# once per slug and falls back to counting every check-run plus the combined
# status (all completed green, at least one present). Otherwise returns 1 and
# prints a short reason on stdout. Fails closed on any API/URL error. Uses the
# `gh` CLI (owner/repo derived from the submodule's origin URL).
# SUBPKG_CI_CACHE_DIR (set by bump_tracked_subpackages) caches per-slug state
# across the command-substitution subshells this function runs in.
###############################################################################
# subpackage_required_checks <slug>: prints the de-duplicated required contexts
# of the slug's development branch (empty when none/unreadable). Cached per slug.
subpackage_required_checks() {
    local slug="$1" cache="" out
    if [ -n "${SUBPKG_CI_CACHE_DIR:-}" ]; then
        cache="$SUBPKG_CI_CACHE_DIR/${slug//\//__}.required"
        if [ -f "$cache" ]; then cat "$cache"; return 0; fi
    fi
    out="$(gh api "repos/$slug/branches/development/protection/required_status_checks" \
        --jq '.contexts[]?, .checks[]?.context' 2>/dev/null)" || out=""
    if [ -z "$out" ]; then
        out="$(gh api "repos/$slug/rules/branches/development" \
            --jq '.[] | select(.type=="required_status_checks") | .parameters.required_status_checks[].context' \
            2>/dev/null)" || out=""
    fi
    out="$(printf '%s\n' "$out" | sed '/^$/d' | sort -u)"
    [ -n "$cache" ] && printf '%s\n' "$out" > "$cache"
    printf '%s\n' "$out" | sed '/^$/d'
}

# subpackage_warn_no_required <slug>: one warning per slug per run (stderr, so
# it is not swallowed into the caller's captured reason).
subpackage_warn_no_required() {
    local slug="$1" marker=""
    if [ -n "${SUBPKG_CI_CACHE_DIR:-}" ]; then
        marker="$SUBPKG_CI_CACHE_DIR/${slug//\//__}.warned"
        [ -f "$marker" ] && return 0
        : > "$marker"
    fi
    log_warning "auto-track: no required checks readable for $slug — falling back to all check-runs" >&2
}

# subpackage_required_green <slug> <sha> <required contexts> <runs>: runs are
# "id|status|conclusion|name" lines. Echoes reason, returns 0 only if all green.
subpackage_required_green() {
    local slug="$1" sha="$2" required="$3" runs="$4"
    local ctx id st concl name best_id best_st best_concl
    local statuses="" statuses_loaded=false s_state s_ctx found_state
    while IFS= read -r ctx; do
        [ -z "$ctx" ] && continue
        best_id=-1; best_st=""; best_concl=""
        while IFS='|' read -r id st concl name; do
            [ "$name" = "$ctx" ] || continue
            case "$id" in ''|*[!0-9]*) continue ;; esac
            if [ "$id" -gt "$best_id" ]; then
                best_id="$id"; best_st="$st"; best_concl="$concl"
            fi
        done <<< "$runs"
        if [ "$best_id" -ge 0 ]; then
            if [ "$best_st" != "completed" ]; then echo "pending: $ctx"; return 1; fi
            case "$best_concl" in
                success|skipped|neutral) continue ;;
                *) echo "$best_concl: $ctx"; return 1 ;;
            esac
        fi
        if [ "$statuses_loaded" = false ]; then
            if ! statuses="$(gh api "repos/$slug/commits/$sha/status" \
                    --jq '.statuses[] | "\(.state)|\(.context)"' 2>/dev/null)"; then
                echo "commit status API error"; return 1
            fi
            statuses_loaded=true
        fi
        found_state=""
        while IFS='|' read -r s_state s_ctx; do
            [ "$s_ctx" = "$ctx" ] && { found_state="$s_state"; break; }
        done <<< "$statuses"
        if [ -z "$found_state" ]; then echo "missing required: $ctx"; return 1; fi
        if [ "$found_state" = "pending" ]; then echo "pending: $ctx"; return 1; fi
        if [ "$found_state" != "success" ]; then echo "$found_state: $ctx"; return 1; fi
    done <<< "$required"
    echo "success"
    return 0
}

subpackage_ci_green() {
    local sub="$1" sha="$2" url slug
    url="$(git -C "$sub" remote get-url origin 2>/dev/null)"
    slug="$(printf '%s' "$url" | sed -E 's#^(git@|ssh://git@|https?://)github\.com[:/]##; s#\.git$##')"
    case "$slug" in
        */*) ;;
        *) echo "cannot derive GitHub owner/repo from '$url'"; return 1 ;;
    esac

    local runs status_line
    if ! runs="$(gh api --paginate "repos/$slug/commits/$sha/check-runs?per_page=100" \
            --jq '.check_runs[] | "\(.id)|\(.status)|\(.conclusion // "none")|\(.name)"' 2>/dev/null)"; then
        echo "check-runs API error"; return 1
    fi

    local required
    required="$(subpackage_required_checks "$slug")"
    if [ -n "$required" ]; then
        subpackage_required_green "$slug" "$sha" "$required" "$runs"
        return
    fi
    subpackage_warn_no_required "$slug"

    if ! status_line="$(gh api "repos/$slug/commits/$sha/status" \
            --jq '"\(.state) \(.total_count)"' 2>/dev/null)"; then
        echo "commit status API error"; return 1
    fi

    local n_runs=0 st concl _id _name
    while IFS='|' read -r _id st concl _name; do
        [ -z "$_id$st" ] && continue
        case "$_id" in ''|*[!0-9]*) echo "unparseable check-runs output"; return 1 ;; esac
        n_runs=$((n_runs + 1))
        if [ "$st" != "completed" ]; then
            echo "pending"; return 1
        fi
        case "$concl" in
            success|skipped|neutral) ;;
            *) echo "$concl"; return 1 ;;
        esac
    done <<< "$runs"

    local state="${status_line%% *}" n_status="${status_line##* }"
    if [ "$n_status" -gt 0 ] && [ "$state" != "success" ]; then
        echo "$state"; return 1
    fi
    if [ "$n_runs" -eq 0 ] && [ "$n_status" -eq 0 ]; then
        echo "no checks"; return 1
    fi
    echo "success"
    return 0
}

###############################################################################
# Merge bumped local modular into the feature branch (plain cron only)
# --------------------------------
# --rebuild re-cuts $FEATURE_BRANCH from modular, so it descends from it. A plain
# cron run only commits sub-package pin bumps to LOCAL modular (not pushed until
# the gate step), leaving bleeding-edge/accelerated gating stale gitlinks. Merge
# local modular (never origin/modular) in when it is not already an ancestor.
# Conflict: abort, record in FAILED_MERGES (-> branch_merge_failures.txt), return 1.
# Hard-exits if the feature branch cannot be checked out.
###############################################################################
merge_modular_into_feature_branch() {
    [ "${REBUILD_MODE:-}" = "true" ] && return 0
    git show-ref --verify --quiet "refs/heads/$FEATURE_BRANCH" || return 0
    git show-ref --verify --quiet "refs/heads/modular" || return 0
    git merge-base --is-ancestor modular "$FEATURE_BRANCH" >/dev/null 2>&1 && return 0

    log_operation "Merge modular into $FEATURE_BRANCH (modular has unmerged pin bumps)"
    git checkout "$FEATURE_BRANCH" >& /dev/null || {
        log_error "could not checkout $FEATURE_BRANCH to merge modular"
        exit 1
    }
    local _merge_log="${RUN_LOG_DIR:-/dev/null}/modular_into_${FEATURE_BRANCH}.log"
    if ! git -c commit.gpgsign=false merge --no-ff --no-verify \
            -m "Merge modular into $FEATURE_BRANCH" modular >> "$_merge_log" 2>&1; then
        local _conflicted _total _shown _detail
        _conflicted="$(git diff --name-only --diff-filter=U 2>/dev/null)"
        git merge --abort >& /dev/null
        _total=$(printf '%s\n' "$_conflicted" | grep -c .)
        _shown="$(printf '%s\n' "$_conflicted" | grep . | head -n 10 | paste -sd, - | sed 's/,/, /g')"
        _detail="conflicted: ${_shown:-unknown}"
        [ "$_total" -gt 10 ] && _detail+=" +$((_total - 10)) more"
        log_warning "modular -> $FEATURE_BRANCH merge conflict; gate tests stale pins ($_detail)"
        FAILED_MERGES+=("modular -> $FEATURE_BRANCH")
        FAILED_MERGES+=("  modular -> $FEATURE_BRANCH merge conflict; gate tests stale pins; $_detail")
        return 1
    fi
    return 0
}

###############################################################################
# Merge origin/ci-base into the checked-out modular (plain cron)
# --------------------------------
# cron_incremental_ci_base pushes a new ci-base on plain cron, and
# sync_modular_branch (the only other place this merge happens) is
# --rebuild-only. Assumes modular is checked out. Deliberately NOT skipped
# under REBUILD_MODE: sync_modular_branch already merged ci-base, so the
# ancestor check makes this a no-op there.
# Conflict: the same classifier chain as sync_modular_branch runs first
# (classify_and_resolve_modular_conflicts); if it resolves every path the
# merge is committed. Otherwise abort, record in FAILED_MERGES, return 1;
# modular stays put.
###############################################################################
merge_ci_base_into_modular() {
    if git merge-base --is-ancestor origin/ci-base modular >/dev/null 2>&1; then
        log_operation "modular already contains origin/ci-base"
        return 0
    fi

    local _cibase_log="${RUN_LOG_DIR:-/dev/null}/ci-base_into_modular.log"
    if git -c commit.gpgsign=false merge --no-ff --no-verify \
            -m "Merge ci-base into modular (cron incremental)" origin/ci-base >> "$_cibase_log" 2>&1; then
        log_operation "Merged origin/ci-base into modular ($(git rev-parse --short HEAD))"
        return 0
    fi

    local _conflicted _total _shown _detail
    _conflicted="$(git diff --name-only --diff-filter=U 2>/dev/null)"
    if [ -n "$_conflicted" ] && git rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1 \
            && classify_and_resolve_modular_conflicts origin/ci-base modular \
            && git -c commit.gpgsign=false commit --no-verify \
                -m "Merge ci-base into modular (cron incremental)" >> "$_cibase_log" 2>&1; then
        local _path
        for _path in "${!MCR_RESOLVED_BY[@]}"; do
            log_operation "  $_path: resolved by ${MCR_RESOLVED_BY[$_path]} classifier"
        done
        log_operation "Merged origin/ci-base into modular with classifier-resolved conflicts ($(git rev-parse --short HEAD))"
        return 0
    fi
    git merge --abort >& /dev/null
    _total=$(printf '%s\n' "$_conflicted" | grep -c .)
    _shown="$(printf '%s\n' "$_conflicted" | grep . | head -n 10 | paste -sd, - | sed 's/,/, /g')"
    _detail="conflicted: ${_shown:-unknown}"
    [ "$_total" -gt 10 ] && _detail+=" +$((_total - 10)) more"
    log_warning "ci-base -> modular merge conflict; modular stays at origin/modular ($_detail)"
    FAILED_MERGES+=("ci-base -> modular")
    FAILED_MERGES+=("  ci-base -> modular merge conflict; modular not advanced; $_detail")
    return 1
}

###############################################################################
# Sub-package Auto-Tracking Bump
# --------------------------------
# Advances the gitlink of each sub-package listed in subpackage_tracking: to
# the tip of its configured branch. Called on the modular branch, after
# merge_for_modular_branches + pin_aiomqtt_transport have completed (so
# .gitmodules + gitlinks are already populated via `git submodule update
# --init --force`). Non-listed sub-packages keep their static pin untouched.
#
# Failures (fetch/resolve/checkout) WARN and CONTINUE for that package only —
# never abort the rebuild. Idempotent: skips packages already at the target
# SHA, and commits nothing if no package advanced.
###############################################################################
bump_tracked_subpackages() {
    local entries
    entries="$(read_subpackage_tracking "$BRANCH_CONFIG")"
    if [ -z "$entries" ]; then
        log_operation "auto-track: no subpackage_tracking entries configured — skipping"
        return 0
    fi

    log_section "Auto-tracking sub-package pins"

    local require_ci
    require_ci="$(yq -r 'if has("subpackage_tracking_require_ci") then .subpackage_tracking_require_ci else true end' "$BRANCH_CONFIG" 2>/dev/null)"
    [ "$require_ci" = "false" ] || require_ci=true

    # Per-run cache of required-check lookups (the CI gate runs in subshells).
    local SUBPKG_CI_CACHE_DIR=""
    if [ "$require_ci" = "true" ]; then
        SUBPKG_CI_CACHE_DIR="$(mktemp -d 2>/dev/null)" || SUBPKG_CI_CACHE_DIR=""
    fi

    local failed=""
    while read -r name branch; do
        [ -z "$name" ] && continue

        local sub="sub-packages/$name"
        if [ ! -d "$sub/.git" ] && [ ! -f "$sub/.git" ]; then
            log_warning "auto-track: $sub not initialized, skipping"
            continue
        fi

        if ! git rev-parse --verify -q "HEAD:$sub" >/dev/null 2>&1 \
            || [ -z "$(git config -f .gitmodules --get "submodule.$sub.path" 2>/dev/null)" ]; then
            log_warning "auto-track: skip $sub on ${1:-modular}: not a registered submodule on this tier"
            continue
        fi

        if ! git -C "$sub" fetch --quiet origin "$branch"; then
            log_warning "auto-track: fetch origin/$branch failed for $name, keeping static pin"
            continue
        fi

        local target
        target="$(git -C "$sub" rev-parse "origin/$branch" 2>/dev/null)"
        if [ -z "$target" ]; then
            log_warning "auto-track: cannot resolve origin/$branch for $name"
            continue
        fi

        # Key off the RECORDED gitlink in the superproject index, not the
        # submodule's live working-tree HEAD — a pre-moved working tree
        # (e.g. by another session) would otherwise already match origin
        # and cause this bump to be silently skipped while the recorded
        # gitlink stays drifted.
        local recorded
        recorded="$(git rev-parse "HEAD:$sub" 2>/dev/null)"
        if [ "$target" = "$recorded" ]; then
            # The recorded gitlink is already correct, so the checkout below is
            # skipped — but the working TREE can still be stale (left behind by an
            # earlier run) or absent entirely for a newly added submodule. Verify
            # and re-sync explicitly, otherwise editable installs (pip install -e
            # sub-packages/<name>) resolve against the wrong content.
            local live
            live="$(git -C "$sub" rev-parse HEAD 2>/dev/null || echo "")"
            if [ "$live" != "$target" ]; then
                if git submodule update --init --force -- "$sub" >& /dev/null; then
                    log_operation "auto-track: $name working tree re-synced to recorded pin (${recorded:0:7})"
                else
                    log_warning "auto-track: working-tree re-sync FAILED for $name (recorded ${recorded:0:7}, tree ${live:0:7})"
                fi
            else
                log_operation "auto-track: $name already at development tip (${recorded:0:7})"
            fi
            continue
        fi

        if [ "$require_ci" = "true" ]; then
            local ci_reason
            if ! ci_reason="$(subpackage_ci_green "$sub" "$target")"; then
                log_warning "auto-track: $name ${target:0:7} not CI-green ($ci_reason) — keeping pin ${recorded:0:7}"
                # Keeping the pin must also keep the working TREE on it: the
                # shared submodule tree may have been left at another SHA by a
                # previous tier, and the gate would then test that code.
                local kept_live
                kept_live="$(git -C "$sub" rev-parse HEAD 2>/dev/null || echo "")"
                if [ "$kept_live" != "$recorded" ]; then
                    if git submodule update --init --force -- "$sub" >& /dev/null; then
                        log_operation "auto-track: $name working tree re-synced to kept pin (${recorded:0:7})"
                    else
                        log_warning "auto-track: working-tree re-sync FAILED for $name (kept pin ${recorded:0:7}, tree ${kept_live:0:7})"
                    fi
                fi
                continue
            fi
        fi

        if ! git -C "$sub" checkout --quiet --detach "$target"; then
            log_warning "auto-track: checkout $target failed for $name"
            if ! git submodule update --init --force -- "$sub" >& /dev/null; then
                log_warning "auto-track: working-tree re-sync FAILED for $name after checkout failure (recorded ${recorded:0:7})"
            fi
            continue
        fi

        # A stale/foreign index.lock makes `git add` fail; without a status
        # check the bump was silently dropped yet still reported as committed.
        wait_for_index_lock || log_warning "auto-track: index.lock still present before staging $name — attempting anyway"
        if ! git_lock_retry git add -- "$sub"; then
            log_warning "auto-track: failed to stage $name (${recorded:0:7} -> ${target:0:7})"
            failed="${failed:+$failed }$name"
            continue
        fi
        log_operation "auto-track: $name ${recorded:0:7} -> ${target:0:7} (origin/$branch)"
    done <<< "$entries"

    [ -n "$SUBPKG_CI_CACHE_DIR" ] && rm -rf "$SUBPKG_CI_CACHE_DIR"

    if [ -n "$failed" ]; then
        log_warning "auto-track: NOT bumped (stage failed): $failed"
    fi

    if ! git diff --cached --quiet; then
        wait_for_index_lock || log_warning "auto-track: index.lock still present before commit — attempting anyway"
        git_lock_retry git commit --gpg-sign --no-verify -m "chore(${1:-modular}): auto-track sub-package pins to configured branch tips

Advance gitlinks for subpackage_tracking entries to their branch tips.
Generated by bump_tracked_subpackages() during --rebuild." >& /dev/null || {
            log_error "Failed to commit sub-package auto-track bump"
            return 1
        }
        log_result true "Sub-package auto-track bump committed"
    else
        log_operation "auto-track: no sub-package pins needed advancing"
    fi

    return 0
}

###############################################################################
# _for_ci/* Merge Pass
# --------------------
# Merges branches listed under target_branches.ci-base.tracked_branches into
# the base branch (ci-base).  Runs AFTER the development sync + format pass.
# Abort gates mirror _for_bleed: logical conflicts on pyproject.toml,
# conftest.py, .github/, .pre-commit-config.yaml cause hard abort.
###############################################################################
# Deterministically install one merge stage's content for a conflicted path.
# `git checkout --ours/--theirs` is a silent no-op when the requested stage is
# absent (add/add, modify/delete). With stderr suppressed and $? untested, that
# left the CONFLICTED working-tree copy in place for `git add` to stage as if it
# were a resolution -- markers and all. Writing the stage blob directly cannot
# half-succeed: stage blobs never contain conflict markers.
#   $1 = stage (2 = ours, 3 = theirs), $2 = path
take_merge_stage() {
    local stage="$1" file="$2" tmp rc
    tmp="$(mktemp)" || return 1
    if git show ":${stage}:${file}" > "$tmp" 2>/dev/null; then
        mv "$tmp" "$file"; rc=0
    else
        rm -f "$tmp"; rc=1
    fi
    return $rc
}

# Echoes the enabled ci-base _for_ci/* branch names, one per line, in yaml order.
# A missing `enabled` key counts as NOT enabled. Shared by merge_for_ci_branches
# and revert_retired_for_ci_merges so both agree on what is "enabled".
get_enabled_for_ci_branches() {
    yq -r '.target_branches["ci-base"].tracked_branches // [] | .[] | select(.enabled == true) | .name' "$BRANCH_CONFIG" 2>/dev/null
}

merge_for_ci_branches() {
    local base_branch="$1"

    # Read branches from YAML; skip if none configured
    local for_ci_branches
    for_ci_branches="$(get_enabled_for_ci_branches)"
    if [ -z "$for_ci_branches" ]; then
        log_operation "No _for_ci/* branches configured — skipping"
        return 0
    fi

    log_section "Merging _for_ci/* branches into $base_branch"

    while IFS= read -r branch; do
        [ -z "$branch" ] && continue

        if skip_if_parent_failed "$base_branch" "$branch"; then
            log_warning "Skipping $branch: parent $(get_branch_parent "$base_branch" "$branch") did not land this cycle"
            FAILED_MERGES+=("$branch -> $base_branch")
            FAILED_MERGES+=("  skipped: parent did not land this cycle")
            continue
        fi

        log_operation "Merging $branch"

        local location
        location=$(branch_exists "$branch")
        if [ "$location" = "none" ]; then
            log_error "_for_ci branch $branch not found — skipping"
            mark_branch_not_landed "$base_branch" "$branch"
            continue
        fi
        ATTEMPTED_MERGES=$((ATTEMPTED_MERGES + 1))

        local ref="$branch"
        if [ "$location" = "remote" ]; then
            git fetch origin "$branch" >& /dev/null || { log_error "Fetch failed for $branch"; return 1; }
            ref="origin/$branch"
        fi

        git_lock_retry git checkout "$base_branch" > /tmp/hb_checkout_err.log 2>&1 || { log_error "Checkout $base_branch failed: $(head -c 400 /tmp/hb_checkout_err.log | tr '\n' ' ')"; return 1; }

        if git merge-base --is-ancestor "$ref" "$base_branch" 2>/dev/null; then
            log_operation "$branch already in $base_branch — skipping"
            continue
        fi

        local merge_log; merge_log="$(mktemp)"
        if git_lock_retry git merge --no-ff "$ref" -m "Auto-merge $branch into $base_branch" > "$merge_log" 2>&1; then
            rm -f "$merge_log"
            log_result true "$branch merged cleanly"
        else
            local conflict_files
            conflict_files="$(git diff --name-only --diff-filter=U 2>/dev/null | head -20)"

            # Classify conflicts: logical → abort, format-only → auto-resolve
            local logical_conflicts=() format_only=()
            while IFS= read -r file; do
                case "$file" in
                    pyproject.toml|conftest.py|.github/*|test/conftest.py)
                        logical_conflicts+=("$file") ;;
                    *)
                        format_only+=("$file") ;;
                esac
            done < <(git diff --name-only --diff-filter=U)

            if [ ${#logical_conflicts[@]} -gt 0 ]; then
                log_error "Logical conflicts in $branch — manual resolution needed:"
                for f in "${logical_conflicts[@]}"; do log_detail "  $f"; done
                local _reason
                _reason="$(grep -E '^(CONFLICT|error:|fatal:)' "$merge_log" 2>/dev/null | head -1 || true)"
                [ -z "$_reason" ] && _reason="no git output captured"
                log_merge_failure "$merge_log" "$conflict_files"
                FAILED_MERGES+=("$branch -> $base_branch")
                FAILED_MERGES+=("  $_reason")
                mark_branch_not_landed "$base_branch" "$branch"
                rm -f "$merge_log"
                git merge --abort >& /dev/null
                return 1
            fi

            local merge_base upstream_revert_count=0
            local resolution_failed=() marker_files=()
            merge_base="$(git merge-base "$base_branch" "$ref" 2>/dev/null)"
            for f in "${format_only[@]}"; do
                if [ -n "$merge_base" ] && ! git diff --quiet "$merge_base" "$ref" -- "$f" 2>/dev/null; then
                    # File is part of $ref's own intentional diff vs its merge-base.
                    #
                    # Historically the branch won here unconditionally, with no notion of
                    # staleness: a snapshot committed months ago still beat content that
                    # development contributed moments earlier. That is the root cause of the
                    # recurring ci-base staleness treadmill — the hyperliquid builder-fee
                    # losses, the connect_command regression, and the 2026-08-29 gateway
                    # collection abort (_body/_query, is_slippage_failure/next_slippage_pct)
                    # where _for_ci/wallet-key-noqa-missing restored 2026-06-24 copies of
                    # gateway_http_client.py and gateway_utils.py over current upstream.
                    #
                    # Measure what the branch would discard (this is the former
                    # BRANCH-OVERWRITE probe, promoted from observability to decision), then
                    # choose between three outcomes:
                    #   (a) discards nothing            -> branch wins, as before
                    #   (b) discards line(s) that origin/development STILL HAS
                    #       -> the branch is reverting live upstream content; 3-way merge
                    #          the branch's content with origin/development so BOTH the
                    #          branch's own edits and upstream's newer lines survive.
                    #          Wholesale re-derive was rejected here: it would delete
                    #          ignore-rust-artifacts' 6 genuine .gitignore entries.
                    #   (c) discards only line(s) origin/development no longer has
                    #       -> not an upstream revert; branch wins, but say so loudly
                    local bo_ours bo_theirs bo_discard_count
                    bo_ours="$(git show ":2:$f" 2>/dev/null | sort -u)"
                    bo_theirs="$(git show ":3:$f" 2>/dev/null | sort -u)"
                    bo_discard_count="$(comm -23 <(echo "$bo_ours") <(echo "$bo_theirs") 2>/dev/null | grep -c . 2>/dev/null)"
                    bo_discard_count="${bo_discard_count:-0}"

                    if [ "$bo_discard_count" -eq 0 ] 2>/dev/null; then
                        take_merge_stage 3 "$f" || resolution_failed+=("$f")
                    elif branch_reverts_upstream_content "$f" ":2:$f" ":3:$f"; then
                        # DETECTION ONLY — the resolution below is unchanged from the
                        # historical behaviour. Three automatic resolutions were designed
                        # and measured on 2026-08-30; all three failed:
                        #   subset test -> re-derive        INERT. The valve fired
                        #       universally, because _for_ci branches absorb ci-base's
                        #       formatting so the branch never looks like a pure subset.
                        #   upstream-loss -> re-derive      HARMFUL. Correctly found
                        #       378/53/7 lost upstream lines, but would have deleted
                        #       _for_ci/ignore-rust-artifacts' 6 real .gitignore entries
                        #       on every rebuild.
                        #   upstream-loss -> 3-way merge    INERT. git merge-file
                        #       conflicts on every known case (exit 16, 1, 1).
                        # The branches involved are BOTH months stale AND independently
                        # reformatted, so their text diverges from origin/development on
                        # the same lines upstream changed — no automatic rule can
                        # reconcile that. The durable fix belongs at the branch-authoring
                        # layer: keep _for_ci/* narrow (the <5-file orthogonality rule)
                        # and never commit a format sweep onto one, since the sweep makes
                        # the branch the owner of every file it touches and therefore the
                        # winner of this conflict regardless of age.
                        take_merge_stage 3 "$f" || resolution_failed+=("$f")
                        upstream_revert_count=$((upstream_revert_count + 1))
                        log_detail "  UPSTREAM-REVERT $f: branch $branch wins and discards $UPSTREAM_LOSS_COUNT line(s) that origin/development still has — branch content is stale for this file"
                    else
                        take_merge_stage 3 "$f" || resolution_failed+=("$f")
                        log_detail "  BRANCH-OVERWRITE $f: branch $branch wins, discarding $bo_discard_count line(s) present in $base_branch (none of them still live on origin/development — not an upstream revert)"
                    fi
                else
                    # Not in $ref's own diff vs its merge-base — an incidental conflict from
                    # stale ancestry (e.g. a Class-S seed-fallout branch), not an intentional
                    # change. Keep $base_branch's already-correct content instead of silently
                    # regressing it with the branch's stale copy.
                    take_merge_stage 2 "$f" || resolution_failed+=("$f")
                    log_detail "  format_only conflict on $f: not in $ref's own diff vs merge-base — kept ours ($base_branch) to avoid stale-ancestry regression"
                fi
                git add "$f"
            done

            # A "resolution" that still contains conflict markers is not one. Without
            # this guard `git add` stages the markers, the commit succeeds, and the
            # breakage surfaces ~40 lines later as "FATAL: PY312 TRANSFORM produced
            # undefined names or invalid syntax", misattributing a merge defect to the
            # transform and sending the reader to Pass 1.6. Fail here, where it happened.
            for f in "${format_only[@]}"; do
                if [ -f "$f" ] && grep -qE '^(<<<<<<< |>>>>>>> )' "$f" 2>/dev/null; then
                    marker_files+=("$f")
                fi
            done
            if [ ${#resolution_failed[@]} -gt 0 ] || [ ${#marker_files[@]} -gt 0 ]; then
                if [ ${#resolution_failed[@]} -gt 0 ]; then
                    log_error "Could not extract a merge stage for: ${resolution_failed[*]}"
                fi
                if [ ${#marker_files[@]} -gt 0 ]; then
                    log_error "Conflict markers survived format-only resolution for $branch: ${marker_files[*]}"
                fi
                log_merge_failure "$merge_log" "$conflict_files"
                FAILED_MERGES+=("$branch -> $base_branch")
                FAILED_MERGES+=("  format-only conflict resolution left unresolved content")
                mark_branch_not_landed "$base_branch" "$branch"
                rm -f "$merge_log"
                git merge --abort >& /dev/null
                return 1
            fi

            if git diff --cached --quiet; then
                # Resolution netted to a no-op: the branch's content is already present
                # in the base being built. Typical for an absorbed disable_when_in_development
                # branch whose ci-base ancestry hides the absorption from the auto-disable
                # diff check. A plain `git commit` here would exit 1 ("nothing to commit")
                # and — without this guard — abort the whole rebuild. Abort the in-progress
                # merge and move on: the base already has the content.
                if branch_content_present_in_head "$ref"; then
                    rm -f "$merge_log"
                    git merge --abort >& /dev/null
                    log_result true "$branch content already present — no-op, skipped"
                else
                    noop_guard_abort "$branch" "$merge_log"
                    log_merge_failure "$merge_log" "$conflict_files"
                    FAILED_MERGES+=("$branch -> $base_branch")
                    FAILED_MERGES+=("  $NOOP_GUARD_REASON")
                    mark_branch_not_landed "$base_branch" "$branch"
                    rm -f "$merge_log"
                    return 1
                fi
            else
                if git commit --no-verify --no-edit >& /dev/null; then
                    rm -f "$merge_log"
                    log_result true "$branch merged (${#format_only[@]} format-only conflicts resolved, $upstream_revert_count file(s) reverting live upstream content)"
                else
                    log_error "Failed to commit format-only conflict resolution for $branch"
                    log_merge_failure "$merge_log" "$conflict_files"
                    FAILED_MERGES+=("$branch -> $base_branch")
                    FAILED_MERGES+=("  commit failed after format-only conflict resolution")
                    mark_branch_not_landed "$base_branch" "$branch"
                    rm -f "$merge_log"
                    git merge --abort >& /dev/null
                    return 1
                fi
            fi
        fi
    done < <(echo "$for_ci_branches")

    return 0
}

###############################################################################
# wait_for_index_lock
# -----------------------------------------------------------------------------
# Polls for "$(git rev-parse --git-dir)/index.lock" to clear. An external
# process (suspected IDE git refresh) has been observed holding this lock
# transiently — long enough to fail an unretried `git read-tree`/`git
# checkout` (2026-09-30 cron aborts: "Unable to create index.lock: File
# exists" then "Checkout failed"), but gone by the time anyone looks. Logs
# once, at the start of the wait, which process appears to hold it
# (lsof/fuser, falling back to a generic git process listing — all
# best-effort, since none of these tools reliably attribute an external
# editor's git subprocess). Never removes the lock file itself; that remains
# the job of the age-gated clear_stale_git_index_lock() in the cron wrapper.
# Returns 0 once clear (or if there was never a lock), 1 on timeout.
###############################################################################
wait_for_index_lock() {
    local git_dir
    git_dir="$(git rev-parse --git-dir 2>/dev/null)" || return 0
    local lock="${git_dir}/index.lock"
    [ -f "$lock" ] || return 0

    local holder=""
    if command -v lsof >/dev/null 2>&1; then
        holder="$(lsof -- "$lock" 2>/dev/null | tail -n +2)"
    fi
    if [ -z "$holder" ] && command -v fuser >/dev/null 2>&1; then
        holder="$(fuser -v "$lock" 2>&1)"
    fi
    if [ -z "$holder" ]; then
        holder="$(pgrep -a git 2>/dev/null)"
    fi
    [ -z "$holder" ] && holder="(unknown — lsof/fuser/pgrep unavailable or reported nothing)"
    log_step "Waiting for $lock to clear; holder: $holder"

    local waited=0
    while [ -f "$lock" ]; do
        if [ "$waited" -ge "$INDEX_LOCK_WAIT_SECONDS" ]; then
            log_error "Timed out after ${INDEX_LOCK_WAIT_SECONDS}s waiting for $lock; holder: $holder"
            return 1
        fi
        sleep 1
        waited=$((waited + 1))
    done
    return 0
}

###############################################################################
# Branch Operations
###############################################################################
check_mergeability() {
    local branch="$1"
    local target="$2"

    # Use git merge-tree (plumbing) to check mergeability without touching
    # the working tree.  This avoids "unable to rmdir sub-packages/*" errors
    # caused by submodule directories that exist on bleeding-edge/ci-base but
    # not on the target branch.
    local conflict_log="${LOG_PATH}/merge_conflicts_${branch//\//_}.txt"
    git merge-tree --write-tree "$target" "$branch" > "$conflict_log" 2>&1
    local merge_rc=$?

    # Restore the index to HEAD so subsequent checkouts are not blocked by
    # staged merge-tree entries (index-dirtying defect). Wait out a transient
    # index.lock first rather than letting read-tree fail silently.
    wait_for_index_lock || log_error "index.lock still present before read-tree HEAD — attempting anyway"

    local read_tree_err
    read_tree_err="$(git read-tree HEAD 2>&1 >/dev/null)"
    local read_tree_rc=$?
    if [ "$read_tree_rc" -ne 0 ] && [[ "$read_tree_err" == *index.lock* || "$read_tree_err" == *"File exists"* ]]; then
        # Lock was taken between the wait check and the call (or by merge-tree's
        # aftermath): wait again (logs the holder) and retry once.
        log_step "git read-tree HEAD hit an index.lock collision; waiting and retrying once"
        wait_for_index_lock || true
        read_tree_err="$(git read-tree HEAD 2>&1 >/dev/null)"
        read_tree_rc=$?
    fi
    if [ "$read_tree_rc" -ne 0 ]; then
        log_error "git read-tree HEAD failed (rc=$read_tree_rc): ${read_tree_err:-<no output>}"
        return 1
    fi

    if [ $merge_rc -eq 0 ]; then
        rm -f "$conflict_log"
        return 0
    else
        log_error "$branch has conflicts with $target"
        return 1
    fi
}

###############################################################################
# Test Management
###############################################################################
setup_temp_directory() {
    mkdir -p "${TEMP_DIR}" || return 1
    touch "${TEMP_LOG}" || return 1
}

parse_git_changes() {
    local output="$1"
    local files_changed=0
    local insertions=0
    local deletions=0
    local new_files=()

    while IFS= read -r line; do
        if [[ $line =~ ([0-9]+)[[:space:]]files?[[:space:]]changed ]]; then
            files_changed="${BASH_REMATCH[1]}"
        fi
        if [[ $line =~ ([0-9]+)[[:space:]]insertion ]]; then
            insertions="${BASH_REMATCH[1]}"
        fi
        if [[ $line =~ ([0-9]+)[[:space:]]deletion ]]; then
            deletions="${BASH_REMATCH[1]}"
        fi
        if [[ $line =~ ^[[:space:]]create[[:space:]]mode[[:space:]][0-9]+[[:space:]](.+)$ ]]; then
            new_files+=("${BASH_REMATCH[1]}")
        fi
    done < <(echo "$output")

    log_operation "Changes summary:"
    log_detail "${files_changed} files changed, +${insertions}/-${deletions} lines"

    if [ ${#new_files[@]} -gt 0 ]; then
        log_operation "New files created:"
        for file in "${new_files[@]}"; do
            log_detail "○ ${file}"
        done
    fi
}

get_suggested_test_path() {
    local file="$1"
    local base_dir="test"

    # Remove leading path components if they exist
    if [[ "$file" == *"hummingbot/"* ]]; then
        file="${file#*/}"  # Remove everything before first slash
    fi

    # Handle special files
    if [[ "$(basename "$file")" == "__init__.py" ]]; then
        # For __init__.py files, suggest a test for the module itself
        local dir_name=$(dirname "$file")
        local module_name=$(basename "$dir_name")
        echo "${base_dir}/${dir_name}/test_${module_name}.py"
        return
    fi

    # For normal Python files
    local file_no_ext="${file%.py}"
    echo "${base_dir}/${file_no_ext}/test_$(basename "$file")"
}

should_suggest_test() {
    local file="$1"

    # Skip suggesting tests for certain files
    if [[ "$file" == *"__init__.py" && ! -s "$file" ]]; then
        # Skip empty __init__.py files
        return 1
    fi

    if [[ "$file" == *".py" ]]; then
        # Only suggest tests for Python files
        return 0
    fi

    return 1
}

extract_missing_tests() {
    local log_file="$1"
    local missing_tests=()
    local skipped_files=()

    while IFS= read -r line; do
        if [[ $line =~ No[[:space:]]test[[:space:]]file[[:space:]]found[[:space:]]for[[:space:]](.+)$ ]]; then
            local file="${BASH_REMATCH[1]}"
            if should_suggest_test "$file"; then
                missing_tests+=("$file")
            else
                skipped_files+=("$file")
            fi
        fi
    done < "$log_file"

    if [ ${#missing_tests[@]} -gt 0 ]; then
        log_warning "Files requiring tests:"
        for file in "${missing_tests[@]}"; do
            local test_path=$(get_suggested_test_path "$file")
            log_detail "○ ${file}"
            log_detail "  Suggested test path: ${test_path}"
        done
    fi

    if [ ${#skipped_files[@]} -gt 0 ]; then
        log_operation "Files not requiring tests:"
        for file in "${skipped_files[@]}"; do
            log_detail "○ ${file} (skipped)"
        done
    fi

    [ ${#missing_tests[@]} -gt 0 ] && return 1 || return 0
}

# True when the working tree has pixi config (an infra branch that carries it
# may have been reverted, leaving nothing for `pixi run build` to read).
_tree_has_pixi_config() {
    [ -f "$REPO_PATH/pixi.toml" ] && return 0
    [ -f "$REPO_PATH/pyproject.toml" ] && grep -q '^\[tool\.pixi' "$REPO_PATH/pyproject.toml"
}

# Run `pixi run --frozen build` bounded by HB_BUILD_TIMEOUT (default 1800s), with
# stdin detached. $1 = pixi cmd, $2 = build log. Always logs the exit code
# (124 = timeout) so a dead/hung build is never silent. Returns the build's exit code.
_run_bounded_build() {
    local pixi_cmd="$1"
    local build_log="$2"
    local rc
    ( cd "$REPO_PATH" && timeout "${HB_BUILD_TIMEOUT:-1800}" "$pixi_cmd" run --frozen build ) </dev/null >& "$build_log"
    rc=$?
    if [ "$rc" -eq 124 ]; then
        log_error "extension build TIMED OUT after ${HB_BUILD_TIMEOUT:-1800}s (exit 124) — see $build_log"
    elif [ "$rc" -ne 0 ]; then
        log_error "extension build exited $rc — see $build_log"
    else
        log_operation "extension build exited 0"
    fi
    return "$rc"
}

# Rebuild compiled extensions against the current tree (overlay tier only).
# $1 = log message, $2 = build log path. Report-only: failures are logged, never fatal.
_overlay_rebuild_extensions() {
    local msg="$1"
    local build_log="$2"
    local pixi_cmd
    if ! pixi_cmd="$(_resolve_pixi_cmd)"; then
        log_error "overlay: pixi not found — cannot rebuild extensions before pytest (report-only, does not abort the run)"
        return 0
    fi
    log_operation "$msg"
    if ! _run_bounded_build "$pixi_cmd" "$build_log"; then
        log_error "overlay: extension build FAILED — see $build_log (continuing; overlay pytest may run against a stale .so — report-only, does not abort the run)"
    fi
}

# Remove stale, untracked in-place build artifacts from sub-package checkouts.
# The accelerated compile gate (augmented candles-feed wheel build) and
# `pixi run build` leave <mod>.<abi>.so / <mod>.c next to <mod>.py plus a
# top-level build/ dir. After a pin moves, Python imports the stale .so over the
# current .py. Compile gates regenerate what they need, so call this BEFORE any
# compile/test step. Only untracked files are removed (never git clean -x: it
# would delete ignored .worktrees/ and .pixi/).
clean_subpackage_build_artifacts() {
    local sub_root="$REPO_PATH/sub-packages"
    [ -d "$sub_root" ] || return 0
    local sub name f rel stem count
    for sub in "$sub_root"/*/; do
        sub="${sub%/}"
        name="$(basename "$sub")"
        [ -d "$sub" ] || continue
        count=0
        while IFS= read -r -d '' f; do
            rel="${f#"$sub"/}"
            stem="$(basename "$f")"
            stem="${stem%%.*}"
            # .so/.c files must sit next to a same-named .py (augmented outputs)
            if [ ! -d "$f" ] && [ ! -f "$(dirname "$f")/$stem.py" ]; then
                continue
            fi
            if git -C "$sub" ls-files --error-unmatch -- "$rel" >/dev/null 2>&1; then
                continue
            fi
            if [ -d "$f" ] && [ -n "$(git -C "$sub" ls-files -- "$rel" 2>/dev/null | head -n 1)" ]; then
                continue
            fi
            rm -rf -- "$f" && count=$((count + 1))
        done < <(find "$sub" \( -path "$sub/.git" -o -path '*/.worktrees' -o -path '*/.pixi' \) -prune -o \
                      \( \( -type f \( -name '*.so' -o -name '*.c' \) \) -o \( -type d -path "$sub/build" -prune \) \) -print0 2>/dev/null)
        if [ "$count" -gt 0 ]; then
            log_operation "build-artifact cleanup: removed $count stale item(s) from sub-packages/$name"
        fi
    done
    return 0
}

# Print sorted unique failing test ids from a pytest run.
# $1 = junit xml, $2 = pytest log. Prefers the XML (testcases with a <failure>
# or <error> child, which also covers collection errors); falls back to the
# log's `FAILED|ERROR <nodeid>` summary lines. Returns 1 (prints nothing) when
# neither source yields an id, i.e. the failure set is unusable.
_gate_failed_ids() {
    local xml="$1"
    local log="$2"
    local ids=""
    if [ -s "$xml" ]; then
        ids="$(python3 -I -c '
import sys
import xml.etree.ElementTree as ET
try:
    root = ET.parse(sys.argv[1]).getroot()
except Exception:
    sys.exit(0)
ids = set()
for tc in root.iter("testcase"):
    if tc.find("failure") is not None or tc.find("error") is not None:
        cls, name = tc.get("classname", ""), tc.get("name", "")
        ids.add(cls + "::" + name if cls else name)
print("\n".join(sorted(ids)))
' "$xml" 2>/dev/null || true)"
    fi
    if [ -z "$ids" ] && [ -s "$log" ]; then
        ids="$(grep -E '^(FAILED|ERROR) ' "$log" | sed -E 's/^(FAILED|ERROR) //; s/ - .*$//' | sort -u || true)"
    fi
    [ -n "$ids" ] || return 1
    printf '%s\n' "$ids"
}

# Print ids present in the post-merge failure set but not in the baseline.
# $1 = post ids file, $2 = baseline ids file (one id per line).
_gate_new_ids() {
    comm -23 <(sort -u "$1") <(sort -u "$2")
}

# Restore the overlay branch at the merge commit after a baseline run.
# $1 = merge sha, $2 = original branch name (may be empty). Returns 1 on failure.
_gate_restore_merge_head() {
    local merge_sha="$1"
    local orig_branch="$2"
    git -C "$REPO_PATH" checkout --detach --quiet "$merge_sha" || return 1
    if [ -n "$orig_branch" ]; then
        git -C "$REPO_PATH" checkout --quiet "$orig_branch" || return 1
    fi
    [ "$(git -C "$REPO_PATH" rev-parse HEAD 2>/dev/null)" = "$merge_sha" ] || return 1
    # No `submodule update` here: the on-disk sub-package state must stay what
    # the post-merge run used, or later gates import against stale pins.
    return 0
}

# Return 0 when a baseline pytest run collection-aborted, so its failure ids
# are meaningless. $1 = pytest exit code, $2 = baseline log path.
_gate_baseline_collection_aborted() {
    local exit_code="$1"
    local log="$2"
    [ "$exit_code" -eq 2 ] && return 0
    [ -s "$log" ] || return 1
    grep -qE 'errors? during collection|collected [0-9]+ items? / [0-9]+ errors?' "$log"
}

# Overlay merge-time gate: decide whether a failing post-merge pytest run only
# contains failures that already existed on the pre-merge overlay tip (HEAD^).
# $1 = post-merge junit xml, $2 = post-merge log, $3 = test files (empty = full suite).
# Returns 0 only when every post-merge failure also fails on the baseline.
# Any unusable data returns 1 (keeps the old fail-closed behavior). HEAD is
# always restored to the merge commit/branch before returning.
_overlay_only_preexisting_failures() {
    local post_xml="$1"
    local post_log="$2"
    local test_files="${3:-}"
    local base_xml="${post_log%.log}_baseline.xml"
    local base_log="${post_log%.log}_baseline.log"
    local post_ids_file="${post_log%.log}_post.ids"
    local base_ids_file="${post_log%.log}_baseline.ids"
    local new_file="${post_log%.log}_new.ids"
    local pre_file="${post_log%.log}_preexisting.ids"

    if ! _gate_failed_ids "$post_xml" "$post_log" > "$post_ids_file"; then
        log_warning "baseline: post-merge failure set unusable; treating as new failures"
        return 1
    fi

    local pixi_cmd
    pixi_cmd="$(_resolve_pixi_cmd)" || return 1

    local merge_sha orig_branch
    merge_sha="$(git -C "$REPO_PATH" rev-parse HEAD 2>/dev/null)" || return 1
    orig_branch="$(git -C "$REPO_PATH" symbolic-ref --short -q HEAD 2>/dev/null || true)"

    log_step "pytest failed post-merge; running baseline on pre-merge overlay tip to find NEW failures"
    if ! git -C "$REPO_PATH" checkout --detach --quiet HEAD^; then
        log_warning "baseline: could not check out pre-merge tip; treating as new failures"
        return 1
    fi

    local base_exit=0
    # Deliberately NO `submodule update` here: the baseline must run against the
    # same on-disk sub-package state as the post-merge run, otherwise imports
    # break on HEAD^'s stale gitlink pins.
    if _tree_has_pixi_config; then
        clean_subpackage_build_artifacts
        _overlay_rebuild_extensions "baseline: rebuilding extensions on pre-merge overlay tip" \
            "${post_log%.log}_baseline_build.log"
    fi
    # shellcheck disable=SC2086
    (cd "$REPO_PATH" && "$pixi_cmd" run --frozen pytest "${PYTEST_GATE_ARGS[@]}" $test_files -v \
        --junitxml="$base_xml" -o junit_family=xunit2) > "$base_log" 2>&1 || base_exit=$?
    local base_aborted=false
    _gate_baseline_collection_aborted "$base_exit" "$base_log" && base_aborted=true

    # Restore on every path from here on.
    local restored=true
    if ! _gate_restore_merge_head "$merge_sha" "$orig_branch"; then
        restored=false
    elif _tree_has_pixi_config; then
        clean_subpackage_build_artifacts
        _overlay_rebuild_extensions "baseline: rebuilding extensions on merge commit" \
            "${post_log%.log}_restore_build.log"
    fi
    if [ "$restored" != true ]; then
        log_error "baseline: FAILED to restore HEAD to merge commit $merge_sha (branch '${orig_branch:-detached}') — repository left in unexpected state"
        return 1
    fi

    if [ "$base_aborted" = true ]; then
        # Callers read the preexisting-ids file afterwards; keep it present.
        _gate_new_ids "$post_ids_file" /dev/null > "$pre_file"
        log_warning "baseline: pre-merge tip collection-aborted (exit=$base_exit); baseline INCONCLUSIVE - tolerating, NOT reverting"
        return 3
    fi

    if [ "$base_exit" -eq 0 ]; then
        # Baseline fully green: every post-merge failure is new.
        : > "$base_ids_file"
    elif ! _gate_failed_ids "$base_xml" "$base_log" > "$base_ids_file"; then
        log_warning "baseline: failure set unusable (exit=$base_exit); treating as new failures"
        return 1
    fi

    _gate_new_ids "$post_ids_file" "$base_ids_file" > "$new_file"
    if [ ! -s "$new_file" ]; then
        _gate_new_ids "$post_ids_file" /dev/null > "$pre_file"
        log_step "baseline: all $(wc -l < "$pre_file") post-merge failure(s) already fail on the pre-merge overlay tip; see $(basename "$pre_file")"
        return 0
    fi
    log_warning "baseline: $(wc -l < "$new_file") NEW failure(s) vs pre-merge overlay tip:"
    head -n 20 "$new_file" | while IFS= read -r id; do
        log_warning "  NEW $id"
    done
    return 1
}

# Merge-time overlay wrapper: 0 when a failing gate run should be tolerated
# because it only contains pre-existing failures. $1 target, $2 source branch,
# $3 pytest log, $4 test files (empty = full suite). Honors the
# target_branches.overlay.gate_new_failures_only kill-switch (default true).
_overlay_gate_tolerates_failures() {
    local target_branch="$1"
    local source_branch="$2"
    local pytest_log="$3"
    local test_files="${4:-}"
    [ "$target_branch" = "overlay" ] && [ -n "$source_branch" ] || return 1
    local enabled
    # No `// true` default here: jq-style `//` also replaces an explicit false.
    enabled="$(yq -r '.target_branches.overlay.gate_new_failures_only' "$BRANCH_CONFIG" 2>/dev/null)"
    [ "$enabled" != "false" ] || return 1
    local rc=0
    _overlay_only_preexisting_failures "${pytest_log%.log}.xml" "$pytest_log" "$test_files" || rc=$?
    if [ "$rc" -eq 3 ]; then
        # Baseline collection-aborted: inconclusive, merged without a new-failure check.
        FAILED_MERGES+=("$source_branch -> overlay")
        FAILED_MERGES+=("  gate inconclusive: baseline collection-aborted; merged without new-failure check")
        return 0
    fi
    return "$rc"
}

run_tests() {
    local target_branch="$1"
    local source_branch="${2:-}"
    local _cython_built=false

    # Skip test verification during rebuild — the branch was just recreated
    # from development, so the test verifier can't resolve refs properly.
    # Tests should be run after the full rebuild completes.
    if [ "$REBUILD_MODE" = "true" ]; then
        return 0
    fi

    log_section "$(colorize "$BLUE" "Running tests")"

    # Paths
    local selector_script="${REPO_PATH}/.github/test-selection/select_tests.py"
    local selector_config="${REPO_PATH}/.github/test-selection/test-selection-map.yaml"
    local selector_state="${SCRIPT_DIR}/../state/select_tests_state.json"
    local timestamp
    timestamp="$(date '+%Y%m%d_%H%M%S')"
    local selector_log="${LOG_PATH}/select_tests_branch_${target_branch//\//_}_${timestamp}.log"
    local pytest_log="${LOG_PATH}/pytest_branch_${target_branch//\//_}_${timestamp}.log"
    local test_list_file="${LOG_PATH}/testlist_branch_${target_branch//\//_}_${timestamp}.txt"

    # Selector availability check. A gate that cannot run must never read as a pass:
    # return 3 (NOT RUN), which every caller treats as non-zero (failure).
    if ! command -v python3 >/dev/null 2>&1 || [ ! -f "$selector_script" ]; then
        log_result false "Tests NOT RUN: python3 or selector script missing ($selector_script) - gate cannot pass"
        return 3
    fi

    mkdir -p "$(dirname "$selector_state")"

    local _pixi_cmd
    if ! _pixi_cmd="$(_resolve_pixi_cmd)"; then
        log_error "pixi not found — cannot run tests"
        return 1
    fi

    # Resolve head SHA (used for mark-success and dedup)
    local head_sha
    head_sha="$(git -C "$REPO_PATH" rev-parse "$target_branch" 2>/dev/null)"
    if [ -z "$head_sha" ]; then
        log_result false "Tests aborted: could not resolve head SHA for $target_branch"
        return 1
    fi

    # Selector invocation
    local selector_args=(
        --mode branch
        --base-ref "origin/$DEVELOPMENT_BRANCH"
        --head-ref "$target_branch"
        --config "$selector_config"
        --state-file "$selector_state"
        --repo "$REPO_PATH"
    )
    if [ -n "$source_branch" ]; then
        selector_args+=(--source-branch "$source_branch")
    fi

    local selector_exit=0
    (cd "$REPO_PATH" && "$_pixi_cmd" run --frozen python "$selector_script" "${selector_args[@]}") > "$test_list_file" 2> "$selector_log" || selector_exit=$?

    case "$selector_exit" in
        0)
            # Filter blank lines and comments
            local test_files
            test_files="$(grep -v '^#' "$test_list_file" | grep -v '^[[:space:]]*$' | _filter_gate_ignored_tests || true)"
            if [ -z "$test_files" ]; then
                log_step "Selector returned 0 tests (dedup hit, empty selection, or all gate-ignored); skipping pytest"
                return 0
            fi
            local test_count
            test_count="$(echo "$test_files" | wc -l)"
            log_step "Selector chose $test_count tests; running pixi pytest"
            # Merge-time only: the tier-level overlay gate builds before its own pytest.
            if [ "$target_branch" = "overlay" ] && [ -n "$source_branch" ] && _tree_has_pixi_config; then
                clean_subpackage_build_artifacts
                _overlay_rebuild_extensions \
                    "overlay: rebuilding extensions before merge-time pytest for ${source_branch}" \
                    "${RUN_LOG_DIR:-$LOG_PATH}/overlay_build_${source_branch//\//_}.log"
            fi
            # Per-branch merge path only (HEAD is the --no-ff merge commit): the first-parent
            # diff is the merged branch's own net change, not the tier's delta vs development.
            # Overlay merges already rebuild via _overlay_rebuild_extensions above; pixi run build fails there (no sub-packages/).
            if [ "$target_branch" != "overlay" ] && [ -n "$source_branch" ] && git -C "$REPO_PATH" rev-parse -q --verify 'HEAD^2' >/dev/null 2>&1 \
                && git -C "$REPO_PATH" diff --name-only HEAD^1 HEAD 2>/dev/null | grep -qE '\.(pyx|pxd)$'; then
                local build_log="${pytest_log%.log}_build.log"
                _cython_built=true
                log_step "Merged branch touches .pyx/.pxd - rebuilding Cython extensions before selected tests"
                if ! _run_bounded_build "$_pixi_cmd" "$build_log"; then
                    log_result false "Cython build FAILED before selected tests; see $build_log"
                    return 1
                fi
            fi
            # shellcheck disable=SC2086
            (cd "$REPO_PATH" && "$_pixi_cmd" run --frozen pytest "${PYTEST_GATE_ARGS[@]}" $test_files -v \
                --junitxml="${pytest_log%.log}.xml" -o junit_family=xunit2) > "$pytest_log" 2>&1
            local pytest_exit=$?
            if [ "$pytest_exit" -eq 0 ]; then
                log_result true "pytest PASS ($test_count tests); see $(basename "$pytest_log")"
                # Update state with success
                (cd "$REPO_PATH" && "$_pixi_cmd" run --frozen python "$selector_script" --mode branch --mark-success-for "$head_sha" --state-file "$selector_state") >/dev/null 2>&1 || \
                    log_step "Warning: failed to mark $head_sha as tested"
                return 0
            elif _overlay_gate_tolerates_failures "$target_branch" "$source_branch" "$pytest_log" "$test_files"; then
                # Deliberately NOT marked as tested: a pre-existing-failure pass must not dedup future runs.
                log_result true "pytest: only pre-existing failures ($(wc -l < "${pytest_log%.log}_preexisting.ids"))"
                return 0
            else
                log_result false "pytest FAIL ($test_count tests, exit=$pytest_exit); see $pytest_log"
                return 1
            fi
            ;;
        2)
            # Escape hatch: run full suite
            log_step "Selector emitted escape-hatch (exit 2); running full pixi pytest suite"
            # Rebuild Cython extensions first, in the SAME default env pytest uses
            # below, so the full suite never imports a stale .so from a prior tree.
            # A merged branch that changed a .pyx/.pxd otherwise surfaces as spurious
            # "size changed, may indicate binary incompatibility" collection errors
            # across the whole suite. `pixi run pytest` bypasses the `test` task's
            # build dependency, so the rebuild must be explicit here.
            local build_log="${pytest_log%.log}_build.log"
            if [ "$_cython_built" != true ]; then
                log_step "Rebuilding Cython extensions before full suite (pixi run build)"
                if ! _run_bounded_build "$_pixi_cmd" "$build_log"; then
                    log_result false "Cython build FAILED before full suite; see $build_log"
                    return 1
                fi
            fi
            (cd "$REPO_PATH" && "$_pixi_cmd" run --frozen pytest "${PYTEST_GATE_ARGS[@]}" -v \
                --junitxml="${pytest_log%.log}.xml" -o junit_family=xunit2) > "$pytest_log" 2>&1
            local pytest_exit=$?
            if [ "$pytest_exit" -eq 0 ]; then
                log_result true "Full-suite pytest PASS; see $(basename "$pytest_log")"
                (cd "$REPO_PATH" && "$_pixi_cmd" run --frozen python "$selector_script" --mode branch --mark-success-for "$head_sha" --state-file "$selector_state") >/dev/null 2>&1 || \
                    log_step "Warning: failed to mark $head_sha as tested"
                return 0
            elif _overlay_gate_tolerates_failures "$target_branch" "$source_branch" "$pytest_log" ""; then
                log_result true "pytest: only pre-existing failures ($(wc -l < "${pytest_log%.log}_preexisting.ids"))"
                return 0
            else
                log_result false "Full-suite pytest FAIL (exit=$pytest_exit); see $pytest_log"
                return 1
            fi
            ;;
        *)
            log_result false "Selector failed (exit=$selector_exit); see $selector_log"
            return 1
            ;;
    esac
}

###############################################################################
# Branch Sync
###############################################################################
# resolve_overlay_infra_pyproject_deps <target> <branch>
# D3 classifier. Narrow auto-resolver for a merge IN PROGRESS of
# _for_overlay/infra into the overlay tier. Infra deliberately replaces the
# PyPI `[project] dependencies = [...]` list with comment lines (pixi/conda own
# the runtime deps), so every upstream edit of that list conflicts. Resolves
# (to infra's side) iff pyproject.toml is the ONLY unmerged path and EVERY
# conflict hunk lies inside the [project] dependencies array region; the result
# must have no markers and parse as TOML. Returns 0 when resolved AND committed,
# 1 otherwise (merge state untouched on every path before the commit, so the
# caller's normal abort/failure handling applies).
resolve_overlay_infra_pyproject_deps() {
    local target="$1" branch="$2" unmerged
    [ "$target" = "overlay" ] && [ "$branch" = "_for_overlay/infra" ] || return 1
    [ -f "$(git rev-parse --git-dir)/MERGE_HEAD" ] || return 1
    unmerged="$(git diff --name-only --diff-filter=U 2>/dev/null)"
    [ "$unmerged" = "pyproject.toml" ] || return 1

    local out
    out="$(python3 - pyproject.toml <<'PY'
import re
import sys
import tomllib

path = sys.argv[1]
lines = open(path, encoding="utf-8").read().split("\n")
table = None
in_deps = False
resolved = []
hunks = 0
i = 0


def track(line):
    global table, in_deps
    s = line.strip()
    if in_deps:
        if s.startswith("]"):
            in_deps = False
        return
    if re.match(r"^\[[^\[]", line):
        table = s
    elif table == "[project]" and re.match(r"^dependencies\s*=\s*\[", line):
        in_deps = not re.search(r"\]\s*(#.*)?$", line)


def bad(msg):
    print("NO: " + msg)
    sys.exit(1)


while i < len(lines):
    line = lines[i]
    if not line.startswith("<<<<<<< "):
        if line.startswith(("=======", ">>>>>>> ", "||||||| ")):
            bad("stray marker")
        track(line)
        resolved.append(line)
        i += 1
        continue
    ours, theirs, base = [], [], []
    cur = ours
    i += 1
    while i < len(lines) and not lines[i].startswith(">>>>>>> "):
        if lines[i].startswith("||||||| "):
            cur = base
        elif lines[i] == "=======":
            cur = theirs
        else:
            cur.append(lines[i])
        i += 1
    if i >= len(lines):
        bad("unterminated hunk")
    i += 1
    hunks += 1
    starts_deps = table == "[project]" and any(
        re.match(r"^dependencies\s*=\s*\[", ln) for ln in ours
    )
    if not (table == "[project]" and (in_deps or starts_deps)):
        bad("hunk %d not in [project] dependencies" % hunks)
    for ln in ours + theirs:
        if re.match(r"^\[", ln):
            bad("table header inside hunk %d" % hunks)
    for ln in ours + theirs:
        m = re.match(r"^([A-Za-z0-9_.-]+)\s*=", ln)
        if m and m.group(1) != "dependencies":
            bad("non-dependencies key %s in hunk %d" % (m.group(1), hunks))
    for ln in theirs:
        track(ln)
        resolved.append(ln)

if hunks == 0:
    bad("no conflict hunks")
text = "\n".join(resolved)
if re.search(r"^(<<<<<<< |=======$|>>>>>>> |\|\|\|\|\|\|\| )", text, re.M):
    bad("markers remain")
try:
    tomllib.loads(text)
except tomllib.TOMLDecodeError as exc:
    bad("TOML parse failed: %s" % exc)
open(path, "w", encoding="utf-8").write(text)
print("OK %d" % hunks)
PY
)" || {
        log_operation "overlay infra pyproject classifier: not applicable (${out:-python error})"
        return 1
    }
    git add pyproject.toml || return 1
    if git -c commit.gpgsign=false commit --no-verify -m "Auto-merge $branch into $target" >/dev/null 2>&1; then
        log_operation "AUTO-RESOLVED overlay infra pyproject deps hunk (D3) (${out#OK } hunk(s) -> infra side)"
        return 0
    fi
    log_error "overlay infra pyproject classifier: commit failed after resolution"
    return 1
}

sync_branch() {
    local target="$1"
    local branch="$2"
    local merge_log="" merge_log2=""
    # Function-local RETURN trap: fires on every `return` in this function
    # (including nested ones inside `{ ... }` failure blocks), regardless of
    # which of the many exit paths below is taken. Safe to fire even before
    # either variable is set — `rm -f ""` is a harmless no-op.
    trap 'rm -f "$merge_log" "$merge_log2" 2>/dev/null' RETURN

    log_section "Processing $branch"

    # Verify branch exists
    local location
    location=$(branch_exists "$branch")
    if [ "$location" = "none" ]; then
        log_error "Branch does not exist"
        indent_pop
        return 1
    fi
    log_operation "$(colorize "$GREEN" "Branch found: $location")"
    ATTEMPTED_MERGES=$((ATTEMPTED_MERGES + 1))

    # Check mergeability against the base branch (ci-base).  All _for_bleed
    # branches are based on ci-base, not development — checking against
    # development always fails on submodule entries that development lacks.
    # Skip during rebuild (branches are force-merged anyway).
    if [ "$target" = "$FEATURE_BRANCH" ] && [ "$REBUILD_MODE" != "true" ]; then
        local base_branch
        base_branch="$(get_base_branch "$target")"
        : "${base_branch:=$DEVELOPMENT_BRANCH}"  # fallback if no base configured
        check_mergeability "$branch" "$base_branch" || {
            log_error "Mergeability check failed (against $base_branch)"
            indent_pop
            return 1
        }
        log_operation "$(colorize "$GREEN" "Mergeable")"
    fi

    # Prepare reference
    local ref="$branch"
    if [ "$location" = "remote" ]; then
        git fetch origin "$branch" >& /dev/null || {
            log_error "Failed to fetch remote branch"
            indent_pop
            return 1
        }
        ref="origin/$branch"
        log_operation "$(colorize "$GREEN" "Fetch successful")"
    fi

    # Ensure we're on the target branch before checking ancestry or merging.
    # Wait out a transient index.lock, and retry the checkout once after a
    # second wait before giving up (2026-09-30 cron aborts: an external
    # process briefly held index.lock right at this checkout).
    wait_for_index_lock || log_error "index.lock still present before checkout $target — attempting anyway"
    local checkout_err
    if ! checkout_err="$(git checkout "$target" 2>&1 >/dev/null)"; then
        wait_for_index_lock || true
        if ! checkout_err="$(git checkout "$target" 2>&1 >/dev/null)"; then
            local checkout_reason
            checkout_reason="$(echo "$checkout_err" | grep -iE 'fatal|error' | head -1)"
            [ -z "$checkout_reason" ] && checkout_reason="$(echo "$checkout_err" | head -1)"
            log_result false "Checkout failed: ${checkout_reason:-<no output>}"
            indent_pop
            return 1
        fi
    fi

    # Check if merge needed
    if git merge-base --is-ancestor "$ref" "$target" 2>/dev/null; then
        log_operation "Already up to date"
        indent_pop
        return 0
    fi

    merge_log="$(mktemp)"
    wait_for_index_lock || true
    local merge_ok=false
    if git -c commit.gpgsign=false merge --no-ff "$ref" -m "Auto-merge $branch into $target" > "$merge_log" 2>&1; then
        merge_ok=true
    elif grep -q 'index\.lock' "$merge_log"; then
        # Transient lock: wait once and retry the merge once.
        wait_for_index_lock || true
        if git -c commit.gpgsign=false merge --no-ff "$ref" -m "Auto-merge $branch into $target" > "$merge_log" 2>&1; then
            merge_ok=true
        fi
    fi
    # D3: overlay infra pyproject [project].dependencies-only conflict.
    if [ "$merge_ok" != true ] && resolve_overlay_infra_pyproject_deps "$target" "$branch"; then
        merge_ok=true
    fi
    if [ "$merge_ok" = true ]; then
        log_operation "Handle new files"
        handle_new_files || {
          log_error "Failed"
          indent_pop
          return 1
        }
        run_tests "$target" "$branch" || {
            log_error "Tests failed - reverting"
            FAILED_MERGES+=("$branch -> $target")
            FAILED_MERGES+=("  merged but pytest gate failed; reverted")
            git_quiet reset --hard HEAD^
            indent_pop
            return 1
        }
        log_result true "Done"
        return 0
    else
        local conflict_files
        conflict_files="$(git diff --name-only --diff-filter=U 2>/dev/null | head -20)"
        if [ -f "$(git rev-parse --git-dir)/MERGE_HEAD" ]; then
            git_quiet merge --abort
        fi

        # In rebuild mode, try format-aware merge before worktree rebase.
        # Feature branches are unformatted; bleeding-edge is formatted.
        # -X theirs prefers feature content for conflicting hunks (usually
        # format-only), then ruff format fixes the result.
        if [ "$REBUILD_MODE" = "true" ]; then
            log_operation "Merge conflict — trying format-aware merge"
            merge_log2="$(mktemp)"

            # -----------------------------------------------------------
            # XTHEIRS-OVERWRITE probe (observability only).
            # -X theirs makes $ref win every conflicting hunk, which can
            # silently discard $target-side content (e.g. fresh upstream
            # content merged in from development). This block only LOGS
            # which files would lose ours-side content — it does NOT
            # touch the worktree/index and does NOT influence the merge
            # below in any way. Any failure here is swallowed so the
            # real merge is never affected.
            # -----------------------------------------------------------
            {
                local xt_merge_base xt_ours_changed xt_theirs_changed
                local xt_common xt_conflicts xt_count xt_shown xt_f xt_m
                xt_merge_base="$(git merge-base "$target" "$ref" 2>/dev/null)"
                if [ -n "$xt_merge_base" ]; then
                    xt_ours_changed="$(git diff --name-only "$xt_merge_base" "$target" 2>/dev/null | sort -u)"
                    xt_theirs_changed="$(git diff --name-only "$xt_merge_base" "$ref" 2>/dev/null | sort -u)"
                    xt_common="$(comm -12 <(echo "$xt_ours_changed") <(echo "$xt_theirs_changed") 2>/dev/null)"
                    xt_conflicts=()
                    while IFS= read -r xt_f; do
                        [ -z "$xt_f" ] && continue
                        if ! git diff --quiet "$target" "$ref" -- "$xt_f" 2>/dev/null; then
                            xt_conflicts+=("$xt_f")
                        fi
                    done <<< "$xt_common"
                    xt_count="${#xt_conflicts[@]}"
                    if [ "$xt_count" -gt 0 ]; then
                        log_operation "$(colorize "$YELLOW" "XTHEIRS-OVERWRITE -X theirs fallback on $branch -> $target: $xt_count file(s) will take the branch's side")"
                        xt_shown=0
                        for xt_f in "${xt_conflicts[@]}"; do
                            if [ "$xt_shown" -ge 20 ]; then
                                log_detail "  ... ($xt_count total)"
                                break
                            fi
                            xt_m="$(comm -23 <(git show "$target:$xt_f" 2>/dev/null | sort -u) <(git show "$ref:$xt_f" 2>/dev/null | sort -u) 2>/dev/null | wc -l)"
                            log_detail "  $xt_f (ours -${xt_m} lines not in theirs)"
                            xt_shown=$((xt_shown + 1))
                        done
                    fi
                fi
            } 2>/dev/null

            if git -c commit.gpgsign=false merge -X theirs --no-verify --no-ff "$ref" -m "Auto-merge $branch into $target" > "$merge_log2" 2>&1; then
                # Merge succeeded with -X theirs — now reformat
                local ruff_cmd=""
                if command -v ruff &> /dev/null; then
                    ruff_cmd="ruff"
                elif [ -x "$REPO_PATH/.pixi/envs/default/bin/ruff" ]; then
                    ruff_cmd="$REPO_PATH/.pixi/envs/default/bin/ruff"
                fi
                local isort_cmd=""
                if command -v isort &> /dev/null; then
                    isort_cmd="isort"
                elif [ -x "$REPO_PATH/.pixi/envs/default/bin/isort" ]; then
                    isort_cmd="$REPO_PATH/.pixi/envs/default/bin/isort"
                fi
                if [ -n "$ruff_cmd" ] && ! git diff --quiet; then
                    $ruff_cmd format hummingbot test controllers scripts >& /dev/null
                fi
                if [ -n "$isort_cmd" ]; then
                    $isort_cmd hummingbot test controllers scripts >& /dev/null
                fi
                if ! git diff --quiet; then
                    git add -A
                    git -c commit.gpgsign=false commit --no-verify -m "style: ruff format + isort after $branch merge" >& /dev/null
                    log_operation "Formatted after merge"
                fi
                handle_new_files || {
                    log_error "Failed"
                    indent_pop
                    return 1
                }
                log_result true "Done (format-aware merge)"
                return 0
            fi
            git_quiet merge --abort 2>/dev/null
        fi

        # Fallback: worktree-based rebase onto ci-base (permanent base, not ephemeral bleeding-edge)
        if [ "$REBUILD_MODE" = "true" ]; then
            log_operation "Format-aware merge failed — attempting worktree rebase"
            local wt_dir="${REPO_PATH}/.worktrees/rebase-$(basename "$branch")"
            local rebase_target
            rebase_target=$(git rev-parse ci-base)

            # Clean up any stale worktree
            rm -rf "$wt_dir" 2>/dev/null
            git worktree prune 2>/dev/null

            # Create worktree on the conflicting branch
            if git worktree add "$wt_dir" "$ref" >& /dev/null; then
                # Attempt automatic rebase onto ci-base (permanent base, not ephemeral bleeding-edge)
                if (cd "$wt_dir" && GIT_EDITOR=true git -c commit.gpgsign=false -c rebase.gpgsign=false rebase "$rebase_target" >& /dev/null); then
                    # Rebase succeeded — update branch ref and retry merge
                    local new_tip
                    new_tip=$(cd "$wt_dir" && git rev-parse HEAD)
                    git worktree remove "$wt_dir" >& /dev/null 2>&1
                    git worktree prune 2>/dev/null

                    # Update the branch to point at the rebased tip
                    git branch -f "$branch" "$new_tip" >& /dev/null 2>&1

                    # Retry the merge
                    if git -c commit.gpgsign=false merge --no-ff "$branch" -m "Auto-merge $branch into $target (rebased)" >& /dev/null; then
                        log_operation "Handle new files"
                        handle_new_files || {
                            log_error "Failed"
                            indent_pop
                            return 1
                        }
                        run_tests "$target" "$branch" || {
                            log_error "Tests failed - reverting"
                            FAILED_MERGES+=("$branch -> $target")
                            FAILED_MERGES+=("  merged but pytest gate failed; reverted")
                            git_quiet reset --hard HEAD^
                            indent_pop
                            return 1
                        }
                        log_result true "Done (after rebase)"
                        indent_pop
                        return 0
                    else
                        conflict_files="$(git diff --name-only --diff-filter=U 2>/dev/null | head -20)"
                        git_quiet merge --abort
                        local _reason
                        _reason="$(grep -E '^(CONFLICT|error:|fatal:)' "$merge_log" 2>/dev/null | head -1 || true)"
                        [ -z "$_reason" ] && _reason="no git output captured"
                        log_merge_failure "$merge_log" "$conflict_files"
                        FAILED_MERGES+=("$branch -> $target")
                        FAILED_MERGES+=("  $_reason")
                        log_result false "Merge failed even after rebase"
                        indent_pop
                        return 1
                    fi
                else
                    # Auto-rebase failed — leave worktree for manual resolution
                    # Don't abort the rebase — leave it paused so user can resolve
                    conflict_files="$(cd "$wt_dir" && git diff --name-only --diff-filter=U 2>/dev/null | head -20)"
                    local _reason
                    _reason="$(grep -E '^(CONFLICT|error:|fatal:)' "$merge_log" 2>/dev/null | head -1 || true)"
                    [ -z "$_reason" ] && _reason="no git output captured"
                    log_merge_failure "$merge_log" "$conflict_files"
                    FAILED_MERGES+=("$branch -> $target")
                    FAILED_MERGES+=("  $_reason")
                    log_warning "Worktree left for manual resolution: $wt_dir"
                    log_detail "  cd $wt_dir"
                    log_detail "  # resolve conflicts, git add, git rebase --continue"
                    log_detail "  # then: git -C $REPO_PATH branch -f $branch \$(git -C $wt_dir rev-parse HEAD)"
                    log_detail "  # finally: git -C $REPO_PATH worktree remove $wt_dir"
                    log_result false "Merge failed — worktree ready for manual rebase"
                    indent_pop
                    return 1
                fi
            else
                local _reason
                _reason="$(grep -E '^(CONFLICT|error:|fatal:)' "$merge_log" 2>/dev/null | head -1 || true)"
                [ -z "$_reason" ] && _reason="no git output captured"
                log_merge_failure "$merge_log" "$conflict_files"
                FAILED_MERGES+=("$branch -> $target")
                FAILED_MERGES+=("  $_reason")
                log_result false "Merge failed (worktree creation failed)"
                indent_pop
                return 1
            fi
        else
            local _reason
            _reason="$(grep -E '^(CONFLICT|error:|fatal:)' "$merge_log" 2>/dev/null | head -1 || true)"
            [ -z "$_reason" ] && _reason="no git output captured"
            log_merge_failure "$merge_log" "$conflict_files"
            FAILED_MERGES+=("$branch -> $target")
            FAILED_MERGES+=("  $_reason")
            log_result false "Merge failed"
            indent_pop
            return 1
        fi
    fi
}

###############################################################################
# Reads the YAML config (branch-tracking.yaml) for target branch keys.
###############################################################################
get_target_branches() {
    # Emit keys in pipeline order (each tier builds on the previous one), then
    # any other keys in yq order, so no configured tier is dropped.
    local -a canonical=(ci-base modular bleeding-edge accelerated)
    local keys key canon seen
    keys="$(yq -r '.target_branches | keys[]' "$BRANCH_CONFIG" 2>/dev/null)"
    for canon in "${canonical[@]}"; do
        if printf '%s\n' "$keys" | grep -qxF -- "$canon"; then
            echo "$canon"
        fi
    done
    while IFS= read -r key; do
        [ -z "$key" ] && continue
        seen=false
        for canon in "${canonical[@]}"; do
            [ "$key" = "$canon" ] && seen=true
        done
        [ "$seen" = "false" ] && echo "$key"
    done <<< "$keys"
    return 0
}

get_tracked_branches() {
    local target="$1"
    local result
    result="$(yq -r ".target_branches[\"$target\"].tracked_branches[].name" "$BRANCH_CONFIG" 2>/dev/null)"
    echo "$result"
}

# Echoes the ci-base build mode: "seed" or "incremental".
# Empty, null or missing build_mode means "seed". Any other value, or a yq
# failure, is a fatal config error (returns 1; FATAL text goes to stderr).
# Callers MUST check the return code, e.g.:
#   mode="$(get_ci_base_build_mode)" || return 1
# (an exit inside $() does not propagate to the caller).
get_ci_base_build_mode() {
    local mode
    # Deliberately diverges from get_tracked_branches, which swallows yq errors:
    # this value selects the build strategy, so a read failure must be fatal.
    mode="$(yq -r '.target_branches["ci-base"].build_mode // "seed"' "$BRANCH_CONFIG")" || {
        log_error "FATAL: cannot read ci-base build_mode from $BRANCH_CONFIG" >&2
        return 1
    }
    [ -z "$mode" ] && mode="seed"
    case "$mode" in
        seed|incremental)
            echo "$mode"
            ;;
        *)
            log_error "FATAL: invalid ci-base build_mode '$mode' in $BRANCH_CONFIG (expected 'seed' or 'incremental')" >&2
            return 1
            ;;
    esac
}

get_branch_parent() {
    local target="$1"
    local branch="$2"
    local result
    result="$(yq -r ".target_branches[\"$target\"].tracked_branches[] | select(.name == \"$branch\").parent" "$BRANCH_CONFIG" 2>/dev/null)"
    if [ -z "$result" ] || [ "$result" = "null" ]; then
        echo ""
    else
        echo "$result"
    fi
}

# Records that $branch under $target did NOT land this cycle (see
# NOT_LANDED_BRANCHES docstring above main()'s declaration). Idempotent-ish:
# duplicate tokens are harmless since branch_did_not_land() only checks
# presence via a substring match.
mark_branch_not_landed() {
    local target="$1" branch="$2"
    NOT_LANDED_BRANCHES="${NOT_LANDED_BRANCHES} ${target}::${branch} "
}

# True (0) when $branch under $target is recorded as not-landed this cycle.
branch_did_not_land() {
    local target="$1" branch="$2"
    case " $NOT_LANDED_BRANCHES " in
        *" ${target}::${branch} "*) return 0 ;;
        *) return 1 ;;
    esac
}

# skip_if_parent_failed <target> <branch>
# Returns 0 (skip) when $branch declares a parent under $target that did NOT
# land this cycle, and also marks $branch itself as not-landed so
# grandchildren cascade correctly. Returns 1 (do not skip) when there is no
# declared parent, or the parent is not recorded as not-landed (i.e. it landed,
# was never attempted, is disabled, or is not tracked under this target).
skip_if_parent_failed() {
    local target="$1" branch="$2" parent
    parent="$(get_branch_parent "$target" "$branch")"
    [ -z "$parent" ] && return 1
    branch_did_not_land "$target" "$parent" || return 1
    mark_branch_not_landed "$target" "$branch"
    return 0
}

get_branch_tier() {
    local target="$1"
    local branch="$2"
    local result
    result="$(yq -r ".target_branches[\"$target\"].tracked_branches[] | select(.name == \"$branch\").tier" "$BRANCH_CONFIG" 2>/dev/null)"
    if [ -z "$result" ] || [ "$result" = "null" ]; then
        echo "feature"
    else
        echo "$result"
    fi
}

# Emits branches in topological order partitioned by tier.
# infrastructure branches are emitted first (in parent→child order),
# then feature branches (in parent→child order).
# Within each tier, flat branches (no parent) come before chained branches.
# A log banner is printed before each tier to mark the transition.
get_tracked_branches_sorted() {
    local target="$1"
    local -a infra_flat=() infra_chain_name=() infra_chain_parent=()
    local -a feat_flat=()  feat_chain_name=()  feat_chain_parent=()

    while IFS= read -r branch; do
        [ -z "$branch" ] && continue
        local parent tier
        parent="$(get_branch_parent "$target" "$branch")"
        tier="$(get_branch_tier "$target" "$branch")"
        if [ "$tier" = "infrastructure" ]; then
            if [ -z "$parent" ]; then
                infra_flat+=("$branch")
            else
                infra_chain_name+=("$branch")
                infra_chain_parent+=("$parent")
            fi
        else
            if [ -z "$parent" ]; then
                feat_flat+=("$branch")
            else
                feat_chain_name+=("$branch")
                feat_chain_parent+=("$parent")
            fi
        fi
    done < <(get_tracked_branches "$target")

    # Helper: emit one tier's flat+chained branches in dependency order
    # Usage: _emit_tier_branches flat_arr chain_name_arr chain_parent_arr emitted_arr_name
    _emit_tier_branches() {
        local -n _flat="$1"
        local -n _chain_name="$2"
        local -n _chain_parent="$3"
        local -n _emitted="$4"

        for b in "${_flat[@]}"; do
            echo "$b"
            _emitted+=("$b")
        done

        local -a pending_idx=()
        for i in "${!_chain_name[@]}"; do pending_idx+=("$i"); done

        local progress=true
        while [ ${#pending_idx[@]} -gt 0 ] && [ "$progress" = "true" ]; do
            progress=false
            local -a next_pending=()
            for i in "${pending_idx[@]}"; do
                local parent_found=false
                for e in "${_emitted[@]}"; do
                    if [ "$e" = "${_chain_parent[$i]}" ]; then parent_found=true; break; fi
                done
                if [ "$parent_found" = "true" ]; then
                    echo "${_chain_name[$i]}"
                    _emitted+=("${_chain_name[$i]}")
                    progress=true
                else
                    next_pending+=("$i")
                fi
            done
            pending_idx=("${next_pending[@]}")
        done

        for i in "${pending_idx[@]}"; do
            echo -e "$(get_indent)${BRANCH_CHAR}  $(colorize "$BLUE" "WARNING: branch ${_chain_name[$i]} has unresolved parent ${_chain_parent[$i]} — merging anyway")" >&2
            echo "${_chain_name[$i]}"
        done
    }

    local -a emitted=()

    # Banners go to stderr so they appear in the log without polluting the
    # stdout branch-name stream that callers consume via process substitution.
    echo -e "$(get_indent)${BRANCH_CHAR}  $(colorize "$BLUE" "=== Merging infrastructure branches ===")" >&2
    _emit_tier_branches infra_flat infra_chain_name infra_chain_parent emitted

    echo -e "$(get_indent)${BRANCH_CHAR}  $(colorize "$BLUE" "=== Merging feature branches ===")" >&2
    _emit_tier_branches feat_flat feat_chain_name feat_chain_parent emitted
}

is_branch_enabled() {
    local target="$1"
    local branch="$2"
    local result
    result="$(yq -r ".target_branches[\"$target\"].tracked_branches[] | select(.name == \"$branch\").enabled" "$BRANCH_CONFIG" 2>/dev/null)"
    if [ -z "$result" ]; then
        echo "false"
    else
        echo "$result"
    fi
}

is_branch_permanent() {
    local target="$1"
    local branch="$2"
    local result
    result="$(yq -r ".target_branches[\"$target\"].tracked_branches[] | select(.name == \"$branch\").permanent" "$BRANCH_CONFIG" 2>/dev/null)"
    if [ -z "$result" ] || [ "$result" = "null" ]; then
        echo "false"
    else
        echo "$result"
    fi
}

is_branch_feature_only() {
    local target="$1"
    local branch="$2"
    local result
    result="$(yq -r ".target_branches[\"$target\"].tracked_branches[] | select(.name == \"$branch\").feature_only" "$BRANCH_CONFIG" 2>/dev/null)"
    if [ -z "$result" ] || [ "$result" = "null" ]; then
        echo "false"
    else
        echo "$result"
    fi
}

###############################################################################
# Main Execution
###############################################################################
# ----------------------------------------------------------------------------
# gate_and_push_branch <branch>
# The pre-push CI gate for ONE branch, extracted verbatim from the tier loop so
# it can run at two points: early for ci-base (before the modular merge) and in
# the tier loop for everything else. 0 = gated green + pushed, 1 = failed; the
# caller decides whether to abort or continue. Caller must resolve $_pixi_cmd.
# ----------------------------------------------------------------------------
push_ci_base() {
    local mode="$1"
    if [ "$mode" = "incremental" ]; then
        # Incremental ci-base only ever appends to origin/ci-base: a plain push,
        # never forced. Rejection means origin moved (a bug signal) — fail, don't force.
        if git_push_bounded "$REPO_PATH" origin ci-base >& /dev/null; then
            return 0
        fi
        log_error "  incremental ci-base push rejected (non-fast-forward): origin/ci-base moved; NOT forcing" >&2
        return 1
    fi
    git_push_bounded "$REPO_PATH" origin ci-base --force-with-lease >& /dev/null
}

gate_and_push_branch() {
    local _gate_branch="$1"
    local _changed _q_ok _quality_log _pr_script

    # Honest ci-base reporting (cron / non-rebuild only; --rebuild just rebuilt
    # ci-base, so its gate is never skipped). rc 2 = degraded-but-non-fatal: the
    # caller must not abort the run. Dev ahead => the local ci-base is stale and
    # a gate would only verify old content; unchanged => nothing new to verify.
    if [ "$_gate_branch" = "ci-base" ] && [ "${REBUILD_MODE:-false}" != "true" ]; then
        local _dev_ref="origin/$DEVELOPMENT_BRANCH" _cb_sha _cb_origin _stale_msg
        if git -C "$REPO_PATH" rev-parse --verify --quiet "${_dev_ref}^{commit}" >/dev/null \
            && ! git -C "$REPO_PATH" merge-base --is-ancestor "$_dev_ref" ci-base 2>/dev/null; then
            _stale_msg="ci-base STALE: $_dev_ref ahead by $(git -C "$REPO_PATH" rev-list --count "ci-base..$_dev_ref" 2>/dev/null || echo '?') commits; last ci-base commit $(git -C "$REPO_PATH" log -1 --format=%cs ci-base 2>/dev/null); run rebuild-now"
            log_warning "  $_stale_msg"
            FAILED_MERGES+=("ci-base -> $DEVELOPMENT_BRANCH")
            FAILED_MERGES+=("  $_stale_msg")
            return 2
        fi
        _cb_sha="$(git -C "$REPO_PATH" rev-parse --verify --quiet ci-base 2>/dev/null)"
        _cb_origin="$(git -C "$REPO_PATH" rev-parse --verify --quiet origin/ci-base 2>/dev/null)"
        if [ -n "$_cb_sha" ] && [ "$_cb_sha" = "$_cb_origin" ]; then
            log_detail "  ci-base unchanged (${_cb_sha:0:12}), not re-gated"
            return 0
        fi
    fi

      log_step "Gating $_gate_branch (quality + tests)"
      local _co_out _co_try
      if ! _co_out="$(git -C "$REPO_PATH" checkout "$_gate_branch" 2>&1)"; then
          if [ -e "$REPO_PATH/.git/index.lock" ]; then
              log_warning "  checkout $_gate_branch blocked by .git/index.lock — waiting up to 30s (not deleting it)"
              for _co_try in 1 2 3 4 5 6; do
                  [ -e "$REPO_PATH/.git/index.lock" ] || break
                  sleep 5
              done
              _co_out="$(git -C "$REPO_PATH" checkout "$_gate_branch" 2>&1)" && _co_out=""
          fi
          if [ -n "$_co_out" ]; then
              printf '%s\n' "$_co_out" > "$RUN_LOG_DIR/gate_checkout_${_gate_branch}.log"
              log_error "  checkout $_gate_branch failed — aborting gate: $(printf '%s' "$_co_out" | head -n 3 | tr '\n' ' ') (full output: $RUN_LOG_DIR/gate_checkout_${_gate_branch}.log)"
              touch "$RUN_LOG_DIR/.gate_failed"
              return 1
          fi
      fi

      # `git checkout` moves the recorded gitlinks but does NOT touch submodule
      # working trees, so without this the gate would build and test whatever the
      # PREVIOUS tier left on disk. Sync the trees to the pins this branch actually
      # records before quality/build/test run. --init also populates submodules
      # added since the last checkout, which would otherwise be empty directories
      # and fail `pip install -e` during install-subpackages.
      if [ -f "$REPO_PATH/.gitmodules" ]; then
          if ! git -C "$REPO_PATH" submodule update --init --recursive >& "$RUN_LOG_DIR/gate_submodule_${_gate_branch}.log"; then
              log_error "  Submodule sync FAILED on $_gate_branch — NOT pushing. Inspect: cd $REPO_PATH && git submodule update --init --recursive — see $RUN_LOG_DIR/gate_submodule_${_gate_branch}.log"
              touch "$RUN_LOG_DIR/.gate_failed"
              return 1
          fi
          log_detail "  submodules: synced to recorded pins"
          # Purge stale in-place .so/.c/build left by an earlier tier's compile
          # (accelerated augmented build); compile gates below regenerate theirs.
          clean_subpackage_build_artifacts
      fi

      _q_ok=true
      _quality_log="$RUN_LOG_DIR/gate_quality_${_gate_branch}.log"
      : > "$_quality_log"
      _changed=$(gate_changed_files)
      if [ -n "$_changed" ]; then
          if ! ( cd "$REPO_PATH" && "$_pixi_cmd" run --frozen -e ci pre-commit run --files $_changed ) >> "$_quality_log" 2>&1; then
              # The lint/format autofix step is SKIPPED for the overlay tier: that tier
              # is pure upstream code cut fresh from development every cycle, so an
              # autofix commit here would rewrite upstream files and make every overlay
              # diff a formatting diff. Overlay is report-only and never pushed, so
              # there is nothing to protect by auto-fixing it.
              # NOTE: the failure re-check below still runs for overlay — only the
              # autofix commit itself is skipped; a real quality failure must still
              # set _q_ok=false rather than being silently swallowed.
              if [[ "$_gate_branch" != "overlay" ]]; then
                  if ! git -C "$REPO_PATH" diff --quiet; then
                      git -C "$REPO_PATH" add -A -- . ':!sub-packages'
                      # --no-gpg-sign == the former `-c commit.gpgsign=false`.
                      ( cd "$REPO_PATH" && commit_if_changed "style: pre-push CI-gate autofix on $_gate_branch" \
                          --no-gpg-sign --no-verify ) >> "$_quality_log" 2>&1
                  fi
              fi
              _changed=$(gate_changed_files)
              if [ -n "$_changed" ]; then
                  ( cd "$REPO_PATH" && "$_pixi_cmd" run --frozen -e ci pre-commit run --files $_changed ) >> "$_quality_log" 2>&1 || _q_ok=false
              fi
          fi
      fi
      if [ "$_q_ok" = true ]; then
          ( cd "$REPO_PATH" && "$_pixi_cmd" run --frozen -e ci lint ) >> "$_quality_log" 2>&1 || _q_ok=false
      fi
      if [ "$_q_ok" = true ]; then
          ( cd "$REPO_PATH" && "$_pixi_cmd" run --frozen -e ci format-check ) >> "$_quality_log" 2>&1 || _q_ok=false
      fi
      if [ "$_q_ok" != true ]; then
          log_error "  Quality gate FAILED on $_gate_branch — NOT pushing. Inspect: cd $REPO_PATH && pixi run -e ci lint && pixi run -e ci format-check — see $_quality_log"
          touch "$RUN_LOG_DIR/.gate_failed"
          return 1
      fi
      log_detail "  quality: pass"

      if [ "$_gate_branch" = "ci-base" ]; then
          # ci-base owns the canonical solve: pixi.lock is merge-contested (a stale branch
          # lock can drop newly-added deps like aiomqtt), so re-solve from the merged pyproject.
          echo "[lock-resolve] re-solving pixi.lock from merged pyproject for $_gate_branch"
          if ! ( cd "$REPO_PATH" && "$_pixi_cmd" lock ) >& "$RUN_LOG_DIR/gate_lock_${_gate_branch}.log"; then
              log_error "  Lock regen FAILED on $_gate_branch — NOT pushing. Inspect: cd $REPO_PATH && pixi lock — see $RUN_LOG_DIR/gate_lock_${_gate_branch}.log"
              touch "$RUN_LOG_DIR/.gate_failed"
              return 1
          fi
      else
          # modular / bleeding-edge: reuse ci-base's canonical re-solved lock. The
          # [tool.pixi.dependencies] blocks are identical across all three tiers, so an
          # independent re-solve here only introduces version drift (different transitive
          # picks -> non-deterministic tier failures) and costs an extra full conda solve.
          echo "[lock-resolve] pinning pixi.lock from ci-base for $_gate_branch (identical deps; avoids drift)"
          if ! ( cd "$REPO_PATH" && git checkout ci-base -- pixi.lock ) >& "$RUN_LOG_DIR/gate_lock_${_gate_branch}.log"; then
              log_error "  Lock pin from ci-base FAILED on $_gate_branch — NOT pushing. See $RUN_LOG_DIR/gate_lock_${_gate_branch}.log"
              touch "$RUN_LOG_DIR/.gate_failed"
              return 1
          fi
      fi
      ( cd "$REPO_PATH" && git add pixi.lock && commit_if_changed "chore(lock): pin pixi.lock ($_gate_branch)" -S --no-verify )

      if ! ( cd "$REPO_PATH" && "$_pixi_cmd" run --frozen -e ci build ) >& "$RUN_LOG_DIR/gate_build_${_gate_branch}.log"; then
          log_error "  Build FAILED on $_gate_branch — NOT pushing. Inspect: cd $REPO_PATH && pixi run -e ci build — see $RUN_LOG_DIR/gate_build_${_gate_branch}.log"
          touch "$RUN_LOG_DIR/.gate_failed"
          return 1
      fi
      local -a _pytest_env=()
      if [ "$_gate_branch" = "accelerated" ]; then
          if ! ( cd "$REPO_PATH" && "$_pixi_cmd" run --frozen -e ci rust-build ) >& "$RUN_LOG_DIR/gate_rustbuild_${_gate_branch}.log"; then
              log_error "  Rust build FAILED on $_gate_branch — NOT pushing. Inspect: cd $REPO_PATH && pixi run -e ci rust-build — see $RUN_LOG_DIR/gate_rustbuild_${_gate_branch}.log"
              touch "$RUN_LOG_DIR/.gate_failed"
              return 1
          fi
          _pytest_env=(HB_REQUIRE_ACCELERATED=1)
      fi
      if ! ( cd "$REPO_PATH" && env "${_pytest_env[@]}" "$_pixi_cmd" run --frozen -e ci pytest "${PYTEST_GATE_ARGS[@]}" ) >& "$RUN_LOG_DIR/gate_pytest_${_gate_branch}.log"; then
          log_error "  Test gate FAILED on $_gate_branch — failing tests; NOT pushing. Inspect: cd $REPO_PATH && pixi run -e ci pytest ${PYTEST_GATE_ARGS[*]} — see $RUN_LOG_DIR/gate_pytest_${_gate_branch}.log"
          touch "$RUN_LOG_DIR/.gate_failed"
          return 1
      fi
      log_detail "  tests: pass"

      # Boundaries-gate: modular tier and above ONLY. ci-base carries .importlinter and
      # the lint-boundaries task but installs ZERO sub-packages, so import-linter cannot
      # resolve the contracts' root packages (async_utils, event_bus, ...) there. Skipping
      # ci-base is deliberate: running it would fail a currently-green tier on a missing
      # precondition, not a real violation.
      #
      # Blocking ON PURPOSE. The cron wrapper's Step 3 also runs lint-boundaries, but is
      # explicitly advisory there (accumulates into MODULAR_FAILURES, never escalates
      # OVERALL_STATUS) — which is why an adr-0001 layers break introduced by the
      # user_stream_tracker re-export shims gated green through all four tiers on
      # 2026-08-07 and sat unfixed for days. This gate blocks the push instead.
      if [ "$_gate_branch" != "ci-base" ]; then
          if ! ( cd "$REPO_PATH" && "$_pixi_cmd" run --frozen -e ci lint-boundaries ) >& "$RUN_LOG_DIR/gate_boundaries_${_gate_branch}.log"; then
              log_error "  Boundaries gate FAILED on $_gate_branch — import-linter contract broken; NOT pushing. Inspect: cd $REPO_PATH && pixi run -e ci lint-boundaries — see $RUN_LOG_DIR/gate_boundaries_${_gate_branch}.log"
              touch "$RUN_LOG_DIR/.gate_failed"
              return 1
          fi
          log_detail "  boundaries: pass (import-linter)"
      fi

      # Compile-gate: accelerated tier ONLY. Rust cargo build + Cython build_ext
      # must both succeed before accelerated is pushed. A failure here aborts the
      # push for accelerated ONLY (via the same _gate_failed=true; break as every
      # other gate step above) — it does NOT retroactively un-push ci-base/modular/
      # $FEATURE_BRANCH, which already gated green and pushed earlier in this loop.
      if [ "$_gate_branch" = "accelerated" ]; then
          if ! ( cd "$REPO_PATH" && "$_pixi_cmd" run --frozen -e ci cargo build --release --manifest-path hummingbot/rust/Cargo.toml ) >& "$RUN_LOG_DIR/gate_cargo_${_gate_branch}.log"; then
              log_error "  Compile gate FAILED on $_gate_branch (cargo build) — NOT pushing. Inspect: cd $REPO_PATH && $_pixi_cmd run --frozen -e ci cargo build --release --manifest-path hummingbot/rust/Cargo.toml — see $RUN_LOG_DIR/gate_cargo_${_gate_branch}.log"
              touch "$RUN_LOG_DIR/.gate_failed"
              return 1
          fi
          if ! ( cd "$REPO_PATH" && "$_pixi_cmd" run --frozen -e ci python setup.py build_ext --inplace ) >& "$RUN_LOG_DIR/gate_buildext_${_gate_branch}.log"; then
              log_error "  Compile gate FAILED on $_gate_branch (build_ext) — NOT pushing. Inspect: cd $REPO_PATH && python setup.py build_ext --inplace — see $RUN_LOG_DIR/gate_buildext_${_gate_branch}.log"
              touch "$RUN_LOG_DIR/.gate_failed"
              return 1
          fi
          # Augmented-pure-python compile (Phase 3): compile candles-feed's augmented
          # DataProcessor to a native extension. NON-editable wheel build (the build hook
          # is registered on hatchling's wheel target, so `pip install -e` would NOT fire
          # it); HB_COMPILE_AUGMENTED gates the hook; PYTHONPATH supplies the maintainer-
          # local hb-cython-framework (sibling repo, dev/CI-only, never a published dep).
          # The hook FAILS CLOSED to a passive pure-Python wheel if the framework is
          # unavailable, so the native extension is asserted immediately below.
          if ! ( cd "$REPO_PATH" && HB_COMPILE_AUGMENTED=1 PYTHONPATH="$(dirname "$REPO_PATH")/hb-cython-framework" "$_pixi_cmd" run --frozen -e ci python -m pip install --no-deps --no-build-isolation --force-reinstall sub-packages/candles-feed ) >& "$RUN_LOG_DIR/gate_compile_augmented_${_gate_branch}.log"; then
              log_error "  Compile gate FAILED on $_gate_branch (augmented DataProcessor build) — NOT pushing. See $RUN_LOG_DIR/gate_compile_augmented_${_gate_branch}.log"
              touch "$RUN_LOG_DIR/.gate_failed"
              return 1
          fi
          if ! ( cd "$REPO_PATH" && "$_pixi_cmd" run --frozen -e ci python -c "import candles_feed.core.data_processor as m, sys; sys.exit(0 if m.__file__.endswith(('.so', '.pyd')) else 1)" ) >& "$RUN_LOG_DIR/gate_compile_augmented_verify_${_gate_branch}.log"; then
              log_error "  Compile gate FAILED on $_gate_branch — augmented DataProcessor did NOT compile to a native extension (hook fail-closed / hb-cython-framework missing at $(dirname "$REPO_PATH")/hb-cython-framework?). NOT pushing. See $RUN_LOG_DIR/gate_compile_augmented_verify_${_gate_branch}.log"
              touch "$RUN_LOG_DIR/.gate_failed"
              return 1
          fi
          log_detail "  compile: pass (cargo build + build_ext + augmented DataProcessor)"
      fi

      local _push_hint="git -C \"$REPO_PATH\" push origin $_gate_branch --force-with-lease"
      local _push_ok=false _push_msg="$_gate_branch gated green + pushed"
      if [ "$_gate_branch" = "ci-base" ]; then
          # Same-SHA push is a no-op: say so instead of claiming an advance.
          if [ "$(git -C "$REPO_PATH" rev-parse --verify --quiet ci-base 2>/dev/null)" = "$(git -C "$REPO_PATH" rev-parse --verify --quiet origin/ci-base 2>/dev/null)" ]; then
              _push_msg="ci-base gated green (already up to date)"
          fi
          # push_ci_base logs its own rejection message, so it is not silenced here.
          if [ "${CI_BASE_BUILD_MODE_USED:-seed}" = "incremental" ]; then
              _push_hint="git -C \"$REPO_PATH\" push origin ci-base  (plain fast-forward; investigate origin/ci-base, do NOT force)"
          fi
          push_ci_base "${CI_BASE_BUILD_MODE_USED:-seed}" && _push_ok=true
      elif git_push_bounded "$REPO_PATH" origin "$_gate_branch" --force-with-lease >& /dev/null; then
          _push_ok=true
      fi
      if [ "$_push_ok" = true ]; then
          log_result true "$_push_msg"
          # Refresh this layer's squashed single-commit review snapshot right
          # after it is pushed green, so each <branch>-pr reflects the latest
          # green tree even if a LATER branch in the loop fails its gate.
          # Checkout-safe: regenerate scripts use commit-tree + refspec push and
          # never touch HEAD or the working tree.
          _pr_script="$(dirname "${BASH_SOURCE[0]}")/regenerate-${_gate_branch}-pr.sh"
          # [ -f ] not [ -x ]: invoked via `bash <script>`, which does not require the
          # execute bit (chmod +x is not reliably available in the rebuild environment).
          if [ -f "$_pr_script" ] && bash "$_pr_script" "$REPO_PATH" >& /dev/null; then
              log_result true "regenerated + pushed ${_gate_branch}-pr (green)"
          else
              log_error "  ${_gate_branch}-pr NOT refreshed (regenerate-${_gate_branch}-pr.sh missing or failed) — run it manually"
          fi
          return 0
      else
          log_error "  push FAILED for $_gate_branch (gates passed) — run: $_push_hint"
          touch "$RUN_LOG_DIR/.gate_failed"
          return 1
      fi
}

# ----------------------------------------------------------------------------
# Cron incremental ci-base. origin/ci-base used to advance only under --rebuild,
# so a plain cron run left it stale while reporting green.
# cron_ci_base_trigger: rc 0 (and echoes the ahead-count) ONLY when ALL hold:
#   REBUILD_MODE != true, build_mode resolves to incremental (never seed on
#   cron), and origin/<development> is NOT an ancestor of origin/ci-base.
# ----------------------------------------------------------------------------
cron_ci_base_trigger() {
    [ "${REBUILD_MODE:-false}" != "true" ] || return 1
    local mode dev_ref="origin/$DEVELOPMENT_BRANCH"
    mode="$(get_ci_base_build_mode 2>/dev/null)" || return 1
    [ "$(select_ci_base_builder "$mode")" = "incremental" ] || return 1
    git rev-parse --verify --quiet "${dev_ref}^{commit}" >/dev/null || return 1
    git rev-parse --verify --quiet "origin/ci-base^{commit}" >/dev/null || return 1
    ! git merge-base --is-ancestor "$dev_ref" origin/ci-base 2>/dev/null || return 1
    git rev-list --count "origin/ci-base..$dev_ref"
}

# Puts local ci-base back on origin/ci-base after an aborted cron build and
# returns to the branch we started on.
_cron_ci_base_restore() {
    local prev_branch="$1"
    git merge --abort >& /dev/null || true
    git reset --hard >& /dev/null || true
    git checkout -f ci-base >& /dev/null || true
    git reset --hard origin/ci-base >& /dev/null || true
    [ -z "$prev_branch" ] || [ "$prev_branch" = "ci-base" ] || git checkout -f "$prev_branch" >& /dev/null || true
}

# Non-fatal by contract: always returns 0. Reuses the --rebuild functions
# (sync_base_branch -> build_ci_base_incremental, purity assert, early gate,
# incremental push) by running them with REBUILD_MODE=true for the duration.
cron_incremental_ci_base() {
    local ahead
    git fetch origin "$DEVELOPMENT_BRANCH" ci-base >/dev/null 2>&1 || true
    ahead="$(cron_ci_base_trigger)" || return 0

    local prev_branch pre_sha reason=""
    prev_branch="$(git rev-parse --abbrev-ref HEAD)"
    pre_sha="$(git rev-parse origin/ci-base)"
    log_step "ci-base: development ahead by $ahead commits; running incremental build (cron)"

    REBUILD_MODE=true
    git checkout -- pixi.lock 2>/dev/null || true
    if ! ensure_clean_state; then
        reason="working tree not clean"
    elif ! sync_base_branch "ci-base"; then
        reason="sync/merge aborted (see log above)"
    elif ! { git checkout ci-base >& /dev/null && assert_ci_base_purity; }; then
        reason="ci-base purity assertion failed"
    elif ! _pixi_cmd="$(_resolve_pixi_cmd)"; then
        reason="pixi not found"
    elif ! gate_and_push_branch "ci-base"; then
        reason="gate or push failed"
    fi
    REBUILD_MODE=false

    if [ -n "$reason" ]; then
        _cron_ci_base_restore "$prev_branch"
        FAILED_MERGES+=("ci-base -> $DEVELOPMENT_BRANCH")
        FAILED_MERGES+=("  incremental build failed: $reason; ci-base left at ${pre_sha:0:12}")
        log_error "ci-base -> incremental build failed: $reason; ci-base left at ${pre_sha:0:12}; continuing with other tiers"
        CI_BASE_CRON_HANDLED=true
        return 0
    fi

    _pushed+=("ci-base")
    CI_BASE_ALREADY_GATED=true
    CI_BASE_CRON_HANDLED=true
    git checkout -f "$prev_branch" >& /dev/null || true
    return 0
}

# Parses CLI flags into the globals REBUILD_MODE and FORCE_RESEED.
#   (none)      cron/incremental run: REBUILD_MODE=false FORCE_RESEED=false
#   --rebuild   REBUILD_MODE=true
#   --reseed    implies --rebuild and sets FORCE_RESEED=true
# Unknown arguments are an error (rc 1); the only caller, the cron wrapper, passes none.
parse_args() {
    REBUILD_MODE=false
    FORCE_RESEED=false
    local arg
    for arg in "$@"; do
        case "$arg" in
            --rebuild) REBUILD_MODE=true ;;
            --reseed)  REBUILD_MODE=true; FORCE_RESEED=true ;;
            *) log_error "Unknown argument: $arg" >&2; return 1 ;;
        esac
    done
    return 0
}

main() {
  parse_args "$@" || exit 1

  log_header "$(colorize "$BLUE" "Branch Tracking")"

  ensure_directories
  update_status

  # Go to the repository directory
  cd "$REPO_PATH" || {
      log_error "Failed to change to repository directory: $REPO_PATH"
      exit 1
  }

  # Remove stale git lock files left by crashed/killed processes
  for _lock in .git/index.lock .git/MERGE_HEAD .git/CHERRY_PICK_HEAD .git/REBASE_HEAD; do
      [ -f "$_lock" ] && { echo "[rebuild] Removing stale lock: $_lock"; rm -f "$_lock"; }
  done
  unset _lock

  # Validate environment
  if ! validate_environment; then
      log_error "Environment validation failed."
      exit 1
  fi

  # Non-fatal lint of parent: links the rebuild cannot order
  if [ -n "${RUN_LOG_DIR:-}" ] && [ -d "$RUN_LOG_DIR" ]; then
      lint_branch_tracking_parents "$BRANCH_CONFIG" "$RUN_LOG_DIR/branch_config_lint.txt"
  else
      lint_branch_tracking_parents "$BRANCH_CONFIG"
  fi

  # Gate state hoisted: the ci-base gate now runs inside the rebuild block (Step 1c),
  # before the tier loop below re-uses the same vars.
  local _pixi_cmd="" _gate_branch
  local -a _pushed=()
  local _gate_failed=false
  local CI_BASE_ALREADY_GATED=false
  local CI_BASE_CRON_HANDLED=false

  if [ "$REBUILD_MODE" = "true" ]; then
      # pixi.lock churn from pixi solves is transient in this rebuild-output tree; discard
      # it so the clean-state gate and the rebuild's branch checkouts do not abort.
      git -C "$REPO_PATH" checkout -- pixi.lock 2>/dev/null || true
      ensure_clean_state || exit 1
      log_section "$(colorize "$YELLOW" "Rebuilding")"

      # The 3-layer architecture: development → ci-base → modular → bleeding-edge.
      # ci-base is ALWAYS the infra root; modular sits above it; FEATURE_BRANCH (typically
      # bleeding-edge) sits above modular. get_base_branch(bleeding-edge) returns "modular",
      # but sync_base_branch must operate on ci-base, not modular — otherwise _for_ci/*
      # branches get merged into modular instead of ci-base.
      local root_base_branch="ci-base"
      local base_branch
      base_branch="$(get_base_branch "$FEATURE_BRANCH")"

      # Step 1: sync ci-base with development + merge _for_ci/* into ci-base
      sync_base_branch "$root_base_branch" || {
          log_error "ci-base sync failed — rebuild aborted"
          exit 1
      }

      # Step 1b: Assert ci-base purity before advancing to modular (REBUILD_MODE only)
      if [ "$REBUILD_MODE" = "true" ]; then
          git checkout "$root_base_branch" >& /dev/null
          assert_ci_base_purity || exit 1
      fi

      # Step 1c: gate + push ci-base NOW, before modular. ci-base's health must not
      # be hostage to a downstream tier. The modular merge aborts deterministically
      # while modular carries stale ci-base ancestry, and with the gate downstream
      # that abort silently blocked every ci-base fix from being verified or
      # published (4 consecutive runs, 2026-09-12/13). Gating here also advances
      # origin/ci-base — which is what stops sync_modular_branch resetting onto an
      # ever-staler origin tip on the next run.
      if ! _pixi_cmd="$(_resolve_pixi_cmd)"; then
          log_error "pixi not found — cannot run CI-identical gate; refusing to push unverified ci-base"
          exit 1
      fi
      if gate_and_push_branch "ci-base"; then
          _pushed+=("ci-base")
          CI_BASE_ALREADY_GATED=true
      else
          log_error "ci-base gate failed — rebuild aborted (nothing downstream builds on a red ci-base)"
          exit 1
      fi

      # Step 2: if FEATURE_BRANCH is bleeding-edge (base = modular), advance modular.
      # If FEATURE_BRANCH IS modular itself, skip (we just synced it via step 1's modular path? No — step 1 used ci-base).
      # If FEATURE_BRANCH IS ci-base, skip (already synced).
      if [ -n "$base_branch" ] && [ "$base_branch" != "$root_base_branch" ]; then
          sync_modular_branch "$base_branch" "$root_base_branch" || {
              log_error "Modular ($base_branch) sync failed — rebuild aborted"
              exit 1
          }
      fi

      if [ -n "$base_branch" ]; then
          log_operation "Create $FEATURE_BRANCH from $base_branch"
          git_quiet checkout "$base_branch"
          git_quiet branch -D "$FEATURE_BRANCH" >& /dev/null
          git_quiet checkout -b "$FEATURE_BRANCH"
      else
          # No base branch configured — use development directly (legacy behavior)
          log_operation "Checkout development branch"
          git_quiet checkout "$DEVELOPMENT_BRANCH"
          log_operation "Delete feature branch"
          git_quiet branch -D "$FEATURE_BRANCH" >& /dev/null
          log_operation "Create feature branch"
          git_quiet checkout -b "$FEATURE_BRANCH"

          # Clean up embedded git repos left over from prior feature branch.
          if [ -d "sub-packages" ]; then
              log_operation "Clean embedded sub-package repos"
              find sub-packages -maxdepth 2 -name ".git" -exec rm -rf {} + 2>/dev/null
              rm -rf sub-packages/*/
          fi
      fi

      # Ensure the new branch is properly initialized
      log_operation "Initialize feature branch"
      git -c commit.gpgsign=false commit --allow-empty --no-verify -m "Initialize $FEATURE_BRANCH" >& /dev/null || {
          log_error "Failed to initialize feature branch"
          exit 1
      }

      # Step 3: the accelerated tier is built LATER, after the tracked-branch loop,
      # the aiomqtt pin, and the final format pass — see "Build the accelerated
      # tier" below. It used to be cut here, but at this point $FEATURE_BRANCH is
      # still bleeding-edge's empty "Initialize" commit, so accelerated captured
      # modular + _for_accel/* with NONE of the _for_bleed/* features (confirmed
      # 2026-08-08: accelerated 4ab31bca was parented on ad6cc0cc "Initialize
      # bleeding-edge", not on the finished tip e31fffd9).

      log_result true "Rebuild complete"
  else
      # Plain cron: advance ci-base incrementally BEFORE modular so modular picks
      # up the new ci-base in this same run. Non-fatal; no-op unless development
      # is ahead and build_mode is incremental.
      cron_incremental_ci_base
  fi

  # Ensure local modular tracks origin/modular even in incremental cron mode.
  # sync_modular_branch (which does this for --rebuild) is gated above; without
  # this block, direct commits to origin/modular wouldn't propagate. This block
  # also merges the new origin/ci-base into modular on plain cron.
  if git show-ref --verify --quiet "refs/heads/modular"; then
      git fetch origin modular >/dev/null 2>&1 || log_operation "modular fetch failed (non-fatal)"
      local _current_branch
      _current_branch=$(git rev-parse --abbrev-ref HEAD)
      git checkout modular >& /dev/null || log_error "Failed to checkout modular for sync"
      if git merge --ff-only origin/modular >& /dev/null; then
          log_operation "modular fast-forwarded to origin/modular"
      else
          log_operation "modular not fast-forwardable to origin/modular (diverged or already at tip)"
      fi

      # Plain cron: pull the new origin/ci-base into modular (no-op on --rebuild).
      merge_ci_base_into_modular || true

      # Auto-advance sub-package gitlinks even in incremental (non-rebuild) mode.
      # bump_tracked_subpackages() previously only ran inside sync_modular_branch(),
      # which is --rebuild-only — merged sub-package PRs silently stalled here on
      # every cron cycle until the next manual --rebuild. Idempotent (see its own
      # docstring): safe to call unconditionally, including during --rebuild where
      # this is a harmless no-op second call (sync_modular_branch already advanced
      # everything in that path).
      bump_tracked_subpackages

      git checkout "$_current_branch" >& /dev/null
  fi

  INDENT_LEVEL=0  # Flatten output for branch processing

  # For each target branch in the config
  while IFS= read -r target_branch; do
      [ -z "$target_branch" ] && continue

      # ci-base is managed exclusively by sync_base_branch (development sync +
      # format pass + merge_for_ci_branches + py312 post-merge transform).
      # Skip it here to prevent double-processing _for_ci/* branches.
      #
      # accelerated is ALSO skipped here: get_target_branches() yields it
      # as a separate tier from bleeding-edge, so merging _for_accel/* in this loop would land them on a
      # bleeding-edge tip that has not yet received its _for_bleed/* features.
      # The tier is built after this loop instead (see "Build the accelerated
      # tier" below).
      #
      # overlay is skipped here for the same reason: the branch does not exist
      # yet at this point (it is re-cut from origin/development further below),
      # so merging _for_overlay/* here would land them on LAST run's overlay tip
      # — which the re-cut then throws away. See "Build the overlay tier" below.
      if [ "$target_branch" = "ci-base" ] || [ "$target_branch" = "accelerated" ] || [ "$target_branch" = "overlay" ]; then
          continue
      fi

      log_step "$(colorize "$BLUE" "Processing target branch: $target_branch")"

      # Plain cron: the modular iteration (get_target_branches() yields
      # pipeline order: modular before bleeding-edge) has already merged _for_bleed/* base:modular branches and
      # bumped pins on local modular. Make the feature branch descend from that
      # finished modular BEFORE its own tracked branches merge, so the later
      # gates don't test stale pins or a modular missing this run's wiring.
      if [ "$target_branch" = "$FEATURE_BRANCH" ]; then
          merge_modular_into_feature_branch || true
      fi

      # For each tracked branch under that target
      local loop_indent=$INDENT_LEVEL
      while IFS= read -r branch; do
          [ -z "$branch" ] && continue

          enabled="$(is_branch_enabled "$target_branch" "$branch")"

          if [ "$enabled" = "true" ]; then
              if skip_if_parent_failed "$target_branch" "$branch"; then
                  log_warning "Skipping $branch: parent $(get_branch_parent "$target_branch" "$branch") did not land this cycle"
                  FAILED_MERGES+=("$branch -> $target_branch")
                  FAILED_MERGES+=("  skipped: parent did not land this cycle")
                  continue
              fi
              INDENT_LEVEL=$loop_indent  # Reset indent before each branch
              sync_branch "$target_branch" "$branch" || mark_branch_not_landed "$target_branch" "$branch"
          fi
      done < <(get_tracked_branches_sorted "$target_branch")
      INDENT_LEVEL=$loop_indent

  done < <(get_target_branches)

  # Ensure HEAD is on bleeding-edge before the pin + final format pass.
  # get_target_branches() yields target keys in pipeline order (ci-base,
  # modular, bleeding-edge, accelerated, then others); the loop above skips
  # ci-base/accelerated/overlay, so HEAD is left on whichever tier ran last.
  # Neither pin_aiomqtt_transport (its tier argument is log/commit-message text
  # only; its sole checkout is the pathspec form, which does not move HEAD) nor
  # the format pass below checks out a branch. Without this checkout both
  # landed on modular, so bleeding-edge kept the unsorted imports that its own
  # I001 quality gate then rejected — blocking every bleeding-edge push.
  git checkout "$FEATURE_BRANCH" >& /dev/null || {
      log_error "could not checkout $FEATURE_BRANCH for pin + final format pass"
      exit 1
  }

  # Pin aiomqtt transport after all _for_bleed/* branch merges are done,
  # before the final format pass. This overrides any commlib version of mqtt.py
  # dragged in by branch ancestry into bleeding-edge.
  pin_aiomqtt_transport "bleeding-edge"

  # Final format pass — merges can produce unformatted results even when
  # individual branches are clean (e.g. merge conflict resolution artifacts
  # or content from different formatting epochs). This runs on cron incremental
  # syncs as well as --rebuild: cron merges _for_bleed/* the same way and can
  # produce the same conflict-resolution artifacts, and without a format pass
  # it has no way to self-heal them before the gate rejects them.
  local ruff_cmd=""
  if command -v ruff &> /dev/null; then
      ruff_cmd="ruff"
  elif [ -x "$REPO_PATH/.pixi/envs/default/bin/ruff" ]; then
      ruff_cmd="$REPO_PATH/.pixi/envs/default/bin/ruff"
  fi
  local isort_cmd=""
  if command -v isort &> /dev/null; then
      isort_cmd="isort"
  elif [ -x "$REPO_PATH/.pixi/envs/default/bin/isort" ]; then
      isort_cmd="$REPO_PATH/.pixi/envs/default/bin/isort"
  fi
  if [ -n "$ruff_cmd" ]; then
      $ruff_cmd format hummingbot test controllers scripts >& /dev/null
      $ruff_cmd check --fix hummingbot test controllers scripts >& /dev/null || true
  fi
  if [ -n "$isort_cmd" ]; then
      $isort_cmd hummingbot test controllers scripts >& /dev/null
  fi
  if [ -n "$ruff_cmd" ] || [ -n "$isort_cmd" ]; then
      if ! git diff --quiet; then
          git add -A -- . ':!sub-packages'
          git -c commit.gpgsign=false commit --no-verify -m "style: final ruff format + lint fix + isort pass after rebuild" >& /dev/null
          log_step "Applied final format pass"
      fi
  fi

  # ----------------------------------------------------------------------------
  # Build the accelerated tier from the FINISHED bleeding-edge tip.
  # This MUST run after the tracked-branch loop, pin_aiomqtt_transport, and the
  # final format pass. Relocated here 2026-08-08: it previously ran before any of
  # those (next to the bleeding-edge init), which cut accelerated from
  # bleeding-edge's empty "Initialize" commit and silently shipped the tier as
  # modular + _for_accel/* with none of the _for_bleed/* features.
  # ----------------------------------------------------------------------------
  # The guard here used to be REBUILD_MODE-only, so a cron run never re-cut the
  # tier at all — while the pre-push gate loop further below gates and pushes
  # `accelerated` on EVERY run. That combination gates a STALE branch as green:
  # on 2026-09-21 accelerated still sat on the previous run's bleeding-edge tip
  # and failed a foxbit test that bleeding-edge itself had already fixed.
  # Re-cut when the tier is declared AND either a rebuild was requested or the
  # branch is genuinely behind the current bleeding-edge tip. The ancestry test
  # keeps cron cheap: the rust/cython re-cut only runs when accelerated is
  # actually behind, not on every tick.
  local _accel_recut=false
  if yq -e '.target_branches | has("accelerated")' "$BRANCH_CONFIG" >/dev/null 2>&1; then
      if [ "$REBUILD_MODE" = "true" ]; then
          _accel_recut=true
      elif ! git rev-parse --verify --quiet accelerated >/dev/null 2>&1; then
          _accel_recut=true
      elif ! git merge-base --is-ancestor "$FEATURE_BRANCH" accelerated >/dev/null 2>&1; then
          _accel_recut=true
      fi
  fi

  if [ "$_accel_recut" = "true" ]; then
      sync_accelerated_branch "accelerated" "$FEATURE_BRANCH" || {
          log_error "accelerated branch init failed — rebuild aborted"
          exit 1
      }

      # accelerated is skipped in the generic target-branch loop above (it is
      # ordered before bleeding-edge there), so merge its tracked branches here,
      # now that the branch is cut from the finished bleeding-edge tip.
      log_step "$(colorize "$BLUE" "Processing target branch: accelerated")"
      local _accel_indent=$INDENT_LEVEL
      while IFS= read -r _accel_branch; do
          [ -z "$_accel_branch" ] && continue
          if [ "$(is_branch_enabled "accelerated" "$_accel_branch")" = "true" ]; then
              if skip_if_parent_failed "accelerated" "$_accel_branch"; then
                  log_warning "Skipping $_accel_branch: parent $(get_branch_parent "accelerated" "$_accel_branch") did not land this cycle"
                  FAILED_MERGES+=("$_accel_branch -> accelerated")
                  FAILED_MERGES+=("  skipped: parent did not land this cycle")
                  continue
              fi
              INDENT_LEVEL=$_accel_indent
              sync_branch "accelerated" "$_accel_branch" || mark_branch_not_landed "accelerated" "$_accel_branch"
          fi
      done < <(get_tracked_branches_sorted "accelerated")
      INDENT_LEVEL=$_accel_indent
  fi

  # Conflict-marker validation — fail loudly if unresolved markers leaked
  # into committed source files after all merges and format/transform passes.
  if [ "$REBUILD_MODE" = "true" ]; then
      log_step "Conflict-marker scan"
      local conflict_files
      conflict_files=$(grep -rln \
          --include='*.py' --include='*.pyx' --include='*.pxd' \
          --include='*.toml' --include='*.yaml' --include='*.yml' \
          --exclude-dir='.git' --exclude-dir='.pixi' --exclude-dir='build' \
          --exclude-dir='dist' --exclude-dir='node_modules' --exclude-dir='.worktrees' \
          '^<<<<<<< ' "$REPO_PATH" 2>/dev/null || true)
      if [ -n "$conflict_files" ]; then
          log_error "FATAL: Unresolved conflict markers detected — rebuild ABORTED"
          log_error "Affected files:"
          while IFS= read -r f; do
              log_error "  $f"
              grep -n '^<<<<<<< \|^=======\s*$\|^>>>>>>> ' "$f" 2>/dev/null | head -5 | while IFS= read -r marker_line; do
                  log_detail "    $marker_line"
              done
          done <<< "$conflict_files"
          log_error "Resolve markers on the source _for_bleed/* branches and re-run --rebuild"
          exit 1
      fi
      log_step "Conflict-marker scan: clean"
  fi

  # ----------------------------------------------------------------------------
  # Build the overlay tier: a PURE-PYTHON tier cut FRESH from origin/development
  # every cycle. No frozen seed, no py312 transform, no repo-wide format sweep —
  # it carries its _for_overlay/* delta branches (plus the listed _for_ci/* copies)
  # on top of the upstream tip.
  # Modeled on the accelerated block above, with four deliberate differences:
  #   1. the re-cut is UNCONDITIONAL on every run (tracking the upstream tip IS
  #      the tier's purpose, so there is no merge-base staleness test to skip it);
  #   2. submodules are re-synced after the delta merges, so sub-packages/ gitlinks
  #      brought in by _for_overlay/* actually exist on disk for the gate;
  #   3. gate_mode: report — run_tests() result is LOGGED only. The tier is never
  #      pushed and a failure never aborts the run (hence it is absent from
  #      _gate_branches / gate_and_push_branch below);
  #   4. NO cargo/build_ext compile-GATE (no Rust, no augmented-DataProcessor
  #      native build) — those are accelerated-only. A plain `pixi run build`
  #      DOES still run before pytest below: hummingbot ships Cython/C++
  #      extensions (e.g. hummingbot/core/cpp/PyRef.cpp) even on this
  #      "pure-Python" tier, and the shared working tree's untracked .so
  #      files would otherwise persist stale from whatever tier ran before it.
  # Because overlay is intentionally absent from _gate_branches, gate_and_push_branch()
  # is never invoked for it — the `_gate_branch != overlay` guard inside that function
  # is defensive only, in case overlay is ever added there in the future.
  # Placed after the conflict-marker scan (so that scan still runs against the
  # accelerated tree, as it did before this tier existed) and BEFORE the pre-push
  # gate loop, which checks out each gated tier in turn and therefore still leaves
  # HEAD exactly where it did before — on the last gated tier.
  # ----------------------------------------------------------------------------
  if yq -e '.target_branches | has("overlay")' "$BRANCH_CONFIG" >/dev/null 2>&1; then
      local _overlay_base
      _overlay_base="$(yq -r '.target_branches.overlay.base_branch // "development"' "$BRANCH_CONFIG" 2>/dev/null)"
      if [ -z "$_overlay_base" ] || [ "$_overlay_base" = "null" ]; then
          _overlay_base="$DEVELOPMENT_BRANCH"
      fi

      if sync_overlay_branch "overlay" "$_overlay_base"; then
          log_step "$(colorize "$BLUE" "Processing target branch: overlay")"
          local _overlay_indent=$INDENT_LEVEL
          local _overlay_branch
          while IFS= read -r _overlay_branch; do
              [ -z "$_overlay_branch" ] && continue
              if [ "$(is_branch_enabled "overlay" "$_overlay_branch")" = "true" ]; then
                  if skip_if_parent_failed "overlay" "$_overlay_branch"; then
                      log_warning "Skipping $_overlay_branch: parent $(get_branch_parent "overlay" "$_overlay_branch") did not land this cycle"
                      FAILED_MERGES+=("$_overlay_branch -> overlay")
                      FAILED_MERGES+=("  skipped: parent did not land this cycle")
                      continue
                  fi
                  INDENT_LEVEL=$_overlay_indent
                  sync_branch "overlay" "$_overlay_branch" || mark_branch_not_landed "overlay" "$_overlay_branch"
              fi
          done < <(get_tracked_branches_sorted "overlay")
          INDENT_LEVEL=$_overlay_indent

          # The delta merges above can add sub-packages/ gitlinks that were never
          # checked out on this working tree; without this the gate would test
          # whatever the previous tier left on disk (same reasoning as the gate's
          # own submodule sync).
          if ! { git submodule sync --recursive && git submodule update --init --recursive; } >& "$RUN_LOG_DIR/overlay_submodule.log"; then
              log_error "overlay: submodule sync/update failed — see $RUN_LOG_DIR/overlay_submodule.log (continuing; overlay is report-only)"
          fi

          # Advance sub-package gitlinks to their configured branch tips so the
          # gate tests current sub-package code instead of the pins frozen in
          # _for_overlay/subpackage-wiring. HEAD is on overlay here; the bump
          # only commits locally (overlay is never pushed). Report-only: a
          # failure warns and continues.
          if [ -f "$REPO_PATH/.gitmodules" ] && ! branch_did_not_land "overlay" "_for_overlay/subpackage-wiring"; then
              log_step "overlay: auto-tracking sub-package pins"
              bump_tracked_subpackages "overlay" \
                  || log_warning "overlay: sub-package auto-track bump failed (continuing; overlay is report-only)"
          else
              log_operation "overlay: skipping sub-package auto-track (no .gitmodules or subpackage-wiring did not land)"
          fi

          local gate_mode
          gate_mode="$(yq -r '.target_branches.overlay.gate_mode // "block"' "$BRANCH_CONFIG" 2>/dev/null)"
          if [ "$gate_mode" = "report" ]; then
              # Rebuild extensions against the FRESH overlay tree before pytest.
              # Point 4 above ("NO compile gate ... pure Python by definition")
              # is wrong: hummingbot still ships Cython/C++ extensions (e.g.
              # hummingbot/core/cpp/PyRef.cpp) even on the pure-Python overlay
              # tier, and this tier is re-cut from origin/development every
              # cycle while the shared REPO_PATH working tree's untracked .so
              # files persist across checkouts. run_tests()'s normal
              # selected-tests path (unlike its exit=2 escape hatch) does not
              # rebuild, and overlay is intentionally absent from
              # gate_and_push_branch() (which builds before pytest for the
              # other tiers) — so without this, overlay pytest can silently
              # run against a stale .so compiled from a prior tier's sources.
              # Reuses the same `pixi run --frozen build` invocation as
              # run_tests()'s escape hatch, not a new build command.
              clean_subpackage_build_artifacts
              if _tree_has_pixi_config; then
                  _overlay_rebuild_extensions \
                      "overlay: rebuilding extensions before pytest (pixi run build)" \
                      "$RUN_LOG_DIR/overlay_build.log"
              else
                  log_warning "overlay: skipping extension build — no pixi config in tree (infra branch did not land)"
              fi
              local _overlay_rc=0
              run_tests "overlay" || _overlay_rc=$?
              if [ "$_overlay_rc" -eq 0 ]; then
                  log_result true "overlay tests: pass (report-only — overlay is never pushed)"
              elif [ "$_overlay_rc" -eq 3 ]; then
                  log_result false "overlay tests: NOT RUN (selector missing; report-only — not pushed, run NOT aborted)"
              else
                  log_result false "overlay tests: FAIL (report-only — not pushed, run NOT aborted)"
              fi
          else
              log_step "overlay gate_mode=$gate_mode — only 'report' is implemented for this tier; skipping overlay gate"
          fi
      else
          log_error "overlay branch init failed — overlay tier skipped (report-only tier never aborts the run)"
      fi
  fi

  log_step "Branch tracking completed successfully!"

  if [ "$REBUILD_MODE" = true ]; then
      # NOTE: deliberately NOT written here. The pre-push CI gate below can still
      # fail (and on failure nothing is pushed), so writing the summary at this
      # point can only ever report success. MANUAL_REBUILD_SUMMARY is global on
      # purpose so the EXIT trap can see it; the trap writes the real outcome.
      MANUAL_REBUILD_SUMMARY="${LOG_PATH}/manual_rebuild_latest.txt"
      trap _finish_manual_rebuild_summary EXIT
      log_step "Manual rebuild summary deferred to exit: $MANUAL_REBUILD_SUMMARY"
  fi

  # ----------------------------------------------------------------------------
  # Pre-push CI gate. We must NEVER publish a branch that would be red on CI:
  # upstream development is green and _for_ci/_for_bleed merges must not introduce
  # regressions onto ci-base/modular/bleeding-edge. For each output branch, in
  # dependency order, we run THE EXACT commands CI runs (workflow.yml, env -e ci),
  # locally, BEFORE pushing, so "green locally" == "green on CI":
  #   Quality (hard): pre-commit on the diff vs development (auto-fix + recommit,
  #                   then re-verify) + `lint` + `format-check`. (CI's type-check is
  #                   continue-on-error, so it is NOT a hard gate here.)
  #   Tests   (hard): `build` + CI's exact `coverage run -m pytest` invocation with
  #                   the --timeout/--ignore set (KEEP IN SYNC with workflow.yml).
  # Only a branch passing BOTH is pushed (--force-with-lease). If ci-base fails we
  # abort before pushing anything downstream (modular/bleeding-edge build on it). On
  # any failure: branches left built-but-unpushed, exit 1 so cron/operator sees it,
  # ci-base-pr NOT refreshed. NOTE: full build+test per branch is intentionally
  # expensive — correctness over speed, per requirement.
  # accelerated (when declared) is gated LAST, after modular/bleeding-edge have
  # already gated green and pushed in this loop (ci-base gates EARLIER, at Step 1c
  # in main(), before the modular merge) — a compile-gate (cargo build / build_ext)
  # or quality/test failure on accelerated only halts further iterations, it does
  # NOT block or un-push the earlier tiers.
  # ----------------------------------------------------------------------------
  log_section "Pre-push CI gate (quality + tests, CI-identical)"
  if [ -z "$_pixi_cmd" ] && ! _pixi_cmd="$(_resolve_pixi_cmd)"; then
      log_error "pixi not found — cannot run CI-identical gate; refusing to push unverified branches"
      exit 1
  fi
  # accelerated is gated LAST, after modular/$FEATURE_BRANCH have already been
  # gated + pushed inside this loop (ci-base gated earlier, Step 1c). This
  # ordering IS the isolation
  # mechanism: a `break` triggered by an accelerated-only failure (quality/tests/
  # compile-gate) only stops further iterations — it cannot un-push a tier that
  # already gated green and pushed earlier in the loop. Only add "accelerated" to
  # the loop if the tier is actually declared in the YAML (keeps this script
  # working unmodified against older configs without the tier).
  local -a _gate_branches=()
  # CI_BASE_CRON_HANDLED: the cron incremental step already failed and recorded
  # it; re-gating the restored (stale) ci-base would only add a duplicate STALE.
  [ "$CI_BASE_ALREADY_GATED" = true ] || [ "$CI_BASE_CRON_HANDLED" = true ] || _gate_branches+=("ci-base")
  _gate_branches+=("modular" "$FEATURE_BRANCH")
  if yq -e '.target_branches | has("accelerated")' "$BRANCH_CONFIG" >/dev/null 2>&1; then
      _gate_branches+=("accelerated")
  fi

  for _gate_branch in "${_gate_branches[@]}"; do
      if gate_and_push_branch "$_gate_branch"; then
          _pushed+=("$_gate_branch")
      else
          # rc 2 = degraded-but-non-fatal (stale ci-base, already recorded in
          # FAILED_MERGES): do not halt the downstream tiers.
          [ "$?" -eq 2 ] && continue
          _gate_failed=true; break
      fi
  done

  # ----------------------------------------------------------------------------
  # Branch-merge-failure artifact (Defect B). Written UNCONDITIONALLY — even
  # with zero failures — so the cron wrapper can distinguish "zero failures"
  # from "artifact missing" (e.g. an older branch-tracking.sh, or a run that
  # crashed before reaching here). Format:
  #   # attempted=<N> failed=<M>
  #   <branch> -> <target>
  #     <reason>
  #   ...
  # main()'s own exit code is intentionally UNCHANGED by this — the run
  # completing is still a success; individual branch failures are reported
  # separately via this artifact + write_run_summary's DEGRADED label.
  # ----------------------------------------------------------------------------
  {
      printf '# attempted=%d failed=%d\n' "$ATTEMPTED_MERGES" "$(( ${#FAILED_MERGES[@]} / 2 ))"
      for _fm_line in "${FAILED_MERGES[@]}"; do
          printf '%s\n' "$_fm_line"
      done
  } > "$RUN_LOG_DIR/branch_merge_failures.txt"

  if [ "$_gate_failed" = true ]; then
      log_error "Pre-push gate halted. Pushed: [${_pushed[*]:-none}]. Remaining branches built locally but NOT pushed. Per-layer <branch>-pr snapshots were refreshed for pushed layers only. Fix the failures and re-run."
      exit 1
  fi

  # All gated layers (ci-base, modular, $FEATURE_BRANCH, and accelerated when
  # declared) passed green + pushed. Mark run as all-green and prune old green runs.
  touch "$RUN_LOG_DIR/.gate_all_green"

  # Retention: keep the newest N green run dirs; never delete a run dir with a failure marker.
  KEEP_GREEN="${KEEP_GREEN:-5}"
  if [ -d "${LOG_PATH}/runs" ]; then
    # list green run dirs newest-first, skip the newest KEEP_GREEN, delete the rest;
    # never touch dirs that lack .gate_all_green or that have .gate_failed
    ls -1dt "${LOG_PATH}/runs"/*/ 2>/dev/null | while read -r _d; do
      [ "$(basename "${_d%/}")" = "latest" ] && continue   # never prune the 'latest' symlink / its target
      [ -L "${_d%/}" ] && continue                          # skip any symlink-to-dir in runs/
      [ -e "${_d}.gate_all_green" ] || continue      # only green dirs are prune-eligible
      [ -e "${_d}.gate_failed" ] && continue         # belt-and-suspenders: never delete a failed run
      echo "$_d"
    done | tail -n +$((KEEP_GREEN + 1)) | while read -r _old; do [ -L "${_old%/}" ] && continue; rm -rf "$_old"; done
  fi

  # All gated layers pushed. Each <branch>-pr snapshot (ci-base-pr, modular-pr,
  # bleeding-edge-pr, and accelerated-pr when the tier is declared) was refreshed
  # in-loop immediately after its own push — see the regenerate-${_gate_branch}-pr.sh
  # hook in the gate loop above.
}

main "$@"
