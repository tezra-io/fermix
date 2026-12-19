#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""A rollback rehearsal needs real, different builds and unchanged coding records."""

import contextlib
import sqlite3
import tempfile
import unittest
from pathlib import Path

import verify_coding_rollback as drill


CANDIDATE = ("computer", "notice", "memory", "coding")
TARGET = (None, None, "memory", "coding")


def floor_store(path, floor):
    with contextlib.closing(sqlite3.connect(path)) as db:
        db.execute("CREATE TABLE store_floor(singleton INTEGER PRIMARY KEY, floor INTEGER NOT NULL)")
        db.execute("INSERT INTO store_floor VALUES (1, ?)", (floor,))
        db.commit()


class RollbackTest(unittest.TestCase):
    def test_missing_receipts_and_same_build_replays_cannot_pass(self):
        with self.assertRaises(ValueError):
            drill.receipt("rollback", "started")
        with self.assertRaises(ValueError):
            drill.compare(["a" * 40] * 4, [CANDIDATE, TARGET, CANDIDATE, CANDIDATE])

    def test_the_target_reports_its_build_alone(self):
        self.assertEqual(drill.receipt("rollback", "verified-rollback " + "b" * 40 + "\n"), ("b" * 40,))
        with self.assertRaises(ValueError):
            drill.receipt("rollback", "verified-rollback " + "b" * 40 + " computer notice\n")

    def test_the_same_labels_on_another_execution_host_do_not_pass(self):
        commits = ["a" * 40, "b" * 40, "a" * 40, "a" * 40]
        records = [CANDIDATE, TARGET, CANDIDATE, CANDIDATE]
        drill.compare(commits, records)
        with self.assertRaises(ValueError):
            drill.compare(commits, records[:3] + [("other", "notice", "memory", "coding")])

    def test_coding_records_the_target_changed_do_not_pass(self):
        commits = ["a" * 40, "b" * 40, "a" * 40, "a" * 40]
        with self.assertRaisesRegex(ValueError, "coding record"):
            drill.compare(commits, [CANDIDATE, (None, None, "memory", "other"), CANDIDATE, CANDIDATE])

    def test_a_settings_stamp_is_read_from_its_own_table(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "config.toml"
            self.assertEqual(drill.settings_stamp(path), 0)
            path.write_text("[fermix_core.agent]\ngeneration = 9\n", encoding="utf-8")
            self.assertEqual(drill.settings_stamp(path), 0)
            path.write_text(
                "# Managed by Fermix\n\n[fermix_core.settings]\ngeneration = 2\n\n"
                "[fermix_core.agent]\nname = \"Orchard\"\n",
                encoding="utf-8",
            )
            self.assertEqual(drill.settings_stamp(path), 2)
            path.write_text("[fermix_core.settings]\ngeneration = \"two\"\n", encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "not a whole number"):
                drill.settings_stamp(path)

    def test_a_store_floor_is_read_and_a_store_without_one_is_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "coding.db"
            floor_store(path, 2)
            self.assertEqual(drill.store_floor(path), 2)
            bare = Path(tmp) / "memory.db"
            with contextlib.closing(sqlite3.connect(bare)) as db:
                db.execute("CREATE TABLE coding_turns(id TEXT)")
            with self.assertRaisesRegex(ValueError, "no store floor"):
                drill.store_floor(bare)

    def test_the_candidate_stamps_both_settings_files(self):
        drill.stamped({"config.toml": 2, "machine.toml": 2, "memory.db": 0, "coding.db": 2})
        with self.assertRaisesRegex(ValueError, "machine.toml"):
            drill.stamped({"config.toml": 2, "machine.toml": 0, "memory.db": 0, "coding.db": 2})

    def test_a_stamp_or_floor_the_target_lowered_does_not_pass(self):
        before = {"config.toml": 2, "machine.toml": 2, "memory.db": 0, "coding.db": 2}
        drill.never_lowered(before, dict(before, **{"config.toml": 3}))
        for name in before:
            lowered = dict(before, **{name: before[name] - 1})
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, name):
                drill.never_lowered(before, lowered)

    def test_uncheckpointed_writes_cannot_be_skipped_by_an_immutable_read(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "coding.db"
            with contextlib.closing(sqlite3.connect(path)) as db:
                db.execute("PRAGMA journal_mode=WAL")
                db.execute("CREATE TABLE coding_turns(id TEXT)")
                db.execute("INSERT INTO coding_turns VALUES ('pending')")
                db.commit()
                with self.assertRaisesRegex(ValueError, "checkpoint"):
                    drill.snapshot(path)

    def test_added_delivery_rows_change_the_fingerprint(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "memory.db"
            with contextlib.closing(sqlite3.connect(path)) as db:
                db.execute("CREATE TABLE coding_notice_delivery(id TEXT)")
            before = drill.snapshot(path)
            with contextlib.closing(sqlite3.connect(path)) as db:
                db.execute("INSERT INTO coding_notice_delivery VALUES ('again')")
                db.commit()
            self.assertNotEqual(before, drill.snapshot(path))


if __name__ == "__main__":
    unittest.main()
