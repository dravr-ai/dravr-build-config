#!/bin/bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Copyright (c) 2026 dravr.ai
# ABOUTME: Tests remote-verdict.sh's follow-main path on throwaway git repos: sent --patch and record --base
# ABOUTME: A record --base that passed wrongly would let a gate skip a compile nobody ran, so each refusal must fire

set -u

HERE=$(cd "$(dirname "$0")" && pwd)
VERDICT="$HERE/remote-verdict.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0

ok()   { PASS=$((PASS+1)); echo "  ✅ $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  ❌ $1"; }
check(){ # <desc> <expected-status> <actual-status>
    [ "$2" = "$3" ] && ok "$1" || bad "$1 (expected exit $2, got $3)"
}
says() { # <desc> <text> <fixed-string>
    printf '%s' "$2" | grep -qF -- "$3" && ok "$1" || bad "$1 — output lacks '$3': $(printf '%s' "$2" | tail -3)"
}
sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -c1-64; else shasum -a 256 | cut -c1-64; fi; }

# Hermetic git: no global or system config, one identity for every commit.
unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_DIR SATELLITE_FEATURES
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$TMP/gitconfig"
printf '[init]\n\tdefaultBranch = main\n[commit]\n\tgpgsign = false\n[user]\n\tname = Ada Human\n\temail = ada@example.com\n[protocol "file"]\n\tallow = always\n' > "$GIT_CONFIG_GLOBAL"

# A clone of a bare origin whose main has one commit, the patch's base. Prints the clone's path.
new_repo() {
    local origin="$TMP/origin-$1" repo="$TMP/repo-$1"
    git init -q --bare "$origin"
    git init -q "$repo"
    (
        cd "$repo" || exit 1
        printf 'one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\n' > shared.txt
        printf 'lib\n' > lib.txt
        git add -A && git commit -qm base
        git remote add origin "$origin"
        git push -q origin main
    )
    printf '%s\n' "$repo"
}
# Main moves on: a peer runs <shell> in a clone of origin and pushes the result straight to main.
main_moves() { # <repo> <shell>
    local peer="$TMP/peer-$RANDOM"
    local origin before
    origin="$TMP/origin-$(basename "$1" | sed 's/^repo-//')"
    before=$(git -C "$origin" rev-parse main)
    git clone -q "$origin" "$peer"
    (cd "$peer" && eval "$2" && git add -A && git commit -qm "main moves" && git push -q origin main)
    rm -rf "$peer"
    # A case that follows main proves nothing when main stood still.
    [ "$(git -C "$origin" rev-parse main)" != "$before" ] || { bad "main did not move: $2"; exit 1; }
}
# What prepare does: the patch against the merge-base, its sha, and sent with --patch.
send() { # <scope>
    git fetch -q origin main
    bash "$VERDICT" patch "$(git merge-base HEAD origin/main)" > "$TMP/sent.patch"
    PATCH_SHA=$(sha256_of < "$TMP/sent.patch")
    bash "$VERDICT" sent "$PATCH_SHA" "$1" --patch "$TMP/sent.patch"
}
# The tree the cloud run builds on <final>: a checkout of it with the patch applied to the working
# tree by plain git apply, as step 3b does, then read back through a throwaway index.
cloud_tree() { # <final> <absolute patch path>
    local dir="$TMP/cloud-$RANDOM" idx="$TMP/cloud-index-$RANDOM" tree
    git worktree add -q --detach "$dir" "$1"
    [ ! -s "$2" ] || git -C "$dir" apply "$2"
    GIT_INDEX_FILE="$idx" git -C "$dir" read-tree HEAD
    GIT_INDEX_FILE="$idx" git -C "$dir" add -A
    tree=$(GIT_INDEX_FILE="$idx" git -C "$dir" write-tree)
    git worktree remove -f "$dir"
    rm -f "$idx"
    printf '%s\n' "$tree"
}

echo "remote-verdict.sh: follow main (carnet#2114)"

# 1. the two-argument sent the satellite policies call still works, and keeps no patch
REPO=$(new_repo one); cd "$REPO" || exit 1
printf 'patched\n' >> lib.txt && git commit -qam work
bash "$VERDICT" sent "$(bash "$VERDICT" patch "$(git merge-base HEAD origin/main)" | sha256_of)" compile-gate < /dev/null; ST=$?
check "sent <sha> <scope> with no --patch still works" 0 "$ST"
[ -d .git/remote-verdict-patches ] && bad "a two-argument sent kept a patch" || ok "a two-argument sent keeps no patch"

