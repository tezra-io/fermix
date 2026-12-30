#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Release worker verification must run the installed engine's own launcher."""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path


CHECK = Path(__file__).with_name("verify_coding_worker.sh")


class VerifyCodingWorkerTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="code-release-")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name) / "release with spaces"
        self.boot = self.root / "releases/1.2.3/coding.boot"
        self.boot.parent.mkdir(parents=True)
        self.boot.write_bytes(b"placeholder")
        (self.root / "lib/fermix_core-1.2.3/ebin").mkdir(parents=True)
        self.launcher = self.root / "erts-16/bin/erlexec"
        self.launcher.parent.mkdir(parents=True)
        self.launcher.write_text("""#!/bin/sh
set -eu
[ "$0" = "$BINDIR/erlexec" ] || exit 1
if printenv OPENAI_API_KEY >/dev/null; then exit 1; fi
case "$*" in
  *"$ROOTDIR/releases/1.2.3/coding"*"FermixCore.Coding.Executor.Native"*"-extra 1.2.3"*)
    echo "fermix-coding-ok" ;;
  *) exit 9 ;;
esac
""")
        self.launcher.chmod(0o755)

    def run_check(self):
        return subprocess.run(
            ["sh", str(CHECK), self.root, "1.2.3"],
            env={**os.environ, "OPENAI_API_KEY": "test-only"},
            capture_output=True, text=True, timeout=15, check=False,
        )

    def test_receipt_from_installed_worker(self):
        result = self.run_check()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("coding worker", result.stdout)

    # A standalone Mac binary once shipped the Linux listener under this name
    # and passed, since only Linux was asked to start it.
    def test_the_production_probe_starts_the_directory_listener_on_every_system(self):
        body = CHECK.read_text()
        self.assertIn("fermix_watch", body)
        self.assertIn("!ready", body)
        self.assertNotIn("os:type", body)

    def test_missing_boot_script_cannot_pass(self):
        self.boot.unlink()
        result = self.run_check()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("coding.boot", result.stderr)

    def test_failing_worker_and_unconfirmed_exit_are_rejected(self):
        for text in ("exit 1", "echo unconfirmed"):
            with self.subTest(text=text):
                self.launcher.write_text("#!/bin/sh\n" + text + "\n")
                result = self.run_check()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("worker", result.stderr)

    def test_multiple_runtime_versions_are_refused(self):
        other = self.root / "erts-17/bin/erlexec"
        other.parent.mkdir(parents=True)
        other.touch(mode=0o755)
        result = self.run_check()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("exactly one", result.stderr)


if __name__ == "__main__":
    unittest.main()
