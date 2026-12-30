"""Check the release probe's measurement boundaries without opening a terminal."""
import importlib.util
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("startup", ROOT / "scripts/measure_startup.py")
startup = importlib.util.module_from_spec(spec)
spec.loader.exec_module(startup)


class StartupProbeTest(unittest.TestCase):
    def test_delay_flag_starts_the_loopback_catalog_with_fractional_seconds(self):
        sender = Mock()
        argv = ["measure_startup.py", sys.executable, "--delay-ms", "750"]
        with patch.object(sys, "argv", argv), \
                patch.object(startup.multiprocessing, "get_context") as context, \
                patch.object(startup, "benchmark"):
            context.return_value.Pipe.return_value = (Mock(), sender)
            startup.main()
        process = context.return_value.Process
        self.assertIs(process.call_args.kwargs["target"], startup.metadata)
        self.assertEqual(process.call_args.kwargs["args"], (sender, 0.75))

    def test_only_the_scoped_effort_changes_between_paired_launches(self):
        url = "http://127.0.0.1:1234/v1"
        scoped = startup.settings("xhigh", url)
        provider = scoped["providers"]["codex_pooler"]
        self.assertEqual(provider.pop("effort"), "xhigh")
        self.assertEqual(provider["base_url"], url)
        self.assertEqual(scoped, startup.settings("default", url))
        self.assertNotIn("codex_pooler", startup.settings("direct", url)["providers"])

    def test_first_feedback_loading_frame_and_echo_are_distinct(self):
        times = {}
        with patch.object(startup.os, "write") as write:
            for tick, chunk in enumerate([b"Starting lmx...\r", b"\x1b[?1049h",
                                          b"\x1b[HStarting lmx...\r", b"\x1b[?u"]):
                startup.terminal(chunk, tick, 12, times, True)
            write.assert_not_called()
            self.assertNotIn("loading", times)
            startup.terminal(b"Preparing session", 4, 12, times, True)
            startup.terminal(b"Preparing session", 5, 12, times, True)
            write.assert_called_once_with(12, startup.DRAFT)
            self.assertNotIn("composer", times)
            startup.terminal(b"state=idle:app=lemieux", 6, 12, times, True)
            startup.terminal(startup.DRAFT, 7, 12, times, True)
        self.assertEqual(times, dict(feedback=0, alternate=1, alternate_feedback=2,
                                     keyboard=3, loading=4, idle=6, composer=7))

    def test_a_terminal_that_repaints_after_each_key_records_the_first_echo(self):
        times = {}
        with patch.object(startup.os, "write") as write:
            startup.terminal(b"Preparing session", 1, 12, times, True)
        keys = write.call_args.args[1].decode()
        self.assertNotIn("\r", keys)
        self.assertNotIn("\n", keys)
        for tick, key in enumerate(keys, start=2):
            paint = b"\x1b[32;2H" + key.encode() + b"\x1b[0m"
            startup.terminal(paint, tick, 12, times, True)
        self.assertEqual(times.get("composer"), 2)
        self.assertNotIn("idle", times)

    def test_repeated_or_coalesced_trace_lines_keep_the_first_vm_timestamp(self):
        times, vm = {}, {}
        startup.record_trace(b"ignored\nlmx-startup launcher\nlmx-startup first_frame 123\n"
                             b"lmx-startup preparation 130\n", 200, times, vm)
        startup.record_trace(b"lmx-startup first_frame 300\n", 400, times, vm)
        self.assertEqual(times, dict(launcher=200, first_frame=200, preparation=200))
        self.assertEqual(vm, dict(first_frame=123, preparation=130))

    def test_a_stall_reports_missing_idle_after_the_draft_appeared(self):
        with patch.object(startup.time, "monotonic", side_effect=[0, 1, 2, 26]), \
                patch.object(startup.select, "select", return_value=([12], [], [])), \
                patch.object(startup.os, "read", side_effect=[b"Preparing session", startup.DRAFT]), \
                patch.object(startup.os, "write"):
            with self.assertRaisesRegex(TimeoutError, r"waiting for idle after"):
                startup.observe(12, 13, False)
