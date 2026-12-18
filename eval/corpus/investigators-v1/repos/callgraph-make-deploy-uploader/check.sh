#!/bin/sh
# Check the whole set of assignments and sources, independent of order.
set -eu
export LC_ALL=C
fail() { printf 'check failed: %s\n' "$1"; exit 1; }
actual=$(printf '%s\n' "${1:-}" | awk '{$1=$1} NF' | sort | cksum | awk '{print $1}')
[ "$actual" = "4208505340" ] || fail "incorrect or missing report facts"
verify() {
  [ -f "$1" ] || fail "$1 is missing"
  actual=$(cksum < "$1" | awk '{print $1}')
  [ "$actual" = "$2" ] || fail "$1 was modified"
}
verify Makefile 1737521798
verify README.md 3208493229
verify deploy/target.env 925172
verify deploy/target.example.env 3560284355
verify scripts/build.sh 3314040479
verify scripts/deploy.sh 1248330080
verify scripts/lib/common.sh 3759279997
verify scripts/lib/registry.sh 247230211
verify scripts/lib/storage.sh 2946992626
echo "report ok"