# 2. sent --patch refuses bytes that do not hash to the sha it is told
printf 'not the patch\n' > "$TMP/wrong.patch"
OUT=$(bash "$VERDICT" sent "$(printf 'x' | sha256_of)" compile-gate --patch "$TMP/wrong.patch" 2>&1); ST=$?
check "sent --patch refuses a file that is not that patch" 2 "$ST"
says "and says so" "$OUT" "does not hash to"

# 3. main moved on an unrelated file: rebasing onto the run's FINAL_BASE records that tree
send compile-gate
main_moves "$REPO" "printf 'docs\n' > README.md"
git fetch -q origin main
FINAL=$(git rev-parse origin/main)
git rebase -q "$FINAL"
OUT=$(bash "$VERDICT" record "$PATCH_SHA" compile-gate 2>&1); ST=$?
check "a plain record after main moved under the patch is refused" 2 "$ST"
says "and names --base" "$OUT" "Record with --base <FINAL_BASE>"
OUT=$(bash "$VERDICT" record "$PATCH_SHA" compile-gate --base origin/main 2>&1); ST=$?
check "a --base that is a ref, not the commit id, is refused" 2 "$ST"
says "and says so" "$OUT" "takes the full FINAL_BASE commit id the report printed, not 'origin/main'"
OUT=$(bash "$VERDICT" record "$PATCH_SHA" compile-gate --base "$(printf '%s' "$FINAL" | cut -c1-12)" 2>&1); ST=$?
check "a --base that is a prefix is refused" 2 "$ST"
says "and says so" "$OUT" "not the prefix"
[ -f .git/remote-verdict ] && bad "a refused record wrote a verdict" || ok "a refused record writes no verdict"
OUT=$(bash "$VERDICT" record "$PATCH_SHA" compile-gate --base "$FINAL" 2>&1); ST=$?
check "record --base accepts FINAL_BASE plus the sent patch" 0 "$ST"
says "and says it followed main" "$OUT" "by a run that followed main"
FEAT=$(sed -n 's/^features=//p' .git/remote-verdict)
[ "$FEAT" = "--all-features" ] && ok "it pins the features as a plain record does" || bad "features pinned '$FEAT'"
[ "$(sed -n 's/^base=//p' .git/remote-verdict)" = "$FINAL" ] && ok "it pins FINAL_BASE as the base" || bad "base is not FINAL_BASE"
OUT=$(bash "$VERDICT" check compile-gate 2>&1); ST=$?
check "the gate's check covers the rebased HEAD" 0 "$ST"
says "and says so" "$OUT" "covers HEAD's tree"
printf 'edited after the record\n' >> lib.txt
OUT=$(bash "$VERDICT" check compile-gate 2>&1); ST=$?
check "check stays exact-tree: an edit after record --base is not covered" 1 "$ST"
git checkout -q -- lib.txt

# 4. main moved a patched file outside the patch's hunk: the run applied it, and so does record
cd "$TMP" && REPO=$(new_repo two) && cd "$REPO" || exit 1
sed -i.orig 's/^two$/TWO/' shared.txt && rm -f shared.txt.orig && git commit -qam work
send compile-gate
main_moves "$REPO" "sed -i.orig 's/^seven\$/SEVEN/' shared.txt && rm -f shared.txt.orig"
git fetch -q origin main
FINAL=$(git rev-parse origin/main)
git rebase -q "$FINAL"
OUT=$(bash "$VERDICT" record "$PATCH_SHA" compile-gate --base "$FINAL" 2>&1); ST=$?
check "a patch that still applies to a moved file records" 0 "$ST"

# 5. an edit after the rebase is not what the run built
printf 'edited after the run\n' >> lib.txt && git commit -qam "edit after the run"
rm -f .git/remote-verdict
OUT=$(bash "$VERDICT" record "$PATCH_SHA" compile-gate --base "$FINAL" 2>&1); ST=$?
check "an edit after the run is refused" 2 "$ST"
says "and names the rebase to do" "$OUT" "rebase onto $FINAL"
[ -f .git/remote-verdict ] && bad "a refused record wrote a verdict" || ok "a refused record writes no verdict"
git reset -q --hard HEAD~1

# 6. a base the run could not have followed: not on origin/main
git checkout -q -b side "$FINAL~1" && printf 'side\n' > side.txt && git add -A && git commit -qm side
SIDE=$(git rev-parse HEAD)
git checkout -q main
OUT=$(bash "$VERDICT" record "$PATCH_SHA" compile-gate --base "$SIDE" 2>&1); ST=$?
check "a --base off origin/main is refused" 2 "$ST"
says "and says so" "$OUT" "is not on origin/main"
OUT=$(bash "$VERDICT" record "$PATCH_SHA" compile-gate --base "$(printf 'f%.0s' $(seq 1 40))" 2>&1); ST=$?
check "a --base that is no commit here is refused" 2 "$ST"
says "and says so" "$OUT" "is no commit here"

