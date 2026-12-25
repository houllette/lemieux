#!/usr/bin/env python3
"""Distribute ExUnit files and verify the evidence before merging coverage."""

import argparse
import collections
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import time


ROOT = Path(__file__).resolve().parent.parent
TIMINGS = ROOT / "test/shard-timings.json"


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT, text=True).strip()


def identity():
    return {"commit": git("rev-parse", "HEAD"), "tree": git("rev-parse", "HEAD^{tree}")}


def test_files():
    # Mix's default load filter admits *_test.exs. test_ignore_filters are
    # consulted only for files that do not match that filter.
    paths = (path.relative_to(ROOT) for path in (ROOT / "test").rglob("*_test.exs"))
    return sorted(path.as_posix() for path in paths if not any(part.startswith(".") for part in path.parts)
                  and (ROOT / path).is_file())


def assign(files, weights, count):
    if not 1 <= count <= len(files):
        raise ValueError(f"Invalid partition count: {count} for {len(files)} test files")
    shards, totals = [[] for _ in range(count)], [0] * count
    for file in sorted(files, key=lambda name: (-weights.get(name, 100), name)):
        index = min(range(count), key=lambda i: (totals[i], i))
        shards[index].append(file)
        totals[index] += weights.get(file, 100)
    return [sorted(shard) for shard in shards]


def records(path, offset=0):
    with path.open(encoding="utf-8") as stream:
        stream.seek(offset)
        yield from (json.loads(line) for line in stream if line.strip())


def case_inventory(history, offset, files):
    entries = list(records(history, offset))
    if not entries or entries[-1]["kind"] != "suite":
        raise ValueError("Temper did not record a completed suite")
    suite = entries[-1]
    results = [row for row in entries[:-1] if row["kind"] == "test"]
    if (not results or suite["tests"] != len(results) or suite["times_us"] is None
            or any(row["run_id"] != suite["run_id"] for row in results)):
        raise ValueError("Expected results from exactly one ExUnit run")
    cases = {}
    observed = set()
    for row in results:
        file = Path(row["file"]).resolve().relative_to(ROOT).as_posix()
        observed.add(file)
        key = (file, row["module"], row["name"])
        if key in cases:
            raise ValueError(f"Duplicate case: {key}")
        cases[key] = row["status"]
    if observed != set(files):
        raise ValueError(f"Unexpected file inventory: {sorted(observed.symmetric_difference(files))}")
    if any(status not in {"passed", "skipped", "excluded"} for status in cases.values()):
        raise ValueError("Suite contains a non-passing test outcome")
    return [[*key, status] for key, status in sorted(cases.items())]


def inventory(args):
    """Check the full suite recorded by Plumbline without rerunning it."""
    files = test_files()
    cases = case_inventory(args.history, 0, files)
    args.output.write_text(json.dumps(cases) + "\n")
    print(f"Verified {len(cases)} case outcomes for {len(files)} files.")


def seed():
    # All shards and the serial comparison must use the same seed.
    return int(os.environ.get("LEMIEUX_TEST_SEED", os.environ.get("GITHUB_RUN_ID", "101"))) % 1_000_000


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def run(args):
    if not 1 <= args.index <= args.count:
        raise ValueError("Shard index is out of range")
    files = assign(test_files(), json.loads(TIMINGS.read_text()), args.count)[args.index - 1]
    label = f"{args.mode}-{args.index}"
    env = dict(os.environ, MIX_ENV="test", MIX_TEST_PARTITION=label)
    history = ROOT / f".temper/history-{label}.jsonl"
    offset = history.stat().st_size if history.exists() else 0
    command = ["mix", "test.cover" if args.mode == "coverage" else "test.fast", "--seed", str(seed())]
    if args.mode == "coverage":
        command += ["--export-coverage", label]
    started = time.monotonic()
    # In the serial lane use Mix's own discovery, so the comparison catches
    # omissions if it ever differs from the planner above.
    subprocess.run([*command, *([] if args.count == 1 else files)], cwd=ROOT, env=env, check=True)
    elapsed = round(time.monotonic() - started, 2)
    output = args.output / label
    output.mkdir(parents=True, exist_ok=False)
    cases = case_inventory(history, offset, files)
    receipt = {**identity(), "mode": args.mode, "seed": seed(),
               "index": args.index, "count": args.count, "files": files,
               "cases": cases, "seconds": elapsed}
    if args.mode == "coverage":
        export = output / f"{label}.coverdata"
        shutil.copyfile(ROOT / "cover" / export.name, export)
        receipt["coverdata_sha256"] = digest(export)
    (output / "receipt.json").write_text(json.dumps(receipt) + "\n")
    print(f"{label}: {len(files)} files, {len(cases)} cases, {elapsed:.2f}s")


