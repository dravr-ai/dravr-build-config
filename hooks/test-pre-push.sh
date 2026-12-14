#!/bin/bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Copyright (c) 2026 dravr.ai
# ABOUTME: Tests pre-push's shared-validation tier — a failure blocks with the full output, a pass shows its warnings
# ABOUTME: Real pushes against a throwaway bare remote, with a stand-in validate.sh; no network

set -u

HOOKS=$(cd "$(dirname "$0")" && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0

ok()   { PASS=$((PASS+1)); echo "  ✅ $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  ❌ $1"; }
check(){ # <desc> <expected-status> <actual-status>
    if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (expected exit $2, got $3)"; fi
}
says() { # <desc> <text> <fixed-string>
    if printf '%s' "$2" | grep -qF -- "$3"; then ok "$1"; else bad "$1 — output lacks '$3': $2"; fi
}
lacks() { # <desc> <text> <fixed-string>
    if printf '%s' "$2" | grep -qF -- "$3"; then bad "$1 — output has '$3': $2"; else ok "$1"; fi
}

# Hermetic git, as in test-attribution.sh.
unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
unset GIT_AUTHOR_DATE GIT_COMMITTER_DATE GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$TMP/gitconfig" GIT_EDITOR=true
printf '[init]\n\tdefaultBranch = main\n[commit]\n\tgpgsign = false\n' > "$GIT_CONFIG_GLOBAL"

# A repo on the inline gate (no scripts/ci/pre-push-validate.sh) with a stand-in for
# the shared validate.sh: it prints what STUB_OUT holds and exits STUB_RC. Each push
# changes only a workflow, so the hook runs the shared tier and then stops at its
# "no Rust in this push" exit, before fmt and clippy.
git init -q --bare "$TMP/remote.git"
mkdir -p "$TMP/repo/.build/validation" "$TMP/repo/.github/workflows" && cd "$TMP/repo" || exit 1
git init -q . && git config user.name "Ada Human" && git config user.email ada@example.com
git remote add origin "$TMP/remote.git"
printf '[package]\nname = "demo"\nversion = "0.1.0"\n' > Cargo.toml
cat > .build/validation/validate.sh <<'EOF'
#!/bin/bash
cat "$(dirname "$0")/stub-out"
exit "$(cat "$(dirname "$0")/stub-rc")"
EOF
printf '.build/\n' > .gitignore
git add Cargo.toml .gitignore && git -c core.hooksPath="$TMP/none" commit -qm "chore: seed"
git -c core.hooksPath="$TMP/none" push -q origin main 2>/dev/null

n=0
push_with() { # <stub output> <stub exit> — commits one workflow change and pushes it through the hook
    printf '%s\n' "$1" > .build/validation/stub-out
    printf '%s\n' "$2" > .build/validation/stub-rc
    n=$((n + 1))
    printf 'name: ci-%s\n' "$n" > .github/workflows/ci.yml
    git add .github/workflows/ci.yml && git -c core.hooksPath="$TMP/none" commit -qm "ci: change $n"
    OUT=$(git -c core.hooksPath="$HOOKS" push origin main 2>&1); RC=$?
}

echo "pre-push: shared validation tier"

push_with "$(printf '✅ No placeholder implementations\n⚠️  Found 1 test module layout problem(s) — those files were scanned whole\n✅ All architectural validations passed')" 0
check "a pass with a warning lets the push through" 0 "$RC"
says "and prints the warning" "$OUT" "⚠️  Found 1 test module layout problem(s)"
says "under a verdict that says it passed with warnings" "$OUT" "architectural validation passed with warnings"
lacks "without replaying the passing lines" "$OUT" "No placeholder implementations"

push_with "$(printf '✅ No placeholder implementations\n✅ All architectural validations passed')" 0
check "a clean pass lets the push through" 0 "$RC"
lacks "and prints no warning verdict" "$OUT" "passed with warnings"

push_with "$(printf '❌ Found 1 problematic .unwrap() calls\n❌ Architectural validation FAILED')" 1
check "a failure blocks the push" 1 "$RC"
says "and replays the full output" "$OUT" "Found 1 problematic .unwrap() calls"
says "with the block line" "$OUT" "BLOCKED: Architectural validation failed"

# The Rust toolchain pin has copies outside .rs and workflows (carnet#1124): a push that
# moves only a Dockerfile's FROM rust: tag or a composite action's pin runs the tier too.
push_file() { # <path> — commits one change to <path> and pushes it through a failing stub
    # From the remote's tip: the blocked pushes above left workflow commits unpushed,
    # and a push carrying them would run the tier whatever this change is.
    git reset -q --hard origin/main
    printf '❌ Found 1 Rust toolchain pin(s) that are not the fleet pin\n' > .build/validation/stub-out
    printf '1\n' > .build/validation/stub-rc
    n=$((n + 1))
    mkdir -p "$(dirname "$1")" && printf '# change %s\n' "$n" >> "$1"
    git add "$1" && git -c core.hooksPath="$TMP/none" commit -qm "build: change $n"
    OUT=$(git -c core.hooksPath="$HOOKS" push origin main 2>&1); RC=$?
}
push_file docker/server/Dockerfile
check "a Dockerfile-only push runs the shared tier" 1 "$RC"
says "and blocks on its failure" "$OUT" "not the fleet pin"
push_file .github/actions/rust-setup/action.yml
check "a composite-action-only push runs the shared tier" 1 "$RC"

# scripts/ci/pre-push-gated-paths: Markdown a repo's own validation reads is not inert.
# The repo is on the marker gate with no marker, so a push the hook gates is BLOCKED
# and one it calls inert goes through.
echo "pre-push: gated paths"
git reset -q --hard origin/main
mkdir -p scripts/ci && printf '#!/bin/bash\nexit 0\n' > scripts/ci/pre-push-validate.sh
git add scripts && git -c core.hooksPath="$TMP/none" commit -qm "ci: marker gate"
git -c core.hooksPath="$TMP/none" push -q origin main 2>/dev/null
GATED=scripts/ci/pre-push-gated-paths

push_md() { # <path> [gated-paths content] — the gated file stays untracked, so only <path> is pushed
    git reset -q --hard origin/main
    rm -rf "$GATED"
    [ $# -lt 2 ] || printf '%b' "$2" > "$GATED"
    n=$((n + 1))
    mkdir -p "$(dirname "$1")" && printf 'change %s\n' "$n" >> "$1"
    git add "$1" && git -c core.hooksPath="$TMP/none" commit -qm "docs: change $n"
    OUT=$(git -c core.hooksPath="$HOOKS" push origin main 2>&1); RC=$?
}
gated() { # <desc> — the last push must have met the marker gate
    check "$1" 1 "$RC"; says "  …and at the marker gate" "$OUT" "No validation marker found"
}

push_md prompts/a.md
check "with no file, a Markdown push is inert" 0 "$RC"
push_md prompts/a.md '^prompts/\n'
gated "a gated Markdown path meets the marker gate"
push_md README.md '^prompts/\n'
check "Markdown outside the gated paths stays inert" 0 "$RC"
push_md evidence/a.md '# corpus\n\n^prompts/\n^evidence/'
gated "comments, blank lines and an unterminated last line are handled"
push_md README.md '  # x|README\n\n# x\n'
check "a commented pattern gates nothing" 0 "$RC"
push_md README.md '\n^prompts/\n\n^evidence/\n'
check "an interior blank line gates nothing" 0 "$RC"
push_md README.md ''
check "an empty file gates nothing" 0 "$RC"
push_md prompts/a.md '\357\273\277^prompts/\n'
gated "a byte order mark does not disarm the first pattern"
push_md prompts/a.md '# c\r^prompts/\r'
gated "a lone CR ends a line"
push_md prompts/a.md '^(evidence|prompts)/[a-z]+\\.md$\n'
gated "a pattern is an extended regex and keeps its backslash"
push_md 'notes a/x.md' '^notes a/\n'
gated "a blank inside a pattern is kept"
push_md notes/x.md '^no tes/\n'
check "and is not dropped to widen it" 0 "$RC"
push_md README.md '-y\n'
check "a leading dash is part of the pattern, not a grep option" 0 "$RC"
push_md README.md '^readme\n'
check "patterns are case-sensitive" 0 "$RC"
push_md prompts/a.md '  ^prompts/ \r\n'
gated "surrounding blanks and CRLF do not disarm a pattern"
push_md README.md '[\n'
gated "an invalid pattern gates every push"
says "and the file is named" "$OUT" "pre-push-gated-paths holds a pattern grep rejects"
push_md README.md '[\n^prompts/\n'
gated "a valid pattern after an invalid one does not reopen the exit"

# Two files in one push, and a file leaving the gated directory.
push_two() { # <desc> <git command…> — commits what the command stages and pushes it
    git reset -q --hard origin/main && printf '^prompts/\n' > "$GATED"
    local desc=$1; shift
    "$@" && git -c core.hooksPath="$TMP/none" commit -qm "docs: $desc"
    OUT=$(git -c core.hooksPath="$HOOKS" push origin main 2>&1); RC=$?
    gated "$desc"
}
edit_both() { printf 'x\n' >> README.md; printf 'x\n' >> prompts/a.md; git add README.md prompts/a.md; }
push_two "a gated file beside an ungated one gates the push" edit_both
push_two "a gated file renamed out of its path gates the push" git mv prompts/a.md a.md
push_two "a gated file deleted gates the push" git rm -q prompts/a.md

git reset -q --hard origin/main
rm -rf "$GATED" && mkdir "$GATED"
printf 'change\n' >> README.md && git add README.md && git -c core.hooksPath="$TMP/none" commit -qm "docs: unreadable"
OUT=$(git -c core.hooksPath="$HOOKS" push origin main 2>&1); RC=$?
gated "an unreadable gated-paths file gates every push"
says "and says so" "$OUT" "cannot read"
rm -rf "$GATED" && ln -s missing "$GATED"
[ -n "$(git log origin/main..HEAD --format=%h)" ] || bad "setup: the dangling-link push has a commit to push"
OUT=$(git -c core.hooksPath="$HOOKS" push origin main 2>&1); RC=$?
gated "a dangling gated-paths link gates every push"

# The marker's third word says how Tiers 2-3 were proven. No word is a proof the gate ran, and
# "deferred" is judged by destination elsewhere; any other word is one no gate writes.
echo "pre-push: the marker's proof word"
rm -f "$GATED"
printf '^README\\.md$\n' > "$GATED"
printf '%s %s\n' "$(date +%s)" "$(git rev-parse HEAD)" > .git/validation-passed
OUT=$(git -c core.hooksPath="$HOOKS" push origin main 2>&1); RC=$?
check "a fresh marker with no proof word admits the push" 0 "$RC"
says "  …through the marker gate" "$OUT" "Validation marker OK"
printf 'change\n' >> README.md && git add README.md && git -c core.hooksPath="$TMP/none" commit -qm "docs: proof word"
printf '%s %s proven-somehow\n' "$(date +%s)" "$(git rev-parse HEAD)" > .git/validation-passed
OUT=$(git -c core.hooksPath="$HOOKS" push origin main 2>&1); RC=$?
check "a marker ending in a word no gate writes is refused" 1 "$RC"
says "and names the word" "$OUT" "ends in 'proven-somehow', a word no gate writes"
# The marker covers HEAD: a push of another commit is refused though HEAD's marker is fresh.
printf 'other\n' >> README.md && git add README.md && git -c core.hooksPath="$TMP/none" commit -qm "docs: other"
printf '%s %s\n' "$(date +%s)" "$(git rev-parse HEAD)" > .git/validation-passed
OUT=$(git -c core.hooksPath="$HOOKS" push origin HEAD~1:refs/heads/main 2>&1); RC=$?
check "a marker for HEAD does not carry a push of another commit" 1 "$RC"
says "and names both commits" "$OUT" "but the marker covers"
rm -f .git/validation-passed "$GATED"

# The inline gate (a repo without scripts/ci/pre-push-validate.sh) never compiles by default
# (ChefFamille, 2026-12-11): a Rust push to feature/* or claude/* leaves clippy to that branch's
# CI, a push anywhere else is refused, and only REMOTE_TRIGGER_LOCAL=1 runs clippy here. A stub
# cargo stands in for the toolchain and notes every clippy call, so no case compiles anything.
echo "pre-push: inline clippy gate"
git init -q --bare "$TMP/inline-remote.git"
mkdir -p "$TMP/inline/.build/validation" "$TMP/inline/src" "$TMP/cargo-stub" && cd "$TMP/inline" || exit 1
git init -q . && git config user.name "Ada Human" && git config user.email ada@example.com
git remote add origin "$TMP/inline-remote.git"
printf '[package]\nname = "demo"\nversion = "0.1.0"\n' > Cargo.toml
printf '#!/bin/bash\nexit 0\n' > .build/validation/validate.sh
printf 'pub fn one() -> u32 {\n    1\n}\n' > src/lib.rs
printf '.build/\n' > .gitignore
git add -A && git -c core.hooksPath="$TMP/none" commit -qm "chore: seed"
git -c core.hooksPath="$TMP/none" push -q origin main 2>/dev/null
cat > "$TMP/cargo-stub/cargo" <<EOF
#!/bin/bash
case "\$1" in
    --version) echo "cargo 1.99.0 (stub)" ;;
    clippy) echo clippy >> "$TMP/cargo-stub/calls" ;;
