#!/bin/sh
# Check the whole set of assignments and sources, independent of order.
set -eu
export LC_ALL=C
fail() { printf 'check failed: %s\n' "$1"; exit 1; }
actual=$(printf '%s\n' "${1:-}" | awk '{$1=$1} NF' | sort | cksum | awk '{print $1}')
[ "$actual" = "3041754057" ] || fail "incorrect or missing report facts"
verify() {
  [ -f "$1" ] || fail "$1 is missing"
  actual=$(cksum < "$1" | awk '{print $1}')
  [ "$actual" = "$2" ] || fail "$1 was modified"
}
verify README.md 4292436871
verify app.ini 1321664821
verify conf.d/05-legacy.ini 835587819
verify conf.d/10-base.ini 3346088119
verify conf.d/20-cache.ini 3244776936
verify conf.d/30-cache.ini.disabled 204733383
verify conf.d/README 3265803285
verify docs/INI.md 1706546940
echo "report ok"