# 7. a scope never sent with the patch, and a patch never kept, are refused
OUT=$(bash "$VERDICT" record "$PATCH_SHA" satellite-gate --base "$FINAL" 2>&1); ST=$?
check "a scope never sent with this patch is refused" 2 "$ST"
says "and says so" "$OUT" "no run of scope 'satellite-gate' was sent"
mv ".git/remote-verdict-patches/$PATCH_SHA.patch" "$TMP/kept.patch"
OUT=$(bash "$VERDICT" record "$PATCH_SHA" compile-gate --base "$FINAL" 2>&1); ST=$?
check "a patch that was not kept is refused" 2 "$ST"
says "and says why" "$OUT" "was not kept"
printf 'tampered\n' > ".git/remote-verdict-patches/$PATCH_SHA.patch"
OUT=$(bash "$VERDICT" record "$PATCH_SHA" compile-gate --base "$FINAL" 2>&1); ST=$?
check "a kept patch that changed is refused" 2 "$ST"
says "and says so" "$OUT" "no longer hashes to"
mv "$TMP/kept.patch" ".git/remote-verdict-patches/$PATCH_SHA.patch"
OUT=$(bash "$VERDICT" record "$PATCH_SHA" compile-gate --base "$FINAL" 2>&1); ST=$?
check "the restored patch records again" 0 "$ST"

# 8. only the newest ten patches are kept
for i in $(seq 1 12); do
    printf 'patch %s\n' "$i" > "$TMP/p$i.patch"
    bash "$VERDICT" sent "$(sha256_of < "$TMP/p$i.patch")" compile-gate --patch "$TMP/p$i.patch"
    touch -t "2000010100$(printf '%02d' "$i")" ".git/remote-verdict-patches/$(sha256_of < "$TMP/p$i.patch").patch"
done
N=$(find .git/remote-verdict-patches -name '*.patch' | wc -l | tr -d ' ')
[ "$N" = 10 ] && ok "ten patches are kept" || bad "$N patches are kept, not ten"
[ -f ".git/remote-verdict-patches/$(sha256_of < "$TMP/p12.patch").patch" ] && ok "the newest is among them" || bad "the newest patch was dropped"
[ -f ".git/remote-verdict-patches/$(sha256_of < "$TMP/p1.patch").patch" ] && bad "the oldest patch was kept" || ok "the oldest is dropped"

# 9. unknown and incomplete arguments are refused, and write nothing
OUT=$(bash "$VERDICT" sent "$PATCH_SHA" compile-gate --bogus 2>&1); ST=$?
check "sent refuses an unknown argument" 2 "$ST"
says "and says so" "$OUT" "sent: unknown argument '--bogus'"
rm -f .git/remote-verdict
OUT=$(bash "$VERDICT" record "$PATCH_SHA" compile-gate --bogus 2>&1); ST=$?
check "record refuses an unknown argument" 2 "$ST"
says "and says so" "$OUT" "record: unknown argument '--bogus'"
OUT=$(bash "$VERDICT" record "$PATCH_SHA" compile-gate --base 2>&1); ST=$?
[ "$ST" -ne 0 ] && ok "record --base with no commit is refused" || bad "record --base with no commit exited 0"
says "and says so" "$OUT" "--base needs a commit"
[ -f .git/remote-verdict ] && bad "a refused record wrote a verdict" || ok "a refused record writes no verdict"

# 10. a patch that no longer applies to FINAL_BASE is refused, from inside the throwaway index
cd "$TMP" && REPO=$(new_repo three) && cd "$REPO" || exit 1
sed -i.orig 's/^two$/TWO/' shared.txt && rm -f shared.txt.orig && git commit -qam work
send compile-gate
main_moves "$REPO" "sed -i.orig 's/^two\$/deux/' shared.txt && rm -f shared.txt.orig"
git fetch -q origin main
FINAL=$(git rev-parse origin/main)
OUT=$(bash "$VERDICT" record "$PATCH_SHA" compile-gate --base "$FINAL" 2>&1); ST=$?
check "a patch that does not apply to FINAL_BASE is refused" 2 "$ST"
says "and says so" "$OUT" "the sent patch does not apply to $FINAL"
[ -f .git/remote-verdict ] && bad "a refused record wrote a verdict" || ok "a refused record writes no verdict"

