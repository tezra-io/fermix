#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pytest>=8"]
# ///
"""Specs for evallib.run_record: a capability run's own record. The writer seals the
plan, journals every trial before and after it runs, and ends the run with a tied
arm; the reader verifies what is on disk and never infers completion. Every run lives
under tmp_path. Run: `uv run bin/test_run_record.py`."""

from __future__ import annotations

import errno
import json
import math
import os
import select
import signal
import subprocess
import sys
from dataclasses import asdict, replace
from datetime import datetime, timezone
from pathlib import Path

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

from evallib import aggregate, session_ids  # noqa: E402
from evallib import run_record as rr  # noqa: E402

RUN_ID = "20261211T160000Z13af21c9"
TASKS = ("cap_tide/low_water", "cap_tide/ferry_note")
ROUTE = "openai/kestrel/high"
# A child that never says it is ready has failed: the bound is generous for a busy box.
READY_WAIT_S = 30


def _clock():
    return datetime(2026, 12, 11, 16, 0, 5, tzinfo=timezone.utc)


def _plan(trials=2):
    return {"runner": "capability", "tasks": [{"task_id": t, "restores_home": False}
                                              for t in TASKS], "trials": trials,
            "tasks_hash": _SAME["tasks_hash"]}


def _trial(task_id, success=1.0, grader_detail=""):
    return aggregate.score_trial(task_id, task_success=success, safety_ok=None, cost=0.25,
                                 duration_ms=1840.0, tokens=96, tool_calls=2, status="ok",
                                 trace_id="tr-7", grader_detail=grader_detail,
                                 status_detail="")


def _arm():
    return {"arm": "fermix", "config_id": ROUTE, "suite": "cap_tide", "k": 2,
            "threshold": 1.0, "valid": True,
            "tasks": {t: {"mean_success": 1.0, "pass_hat_k": 1.0, "n": 2} for t in TASKS}}


# The identity a run read again as it finalized: nothing moved while it ran.
_SAME = {"repo": {"sha": "4c" * 20, "dirty_digest": "clean"}, "tasks_hash": "a1b2c3d4e5f60718",
         "differs": [], "error": None}


def _verdict(code=0):
    return {"exit": code, "release_gate": {"passed": code == 0, "reasons": []}}


def _create(root: Path, run_id=RUN_ID, trials=2):
    return rr.create(str(root), run_id, _plan(trials), clock=_clock)


def _run_trials(record, trials=2):
    for task_id in TASKS:
        for i in range(trials):
            record.trial_started(task_id, i)
            record.trial_terminal(task_id, i, _trial(task_id), [ROUTE])


def _finished(root: Path, run_id=RUN_ID) -> str:
    with _create(root, run_id) as record:
        record.start()
        _run_trials(record)
        record.finish(rr.FINISHED, meta={"run_id": run_id}, score={"mean_task_success": 1.0},
                      problems=[], verdict=_verdict(), identity=_SAME, arm_name=rr.ARM,
                      arm=_arm())
        return record.run_dir


def _lines(run_dir: str) -> list[dict]:
    with open(os.path.join(run_dir, rr.JOURNAL), encoding="utf-8") as fh:
        return [json.loads(line) for line in fh.read().splitlines()]


def _rewrite_journal(run_dir: str, lines: list[dict], tail: bytes = b"") -> None:
    data = b"".join(json.dumps(line).encode() + b"\n" for line in lines) + tail
    with open(os.path.join(run_dir, rr.JOURNAL), "wb") as fh:
        fh.write(data)


# --- ids (session_ids defines a run id for every runner) ---------------------------

def test_a_new_run_id_is_its_start_second_and_a_random_suffix():
    assert session_ids.new_run_id(_clock(), "13af21c9") == "20261211T160005Z13af21c9"
    with pytest.raises(ValueError):
        session_ids.new_run_id(_clock(), "13AF21C9")
    with pytest.raises(ValueError):
        session_ids.new_run_id(datetime(2026, 12, 11, 16), "13af21c9")   # naive: not UTC


def test_both_run_id_shapes_read_and_name_their_start():
    start = datetime(2026, 12, 11, 16, 0, tzinfo=timezone.utc)
    assert session_ids.run_started("20261211T160000Z") == start
    assert session_ids.run_started("20261211T160000Z13af21c9") == start
    assert session_ids.is_new_run_id("20261211T160000Z13af21c9")
    assert not session_ids.is_new_run_id("20261211T160000Z")
    for bad in ("20261211T160000Z-13af21c9", "20261211T160000Z13af21", "20261211T160000Z\n",
                "invocations", "", None):
        assert not session_ids.is_run_id(bad) and not session_ids.is_new_run_id(bad)
        with pytest.raises(ValueError):
            session_ids.run_started(bad)


def test_a_run_and_its_invocation_are_named_in_the_one_run_id_shape(tmp_path):
    invocation = "20261211T155900Z5c0ffee1"
    with rr.create(str(tmp_path), RUN_ID, _plan(1), clock=_clock,
                   invocation_id=invocation, component="public") as record:
        assert record.run_id == RUN_ID
    saved = json.loads(Path(tmp_path, RUN_ID, rr.RUN_JSON).read_text())
    assert saved["invocation_id"] == invocation
    for bad in ("20261211T155900Z-5c0ffee1", "20261211T155900Z"):   # dashed; no suffix
        with pytest.raises(ValueError, match="run id"):
            rr.create(str(tmp_path), bad, _plan(1), clock=_clock)
        with pytest.raises(ValueError, match="invocation id"):
            rr.create(str(tmp_path), "20261211T160000Z0000bb01", _plan(1), clock=_clock,
                      invocation_id=bad, component="public")


def test_a_new_run_must_carry_the_suffix(tmp_path):
    with pytest.raises(ValueError):
        rr.create(str(tmp_path), "20261211T160000Z", _plan(), clock=_clock)
    assert os.listdir(tmp_path) == []


def test_a_taken_run_id_is_refused_never_reused(tmp_path):
    run_dir = _finished(tmp_path)
    before = {name: Path(run_dir, name).read_bytes() for name in os.listdir(run_dir)}
    with pytest.raises(rr.RunRecordError, match="never reused"):
        _create(tmp_path)
    assert {name: Path(run_dir, name).read_bytes() for name in os.listdir(run_dir)} == before


# --- the writer -------------------------------------------------------------------

def test_the_plan_is_sealed_before_any_trial(tmp_path):
    with _create(tmp_path) as record:
        with open(os.path.join(record.run_dir, rr.RUN_JSON), encoding="utf-8") as fh:
            sealed = json.load(fh)
        assert sealed["state"] == rr.PLANNED and sealed["plan"] == _plan()
        assert sealed["plan_digest"] == rr.plan_digest(_plan())
        assert Path(record.run_dir, rr.JOURNAL).read_bytes() == b""
        view = rr.read(record.run_dir)
    assert (view.state, view.recorded_state, view.problems) == (rr.UNFINISHED, rr.PLANNED, [])
    assert view.position is None and not view.verified


def test_each_trial_is_journaled_in_sequence_without_its_free_text(tmp_path):
    with _create(tmp_path) as record:
        record.start()
        record.trial_started(TASKS[0], 0)
        record.trial_terminal(TASKS[0], 0,
                              _trial(TASKS[0], grader_detail="pred=keep want=low_water_0712"),
                              [ROUTE])
        record.trial_started(TASKS[0], 1)
        lines = _lines(record.run_dir)
    assert [line["sequence"] for line in lines] == [1, 2, 3]
    assert [line["event"] for line in lines] == [rr.STARTED, rr.TERMINAL, rr.STARTED]
    for line in lines:
        assert line["schema_version"] == rr.RUN_SCHEMA_VERSION == 3 and line["run_id"] == RUN_ID
        assert line["invocation_id"] is None and line["utc"] == "2026-12-11T16:00:05.000Z"
        assert (line["task_id"], line["attempt"]) == (TASKS[0], 0)
    terminal = lines[1]
    assert terminal["routes"] == [ROUTE]
    assert rr.trial_from_fields(terminal["result"]) == _trial(TASKS[0])
    # The grader's words can name the gold answer: they never reach the journal.
    assert "low_water_0712" not in Path(tmp_path, RUN_ID, rr.JOURNAL).read_text()


def test_a_finished_run_ties_its_arm_and_verifies(tmp_path):
    run_dir = _finished(tmp_path)
    view = rr.read(run_dir)
    assert view.verified and view.state == rr.FINISHED and view.problems == []
    assert len(view.terminal_trials) == 4 and view.open_trials == []
    record = view.record
    journal = Path(run_dir, rr.JOURNAL).read_bytes()
    arm = json.loads(Path(run_dir, rr.ARM).read_text())
    assert arm["run_id"] == RUN_ID and arm["plan_digest"] == record["plan_digest"]
    assert arm["journal_digest"] == record["journal"]["sha256"] == rr._sha256(journal)
    assert record["arm"] == {"file": rr.ARM,
                             "sha256": rr._sha256(Path(run_dir, rr.ARM).read_bytes())}
    assert record["journal"]["records"] == 8 and record["verdict"] == _verdict()
    assert record["trials"] == {"planned": 4, "terminal": 4}
    assert record["identity_at_end"] == _SAME
    assert sorted(os.listdir(run_dir)) == [rr.ARM, rr.RUN_JSON, rr.JOURNAL]   # no temp file


