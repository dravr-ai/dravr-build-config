#!/bin/bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Copyright (c) 2026 dravr.ai
# ABOUTME: Fails when a cargo-deny advisory ignore has no Next Review date or its date has passed
# ABOUTME: An ignore is a reviewed exception; this makes the review happen instead of the silence lasting
#
# Usage: deny-review-dates.sh <deny.toml> [today as YYYY-MM-DD]
#
# Each entry of [advisories] ignore sits under a comment block that ends with
#   # Next Review: YYYY-MM-DD
# Entries listed back to back share the block above them. A new comment block
# starts a new date. Exit 1 names every entry with no date or a passed one.

set -euo pipefail

CONFIG=${1:?usage: deny-review-dates.sh <deny.toml> [today]}
TODAY=${2:-$(date -u +%F)}
[ -f "$CONFIG" ] || { echo "❌ $CONFIG not found"; exit 1; }

awk -v today="$TODAY" -v cfg="$CONFIG" '
  /^\[/ { in_adv = ($0 ~ /^\[advisories\][[:space:]]*$/); in_ignore = 0; next }
  in_adv && /^[[:space:]]*ignore[[:space:]]*=[[:space:]]*\[/ { in_ignore = 1; date = ""; prev_entry = 0 }
  !in_ignore { next }
  /^[[:space:]]*#/ {
    if (prev_entry) { date = ""; prev_entry = 0 }
    if (match($0, /Next Review:[[:space:]]*[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]/)) {
      date = substr($0, RSTART, RLENGTH); sub(/Next Review:[[:space:]]*/, "", date)
    }
  }
  {
    line = $0; sub(/#.*/, "", line)
    while (match(line, /(RUSTSEC|GHSA)-[0-9A-Za-z-]+/)) {
      id = substr(line, RSTART, RLENGTH); line = substr(line, RSTART + RLENGTH)
      prev_entry = 1; n++
      if (date == "") { printf "❌ %s: %s has no \"# Next Review: YYYY-MM-DD\" above it\n", cfg, id; bad++ }
      else if (date < today) { printf "❌ %s: %s was due for review on %s (today %s): re-read the advisory, then fix it or move the date\n", cfg, id, date, today; bad++ }
    }
  }
  /\]/ && in_ignore && $0 !~ /^[[:space:]]*#/ { line2 = $0; sub(/#.*/, "", line2); if (line2 ~ /\]/) in_ignore = 0 }
  END {
    if (bad) exit 1
    printf "✅ %s: %d advisory ignore(s), each with a review date not yet passed\n", cfg, n + 0
  }
' "$CONFIG"
