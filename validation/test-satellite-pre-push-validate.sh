#!/bin/bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Copyright (c) 2026 dravr.ai
# ABOUTME: Tests satellite-pre-push-validate.sh by making every tier fire on a throwaway cargo crate
# ABOUTME: Also proves hooks/pre-push admits the marker it writes only for the destinations it covers; no network

set -u

HERE=$(cd "$(dirname "$0")" && pwd)
GATE="$HERE/satellite-pre-push-validate.sh"
HOOK="$HERE/../hooks/pre-push"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0

ok()   { PASS=$((PASS+1)); echo "  ✅ $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  ❌ $1"; }
check(){ # <desc> <expected-status> <actual-status>
    [ "$2" = "$3" ] && ok "$1" || bad "$1 (expected exit $2, got $3)"
}
says() { # <desc> <text> <fixed-string>
    printf '%s' "$2" | grep -qF -- "$3" && ok "$1" || bad "$1 — output lacks '$3': $(printf '%s' "$2" | tail -5)"
}

# Hermetic git: no global or system config, one identity for every commit.
unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_DIR
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$TMP/gitconfig"
printf '[init]\n\tdefaultBranch = main\n[commit]\n\tgpgsign = false\n[user]\n\tname = Ada Human\n\temail = ada@example.com\n' > "$GIT_CONFIG_GLOBAL"
export CARGO_TARGET_DIR="$TMP/target" CARGO_INCREMENTAL=0
unset SATELLITE_FEATURES PROJECT_ROOT
# The gate compiles in a cloud session and reads no proof there, so the suite starts outside one
# wherever it runs; the cloud cases set these themselves.
unset CLAUDE_CODE_REMOTE CLAUDE_CODE_REMOTE_SESSION_ID

# --- a satellite-shaped crate: pinned toolchain, one feature, three tests ---
REPO="$TMP/sat"
mkdir -p "$REPO/src" "$REPO/tests" "$REPO/scripts/ci"
cd "$REPO" || exit 1
git init -q .
# The fleet pin itself, so the fixture builds with what every satellite builds with.
cp "$HERE/../cargo/rust-toolchain.toml" rust-toolchain.toml
cat > Cargo.toml <<'EOF'
[package]
name = "fixture"
version = "0.1.0"
edition = "2021"
publish = false

[features]
default = []
extra = []
EOF
cat > src/lib.rs <<'EOF'
// ABOUTME: Fixture library for the satellite pre-push gate test
// ABOUTME: Two plain functions and one behind the extra feature

/// Adds two numbers.
#[must_use]
pub const fn add(left: u32, right: u32) -> u32 {
    left + right
}

/// Doubles a number, only with the extra feature.
#[cfg(feature = "extra")]
#[must_use]
pub const fn double(value: u32) -> u32 {
    value * 2
}
EOF
cat > tests/add_test.rs <<'EOF'
// ABOUTME: Tests for the fixture library
// ABOUTME: Two always-on tests and one that needs the extra feature

#[test]
fn adds_small_numbers() {
    assert_eq!(fixture::add(2, 3), 5);
}

#[test]
fn adds_zero() {
    assert_eq!(fixture::add(7, 0), 7);
}

#[cfg(feature = "extra")]
#[test]
fn doubles() {
    assert_eq!(fixture::double(21), 42);
}
EOF
# The wrapper every satellite carries, pointing at this checkout's gate instead of .build.
cat > scripts/ci/pre-push-validate.sh <<EOF
#!/bin/bash
cd "\$(git rev-parse --show-toplevel)" || exit 1
exec bash "$GATE" "\$@"
EOF
chmod +x scripts/ci/pre-push-validate.sh
git add -A && git commit -qm "fixture" || { echo "setup failed"; exit 1; }

MARKER="$REPO/.git/validation-passed"
# The compile cases ask for the local compile explicitly: without a proof the gate refuses.
gate()  { OUT=$(REMOTE_TRIGGER_LOCAL=1 bash scripts/ci/pre-push-validate.sh 2>&1); ST=$?; }
# The gate as a push runs it: no proof means no compile.
proofgate() { OUT=$(bash scripts/ci/pre-push-validate.sh 2>&1); ST=$?; }
hook()  { HOUT=$(bash "$HOOK" < /dev/null 2>&1); HST=$?; }
reset() { git checkout -q -- . && git clean -qfd; }

