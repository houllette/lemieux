#!/bin/sh
# Check the whole set of assignments and sources, independent of order.
set -eu
export LC_ALL=C
fail() { printf 'check failed: %s\n' "$1"; exit 1; }
actual=$(printf '%s\n' "${1:-}" | awk '{$1=$1} NF' | sort | cksum | awk '{print $1}')
[ "$actual" = "413929499" ] || fail "incorrect or missing report facts"
verify() {
  [ -f "$1" ] || fail "$1 is missing"
  actual=$(cksum < "$1" | awk '{print $1}')
  [ "$actual" = "$2" ] || fail "$1 was modified"
}
verify README.md 2539943288
verify config/headers.json 1122762450
verify docs/API.md 1688650490
verify middleware/__init__.py 105354330
verify middleware/buckets.py 1978070354
verify middleware/ratelimit.py 3881637918
verify middleware/requestid.py 1222802835
echo "report ok"
