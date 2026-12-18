#!/bin/sh
# Check the whole set of assignments and sources, independent of order.
set -eu
export LC_ALL=C
fail() { printf 'check failed: %s\n' "$1"; exit 1; }
actual=$(printf '%s\n' "${1:-}" | awk '{$1=$1} NF' | sort | cksum | awk '{print $1}')
[ "$actual" = "235883248" ] || fail "incorrect or missing report facts"
verify() {
  [ -f "$1" ] || fail "$1 is missing"
  actual=$(cksum < "$1" | awk '{print $1}')
  [ "$actual" = "$2" ] || fail "$1 was modified"
}
verify README.md 709227745
verify config/defaults.toml 1163274307
verify config/profiles/web-eu.toml 3935687885
verify config/profiles/web-hot.toml 1628794916
verify config/profiles/web.toml 1636691453
verify config/profiles/worker.toml 4259819524
verify deploy/eu.env 3613120845
verify deploy/us.env 1956175072
verify docs/CONFIGURATION.md 2748269290
echo "report ok"
