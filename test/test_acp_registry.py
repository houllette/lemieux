"""Registry distribution metadata must match the actual release archive layout."""
import importlib.util
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


SPEC = importlib.util.spec_from_file_location(
    "acp_registry", Path(__file__).resolve().parents[1] / "scripts" / "acp_registry.py"
)
registry = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(registry)


class AcpRegistryTest(unittest.TestCase):
    def test_versioned_archives_checksums_and_platform_launchers(self):
        expected = {
            "darwin-aarch64": ("lmx_macos_silicon.tar.gz", "./bin/lmx", "ab" * 32),
            "darwin-x86_64": ("lmx_macos.tar.gz", "./bin/lmx", "cd" * 32),
            "linux-x86_64": ("lmx_linux.tar.gz", "./bin/lmx", "ef" * 32),
            "windows-x86_64": ("lmx_windows.tar.gz", "./bin/lmx.cmd", "01" * 32),
        }
        sums = "\n".join(f"{digest}  {name}" for name, _, digest in expected.values())
        entry = registry.build_entry("1.2.3", sums, registry.PLATFORMS)
        binary = entry["distribution"]["binary"]
        self.assertEqual(set(binary), set(expected))
        for platform, (archive, command, digest) in expected.items():
            self.assertEqual(binary[platform], {
                "archive": f"https://github.com/houllette/lemieux/releases/download/v1.2.3/{archive}",
                "sha256": digest, "cmd": command, "args": ["acp"],
            })
        self.assertEqual(entry["license_url"], "https://github.com/houllette/lemieux/blob/main/LICENSE")

    def test_partial_platform_coverage_only_declares_available_archives(self):
        entry = registry.build_entry("1.2.3", f"{'ab' * 32} *lmx_macos_silicon.tar.gz", ["darwin-aarch64"])
        self.assertEqual(set(entry["distribution"]["binary"]), {"darwin-aarch64"})

    def test_selects_only_requested_platforms_from_the_full_signed_manifest(self):
        sums = "\n".join(f"{'ab' * 32}  {name}" for name, _ in registry.PLATFORMS.values())
        selected = ["darwin-aarch64", "linux-x86_64"]
        entry = registry.build_entry("1.2.3", sums, selected)
        self.assertEqual(set(entry["distribution"]["binary"]), set(selected))

    def test_cli_requires_platform_selection_before_writing_an_entry(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            sums = root / "SHA256SUMS"
            sums.write_text(f"{'ab' * 32}  lmx_macos_silicon.tar.gz\n")
            result = subprocess.run(
                [sys.executable, registry.__file__, "--version", "1.2.3",
                 "--checksums", str(sums), "--output", str(root)],
                capture_output=True, text=True,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("--platform", result.stderr)
            self.assertFalse((root / "lemieux").exists())

    def test_selection_requires_a_checksum_for_each_requested_platform(self):
        sums = f"{'ab' * 32} *lmx_macos_silicon.tar.gz"
        with self.assertRaisesRegex(ValueError, "lmx_linux.tar.gz"):
            registry.build_entry("1.2.3", sums, ["darwin-aarch64", "linux-x86_64"])

    def test_invalid_or_ambiguous_release_metadata_is_rejected(self):
        for version, checksums in [
            ("latest", f"{'ab' * 32} lmx_linux.tar.gz"),
            ("1.2.3", "broken lmx_linux.tar.gz"),
            ("1.2.3", f"{'ab' * 32} unknown.tar.gz"),
            ("1.2.3", f"{'ab' * 32} lmx_linux.tar.gz\n{'cd' * 32} lmx_linux.tar.gz"),
        ]:
            with self.subTest(version=version, checksums=checksums), self.assertRaises(ValueError):
                registry.build_entry(version, checksums, ["linux-x86_64"])


if __name__ == "__main__":
    unittest.main()