echo "satellite pre-push gate"

# 1. a clean crate passes every tier and writes "<unix time> <HEAD sha>"
gate
check "passes a clean crate" 0 "$ST"
says "runs the architectural tier" "$OUT" "Tier 0: architectural validation"
says "defaults to --all-features, so the feature-gated test runs" "$OUT" "Tests OK: 3 passed"
read -r M_TIME M_SHA < "$MARKER" 2>/dev/null || { M_TIME=""; M_SHA=""; }
[ "$M_SHA" = "$(git rev-parse HEAD)" ] && ok "marker names HEAD" || bad "marker names '$M_SHA', HEAD is $(git rev-parse HEAD)"
NOW=$(date +%s)
[ -n "$M_TIME" ] && [ $((NOW - M_TIME)) -ge 0 ] && [ $((NOW - M_TIME)) -lt 600 ] \
    && ok "marker time is now" || bad "marker time '$M_TIME' is not now ($NOW)"

# 2. hooks/pre-push reads that marker and admits the push
hook
check "pre-push admits the fresh marker" 0 "$HST"
says "pre-push took the marker branch" "$HOUT" "Validation marker OK"

# 3. SATELLITE_FEATURES reaches clippy and the tests
OUT=$(REMOTE_TRIGGER_LOCAL=1 SATELLITE_FEATURES="--no-default-features" bash scripts/ci/pre-push-validate.sh 2>&1); ST=$?
check "passes with the repo's own features" 0 "$ST"
says "the feature-gated test is left out without the feature" "$OUT" "Tests OK: 2 passed"
OUT=$(REMOTE_TRIGGER_LOCAL=1 SATELLITE_FEATURES="--features extra" bash scripts/ci/pre-push-validate.sh 2>&1); ST=$?
says "the feature-gated test runs with --features extra" "$OUT" "Tests OK: 3 passed"

# 4. a commit after validation is not covered by the marker
git commit -q --allow-empty -m "later"
hook
check "pre-push refuses a marker for an earlier commit" 1 "$HST"
says "and says why" "$HOUT" "marker is for a different commit"

# 5. a clippy warning blocks, and removes the marker an earlier run left
gate; [ -f "$MARKER" ] || bad "setup: no marker before the clippy case"
printf '\n/// Returns one.\n#[must_use]\npub const fn one() -> u32 {\n    return 1;\n}\n' >> src/lib.rs
gate
check "refuses a clippy warning" 1 "$ST"
says "names the clippy tier" "$OUT" "BLOCKED: clippy failed."
[ -f "$MARKER" ] && bad "a stale marker survived a failed run" || ok "a failed run leaves no marker"
reset

# 6. rustc warnings are denied too, through build.warnings
printf '\n/// Unused binding.\npub fn unused() {\n    let value = 1;\n}\n' >> src/lib.rs
gate
check "refuses a rustc warning" 1 "$ST"
says "through build.warnings" "$OUT" "build.warnings"
reset

# 7. unformatted code blocks
printf '\npub const fn  spaced ( ) -> u32 { 1 }\n' >> src/lib.rs
gate
check "refuses unformatted code" 1 "$ST"
says "names the fmt tier" "$OUT" "BLOCKED: code is not formatted."
reset

# 8. a failing test blocks
sed -i.orig 's/add(2, 3), 5/add(2, 3), 6/' tests/add_test.rs && rm -f tests/add_test.rs.orig
gate
check "refuses a failing test" 1 "$ST"
says "names the test tier" "$OUT" "BLOCKED: tests failed."
[ -f "$MARKER" ] && bad "a failing test left a marker" || ok "no marker after a failing test"
reset

# 9. a workspace with no test at all verified nothing, so it blocks
rm tests/add_test.rs
gate
check "refuses a run where no test ran" 1 "$ST"
says "says nothing was verified" "$OUT" "no test run"
reset

# 10. the architectural tier runs before any build
touch src/lib.rs.bak
gate
check "refuses what validate.sh refuses" 1 "$ST"
says "names the architectural tier" "$OUT" "BLOCKED: architectural validation failed."
reset

