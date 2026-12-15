#!/bin/bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Copyright (c) 2026 dravr.ai
# ABOUTME: The pre-push gate every dravr-* satellite runs through its scripts/ci/pre-push-validate.sh
# ABOUTME: Architectural validation and fmt, then clippy and the tests (compiled in a cloud session, elsewhere proven by the cloud or branch CI), then the marker
#
# A satellite's scripts/ci/pre-push-validate.sh is a thin wrapper: it cds to its
# repo root, sets SATELLITE_FEATURES and execs this script. hooks/pre-push sees that
# wrapper, stops running its inline clippy gate, and admits a push only when the
# marker this script writes names HEAD and is under 15 minutes old (and, for a
# deferred marker, every destination of the push is a feature/* or claude/* branch).
#
# Input (environment):
#   SATELLITE_FEATURES  cargo feature arguments for clippy and the tests, split on
#                       spaces (e.g. "--features all-channels"). Default: --all-features.
#   PROJECT_ROOT        the repository to validate. Default: the toplevel of the
#                       current directory's git repository.
#
# Output: $(git rev-parse --absolute-git-dir)/validation-passed holding
# "<unix time> <HEAD sha>", or "<unix time> <HEAD sha> deferred" when Tiers 2-3 were left to the
# branch's CI, written only when every tier passed. Any earlier
# marker is removed first, so a failed run never leaves one behind.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="${PROJECT_ROOT:-$(git rev-parse --show-toplevel)}"
cd "$PROJECT_ROOT"
export PROJECT_ROOT

MARKER_FILE="$(git rev-parse --absolute-git-dir)/validation-passed"
rm -f "$MARKER_FILE"

fail() {
    echo ""
    echo "BLOCKED: $1"
    exit 1
}

read -r -a FEATURE_ARGS <<< "${SATELLITE_FEATURES:---all-features}"
[ "${#FEATURE_ARGS[@]}" -gt 0 ] || fail "SATELLITE_FEATURES holds only whitespace; unset it for --all-features."

echo "Pre-push validation: $PROJECT_ROOT (features: ${FEATURE_ARGS[*]})"
echo ""

