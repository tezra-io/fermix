#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""A rollback rehearsal needs real, different builds and unchanged coding records."""

import contextlib
import os
import sqlite3
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import verify_coding_rollback as drill


CANDIDATE = ("computer", "notice", "memory", "coding")
TARGET = (None, None, "memory", "coding")


# StoreFloor's table: one row per floor a store was raised to.
def floor_store(path, floors):
    with contextlib.closing(sqlite3.connect(path)) as db:
        db.execute("CREATE TABLE store_floor (floor INTEGER PRIMARY KEY CHECK (floor > 0))")
        db.executemany("INSERT INTO store_floor (floor) VALUES (?)", [(floor,) for floor in floors])
        db.commit()


def upgraded_home(root):
    """A rehearsal root holding an upgraded home with the three stores, and the fixtures' modules."""
    (root / "home/device").mkdir(parents=True)
    (root / "modules").mkdir()
    for store in drill.STORES.values():
        floor_store(root / "home" / store, [])
    for name in ("config.toml", "machine.toml"):
        (root / "home" / name).write_text("[fermix_core.settings]\ngeneration = 2\n", encoding="utf-8")
    return root


def held(store, output):
    """A target stage that finds the unknown floor in `store` of its copy, and says `output`."""

    def stage(copy, _engine, _stage):
        found = drill.store_floor(copy / "home" / drill.STORES[store])
        if found != {drill.UNKNOWN_FLOOR}:
            raise AssertionError(f"{store} holds {sorted(found)}")
        return output

    return stage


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

    # The target reports each store it opened or refused; one that cannot read
    # memory.db does not start, and so reports that store alone.
    def test_the_target_reports_its_build_and_what_it_did_with_each_store(self):
        for stores, outcomes in (
            ("memory.db=opened coding.db=opened history.db=opened", ("opened", "opened", "opened")),
            ("memory.db=opened coding.db=refused:2 history.db=refused:3", ("opened", "refused:2", "refused:3")),
            ("memory.db=refused:90", ("refused:90", "", "")),
        ):
            said = f"verified-rollback {'b' * 40} {stores}\n"
            self.assertEqual(drill.receipt("rollback", said), ("b" * 40, *outcomes))
        for said in (
            "b" * 40,
            "b" * 40 + " computer notice",
            "b" * 40 + " coding.db=opened",
            "b" * 40 + " memory.db=opened coding.db=opened",
            "b" * 40 + " memory.db=opened",
            "b" * 40 + " memory.db=refused:90 coding.db=opened history.db=opened",
            "b" * 40 + " memory.db=opened coding.db=refused history.db=opened",
        ):
            with self.subTest(said=said), self.assertRaises(ValueError):
                drill.receipt("rollback", f"verified-rollback {said}\n")

    # A release whose memory.db the target cannot read has no target to rehearse:
    # it is its own rollback floor, and rollback_target.json must say so.
    def test_a_target_that_cannot_start_on_the_home_says_the_candidate_is_its_own_floor(self):
        rollback = drill.Stage("b" * 40, ("refused:90", "", ""), MARKS, TARGET)
        with self.assertRaisesRegex(ValueError, "raises_memory_floor"):
            drill.started(rollback)
        drill.started(drill.Stage("b" * 40, ("opened", "opened", "opened"), MARKS, TARGET))

    def test_a_target_file_that_names_no_target_stops_the_rehearsal_with_its_notice(self):
        argv = ["verify_coding_rollback.py", "/engines/a", "/engines/b", "/engines/c"]
        with mock.patch("sys.argv", argv), mock.patch.object(drill.rollback_target, "load", return_value="why none"):
            with self.assertRaisesRegex(SystemExit, "why none"):
                drill.main()

    def test_the_source_tree_reports_no_commit_and_a_packaged_engine_must(self):
        said = "verified-upgrade  computer notice\n"
        self.assertEqual(drill.receipt("upgrade", said, drill.SOURCE.commit), ("", "computer", "notice"))
        with self.assertRaises(ValueError):
            drill.receipt("upgrade", said)

    def test_only_the_refusal_the_target_expected_in_its_own_words_is_an_allowed_error(self):
        said = "coding.db was last opened by a newer Fermix: reading it needs migration 2."
        logged = f"10:00:00.000 [error] coding harnesses: Code is unavailable here. {said} (/h/coding.db)"
        other = "10:00:01.000 [error] memory.db did not open"
        self.assertEqual(drill.unexpected_errors(f"{logged}\nrollback-refusal {said}\n"), [])
        self.assertEqual(drill.unexpected_errors(f"{logged}\n"), [logged])
        self.assertEqual(drill.unexpected_errors(f"{logged}\n{other}\nrollback-refusal {said}\n"), [other])

    def test_the_source_tree_runs_with_the_callers_toolchain_and_a_home_of_its_own(self):
        root = Path("/fixture-root")
        source = drill.stage_env(root, drill.SOURCE)
        packaged = drill.stage_env(root, drill.Engine(("engine", "eval")))
        for env in (source, packaged):
            self.assertEqual((env["HOME"], env["FERMIX_HOME"]), (str(root), str(root / "home")))
        self.assertEqual((source["PATH"], source["MIX_ENV"]), (os.environ["PATH"], "test"))
        self.assertEqual(packaged["PATH"], "/bin:/usr/bin")
        self.assertNotIn("MIX_ENV", packaged)

    def test_a_source_stage_may_wait_for_the_build_lock_and_say_nothing_else(self):
        waited = "\x1b[31m\x1b[0mWaiting for lock on the build directory (held by process 52896)\x1b[0m\n"
        warned = "warning: FermixCore.Coding.Journal.read/1 is undefined\n"
        self.assertEqual(drill.stage_stderr(waited, drill.SOURCE), "")
        self.assertEqual(drill.stage_stderr(waited + warned, drill.SOURCE), warned)
        self.assertEqual(drill.stage_stderr(waited, drill.Engine(("engine", "eval"))), waited)

    def test_the_seed_is_read_by_its_line_beside_the_apps_mix_names_while_it_waits(self):
        waited = "==> fermix_nif\n==> fermix_core\nbaseline-ready \n"
        with mock.patch.object(drill, "run", return_value=waited):
            drill.seeded(Path("/fixture-root"), drill.SOURCE, "", "source tree")
        with mock.patch.object(drill, "run", return_value="==> fermix_core\nbaseline-ready " + "b" * 40 + "\n"):
            with self.assertRaisesRegex(ValueError, "must run on the rollback target"):
                drill.seeded(Path("/fixture-root"), drill.SOURCE, "a" * 40, "v1.0.0")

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

    def test_the_target_must_refuse_each_store_holding_an_unknown_floor_and_change_nothing(self):
        refusal = "rollback-refusal it was last opened by a newer Fermix\n"
        outcomes = {
            "coding.db": ("memory.db=opened coding.db=refused:9001 history.db=opened", refusal),
            "history.db": ("memory.db=opened coding.db=opened history.db=refused:9001", ""),
            "memory.db": ("memory.db=refused:9001", refusal),
        }
        for store, (said, logged) in outcomes.items():
            with self.subTest(store=store), tempfile.TemporaryDirectory() as tmp:
                root = upgraded_home(Path(tmp))
                output = f"verified-rollback  {said}\n{logged}"
                with mock.patch.object(drill, "run", side_effect=held(store, output)) as ran:
                    self.assertEqual(drill.refused_by_unknown_floor(root, drill.SOURCE, store), store)
                self.assertEqual(ran.call_args.args[2], "rollback")

    def test_a_target_that_opens_a_store_holding_an_unknown_floor_does_not_pass(self):
        opened = "verified-rollback  memory.db=opened coding.db=opened history.db=opened\n"
        for store in ("coding.db", "history.db"):
            with self.subTest(store=store), tempfile.TemporaryDirectory() as tmp:
                root = upgraded_home(Path(tmp))
                with mock.patch.object(drill, "run", side_effect=held(store, opened)):
                    with self.assertRaisesRegex(ValueError, f"opened a {store} holding floor 9001"):
                        drill.refused_by_unknown_floor(root, drill.SOURCE, store)

    def test_a_target_that_changes_what_it_refused_does_not_pass(self):
        cases = {
            "history.db": ("device/history.db", "memory.db=opened coding.db=opened history.db=refused:9001\n"),
            "memory.db": ("machine.toml", "memory.db=refused:9001\nrollback-refusal newer\n"),
        }
        for store, (changed, said) in cases.items():
            with self.subTest(store=store), tempfile.TemporaryDirectory() as tmp:
                root = upgraded_home(Path(tmp))

                def changes(copy, _engine, _stage, changed=changed, said=said):
                    with open(copy / "home" / changed, "ab") as file:
                        file.write(b"\n")
                    return f"verified-rollback  {said}"

                with mock.patch.object(drill, "run", side_effect=changes):
                    with self.assertRaisesRegex(ValueError, f"changed the home after refusing {store}"):
                        drill.refused_by_unknown_floor(root, drill.SOURCE, store)

    def test_a_target_that_refuses_coding_db_must_refuse_a_one_shot_run(self):
        said = "verified-rollback  memory.db=opened coding.db=refused:9001 history.db=opened\n"
        with tempfile.TemporaryDirectory() as tmp:
            root = upgraded_home(Path(tmp))
            with mock.patch.object(drill, "run", side_effect=held("coding.db", said)):
                with self.assertRaisesRegex(ValueError, "without refusing a one-shot run"):
                    drill.refused_by_unknown_floor(root, drill.SOURCE, "coding.db")

    # On one build the target's registry is the candidate's own, so the source
    # run takes a key from each table and a value from each guard of it, and
    # the settings step has something the target lacks to write.
    def test_the_source_tree_rehearses_against_its_own_registry_less_a_key_and_a_value_each(self):
        registry = {
            "config.toml": {
                "files": {"a": ["x", "y"], "b": "any", "c": ["z"]},
                "guards": {"a": {"x": {"values": ["p", "q"], "refuse": False},
                                 "y": {"each": {"values": ["r", "s"]}, "refuse": True}, "z": {"refuse": False}}},
            }
        }
        self.assertEqual(
            drill.older(registry),
            {
                "config.toml": {
                    "files": {"a": ["x"], "b": "any", "c": []},
                    "guards": {"a": {"x": {"values": ["p"], "refuse": False},
                                     "y": {"each": {"values": ["r"]}, "refuse": True}, "z": {"refuse": False}}},
                }
            },
        )

    def test_what_the_settings_step_kept_is_named_and_the_source_run_needs_each_kind(self):
        written = [
            {"kind": "key", "file": "machine.toml", "table": "t", "key": "k", "raw": "true"},
            {"kind": "value", "file": "config.toml", "table": "u", "key": "v", "raw": '"w"'},
            {"kind": "record", "file": "config.toml", "table": "p", "key": "primary", "raw": "true",
             "entry": {"path": ["p"], "key": "primary", "action": "refuse"}},
        ]
        self.assertEqual(
            drill.kept_settings(written, every_kind=True),
            'key machine.toml [t] k = true, value config.toml [u] v = "w", '
            "record config.toml [p] primary = true ([p] primary refuse)",
        )
        self.assertEqual(drill.kept_settings(written[2:], every_kind=False), "record config.toml [p] primary = true ([p] primary refuse)")
        with self.assertRaisesRegex(ValueError, "key, value"):
            drill.kept_settings(written[2:], every_kind=True)
        off = dict(written[2], entry={"path": ["p", "q.r"], "key": "k", "action": "off", "switch": "enabled"})
        self.assertEqual(
            drill.kept_settings([off], every_kind=False),
            'record config.toml [p] primary = true (["p", "q.r"] k off enabled)',
        )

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
