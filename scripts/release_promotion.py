#!/usr/bin/env python3
"""Promote a clean, successful main rehearsal from this release workflow."""

import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

from release import ReleaseError, TARGETS, require, sha256, verify_inventory


WORKFLOW = ".github/workflows/release.yml"


def command(*args):
    return subprocess.check_output(["gh", *args], text=True)


def api(path):
    return json.loads(command("api", path))


def candidate_identity(directory, previous):
    require(bool(previous), "Promotion requires an exact previous stable release")
    checksums = verify_inventory(directory)
    version = Path("VERSION").read_text().strip()
    required = {*(f"lmx_{target}.tar.gz" for target in TARGETS),
                *(f"upgrade-report-{target}.json" for target in TARGETS),
                "LICENSE", "NOTICE", "release-notes.md", "install.py", "install.sh",
                "upgrade-plan.exs", "update.json"}
    require(set(checksums) == required, "Unexpected promotion inventory")
    require({entry.name for entry in directory.iterdir()} == required | {"SHA256SUMS"},
            "Promotion requires the original unsigned candidate")
    manifest = json.loads((directory / "update.json").read_text())
    require(manifest["version"] == version and set(manifest["targets"]) == set(TARGETS),
            "Promotion manifest identifies a different release")
    old = {}
    for target in TARGETS:
        name = f"lmx_{target}.tar.gz"
        report = json.loads((directory / f"upgrade-report-{target}.json").read_text())
        require(report["from"]["version"] == previous
                and report["candidate_sha256"] == checksums[name]
                and report["to"] == manifest["targets"][target]
                and report["plan_sha256"] == checksums["upgrade-plan.exs"],
                f"Qualification evidence differs for {target}")
        old[name] = report["previous_sha256"]
    return {"version": version, "previous": previous, "archives_from": old,
            "inventory_sha256": sha256(directory / "SHA256SUMS")}


def context():
    source = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
    require(source == os.environ["GITHUB_SHA"], "The release checkout changed")
    tree = subprocess.check_output(["git", "rev-parse", "HEAD^{tree}"], text=True).strip()
    return {"repository": os.environ["GITHUB_REPOSITORY"], "workflow": WORKFLOW,
            "source": source, "tree": tree,
            "toolchain_sha256": sha256(Path(".tool-versions")),
            "plan_sha256": sha256(Path("dist/lmx/upgrades") / (Path("VERSION").read_text().strip() + ".exs")),
            "static_otp_cache": False, "schema_version": 1}


def seal(previous, candidate, output):
    require(os.environ["GITHUB_EVENT_NAME"] == "workflow_dispatch"
            and os.environ["GITHUB_REF"] == "refs/heads/main",
            "Only a protected main dispatch may seal a release candidate")
    receipt = {**context(), **candidate_identity(candidate, previous),
               "run": int(os.environ["GITHUB_RUN_ID"]),
               "attempt": int(os.environ["GITHUB_RUN_ATTEMPT"])}
    output.write_text(json.dumps(receipt, sort_keys=True) + "\n")


def matching_run(run, expected):
    repo = expected["repository"]
    return (run.get("event") == "workflow_dispatch" and run.get("path") == WORKFLOW
            and run.get("head_branch") == "main" and run.get("head_sha") == expected["source"]
            and run.get("status") == "completed" and run.get("conclusion") == "success"
            and (run.get("head_repository") or {}).get("full_name") == repo)


def verify_receipt(receipt, run, expected, candidate, previous_sums):
    previous = receipt["previous"]
    actual = {**expected, **candidate_identity(candidate, previous),
              "run": run["id"], "attempt": run["run_attempt"]}
    require(receipt == actual, "Promotion receipt does not match the active run attempt or artifact")
    require(sha256(candidate / "upgrade-plan.exs") == expected["plan_sha256"],
            "Candidate plan differs from the tag")
    checksums = dict((name, digest) for digest, name in
                     (line.split("  ", 1) for line in previous_sums.read_text().splitlines()))
    require(all(checksums.get(name) == digest for name, digest in receipt["archives_from"].items()),
            "The latest stable archives changed after rehearsal")


def select(previous, output):
    if not previous:
        print("Initial release uses a fresh tag build.")
        return
    expected = context()
    repo = expected["repository"]
    base = f"repos/{repo}/actions"
    # Trust only the rehearsal selected by the maintainer at tag creation.
    tag = os.environ["GITHUB_REF"]
    annotation = subprocess.check_output(["git", "for-each-ref", "--format=%(contents)", tag],
                                         text=True)
    pin = re.search(r"^Release-Candidate: ([1-9][0-9]*)/([1-9][0-9]*)$", annotation, re.MULTILINE)
    if not pin:
        print("Tag does not name a promotion receipt. Running a clean tag build.")
        return
    run_id, attempt = map(int, pin.groups())
    runs = api(f"{base}/workflows/release.yml/runs?head_sha={expected['source']}&event=workflow_dispatch&per_page=100")
    for run in sorted(runs["workflow_runs"], key=lambda item: item["id"], reverse=True):
        if run["id"] != run_id or run["run_attempt"] != attempt or not matching_run(run, expected):
            continue
        artifacts = api(f"{base}/runs/{run['id']}/artifacts?per_page=100")["artifacts"]
        names = {artifact["name"] for artifact in artifacts if not artifact["expired"]}
        if not {"promotion-receipt", "complete-release-candidate"} <= names:
            continue
        with tempfile.TemporaryDirectory(prefix="lmx-promotion-") as directory:
            scratch = Path(directory)
            for name, destination in [("promotion-receipt", scratch / "receipt"),
                                      ("complete-release-candidate", scratch / "candidate")]:
                command("run", "download", str(run["id"]), "--repo", repo, "--name", name,
                        "--dir", str(destination))
            receipt = json.loads((scratch / "receipt/promotion.json").read_text())
            if receipt.get("attempt") != run["run_attempt"] or receipt.get("previous") != previous:
                continue
            command("release", "download", f"v{previous}", "--repo", repo,
                    "--pattern", "SHA256SUMS", "--dir", str(scratch))
            try:
                verify_receipt(receipt, run, expected, scratch / "candidate", scratch / "SHA256SUMS")
            except ReleaseError as error:
                print(f"Rehearsal receipt rejected: {error}")
                continue
            current = api(f"{base}/runs/{run['id']}")
            require(matching_run(current, expected) and current["run_attempt"] == run["run_attempt"],
                    "The rehearsal changed while its artifacts were being downloaded")
            shutil.copytree(scratch / "candidate", output)
            with open(os.environ["GITHUB_OUTPUT"], "a") as stream:
                stream.write("promote=true\n")
            print(f"Promoting rehearsal {run['id']} attempt {run['run_attempt']}.")
            return
    print("No current promotion receipt. Running a clean tag build.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_subparsers(dest="command", required=True)
    seal_parser = actions.add_parser("seal")
    seal_parser.add_argument("previous")
    seal_parser.add_argument("candidate", type=Path)
    seal_parser.add_argument("output", type=Path)
    select_parser = actions.add_parser("select")
    select_parser.add_argument("previous")
    select_parser.add_argument("output", type=Path)
    args = parser.parse_args()
    try:
        if args.command == "seal":
            seal(args.previous, args.candidate, args.output)
        else:
            select(args.previous, args.output)
    except (KeyError, OSError, ReleaseError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Release promotion: {error}\n")


if __name__ == "__main__":
    main()
