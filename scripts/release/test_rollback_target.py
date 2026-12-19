#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""A release names its rollback target, or says it is the first floor-aware release."""

import json
import tempfile
import unittest
from pathlib import Path

import rollback_target

COMMIT = "0123456789abcdef0123456789abcdef01234567"


class RollbackTargetTest(unittest.TestCase):
    def target(self, **fields):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "rollback_target.json"
            path.write_text(json.dumps(fields), encoding="utf-8")
            return rollback_target.load(path)

    def test_a_named_release_is_the_target(self):
        found = self.target(first_floor_aware=False, tag="v0.23.0", commit=COMMIT)
        self.assertEqual(found, {"tag": "v0.23.0", "commit": COMMIT})

    def test_the_first_floor_aware_release_has_no_target(self):
        self.assertIsNone(self.target(first_floor_aware=True, tag=None, commit=None))

    def test_a_release_that_names_no_target_is_refused(self):
        with self.assertRaisesRegex(ValueError, "names no rollback target"):
            self.target(first_floor_aware=False, tag=None, commit=None)

    def test_a_target_beside_the_first_floor_aware_claim_is_refused(self):
        with self.assertRaisesRegex(ValueError, "first floor-aware"):
            self.target(first_floor_aware=True, tag="v0.23.0", commit=COMMIT)

    def test_a_tag_or_commit_of_another_shape_is_refused(self):
        for tag, commit in (("0.23.0", COMMIT), ("v0.23.0", "abc123"), ("v0.23.0", None)):
            with self.subTest(tag=tag, commit=commit), self.assertRaises(ValueError):
                self.target(first_floor_aware=False, tag=tag, commit=commit)

    def test_another_field_is_refused(self):
        with self.assertRaisesRegex(ValueError, "nothing else"):
            self.target(first_floor_aware=True, tag=None, commit=None, reader="v0.22.1")

    # A release that raises a floor or the settings generation may be cut only
    # once its target is published, so the checked-in file may still name none.
    def test_the_checked_in_file_names_a_target_or_waits_for_one(self):
        try:
            rollback_target.load(rollback_target.HERE / "rollback_target.json")
        except ValueError as error:
            self.assertIn("names no rollback target", str(error))


if __name__ == "__main__":
    unittest.main()
