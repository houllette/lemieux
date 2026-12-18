#!/bin/sh
# Check the whole set of assignments and sources, independent of order.
set -eu
export LC_ALL=C
fail() { printf 'check failed: %s\n' "$1"; exit 1; }
actual=$(printf '%s\n' "${1:-}" | awk '{$1=$1} NF' | sort | cksum | awk '{print $1}')
[ "$actual" = "2181922351" ] || fail "incorrect or missing report facts"
verify() {
  [ -f "$1" ] || fail "$1 is missing"
  actual=$(cksum < "$1" | awk '{print $1}')
  [ "$actual" = "$2" ] || fail "$1 was modified"
}
verify README.md 1445753571
verify src/bus.js 2773758997
verify src/handlers/cancellations.js 3899617193
verify src/handlers/index.js 3213536626
verify src/handlers/payments.js 305326388
verify src/index.js 901068818
verify src/ledger/journal.js 905566767
verify src/ledger/legacyJournal.js 1855409373
verify src/ledger/settle.js 3730808725
echo "report ok"