# 11. a cargo older than 1.97 would ignore build.warnings, so it is refused
mkdir -p "$TMP/oldcargo"
printf '#!/bin/sh\necho "cargo 1.96.0 (fixture)"\n' > "$TMP/oldcargo/cargo" && chmod +x "$TMP/oldcargo/cargo"
OUT=$(PATH="$TMP/oldcargo:$PATH" bash scripts/ci/pre-push-validate.sh 2>&1); ST=$?
check "refuses cargo 1.96" 1 "$ST"
says "names build.warnings" "$OUT" "predates build.warnings"

# 12. a cloud CLEAN recorded for exactly HEAD's tree stands in for clippy and the tests
printf '\n/// Returns one.\n#[must_use]\npub const fn one() -> u32 {\n    return 1;\n}\n' >> src/lib.rs
git commit -qam "a clippy warning the cloud is said to have passed"
VERDICT_FILE="$REPO/.git/remote-verdict"
printf 'verdict=CLEAN\nscope=satellite-gate\nfeatures=--all-features\ntree=%s\n' "$(git rev-parse 'HEAD^{tree}')" > "$VERDICT_FILE"
gate
check "a cloud CLEAN for HEAD's tree skips the compile tiers" 0 "$ST"
says "and says so" "$OUT" "Tiers 2-3: covered by the cloud"
hook
check "pre-push admits the marker it then writes" 0 "$HST"
OUT=$(CLAUDE_CODE_REMOTE_SESSION_ID=cse_fixture bash scripts/ci/pre-push-validate.sh 2>&1); ST=$?
check "a cloud session compiles even where a record covers HEAD's tree" 1 "$ST"
says "and clippy refuses the warning" "$OUT" "BLOCKED: clippy failed."

# 13. the record covers that tree only: an edit, another scope or another tree compiles again
printf '\n// an edit after the run\n' >> src/lib.rs
gate
check "a working tree that differs from HEAD compiles" 1 "$ST"
says "and clippy refuses the warning" "$OUT" "BLOCKED: clippy failed."
git checkout -q -- src/lib.rs
printf 'verdict=CLEAN\nscope=clippy\nfeatures=--all-features\ntree=%s\n' "$(git rev-parse 'HEAD^{tree}')" > "$VERDICT_FILE"
gate
check "a narrower scope does not stand in for the gate" 1 "$ST"
says "and clippy refuses the warning" "$OUT" "BLOCKED: clippy failed."
printf 'verdict=CLEAN\nscope=satellite-gate\nfeatures=--features extra\ntree=%s\n' "$(git rev-parse 'HEAD^{tree}')" > "$VERDICT_FILE"
gate
check "a CLEAN built under other features compiles" 1 "$ST"
says "and clippy runs" "$OUT" "BLOCKED: clippy failed."
git commit -q --allow-empty -m "an empty commit keeps the tree"
printf 'verdict=CLEAN\nscope=satellite-gate\nfeatures=--all-features\ntree=%s\n' "$(git rev-parse 'HEAD~2^{tree}')" > "$VERDICT_FILE"
gate
check "a record for another tree compiles" 1 "$ST"
says "and clippy refuses the warning" "$OUT" "BLOCKED: clippy failed."
rm -f "$VERDICT_FILE"
git reset -q --hard HEAD~2

