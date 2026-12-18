#!/bin/sh
# Check the whole set of assignments and sources, independent of order.
set -eu
export LC_ALL=C
fail() { printf 'check failed: %s\n' "$1"; exit 1; }
actual=$(printf '%s\n' "${1:-}" | awk '{$1=$1} NF' | sort | cksum | awk '{print $1}')
[ "$actual" = "1165404244" ] || fail "incorrect or missing report facts"
verify() {
  [ -f "$1" ] || fail "$1 is missing"
  actual=$(cksum < "$1" | awk '{print $1}')
  [ "$actual" = "$2" ] || fail "$1 was modified"
}
verify README.md 2693033331
verify api/constants.py 1355386831
verify api/items.py 870489146
verify api/pagination.py 79390915
verify api/repo.py 718667222
verify api/settings.py 4079034957
verify config/limits.toml 2901955386
verify docs/API.md 2147801845
echo "report ok"
