#!/usr/bin/env python3
"""Run independent consumer projects with bounded local concurrency."""

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import fcntl
import os
from pathlib import Path
import subprocess
import tempfile
import time


ROOT = Path(__file__).resolve().parent.parent


def check(name, directory, schedulers):
    # The shell checker temporarily replaces a project's lockfile. Serialize
    # the same project across invocations in this checkout.
    lock = ROOT / "tmp" / "example-checks" / f"{name}.lock"
    lock.parent.mkdir(parents=True, exist_ok=True)
    log = directory / f"{name}.log"
    with lock.open("w") as handle, log.open("w") as output:
        fcntl.flock(handle, fcntl.LOCK_EX)
        started = time.monotonic()
        flags = f"{os.environ.get('ERL_FLAGS', '')} +S {schedulers}:{schedulers}".strip()
        result = subprocess.run(["sh", str(ROOT / "scripts/check_example.sh"), name],
                                cwd=ROOT, stdout=output, stderr=subprocess.STDOUT,
                                env=dict(os.environ, ERL_FLAGS=flags))
        return result.returncode, time.monotonic() - started, log


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--jobs", type=int, default=2)
    parser.add_argument("examples", nargs="+")
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be positive")
    if len(set(args.examples)) != len(args.examples):
        parser.error("An example may only be checked once per invocation")
    for name in args.examples:
        if not all(char.isascii() and (char.isalnum() or char in "_-") for char in name):
            parser.error(f"Invalid example name: {name}")
    workers = min(args.jobs, len(args.examples))
    available = getattr(os, "process_cpu_count", os.cpu_count)() or 2
    # Child Mix, Git, native tooling and other worktrees also need CPU.
    schedulers = max(1, min(4, available // (workers * 2)))
    failed = False
    started = time.monotonic()
    with tempfile.TemporaryDirectory(prefix="lemieux-example-checks-") as scratch:
        with ThreadPoolExecutor(max_workers=workers) as pool:
            work = {pool.submit(check, name, Path(scratch), schedulers): name for name in args.examples}
            for pending in as_completed(work):
                code, seconds, log = pending.result()
                print(f"{work[pending]}: {'passed' if code == 0 else 'failed'} in {seconds:.1f}s", flush=True)
                contents = log.read_text(errors="replace")
                if code:
                    failed = True
                    print(contents, end="")
                else:
                    # Retain advisory warnings even when compile/tests passed.
                    for line in contents.splitlines():
                        if any(word in line.lower() for word in ("advisory", "vulnerability", "warning")):
                            print(line)
    print(f"{len(args.examples)} example projects in {time.monotonic() - started:.1f}s")
    raise SystemExit(int(failed))


if __name__ == "__main__":
    main()
