#!/usr/bin/env python3
"""Require identical line inventories and retain evidence of changed hits."""

import argparse
import json
from pathlib import Path


VARIANCE = Path(__file__).resolve().parent.parent / "test/coverage-variance.json"


def lines(path):
    return {(module, line): covered for module, entries in json.loads(path.read_text()).items()
            for line, covered in entries}


def explain_missing(key, rules):
    module, line = key
    for rule in rules.get(module, []):
        source = Path(rule["file"]).read_text().splitlines()
        if 1 <= line <= len(source) and source[line - 1].strip() == rule["source"]:
            return rule["reason"]
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("serial", type=Path)
    parser.add_argument("partitioned", type=Path)
    args = parser.parse_args()
    serial, partitioned = lines(args.serial), lines(args.partitioned)
    inventory_delta = sorted(serial.keys() ^ partitioned.keys())
    if inventory_delta or not serial:
        for module, line in inventory_delta[:30]:
            print(f"{module}:{line} absent from one instrumented line inventory")
        parser.exit(1, f"Coverage line inventories differ ({len(inventory_delta)} lines)\n")

    rules = json.loads(VARIANCE.read_text())
    missing = []
    gained = 0
    for module, line in sorted(serial):
        key = (module, line)
        if serial[key] == partitioned[key]:
            continue
        if partitioned[key]:
            gained += 1
            print(f"{module}:{line} covered only by the partitioned run")
        else:
            reason = explain_missing(key, rules)
            if reason:
                print(f"{module}:{line} covered only by the serial run ({reason})")
            else:
                print(f"{module}:{line} unexpectedly uncovered in the partitioned run")
                missing.append(key)
    if missing:
        parser.exit(1, f"Coverage comparison failed ({len(missing)} unexplained lost lines)\n")
    print(f"Verified {len(serial)} instrumented lines with {gained} additional covered lines.")


if __name__ == "__main__":
    main()
