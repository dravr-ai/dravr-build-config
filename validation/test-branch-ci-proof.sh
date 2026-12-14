#!/usr/bin/env bash
# ABOUTME: Fixture test for branch-ci-proof.sh — a stub gh (or curl) on PATH serves canned answers,
# ABOUTME: and each case asserts a tier is proven only by a completed push or dispatch run of HEAD's tree whose covering steps passed
#
# SPDX-License-Identifier: MIT OR Apache-2.0
# Copyright (c) 2026 dravr.ai
#
# The pre-push gate skips a compile tier on `check` exiting 0, so a proof that passes
# wrongly drops that tier from the gate with nobody having run it on those bytes. Every
# rule that keeps a run, a job or a step out of the proof has a case here, and so does
# every way the lookup itself can fail.
set -euo pipefail
# Actions sets GITHUB_REPOSITORY, which the script prefers to origin: every case names its
# repository itself, and the origin case must read origin wherever this runs.
unset GITHUB_REPOSITORY

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UNDER_TEST="${UNDER_TEST:-$SCRIPT_DIR/branch-ci-proof.sh}"

ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT
FIX="$ROOT/fixtures"
mkdir -p "$FIX" "$ROOT/bin"

# The table every case reads: dravr-platform's, the richest one (several jobs per tier, a matrix).
export BRANCH_CI_PROOF_TIERS="$ROOT/tiers"
cat >"$BRANCH_CI_PROOF_TIERS" <<'TIERS'
# tier	workflow	job	step
1e	ci-backend.yml	Clippy Linting (full workspace)	Lint with Clippy (Zero Tolerance + Cognitive Complexity)
1f	ci-backend.yml	Feature Profile Check (no-default-features)	Check no-default-features
4	frontend-tests.yml	Shared Package Tests	Type check shared packages
4	frontend-tests.yml	Shared Package Tests	Lint shared packages
4	frontend-tests.yml	Shared Package Tests	Test shared packages
5	frontend-tests.yml	Frontend Test Suite	Lint code
5	frontend-tests.yml	Frontend Test Suite	Type check
5	frontend-tests.yml	Frontend Test Suite	Run tests
5	frontend-tests.yml	Playwright E2E Tests (1/3)	Run Playwright E2E tests
5	frontend-tests.yml	Playwright E2E Tests (2/3)	Run Playwright E2E tests
5	frontend-tests.yml	Playwright E2E Tests (3/3)	Run Playwright E2E tests
6	server-e2e.yml	SDK Test Suite	Build SDK bridge
6	server-e2e.yml	SDK Test Suite	Run SDK unit tests
TIERS

failures=0
pass() { echo "  ✅ $1"; }
fail() { echo "  ❌ $1"; failures=$((failures + 1)); }

