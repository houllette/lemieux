"""Regression checks for evidence failures that an all-green workflow cannot show."""

import argparse
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import ci_source_receipt
import release_promotion
import test_shards


class ShardEvidenceTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.directory = Path(directory.name)
        self.files = ["test/a_test.exs", "test/b_test.exs"]
        self.source = {"commit": "merge", "tree": "source"}
        timings = self.directory / "timings.json"
        timings.write_text("{}")
        for name, value in [("test_files", lambda: self.files), ("identity", lambda: self.source),
                            ("seed", lambda: 101), ("TIMINGS", timings)]:
            mock = patch.object(test_shards, name, value)
            mock.start()
            self.addCleanup(mock.stop)
        self.args = argparse.Namespace(mode="coverage", count=2, input=self.directory / "shards",
                                       output=self.directory / "cover", inventory=None)
        for index, file in enumerate(self.files, 1):
            label = f"coverage-{index}"
            root = self.args.input / label
            root.mkdir(parents=True)
            export = root / f"{label}.coverdata"
            export.write_bytes(file.encode())
            receipt = {**self.source, "mode": "coverage", "count": 2, "index": index, "seed": 101,
                       "files": [file], "cases": [[file, "Module", "test name", "passed"]],
                       "seconds": 1, "coverdata_sha256": test_shards.digest(export)}
            (root / "receipt.json").write_text(json.dumps(receipt))

    def test_assignment_is_total_and_places_largest_files_apart(self):
        files = self.files + ["test/c_test.exs"]
        shards = test_shards.assign(files, {files[0]: 3000, files[1]: 2000}, 2)
        self.assertEqual(shards, [[files[0]], files[1:]])

    def test_plumbline_inventory_requires_one_complete_suite(self):
        args = argparse.Namespace(history=self.directory / "history.jsonl",
                                  output=self.directory / "cases.json")
        rows = [dict(kind="test", file=str(ROOT / file), module="Mod", name="test name",
                     run_id="current", status="passed") for file in self.files]
        end = dict(kind="suite", tests=len(rows), run_id="current", times_us={"run": 10})
        for records, error in [
            (rows, "completed suite"),
            ([rows[0], dict(end, tests=1)], "file inventory"),
            ([dict(rows[0], run_id="earlier"), rows[1], end], "exactly one"),
            ([rows[0], dict(rows[1], status="failed"), end], "non-passing"),
        ]:
            args.history.write_text("".join(json.dumps(row) + "\n" for row in records))
            with self.assertRaisesRegex(ValueError, error):
                test_shards.inventory(args)
            self.assertFalse(args.output.exists())
        args.history.write_text("".join(json.dumps(row) + "\n" for row in [*rows, end]))
        test_shards.inventory(args)
        self.assertEqual(json.loads(args.output.read_text()),
                         [[file, "Mod", "test name", "passed"] for file in self.files])

    def test_exports_are_copied_only_after_evidence_is_checked(self):
        test_shards.verify(self.args)
        self.assertEqual(sorted(path.name for path in self.args.output.iterdir()),
                         ["coverage-1.coverdata", "coverage-2.coverdata"])

    def test_missing_or_duplicate_shards_are_rejected(self):
        path = self.args.input / "coverage-2" / "receipt.json"
        path.unlink()
        with self.assertRaisesRegex(ValueError, "Expected exactly"):
            test_shards.verify(self.args)

    def test_failed_cases_are_rejected_even_if_export_exists(self):
        path = self.args.input / "coverage-1" / "receipt.json"
        receipt = json.loads(path.read_text())
        receipt["cases"][0][-1] = "failed"
        path.write_text(json.dumps(receipt))
        with self.assertRaisesRegex(ValueError, "unsuccessful case"):
            test_shards.verify(self.args)

    def test_tampered_export_and_mismatched_tree_fail(self):
        root = self.args.input / "coverage-1"
        (root / "coverage-1.coverdata").write_text("tampered")
        with self.assertRaisesRegex(ValueError, "digest mismatch"):
            test_shards.verify(self.args)
        receipt = json.loads((root / "receipt.json").read_text())
        receipt["tree"] = "different"
        (root / "receipt.json").write_text(json.dumps(receipt))
        with self.assertRaisesRegex(ValueError, "does not match the plan"):
            test_shards.verify(self.args)


