#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""A release names its rollback target, or says why no older release reads its data."""

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import rollback_target

COMMIT = "0123456789abcdef0123456789abcdef01234567"
NONE = {"first_floor_aware": None, "raises_memory_floor": None, "tag": None, "commit": None}
OWN = {"version": "0.24.0", "floor": 90}


class RollbackTargetTest(unittest.TestCase):
    def write(self, tmp, fields):
        path = Path(tmp) / "rollback_target.json"
        path.write_text(json.dumps(fields), encoding="utf-8")
        return path

    def target(self, **fields):
        with tempfile.TemporaryDirectory() as tmp:
            return rollback_target.load(self.write(tmp, dict(NONE, **fields)))

    def test_a_named_release_is_the_target(self):
        found = self.target(tag="v0.23.0", commit=COMMIT)
        self.assertEqual(found, {"tag": "v0.23.0", "commit": COMMIT})

    def test_the_first_floor_aware_release_has_no_target(self):
        said = self.target(first_floor_aware="0.23.0")
        self.assertIn("0.23.0", said)
        self.assertIn("first floor-aware release", said)

    # An older engine cannot start on a memory.db holding a floor it lacks, so a
    # release that raises one is its own floor: it names its version and that floor.
    def test_a_release_that_raises_a_memory_floor_has_no_target(self):
        said = self.target(raises_memory_floor=OWN)
        self.assertNotIn("first floor-aware release", said)
        self.assertIn("0.24.0", said)
        self.assertIn("memory.db floor 90", said)

    def test_a_release_that_names_no_target_is_refused(self):
        with self.assertRaisesRegex(ValueError, "names no rollback target"):
            self.target()

    def test_a_target_beside_the_first_floor_aware_claim_is_refused(self):
        with self.assertRaisesRegex(ValueError, "first floor-aware"):
            self.target(first_floor_aware="0.23.0", tag="v0.23.0", commit=COMMIT)

    def test_a_raised_memory_floor_beside_a_target_or_the_first_claim_is_refused(self):
        for fields in ({"tag": "v0.23.0", "commit": COMMIT}, {"first_floor_aware": "0.23.0"}):
            with self.subTest(fields=fields), self.assertRaisesRegex(ValueError, "raises a memory.db floor"):
                self.target(raises_memory_floor=OWN, **fields)

    def test_a_raised_memory_floor_of_another_shape_is_refused(self):
        for own in (
            {"version": "v0.24.0", "floor": 90},
            {"version": "0.24.0", "floor": 0},
            {"version": "0.24.0", "floor": "90"},
            {"version": "0.24.0", "floor": True},
            {"version": "0.24.0"},
            dict(OWN, store="memory.db"),
            "0.24.0",
            True,
        ):
            with self.subTest(own=own), self.assertRaisesRegex(ValueError, "raises_memory_floor"):
                self.target(raises_memory_floor=own)

    def test_a_tag_or_commit_of_another_shape_is_refused(self):
        for tag, commit in (("0.23.0", COMMIT), ("v0.23.0", "abc123"), ("v0.23.0", None)):
            with self.subTest(tag=tag, commit=commit), self.assertRaises(ValueError):
                self.target(tag=tag, commit=commit)

    def test_the_first_floor_aware_claim_names_its_own_version(self):
        for first in (True, False, "", "v0.23.0", "0.23", 1):
            with self.subTest(first=first), self.assertRaisesRegex(ValueError, "its own version, or is null"):
                self.target(first_floor_aware=first)

    def test_another_field_or_a_missing_one_is_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            for fields in (dict(NONE, first_floor_aware="0.23.0", reader="v0.22.1"), {"first_floor_aware": "0.23.0"}):
                with self.subTest(fields=fields), self.assertRaisesRegex(ValueError, "nothing else"):
                    rollback_target.load(self.write(tmp, fields))

    # The release job rehearses only when the script prints a tag, and checks
    # the claim against the code when it prints an empty line.
    def test_the_script_prints_an_empty_line_and_a_notice_when_no_older_release_reads_the_data(self):
        with tempfile.TemporaryDirectory() as tmp:
            for fields, notice in (
                (dict(NONE, first_floor_aware="0.23.0"), "first floor-aware"),
                (dict(NONE, raises_memory_floor=OWN), "memory.db floor 90"),
            ):
                path = self.write(tmp, fields)
                run = subprocess.run(
                    [sys.executable, str(rollback_target.HERE / "rollback_target.py"), str(path)],
                    capture_output=True, text=True, check=False,
                )
                with self.subTest(notice=notice):
                    self.assertEqual((run.returncode, run.stdout), (0, "\n"))
                    self.assertIn("::notice::", run.stderr)
                    self.assertIn(notice, run.stderr)
            path = self.write(tmp, dict(NONE, tag="v0.23.0", commit=COMMIT))
            run = subprocess.run(
                [sys.executable, str(rollback_target.HERE / "rollback_target.py"), str(path)],
                capture_output=True, text=True, check=False,
            )
            self.assertEqual((run.returncode, run.stdout, run.stderr), (0, "v0.23.0\n", ""))

    # A release that raises a floor or the settings generation may be cut only
    # once its target is published, so the checked-in file may still name none.
    def test_the_checked_in_file_names_a_target_or_waits_for_one(self):
        try:
            rollback_target.load(rollback_target.HERE / "rollback_target.json")
        except ValueError as error:
            self.assertIn("names no rollback target", str(error))


if __name__ == "__main__":
    unittest.main()