# The stub answers the two endpoints the script calls from files in $FIX. $FIX/fail names
# an endpoint key that answers HTTP 500, $FIX/ratelimit makes every call a rate-limit
# refusal, $FIX/sleep holds every answer that many seconds, $FIX/calls counts the calls.
cat >"$ROOT/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
[ "$1" = api ] || { echo "stub gh: unexpected $*" >&2; exit 1; }
url="$2"
echo "$url" >>"$FIX/calls"
case "$url" in
  */actions/runs\?head_sha=*) sha="${url#*head_sha=}"; sha="${sha%%&*}"; key="runs-$sha" ;;
  */actions/runs/*/jobs\?*) id="${url#*/actions/runs/}"; id="${id%%/*}"; key="jobs-$id" ;;
  *) echo "stub gh: unknown endpoint $url" >&2; exit 1 ;;
esac
if [ -f "$FIX/sleep" ]; then sleep "$(cat "$FIX/sleep")"; fi
if [ -f "$FIX/ratelimit" ]; then echo "gh: API rate limit exceeded for installation (HTTP 403)" >&2; exit 1; fi
if [ -f "$FIX/fail" ] && grep -qx "$key" "$FIX/fail"; then echo "gh: Server Error (HTTP 500)" >&2; exit 1; fi
if [ -f "$FIX/$key.json" ]; then cat "$FIX/$key.json"; else echo '{"total_count":0,"workflow_runs":[],"jobs":[]}'; fi
STUB
chmod +x "$ROOT/bin/gh"

# curl takes the same files: the script calls https://api.github.com/<endpoint>.
cat >"$ROOT/bin/curl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
url="${*: -1}"
exec "$(dirname "$0")/gh" api "${url#https://api.github.com/}"
STUB
chmod +x "$ROOT/bin/curl"

# A repo whose branch is pushed to a bare origin, so refs/remotes/origin/feature/work
# holds HEAD's tree, the way a pushed branch does.
make_repo() {
  local dir origin
  origin="$(mktemp -d "$ROOT/origin-XXXXXX")"
  git -C "$origin" init -q --bare
  dir="$(mktemp -d "$ROOT/case-XXXXXX")"
  git -C "$dir" init -q -b feature/work
  git -C "$dir" config user.email test@example.com
  git -C "$dir" config user.name test
  git -C "$dir" config commit.gpgsign false
  printf 'work\n' >"$dir/work.txt"
  git -C "$dir" add -A
  git -C "$dir" commit -qm work
  git -C "$dir" remote add origin "$origin"
  # push.negotiate (set globally on some machines) fails against a local bare repo.
  git -C "$dir" -c push.negotiate=false push -q origin feature/work
  printf '%s\n' "$dir"
}

reset_fixtures() { rm -rf "$FIX"; mkdir -p "$FIX"; }

runs() { # $1 = sha, then each run as id:status:tree[:event[:workflow]]
  local sha="$1" items=() id status tree event wf
  shift
  for r in "$@"; do
    IFS=: read -r id status tree event wf <<<"$r"
    items+=("{\"id\":$id,\"event\":\"${event:-push}\",\"status\":\"$status\",\"head_sha\":\"$sha\",\"created_at\":\"2026-11-25T00:00:${id: -2}Z\",\"path\":\".github/workflows/${wf:-ci-backend.yml}\",\"head_commit\":{\"tree_id\":\"$tree\"}}")
  done
  local IFS=,
  printf '{"total_count":%d,"workflow_runs":[%s]}\n' "$#" "${items[*]}" >"$FIX/runs-$sha.json"
}

jobs() { # $1 = run id, then name=conclusion, each optionally followed by |step=conclusion entries
  local id="$1" items=() pair job name concl status steps step rest
  shift
  for pair in "$@"; do
    job="${pair%%|*}"; name="${job%=*}"; concl="${job##*=}"; steps=()
    if [ "$job" != "$pair" ]; then
      IFS='|' read -ra rest <<<"${pair#*|}"
      for step in "${rest[@]}"; do steps+=("{\"name\":\"${step%=*}\",\"conclusion\":\"${step##*=}\"}"); done
    fi
    status=completed
    if [ "$concl" = in_progress ]; then status=in_progress; concl=null; else concl="\"$concl\""; fi
    local IFS=,
    items+=("{\"name\":\"$name\",\"status\":\"$status\",\"conclusion\":$concl,\"steps\":[${steps[*]}]}")
    unset IFS
  done
  local IFS=,
  printf '{"total_count":%d,"jobs":[%s]}\n' "$#" "${items[*]}" >"$FIX/jobs-$id.json"
}

CLIPPY="Clippy Linting (full workspace)"
LINT="Lint with Clippy (Zero Tolerance + Cognitive Complexity)"

# Runs the script in $dir with the stubs first on PATH; sets OUT and CODE.
check() { # $1 = dir, then the script's arguments
  local dir="$1"
  shift
  CODE=0
  OUT="$(cd "$dir" && PATH="$ROOT/bin:$PATH" FIX="$FIX" BRANCH_CI_PROOF_REPO=o/r "$UNDER_TEST" "$@" 2>&1)" || CODE=$?
}

expect() { # $1 = label, $2 = expected exit, $3 = literal the output must carry
  if [ "$CODE" != "$2" ]; then fail "$1 (exit $CODE, expected $2: $OUT)"
  elif [[ "$OUT" != *"$3"* ]]; then fail "$1 (output '$OUT' is missing: $3)"
  else pass "$1"; fi
}

echo "branch-ci-proof.sh"

dir="$(make_repo)"
SHA="$(git -C "$dir" rev-parse HEAD)"
TREE="$(git -C "$dir" rev-parse 'HEAD^{tree}')"
OTHER_TREE=0000000000000000000000000000000000000001

echo "  case 1: a completed push run of HEAD's tree passed the covering job and step"
reset_fixtures
runs "$SHA" "101:completed:$TREE"
jobs 101 "$CLIPPY=success|$LINT=success"
check "$dir" check 1e
expect "the tier is proven and the line names sha, ref, run and job" 0 \
  "proven by branch CI: ${SHA:0:12} (origin/feature/work) run 101, ci-backend.yml › $CLIPPY"

echo "  case 2: the covering job failed"
reset_fixtures
runs "$SHA" "102:completed:$TREE"
jobs 102 "$CLIPPY=failure|$LINT=failure"
check "$dir" check 1e
expect "a failed job proves nothing" 1 "no proof: run 102: job '$CLIPPY' concluded failure"

echo "  case 2b: a failed run of the same tree refuses a green one"
reset_fixtures
runs "$SHA" "110:completed:$TREE" "111:completed:$TREE"
jobs 110 "$CLIPPY=success|$LINT=success"
jobs 111 "$CLIPPY=failure|$LINT=failure"
check "$dir" check 1e
expect "any failure of a covering job on this tree vetoes the proof" 1 "run 111: job '$CLIPPY' concluded failure"

echo "  case 2c: a later covering job failed in a run whose first requirement proves nothing"
reset_fixtures
runs "$SHA" "112:completed:$TREE:push:frontend-tests.yml" "113:completed:$TREE:push:frontend-tests.yml"
jobs 112 "Frontend Test Suite=success|Lint code=skipped|Type check=success|Run tests=success" \
  "Playwright E2E Tests (1/3)=success|Run Playwright E2E tests=success" \
  "Playwright E2E Tests (2/3)=failure|Run Playwright E2E tests=failure" \
  "Playwright E2E Tests (3/3)=success|Run Playwright E2E tests=success"
jobs 113 "Frontend Test Suite=success|Lint code=success|Type check=success|Run tests=success" \
  "Playwright E2E Tests (1/3)=success|Run Playwright E2E tests=success" \
  "Playwright E2E Tests (2/3)=success|Run Playwright E2E tests=success" \
  "Playwright E2E Tests (3/3)=success|Run Playwright E2E tests=success"
check "$dir" check 5
expect "a failed covering job vetoes whatever order the requirements are judged in" 1 \
  "run 112: job 'Playwright E2E Tests (2/3)' concluded failure"

echo "  case 3: the covering job was skipped"
reset_fixtures
runs "$SHA" "103:completed:$TREE"
jobs 103 "Feature Profile Check (no-default-features)=skipped"
check "$dir" check 1f
expect "a skipped job proves nothing" 1 "job 'Feature Profile Check (no-default-features)' concluded skipped"

echo "  case 3b: the job passed but its work step was skipped"
reset_fixtures
runs "$SHA" "104:completed:$TREE"
jobs 104 "$CLIPPY=success|Detect file changes=success|$LINT=skipped"
check "$dir" check 1e
expect "a job green over a skipped work step proves nothing" 1 "step '$CLIPPY › $LINT' is skipped"

echo "  case 3c: the covering job is absent from the run"
reset_fixtures
runs "$SHA" "105:completed:$TREE"
jobs 105 "Fast Gate (fmt + architecture + secrets + surfaces)=success"
check "$dir" check 1e
expect "an absent job proves nothing" 1 "job '$CLIPPY' is absent"

echo "  case 4: the run is still in progress"
reset_fixtures
runs "$SHA" "106:in_progress:$TREE"
check "$dir" check 1e
expect "an incomplete run proves nothing" 1 "run 106 (ci-backend.yml, ${SHA:0:12}) is in_progress"
if grep -q 'jobs' "$FIX/calls"; then fail "an incomplete run's jobs were read"; else pass "an incomplete run's jobs are never read"; fi

echo "  case 4b: a completed run whose covering job is still running"
reset_fixtures
runs "$SHA" "107:completed:$TREE"
jobs 107 "$CLIPPY=in_progress"
check "$dir" check 1e
expect "a running job proves nothing" 1 "job '$CLIPPY' is in_progress"

echo "  case 5: the API says the run tested another tree"
reset_fixtures
runs "$SHA" "108:completed:$OTHER_TREE"
jobs 108 "$CLIPPY=success|$LINT=success"
check "$dir" check 1e
expect "a run for another tree proves nothing" 1 "run 108 is for tree ${OTHER_TREE:0:12}, not HEAD's ${TREE:0:12}"

echo "  case 5b: HEAD moved after the push"
reset_fixtures
runs "$SHA" "109:completed:$TREE"
jobs 109 "$CLIPPY=success|$LINT=success"
moved="$(make_repo)"
printf 'edit after the push\n' >>"$moved/work.txt"
git -C "$moved" commit -qam "edit after the push"
check "$moved" check 1e
expect "no ref holds the new tree, so nothing is asked" 1 "no proof: no origin/* ref has HEAD's tree"
if [ -s "$FIX/calls" ]; then fail "GitHub was asked about a tree no candidate holds"; else pass "no API call without a candidate"; fi

echo "  case 5c: a named commit with another tree is refused before GitHub is asked"
reset_fixtures
CODE=0
OUT="$(cd "$moved" && PATH="$ROOT/bin:$PATH" FIX="$FIX" BRANCH_CI_PROOF_REPO=o/r BRANCH_CI_PROOF_SHA="$(git -C "$moved" rev-parse HEAD~1)" "$UNDER_TEST" check 1e 2>&1)" || CODE=$?
expect "BRANCH_CI_PROOF_SHA must hold HEAD's tree" 1 "has tree $(git -C "$moved" rev-parse 'HEAD~1^{tree}' | cut -c1-12), not HEAD's"

echo "  case 5d: a named commit with HEAD's tree is a candidate without any ref"
reset_fixtures
named="$(mktemp -d "$ROOT/named-XXXXXX")"
git -C "$named" init -q -b feature/work
git -C "$named" config user.email test@example.com
git -C "$named" config user.name test
printf 'work\n' >"$named/work.txt"
git -C "$named" add -A
git -C "$named" commit -qm work
NAMED_SHA="$(git -C "$named" rev-parse HEAD)"
git -C "$named" commit -q --amend -m "same tree, another commit"
runs "$NAMED_SHA" "112:completed:$TREE"
jobs 112 "$CLIPPY=success|$LINT=success"
CODE=0
OUT="$(cd "$named" && PATH="$ROOT/bin:$PATH" FIX="$FIX" BRANCH_CI_PROOF_REPO=o/r BRANCH_CI_PROOF_SHA="$NAMED_SHA" "$UNDER_TEST" check 1e 2>&1)" || CODE=$?
expect "the named commit's green run proves HEAD's identical tree" 0 "proven by branch CI: ${NAMED_SHA:0:12} (BRANCH_CI_PROOF_SHA) run 112"

echo "  case 5e: an uncommitted edit does not change the tree judged"
reset_fixtures
runs "$SHA" "113:completed:$TREE"
jobs 113 "$CLIPPY=success|$LINT=success"
printf 'uncommitted\n' >>"$dir/work.txt"
check "$dir" check 1e
expect "the proof is for HEAD's committed tree" 0 "proven by branch CI"
git -C "$dir" checkout -q -- work.txt

echo "  case 6: no remote ref and no named commit"
reset_fixtures
lonely="$(mktemp -d "$ROOT/lonely-XXXXXX")"
git -C "$lonely" init -q
git -C "$lonely" config user.email test@example.com
git -C "$lonely" config user.name test
printf 'x\n' >"$lonely/x"
git -C "$lonely" add -A
git -C "$lonely" commit -qm x
check "$lonely" check 5
expect "no candidate ref proves nothing" 1 "no proof: no origin/* ref has HEAD's tree"

echo "  case 6b: the candidate has no run of the tier's workflow"
reset_fixtures
runs "$SHA" "114:completed:$TREE:push:frontend-tests.yml"
check "$dir" check 1e
expect "a run of another workflow proves nothing" 1 "ci-backend.yml has no push or dispatch run for ${SHA:0:12}"

echo "  case 6c: a pull_request run is never a proof"
reset_fixtures
runs "$SHA" "115:completed:$TREE:pull_request"
jobs 115 "$CLIPPY=success|$LINT=success"
check "$dir" check 1e
expect "a pull_request run (a merge commit's tree) is ignored" 1 "ci-backend.yml has no push or dispatch run"

echo "  case 6d: a workflow_dispatch run of the commit is a proof (private-ci.sh runs CI that way)"
reset_fixtures
runs "$SHA" "116:completed:$TREE:workflow_dispatch"
jobs 116 "$CLIPPY=success|$LINT=success"
check "$dir" check 1e
expect "a dispatch run of HEAD's tree proves the tier" 0 "proven by branch CI"

echo "  case 6e: a job GitHub never started (no minutes) vetoes nothing"
reset_fixtures
runs "$SHA" "117:completed:$TREE:push" "118:completed:$TREE:workflow_dispatch"
printf '{"total_count":2,"jobs":[{"name":"%s","status":"completed","conclusion":"failure","runner_id":0,"steps":[]},{"name":"%s","status":"completed","conclusion":"failure","runner_id":0,"steps":[]}]}\n' \
  "${CLIPPY%%|*}" "${LINT%%|*}" >"$FIX/jobs-117.json"
jobs 118 "$CLIPPY=success|$LINT=success"
check "$dir" check 1e
expect "an unstarted push run beside a green dispatch run leaves the proof" 0 "proven by branch CI"
printf '{"total_count":1,"jobs":[{"name":"%s","status":"completed","conclusion":"failure","runner_id":7,"steps":[{"name":"Set up job","conclusion":"success"}]}]}\n' \
  "${CLIPPY%%|*}" >"$FIX/jobs-117.json"
check "$dir" check 1e
expect "a job that ran and failed still vetoes" 1 "concluded failure"

echo "  case 7: the API answers an error"
reset_fixtures
echo "runs-$SHA" >"$FIX/fail"
check "$dir" check 1e
expect "an API error proves nothing" 1 "no proof: GitHub API error (gh exit 1): gh: Server Error (HTTP 500)"

echo "  case 7b: the jobs call fails after the run list answered"
reset_fixtures
runs "$SHA" "116:completed:$TREE"
jobs 116 "$CLIPPY=success|$LINT=success"
echo "jobs-116" >"$FIX/fail"
check "$dir" check 1e
expect "a failed job lookup proves nothing" 1 "no proof: GitHub API error"

echo "  case 7c: rate limited"
reset_fixtures
touch "$FIX/ratelimit"
check "$dir" check 1e
expect "a rate limit proves nothing and says so" 1 "no proof: GitHub API rate limit reached"

echo "  case 7d: an answer that is not JSON"
reset_fixtures
printf 'gateway timeout page\n' >"$FIX/runs-$SHA.json"
check "$dir" check 1e
expect "an unparsable answer proves nothing" 1 "is not a JSON object"

echo "  case 7e: the API does not answer within the budget"
reset_fixtures
echo 30 >"$FIX/sleep"
start="$(date +%s)"
CODE=0
OUT="$(cd "$dir" && PATH="$ROOT/bin:$PATH" FIX="$FIX" BRANCH_CI_PROOF_REPO=o/r BRANCH_CI_PROOF_BUDGET=2 "$UNDER_TEST" check 1e 2>&1)" || CODE=$?
elapsed=$(( $(date +%s) - start ))
expect "a hung API proves nothing" 1 "did not answer within the 2s lookup budget"
if [ "$elapsed" -le 5 ]; then pass "the lookup gave up in ${elapsed}s"; else fail "the lookup took ${elapsed}s on a 2s budget"; fi

echo "  case 7f: one gate run shares one cache and one lookup budget across tiers"
reset_fixtures
runs "$SHA" "117:completed:$TREE"
jobs 117 "$CLIPPY=success|$LINT=success" "Feature Profile Check (no-default-features)=success|Check no-default-features=success"
cache="$(mktemp -d "$ROOT/cache-XXXXXX")"
CODE=0
for tier in 1e 1f; do
  OUT="$(cd "$dir" && PATH="$ROOT/bin:$PATH" FIX="$FIX" BRANCH_CI_PROOF_REPO=o/r BRANCH_CI_PROOF_CACHE="$cache" "$UNDER_TEST" check "$tier" 2>&1)" || CODE=$?
done
expect "the second tier is proven from the same run" 0 "proven by branch CI: ${SHA:0:12} (origin/feature/work) run 117, ci-backend.yml › Feature Profile Check"
calls="$(wc -l <"$FIX/calls" | tr -d ' ')"
if [ "$calls" = 2 ]; then pass "two tiers cost two API calls"; else fail "two tiers cost $calls API calls, expected 2"; fi
reset_fixtures
echo "runs-$SHA" >"$FIX/fail"
cache="$(mktemp -d "$ROOT/cache-XXXXXX")"
for tier in 1e 1f 4; do
  CODE=0
  OUT="$(cd "$dir" && PATH="$ROOT/bin:$PATH" FIX="$FIX" BRANCH_CI_PROOF_REPO=o/r BRANCH_CI_PROOF_CACHE="$cache" "$UNDER_TEST" check "$tier" 2>&1)" || CODE=$?
done
expect "a cached failure still refuses the later tiers" 1 "no proof: GitHub API error"
calls="$(wc -l <"$FIX/calls" | tr -d ' ')"
if [ "$calls" = 1 ]; then pass "a failed lookup is not retried by every tier"; else fail "a failed lookup was asked $calls times"; fi

echo "  case 7g: the curl client, when gh is absent"
reset_fixtures
runs "$SHA" "118:completed:$TREE:push:server-e2e.yml"
jobs 118 "SDK Test Suite=success|Build SDK bridge=success|Run SDK unit tests=success"
CODE=0
OUT="$(cd "$dir" && PATH="$ROOT/bin:$PATH" FIX="$FIX" BRANCH_CI_PROOF_REPO=o/r BRANCH_CI_PROOF_CLIENT=curl "$UNDER_TEST" check 6 2>&1)" || CODE=$?
expect "curl reads the same answers" 0 "proven by branch CI: ${SHA:0:12} (origin/feature/work) run 118, server-e2e.yml › SDK Test Suite"
reset_fixtures
touch "$FIX/ratelimit"
CODE=0
OUT="$(cd "$dir" && PATH="$ROOT/bin:$PATH" FIX="$FIX" BRANCH_CI_PROOF_REPO=o/r BRANCH_CI_PROOF_CLIENT=curl "$UNDER_TEST" check 6 2>&1)" || CODE=$?
expect "curl's rate limit proves nothing" 1 "rate limit"

echo "  case 7h: a tier with several jobs needs every one"
reset_fixtures
runs "$SHA" "119:completed:$TREE:push:frontend-tests.yml"
jobs 119 "Frontend Test Suite=success|Lint code=success|Type check=success|Run tests=success" \
  "Playwright E2E Tests (1/3)=success|Run Playwright E2E tests=success" \
  "Playwright E2E Tests (2/3)=success|Run Playwright E2E tests=success" \
  "Playwright E2E Tests (3/3)=cancelled"
check "$dir" check 5
expect "Tier 5 is not proven while one Playwright shard is not green" 1 "job 'Playwright E2E Tests (3/3)' concluded cancelled"

echo "  case 8: a tier no CI job covers"
reset_fixtures
check "$dir" check 1o
expect "an uncovered tier is never proven" 1 "names no valid requirement for tier 1o"
if [ -s "$FIX/calls" ]; then fail "an uncovered tier asked GitHub"; else pass "an uncovered tier asks nothing"; fi
check "$dir" frobnicate
expect "a bad subcommand is a usage error" 2 "check <tier>"

echo "  case 9: the table is the repository's, and a broken one proves nothing"
reset_fixtures
printf '1e\tci-backend.yml\tClippy Linting (full workspace)\n' >"$ROOT/short.tiers"
OUT="$(cd "$dir" && PATH="$ROOT/bin:$PATH" FIX="$FIX" BRANCH_CI_PROOF_REPO=o/r BRANCH_CI_PROOF_TIERS="$ROOT/short.tiers" "$UNDER_TEST" check 1e 2>&1)" || CODE=$?
CODE=${CODE:-0}; expect "a row without a step proves nothing" 1 "names no valid requirement for tier 1e"; unset CODE
printf '1e\ta.yml\tJ\tS\n1e\tb.yml\tK\tT\n' >"$ROOT/split.tiers"
OUT="$(cd "$dir" && PATH="$ROOT/bin:$PATH" FIX="$FIX" BRANCH_CI_PROOF_REPO=o/r BRANCH_CI_PROOF_TIERS="$ROOT/split.tiers" "$UNDER_TEST" check 1e 2>&1)" || CODE=$?
CODE=${CODE:-0}; expect "a tier split across two workflows proves nothing" 1 "names no valid requirement for tier 1e"; unset CODE
OUT="$(cd "$dir" && PATH="$ROOT/bin:$PATH" FIX="$FIX" BRANCH_CI_PROOF_REPO=o/r BRANCH_CI_PROOF_TIERS="$ROOT/absent.tiers" "$UNDER_TEST" check 1e 2>&1)" || CODE=$?
CODE=${CODE:-0}; expect "a repository without a table has nothing to prove" 1 "(covered: none)"; unset CODE
if [ -s "$FIX/calls" ]; then fail "a broken table asked GitHub"; else pass "a broken table asks nothing"; fi
OUT="$(cd "$dir" && PATH="$ROOT/bin:$PATH" FIX="$FIX" "$UNDER_TEST" check 1e 2>&1)" || CODE=$?
CODE=${CODE:-0}; expect "an origin that is not on GitHub names no repository" 1 "origin is not a GitHub repository"; unset CODE
if [ -s "$FIX/calls" ]; then fail "a non-GitHub origin asked GitHub"; else pass "a non-GitHub origin asks nothing"; fi
git -C "$dir" remote set-url origin https://github.com/acme/widget.git
runs "$SHA" "130:completed:$TREE:push:ci-backend.yml"
jobs 130 "$CLIPPY=success|$LINT=success"
OUT="$(cd "$dir" && PATH="$ROOT/bin:$PATH" FIX="$FIX" "$UNDER_TEST" check 1e 2>&1)" || CODE=$?
CODE=${CODE:-0}; expect "the repository comes from origin when nothing names it" 0 "run 130"; unset CODE
if grep -q 'repos/acme/widget/actions' "$FIX/calls" 2>/dev/null; then pass "the API was asked about origin's repository"; else fail "the API was not asked about acme/widget"; fi

echo "  case 10: branch-ci-proof-table.sh holds a repository's table to its workflows"
TABLE="$SCRIPT_DIR/branch-ci-proof-table.sh"
trepo="$ROOT/table-repo"
mkdir -p "$trepo/.github/workflows" "$trepo/scripts/ci"
git -C "$trepo" init -q
cat >"$trepo/.github/workflows/ci.yml" <<'YML'
name: CI
on: push
jobs:
  clippy:
    name: clippy
    runs-on: ubuntu-latest
    steps:
      - name: Run clippy
        run: cargo clippy
  shards:
    name: "shard ${{ matrix.name }}"
    strategy:
      matrix:
        include:
          - name: a
          - name: b
          - name: c
    runs-on: ubuntu-latest
    steps:
      - name: Run shard
        run: true
YML
table() { printf "$1" >"$trepo/scripts/ci/branch-ci-proof.tiers"; CODE=0; OUT="$(bash "$TABLE" "$trepo" 2>&1)" || CODE=$?; }
table 'gate\tci.yml\tclippy\tRun clippy\ngate\tci.yml\tshard a\tRun shard\ngate\tci.yml\tshard b\tRun shard\ngate\tci.yml\tshard c\tRun shard\n'
expect "a table naming real jobs and steps, every shard, passes" 0 "matches the workflow definitions"
table 'gate\tci.yml\tclippy\tRun clippy\ngate\tci.yml\tshard a\tRun shard\ngate\tci.yml\tshard b\tRun shard\n'
expect "a matrix named in part leaves a shard unproven, and fails" 1 "ci.yml › shard c is an entry of a matrix the table names others of, and the table leaves it out"
table 'gate\tci.yml\tclippy\tRun lint\n'
expect "a renamed step fails" 1 "the table names ci.yml › clippy › Run lint, the workflow does not"
table 'gate\tci.yml\tshard a\tRun shard\ngate\tci.yml\tclippy\tRun clippy\ngate\tci.yml\tshard c\tRun shard\ngate\tci.yml\tshard b\tRun shard\n'
expect "every shard named passes in any order" 0 "matches"
table 'x\tci.yml\tshard a\tRun shard\nx\tci.yml\tshard b\tRun shard\nx\tci.yml\tshard c\tRun shard\nx\tci.yml\tclippy\tRun clippy\n'
expect "the tier name is free" 0 "matches"
cat >"$trepo/.github/workflows/sat.yml" <<'YML'
name: CI
on: push
jobs:
  lint:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - run: |
          cargo clippy --workspace --all-targets
          echo done
  test:
    name: "Tests (${{ matrix.os }})"
    strategy:
      matrix:
        os: [ubuntu-latest, macos-latest]
    runs-on: ${{ matrix.os }}
    steps:
      - run: cargo test --workspace
YML
table 'gate\tsat.yml\tlint\tRun cargo clippy --workspace --all-targets\ngate\tsat.yml\tTests (ubuntu-latest)\tRun cargo test --workspace\n'
expect "an unnamed step is named as GitHub names it, a job by its key, a matrix axis expanded" 0 "matches"
table 'gate\tsat.yml\tlint\tRun actions/checkout@v4\ngate\tsat.yml\tTests (windows-latest)\tRun cargo test --workspace\n'
expect "a matrix value the axis does not hold fails" 1 "sat.yml › Tests (windows-latest) › Run cargo test --workspace, the workflow does not"
table 'gate\tsat.yml\tTests (ubuntu-latest)\tRun cargo test --workspace\ngate\tsat.yml\tTests (macos-latest)\tRun cargo test --workspace\n'
expect "both axis values named is a whole matrix" 0 "matches"
rm -f "$trepo/.github/workflows/sat.yml"
cat >"$trepo/.github/workflows/inc.yml" <<'YML'
name: CI
on: push
jobs:
  test:
    name: "Tests (${{ matrix.os }}${{ matrix.label }})"
    strategy:
      matrix:
        os: [ubuntu, macos]
        include:
          - os: ubuntu
            label: " full"
          - os: windows
            label: ""
    runs-on: ${{ matrix.os }}
    steps:
      - run: cargo test
YML
table 'gate\tinc.yml\tTests (ubuntu full)\tRun cargo test\n'
expect "an include entry merges into the combination it matches" 0 "matches"
table 'gate\tinc.yml\tTests (ubuntu)\tRun cargo test\n'
expect "the merged combination no longer exists under its bare name" 1 "the workflow does not"
table 'gate\tinc.yml\tTests (windows)\tRun cargo test\n'
expect "an include entry that extends no combination is a job of its own" 0 "matches"
rm -f "$trepo/.github/workflows/inc.yml"
rm -f "$trepo/scripts/ci/branch-ci-proof.tiers"; CODE=0; OUT="$(bash "$TABLE" "$trepo" 2>&1)" || CODE=$?
expect "a repository without a table has nothing to check" 0 "nothing to check"

echo ""
if [ "$failures" -ne 0 ]; then
  echo "❌ test-branch-ci-proof.sh: $failures case(s) failed"
  exit 1
fi
echo "✅ test-branch-ci-proof.sh: every case passed"
