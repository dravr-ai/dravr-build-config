#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Copyright (c) 2026 dravr.ai
# ABOUTME: The one definition of when branch CI already proved a pre-push tier on HEAD's exact git tree
# ABOUTME: check <tier> exits 0 only when a commit with HEAD's tree passed the covering CI job and step on a push or dispatch run
#
# Usage:
#   branch-ci-proof.sh check <tier>            exit 0 when branch CI proved <tier> on HEAD's tree
#   branch-ci-proof.sh requirements [<tier>]   print the tier -> workflow | job | step table
#
# The table is the repository's own: scripts/ci/branch-ci-proof.tiers, one requirement per line,
# tab-separated "<tier> <workflow file> <job> <step>", every name as the API reports it (a matrix
# job carries its matrix value); blank lines and lines starting with # are ignored. A repository
# without the file has no tier branch CI can prove. dravr-platform and every satellite call this
# one copy from their .build checkout.
#
# Why this exists:
#   A landing re-ran the whole local gate five times on 2026-11-24 (about 12 minutes and a
#   Rust compile each) because main moved under every run, while the branch it came from was
#   green on every CI lane. Two commits with one tree id hold the same bytes, so a tier whose
#   work a CI job already did on those bytes has nothing left to find on the laptop.
#
# What counts as proof, for one tier:
#   - a candidate commit whose tree is HEAD's committed tree (`git rev-parse HEAD^{tree}`,
#     never the working state). Candidates are found locally: the tip of every
#     refs/remotes/origin/* ref with that tree, plus the shas BRANCH_CI_PROOF_SHA names
#     (space-separated), each checked against HEAD's tree here before GitHub is asked anything;
#   - a push or workflow_dispatch run of the tier's workflow file for that sha, completed,
#     whose head commit's tree is HEAD's tree (read back from the API too). Both build the
#     commit itself; a private repo whose Actions minutes are out runs CI only by dispatch
#     (private-ci.sh). A pull_request run tests a merge commit, so it never counts;
#   - in that run, every job the tier names concluded success, and every step the tier names
#     inside it concluded success. The step is what proves the work: clippy's job concludes
#     success having linted nothing on a push no Rust input touched, and on main it skips its
#     steps when a branch proved the tree (proven-on-branch.sh). A skipped job or step, an
#     absent one, or one still running proves nothing.
#   A covering job that failed or timed out in any run of HEAD's tree refuses the proof, even
#   when another run of the same tree passed it.
#
# The branch a run came from is not judged, unlike proven-on-branch.sh: that script skips
# whole lanes on main, and the fix/ and debug/ lanes run a smoke subset of some of them. The
# steps named here run the same command on every branch, so a step's success is the proof.
#
# Fail closed, always: no candidate, no network, an API error or rate limit, an answer that
# does not parse, a truncated job list, a budget spent: exit 1 with one line saying why, and
# the caller runs the tier itself. The lookup is bounded: the API calls share one budget,
# BRANCH_CI_PROOF_BUDGET seconds (default 6) of time spent waiting on GitHub, so a tier the
# gate compiles locally in between does not use it up. A caller that checks several tiers
# sets BRANCH_CI_PROOF_CACHE to a directory it owns, so the answers and the budget are read
# once per gate run; without it each call has its own.
#
# Exit status: 0 proven, 1 not proven (the line says why), 2 bad usage.

set -euo pipefail

BUDGET="${BRANCH_CI_PROOF_BUDGET:-6}"
MAX_CANDIDATES=5

usage() { sed -n '7,9p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }


ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "no proof: not inside a git checkout"; exit 1; }
cd "$ROOT"
TIERS_FILE="${BRANCH_CI_PROOF_TIERS:-$ROOT/scripts/ci/branch-ci-proof.tiers}"

# The table's rows, tab-separated "tier workflow job step", comments and blank lines dropped.
tier_rows() {
    [ -f "$TIERS_FILE" ] || return 0
    sed -e 's/\r$//' -e '/^[[:space:]]*#/d' -e '/^[[:space:]]*$/d' "$TIERS_FILE"
}
# Every tier the table names, in table order.
COVERED_TIERS="$(tier_rows | awk -F '\t' '!seen[$1]++ { printf "%s%s", sep, $1; sep = " " }')"