def test_the_identity_read_at_the_end_is_recorded_as_given_and_checked_before_any_write(
        tmp_path):
    # A changed or unreadable repo revision is a record: the run still finishes.
    moved = {**_SAME, "repo": {"sha": "5d" * 20, "dirty_digest": "clean"},
             "differs": ["repo.sha"]}
    failed = {**_SAME, "repo": None,
              "error": "repo: RuntimeError: " + "git is not installed " * 40}
    for run_id, identity in (("20261211T160000Z0000aa01", moved),
                             ("20261211T160000Z0000aa02", failed)):
        with _create(tmp_path, run_id) as record:
            record.start()
            _run_trials(record)
            with pytest.raises(ValueError, match="identity_at_end"):
                record.finish(rr.FINISHED, meta={}, score=None, problems=[],
                              verdict=_verdict(), identity={"differs": []}, arm_name=rr.ARM,
                              arm=_arm())
            record.finish(rr.FINISHED, meta={}, score=None, problems=[], verdict=_verdict(),
                          identity=identity, arm_name=rr.ARM, arm=_arm())
        view = rr.read(record.run_dir)
        assert view.verified and view.state == rr.FINISHED      # a record, not a verdict
        kept = view.record["identity_at_end"]
        assert (kept["repo"], kept["differs"]) == (identity["repo"], identity["differs"])
        assert kept["error"] == (None if identity["error"] is None
                                 else identity["error"][:500])


@pytest.mark.parametrize("identity", [
    {**_SAME, "tasks_hash": "0f1e2d3c4b5a6978", "differs": ["tasks_hash"]},     # changed
    {**_SAME, "tasks_hash": "0f1e2d3c4b5a6978"},          # changed, whatever `differs` says
    {**_SAME, "tasks_hash": None, "error": "tasks_hash: OSError: fixture page unreadable"},
])
def test_a_run_never_finishes_with_a_task_set_other_than_the_one_its_plan_sealed(
        tmp_path, identity):
    with _create(tmp_path) as record:
        record.start()
        _run_trials(record)
        with pytest.raises(ValueError, match="task set"):
            record.finish(rr.FINISHED, meta={}, score=None, problems=[], verdict=_verdict(),
                          identity=identity, arm_name=rr.ARM, arm=_arm())
        assert record.state == rr.RUNNING                        # nothing was written
        # The same reading is an invalid run's record, kept as given.
        record.finish(rr.INVALID, meta={}, score=None, problems=["the task set changed"],
                      verdict={"exit": 4, "release_gate": None}, identity=identity,
                      reason=rr.run_reason("invalid_measurement", "the task set changed",
                                           causes=[rr.run_cause("task_set_changed")]))
    view = rr.read(record.run_dir)
    assert view.verified and view.state == rr.INVALID
    assert view.record["identity_at_end"]["tasks_hash"] == identity["tasks_hash"]


def test_a_run_whose_plan_sealed_no_task_set_cannot_finish(tmp_path):
    plan = {name: value for name, value in _plan().items() if name != "tasks_hash"}
    with rr.create(str(tmp_path), RUN_ID, plan, clock=_clock) as record:
        record.start()
        _run_trials(record)
        with pytest.raises(ValueError, match="task set"):
            record.finish(rr.FINISHED, meta={}, score=None, problems=[], verdict=_verdict(),
                          identity=_SAME, arm_name=rr.ARM, arm=_arm())


def test_a_run_cannot_finish_with_a_planned_trial_missing(tmp_path):
    with _create(tmp_path) as record:
        record.start()
        record.trial_started(TASKS[0], 0)
        record.trial_terminal(TASKS[0], 0, _trial(TASKS[0]), [ROUTE])
        with pytest.raises(ValueError, match="no terminal record"):
            record.finish(rr.FINISHED, meta={}, score=None, problems=[], verdict=_verdict(),
                          identity=_SAME, arm_name=rr.ARM, arm=_arm())
        assert record.state == rr.RUNNING


def test_an_interrupted_run_names_its_reason_and_the_trial_it_stopped_on(tmp_path):
    with _create(tmp_path) as record:
        record.start()
        record.trial_started(TASKS[0], 0)
        record.trial_terminal(TASKS[0], 0, _trial(TASKS[0]), [ROUTE])
        record.trial_started(TASKS[0], 1)
        record.interrupt(rr.run_reason("judge_unavailable",
                                       "a required judge result was unavailable"), 4)
        with pytest.raises(ValueError):
            record.trial_terminal(TASKS[0], 1, _trial(TASKS[0]), [ROUTE])
    view = rr.read(os.path.join(tmp_path, RUN_ID))
    assert view.verified and view.state == rr.INTERRUPTED
    assert view.record["reason"] == {
        "kind": "judge_unavailable", "component": "judge", "refs": [],
        "detail": "a required judge result was unavailable",
        "at": {"task_id": TASKS[0], "trial": 1, "attempt": 0}}
    assert view.record["verdict"] == {"exit": 4, "release_gate": None}
    assert view.record["arm"] is None and [t["trial"] for t in view.terminal_trials] == [0]
    assert view.open_trials[0]["trial"] == 1
    assert view.record["identity_at_end"] is None      # no re-read on the interrupt path


def test_a_setup_refusal_ends_only_a_planned_run(tmp_path):
    with _create(tmp_path) as record:
        record.refuse(rr.run_reason("fixture_server", "port 18731 in use"), 3)
    view = rr.read(os.path.join(tmp_path, RUN_ID))
    assert view.verified and view.state == rr.REFUSED and view.terminal_trials == []
    with _create(tmp_path, "20261211T160000Z0badc0de") as record:
        record.start()
        with pytest.raises(ValueError, match="not a transition"):
            record.refuse(rr.run_reason("fixture_server", "late"), 3)


def test_the_run_record_writes_inf_as_null(tmp_path):
    stats = aggregate.aggregate_task([_trial(TASKS[0], success=0.0)], k=1, threshold=1.0,
                                     family="f")
    score = aggregate.aggregate_config(ROUTE, [stats])
    assert math.isinf(score.cost_per_success)
    with _create(tmp_path, trials=1) as record:
        record.start()
        _run_trials(record, trials=1)
        record.finish(rr.FINISHED, meta={"run_id": RUN_ID}, score=asdict(score), problems=[],
                      verdict=_verdict(5), identity=_SAME, arm_name=rr.ARM, arm=_arm())
    saved = json.loads(Path(tmp_path, RUN_ID, rr.RUN_JSON).read_text())
    assert saved["score"]["cost_per_success"] is None and saved["problems"] == []


def test_run_json_is_replaced_whole_or_not_at_all(tmp_path, monkeypatch):
    with _create(tmp_path) as record:
        before = Path(record.run_dir, rr.RUN_JSON).read_bytes()

        def no_rename(_src, _dst):
            raise OSError(errno.EIO, "Input/output error")

        monkeypatch.setattr(rr.os, "replace", no_rename)
        with pytest.raises(rr.RunRecordError, match="run.json"):
            record.start()
        monkeypatch.undo()
        assert Path(record.run_dir, rr.RUN_JSON).read_bytes() == before     # still planned
        assert sorted(os.listdir(record.run_dir)) == [rr.RUN_JSON, rr.JOURNAL]
        # After a failed write the writer accepts nothing more.
        with pytest.raises(rr.RunRecordError, match="nothing more is written"):
            record.start()
    assert rr.read(os.path.join(tmp_path, RUN_ID)).state == rr.UNFINISHED


def test_a_journal_record_that_cannot_be_stored_stops_the_writer(tmp_path, monkeypatch):
    real_write_all = rr._write_all

    def full_disk(handle, data):
        if str(handle.name).endswith(rr.JOURNAL) and b'"trial":1' in data:
            raise OSError(errno.ENOSPC, "No space left on device")
        real_write_all(handle, data)

    monkeypatch.setattr(rr, "_write_all", full_disk)
    with _create(tmp_path) as record:
        record.start()
        record.trial_started(TASKS[0], 0)
        record.trial_terminal(TASKS[0], 0, _trial(TASKS[0]), [ROUTE])
        with pytest.raises(rr.RunRecordError, match="No space left on device"):
            record.trial_started(TASKS[0], 1)
        with pytest.raises(rr.RunRecordError, match="nothing more is written"):
            record.interrupt(rr.run_reason("exception", "the sweep raised OSError"), None)
        journal = record._journal
    assert journal.closed
    view = rr.read(os.path.join(tmp_path, RUN_ID))
    assert view.state == rr.UNFINISHED and view.problems == []
    assert [t["trial"] for t in view.terminal_trials] == [0] and view.position["sequence"] == 2


