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


# StoreFloor's table: one row per floor a store was raised to.
def floor_store(path, floors):
    with contextlib.closing(sqlite3.connect(path)) as db:
        db.execute("CREATE TABLE store_floor (floor INTEGER PRIMARY KEY CHECK (floor > 0))")
        db.executemany("INSERT INTO store_floor (floor) VALUES (?)", [(floor,) for floor in floors])
        db.commit()


MARKS = {
    "config.toml": 2,
    "machine.toml": 2,
    "memory.db": frozenset(),
    "coding.db": frozenset({2}),
    "history.db": frozenset(),
}


class RollbackTest(unittest.TestCase):
    def test_missing_receipts_and_same_build_replays_cannot_pass(self):
        with self.assertRaises(ValueError):
            drill.receipt("rollback", "started")
        with self.assertRaises(ValueError):
            drill.compare(["a" * 40] * 4, [CANDIDATE, TARGET, CANDIDATE, CANDIDATE])

    def test_the_target_reports_its_build_and_what_it_did_with_the_coding_store(self):
        for outcome in ("opened", "refused:2"):
            said = f"verified-rollback {'b' * 40} coding.db={outcome}\n"
            self.assertEqual(drill.receipt("rollback", said), ("b" * 40, outcome))
        for said in ("b" * 40, "b" * 40 + " computer notice", "b" * 40 + " coding.db=refused"):
            with self.subTest(said=said), self.assertRaises(ValueError):
                drill.receipt("rollback", f"verified-rollback {said}\n")

    def test_only_the_refusal_the_target_expected_in_its_own_words_is_an_allowed_error(self):
        said = "coding.db was last opened by a newer Fermix: reading it needs migration 2."
        logged = f"10:00:00.000 [error] coding agents: Code is unavailable here. {said} (/h/coding.db)"
        other = "10:00:01.000 [error] memory.db did not open"
        self.assertEqual(drill.unexpected_errors(f"{logged}\nrollback-refusal {said}\n"), [])
        self.assertEqual(drill.unexpected_errors(f"{logged}\n"), [logged])
        self.assertEqual(drill.unexpected_errors(f"{logged}\n{other}\nrollback-refusal {said}\n"), [other])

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

    def test_a_store_holds_a_set_of_floors_and_a_store_without_the_table_is_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "coding.db"
            floor_store(path, [21, 2])
            self.assertEqual(drill.store_floor(path), frozenset({2, 21}))
            empty = Path(tmp) / "memory.db"
            floor_store(empty, [])
            self.assertEqual(drill.store_floor(empty), frozenset())
            bare = Path(tmp) / "history.db"
            with contextlib.closing(sqlite3.connect(bare)) as db:
                db.execute("CREATE TABLE coding_turns(id TEXT)")
            with self.assertRaisesRegex(ValueError, "no store floor"):
                drill.store_floor(bare)

    def test_every_store_the_home_holds_is_marked(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            (home / "device").mkdir()
            floor_store(home / "memory.db", [])
            floor_store(home / "device/coding.db", [2])
            floor_store(home / "device/history.db", [])
            found = drill.marks(home)
        self.assertEqual(found, dict(MARKS, **{"config.toml": 0, "machine.toml": 0}))

    def test_the_candidate_stamps_both_settings_files(self):
        drill.stamped(MARKS)
        with self.assertRaisesRegex(ValueError, "machine.toml"):
            drill.stamped(dict(MARKS, **{"machine.toml": 0}))

    def test_a_lowered_stamp_or_a_removed_floor_does_not_pass(self):
        drill.never_lowered(MARKS, dict(MARKS, **{"config.toml": 3, "coding.db": frozenset({2, 21})}))
        for name in ("config.toml", "machine.toml"):
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, name):
                drill.never_lowered(MARKS, dict(MARKS, **{name: 1}))
        with self.assertRaisesRegex(ValueError, r"coding.db lost floor\(s\) \[2\]"):
            drill.never_lowered(MARKS, dict(MARKS, **{"coding.db": frozenset({21})}))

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