# tier -> workflow file, then one "job|step" line per requirement. A tier whose rows name
# two workflows, or a row without four fields, is a broken table: nothing is proven from it.
tier_requirements() {
    local rows
    rows="$(tier_rows | awk -F '\t' -v t="$1" '$1 == t')"
    [ -n "$rows" ] || return 1
    if awk -F '\t' 'NF != 4 || $2 == "" || $3 == "" || $4 == "" { bad = 1 } END { exit !bad }' <<<"$rows"; then
        return 1
    fi
    [ "$(awk -F '\t' '{ print $2 }' <<<"$rows" | sort -u | wc -l | tr -d ' ')" = 1 ] || return 1
    awk -F '\t' 'NR == 1 { print $2 } { print $3 "|" $4 }' <<<"$rows"
}

# owner/name of the repository origin points at, for the API.
origin_repo() {
    local url
    url="$(git remote get-url origin 2>/dev/null)" || return 1
    case "$url" in *github.com[:/]*) ;; *) return 1 ;; esac
    url="${url%.git}"
    url="${url#*github.com[:/]}"
    case "$url" in */*) printf '%s\n' "$url" ;; *) return 1 ;; esac
}
REPO="${BRANCH_CI_PROOF_REPO:-${GITHUB_REPOSITORY:-$(origin_repo || true)}}"

# ---------------------------------------------------------------------------
# Bounded API access
# ---------------------------------------------------------------------------
OWN_CACHE=""
if [ -n "${BRANCH_CI_PROOF_CACHE:-}" ]; then
    CACHE="$BRANCH_CI_PROOF_CACHE"
    mkdir -p "$CACHE"
else
    CACHE="$(mktemp -d)"
    OWN_CACHE="$CACHE"
fi
cleanup() { if [ -n "$OWN_CACHE" ]; then rm -rf "$OWN_CACHE"; fi; }
trap cleanup EXIT

# Seconds of the budget not yet spent waiting on the API.
remaining_budget() {
    local spent=0
    if [ -f "$CACHE/spent" ]; then spent="$(cat "$CACHE/spent")"; fi
    echo $(( BUDGET - spent ))
}

# Adds the seconds since $1 to the time spent waiting on the API.
charge_budget() {
    local started="$1" spent=0
    if [ -f "$CACHE/spent" ]; then spent="$(cat "$CACHE/spent")"; fi
    echo $(( spent + $(date +%s) - started )) >"$CACHE/spent"
}

# Runs "$@" for at most $1 seconds, portable to a macOS without coreutils' timeout.
# The watchdog's descriptors go to /dev/null so a command substitution never waits on it.
run_bounded() {
    local secs="$1" pid watchdog code=0
    shift
    "$@" &
    pid=$!
    ( sleep "$secs"; kill -TERM "$pid" 2>/dev/null ) >/dev/null 2>&1 </dev/null &
    watchdog=$!
    wait "$pid" || code=$?
    kill "$watchdog" 2>/dev/null || true
    wait "$watchdog" 2>/dev/null || true
    return "$code"
}

client() {
    if [ -n "${BRANCH_CI_PROOF_CLIENT:-}" ]; then echo "$BRANCH_CI_PROOF_CLIENT"
    elif command -v gh >/dev/null 2>&1; then echo gh
    else echo curl; fi
}

# api <endpoint> <cache-key>: the JSON body on stdout, or exit 1 with the reason on stdout.
# A failure is cached as well, so every later tier of the same gate run reports it at once.
api() {
    local endpoint="$1" key="$2" secs body err started code=0
    if [ -f "$CACHE/$key.json" ]; then cat "$CACHE/$key.json"; return 0; fi
    if [ -f "$CACHE/$key.err" ]; then cat "$CACHE/$key.err"; return 1; fi
    secs="$(remaining_budget)"
    if [ "$secs" -le 0 ]; then
        echo "the ${BUDGET}s lookup budget is spent" | tee "$CACHE/$key.err"
        return 1
    fi
    body="$CACHE/$key.body"
    err="$CACHE/$key.stderr"
    started="$(date +%s)"
    case "$(client)" in
        gh) run_bounded "$secs" gh api "$endpoint" >"$body" 2>"$err" || code=$? ;;
        curl) run_bounded "$secs" curl -fsS --max-time "$secs" -H 'Accept: application/vnd.github+json' \
                  "https://api.github.com/$endpoint" >"$body" 2>"$err" || code=$? ;;
        *) echo "unknown API client '$(client)'" >"$err"; code=1 ;;
    esac
    charge_budget "$started"
    if [ "$code" -ne 0 ]; then
        if grep -qi 'rate limit' "$err" "$body" 2>/dev/null; then
            echo "GitHub API rate limit reached" >"$CACHE/$key.err"
        elif [ "$code" -eq 143 ] || [ "$code" -eq 28 ]; then
            echo "the GitHub API did not answer within the ${BUDGET}s lookup budget" >"$CACHE/$key.err"
        else
            echo "GitHub API error ($(client) exit $code): $(head -c 200 "$err" | tr '\n' ' ')" >"$CACHE/$key.err"
        fi
        cat "$CACHE/$key.err"
        return 1
    fi
    if ! jq -e 'type == "object"' "$body" >/dev/null 2>&1; then
        echo "GitHub API answer for $key is not a JSON object" | tee "$CACHE/$key.err"
        return 1
    fi
    mv "$body" "$CACHE/$key.json"
    cat "$CACHE/$key.json"
}

# ---------------------------------------------------------------------------
# Candidates: commits holding HEAD's tree, found without asking GitHub
# ---------------------------------------------------------------------------
HEAD_TREE=""
CANDIDATES=""   # lines "sha ref"
REFUSED=""      # why a named sha was not a candidate

find_candidates() {
    HEAD_TREE="$(git rev-parse --verify --quiet 'HEAD^{tree}')" || return 1
    local sha tree ref named
    while read -r sha tree ref; do
        [ "$tree" = "$HEAD_TREE" ] || continue
        CANDIDATES="${CANDIDATES}${sha} ${ref#refs/remotes/}"$'\n'
    done < <(git for-each-ref --format='%(objectname) %(tree) %(refname)' refs/remotes/origin)
    for named in ${BRANCH_CI_PROOF_SHA:-}; do
        if ! sha="$(git rev-parse --verify --quiet "${named}^{commit}")"; then
            REFUSED="${REFUSED}BRANCH_CI_PROOF_SHA ${named} is not a commit here; "
            continue
        fi
        tree="$(git rev-parse "${sha}^{tree}")"
        if [ "$tree" != "$HEAD_TREE" ]; then
            REFUSED="${REFUSED}BRANCH_CI_PROOF_SHA ${named:0:12} has tree ${tree:0:12}, not HEAD's ${HEAD_TREE:0:12}; "
            continue
        fi
        CANDIDATES="${CANDIDATES}${sha} BRANCH_CI_PROOF_SHA"$'\n'
    done
    CANDIDATES="$(printf '%s' "$CANDIDATES" | awk 'NF && !seen[$1]++' | head -n "$MAX_CANDIDATES")"
}

# ---------------------------------------------------------------------------
# check <tier>
# ---------------------------------------------------------------------------
# Judges one run against the tier's requirements. Prints "ok" or the reason; returns 0
# when the run proves the tier, 2 when it vetoes it (a covering job failed), 1 otherwise.
judge_run() {
    local run="$1" jobs_json="$2" req job step state
    shift 2
    # Every covering job is judged for a veto before any is judged for proof: a run that
    # proves nothing at its first requirement still refuses the proof with a failed later job.
    # A job GitHub never started (no runner, no step: a private repo out of Actions minutes)
    # ran nothing, so it can veto nothing; it still proves nothing below.
    for req in "$@"; do
        job="${req%%|*}"
        state="$(jq -r --arg job "$job" '
            [.jobs[]? | select(.name == $job and .status == "completed")
             | select((.runner_id == 0 and ((.steps // []) | length) == 0) | not)
             | select(.conclusion == "failure" or .conclusion == "timed_out") | .conclusion]
            | .[0] // ""' <<<"$jobs_json")" || state=""
        if [ -n "$state" ]; then
            echo "run $run: job '$job' concluded $state"
            return 2
        fi
    done
    for req in "$@"; do
        job="${req%%|*}"; step="${req#*|}"
        state="$(jq -r --arg job "$job" '
            [.jobs[]? | select(.name == $job)] as $m
            | if ($m | length) == 0 then "absent"
              elif $m[0].status != "completed" then "running:" + ($m[0].status // "unknown")
              else "done:" + ($m[0].conclusion // "none") end' <<<"$jobs_json")" || state="unparsable"
        case "$state" in
            done:success) ;;
            absent)
                if [ "$(jq -r '(.total_count // 0) > (.jobs | length)' <<<"$jobs_json")" = true ]; then
                    echo "run $run: job '$job' is not in the first page of its job list"
                else
                    echo "run $run: job '$job' is absent"
                fi
                return 1 ;;
            running:*) echo "run $run: job '$job' is ${state#running:}"; return 1 ;;
            done:*) echo "run $run: job '$job' concluded ${state#done:}"; return 1 ;;
            *) echo "run $run: the job list does not parse"; return 1 ;;
        esac
        state="$(jq -r --arg job "$job" --arg step "$step" '
            [.jobs[] | select(.name == $job) | .steps[]? | select(.name == $step)] as $s
            | if ($s | length) == 0 then "absent" else ($s[0].conclusion // ($s[0].status // "unknown")) end' \
            <<<"$jobs_json")" || state="unparsable"
        if [ "$state" != success ]; then
            echo "run $run: step '$job › $step' is $state"
            return 1
        fi
    done
    echo ok
}

cmd_check() {
    local tier="${1:-}" spec workflow reqs=() sha ref runs_json run_lines id status tree jobs_json verdict code
    [ -n "$tier" ] || usage
    if ! spec="$(tier_requirements "$tier")"; then
        echo "no proof: ${TIERS_FILE#$ROOT/} names no valid requirement for tier $tier (covered: ${COVERED_TIERS:-none})"
        return 1
    fi
    if [ -z "$REPO" ]; then
        echo "no proof: origin is not a GitHub repository (set BRANCH_CI_PROOF_REPO)"
        return 1
    fi
    workflow="$(head -1 <<<"$spec")"
    mapfile -t reqs < <(tail -n +2 <<<"$spec")

    if ! find_candidates; then
        echo "no proof: git cannot read HEAD's tree"
        return 1
    fi
    if [ -z "$CANDIDATES" ]; then
        echo "no proof: no origin/* ref has HEAD's tree ${HEAD_TREE:0:12} (${REFUSED}push the branch, or name the commit in BRANCH_CI_PROOF_SHA)"
        return 1
    fi

    # failed: the lookup itself failed, which refuses the proof outright, since a run it did
    # not read could hold a failed covering job. reason: why the last run read proved nothing.
    local reason="" proof="" veto="" failed=""
    while read -r sha ref; do
        if ! runs_json="$(api "repos/${REPO}/actions/runs?head_sha=${sha}&per_page=100" "runs-$sha")"; then
            failed="$runs_json"
            break
        fi
        # The query's own filter is checked again, and the event here: a pull_request run (which
        # tests a merge commit's tree) or another sha must never get in.
        if ! run_lines="$(jq -r --arg sha "$sha" --arg wf ".github/workflows/$workflow" '
                [.workflow_runs[]?
                 | select((.event == "push" or .event == "workflow_dispatch") and .head_sha == $sha)
                 | select(((.path // "") | split("@")[0]) == $wf)]
                | sort_by(.created_at) | reverse | .[]
                | "\(.id) \(.status) \(.head_commit.tree_id // "none")"' <<<"$runs_json")"; then
            failed="the run list for ${sha:0:12} does not parse"
            break
        fi
        if [ -z "$run_lines" ]; then
            reason="${reason:-$workflow has no push or dispatch run for ${sha:0:12} ($ref)}"
            continue
        fi
        while read -r id status tree; do
            if [ "$tree" != "$HEAD_TREE" ]; then
                reason="run $id is for tree ${tree:0:12}, not HEAD's ${HEAD_TREE:0:12}"
                continue
            fi
            if [ "$status" != completed ]; then
                reason="run $id ($workflow, ${sha:0:12}) is $status"
                continue
            fi
            if ! jobs_json="$(api "repos/${REPO}/actions/runs/${id}/jobs?filter=latest&per_page=100" "jobs-$id")"; then
                failed="$jobs_json"
                break 2
            fi
            code=0
            verdict="$(judge_run "$id" "$jobs_json" "${reqs[@]}")" || code=$?
            case "$code" in
                0) [ -n "$proof" ] || proof="${sha:0:12} ($ref) run $id" ;;
                2) veto="$verdict" ;;
                *) reason="$verdict" ;;
            esac
        done <<<"$run_lines"
    done <<<"$CANDIDATES"

    if [ -n "$veto" ]; then
        echo "no proof: $veto"
        return 1
    fi
    if [ -n "$failed" ]; then
        echo "no proof: $failed"
        return 1
    fi
    if [ -n "$proof" ]; then
        local names
        names="$(printf '%s\n' "${reqs[@]}" | awk -F'|' '!seen[$1]++ { printf "%s%s", (n++ ? ", " : ""), $1 }')"
        echo "proven by branch CI: $proof, $workflow › $names"
        return 0
    fi
    echo "no proof: ${reason:-no run judged the tree of HEAD}"
    return 1
}

# ---------------------------------------------------------------------------
cmd_requirements() {
    local tier spec
    for tier in ${1:-$COVERED_TIERS}; do
        spec="$(tier_requirements "$tier")" || { echo "no CI job covers tier $tier" >&2; return 1; }
        tail -n +2 <<<"$spec" | sed "s/^/$tier	$(head -1 <<<"$spec")	/; s/|/	/"
    done
}

case "${1:-}" in
    check) shift; cmd_check "$@" ;;
    requirements) shift; cmd_requirements "$@" ;;
    *) usage ;;
esac
