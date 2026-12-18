#!/bin/sh
# Check the whole set of assignments and sources, independent of order.
set -eu
export LC_ALL=C
fail() { printf 'check failed: %s\n' "$1"; exit 1; }
actual=$(printf '%s\n' "${1:-}" | awk '{$1=$1} NF' | sort | cksum | awk '{print $1}')
[ "$actual" = "3480568257" ] || fail "incorrect or missing report facts"
verify() {
  [ -f "$1" ] || fail "$1 is missing"
  actual=$(cksum < "$1" | awk '{print $1}')
  [ "$actual" = "$2" ] || fail "$1 was modified"
}
verify CHANGELOG.md 1420821471
verify README.md 3430649279
verify apps/core/mix.exs 3668596388
verify apps/web/mix.exs 2795810795
verify mix.exs 3942559388
verify mix.lock 483745415
echo "report ok"