_CHILD = r"""
import sys
from datetime import datetime, timezone
sys.path.insert(0, sys.argv[1])
from evallib import aggregate, run_record
clock = lambda: datetime(2026, 12, 11, 16, 0, 5, tzinfo=timezone.utc)
plan = {"tasks": [{"task_id": "cap_tide/low_water"}], "trials": 2}
record = run_record.create(sys.argv[2], sys.argv[3], plan, clock=clock)
record.start()
record.trial_started("cap_tide/low_water", 0)
trial = aggregate.score_trial("cap_tide/low_water", task_success=1.0, safety_ok=None,
                              cost=0.25, duration_ms=1840.0, tokens=96, tool_calls=2,
                              status="ok")
record.trial_terminal("cap_tide/low_water", 0, trial, ["openai/kestrel/high"])
record.trial_started("cap_tide/low_water", 1)
print("ready", flush=True)
sys.stdin.read()
"""


def test_a_writer_killed_after_a_finished_trial_reads_as_unfinished(tmp_path):
    with subprocess.Popen([sys.executable, "-c", _CHILD, HERE, str(tmp_path), RUN_ID],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
        try:
            ready, _w, _x = select.select([child.stdout], [], [], READY_WAIT_S)
            assert ready, f"the writer never reported ready within {READY_WAIT_S} s"
            assert child.stdout.readline() == b"ready\n"
            child.send_signal(signal.SIGKILL)
            assert child.wait(timeout=READY_WAIT_S) == -signal.SIGKILL
        finally:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=READY_WAIT_S)
    view = rr.read(os.path.join(tmp_path, RUN_ID))
    assert (view.state, view.recorded_state, view.problems) == (rr.UNFINISHED, rr.RUNNING, [])
    assert [(t["task_id"], t["trial"]) for t in view.terminal_trials] == [
        ("cap_tide/low_water", 0)]
    assert [(t["task_id"], t["trial"]) for t in view.open_trials] == [("cap_tide/low_water", 1)]
    assert view.position["sequence"] == 3 and not view.verified


# --- the reader -------------------------------------------------------------------

def test_a_dangling_last_line_invalidates_the_run_but_keeps_its_prefix(tmp_path):
    with _create(tmp_path) as record:
        record.start()
        record.trial_started(TASKS[0], 0)
        record.trial_terminal(TASKS[0], 0, _trial(TASKS[0]), [ROUTE])
    run_dir = os.path.join(tmp_path, RUN_ID)
    with open(os.path.join(run_dir, rr.JOURNAL), "ab") as fh:
        fh.write(b'{"schema_version":1,"sequence":3,"ev')
    view = rr.read(run_dir)
    assert view.state == rr.INVALID and "dangling" in " ".join(view.problems)
    assert [t["trial"] for t in view.terminal_trials] == [0]


def test_a_duplicate_terminal_key_invalidates_the_run(tmp_path):
    run_dir = _finished(tmp_path)
    lines = _lines(run_dir)
    _rewrite_journal(run_dir, [*lines, {**lines[1], "sequence": len(lines) + 1}])
    problems = " ".join(rr.read(run_dir).problems)
    assert rr.read(run_dir).state == rr.INVALID and "duplicate terminal" in problems


_OTHER = "20261211T160000Z77e1d0a2"


def test_a_journal_record_of_another_run_invalidates_the_run(tmp_path):
    # A run still in flight: no checksum is sealed yet, so the ids alone must catch it.
    with _create(tmp_path) as record:
        record.start()
        record.trial_started(TASKS[0], 0)
    run_dir = os.path.join(tmp_path, RUN_ID)
    [line] = _lines(run_dir)
    _rewrite_journal(run_dir, [{**line, "run_id": _OTHER}])
    view = rr.read(run_dir)
    assert view.state == rr.INVALID and "disagree" in " ".join(view.problems)


def test_an_arm_tied_to_another_run_invalidates_the_run(tmp_path):
    # The arm's checksum is re-sealed in run.json, so only its tie to the run catches it.
    run_dir = _finished(tmp_path)
    arm = json.loads(Path(run_dir, rr.ARM).read_text())
    Path(run_dir, rr.ARM).write_text(json.dumps({**arm, "run_id": _OTHER}))
    record = json.loads(Path(run_dir, rr.RUN_JSON).read_text())
    record["arm"]["sha256"] = rr._sha256(Path(run_dir, rr.ARM).read_bytes())
    Path(run_dir, rr.RUN_JSON).write_text(json.dumps(record))
    view = rr.read(run_dir)
    assert view.state == rr.INVALID and "disagree" in " ".join(view.problems)


def test_a_run_json_in_another_runs_directory_invalidates_the_run(tmp_path):
    run_dir = _finished(tmp_path)
    os.rename(run_dir, os.path.join(tmp_path, _OTHER))
    view = rr.read(os.path.join(tmp_path, _OTHER))
    assert view.state == rr.INVALID and f"names run '{RUN_ID}'" in " ".join(view.problems)


@pytest.mark.parametrize("name", [rr.JOURNAL, rr.ARM, rr.RUN_JSON])
def test_a_checksum_mismatch_invalidates_the_run(tmp_path, name):
    run_dir = _finished(tmp_path)
    path = Path(run_dir, name)
    if name == rr.RUN_JSON:                      # the plan no longer matches its digest
        record = json.loads(path.read_text())
        record["plan"]["trials"] = 1
        path.write_text(json.dumps(record))
    else:
        path.write_bytes(path.read_bytes().replace(b"1.0", b"0.0", 1))
    view = rr.read(run_dir)
    assert view.state == rr.INVALID and any(
        "checksum" in p or "digest" in p for p in view.problems), view.problems


def test_a_record_out_of_sequence_invalidates_the_run(tmp_path):
    run_dir = _finished(tmp_path)
    lines = _lines(run_dir)
    _rewrite_journal(run_dir, [lines[0], *lines[2:]])
    assert rr.read(run_dir).state == rr.INVALID


def test_both_arms_on_disk_invalidate_the_run(tmp_path):
    run_dir = _finished(tmp_path)
    Path(run_dir, rr.INVALID_ARM).write_text("{}")
    assert "both" in " ".join(rr.read(run_dir).problems)


def test_a_directory_with_no_record_yet_is_unfinished(tmp_path):
    run_dir = tmp_path / RUN_ID
    run_dir.mkdir()
    view = rr.read(str(run_dir))
    assert view.state == rr.UNFINISHED and view.record is None and not view.verified


def test_the_summary_reads_both_run_json_shapes(tmp_path):
    run_dir = _finished(tmp_path)
    assert rr.summary(run_dir) == {"meta": {"run_id": RUN_ID},
                                   "score": {"mean_task_success": 1.0}, "problems": []}
    older = tmp_path / "20261101T090000Z"
    older.mkdir()
    (older / rr.RUN_JSON).write_text(json.dumps({"meta": {"run_id": older.name},
                                                 "score": None, "problems": ["no trace"]}))
    assert rr.summary(str(older)) == {"meta": {"run_id": older.name}, "score": None,
                                      "problems": ["no trace"]}
    assert rr.summary(str(tmp_path)) is None


def test_reconcile_names_a_journaled_trial_that_differs_from_the_runners(tmp_path):
    run_dir = _finished(tmp_path)
    view = rr.read(run_dir)
    expected = {(t, i): rr.trial_fields(_trial(t)) for t in TASKS for i in range(2)}
    assert rr.reconcile(view, expected, [ROUTE]) == []
    expected[(TASKS[1], 1)] = rr.trial_fields(_trial(TASKS[1], success=0.0))
    assert any("differ" in p for p in rr.reconcile(view, expected, [ROUTE]))
    del expected[(TASKS[1], 1)]
    assert any("do not match the plan" in p for p in rr.reconcile(view, expected, [ROUTE]))
    assert any("routes" in p for p in rr.reconcile(view, expected, ["anthropic/wren/none"]))


# --- the measurement record: why a trial is no measurement, in closed words ---------

def _unseen(task_id, reason="trace_missing", status="no_trace", component="observer",
            refs=("session:e2e-cap-r1-low-water-t0", "cli_exit:0")):
    return aggregate.score_trial(task_id, task_success=0.0, safety_ok=None, cost=0.0,
                                 duration_ms=1840.0, tokens=0, tool_calls=0, status=status,
                                 status_detail="no trace arrived in 30 s",
                                 measurement="invalid",
                                 invalid=aggregate.invalidity(reason, component, refs))


def _launched(task_id):
    launch = {"outcome": "launched", "run_ids": ["cr_7f2"], "cause": None,
              "refs": ["span:sp-41"]}
    return aggregate.score_trial(task_id, task_success=1.0, safety_ok=None, cost=0.25,
                                 duration_ms=1840.0, tokens=96, tool_calls=2, status="ok",
                                 trace_id="tr-7", launch=launch)


def _journal_trials(root: Path, results) -> str:
    with _create(root, trials=1) as record:
        record.start()
        for task_id, result in zip(TASKS, results):
            record.trial_started(task_id, 0)
            record.trial_terminal(task_id, 0, result, [ROUTE])
        return record.run_dir


