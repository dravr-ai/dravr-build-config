#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Copyright (c) 2026 dravr.ai
# ABOUTME: Pins a cloud CLEAN to the git tree it built, so a pre-push gate can skip the compile that run already did
# ABOUTME: patch = the diff sent to the cloud; tree = its git tree id; record/check trust a CLEAN of one scope for that tree only
#
# Rust compiles run in a Claude Code on the web session, never on the Mac (ChefFamille,
# 2026-12-11). A shell cannot reach that session, so a pre-push gate cannot ask it anything.
# Instead the session records the CLEAN verdict it read, pinned to the git TREE that was built,
# and the gate skips its compile tiers only when HEAD's tree is that tree. A tree id is equal
# exactly when the content is equal, so an edit after the run, an untracked file the run saw and
# the commit didn't, or a verdict for another branch all leave the tiers to run. No record, or
# any mismatch, proves nothing. This is the one copy: dravr-platform and every satellite call it
# from their .build checkout.
#
#   remote-verdict.sh patch <base>                the diff the cloud applies: tracked changes
#                                                 against <base> plus every untracked file
#   remote-verdict.sh tree                        tree id of the working state (index untouched)
#   remote-verdict.sh sent <patch-sha> <scope> [--patch <file>]
#                                                 notes that a run of <scope> was sent with this patch;
#                                                 with --patch, keeps its bytes for record --base
#   remote-verdict.sh record <patch-sha> <scope> [--base <sha>]
#                                                 after VERDICT: CLEAN; refuses a patch sha that is
#                                                 not this checkout's, or a scope never sent with it;
#                                                 pins the tree, the scope and the cargo features.
#                                                 --base takes the full FINAL_BASE a run that followed
#                                                 main reports: the tree must be that commit plus the
#                                                 sent patch, moving no submodule, and the commit must
#                                                 be on origin/main. A patch kept for such a run
#                                                 records only with --base
#   remote-verdict.sh check <scope>               exit 0 when a CLEAN of <scope> covers HEAD's tree
#
# Scopes are the gate's own names: a satellite gate checks satellite-gate (the whole
# satellite-pre-push-validate.sh), dravr-platform checks compile-gate (remote-compile-gate.sh).
# The features pinned are SATELLITE_FEATURES, or the assignment in scripts/ci/pre-push-validate.sh
# when unset, or --all-features: the same tree built under other features is not what was checked.
#
# The record lives in the per-worktree git dir as <git-dir>/remote-verdict, the sent ledger
# beside it as <git-dir>/remote-verdict-sent. The ledger is what stops a CLEAN from a narrower
# run (clippy alone, one package) being recorded as the whole gate: the patch sha is the same for
# every command run on the same tree. Each line also notes the merge-base the patch was taken
# from, because a rebase over main keeps the patch bytes while changing the tree they build.
#
# A run that follows main (carnet#2114) builds the patch, then fetches main again and, while main
# moved, re-applies the same patch on the new tip and builds again, reporting the last tip it built
# as FINAL_BASE. Rebasing onto exactly that commit gives the tree it built, so record --base checks
# that the working state is FINAL_BASE plus the kept patch bytes, then pins that tree like any other.
# The patches sent with --patch are kept, newest ten, in <git-dir>/remote-verdict-patches/.

set -euo pipefail

die() { echo "remote-verdict: $*" >&2; exit 2; }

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
RECORD="$GIT_DIR_ABS/remote-verdict"
SENT="$GIT_DIR_ABS/remote-verdict-sent"
PATCHES="$GIT_DIR_ABS/remote-verdict-patches"
KEEP_PATCHES=10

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
    local sha="${1:?usage: sent <patch-sha> <scope> [--patch <file>]}" scope="${2:?usage: sent <patch-sha> <scope> [--patch <file>]}"
    shift 2
    local file=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --patch) file="${2:?--patch needs a file}"; shift 2 ;;
            *) die "sent: unknown argument '$1'" ;;
        esac
    done
    if [ -n "$file" ]; then
        [ "$(sha256 < "$file")" = "$sha" ] || die "sent: $file does not hash to $sha"
        mkdir -p "$PATCHES"
        cp "$file" "$PATCHES/$sha.patch"
        # Newest ten: a patch outlives its run only as long as a report could still name it.
        # shellcheck disable=SC2012 # the names are sha256 hex, nothing ls could mangle
        ls -t "$PATCHES" | tail -n +$((KEEP_PATCHES + 1)) | while read -r old; do rm -f "$PATCHES/$old"; done
    fi
    # The base the patch was taken from, as prepare took it: the run built that commit plus the
    # patch, so a record on any other base names a tree it never built, even with the same patch.
    local base
    base=$(git merge-base HEAD origin/main 2>/dev/null) || base=""
    printf '%s\t%s\t%s\n' "$sha" "$scope" "$base" >> "$SENT"
}

