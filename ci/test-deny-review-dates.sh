#!/bin/bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Copyright (c) 2026 dravr.ai
# ABOUTME: Tests deny-review-dates.sh against fixture deny.toml files: dated, undated, overdue, shared blocks
# ABOUTME: No network; run from test.yml and locally

set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
GATE="$HERE/deny-review-dates.sh"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fail=0

expect() { # expect <0|1> <name> <today> <fixture>  — and, for 1, a substring of the output
  local want=$1 name=$2 today=$3 file=$4 grep_for=${5:-}
  set +e; out=$(bash "$GATE" "$file" "$today" 2>&1); got=$?; set -e
  if [ "$got" != "$want" ] || { [ -n "$grep_for" ] && ! grep -qF -- "$grep_for" <<<"$out"; }; then
    echo "FAIL $name: exit $got (want $want)"; echo "$out" | sed 's/^/    /'; fail=1
  else echo "ok   $name"; fi
}

cat > "$T/none.toml" <<'TOML'
[advisories]
version = 2
ignore = []
TOML
expect 0 "no ignores pass" 2026-12-03 "$T/none.toml" "0 advisory ignore"

cat > "$T/dated.toml" <<'TOML'
[advisories]
ignore = [
    # RUSTSEC-2026-0001: reason. A comment naming RUSTSEC-2026-9999 is not an entry.
    # Next Review: 2026-12-20
    "RUSTSEC-2026-0001",
    # quick-xml, two IDs under one block
    # Next Review: 2026-12-24
    "RUSTSEC-2026-0002",
    { id = "RUSTSEC-2026-0003", reason = "same block" },
]

[bans]
deny = []
TOML
expect 0 "dated entries before their date" 2026-12-03 "$T/dated.toml" "3 advisory ignore"
expect 1 "the earliest date passes first" 2026-12-21 "$T/dated.toml" "RUSTSEC-2026-0001 was due for review on 2026-12-20"
expect 0 "the review day itself still passes" 2026-12-20 "$T/dated.toml"

cat > "$T/undated.toml" <<'TOML'
[advisories]
ignore = [
    # Next Review: 2026-12-20
    "RUSTSEC-2026-0001",
    # a new block with no date of its own
    "RUSTSEC-2026-0004",
]
TOML
expect 1 "a block without a date fails, the previous date does not carry" 2026-12-03 "$T/undated.toml" "RUSTSEC-2026-0004 has no"

cat > "$T/elsewhere.toml" <<'TOML'
[advisories]
ignore = []

[bans]
# RUSTSEC-2026-0005 named outside the ignore list is not an entry
skip = []
TOML
expect 0 "an ID outside the ignore list is not an entry" 2026-12-03 "$T/elsewhere.toml" "0 advisory ignore"

exit $fail
