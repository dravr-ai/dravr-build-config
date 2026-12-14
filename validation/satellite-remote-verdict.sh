#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Copyright (c) 2026 dravr.ai
# ABOUTME: Pins a cloud satellite-gate CLEAN to the git tree it built, so the satellite gate can skip its compile
# ABOUTME: patch = the diff sent to the cloud; tree = its git tree id; record/check trust a CLEAN for that tree only
#
# Rust compiles run in a Claude Code on the web session, never on the Mac (ChefFamille,
# 2026-12-11). A shell cannot reach that session, so satellite-pre-push-validate.sh cannot ask
# it anything. Instead the session records the CLEAN verdict it read, pinned to the git TREE
# that was built, and the gate skips its clippy and test tiers only when HEAD's tree is that
# tree. A tree id is equal exactly when the content is equal, so an edit after the run, an
# untracked file the run saw and the commit didn't, or a verdict for another branch all leave
# the tiers to run. No record, or any mismatch, means the gate compiles as before.
#
#   satellite-remote-verdict.sh patch <base>          the diff the cloud applies: tracked changes
#                                                     against <base> plus every untracked file
#   satellite-remote-verdict.sh tree                  tree id of the working state (index untouched)
#   satellite-remote-verdict.sh sent <patch-sha> [<label>]
#                                                     notes that the full gate was sent with this patch;
#                                                     a label other than satellite-gate (a narrower
#                                                     --cmd run) is not noted
#   satellite-remote-verdict.sh record <patch-sha>    after VERDICT: CLEAN; refuses a patch sha that is
#                                                     not this checkout's, or one never sent; pins
#                                                     the tree and SATELLITE_FEATURES (read from
#                                                     scripts/ci/pre-push-validate.sh when unset)
#   satellite-remote-verdict.sh check                 exit 0 when a CLEAN covers HEAD's tree
#
# The record lives in the per-worktree git dir as <git-dir>/satellite-remote-verdict, the sent
# ledger beside it as <git-dir>/satellite-remote-sent. The ledger is what stops a CLEAN from a
# narrower run (clippy alone, one test target) being recorded as the whole gate: the patch sha is
# the same for every command run on the same tree.

set -euo pipefail

SCOPE="satellite-gate"

die() { echo "satellite-remote-verdict: $*" >&2; exit 2; }

# Resolved before the cd below, so the usage text reads this file from any directory.
SELF="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"

ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || die "not inside a git checkout"
cd "$ROOT"

# The cargo features the gate builds with, as satellite-pre-push-validate.sh reads them: the same
# tree under other features is not what the cloud built. The repo's gate wrapper sets them, so a
# record or check typed by hand, outside the wrapper, takes them from the wrapper's assignment:
# otherwise it pins --all-features and the gate, under the repo's own features, never matches.
wrapper_features() {
    local wrapper=scripts/ci/pre-push-validate.sh
    [ -f "$wrapper" ] || return 0
    sed -n 's/^[[:space:]]*SATELLITE_FEATURES="\([^"]*\)".*/\1/p' "$wrapper" | head -1
}
if [ -n "${SATELLITE_FEATURES+set}" ]; then
    FEATURES="${SATELLITE_FEATURES:---all-features}"
else
    FEATURES=$(wrapper_features)
    FEATURES="${FEATURES:---all-features}"
fi
GIT_DIR_ABS=$(git rev-parse --absolute-git-dir)
RECORD="$GIT_DIR_ABS/satellite-remote-verdict"
SENT="$GIT_DIR_ABS/satellite-remote-sent"

sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -c1-64; else shasum -a 256 | cut -c1-64; fi; }

cmd_patch() {
    local base="${1:?usage: patch <base>}"
    # Each step fails loudly: record reads this through a command substitution, where bash
    # clears `set -e`, and a patch that silently lost a file would pin a tree nobody built.
    git diff --binary "$base" || die "git diff against $base failed"
    # Untracked files reach the cloud as creations. `--no-index` exits 1 when files differ,
    # so 1 is the expected status; anything above it is git failing.
    local f status untracked
    untracked=$(mktemp)
    git ls-files --others --exclude-standard -z >"$untracked" || { rm -f "$untracked"; die "git ls-files failed"; }
    while IFS= read -r -d '' f; do
        status=0
        git diff --no-index --binary /dev/null "$f" || status=$?
        [ "$status" -le 1 ] || { rm -f "$untracked"; die "git diff --no-index failed on $f (exit $status)"; }
    done <"$untracked"
    rm -f "$untracked"
}