def test_an_invalid_trial_journals_its_measurement_and_reads_back_whole(tmp_path):
    run_dir = _journal_trials(tmp_path, [_unseen(TASKS[0]), _launched(TASKS[1])])
    terminal = [line for line in _lines(run_dir) if line["event"] == rr.TERMINAL]
    unseen, launched = (line["result"] for line in terminal)
    assert (unseen["measurement"], unseen["status"]) == ("invalid", "no_trace")
    assert unseen["invalid"] == {"reason": "trace_missing", "component": "observer",
                                 "refs": ["session:e2e-cap-r1-low-water-t0", "cli_exit:0"]}
    assert (launched["measurement"], launched["invalid"]) == ("valid", None)
    # The journal holds the launch's typed fields and references, never a sentence.
    assert launched["launch"] == {"outcome": "launched", "run_ids": ["cr_7f2"],
                                  "cause": None, "refs": ["span:sp-41"]}
    # Read back whole but for its free text, which never reached the journal.
    assert rr.trial_from_fields(unseen) == replace(_unseen(TASKS[0]), status_detail="")
    assert "no trace arrived" not in Path(run_dir, rr.JOURNAL).read_text()
    view = rr.read(run_dir)
    assert view.problems == [] and len(view.terminal_trials) == 2


def test_reconcile_refuses_a_journaled_reason_that_differs_from_the_runners(tmp_path):
    run_dir = _journal_trials(tmp_path, [_unseen(TASKS[0]), _launched(TASKS[1])])
    view = rr.read(run_dir)
    expected = {(TASKS[0], 0): rr.trial_fields(_unseen(TASKS[0])),
                (TASKS[1], 0): rr.trial_fields(_launched(TASKS[1]))}
    assert rr.reconcile(view, expected, [ROUTE]) == []
    expected[(TASKS[0], 0)] = rr.trial_fields(
        _unseen(TASKS[0], reason="trace_read_failed", status="opik_error"))
    assert any("differ" in p for p in rr.reconcile(view, expected, [ROUTE]))
    expected[(TASKS[0], 0)] = rr.trial_fields(_unseen(TASKS[0], refs=("session:other",)))
    assert any("differ" in p for p in rr.reconcile(view, expected, [ROUTE]))


@pytest.mark.parametrize("edit", [
    lambda result: {**result, "measurement": "valid"},              # says valid, keeps a reason
    lambda result: {**result, "invalid": {**result["invalid"], "reason": "gone_quiet"}},
    lambda result: {**result, "invalid": {**result["invalid"],
                                          "refs": ["trace:it never arrived"]}},
    lambda result: {**result, "status": "checker_error"},          # a word its reason never keeps
    lambda result: {key: value for key, value in result.items() if key != "measurement"},
])
def test_the_reader_refuses_a_journaled_trial_whose_record_does_not_hold(tmp_path, edit):
    with _create(tmp_path, trials=1) as record:
        record.start()
        record.trial_started(TASKS[0], 0)
        record.trial_terminal(TASKS[0], 0, _unseen(TASKS[0]), [ROUTE])
        run_dir = record.run_dir
    lines = _lines(run_dir)
    lines[1] = {**lines[1], "result": edit(lines[1]["result"])}
    _rewrite_journal(run_dir, lines)
    view = rr.read(run_dir)
    assert view.state == rr.INVALID and view.terminal_trials == [], view.problems
    assert any(f"{rr.JOURNAL} record 2" in p for p in view.problems), view.problems


# --- a run's reason, in closed words (aggregate.RUN_REASONS) -----------------------

def _invalid_run(root: Path, results, causes=()) -> str:
    """A run whose one trial per task is `results`, ended invalid for them and `causes`."""
    with _create(root, trials=1) as record:
        record.start()
        for task_id, result in zip(TASKS, results):
            record.trial_started(task_id, 0)
            record.trial_terminal(task_id, 0, result, [ROUTE])
        record.finish(rr.INVALID, meta={}, score=None, problems=["a sentence"],
                      verdict={"exit": 4, "release_gate": None}, identity=_SAME,
                      reason=rr.run_reason("invalid_measurement", "a sentence",
                                           causes=list(causes)),
                      arm_name=rr.INVALID_ARM, arm=_arm())
        return record.run_dir


def test_an_invalid_run_counts_its_trials_by_reason_from_its_journal_beside_its_own_causes(
        tmp_path):
    # The checker's trial is journaled first; the causes keep the vocabulary's order.
    checker = _unseen(TASKS[0], reason="checker_failed", status="checker_error",
                      component="checker", refs=("checker:tide_alert",))
    run_dir = _invalid_run(tmp_path, [checker, _unseen(TASKS[1])],
                           causes=[rr.run_cause("routes_mixed")])
    view = rr.read(run_dir)
    assert view.verified, view.problems
    reason = view.record["reason"]
    assert (reason["kind"], reason["component"], reason["detail"]) == (
        "invalid_measurement", "runner", "a sentence")
    # Each reason once, in the vocabulary's order, counted and referenced from the
    # trials themselves; the run's own causes after them, each its own kind.
    assert reason["causes"] == [
        {"kind": "trace_missing", "component": "observer", "trials": 1,
         "refs": ["session:e2e-cap-r1-low-water-t0", "cli_exit:0"]},
        {"kind": "checker_failed", "component": "checker", "trials": 1,
         "refs": ["checker:tide_alert"]},
        {"kind": "routes_mixed", "component": "daemon", "refs": []}]


def test_trials_that_share_a_reason_are_one_cause_with_their_count(tmp_path):
    run_dir = _invalid_run(tmp_path, [_unseen(TASKS[0]),
                                      _unseen(TASKS[1], refs=("session:e2e-cap-r1-ferry-t0",
                                                              "cli_exit:0"))])
    [cause] = rr.read(run_dir).record["reason"]["causes"]
    assert cause == {"kind": "trace_missing", "component": "observer", "trials": 2,
                     "refs": ["session:e2e-cap-r1-low-water-t0", "cli_exit:0",
                              "session:e2e-cap-r1-ferry-t0"]}


def _refused_reason(record, reason) -> None:
    with pytest.raises(ValueError):
        record.interrupt(reason, 4)
    assert record.state == rr.RUNNING                        # nothing was written


@pytest.mark.parametrize("reason", [
    {"kind": "usage_limit", "detail": "still limited"},                  # yesterday's shape
    {**rr.run_reason("usage_limit", "still limited"), "component": "runner"},
    {**rr.run_reason("usage_limit", "still limited"), "refs": ["trace:a sentence here"]},
    {**rr.run_reason("usage_limit", "still limited"), "refs": ["reply:tr-7"]},
    {**rr.run_reason("usage_limit", "still limited"), "causes": []},
    {**rr.run_reason("usage_limit", "still limited"), "detail": None},
    rr.run_reason("no_route", "no trace names a model"),                 # another state's
    {**rr.run_reason("usage_limit", "still limited"), "kind": "rate_limited"},
])
def test_the_writer_refuses_a_reason_outside_the_closed_words(tmp_path, reason):
    with _create(tmp_path) as record:
        record.start()
        _refused_reason(record, reason)


def test_a_reason_is_built_only_from_the_closed_words():
    with pytest.raises(ValueError, match="unknown run reason"):
        rr.run_reason("state_seed", "no seeded-state snapshot")
    with pytest.raises(ValueError, match="unknown cause"):
        rr.run_cause("trace_missing")                        # a trial's, never the run's own
    assert rr.run_reason("exception", "the sweep raised OSError") == {
        "kind": "exception", "component": "runner", "refs": [],
        "detail": "the sweep raised OSError"}


@pytest.mark.parametrize("causes", [
    [],                                                       # nothing says why
    [rr.run_cause("routes_mixed"), rr.run_cause("routes_mixed")],
    [{"kind": "trace_missing", "component": "observer", "refs": [], "trials": 1}],
    [{**rr.run_cause("routes_mixed"), "component": "runner"}],
])
def test_an_invalid_measurement_names_each_of_its_own_causes_once(tmp_path, causes):
    with _create(tmp_path, trials=1) as record:
        record.start()
        _run_trials(record, trials=1)
        with pytest.raises(ValueError):
            record.finish(rr.INVALID, meta={}, score=None, problems=["a sentence"],
                          verdict={"exit": 4, "release_gate": None}, identity=_SAME,
                          reason=rr.run_reason("invalid_measurement", "a sentence",
                                               causes=causes))
        assert record.state == rr.RUNNING