# 14. record pins a CLEAN only for this checkout's patch, once the full gate was sent with it
VERDICT="$HERE/remote-verdict.sh"
sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -c1-64; else shasum -a 256 | cut -c1-64; fi; }
# with no command it prints every command, called by a relative path from below its checkout's root
OUT=$(cd "$HERE" && bash ./remote-verdict.sh 2>&1); ST=$?
check "usage exits 2" 2 "$ST"
says "usage lists the check command" "$OUT" "remote-verdict.sh check <scope>"
git update-ref refs/remotes/origin/main HEAD
printf '\n// a change the cloud built\n' >> src/lib.rs
printf '// ABOUTME: an untracked file the cloud built\n// ABOUTME: it reaches the patch as a creation\n' > src/extra.rs
PATCH_SHA=$(bash "$VERDICT" patch HEAD | sha256_of)
OUT=$(bash "$VERDICT" record "$PATCH_SHA" satellite-gate 2>&1); ST=$?
check "record refuses a patch the full gate was never sent with" 2 "$ST"
says "and says so" "$OUT" "no run of scope 'satellite-gate' was sent with this patch"
bash "$VERDICT" sent "$PATCH_SHA" "cargo clippy --all-targets"
OUT=$(bash "$VERDICT" record "$PATCH_SHA" satellite-gate 2>&1); ST=$?
check "record refuses a patch sent only with a narrower command" 2 "$ST"
says "and says so" "$OUT" "no run of scope 'satellite-gate' was sent with this patch"
bash "$VERDICT" sent "$PATCH_SHA" satellite-gate
OUT=$(bash "$VERDICT" record "0000000000000000000000000000000000000000000000000000000000000000" satellite-gate 2>&1); ST=$?
check "record refuses another run's patch sha" 2 "$ST"
says "and says so" "$OUT" "is not this checkout's"
[ -f "$VERDICT_FILE" ] && bad "a refused record wrote a verdict" || ok "a refused record writes no verdict"
OUT=$(bash "$VERDICT" record "$PATCH_SHA" satellite-gate 2>&1); ST=$?
check "record accepts this checkout's sent patch" 0 "$ST"
[ -z "$(git diff --cached --name-only)" ] && ok "record leaves the index's staged set as it was" \
    || bad "record staged $(git diff --cached --name-only | tr '\n' ' ')"
case "$(git status --porcelain -- src/extra.rs)" in
    "?? "*) ok "an untracked file stays untracked" ;;
    *) bad "record changed src/extra.rs's status to '$(git status --porcelain -- src/extra.rs)'" ;;
esac
OUT=$(bash "$VERDICT" check satellite-gate 2>&1); ST=$?
check "the change is not covered while it is uncommitted" 1 "$ST"
git add -A && git commit -qm "the change the cloud built"
OUT=$(bash "$VERDICT" check satellite-gate 2>&1); ST=$?
check "committing exactly that change is covered" 0 "$ST"
says "and says so" "$OUT" "covers HEAD's tree"
sed -i.orig 's/^verdict=CLEAN$/verdict=FINDINGS/' "$VERDICT_FILE" && rm -f "$VERDICT_FILE.orig"
OUT=$(bash "$VERDICT" check satellite-gate 2>&1); ST=$?
check "a recorded verdict other than CLEAN covers nothing" 1 "$ST"
says "and says so" "$OUT" "recorded verdict is 'FINDINGS', not CLEAN"
rm -f "$VERDICT_FILE" "$REPO/.git/remote-verdict-sent"
git reset -q --hard HEAD~1
git update-ref -d refs/remotes/origin/main

# 15. a record typed outside the wrapper pins the wrapper's features, so the gate matches it
cp scripts/ci/pre-push-validate.sh "$TMP/wrapper.orig"
cat > scripts/ci/pre-push-validate.sh <<EOF
#!/bin/bash
cd "\$(git rev-parse --show-toplevel)" || exit 1
SATELLITE_FEATURES="--features extra" exec bash "$GATE" "\$@"
EOF
git commit -qam "the wrapper sets its features"
git update-ref refs/remotes/origin/main HEAD
printf '\n// a change the cloud built under extra\n' >> src/lib.rs
PATCH_SHA=$(bash "$VERDICT" patch HEAD | sha256_of)
bash "$VERDICT" sent "$PATCH_SHA" satellite-gate
OUT=$(bash "$VERDICT" record "$PATCH_SHA" satellite-gate 2>&1); ST=$?
check "record outside the wrapper accepts the sent patch" 0 "$ST"
FEAT=$(sed -n 's/^features=//p' "$VERDICT_FILE")
[ "$FEAT" = "--features extra" ] && ok "it pins the wrapper's features" \
    || bad "it pins the wrapper's features — recorded '$FEAT'"
git commit -qam "the change the cloud built under extra"
OUT=$(SATELLITE_FEATURES="--features extra" bash "$VERDICT" check satellite-gate 2>&1); ST=$?
check "the gate's own check, under the wrapper's features, is covered" 0 "$ST"
OUT=$(SATELLITE_FEATURES="--all-features" bash "$VERDICT" check satellite-gate 2>&1); ST=$?
check "an explicit SATELLITE_FEATURES still wins over the wrapper" 1 "$ST"
rm -f "$VERDICT_FILE" "$REPO/.git/remote-verdict-sent"
git reset -q --hard HEAD~2
cp "$TMP/wrapper.orig" scripts/ci/pre-push-validate.sh
git update-ref -d refs/remotes/origin/main

