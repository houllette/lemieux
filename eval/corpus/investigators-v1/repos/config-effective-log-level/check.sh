#!/bin/sh
# Check the whole set of assignments and sources, independent of order.
set -eu
export LC_ALL=C
fail() { printf 'check failed: %s\n' "$1"; exit 1; }
actual=$(printf '%s\n' "${1:-}" | awk '{$1=$1} NF' | sort | cksum | awk '{print $1}')
[ "$actual" = "3525269487" ] || fail "incorrect or missing report facts"
verify() {
  [ -f "$1" ] || fail "$1 is missing"
  actual=$(cksum < "$1" | awk '{print $1}')
  [ "$actual" = "$2" ] || fail "$1 was modified"
}
verify .env.production 847247953
verify .env.staging 1385881171
verify README.md 268786969
verify config/README.md 1835508374
verify config/base.yaml 1725793591
verify config/env/production.local.yaml 2386518993
verify config/env/production.yaml 3562384228
verify config/env/staging.yaml 2113243264
verify deploy/notify.service 3899011081
echo "report ok"