# The bases a run of <scope> was sent with <sha> from, one per line ("" for a line written before
# the ledger kept bases). Fails when no such run was sent.
sent_bases() {
    [ -f "$SENT" ] || return 1
    awk -F '\t' -v sha="$1" -v scope="$2" '$1 == sha && $2 == scope { print $3; found = 1 } END { exit !found }' "$SENT"
}

# The tree of <base> with exactly <patch> applied, built in a throwaway index, as the cloud built it.
applied_tree() {
    local base="$1" patch="$2" idx
    idx=$(mktemp)
    rm -f "$idx"
    GIT_INDEX_FILE="$idx" git read-tree "$base" || { rm -f "$idx"; die "git read-tree $base failed"; }
    if [ -s "$patch" ]; then
        GIT_INDEX_FILE="$idx" git apply --cached --binary "$patch" \
            || { rm -f "$idx"; die "the sent patch does not apply to $base"; }
    fi
    GIT_INDEX_FILE="$idx" git write-tree || { rm -f "$idx"; die "git write-tree failed"; }
    rm -f "$idx"
}

cmd_record() {
    local reported="${1:?usage: record <patch-sha> <scope> [--base <sha>]}" scope="${2:?usage: record <patch-sha> <scope> [--base <sha>]}"
    shift 2
    local final=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --base) final="${2:?--base needs a commit}"; shift 2 ;;
            *) die "record: unknown argument '$1'" ;;
        esac
    done
    local base actual tree
    git fetch -q origin main 2>/dev/null || true
    if [ -n "$final" ]; then
        record_followed "$reported" "$scope" "$final"
        return
    fi
    base=$(git merge-base HEAD origin/main) || die "no merge-base with origin/main"
    actual=$(cmd_patch "$base" | sha256)
    [ "$reported" = "$actual" ] || die "the report's patch sha $reported is not this checkout's ($actual): the tree changed since the run, or the report is another run's. Nothing recorded."
    local bases
    bases=$(sent_bases "$actual" "$scope") \
        || die "no run of scope '$scope' was sent with this patch ($actual): a CLEAN counts only for the command that produced it. Nothing recorded."
    # The same patch on a moved base is not what was built: a rebase over main keeps the patch bytes.
    grep -qxF -e "$base" -e "" <<<"$bases" \
        || die "the run built this patch on $(tail -1 <<<"$bases"), not on this checkout's base $base: main moved under it. Record with --base <FINAL_BASE> if the run followed main, else send a new run. Nothing recorded."
    tree=$(cmd_tree)
    printf 'verdict=CLEAN\nscope=%s\nfeatures=%s\ntree=%s\nbase=%s\npatch_sha=%s\nrecorded=%s\n' \
        "$scope" "$FEATURES" "$tree" "$base" "$actual" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$RECORD"
    echo "recorded: CLEAN ($scope) for tree $tree"
}

