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
from dataclasses import asdict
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
                                              for t in TASKS], "trials": trials}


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
                   invocation_id=invocation) as record:
        assert record.run_id == RUN_ID
    saved = json.loads(Path(tmp_path, RUN_ID, rr.RUN_JSON).read_text())
    assert saved["invocation_id"] == invocation
    for bad in ("20261211T155900Z-5c0ffee1", "20261211T155900Z"):   # dashed; no suffix
        with pytest.raises(ValueError, match="run id"):
            rr.create(str(tmp_path), bad, _plan(1), clock=_clock)
        with pytest.raises(ValueError, match="invocation id"):
            rr.create(str(tmp_path), "20261211T160000Z0000bb01", _plan(1), clock=_clock,
                      invocation_id=bad)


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
        assert line["schema_version"] == rr.SCHEMA_VERSION and line["run_id"] == RUN_ID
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
    moved = {**_SAME, "tasks_hash": "0f1e2d3c4b5a6978", "differs": ["tasks_hash"]}
    failed = {"repo": None, "tasks_hash": None, "differs": [],
              "error": "OSError: " + "fixture page unreadable " * 40}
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
        assert kept["differs"] == identity["differs"]
        assert kept["error"] == (None if identity["error"] is None
                                 else identity["error"][:500])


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
        record.interrupt({"kind": "judge_unavailable", "detail": "judge answered 529"}, 4)
        with pytest.raises(ValueError):
            record.trial_terminal(TASKS[0], 1, _trial(TASKS[0]), [ROUTE])
    view = rr.read(os.path.join(tmp_path, RUN_ID))
    assert view.verified and view.state == rr.INTERRUPTED
    assert view.record["reason"] == {"kind": "judge_unavailable", "detail": "judge answered 529",
                                     "at": {"task_id": TASKS[0], "trial": 1, "attempt": 0}}
    assert view.record["verdict"] == {"exit": 4, "release_gate": None}
    assert view.record["arm"] is None and [t["trial"] for t in view.terminal_trials] == [0]
    assert view.open_trials[0]["trial"] == 1
    assert view.record["identity_at_end"] is None      # no re-read on the interrupt path


def test_a_setup_refusal_ends_only_a_planned_run(tmp_path):
    with _create(tmp_path) as record:
        record.refuse({"kind": "fixture_server", "detail": "port 18731 in use"}, 3)
    view = rr.read(os.path.join(tmp_path, RUN_ID))
    assert view.verified and view.state == rr.REFUSED and view.terminal_trials == []
    with _create(tmp_path, "20261211T160000Z0badc0de") as record:
        record.start()
        with pytest.raises(ValueError, match="not a transition"):
            record.refuse({"kind": "fixture_server", "detail": "late"}, 3)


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
            record.interrupt({"kind": "exception", "detail": "disk full"}, None)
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


if __name__ == "__main__":
    raise SystemExit(pytest.main([__file__, "-q"]))