# 16. without a proof the gate refuses instead of compiling, on main and on a detached HEAD
printf '\n/// Returns one.\n#[must_use]\npub const fn one() -> u32 {\n    return 1;\n}\n' >> src/lib.rs
git commit -qam "a clippy warning nothing has proven"
proofgate
check "no proof on main refuses the push" 1 "$ST"
says "and names the cloud remedy" "$OUT" "remote-verdict.sh record <PATCH_SHA> satellite-gate"
says "and the branch-CI remedy" "$OUT" "push this commit to a feature/* or claude/* branch"
printf '%s' "$OUT" | grep -qF "Tier 2: cargo clippy" && bad "the refusing gate compiled" || ok "the refusing gate compiles nothing"
[ -f "$MARKER" ] && bad "a refused gate left a marker" || ok "a refused gate leaves no marker"
printf 'garbage\ntree=%s\n' "$(git rev-parse 'HEAD^{tree}')" > "$VERDICT_FILE"
proofgate
check "a malformed cloud record proves nothing" 1 "$ST"
says "and the refusal says why" "$OUT" "recorded verdict is '', not CLEAN"
rm -f "$VERDICT_FILE"
git checkout -q --detach
proofgate
check "a detached HEAD is never deferred" 1 "$ST"
git checkout -q main

# 17. on a feature/* or claude/* branch the gate defers, and the hook admits only those destinations
push_hook() { # <destination ref>: the hook as git runs it for one ref
    HOUT=$(printf 'refs/heads/x %s %s 0000000000000000000000000000000000000000\n' "$(git rev-parse HEAD)" "$1" | bash "$HOOK" 2>&1); HST=$?
}
git checkout -q -b claude/try
proofgate
check "a claude/* branch defers clippy and the tests" 0 "$ST"
says "and says to whom" "$OUT" "deferred to claude/try's CI"
printf '%s' "$OUT" | grep -qF "Tier 2: cargo clippy" && bad "the deferring gate compiled" || ok "the deferring gate compiles nothing"
read -r _ _ M_PROOF < "$MARKER" 2>/dev/null || M_PROOF=""
[ "$M_PROOF" = deferred ] && ok "the marker says deferred" || bad "the marker says '$M_PROOF', not deferred"
push_hook refs/heads/claude/try
check "pre-push admits a deferred marker for a claude/* destination" 0 "$HST"
push_hook refs/heads/feature/land
check "and for a feature/* destination" 0 "$HST"
push_hook refs/heads/main
check "pre-push refuses a deferred marker pushed to main" 1 "$HST"
says "and says why" "$HOUT" "left clippy and the tests to branch CI"
push_hook refs/tags/v1.0.0
check "and pushed as a tag" 1 "$HST"
hook
check "and when run by hand, with no destination" 1 "$HST"
git checkout -q main
git branch -q -D claude/try

# 18. green branch CI on a commit with HEAD's tree stands in, read through the shared proof
mkdir -p "$TMP/ghbin"
cat > "$TMP/ghbin/gh" <<'STUB'
#!/bin/bash
# a canned GitHub: the one push run of ci.yml for the branch tip, and its jobs
[ -z "${STUB_DOWN:-}" ] || { echo "HTTP 502: Bad Gateway" >&2; exit 1; }
case "$2" in
    */actions/runs\?head_sha=*) printf '{"workflow_runs":[{"id":7,"event":"push","status":"completed","head_sha":"%s","path":".github/workflows/ci.yml","created_at":"2026-01-01T00:00:00Z","head_commit":{"tree_id":"%s"}}]}\n' "$STUB_SHA" "$STUB_TREE" ;;
    */actions/runs/7/jobs*) printf '{"total_count":2,"jobs":[{"name":"clippy","status":"completed","conclusion":"%s","steps":[{"name":"Run clippy","status":"completed","conclusion":"%s"}]},{"name":"test","status":"completed","conclusion":"success","steps":[{"name":"Run tests","status":"completed","conclusion":"success"}]}]}\n' "$STUB_CLIPPY" "$STUB_CLIPPY" ;;
    *) echo "unexpected endpoint $2" >&2; exit 1 ;;