# record --base: the run built FINAL_BASE plus the patch it was sent, so the working state must be
# exactly that, and FINAL_BASE a commit of main (the run fetched it from there).
record_followed() {
    local reported="$1" scope="$2" final="$3" commit kept expected tree changes
    # The full commit id the report printed, never a ref or a prefix: origin/main names whatever
    # main is now, which is not the tip the run built.
    case "$final" in
        *[!0-9a-f]*) die "--base takes the full FINAL_BASE commit id the report printed, not '$final'. Nothing recorded." ;;
    esac
    [ "${#final}" -eq 40 ] || [ "${#final}" -eq 64 ] \
        || die "--base takes the full FINAL_BASE commit id the report printed, not the prefix '$final'. Nothing recorded."
    commit=$(git rev-parse --verify -q "$final^{commit}") \
        || die "--base $final is no commit here: git fetch origin main, then record again. Nothing recorded."
    git merge-base --is-ancestor "$commit" origin/main \
        || die "--base $final is not on origin/main: a run follows main only. Nothing recorded."
    local bases sent_base ok=""
    bases=$(sent_bases "$reported" "$scope") \
        || die "no run of scope '$scope' was sent with this patch ($reported): a CLEAN counts only for the command that produced it. Nothing recorded."
    # The run starts on the base it was sent and only moves forward along main.
    while IFS= read -r sent_base; do
        if [ -z "$sent_base" ] || git merge-base --is-ancestor "$sent_base" "$commit" 2>/dev/null; then ok=yes; fi
    done <<<"$bases"
    [ -n "$ok" ] || die "--base $final does not descend from the base this patch was sent from: it is not a tip the run followed to. Nothing recorded."
    kept="$PATCHES/$reported.patch"
    [ -f "$kept" ] || die "the patch $reported was not kept (prepare sends it with sent --patch): record --base cannot rebuild the tree the run built. Nothing recorded."
    [ "$(sha256 < "$kept")" = "$reported" ] || die "the kept patch $kept no longer hashes to $reported. Nothing recorded."
    expected=$(applied_tree "$commit" "$kept")
    # The run applies the patch to its working tree, where git apply leaves a submodule at the
    # commit FINAL_BASE pins: a patch that moves or adds a gitlink names a tree nobody built.
    changes=$(git diff-tree -r "$commit" "$expected") || die "git diff-tree $commit $expected failed"
    # A here-string, not a pipe: under pipefail, grep matching early SIGPIPEs printf on a large
    # list, the pipeline fails, and the refusal would be skipped.
    if grep -q '^:160000 \|^:[0-7]* 160000 ' <<<"$changes"; then
        die "the sent patch changes a submodule commit, which the run's git apply leaves at $final's: it never built this tree. Nothing recorded."
    fi
    tree=$(cmd_tree)
    [ "$tree" = "$expected" ] || die "this checkout's tree $tree is not $final plus the sent patch ($expected): rebase onto $final, change nothing else, then record again. Nothing recorded."
    printf 'verdict=CLEAN\nscope=%s\nfeatures=%s\ntree=%s\nbase=%s\npatch_sha=%s\nfollowed=yes\nrecorded=%s\n' \
        "$scope" "$FEATURES" "$tree" "$commit" "$reported" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$RECORD"
    echo "recorded: CLEAN ($scope) for tree $tree, built on $final by a run that followed main"
}

field() { sed -n "s/^$1=//p" "$RECORD" | head -1; }

cmd_check() {
    local want="${1:?usage: check <scope>}"
    [ -f "$RECORD" ] || { echo "no cloud verdict recorded"; return 1; }
    local verdict scope features tree head
    verdict=$(field verdict); scope=$(field scope); features=$(field features); tree=$(field tree)
    head=$(git rev-parse 'HEAD^{tree}')
    [ "$verdict" = "CLEAN" ] || { echo "recorded verdict is '$verdict', not CLEAN"; return 1; }
    [ "$scope" = "$want" ] || { echo "recorded scope is '$scope', not $want"; return 1; }
    [ "$features" = "$FEATURES" ] || { echo "recorded features '$features' are not this gate's '$FEATURES'"; return 1; }
    [ "$tree" = "$head" ] || { echo "recorded tree $tree is not HEAD's tree $head"; return 1; }
    # A dirty tree is not HEAD's tree: the push carries HEAD, the run built HEAD, but the
    # working copy the marker is written from must be the same content too.
    [ "$(cmd_tree)" = "$head" ] || { echo "the working tree differs from HEAD"; return 1; }
    echo "cloud $want CLEAN covers HEAD's tree $head"
}

case "${1:-}" in
    patch) shift; cmd_patch "$@" ;;
    tree) cmd_tree ;;
    sent) shift; cmd_sent "$@" ;;
    record) shift; cmd_record "$@" ;;
    check) shift; cmd_check "$@" ;;
    *) sed -n '/^#   remote-verdict.sh patch /,/^#   remote-verdict.sh check /p' "$SELF" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
