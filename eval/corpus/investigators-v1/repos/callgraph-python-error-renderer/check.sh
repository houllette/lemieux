#!/bin/sh
# Check the whole set of assignments and sources, independent of order.
set -eu
export LC_ALL=C
fail() { printf 'check failed: %s\n' "$1"; exit 1; }
actual=$(printf '%s\n' "${1:-}" | awk '{$1=$1} NF' | sort | cksum | awk '{print $1}')
[ "$actual" = "2830539150" ] || fail "incorrect or missing report facts"
verify() {
  [ -f "$1" ] || fail "$1 is missing"
  actual=$(cksum < "$1" | awk '{print $1}')
  [ "$actual" = "$2" ] || fail "$1 was modified"
}
verify README.md 4023357438
verify app/__init__.py 589208147
verify app/errors.py 1387686702
verify app/framework.py 2334068370
verify app/routes/__init__.py 4294967295
verify app/routes/health.py 1241127597
verify app/routes/orders.py 131522667
verify app/validation.py 1881676885
echo "report ok"