esac
STUB
chmod +x "$TMP/ghbin/gh"
printf 'gate\tci.yml\tclippy\tRun clippy\ngate\tci.yml\ttest\tRun tests\n' > scripts/ci/branch-ci-proof.tiers
git add scripts/ci/branch-ci-proof.tiers && git commit -qm "the repo names what its CI proves"
git update-ref refs/remotes/origin/feature/done HEAD
branchgate() { OUT=$(STUB_DOWN="${2:-}" PATH="$TMP/ghbin:$PATH" BRANCH_CI_PROOF_REPO=o/r STUB_SHA="$(git rev-parse HEAD)" STUB_TREE="$(git rev-parse 'HEAD^{tree}')" STUB_CLIPPY="$1" bash scripts/ci/pre-push-validate.sh 2>&1); ST=$?; }
branchgate success
check "green branch CI on HEAD's tree stands in for the compile" 0 "$ST"
says "and says so" "$OUT" "Tiers 2-3: covered by branch CI"
read -r _ _ M_PROOF < "$MARKER" 2>/dev/null || M_PROOF=""
[ -z "$M_PROOF" ] && ok "a proven marker is not deferred" || bad "a proven marker says '$M_PROOF'"
push_hook refs/heads/main
check "pre-push admits that marker for main" 0 "$HST"
CLAUDE_CODE_REMOTE=true branchgate success
check "a cloud session compiles even where branch CI is green on HEAD's tree" 1 "$ST"
says "and clippy refuses the warning that CI is said to have passed" "$OUT" "BLOCKED: clippy failed."
branchgate failure
check "red branch CI proves nothing, so main refuses" 1 "$ST"
says "and the refusal carries the proof's reason" "$OUT" "concluded failure"
branchgate success down
check "a GitHub API error proves nothing, so main refuses" 1 "$ST"
says "and the refusal names the error" "$OUT" "GitHub API error"
printf '%s' "$OUT" | grep -qF "Tier 2: cargo clippy" && bad "the API error led to a compile" || ok "an API error compiles nothing"
git update-ref -d refs/remotes/origin/feature/done
git reset -q --hard HEAD~2

# 19. a cloud session, named by either variable, compiles with no proof: on a detached HEAD, and on
# a feature/* branch ahead of the deferral, so its verdict never comes from a tier that did not run
cloudgate() { OUT=$(env "$1" bash scripts/ci/pre-push-validate.sh 2>&1); ST=$?; }
full_marker() { # <desc>: the marker names HEAD and carries no third word
    local sha="" proof=""
    read -r _ sha proof < "$MARKER" 2>/dev/null || true
    [ "$sha" = "$(git rev-parse HEAD)" ] && [ -z "$proof" ] && ok "$1" || bad "$1 (marker: '$sha' '$proof')"
}
git checkout -q --detach
cloudgate CLAUDE_CODE_REMOTE=true
check "a cloud session on a detached HEAD passes a clean crate" 0 "$ST"
says "having run clippy" "$OUT" "Clippy OK"
says "and the tests" "$OUT" "Tests OK: 3 passed"
full_marker "its marker names HEAD and is not deferred"
git checkout -q -b feature/cloud
cloudgate CLAUDE_CODE_REMOTE_SESSION_ID=cse_fixture
check "a cloud session on a feature/* branch passes a clean crate" 0 "$ST"
says "having run clippy" "$OUT" "Clippy OK"
says "and the tests" "$OUT" "Tests OK: 3 passed"
full_marker "its marker names HEAD and is not deferred"
# The change under test is uncommitted there, as a cloud run applies it.
sed -i.orig 's/add(2, 3), 5/add(2, 3), 6/' tests/add_test.rs && rm -f tests/add_test.rs.orig
cloudgate CLAUDE_CODE_REMOTE=true
check "a cloud session on a feature/* branch refuses a failing test" 1 "$ST"
says "names the test tier" "$OUT" "BLOCKED: tests failed."
[ -f "$MARKER" ] && bad "a failing cloud session left a marker" || ok "a failing cloud session leaves no marker"
reset
cloudgate CLAUDE_CODE_REMOTE=false
check "CLAUDE_CODE_REMOTE=false is no cloud session, so the branch defers" 0 "$ST"
says "and says to whom" "$OUT" "deferred to feature/cloud's CI"
git checkout -q main
git branch -q -D feature/cloud

echo ""
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
