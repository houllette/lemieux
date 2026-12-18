#!/bin/sh
# Check the whole set of assignments and sources, independent of order.
set -eu
export LC_ALL=C
fail() { printf 'check failed: %s\n' "$1"; exit 1; }
actual=$(printf '%s\n' "${1:-}" | awk '{$1=$1} NF' | sort | cksum | awk '{print $1}')
[ "$actual" = "452183356" ] || fail "incorrect or missing report facts"
verify() {
  [ -f "$1" ] || fail "$1 is missing"
  actual=$(cksum < "$1" | awk '{print $1}')
  [ "$actual" = "$2" ] || fail "$1 was modified"
}
verify README.md 3111676793
verify flags/README.md 2226342306
verify flags/defaults.json 3332693737
verify flags/overrides/region-eu.json 1847881312
verify flags/overrides/region-us.json 3280148750
verify flags/overrides/tenant-acme.json 3970204973
verify flags/overrides/tenant-globex.json 3366521215
verify flags/tenants.json 733832164
echo "report ok"