class CoverageComparisonTest(unittest.TestCase):
    def compare(self, serial, partitioned):
        with tempfile.TemporaryDirectory() as scratch:
            a, b = (Path(scratch) / name for name in ("serial.json", "partitioned.json"))
            a.write_text(json.dumps(serial))
            b.write_text(json.dumps(partitioned))
            return subprocess.run([sys.executable, str(ROOT / "scripts/compare_coverage.py"), str(a), str(b)],
                                  cwd=ROOT, text=True, capture_output=True)

    def test_coverage_gains_pass_but_missing_instrumented_lines_do_not(self):
        serial = {"Lemieux.Example": [[10, False]]}
        gained = self.compare(serial, {"Lemieux.Example": [[10, True]]})
        self.assertEqual(gained.returncode, 0, gained.stderr)
        self.assertIn("covered only by the partitioned run", gained.stdout)
        missing = self.compare(serial, {"Lemieux.Example": []})
        self.assertEqual(missing.returncode, 1)
        self.assertIn("line inventories differ", missing.stderr)

    def test_known_variance_requires_the_exact_source_clause(self):
        source = (ROOT / "lib/lemieux/hooks.ex").read_text().splitlines()
        line = next(index for index, text in enumerate(source, 1)
                    if text.strip() == "defp describe(reason), do: inspect(reason)")
        observed = self.compare({"Lemieux.Hooks": [[line, True]]}, {"Lemieux.Hooks": [[line, False]]})
        self.assertEqual(observed.returncode, 0, observed.stderr)
        self.assertIn("structured termination reason", observed.stdout)

        new = self.compare({"Lemieux.Hooks": [[line - 1, True]]}, {"Lemieux.Hooks": [[line - 1, False]]})
        self.assertEqual(new.returncode, 1)
        self.assertIn("unexplained lost lines", new.stderr)