# Clippy and the tests deny warnings through Cargo's build.warnings, which cargo
# before 1.97 ignores without a word, passing every warning. A Homebrew cargo
# ahead of rustup on PATH is the usual way to get one; refuse it.
CARGO_VERSION=$(cargo --version | awk '{print $2}')
CARGO_MAJOR=${CARGO_VERSION%%.*}
CARGO_MINOR=${CARGO_VERSION#*.}
CARGO_MINOR=${CARGO_MINOR%%.*}
if [ "$CARGO_MAJOR" -lt 1 ] || { [ "$CARGO_MAJOR" -eq 1 ] && [ "$CARGO_MINOR" -lt 97 ]; }; then
    fail "cargo $CARGO_VERSION predates build.warnings (cargo 1.97) and would ignore it.
  Put rustup's cargo first on PATH so rust-toolchain.toml selects the pinned toolchain."
fi
export CARGO_BUILD_WARNINGS=deny

# hooks/pre-push runs validate.sh only for repos without this gate, so this tier
# is the only place it runs locally for a satellite. stdin is closed because an
# rg handed an empty path list reads stdin and blocks.
echo "--- Tier 0: architectural validation ---"
if ! bash "$SCRIPT_DIR/validate.sh" < /dev/null; then
    fail "architectural validation failed."
fi
echo ""

echo "--- Tier 1: cargo fmt --all -- --check ---"
if ! cargo fmt --all -- --check; then
    fail "code is not formatted. Run: cargo fmt --all"
fi
echo "Format OK"
echo ""

# A Claude Code on the web session, named by either variable it sets.
in_cloud_session() {
    [ "${CLAUDE_CODE_REMOTE:-}" = true ] || [ -n "${CLAUDE_CODE_REMOTE_SESSION_ID:-}" ]
}

# Tiers 2 and 3, compiled here. Call it as a plain command, never in a condition: there bash
# suspends set -e for the whole body.
compile_tiers() {
    echo "--- Tier 2: cargo clippy --workspace --all-targets ${FEATURE_ARGS[*]} ---"
    if ! cargo clippy --workspace --all-targets "${FEATURE_ARGS[@]}" --quiet; then
        fail "clippy failed."
    fi
    echo "Clippy OK"
    echo ""

    echo "--- Tier 3: cargo test --workspace ${FEATURE_ARGS[*]} ---"
    TEST_LOG=$(mktemp)
    trap 'rm -f "$TEST_LOG"' EXIT
    # pipefail makes the pipeline's status cargo's own, so a crashed or failed run
    # is judged by its exit status and never by what the log happens to contain.
    if ! cargo test --workspace "${FEATURE_ARGS[@]}" 2>&1 | tee "$TEST_LOG"; then
        fail "tests failed."
    fi
    # cargo exits 0 when no test ran at all, so a gate reading only the status passes
    # a workspace whose tests were never built. Count them from the summary lines.
    PASSED=$(awk '/^test result: /{ for (i = 1; i <= NF; i++) if ($i ~ /^passed;?$/) sum += $(i - 1) } END { print sum + 0 }' "$TEST_LOG")
    if [ "$PASSED" -eq 0 ]; then
        fail "cargo test passed with no test run, so nothing was verified."
    fi
    echo "Tests OK: $PASSED passed"
    echo ""
}

# Tiers 2 and 3 compile, and Rust compiles never run on the Mac (ChefFamille, 2026-12-11). The
# first of these that holds settles them; with none, the gate refuses rather than compile:
#   1. a cloud session (CLAUDE_CODE_REMOTE=true, or CLAUDE_CODE_REMOTE_SESSION_ID set) compiles
#      both here, on any branch or a detached HEAD, and reads no proof. Its verdict is what
#      remote-verdict.sh records as satellite-gate, so it has to come from a compile of the
#      working tree: the change under test is applied there uncommitted, on top of HEAD, while
#      branch-ci-proof.sh judges HEAD's committed tree, so green CI on the base would pass a
#      change nothing built;
#   2. a cloud run of this whole gate on exactly HEAD's tree, recorded by remote-verdict.sh;
#   3. green branch CI on a commit with HEAD's tree, per scripts/ci/branch-ci-proof.tiers;
#   4. REMOTE_TRIGGER_LOCAL=1, only when ChefFamille asked for a local compile;
#   5. HEAD on a feature/* or claude/* branch: that branch's CI runs both tiers on this push. The
#      marker says "deferred", and hooks/pre-push admits it only for pushes whose every
#      destination is a feature/* or claude/* branch, so it can never carry a push to main.
DEFERRED=""
if in_cloud_session; then
    compile_tiers
elif COVERED=$(bash "$SCRIPT_DIR/remote-verdict.sh" check satellite-gate 2>&1); then
    echo "--- Tiers 2-3: covered by the cloud ---"
    echo "$COVERED"
    echo ""
elif PROVEN=$(bash "$SCRIPT_DIR/branch-ci-proof.sh" check gate 2>&1); then
    echo "--- Tiers 2-3: covered by branch CI ---"
    echo "$PROVEN"
    echo ""
elif [ "${REMOTE_TRIGGER_LOCAL:-}" = 1 ]; then
    compile_tiers
else
    BRANCH=$(git symbolic-ref --short -q HEAD || true)
    case "$BRANCH" in
        feature/*|claude/*)
            echo "--- Tiers 2-3: deferred to $BRANCH's CI ---"
            echo "Its CI runs clippy and the tests on this push. The marker admits a push to feature/*"
            echo "or claude/* branches only; landing on main needs a cloud CLEAN or that green CI."
            echo ""
            DEFERRED=" deferred" ;;
        *)
            fail "Tiers 2-3 would compile here, and nothing proves HEAD's tree:
  cloud:     $COVERED
  branch CI: $PROVEN
  Any of these passes it:
    1. the cloud gate on exactly this tree: commit first, then
         .claude/skills/remote-trigger/remote-trigger.sh prepare   (from a dravr-platform checkout)
       RemoteTrigger create with the body it prints, and on VERDICT: CLEAN
         .build/validation/remote-verdict.sh record <PATCH_SHA> satellite-gate
    2. push this commit to a feature/* or claude/* branch, and once its CI is green land the same
       tree; a private repo out of Actions minutes runs that CI with private-ci.sh run
    3. only when ChefFamille asked for a local compile: REMOTE_TRIGGER_LOCAL=1 ./scripts/ci/pre-push-validate.sh" ;;
    esac
fi

echo "$(date +%s) $(git rev-parse HEAD)$DEFERRED" > "$MARKER_FILE"
echo "All validation passed. Marker: $MARKER_FILE (commit $(git rev-parse --short=12 HEAD), valid 15 minutes)"
