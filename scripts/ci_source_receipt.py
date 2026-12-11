#!/usr/bin/env python3
"""Observe whether a same-repository PR CI result describes the merged tree."""

import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile

from test_shards import git, identity


WORKFLOW = ".github/workflows/ci.yml"


def gh(*args):
    return subprocess.check_output(["gh", *args], text=True)


def api(endpoint):
    return json.loads(gh("api", endpoint))


def publish(output):
    event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
    pr = event["pull_request"]
    fields = {"schema_version": 1, **identity(), "pr": pr["number"],
              "head": pr["head"]["sha"], "base": pr["base"]["sha"],
              "repository": pr["head"]["repo"]["full_name"],
              "run": int(os.environ["GITHUB_RUN_ID"]), "attempt": int(os.environ["GITHUB_RUN_ATTEMPT"])}
    output.write_text(json.dumps(fields, sort_keys=True) + "\n")


def matching_receipt(receipt, run, pr, source, parent, repo):
    expected = {"schema_version": 1, "tree": source["tree"], "pr": pr["number"],
                "head": pr["head"]["sha"], "base": parent, "repository": repo,
                "run": run["id"], "attempt": run["run_attempt"]}
    return all(receipt.get(key) == value for key, value in expected.items())


def observe():
    source = identity()
    # A shallow checkout hides the parent from Git's history traversal.
    headers = git("cat-file", "commit", source["commit"]).split("\n\n", 1)[0]
    parents = [line.removeprefix("parent ") for line in headers.splitlines()
               if line.startswith("parent ")]
    if len(parents) != 1:
        return None
    repo = os.environ["GITHUB_REPOSITORY"]
    base = f"repos/{repo}"
    prs = api(f"{base}/commits/{source['commit']}/pulls")
    for pr in prs:
        if (pr["merge_commit_sha"] != source["commit"] or not pr.get("merged_at")
                or pr["base"]["ref"] != "main" or (pr["head"].get("repo") or {}).get("full_name") != repo):
            continue
        runs = api(f"{base}/actions/workflows/ci.yml/runs?event=pull_request&head_sha={pr['head']['sha']}")
        for run in runs["workflow_runs"]:
            if (run["event"] != "pull_request" or run["path"] != WORKFLOW or run["conclusion"] != "success"
                    or run["status"] != "completed" or run["head_sha"] != pr["head"]["sha"]
                    or (run.get("head_repository") or {}).get("full_name") != repo):
                continue
            artifacts = api(f"{base}/actions/runs/{run['id']}/artifacts?name=source-receipt")["artifacts"]
            if not any(item["name"] == "source-receipt" and not item["expired"] for item in artifacts):
                continue
            with tempfile.TemporaryDirectory(prefix="lemieux-source-receipt-") as scratch:
                gh("run", "download", str(run["id"]), "--repo", repo, "--name", "source-receipt", "--dir", scratch)
                receipt = json.loads((Path(scratch) / "source-receipt.json").read_text())
                if matching_receipt(receipt, run, pr, source, parents[0], repo):
                    return run["html_url"], run["run_attempt"]
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--publish", type=Path)
    args = parser.parse_args()
    if args.publish:
        publish(args.publish)
        return
    try:
        evidence = observe()
    except (KeyError, OSError, ValueError, subprocess.CalledProcessError):
        message = "Previous PR evidence unavailable. Current source jobs supply the result."
    else:
        if evidence:
            url, attempt = evidence
            message = f"Same-source PR evidence: {url} (attempt {attempt})."
        else:
            message = "No qualifying PR result for this source tree."
    print(message)
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as stream:
        stream.write(message + "\n")


if __name__ == "__main__":
    main()
