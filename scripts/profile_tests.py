#!/usr/bin/env python3
"""Measure ExUnit concurrency at fixed seeds without changing defaults."""

import argparse
import json
import os
from pathlib import Path
import subprocess
import time


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--cases", type=int, nargs="+", default=[4, 8])
    parser.add_argument("--seeds", type=int, nargs="+", default=[101, 102, 103])
    parser.add_argument("--schedulers", type=int, default=4)
    parser.add_argument("--label", default="local")
    parser.add_argument("--files", nargs="+", default=[])
    args = parser.parse_args()
    if min(args.cases + [args.schedulers]) < 1:
        parser.error("Counts must be positive")
    args.output.mkdir(parents=True, exist_ok=False)
    results = []
    env = dict(os.environ, ERL_FLAGS=f"{os.environ.get('ERL_FLAGS', '')} +S {args.schedulers}:{args.schedulers}")
    sha = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
    clean = not subprocess.check_output(["git", "status", "--porcelain"], text=True).strip()
    for seed in args.seeds:
        for cases in args.cases:
            log = args.output / f"seed-{seed}-cases-{cases}.log"
            started = time.monotonic()
            load = os.getloadavg()
            with log.open("w") as stream:
                result = subprocess.run(["mix", "test.fast", "--seed", str(seed), "--max-cases",
                                         str(cases), *args.files], env=env, stdout=stream,
                                        stderr=subprocess.STDOUT)
            row = {"seed": seed, "max_cases": cases, "load_average": load, "log": log.name,
                   "seconds": round(time.monotonic() - started, 2), "exit_code": result.returncode}
            results.append(row)
            receipt = {"source": sha, "clean": clean, "label": args.label, "files": args.files,
                       "schedulers": args.schedulers, "runs": results}
            (args.output / "profile.json").write_text(json.dumps(receipt, indent=2) + "\n")
            print(f"seed={seed} cases={cases}: {row['seconds']:.2f}s (exit {result.returncode})", flush=True)
    raise SystemExit(int(any(row["exit_code"] for row in results)))


if __name__ == "__main__":
    main()
