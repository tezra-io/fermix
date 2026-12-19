#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""A release records its settings generation's registry copy, and a tag that ships one unrecorded is refused."""

import json
import tempfile
import unittest
from pathlib import Path

import settings_released

COPY = {"generation": 2, "files": {"config.toml": {"fermix_core.agent": ["name"]}}, "guards": {}}


class SettingsReleasedTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.copy = Path(self.tmp.name) / "registry.json"
        self.released = Path(self.tmp.name) / "released.json"
        self.write(self.copy, COPY)
        self.write(self.released, {})

    def write(self, path, data):
        path.write_text(json.dumps(data), encoding="utf-8")

    def read(self, path):
        return json.loads(path.read_text(encoding="utf-8"))

    def test_recording_adds_the_copy_under_its_generation_once(self):
        self.write(self.released, {"1": {"generation": 1}})
        settings_released.record(self.copy, self.released)
        self.assertEqual(self.read(self.released), {"1": {"generation": 1}, "2": COPY})
        before = self.released.read_text(encoding="utf-8")
        self.assertIn("already", settings_released.record(self.copy, self.released))
        self.assertEqual(self.released.read_text(encoding="utf-8"), before)

    def test_a_released_number_never_takes_another_registry(self):
        self.write(self.released, {"2": dict(COPY, files={})})
        with self.assertRaisesRegex(ValueError, "generation 2 was released with another registry"):
            settings_released.record(self.copy, self.released)
        with self.assertRaisesRegex(ValueError, "generation 2 was released with another registry"):
            settings_released.check(self.copy, self.released)

    def test_a_tag_whose_generation_is_unrecorded_is_refused(self):
        with self.assertRaisesRegex(ValueError, "settings_released.py --record"):
            settings_released.check(self.copy, self.released)
        settings_released.record(self.copy, self.released)
        self.assertIn("generation 2", settings_released.check(self.copy, self.released))

    def test_a_copy_below_a_released_number_is_refused(self):
        self.write(self.released, {"3": dict(COPY, generation=3)})
        for step in (settings_released.record, settings_released.check):
            with self.assertRaisesRegex(ValueError, "generation 3 was released"):
                step(self.copy, self.released)

    def test_files_of_another_shape_are_refused(self):
        self.write(self.copy, {"generation": "2"})
        with self.assertRaisesRegex(ValueError, "whole generation"):
            settings_released.check(self.copy, self.released)
        self.write(self.copy, COPY)
        self.write(self.released, {"two": COPY})
        with self.assertRaisesRegex(ValueError, "by generation number"):
            settings_released.check(self.copy, self.released)

    def test_the_tree_records_nothing_it_has_not_released(self):
        released = self.read(settings_released.RELEASED)
        copy = self.read(settings_released.COPY)
        self.assertTrue(all(int(number) <= copy["generation"] for number in released))


if __name__ == "__main__":
    unittest.main()
