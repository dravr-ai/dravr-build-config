#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Copyright (c) 2026 dravr.ai
# ABOUTME: Checks a repo's scripts/ci/branch-ci-proof.tiers against its workflow files, both ways
# ABOUTME: Exit 0 when every row names a real job and step and no named matrix is left partly unnamed
#
# Usage: branch-ci-proof-table.sh [<repo root>]   (default: the current checkout)
#
# A parity check between two artefacts nothing at runtime joins: the requirement table and the
# workflow files the API names its jobs from. A renamed step would make every lookup fail closed,
# silently costing the local compile the proof exists to save. The other direction fails open: a
# suite split across matrix entries that the table names some of and not all (a fourth Playwright
# shard) would be proven with the unnamed entry red. So a matrix the table names two or more
# entries of is named whole; one entry named alone is a choice, not a split. A repo with no table
# passes: it has nothing branch CI can prove. Needs python3 with PyYAML.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${1:-$(git rev-parse --show-toplevel)}" && pwd)"
[ -f "$ROOT/scripts/ci/branch-ci-proof.tiers" ] || { echo "no scripts/ci/branch-ci-proof.tiers: nothing to check"; exit 0; }

rows="$(cd "$ROOT" && BRANCH_CI_PROOF_TIERS="$ROOT/scripts/ci/branch-ci-proof.tiers" bash "$HERE/branch-ci-proof.sh" requirements)"
missing="$(WORKFLOWS="$ROOT/.github/workflows" python3 -c '
import os, sys, yaml
missing = []
rows = [line.rstrip("\n").split("\t") for line in sys.stdin]
named = {(wf, job) for _, wf, job, _ in rows}
def step_name(step):
    # GitHub names an unnamed step "Run <first line of its script>", or "Run <action>" for a uses: step.
    if step.get("name"):
        return str(step["name"])
    if step.get("run"):
        return "Run " + str(step["run"]).strip().splitlines()[0].strip()
    return "Run " + str(step.get("uses", ""))
def matrix_entries(spec):
    # Every combination of the plain axes, then each include entry added on its own.
    matrix = (spec.get("strategy") or {}).get("matrix") or {}
    if not isinstance(matrix, dict):
        return [{}]
    axes = {k: v for k, v in matrix.items() if k not in ("include", "exclude") and isinstance(v, list)}
    combos = [{}]
    for key, values in axes.items():
        combos = [dict(c, **{key: v}) for c in combos for v in values]
    if not axes:
        combos = []
    # GitHub merges an include entry into every combination whose original axis values it does
    # not contradict, and adds it as a job of its own only when it extends none.
    originals = list(combos)
    for entry in matrix.get("include") or []:
        if not isinstance(entry, dict):
            continue
        matched = False
        for combo in originals:
            if all(combo.get(k) == v for k, v in entry.items() if k in axes):
                combo.update({k: v for k, v in entry.items() if k not in axes or combo.get(k) == v})
                matched = True
        if not matched:
            combos.append(dict(entry))
    return combos or [{}]
def expanded_jobs(wf):
    doc = yaml.safe_load(open(os.path.join(os.environ["WORKFLOWS"], wf)))
    for key, spec in (doc.get("jobs") or {}).items():
        entries = []
        for entry in matrix_entries(spec):
            def expand(text, entry=entry):
                text = str(text)
                for k, v in entry.items():
                    text = text.replace("${{ matrix.%s }}" % k, str(v))
                return text
            entries.append((expand(spec.get("name", key)), [expand(step_name(s)) for s in spec.get("steps", [])]))
        yield entries
for tier, wf, job, step in rows:
    if not any(name == job and step in steps for entries in expanded_jobs(wf) for name, steps in entries):
        missing.append(f"tier {tier}: the table names {wf} › {job} › {step}, the workflow does not")
for wf in sorted({wf for _, wf, _, _ in rows}):
    for entries in expanded_jobs(wf):
        names = [name for name, _ in entries]
        if sum((wf, name) in named for name in names) >= 2:
            for name in names:
                if (wf, name) not in named:
                    missing.append(f"{wf} › {name} is an entry of a matrix the table names others of, and the table leaves it out")
print("\n".join(missing))
' <<<"$rows")"
if [ -n "$missing" ]; then
    echo "branch-ci-proof.tiers and the workflow definitions disagree:"
    echo "$missing"
    exit 1
fi
echo "branch-ci-proof.tiers matches the workflow definitions"