class ReuseEvidenceTest(unittest.TestCase):
    def test_main_observation_matches_a_receipt_from_a_shallow_checkout(self):
        with tempfile.TemporaryDirectory() as scratch:
            upstream, checkout = (Path(scratch) / name for name in ("upstream", "checkout"))

            def git(path, *args):
                return subprocess.check_output(["git", "-C", path, *args], text=True).strip()

            upstream.mkdir()
            git(upstream, "init", "--quiet")
            git(upstream, "config", "user.name", "Validation Test")
            git(upstream, "config", "user.email", "validation@example.invalid")
            git(upstream, "config", "commit.gpgsign", "false")
            git(upstream, "commit", "--quiet", "--allow-empty", "-m", "Base")
            base = git(upstream, "rev-parse", "HEAD")
            git(upstream, "commit", "--quiet", "--allow-empty", "-m", "Squash merge")
            git(upstream, "clone", "--quiet", "--depth=1", upstream.as_uri(), checkout)
            self.assertEqual(git(checkout, "rev-parse", "--is-shallow-repository"), "true")
            source = {"commit": git(checkout, "rev-parse", "HEAD"),
                      "tree": git(checkout, "rev-parse", "HEAD^{tree}")}
            repo = "owner/repo"
            pr = {"number": 4, "merge_commit_sha": source["commit"], "merged_at": "merged",
                  "base": {"ref": "main"}, "head": {"sha": "head", "repo": {"full_name": repo}}}
            run = {"id": 12, "run_attempt": 2, "head_sha": "head", "path": ci_source_receipt.WORKFLOW,
                   "event": "pull_request", "status": "completed", "conclusion": "success",
                   "head_repository": {"full_name": repo}, "html_url": "https://example.invalid/run"}
            receipt = {"schema_version": 1, "tree": source["tree"], "pr": 4, "head": "head",
                       "base": base, "repository": repo, "run": 12, "attempt": 2}

            def download(*args):
                (Path(args[-1]) / "source-receipt.json").write_text(json.dumps(receipt))

            responses = [[pr], {"workflow_runs": [run]},
                         {"artifacts": [{"name": "source-receipt", "expired": False}]}]
            with (patch.dict("os.environ", {"GITHUB_REPOSITORY": repo}),
                  patch.object(ci_source_receipt, "identity", return_value=source),
                  patch.object(ci_source_receipt, "git", side_effect=lambda *args: git(checkout, *args)),
                  patch.object(ci_source_receipt, "api", side_effect=responses),
                  patch.object(ci_source_receipt, "gh", side_effect=download)):
                self.assertEqual(ci_source_receipt.observe(), (run["html_url"], 2))

    def test_main_observation_requires_exact_tree_base_and_attempt(self):
        run = {"id": 12, "run_attempt": 2}
        pr = {"number": 4, "head": {"sha": "head"}}
        receipt = {"schema_version": 1, "tree": "merge", "pr": 4, "head": "head", "base": "parent",
                   "repository": "owner/repo", "run": 12, "attempt": 2}
        check = ci_source_receipt.matching_receipt
        self.assertTrue(check(receipt, run, pr, {"tree": "merge"}, "parent", "owner/repo"))
        self.assertFalse(check(receipt, run, pr, {"tree": "different"}, "parent", "owner/repo"))
        self.assertFalse(check(receipt, run, pr, {"tree": "merge"}, "new-parent", "owner/repo"))
        self.assertFalse(check(receipt, {**run, "run_attempt": 3}, pr, {"tree": "merge"}, "parent", "owner/repo"))

    def test_promotion_qualifies_successful_same_source_main_dispatch_only(self):
        expected = {"repository": "owner/repo", "source": "source"}
        run = {"head_repository": {"full_name": "owner/repo"}, "path": release_promotion.WORKFLOW,
               "head_branch": "main", "head_sha": "source", "event": "workflow_dispatch",
               "status": "completed", "conclusion": "success"}
        self.assertTrue(release_promotion.matching_run(run, expected))
        for override in [{"event": "pull_request"}, {"head_branch": "feature"},
                         {"head_sha": "different"}, {"conclusion": "failure"},
                         {"head_repository": {"full_name": "fork/repo"}}]:
            self.assertFalse(release_promotion.matching_run({**run, **override}, expected))

    def test_promotion_receipt_binds_attempt_plan_and_latest_archive(self):
        with tempfile.TemporaryDirectory() as scratch:
            directory = Path(scratch)
            plan = directory / "upgrade-plan.exs"
            plan.write_text("reviewed")
            previous = directory / "previous"
            previous.write_text("hash  lmx_linux.tar.gz\n")
            expected = {"plan_sha256": release_promotion.sha256(plan), "source": "source"}
            candidate = {"previous": "1.2.2", "archives_from": {"lmx_linux.tar.gz": "hash"}}
            receipt = {**expected, **candidate, "run": 5, "attempt": 1}
            run = {"id": 5, "run_attempt": 1}
            verify = release_promotion.verify_receipt
            with patch.object(release_promotion, "candidate_identity", return_value=candidate):
                verify(receipt, run, expected, directory, previous)
                with self.assertRaisesRegex(release_promotion.ReleaseError, "active run attempt"):
                    verify(receipt, {**run, "run_attempt": 2}, expected, directory, previous)
                previous.write_text("different  lmx_linux.tar.gz\n")
                with self.assertRaisesRegex(release_promotion.ReleaseError, "latest stable archives changed"):
                    verify(receipt, run, expected, directory, previous)


if __name__ == "__main__":
    unittest.main()