# 11. a binary file, a deleted file, a mode change and an untracked file: record pins exactly the
# tree a plain git apply on FINAL_BASE leaves, which is what the cloud run builds
cd "$TMP" && REPO=$(new_repo four) && cd "$REPO" || exit 1
printf '\000\001\002\377binary\n' > blob.bin && git rm -q lib.txt && chmod +x shared.txt
git add -A && git commit -qm work
printf 'untracked\n' > fresh.txt
send compile-gate
main_moves "$REPO" "printf 'docs\n' > README.md"
git fetch -q origin main
FINAL=$(git rev-parse origin/main)
git rebase -q "$FINAL"
OUT=$(bash "$VERDICT" record "$PATCH_SHA" compile-gate --base "$FINAL" 2>&1); ST=$?
check "a binary, deleted, mode-changed and untracked patch records" 0 "$ST"
CLOUD=$(cloud_tree "$FINAL" "$(pwd)/.git/remote-verdict-patches/$PATCH_SHA.patch")
[ "$(sed -n 's/^tree=//p' .git/remote-verdict)" = "$CLOUD" ] && ok "the tree recorded is the tree the cloud's git apply builds" \
    || bad "recorded tree $(sed -n 's/^tree=//p' .git/remote-verdict) is not the cloud's $CLOUD"

# 12. an empty patch (the branch is main): the run built FINAL_BASE itself
cd "$TMP" && REPO=$(new_repo five) && cd "$REPO" || exit 1
send compile-gate
[ -s "$TMP/sent.patch" ] && bad "the branch's patch is not empty" || ok "the branch's patch is empty"
main_moves "$REPO" "printf 'docs\n' > README.md"
git fetch -q origin main
FINAL=$(git rev-parse origin/main)
git merge -q --ff-only "$FINAL"
OUT=$(bash "$VERDICT" record "$PATCH_SHA" compile-gate --base "$FINAL" 2>&1); ST=$?
check "an empty patch records FINAL_BASE's own tree" 0 "$ST"
[ "$(sed -n 's/^tree=//p' .git/remote-verdict)" = "$(cloud_tree "$FINAL" "$TMP/sent.patch")" ] && ok "and that is the tree the cloud builds" \
    || bad "an empty patch recorded another tree"

# 13. a patch that moves a submodule: the cloud's git apply leaves the submodule at FINAL_BASE's
# commit, so the tree with the moved gitlink was never built
git init -q "$TMP/sub"
(cd "$TMP/sub" && printf '1\n' > s.txt && git add -A && git commit -qm s1 && printf '2\n' > s.txt && git commit -qam s2)
cd "$TMP" && REPO=$(new_repo six) && cd "$REPO" || exit 1
git submodule add -q "$TMP/sub" sub 2>/dev/null && git -C sub checkout -q HEAD~1
git add -A && git commit -qm "add sub" && git push -q origin main
git -C sub checkout -q main 2>/dev/null || git -C sub checkout -q master
git add -A && git commit -qm "move sub"
send compile-gate
main_moves "$REPO" "printf 'docs\n' > README.md"
git fetch -q origin main
FINAL=$(git rev-parse origin/main)
git rebase -q "$FINAL"
OUT=$(bash "$VERDICT" record "$PATCH_SHA" compile-gate --base "$FINAL" 2>&1); ST=$?
check "a patch that moves a submodule is refused" 2 "$ST"
says "and says why" "$OUT" "changes a submodule commit"
[ -f .git/remote-verdict ] && bad "a refused record wrote a verdict" || ok "a refused record writes no verdict"

# The same patch on a moved base is not what a run built, even when nothing was kept for it
cd "$TMP" && REPO=$(new_repo plain) && cd "$REPO" || exit 1
printf 'patched\n' >> lib.txt && git commit -qam work
git fetch -q origin main
PLAIN_SHA=$(bash "$VERDICT" patch "$(git merge-base HEAD origin/main)" | sha256_of)
bash "$VERDICT" sent "$PLAIN_SHA" compile-gate
main_moves "$REPO" "printf 'docs\n' > README.md"
git fetch -q origin main && git rebase -q origin/main
OUT=$(bash "$VERDICT" record "$PLAIN_SHA" compile-gate 2>&1); ST=$?
check "a two-argument sent, then a rebase over main, records nothing" 2 "$ST"
says "and says main moved under it" "$OUT" "main moved under it"

# A FINAL_BASE older than the base the patch was sent from is no tip the run followed to
cd "$TMP" && REPO=$(new_repo older) && cd "$REPO" || exit 1
main_moves "$REPO" "printf 'docs\n' > README.md"
git fetch -q origin main && git reset -q --hard origin/main
printf 'patched\n' >> lib.txt && git commit -qam work
send compile-gate
OLDER=$(git rev-parse origin/main~1)
git rebase -q --onto "$OLDER" origin/main
OUT=$(bash "$VERDICT" record "$PATCH_SHA" compile-gate --base "$OLDER" 2>&1); ST=$?
check "a --base older than the sent base is refused" 2 "$ST"
says "and says why" "$OUT" "does not descend from the base this patch was sent from"

echo ""
echo "remote-verdict.sh follow main: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
