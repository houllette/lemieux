#!/bin/sh
# Check the whole set of assignments and sources, independent of order.
set -eu
export LC_ALL=C
fail() { printf 'check failed: %s\n' "$1"; exit 1; }
actual=$(printf '%s\n' "${1:-}" | awk '{$1=$1} NF' | sort | cksum | awk '{print $1}')
[ "$actual" = "2024838832" ] || fail "incorrect or missing report facts"
verify() {
  [ -f "$1" ] || fail "$1 is missing"
  actual=$(cksum < "$1" | awk '{print $1}')
  [ "$actual" = "$2" ] || fail "$1 was modified"
}
verify README.md 3253382136
verify cmd/proxy/main.go 3164346884
verify docs/BUILD.md 1022987156
verify forks/ratelimit-fast/VERSION 2433118133
verify forks/ratelimit-fast/go.mod 567661154
verify go.mod 1614027856
verify go.sum 1047673394
verify go.work 254759595
verify tools/go.mod 1155364078
verify vendor-local/ratelimit/VERSION 1826703024
verify vendor-local/ratelimit/go.mod 567661154
echo "report ok"
