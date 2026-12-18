#!/bin/sh
# Check the whole set of assignments and sources, independent of order.
set -eu
export LC_ALL=C
fail() { printf 'check failed: %s\n' "$1"; exit 1; }
actual=$(printf '%s\n' "${1:-}" | awk '{$1=$1} NF' | sort | cksum | awk '{print $1}')
[ "$actual" = "2270223656" ] || fail "incorrect or missing report facts"
verify() {
  [ -f "$1" ] || fail "$1 is missing"
  actual=$(cksum < "$1" | awk '{print $1}')
  [ "$actual" = "$2" ] || fail "$1 was modified"
}
verify README.md 1691111111
verify package-lock.json 72329832
verify package.json 3463084995
verify packages/api/package.json 2623615417
verify packages/api/src/index.js 584651512
verify packages/web/package.json 272282051
verify packages/web/src/index.js 1313163432
echo "report ok"
