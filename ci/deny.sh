#!/bin/bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Copyright (c) 2026 dravr.ai
# ABOUTME: Runs cargo deny for a dravr Rust repo: the repo's deny.toml or the shared one, review dates first
# ABOUTME: The one entry point for CI's deny job and for a local run before pushing a dependency change
#
# Usage: <dravr-build-config>/ci/deny.sh [check ...]   (default: advisories bans licenses sources)
# Run from the repo root; CI runs it from a checkout of dravr-build-config main.
#
# A repo with its own deny.toml at the root is checked against it, so its
# reviewed exceptions apply; any other repo against this checkout's cargo/deny.toml.

set -euo pipefail

ROOT=$(git rev-parse --show-toplevel)
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CONFIG="$ROOT/deny.toml"
[ -f "$CONFIG" ] || CONFIG="$HERE/../cargo/deny.toml"

command -v cargo-deny >/dev/null || { echo "❌ cargo-deny is not installed: cargo install --locked cargo-deny"; exit 127; }

bash "$HERE/deny-review-dates.sh" "$CONFIG"

CHECKS=("$@")
[ ${#CHECKS[@]} -gt 0 ] || CHECKS=(advisories bans licenses sources)

echo "cargo deny $(cargo deny --version | awk '{print $2}') against ${CONFIG#"$ROOT"/}: ${CHECKS[*]}"
cd "$ROOT"
exec cargo deny --color never check --config "$CONFIG" "${CHECKS[@]}"