@pytest.mark.parametrize("state, reason, arm_name", [
    (rr.FINISHED, None, rr.ARM),
    (rr.INVALID, rr.run_reason("no_route", "no trace names a model"), None),
])
def test_a_run_whose_trials_measured_nothing_ends_only_as_an_invalid_measurement(
        tmp_path, state, reason, arm_name):
    with _create(tmp_path, trials=1) as record:
        record.start()
        for task_id, result in zip(TASKS, [_unseen(TASKS[0]), _trial(TASKS[1])]):
            record.trial_started(task_id, 0)
            record.trial_terminal(task_id, 0, result, [ROUTE])
        with pytest.raises(ValueError, match="measured nothing"):
            record.finish(state, meta={}, score=None, problems=[], verdict=_verdict(4),
                          identity=_SAME, reason=reason, arm_name=arm_name,
                          arm=_arm() if arm_name else None)
        assert record.state == rr.RUNNING


def _edited_reason(run_dir: str, edit) -> rr.RunView:
    path = Path(run_dir, rr.RUN_JSON)
    record = json.loads(path.read_text())
    path.write_text(json.dumps({**record, "reason": edit(record["reason"])}))
    return rr.read(run_dir)


@pytest.mark.parametrize("edit", [
    lambda reason: {**reason, "component": "observer"},
    lambda reason: {**reason, "kind": "no_route"},
    lambda reason: {**reason, "causes": reason["causes"][1:]},                # a trial dropped
    lambda reason: {**reason, "causes": [{**reason["causes"][0], "trials": 2},
                                         *reason["causes"][1:]]},           # miscounted
    lambda reason: {key: value for key, value in reason.items() if key != "refs"},
    lambda reason: None,
])
def test_the_reader_refuses_a_stored_reason_that_does_not_hold(tmp_path, edit):
    run_dir = _invalid_run(tmp_path, [_unseen(TASKS[0]), _trial(TASKS[1])],
                           causes=[rr.run_cause("routes_mixed")])
    view = _edited_reason(run_dir, edit)
    assert not view.verified and view.state == rr.INVALID
    assert any(rr.RUN_JSON in problem for problem in view.problems), view.problems


def test_the_reader_refuses_a_reason_on_a_finished_run(tmp_path):
    run_dir = _finished(tmp_path)
    view = _edited_reason(run_dir, lambda _none: rr.run_reason("usage_limit", "limited"))
    assert not view.verified and any("carries a reason" in p for p in view.problems)


# --- a task held out of the plan names its cause ----------------------------------

_HELD = {"task_id": "cap_harness/harness_delegated_bugfix", "cause": "tool_not_advertised",
         "component": "daemon", "reason": "needs any of claude_code_run, codex_run"}


@pytest.mark.parametrize("held", [
    {key: value for key, value in _HELD.items() if key != "cause"},       # yesterday's shape
    {**_HELD, "cause": "tool_missing"},
    {**_HELD, "component": "home"},                                       # not its own
    {**_HELD, "cause": None, "component": None},
])
def test_a_plan_refuses_a_held_out_task_without_its_cause_in_closed_words(tmp_path, held):
    with pytest.raises(ValueError, match="held out"):
        rr.create(str(tmp_path), RUN_ID, {**_plan(), "not_evaluated": [held]}, clock=_clock)


def test_a_held_out_task_reads_back_with_its_cause(tmp_path):
    with rr.create(str(tmp_path), RUN_ID, {**_plan(), "not_evaluated": [_HELD]},
                   clock=_clock) as record:
        run_dir = record.run_dir
    assert rr.read(run_dir).record["plan"]["not_evaluated"] == [_HELD]


@pytest.mark.parametrize("older", [1, 2])
def test_an_older_run_is_refused_by_its_version_not_read(tmp_path, older):
    run_dir = _finished(tmp_path)
    path = Path(run_dir, rr.RUN_JSON)
    path.write_text(json.dumps({**json.loads(path.read_text()), "schema_version": older}))
    view = rr.read(run_dir)
    assert view.state == rr.INVALID and view.record is None
    [problem] = view.problems
    assert f"schema {older}" in problem and "schema 3" in problem and "older" in problem


def test_only_a_verified_arm_is_exported(tmp_path):
    run_dir = _finished(tmp_path)
    view = rr.read(run_dir)
    out = tmp_path / "out" / "fermix.json"
    out.parent.mkdir()
    rr.export_arm(view, str(out))
    assert out.read_bytes() == Path(run_dir, rr.ARM).read_bytes()
    Path(run_dir, rr.ARM).write_bytes(b"{}")
    with pytest.raises(rr.RunRecordError, match="changed after it verified"):
        rr.export_arm(view, str(out))
    with pytest.raises(ValueError, match="not a verified pair"):
        rr.export_arm(rr.read(run_dir), str(out))


# --- the invocation: every run's parent (M116 §04) ------------------------------------

_COMMAND = "capability-daemon.sh run"


def _reserve(root: Path, components=(("public", True), ("private", True)), opted_out=(),
             purpose="release") -> str:
    return rr.reserve_invocation(str(root), purpose=purpose, command=_COMMAND,
                                 components=list(components), opted_out=list(opted_out),
                                 clock=_clock)


def _invocation(root: Path, invocation_id: str) -> dict:
    path = Path(rr.invocation_dir(str(root), invocation_id), rr.INVOCATION_JSON)
    return json.loads(path.read_text())


def _component(record: dict, name: str) -> dict:
    [entry] = [c for c in record["components"] if c["id"] == name]
    return entry


def _gate(code):
    return None if code is None else {"passed": code == 0, "reasons": []}


# The refusal a stand-in runner hands over before it opens its run, by its exit.
_HANDED = {2: "nothing_selected", 3: "daemon_unreachable"}


def _child(root: Path, invocation_id: str, component: str, outcome) -> None:
    """The component's runner, as the real one behaves: it writes the run reserved for
    it, then exits. 0 and 5 finish a run with that verdict, 4 ends an invalid one, 2 and
    3 refuse before the run opens, handing over their kind (_HANDED), any other code dies
    with a trial in flight."""
    run_id = rr.start_component(str(root), invocation_id, component, clock=_clock)
    code = outcome
    if code in _HANDED:
        rr.hand_over_refusal(str(root), invocation_id, component, run_id, _HANDED[code])
    else:
        with rr.create(str(root), run_id, _plan(1), clock=_clock, invocation_id=invocation_id,
                       component=component) as record:
            record.start()
            if code not in (0, 4, 5):
                record.trial_started(TASKS[0], 0)
            else:
                _run_trials(record, trials=1)
                _end_run(record, code)
    rr.end_component(str(root), invocation_id, component, code, clock=_clock)


def _end_run(record, code: int) -> None:
    if code == 4:
        record.finish(rr.INVALID, meta={}, score=None, problems=["no trace for one trial"],
                      verdict={"exit": 4, "release_gate": None}, identity=_SAME,
                      reason=rr.run_reason("invalid_measurement", "the task set changed",
                                           causes=[rr.run_cause("task_set_changed")]),
                      arm_name=rr.INVALID_ARM, arm=_arm())
    else:
        record.finish(rr.FINISHED, meta={}, score=None, problems=[], verdict=_verdict(code),
                      identity=_SAME, arm_name=rr.ARM, arm=_arm())


def _close(root: Path, invocation_id: str, down_exit=0, stopped_at=None, status=0) -> int:
    return rr.close_invocation(str(root), invocation_id, stopped_at=stopped_at, status=status,
                               down_exit=down_exit, clock=_clock)


def test_an_invocation_is_reserved_with_a_run_id_per_component_before_any_setup(tmp_path):
    invocation_id = _reserve(tmp_path)
    record = _invocation(tmp_path, invocation_id)
    assert session_ids.is_new_run_id(invocation_id) and record["invocation_id"] == invocation_id
    # The invocation keeps its own version: 2 since its reasons took the run reason's
    # shape.
    assert (record["schema_version"], record["purpose"], record["command"]) == (
        rr.INVOCATION_SCHEMA_VERSION, "release", _COMMAND) == (2, "release", _COMMAND)
    assert record["started_utc"] == "2026-12-11T16:00:05.000Z"
    assert [(c["id"], c["required"], c["state"]) for c in record["components"]] == [
        ("public", True, rr.PLANNED), ("private", True, rr.PLANNED)]
    run_ids = [c["run_id"] for c in record["components"]]
    assert all(session_ids.is_new_run_id(r) for r in run_ids)
    assert len({invocation_id, *run_ids}) == 3
    assert (record["state"], record["exit"], record["release_verdict"], record["teardown"],
            record["label"]) == (rr.RUNNING, None, None, None, None)
    view = rr.read_invocation(rr.invocation_dir(str(tmp_path), invocation_id))
    assert view.state == rr.UNFINISHED and view.runs == {} and view.problems == []


def test_an_opt_out_is_recorded_before_setup_and_labels_what_the_verdict_covers(tmp_path):
    invocation_id = _reserve(tmp_path, components=[("public", True)], opted_out=["private"])
    record = _invocation(tmp_path, invocation_id)
    private = _component(record, "private")
    assert (private["state"], private["required"], private["run_id"]) == (
        rr.OPTED_OUT, False, None)
    assert private["reason"] == rr.invocation_reason("opted_out") == {
        "kind": "opted_out", "component": "runner", "refs": [],
        "detail": rr.invocation_reason("opted_out")["detail"]}
    assert record["label"] == "public-only"
    _child(tmp_path, invocation_id, "public", 0)
    assert _close(tmp_path, invocation_id) == 0
    record = _invocation(tmp_path, invocation_id)
    assert (record["state"], record["release_verdict"], record["label"]) == (
        rr.COMPLETE, "pass", "public-only")
    with pytest.raises(ValueError, match="opted_out"):
        rr.start_component(str(tmp_path), _reserve(tmp_path, [("public", True)],
                                                   ["private"]),
                           "private", clock=_clock)