# The working state as a tree, written through a throwaway index: the real index and the
# working tree stay exactly as they were.
cmd_tree() {
    local idx
    idx=$(mktemp)
    rm -f "$idx"
    GIT_INDEX_FILE="$idx" git read-tree HEAD || die "git read-tree HEAD failed"
    GIT_INDEX_FILE="$idx" git add -A || die "git add into the throwaway index failed"
    GIT_INDEX_FILE="$idx" git write-tree || die "git write-tree failed"
    rm -f "$idx"
}

cmd_sent() {
    local sha="${1:?usage: sent <patch-sha> [<label>]}" label="${2:-$SCOPE}"
    # remote-trigger.sh prepare calls this for every run it sends, with the run's label: only a
    # run of the whole gate (the policy's default_label) may later be recorded as one.
    [ "$label" = "$SCOPE" ] || return 0
    printf '%s\t%s\n' "$sha" "$SCOPE" >> "$SENT"
}

cmd_record() {
    local reported="${1:?usage: record <patch-sha>}"
    local base actual tree
    git fetch -q origin main 2>/dev/null || true
    base=$(git merge-base HEAD origin/main) || die "no merge-base with origin/main"
    actual=$(cmd_patch "$base" | sha256)
    [ "$reported" = "$actual" ] || die "the report's patch sha $reported is not this checkout's ($actual): the tree changed since the run, or the report is another run's. Nothing recorded."
    [ -f "$SENT" ] && grep -qxF -- "$(printf '%s\t%s' "$actual" "$SCOPE")" "$SENT" \
        || die "the full gate was never sent with this patch ($actual): a CLEAN counts only for the command that produced it. Nothing recorded."
    tree=$(cmd_tree)
    printf 'verdict=CLEAN\nscope=%s\nfeatures=%s\ntree=%s\nbase=%s\npatch_sha=%s\nrecorded=%s\n' \
        "$SCOPE" "$FEATURES" "$tree" "$base" "$actual" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$RECORD"
    echo "recorded: CLEAN ($SCOPE) for tree $tree"
}

field() { sed -n "s/^$1=//p" "$RECORD" | head -1; }

cmd_check() {
    [ -f "$RECORD" ] || { echo "no cloud satellite-gate verdict recorded"; return 1; }
    local verdict scope features tree head
    verdict=$(field verdict); scope=$(field scope); features=$(field features); tree=$(field tree)
    head=$(git rev-parse 'HEAD^{tree}')
    [ "$verdict" = "CLEAN" ] || { echo "recorded verdict is '$verdict', not CLEAN"; return 1; }
    [ "$scope" = "$SCOPE" ] || { echo "recorded scope is '$scope', not $SCOPE"; return 1; }
    [ "$features" = "$FEATURES" ] || { echo "recorded features '$features' are not this gate's '$FEATURES'"; return 1; }
    [ "$tree" = "$head" ] || { echo "recorded tree $tree is not HEAD's tree $head"; return 1; }
    # A dirty tree is not HEAD's tree: the push carries HEAD, the run built HEAD, but the
    # working copy the marker is written from must be the same content too.
    [ "$(cmd_tree)" = "$head" ] || { echo "the working tree differs from HEAD"; return 1; }
    echo "cloud satellite-gate CLEAN covers HEAD's tree $head"
}

case "${1:-}" in
    patch) shift; cmd_patch "$@" ;;
    tree) cmd_tree ;;
    sent) shift; cmd_sent "$@" ;;
    record) shift; cmd_record "$@" ;;
    check) cmd_check ;;
    *) sed -n '/^#   satellite-remote-verdict.sh patch /,/^#   satellite-remote-verdict.sh check /p' "$SELF" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
