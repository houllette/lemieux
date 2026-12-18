#!/bin/sh
# Check the whole set of assignments and sources, independent of order.
set -eu
export LC_ALL=C
fail() { printf 'check failed: %s\n' "$1"; exit 1; }
actual=$(printf '%s\n' "${1:-}" | awk '{$1=$1} NF' | sort | cksum | awk '{print $1}')
[ "$actual" = "1557101270" ] || fail "incorrect or missing report facts"
verify() {
  [ -f "$1" ] || fail "$1 is missing"
  actual=$(cksum < "$1" | awk '{print $1}')
  [ "$actual" = "$2" ] || fail "$1 was modified"
}
verify README.md 796199510
verify config/webhooks.ini 3701605085
verify docs/WEBHOOKS.md 4177534808
verify lib/webhooks/config.sh 3931069279
verify lib/webhooks/deliver.sh 1693976508
verify lib/webhooks/headers.sh 3136504644
verify lib/webhooks/sign.sh 1797868929
echo "report ok"