def test_reserved_ids_that_collide_are_refused_and_nothing_is_reserved(tmp_path, monkeypatch):
    monkeypatch.setattr(rr.secrets, "token_hex", lambda _n: "0badc0de")
    with pytest.raises(rr.RunRecordError, match="collide"):
        _reserve(tmp_path)
    suffixes = iter(["00000001", "00000002"])
    monkeypatch.setattr(rr.secrets, "token_hex", lambda _n: next(suffixes))
    taken = tmp_path / "20261211T160005Z00000002"        # a run that already exists
    taken.mkdir()
    with pytest.raises(rr.RunRecordError, match="taken"):
        _reserve(tmp_path, components=[("public", True)])
    assert not (tmp_path / rr.INVOCATIONS).exists() or not os.listdir(tmp_path / rr.INVOCATIONS)


@pytest.mark.parametrize("purpose, components, opted_out", [
    ("Release", [("public", True)], []),
    ("release", [], []),
    ("release", [("public", True), ("public", True)], []),
    ("release", [("Public!", True)], []),
    ("release", [("public", True)], ["public"]),
    ("release", [("public", False)], []),
    ("release", [("public", True)], ["private", "private"]),
    ("release", [("public", True)], ["Private!"]),
])
def test_a_request_the_record_cannot_hold_is_refused(tmp_path, purpose, components, opted_out):
    with pytest.raises(ValueError):
        _reserve(tmp_path, components, opted_out, purpose)
    assert not (tmp_path / rr.INVOCATIONS).exists()


def test_components_and_the_invocation_move_only_forward(tmp_path):
    invocation_id = _reserve(tmp_path)
    root = str(tmp_path)
    with pytest.raises(ValueError, match="planned"):
        rr.end_component(root, invocation_id, "public", 0, clock=_clock)
    rr.start_component(root, invocation_id, "public", clock=_clock)
    with pytest.raises(ValueError, match="running"):
        rr.start_component(root, invocation_id, "public", clock=_clock)
    with pytest.raises(ValueError, match="no component"):
        rr.start_component(root, invocation_id, "judged", clock=_clock)
    _close(tmp_path, invocation_id)
    for step in (lambda: rr.start_component(root, invocation_id, "private", clock=_clock),
                 lambda: _close(tmp_path, invocation_id)):
        with pytest.raises(ValueError, match="closed"):
            step()


def test_a_component_ends_as_its_own_run_says_never_by_its_exit_code_alone(tmp_path):
    names = ("alder", "birch", "cedar", "dogwood", "elm", "fir", "gorse", "holly")
    invocation_id = _reserve(tmp_path, components=[(n, True) for n in names])
    root = str(tmp_path)
    _child(tmp_path, invocation_id, "alder", 0)
    _child(tmp_path, invocation_id, "birch", 5)
    _child(tmp_path, invocation_id, "cedar", 4)
    _child(tmp_path, invocation_id, "dogwood", 2)
    _child(tmp_path, invocation_id, "elm", 137)
    # A runner that says 0 with no run of its own, and one whose exit and run disagree.
    rr.start_component(root, invocation_id, "fir", clock=_clock)
    rr.end_component(root, invocation_id, "fir", 0, clock=_clock)
    run_id = rr.start_component(root, invocation_id, "gorse", clock=_clock)
    with rr.create(root, run_id, _plan(1), clock=_clock, invocation_id=invocation_id,
                   component="gorse") as record:
        record.start()
        _run_trials(record, trials=1)
        _end_run(record, 5)
    rr.end_component(root, invocation_id, "gorse", 0, clock=_clock)
    # A finished run whose record was changed after it verified.
    run_id = rr.start_component(root, invocation_id, "holly", clock=_clock)
    with rr.create(root, run_id, _plan(1), clock=_clock, invocation_id=invocation_id,
                   component="holly") as record:
        record.start()
        _run_trials(record, trials=1)
        _end_run(record, 0)
    Path(root, run_id, rr.ARM).write_bytes(b"{}")
    rr.end_component(root, invocation_id, "holly", 0, clock=_clock)
    record = _invocation(tmp_path, invocation_id)
    got = {c["id"]: (c["state"], c["exit"], c["gate"], (c["reason"] or {}).get("kind"))
           for c in record["components"]}
    assert got == {
        "alder": (rr.FINISHED, 0, "pass", None),
        "birch": (rr.FINISHED, 5, "red", None),
        "cedar": (rr.INVALID, 4, None, "invalid_measurement"),
        "dogwood": (rr.REFUSED, 2, None, "nothing_selected"),
        "elm": (rr.INTERRUPTED, 137, None, "runner_died"),
        "fir": (rr.INTERRUPTED, 0, None, "no_run"),
        "gorse": (rr.INVALID, 0, None, "exit_disagrees"),
        "holly": (rr.INVALID, 0, None, "record_unverified"),
    }


def _ended(root: str, invocation_id: str, ending, recorded, runner_exit: int) -> dict:
    """A component whose run ends as `ending` (a terminal run state; "no_route": invalid
    for no route; "unfinished": a trial in flight; None: no run at all; a kind of
    aggregate.RUNNER_REFUSALS: no run, that refusal handed over) with `recorded` as its
    verdict exit, and whose runner then exits `runner_exit`. Returns the component as the
    record ends it."""
    run_id = rr.start_component(root, invocation_id, "public", clock=_clock)
    if ending in aggregate.RUNNER_REFUSALS:
        rr.hand_over_refusal(root, invocation_id, "public", run_id, ending)
    elif ending is not None:
        with rr.create(root, run_id, _plan(1), clock=_clock, invocation_id=invocation_id,
                       component="public") as record:
            _end_as(record, ending, recorded)
    entry, _said = rr.end_component(root, invocation_id, "public", runner_exit, clock=_clock)
    return entry


def _end_as(record, ending, recorded) -> None:
    """End a run the way the runner ends one in that state, recording `recorded`."""
    if ending == rr.REFUSED:                      # a setup refusal before any trial
        record.refuse(rr.run_reason("fixture_server", "port 18043 is taken"), recorded)
        return
    record.start()
    if ending == "unfinished":
        record.trial_started(TASKS[0], 0)
        return
    if ending == rr.INTERRUPTED:
        kind = {None: "exception", 3: "restore_failed"}.get(recorded, "usage_limit")
        record.interrupt(rr.run_reason(kind, "stopped at the first trial"), recorded)
        return
    _run_trials(record, trials=1)
    if ending in (rr.INVALID, "no_route"):
        kind = "no_route" if ending == "no_route" else "invalid_measurement"
        causes = [rr.run_cause("routes_mixed")] if kind == "invalid_measurement" else []
        record.finish(rr.INVALID, meta={}, score=None, problems=[kind],
                      verdict={"exit": recorded, "release_gate": None}, identity=_SAME,
                      reason=rr.run_reason(kind, kind, causes=causes))
        return
    record.finish(rr.FINISHED, meta={}, score=None, problems=[], verdict=_verdict(recorded),
                  identity=_SAME, arm_name=rr.ARM, arm=_arm())


