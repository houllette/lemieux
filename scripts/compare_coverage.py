#!/usr/bin/env python3
"""Compare line coverage inventories without depending on JSON object order."""

import argparse
import json
from pathlib import Path


def lines(path):
    return {(module, line): covered for module, entries in json.loads(path.read_text()).items()
            for line, covered in entries}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("serial", type=Path)
    parser.add_argument("partitioned", type=Path)
    args = parser.parse_args()
    serial, partitioned = lines(args.serial), lines(args.partitioned)
    different = sorted(key for key in serial.keys() | partitioned.keys()
                       if serial.get(key) != partitioned.get(key))
    for module, line in different[:30]:
        print(f"{module}:{line} serial={serial.get((module, line))} "
              f"partitioned={partitioned.get((module, line))}")
    if different or not serial:
        parser.exit(1, f"Coverage comparison failed ({len(different)} different lines)\n")
    print(f"Serial and partitioned coverage match on {len(serial)} lines.")


if __name__ == "__main__":
    main()
