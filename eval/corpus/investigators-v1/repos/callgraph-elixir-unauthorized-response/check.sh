#!/bin/sh
# Check the whole set of assignments and sources, independent of order.
set -eu
export LC_ALL=C
fail() { printf 'check failed: %s\n' "$1"; exit 1; }
actual=$(printf '%s\n' "${1:-}" | awk '{$1=$1} NF' | sort | cksum | awk '{print $1}')
[ "$actual" = "161124218" ] || fail "incorrect or missing report facts"
verify() {
  [ -f "$1" ] || fail "$1 is missing"
  actual=$(cksum < "$1" | awk '{print $1}')
  [ "$actual" = "$2" ] || fail "$1 was modified"
}
verify README.md 1735578102
verify lib/shop/admin/guard.ex 482970690
verify lib/shop/auth/keys.ex 1293624643
verify lib/shop/auth/responses.ex 1109605562
verify lib/shop/auth/token.ex 1250412713
verify lib/shop/auth/verify.ex 2726211150
verify lib/shop/errors.ex 2243072329
verify lib/shop/router.ex 610840030
echo "report ok"