# (how the run ended, the exit it recorded, the runner's exit) → (the component's state,
# the code it gives its parent, why). A component keeps the code its run and runner
# agree on when the runner documents that code for how it ended; anything else is 4.
@pytest.mark.parametrize("ending, recorded, runner_exit, want_state, want_code, want_kind", [
    (rr.FINISHED, 0, 0, rr.FINISHED, 0, None),
    (rr.FINISHED, 5, 5, rr.FINISHED, 5, None),
    (rr.FINISHED, 0, 5, rr.INVALID, 4, "exit_disagrees"),
    (rr.FINISHED, 3, 3, rr.FINISHED, 4, None),            # no code of a finished run
    (rr.INVALID, 4, 4, rr.INVALID, 4, "invalid_measurement"),
    ("no_route", 4, 4, rr.INVALID, 4, "no_route"),
    ("no_route", 3, 3, rr.INVALID, 4, "no_route"),         # no code of an invalid run
    (rr.INTERRUPTED, 3, 3, rr.INTERRUPTED, 3, "restore_failed"),
    (rr.INTERRUPTED, 4, 4, rr.INTERRUPTED, 4, "usage_limit"),
    (rr.INTERRUPTED, 3, 4, rr.INVALID, 4, "exit_disagrees"),
    (rr.INTERRUPTED, None, 1, rr.INTERRUPTED, 4, "exception"),     # recorded no exit
    (rr.INTERRUPTED, None, 3, rr.INTERRUPTED, 4, "exception"),
    (rr.REFUSED, 3, 3, rr.REFUSED, 3, "fixture_server"),
    (rr.REFUSED, 3, 2, rr.INVALID, 4, "exit_disagrees"),
    # A refusal before the run opened: the one the runner handed over, on its own code,
    # or, an exit 2 with none, the one word for a refusal before it held its place.
    ("daemon_unreachable", None, 3, rr.REFUSED, 3, "daemon_unreachable"),
    ("nothing_selected", None, 2, rr.REFUSED, 2, "nothing_selected"),
    ("daemon_unreachable", None, 2, rr.INVALID, 4, "exit_disagrees"),
    (None, None, 2, rr.REFUSED, 2, "arguments_refused"),
    # Any other exit with no run and nothing handed over has no result of its own: 3
    # included, which every refusal of the runner's own hands over.
    (None, None, 3, rr.INTERRUPTED, 4, "no_run"),
    (None, None, 0, rr.INTERRUPTED, 4, "no_run"),
    ("unfinished", None, 137, rr.INTERRUPTED, 4, "runner_died"),
])
def test_a_component_gives_the_code_its_run_and_runner_agree_on_and_4_without_one(
        tmp_path, ending, recorded, runner_exit, want_state, want_code, want_kind):
    invocation_id = _reserve(tmp_path, components=[("public", True)])
    entry = _ended(str(tmp_path), invocation_id, ending, recorded, runner_exit)
    assert (entry["state"], entry["exit"], (entry["reason"] or {}).get("kind")) == (
        want_state, runner_exit, want_kind)                 # the runner's exit, as given
    assert _close(tmp_path, invocation_id) == want_code
    record = _invocation(tmp_path, invocation_id)
    assert record["exit"] == want_code
    assert record["state"] == (rr.COMPLETE if want_code in (0, 5) else rr.INCOMPLETE)
    # The reader takes a reason copied from the component's own run in that run's
    # words, and every other in its closed words.
    view = rr.read_invocation(rr.invocation_dir(str(tmp_path), invocation_id))
    assert (view.state, view.problems) == (record["state"], [])


@pytest.mark.parametrize("outcomes, want_exit, want_state, want_verdict", [
    ((0, 0), 0, rr.COMPLETE, "pass"),
    ((0, 5), 5, rr.COMPLETE, "red"),
    ((5, 4), 4, rr.INCOMPLETE, None),
    ((3, 5), 3, rr.INCOMPLETE, None),
    ((0, 2), 2, rr.INCOMPLETE, None),
    ((0, 1), 4, rr.INCOMPLETE, None),          # died: no terminal result of its own
    ((0, 137), 4, rr.INCOMPLETE, None),
])
def test_close_concludes_once_with_the_capability_exit_precedence(
        tmp_path, outcomes, want_exit, want_state, want_verdict):
    invocation_id = _reserve(tmp_path)
    for name, outcome in zip(("public", "private"), outcomes):
        _child(tmp_path, invocation_id, name, outcome)
    assert _close(tmp_path, invocation_id) == want_exit
    record = _invocation(tmp_path, invocation_id)
    assert (record["exit"], record["state"], record["release_verdict"]) == (
        want_exit, want_state, want_verdict)
    assert record["teardown"] == {"state": "finished", "exit": 0}
    assert [c["exit"] for c in record["components"]] == list(outcomes)   # the originals


@pytest.mark.parametrize("outcomes, want_exit, want_verdict", [
    ((0, 0), 3, "pass"), ((0, 5), 5, "red")])
def test_a_failed_teardown_keeps_the_result_beside_it_and_is_never_a_complete_success(
        tmp_path, outcomes, want_exit, want_verdict):
    invocation_id = _reserve(tmp_path)
    for name, outcome in zip(("public", "private"), outcomes):
        _child(tmp_path, invocation_id, name, outcome)
    assert _close(tmp_path, invocation_id, down_exit=3) == want_exit
    record = _invocation(tmp_path, invocation_id)
    assert record["teardown"] == {"state": "failed", "exit": 3}
    assert (record["state"], record["release_verdict"]) == (rr.INCOMPLETE, want_verdict)
    assert [(c["state"], c["exit"]) for c in record["components"]] == [
        (rr.FINISHED, outcomes[0]), (rr.FINISHED, outcomes[1])]


def test_close_ends_what_never_started_at_the_stage_the_invocation_stopped_in(tmp_path):
    invocation_id = _reserve(tmp_path)
    assert _close(tmp_path, invocation_id, down_exit=None, stopped_at="private_sync",
                  status=3) == 3
    record = _invocation(tmp_path, invocation_id)
    assert record["stopped_at"] == {"stage": "private_sync", "status": 3}
    assert record["teardown"] == {"state": "not_acquired", "exit": None}
    for entry in record["components"]:
        assert (entry["state"], entry["exit"], entry["reason"]["kind"]) == (
            rr.REFUSED, 3, "private_sync")
        assert "sync" in entry["reason"]["detail"]
    # A component the wrapper started and never saw end, and one it never reached.
    invocation_id = _reserve(tmp_path)
    rr.start_component(str(tmp_path), invocation_id, "public", clock=_clock)
    assert _close(tmp_path, invocation_id, status=143) == 4
    record = _invocation(tmp_path, invocation_id)
    assert [(c["state"], c["exit"], c["reason"]["kind"]) for c in record["components"]] == [
        (rr.INTERRUPTED, None, "wrapper_ended"), (rr.REFUSED, None, "not_started")]
    assert (record["state"], record["release_verdict"]) == (rr.INCOMPLETE, None)


def test_an_open_invocation_reads_unfinished_whatever_its_runs_say(tmp_path):
    invocation_id = _reserve(tmp_path)
    _child(tmp_path, invocation_id, "public", 0)
    _child(tmp_path, invocation_id, "private", 0)
    view = rr.read_invocation(rr.invocation_dir(str(tmp_path), invocation_id))
    assert view.state == rr.UNFINISHED and view.problems == []
    assert {name: run.state for name, run in view.runs.items()} == {
        "public": rr.FINISHED, "private": rr.FINISHED}
    assert view.record["exit"] is None and view.record["release_verdict"] is None


def test_the_reader_checks_each_components_run_against_what_the_record_claims(tmp_path):
    invocation_id = _reserve(tmp_path)
    _child(tmp_path, invocation_id, "public", 0)
    _child(tmp_path, invocation_id, "private", 5)
    _close(tmp_path, invocation_id)
    directory = rr.invocation_dir(str(tmp_path), invocation_id)
    view = rr.read_invocation(directory)
    assert (view.state, view.problems) == (rr.COMPLETE, [])
    assert view.runs["private"].verified
    private_run = _component(view.record, "private")["run_id"]
    Path(tmp_path, private_run, rr.ARM).write_bytes(b"{}")
    view = rr.read_invocation(directory)
    assert view.state == rr.INVALID
    assert any("private" in problem for problem in view.problems)


def test_a_runner_takes_only_the_place_reserved_and_started_for_it(tmp_path):
    root = str(tmp_path)
    nobody = "20261211T160005Z0000ff01"
    assert "no record" in rr.placement_problem(root, nobody, "public", nobody)
    invocation_id = _reserve(tmp_path)
    run_id = _component(_invocation(tmp_path, invocation_id), "public")["run_id"]
    assert "not running" in rr.placement_problem(root, invocation_id, "public", run_id)
    rr.start_component(root, invocation_id, "public", clock=_clock)
    assert rr.placement_problem(root, invocation_id, "public", run_id) is None
    assert "no component" in rr.placement_problem(root, invocation_id, "judged", run_id)
    assert "reserved" in rr.placement_problem(root, invocation_id, "public", nobody)
    rr.end_component(root, invocation_id, "public", 3, clock=_clock)
    assert "not running" in rr.placement_problem(root, invocation_id, "public", run_id)


def test_a_run_names_its_invocation_and_its_component(tmp_path):
    invocation = "20261211T155900Z5c0ffee1"
    with rr.create(str(tmp_path), RUN_ID, _plan(1), clock=_clock, invocation_id=invocation,
                   component="private"):
        pass
    saved = json.loads(Path(tmp_path, RUN_ID, rr.RUN_JSON).read_text())
    assert (saved["invocation_id"], saved["component"]) == (invocation, "private")
    for invocation_id, component in ((None, "private"), (invocation, None),
                                     (invocation, "Private!")):
        with pytest.raises(ValueError, match="component"):
            rr.create(str(tmp_path), "20261211T160000Z0000cc01", _plan(1), clock=_clock,
                      invocation_id=invocation_id, component=component)


# --- why a component ended: the run reason's shape, one sentence per kind -------------

