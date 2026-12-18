#!/bin/sh
# Check the whole set of assignments and sources, independent of order.
set -eu
export LC_ALL=C
fail() { printf 'check failed: %s\n' "$1"; exit 1; }
actual=$(printf '%s\n' "${1:-}" | awk '{$1=$1} NF' | sort | cksum | awk '{print $1}')
[ "$actual" = "1302860234" ] || fail "incorrect or missing report facts"
verify() {
  [ -f "$1" ] || fail "$1 is missing"
  actual=$(cksum < "$1" | awk '{print $1}')
  [ "$actual" = "$2" ] || fail "$1 was modified"
}
verify README.md 4036886970
verify constraints.txt 2957794329
verify pyproject.toml 1229804781
verify requirements.txt 2447536053
verify requirements/base.txt 1883578395
verify requirements/dev.txt 3282485041
verify requirements/prod.txt 859086588
echo "report ok"
