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


class RollbackTest(unittest.TestCase):
    def test_missing_receipts_and_same_build_replays_cannot_pass(self):
        with self.assertRaises(ValueError):
            drill.receipt("rollback", "started")
        with self.assertRaises(ValueError):
            drill.compare(["a" * 40] * 4, [("computer", "notice")] * 4)

    def test_the_same_labels_on_another_execution_host_do_not_pass(self):
        commits = ["a" * 40, "b" * 40, "a" * 40, "a" * 40]
        keys = [("computer", "notice")] * 4
        drill.compare(commits, keys)
        with self.assertRaises(ValueError):
            drill.compare(commits, keys[:3] + [("other", "notice")])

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