esac
exit 0
EOF
chmod +x "$TMP/cargo-stub/cargo"
inline_push() { # <destination branch> [env assignment] — commits one Rust change and pushes it
    rm -f "$TMP/cargo-stub/calls"
    git reset -q --hard origin/main
    printf '// change %s\n' "$RANDOM" >> src/lib.rs
    git add src/lib.rs && git -c core.hooksPath="$TMP/none" commit -qm "fix: change"
    OUT=$(env PATH="$TMP/cargo-stub:$PATH" ${2:-} git -c core.hooksPath="$HOOKS" push origin "HEAD:refs/heads/$1" 2>&1); RC=$?
}
clippy_ran() { [ -s "$TMP/cargo-stub/calls" ]; }
inline_push main
check "a Rust push to main with no proof is refused" 1 "$RC"
says "and says what passes it" "$OUT" "Push to a feature/* or claude/* branch"
clippy_ran && bad "the refusal ran clippy" || ok "the refusal compiles nothing"
inline_push feature/work
check "a Rust push to a feature/* branch goes through" 0 "$RC"
says "with clippy left to its CI" "$OUT" "clippy deferred to the CI of refs/heads/feature/work"
clippy_ran && bad "the deferral ran clippy" || ok "the deferral compiles nothing"
inline_push claude/work
check "and to a claude/* branch" 0 "$RC"
inline_push main REMOTE_TRIGGER_LOCAL=1
check "REMOTE_TRIGGER_LOCAL=1 runs clippy here instead" 0 "$RC"
clippy_ran && ok "and clippy ran" || bad "REMOTE_TRIGGER_LOCAL=1 did not run clippy"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
