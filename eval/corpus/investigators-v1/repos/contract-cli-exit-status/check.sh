#!/bin/sh
# Check the whole set of assignments and sources, independent of order.
set -eu
export LC_ALL=C
fail() { printf 'check failed: %s\n' "$1"; exit 1; }
actual=$(printf '%s\n' "${1:-}" | awk '{$1=$1} NF' | sort | cksum | awk '{print $1}')
[ "$actual" = "2232059109" ] || fail "incorrect or missing report facts"
verify() {
  [ -f "$1" ] || fail "$1 is missing"
  actual=$(cksum < "$1" | awk '{print $1}')
  [ "$actual" = "$2" ] || fail "$1 was modified"
}
verify README.md 2051662794
verify bin/sync 248222720
verify docs/CLI.md 3889367938
verify lib/codes.local.sh 1138674270
verify lib/codes.sh 2319484151
verify lib/exit.sh 2393649886
verify lib/sync.sh 447768260
echo "report ok"
