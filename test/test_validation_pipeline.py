"""Regression checks for evidence failures that an all-green workflow cannot show."""

import argparse
import json
from pathlib import Path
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


class ReuseEvidenceTest(unittest.TestCase):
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
