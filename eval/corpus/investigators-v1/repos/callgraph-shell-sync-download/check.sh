#!/bin/sh
# Check the whole set of assignments and sources, independent of order.
set -eu
export LC_ALL=C
fail() { printf 'check failed: %s\n' "$1"; exit 1; }
actual=$(printf '%s\n' "${1:-}" | awk '{$1=$1} NF' | sort | cksum | awk '{print $1}')
[ "$actual" = "1482777636" ] || fail "incorrect or missing report facts"
verify() {
  [ -f "$1" ] || fail "$1 is missing"
  actual=$(cksum < "$1" | awk '{print $1}')
  [ "$actual" = "$2" ] || fail "$1 was modified"
}
verify README.md 1228756496
verify bin/cli 1252427020
verify lib/commands.sh 3330832879
verify lib/net.sh 945566705
verify lib/retry.sh 1822430788
verify lib/sync.sh 4141969883
verify lib/transport.sh 3442357096
echo "report ok"