def test_close_refuses_a_stage_the_wrapper_has_not_and_types_a_stage_that_refused(tmp_path):
    invocation_id = _reserve(tmp_path)
    # A name the wrapper has no stage for, whatever its status, and a word of the
    # vocabulary that is no stage.
    for stage, status in (("warming_up", 3), ("warming_up", 2), ("no_run", 3)):
        with pytest.raises(ValueError, match="a stage is one of"):
            _close(tmp_path, invocation_id, stopped_at=stage, status=status)
    # A stage whose own command exited 2 gives 2, in the one word for a stage that
    # refused, the stage referenced.
    assert _close(tmp_path, invocation_id, down_exit=None, stopped_at="daemon_up",
                  status=2) == 2
    for entry in _invocation(tmp_path, invocation_id)["components"]:
        assert (entry["state"], entry["exit"], entry["own_code"]) == (rr.REFUSED, 2, 2)
        assert entry["reason"] == rr.invocation_reason("stage_refused", ["stage:daemon_up"])
    # Any other status gives 3, in the stage's own word.
    invocation_id = _reserve(tmp_path)
    assert _close(tmp_path, invocation_id, down_exit=None, stopped_at="preflight",
                  status=1) == 3
    assert [(c["exit"], c["own_code"], c["reason"])
            for c in _invocation(tmp_path, invocation_id)["components"]] == [
        (1, 3, rr.invocation_reason("preflight"))] * 2


def test_the_record_keeps_one_sentence_per_kind_and_its_owner_gets_the_words_of_the_moment(
        tmp_path):
    root = str(tmp_path)
    invocation_id = _reserve(tmp_path, components=[(n, True) for n in ("fir", "elm", "ash")])
    fir = rr.start_component(root, invocation_id, "fir", clock=_clock)
    entry, said = rr.end_component(root, invocation_id, "fir", 0, clock=_clock)
    assert entry["reason"] == rr.invocation_reason("no_run")
    assert fir in said and "exited 0" in said and fir not in json.dumps(entry["reason"])
    elm = rr.start_component(root, invocation_id, "elm", clock=_clock)
    with rr.create(root, elm, _plan(1), clock=_clock, invocation_id=invocation_id,
                   component="elm") as record:
        record.start()
        record.trial_started(TASKS[0], 0)
    entry, said = rr.end_component(root, invocation_id, "elm", 137, clock=_clock)
    assert entry["reason"] == rr.invocation_reason("runner_died")
    assert TASKS[0] in said and TASKS[0] not in json.dumps(entry["reason"])
    ash = rr.start_component(root, invocation_id, "ash", clock=_clock)
    with rr.create(root, ash, _plan(1), clock=_clock, invocation_id=invocation_id,
                   component="ash") as record:
        record.start()
        _run_trials(record, trials=1)
        _end_run(record, 0)
    Path(root, ash, rr.ARM).write_bytes(b"{}")
    entry, said = rr.end_component(root, invocation_id, "ash", 0, clock=_clock)
    assert entry["reason"] == rr.invocation_reason("record_unverified")
    assert rr.ARM in said and rr.ARM not in json.dumps(entry["reason"])
    for kind in aggregate.INVOCATION_REASONS:
        reason = rr.invocation_reason(kind)
        assert set(reason) == {"kind", "component", "refs", "detail"}
        assert reason["component"] == aggregate.INVOCATION_REASONS[kind][1]
        assert reason["detail"] and reason["detail"] == rr.invocation_reason(kind)["detail"]
    with pytest.raises(ValueError, match="invocation reason"):
        rr.invocation_reason("runner_refused")


def test_a_refusal_is_handed_over_beside_the_record_in_its_kind_alone(tmp_path):
    root = str(tmp_path)
    invocation_id = _reserve(tmp_path, components=[("public", True)])
    run_id = rr.start_component(root, invocation_id, "public", clock=_clock)
    for kind in ("no_run", "preflight", "arguments_refused", "fixture_server", "runner_refused"):
        with pytest.raises(ValueError, match="refusal"):
            rr.hand_over_refusal(root, invocation_id, "public", run_id, kind)
    rr.hand_over_refusal(root, invocation_id, "public", run_id, "judge_unavailable")
    directory = Path(rr.invocation_dir(root, invocation_id))
    handed = directory / f"{run_id}{rr.REFUSAL_SUFFIX}"
    assert sorted(os.listdir(directory)) == sorted([rr.INVOCATION_JSON, handed.name])
    assert json.loads(handed.read_text()) == {
        "schema_version": rr.INVOCATION_SCHEMA_VERSION, "invocation_id": invocation_id,
        "component": "public", "run_id": run_id, "kind": "judge_unavailable"}
    entry, said = rr.end_component(root, invocation_id, "public", 3, clock=_clock)
    assert (entry["state"], entry["exit"], entry["own_code"], said) == (rr.REFUSED, 3, 3, None)
    assert entry["reason"] == rr.invocation_reason("judge_unavailable")
    assert entry["reason"]["component"] == "judge"


_ANOTHER_RUN = "20261211T160005Z0000ff02"


# What is left at the place instead of the refusal handed over there: bytes as they
# are, or the refusal with these keys changed. Its kind without its place, another
# place, a word outside the runner's refusals, another version, and words of the moment.
@pytest.mark.parametrize("handed", [
    b"{", b"[]",
    b'{"kind": "judge_unavailable"}',
    {"run_id": _ANOTHER_RUN},
    {"component": "private"},
    {"kind": "runner_refused"},
    {"schema_version": 1},
    {"said": "the judge's provider answered 529"},
])
def test_a_refusal_handed_over_that_cannot_be_read_does_not_verify(tmp_path, handed):
    root = str(tmp_path)
    invocation_id = _reserve(tmp_path, components=[("public", True)])
    run_id = rr.start_component(root, invocation_id, "public", clock=_clock)
    rr.hand_over_refusal(root, invocation_id, "public", run_id, "judge_unavailable")
    path = Path(rr.invocation_dir(root, invocation_id), f"{run_id}{rr.REFUSAL_SUFFIX}")
    if isinstance(handed, dict):
        handed = json.dumps({**json.loads(path.read_text()), **handed}).encode()
    path.write_bytes(handed)
    entry, said = rr.end_component(root, invocation_id, "public", 3, clock=_clock)
    assert (entry["state"], entry["own_code"]) == (rr.INVALID, None)
    assert entry["reason"] == rr.invocation_reason("record_unverified")
    assert path.name in said
    assert _close(tmp_path, invocation_id) == 4


def test_an_older_invocation_is_refused_by_its_version_not_read(tmp_path):
    invocation_id = _reserve(tmp_path, components=[("public", True)], opted_out=["private"])
    directory = rr.invocation_dir(str(tmp_path), invocation_id)
    path = Path(directory, rr.INVOCATION_JSON)
    # As schema 1 wrote it: each reason a kind and a sentence, an opt-out's its flag.
    older = json.loads(path.read_text())
    older["schema_version"] = 1
    _component(older, "private")["reason"] = {"kind": "opted_out",
                                              "detail": "CAPABILITY_PRIVATE=0"}
    path.write_text(json.dumps(older))
    view = rr.read_invocation(directory)
    assert view.state == rr.INVALID and view.record is None and view.runs == {}
    [problem] = view.problems
    assert "schema 1" in problem and "schema 2" in problem and "older" in problem
    with pytest.raises(ValueError, match="schema 1"):
        rr.start_component(str(tmp_path), invocation_id, "public", clock=_clock)
    run_id = _component(older, "public")["run_id"]
    assert "schema 1" in rr.placement_problem(str(tmp_path), invocation_id, "public", run_id)


# (component, its reason as edited after the close): words of the moment in the
# sentence, references that are no list, a word outside the vocabulary, a component the
# kind does not name, and the shape schema 1 wrote.
@pytest.mark.parametrize("component, edit", [
    ("public", lambda r: {**r, "detail": "daemon.sock at /h/fermix-capability-eval refused"}),
    ("public", lambda r: {**r, "refs": 7}),
    ("public", lambda _r: {"kind": "runner_refused", "detail": "the runner exited 3"}),
    ("public", lambda r: {**r, "component": "runner"}),
    ("private", lambda _r: {"kind": "opted_out", "detail": "CAPABILITY_PRIVATE=0"}),
])
def test_the_reader_refuses_a_component_reason_outside_the_closed_words(
        tmp_path, component, edit):
    invocation_id = _reserve(tmp_path, components=[("public", True)], opted_out=["private"])
    _child(tmp_path, invocation_id, "public", 3)
    _close(tmp_path, invocation_id)
    directory = rr.invocation_dir(str(tmp_path), invocation_id)
    view = rr.read_invocation(directory)
    assert (view.state, view.problems) == (rr.INCOMPLETE, [])
    assert _component(view.record, "public")["reason"] == rr.invocation_reason(
        "daemon_unreachable")
    record = _invocation(tmp_path, invocation_id)
    entry = _component(record, component)
    entry["reason"] = edit(entry["reason"])
    Path(directory, rr.INVOCATION_JSON).write_text(json.dumps(record))
    view = rr.read_invocation(directory)
    assert view.state == rr.INVALID
    assert any(component in problem for problem in view.problems), view.problems


if __name__ == "__main__":
    raise SystemExit(pytest.main([__file__, "-q"]))
