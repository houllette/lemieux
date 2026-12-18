#!/bin/sh
# Check the whole set of assignments and sources, independent of order.
set -eu
export LC_ALL=C
fail() { printf 'check failed: %s\n' "$1"; exit 1; }
actual=$(printf '%s\n' "${1:-}" | awk '{$1=$1} NF' | sort | cksum | awk '{print $1}')
[ "$actual" = "1007858963" ] || fail "incorrect or missing report facts"
verify() {
  [ -f "$1" ] || fail "$1 is missing"
  actual=$(cksum < "$1" | awk '{print $1}')
  [ "$actual" = "$2" ] || fail "$1 was modified"
}
verify README.md 468826988
verify logs/db.log 2215413404
verify logs/gateway.log 151910908
verify logs/web-1.log 56640692
verify logs/web-2.log 1176218803
echo "report ok"