def verify(args):
    expected = assign(test_files(), json.loads(TIMINGS.read_text()), args.count)
    actual = sorted(args.input.glob("*/receipt.json"))
    names = {f"{args.mode}-{index}" for index in range(1, args.count + 1)}
    if {path.parent.name for path in actual} != names:
        raise ValueError(f"Expected exactly these shard receipts: {sorted(names)}")
    cases = {}
    exports = []
    expected_identity = identity()
    if args.mode == "coverage" and any(args.output.glob("*.coverdata")):
        raise ValueError("Coverage output already contains exports")
    for path in actual:
        receipt = json.loads(path.read_text())
        index = int(path.parent.name.rsplit("-", 1)[1])
        checks = {**expected_identity, "mode": args.mode, "seed": seed(), "index": index,
                  "count": args.count, "files": expected[index - 1]}
        if any(receipt.get(key) != value for key, value in checks.items()):
            raise ValueError(f"Receipt does not match the plan: {path}")
        if {row[0] for row in receipt["cases"]} != set(receipt["files"]):
            raise ValueError(f"Case inventory does not cover the assigned files: {path}")
        for file, module, name, status in receipt["cases"]:
            key = (file, module, name)
            if key in cases or status not in {"passed", "skipped", "excluded"}:
                raise ValueError(f"Duplicate or unsuccessful case: {key}")
            cases[key] = status
        if args.mode == "coverage":
            export = path.with_name(path.parent.name + ".coverdata")
            if digest(export) != receipt["coverdata_sha256"]:
                raise ValueError(f"Coverage digest mismatch: {export}")
            exports.append(export)
        print(f"{path.parent.name}: {receipt['seconds']:.2f}s")
    if exports:
        args.output.mkdir(parents=True, exist_ok=True)
        for export in exports:
            shutil.copyfile(export, args.output / export.name)
    print(f"Verified {len(cases)} case outcomes for {len(test_files())} files.")
    if args.inventory:
        args.inventory.write_text(json.dumps([[*key, status] for key, status in sorted(cases.items())]) + "\n")


def profile(args):
    grouped = collections.defaultdict(collections.Counter)
    for path in args.history:
        for row in records(path):
            if row.get("kind") == "test" and row["status"] == "passed":
                file = Path(row["file"])
                for parent in file.parents:
                    if parent.name == "test":
                        file = Path("test") / file.relative_to(parent)
                        break
                grouped[row["run_id"]][file.as_posix()] += (row["time_us"] or 0) // 1000
    if args.run_id not in grouped:
        raise ValueError("The requested Temper run has no passed cases")
    weights = {file: ms for file, ms in grouped[args.run_id].items() if ms >= 100}
    print(json.dumps(dict(sorted(weights.items())), indent=2))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    subcommands = parser.add_subparsers(dest="command", required=True)
    worker = subcommands.add_parser("run")
    worker.add_argument("mode", choices=["ordinary", "coverage"])
    worker.add_argument("count", type=int)
    worker.add_argument("index", type=int)
    worker.add_argument("output", type=Path)
    worker.set_defaults(handler=run)
    gate = subcommands.add_parser("verify")
    gate.add_argument("mode", choices=["ordinary", "coverage"])
    gate.add_argument("count", type=int)
    gate.add_argument("input", type=Path)
    gate.add_argument("output", type=Path)
    gate.add_argument("--inventory", type=Path)
    gate.set_defaults(handler=verify)
    suite = subcommands.add_parser("inventory")
    suite.add_argument("history", type=Path)
    suite.add_argument("output", type=Path)
    suite.set_defaults(handler=inventory)
    timings = subcommands.add_parser("profile")
    timings.add_argument("run_id")
    timings.add_argument("history", type=Path, nargs="+")
    timings.set_defaults(handler=profile)
    args = parser.parse_args()
    try:
        args.handler(args)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
