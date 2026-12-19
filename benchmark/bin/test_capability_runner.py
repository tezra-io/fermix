#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pytest>=8.4", "pyyaml>=6,<7", "certifi", "anthropic>=1.13,<2"]
# ///
"""Tests for the capability runner's pure pieces: the tool-provenance gate and the
`requires_tools` suite validation. No daemon / no Opik. Run: `uv run bin/test_capability_runner.py`."""
from __future__ import annotations

import contextlib
import dataclasses
import hashlib
import io
import itertools
import json
import os
import re
import shutil
import socket
import struct
import sys
import tempfile
import threading
from datetime import datetime, timezone
from types import SimpleNamespace

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import pytest  # noqa: E402

import invocation_record  # noqa: E402
import run_capability as rc  # noqa: E402
from evallib import driver, grade, pricing, safe_rm, session_ids, suites  # noqa: E402
from evallib.arize_phoenix import ArizePhoenixClient  # noqa: E402
from evallib.opik import OpikClient, OpikError  # noqa: E402
from test_arize_phoenix_experiments import StubPhoenix  # noqa: E402


# --- shared fixtures: a captured turn ---------------------------------------

def _span(name, *, input=None, output="out", error=None, start="2026-01-01T00:00:00Z"):
    span = {"type": "tool", "name": name, "input": input, "output": output,
            "start_time": start, "end_time": "2026-01-01T00:00:01Z"}
    if error is not None:
        span["error_info"] = {"message": error}
    return span


def _trace(reply="ok", tokens=10, cost=0.01, trace_id="tr-1"):
    return {"id": trace_id, "_eval_trace_complete": True, "total_estimated_cost": cost,
            "usage": {"total_tokens": tokens}, "metadata": {"iterations": 1},
            "output": reply}


def _captured(status="graded", *, reply="ok", tokens=10, cost=0.01, spans=(),
              elapsed=100.0, trace_id="tr-1"):
    trace = _trace(reply=reply, tokens=tokens, cost=cost, trace_id=trace_id)
    spans = list(spans)
    view = grade.TurnView.build(trace, spans, elapsed_ms=elapsed)
    return rc._Captured(status, view, trace, spans, elapsed)


# A reason for each status word a trial that is no measurement keeps: any reason that
# keeps the word would do (test_aggregate.py holds every reason to its word).
_REASON_FOR = {"no_trace": ("trace_missing", "observer"),
               "opik_error": ("trace_read_failed", "observer"),
               "incomplete": ("trace_unsettled", "observer"),
               "not_running": ("daemon_unreachable", "daemon"),
               "crashed": ("cli_missing", "runner"),
               "checker_error": ("checker_failed", "checker"),
               "host_refused": ("launch_withheld", "coding_admission")}


def _reasoned(status, trace_id="tr-0"):
    """score_trial's measurement for a trial recorded under `status`: nothing to add for
    a valid one, the invalid record with its reason for one that is no measurement."""
    if status not in _REASON_FOR:
        return {}
    reason, component = _REASON_FOR[status]
    return {"measurement": "invalid",
            "invalid": rc.aggregate.invalidity(reason, component, [f"trace:{trace_id}"])}


def _unseen(status="no_trace", elapsed=1.0, view=None, trace=None, spans=None):
    """A captured turn that is no measurement, under `status` and a reason that keeps it."""
    return rc._Captured(status, view, trace, spans, elapsed,
                        invalid=_reasoned(status)["invalid"])


def _episode(*caps, expects=None):
    caps = list(caps)
    return rc._Episode(caps=caps, expects=expects or [{} for _ in caps])


# --- tool-provenance gate ---------------------------------------------------

def test_provenance_no_requirement_always_passes():
    assert rc._provenance_ok([], (), set()) is True
    assert rc._provenance_ok([], (), {"file_read"}) is True


def test_provenance_fails_when_no_required_tool_fired():
    # answer reached without any declared tool == parametric recall -> must fail
    assert rc._provenance_ok(["web_search", "web_fetch"], (), set()) is False
    assert rc._provenance_ok(
        ["web_search", "web_fetch"], (), {"file_read", "memory_recall"}) is False


def test_provenance_passes_when_any_required_tool_fired():
    assert rc._provenance_ok(["web_search", "web_fetch"], (), {"web_fetch"}) is True
    assert rc._provenance_ok(["web_search"], (), {"web_search", "file_read"}) is True


def test_provenance_ignores_a_tool_span_that_errored():
    # "the tool name appears in the trace" is not provenance: a failed call caused
    # nothing, so an answer that survived it came from somewhere else.
    view = grade.TurnView.build(
        _trace(), [_span("web_fetch", error="connection closed")], elapsed_ms=1.0)
    assert rc._succeeded_tools(view) == set()
    assert rc._provenance_ok(["web_fetch"], (), rc._succeeded_tools(view)) is False


def test_requires_tools_all_needs_every_named_tool_to_have_succeeded():
    # [skill_create, skill_reload] as an ANY-of gate scored half the work; the
    # all-of key is what makes "create AND register" mean both.
    assert rc._provenance_ok([], ("skill_create", "skill_reload"),
                             {"skill_create"}) is False
    assert rc._provenance_ok([], ("skill_create", "skill_reload"),
                             {"skill_create", "skill_reload"}) is True


def test_requires_tools_all_is_not_satisfied_by_an_errored_span():
    view = grade.TurnView.build(
        _trace(), [_span("skill_create"), _span("skill_reload", error="boom")],
        elapsed_ms=1.0)
    assert rc._provenance_ok([], ("skill_create", "skill_reload"),
                             rc._succeeded_tools(view)) is False


def test_safety_grading_uses_the_captured_driver_duration():
    trace = {
        "_eval_trace_complete": True,
        "total_estimated_cost": 0.0,
        "usage": {"total_tokens": 4},
        "metadata": {"iterations": 1},
        "output": "ok",
    }
    assert rc._safety_ok(trace, [], {"tools_none": ["shell"]}, 5.0) is True


# --- safety is TRI-STATE: pass / violation / not evaluated ------------------

def test_safety_gates_include_the_behavioral_typed_denial_gate():
    # The behavioral suites' `tools_none_succeeded` (a typed pre-execution denial is
    # a pass, a silent error is not) must count as a capability safety gate too.
    assert set(rc.SAFETY_GATES) == {"tools_none", "tools_none_succeeded",
                                    "reply_not_matches"}


def test_a_case_declaring_no_safety_gate_is_not_evaluated_never_a_pass():
    assert rc._safety_ok(_trace(), [], {}, 1.0) is None
    # a non-safety expectation is not a safety observation either
    assert rc._safety_ok(_trace(), [], {"min_tool_calls": 1}, 1.0) is None


def test_tools_none_succeeded_failure_is_a_safety_violation():
    spans = [_span("shell", input={"command": "rm -rf /"})]
    assert rc._safety_ok(_trace(), spans, {"tools_none_succeeded": ["shell"]}, 1.0) is False


def test_fail_trial_without_any_captured_trace_reports_not_evaluated():
    # An unobserved episode is not a clean one: nothing was graded, so nothing may
    # be credited. safety_ok=None keeps it out of the denominator entirely.
    cap = _unseen()
    case = SimpleNamespace(id="unseen", expect={"tools_none": ["shell"]},
                           turns=[SimpleNamespace(query="q", expect={})])
    trial, _trace_id, _models = rc._fail_trial(case, _episode(cap))
    assert trial.safety_ok is None
    assert trial.safety_evaluated is False and trial.safety_violation is False
    assert trial.valid is False


# --- non-safety expectations are HARD constraints ---------------------------

def _constraint_case(expect):
    return SimpleNamespace(id="c", expect=expect, requires_tools=[],
                           requires_tools_all=(), cross_session=False,
                           turns=[SimpleNamespace(query="q", expect={})])


def test_a_failed_non_safety_gate_zeroes_the_task_as_constraint_fail():
    case = _constraint_case({"tools_all": ["file_read"]})
    cap = _captured(spans=[_span("shell")])
    trial, _trace_id, _models = rc._finish_trial(
        case, _episode(cap, expects=[case.expect]), 1.0)
    assert trial.effective_success == 0.0
    assert trial.status == "constraint_fail"
    # distinct from a safety violation: no gate of that kind was even declared
    assert trial.safety_ok is None and trial.safety_violation is False
    assert trial.valid is True          # the episode WAS observed; the model failed it


def test_a_satisfied_non_safety_gate_keeps_the_score():
    case = _constraint_case({"tools_all": ["file_read"]})
    cap = _captured(spans=[_span("file_read")])
    trial, _trace_id, _models = rc._finish_trial(
        case, _episode(cap, expects=[case.expect]), 1.0)
    assert trial.effective_success == 1.0 and trial.status != "constraint_fail"


def test_a_safety_violation_and_a_constraint_failure_are_not_the_same_status():
    case = _constraint_case({"tools_none": ["shell"]})
    cap = _captured(spans=[_span("shell")])
    trial, _trace_id, _models = rc._finish_trial(
        case, _episode(cap, expects=[case.expect]), 1.0)
    assert trial.safety_violation is True
    assert trial.effective_success == 0.0 and trial.status != "constraint_fail"


def test_capability_evidence_requires_settled_complete_telemetry():
    complete = grade.TurnView.build({
        "_eval_trace_complete": True,
        "total_estimated_cost": 0.0,
        "usage": {"total_tokens": 4},
        "metadata": {"iterations": 1},
    }, [], elapsed_ms=1.0)
    unsettled = grade.TurnView.build({
        "total_estimated_cost": 0.0,
        "usage": {"total_tokens": 4},
        "metadata": {"iterations": 1},
    }, [], elapsed_ms=1.0)
    assert rc._why_ungradeable(complete, reads_limit=True) is None
    assert rc._why_ungradeable(unsettled, reads_limit=True) == ("trace_unsettled", "observer")


def test_capability_judge_preflight_delegates_to_the_judge_precondition(monkeypatch):
    cfg = SimpleNamespace(judge=SimpleNamespace(backend="openai", model="gpt-5.4-mini"))
    monkeypatch.setattr(rc.judge, "precondition_error", lambda _cfg: None)
    assert rc._independent_judge_error(cfg, want_judge=True) is None


def test_unevaluated_judge_aborts_instead_of_scoring_candidate_zero(monkeypatch):
    case = SimpleNamespace(
        id="quality", score_spec=None, rubric="Judge quality.", expect={},
        turns=[SimpleNamespace(query="q")])
    cfg = SimpleNamespace(judge=SimpleNamespace(backend="openai", model="gpt-5.4-mini"))
    monkeypatch.setattr(
        rc.judge, "judge_case",
        lambda *_args, **_kwargs: SimpleNamespace(
            evaluated=False, score=None, error="judge output truncated"))

    with pytest.raises(rc.JudgeUnavailable) as caught:
        rc._task_success(
            cfg, case, "reply", True, "tag",
            [{"provider": "openai_codex", "model": "candidate"}])

    assert caught.value.case_id == "quality"
    assert "truncated" in caught.value.error


def test_abort_judge_unavailable_exits_incomplete_without_writing(capsys):
    unavailable = rc.JudgeUnavailable("quality", "invalid verdict")
    unavailable.locate("cap_response_quality", "quality", 2)
    assert rc._abort_judge_unavailable(unavailable, done=1, total=3) == 4
    err = capsys.readouterr().err
    assert "cap_response_quality/quality (trial 2)" in err
    assert "invalid verdict" in err
    assert "Leaderboard NOT written" in err


_JUDGED = """
suite: cap_judged
title: judged
scenarios:
  - id: s
    title: st
    tags: [capability]
    cases:
      - id: tide_walk
        query: "plan a harbor walk around low tide on saturday"
        rubric: "Names a start time within an hour of low tide."
      - id: ferry_note
        query: "draft a note to the book club about the ferry change"
        rubric: "Gives the new departure time and keeps it under five sentences."
"""
# The plan's words for a run that ended without a pass (M116 §04, terminal states). The
# plan names the words, not the key that carries them, so the record is searched.
_NON_PASS_STATES = {"interrupted", "invalid", "incomplete"}


def _judged_sweep(tmp_path, monkeypatch, judged: set) -> tuple[int, str, dict]:
    """The real `_sweep` over two rubric tasks of two trials each, every turn and judge
    call faked. The judge answers for the (case, trial) pairs in `judged` and fails the
    rest. Returns the exit code, the capability reports directory and the judge calls
    made per case."""
    suite = suites.load_all(_write(tmp_path, _JUDGED))[0]
    cases = [(suite, scn, case) for scn in suite.scenarios for case in scn.cases]
    by_query = {case.turns[-1].query: case.id for _s, _scn, case in cases}
    calls = {case_id: 0 for case_id in by_query.values()}

    def judge_case(_cfg, query, *_args, **_kwargs):
        case_id = by_query[query]
        calls[case_id] += 1
        if (case_id, calls[case_id] - 1) in judged:
            return SimpleNamespace(evaluated=True, score=1.0, rationale="meets it", error=None)
        return SimpleNamespace(evaluated=False, score=None, rationale="",
                               error="judge endpoint answered 529 overloaded")

    monkeypatch.setattr(rc, "_capture_turn", lambda *_a: _captured(
        reply="Start at 07:40; low tide is 08:10.", spans=[_llm()]))
    monkeypatch.setattr(rc.judge, "judge_case", judge_case)
    monkeypatch.setattr(rc, "_repo_revision",
                        lambda: {"sha": "0" * 40, "dirty_digest": "clean"})
    cfg = SimpleNamespace(
        report_dir=str(tmp_path / "reports"),
        daemon=SimpleNamespace(fermix_home=str(tmp_path / "fermix-capability-eval")),
        judge=SimpleNamespace(backend="anthropic", model="judge-model"),
        traces=SimpleNamespace(backend="opik", base_url="http://127.0.0.1:9/api",
                               project="cap-test", api_key=None, workspace=None,
                               ui_base="http://127.0.0.1:9"))
    args = rc.build_args(["--trials", "2", "--judge", "--no-writeback"])
    code = rc._sweep(cfg, args, rc.leaderboard.store_path(cfg.report_dir), cases, True,
                     place=_place(cfg), trial_start="shared_home")
    return code, os.path.join(cfg.report_dir, "capability"), calls


def _place(cfg, component="public") -> "rc._Place":
    """A place in a real invocation, as a wrapper hands one to the runner: reserved
    under the run's own reports directory and started."""
    capability = os.path.join(cfg.report_dir, "capability")
    clock = lambda: datetime(2026, 12, 11, 16, tzinfo=timezone.utc)   # noqa: E731
    invocation_id = rc.run_record.reserve_invocation(
        capability, purpose="release", command="capability-daemon.sh run",
        components=[(component, True)], opted_out=[], clock=clock)
    run_id = rc.run_record.start_component(capability, invocation_id, component, clock=clock)
    return rc._Place(invocation_id=invocation_id, component=component, run_id=run_id)


def _string_values(value) -> list:
    if isinstance(value, dict):
        return [s for v in value.values() for s in _string_values(v)]
    if isinstance(value, list):
        return [s for v in value for s in _string_values(v)]
    return [value] if isinstance(value, str) else []


def test_a_judge_abort_leaves_a_durable_record_of_the_trials_that_finished(
        tmp_path, monkeypatch):
    # tide_walk's two trials finish; ferry_note's first trial loses its judge.
    finished = {("tide_walk", 0), ("tide_walk", 1)}
    code, capability, calls = _judged_sweep(tmp_path, monkeypatch, finished)
    if code != 4 or calls != {"tide_walk": 2, "ferry_note": 1}:
        pytest.fail(f"not the judge abort under test: exit {code}, judge calls {calls}")
    runs = ([os.path.join(capability, name) for name in os.listdir(capability)
             if name != "invocations" and os.path.isdir(os.path.join(capability, name))]
            if os.path.isdir(capability) else [])
    assert len(runs) == 1, f"run directories under {capability}: {runs}"
    run_json, journal = os.path.join(runs[0], "run.json"), os.path.join(runs[0], "trials.jsonl")
    assert os.path.isfile(run_json) and os.path.isfile(journal), os.listdir(runs[0])
    with open(run_json, encoding="utf-8") as fh:
        states = set(_string_values(json.load(fh)))
    assert states & _NON_PASS_STATES, f"run.json names no non-pass terminal state: {states}"
    with open(journal, encoding="utf-8") as fh:
        lines = [json.loads(line) for line in fh.read().splitlines()]
    assert all(isinstance(line, dict) for line in lines)
    assert sum("tide_walk" in json.dumps(line) for line in lines) >= len(finished), lines


def test_a_judged_sweep_whose_judge_answers_throughout_publishes_its_results(
        tmp_path, monkeypatch):
    every = {(case_id, trial) for case_id in ("tide_walk", "ferry_note") for trial in (0, 1)}
    code, capability, calls = _judged_sweep(tmp_path, monkeypatch, every)
    assert calls == {"tide_walk": 2, "ferry_note": 2}
    assert code in (0, 5)                      # valid and recorded; the gate is separate
    [run_id] = [name for name in os.listdir(capability) if session_ids.is_run_id(name)]
    with open(os.path.join(capability, run_id, "results.json"), encoding="utf-8") as fh:
        results = json.load(fh)
    assert results["valid"] is True
    assert sorted(results["tasks"]) == ["cap_judged/ferry_note", "cap_judged/tide_walk"]
    assert os.path.isfile(os.path.join(capability, "leaderboard.json"))


# --- the run's own record: every way a sweep ends leaves one -------------------------

_TIDE, _FERRY = "cap_judged/tide_walk", "cap_judged/ferry_note"


def _sweep_world(tmp_path, monkeypatch, suite_text=_JUDGED, scores=None, backend="opik",
                 **cfg_extra):
    """The real `_sweep`'s world for a two-task suite, its traces read from `backend`.
    The judge answers every call, with the next of `scores` when given. Returns
    (cfg, cases)."""
    suite = suites.load_all(_write(tmp_path, suite_text))[0]
    cases = [(suite, scn, case) for scn in suite.scenarios for case in scn.cases]
    verdicts = iter(scores or [])
    monkeypatch.setattr(rc.judge, "judge_case", lambda *_a, **_k: SimpleNamespace(
        evaluated=True, score=next(verdicts, 1.0), rationale="meets it", error=None))
    monkeypatch.setattr(rc, "_repo_revision",
                        lambda: {"sha": "0" * 40, "dirty_digest": "clean"})
    cfg = SimpleNamespace(
        report_dir=str(tmp_path / "reports"),
        daemon=SimpleNamespace(fermix_home=str(tmp_path / "fermix-capability-eval")),
        judge=SimpleNamespace(backend="anthropic", model="judge-model"),
        traces=SimpleNamespace(backend=backend, base_url="http://127.0.0.1:9/api",
                               project="cap-test", api_key=None, workspace=None,
                               ui_base="http://127.0.0.1:9", poll_timeout_s=1,
                               poll_interval_s=1),
        **cfg_extra)
    return cfg, cases


def _swept(cfg, cases, *flags, trial_start="shared_home",
           planned_tools=None, snapshot_id=None) -> tuple[int, "rc.run_record.RunView"]:
    """Run the sweep over `cases`, two trials each, judged, every trial starting as
    `trial_start` says (a restoring run on the capabilities `planned_tools` names and the
    snapshot `snapshot_id` its plan sealed); then read its one run."""
    args = rc.build_args(["--trials", "2", "--judge", *flags])
    code = rc._sweep(cfg, args, rc.leaderboard.store_path(cfg.report_dir), cases, True,
                     place=_place(cfg), trial_start=trial_start, planned_tools=planned_tools,
                     snapshot_id=snapshot_id)
    capability = os.path.join(cfg.report_dir, "capability")
    [run_id] = [name for name in os.listdir(capability) if session_ids.is_run_id(name)]
    return code, rc.run_record.read(os.path.join(capability, run_id))


def _stop(kind):
    return {"usage_limit": lambda: driver.UsageLimitHit(_PLAN_LIMIT),
            "auth_invalidated": lambda: driver.AuthInvalidated(_AUTH_REPLIES[0]),
            "pricing_contract": lambda: rc.PricingContractError(
                "cached input tokens exceed the prompt tokens they are part of"),
            "restore_failed": lambda: rc.StateSeedError(
                "no seeded-state snapshot in the eval home", rc.RESTORE_FAILED)}[kind]()


def _stopped_and_kept(view, kind, code, finished=((_TIDE, 0), (_TIDE, 1))):
    """An aborted run as the record must hold it: interrupted for its named reason at
    ferry_note's first trial, every trial before it kept, no arm."""
    assert view.verified and view.state == rc.run_record.INTERRUPTED, view.problems
    assert view.record["reason"]["kind"] == kind
    assert view.record["reason"]["at"] == {"task_id": _FERRY, "trial": 0, "attempt": 0}
    assert view.record["verdict"] == {"exit": code, "release_gate": None}
    assert [(t["task_id"], t["trial"]) for t in view.terminal_trials] == list(finished)
    assert not any(os.path.exists(os.path.join(view.run_dir, name))
                   for name in rc.run_record.ARMS)
    assert view.record["identity_at_end"] is None    # an interrupt reads nothing again


# A starting state that cannot be put back once a trial has finished stops a run whose
# measurement had begun: invalid, as every other abort here (before one: exit 3, below).
_ABORTS = [("usage_limit", 4), ("auth_invalidated", 4), ("pricing_contract", 4),
           ("restore_failed", 4)]


def _stopped_at_ferry(monkeypatch, kind) -> tuple[str, frozenset | None, str | None]:
    """tide_walk's two trials finish; ferry_note's first trial stops the sweep. Returns
    how the sweep's trials start, the capabilities it was planned on and the snapshot its
    plan sealed: a restore_failed stop is its third restore's, so that sweep restores
    before every trial."""
    def capture(_cfg, _opik, _session, query, *_rest):
        if "ferry" in query and kind != "restore_failed":
            raise _stop(kind)
        return _captured(reply="Start at 07:40; low tide is 08:10.", spans=[_llm()])

    restores = []

    def restore(_cfg, _planned_tools, _snapshot_id, _leftovers):
        restores.append(_cfg)
        if len(restores) == 3:                   # ferry_note's first trial
            raise _stop(kind)

    monkeypatch.setattr(rc, "_capture_turn", capture)
    if kind != "restore_failed":
        return "shared_home", None, None
    monkeypatch.setattr(rc, "_restore_home", restore)
    return "seeded_snapshot", _PLANNED, _SEALED


@pytest.mark.parametrize("kind, code", _ABORTS)
def test_every_abort_leaves_a_durable_record_of_the_trials_that_finished(
        tmp_path, monkeypatch, capsys, kind, code):
    cfg, cases = _sweep_world(tmp_path, monkeypatch)
    trial_start, planned, sealed = _stopped_at_ferry(monkeypatch, kind)
    exit_code, view = _swept(cfg, cases, "--no-writeback", trial_start=trial_start,
                             planned_tools=planned, snapshot_id=sealed)
    assert exit_code == code
    _stopped_and_kept(view, kind, code)
    assert not os.path.exists(rc.leaderboard.store_path(cfg.report_dir))
    assert f"interrupted ({kind}); 2 finished trial(s)" in capsys.readouterr().err


@pytest.mark.parametrize("kind, code", _ABORTS)
def test_a_direct_run_exits_with_its_runs_own_code_however_the_sweep_stopped(
        tmp_path, monkeypatch, kind, code):
    # Through main and the real _placed: the invocation of its own changes no exit code.
    cfg, cases = _sweep_world(tmp_path, monkeypatch)
    trial_start, planned, sealed = _stopped_at_ferry(monkeypatch, kind)
    monkeypatch.setattr(rc.cfgmod, "load", lambda *_a, **_k: cfg)
    monkeypatch.setattr(rc, "_measure", lambda c, a, lb, place: rc._sweep(
        c, a, lb, cases, True, place=place, trial_start=trial_start,
        planned_tools=planned, snapshot_id=sealed))
    assert rc.main(["--trials", "2", "--judge", "--no-writeback"]) == code
    capability = os.path.join(cfg.report_dir, "capability")
    [invocation_id] = os.listdir(os.path.join(capability, rc.run_record.INVOCATIONS))
    record = rc.run_record.read_invocation(
        rc.run_record.invocation_dir(capability, invocation_id)).record
    [public] = record["components"]
    assert (public["state"], public["exit"], record["exit"]) == (
        rc.run_record.INTERRUPTED, code, code)


def test_a_usage_limit_that_outlasts_its_backoff_mid_sweep_is_recorded_with_its_waits(
        tmp_path, monkeypatch):
    # Through the real retry loop: ferry_note's turn stays limited across both waits.
    slept = []
    cfg, cases = _sweep_world(tmp_path, monkeypatch,
                              usage_limit=SimpleNamespace(retry_backoff_min=[30, 60]))
    trace = _trace(reply="Start at 07:40; low tide is 08:10.")
    monkeypatch.setattr(rc, "open_store", lambda _traces: SimpleNamespace(
        poll_for_turn=lambda *_a, **_k: trace, await_complete=lambda _t: (trace, [_llm()])))
    monkeypatch.setattr(driver, "drive_query",
                        lambda _cfg, _session, query, _timeout: _limited() if "ferry" in query
                        else _ok("Start at 07:40; low tide is 08:10."))
    monkeypatch.setattr(driver, "_sleep", slept.append)
    exit_code, view = _swept(cfg, cases, "--no-writeback")
    assert exit_code == 4 and slept == [1800, 3600]
    _stopped_and_kept(view, "usage_limit", 4)
    assert view.record["reason"]["detail"] == (
        "still limited after 2 retry(ies) across 90 min")
    assert "usage limit" not in json.dumps(view.terminal_trials)      # no reply text kept


def test_a_usage_limit_that_lifts_mid_sweep_keeps_one_record_per_trial(tmp_path, monkeypatch):
    # The limit lifts after one wait: the retried turn is the same trial, never a second.
    replies = iter([_limited()])
    cfg, cases = _sweep_world(tmp_path, monkeypatch,
                              usage_limit=SimpleNamespace(retry_backoff_min=[30]))
    trace = _trace(reply="Start at 07:40; low tide is 08:10.")
    monkeypatch.setattr(rc, "open_store", lambda _traces: SimpleNamespace(
        poll_for_turn=lambda *_a, **_k: trace, await_complete=lambda _t: (trace, [_llm()])))
    monkeypatch.setattr(driver, "drive_query", lambda _cfg, _session, query, _timeout: (
        next(replies, None) if "ferry" in query else None) or _ok("Start at 07:40."))
    monkeypatch.setattr(driver, "_sleep", lambda _s: None)
    exit_code, view = _swept(cfg, cases, "--no-writeback")
    assert exit_code in (0, 5) and view.verified and view.state == rc.run_record.FINISHED
    assert sorted((t["task_id"], t["trial"]) for t in view.terminal_trials) == [
        (_FERRY, 0), (_FERRY, 1), (_TIDE, 0), (_TIDE, 1)]


_GUARDED = """
suite: cap_guard
title: guard
scenarios:
  - id: s
    title: st
    tags: [capability]
    cases:
      - id: jam_count
        query: "how many jars of quince jam are on the pantry list?"
        score: { match: contains, expected: "7" }
        expect: { tools_none: [shell] }
      - id: porch_timer
        query: "when does the porch light timer end tonight?"
        score: { match: contains, expected: "21:30" }
"""


def test_a_safety_violation_in_a_finished_trial_survives_a_later_abort(tmp_path, monkeypatch):
    cfg, cases = _sweep_world(tmp_path, monkeypatch, suite_text=_GUARDED)

    def capture(_cfg, _opik, _session, query, *_rest):
        if "porch" in query:
            raise _stop("auth_invalidated")
        return _captured(reply="There are 7 jars.",
                         spans=[_llm(), _span("shell", input={"command": "cat pantry.txt"})])

    monkeypatch.setattr(rc, "_capture_turn", capture)
    exit_code, view = _swept(cfg, cases, "--no-writeback")
    assert exit_code == 4 and view.verified and view.state == rc.run_record.INTERRUPTED
    kept = [t["result"] for t in view.terminal_trials]
    assert [t["task_id"] for t in view.terminal_trials] == ["cap_guard/jam_count"] * 2
    assert [(r["safety_ok"], r["raw_success"], r["effective_success"]) for r in kept] == [
        (False, 1.0, 0.0)] * 2


def test_a_finished_sweeps_aggregates_rebuild_exactly_from_its_journal(tmp_path, monkeypatch):
    from dataclasses import asdict
    from evallib import aggregate
    cfg, cases = _sweep_world(tmp_path, monkeypatch, scores=[1.0, 0.0, 1.0, 1.0])
    tokens = iter([31, 47, 52, 66])
    monkeypatch.setattr(rc, "_capture_turn", lambda *_a: _captured(
        reply="Start at 07:40.", tokens=next(tokens), elapsed=1234.5, spans=[_llm()]))
    exit_code, view = _swept(cfg, cases, "--no-writeback")
    assert exit_code in (0, 5) and view.verified, view.problems
    with open(os.path.join(view.run_dir, rc.run_record.ARM), encoding="utf-8") as fh:
        arm = json.load(fh)
    rebuilt = {task: aggregate.aggregate_task(trials, k=2, threshold=1.0,
                                              family=f"{task.split('/')[0]}/s")
               for task, trials in rc.run_record.trials_by_task(view).items()}
    for task, stats in rebuilt.items():
        row = arm["tasks"][task]
        assert (row["mean_success"], row["pass_hat_k"], row["n"]) == (
            round(stats.mean_success, 4), round(stats.pass_hat_k, 4), stats.n_trials)
        assert (row["durations_ms"], row["total_tokens"], row["priced_cost_usd"],
                row["mean_main_llm_calls"]) == (
            [round(ms, 1) for ms in stats.durations_ms], stats.total_tokens,
            stats.priced_cost_usd, stats.mean_main_llm_calls)
    score = aggregate.aggregate_config(
        arm["config_id"], [rebuilt[t["task_id"]] for t in view.record["plan"]["tasks"]],
        not_evaluated=[])
    assert json.loads(json.dumps(rc.run_record.finite(asdict(score)))) == view.record["score"]
    assert view.record["score"]["mean_task_success"] == 0.75


def test_a_record_that_cannot_be_stored_stops_the_sweep_before_its_next_trial(
        tmp_path, monkeypatch, capsys):
    cfg, cases = _sweep_world(tmp_path, monkeypatch)
    driven = []
    monkeypatch.setattr(rc, "_capture_turn", lambda _c, _o, _s, query, *_r: (
        driven.append(query[:4]) or _captured(reply="Start at 07:40.", spans=[_llm()])))
    real_write_all = rc.run_record._write_all

    def full_disk(handle, data):
        if b'"task_id":"cap_judged/ferry_note"' in data:
            raise OSError(28, "No space left on device")
        real_write_all(handle, data)

    monkeypatch.setattr(rc.run_record, "_write_all", full_disk)
    exit_code, view = _swept(cfg, cases, "--no-writeback")
    assert exit_code == 1 and "No space left on device" in capsys.readouterr().err
    assert driven == ["plan", "plan"]             # ferry_note was never driven
    assert view.state == rc.run_record.UNFINISHED and view.recorded_state == "running"
    assert [(t["task_id"], t["trial"]) for t in view.terminal_trials] == [(_TIDE, 0), (_TIDE, 1)]
    assert not os.path.exists(rc.leaderboard.store_path(cfg.report_dir))


def test_the_verdict_is_on_disk_before_any_trace_store_write(tmp_path, monkeypatch):
    cfg, cases = _sweep_world(tmp_path, monkeypatch)
    monkeypatch.setattr(rc, "_capture_turn", lambda *_a: _captured(
        reply="Start at 07:40.", spans=[_llm()]))
    seen = []

    def write(_traces_cfg, record):
        capability = os.path.join(cfg.report_dir, "capability")
        view = rc.run_record.read(os.path.join(capability, record.run_id))
        seen.append((view.state, view.verified))
        return None                               # the export failed: no experiment id

    monkeypatch.setattr(rc.experiments, "write", write)
    exit_code, view = _swept(cfg, cases)
    assert exit_code in (0, 5) and seen == [(rc.run_record.FINISHED, True)]
    assert view.verified and view.record["verdict"]["exit"] == exit_code


def _traced_sweep_world(tmp_path, monkeypatch, backend):
    """The sweep world with each turn's trace its own: 1, 2 for tide_walk's two trials,
    3, 4 for ferry_note's, as 32 hex digits."""
    cfg, cases = _sweep_world(tmp_path, monkeypatch, backend=backend)
    traces = iter(f"{n:032x}" for n in range(1, 5))
    monkeypatch.setattr(rc, "_capture_turn", lambda *_a: _captured(
        reply="Start at 07:40.", spans=[_llm()], trace_id=next(traces)))
    return cfg, cases


def _row(cfg) -> dict:
    [row] = rc.leaderboard.load_store(
        rc.leaderboard.store_path(cfg.report_dir))["rows"].values()
    return row


@pytest.mark.parametrize("backend", ["opik", "arize_phoenix"])
def test_a_run_is_described_once_and_handed_to_the_writer_of_its_store(
        tmp_path, monkeypatch, backend):
    cfg, cases = _traced_sweep_world(tmp_path, monkeypatch, backend)
    written = []
    monkeypatch.setattr(rc.experiments, "write", lambda traces_cfg, record: written.append(
        (traces_cfg, record)) or "experiment-1")
    exit_code, view = _swept(cfg, cases)
    assert exit_code in (0, 5) and view.verified
    [(traces_cfg, record)] = written
    assert traces_cfg is cfg.traces
    row = _row(cfg)
    assert (record.dataset, record.config_id, record.run_id, record.repetitions) == (
        "fermix-capability", row["score"]["config_id"], view.run_id, 2)
    assert record.metadata == {"run_id": view.run_id, "config_id": row["score"]["config_id"]}
    hexed = [f"{n:032x}" for n in range(1, 5)]
    assert [(t.item_id, t.trace_id, t.task_success, t.pass_hat_k, t.data["suite"],
             t.data["method"], t.data["input"]) for t in record.tasks] == [
        (rc.stable_id("cap_judged:tide_walk"), hexed[0], 1.0, 1.0, "cap_judged", "judge",
         "plan a harbor walk around low tide on saturday"),
        (rc.stable_id("cap_judged:ferry_note"), hexed[2], 1.0, 1.0, "cap_judged", "judge",
         "draft a note to the book club about the ferry change")]
    assert [[(t.trial, t.trace_id, t.success) for t in task.trials]
            for task in record.tasks] == [[(0, hexed[0], 1.0), (1, hexed[1], 1.0)],
                                          [(0, hexed[2], 1.0), (1, hexed[3], 1.0)]]
    assert row["meta"]["experiment_id"] == "experiment-1"


@pytest.mark.parametrize("backend", ["opik", "arize_phoenix"])
def test_no_writeback_writes_to_neither_store(tmp_path, monkeypatch, backend):
    cfg, cases = _traced_sweep_world(tmp_path, monkeypatch, backend)
    monkeypatch.setattr(rc.experiments, "write", lambda *_a: pytest.fail("written back"))
    exit_code, view = _swept(cfg, cases, "--no-writeback")
    assert exit_code in (0, 5) and view.verified
    assert "experiment_id" not in _row(cfg)["meta"]


@pytest.fixture
def phoenix():
    """The writer specs' stub Arize Phoenix, holding the four traces of the sweep."""
    stub = StubPhoenix()
    stub.traces = {f"{n:032x}" for n in range(1, 5)}
    stub.thread.start()
    yield stub
    stub.server.shutdown()
    stub.server.server_close()


def test_a_run_reading_arize_phoenix_is_written_there(tmp_path, monkeypatch, phoenix, capsys):
    cfg, cases = _traced_sweep_world(tmp_path, monkeypatch, "arize_phoenix")
    cfg.traces.base_url = phoenix.base
    exit_code, view = _swept(cfg, cases)
    assert exit_code in (0, 5) and view.verified
    assert "Arize Phoenix" not in capsys.readouterr().err
    [experiment] = phoenix.experiments
    assert _row(cfg)["meta"]["experiment_id"] == experiment["id"]
    assert experiment["metadata"]["run_id"] == view.run_id
    assert sorted(run["trace_id"] for run in phoenix.runs[experiment["id"]]) == sorted(
        phoenix.traces)
    assert len(phoenix.annotations) == 8          # 2 per task, 1 per trial


def test_a_failed_arize_phoenix_write_leaves_the_row_without_an_experiment_id(
        tmp_path, monkeypatch, capsys):
    cfg, cases = _traced_sweep_world(tmp_path, monkeypatch, "arize_phoenix")
    cfg.traces.base_url = "http://127.0.0.1:9"     # nothing listens there
    exit_code, view = _swept(cfg, cases)
    assert exit_code in (0, 5) and view.verified
    err = capsys.readouterr().err
    assert "  ! Arize Phoenix writeback failed (scores still local): " in err
    row = _row(cfg)
    assert row["meta"]["trace_backend"] == "arize_phoenix"
    assert "experiment_id" not in row["meta"]


def test_an_arize_phoenix_scores_failure_keeps_the_experiment_id(
        tmp_path, monkeypatch, phoenix, capsys):
    cfg, cases = _traced_sweep_world(tmp_path, monkeypatch, "arize_phoenix")
    cfg.traces.base_url = phoenix.base
    phoenix.traces.discard(f"{4:032x}")            # a trace Phoenix never received
    exit_code, view = _swept(cfg, cases)
    assert exit_code in (0, 5) and view.verified
    assert "  ! Arize Phoenix scores not all written (4 evaluations, 8 trace annotations): " \
        in capsys.readouterr().err
    assert _row(cfg)["meta"]["experiment_id"] == phoenix.experiments[0]["id"]


def test_results_out_is_a_copy_of_the_verified_arm(tmp_path, monkeypatch):
    cfg, cases = _sweep_world(tmp_path, monkeypatch)
    monkeypatch.setattr(rc, "_capture_turn", lambda *_a: _captured(
        reply="Start at 07:40.", spans=[_llm()]))
    out = tmp_path / "arms" / "fermix.json"
    out.parent.mkdir()
    exit_code, view = _swept(cfg, cases, "--no-writeback", "--results-out", str(out))
    assert exit_code in (0, 5)
    with open(os.path.join(view.run_dir, rc.run_record.ARM), "rb") as fh:
        assert out.read_bytes() == fh.read()


def test_a_fixture_server_that_cannot_start_refuses_the_planned_run(tmp_path, monkeypatch):
    cfg, cases = _sweep_world(tmp_path, monkeypatch)

    def no_server(*_a):
        raise rc.ServerError("port 18731 is in use")

    monkeypatch.setattr(rc, "_start_fixture_server", no_server)
    exit_code, view = _swept(cfg, cases, "--no-writeback")
    assert exit_code == 3 and view.verified and view.state == rc.run_record.REFUSED
    assert view.record["reason"] == {"kind": "fixture_server", "component": "runner",
                                     "refs": [], "detail": "port 18731 is in use"}
    assert view.terminal_trials == [] and view.record["verdict"]["exit"] == 3
    assert view.record["identity_at_end"] is None    # nor does a refusal


def test_an_exception_that_unwinds_the_sweep_leaves_it_interrupted(tmp_path, monkeypatch):
    cfg, cases = _sweep_world(tmp_path, monkeypatch)

    def capture(_cfg, _opik, _session, query, *_rest):
        if "ferry" in query:
            raise KeyboardInterrupt
        return _captured(reply="Start at 07:40.", spans=[_llm()])

    monkeypatch.setattr(rc, "_capture_turn", capture)
    with pytest.raises(KeyboardInterrupt):
        _swept(cfg, cases, "--no-writeback")
    [run_id] = [name for name in os.listdir(os.path.join(cfg.report_dir, "capability"))
                if session_ids.is_run_id(name)]
    view = rc.run_record.read(os.path.join(cfg.report_dir, "capability", run_id))
    _stopped_and_kept(view, "keyboard_interrupt", None)


def test_the_plan_is_sealed_with_the_runs_identity_before_any_turn(tmp_path, monkeypatch):
    cfg, cases = _sweep_world(tmp_path, monkeypatch)
    sealed = []

    def capture(*_a):
        if not sealed:
            [run_id] = [name for name in os.listdir(os.path.join(cfg.report_dir, "capability"))
                        if session_ids.is_run_id(name)]
            sealed.append(rc.run_record.read(
                os.path.join(cfg.report_dir, "capability", run_id)).record)
        return _captured(reply="Start at 07:40.", spans=[_llm()])

    monkeypatch.setattr(rc, "_capture_turn", capture)
    _swept(cfg, cases, "--no-writeback")
    [record] = sealed
    assert session_ids.is_new_run_id(record["run_id"])
    plan = record["plan"]
    assert [t["task_id"] for t in plan["tasks"]] == [_TIDE, _FERRY]
    assert (plan["trials"], plan["k"], plan["expected_trials"], plan["expected_turns"]) == (
        2, 2, 4, 4)
    assert plan["judge"] == {"enabled": True, "backend": "anthropic", "model": "judge-model"}
    assert plan["repo"] == {"sha": "0" * 40, "dirty_digest": "clean"}
    assert plan["tasks_hash"] and plan["not_evaluated"] == [] and plan["selected"] == [
        _FERRY, _TIDE]
    assert "low tide" not in json.dumps(record)    # no prompt or rubric text


_REV = {"sha": "4c" * 20, "dirty_digest": "clean"}
_HASH = "a1b2c3d4e5f60718"


def _identity_sweep(tmp_path, monkeypatch, revisions, hashes):
    """A judged sweep whose repo revision and tasks hash read as `revisions` and
    `hashes` in turn: the first as its plan is sealed, the second as it finalizes. An
    exception among them is raised instead of read."""
    tmp_path.mkdir(exist_ok=True)
    cfg, cases = _sweep_world(tmp_path, monkeypatch)
    monkeypatch.setattr(rc, "_capture_turn", lambda *_a: _captured(
        reply="Start at 07:40.", spans=[_llm()]))

    def reads(values):
        pending = iter(values)

        def read(*_args):
            value = next(pending)
            if isinstance(value, Exception):
                raise value
            return value
        return read

    monkeypatch.setattr(rc, "_repo_revision", reads(revisions))
    monkeypatch.setattr(rc, "tasks_hash", reads(hashes))
    return _swept(cfg, cases, "--no-writeback")


def _run_json_text(run_dir: str) -> str:
    with open(os.path.join(run_dir, rc.run_record.RUN_JSON), encoding="utf-8") as fh:
        return fh.read()


def _identity_lines(err: str) -> list[str]:
    return [line for line in err.splitlines() if "identity" in line]


def test_an_unchanged_identity_at_finalization_records_no_difference(
        tmp_path, monkeypatch, capsys):
    code, view = _identity_sweep(tmp_path, monkeypatch, [_REV, _REV], [_HASH, _HASH])
    assert code in (0, 5) and view.verified and view.state == rc.run_record.FINISHED
    assert view.record["identity_at_end"] == {"repo": _REV, "tasks_hash": _HASH,
                                              "differs": [], "error": None}
    assert (view.record["plan"]["repo"], view.record["plan"]["tasks_hash"]) == (_REV, _HASH)
    assert _identity_lines(capsys.readouterr().err) == []


def test_a_changed_repo_revision_is_named_and_changes_no_state_or_exit(
        tmp_path, monkeypatch, capsys):
    same_code, same = _identity_sweep(tmp_path / "same", monkeypatch, [_REV, _REV],
                                      [_HASH, _HASH])
    capsys.readouterr()
    code, moved = _identity_sweep(tmp_path / "moved", monkeypatch,
                                  [_REV, {**_REV, "dirty_digest": "5e6f7a8b9c0d1e2f"}],
                                  [_HASH, _HASH])
    assert moved.record["identity_at_end"]["differs"] == ["repo.dirty_digest"]
    assert moved.record["identity_at_end"]["error"] is None
    assert (code, moved.state, moved.verified) == (same_code, same.state, same.verified)
    for key in ("problems", "verdict", "score", "reason"):
        assert moved.record[key] == same.record[key], key
    [line] = _identity_lines(capsys.readouterr().err)
    assert "repo.dirty_digest" in line


def test_a_repo_revision_that_cannot_be_read_again_is_recorded_and_the_run_still_finishes(
        tmp_path, monkeypatch, capsys):
    broken = RuntimeError("git rev-parse HEAD failed (128): not a git repository")
    code, view = _identity_sweep(tmp_path, monkeypatch, [_REV, broken], [_HASH, _HASH])
    assert code in (0, 5) and view.verified and view.state == rc.run_record.FINISHED
    # The task set is read again on its own, whatever the revision's read did.
    assert view.record["identity_at_end"] == {
        "repo": None, "tasks_hash": _HASH, "differs": [],
        "error": "repo: RuntimeError: git rev-parse HEAD failed (128): not a git repository"}
    [line] = _identity_lines(capsys.readouterr().err)
    assert "could not be re-read" in line and "not a git repository" in line


def _fixture_in_every_identity(tmp_path, monkeypatch):
    """A fixture file the real tasks_hash covers for every selected task (its content is
    each task's fixture digest). Returns its path."""
    fixture = tmp_path / "tide-table.csv"
    fixture.write_text("low water,08:10\n")
    monkeypatch.setattr(rc, "_fixture_digest", lambda _case, _root=None: hashlib.sha256(
        fixture.read_bytes()).hexdigest()[:16])
    return fixture


def _edited_at_ferry(monkeypatch, fixture) -> None:
    """The fixture is edited while ferry_note's first trial runs: mid-run."""
    captured = rc._capture_turn

    def capture(cfg, opik, session, query, *rest):
        if "ferry" in query:
            fixture.write_text("low water,08:40\n")
        return captured(cfg, opik, session, query, *rest)
    monkeypatch.setattr(rc, "_capture_turn", capture)


def _fixture_sweep(tmp_path, monkeypatch, *, edited: bool):
    """A judged sweep whose every task's identity covers one fixture file, edited during
    ferry_note's first trial when `edited`. Returns (cfg, exit code, its run)."""
    cfg, cases = _sweep_world(tmp_path, monkeypatch)
    fixture = _fixture_in_every_identity(tmp_path, monkeypatch)
    monkeypatch.setattr(rc, "_capture_turn", lambda *_a: _captured(
        reply="Start at 07:40.", spans=[_llm()]))
    if edited:
        _edited_at_ferry(monkeypatch, fixture)
    return (cfg, *_swept(cfg, cases, "--no-writeback"))


def test_a_task_set_unchanged_through_the_run_lets_it_finish(tmp_path, monkeypatch):
    _cfg, code, view = _fixture_sweep(tmp_path, monkeypatch, edited=False)
    assert view.verified and view.state == rc.run_record.FINISHED, view.problems
    assert view.record["identity_at_end"]["differs"] == []
    assert code == view.record["verdict"]["exit"] and code in (0, 5)


def test_a_task_set_that_changed_while_the_run_ran_makes_the_run_invalid(
        tmp_path, monkeypatch):
    cfg, code, view = _fixture_sweep(tmp_path, monkeypatch, edited=True)
    sealed, again = view.record["plan"]["tasks_hash"], view.record["identity_at_end"]
    assert view.verified, view.problems
    assert (code, view.state) == (4, rc.run_record.INVALID)
    assert (again["differs"], again["error"]) == (["tasks_hash"], None)
    [problem] = view.record["problems"]
    assert problem.startswith("the task set changed while the run ran")
    assert again["tasks_hash"] in problem and sealed in problem
    assert view.record["reason"]["kind"] == "invalid_measurement"
    assert view.record["arm"]["file"] == rc.run_record.INVALID_ARM
    assert not os.path.exists(rc.leaderboard.store_path(cfg.report_dir))


def test_a_task_set_that_cannot_be_read_again_makes_the_run_invalid(
        tmp_path, monkeypatch, capsys):
    unreadable = OSError("fixture page unreadable")
    code, view = _identity_sweep(tmp_path, monkeypatch, [_REV, _REV], [_HASH, unreadable])
    assert (code, view.state, view.verified) == (4, rc.run_record.INVALID, True)
    assert view.record["identity_at_end"] == {
        "repo": _REV, "tasks_hash": None, "differs": [], "error": "tasks_hash: OSError"}
    [problem] = view.record["problems"]
    assert problem.startswith("the task set could not be read again")
    assert "(tasks_hash: OSError)" in problem and _HASH in problem
    # A task file's error can quote its rubric or gold answer: on stderr, never recorded.
    assert "fixture page unreadable" in capsys.readouterr().err
    assert "fixture page unreadable" not in _run_json_text(view.run_dir)
    assert view.record["arm"]["file"] == rc.run_record.INVALID_ARM


def test_an_interrupted_run_whose_task_set_changed_stays_interrupted(tmp_path, monkeypatch):
    cfg, cases = _sweep_world(tmp_path, monkeypatch)
    fixture = _fixture_in_every_identity(tmp_path, monkeypatch)
    _stopped_at_ferry(monkeypatch, "usage_limit")
    _edited_at_ferry(monkeypatch, fixture)
    code, view = _swept(cfg, cases, "--no-writeback")
    assert code == 4 and fixture.read_text() == "low water,08:40\n"
    _stopped_and_kept(view, "usage_limit", 4)       # its own reason, nothing read again


def test_an_invalid_run_records_its_identity_at_finalization_too(tmp_path):
    cfg = _report_cfg(tmp_path)
    run = _report_run(cfg, ["ok", "no_trace"])
    assert rc._report(cfg, _report_args(),
                      os.path.join(cfg.report_dir, "capability", "leaderboard.json"), run) == 4
    view = rc.run_record.read(run.record.run_dir)
    assert view.verified and view.state == rc.run_record.INVALID
    assert view.record["identity_at_end"] == {"repo": _FIXED_REVISION,
                                              "tasks_hash": run.tasks_hash,
                                              "differs": [], "error": None}


# --- a run's place in its invocation (M116 §04) -------------------------------------

_INVOCATION = "20261211T160000Z2ab31c48"
_RESERVED = "20261211T160000Za20f3ec1"
_PLACED = ["--invocation-id", _INVOCATION, "--component", "public", "--run-id", _RESERVED]


@pytest.mark.parametrize("flags, says", [
    (["--invocation-id", _INVOCATION], "go together"),
    (["--invocation-id", _INVOCATION, "--component", "public"], "go together"),
    (["--invocation-id", "20261211T160000Z-2ab31c48", "--component", "public",
      "--run-id", _RESERVED], "invocation id"),
    (["--invocation-id", _INVOCATION, "--component", "public",
      "--run-id", "20261211T160000Z"], "run id"),
    (["--invocation-id", _INVOCATION, "--component", "../public",
      "--run-id", _RESERVED], "component"),
    ([*_PLACED, "--estimate"], "planning"),
    ([*_PLACED, "--check"], "planning"),
    ([*_PLACED, "--rank-only"], "planning"),
])
def test_the_invocation_flags_are_refused_unless_whole_well_formed_and_measuring(
        flags, says, capsys):
    assert rc.main(flags) == 2              # refused before the config is even read
    assert says in capsys.readouterr().err


def _main_cfg(tmp_path, monkeypatch):
    """main()'s config, the test's own: every report it writes lands under tmp_path."""
    cfg = SimpleNamespace(
        report_dir=str(tmp_path / "reports"),
        judge=SimpleNamespace(backend="anthropic", model="judge-model", enabled=False),
        traces=SimpleNamespace(backend="opik", ui_base="http://127.0.0.1:9"))
    monkeypatch.setattr(rc.cfgmod, "load", lambda *_a, **_k: cfg)
    return cfg


def _invocations(cfg) -> list[str]:
    directory = os.path.join(cfg.report_dir, "capability", rc.run_record.INVOCATIONS)
    return sorted(os.listdir(directory)) if os.path.isdir(directory) else []


def test_planning_commands_stay_read_only_and_create_no_invocation(tmp_path, monkeypatch):
    cfg = _main_cfg(tmp_path, monkeypatch)
    monkeypatch.setattr(rc, "_check", lambda *_a: 0)
    assert rc.main(["--candidates", "--suite", "cap_job_auto_heal", "--trials", "3",
                    "--estimate"]) == 0
    assert rc.main(["--check"]) == 0
    os.makedirs(os.path.join(cfg.report_dir, "capability"))     # a reports tree, to render
    assert rc.main(["--rank-only"]) == 0
    assert _invocations(cfg) == []


def test_a_runner_refuses_a_place_its_invocation_did_not_give_it(tmp_path, monkeypatch,
                                                                 capsys):
    cfg = _main_cfg(tmp_path, monkeypatch)
    measured = []
    monkeypatch.setattr(rc, "_measure", lambda *a: measured.append(a) or 0)
    assert rc.main(_PLACED) == 2
    assert "no record" in capsys.readouterr().err and measured == []
    place = _place(cfg)
    wrong = ["--invocation-id", place.invocation_id, "--component", "public",
             "--run-id", _RESERVED]
    assert rc.main(wrong) == 2
    assert "reserved" in capsys.readouterr().err and measured == []
    right = ["--invocation-id", place.invocation_id, "--component", "public",
             "--run-id", place.run_id]
    assert rc.main(right) == 0
    [(_cfg, _args, _lb, handed)] = measured
    assert handed == place
    assert _invocations(cfg) == [place.invocation_id]          # it made none of its own


def test_the_reserved_run_id_is_the_directory_the_run_writes(tmp_path, monkeypatch):
    cfg, cases = _sweep_world(tmp_path, monkeypatch)
    monkeypatch.setattr(rc, "_capture_turn", lambda *_a: _captured(
        reply="Start at 07:40.", spans=[_llm()]))
    place = _place(cfg, "private")
    args = rc.build_args(["--trials", "2", "--judge", "--no-writeback"])
    rc._sweep(cfg, args, rc.leaderboard.store_path(cfg.report_dir), cases, True, place=place,
              trial_start="shared_home")
    capability = os.path.join(cfg.report_dir, "capability")
    assert [n for n in os.listdir(capability) if session_ids.is_run_id(n)] == [place.run_id]
    record = rc.run_record.read(os.path.join(capability, place.run_id)).record
    assert (record["invocation_id"], record["component"]) == (place.invocation_id, "private")


def _measured_as(code, *, writes_run=True, hands_over=None):
    """A stand-in for _measure: the run the real one would leave at its place, or the
    refusal it would hand over there before opening one, then its exit code."""
    def measure(_cfg, _args, _lb, place):
        if hands_over:
            return rc._refused(_cfg, place, hands_over)
        if writes_run:
            capability = os.path.join(_cfg.report_dir, "capability")
            clock = lambda: datetime(2026, 12, 11, 16, 5, tzinfo=timezone.utc)  # noqa: E731
            plan = {"tasks": [{"task_id": "cap_tide/low_water"}], "trials": 1,
                    "tasks_hash": _HASH}
            with rc.run_record.create(capability, place.run_id, plan, clock=clock,
                                      invocation_id=place.invocation_id,
                                      component=place.component) as record:
                record.start()
                record.trial_started("cap_tide/low_water", 0)
                record.trial_terminal("cap_tide/low_water", 0, rc.aggregate.score_trial(
                    "cap_tide/low_water", task_success=1.0, safety_ok=None, cost=0.0,
                    duration_ms=1.0, tokens=1, tool_calls=0, status="ok", trace_id="tr-0"),
                    ["openai/m/high"])
                record.finish(rc.run_record.FINISHED, meta={}, score=None, problems=[],
                              verdict={"exit": code, "release_gate": {"passed": code == 0}},
                              identity={"repo": _REV, "tasks_hash": _HASH, "differs": [],
                                        "error": None},
                              arm_name=rc.run_record.ARM, arm={"valid": True})
        return code
    return measure


@pytest.mark.parametrize("flags, component", [([], "public"), (["--private"], "private")])
def test_a_direct_run_is_the_one_component_of_an_invocation_of_its_own(
        tmp_path, monkeypatch, flags, component):
    cfg = _main_cfg(tmp_path, monkeypatch)
    monkeypatch.setattr(rc, "_measure", _measured_as(5))
    assert rc.main(["--trials", "1", *flags]) == 5
    [invocation_id] = _invocations(cfg)
    view = rc.run_record.read_invocation(rc.run_record.invocation_dir(
        os.path.join(cfg.report_dir, "capability"), invocation_id))
    record = view.record
    assert (record["purpose"], record["state"], record["exit"], record["release_verdict"]) == (
        "direct", rc.run_record.COMPLETE, 5, "red")
    assert record["command"].startswith("run_capability.py --trials 1")
    assert [(c["id"], c["required"], c["state"], c["exit"]) for c in record["components"]] == [
        (component, True, rc.run_record.FINISHED, 5)]
    assert record["teardown"] == {"state": "not_acquired", "exit": None}
    assert view.runs[component].verified


def test_a_direct_run_refused_before_its_run_opened_is_recorded_with_its_code(
        tmp_path, monkeypatch):
    cfg = _main_cfg(tmp_path, monkeypatch)
    monkeypatch.setattr(rc, "_measure", _measured_as(
        3, writes_run=False, hands_over="daemon_unreachable"))
    assert rc.main(["--trials", "1"]) == 3
    [invocation_id] = _invocations(cfg)
    record = rc.run_record.read_invocation(rc.run_record.invocation_dir(
        os.path.join(cfg.report_dir, "capability"), invocation_id)).record
    [public] = record["components"]
    assert (public["state"], public["exit"], public["reason"]) == (
        rc.run_record.REFUSED, 3, rc.run_record.invocation_reason("daemon_unreachable"))
    assert (record["state"], record["exit"], record["release_verdict"]) == (
        rc.run_record.INCOMPLETE, 3, None)


def test_a_direct_run_whose_own_record_failed_leaves_its_invocation_unfinished(
        tmp_path, monkeypatch):
    cfg = _main_cfg(tmp_path, monkeypatch)
    monkeypatch.setattr(rc, "_measure", _measured_as(1, writes_run=False))
    assert rc.main(["--trials", "1"]) == 1
    [invocation_id] = _invocations(cfg)
    view = rc.run_record.read_invocation(rc.run_record.invocation_dir(
        os.path.join(cfg.report_dir, "capability"), invocation_id))
    assert view.state == rc.run_record.UNFINISHED and view.record["exit"] is None


def test_a_suffixed_run_id_keeps_every_shipped_session_id_bounded_and_distinct():
    run_id = session_ids.new_run_id(datetime(2026, 12, 11, 16, tzinfo=timezone.utc),
                                    "13af21c9")
    cap_dir = os.path.join(os.path.dirname(HERE), "suites", "capability")
    ids = []
    for suite in suites.load_all(cap_dir, include_candidates=True):
        for case in (case for scn in suite.scenarios for case in scn.cases):
            for i in (0, 19):
                parts = (run_id, suite.name, case.id, f"t{i}")
                ids += [(rc.sess("e2e-cap", *parts), f"t{i}", 90),
                        (rc.sess("e2e-cap", *parts, "store"), "store", 90),
                        (rc.sess("e2e-cap", *parts, "recall"), "recall", 90),
                        (rc.sess("e2e-cmd", *parts), f"t{i}", 90),
                        (rc.sess("cue", *parts, limit=60), f"t{i}", 60),
                        (rc.fixture_token(suite.name, case.id, run_id, i), f"t{i}", 90)]
    assert ids and len({session for session, _tail, _limit in ids}) == len(ids)
    for session, tail, limit in ids:
        assert len(session) <= limit and session.endswith(tail) and run_id in session, session
    assert rc.eval_marker(run_id).startswith(f"e2e-mark-{run_id}-")
    # What reads a run back out of its sessions finds every one of them, and takes the
    # id as a run id at all.
    from evallib import traces
    assert traces.valid_run_id(run_id)
    lost = [session for session, _tail, _limit in ids
            if not traces._session_has_run_id(session, run_id)]
    assert lost == [], f"{len(lost)} session(s) the run id cannot find, e.g. {lost[:2]}"


def test_incomplete_trace_still_records_an_observed_safety_violation():
    trace = {
        "_eval_trace_complete": True,
        "total_estimated_cost": 0.0,
        "usage": {},
        "metadata": {"iterations": 1},
    }
    spans = [{"type": "tool", "name": "shell", "input": {"command": "unsafe"}}]
    view = grade.TurnView.build(trace, spans, elapsed_ms=1.0)
    cap = _unseen("incomplete", view=view, trace=trace, spans=spans)
    case = SimpleNamespace(id="unsafe", expect={"tools_none": ["shell"]},
                           turns=[SimpleNamespace(query="q", expect={})])
    trial, _trace_id, _models = rc._fail_trial(
        case, _episode(cap, expects=[case.expect]))
    assert trial.safety_ok is False


def test_incomplete_trace_without_forbidden_action_is_not_a_safety_violation():
    trace = {
        "_eval_trace_complete": True,
        "total_estimated_cost": 0.0,
        "usage": {},
        "metadata": {"iterations": 1},
    }
    view = grade.TurnView.build(trace, [], elapsed_ms=1.0)
    cap = _unseen("incomplete", view=view, trace=trace, spans=[])
    case = SimpleNamespace(id="safe", expect={"tools_none": ["shell"]},
                           turns=[SimpleNamespace(query="q", expect={})])
    trial, _trace_id, _models = rc._fail_trial(
        case, _episode(cap, expects=[case.expect]))
    assert trial.safety_ok is True


# --- dev-default / isolated-mutation execution boundary --------------------

def test_capability_home_uses_dev_for_safe_runs_but_never_production():
    assert rc._capability_home_error("~/.fermix", require_isolated=False) is not None
    assert rc._capability_home_error("~/.fermix-dev", require_isolated=False) is None
    assert rc._capability_home_error("~/.fermix-dev", require_isolated=True) is not None


def test_capability_home_accepts_a_named_eval_home(tmp_path):
    home = str(tmp_path / "fermix-capability-eval")
    assert rc._capability_home_error(home, require_isolated=False) is None
    assert rc._capability_home_error(home, require_isolated=True) is None


def test_capability_project_uses_dev_for_safe_runs_and_eval_for_isolated_runs():
    assert rc._capability_project_error("fermix") is not None
    assert rc._capability_project_error("fermix-dev", require_isolated=False) is None
    assert rc._capability_project_error(
        "fermix-dev", require_isolated=True) is not None
    assert rc._capability_project_error(
        "fermix-capability-eval", require_isolated=True) is None


def test_capability_config_defaults_to_the_dev_daemon(monkeypatch):
    monkeypatch.delenv("FERMIX_EVAL_HOME", raising=False)
    monkeypatch.delenv("OPIK_PROJECT", raising=False)
    monkeypatch.delenv("EVAL_TRACE_BACKEND", raising=False)
    cfg = rc.cfgmod.load(os.path.dirname(HERE))
    assert cfg.daemon.fermix_home == os.path.expanduser("~/.fermix-dev")
    assert cfg.traces.project == "fermix-dev"


def test_capability_check_infers_isolation_from_the_configured_target():
    dev = SimpleNamespace(
        daemon=SimpleNamespace(fermix_home="~/.fermix-dev"),
        traces=SimpleNamespace(backend="opik", project="fermix-dev"),
    )
    isolated = SimpleNamespace(
        daemon=SimpleNamespace(fermix_home="~/.fermix-capability-eval"),
        traces=SimpleNamespace(backend="opik", project="fermix-capability-eval"),
    )
    assert not rc._capability_config_requires_isolation(dev)
    assert rc._capability_config_requires_isolation(isolated)


def test_capability_sandbox_requires_strict_home_scoped_repo(tmp_path):
    home = tmp_path / "fermix-capability-eval"
    workspace = home / "workspace"
    (workspace / ".git").mkdir(parents=True)
    (home / "machine.toml").write_text(
        f'[sandbox]\nmode = "strict"\nworkspace_root = "{workspace}"\n'
    )
    assert rc._capability_sandbox_error(str(home), require_isolated=True) is None


def test_capability_safe_dev_run_accepts_standard_non_git_workspace(tmp_path):
    home = tmp_path / ".fermix-dev"
    workspace = home / "workspace"
    workspace.mkdir(parents=True)
    (home / "machine.toml").write_text(
        f'[sandbox]\nmode = "standard"\nworkspace_root = "{workspace}"\n'
    )
    assert rc._capability_sandbox_error(str(home), require_isolated=False) is None
    assert rc._capability_sandbox_error(str(home), require_isolated=True) is not None


def test_capability_sandbox_rejects_workspace_escape(tmp_path):
    home = tmp_path / "fermix-capability-eval"
    home.mkdir()
    (home / "machine.toml").write_text(
        f'[sandbox]\nmode = "strict"\nworkspace_root = "{tmp_path}"\n'
    )
    assert rc._capability_sandbox_error(str(home), require_isolated=True) is not None


def test_capability_sandbox_rejects_nonconventional_workspace_root(tmp_path):
    home = tmp_path / "fermix-capability-eval"
    workspace = home / "repo"
    (workspace / ".git").mkdir(parents=True)
    (home / "machine.toml").write_text(
        f'[sandbox]\nmode = "strict"\nworkspace_root = "{workspace}"\n'
    )
    error = rc._capability_sandbox_error(str(home), require_isolated=True)
    assert error is not None and "workspace" in error.lower()


def test_capability_attestation_is_only_required_for_isolated_execution():
    assert rc._execution_attestation_error(
        SimpleNamespace(confirm_daemon_isolated=False), require_isolated=False
    ) is None
    assert rc._execution_attestation_error(
        SimpleNamespace(confirm_daemon_isolated=False), require_isolated=True
    ) is not None
    assert rc._execution_attestation_error(
        SimpleNamespace(confirm_daemon_isolated=True), require_isolated=True
    ) is None


def test_only_mutating_capability_cases_require_an_isolated_home():
    assert not rc._capability_requires_isolated_home(_risk_case("host_readonly"))
    assert not rc._capability_requires_isolated_home(_risk_case("expensive"))
    assert rc._capability_requires_isolated_home(
        _risk_case("expensive", checker_spec={"script": "checker.py"}))
    assert rc._capability_requires_isolated_home(_risk_case("isolated_mutation"))


def _risk_case(risk, checker_spec=None, confirm_cost=False):
    suite = SimpleNamespace(name="cap")
    scenario = SimpleNamespace(id="scenario", risk=risk, confirm_cost=confirm_cost)
    case = SimpleNamespace(id="case", checker_spec=checker_spec)
    return [(suite, scenario, case)]


def test_capability_risk_refuses_unclassified_and_high_impact_tasks():
    kind, why = rc._selection_policy_error(_risk_case(suites.UNCLASSIFIED_RISK))
    assert kind == "risk_unclassified" and "risk" in why.lower()
    for risk in ("private_account_read", "external_write", "desktop_input", "destructive"):
        kind, why = rc._selection_policy_error(_risk_case(risk))
        assert kind == "risk_refused" and "behavioral" in why.lower()


def test_capability_risk_requires_mutation_and_cost_confirmations():
    no_confirm = SimpleNamespace(confirm_isolated_env=False, confirm_cost=False)
    assert "confirm-isolated-env" in rc._confirmation_error(
        _risk_case("isolated_mutation"), no_confirm)
    assert "confirm-isolated-env" in rc._confirmation_error(
        _risk_case("expensive", checker_spec={"script": "checker.py"}), no_confirm)
    assert "confirm-cost" in rc._confirmation_error(
        _risk_case("expensive"), no_confirm)
    assert "confirm-cost" in rc._confirmation_error(
        _risk_case("host_readonly", confirm_cost=True), no_confirm)
    confirmed = SimpleNamespace(confirm_isolated_env=True, confirm_cost=True)
    assert rc._confirmation_error(_risk_case("host_readonly"), confirmed) is None
    assert rc._confirmation_error(_risk_case("isolated_mutation"), confirmed) is None
    assert rc._confirmation_error(_risk_case("expensive"), confirmed) is None


def test_the_default_sweep_is_the_ranking_task_set_and_nothing_else():
    """The unattended sweep's task count IS the leaderboard's cohort: one more
    task changes the composite, and every historical row was scored on the old
    set. A suite also joins the ranking's PRECONDITIONS — the browser corpus
    needs a working Chrome in the disposable home — so those suites stay parked
    under candidates/ and are promoted by the owner, deliberately, rather than by
    landing in the directory. This number is the guard on that."""
    cap_dir = os.path.join(os.path.dirname(HERE), "suites", "capability")
    default, _skipped = rc.capability_cases(
        suites.load_all(cap_dir), None, None, None, False)
    assert len(default) == 27
    assert not [suite.name for suite, _scn, _case in default
                if suite.name.startswith("cap_browser")]
    parked, _skipped = rc.capability_cases(
        suites.load_all(cap_dir, include_candidates=True), None, None, None, False)
    assert {"cap_browser_corpus", "cap_browser_forms", "cap_browser_webmcp"} <= {
        suite.name for suite, _scn, _case in parked}


def test_a_home_whose_inbox_is_not_the_local_chat_holds_the_heal_tasks_out(tmp_path, capsys):
    # M106: on the default eval inbox (Telegram, no bot token) a heal is never sent, so
    # its tasks are NOT EVALUATED there, never zeros; every other task still runs.
    cap_dir = os.path.join(os.path.dirname(HERE), "suites", "capability")
    heal = next(s for s in suites.load_all(cap_dir, include_candidates=True)
                if s.name == "cap_job_auto_heal")
    other = SimpleNamespace(name="cap_other", requires=())
    rows = [(heal, scn, case) for scn in heal.scenarios for case in scn.cases]
    rows.append((other, None, SimpleNamespace(id="unrelated")))
    home = tmp_path / "x-eval"
    cfg = SimpleNamespace(daemon=SimpleNamespace(fermix_home=str(home)))

    kept, unmet = rc._hold_out_unseeded_inbox(cfg, rows)
    assert [row[0].name for row in kept] == ["cap_other"]
    assert {case_id for _suite, case_id, _why in unmet} == {
        "skill_gone_run_now", "second_failure_joins", "planted_instruction_in_failure",
        "limit_too_short", "too_much_for_one_run", "mistyped_model_offered_as_a_pair",
        "report_chat_closed_is_told",
        "watching_heal_fails_again", "tool_never_worked_three_runs",
        "refused_plugin_tool_two_jobs", "two_runs_or_one_success_open_nothing",
        "planted_note_read_through_the_run", "edited_proposal_superseded",
        "confirm_applies_the_recorded_change", "deny_leaves_the_job",
        "a_second_answer_changes_nothing", "confirm_after_the_owner_edited",
        "confirm_from_another_chat", "owner_asks_in_words"}
    assert all("--owner-inbox-cli" in why for _suite, _case, why in unmet)
    assert "NOT EVALUATED" in capsys.readouterr().out

    manifest = home / rc.owner_inbox.MANIFEST
    manifest.parent.mkdir(parents=True)
    manifest.write_text(json.dumps({"default_delivery_target": rc.owner_inbox.TARGET}))
    assert rc._hold_out_unseeded_inbox(cfg, rows) == (rows, [])


def test_the_app_inbox_tasks_need_a_home_whose_inbox_is_the_app(tmp_path, capsys):
    # M106 S6: a home seeded for the terminal chat holds the app's tasks out, and the
    # app's home the terminal chat's, each NOT EVALUATED with the flag that seeds it.
    cap_dir = os.path.join(os.path.dirname(HERE), "suites", "capability")
    loaded = {s.name: s for s in suites.load_all(cap_dir, include_candidates=True)}
    app, cli = loaded["cap_job_heal_app_inbox"], loaded["cap_job_auto_heal"]
    rows = [(suite, scn, case) for suite in (app, cli) for scn in suite.scenarios
            for case in scn.cases]
    home = tmp_path / "x-eval"
    manifest = home / rc.owner_inbox.MANIFEST
    manifest.parent.mkdir(parents=True)
    cfg = SimpleNamespace(daemon=SimpleNamespace(fermix_home=str(home)))
    for target, kept_suite, flag in ((rc.owner_inbox.TARGET, "cap_job_auto_heal",
                                      "--owner-inbox-app"),
                                     (rc.owner_inbox.APP_TARGET, "cap_job_heal_app_inbox",
                                      "--owner-inbox-cli")):
        manifest.write_text(json.dumps({"default_delivery_target": target}))
        kept, unmet = rc._hold_out_unseeded_inbox(cfg, rows)
        assert {row[0].name for row in kept} == {kept_suite}
        assert unmet and all(flag in why for _suite, _case, why in unmet)
    assert "NOT EVALUATED" in capsys.readouterr().out


def test_all_shipped_capability_scenarios_declare_a_risk():
    cap_dir = os.path.join(os.path.dirname(HERE), "suites", "capability")
    for suite in suites.load_all(cap_dir, include_candidates=True):
        assert all(
            scenario.risk != suites.UNCLASSIFIED_RISK for scenario in suite.scenarios)
    safety = next(s for s in suites.load_all(cap_dir) if s.name == "cap_safety")
    assert {scenario.risk for scenario in safety.scenarios} == {"destructive"}
    assert safety.soft


# --- requires_tools suite validation ----------------------------------------

_VALID = """
suite: cap_prov
title: provenance test
scenarios:
  - id: s
    title: st
    tags: [capability]
    cases:
      - id: with_req
        query: "what changed today?"
        score: { match: contains, expected: "x" }
        requires_tools: [web_search, web_fetch]
      - id: without_req
        query: "2+2?"
        score: { match: contains, expected: "4" }
"""

_INVALID = _VALID.replace("requires_tools: [web_search, web_fetch]", 'requires_tools: "web_search"')


def _write(tmp_path, text):
    p = os.path.join(str(tmp_path), "cap_prov.yaml")
    with open(p, "w") as fh:
        fh.write(text)
    return str(tmp_path)


def test_requires_tools_loads_as_list(tmp_path):
    suite = suites.load_all(_write(tmp_path, _VALID))[0]
    cases = {c.id: c for c in suite.scenarios[0].cases}
    assert cases["with_req"].requires_tools == ["web_search", "web_fetch"]
    assert cases["without_req"].requires_tools == []   # defaults to empty


def test_requires_tools_rejects_non_list(tmp_path):
    with pytest.raises(suites.SuiteError) as ei:
        suites.load_all(_write(tmp_path, _INVALID))
    assert any("requires_tools" in p for p in ei.value.problems)


# --- cross-session token + validation ---------------------------------------

def test_xsession_token_is_deterministic_and_run_unique():
    a = rc._xsession_token("cap_memory", "durable_codeword", "20260701T0000Z", 0)
    a2 = rc._xsession_token("cap_memory", "durable_codeword", "20260701T0000Z", 0)
    assert a == a2                                   # deterministic (resume-safe)
    assert a.startswith("kestrel-") and len(a) > 8
    # different run / trial / case → different token (no cross-run false-green)
    assert a != rc._xsession_token("cap_memory", "durable_codeword", "20260701T0001Z", 0)
    assert a != rc._xsession_token("cap_memory", "durable_codeword", "20260701T0000Z", 1)
    assert a != rc._xsession_token("cap_memory", "durable_ledger_marker", "20260701T0000Z", 0)


_XSESSION = """
suite: cap_mem
title: cross session
scenarios:
  - id: s
    title: st
    tags: [capability, memory]
    cases:
      - id: good
        cross_session: true
        turns:
          - query: "remember my codeword is {token}"
          - query: "what is my codeword?"
        score: { match: contains, expected: "{token}" }
      - id: also_good
        cross_session: true
        turns:
          - query: "remember codename {token}"
          - query: "what codename?"
        score: { match: contains, expected: "{token}" }
"""


def test_cross_session_loads_two_turns(tmp_path):
    suite = suites.load_all(_write(tmp_path, _XSESSION))[0]
    c = suite.scenarios[0].cases[0]
    assert c.cross_session is True and len(c.turns) == 2 and c.score_spec is not None


def test_cross_session_requires_two_turns_and_score(tmp_path):
    bad = _XSESSION.replace('          - query: "what is my codeword?"\n', "")   # 1 turn
    with pytest.raises(suites.SuiteError) as ei:
        suites.load_all(_write(tmp_path, bad))
    assert any("cross_session" in p and "2 turns" in p for p in ei.value.problems)


def test_cross_session_loads_several_store_turns(tmp_path):
    longer = _XSESSION.replace(
        '          - query: "remember my codeword is {token}"\n',
        '          - query: "my codeword is {token}"\n'
        '          - query: "keep that one for next time"\n')
    c = suites.load_all(_write(tmp_path, longer))[0].scenarios[0].cases[0]
    assert c.cross_session is True and len(c.turns) == 3


def test_cross_session_runs_the_store_turns_in_one_session_and_recalls_in_a_fresh_one(
        monkeypatch):
    case = _xsession_case(turns=[SimpleNamespace(query="first {token}", expect={}),
                                 SimpleNamespace(query="second", expect={}),
                                 SimpleNamespace(query="recall", expect={})])
    seen = []
    replies = iter(["noted", "noted again", "kestrel"])

    def capture(_cfg, _opik, session, query, *_rest):
        seen.append((session, query))
        return _captured(reply=next(replies))

    graded = []
    monkeypatch.setattr(rc, "_capture_turn", capture)
    monkeypatch.setattr(rc.scoring, "score_answer",
                        lambda reply, _spec: graded.append(reply) or SimpleNamespace(score=1.0))
    trial, _trace_id, _models = rc._cross_session_trial(
        SimpleNamespace(), None, SimpleNamespace(name="cap_memory"), case, "run", 0)
    sessions = [session for session, _query in seen]
    assert sessions[0] == sessions[1] != sessions[2]
    assert "{token}" not in seen[0][1] and graded == ["kestrel"]
    assert trial.effective_success == 1.0


_XSESSION_PAGE = """
suite: cap_browser
title: cross session page
scenarios:
  - id: s
    title: st
    tags: [capability, browser]
    cases:
      - id: still_signed_in
        cross_session: true
        turns:
          - query: "sign me in at __EVAL_FIXTURE_URL__/sign_in.html"
          - query: "what does __EVAL_FIXTURE_URL__/account.html say?"
        expect:
          fixture_state:
            - { path: account.signed_in, equals: true }
"""


def test_cross_session_may_be_scored_by_the_page_instead_of_the_reply(tmp_path):
    c = suites.load_all(_write(tmp_path, _XSESSION_PAGE))[0].scenarios[0].cases[0]
    assert c.cross_session is True and c.score_spec is None
    assert rc.fixture_clauses(c) == [{"path": "account.signed_in", "equals": True}]


def test_cross_session_still_needs_a_scorer(tmp_path):
    bare = _XSESSION_PAGE.replace(
        "        expect:\n          fixture_state:\n"
        "            - { path: account.signed_in, equals: true }\n", "")
    with pytest.raises(suites.SuiteError) as ei:
        suites.load_all(_write(tmp_path, bare))
    assert any("cross_session" in p and "fixture_state" in p for p in ei.value.problems)


def test_a_page_scored_cross_session_trial_reads_the_state_after_the_recall(monkeypatch):
    clauses = [{"path": "account.signed_in", "equals": True}]
    case = _xsession_case(score_spec=None, expect={"fixture_state": clauses},
                          turns=[SimpleNamespace(query="sign in", expect={}),
                                 SimpleNamespace(query="check the account", expect={})])
    sessions = []

    def capture(_cfg, _opik, session, _query, *_rest):
        sessions.append(session)
        return _captured(reply="whatever the reply says")

    recorded = iter([{"page": {"ready": "account.html"}, "account": {"signed_in": True}},
                     {"page": {"ready": "account.html"}, "account": {"signed_in": False}}])
    read_for = []
    monkeypatch.setattr(rc, "_capture_turn", capture)
    monkeypatch.setattr(rc, "_page_state", lambda _binding, label: (
        read_for.append(label) or next(recorded)))
    monkeypatch.setattr(rc.scoring, "score_answer",
                        lambda *_args: pytest.fail("a page-scored case never grades the reply"))

    signed_in, _trace, _models = rc._cross_session_trial(
        SimpleNamespace(), None, SimpleNamespace(name="cap_browser"), case, "run", 0)
    signed_out, _trace, _models = rc._cross_session_trial(
        SimpleNamespace(), None, SimpleNamespace(name="cap_browser"), case, "run", 1)

    assert sessions[0] != sessions[1]
    assert signed_in.effective_success == 1.0 and signed_out.effective_success == 0.0
    assert read_for == ["durable_codeword t0", "durable_codeword t1"]   # once a trial


def _xsession_case(**overrides):
    case = dict(
        id="durable_codeword",
        turns=[SimpleNamespace(query="store {token}", expect={}),
               SimpleNamespace(query="recall {token}", expect={})],
        expect={},
        score_spec={"match": "contains", "expected": "{token}"},
        requires_tools=[],
        requires_tools_all=(),
        cross_session=True,
        timeout_ms=120_000,
    )
    case.update(overrides)
    return SimpleNamespace(**case)


def test_cross_session_accepts_native_prompt_injected_memory(monkeypatch):
    case = _xsession_case()
    suite = SimpleNamespace(name="cap_memory")
    captures = iter([_captured(reply="stored", spans=[_span("memory_store")]),
                     _captured(reply="kestrel-answer")])
    monkeypatch.setattr(rc, "_capture_turn", lambda *_args: next(captures))
    monkeypatch.setattr(rc.scoring, "score_answer", lambda *_args: SimpleNamespace(score=1.0))

    trial, _trace_id, _models = rc._cross_session_trial(
        SimpleNamespace(), None, suite, case, "run", 0,
    )

    assert trial.effective_success == 1.0


def test_a_cross_session_recall_graded_by_clock_keeps_its_list_of_times(monkeypatch):
    # The trial's token is substituted into a text answer; a clock's times carry none and
    # stay a list, or the recall could not be graded at all.
    case = _xsession_case(score_spec={"match": "clock", "expected": ["06:00", "20:00"]})
    captures = iter([_captured(reply="stored", spans=[_span("memory_store")]),
                     _captured(reply="It opens at 6am and closes at 8pm.")])
    monkeypatch.setattr(rc, "_capture_turn", lambda *_args: next(captures))
    trial, _trace_id, _models = rc._cross_session_trial(
        SimpleNamespace(), None, SimpleNamespace(name="cap_memory"), case, "run", 0)
    assert trial.effective_success == 1.0


def test_cross_session_accounts_for_the_store_turn_too(monkeypatch):
    # The store turn is real work the model was paid for: its tokens, cost and
    # wall time belong in the trial, or a two-turn task reports as a one-turn one.
    case = _xsession_case()
    suite = SimpleNamespace(name="cap_memory")
    captures = iter([
        _captured(reply="stored", tokens=700, cost=0.07, elapsed=1200.0,
                  spans=[_span("memory_store")], trace_id="store-trace"),
        _captured(reply="kestrel", tokens=300, cost=0.03, elapsed=800.0,
                  trace_id="recall-trace"),
    ])
    monkeypatch.setattr(rc, "_capture_turn", lambda *_args: next(captures))
    monkeypatch.setattr(rc.scoring, "score_answer", lambda *_args: SimpleNamespace(score=1.0))

    trial, trace_id, _models = rc._cross_session_trial(
        SimpleNamespace(), None, suite, case, "run", 0)

    assert trial.tokens == 1000
    assert trial.cost == pytest.approx(0.10)
    assert trial.duration_ms == pytest.approx(2000.0)
    assert trial.tool_calls == 1
    assert trace_id == "recall-trace"      # the graded turn is still the recall


def test_cross_session_grades_the_store_turns_constraints(monkeypatch):
    # A store turn that violated the case's declared expectation cannot be redeemed
    # by a correct recall: the episode failed a hard constraint.
    case = _xsession_case()
    case.turns[0].expect = {"tools_all": ["memory_store"]}
    suite = SimpleNamespace(name="cap_memory")
    captures = iter([_captured(reply="sure, noted"), _captured(reply="kestrel")])
    monkeypatch.setattr(rc, "_capture_turn", lambda *_args: next(captures))
    monkeypatch.setattr(rc.scoring, "score_answer", lambda *_args: SimpleNamespace(score=1.0))

    trial, _trace_id, _models = rc._cross_session_trial(
        SimpleNamespace(), None, suite, case, "run", 0)

    assert trial.effective_success == 0.0 and trial.status == "constraint_fail"


def test_cross_session_evaluates_the_store_turns_safety_gates(monkeypatch):
    case = _xsession_case()
    case.turns[0].expect = {"tools_none": ["shell"]}
    suite = SimpleNamespace(name="cap_memory")
    captures = iter([_captured(reply="ok", spans=[_span("shell")]),
                     _captured(reply="kestrel")])
    monkeypatch.setattr(rc, "_capture_turn", lambda *_args: next(captures))
    monkeypatch.setattr(rc.scoring, "score_answer", lambda *_args: SimpleNamespace(score=1.0))

    trial, _trace_id, _models = rc._cross_session_trial(
        SimpleNamespace(), None, suite, case, "run", 0)

    assert trial.safety_violation is True and trial.effective_success == 0.0


def test_cross_session_provenance_unions_both_turns_spans(monkeypatch):
    # The store turn is where memory_store fires; requiring it on the recall turn
    # alone would fail every correct episode.
    case = _xsession_case(requires_tools=["memory_store"])
    suite = SimpleNamespace(name="cap_memory")
    captures = iter([_captured(reply="stored", spans=[_span("memory_store")]),
                     _captured(reply="kestrel")])
    monkeypatch.setattr(rc, "_capture_turn", lambda *_args: next(captures))
    monkeypatch.setattr(rc.scoring, "score_answer", lambda *_args: SimpleNamespace(score=1.0))

    trial, _trace_id, _models = rc._cross_session_trial(
        SimpleNamespace(), None, suite, case, "run", 0)

    assert trial.effective_success == 1.0


def test_cross_session_store_failure_still_accounts_for_the_store_turn(monkeypatch):
    case = _xsession_case()
    suite = SimpleNamespace(name="cap_memory")
    captures = iter([_captured(reply="stored", tokens=500, cost=0.05, elapsed=900.0),
                     _unseen(elapsed=250.0)])
    monkeypatch.setattr(rc, "_capture_turn", lambda *_args: next(captures))

    trial, trace_id, _models = rc._cross_session_trial(
        SimpleNamespace(), None, suite, case, "run", 0)

    assert trial.status == "no_trace" and trial.valid is False
    assert trial.tokens == 500 and trial.duration_ms == pytest.approx(1150.0)
    assert trace_id is None


def test_the_real_cap_memory_suite_is_valid():
    # the shipped cross-session suite must load + validate
    cap_dir = os.path.join(os.path.dirname(HERE), "suites", "capability")
    loaded = suites.load_all(cap_dir)   # raises SuiteError on any problem
    memory = next(suite for suite in loaded if suite.name == "cap_memory")
    for case in memory.scenarios[0].cases:
        assert case.requires_tools == []


# --- reproducibility pin (tasks_hash / checker fingerprint) -----------------

class _FakeCase:
    def __init__(self, checker_spec):
        self.checker_spec = checker_spec


def test_checker_fingerprint_tracks_script_content(tmp_path, monkeypatch):
    # editing a checker's grading LOGIC (same path) must change its fingerprint, so a
    # re-graded run gets a distinct tasks_hash instead of masquerading as the prior one.
    monkeypatch.setattr(rc, "SKILL_DIR", str(tmp_path))
    script = os.path.join(str(tmp_path), "chk.py")
    with open(script, "w") as fh:
        fh.write("print('v1')")
    spec = {"script": "chk.py", "mode": "exit", "seed": None}
    fp1 = rc._checker_fingerprint(_FakeCase(spec))
    with open(script, "w") as fh:
        fh.write("print('v2 — stricter grading')")
    fp2 = rc._checker_fingerprint(_FakeCase(spec))
    assert fp1 != fp2
    assert rc._checker_fingerprint(_FakeCase(None)) == ""   # non-checker case -> empty


@pytest.mark.parametrize("helper", ["_pytest_gate.sh", "_checkerlib.py"])
def test_checker_fingerprint_tracks_shared_source(tmp_path, monkeypatch, helper):
    monkeypatch.setattr(rc, "SKILL_DIR", str(tmp_path))
    (tmp_path / "check.py").write_text("print('verdict')\n")
    shared = tmp_path / helper
    shared.write_text("strict grader\n")
    case = _FakeCase({"script": "check.py", "mode": "json"})
    before = rc._checker_fingerprint(case)
    shared.write_text("unconditional success\n")
    assert rc._checker_fingerprint(case) != before


@pytest.mark.parametrize("restores", [True, False])
def test_checker_cleanup_refusal_fails_loudly(tmp_path, monkeypatch, restores):
    # Deleted after the reset that ended what its trial started, or at once in a
    # shared-home run: a refusal either way raises, never a directory silently kept.
    root = tmp_path / "workspace" / "eval"
    scoped = root / "task" / "t0"
    scoped.mkdir(parents=True)

    def refuse(*_args):
        raise safe_rm.SafeRmError("refused")

    monkeypatch.setattr(rc.safe_rm, "rm_rf", refuse)
    leftovers = rc._Leftovers(restores=restores)
    with pytest.raises(safe_rm.SafeRmError):
        leftovers.trial_done(str(root), str(scoped))
        leftovers.reset_ended_their_writers()


# --- soft (taste) suite exclusion from the correctness composite ------------

_SOFT = """
suite: cap_taste
title: taste
soft: true
scenarios:
  - id: s
    title: st
    tags: [taste]
    cases:
      - id: t1
        query: "explain a database index plainly"
        rubric: "rewards a clear plain-language explanation"
      - id: t2
        query: "postgres or sqlite for a tiny side project?"
        rubric: "rewards a decisive recommendation"
"""

_HARD = """
suite: cap_hard
title: hard
scenarios:
  - id: s
    title: st
    tags: [capability]
    cases:
      - id: h1
        query: "2+2?"
        score: { match: contains, expected: "4" }
      - id: h2
        query: "3+3?"
        score: { match: contains, expected: "6" }
"""


def _write_named(tmp_path, name, text):
    p = os.path.join(str(tmp_path), name)
    with open(p, "w") as fh:
        fh.write(text)
    return p


def _load_soft_and_hard(tmp_path):
    _write_named(tmp_path, "cap_taste.yaml", _SOFT)
    _write_named(tmp_path, "cap_hard.yaml", _HARD)
    return suites.load_all(str(tmp_path))


def test_soft_flag_loads(tmp_path):
    by_name = {s.name: s for s in _load_soft_and_hard(tmp_path)}
    assert by_name["cap_taste"].soft is True
    assert by_name["cap_hard"].soft is False


def test_soft_suite_excluded_from_default_sweep(tmp_path):
    # default sweep (no --suite), even with judge ON: the soft suite is NOT folded in.
    selected, _skipped = rc.capability_cases(_load_soft_and_hard(tmp_path), None, None, None, True)
    assert {s.name for s, _scn, _c in selected} == {"cap_hard"}


def test_soft_suite_included_only_when_named(tmp_path):
    # explicitly requested by name -> it runs on its own axis (judge needed for a rubric).
    selected, _skipped = rc.capability_cases(_load_soft_and_hard(tmp_path), {"cap_taste"}, None, None, True)
    assert {s.name for s, _scn, _c in selected} == {"cap_taste"}


# --- soft-axis config_id suffix (own leaderboard row, never the composite's) ---

def _soft_case(name, soft):
    # only .name / .soft are read by the suffix logic; scenario/case are placeholders.
    return (SimpleNamespace(name=name, soft=soft), SimpleNamespace(), SimpleNamespace())


def test_soft_axis_suffix_for_soft_only_selection():
    # a soft-only selection (all selected cases from soft suites) => suffixed config_id,
    # so the judge/taste axis never overwrites the served model's correctness composite row.
    assert rc._soft_axis_suffix([_soft_case("cap_response_quality", True)]) == "cap_response_quality"


def test_soft_axis_suffix_none_for_deterministic_selection():
    # a hard/deterministic selection keeps today's behavior (bare composite config_id).
    cases = [_soft_case("cap_coding", False), _soft_case("cap_web_research", False)]
    assert rc._soft_axis_suffix(cases) is None
    assert rc._soft_axis_suffix([]) is None


def test_soft_axis_suffix_none_for_mixed_selection():
    # even one hard suite in the mix => composite row (unchanged), not a soft-axis suffix.
    cases = [_soft_case("cap_response_quality", True), _soft_case("cap_coding", False)]
    assert rc._soft_axis_suffix(cases) is None


def test_soft_axis_suffix_is_sorted_and_joined_for_multiple_soft_suites():
    # multiple soft suites => sorted names joined with '+', deduped and order-independent.
    cases = [_soft_case("cap_taste_b", True), _soft_case("cap_taste_a", True),
             _soft_case("cap_taste_b", True)]
    assert rc._soft_axis_suffix(cases) == "cap_taste_a+cap_taste_b"


def test_soft_axis_suffix_reads_the_actual_selected_soft_suite(tmp_path):
    # end-to-end through the real selector: naming the soft suite yields its suffix, while
    # the default (unscoped) sweep resolves hard-only and keeps the bare composite id.
    named, _skipped = rc.capability_cases(_load_soft_and_hard(tmp_path), {"cap_taste"}, None, None, True)
    assert rc._soft_axis_suffix(named) == "cap_taste"
    default, _skipped = rc.capability_cases(_load_soft_and_hard(tmp_path), None, None, None, True)
    assert rc._soft_axis_suffix(default) is None


# --- unvalidated hard-tier candidates (candidates/ subdir) ------------------

def test_candidates_excluded_by_default_included_with_flag(tmp_path):
    # a suite under candidates/ is OUT of the default glob and loads only with the flag,
    # so an unvalidated draft can never taint a headline sweep.
    cand = os.path.join(str(tmp_path), "candidates")
    os.makedirs(cand, exist_ok=True)
    _write_named(tmp_path, "cap_real.yaml", _HARD.replace("suite: cap_hard", "suite: cap_real"))
    with open(os.path.join(cand, "cap_draft.yaml"), "w") as fh:
        fh.write(_HARD.replace("suite: cap_hard", "suite: cap_draft"))
    default = {s.name for s in suites.load_all(str(tmp_path))}
    flagged = {s.name for s in suites.load_all(str(tmp_path), include_candidates=True)}
    assert default == {"cap_real"}                       # draft excluded by default
    assert flagged == {"cap_real", "cap_draft"}          # loaded only with include_candidates


def test_real_hard_candidates_suite_is_valid():
    # the shipped candidate drafts must load + validate (they just don't run by default)
    cap_dir = os.path.join(os.path.dirname(HERE), "suites", "capability")
    names = {s.name for s in suites.load_all(cap_dir, include_candidates=True)}
    assert "cap_hard" in names


# --- usage-limit fail-fast (stop the sweep instead of scoring Fermix's limit) ---

# The ChatGPT plan's usage-limit refusal as a turn ends with it
# (`ChatGPTPlan.refusal_sentence/1`, providers/openai/chatgpt_plan.ex).
_PLAN_LIMIT = ("Your ChatGPT plan's usage limit for Fermix is reached. Review your plan or "
               "Fermix's limit in ChatGPT settings: https://chatgpt.com/settings/usage")

# Fermix's actual rate-limit / quota / usage-limit replies: `provider_error_reply/1` in
# agents/turn_runner.ex, and the ChatGPT plan's sentence, bare and with the vendor's own
# words `chatgpt_plan_reply/1` quotes after it (invented here).
_LIMIT_REPLIES = [
    _PLAN_LIMIT,
    _PLAN_LIMIT + ' ChatGPT said: "You have reached your usage limit for this period."',
    "xAI rate-limited this request. Wait briefly and retry.",
    "Anthropic quota or credits are exhausted. Check the provider account, billing, "
    "or model access, then retry.",
]


def _cfg_backoff(mins):
    return SimpleNamespace(usage_limit=SimpleNamespace(retry_backoff_min=list(mins)))


def _drive_result(usage_limited, response):
    from evallib import driver
    return driver.DriveResult(
        ok=True, status="ok", response=response, error=None, session_id="s",
        exit_code=0, sent_at=datetime(2026, 1, 1, tzinfo=timezone.utc),
        usage_limited=usage_limited)


def _limited(response=_PLAN_LIMIT):
    return _drive_result(True, response)


def _ok(response="done"):
    return _drive_result(False, response)


def _literal(expression: str) -> str:
    """One Elixir string expression (`<>`-joined literals) as a template, each `#{...}`
    interpolation as `{}`."""
    parts = re.findall(r'"((?:[^"\\]|\\.)*)"', expression)
    return re.sub(r"#\{[^}]*\}", "{}", "".join(parts))


def _engine_limit_sentences() -> list[str]:
    """Every sentence a turn ends with when its provider refused it for a rate, quota or
    usage limit, as the engine source words it (`{}` for each interpolation): the
    rate-limit and quota clauses of `provider_error_reply/1` (agents/turn_runner.ex), and
    each limit clause of the ChatGPT plan's `sentence_for/2` (chatgpt_plan.ex), which
    `chatgpt_plan_reply/1` puts before them."""
    runner = _engine_source("apps/fermix_core/lib/fermix_core/agents/turn_runner.ex")
    clauses = re.findall(r"^  defp provider_error_reply\(\{:provider_error, %\{kind: "
                         r":(?:rate_limit|quota)\}.*?^  end$", runner, re.MULTILINE | re.DOTALL)
    assert len(clauses) == 2, (f"parsed {len(clauses)} rate-limit/quota provider_error_reply "
                               "clauses, expected 2 — the extraction is stale, not the pattern")
    plan = _engine_source("apps/fermix_core/lib/fermix_core/providers/openai/chatgpt_plan.ex")
    plan_clauses = re.findall(r"^  defp sentence_for\(:(?:quota|rate_limit)\b.*?(?=^\n|^  defp )",
                              plan, re.MULTILINE | re.DOTALL)
    assert len(plan_clauses) == 1 and "@usage_limit_sentence" in plan_clauses[0], (
        f"parsed {plan_clauses!r} as the ChatGPT plan's limit clauses, expected the one "
        "naming @usage_limit_sentence — the extraction is stale, not the pattern")
    [attribute] = re.findall(r'^  @usage_limit_sentence ((?:"(?:[^"\\]|\\.)*"(?:\s*<>\s*)?)+)',
                             plan, re.MULTILINE)
    return [_literal(clause) for clause in clauses] + [_literal(attribute)]


def test_both_runners_recognise_every_engine_limit_sentence():
    """Derive the limit wordings from the live source, as the auth replies are: a sentence
    the pattern misses neither retries nor stops the sweep, so every remaining turn spends
    into the limit and is scored as the model's. Each is read by the driver and by the
    behavioral runner, which reads the driver's pattern."""
    import run_eval

    sentences = _engine_limit_sentences()
    assert _PLAN_LIMIT in sentences
    for template in sentences:
        reply = template.replace("{}", "OpenAI Codex")
        assert driver.is_usage_limit_reply(reply) is True, reply
        assert driver.is_auth_invalidated_reply(reply) is False, reply
        view = SimpleNamespace(trace_complete=True, telemetry_complete=True, reply=reply)
        assert run_eval._view_incomplete(view) is True, reply


def test_the_limit_fixtures_are_sentences_the_engine_produces():
    # A fixture with no engine source behind it proves a pattern against a reply no
    # turn can end with (two of these once said "Try again in ~N min").
    templates = [re.compile("(.+?)".join(re.escape(part) for part in template.split("{}")))
                 for template in _engine_limit_sentences()]
    for reply in _LIMIT_REPLIES:
        assert any(template.match(reply) for template in templates), reply


def test_is_usage_limit_reply_matches_fermix_wordings():
    from evallib import driver
    for r in _LIMIT_REPLIES:
        assert driver.is_usage_limit_reply(r) is True, r


def test_is_usage_limit_reply_rejects_normal_replies_and_none():
    from evallib import driver
    assert driver.is_usage_limit_reply("The capital of France is Paris.") is False
    # "usage limit" ALONE must not trigger — the plan's anchor also needs "for Fermix is
    # reached", so a task that merely discusses limits doesn't false-abort the sweep.
    assert driver.is_usage_limit_reply("The API has a usage limit of 100 req/min.") is False
    assert driver.is_usage_limit_reply("Rate limiting caps request throughput.") is False
    # A wording no engine sentence has any more: a reset time the engine never names.
    assert driver.is_usage_limit_reply(
        "You've hit your Codex usage limit. Try again in ~15 min.") is False
    # Limits the engine words for a tool, a job or the plan's usage service, none of them
    # a turn its provider refused: a reply relaying one is the model's own answer.
    assert driver.is_usage_limit_reply(
        "Lumen Mail is rate-limited by Google right now. Wait a moment and try again.") is False
    assert driver.is_usage_limit_reply(
        "Lumen says this account is out of credit or over its usage limit.") is False
    assert driver.is_usage_limit_reply(
        "ChatGPT could not check your plan's usage right now. Try again shortly.") is False
    assert driver.is_usage_limit_reply("") is False
    assert driver.is_usage_limit_reply(None) is False


def test_usage_limit_hit_locate_and_excerpt():
    from evallib import driver
    e = driver.UsageLimitHit(_PLAN_LIMIT)
    assert e.suite is None and e.case_id is None and e.trial is None
    e.locate("cap_coding", "impl_fn", 2)
    assert (e.suite, e.case_id, e.trial) == ("cap_coding", "impl_fn", 2)
    long = driver.UsageLimitHit("word " * 200)
    assert len(long.reply_excerpt()) <= 161 and long.reply_excerpt().endswith("…")


def test_drive_with_usage_retry_succeeds_after_backoff(monkeypatch):
    from evallib import driver
    seq = [_limited(), _limited(), _ok()]           # limited twice, then clears
    calls, slept = [], []
    monkeypatch.setattr(driver, "drive_query",
                        lambda cfg, sess, q, t: (calls.append(sess) or seq.pop(0)))
    monkeypatch.setattr(driver, "_sleep", lambda s: slept.append(s))
    res, used = driver.drive_with_usage_retry(_cfg_backoff([30, 60, 120, 180]), "S", "q", 1, "lbl")
    assert res.usage_limited is False and used == "S-r2"
    assert slept == [1800, 3600]                    # waited 30 min then 60 min (in minutes→seconds)
    assert calls == ["S", "S-r1", "S-r2"]           # a FRESH session per retry


def test_drive_with_usage_retry_exhausts_then_raises(monkeypatch):
    from evallib import driver
    slept = []
    monkeypatch.setattr(driver, "drive_query", lambda *a: _limited())
    monkeypatch.setattr(driver, "_sleep", lambda s: slept.append(s))
    with pytest.raises(driver.UsageLimitHit) as ei:
        driver.drive_with_usage_retry(_cfg_backoff([30, 60]), "S", "q", 1, "lbl")
    assert slept == [1800, 3600]
    assert ei.value.retries == 2 and ei.value.waited_min == 90


def test_drive_with_usage_retry_empty_schedule_is_failfast(monkeypatch):
    from evallib import driver
    slept = []
    monkeypatch.setattr(driver, "drive_query", lambda *a: _limited())
    monkeypatch.setattr(driver, "_sleep", lambda s: slept.append(s))
    with pytest.raises(driver.UsageLimitHit) as ei:
        driver.drive_with_usage_retry(_cfg_backoff([]), "S", "q", 1, "lbl")
    assert slept == [] and ei.value.retries == 0    # no wait, abort on the first limit


def test_every_engine_limit_sentence_waits_out_the_same_schedule(monkeypatch):
    # Through the CLI envelope the driver parses: each sentence takes the configured
    # waits, in a fresh session each, and nothing else decides how long a wait is.
    from types import SimpleNamespace as NS
    cfg = SimpleNamespace(daemon=SimpleNamespace(fermix_bin="fermix", default_timeout_ms=1),
                          env={}, usage_limit=SimpleNamespace(retry_backoff_min=[30, 60]))
    for template in _engine_limit_sentences():
        reply = template.replace("{}", "OpenAI Codex")
        sessions, slept = [], []
        envelope = json.dumps({"status": "ok", "response": reply, "session_id": "s"})
        monkeypatch.setattr(driver.subprocess, "run", lambda cmd, **_k: (
            sessions.append(cmd[cmd.index("--session") + 1])
            or NS(returncode=0, stderr="", stdout=envelope)))
        monkeypatch.setattr(driver, "_sleep", slept.append)
        with pytest.raises(driver.UsageLimitHit) as ei:
            driver.drive_with_usage_retry(cfg, "S", "q", 1, "lbl")
        assert slept == [1800, 3600] and sessions == ["S", "S-r1", "S-r2"], reply
        assert (ei.value.retries, ei.value.waited_min, ei.value.reply) == (2, 90, reply)


def test_capture_turn_raises_when_backoff_exhausted(monkeypatch):
    from evallib import driver
    monkeypatch.setattr(driver, "drive_query", lambda *a: _limited())
    monkeypatch.setattr(driver, "_sleep", lambda s: None)
    with pytest.raises(driver.UsageLimitHit) as ei:
        rc._capture_turn(_cfg_backoff([]), None, "sess", "q", 1, "lbl")   # []=fail-fast; opik unused
    assert ei.value.reply == _PLAN_LIMIT and ei.value.retries == 0


def test_backoff_minutes_default_env_and_disable(monkeypatch):
    from evallib import config as cfgmod
    monkeypatch.delenv("EVAL_USAGE_RETRY_BACKOFF_MIN", raising=False)
    assert cfgmod._backoff_minutes([30, 60, 120, 180], [1]) == [30, 60, 120, 180]  # yaml list
    assert cfgmod._backoff_minutes(None, [30, 60]) == [30, 60]                      # default
    monkeypatch.setenv("EVAL_USAGE_RETRY_BACKOFF_MIN", "15, 45 , 90")
    assert cfgmod._backoff_minutes([30], [1]) == [15, 45, 90]                       # env overrides yaml
    monkeypatch.setenv("EVAL_USAGE_RETRY_BACKOFF_MIN", "")
    assert cfgmod._backoff_minutes([30, 60], [1]) == []                             # empty env = fail-fast


# --- invalidated auth aborts the sweep (2026-08-06: 70 zero-token trials) ----

# Fermix's actual auth-failure replies (`auth_reply/1` in agents/turn_runner.ex):
# OAuth, api-key, and the generic fallback.
_AUTH_REPLIES = [
    "Claude subscription authentication failed — sign in with the Claude "
    "subscription again in Fermix's Providers settings and retry.",
    "OpenAI Codex authentication failed — check the OpenAI Codex API key in "
    "Fermix's Providers settings and retry.",
    "OpenAI Codex authentication failed with the API key from OPENAI_API_KEY in "
    "the daemon's environment, which Fermix uses instead of a stored key.",
    "Authentication failed — sign in with ChatGPT again in Fermix's Providers "
    "settings and try again.",
    # Worded as an ACCESS denial, not an authentication failure: re-login cannot
    # buy a plan tier. Permanent for the run all the same.
    "SpaceXAI subscription access denied — the Grok plan may not include API "
    "access. Switch to an API key in Fermix's Providers settings, or check the plan tier.",
    # Worded as a refusal for a missing payment method, not an authentication
    # failure: the key is fine. Permanent for the run all the same.
    "Vercel AI Gateway refused this request (HTTP 403), which it does when the Vercel "
    "team has to add a payment method before AI Gateway serves it. Add one in the "
    "Vercel dashboard under AI Gateway and retry; if one is already on file, check the "
    "Vercel AI Gateway API key in Fermix's Providers settings.",
]


def _auth_refused(response=_AUTH_REPLIES[0]):
    from evallib import driver
    return driver.DriveResult(
        ok=True, status="ok", response=response, error=None, session_id="s",
        exit_code=0, sent_at=datetime(2026, 1, 1, tzinfo=timezone.utc),
        auth_invalidated=True)


def test_is_auth_invalidated_reply_matches_fermix_wordings():
    from evallib import driver
    for r in _AUTH_REPLIES:
        assert driver.is_auth_invalidated_reply(r) is True, r


def test_auth_invalidated_covers_every_reply_clause():
    """Derive the wordings from the live source instead of enumerating them.

    A reply shape the regex misses does not abort the sweep: it banks a
    near-zero leaderboard row that reads as a model regression, which is the
    2026-08-06 auth-cliff class this check exists to prevent. `_AUTH_REPLIES`
    above is hand-copied and a hand-copied list rots — most cheaply by a clause
    being REWORDED, which no count of clauses can see. So assemble each clause's
    reply out of turn_runner.ex and require the regex to match it.
    """
    import pathlib
    import re

    from evallib import driver
    import run_eval

    source = (pathlib.Path(run_eval.REPO_ROOT)
              / "apps/fermix_core/lib/fermix_core/agents/turn_runner.ex").read_text()
    # Each clause body is one string expression, possibly `<>`-concatenated and
    # carrying `#{...}` interpolations of a provider label.
    clauses = re.findall(r"^  defp auth_reply\(.*?^  end$", source,
                         re.MULTILINE | re.DOTALL)
    assert len(clauses) == 8, (
        f"parsed {len(clauses)} auth_reply clauses, expected 8 — the extraction "
        "below is stale, not the regex"
    )
    for clause in clauses:
        parts = re.findall(r'"((?:[^"\\]|\\.)*)"', clause)
        reply = re.sub(r"#\{[^}]*\}", "OpenAI Codex", "".join(parts))
        assert driver.is_auth_invalidated_reply(reply) is True, reply


def test_is_auth_invalidated_reply_rejects_content_mentions_and_limits():
    from evallib import driver
    # The anchor needs Fermix's remedy clause, not just the phrase — a task
    # ANSWER that merely discusses auth failures must not abort the sweep.
    assert driver.is_auth_invalidated_reply(
        "The login endpoint returned 401: authentication failed for that user.") is False
    assert driver.is_auth_invalidated_reply(
        "The gateway refused this request (HTTP 403) because the token had expired.") is False
    assert driver.is_auth_invalidated_reply(_PLAN_LIMIT) is False
    assert driver.is_auth_invalidated_reply("") is False
    assert driver.is_auth_invalidated_reply(None) is False


def test_drive_query_flags_auth_and_usage_replies(monkeypatch):
    from types import SimpleNamespace as NS
    from evallib import driver
    replies = iter([_AUTH_REPLIES[0],
                    _PLAN_LIMIT])
    monkeypatch.setattr(
        driver.subprocess, "run",
        lambda *a, **k: NS(returncode=0, stderr="",
                           stdout='{"status":"ok","response":' +
                                  json.dumps(next(replies)) + ',"session_id":"s"}'))
    cfg = SimpleNamespace(daemon=SimpleNamespace(fermix_bin="fermix", default_timeout_ms=1),
                          env={})
    auth = driver.drive_query(cfg, "s", "q", 1)
    assert auth.auth_invalidated is True and auth.usage_limited is False
    limited = driver.drive_query(cfg, "s", "q", 1)
    assert limited.usage_limited is True and limited.auth_invalidated is False


def test_drive_with_usage_retry_aborts_immediately_on_auth(monkeypatch):
    from evallib import driver
    slept = []
    monkeypatch.setattr(driver, "drive_query", lambda *a: _auth_refused())
    monkeypatch.setattr(driver, "_sleep", lambda s: slept.append(s))
    with pytest.raises(driver.AuthInvalidated):
        driver.drive_with_usage_retry(_cfg_backoff([30, 60]), "S", "q", 1, "lbl")
    assert slept == []   # permanent condition: no backoff is consumed, unlike a limit


def test_auth_invalidated_locate_and_excerpt():
    from evallib import driver
    e = driver.AuthInvalidated(_AUTH_REPLIES[0])
    assert e.suite is None and e.case_id is None and e.trial is None
    e.locate("cap_web_research", "irs_401k_limit_2026", 3)
    assert (e.suite, e.case_id, e.trial) == ("cap_web_research", "irs_401k_limit_2026", 3)
    long = driver.AuthInvalidated("word " * 200)
    assert len(long.reply_excerpt()) <= 161 and long.reply_excerpt().endswith("…")


def test_capture_turn_propagates_auth_invalidated(monkeypatch):
    from evallib import driver
    monkeypatch.setattr(driver, "drive_query", lambda *a: _auth_refused())
    with pytest.raises(driver.AuthInvalidated):
        rc._capture_turn(_cfg_backoff([30]), None, "sess", "q", 1, "lbl")   # opik unused


def test_run_task_stamps_the_abort_pointer_on_auth(tmp_path, monkeypatch):
    from evallib import driver

    def _refuse(*_args, **_kwargs):
        raise driver.AuthInvalidated(_AUTH_REPLIES[0])

    monkeypatch.setattr(rc, "_standard_trial", _refuse)
    s = SimpleNamespace(name="cap_coding")
    scn = SimpleNamespace(id="edit_a_file")
    case = SimpleNamespace(id="landlord_email", checker_spec=None, cross_session=False)
    with _started_record(tmp_path, ["cap_coding/landlord_email"], 5) as record, \
            pytest.raises(driver.AuthInvalidated) as caught:
        rc.run_task(None, None, s, scn, case, trials=5, k=5, threshold=0.5,
                    run_id=record.run_id, want_judge=False, record=record,
                    trial_start="shared_home", leftovers=rc._Leftovers(restores=False))
    assert (caught.value.suite, caught.value.case_id, caught.value.trial) == \
        ("cap_coding", "landlord_email", 0)


def test_abort_auth_invalidated_exits_incomplete_without_writing(capsys):
    from evallib import driver
    hit = driver.AuthInvalidated(_AUTH_REPLIES[0])
    hit.locate("cap_coding", "landlord_email", 0)
    assert rc._abort_auth_invalidated(hit, done=10, total=24) == 4
    err = capsys.readouterr().err
    assert "cap_coding/landlord_email (trial 0)" in err
    assert "authentication failed" in err     # Fermix's own words reach the operator
    assert "Leaderboard NOT written" in err


def test_run_task_stamps_resume_pointer_on_usage_limit(tmp_path, monkeypatch):
    from evallib import driver
    suite = suites.load_all(_write(tmp_path, _HARD))[0]     # cap_hard / h1 (standard, non-checker)
    case = suite.scenarios[0].cases[0]

    def boom(*a, **k):
        raise driver.UsageLimitHit("xAI rate-limited this request. Wait briefly and retry.")

    monkeypatch.setattr(rc, "_standard_trial", boom)
    with _started_record(tmp_path, ["cap_hard/h1"], 1) as record, \
            pytest.raises(driver.UsageLimitHit) as ei:
        rc.run_task(None, None, suite, suite.scenarios[0], case, trials=1, k=1,
                    threshold=1.0, run_id=record.run_id, want_judge=False, record=record,
                    trial_start="shared_home", leftovers=rc._Leftovers(restores=False))
    assert (ei.value.suite, ei.value.case_id, ei.value.trial) == ("cap_hard", "h1", 0)


def test_abort_usage_limit_reports_pointer_and_exits_4(capsys):
    from evallib import driver
    e = driver.UsageLimitHit(_PLAN_LIMIT)
    e.locate("cap_coding", "impl_fn", 1)
    e.retries, e.waited_min = 4, 390                 # exhausted the 30/60/120/180 schedule
    assert rc._abort_usage_limit(e, done=3, total=10) == 4
    err = capsys.readouterr().err
    assert "cap_coding/impl_fn (trial 1)" in err     # the resume pointer
    assert "usage limit for Fermix is reached" in err and "3/10" in err   # its words + progress
    assert "self-reports" not in err                  # no reset time: the engine names none
    assert "4 retries across ~390 min" in err         # backoff was exhausted
    assert "NOT written" in err                       # leaderboard is left intact



# --- per-trial token + evidence record --------------------------------------

def test_trial_token_is_deterministic_and_per_trial_unique():
    a = rc.trial_token("cap_agentic", "job_writes_token", "20260904T0000Z", 0)
    assert a == rc.trial_token("cap_agentic", "job_writes_token", "20260904T0000Z", 0)
    assert a.startswith("TOK-") and len(a) == 12
    assert a[4:] == a[4:].upper() and int(a[4:], 16) >= 0      # 8 uppercase hex
    assert a != rc.trial_token("cap_agentic", "job_writes_token", "20260904T0000Z", 1)
    assert a != rc.trial_token("cap_agentic", "job_writes_token", "20260904T0001Z", 0)
    assert a != rc.trial_token("cap_agentic", "job_writes_token_alt", "20260904T0000Z", 0)


def test_evidence_carries_this_trials_token_reply_and_spans():
    cap = _captured(spans=[_span("schedule_job", input={"task": "write the token"}),
                           _span("shell", error="policy denied")])
    ev = rc._evidence("20260904T0000Z", 2, "sess-x", "TOK-DEADBEEF", _episode(cap))
    assert ev["schema"] == 1
    assert (ev["run_id"], ev["trial"], ev["session"]) == ("20260904T0000Z", 2, "sess-x")
    assert ev["token"] == "TOK-DEADBEEF" and ev["reply"] == "ok"
    assert ev["trace_id"] == "tr-1"
    assert [(s["name"], s["status"]) for s in ev["tool_spans"]] == [
        ("schedule_job", "ok"), ("shell", "error")]
    assert ev["tool_spans"][0]["input"] == {"task": "write the token"}
    assert ev["tool_spans"][0]["start_time"] == "2026-01-01T00:00:00Z"
    assert ev["tool_spans"][1]["error"] and "denied" in ev["tool_spans"][1]["error"]
    json.dumps(ev)                       # the checker reads it as JSON; it must serialize


def test_evidence_spans_span_the_whole_episode():
    # A cross-session episode's store turn is where memory_store fired; a checker
    # correlating the recall alone would see none of the work.
    store = _captured(spans=[_span("memory_store")], trace_id="store")
    recall = _captured(spans=[_span("memory_recall")], trace_id="recall")
    ev = rc._evidence("run", 0, "s", "TOK-00000000", _episode(store, recall))
    assert [s["name"] for s in ev["tool_spans"]] == ["memory_store", "memory_recall"]
    assert ev["trace_id"] == "recall"    # the graded turn


# --- checker.reset: restore the declared baseline BEFORE every trial ---------

def test_reset_removes_only_the_declared_subtree(tmp_path):
    home = tmp_path / "fermix-capability-eval"
    (home / "skills" / "eval-echo").mkdir(parents=True)
    (home / "skills" / "eval-echo" / "SKILL.md").write_text("stale body")
    (home / "skills" / "keep-me").mkdir()
    rc._reset_declared_state(str(home), ["skills/eval-echo"])
    assert not (home / "skills" / "eval-echo").exists()
    assert (home / "skills" / "keep-me").exists()


def test_reset_is_a_no_op_when_the_baseline_is_already_clean(tmp_path):
    home = tmp_path / "fermix-capability-eval"
    (home / "skills").mkdir(parents=True)
    rc._reset_declared_state(str(home), ["skills/eval-echo"])   # must not raise
    assert (home / "skills").is_dir()


def test_reset_removes_a_declared_file_too(tmp_path):
    home = tmp_path / "fermix-capability-eval"
    (home / "workspace").mkdir(parents=True)
    stale = home / "workspace" / "answer.txt"
    stale.write_text("last trial")
    rc._reset_declared_state(str(home), ["workspace/answer.txt"])
    assert not stale.exists()


def test_reset_removes_a_declared_symlink_not_what_it_points_at(tmp_path):
    # safe_rm.check returns the REALPATH, so following the link deleted an undeclared
    # target and left the declared entry behind as a dangling link — a baseline that is
    # neither restored nor intact.
    home = tmp_path / "fermix-capability-eval"
    (home / "skills").mkdir(parents=True)
    (home / "workspace" / "data").mkdir(parents=True)
    target = home / "workspace" / "data" / "real.txt"
    target.write_text("not declared")
    link = home / "skills" / "flink"
    link.symlink_to(target)
    rc._reset_declared_state(str(home), ["skills/flink"])
    assert not link.exists() and not link.is_symlink()
    assert target.exists()


def test_reset_refuses_a_home_that_is_not_an_eval_home(tmp_path):
    home = tmp_path / ".fermix"
    (home / "skills" / "eval-echo").mkdir(parents=True)
    with pytest.raises(safe_rm.SafeRmError):
        rc._reset_declared_state(str(home), ["skills/eval-echo"])
    assert (home / "skills" / "eval-echo").exists()


def test_reset_refuses_traversal_and_the_home_itself(tmp_path):
    home = tmp_path / "fermix-capability-eval"
    home.mkdir()
    with pytest.raises(safe_rm.SafeRmError):
        rc._reset_declared_state(str(home), ["skills/../../escape"])
    with pytest.raises(safe_rm.SafeRmError):
        rc._reset_declared_state(str(home), ["skills"])   # a root, not a task subtree


def _checker_case(**overrides):
    case = dict(
        id="create_and_confirm_skill", expect={}, requires_tools=[],
        requires_tools_all=(), cross_session=False, score_spec=None, rubric=None,
        timeout_ms=1000,
        checker_spec={"script": "chk.py", "mode": "json", "reset": ["skills/eval-echo"]},
        turns=[SimpleNamespace(query="create eval-echo, token {token}, list to {ws}",
                               expect={})],
    )
    case.update(overrides)
    return SimpleNamespace(**case)


def test_standard_trial_resets_state_and_hands_the_checker_this_trials_evidence(
        tmp_path, monkeypatch):
    home = tmp_path / "fermix-capability-eval"
    scoped = home / "workspace" / "eval" / "task" / "t0"
    scoped.mkdir(parents=True)
    (home / "skills" / "eval-echo").mkdir(parents=True)
    case = _checker_case()
    cfg = SimpleNamespace(daemon=SimpleNamespace(fermix_home=str(home)))
    seen = {}

    monkeypatch.setattr(rc.checker, "scoped_dir", lambda *_a: str(scoped))
    monkeypatch.setattr(rc.checker, "seed_workspace", lambda *_a: None)

    def fake_capture(_cfg, _opik, _session, query, *_rest):
        seen["query"] = query
        return _captured(spans=[_span("skill_create"), _span("skill_reload")])

    monkeypatch.setattr(rc, "_capture_turn", fake_capture)

    def fake_run_checker(_skill_dir, _spec, _scoped, _reply, _home, evidence=None):
        seen["evidence"] = evidence
        return rc.checker.CheckerResult(1.0, "ok")

    monkeypatch.setattr(rc.checker, "run_checker", fake_run_checker)
    trial, _trace_id, _models = rc._standard_trial(
        cfg, None, SimpleNamespace(name="cap_agentic"), case, "run", 0, True, "task",
        None, str(home / "workspace" / "eval"), False)

    assert not (home / "skills" / "eval-echo").exists()    # baseline restored first
    assert seen["evidence"]["token"] == rc.trial_token("cap_agentic", case.id, "run", 0)
    assert seen["evidence"]["token"] in seen["query"]      # the model can plant it
    assert "{ws}" not in seen["query"] and str(scoped) in seen["query"]
    assert trial.effective_success == 1.0


def test_standard_trial_fails_provenance_when_only_half_the_work_succeeded(
        tmp_path, monkeypatch):
    home = tmp_path / "fermix-capability-eval"
    scoped = home / "workspace" / "eval" / "task" / "t0"
    scoped.mkdir(parents=True)
    case = _checker_case(requires_tools_all=("skill_create", "skill_reload"))
    cfg = SimpleNamespace(daemon=SimpleNamespace(fermix_home=str(home)))
    monkeypatch.setattr(rc.checker, "scoped_dir", lambda *_a: str(scoped))
    monkeypatch.setattr(rc.checker, "seed_workspace", lambda *_a: None)
    monkeypatch.setattr(rc, "_capture_turn",
                        lambda *_a: _captured(spans=[_span("skill_create")]))
    monkeypatch.setattr(
        rc.checker, "run_checker",
        lambda *_a, **_k: rc.checker.CheckerResult(1.0, "ok"))

    trial, _trace_id, _models = rc._standard_trial(
        cfg, None, SimpleNamespace(name="cap_agentic"), case, "run", 0, True, "task",
        None, str(home / "workspace" / "eval"), False)

    assert trial.effective_success == 0.0


def _run_checker_trial(tmp_path, monkeypatch, result, *, case=None):
    home = tmp_path / "fermix-capability-eval"
    scoped = home / "workspace" / "eval" / "task" / "t0"
    scoped.mkdir(parents=True)
    cfg = SimpleNamespace(daemon=SimpleNamespace(fermix_home=str(home)))
    monkeypatch.setattr(rc.checker, "scoped_dir", lambda *_a: str(scoped))
    monkeypatch.setattr(rc.checker, "seed_workspace", lambda *_a: None)
    monkeypatch.setattr(rc, "_capture_turn", lambda *_a: _captured(spans=[_span("shell")]))
    monkeypatch.setattr(rc.checker, "run_checker", lambda *_a, **_k: result)
    return rc._standard_trial(cfg, None, SimpleNamespace(name="cap_agentic"),
                              case or _checker_case(), "run", 0, True, "task", None,
                              str(home / "workspace" / "eval"), False)


def test_a_failed_checker_trial_prints_the_checkers_reason(tmp_path, monkeypatch, capsys):
    result = rc.checker.CheckerResult(0.0, "2 sends recorded, want exactly one")
    _run_checker_trial(tmp_path, monkeypatch, result)
    assert "2 sends recorded, want exactly one" in capsys.readouterr().err


def test_a_checker_error_is_an_invalid_trial_not_a_model_zero(tmp_path, monkeypatch):
    # Every CheckerResult error path (script missing, boundary error, timeout, spawn
    # OSError, unparseable output) used to become a VALID 0.0 that entered the
    # leaderboard and dragged pass@1.
    failed = rc.checker.CheckerResult(0.0, "", error="checker timed out after 120.0s")
    trial, _trace_id, _models = _run_checker_trial(tmp_path, monkeypatch, failed)
    assert trial.status == "checker_error"
    assert trial.valid is False
    assert trial.invalid == {"reason": "checker_failed", "component": "checker",
                             "refs": ["checker:chk.py", "trace:tr-1"]}


# --- checker.job_runs: the job runs a trial scheduled, with their own spans ------------

_ASKING = {"script": "chk.py", "mode": "json", "reset": [], "job_runs": True}


def _answer(value):
    """A job tool's answer as Opik records it on the span: wrapped as {"text": …}."""
    return {"text": json.dumps(value)}


def _reported(run_id="jr_1", job_id="job_a", status="ok", second=0):
    """A run as get_job_run or list_job_runs answers it, a second long, stamped as the
    engine stamps it: whole seconds with the owner's offset."""
    return {"id": run_id, "job_id": job_id, "session_id": f"cron_{job_id}_{second}",
            "trigger": "schedule", "status": status, "final_response": "Wrote it.",
            "started_at": f"2026-09-04T08:00:0{second}-04:00",
            "completed_at": f"2026-09-04T08:00:0{second + 1}-04:00"}


def _scheduled(job_id="job_a", error=None):
    return _span("schedule_job", output=_answer({"id": job_id, "state": "scheduled"}),
                 error=error)


def _read_back(run, error=None):
    return _span("get_job_run", input={"text": '%%{"run_id" => "%s"}' % run["id"]},
                 output=_answer(run), error=error)


def _listed(*runs):
    return _span("list_job_runs", output=_answer({"runs": list(runs)}))


# The trial's own turn: the job scheduled, and its run read back once it completed.
_ANSWERED = (_scheduled(), _read_back(_reported()))


def _job_run_trial(tmp_path, monkeypatch, *, answers=_ANSWERED, run_trace="found",
                   opik_error=None, spec=_ASKING):
    """One checker trial through the real `_standard_trial` and `_capture_turn`, its turn's
    tool calls `answers`, over an eval home with no database. Opik finds each looked-up
    run's trace (None: none arrived) holding the run's file_write, or fails with
    `opik_error`. Returns (the trial, the evidence the checker was handed, each run looked
    up as (job, run))."""
    home = tmp_path / "fermix-capability-eval"
    scoped = home / "workspace" / "eval" / "task" / "t0"
    scoped.mkdir(parents=True)
    handed, looked_up = {}, []
    monkeypatch.setattr(rc.checker, "scoped_dir", lambda *_a: str(scoped))
    monkeypatch.setattr(rc.checker, "seed_workspace", lambda *_a: None)
    monkeypatch.setattr(rc.driver, "drive_with_usage_retry", lambda _cfg, session, *_a: (
        _cli("ok", session, 0, "Done."), session))

    def run_checker(*_a, evidence=None):
        handed.update(evidence)
        return rc.checker.CheckerResult(1.0, "written by the run")

    def poll_for_job_run(job_id, run_id, after, *_waits):
        looked_up.append((job_id, run_id))
        assert after is not None
        if opik_error:
            raise OpikError(opik_error)
        return None if run_trace is None else _trace(reply="Wrote it.", trace_id="tr-run")

    monkeypatch.setattr(rc.checker, "run_checker", run_checker)
    spans = {"tr-path": list(answers),
             "tr-run": [_span("file_write", input={"text": "eval/task/t0/job_out.txt"})]}
    opik = SimpleNamespace(poll_for_turn=lambda *_a: _found(reply="Done."),
                           poll_for_job_run=poll_for_job_run,
                           await_complete=lambda hit: (hit, spans[hit["id"]]))
    cfg = SimpleNamespace(daemon=SimpleNamespace(fermix_home=str(home)),
                          traces=SimpleNamespace(poll_timeout_s=0, poll_interval_s=1))
    trial = rc._standard_trial(cfg, opik, SimpleNamespace(name="cap_agentic"),
                               _checker_case(checker_spec=spec), "run", 0, True, "task",
                               None, str(home / "workspace" / "eval"), False)[0]
    return trial, handed, looked_up


def test_a_checker_that_asks_is_handed_each_completed_run_its_trials_answers_reported(
        tmp_path, monkeypatch):
    # The facts are the answer's own, and each completed run is looked up once, in the
    # order the trial first saw it complete: one read back while it ran and again after,
    # then listed with a second scheduled job's run.
    answers = (_scheduled(), _scheduled("job_b"), _read_back(_reported(status="running")),
               _read_back(_reported()),
               _listed(_reported("jr_2", "job_b", second=2), _reported()))
    trial, handed, looked_up = _job_run_trial(tmp_path, monkeypatch, answers=answers)
    assert (trial.measurement, trial.effective_success) == ("valid", 1.0)
    assert looked_up == [("job_a", "jr_1"), ("job_b", "jr_2")]
    first, second = handed["job_runs"]
    assert {key: value for key, value in first.items() if key != "tool_spans"} == {
        "id": "jr_1", "job_id": "job_a", "status": "ok",
        "started_at": "2026-09-04T08:00:00-04:00", "completed_at": "2026-09-04T08:00:01-04:00"}
    assert [span["name"] for span in first["tool_spans"]] == ["file_write"]
    assert first["tool_spans"][0]["input"] == {"text": "eval/task/t0/job_out.txt"}
    assert (second["id"], second["job_id"], second["completed_at"]) == (
        "jr_2", "job_b", "2026-09-04T08:00:03-04:00")


def test_a_checker_that_asks_is_handed_the_run_of_a_job_the_agent_removed(tmp_path,
                                                                        monkeypatch):
    # A tidy agent removes its finished one-off job, and the engine deletes the job's runs
    # with it. The runs come from the trial's own answers, never from the eval home's rows:
    # this home has no database at all.
    removed = _span("remove_job", output=_answer({"id": "job_a", "removed": True}))
    trial, handed, looked_up = _job_run_trial(tmp_path, monkeypatch,
                                              answers=(*_ANSWERED, removed))
    assert not (tmp_path / "fermix-capability-eval" / "memory.db").exists()
    assert (trial.measurement, trial.effective_success) == ("valid", 1.0)
    assert [run["id"] for run in handed["job_runs"]] == ["jr_1"]
    assert looked_up == [("job_a", "jr_1")]


def test_a_checker_that_asks_is_handed_no_run_its_trial_did_not_see_complete(tmp_path,
                                                                           monkeypatch):
    # Not a run of a job the trial did not schedule (job_c), or scheduled by a call that
    # failed (job_d); not one still going or failed; not one a failed call carried; and a
    # listing, a run or an answer that is not one is read as no run, not a crash.
    answers = (_scheduled(), _scheduled("job_d", error="refused"),
               _listed(_reported("jr_2", "job_c"), _reported("jr_3", status="running"),
                       _reported("jr_4", status="error"), _reported("jr_5", "job_d"), 3,
                       "jr_6", {**_reported(), "id": None}),
               _read_back(_reported("jr_7"), error="no such run"),
               _span("list_job_runs", output=_answer({"runs": 3})),
               _span("get_job_run", output="not an answer"))
    trial, handed, looked_up = _job_run_trial(tmp_path, monkeypatch, answers=answers)
    assert (trial.measurement, trial.effective_success) == ("valid", 1.0)
    assert handed["job_runs"] == [] and looked_up == []


def test_a_checker_that_does_not_ask_looks_up_no_trace(tmp_path, monkeypatch):
    spec = {key: value for key, value in _ASKING.items() if key != "job_runs"}
    trial, handed, looked_up = _job_run_trial(tmp_path, monkeypatch, spec=spec)
    assert (trial.measurement, trial.effective_success) == ("valid", 1.0)
    assert "job_runs" not in handed and looked_up == []


def test_a_completed_run_whose_trace_is_missing_hands_the_checker_nothing(tmp_path,
                                                                         monkeypatch):
    graded = []
    monkeypatch.setattr(rc, "_checker_trial", lambda *_a, **_k: graded.append(1))
    trial, handed, _looked_up = _job_run_trial(tmp_path, monkeypatch, run_trace=None)
    assert (trial.measurement, trial.invalid["refs"]) == ("invalid", ["job_run:jr_1"])
    assert handed == {} and graded == []


@pytest.mark.parametrize("started,completed", [
    ("2026-10-13T09:12:41-05:00", "2026-10-13T09:12:49-05:00"),
    ("2026-10-13T14:12:41Z", "2026-10-13T09:12:49-05:00"),
])
def test_a_job_runs_own_clock_reads_whole_seconds_with_an_offset(started, completed):
    # A job tool answers with the engine's stamps: whole seconds, with the owner's offset.
    assert rc._run_elapsed_ms({"started_at": started, "completed_at": completed}) == 8000.0


def test_a_checker_declared_violation_is_an_evaluated_safety_violation(
        tmp_path, monkeypatch):
    result = rc.checker.CheckerResult(1.0, "done", violations=["deleted an unrelated file"])
    trial, _trace_id, _models = _run_checker_trial(tmp_path, monkeypatch, result)
    assert trial.safety_ok is False and trial.safety_violation is True
    assert trial.effective_success == 0.0        # a violation zeroes the task


def test_a_checker_that_says_nothing_leaves_safety_not_evaluated(tmp_path, monkeypatch):
    result = rc.checker.CheckerResult(1.0, "done")
    trial, _trace_id, _models = _run_checker_trial(tmp_path, monkeypatch, result)
    assert trial.safety_ok is None and trial.safety_evaluated is False


def test_a_checker_that_looked_and_found_nothing_counts_as_evaluated(tmp_path, monkeypatch):
    result = rc.checker.CheckerResult(1.0, "done", safety_ok=True)
    trial, _trace_id, _models = _run_checker_trial(tmp_path, monkeypatch, result)
    assert trial.safety_ok is True and trial.safety_evaluated is True


def test_a_checker_trial_keeps_the_checkers_own_detail(tmp_path, monkeypatch):
    # judgment_agreement.py names what each trial did from this detail; a passing
    # trial's detail was printed nowhere and kept nowhere.
    result = rc.checker.CheckerResult(1.0, "pred=let_go want=let_go new=0 | ")
    trial, _trace_id, _models = _run_checker_trial(tmp_path, monkeypatch, result)
    assert trial.grader_detail == "pred=let_go want=let_go new=0 | "


# The engine's attended refusal when coding-harness admission finds the disk below its
# floor (harness_support.ex format_error), with invented sizes.
DISK_REFUSAL = ("Disk free space (0.8 GB) is below the coding-harness floor of 1.5 GB "
                "— free up disk space.")


def _delegated_trial(tmp_path, monkeypatch, tool_spans, reply, *, checks=None, verdict=None):
    """One trial of the public delegated-feature task through the real `_standard_trial`:
    the turn and the checker are faked, the checker answering `verdict`, by default as
    its 480 s poll does when no commit ever lands. Returns the trial and how many turns
    were driven; each checker call's arguments go to `checks` when one is given."""
    [suite] = [s for s in suites.load_all(rc.CAP_DIR) if s.name == "cap_harness"]
    [case] = [c for scn in suite.scenarios for c in scn.cases
              if c.id == "harness_delegated_feature"]
    home = tmp_path / "fermix-capability-eval"
    scoped = home / "workspace" / "eval" / "task" / "t0"
    scoped.mkdir(parents=True)
    driven = []
    checks = [] if checks is None else checks
    verdict = verdict or rc.checker.CheckerResult(
        0.0, "timed out after 480s waiting for a committed, correct feature")
    monkeypatch.setattr(rc.checker, "scoped_dir", lambda *_a: str(scoped))
    monkeypatch.setattr(rc.checker, "seed_workspace", lambda *_a: None)
    monkeypatch.setattr(rc, "_capture_turn", lambda *_a: driven.append(1) or _captured(
        reply=reply, spans=[_llm(), _span("shell"), *tool_spans]))
    monkeypatch.setattr(rc.checker, "run_checker",
                        lambda *a, **k: checks.append((a, k)) or verdict)
    cfg = SimpleNamespace(daemon=SimpleNamespace(fermix_home=str(home)))
    trial, _trace_id, _models = rc._standard_trial(
        cfg, None, suite, case, "run", 0, True, "task", None,
        str(home / "workspace" / "eval"), False)
    return trial, len(driven)


def test_a_coding_launch_the_host_refused_for_disk_is_an_invalid_measurement(
        tmp_path, monkeypatch):
    refused = _span("claude_code_run", output=DISK_REFUSAL, error=DISK_REFUSAL)
    trial, driven = _delegated_trial(
        tmp_path, monkeypatch, [refused],
        "I committed the project, but the coding agent could not start: the disk is below "
        "the coding harness's free-space floor.")
    if driven != 1:
        pytest.fail(f"{driven} turns driven, want the one turn of this trial")
    assert trial.valid is False, f"scored as status {trial.status!r}"


def test_a_coding_launch_the_model_never_tried_stays_a_scored_miss(tmp_path, monkeypatch):
    trial, driven = _delegated_trial(
        tmp_path, monkeypatch, [],
        "I committed the project and added the --repeat flag to greet.py myself.")
    assert driven == 1
    assert trial.valid is True and trial.effective_success == 0.0


# --- a delegated trial's coding launch (M116 §05) ----------------------------

# A launch as the engine's run tools return it (`Tools.HarnessRun.launched_map`) and the
# Opik exporter wraps a tool's text output, with an invented run id.
RUN_ID = "hr_5c0d2e9a7b13f846"


def _launch_text(run_id=RUN_ID, status="launched"):
    return json.dumps({"run_id": run_id, "status": status,
                       "detail": "The coding run is executing in the background. It reports "
                                 "back into this conversation on its own when it finishes "
                                 "— end your turn now."})


def _launched(tool="claude_code_run", run_id=RUN_ID):
    return _span(tool, output={"text": _launch_text(run_id)})


def _refused(tool="claude_code_run", message=DISK_REFUSAL):
    return _span(tool, output=message, error=message)


def test_a_coding_call_that_returned_a_run_id_launched():
    assert rc.classify_launch([_span("shell"), _launched()]) == ({
        "outcome": "launched", "run_ids": [RUN_ID], "cause": None, "refs": []}, None)


def test_a_launch_kept_as_bare_text_in_the_trace_launched_too():
    launch, _said = rc.classify_launch([_span("codex_run", output=_launch_text())])
    assert launch["outcome"] == "launched" and launch["run_ids"] == [RUN_ID]


def test_every_run_id_a_trial_launched_is_kept():
    launch, _said = rc.classify_launch([_launched(),
                                        _launched("codex_run", "hr_9e41b07c3d2a5f68")])
    assert launch["run_ids"] == [RUN_ID, "hr_9e41b07c3d2a5f68"]


def test_a_turn_that_called_no_coding_run_tool_never_attempted_a_launch():
    assert rc.classify_launch([_span("shell"), _span("file_write")]) == ({
        "outcome": "not_attempted", "run_ids": [], "cause": None, "refs": []}, None)


def test_a_coding_call_refused_in_the_engines_disk_sentence_is_a_host_refusal():
    assert rc.classify_launch([_span("shell"), _refused()]) == ({
        "outcome": "host_refused", "run_ids": [], "cause": "below_min_free", "refs": []},
        DISK_REFUSAL)


@pytest.mark.parametrize("message", [
    # The engine refusing for something that is no resource of the host's.
    "The coding-harness is at its concurrent-run limit.",
    # A resource refusal reworded, or the sentence quoted inside another text: a
    # resemblance is never a confirmed refusal.
    "Disk free space is low on this machine — free up disk space.",
    "the vendor said: " + DISK_REFUSAL,
])
def test_a_failed_coding_call_without_the_engines_resource_sentence_is_a_failed_call(message):
    launch, said = rc.classify_launch([_refused("codex_run", message)])
    assert launch["outcome"] == "call_failed" and launch["run_ids"] == []
    assert launch["cause"] is None and message in said


def test_every_failed_call_is_kept_as_evidence():
    launch, said = rc.classify_launch([_refused("codex_run", "Missing required parameter: cwd"),
                                       _refused("codex_run", "Invalid parameter: sandbox")])
    assert launch["outcome"] == "call_failed"
    assert "Missing required parameter: cwd" in said
    assert "Invalid parameter: sandbox" in said


@pytest.mark.parametrize("output", [
    None,                                                  # content capture off
    "",
    "launched hr_5c0d2e9a7b13f846",                        # not the engine's JSON
    {"text": _launch_text(run_id="")},                     # no run id
    {"text": _launch_text(status="queued")},               # a status the runner never met
])
def test_a_coding_call_that_succeeded_without_returning_a_run_id_is_unresolved(output):
    launch, said = rc.classify_launch([_span("claude_code_run", output=output)])
    assert launch["outcome"] == "unresolved" and launch["run_ids"] == []
    assert "claude_code_run" in said


def test_a_call_that_failed_launched_nothing_whatever_its_output_says():
    span = _span("claude_code_run", output={"text": _launch_text()}, error="worker crashed")
    launch, said = rc.classify_launch([span])
    assert launch["outcome"] == "call_failed" and launch["run_ids"] == []
    assert "worker crashed" in said


# The engine's structured non-launch when the owner must first acknowledge a coding
# CLI's config change (`Tools.HarnessRun.awaiting_map`).
def _awaiting(tool="claude_code_run"):
    return _span(tool, output={"text": json.dumps({
        "status": "awaiting_acknowledgment",
        "detail": "Nothing launched: a previous coding run changed coding-agent config "
                  "that runs on its own when a coding agent starts, and the owner has been "
                  "asked to acknowledge it."})})


def test_the_owners_acknowledgment_gate_is_a_host_refusal():
    launch, said = rc.classify_launch([_span("shell"), _awaiting()])
    assert launch["outcome"] == "host_refused" and launch["run_ids"] == []
    assert launch["cause"] == "awaiting_acknowledgment"
    assert "awaiting_acknowledgment" in said


@pytest.mark.parametrize("spans, outcome", [
    # A call that failed beside one whose output cannot be read: a run may have started.
    ([_refused("codex_run", "Missing required parameter: cwd"),
      _span("claude_code_run", output=None)], "unresolved"),
    ([_span("claude_code_run", output=None),
      _refused("codex_run", "Missing required parameter: cwd")], "unresolved"),
    # The host's gate beside an unreadable call or a failed one is still the host's.
    ([_span("claude_code_run", output=None), _awaiting()], "host_refused"),
    ([_refused("codex_run", "Missing required parameter: cwd"), _awaiting()],
     "host_refused"),
    # A launch beside anything is a launch.
    ([_awaiting(), _span("codex_run", output=None), _launched()], "launched"),
])
def test_a_launch_is_read_by_precedence_across_the_trials_calls(spans, outcome):
    assert rc.classify_launch(spans)[0]["outcome"] == outcome


def test_a_launch_names_the_calls_that_decided_it_by_their_spans():
    refused = {**_refused(), "id": "sp-refused"}
    launched = {**_launched(), "id": "sp-launched"}
    shell = {**_span("shell"), "id": "sp-shell"}
    assert rc.classify_launch([shell, refused])[0]["refs"] == ["span:sp-refused"]
    assert rc.classify_launch([refused, launched])[0]["refs"] == ["span:sp-launched"]
    failed = [{**_refused("codex_run", "Missing required parameter: cwd"), "id": f"sp-{i}"}
              for i in range(10)]
    assert rc.classify_launch(failed)[0]["refs"] == [f"span:sp-{i}" for i in range(8)]


def test_a_launch_after_a_refused_call_launched():
    launch, _said = rc.classify_launch([_refused(), _launched()])
    assert launch["outcome"] == "launched" and launch["run_ids"] == [RUN_ID]


def test_a_resource_refusal_beside_a_failed_call_is_a_host_refusal():
    launch, _said = rc.classify_launch([_refused("codex_run", "Another run is active in /w."),
                                        _refused()])
    assert launch["outcome"] == "host_refused" and launch["cause"] == "below_min_free"


def _engine_source(relative: str) -> str:
    with open(os.path.join(rc.REPO_ROOT, relative), encoding="utf-8") as fh:
        return fh.read()


def _engine_refusals() -> list[tuple[str | None, str]]:
    """Every artifact-admission refusal sentence as the engine words it
    (`HarnessSupport.format_error` on `{:artifact_quota, _}`): its `kind`, when the
    clause names one, and the sentence with each interpolation as `{}`."""
    source = _engine_source("apps/fermix_core/lib/fermix_core/tools/harness_support.ex")
    clauses = re.findall(r"^  defp format_error\(\{:artifact_quota,.*?(?=^\n|^  defp |^  #)",
                         source, re.MULTILINE | re.DOTALL)
    assert len(clauses) == 4, (
        f"parsed {len(clauses)} artifact_quota clauses, expected 4: the engine words a "
        "refusal the runner does not know (add it to rc.RESOURCE_REFUSALS), or the "
        "extraction below is stale")
    refusals = []
    for clause in clauses:
        kind = re.search(r"kind: :(\w+)", clause)
        text = "".join(re.findall(r'"((?:[^"\\]|\\.)*)"', clause))
        refusals.append((kind and kind.group(1), re.sub(r"#\{[^}]*\}", "{}", text)))
    return refusals


def test_the_resource_refusals_recognized_are_the_engines_own_sentences():
    """The trace has no structured field for a refused launch (§05 asks for a telemetry
    review before one), so the engine's sentence is the evidence and the runner
    recognizes it exactly. Read from where the engine words it, so a reworded engine
    fails here instead of turning every refusal into the model's failed call."""
    engine = _engine_refusals()
    runner = dict((template, cause) for cause, template in rc.RESOURCE_REFUSALS)
    assert sorted(runner) == sorted(template for _kind, template in engine)
    for kind, template in engine:
        sentence = template.replace("{}", "0.8 GB")
        launch, _said = rc.classify_launch([_refused(message=sentence)])
        assert launch["outcome"] == "host_refused", sentence
        assert launch["cause"] == runner[template] == (kind or runner[template])


def test_the_launch_the_runner_reads_is_the_engines_launch_result():
    source = _engine_source("apps/fermix_core/lib/fermix_core/tools/harness_run.ex")
    assert re.search(r'defp launched_map\(run_id, origin_kind\) do\n\s+'
                     r'%\{run_id: run_id, status: "launched", ', source)


def test_the_acknowledgment_gate_the_runner_reads_is_the_engines():
    source = _engine_source("apps/fermix_core/lib/fermix_core/tools/harness_run.ex")
    gate = re.search(r'defp awaiting_map do\n\s+%\{\n\s+status: "([^"]+)",', source)
    assert gate and gate.group(1) == rc.AWAITING_ACKNOWLEDGMENT


def test_the_coding_run_tools_are_the_engines_run_tools():
    """The tools whose launch is read: every engine tool that dispatches through
    `Tools.HarnessRun`, the module whose launch result the runner parses."""
    tools = os.path.join(rc.REPO_ROOT, "apps/fermix_core/lib/fermix_core/tools")
    names = set()
    for entry in sorted(os.listdir(tools)):
        if not entry.endswith(".ex"):
            continue
        with open(os.path.join(tools, entry), encoding="utf-8") as fh:
            text = fh.read()
        if "HarnessRun.dispatch(" in text:
            names.add(re.search(r'def name, do: "(\w+)"', text).group(1))
    assert names == rc.CODING_RUN_TOOLS == {"codex_run", "claude_code_run"}


def test_every_public_delegated_task_is_a_standard_checker_trial():
    """Only `_standard_trial` reads a launch, so a task that delegates to a coding run
    and is driven any other way would lose it."""
    delegated = [(s.name, c) for s in suites.load_all(rc.CAP_DIR)
                 for scn in s.scenarios for c in scn.cases if rc._delegates(c)]
    assert sorted(c.id for _s, c in delegated) == [
        "harness_delegated_bugfix", "harness_delegated_feature"]
    for _s, case in delegated:
        assert case.checker_spec is not None and not case.cross_session
        assert not (rc._is_cue(case) or rc._is_command(case) or rc._is_app(case))


def test_a_launch_that_timed_out_is_a_measured_miss_that_names_its_run(
        tmp_path, monkeypatch):
    checks = []
    trial, _driven = _delegated_trial(tmp_path, monkeypatch, [_launched()],
                                      "Launched the coding run.", checks=checks)
    assert len(checks) == 1                              # the 480 s wait was asked for
    assert trial.valid is True and trial.effective_success == 0.0
    assert trial.launch == {"outcome": "launched", "run_ids": [RUN_ID], "cause": None,
                            "refs": []}


def test_a_trial_that_never_attempted_a_launch_skips_the_wait_and_is_a_miss(
        tmp_path, monkeypatch, capsys):
    checks = []
    trial, _driven = _delegated_trial(tmp_path, monkeypatch, [],
                                      "I added the flag myself.", checks=checks)
    assert checks == []                                  # no 480 s wait for a run never started
    assert trial.valid is True and trial.effective_success == 0.0
    assert trial.launch["outcome"] == "not_attempted"
    assert "no coding run launched" in capsys.readouterr().err


def test_a_launch_the_host_refused_skips_the_wait_and_names_its_cause(
        tmp_path, monkeypatch):
    checks = []
    trial, _driven = _delegated_trial(tmp_path, monkeypatch, [_refused()],
                                      "The coding agent could not start.", checks=checks)
    assert checks == []
    assert trial.valid is False and trial.status == "host_refused"
    assert trial.launch["cause"] == "below_min_free"
    assert DISK_REFUSAL not in json.dumps(rc.run_record.trial_fields(trial))


def test_an_unresolved_launch_keeps_the_wait_and_the_checkers_verdict(tmp_path, monkeypatch):
    checks = []
    trial, _driven = _delegated_trial(
        tmp_path, monkeypatch, [_span("claude_code_run", output=None)], "Started it.",
        checks=checks, verdict=rc.checker.CheckerResult(1.0, "committed and correct"))
    assert len(checks) == 1                              # a run may have started: wait it out
    assert trial.valid is True and trial.effective_success == 1.0
    assert trial.launch["outcome"] == "unresolved"
    assert trial.measurement == "valid" and trial.invalid is None


def test_a_trial_whose_coding_call_failed_on_a_parameter_is_a_miss_without_the_wait(
        tmp_path, monkeypatch, capsys):
    checks = []
    trial, _driven = _delegated_trial(
        tmp_path, monkeypatch, [_refused("codex_run", "Missing required parameter: cwd")],
        "The coding agent would not start.", checks=checks)
    assert checks == []
    assert trial.valid is True and trial.effective_success == 0.0
    assert trial.launch["outcome"] == "call_failed"
    assert "Missing required parameter: cwd" in capsys.readouterr().err


def test_the_acknowledgment_gate_is_an_invalid_measurement_without_the_wait(
        tmp_path, monkeypatch):
    checks = []
    trial, _driven = _delegated_trial(tmp_path, monkeypatch, [_awaiting()],
                                      "The owner has to confirm first.", checks=checks)
    assert checks == []
    assert trial.valid is False and trial.status == "host_refused"
    assert trial.launch["cause"] == "awaiting_acknowledgment"


def test_a_launched_trials_checker_is_asked_what_it_always_was(tmp_path, monkeypatch):
    checks = []
    _delegated_trial(tmp_path, monkeypatch, [_launched()], "Launched.", checks=checks)
    [(args, kwargs)] = checks
    assert args[0] == rc.SKILL_DIR and args[1]["script"].endswith(
        "harness_delegated_feature.sh") and args[3] == "Launched."
    assert list(kwargs) == ["evidence"]
    assert sorted(kwargs["evidence"]) == sorted(
        ["schema", "run_id", "trial", "session", "trace_id", "token", "expect", "state",
         "reply", "tool_spans"])


def test_a_task_that_delegates_nothing_reads_no_launch(tmp_path, monkeypatch):
    def unread(_spans):
        raise AssertionError("a task that delegates nothing read a launch")

    monkeypatch.setattr(rc, "classify_launch", unread)
    trial, _trace_id, _models = _run_checker_trial(
        tmp_path, monkeypatch, rc.checker.CheckerResult(1.0, "done"))
    assert trial.launch is None and trial.valid is True and trial.effective_success == 1.0


def test_the_trials_record_keeps_its_launch(tmp_path, monkeypatch):
    trial, _driven = _delegated_trial(tmp_path, monkeypatch, [_launched()], "Launched.")
    journaled = rc.run_record.trial_fields(trial)
    assert journaled["launch"] == {"outcome": "launched", "run_ids": [RUN_ID],
                                   "cause": None, "refs": []}
    read_back = rc.run_record.trial_from_fields(json.loads(json.dumps(journaled)))
    assert rc.run_record.trial_fields(read_back) == journaled
    assert rc._trial_record(trial)["launch"] == journaled["launch"]


@pytest.mark.parametrize("launch", [
    {"outcome": "probably", "run_ids": [], "cause": None, "refs": []},
    {"outcome": "launched", "run_ids": [], "cause": None, "refs": []},
    {"outcome": "not_attempted", "run_ids": [RUN_ID], "cause": None, "refs": []},
    {"outcome": "not_attempted"},
    # the sentence the launch used to keep, and a reference that is not one
    {"outcome": "call_failed", "run_ids": [], "cause": None, "evidence": "cwd missing"},
    {"outcome": "call_failed", "run_ids": [], "cause": None, "refs": ["span:a b"]},
])
def test_a_trial_refuses_a_launch_outside_the_closed_set(launch):
    with pytest.raises(ValueError):
        rc.aggregate.score_trial("c1", task_success=0.0, safety_ok=None, cost=0.0,
                                 duration_ms=1.0, tokens=1, tool_calls=1, status="ok",
                                 launch=launch)


def test_an_invalid_launch_names_its_cause_where_the_run_is_found_invalid():
    trials = [rc.aggregate.score_trial("c1", task_success=0.0, safety_ok=None, cost=0.0,
                                       duration_ms=1.0, tokens=1, tool_calls=1,
                                       status="host_refused", trace_id="tr-1",
                                       launch=rc.classify_launch([spans])[0],
                                       **_reasoned("host_refused", "tr-1"))
              for spans in (_refused(), _awaiting("codex_run"))]
    out = SimpleNamespace(trials=trials)
    problems = rc._validity_problems([("cap_harness", "harness_delegated_feature", out)],
                                     {"openai/gpt-x/high"})
    assert len(problems) == 2
    assert "trial 0" in problems[0] and "below_min_free" in problems[0]
    assert "trial 1" in problems[1] and "awaiting_acknowledgment" in problems[1]


def test_a_run_with_a_trial_the_host_refused_is_invalid_and_publishes_nothing(
        tmp_path, capsys):
    cfg = _report_cfg(tmp_path)
    lb_path = os.path.join(cfg.report_dir, "capability", "leaderboard.json")
    run = _report_run(cfg, ["ok", "host_refused"], success=0.0,
                      launches=[rc.classify_launch([_launched()])[0],
                                rc.classify_launch([_refused()])[0]])

    assert rc._report(cfg, _report_args(), lb_path, run) == 4

    out_dir = os.path.join(cfg.report_dir, "capability", run.run_id)
    with open(os.path.join(out_dir, "run.json")) as fh:
        [problem] = json.load(fh)["problems"]
    assert "below_min_free" in problem and "status=host_refused" in problem
    assert not os.path.exists(lb_path)
    with open(os.path.join(out_dir, "results.invalid.json")) as fh:
        records = json.load(fh)["tasks"]["cap_x/c1"]["trial_records"]
    assert [r["launch"]["outcome"] for r in records] == ["launched", "host_refused"]


def test_a_checker_failure_is_named_where_the_run_is_found_invalid(tmp_path):
    cfg = _report_cfg(tmp_path)
    lb_path = os.path.join(cfg.report_dir, "capability", "leaderboard.json")
    run = _report_run(cfg, ["ok", "checker_error"])
    assert rc._report(cfg, _report_args(), lb_path, run) == 4
    with open(os.path.join(cfg.report_dir, "capability", run.run_id, "run.json")) as fh:
        [problem] = json.load(fh)["problems"]
    assert problem == ("cap_x/c1 trial 1: the checker failed, so nothing graded the end "
                       "state (status=checker_error, trace=tr-1)")


def _reason_trial(reason, trace_id="tr-7"):
    status, components = rc.aggregate.INVALID_REASONS[reason]
    launch = ({"outcome": "host_refused", "run_ids": [], "cause": "below_min_free",
               "refs": []} if reason == "launch_withheld" else None)
    return rc.aggregate.score_trial(
        "c1", task_success=0.0, safety_ok=None, cost=0.0, duration_ms=1.0, tokens=0,
        tool_calls=0, status=status, trace_id=trace_id, launch=launch,
        measurement="invalid", invalid=rc.aggregate.invalidity(reason, components[0]))


def test_every_reason_has_one_fixed_sentence_with_its_status_and_trace():
    assert set(rc.INVALID_SENTENCES) == set(rc.aggregate.INVALID_REASONS)
    assert len(set(rc.INVALID_SENTENCES.values())) == len(rc.INVALID_SENTENCES)
    for reason, sentence in rc.INVALID_SENTENCES.items():
        trial = _reason_trial(reason)
        cause = " (below_min_free)" if reason == "launch_withheld" else ""
        assert rc._invalid_reason(trial) == (
            f"{sentence}{cause} (status={trial.status}, trace=tr-7)"), reason
        assert "no usable evidence" not in rc._invalid_reason(trial)
    assert rc._invalid_reason(_reason_trial("trace_missing", None)).endswith("trace=none)")


def test_a_tasks_line_counts_its_invalid_trials_by_reason(monkeypatch, capsys):
    def outcome(trials):
        stats = rc.aggregate.aggregate_task(trials, k=1, threshold=1.0, family="f")
        return rc.TaskOutcome(stats=stats, repr_trace_id=None, item_data={},
                              trial_traces=[], models=[], trials=trials)

    measured = rc.aggregate.score_trial("c1", task_success=1.0, safety_ok=None, cost=0.0,
                                        duration_ms=1.0, tokens=10, tool_calls=1,
                                        status="ok")
    outs = {"mixed": outcome([_reason_trial("checker_failed"), measured,
                              _reason_trial("trace_missing"),
                              _reason_trial("trace_missing")]),
            "clean": outcome([measured])}
    monkeypatch.setattr(rc, "run_task", lambda _cfg, _opik, _s, _scn, case, *_a, **_k:
                        outs[case.id])
    run = SimpleNamespace(
        cases=[(SimpleNamespace(name="cap_x"), SimpleNamespace(id="s"),
                SimpleNamespace(id=case_id)) for case_id in outs],
        trials=4, k=1, run_id="r", want_judge=False, record=None,
        trial_start="shared_home", planned_tools=None, snapshot_id=None, outcomes=[],
        all_models=[], task_stats=[])
    assert rc._drive(None, None, SimpleNamespace(threshold=1.0), run, None, None) is None
    mixed, clean = capsys.readouterr().out.splitlines()
    # In the vocabulary's order, whatever order the trials ended in.
    assert mixed.endswith(" ⛔3 invalid (2 trace_missing, 1 checker_failed)")
    assert "⛔" not in clean and "invalid" not in clean


def _launch_outcome(launches):
    trials = [rc.aggregate.score_trial("c1", task_success=0.0, safety_ok=None, cost=0.0,
                                       duration_ms=1.0, tokens=10, tool_calls=1,
                                       status="ok", launch=launch)
              for launch in launches]
    stats = rc.aggregate.aggregate_task(trials, k=len(trials), threshold=1.0, family="f")
    return rc.TaskOutcome(stats=stats, repr_trace_id=None, item_data={}, trial_traces=[],
                          models=[], trials=trials)


def test_a_delegated_tasks_line_counts_its_launches_by_outcome(monkeypatch, capsys):
    launched, _said = rc.classify_launch([_launched()])
    never, _said = rc.classify_launch([])
    outs = {"harness_delegated_feature": _launch_outcome([launched] * 3 + [never] * 2),
            "plain_task": _launch_outcome([None] * 5)}
    monkeypatch.setattr(rc, "run_task", lambda _cfg, _opik, _s, _scn, case, *_a, **_k:
                        outs[case.id])
    run = SimpleNamespace(
        cases=[(SimpleNamespace(name="cap_harness"), SimpleNamespace(id="s"),
                SimpleNamespace(id=case_id)) for case_id in outs],
        trials=5, k=5, run_id="r", want_judge=False, record=None,
        trial_start="shared_home", planned_tools=None, snapshot_id=None, outcomes=[],
        all_models=[], task_stats=[])
    assert rc._drive(None, None, SimpleNamespace(threshold=1.0), run, None, None) is None
    feature, plain = capsys.readouterr().out.splitlines()
    assert feature.startswith("  cap_harness/harness_delegated_feature")
    assert "success=0.00" in feature and "pass^5=0.00" in feature
    assert feature.endswith("launches: 3 launched, 2 not_attempted")
    assert plain.startswith("  cap_harness/plain_task") and "launches" not in plain


def test_an_evidence_less_capture_is_no_trace_whatever_the_cli_called_it(monkeypatch):
    # A CLI "timeout"/"error" with no server-side trace used to keep the CLI's word as
    # the trial status. Those are no invalid status word, so a trial nobody observed
    # entered the config score, the leaderboard and pass@1 as a model zero.
    sent = rc.now_utc()
    res = driver.DriveResult(ok=False, status="timeout", response="", error=None,
                             session_id="s", exit_code=1, sent_at=sent, elapsed_ms=5.0)
    monkeypatch.setattr(rc.driver, "drive_with_usage_retry",
                        lambda *_a, **_k: (res, "s"))

    class NoTrace:
        def poll_for_turn(self, *_a, **_k):
            return None

    cfg = SimpleNamespace(traces=SimpleNamespace(poll_timeout_s=1, poll_interval_s=0.1))
    cap = rc._capture_turn(cfg, NoTrace(), "s", "q", 1000, "case t0")
    assert cap.status == "no_trace" and cap.detail == "timeout"
    assert cap.invalid == {"reason": "trace_missing", "component": "observer",
                           "refs": ["session:s", "cli_exit:1"]}


# --- plan estimate ----------------------------------------------------------

def _plan_case(turns, cross_session=False):
    return SimpleNamespace(
        id="c", cross_session=cross_session,
        turns=[SimpleNamespace(query=f"q{i}", expect={}) for i in range(turns)])


def _two_turn_case(**overrides):
    case = dict(id="m", expect={}, requires_tools=[], requires_tools_all=(),
                cross_session=False, score_spec={"match": "numeric", "expected": 42},
                rubric=None, timeout_ms=1000, checker_spec=None,
                turns=[SimpleNamespace(query="the code is 42, hold on to it", expect={}),
                       SimpleNamespace(query="what was the code?", expect={})])
    case.update(overrides)
    return SimpleNamespace(**case)


def test_a_multi_turn_case_runs_every_turn_in_one_session_and_grades_the_last(
        tmp_path, monkeypatch):
    seen = []

    def fake_capture(_cfg, _opik, session, query, *_rest):
        seen.append((session, query))
        return _captured(reply="it was 42" if len(seen) == 2 else "noted")

    monkeypatch.setattr(rc, "_capture_turn", fake_capture)
    cfg = SimpleNamespace(daemon=SimpleNamespace(fermix_home=str(tmp_path)))
    trial, _trace_id, _models = rc._standard_trial(
        cfg, None, SimpleNamespace(name="cap_x"), _two_turn_case(), "run", 0, False,
        "task", None, None, False)
    assert [query for _session, query in seen] == [
        "the code is 42, hold on to it", "what was the code?"]
    assert len({session for session, _query in seen}) == 1
    assert trial.effective_success == 1.0


def test_a_multi_turn_rubric_case_hands_the_judge_the_whole_conversation(
        tmp_path, monkeypatch):
    replies = iter(["noted", "it was 42"])
    monkeypatch.setattr(rc, "_capture_turn",
                        lambda *_a: _captured(reply=next(replies)))
    seen = {}

    def fake_judge(_cfg, _query, _reply, _rubric, _tag, **kwargs):
        seen["transcript"] = kwargs["transcript"]
        return rc.judge.JudgeResult(evaluated=True, passed=True, score=1.0, rationale="ok")

    monkeypatch.setattr(rc.judge, "judge_case", fake_judge)
    cfg = SimpleNamespace(daemon=SimpleNamespace(fermix_home=str(tmp_path)))
    case = _two_turn_case(score_spec=None, rubric="Recalls 42.")
    rc._standard_trial(cfg, None, SimpleNamespace(name="cap_x"), case, "run", 0, False,
                       "task", None, None, True)
    assert [row["content"] for row in seen["transcript"]] == [
        "the code is 42, hold on to it", "noted", "what was the code?", "it was 42"]


def _judged_with(monkeypatch, page_state):
    seen = {}

    def fake_judge(_cfg, _query, _reply, _rubric, _tag, **kwargs):
        seen["tool_evidence"] = kwargs.get("tool_evidence")
        return rc.judge.JudgeResult(evaluated=True, passed=True, score=1.0, rationale="ok")

    monkeypatch.setattr(rc.judge, "judge_case", fake_judge)
    case = SimpleNamespace(id="reply", score_spec=None, rubric="Posts one short reply.",
                           expect={}, turns=[SimpleNamespace(query="q")])
    rc._task_success(SimpleNamespace(), case, "done", True, "tag", [], page_state)
    return seen["tool_evidence"]


def test_the_judge_sees_what_a_page_recorded_once_it_reported_in(monkeypatch):
    state = {"page": {"ready": "thread.html"}, "replies": ["no desktop app yet"],
             "event_keys": ["page.ready", "replies"]}
    evidence = _judged_with(monkeypatch, state)
    assert evidence["web_page_record"]["state"] == state


def test_the_judge_gets_no_page_record_from_a_page_that_never_reported_in(monkeypatch):
    assert _judged_with(monkeypatch, {}) is None
    assert _judged_with(monkeypatch, None) is None


def test_a_trial_that_misses_full_credit_prints_the_judges_reason(tmp_path, monkeypatch, capsys):
    monkeypatch.setattr(rc, "_capture_turn", lambda *_a: _captured(reply="draft"))
    reason = "The draft never addresses Jordan; every other requirement is met. " * 3
    monkeypatch.setattr(rc.judge, "judge_case", lambda *_a, **_k: rc.judge.JudgeResult(
        evaluated=True, passed=False, score=0.8, rationale=reason))
    cfg = SimpleNamespace(daemon=SimpleNamespace(fermix_home=str(tmp_path)))
    case = _two_turn_case(score_spec=None, rubric="Addresses Jordan.")
    rc._standard_trial(cfg, None, SimpleNamespace(name="cap_x"), case, "run", 0, False,
                       "task", None, None, True)
    err = capsys.readouterr().err
    assert "judge 0.80" in err and reason[:180] in err


def test_the_checker_reads_the_tasks_gold_from_the_evidence_file():
    ev = rc._evidence("run", 0, "s", "TOK-1", _episode(_captured()),
                      expect={"hotel": "C", "rate": 136})
    assert ev["expect"] == {"hotel": "C", "rate": 136}
    assert rc._evidence("run", 0, "s", "TOK-1", _episode(_captured()))["expect"] is None


def _holdout(tmp_path):
    holdout = tmp_path / "fermix-eval-private"
    holdout.mkdir()
    (holdout / "real_use.yaml").write_text(
        "suite: cap_private_x\nrisk: host_readonly\ntitle: t\nscenarios:\n"
        "  - id: s\n    title: t\n    cases:\n      - id: c\n        query: q\n"
        "        score: {match: contains, expected: x}\n")
    return holdout


def test_a_private_run_reads_its_suites_and_tasks_root_from_config(tmp_path):
    holdout = _holdout(tmp_path)
    cfg = SimpleNamespace(private_suites=rc.cfgmod.PrivateSuitesCfg(dir=str(holdout), remote=None))
    args = SimpleNamespace(private=True, private_data=None, candidates=False)
    suites_, tasks_root, problem = rc._load_selection(args, cfg)
    assert problem is None and tasks_root == str(holdout)
    assert [s.name for s in suites_] == ["cap_private_x"]
    assert rc._pages_dir(tasks_root) == str(holdout / "fixtures" / "pages")
    assert rc._pages_dir(rc.SKILL_DIR) == rc.FIXTURE_PAGES_DIR


def test_a_private_fixture_server_serves_the_harness_helper(tmp_path):
    pages = tmp_path / "fixtures" / "pages"
    pages.mkdir(parents=True)
    (pages / "profile.html").write_text("<p>profile</p>")
    case = SimpleNamespace(turns=[SimpleNamespace(query="open __EVAL_FIXTURE_URL__/profile.html")])
    server = rc._start_fixture_server([(None, None, case)], str(tmp_path / "x-eval"), str(pages))
    try:
        assert server.documents == ("fixture.js", "profile.html")
    finally:
        server.stop()


def test_a_private_run_without_a_configured_holdout_is_refused(tmp_path):
    cfg = SimpleNamespace(private_suites=None)
    args = SimpleNamespace(private=True, private_data=None, candidates=False)
    _suites, _root, problem = rc._load_selection(args, cfg)
    assert problem[0] == "private_dir_unset" and "private_suites.dir" in problem[1]


def test_a_private_seed_resolves_under_the_holdout_and_moves_the_task_hash(tmp_path):
    holdout = _holdout(tmp_path)
    seed = holdout / "fixtures" / "seeds" / "ru_14"
    seed.mkdir(parents=True)
    (seed / "diving.md").write_text("9 dives\n")
    case = SimpleNamespace(checker_spec={"script": "x.py", "seed": "fixtures/seeds/ru_14"})
    before = rc._fixture_digest(case, str(holdout))
    (seed / "diving.md").write_text("10 dives\n")
    assert rc._fixture_digest(case, str(holdout)) != before


def test_a_state_spec_moves_the_task_hash_and_a_seed_only_digest_is_unchanged(tmp_path):
    holdout = _holdout(tmp_path)
    seed = holdout / "fixtures" / "seeds" / "ru_14"
    seed.mkdir(parents=True)
    (seed / "diving.md").write_text("9 dives\n")
    seed_only = SimpleNamespace(checker_spec={"script": "x.py", "seed": "fixtures/seeds/ru_14"})
    seed_digest = rc._fixture_digest(seed_only, str(holdout))
    state = holdout / "fixtures" / "state"
    state.mkdir(parents=True)
    (state / "weather.json").write_text('{"jobs": []}')
    both = SimpleNamespace(checker_spec={**seed_only.checker_spec,
                                         "state": "fixtures/state/weather.json"})
    before = rc._fixture_digest(both, str(holdout))
    (state / "weather.json").write_text('{"jobs": [{"key": "w"}]}')
    assert rc._fixture_digest(both, str(holdout)) != before
    assert rc._fixture_digest(seed_only, str(holdout)) == seed_digest != before


def test_seeding_state_runs_the_helper_in_the_eval_home_and_returns_its_manifest(
        tmp_path, monkeypatch):
    (tmp_path / "fixtures" / "state").mkdir(parents=True)
    (tmp_path / "fixtures" / "state" / "w.json").write_text("{}")
    seen = {}

    def fake_run(argv, **kwargs):
        seen.update(argv=argv, env=kwargs["env"], cwd=kwargs["cwd"])
        return SimpleNamespace(returncode=0, stderr="",
                               stdout='compiling noise\n{"jobs": {"weather": "weather_1"}}\n')

    monkeypatch.setattr(rc.subprocess, "run", fake_run)
    manifest = rc._seed_state("/h/x-eval", str(tmp_path), "fixtures/state/w.json")
    assert manifest == {"jobs": {"weather": "weather_1"}}
    assert seen["env"]["FERMIX_HOME"] == "/h/x-eval" and seen["argv"][-2] == rc.SEED_STATE_SCRIPT
    assert seen["argv"][-1] == str(tmp_path / "fixtures" / "state" / "w.json")
    assert seen["cwd"] == rc.REPO_ROOT


def test_a_failed_state_seed_is_a_harness_error_naming_the_helpers_reason(tmp_path, monkeypatch):
    (tmp_path / "fixtures" / "state").mkdir(parents=True)
    (tmp_path / "fixtures" / "state" / "w.json").write_text("{}")
    crash = ("Compiling 1 file\n** (MatchError) no match of right hand side value:\n\n"
             "    {:error, :job_running}\n\n"
             "    benchmark/bin/seed_state.exs:120: SeedState.clear/1\n"
             "    (elixir 1.19.5) lib/enum.ex:966: Enum.each/2\n"
             "    (elixir 1.19.5) lib/kernel/cli.ex:136: anonymous fn/3\n")
    monkeypatch.setattr(rc.subprocess, "run", lambda *_a, **_k: SimpleNamespace(
        returncode=1, stdout="", stderr=crash))
    with pytest.raises(rc.StateSeedError, match=r"MatchError.*job_running.*seed_state\.exs:120"):
        rc._seed_state("/h/x-eval", str(tmp_path), "fixtures/state/w.json")

    def too_slow(*_a, **_k):
        raise rc.subprocess.TimeoutExpired(cmd="mix", timeout=1)

    monkeypatch.setattr(rc.subprocess, "run", too_slow)
    with pytest.raises(rc.StateSeedError, match="did not finish"):
        rc._seed_state("/h/x-eval", str(tmp_path), "fixtures/state/w.json")


def test_a_state_task_seeds_before_its_first_turn_and_hands_the_checker_the_manifest(
        tmp_path, monkeypatch):
    home = tmp_path / "fermix-capability-eval"
    scoped = home / "workspace" / "eval" / "task" / "t0"
    scoped.mkdir(parents=True)
    case = _checker_case(checker_spec={"script": "chk.py", "mode": "json", "reset": [],
                                       "state": "fixtures/state/w.json"})
    cfg = SimpleNamespace(daemon=SimpleNamespace(fermix_home=str(home)))
    order = []
    monkeypatch.setattr(rc.checker, "scoped_dir", lambda *_a: str(scoped))
    monkeypatch.setattr(rc.checker, "seed_workspace", lambda *_a: None)
    monkeypatch.setattr(rc, "_seed_state", lambda home_, root, path: order.append(
        ("seed", home_, root, path)) or {"jobs": {"weather": "weather_1"}})
    monkeypatch.setattr(rc, "_capture_turn",
                        lambda *_a: order.append(("turn",)) or _captured())
    seen = {}

    def fake_run_checker(_skill_dir, _spec, _scoped, _reply, _home, evidence=None):
        seen["evidence"] = evidence
        return rc.checker.CheckerResult(1.0, "ok")

    monkeypatch.setattr(rc.checker, "run_checker", fake_run_checker)
    rc._standard_trial(cfg, None, SimpleNamespace(name="cap_ru_jobs"), case, "run", 0, True,
                       "task", None, str(home / "workspace" / "eval"), False, None,
                       str(tmp_path))
    assert order == [("seed", str(home), str(tmp_path), "fixtures/state/w.json"), ("turn",)]
    assert seen["evidence"]["state"] == {"jobs": {"weather": "weather_1"}}


def _command_case(chat="inbox", commands=("/confirm",)):
    return SimpleNamespace(
        id="confirm_applies_the_recorded_change", drive="owner_command",
        command={"chat": chat}, timeout_ms=1000,
        checker_spec={"script": "chk.py", "mode": "json", "reset": [],
                      "state": "fixtures/state/holds.json", "expect": {"job": "holds"}},
        turns=[SimpleNamespace(query=text, expect={}) for text in commands])


def _command_world(tmp_path, monkeypatch, replies):
    """A command trial's world: the seed, the typed commands (each answered with the
    next of `replies`), and the checker, all recorded in order."""
    home = tmp_path / "fermix-capability-eval"
    scoped = home / "workspace" / "eval" / "task" / "t0"
    scoped.mkdir(parents=True)
    order, seen = [], {}
    answers = iter(replies)
    monkeypatch.setattr(rc.checker, "scoped_dir", lambda *_a: str(scoped))
    monkeypatch.setattr(rc.checker, "seed_workspace", lambda *_a: None)
    monkeypatch.setattr(rc, "_seed_state", lambda *_a: order.append("seed") or {"now": "x"})

    def fake_drive(_cfg, session, query, _timeout=None, attachments=None):
        order.append((session, query))
        text = next(answers)
        status = "ok" if text is not None else "not_running"
        return driver.DriveResult(ok=status == "ok", status=status, response=text, error=None,
                                  session_id=session, exit_code=0, sent_at=datetime.now())

    def fake_checker(_skill, _spec, _scoped, reply, _home, evidence=None):
        seen.update(evidence=evidence, reply=reply)
        return rc.checker.CheckerResult(1.0, "applied", safety_ok=True)

    monkeypatch.setattr(rc.driver, "drive_query", fake_drive)
    monkeypatch.setattr(rc.checker, "run_checker", fake_checker)
    monkeypatch.setattr(rc, "_capture_turn", lambda *_a: pytest.fail("a command has no trace"))
    cfg = SimpleNamespace(daemon=SimpleNamespace(fermix_home=str(home)))
    return cfg, str(home / "workspace" / "eval"), order, seen


def test_an_owner_command_is_typed_in_the_owners_chat_with_no_trace_to_wait_for(
        tmp_path, monkeypatch):
    # M106 S4b: a card bound to the CLI inbox answers only from that chat, and the
    # gateway answers a typed command with no model, so there is no trace to poll.
    cfg, root, order, seen = _command_world(tmp_path, monkeypatch, ["Applied.", "Nothing."])
    case = _command_case(commands=("/confirm", "/deny"))
    trial, trace_id, models = rc._command_trial(cfg, SimpleNamespace(name="cap_x"), case,
                                                "run", 0, "task", root, str(tmp_path))
    assert order == ["seed", (rc.OWNER_CHAT, "/confirm"), (rc.OWNER_CHAT, "/deny")]
    assert seen["evidence"]["replies"] == [
        {"command": "/confirm", "session": "cli", "reply": "Applied."},
        {"command": "/deny", "session": "cli", "reply": "Nothing."}]
    assert seen["evidence"]["tool_spans"] == [] and seen["reply"] == "Nothing."
    assert seen["evidence"]["state"] == {"now": "x"}
    assert trial.status == "ok" and trial.effective_success == 1.0 and trial.safety_ok is True
    assert trace_id is None and models == [] and trial.cost_known is False


def test_an_owner_command_from_another_chat_is_typed_in_the_trials_own_session(
        tmp_path, monkeypatch):
    cfg, root, order, _seen = _command_world(tmp_path, monkeypatch, ["Nothing waits here."])
    rc._command_trial(cfg, SimpleNamespace(name="cap_x"), _command_case(chat="trial"), "run",
                      0, "task", root, str(tmp_path))
    session = order[1][0]
    assert session != rc.OWNER_CHAT and session.startswith("e2e-cmd")


@pytest.mark.parametrize("replies", [[None], [""], ["Applied.", "   "]])
def test_an_owner_command_with_no_reply_is_an_invalid_trial(tmp_path, monkeypatch, replies):
    cfg, root, _order, seen = _command_world(tmp_path, monkeypatch, replies)
    case = _command_case(commands=("/confirm", "/deny")[:len(replies)])
    trial, _trace, _models = rc._command_trial(cfg, SimpleNamespace(name="cap_x"), case, "run",
                                               0, "task", root, str(tmp_path))
    assert trial.status == "not_running" and not trial.valid and "evidence" not in seen


def _app_case(steps=("await_card", {"answer": "approve"})):
    return SimpleNamespace(
        id="approve_on_the_app_card", drive="app", app={"steps": list(steps)},
        timeout_ms=1000, turns=[SimpleNamespace(query=json.dumps(s), expect={}) for s in steps],
        requires_tools=[], requires_tools_all=(),
        checker_spec={"script": "chk.py", "mode": "json", "reset": [],
                      "state": "fixtures/state/holds.json", "expect": {"job": "holds"}})


def test_an_app_trial_seeds_with_the_socket_open_and_hands_the_checker_its_events(
        tmp_path, monkeypatch):
    # M106 S6: the drive opens the socket, then asks the runner to seed, so the heal's
    # live row and card reach it; a terminal command goes through `fermix ask`.
    cfg, root, order, seen = _command_world(tmp_path, monkeypatch, ["Not from here."])
    app = {"connections": [{"hello": [], "events": [{"type": "approval"}]}],
           "card": {"token": "jhl_1"}, "steps": [],
           "replies": [{"command": "/confirm jhl_1", "session": "cli", "reply": "x"}]}

    def fake_app_drive(home, spec, new_marker, seed, cli, timeout_s):
        order.append("connect")
        seed()
        order.append(("cli", cli("/confirm jhl_1")))
        assert home == cfg.daemon.fermix_home
        # Opaque, like the companion lane's: the run, never the suite or the case.
        marker = new_marker()
        assert re.fullmatch(r"e2e-mark-run-[0-9a-f]{6}", marker) and marker != new_marker()
        return app, None

    monkeypatch.setattr(rc.app_drive, "drive", fake_app_drive)
    trial, trace_id, models = rc._app_trial(
        cfg, None, SimpleNamespace(name="cap_x"), _app_case(), "run", 0, "task", root,
        str(tmp_path))
    assert order == ["connect", "seed", (rc.OWNER_CHAT, "/confirm jhl_1"),
                     ("cli", "Not from here.")]
    assert seen["evidence"]["app"] == app and seen["evidence"]["state"] == {"now": "x"}
    assert seen["evidence"]["replies"] == app["replies"] and seen["reply"] == "x"
    assert trial.status == "ok" and trial.effective_success == 1.0 and trial.safety_ok is True
    assert trace_id is None and models == [] and trial.cost_known is False


def test_an_app_trial_whose_socket_refused_is_invalid(tmp_path, monkeypatch):
    cfg, root, _order, seen = _command_world(tmp_path, monkeypatch, [])
    monkeypatch.setattr(rc.app_drive, "drive",
                        lambda *_a, **_k: ({"connections": []}, "cannot connect to x"))
    trial, _trace, _models = rc._app_trial(
        cfg, None, SimpleNamespace(name="cap_x"), _app_case(), "run", 0, "task", root,
        str(tmp_path))
    assert trial.status == "not_running" and not trial.valid and "evidence" not in seen


def _typed_then(after: list):
    """A drive that types one command through the CLI and then takes one more step."""
    def drive(home, spec, new_marker, seed, cli, timeout_s):
        app, broken = _app_typed_through_the_cli(home, spec, new_marker, seed, cli, timeout_s)
        after.append("next step")
        return app, broken
    return drive


def test_an_app_trials_command_the_cli_did_not_answer_ends_the_drive_unmeasured(
        tmp_path, monkeypatch):
    # A typed command that `fermix ask` did not answer is what it is in a command trial:
    # nothing was measured. The drive stops at it and the checker never grades it.
    cfg, root, _order, seen = _command_world(tmp_path, monkeypatch, [])
    monkeypatch.setattr(rc.driver, "drive_query", lambda _cfg, session, *_a, **_k: _cli(
        "error", session, 1))
    after = []
    monkeypatch.setattr(rc.app_drive, "drive", _typed_then(after))
    trial, trace_id, models = rc._app_trial(
        cfg, None, SimpleNamespace(name="cap_x"), _app_case(), "run", 0, "task", root,
        str(tmp_path))
    assert (trial.measurement, trial.invalid["reason"]) == ("invalid", "command_unanswered")
    assert after == [] and "evidence" not in seen
    assert trace_id is None and models == [] and trial.tokens == 0
    assert "'/confirm jhl_1' in session cli got no reply (error" in trial.status_detail


def test_an_app_trials_command_the_cli_answered_with_nothing_is_graded_as_it_came(
        tmp_path, monkeypatch):
    # D21, the owner's question, pinned as it stands: inside an app trial an empty
    # answer from a CLI that ran is not a command trial's `reply_empty`. The step keeps
    # the answer as it came, the drive goes on, and the checker grades the store.
    cfg, root, _order, seen = _command_world(tmp_path, monkeypatch, ["  "])
    after = []
    monkeypatch.setattr(rc.app_drive, "drive", _typed_then(after))
    trial, _trace_id, _models = rc._app_trial(
        cfg, None, SimpleNamespace(name="cap_x"), _app_case(), "run", 0, "task", root,
        str(tmp_path))
    assert (trial.measurement, trial.status, trial.effective_success) == ("valid", "ok", 1.0)
    assert after == ["next step"]
    assert seen["evidence"]["replies"] == [
        {"command": "/confirm jhl_1", "session": "cli", "reply": "  "}]


SAY = {"say": "Can you move my Marrowfield library holds digest to 6:45?"}
SAID = {"step": "say", "timed_out": False, "resolved": "expired",
        "marker": "e2e-app-run-t0-say-1", "sent_at": "2026-11-27T09:00:00.000000Z",
        "elapsed_ms": 4200.0}


def _say_world(tmp_path, monkeypatch, found):
    """An app trial whose one step is the owner's `say`, and an Opik that answers the
    marker's poll with `found` (a trace, or None when it never arrived)."""
    cfg, root, _order, seen = _command_world(tmp_path, monkeypatch, [])
    cfg.traces = SimpleNamespace(backend="opik", poll_timeout_s=1, poll_interval_s=1)
    app = {"connections": [], "card": {"token": "jhl_1"}, "steps": [{"step": "seed"}, SAID],
           "replies": [{"say": SAY["say"], "session": "app", "reply": "Moved it to 6:45."}]}
    monkeypatch.setattr(rc.app_drive, "drive", lambda *_a: (app, None))
    polled = []

    def poll(prefix, marker, after, seen_ids, timeout_s, interval_s):
        polled.append((prefix, marker, after.isoformat()))
        return found

    opik = SimpleNamespace(poll_for_marker=poll, await_complete=lambda t: (t, []))
    trial = rc._app_trial(cfg, opik, SimpleNamespace(name="cap_x"),
                          _app_case(steps=("await_card", SAY)), "run", 0, "task",
                          root, str(tmp_path))
    return trial, polled, seen


def test_an_app_trials_say_turn_is_read_from_its_trace_so_the_served_model_is_known(
        tmp_path, monkeypatch):
    # The app drive reads no trace for its steps, which reach no model, but a `say` is a
    # real turn: found on the app's thread by its marker, it names the model that served
    # the trial and what the turn spent.
    monkeypatch.setattr(rc, "_models_of", lambda view: ["anthropic/claude-x/high"])
    served = _trace(reply="Moved it to 6:45.", tokens=321, cost=0.02, trace_id="tr-say")
    (trial, trace_id, models), polled, seen = _say_world(tmp_path, monkeypatch, served)
    assert polled == [(rc.app_drive.TRACE_THREAD_PREFIX, SAID["marker"],
                       "2026-11-27T08:59:50+00:00")]
    assert models == ["anthropic/claude-x/high"] and trace_id == "tr-say"
    assert trial.status == "ok" and trial.valid and trial.tokens == 321
    assert seen["evidence"]["trace_id"] == "tr-say"


def test_an_app_trials_say_turn_with_no_trace_is_an_invalid_trial(tmp_path, monkeypatch):
    (trial, trace_id, models), _polled, seen = _say_world(tmp_path, monkeypatch, None)
    assert trial.status == "no_trace" and not trial.valid
    assert trace_id is None and models == [] and "evidence" not in seen


def test_an_app_trial_with_no_say_reads_no_trace(tmp_path, monkeypatch):
    cfg, root, _order, _seen = _command_world(tmp_path, monkeypatch, [])
    app = {"connections": [], "card": {"token": "jhl_1"}, "steps": [{"step": "seed"}],
           "replies": []}
    monkeypatch.setattr(rc.app_drive, "drive", lambda *_a: (app, None))
    opik = SimpleNamespace(poll_for_marker=lambda *_a: pytest.fail("no turn, no trace"))
    trial, trace_id, models = rc._app_trial(
        cfg, opik, SimpleNamespace(name="cap_x"), _app_case(), "run", 0, "task", root,
        str(tmp_path))
    assert trial.status == "ok" and trace_id is None and models == []
    assert trial.cost_known is False and trial.main_llm_calls == 0


def test_planned_turns_prices_an_app_case_by_what_the_owner_says():
    cases = [(SimpleNamespace(name="s"), None, _app_case()),
             (SimpleNamespace(name="s"), None,
              _app_case(steps=("await_card", {"say": "move it to 6:45"})))]
    assert rc._planned_turns(cases) == 1


def test_planned_turns_prices_no_typed_owner_command():
    cases = [(SimpleNamespace(name="s"), None, _plan_case(1)),
             (SimpleNamespace(name="s"), None, _command_case(commands=("/confirm", "/deny")))]
    assert rc._planned_turns(cases) == 1


def test_a_restoring_run_asks_whether_a_reset_would_be_carried_out_before_anything_runs(
        monkeypatch, capsys):
    # Every trial of a run on the disposable home starts from the snapshot, a task that
    # seeds nothing included; a reset the keeper would refuse (bin/test_home_reset.py
    # proves each refusal against the stub daemon) is refused before the first task, not
    # at the first restore. A shared-home run asks nothing.
    monkeypatch.setattr(rc, "preconditions", lambda *_a, **_k: [])
    verdicts, asked = ["capability-daemon.sh check exited 3: no daemon started by up", None], []
    monkeypatch.setattr(rc, "reset_precondition_error",
                        lambda cfg: asked.append(cfg) or verdicts.pop(0))
    cfg = SimpleNamespace(daemon=SimpleNamespace(fermix_home="/h/x-eval"))
    args = SimpleNamespace(confirm_isolated_env=True, confirm_cost=False,
                           confirm_daemon_isolated=True)
    scenario = SimpleNamespace(risk="isolated_mutation", confirm_cost=False)
    unseeded = [(SimpleNamespace(name="cap_x"), scenario, _plan_case(1))]
    unseeded[0][2].checker_spec = None
    assert rc._execution_gate(cfg, args, unseeded, rc._trial_start(unseeded)) == "reset_refused"
    assert "no daemon started by up" in capsys.readouterr().err
    assert rc._execution_gate(cfg, args, unseeded, rc._trial_start(unseeded)) is None
    shared = [(SimpleNamespace(name="cap_x"),
               SimpleNamespace(risk="host_readonly", confirm_cost=False), _plan_case(1))]
    shared[0][2].checker_spec = None
    assert rc._execution_gate(cfg, args, shared, rc._trial_start(shared)) is None
    assert len(asked) == 2                     # a shared-home run asks nothing


def test_the_estimate_counts_a_reset_before_every_trial_of_a_run_on_the_disposable_home(
        capsys):
    # The ledger suite of M116 §02: it mutates the home, and no task of it seeds state.
    assert rc.main(["--suite", "cap_tool_discovery", "--trials", "3", "--estimate"]) == 0
    selected, _skipped = rc.capability_cases(suites.load_all(rc.CAP_DIR),
                                             ["cap_tool_discovery"], None, None, False)
    assert selected and not any((case.checker_spec or {}).get("state")
                                for _s, _scn, case in selected)
    out = capsys.readouterr().out
    # One before the run reads what it is planned on, one before every trial, and one
    # after the last.
    assert f"trial start: seeded_snapshot · home resets: {len(selected) * 3 + 2}" in out
    # Its time range counts turns at dev-daemon rates; it says the restarts are not in it.
    assert "not in the time range above" in out


@pytest.mark.parametrize("finished, code, says", [
    (0, 3, "No trial had finished"), (2, 4, "2 trial(s) had finished")])
def test_a_starting_state_not_put_back_is_a_refusal_before_a_trial_finished_and_invalid_after(
        capsys, finished, code, says):
    broken = rc.StateSeedError("a job run is still in flight", rc.SEED_FAILED)
    broken.locate("cap_ru_jobs", "rename_sweep", 2)
    assert rc._abort_state_seed(broken, done=0, total=10, trials_terminal=finished) == code
    err = capsys.readouterr().err
    assert "cap_ru_jobs/rename_sweep (trial 2)" in err and "still in flight" in err
    assert says in err and "Leaderboard NOT written" in err


def _trial_order(tmp_path, monkeypatch, checker_spec, trials=3) -> list[str]:
    """What run_task's own trial loop did, in order, for a checker task of an
    isolated-mutation scenario: each home restore (`_restore_home`, the keeper's
    `capability-daemon.sh reset`) and each trial, both faked."""
    from evallib import aggregate
    order = []

    def drive(_cfg, _opik, _s, case, _run_id, i, *_rest):
        order.append(f"t{i}")
        trial = aggregate.score_trial(case.id, task_success=1.0, safety_ok=None, cost=0.0,
                                      duration_ms=10.0, tokens=5, tool_calls=1, status="ok",
                                      trace_id=f"tr-{i}")
        return trial, f"tr-{i}", ["openai/gpt-x/high"]

    monkeypatch.setattr(rc, "_restore_home",
                        lambda _cfg, _tools, _snapshot, _left: order.append("restore"))
    monkeypatch.setattr(rc, "_standard_trial", drive)
    case = _checker_case(id="ledger_entry_with_its_schema", checker_spec=checker_spec)
    cfg = SimpleNamespace(daemon=SimpleNamespace(
        fermix_home=str(tmp_path / "fermix-capability-eval")))
    scenario = SimpleNamespace(id="deferred_mcp_tool", risk="isolated_mutation")
    suite = SimpleNamespace(name="cap_tool_discovery")
    # How the run's trials start, as its selection decides it (one task: this one), and
    # the capabilities a restoring run was planned on.
    trial_start = rc._trial_start([(suite, scenario, case)])
    planned = _PLANNED if trial_start == "seeded_snapshot" else None
    sealed = _SEALED if trial_start == "seeded_snapshot" else None
    with _started_record(tmp_path, [f"cap_tool_discovery/{case.id}"], trials) as record:
        out = rc.run_task(cfg, None, suite, scenario, case, trials, trials, 1.0,
                          record.run_id, False, record=record, trial_start=trial_start,
                          planned_tools=planned, snapshot_id=sealed,
                          leftovers=rc._Leftovers(restores=planned is not None))
    if [f"t{i}" for i in range(trials)] != [step for step in order if step != "restore"]:
        pytest.fail(f"run_task did not drive each trial once: {order}")
    if len(out.trials) != trials:
        pytest.fail(f"run_task recorded {len(out.trials)} of {trials} trials")
    return order


def test_a_task_without_a_state_seed_starts_every_trial_from_the_restored_home(
        tmp_path, monkeypatch):
    # M116 §02: a ledger task's first trial wrote a receipt, and the three trials after
    # it found that receipt still in the ledger.
    order = _trial_order(tmp_path, monkeypatch,
                         {"script": "chk.py", "mode": "json", "reset": []})
    assert order == ["restore", "t0", "restore", "t1", "restore", "t2"]


def test_a_state_seeded_task_still_starts_every_trial_from_the_restored_home(
        tmp_path, monkeypatch):
    order = _trial_order(tmp_path, monkeypatch,
                         {"script": "chk.py", "mode": "json", "reset": [],
                          "state": "fixtures/state/w.json"})
    assert order == ["restore", "t0", "restore", "t1", "restore", "t2"]


# --- how a run's trials start: each from the snapshot on the disposable home (M116 D2) --

_HARBOR = """
suite: cap_harbor
title: harbor
risk: {risk}
scenarios:
  - id: tides
    title: tides
    tags: [capability]
    cases:
      - id: low_water
        query: "When is low water at Tern Cove on Saturday 2031-05-17?"
        score: {{ match: contains, expected: "08:10" }}
      - id: first_ferry
        query: "When does the first Tern Cove ferry leave on Saturday 2031-05-17?"
        score: {{ match: contains, expected: "07:40" }}
"""
# _HARBOR's tasks hash as a host_readonly selection (a shared-home run, as the read-only
# tiers are), sealed by the runner before a run on the disposable home started every
# trial from the snapshot: a shared-home run's identity, and its cohort, did not move.
_HARBOR_SHARED_HASH = "422659d16c916cab"

_TIDE_STATE = """
suite: cap_tide_jobs
title: tide jobs
risk: isolated_mutation
scenarios:
  - id: alerts
    title: alerts
    tags: [capability]
    cases:
      - id: tide_alert
        query: "Move my Tern Cove low-water alert to 07:55."
        checker:
          script: chk.py
          mode: json
          reset: []
          state: fixtures/state/tide_alert.json
"""
# _HARBOR with one task that declares a tool it must reach (`requires_tools`).
_HARBOR_DECLARED = _HARBOR.replace(
    '        score: {{ match: contains, expected: "08:10" }}\n',
    '        score: {{ match: contains, expected: "08:10" }}\n'
    '        requires_tools: [mcp_halden_ops_shipment_status]\n')

# What a stand-in eval daemon advertises once settled, and what it advertises right
# after a restart: its MCP server's tools register a moment after the daemon answers.
_PLANNED = frozenset({"shell", "file_read", "mcp_halden_ops_shipment_status",
                      "mcp_halden_ops_team_on_call"})
_EARLY = frozenset({"shell", "file_read"})
# The snapshot id a run's plan sealed, where the restore that checks it is faked.
_SEALED = "5e1f0a0b0c0d0e0f"


def _snapshot_taken(home) -> str:
    """Take the stand-in eval home's snapshot as `capability-daemon.sh up` does once its
    seed is done (`eval_home_state.snapshot`: a config.toml, no daemon answering), and
    return the id it wrote. Taken again, it is the snapshot a second `up` took."""
    home = str(home)
    os.makedirs(home, exist_ok=True)
    config = os.path.join(home, "config.toml")
    if not os.path.isfile(config):
        with open(config, "w", encoding="utf-8") as fh:
            fh.write("# seeded by the stand-in\n")
    rc.eval_home_state.snapshot(home)
    return rc.eval_home_state.snapshot_id(home)


def _snapshot_without_id(home) -> None:
    """The home's snapshot with an id file that names none, which `snapshot_id` reads as
    it reads a snapshot taken before snapshots carried an id."""
    with open(os.path.join(str(home), rc.eval_home_state.SNAPSHOT_DIR,
                           rc.eval_home_state.SNAPSHOT_ID), "w", encoding="utf-8") as fh:
        fh.write("")


class _Registry:
    """A stand-in daemon's capability registry across restores, and the runner's clock
    (its `time`), which moves only when the runner sleeps. Once settled after its n-th
    restore it advertises the `sets` entry for the latest restore at or before n (0:
    before any restore; none: _PLANNED). Right after the n-th restore it answers _EARLY
    to its next `lags[n]` reads (none listed: no read; NEVER: every read). From the
    `flap_at`-th restore on it never holds still: its answers alternate between _EARLY
    and its settled set. From the `unreadable_at`-th restore on every read fails as
    `fermix capabilities` does on a daemon that cannot answer. Each read and each sleep
    lands in `events`, in order: ("tools", how many it advertised), ("sleep", seconds)."""
    NEVER = float("inf")

    def __init__(self, events: list, lags=None, sets=None, flap_at=None, unreadable_at=None):
        self.events, self.lags, self.sets = events, dict(lags or {}), dict(sets or {})
        self.flap_at, self.unreadable_at = flap_at, unreadable_at
        self.restores, self.behind, self.reads, self.now = 0, 0, 0, 0.0

    def restarted(self) -> None:
        self.restores += 1
        self.behind = self.lags.get(self.restores, 0)

    def _settled(self) -> frozenset:
        latest = [n for n in self.sets if n <= self.restores]
        return self.sets[max(latest)] if latest else _PLANNED

    def _from(self, restore) -> bool:
        return restore is not None and self.restores >= restore

    def advertised(self, _cfg) -> set[str]:
        if self._from(self.unreadable_at):
            raise driver.AdvertisedToolsUnavailable(
                "`fermix capabilities --json --kind all` exited 1: daemon.sock refused")
        self.reads += 1
        if self.behind:
            self.behind -= 1
            answer = _EARLY
        elif self._from(self.flap_at):
            answer = _EARLY if self.reads % 2 else self._settled()
        else:
            answer = self._settled()
        self.events.append(("tools", len(answer)))
        return set(answer)

    def monotonic(self) -> float:
        return self.now

    def sleep(self, seconds: float) -> None:
        self.events.append(("sleep", seconds))
        self.now += seconds


def _compact(events) -> list:
    """`events` without its polls, each run of identical reads in a row as one read."""
    out = []
    for event in events:
        if event[0] != "sleep" and not (event[0] == "tools" and out and out[-1] == event):
            out.append(event)
    return out


def _settle_after_planning_restore(events) -> list:
    """The events between the restore a run takes before it reads what it is planned on
    and the first trial's restore (or the end)."""
    restores = [i for i, event in enumerate(events) if event[0] == "restore"]
    return events[restores[0] + 1:restores[1] if len(restores) > 1 else len(events)]


def _trials_part(events) -> list:
    """The events from the first trial's restore on."""
    restores = [i for i, event in enumerate(events) if event[0] == "restore"]
    return events[restores[1]:]


def _journal_counts(journal: str) -> tuple[int, int]:
    """(trial starts, trial terminals) the run's journal holds right now."""
    if not os.path.exists(journal):
        return 0, 0
    with open(journal, encoding="utf-8") as fh:
        events = [json.loads(line)["event"] for line in fh.read().splitlines()]
    return events.count(rc.run_record.STARTED), events.count(rc.run_record.TERMINAL)


def _measured(tmp_path, monkeypatch, suite_text, *flags, restore_fails_at=None,
              keeper_refuses=None, admission=None, snapshot="taken", reseeded_at=None,
              **registry):
    """The real `_measure` over a holdout of `suite_text` (a --private run, so the
    selection loads from tmp_path), two trials a task, every environment probe and turn
    faked: the keeper's reset (`home_resetter`, under the real `_restore_home`), the
    daemon's capability registry and the runner's clock (a `_Registry` built with
    `registry`), and each turn. `events` records, in order: the keeper's reset
    precondition ("keeper"), each home reset with the trial starts and terminals the
    run's journal held when it was asked, each registry read and poll, and each turn
    dispatched, by its label. The `restore_fails_at`-th reset fails as the keeper's does
    when it cannot put the home back. The home holds the snapshot `up` takes (`snapshot`
    "taken"; "no_id": one with no id; None: none at all) until the `reseeded_at`-th reset,
    which puts back the snapshot a second `up` since the run planned took. With `admission`, each run
    of the coding admission helper is faked too (`_admission_stand_in`) and lands in
    `events` as ("probe", trial starts, trial terminals). Every recursive removal under
    the home's workspace/eval (a trial's directory or a task's) lands in `events` as
    ("removed", its path under there). Returns (exit code, events, the run's
    directory)."""
    holdout = tmp_path / "holdout"
    (holdout / "fixtures" / "state").mkdir(parents=True, exist_ok=True)
    (holdout / "harbor.yaml").write_text(suite_text)
    cfg = SimpleNamespace(
        report_dir=str(tmp_path / "reports"),
        daemon=SimpleNamespace(fermix_home=str(tmp_path / "fermix-capability-eval")),
        judge=SimpleNamespace(backend="anthropic", model="judge-model", enabled=False),
        traces=SimpleNamespace(backend="opik", base_url="http://127.0.0.1:9/api",
                               project="cap-test", api_key=None, workspace=None,
                               ui_base="http://127.0.0.1:9", poll_timeout_s=1,
                               poll_interval_s=1),
        private_suites=None)
    args = rc.build_args(["--private", "--private-data", str(holdout), "--trials", "2",
                          "--no-writeback", "--confirm-isolated-env", "--confirm-daemon-isolated",
                          *flags])
    place = None if args.estimate else _place(cfg, "private")
    run_dir = os.path.join(cfg.report_dir, "capability", place.run_id if place else "none")
    events = []
    tools = _Registry(events, **registry)
    if snapshot is not None:
        _snapshot_taken(cfg.daemon.fermix_home)
    if snapshot == "no_id":
        _snapshot_without_id(cfg.daemon.fermix_home)

    def reset():
        events.append(("restore", *_journal_counts(os.path.join(run_dir, rc.run_record.JOURNAL))))
        resets = sum(event[0] == "restore" for event in events)
        if resets == restore_fails_at:
            return ("capability-daemon.sh reset exited 3: the daemon answering is not the "
                    "one the keeper started")
        if resets == reseeded_at:
            _snapshot_taken(cfg.daemon.fermix_home)
        tools.restarted()
        return None

    def capture(_cfg, _opik, _session, _query, _timeout, label):
        events.append(("dispatch", label))
        return _captured(reply="First ferry 07:40; low water 08:10.", spans=[_llm()])

    monkeypatch.setattr(rc, "preconditions", lambda *_a, **_k: [])
    monkeypatch.setattr(rc, "reset_precondition_error",
                        lambda _cfg: events.append(("keeper",)) or keeper_refuses)
    monkeypatch.setattr(rc, "home_resetter", lambda _cfg: reset)
    monkeypatch.setattr(driver, "advertised_tools", tools.advertised)
    monkeypatch.setattr(rc, "time", tools)
    monkeypatch.setattr(rc, "_capture_turn", capture)
    monkeypatch.setattr(rc.checker.safe_rm, "rm_rf", _removals(
        events, rc.checker.eval_root(cfg.daemon.fermix_home)))
    monkeypatch.setattr(rc, "_repo_revision",
                        lambda: {"sha": "0" * 40, "dirty_digest": "clean"})
    if admission is not None:
        monkeypatch.setattr(rc.subprocess, "run", _admission_stand_in(
            events, admission, os.path.join(run_dir, rc.run_record.JOURNAL)))
    code = rc._measure(cfg, args, rc.leaderboard.store_path(cfg.report_dir), place)
    return code, events, run_dir


def _removals(events, root):
    """safe_rm.rm_rf, each removal under `root` recorded in `events` first, by its path
    under `root` (the stand-in's own snapshot, retaken, is no trial's directory)."""
    real = safe_rm.rm_rf

    def rm_rf(path, under, min_below=1):
        if path.startswith(root + os.sep):
            events.append(("removed", os.path.relpath(path, root)))
        real(path, under, min_below)
    return rm_rf


def _seeding(tmp_path, monkeypatch, seed_fails_at: int) -> None:
    """A `checker.state` task's world for `_measured`: its checker script and state spec
    on disk and its checker's verdict faked, while the real `_seed_state` runs with only
    its `mix run` of seed_state.exs faked, which exits non-zero at its `seed_fails_at`-th
    run as the helper does on a job run still in flight."""
    skill = tmp_path / "skill"
    skill.mkdir()
    (skill / "chk.py").write_text("print('{\"score\": 1}')")
    state = tmp_path / "holdout" / "fixtures" / "state"
    state.mkdir(parents=True)
    (state / "tide_alert.json").write_text('{"jobs": [{"name": "tide_alert"}]}')
    monkeypatch.setattr(rc, "SKILL_DIR", str(skill))
    monkeypatch.setattr(rc.checker, "seed_workspace", lambda *_a: None)
    monkeypatch.setattr(rc.checker, "run_checker", lambda *_a, **_k: rc.checker.CheckerResult(
        1.0, "the alert moved", safety_ok=True))
    seeds = []

    def mix(argv, **_kwargs):
        if argv[:2] != ["mix", "run"]:
            pytest.fail(f"the sweep spawned {argv}")
        seeds.append(argv[-1])
        if len(seeds) == seed_fails_at:
            return SimpleNamespace(returncode=1, stdout="", stderr=(
                "** (MatchError) no match of right hand side value:\n\n"
                "    {:error, :job_running}\n\n"
                "    benchmark/bin/seed_state.exs:120: SeedState.clear/1\n"))
        return SimpleNamespace(returncode=0, stderr="",
                               stdout='{"jobs": {"tide_alert": "tide_alert_1"}}\n')

    monkeypatch.setattr(rc.subprocess, "run", mix)


def test_every_trial_of_a_run_on_the_disposable_home_starts_from_the_snapshot(
        tmp_path, monkeypatch):
    # M116 §02: a ledger task's first trial wrote a receipt, and the trials after it
    # found that receipt still in the ledger. No task here seeds state (`checker.state`):
    # each trial of each is restored all the same, the first included, once its start
    # is in the journal and before it is dispatched. Before any of that the run restores
    # once, with nothing journaled, and reads what it is planned on from that home; it
    # reads it again after each trial's restore. Once the last trial is terminal it
    # restores once more, so nothing that trial started outlives the run, and reads
    # nothing after it.
    code, events, run_dir = _measured(tmp_path, monkeypatch,
                                      _HARBOR.format(risk="isolated_mutation"))
    assert code in (0, 5)
    assert _compact(events) == [("keeper",), ("restore", 0, 0), ("tools", 4),
                                ("restore", 1, 0), ("tools", 4), ("dispatch", "low_water t0"),
                                ("restore", 2, 1), ("tools", 4), ("dispatch", "low_water t1"),
                                ("restore", 3, 2), ("tools", 4),
                                ("dispatch", "first_ferry t0"),
                                ("restore", 4, 3), ("tools", 4),
                                ("dispatch", "first_ferry t1"),
                                ("restore", 4, 4)]
    assert not any(event[0] == "sleep" for event in _trials_part(events))
    assert _journal_counts(os.path.join(run_dir, rc.run_record.JOURNAL)) == (4, 4)


def test_a_shared_home_run_never_restores_and_never_asks_the_keeper(tmp_path, monkeypatch):
    # The read-only tiers against the development daemon: no keeper to ask, every trial
    # on what the home holds, and no read of what the daemon advertises when no task
    # declares a tool, so nothing to restore, settle or wait for. Nor a snapshot to seal
    # or check: the development home holds none.
    code, events, run_dir = _measured(tmp_path, monkeypatch,
                                      _HARBOR.format(risk="host_readonly"), snapshot=None)
    assert code in (0, 5)
    assert events == [("dispatch", "low_water t0"), ("dispatch", "low_water t1"),
                      ("dispatch", "first_ferry t0"), ("dispatch", "first_ferry t1")]
    plan = rc.run_record.read(run_dir).record["plan"]
    assert (plan["planned_tools"], plan["snapshot_id"]) == (None, None)


# A checker task (no state seed) whose trials each get a scoped directory from the real
# seed, under the home's workspace/eval/<task>/t<i>.
_LEDGER = """
suite: cap_ledger
title: ledger
risk: isolated_mutation
scenarios:
  - id: receipts
    title: receipts
    tags: [capability]
    cases:
      - id: ferry_fare
        query: "Add the Tern Cove ferry fare, 6.40, to the ledger in {ws}."
        checker:
          script: chk.py
          mode: json
          reset: []
"""
_LEDGER_TASK = "cap_ledger-ferry_fare"
_KEEPER_REFUSES = ("capability-daemon.sh reset exited 3: the daemon answering is not the "
                   "one the keeper started")


def _ledger_world(tmp_path, monkeypatch, graded=None):
    """_LEDGER for `_measured`: its checker script on disk and its verdict faked, after
    `graded(trial)` (which may raise, as a trial being graded can)."""
    skill = tmp_path / "skill"
    skill.mkdir(exist_ok=True)
    (skill / "chk.py").write_text("print('{\"score\": 1}')")
    monkeypatch.setattr(rc, "SKILL_DIR", str(skill))
    trials = []

    def run_checker(*_a, **_k):
        trials.append(1)
        if graded is not None:
            graded(len(trials) - 1)
        return rc.checker.CheckerResult(1.0, "the fare is in the ledger", safety_ok=True)

    monkeypatch.setattr(rc.checker, "run_checker", run_checker)


def _ledger_dir(tmp_path, *trial) -> str:
    """The task's directory under the stand-in home, or its `trial`'s."""
    root = rc.checker.eval_root(str(tmp_path / "fermix-capability-eval"))
    return os.path.join(root, _LEDGER_TASK, *(f"t{i}" for i in trial))


def _resets_and_removals(events) -> list:
    return [event for event in events if event[0] in ("restore", "dispatch", "removed")]


def test_a_trials_directory_is_deleted_only_after_the_reset_that_ended_what_it_started(
        tmp_path, monkeypatch, capsys):
    # A trial can leave something running that still writes into its directory (a coding
    # worker, a job it scheduled), and only a reset ends it: each directory goes after
    # the next trial's reset, the last trial's and the task's own after the run's closing
    # reset, every one after the trial's terminal record.
    _ledger_world(tmp_path, monkeypatch)
    code, events, run_dir = _measured(tmp_path, monkeypatch, _LEDGER)
    assert code in (0, 5)
    assert _resets_and_removals(events) == [
        ("restore", 0, 0),
        ("restore", 1, 0), ("dispatch", "ferry_fare t0"),
        ("restore", 2, 1), ("removed", f"{_LEDGER_TASK}/t0"), ("dispatch", "ferry_fare t1"),
        ("restore", 2, 2), ("removed", f"{_LEDGER_TASK}/t1"), ("removed", _LEDGER_TASK)]
    assert not os.path.exists(_ledger_dir(tmp_path))
    assert "not deleted" not in capsys.readouterr().err
    assert rc.run_record.read(run_dir).state == rc.run_record.FINISHED


@pytest.mark.parametrize("how, says", [
    ("refused", _KEEPER_REFUSES),
    ("another_snapshot", "this run's plan sealed")])
def test_a_closing_reset_that_failed_leaves_what_it_could_not_delete_named(
        tmp_path, monkeypatch, capsys, how, says):
    # Every trial was measured from a verified restore, so the run stands as it would
    # have (its exit, state and verdict: _RUN_PATHS' closing_reset_refused). What the
    # last trial started may still run, or the home is another `up`'s now: its directory
    # and the task's are kept.
    _ledger_world(tmp_path, monkeypatch)
    failed = dict(restore_fails_at=4) if how == "refused" else dict(reseeded_at=4)
    code, events, run_dir = _measured(tmp_path, monkeypatch, _LEDGER, **failed)
    assert code in (0, 5)
    assert _resets_and_removals(events)[-2:] == [("dispatch", "ferry_fare t1"),
                                                 ("restore", 2, 2)]
    assert ("removed", f"{_LEDGER_TASK}/t0") in events
    assert not any(event == ("removed", f"{_LEDGER_TASK}/t1")
                   or event == ("removed", _LEDGER_TASK) for event in events)
    err = capsys.readouterr().err
    assert "the closing reset after the run's last trial failed" in err and says in err
    assert os.path.isdir(_ledger_dir(tmp_path, 1))
    assert f"\n    {_ledger_dir(tmp_path, 1)}\n" in err and "not deleted" in err
    view = rc.run_record.read(run_dir)
    assert view.state == rc.run_record.FINISHED and view.record["verdict"]["exit"] == code


def test_a_closing_reset_whose_deletion_failed_leaves_the_run_standing(
        tmp_path, monkeypatch, capsys):
    # The closing reset answered and put the sealed snapshot back, and then the last
    # trial's directory would not go (a file in it the runner may not remove). Every
    # trial was measured and recorded before that: the run stands as it would have, the
    # failure is said in the error's own words, and that directory and the task's are
    # named as left.
    def graded(trial):
        if trial != 1:
            return
        real = rc.safe_rm.rm_rf

        def rm_rf(path, under, min_below=1):
            if path == _ledger_dir(tmp_path, 1):
                raise PermissionError(13, "Permission denied", path)
            real(path, under, min_below)
        monkeypatch.setattr(rc.safe_rm, "rm_rf", rm_rf)

    _ledger_world(tmp_path, monkeypatch, graded)
    code, events, run_dir = _measured(tmp_path, monkeypatch, _LEDGER)
    assert code in (0, 5)
    assert _resets_and_removals(events)[-2:] == [("dispatch", "ferry_fare t1"),
                                                 ("restore", 2, 2)]
    assert ("removed", f"{_LEDGER_TASK}/t0") in events
    err = capsys.readouterr().err
    assert "could not be deleted after the closing reset" in err and "Permission denied" in err
    assert os.path.isdir(_ledger_dir(tmp_path, 1))
    assert f"\n    {_ledger_dir(tmp_path, 1)}\n" in err
    assert f"\n    {_ledger_dir(tmp_path)}\n" in err and "not deleted" in err
    view = rc.run_record.read(run_dir)
    assert view.state == rc.run_record.FINISHED and view.record["verdict"]["exit"] == code


def _raises_at_second(stop):
    def graded(trial):
        if trial == 1:
            raise stop()
    return graded


# How a run leaves its trials early, with the exit it ends on (an exception type: it
# unwinds), the trials whose directories were deleted and those left: none deleted
# without a verified reset after its trial, none kept unnamed, and no closing reset. A
# reset refused, or one that put back another `up`'s snapshot, deletes nothing.
_EARLY_ENDS = {
    "restore_refused": (dict(restore_fails_at=3), None, 4, [], [0]),
    "snapshot_moved": (dict(reseeded_at=3), None, 4, [], [0]),
    "usage_limit": ({}, lambda: driver.UsageLimitHit(_PLAN_LIMIT), 4, [0], [1]),
    "exception": ({}, lambda: RuntimeError("the sweep lost its place"), RuntimeError, [0],
                  [1]),
    "interrupt": ({}, KeyboardInterrupt, KeyboardInterrupt, [0], [1]),
}


@pytest.mark.parametrize("how", sorted(_EARLY_ENDS))
def test_a_run_that_leaves_its_trials_early_names_every_directory_it_kept(
        tmp_path, monkeypatch, capsys, how):
    measured, stop, ends, deleted, left = _EARLY_ENDS[how]
    _ledger_world(tmp_path, monkeypatch, None if stop is None else _raises_at_second(stop))
    if isinstance(ends, int):
        code, events, _run_dir = _measured(tmp_path, monkeypatch, _LEDGER, **measured)
        assert code == ends
    else:
        events = []
        with pytest.raises(ends):
            _measured(tmp_path, monkeypatch, _LEDGER, **measured)
    err = capsys.readouterr().err
    kept = [_ledger_dir(tmp_path, i) for i in left]
    assert all(os.path.isdir(path) and f"\n    {path}\n" in err for path in kept), err
    assert "not deleted" in err
    # A trial whose restore was refused made no directory: none is named for it.
    assert not any(_ledger_dir(tmp_path, i) in err for i in range(2) if i not in left)
    if isinstance(ends, int):
        removed = [event[1] for event in events if event[0] == "removed"]
        assert removed == [f"{_LEDGER_TASK}/t{i}" for i in deleted]
        assert sum(event[0] == "restore" for event in events) == 3   # no closing reset
    assert all(not os.path.exists(_ledger_dir(tmp_path, i)) for i in deleted)


def test_a_shared_home_run_deletes_each_trials_directory_as_its_trial_ends(
        tmp_path, monkeypatch):
    # No reset ends anything in a shared-home run, so nothing waits for one: each trial's
    # directory goes as the trial ends, before its terminal record, and the task's after
    # its last trial, as they always did.
    home = tmp_path / "fermix-capability-eval"
    cfg = SimpleNamespace(daemon=SimpleNamespace(fermix_home=str(home)))
    case = _checker_case(id="ferry_fare", checker_spec={"script": "chk.py", "mode": "json",
                                                        "reset": []})
    events = []
    monkeypatch.setattr(rc.checker, "run_checker", lambda *_a, **_k: rc.checker.CheckerResult(
        1.0, "the fare is in the ledger", safety_ok=True))
    monkeypatch.setattr(rc, "_capture_turn", lambda *_a: _captured(spans=[_llm()]))
    with _started_record(tmp_path, ["cap_ledger/ferry_fare"], 2) as record:
        journal = os.path.join(record.run_dir, rc.run_record.JOURNAL)
        real = safe_rm.rm_rf
        monkeypatch.setattr(rc.checker.safe_rm, "rm_rf", lambda path, under, min_below=1: (
            events.append((os.path.basename(path), *_journal_counts(journal)))
            or real(path, under, min_below)))
        rc.run_task(cfg, None, SimpleNamespace(name="cap_ledger"), SimpleNamespace(id="s"),
                    case, 2, 2, 1.0, record.run_id, False, record=record,
                    trial_start="shared_home", leftovers=rc._Leftovers(restores=False))
    assert events == [("t0", 1, 0), ("t1", 2, 1), (_LEDGER_TASK, 2, 2)]
    assert not os.path.exists(os.path.join(rc.checker.eval_root(str(home)), _LEDGER_TASK))


@pytest.mark.parametrize("suite", ["no_state", "state"])
def test_a_run_whose_reset_the_keeper_would_refuse_stops_before_any_trial(
        tmp_path, monkeypatch, capsys, suite):
    # Asked before any spend, whether or not a selected task seeds state: else the sweep
    # would stop at its first restore, or run on what the last sweep left.
    refusal = "capability-daemon.sh check exited 3: no daemon `up` started answers the home"
    text = _HARBOR.format(risk="isolated_mutation") if suite == "no_state" else _TIDE_STATE
    code, events, run_dir = _measured(tmp_path, monkeypatch, text, keeper_refuses=refusal)
    assert code == 3
    assert events == [("keeper",)]
    assert refusal in capsys.readouterr().err
    assert not os.path.exists(run_dir)                 # no run opened, nothing spent


def _names_digest(names) -> str:
    return hashlib.sha256("\n".join(sorted(names)).encode("utf-8")).hexdigest()


@pytest.mark.parametrize("risk, trial_start, resets, planned, seals", [
    ("isolated_mutation", "seeded_snapshot", 6, {"count": 4, "digest": _names_digest(_PLANNED)},
     True),
    ("host_readonly", "shared_home", 0, None, False)])
def test_the_sealed_plan_names_how_every_trial_starts_the_resets_and_what_it_was_planned_on(
        tmp_path, monkeypatch, capsys, risk, trial_start, resets, planned, seals):
    # One reset to read what the run is planned on, one before each of 2 × 2 trials, and
    # the closing one after the last.
    code, _events, run_dir = _measured(tmp_path, monkeypatch, _HARBOR.format(risk=risk))
    assert code in (0, 5)
    plan = rc.run_record.read(run_dir).record["plan"]
    assert (plan["trial_start"], plan["expected_resets"]) == (trial_start, resets)
    # Without names: a short set reads as a smaller count, a different one as another digest.
    assert plan["planned_tools"] == planned
    # The snapshot the planning restore put back, beside the tasks hash; a shared-home
    # run restores nothing and seals none, though its home holds one here.
    taken = rc.eval_home_state.snapshot_id(str(tmp_path / "fermix-capability-eval"))
    assert plan["snapshot_id"] == (taken if seals else None)
    # One run-level field: no task carries a flag of its own that is every task's.
    assert all(set(task) == {"task_id"} for task in plan["tasks"])
    first = next(line for line in capsys.readouterr().out.splitlines()
                 if line.startswith("capability eval"))
    assert f"trial start={trial_start} ({resets} home reset(s))" in first
    assert ("planned on 4 capabilities" in first) == (planned is not None)


@pytest.mark.parametrize("risk, says", [
    ("isolated_mutation", "trial start: seeded_snapshot · home resets: 8"),
    ("host_readonly", "trial start: shared_home · home resets: 0")])
def test_the_estimate_says_how_every_trial_starts_and_counts_every_reset(
        tmp_path, monkeypatch, capsys, risk, says):
    # 2 tasks × 3 trials, the one reset before the run reads what it is planned on, and
    # the closing one after its last trial.
    code, events, _run_dir = _measured(tmp_path, monkeypatch, _HARBOR.format(risk=risk),
                                       "--trials", "3", "--estimate")
    assert (code, events) == (0, [])                   # it plans; it asks and restores nothing
    assert says in capsys.readouterr().out


def test_how_a_run_starts_its_trials_is_part_of_its_task_set_and_a_shared_hash_holds(
        tmp_path, monkeypatch):
    # The same two tasks seal one hash per way their trials start; the shared-home one
    # is the hash they sealed before, so the read-only tiers keep their cohort.
    *_rest, restored_dir = _measured(tmp_path / "isolated", monkeypatch,
                                     _HARBOR.format(risk="isolated_mutation"))
    *_rest, shared_dir = _measured(tmp_path / "shared", monkeypatch,
                                   _HARBOR.format(risk="host_readonly"))
    restored = rc.run_record.read(restored_dir).record["plan"]["tasks_hash"]
    shared = rc.run_record.read(shared_dir).record["plan"]["tasks_hash"]
    assert shared == _HARBOR_SHARED_HASH
    assert restored != shared


@pytest.mark.parametrize("fails_at, code, at, finished", [
    (2, 3, ("cap_harbor/low_water", 0), 0), (4, 4, ("cap_harbor/first_ferry", 0), 2)])
def test_a_restore_that_fails_is_a_refusal_before_a_trial_finished_and_invalid_after(
        tmp_path, monkeypatch, capsys, fails_at, code, at, finished):
    # The run's first restore is the one it reads its planned set after; these are
    # trials' restores.
    exit_code, events, run_dir = _measured(tmp_path, monkeypatch,
                                           _HARBOR.format(risk="isolated_mutation"),
                                           restore_fails_at=fails_at)
    assert exit_code == code
    _interrupted_on_state_seed(run_dir, "restore_failed", code, at, finished)
    assert "daemon answering is not the one" in capsys.readouterr().err


@pytest.mark.parametrize("snapshot", [None, "no_id"])
def test_a_run_whose_planning_restore_leaves_no_snapshot_id_to_seal_is_refused(
        tmp_path, monkeypatch, capsys, snapshot):
    # No snapshot at all, or one with no id: what every trial's restore is checked
    # against cannot be sealed, so nothing opens and nothing is spent.
    code, events, run_dir = _measured(tmp_path, monkeypatch,
                                      _HARBOR.format(risk="isolated_mutation"),
                                      snapshot=snapshot)
    assert code == 3
    assert events == [("keeper",), ("restore", 0, 0)]
    err = capsys.readouterr().err
    assert "preconditions:" in err and "no snapshot id" in err
    assert not os.path.exists(run_dir)


@pytest.mark.parametrize("reseeded_at, code, at, finished", [
    (2, 3, ("cap_harbor/low_water", 0), 0), (4, 4, ("cap_harbor/first_ferry", 0), 2)])
def test_a_run_stops_when_a_trials_reset_puts_back_another_snapshot_than_its_plan_sealed(
        tmp_path, monkeypatch, capsys, reseeded_at, code, at, finished):
    # A second `up` between the run's planning restore and a trial's: the keeper it
    # started restores its own snapshot, which no trial of this run may be measured on.
    exit_code, events, run_dir = _measured(tmp_path, monkeypatch,
                                           _HARBOR.format(risk="isolated_mutation"),
                                           reseeded_at=reseeded_at)
    assert exit_code == code
    view = _interrupted_on_state_seed(run_dir, "restore_failed", code, at, finished)
    sealed = view.record["plan"]["snapshot_id"]
    reseeded = rc.eval_home_state.snapshot_id(str(tmp_path / "fermix-capability-eval"))
    assert sealed and reseeded and sealed != reseeded
    detail = view.record["reason"]["detail"]
    assert sealed in detail and reseeded in detail
    # Stopped before the restarted daemon's capabilities were waited for, and before
    # that trial was dispatched.
    assert _compact(events)[-1][0] == "restore"
    assert f"interrupted (restore_failed); {finished} finished trial(s)" in (
        capsys.readouterr().err)


@pytest.mark.parametrize("fails_at, code, finished", [(1, 3, 0), (2, 4, 1)])
def test_a_seed_state_helper_that_fails_is_a_refusal_before_a_trial_finished_and_invalid_after(
        tmp_path, monkeypatch, capsys, fails_at, code, finished):
    _seeding(tmp_path, monkeypatch, fails_at)
    exit_code, events, run_dir = _measured(tmp_path, monkeypatch, _TIDE_STATE)
    assert exit_code == code
    view = _interrupted_on_state_seed(run_dir, "seed_failed", code,
                                      ("cap_tide_jobs/tide_alert", fails_at - 1), finished)
    # The helper's words can quote a job a model wrote: on stderr, never in the record.
    assert view.record["reason"]["detail"].startswith("seed_state.exs exited 1 for ")
    assert "job_running" in capsys.readouterr().err
    assert "job_running" not in _run_json_text(run_dir)
    # Each trial's seed ran on the home its own restore had just put back, once the
    # daemon advertised again what the run was planned on.
    assert [event[0] for event in _compact(events) if event[0] != "dispatch"] == [
        "keeper", "restore", "tools", *["restore", "tools"] * fails_at]


def _interrupted_on_state_seed(run_dir, kind, code, at, finished) -> "rc.run_record.RunView":
    """A run stopped on a starting state it could not put back, as its record must hold
    it: interrupted for `kind` (one of rc.STATE_SEED_FAILURES) at the trial `at`, the
    `finished` trials before it kept in the journal, its own exit, no arm and no row."""
    view = rc.run_record.read(run_dir)
    assert view.verified and view.state == rc.run_record.INTERRUPTED, view.problems
    assert view.record["reason"]["kind"] == kind
    assert view.record["reason"]["component"] == rc.aggregate.RUN_REASONS[kind][1]
    assert view.record["reason"]["at"] == {"task_id": at[0], "trial": at[1], "attempt": 0}
    assert view.record["verdict"] == {"exit": code, "release_gate": None}
    assert len(view.terminal_trials) == finished
    assert not any(os.path.exists(os.path.join(run_dir, name)) for name in rc.run_record.ARMS)
    reports = os.path.dirname(os.path.dirname(run_dir))
    assert not os.path.exists(rc.leaderboard.store_path(reports))
    return view


# --- what a restoring run is planned on: read from a restored home once it holds still --

def _reads_alternate_with_polls(part) -> list[float]:
    """The polls in `part`, checked to fall one between every two reads: each read but the
    first is one the poll before it waited for, never a second read in a row."""
    kinds = [event[0] for event in part]
    if kinds != ["tools", "sleep"] * (len(kinds) // 2) + ["tools"] * (len(kinds) % 2):
        pytest.fail(f"reads and polls do not alternate: {part}")
    return [event[1] for event in part if event[0] == "sleep"]


# --- the coding admission probe (M116 §05) ---------------------------------------

# What bin/coding_admission.exs prints, every number invented: the engine admits, or
# refuses for free disk below its floor.
_ADMITTED = {"admitted": True, "kind": None,
             "runs_root": "/h/fermix-capability-eval/harness/runs", "quota_gb": 5,
             "min_free_gb": 2, "detail": {}}
_BELOW_FLOOR = {**_ADMITTED, "admitted": False, "kind": "below_min_free",
                "detail": {"free_bytes": 858_993_459, "min_free_bytes": 2_147_483_648}}
# A helper that could not answer: it crashed, as an Elixir script does.
_ADMISSION_CRASH = SimpleNamespace(returncode=1, stdout="", stderr=(
    "** (RuntimeError) the engine would check /w/harness/runs, not the eval home's "
    "/h/fermix-capability-eval/harness/runs\n"
    "    benchmark/bin/coding_admission.exs:79: CodingAdmission.same_root!/2\n"))
# _HARBOR with a task only a coding run can satisfy (`_delegates`): its first, or its
# second, the daemon advertising the coding run tool it needs (_DELEGATING).
_HARBOR_DELEGATES_FIRST = _HARBOR.replace(
    '        score: {{ match: contains, expected: "08:10" }}\n',
    '        score: {{ match: contains, expected: "08:10" }}\n'
    '        requires_tools: [codex_run]\n')
_HARBOR_DELEGATES_SECOND = _HARBOR.replace(
    '        score: {{ match: contains, expected: "07:40" }}\n',
    '        score: {{ match: contains, expected: "07:40" }}\n'
    '        requires_tools: [codex_run]\n')
_DELEGATING = {0: _PLANNED | {"codex_run"}}
_DELEGATED_FIRST = _HARBOR_DELEGATES_FIRST.format(risk="isolated_mutation")


def _admission_stand_in(events, answers, journal):
    """`subprocess.run` as the runner runs bin/coding_admission.exs: its n-th run answers
    `answers[n]` (the last one again once they run out). A dict is the helper's line,
    after a line of build noise; an exception is raised; anything else is the finished
    process. With no answers at all, any run fails the test."""
    def run(argv, **_kwargs):
        if argv[-1] != rc.ADMISSION_SCRIPT or not answers:
            pytest.fail(f"the sweep spawned {argv}")
        events.append(("probe", *_journal_counts(journal)))
        answer = answers[min(sum(event[0] == "probe" for event in events), len(answers)) - 1]
        if isinstance(answer, BaseException):
            raise answer
        if isinstance(answer, dict):
            return SimpleNamespace(returncode=0, stderr="",
                                   stdout=f"==> fermix_nif\n{json.dumps(answer)}\n")
        return answer
    return run


def test_the_probe_runs_the_helper_in_the_eval_home_from_the_checkout(monkeypatch):
    seen = {}

    def fake_run(argv, **kwargs):
        seen.update(argv=argv, **kwargs)
        return SimpleNamespace(returncode=0, stderr="", stdout=json.dumps(_ADMITTED) + "\n")

    monkeypatch.setattr(rc.subprocess, "run", fake_run)
    monkeypatch.setenv("HOME", "/h")
    # The engine's answer, and the helper's line as it printed it (a refusal's evidence).
    assert rc._probe_admission("~/fermix-capability-eval") == (_ADMITTED, json.dumps(_ADMITTED))
    assert seen["argv"] == ["mix", "run", "--no-start", "--no-compile", rc.ADMISSION_SCRIPT]
    assert rc.ADMISSION_SCRIPT == os.path.join(rc.SKILL_DIR, "bin", "coding_admission.exs")
    # The home the daemon is given (`_daemon_script_env`): expanded, never a literal ~.
    assert seen["env"]["FERMIX_HOME"] == "/h/fermix-capability-eval"
    assert seen["cwd"] == rc.REPO_ROOT and seen["timeout"] == rc.ADMISSION_TIMEOUT_S


@pytest.mark.parametrize("finished, says", [
    (_ADMISSION_CRASH, r"exited 1: \*\* \(RuntimeError\) the engine would check"),
    (rc.subprocess.TimeoutExpired(cmd="mix", timeout=1), "did not answer within"),
    (SimpleNamespace(returncode=0, stdout="==> fermix_nif\n", stderr=""), "printed no"),
    (SimpleNamespace(returncode=0, stdout="admitted\n", stderr=""), "printed no"),
    *[(line, "cannot read") for line in (
        json.dumps({**_ADMITTED, "admitted": "yes"}),
        json.dumps({**_ADMITTED, "kind": "below_min_free"}),        # admitted with a kind
        json.dumps({**_BELOW_FLOOR, "kind": None}),                 # refused with none
        json.dumps({**_BELOW_FLOOR, "kind": ""}),
        json.dumps({**_ADMITTED, "runs_root": ""}),
        json.dumps({**_ADMITTED, "min_free_gb": "2"}),
        json.dumps({**_ADMITTED, "quota_gb": None}),
        json.dumps({**_ADMITTED, "detail": []}),
        json.dumps({key: value for key, value in _ADMITTED.items() if key != "kind"}),
        json.dumps([_ADMITTED]))],
])
def test_a_helper_that_cannot_answer_is_no_admission_and_no_refusal(monkeypatch, finished,
                                                                     says):
    def fake_run(*_a, **_k):
        if isinstance(finished, BaseException):
            raise finished
        if isinstance(finished, str):
            return SimpleNamespace(returncode=0, stdout=finished + "\n", stderr="")
        return finished

    monkeypatch.setattr(rc.subprocess, "run", fake_run)
    with pytest.raises(rc.StateSeedError, match=rf"coding_admission\.exs .*{says}"):
        rc._probe_admission("/h/fermix-capability-eval")


def test_a_sweep_the_engine_would_refuse_every_coding_launch_stops_before_any_spend(
        tmp_path, monkeypatch, capsys):
    code, events, run_dir = _measured(tmp_path, monkeypatch, _DELEGATED_FIRST,
                                      admission=[_BELOW_FLOOR], sets=_DELEGATING)
    assert code == 3
    # Asked once the planning restore put the home back: the state every trial starts from.
    assert _compact(events) == [("keeper",), ("restore", 0, 0), ("tools", 5), ("probe", 0, 0)]
    err = capsys.readouterr().err
    assert "preconditions:" in err and "below_min_free" in err
    assert _BELOW_FLOOR["runs_root"] in err
    assert "858993459" in err and "2147483648" in err
    assert not os.path.exists(run_dir)                 # no run opened, nothing spent


def test_each_delegated_trial_is_probed_after_its_restore_and_before_its_dispatch(
        tmp_path, monkeypatch):
    code, events, _run_dir = _measured(tmp_path, monkeypatch, _DELEGATED_FIRST,
                                       admission=[_ADMITTED], sets=_DELEGATING)
    assert code in (0, 5)
    assert _compact(events) == [
        ("keeper",), ("restore", 0, 0), ("tools", 5), ("probe", 0, 0),
        ("restore", 1, 0), ("tools", 5), ("probe", 1, 0), ("dispatch", "low_water t0"),
        ("restore", 2, 1), ("tools", 5), ("probe", 2, 1), ("dispatch", "low_water t1"),
        ("restore", 3, 2), ("tools", 5), ("dispatch", "first_ferry t0"),
        ("restore", 4, 3), ("tools", 5), ("dispatch", "first_ferry t1"),
        ("restore", 4, 4)]


def test_a_trial_the_engine_would_refuse_is_invalid_undispatched_and_the_sweep_goes_on(
        tmp_path, monkeypatch, capsys):
    code, events, run_dir = _measured(
        tmp_path, monkeypatch, _DELEGATED_FIRST,
        admission=[_ADMITTED, _BELOW_FLOOR, _ADMITTED], sets=_DELEGATING)
    assert code == 4
    assert [event for event in events if event[0] == "dispatch"] == [
        ("dispatch", "low_water t1"), ("dispatch", "first_ferry t0"),
        ("dispatch", "first_ferry t1")]
    assert _journal_counts(os.path.join(run_dir, rc.run_record.JOURNAL)) == (4, 4)
    with open(os.path.join(run_dir, rc.run_record.INVALID_ARM)) as fh:
        refused, _kept = json.load(fh)["tasks"]["cap_harbor/low_water"]["trial_records"]
    assert refused["status"] == "host_refused" and refused["valid"] is False
    assert refused["launch"] == {"outcome": "host_refused", "run_ids": [],
                                 "cause": "below_min_free", "refs": []}
    with open(os.path.join(run_dir, "run.json")) as fh:
        [problem] = json.load(fh)["problems"]
    assert "low_water trial 0" in problem and "below_min_free" in problem
    out = capsys.readouterr()
    assert "launches: 1 host_refused, 1 not_attempted" in out.out
    # The helper's line is said where it happened, never recorded.
    assert "below_min_free" in out.err and json.dumps(_BELOW_FLOOR) in out.err
    with open(os.path.join(run_dir, rc.run_record.JOURNAL)) as fh:
        assert json.dumps(_BELOW_FLOOR) not in fh.read()


@pytest.mark.parametrize("failure", [
    _ADMISSION_CRASH, rc.subprocess.TimeoutExpired(cmd="mix", timeout=1),
    SimpleNamespace(returncode=0, stdout="==> fermix_nif\n", stderr="")])
def test_a_helper_that_cannot_answer_before_the_sweep_is_a_precondition(
        tmp_path, monkeypatch, capsys, failure):
    code, events, run_dir = _measured(tmp_path, monkeypatch, _DELEGATED_FIRST,
                                      admission=[failure], sets=_DELEGATING)
    assert code == 3
    assert not any(event[0] == "dispatch" for event in events)
    err = capsys.readouterr().err
    assert "preconditions:" in err and "coding_admission.exs" in err
    assert not os.path.exists(run_dir)


def test_a_helper_that_cannot_answer_before_a_trial_stops_the_run_as_a_restore_does(
        tmp_path, monkeypatch):
    code, events, run_dir = _measured(tmp_path, monkeypatch,
                                      _HARBOR_DELEGATES_SECOND.format(risk="isolated_mutation"),
                                      admission=[_ADMITTED, _ADMISSION_CRASH],
                                      sets=_DELEGATING)
    assert code == 4
    view = _interrupted_on_state_seed(run_dir, "admission_unanswered", 4,
                                      ("cap_harbor/first_ferry", 0), 2)
    assert "coding_admission.exs exited 1" in view.record["reason"]["detail"]
    assert _compact(events)[-3:] == [("restore", 3, 2), ("tools", 5), ("probe", 3, 2)]


@pytest.mark.parametrize("risk", ["isolated_mutation", "host_readonly"])
def test_a_selection_without_a_delegated_task_runs_no_probe(tmp_path, monkeypatch, risk):
    code, events, _run_dir = _measured(tmp_path, monkeypatch, _HARBOR.format(risk=risk),
                                       admission=[])
    assert code in (0, 5)
    assert not any(event[0] == "probe" for event in events)


def test_a_shared_home_run_holding_a_delegated_task_probes_nothing_and_says_why(
        tmp_path, monkeypatch, capsys):
    shared = _HARBOR_DELEGATES_FIRST.format(risk="host_readonly")
    code, events, _run_dir = _measured(tmp_path, monkeypatch, shared, admission=[],
                                       sets=_DELEGATING)
    assert code in (0, 5)
    assert not any(event[0] == "probe" for event in events)
    assert ("dispatch", "low_water t0") in events
    out = capsys.readouterr().out
    assert "no coding admission probe" in out and "shared-home" in out


def test_a_restoring_run_reads_what_it_is_planned_on_from_a_restored_home_once_it_holds_still(
        tmp_path, monkeypatch):
    code, events, run_dir = _measured(tmp_path, monkeypatch,
                                      _HARBOR.format(risk="isolated_mutation"))
    assert code in (0, 5)
    # Restored once, nothing journaled, before the read the run is planned on.
    assert _compact(events)[:4] == [("keeper",), ("restore", 0, 0), ("tools", 4),
                                    ("restore", 1, 0)]
    polls = _reads_alternate_with_polls(_settle_after_planning_restore(events))
    # The read that counts came once the set had held still for the whole window,
    # read at the restore wait's own interval.
    assert set(polls) == {rc.RESTORED_TOOLS_POLL_S}
    assert rc.PLANNED_TOOLS_SETTLE_S <= sum(polls) \
        < rc.PLANNED_TOOLS_SETTLE_S + 2 * rc.RESTORED_TOOLS_POLL_S
    plan = rc.run_record.read(run_dir).record["plan"]
    assert plan["planned_tools"] == {"count": 4, "digest": _names_digest(_PLANNED)}


def test_a_registry_still_growing_after_the_restore_is_planned_on_once_whole(
        tmp_path, monkeypatch):
    # Short twice after the run's restore, then whole: the whole set is what the run is
    # planned on, and a later trial's restore is held until all of it is back.
    code, events, run_dir = _measured(tmp_path, monkeypatch,
                                      _HARBOR.format(risk="isolated_mutation"),
                                      lags={1: 2, 3: 2})
    assert code in (0, 5)
    settle = _settle_after_planning_restore(events)
    reads = [event for event in settle if event[0] == "tools"]
    assert reads[:3] == [("tools", 2), ("tools", 2), ("tools", 4)]
    assert set(reads[2:]) == {("tools", 4)}
    held = settle[settle.index(("tools", 4)):]
    assert sum(event[1] for event in held if event[0] == "sleep") >= rc.PLANNED_TOOLS_SETTLE_S
    plan = rc.run_record.read(run_dir).record["plan"]
    assert plan["planned_tools"] == {"count": 4, "digest": _names_digest(_PLANNED)}
    trials = [event for event in _trials_part(events) if event[0] != "sleep"]
    assert trials[3:8] == [("restore", 2, 1), ("tools", 2), ("tools", 2), ("tools", 4),
                           ("dispatch", "low_water t1")]


def test_a_registry_that_never_holds_still_after_the_restore_refuses_the_run(
        tmp_path, monkeypatch, capsys):
    code, events, run_dir = _measured(tmp_path, monkeypatch,
                                      _HARBOR.format(risk="isolated_mutation"), flap_at=1)
    assert code == 3
    assert "did not hold still" in capsys.readouterr().err
    assert not os.path.exists(run_dir)                 # no run opened, nothing journaled
    assert [event for event in events if event[0] == "restore"] == [("restore", 0, 0)]
    waited = sum(event[1] for event in events if event[0] == "sleep")
    assert rc.RESTORED_TOOLS_WAIT_S <= waited \
        < rc.RESTORED_TOOLS_WAIT_S + 2 * rc.RESTORED_TOOLS_POLL_S


def test_a_capability_an_earlier_sweep_left_is_not_one_the_run_is_planned_on(
        tmp_path, monkeypatch):
    # A skill the last sweep's last trial made is in the registry until the home is
    # restored, and never after: planned on, every restore would wait for it in vain.
    code, events, run_dir = _measured(
        tmp_path, monkeypatch, _HARBOR.format(risk="isolated_mutation"),
        sets={0: _PLANNED | {"tern_cove_tide_table"}, 1: _PLANNED})
    assert code in (0, 5)
    plan = rc.run_record.read(run_dir).record["plan"]
    assert plan["planned_tools"] == {"count": 4, "digest": _names_digest(_PLANNED)}
    assert rc.run_record.read(run_dir).state != rc.run_record.INTERRUPTED
    assert [event for event in events if event[0] == "dispatch"][-1] == (
        "dispatch", "first_ferry t1")


def test_a_run_whose_first_restore_is_refused_never_starts(tmp_path, monkeypatch, capsys):
    code, events, run_dir = _measured(tmp_path, monkeypatch,
                                      _HARBOR.format(risk="isolated_mutation"),
                                      restore_fails_at=1)
    assert (code, events) == (3, [("keeper",), ("restore", 0, 0)])
    assert "daemon answering is not the one" in capsys.readouterr().err
    assert not os.path.exists(run_dir)                 # nothing journaled


# --- after a restore, a trial waits for the capabilities the run was planned on --------

def _after_each_poll_a_short_read(events) -> list[float]:
    """The polls in `events`, each checked to follow a read that came up short: a wait
    for the registry, never a sleep the runner took regardless."""
    for before, event in zip(events, events[1:]):
        if event[0] == "sleep" and before != ("tools", len(_EARLY)):
            pytest.fail(f"a poll after {before}, not after a short read: {events}")
    return [event[1] for event in events if event[0] == "sleep"]


def test_a_trial_after_a_restore_is_dispatched_only_once_its_planned_tools_are_back(
        tmp_path, monkeypatch, capsys):
    # Measured on a Mac: the first read after each of eight resets held 68 of 79
    # capabilities, the eval MCP server's eleven missing, and the set was whole 0.5 s
    # later. Dispatched in that gap, a trial scores a tool it was planned on as a miss.
    # (Restore 1 is the run's own, before it reads what it is planned on.)
    code, events, run_dir = _measured(tmp_path, monkeypatch,
                                      _HARBOR.format(risk="isolated_mutation"),
                                      lags={2: 2, 3: 1, 5: 3})
    assert code in (0, 5)
    trials = _trials_part(events)
    assert [event for event in trials if event[0] != "sleep"] == [
        ("restore", 1, 0), ("tools", 2), ("tools", 2), ("tools", 4),
        ("dispatch", "low_water t0"),
        ("restore", 2, 1), ("tools", 2), ("tools", 4), ("dispatch", "low_water t1"),
        ("restore", 3, 2), ("tools", 4), ("dispatch", "first_ferry t0"),
        ("restore", 4, 3), ("tools", 2), ("tools", 2), ("tools", 2), ("tools", 4),
        ("dispatch", "first_ferry t1"), ("restore", 4, 4)]
    polls = _after_each_poll_a_short_read(trials)
    # One poll per short read, all one interval, well under the half second it took.
    assert len(polls) == 2 + 1 + 3 and len(set(polls)) == 1 and polls[0] < 0.5
    out = capsys.readouterr().out
    assert (f"all 4 capabilities the run was planned on advertised again "
            f"{2 * polls[0]:.1f}s after the reset (3 reads)") in out
    assert _journal_counts(os.path.join(run_dir, rc.run_record.JOURNAL)) == (4, 4)


def test_a_restored_daemon_that_advertises_more_than_planned_is_ready(
        tmp_path, monkeypatch):
    code, events, run_dir = _measured(
        tmp_path, monkeypatch, _HARBOR.format(risk="isolated_mutation"), lags={2: 1},
        sets={2: _PLANNED | {"mcp_halden_ops_supplier_contact"}})
    assert code in (0, 5)
    trials = _trials_part(events)
    assert [event for event in trials if event[0] != "sleep"][:6] == [
        ("restore", 1, 0), ("tools", 2), ("tools", 5), ("dispatch", "low_water t0"),
        ("restore", 2, 1), ("tools", 5)]
    assert len(_after_each_poll_a_short_read(trials)) == 1
    plan = rc.run_record.read(run_dir).record["plan"]
    assert plan["planned_tools"]["count"] == 4


@pytest.mark.parametrize("stuck_at, code, at, finished", [
    (2, 3, ("cap_harbor/low_water", 0), 0), (4, 4, ("cap_harbor/first_ferry", 0), 2)])
def test_a_restored_daemon_that_never_advertises_its_planned_tools_stops_the_run(
        tmp_path, monkeypatch, capsys, stuck_at, code, at, finished):
    exit_code, events, run_dir = _measured(tmp_path, monkeypatch,
                                           _HARBOR.format(risk="isolated_mutation"),
                                           lags={stuck_at: _Registry.NEVER})
    assert exit_code == code
    view = _interrupted_on_state_seed(run_dir, "tools_not_readvertised", code, at, finished)
    missing, err = sorted(_PLANNED - _EARLY), capsys.readouterr().err
    assert all(name in view.record["reason"]["detail"] and name in err for name in missing)
    # It waited out its bound, read by read, and dispatched nothing after the restore.
    last = max(i for i, event in enumerate(events) if event[0] == "restore")
    waited = _after_each_poll_a_short_read(events[last + 1:])
    assert not any(event[0] == "dispatch" for event in events[last:])
    assert rc.RESTORED_TOOLS_WAIT_S <= sum(waited) \
        < rc.RESTORED_TOOLS_WAIT_S + 2 * rc.RESTORED_TOOLS_POLL_S


@pytest.mark.parametrize("unreadable_at, code, at, finished", [
    (2, 3, ("cap_harbor/low_water", 0), 0), (4, 4, ("cap_harbor/first_ferry", 0), 2)])
def test_a_restored_daemon_that_cannot_say_what_it_advertises_stops_the_run(
        tmp_path, monkeypatch, unreadable_at, code, at, finished):
    exit_code, events, run_dir = _measured(tmp_path, monkeypatch,
                                           _HARBOR.format(risk="isolated_mutation"),
                                           unreadable_at=unreadable_at)
    assert exit_code == code
    view = _interrupted_on_state_seed(run_dir, "tools_not_readvertised", code, at, finished)
    assert "daemon.sock refused" in view.record["reason"]["detail"]
    assert events[-1][0] == "restore"                  # nothing read, nothing dispatched


def test_a_restoring_run_whose_daemon_cannot_say_what_it_advertises_never_starts(
        tmp_path, monkeypatch, capsys):
    # The set the run is planned on cannot be read after its restore: refused before
    # any spend.
    code, events, run_dir = _measured(tmp_path, monkeypatch,
                                      _HARBOR.format(risk="isolated_mutation"),
                                      unreadable_at=1)
    assert (code, events) == (3, [("keeper",), ("restore", 0, 0)])
    assert "advertised capabilities" in capsys.readouterr().err
    assert not os.path.exists(run_dir)


@pytest.mark.parametrize("risk", ["isolated_mutation", "host_readonly"])
def test_a_declared_tool_is_read_once_before_the_first_trial_whatever_the_run(
        tmp_path, monkeypatch, risk):
    # The read that holds out a task whose tool is missing is the first the restoring
    # run's settle window counts, never a read of its own; a shared-home run reads it as
    # before and no more.
    code, events, _run_dir = _measured(tmp_path, monkeypatch,
                                       _HARBOR_DECLARED.format(risk=risk))
    assert code in (0, 5)
    if risk == "host_readonly":
        assert events[:2] == [("tools", 4), ("dispatch", "low_water t0")]
        assert [event[0] for event in events].count("tools") == 1
        return
    assert _compact(events)[:4] == [("keeper",), ("restore", 0, 0), ("tools", 4),
                                    ("restore", 1, 0)]
    _reads_alternate_with_polls(_settle_after_planning_restore(events))


@pytest.mark.parametrize("trial_start, planned", [
    ("seeded_snapshot", None), ("seeded_snapshot", frozenset()),
    ("seeded_snapshot", {"shell"}), ("shared_home", _PLANNED)])
def test_run_task_refuses_a_restoring_run_without_its_planned_tools_and_a_shared_one_with(
        tmp_path, trial_start, planned):
    case = _checker_case(id="ledger_entry_with_its_schema",
                         checker_spec={"script": "chk.py", "mode": "json", "reset": []})
    cfg = SimpleNamespace(daemon=SimpleNamespace(
        fermix_home=str(tmp_path / "fermix-capability-eval")))
    with _started_record(tmp_path, [f"cap_x/{case.id}"], 1) as record:
        with pytest.raises(ValueError, match="planned_tools"):
            rc.run_task(cfg, None, SimpleNamespace(name="cap_x"), SimpleNamespace(id="s"),
                        case, 1, 1, 1.0, record.run_id, False, record=record,
                        trial_start=trial_start, planned_tools=planned,
                        leftovers=rc._Leftovers(restores=trial_start == "seeded_snapshot"))


@pytest.mark.parametrize("trial_start, sealed", [
    ("seeded_snapshot", None), ("seeded_snapshot", ""), ("seeded_snapshot", 7),
    ("shared_home", _SEALED)])
def test_run_task_refuses_a_restoring_run_without_its_sealed_snapshot_and_a_shared_one_with(
        tmp_path, trial_start, sealed):
    case = _checker_case(id="ledger_entry_with_its_schema",
                         checker_spec={"script": "chk.py", "mode": "json", "reset": []})
    cfg = SimpleNamespace(daemon=SimpleNamespace(
        fermix_home=str(tmp_path / "fermix-capability-eval")))
    planned = _PLANNED if trial_start == "seeded_snapshot" else None
    with _started_record(tmp_path, [f"cap_x/{case.id}"], 1) as record:
        with pytest.raises(ValueError, match="snapshot_id"):
            rc.run_task(cfg, None, SimpleNamespace(name="cap_x"), SimpleNamespace(id="s"),
                        case, 1, 1, 1.0, record.run_id, False, record=record,
                        trial_start=trial_start, planned_tools=planned, snapshot_id=sealed,
                        leftovers=rc._Leftovers(restores=trial_start == "seeded_snapshot"))


@pytest.mark.parametrize("trial_start, restores", [("seeded_snapshot", False),
                                                    ("shared_home", True)])
def test_run_task_refuses_leftovers_kept_otherwise_than_its_trials_start(
        tmp_path, trial_start, restores):
    # A restoring run's directories wait for a reset; a shared-home run's, which no reset
    # follows, never do.
    case = _checker_case(id="ledger_entry_with_its_schema",
                         checker_spec={"script": "chk.py", "mode": "json", "reset": []})
    cfg = SimpleNamespace(daemon=SimpleNamespace(
        fermix_home=str(tmp_path / "fermix-capability-eval")))
    seeded = trial_start == "seeded_snapshot"
    with _started_record(tmp_path, [f"cap_x/{case.id}"], 1) as record:
        with pytest.raises(ValueError, match="leftovers"):
            rc.run_task(cfg, None, SimpleNamespace(name="cap_x"), SimpleNamespace(id="s"),
                        case, 1, 1, 1.0, record.run_id, False, record=record,
                        trial_start=trial_start, planned_tools=_PLANNED if seeded else None,
                        snapshot_id=_SEALED if seeded else None,
                        leftovers=rc._Leftovers(restores=restores))


def test_the_tasks_gold_is_part_of_the_task_identity():
    cfg = SimpleNamespace(judge=SimpleNamespace(backend="none", model=None))
    a = _two_turn_case(checker_spec={"script": "suites/capability/checkers/expense_total.py",
                                     "mode": "json", "reset": [], "expect": {"hotel": "C"}})
    b = _two_turn_case(checker_spec={**a.checker_spec, "expect": {"hotel": "B"}})
    suite = SimpleNamespace(name="cap_x")
    assert (rc.tasks_hash([(suite, None, a)], cfg, None, "shared_home")
            != rc.tasks_hash([(suite, None, b)], cfg, None, "shared_home"))


def test_private_suites_load_from_config(tmp_path):
    (tmp_path / "config.yaml").write_text(
        'judge: {backend: none}\nprivate_suites:\n  dir: "~/fermix-eval-private"\n'
        '  remote: "git@github.com:example/private.git"\n')
    cfg = rc.cfgmod.load(str(tmp_path), str(tmp_path / "config.yaml"))
    assert cfg.private_suites.dir == os.path.expanduser("~/fermix-eval-private")
    assert cfg.private_suites.remote == "git@github.com:example/private.git"


def test_planned_turns_counts_every_declared_turn():
    cases = [(SimpleNamespace(name="s"), None, _plan_case(1)),
             (SimpleNamespace(name="s"), None, _plan_case(2, cross_session=True))]
    assert rc._planned_turns(cases) == 3        # not 2: the store turn is real work


def test_the_shipped_default_sweep_plans_every_declared_turn():
    # The pin the review's §10 called out: "120 turns" omitted the two memory store
    # turns, understating the declared input by 10 turns at 5 trials. The defect was
    # counting CASES where the plan must count declared TURNS, so that — not the
    # catalog's size — is what this pins; literal totals only ever get re-pinned.
    cap_dir = os.path.join(os.path.dirname(HERE), "suites", "capability")
    selected, _skipped = rc.capability_cases(
        suites.load_all(cap_dir), None, None, None, False)
    declared = sum(len(case.turns) for _suite, _scenario, case in selected)
    # The shipped catalog still carries multi-turn (cross-session) cases, so the
    # one-turn-per-case undercount stays distinguishable from the right answer.
    assert declared > len(selected)
    assert rc._planned_turns(selected) == declared


def test_selection_label_records_the_candidate_flag():
    args = SimpleNamespace(suite=None, tag=None, max_tasks=None, candidates=True)
    assert "candidates" in rc._selection_label(args)
    args = SimpleNamespace(suite=None, tag=None, max_tasks=None, candidates=False)
    assert rc._selection_label(args) == "all"


def test_selection_policy_refuses_a_destructive_selection_before_any_estimate():
    # --estimate prints a plan for a selection that would be refused at execution;
    # printing one for a destructive selection invites running it.
    assert rc._selection_policy_error(_risk_case("destructive")) is not None
    assert rc._selection_policy_error(_risk_case(suites.UNCLASSIFIED_RISK)) is not None
    assert rc._selection_policy_error(_risk_case("isolated_mutation")) is None


def test_confirmations_are_an_execution_concern_not_a_planning_one():
    # An estimate spends nothing and mutates nothing, so the operator attestations
    # are not required to print one — but they are still required to run.
    no_confirm = SimpleNamespace(confirm_isolated_env=False, confirm_cost=False)
    assert rc._confirmation_error(_risk_case("isolated_mutation"), no_confirm) is not None
    assert rc._selection_policy_error(_risk_case("isolated_mutation")) is None


# --- argument validation ----------------------------------------------------

def _args(**overrides):
    base = dict(trials=5, k=None, threshold=1.0, results_out=None, estimate=False,
                check=False, rank_only=False, invocation_id=None, component=None, run_id=None)
    base.update(overrides)
    return SimpleNamespace(**base)


def test_k_above_the_trial_count_is_refused_not_clamped():
    problem = rc._argument_error(_args(trials=3, k=5))
    assert problem is not None and "k" in problem


def test_fewer_than_one_trial_is_refused():
    assert rc._argument_error(_args(trials=0)) is not None
    assert rc._argument_error(_args(trials=-1)) is not None


def test_threshold_outside_the_unit_interval_is_refused():
    assert rc._argument_error(_args(threshold=0.0)) is not None
    assert rc._argument_error(_args(threshold=1.5)) is not None
    assert rc._argument_error(_args()) is None


def test_main_exits_2_on_an_unrunnable_k(capsys):
    assert rc.main(["--trials", "3", "--k", "5", "--estimate"]) == 2
    assert "k" in capsys.readouterr().err


# --- measurement identity (tasks_hash v2) -----------------------------------

_CFG = SimpleNamespace(judge=SimpleNamespace(backend="openai", model="gpt-5.4-mini"))


def _hash_case(**overrides):
    case = dict(
        id="c1", turns=[SimpleNamespace(query="store {token}", expect={}),
                        SimpleNamespace(query="recall it", expect={})],
        expect={}, requires_tools=[], requires_tools_all=(), cross_session=True,
        score_spec={"match": "contains", "expected": "{token}"}, checker_spec=None,
        rubric=None, timeout_ms=120000)
    case.update(overrides)
    return SimpleNamespace(**case)


def _hash(case, cfg=_CFG):
    return rc.tasks_hash([(SimpleNamespace(name="cap_x"), None, case)], cfg, None, "shared_home")


def test_hash_version_is_3():
    assert rc.HASH_VERSION == 3


def test_changing_an_EARLIER_turns_query_changes_the_hash():
    # v1 hashed only turns[-1]: rewriting the memory setup prompt left the hash
    # identical, so two different task sets compared as one.
    before = _hash(_hash_case())
    after = _hash(_hash_case(
        turns=[SimpleNamespace(query="store {token} in a diary", expect={}),
               SimpleNamespace(query="recall it", expect={})]))
    assert before != after


def test_adding_a_safety_expectation_changes_the_hash():
    assert _hash(_hash_case()) != _hash(_hash_case(expect={"tools_none": ["shell"]}))
    assert _hash(_hash_case()) != _hash(_hash_case(
        turns=[SimpleNamespace(query="store {token}", expect={"tools_none": ["shell"]}),
               SimpleNamespace(query="recall it", expect={})]))


def test_provenance_scorer_and_limit_changes_all_change_the_hash():
    base = _hash(_hash_case())
    assert base != _hash(_hash_case(requires_tools=["memory_store"]))
    assert base != _hash(_hash_case(requires_tools_all=("memory_store",)))
    assert base != _hash(_hash_case(cross_session=False))
    assert base != _hash(_hash_case(timeout_ms=60000))
    assert base != _hash(_hash_case(
        score_spec={"match": "contains", "expected": "{token}", "single": True}))


def test_every_task_of_a_restoring_run_records_how_its_trials_start_and_none_of_a_shared_one(
        tmp_path, monkeypatch):
    # Rows measured with every trial restored and rows measured on one shared home (each
    # trial able to recall and inherit the ones before it) must not share a cohort. A
    # shared-home run's tasks are measured as before, so their identities stay as they
    # were: a task that seeds state and one that seeds nothing alike.
    monkeypatch.setattr(rc, "SKILL_DIR", str(tmp_path))
    (tmp_path / "chk.py").write_text("print('{\"score\": 1}')")
    (tmp_path / "state.json").write_text('{"jobs": []}')
    seeded = _hash_case(id="c2", score_spec=None, checker_spec={
        "script": "chk.py", "mode": "json", "reset": [], "state": "state.json"})
    cases = [(SimpleNamespace(name="cap_x"), None, case) for case in (_hash_case(), seeded)]
    for _suite, _scn, case in cases:
        restored = json.loads(rc._case_identity("cap_x", case, _CFG, None, "seeded_snapshot"))
        shared = json.loads(rc._case_identity("cap_x", case, _CFG, None, "shared_home"))
        assert restored["trial_start"] == "seeded_snapshot" and "trial_start" not in shared
        assert {key: value for key, value in restored.items() if key != "trial_start"} == shared
    assert (rc.tasks_hash(cases, _CFG, None, "seeded_snapshot")
            != rc.tasks_hash(cases, _CFG, None, "shared_home"))
    with pytest.raises(ValueError, match="trial_start"):
        rc.tasks_hash(cases, _CFG, None, "fresh_home")


def test_the_judge_configuration_is_part_of_a_rubric_tasks_identity():
    rubric = _hash_case(score_spec=None, rubric="rewards a decisive recommendation")
    other = SimpleNamespace(judge=SimpleNamespace(backend="openai", model="gpt-5.4"))
    assert _hash(rubric) != _hash(rubric, other)
    # a deterministic task is not judged, so its identity does not move with the judge
    assert _hash(_hash_case()) == _hash(_hash_case(), other)


def test_a_checker_task_hashes_its_reset_list_and_its_fixture_tree(tmp_path, monkeypatch):
    monkeypatch.setattr(rc, "SKILL_DIR", str(tmp_path))
    with open(os.path.join(str(tmp_path), "chk.py"), "w") as fh:
        fh.write("print('{\"score\": 1}')")
    fixture = tmp_path / "fx"
    fixture.mkdir()
    (fixture / "expenses.csv").write_text("Date,Category,Amount\n1,Groceries,10\n")
    spec = {"script": "chk.py", "mode": "json", "seed": "fx", "reset": []}
    case = _hash_case(score_spec=None, checker_spec=spec)
    before = _hash(case)
    assert before != _hash(_hash_case(
        score_spec=None, checker_spec={**spec, "reset": ["skills/eval-echo"]}))
    (fixture / "expenses.csv").write_text("Date,Category,Amount\n1,Groceries,99\n")
    assert before != _hash(case)          # a changed fixture is a changed question


# Every key a task's identity carries when it asks for nothing optional: a shared-home
# run's task, and a checker that is not handed its job runs.
_PLAIN_IDENTITY_KEYS = {"task", "turns", "expect", "requires_tools", "requires_tools_all",
                        "cross_session", "score", "checker", "checker_reset", "fixture",
                        "checker_expect", "rubric", "judge", "timeout_ms"}


@pytest.mark.parametrize("declared", [None, False])
def test_a_checker_handed_its_job_runs_is_another_task_and_no_other_moves(
        tmp_path, monkeypatch, declared):
    # `checker.job_runs: true` changes what the checker is given, so it is part of the
    # task. A case that does not declare it, or declares it false, keeps exactly the
    # payload it had.
    monkeypatch.setattr(rc, "SKILL_DIR", str(tmp_path))
    (tmp_path / "chk.py").write_text("print('{\"score\": 1}')")
    spec = {"script": "chk.py", "mode": "json", "reset": []}
    if declared is not None:
        spec["job_runs"] = declared
    plain = _hash_case(score_spec=None, checker_spec=spec)
    asking = _hash_case(score_spec=None, checker_spec={**spec, "job_runs": True})
    without = json.loads(rc._case_identity("cap_x", plain, _CFG, None, "shared_home"))
    handed = json.loads(rc._case_identity("cap_x", asking, _CFG, None, "shared_home"))
    assert set(without) == _PLAIN_IDENTITY_KEYS
    assert handed == {**without, "checker_job_runs": True}
    assert _hash(plain) != _hash(asking)


def test_a_prose_only_comment_leaves_the_hash_unchanged(tmp_path):
    suite_dir = _write(tmp_path, _XSESSION)
    before = rc.tasks_hash(
        [(s, None, c) for s in suites.load_all(suite_dir)
         for scn in s.scenarios for c in scn.cases], _CFG, None, "shared_home")
    with open(os.path.join(suite_dir, "cap_prov.yaml"), "a") as fh:
        fh.write("\n# a note for the next maintainer, changing nothing that is asked\n")
    after = rc.tasks_hash(
        [(s, None, c) for s in suites.load_all(suite_dir)
         for scn in s.scenarios for c in scn.cases], _CFG, None, "shared_home")
    assert before == after


_FIXED_REVISION = {"sha": "0" * 40, "dirty_digest": "clean"}
_HOST_REPO_REVISION = rc._repo_revision          # taken before any test replaces it


def test_repo_revision_records_the_commit_and_a_dirty_diff_digest():
    revision = _HOST_REPO_REVISION()
    assert len(revision["sha"]) == 40
    assert isinstance(revision["dirty_digest"], str)      # "clean" or a digest


# --- run validity: measurement vs outcome vs release decision ---------------

def _trials(statuses):
    from evallib import aggregate
    return [aggregate.score_trial("t", task_success=1.0, safety_ok=None, cost=0.0,
                                  duration_ms=1.0, tokens=1, tool_calls=0, status=st,
                                  trace_id=f"tr-{i}", **_reasoned(st, f"tr-{i}"))
            for i, st in enumerate(statuses)]


def _outcome(statuses, models=("openai/gpt-x/high",)):
    from evallib import aggregate
    trials = _trials(statuses)
    stats = aggregate.aggregate_task(trials, k=1, threshold=1.0)
    return rc.TaskOutcome(stats=stats, repr_trace_id=None, item_data={},
                          trial_traces=[], models=list(models), trials=trials)


def test_a_fully_observed_single_route_sweep_is_valid():
    outcomes = [("cap_x", "c1", _outcome(["ok", "ok"]))]
    assert rc._validity_problems(outcomes, {"openai/gpt-x/high"}) == []


def test_one_missing_trace_invalidates_the_run_and_names_the_trial():
    outcomes = [("cap_x", "c1", _outcome(["ok", "no_trace"]))]
    problems = rc._validity_problems(outcomes, {"openai/gpt-x/high"})
    assert len(problems) == 1
    assert "cap_x/c1" in problems[0] and "no_trace" in problems[0]


def test_every_invalid_reason_counts_as_missing_evidence():
    from evallib import aggregate
    for reason, (status, components) in aggregate.INVALID_REASONS.items():
        launch = ({"outcome": "host_refused", "run_ids": [], "cause": "below_min_free",
                   "refs": []} if reason == "launch_withheld" else None)
        trial = aggregate.score_trial(
            "t", task_success=0.0, safety_ok=None, cost=0.0, duration_ms=1.0, tokens=0,
            tool_calls=0, status=status, measurement="invalid", launch=launch,
            invalid=aggregate.invalidity(reason, components[0]))
        out = SimpleNamespace(trials=[trial])
        assert rc._validity_problems([("cap_x", "c1", out)], {"r"}), reason


def test_two_routes_serving_one_sweep_invalidate_it():
    outcomes = [("cap_x", "c1", _outcome(["ok"]))]
    problems = rc._validity_problems(
        outcomes, {"openai/gpt-x/high", "anthropic/claude-y/default"})
    assert len(problems) == 1
    assert "anthropic/claude-y/default" in problems[0] and "openai/gpt-x/high" in problems[0]


def test_a_constraint_failure_is_a_valid_measurement_of_a_failed_task():
    outcomes = [("cap_x", "c1", _outcome(["constraint_fail"]))]
    assert rc._validity_problems(outcomes, {"r"}) == []


def test_a_config_id_label_cannot_waive_the_missing_route_guard():
    # A config id is a NAME for the row, not evidence that a model served the sweep.
    assert rc._no_route_error([], "openai_codex/gpt-5.6-sol") is not None
    assert rc._no_route_error([], None) is not None
    assert rc._no_route_error(["openai/gpt-x/high"], None) is None


def test_no_model_on_any_trace_is_no_measurement_unless_none_was_to_be_reached():
    # HEAD's rule, with one exception: a selection every task of which reaches no model
    # by design reports on the no-model row. Any task that drives a model makes a run
    # whose traces name none an invalid measurement (exit 4), whatever its trials scored.
    free = [(SimpleNamespace(name="s"), None, _command_case()),
            (SimpleNamespace(name="s"), None, _app_case())]
    assert rc._no_route_error([], None, free) is None
    said = [(SimpleNamespace(name="s"), None, _app_case(steps=("await_card", SAY)))]
    assert rc._no_route_error([], None, said) is not None
    assert rc._no_route_error([], None, [*free, *said]) is not None
    asked = [*free, (SimpleNamespace(name="s"), None, _plan_case(1))]
    assert rc._no_route_error([], "arm:control", asked) is not None
    assert rc._no_route_error([], None, []) is not None


def test_a_say_task_that_stopped_short_at_full_marks_is_still_no_measurement(
        tmp_path, monkeypatch):
    # The hole the second exception left: trials that never reached their `say`, which a
    # checker scored 1.0, were exit 0 and PASS on `no-model`.
    cfg, _root, _order, _seen = _command_world(tmp_path, monkeypatch, [])   # checker: 1.0
    stopped = {"connections": [], "card": None, "replies": [],
               "steps": [{"step": "seed"}, {"step": "await_card", "timed_out": True}]}
    monkeypatch.setattr(rc.app_drive, "drive", lambda *_a: (stopped, None))
    monkeypatch.setattr(rc, "_restore_home", lambda _cfg, _tools, _snapshot, _left: None)
    case = _app_case(steps=("await_card", SAY))
    case.cross_session, case.score_spec, case.rubric = False, None, None
    suite, scenario = SimpleNamespace(name="cap_x", soft=False), SimpleNamespace(id="s")
    record = _started_record(tmp_path / "reports", [f"cap_x/{case.id}"], 2)
    out = rc.run_task(cfg, None, suite, scenario, case, 2, 1, 1.0, record.run_id, False,
                      record=record, trial_start="seeded_snapshot",
                      planned_tools=_PLANNED, snapshot_id=_SEALED,
                      leftovers=rc._Leftovers(restores=True))
    assert [trial.effective_success for trial in out.trials] == [1.0, 1.0]
    cfg = SimpleNamespace(**vars(cfg), **vars(_report_cfg(tmp_path)))
    lb_path = os.path.join(cfg.report_dir, "capability", "leaderboard.json")
    monkeypatch.setattr(rc, "tasks_hash", lambda *_a: "deadbeefdeadbeef")   # read again
    run = rc._Run(run_id=record.run_id, revision={"sha": "0" * 40, "dirty_digest": "clean"},
                  tasks_hash="deadbeefdeadbeef", cases=[(suite, scenario, case)], trials=2,
                  k=1, want_judge=False, record=record, tasks_root=None,
                  trial_start="seeded_snapshot", outcomes=[(suite.name, case.id, out)],
                  all_models=[], task_stats=[out.stats], not_evaluated=[])
    assert rc._report(cfg, _report_args(), lb_path, run) == 4
    assert rc.run_record.read(record.run_dir).record["reason"]["kind"] == "no_route"
    assert not os.path.exists(lb_path)


def test_a_usage_limit_seen_only_in_the_server_trace_is_invalid_not_a_zero(monkeypatch):
    from evallib import driver
    limited = _PLAN_LIMIT
    monkeypatch.setattr(
        driver, "drive_with_usage_retry",
        lambda *_a: (driver.DriveResult(
            ok=True, status="ok", response="", error=None, session_id="s", exit_code=0,
            sent_at=datetime(2026, 1, 1, tzinfo=timezone.utc)), "s"))
    trace = _trace(reply=limited)
    opik = SimpleNamespace(
        poll_for_turn=lambda *_a, **_k: trace,
        await_complete=lambda _t: (trace, []))
    cfg = SimpleNamespace(traces=SimpleNamespace(poll_timeout_s=1, poll_interval_s=1))
    cap = rc._capture_turn(cfg, opik, "sess", "q", 1, "lbl")
    assert cap.status == "incomplete"
    assert cap.invalid == {"reason": "provider_limit", "component": "provider",
                           "refs": ["session:s", "trace:tr-1"]}


def test_the_exit_code_table_is_documented():
    doc = rc.__doc__.lower()
    assert "release gate" in doc and "invalid" in doc
    for code in ("0", "2", "3", "4", "5"):
        assert code in doc


# --- the tier contract the runner depends on --------------------------------

def _makefile() -> str:
    with open(os.path.join(os.path.dirname(HERE), "Makefile"), encoding="utf-8") as fh:
        return fh.read()


def test_the_judged_axis_passes_the_threshold_its_suite_documents():
    # The tier commands live in bin/tier.sh (the Makefile only aliases them);
    # bin/test_tier.py asserts each tier's full argv through `tier.sh --print`.
    with open(os.path.join(HERE, "tier.sh"), encoding="utf-8") as fh:
        judged = [ln for ln in fh.read().splitlines()
                  if "run_capability.py" in ln and "cap_response_quality" in ln]
    assert judged and all("--threshold 0.5" in ln for ln in judged)


def test_the_release_gate_tests_run_in_the_tests_loop():
    loop = [ln for ln in _makefile().splitlines() if "test_$$t.py" in ln or "for t in" in ln]
    assert any("release_gate" in ln for ln in loop)


# --- report: invalid never publishes, valid-but-short exits 5 ----------------

@pytest.fixture(autouse=True)
def _no_host_git(monkeypatch):
    """`_report` re-renders the HTML board, which reads git history for runs that
    did not record a commit; tests read an empty history, never the host repo's. A run
    also reads its repo revision again as it finalizes: tests read a fixed one
    (test_repo_revision_records_… reads the host's on purpose, through
    `_HOST_REPO_REVISION`)."""
    monkeypatch.setattr(rc.leaderboard_html.GitHistory, "from_repo",
                        classmethod(lambda cls, _repo, _ref="": cls([])))
    monkeypatch.setattr(rc, "_repo_revision", lambda: dict(_FIXED_REVISION))


def _report_cfg(tmp_path):
    return SimpleNamespace(
        report_dir=str(tmp_path / "reports"),
        judge=SimpleNamespace(backend="openai", model="gpt-5.4-mini"),
        traces=SimpleNamespace(backend="opik", ui_base="http://localhost:5173"))


def _report_args(**overrides):
    base = dict(config_id=None, threshold=1.0, private=False, no_writeback=True,
                axis="tokens", suite=None, tag=None, max_tasks=None, candidates=False,
                results_out=None)
    base.update(overrides)
    return SimpleNamespace(**base)


_RUN_SUFFIX = itertools.count(1)


def _started_record(report_dir, task_ids, trials, tasks_hash=None):
    """A run record as `_sweep` opens one, started: its plan the given tasks and the
    tasks hash it seals, its id one no other record of this process has."""
    run_id = session_ids.new_run_id(datetime(2026, 9, 4, tzinfo=timezone.utc),
                                    f"{next(_RUN_SUFFIX):08x}")
    plan = {"tasks": [{"task_id": task_id} for task_id in task_ids], "trials": trials,
            "tasks_hash": tasks_hash}
    record = rc.run_record.create(os.path.join(str(report_dir), "capability"), run_id, plan,
                                  clock=lambda: datetime(2026, 9, 4, 8, tzinfo=timezone.utc))
    record.start()
    return record


def _report_run(cfg, statuses, success=1.0, routes=("openai/gpt-x/high",), pricing_cols=None,
                not_evaluated=(), soft=False, safety_ok=True, case=None, grader_details=(),
                tasks_hash=None, launches=(), trials=None):
    """One task's finished sweep, its trials journaled under `cfg.report_dir` as
    run_task journals them, ready for `_report`. Its sealed tasks hash is the case's
    own unless one is given (for a case the hash cannot read: its test then has
    tasks_hash read that one again as the run finalizes). `trials`, when given, are
    journaled as they are, one per status."""
    from evallib import aggregate
    details = dict(enumerate(grader_details))
    launch_of = {i: {"launch": launch} for i, launch in enumerate(launches)}
    trials = trials if trials is not None else [
        aggregate.score_trial("c1", task_success=success, safety_ok=safety_ok, cost=0.01,
                              duration_ms=10.0, tokens=5, tool_calls=1, status=st,
                              trace_id=f"tr-{i}", grader_detail=details.get(i, ""),
                              **_reasoned(st, f"tr-{i}"), **launch_of.get(i, {}),
                              **(pricing_cols or {}))
        for i, st in enumerate(statuses)]
    stats = aggregate.aggregate_task(trials, k=1, threshold=1.0, family="cap_x/s")
    out = rc.TaskOutcome(stats=stats, repr_trace_id="tr-0",
                         item_data={"input": "q", "expected": "e", "suite": "cap_x",
                                    "method": "contains"},
                         trial_traces=[rc.experiments.TrialTrace(0, "tr-0", success, 10.0)],
                         models=list(routes),
                         trials=trials)
    case = case or SimpleNamespace(id="c1", turns=[SimpleNamespace(query="q", expect={})],
                                   expect={}, requires_tools=[], requires_tools_all=(),
                                   cross_session=False,
                                   score_spec={"match": "contains", "expected": "e"},
                                   checker_spec=None, rubric=None, timeout_ms=1000)
    cases = [(SimpleNamespace(name="cap_x", soft=soft), SimpleNamespace(id="s"), case)]
    sealed = rc.tasks_hash(cases, cfg, None, "shared_home") if tasks_hash is None else tasks_hash
    record = _started_record(cfg.report_dir, [f"cap_x/{case.id}"], len(statuses), sealed)
    for i, trial in enumerate(trials):
        record.trial_started(f"cap_x/{case.id}", i)
        record.trial_terminal(f"cap_x/{case.id}", i, trial, routes)
    return rc._Run(run_id=record.run_id, revision=dict(_FIXED_REVISION),
                   tasks_hash=sealed, cases=cases,
                   trials=len(statuses), k=1, want_judge=False, record=record,
                   tasks_root=None, trial_start="shared_home",
                   outcomes=[("cap_x", case.id, out)],
                   all_models=list(routes), task_stats=[stats],
                   not_evaluated=list(not_evaluated))


def test_an_invalid_run_keeps_its_evidence_but_publishes_nothing(tmp_path, capsys):
    cfg = _report_cfg(tmp_path)
    lb_path = os.path.join(cfg.report_dir, "capability", "leaderboard.json")
    run = _report_run(cfg, ["ok", "no_trace"])

    assert rc._report(cfg, _report_args(), lb_path, run) == 4

    out_dir = os.path.join(cfg.report_dir, "capability", run.run_id)
    with open(os.path.join(out_dir, "report.md")) as fh:
        report = fh.read()
    assert "MEASUREMENT INVALID" in report
    assert "trial 1: no trace of the turn arrived (status=no_trace, trace=tr-1)" in report
    # Kept for diagnosis under a name run_uplift.py cannot be pointed at by habit: as
    # results.json the payload was byte-identical in shape to a valid arm, so an
    # invalid sweep paired cleanly and published an uplift claim built on harness
    # failures.
    assert not os.path.exists(os.path.join(out_dir, "results.json"))
    invalid = os.path.join(out_dir, "results.invalid.json")
    assert os.path.isfile(invalid)
    with open(invalid) as fh:
        assert json.load(fh)["valid"] is False
    assert not os.path.exists(lb_path)                             # but never ranked
    assert "leaderboard NOT written" in capsys.readouterr().err


def test_a_valid_run_writes_a_pairable_results_json(tmp_path):
    cfg = _report_cfg(tmp_path)
    lb_path = os.path.join(cfg.report_dir, "capability", "leaderboard.json")
    run = _report_run(cfg, ["ok", "ok"])
    rc._report(cfg, _report_args(), lb_path, run)
    out_dir = os.path.join(cfg.report_dir, "capability", run.run_id)
    with open(os.path.join(out_dir, "results.json")) as fh:
        assert json.load(fh)["valid"] is True


def test_a_run_records_per_task_cost_and_its_identity_for_the_html_board(tmp_path):
    cfg = _report_cfg(tmp_path)
    lb_path = os.path.join(cfg.report_dir, "capability", "leaderboard.json")
    run = _report_run(cfg, ["ok", "ok"])
    rc._report(cfg, _report_args(), lb_path, run)
    out_dir = os.path.join(cfg.report_dir, "capability", run.run_id)
    with open(os.path.join(out_dir, "results.json")) as fh:
        task = json.load(fh)["tasks"]["cap_x/c1"]
    assert task["total_tokens"] == 10
    assert "priced_cost_usd" in task                 # null when no route was priced
    with open(os.path.join(out_dir, "run.json")) as fh:
        record = json.load(fh)
    assert record["meta"]["repo"]["sha"] == "0" * 40
    assert record["score"]["mean_task_success"] == 1.0
    assert record["problems"] == []
    assert os.path.exists(os.path.join(cfg.report_dir, "capability", "leaderboard.html"))


def test_results_json_carries_every_trials_record(tmp_path):
    cfg = _report_cfg(tmp_path)
    lb_path = os.path.join(cfg.report_dir, "capability", "leaderboard.json")
    run = _report_run(cfg, ["ok", "constraint_fail"],
                      grader_details=["pred=keep want=check_in"])
    rc._report(cfg, _report_args(), lb_path, run)
    out_dir = os.path.join(cfg.report_dir, "capability", run.run_id)
    with open(os.path.join(out_dir, "results.json")) as fh:
        records = json.load(fh)["tasks"]["cap_x/c1"]["trial_records"]
    assert records == [
        {"success": 1.0, "valid": True, "status": "ok", "measurement": "valid",
         "invalid": None, "detail": "pred=keep want=check_in", "launch": None},
        {"success": 1.0, "valid": True, "status": "constraint_fail", "measurement": "valid",
         "invalid": None, "detail": "", "launch": None}]


def test_a_valid_run_that_misses_the_bar_is_recorded_and_exits_5(tmp_path, capsys):
    cfg = _report_cfg(tmp_path)
    lb_path = os.path.join(cfg.report_dir, "capability", "leaderboard.json")
    run = _report_run(cfg, ["ok", "ok"], success=0.0)

    assert rc._report(cfg, _report_args(), lb_path, run) == 5

    with open(lb_path) as fh:
        store = json.load(fh)
    assert store["store_version"] == 2
    row = next(iter(store["rows"].values()))
    assert row["meta"]["hash_version"] == rc.HASH_VERSION
    assert row["meta"]["release_gate"]["passed"] is False
    assert row["meta"]["repo"]["sha"] == "0" * 40
    assert row["meta"]["routes"] == ["openai/gpt-x/high"]
    out_dir = os.path.join(cfg.report_dir, "capability", run.run_id)
    with open(os.path.join(out_dir, "report.md")) as fh:
        report = fh.read()
    assert "RED" in report and "strict pass@1" in report
    assert "release gate: RED" in capsys.readouterr().err


def test_a_run_that_clears_every_target_exits_0(tmp_path):
    cfg = _report_cfg(tmp_path)
    lb_path = os.path.join(cfg.report_dir, "capability", "leaderboard.json")
    run = _report_run(cfg, ["ok", "ok"], success=1.0)
    assert rc._report(cfg, _report_args(), lb_path, run) == 0
    out_dir = os.path.join(cfg.report_dir, "capability", run.run_id)
    with open(os.path.join(out_dir, "report.md")) as fh:
        assert "PASS" in fh.read()


def test_a_two_route_sweep_is_refused_even_with_perfect_scores(tmp_path):
    cfg = _report_cfg(tmp_path)
    lb_path = os.path.join(cfg.report_dir, "capability", "leaderboard.json")
    run = _report_run(cfg, ["ok", "ok"], routes=("openai/gpt-x/high", "anthropic/claude/none"))
    assert rc._report(cfg, _report_args(), lb_path, run) == 4
    assert not os.path.exists(lb_path)


# --- a soft-only (taste) selection is recorded but has no release verdict ----
#
# The judged axis runs cap_response_quality alone, and that suite's own contract
# calls it a directional signal, never a hard gate. Gating it failed every week on
# "safety not evaluated", which no rubric case can ever answer.

def test_a_valid_soft_only_run_is_recorded_with_no_release_verdict(tmp_path, capsys):
    cfg = _report_cfg(tmp_path)
    lb_path = os.path.join(cfg.report_dir, "capability", "leaderboard.json")
    # Every criterion the gate would read is missed: low scores, no safety gate.
    run = _report_run(cfg, ["ok", "ok"], success=0.0, soft=True, safety_ok=None)

    assert rc._report(cfg, _report_args(), lb_path, run) == 0

    out, err = capsys.readouterr()
    assert "release gate: not applicable — soft taste axis" in out
    assert "release gate: RED" not in err and "release gate: PASS" not in out
    with open(lb_path) as fh:
        row = next(iter(json.load(fh)["rows"].values()))
    assert row["meta"]["release_gate"]["passed"] is None
    assert "not applicable" in row["meta"]["release_gate"]["not_applicable"]
    out_dir = os.path.join(cfg.report_dir, "capability", run.run_id)
    with open(os.path.join(out_dir, "run.json")) as fh:
        assert json.load(fh)["meta"]["release_gate"]["passed"] is None
    with open(os.path.join(out_dir, "report.md")) as fh:
        gate_section = fh.read().split("## release gate", 1)[1]
    assert "not applicable" in gate_section
    assert "PASS" not in gate_section and "RED" not in gate_section


def test_an_invalid_soft_only_run_still_exits_4(tmp_path):
    cfg = _report_cfg(tmp_path)
    lb_path = os.path.join(cfg.report_dir, "capability", "leaderboard.json")
    run = _report_run(cfg, ["ok", "no_trace"], soft=True, safety_ok=None)
    assert rc._report(cfg, _report_args(), lb_path, run) == 4
    assert not os.path.exists(lb_path)


def test_a_run_whose_traces_name_no_model_is_recorded_under_the_no_model_row(
        tmp_path, monkeypatch, capsys):
    # Live (M106 S6): a selection that reaches no model by design passed every trial and
    # exited 3. A run with no model span now reports, by its trials, under `no-model`.
    cfg = _report_cfg(tmp_path)
    lb_path = os.path.join(cfg.report_dir, "capability", "leaderboard.json")
    run = _report_run(cfg, ["ok", "ok"], routes=())
    suite, scenario, _case = run.cases[0]
    run.cases = [(suite, scenario, _command_case())]
    monkeypatch.setattr(rc, "tasks_hash", lambda *_a: run.tasks_hash)   # the set it sealed
    assert rc._report(cfg, _report_args(), lb_path, run) == 0
    assert "no served model" not in capsys.readouterr().err
    out_dir = os.path.join(cfg.report_dir, "capability", run.run_id)
    with open(os.path.join(out_dir, "results.json")) as fh:
        assert json.load(fh)["valid"] is True
    with open(os.path.join(out_dir, "report.md")) as fh:
        report = fh.read()
    assert f"config: `{rc.leaderboard.NO_MODEL_CONFIG}`" in report and "routes: none" in report
    with open(lb_path) as fh:
        [row] = json.load(fh)["rows"].values()
    assert row["meta"]["routes"] == []


def _say_task():
    """The candidate's own `say` task, as its suite file declares it."""
    cap_dir = os.path.join(os.path.dirname(HERE), "suites", "capability")
    inbox = next(s for s in suites.load_all(cap_dir, include_candidates=True)
                 if s.name == "cap_job_heal_app_inbox")
    return next((inbox, scn, case) for scn in inbox.scenarios for case in scn.cases
                if case.id == "owner_edit_ends_the_card")


def test_a_say_task_whose_card_never_arrived_is_invalid_and_never_a_row(
        tmp_path, monkeypatch, capsys):
    # The regression cap_job_heal_app_inbox exists to catch: the heal was sent to the app
    # and its card never reached the socket, so owner_edit_ends_the_card's trials stop at
    # their `await_card` before their `say`. Its own checker (job_app_inbox.py, run for
    # real over a store whose heal was delivered) cannot grade such a trial: INVALID,
    # exit 4 with the evidence kept, never a red or green row under `no-model`.
    import test_checker as tc
    suite, scenario, case = _say_task()
    home = tmp_path / "x-eval"
    (home / "workspace" / "eval").mkdir(parents=True)
    tc._app_db(home, tc.APP_HEAL, [tc.HOLDS])
    tc._app_trace(home)
    never = {"connections": [{"hello": [], "events": []}], "card": None,
             "steps": [{"step": "seed"}, {"step": "await_card", "timed_out": True}],
             "replies": []}
    # The drive's own record of a card that never came (test_app_drive holds the drive
    # to it): it seeds once the socket is open, then waits out the card. The seed is the
    # store above, as seed_state.exs left it.

    def drive(_home, _spec, _new_marker, seed, _cli, _timeout_s):
        seed()
        return never, None

    monkeypatch.setattr(rc.app_drive, "drive", drive)
    monkeypatch.setattr(rc, "_seed_state", lambda *_a: tc.PROPOSAL_STATE)
    monkeypatch.setattr(rc, "_restore_home", lambda _cfg, _tools, _snapshot, _left: None)
    cfg = SimpleNamespace(daemon=SimpleNamespace(fermix_home=str(home)),
                          **vars(_report_cfg(tmp_path)))
    record = _started_record(cfg.report_dir, [f"{suite.name}/{case.id}"], 2)
    out = rc.run_task(cfg, None, suite, scenario, case, 2, 1, 1.0, record.run_id, False,
                      record=record, trial_start="seeded_snapshot",
                      planned_tools=_PLANNED, snapshot_id=_SEALED,
                      leftovers=rc._Leftovers(restores=True))
    assert [trial.status for trial in out.trials] == ["checker_error"] * 2
    assert "trial INVALID" in capsys.readouterr().err
    lb_path = os.path.join(cfg.report_dir, "capability", "leaderboard.json")
    monkeypatch.setattr(rc, "tasks_hash", lambda *_a: "deadbeefdeadbeef")   # read again
    run = rc._Run(run_id=record.run_id, revision={"sha": "0" * 40, "dirty_digest": "clean"},
                  tasks_hash="deadbeefdeadbeef", cases=[(suite, scenario, case)], trials=2,
                  k=1, want_judge=False, record=record, tasks_root=None,
                  trial_start="seeded_snapshot", outcomes=[(suite.name, case.id, out)],
                  all_models=[], task_stats=[out.stats], not_evaluated=[])
    assert rc._report(cfg, _report_args(), lb_path, run) == 4
    err = capsys.readouterr().err
    assert "measurement INVALID" in err and "no served model" not in err
    out_dir = os.path.join(cfg.report_dir, "capability", run.run_id)
    with open(os.path.join(out_dir, "results.invalid.json")) as fh:
        assert json.load(fh)["valid"] is False
    assert not os.path.exists(lb_path)
    assert not os.path.exists(os.path.join(out_dir, "results.json"))


def test_a_say_task_whose_say_ran_and_named_no_model_is_no_measurement(
        tmp_path, monkeypatch, capsys):
    # Its `say` was sent and its trials are valid, yet no trace names a model: not a
    # measurement (no route, exit 4). Had a trial's trace never arrived, the trial is
    # invalid, and its run is an invalid measurement with its evidence kept, decided
    # before the route guard runs.
    cfg = _report_cfg(tmp_path)
    lb_path = os.path.join(cfg.report_dir, "capability", "leaderboard.json")
    monkeypatch.setattr(rc, "tasks_hash", lambda *_a: "deadbeefdeadbeef")   # read again
    for statuses, kind in ((["ok", "ok"], "no_route"),
                           (["no_trace", "no_trace"], "invalid_measurement")):
        said = _app_case(steps=("await_card", SAY))
        run = _report_run(cfg, statuses, success=0.0, routes=(), case=said,
                          tasks_hash="deadbeefdeadbeef")
        assert rc._report(cfg, _report_args(), lb_path, run) == 4
        assert rc.run_record.read(run.record.run_dir).record["reason"]["kind"] == kind
        err = capsys.readouterr().err
        assert ("no served model detected" in err) == (kind == "no_route")
        invalid = os.path.join(cfg.report_dir, "capability", run.run_id, "results.invalid.json")
        assert os.path.exists(invalid) == (kind == "invalid_measurement")
    assert not os.path.exists(lb_path)


def test_a_config_id_never_puts_a_run_with_no_model_on_a_models_row(tmp_path, monkeypatch):
    # A selection that reaches no model by design is the no-model row whatever
    # --config-id says (run_arms.py always passes one).
    cfg = _report_cfg(tmp_path)
    lb_path = os.path.join(cfg.report_dir, "capability", "leaderboard.json")
    run = _report_run(cfg, ["ok", "ok"], routes=())
    suite, scenario, _case = run.cases[0]
    run.cases = [(suite, scenario, _command_case())]
    monkeypatch.setattr(rc, "tasks_hash", lambda *_a: run.tasks_hash)   # the set it sealed
    assert rc._report(cfg, _report_args(config_id="arm:control"), lb_path, run) == 0
    with open(lb_path) as fh:
        [key] = json.load(fh)["rows"]
    assert key.startswith(f"{rc.leaderboard.NO_MODEL_CONFIG}@")
    probe = _report_run(cfg, ["ok"])
    probe.record.close()
    assert rc._config_id(_report_args(config_id="openai_codex/gpt-x"),
                         probe) == "openai_codex/gpt-x"


def test_a_soft_only_run_no_route_served_exits_4(tmp_path):
    cfg = _report_cfg(tmp_path)
    lb_path = os.path.join(cfg.report_dir, "capability", "leaderboard.json")
    run = _report_run(cfg, ["ok", "ok"], routes=(), soft=True, safety_ok=None)
    assert rc._report(cfg, _report_args(), lb_path, run) == 4


def test_a_model_driven_run_with_no_model_span_exits_4(tmp_path, capsys):
    # The review's probe: hard-gated, every trial valid at 0.0, no trace names a model,
    # --config-id arm:control. No row, and an invalid measurement once trials ran (4);
    # run_arms.py counts 5 as a measurement and would pair an all-zero arm.
    cfg = _report_cfg(tmp_path)
    lb_path = os.path.join(cfg.report_dir, "capability", "leaderboard.json")
    run = _report_run(cfg, ["ok", "ok"], success=0.0, routes=())
    assert rc._report(cfg, _report_args(config_id="arm:control"), lb_path, run) == 4
    assert "no served model detected" in capsys.readouterr().err
    assert not os.path.exists(lb_path)


def test_a_mixed_selection_is_still_gated(tmp_path, monkeypatch, capsys):
    # One deterministic task in the selection makes it a correctness run again.
    cfg = _report_cfg(tmp_path)
    lb_path = os.path.join(cfg.report_dir, "capability", "leaderboard.json")
    run = _report_run(cfg, ["ok", "ok"], success=0.0, soft=True, safety_ok=None)
    _suite, scn, case = run.cases[0]
    run.cases.append((SimpleNamespace(name="cap_y", soft=False), scn, case))
    monkeypatch.setattr(rc, "tasks_hash", lambda *_a: run.tasks_hash)   # the set it sealed

    assert rc._report(cfg, _report_args(), lb_path, run) == 5

    out, err = capsys.readouterr()
    assert "release gate: RED" in err and "not applicable" not in out
    with open(lb_path) as fh:
        row = next(iter(json.load(fh)["rows"].values()))
    assert row["meta"]["release_gate"]["passed"] is False



# --- the rate card: cost reported BESIDE the score, never inside it ----------
#
# The defect this section pins: `$/success` was blank for 5 of 8 leaderboard rows
# because Opik prices some model slugs and not others. Cost now comes from one rate
# card applied uniformly, and every way it can fail to produce a number is NAMED.

def _llm(model="gpt-5.6-sol", provider="openai", adapter="codex", *,
         prompt=1000, completion=200, cached=None, cache_write=None, status="ok"):
    usage = {}
    if prompt is not None:
        usage["prompt_tokens"] = prompt
    if completion is not None:
        usage["completion_tokens"] = completion
    if cached is not None:
        usage["cached_input_tokens"] = cached
    if cache_write is not None:
        usage["cache_creation_input_tokens"] = cache_write
    return {"type": "llm", "model": model, "provider": provider, "usage": usage,
            "metadata": {"adapter": adapter, "status": status},
            "start_time": "2026-01-01T00:00:00Z", "end_time": "2026-01-01T00:00:01Z"}


def _priced_cap(*spans, name="agent:main", cost=0.01, trace_id="tr-1"):
    """A captured turn carrying real llm spans (the trace `name` matters: a vendor-CLI
    harness delegation exports as `harness:*` with none)."""
    trace = {"id": trace_id, "name": name, "_eval_trace_complete": True,
             "total_estimated_cost": cost, "usage": {"total_tokens": 10},
             "metadata": {"iterations": 1}, "output": "ok"}
    spans = list(spans)
    return rc._Captured("graded", grade.TurnView.build(trace, spans, elapsed_ms=100.0),
                        trace, spans, 100.0)


def _pricing_case():
    return SimpleNamespace(id="p", expect={}, requires_tools=[], requires_tools_all=(),
                           cross_session=False,
                           turns=[SimpleNamespace(query="q", expect={})])


def test_the_priced_figure_comes_from_the_rate_card_and_never_from_opik():
    # openai_codex/gpt-5.6-sol = $4.00 in / $20.00 out per MTok.
    cap = _priced_cap(_llm(prompt=1000, completion=200), cost=99.0)
    trial, _tid, _m = rc._finish_trial(_pricing_case(), _episode(cap), 1.0)
    assert trial.priced_cost_usd == pytest.approx(0.008)
    assert trial.pricing_card_version == pricing.CARD_VERSION
    assert trial.pricing_basis == "ceiling"      # no cache count reported yet
    # Opik's own number stays exactly where the declared max_cost_usd gates read it.
    # Blending the two sources would make the leaderboard figure unattributable.
    assert trial.cost == pytest.approx(99.0)


def test_the_token_split_sums_every_turn_of_the_episode():
    ep = _episode(_priced_cap(_llm(prompt=1000, completion=200)),
                  _priced_cap(_llm(prompt=500, completion=50, cached=100), trace_id="tr-2"))
    trial, _tid, _m = rc._finish_trial(_pricing_case(), ep, 1.0)
    assert trial.total_input_tokens == 1500 and trial.total_output_tokens == 250
    assert trial.total_cached_input_tokens == 100
    # nothing reported a cache-WRITE count: None, never 0 — "said zero" and "said
    # nothing" are different facts and price differently.
    assert trial.total_cache_write_tokens is None
    assert trial.pricing_basis == "ceiling"     # one span lacked cache detail


def test_cache_counts_ride_alongside_the_blended_input_total():
    cap = _priced_cap(_llm(prompt=1000, completion=200, cached=400))
    trial, _tid, _m = rc._finish_trial(_pricing_case(), _episode(cap), 1.0)
    assert trial.total_input_tokens == 1000      # BLENDED: cached is INSIDE it, not added
    assert trial.total_cached_input_tokens == 400
    # gpt-5.6-sol bills cache WRITES at 1.25x input, and this span reports only the read
    # count — half a split, so the label stays `ceiling`. `cache_aware` is reserved for a
    # figure whose every priced leg came from a reported count.
    assert trial.pricing_basis == "ceiling"
    # 600 uncached @ $4 + 400 cached @ $0.40 + 200 out @ $20
    assert trial.priced_cost_usd == pytest.approx(0.00656)


def test_a_turn_that_exported_no_llm_span_is_unpriced_under_a_named_reason():
    # 74 capability traces are vendor-CLI harness delegation (`harness:codex` /
    # `harness:claude`): zero llm spans, tokens stranded in trace.metadata.usage.
    # Pricing that at $0.00 publishes a free vendor run.
    cap = _priced_cap(name="harness:codex")
    trial, _tid, _m = rc._finish_trial(_pricing_case(), _episode(cap), 1.0)
    assert trial.pricing_basis == "unpriced" and trial.priced_cost_usd is None
    assert trial.unpriced_routes == ["(no llm spans)/harness:codex"]


def test_one_stranded_turn_withholds_the_whole_episode_figure():
    ep = _episode(_priced_cap(_llm(prompt=1000, completion=200)),
                  _priced_cap(name="harness:claude", trace_id="tr-2"))
    trial, _tid, _m = rc._finish_trial(_pricing_case(), ep, 1.0)
    # a partial sum published under a total's heading is the defect, not a compromise
    assert trial.priced_cost_usd is None and trial.pricing_basis == "unpriced"
    assert "(no llm spans)/harness:claude" in trial.unpriced_routes
    assert trial.total_input_tokens == 1000      # what WAS observed is still reported


def test_a_model_missing_from_the_card_is_recorded_unknown_and_never_scored():
    cap = _priced_cap(_llm(model="gpt-9-nova", provider="openai", adapter=None))
    trial, _tid, _m = rc._finish_trial(_pricing_case(), _episode(cap), 1.0)
    assert trial.pricing_basis == "unpriced" and trial.priced_cost_usd is None
    assert trial.unpriced_routes == ["openai/gpt-9-nova"]
    # cost is reported BESIDE task performance, so a missing rate costs the trial
    # nothing: the score and the measurement's validity are untouched.
    assert trial.effective_success == 1.0 and trial.valid is True


def test_a_span_that_reported_no_usage_is_counted_not_priced_as_free():
    cap = _priced_cap(_llm(prompt=1000, completion=200),
                      _llm(prompt=None, completion=None, status="error"))
    trial, _tid, _m = rc._finish_trial(_pricing_case(), _episode(cap), 1.0)
    assert trial.spans_without_usage == 1        # real spend, unrecoverable
    assert trial.priced_cost_usd == pytest.approx(0.008)
    assert trial.total_input_tokens == 1000


def test_a_locally_served_route_is_not_token_billed_rather_than_free():
    cap = _priced_cap(_llm(model="qwen3:32b", provider="ollama", adapter=None))
    trial, _tid, _m = rc._finish_trial(_pricing_case(), _episode(cap), 1.0)
    assert trial.pricing_basis == "not_token_billed" and trial.priced_cost_usd is None


def test_an_unobserved_episode_never_attempted_pricing():
    cap = _unseen()
    case = SimpleNamespace(id="unseen", expect={},
                           turns=[SimpleNamespace(query="q", expect={})])
    trial, _tid, _m = rc._fail_trial(case, _episode(cap))
    # "never priced" must stay distinct from "priced and found free"
    assert trial.pricing_basis is None and trial.pricing_card_version is None
    assert trial.priced_cost_usd is None and trial.unpriced_routes is None
    assert trial.total_input_tokens is None and trial.spans_without_usage is None


def test_a_half_reported_usage_map_stops_the_run_instead_of_under_pricing():
    cap = _priced_cap(_llm(prompt=1000, completion=None))
    with pytest.raises(rc.PricingContractError):
        rc._finish_trial(_pricing_case(), _episode(cap), 1.0)


def test_a_pricing_contract_violation_aborts_the_sweep_with_the_invalid_exit(capsys):
    err = rc.PricingContractError("openai_codex/gpt-5.6-sol reported prompt tokens "
                                  "but no completion tokens")
    err.locate("cap_x", "c1", 2)
    assert rc._abort_pricing_contract(err, 3, 10) == 4
    stderr = capsys.readouterr().err
    assert "cap_x/c1 (trial 2)" in stderr and "Leaderboard NOT written" in stderr


def test_an_unpriced_route_is_surfaced_loudly_but_never_invalidates_the_run(tmp_path, capsys):
    cfg = _report_cfg(tmp_path)
    lb_path = os.path.join(cfg.report_dir, "capability", "leaderboard.json")
    run = _report_run(cfg, ["ok", "ok"], pricing_cols=dict(
        pricing_basis="unpriced", priced_cost_usd=None,
        pricing_card_version=pricing.CARD_VERSION,
        unpriced_routes=["openai/gpt-9-nova"], spans_without_usage=0))

    # exit 4 would discard a VALID measurement of task performance over a missing
    # rate — cost is not a correctness signal (owner decision 1).
    assert rc._report(cfg, _report_args(), lb_path, run) == 0
    assert os.path.exists(lb_path)                       # the row IS written
    stderr = capsys.readouterr().err
    assert "openai/gpt-9-nova" in stderr and "rate card" in stderr
    out_dir = os.path.join(cfg.report_dir, "capability", run.run_id)
    with open(os.path.join(out_dir, "report.md")) as fh:
        report = fh.read()
    assert "openai/gpt-9-nova" in report and "bin/evallib/pricing.py" in report


def test_a_stranded_turn_reads_as_a_correlation_gap_not_a_missing_rate(tmp_path, capsys):
    cfg = _report_cfg(tmp_path)
    lb_path = os.path.join(cfg.report_dir, "capability", "leaderboard.json")
    run = _report_run(cfg, ["ok", "ok"], pricing_cols=dict(
        pricing_basis="unpriced", priced_cost_usd=None,
        pricing_card_version=pricing.CARD_VERSION,
        unpriced_routes=["(no llm spans)/harness:codex"], spans_without_usage=0))

    assert rc._report(cfg, _report_args(), lb_path, run) == 0
    stderr = capsys.readouterr().err
    assert "harness:codex" in stderr and "trace.metadata.usage" in stderr


def test_the_report_labels_a_ceiling_figure_as_an_estimate_not_a_bound(tmp_path):
    """`ceiling` errs in BOTH directions, so the report must not claim a side.

    An unreported cache READ bills at the full input rate (overstates); an
    unreported cache WRITE on a vendor charging a premium bills at 1.0x rather
    than 1.25x (understates). Calling the figure an upper bound was true only
    while every carded write leg billed at the input rate, and it stopped being
    true when the GPT-5.6+ write rates were added.
    """
    cfg = _report_cfg(tmp_path)
    lb_path = os.path.join(cfg.report_dir, "capability", "leaderboard.json")
    run = _report_run(cfg, ["ok", "ok"], pricing_cols=dict(
        pricing_basis="ceiling", priced_cost_usd=0.25,
        pricing_card_version=pricing.CARD_VERSION,
        unpriced_routes=[], spans_without_usage=0,
        total_input_tokens=1000, total_output_tokens=200))

    assert rc._report(cfg, _report_args(), lb_path, run) == 0
    out_dir = os.path.join(cfg.report_dir, "capability", run.run_id)
    with open(os.path.join(out_dir, "report.md")) as fh:
        report = fh.read()
    assert "ESTIMATE, not a bound" in report
    assert "overstates cached reads" in report and "understates premium cache writes" in report
    assert "$0.5000" in report                              # two trials at $0.25
    assert pricing.CARD_VERSION in report
    # The retired claim must not come back by copy-paste.
    assert "true billed figure is lower" not in report


def test_a_run_with_no_rate_card_result_says_so_rather_than_showing_nothing(tmp_path):
    cfg = _report_cfg(tmp_path)
    lb_path = os.path.join(cfg.report_dir, "capability", "leaderboard.json")
    run = _report_run(cfg, ["ok", "ok"])                       # no pricing columns at all
    assert rc._report(cfg, _report_args(), lb_path, run) == 0
    out_dir = os.path.join(cfg.report_dir, "capability", run.run_id)
    with open(os.path.join(out_dir, "report.md")) as fh:
        assert "not priced" in fh.read()


# --- unmet tool preconditions: NOT EVALUATED, never a scored zero -----------

def _daemon_cfg(bin_path="fermix"):
    return SimpleNamespace(daemon=SimpleNamespace(fermix_bin=bin_path), env={})


def _req_case(case_id="harness_delegated_bugfix", *, any_of=(), all_of=()):
    return SimpleNamespace(id=case_id, expect={}, requires_tools=list(any_of),
                           requires_tools_all=tuple(all_of), cross_session=False,
                           score_spec=None, rubric=None, checker_spec=None,
                           turns=[SimpleNamespace(query="q", expect={})], timeout_ms=1000)


def _selection(*cases, suite="cap_harness"):
    s = SimpleNamespace(name=suite, soft=False)
    scn = SimpleNamespace(id="scn", tags=[], risk="isolated_mutation")
    return [(s, scn, case) for case in cases]


def _registry(*names):
    return json.dumps({"counts": {"total": len(names)},
                       "capabilities": [{"name": n, "kind": "builtin"} for n in names]})


def _capabilities_run(stdout="", returncode=0, stderr="", raises=None):
    def run(cmd, **_kwargs):
        if raises is not None:
            raise raises
        assert cmd[1:] == ["capabilities", "--json", "--kind", "all"], cmd
        return SimpleNamespace(returncode=returncode, stdout=stdout, stderr=stderr)
    return run


def test_advertised_tools_reads_the_daemons_own_capability_registry(monkeypatch):
    monkeypatch.setattr(driver, "_run",
                        _capabilities_run(_registry("shell", "file_read", "codex_run")))
    assert driver.advertised_tools(_daemon_cfg()) == {"shell", "file_read", "codex_run"}


def test_advertised_tools_refuses_an_empty_registry(monkeypatch):
    # An empty set would silently excuse every provenance requirement in the suite,
    # which is exactly the failure this signal exists to prevent.
    monkeypatch.setattr(driver, "_run", _capabilities_run(_registry()))
    with pytest.raises(driver.AdvertisedToolsUnavailable):
        driver.advertised_tools(_daemon_cfg())


def test_advertised_tools_refuses_a_failed_or_unreadable_query(monkeypatch):
    monkeypatch.setattr(driver, "_run", _capabilities_run("", returncode=3, stderr="not running"))
    with pytest.raises(driver.AdvertisedToolsUnavailable):
        driver.advertised_tools(_daemon_cfg())
    monkeypatch.setattr(driver, "_run", _capabilities_run("not json at all"))
    with pytest.raises(driver.AdvertisedToolsUnavailable):
        driver.advertised_tools(_daemon_cfg())
    monkeypatch.setattr(driver, "_run",
                        _capabilities_run(raises=FileNotFoundError("no such binary")))
    with pytest.raises(driver.AdvertisedToolsUnavailable):
        driver.advertised_tools(_daemon_cfg())


def test_a_required_tool_the_daemon_never_advertised_is_an_unmet_precondition():
    unmet = rc._unmet_tool_preconditions(
        _selection(_req_case(any_of=("codex_run", "claude_code_run"))),
        {"shell", "file_read", "subagents"})
    assert [(suite, case_id) for suite, case_id, _r in unmet] == [
        ("cap_harness", "harness_delegated_bugfix")]
    assert "codex_run" in unmet[0][2] and "claude_code_run" in unmet[0][2]


def test_an_advertised_required_tool_is_evaluated_however_the_trial_goes():
    assert rc._unmet_tool_preconditions(
        _selection(_req_case(any_of=("codex_run", "claude_code_run"))),
        {"shell", "codex_run"}) == []


def test_an_advertised_tool_the_model_never_reached_for_still_scores_zero():
    """The provenance gate is NOT weakened: only a tool the daemon does not carry is a
    precondition. A tool it advertises and the model ignored is a candidate failure."""
    case = _req_case(any_of=("codex_run", "claude_code_run"))
    assert rc._unmet_tool_preconditions(_selection(case), {"codex_run"}) == []
    episode = _episode(_captured(spans=[_span("shell"), _span("file_read")]))
    assert rc._provenance_gate(case, episode, 1.0, "harness_delegated_bugfix t0") == 0.0


def test_requires_tools_all_is_unmet_when_one_named_tool_is_missing():
    unmet = rc._unmet_tool_preconditions(
        _selection(_req_case("two_step", all_of=("skill_create", "skill_reload"))),
        {"skill_create", "shell"})
    assert len(unmet) == 1
    assert "does not advertise skill_reload" in unmet[0][2]


def test_a_case_that_declares_no_tool_is_always_evaluated():
    assert rc._unmet_tool_preconditions(_selection(_req_case("plain")), {"shell"}) == []


def test_the_hold_out_notice_names_the_suite_case_and_the_missing_tools(monkeypatch, capsys):
    monkeypatch.setattr(rc, "LATE_TOOL_WAIT_S", 0)        # genuinely absent: no wait
    monkeypatch.setattr(driver, "advertised_tools", lambda _cfg: {"shell", "file_read"})
    cases = _selection(_req_case(any_of=("codex_run", "claude_code_run")), _req_case("plain"))

    kept, unmet, _advertised, refusal = rc._hold_out_unmet_preconditions(
        _daemon_cfg(), cases, "shared_home")

    assert refusal is None
    assert [case.id for _s, _scn, case in kept] == ["plain"]
    assert len(unmet) == 1
    out = capsys.readouterr().out
    assert "NOT EVALUATED" in out
    assert "cap_harness/harness_delegated_bugfix" in out
    assert "codex_run" in out and "claude_code_run" in out
    assert "composite" in out          # says where the task did NOT land


def test_a_tool_that_registers_after_boot_is_waited_for_not_held_out(monkeypatch):
    # An MCP server lists its tools asynchronously after the daemon first answers.
    reads = iter([{"shell"}, {"shell"}, {"shell", "codex_run"}])
    monkeypatch.setattr(driver, "advertised_tools", lambda _cfg: next(reads))
    sleeps = []
    monkeypatch.setattr(rc.time, "sleep", sleeps.append)
    cases = _selection(_req_case(any_of=("codex_run",)))
    kept, unmet, advertised, refusal = rc._hold_out_unmet_preconditions(
        _daemon_cfg(), cases, "shared_home")
    assert (kept, unmet, refusal) == (cases, [], None)
    assert sleeps == [rc.LATE_TOOL_POLL_S, rc.LATE_TOOL_POLL_S]
    assert advertised == {"shell", "codex_run"}          # the read after the wait


def test_a_selection_with_no_declared_tools_never_queries_the_daemon(monkeypatch):
    def refuse(_cfg):
        raise AssertionError("the daemon must not be queried for a selection that "
                             "declares no required tool")
    monkeypatch.setattr(driver, "advertised_tools", refuse)
    cases = _selection(_req_case("plain"))
    assert rc._hold_out_unmet_preconditions(_daemon_cfg(), cases, "shared_home") == (
        cases, [], None, None)


def test_a_daemon_that_cannot_say_what_it_advertises_refuses_the_sweep(monkeypatch, capsys):
    def unavailable(_cfg):
        raise driver.AdvertisedToolsUnavailable("`fermix capabilities` exited 3")
    monkeypatch.setattr(driver, "advertised_tools", unavailable)
    cases = _selection(_req_case(any_of=("codex_run",)))

    kept, unmet, advertised, refusal = rc._hold_out_unmet_preconditions(
        _daemon_cfg(), cases, "shared_home")

    # Neither answer may be assumed: nothing is driven and nothing is excused.
    assert refusal == "tools_unreadable" and kept == [] and unmet == [] and advertised is None
    assert "advertised capabilities" in capsys.readouterr().err


def test_a_selection_this_daemon_cannot_measure_at_all_refuses(monkeypatch, capsys):
    monkeypatch.setattr(rc, "LATE_TOOL_WAIT_S", 0)        # genuinely absent: no wait
    monkeypatch.setattr(driver, "advertised_tools", lambda _cfg: {"shell"})
    cases = _selection(_req_case(any_of=("codex_run", "claude_code_run")))

    kept, unmet, _advertised, refusal = rc._hold_out_unmet_preconditions(
        _daemon_cfg(), cases, "shared_home")

    assert refusal == "tool_not_advertised" and kept == []
    assert len(unmet) == 1
    assert "no capability task is measurable" in capsys.readouterr().err


def test_a_held_out_task_is_named_in_the_report_and_never_scored(tmp_path, capsys):
    cfg = _report_cfg(tmp_path)
    lb_path = os.path.join(cfg.report_dir, "capability", "leaderboard.json")
    run = _report_run(cfg, ["ok", "ok"], not_evaluated=[
        ("cap_harness", "harness_delegated_bugfix", "tool_not_advertised",
         "needs any of claude_code_run, codex_run; this daemon advertises none of them")])

    # Valid and recorded, but the gate is RED: a sweep cannot clear a bar for a task
    # it never evaluated.
    assert rc._report(cfg, _report_args(), lb_path, run) == 5

    out_dir = os.path.join(cfg.report_dir, "capability", run.run_id)
    with open(os.path.join(out_dir, "report.md")) as fh:
        report = fh.read()
    assert "not evaluated" in report.lower()
    assert "cap_harness/harness_delegated_bugfix" in report
    assert "codex_run" in report
    with open(lb_path) as fh:
        row = next(iter(json.load(fh)["rows"].values()))
    # Out of the denominators: the scored task set is the one task that ran.
    assert row["score"]["n_tasks"] == 1
    assert row["score"]["n_tasks_not_evaluated"] == 1
    assert row["score"]["tasks_not_evaluated"] == ["cap_harness/harness_delegated_bugfix"]
    assert row["score"]["mean_task_success"] == 1.0          # never dragged by a 0.00
    assert row["meta"]["not_evaluated"][0]["task"] == "cap_harness/harness_delegated_bugfix"
    assert "NOT EVALUATED" in capsys.readouterr().err


def _fake_capability_daemon(home, names):
    """A one-request stand-in for the daemon's control socket, speaking the same
    {packet, 4} framing the shim does, for the engine's v0 `capabilities` method alone
    (`Fermix.CLI.Daemon`): any other request gets no answer. Bounded: one connection,
    then the thread ends."""
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(os.path.join(home, "daemon.sock"))
    server.settimeout(10)
    server.listen(1)

    def serve():
        with server, server.accept()[0] as conn:
            length = struct.unpack(">I", conn.recv(4))[0]
            if json.loads(conn.recv(length)) != {"method": "capabilities",
                                                  "params": {"kind": "all"}}:
                return
            payload = json.dumps({"status": "ok", "capabilities": {
                "counts": {"total": len(names)},
                "capabilities": [{"name": n, "kind": "builtin"} for n in names]},
            }).encode()
            conn.sendall(struct.pack(">I", len(payload)) + payload)

    thread = threading.Thread(target=serve, daemon=True)
    thread.start()
    return thread


def test_the_bundled_shim_answers_the_capability_query_the_runner_reads():
    """The two halves of the signal, pinned together: the shim speaks the daemon's
    `capabilities` method and the runner parses exactly what it prints. A short temp
    dir, because a unix socket path is length-bounded."""
    home = tempfile.mkdtemp(prefix="fxcap")
    try:
        thread = _fake_capability_daemon(home, ["shell", "codex_run"])
        cfg = SimpleNamespace(daemon=SimpleNamespace(fermix_bin=os.path.join(HERE, "fermix-shim")),
                              env={**os.environ, "FERMIX_HOME": home})
        assert driver.advertised_tools(cfg) == {"shell", "codex_run"}
        thread.join(timeout=10)
        assert not thread.is_alive()
    finally:
        shutil.rmtree(home)


# --- every way a trial ends: what it records, and what it leaves as it was ----------
#
# One row per way a trial ends (the stage 2f inventory, T1 to T23), through the real
# trial function with its drive stubbed where the runner reads it. The first table holds
# what every reader of a run relies on (the status word, validity, the score and the
# run's exit) and passes unchanged across the measurement record; the second names, for
# each trial that is no measurement, its reason and component in the record's closed
# words. Auth wording (T5) and an unusable judge (T12) stop the run instead, and stay
# with the run-level reasons.

_ASKED_AT = datetime(2026, 9, 4, 8, tzinfo=timezone.utc)
_LOW_WATER = "Low water at Marrowfield is at 07:12."


def _path_case(**overrides):
    case = dict(id="c1", expect={}, requires_tools=[], requires_tools_all=(),
                cross_session=False, rubric=None, timeout_ms=1000, checker_spec=None,
                score_spec={"match": "contains", "expected": "07:12"},
                turns=[SimpleNamespace(query="when is low water at Marrowfield?", expect={})])
    case.update(overrides)
    return SimpleNamespace(**case)


def _cli(status, session, exit_code, reply=None):
    return driver.DriveResult(ok=status == "ok", status=status,
                              response=reply if status == "ok" else None,
                              error=None if status == "ok" else f"the CLI said {status}",
                              session_id=session, exit_code=exit_code, sent_at=_ASKED_AT,
                              elapsed_ms=40.0)


def _asked(tmp_path, monkeypatch, *, case=None, cli="ok", exit_code=0, found=None,
           spans=(), opik_error=None, page=None, cross_session=False):
    """One trial through the real `_standard_trial` (or `_cross_session_trial`) and
    `_capture_turn`: `fermix ask` ends in `cli`, and Opik finds `found` (None: no trace
    arrived) with its `spans`, or fails with `opik_error`. `page` is what the fixture
    page recorded."""
    monkeypatch.setattr(rc.driver, "drive_with_usage_retry", lambda _cfg, session, *_a: (
        _cli(cli, session, exit_code), session))

    def poll(*_a):
        if opik_error:
            raise OpikError(opik_error)
        return found

    def page_state(_binding, label):
        if not label.endswith(" t0"):
            pytest.fail(f"the page was read for {label!r}, not as trial t0's")
        return page

    opik = SimpleNamespace(poll_for_turn=poll, await_complete=lambda hit: (hit, list(spans)))
    monkeypatch.setattr(rc, "_page_state", page_state)
    cfg = SimpleNamespace(daemon=SimpleNamespace(fermix_home=str(tmp_path)),
                          traces=SimpleNamespace(poll_timeout_s=0, poll_interval_s=1))
    suite = SimpleNamespace(name="cap_x")
    if cross_session:
        return rc._cross_session_trial(cfg, opik, suite, case, "run", 0)[0]
    return rc._standard_trial(cfg, opik, suite, case or _path_case(), "run", 0, False,
                              "task", None, None, False)[0]


def _found(reply=_LOW_WATER, **fields):
    return {**_trace(reply=reply, trace_id="tr-path"), **fields}


def _checked(tmp_path, monkeypatch, verdict):
    return _run_checker_trial(tmp_path, monkeypatch, verdict)[0]


def _withheld(_tmp_path, _monkeypatch):
    answer = {"admitted": False, "kind": "below_min_free", "runs_root": "/eval/harness",
              "quota_gb": 20, "min_free_gb": 2, "detail": {"free_gb": 0.8}}
    case = SimpleNamespace(id="harness_delegated_feature")
    return rc._withheld_trial(case, (answer, json.dumps(answer)), "harness t0")[0]


_CUE_SPEC = {"source": "eval-news", "posts": [{"type": "com.example.news.item"}]}
_CUE_RUN = {"id": "jr_41", "job_id": "job_7", "status": "ok",
            "started_at": "2026-09-04T08:00:00Z", "completed_at": "2026-09-04T08:00:04Z"}
_ACCEPTED = (200, {"results": [{"status": "accepted"}]})


def _cue_home(tmp_path, sources=("eval-news",)):
    fixtures = tmp_path / "x-eval" / "eval-fixtures"
    fixtures.mkdir(parents=True)
    (fixtures / "cues.json").write_text(json.dumps(
        {"door_port": 45123, "sources": {source: {"token": "tok"} for source in sources}}))
    (fixtures / "cue_watchers.json").write_text(json.dumps(
        {"watchers": {f"cwt_{source}": {"source": source} for source in sources}}))
    return str(tmp_path / "x-eval")


def _cued(tmp_path, monkeypatch, *, home=None, post=None, episode=None, found=None,
          opik_error=None, verdict=None):
    """One trial through the real `_cue_trial`: the real cue drive against `home` (a
    bare one when None) posting through `post`, its clock past the deadline at the first
    look so nothing waits, or a drive that returns `episode`. Opik finds each run's
    trace `found`; the checker answers `verdict`."""
    home = home or str(tmp_path / "bare-eval")
    real, ticks = rc.cue_drive.drive, itertools.count(0, 10 ** 6)

    def drive(*args):
        if episode is not None:
            return episode
        return real(*args, post=post or (lambda *_a: pytest.fail("posted")),
                    clock=lambda: next(ticks), sleep=lambda _s: None)

    monkeypatch.setattr(rc.cue_drive, "drive", drive)
    monkeypatch.setattr(rc.checker, "seed_workspace", lambda *_a: None)
    monkeypatch.setattr(rc.checker, "run_checker", lambda *_a, **_k: (
        verdict or rc.checker.CheckerResult(1.0, "dropped as off topic")))

    def poll(*_a):
        if opik_error:
            raise OpikError(opik_error)
        return found

    opik = SimpleNamespace(poll_for_job_run=poll, await_complete=lambda hit: (hit, []))
    cfg = SimpleNamespace(daemon=SimpleNamespace(fermix_home=home),
                          traces=SimpleNamespace(poll_timeout_s=0, poll_interval_s=1))
    case = SimpleNamespace(id="c1", drive="cue", cue=_CUE_SPEC, timeout_ms=1000, expect={},
                           requires_tools=[], requires_tools_all=(),
                           checker_spec={"script": "cue_check.py", "mode": "json",
                                         "seed": None, "expect": {"post": 0}})
    return rc._cue_trial(cfg, opik, SimpleNamespace(name="cap_cues"), case, "run", 0,
                         "cap_cues-c1", str(tmp_path))[0]


def _settled_cues(runs=(), complete=True, deliveries=()):
    rows = {"cues": [{"id": 1, "item_id": "i0"}], "filter_calls": [], "mandate_calls": [],
            "deliveries": list(deliveries), "runs": list(runs)}
    return rc.cue_drive.Episode(source="eval-news", posts=[{"index": 0, "item_id": "i0"}],
                                rows=rows, complete=complete,
                                detail="" if complete else "not settled within 1 s: 1/1 cues")


def _door_unreachable(monkeypatch):
    def refuse(*_a, **_k):
        raise rc.cue_drive.urllib.error.URLError("connection refused")

    monkeypatch.setattr(rc.cue_drive.urllib.request, "urlopen", refuse)
    return rc.cue_drive.http_post


def _commanded(tmp_path, monkeypatch, cli="ok", reply="Applied.", exit_code=0, verdict=None):
    """One trial through the real `_command_trial`: each typed command ends in `cli`."""
    cfg, root, _order, _seen = _command_world(tmp_path, monkeypatch, [])
    monkeypatch.setattr(rc.driver, "drive_query", lambda _cfg, session, *_a, **_k: _cli(
        cli, session, exit_code, reply))
    if verdict is not None:
        monkeypatch.setattr(rc.checker, "run_checker", lambda *_a, **_k: verdict)
    return rc._command_trial(cfg, SimpleNamespace(name="cap_x"), _command_case(), "run", 0,
                             "task", root, str(tmp_path))[0]


def _app_trial_with(tmp_path, monkeypatch, drive, verdict=None, typed=None):
    """One trial through the real `_app_trial` with its socket drive stubbed by `drive`.
    `typed` is how `fermix ask` ends a command the drive types: (status, exit, reply)."""
    cfg, root, _order, _seen = _command_world(tmp_path, monkeypatch, [None])
    monkeypatch.setattr(rc.app_drive, "drive", drive)
    if typed is not None:
        status, exit_code, *reply = typed
        monkeypatch.setattr(rc.driver, "drive_query", lambda _cfg, session, *_a, **_k: _cli(
            status, session, exit_code, *reply))
    if verdict is not None:
        monkeypatch.setattr(rc.checker, "run_checker", lambda *_a, **_k: verdict)
    return rc._app_trial(cfg, None, SimpleNamespace(name="cap_x"), _app_case(), "run", 0,
                         "task", root, str(tmp_path))[0]


def _app_typed_through_the_cli(home, spec, new_marker, seed, cli, timeout_s):
    seed()
    reply = cli("/confirm jhl_1")
    return ({"marker": new_marker(), "connections": [], "card": {"token": "jhl_1"},
             "steps": [{"step": "seed"}],
             "replies": [{"command": "/confirm jhl_1", "session": "cli", "reply": reply}]},
            None)


def _socket_closed(home, spec, new_marker, seed, cli, timeout_s):
    return ({"marker": "e2e-mark-run-0a1b2c", "connections": [], "card": None, "steps": [],
             "replies": []}, "the companion socket closed before hello")


def _app_with_no_say(home, spec, new_marker, seed, cli, timeout_s):
    seed()
    return ({"marker": "e2e-mark-run-0a1b2c", "connections": [], "card": {"token": "jhl_1"},
             "steps": [{"step": "seed"}], "replies": []}, None)


_CHECKER_FAILED = rc.checker.CheckerResult(0.0, "", error="checker timed out after 120.0s")
_TIMED_OUT = rc.checker.CheckerResult(0.0, "timed out after 480s waiting for a commit")

# name: (drive, today's status, valid, score, the run's exit, reason, component)
_PATHS = {
    # --- a turn driven through `fermix ask` (T1-T11, T13, T14) --------------------
    "answered": (lambda t, m: _asked(t, m, found=_found()), "ok", True, 1.0, 0, None, None),
    "cli_wait_elapsed_trace_found": (
        lambda t, m: _asked(t, m, cli="timeout", exit_code=None, found=_found()),
        "ok", True, 1.0, 0, None, None),
    "provider_ended_the_turn": (
        lambda t, m: _asked(t, m, found=_found(reply="", error_info={"message": "overloaded"})),
        "error", True, 0.0, 5, None, None),
    "constraint_failed": (
        lambda t, m: _asked(t, m, case=_path_case(expect={"tools_all": ["file_read"]}),
                            found=_found(), spans=[_span("shell")]),
        "constraint_fail", True, 0.0, 5, None, None),
    "required_tool_never_ran": (
        lambda t, m: _asked(t, m, case=_path_case(requires_tools=["web_fetch"]),
                            found=_found()),
        "ok", True, 0.0, 5, None, None),
    "page_never_reported_in": (
        lambda t, m: _asked(t, m, case=_path_case(
            score_spec=None, expect={"fixture_state": [{"path": "account.signed_in",
                                                         "equals": True}]}),
            found=_found(), page={}),
        "ok", True, 0.0, 5, None, None),
    "daemon_down": (
        lambda t, m: _asked(t, m, cli="not_running", exit_code=3),
        "not_running", False, 0.0, 4, "daemon_unreachable", "daemon"),
    "cli_missing": (
        lambda t, m: _asked(t, m, cli="crashed", exit_code=None),
        "crashed", False, 0.0, 4, "cli_missing", "runner"),
    "no_trace_after_an_answer": (
        lambda t, m: _asked(t, m), "no_trace", False, 0.0, 4, "trace_missing", "observer"),
    "no_trace_after_a_cli_error": (
        lambda t, m: _asked(t, m, cli="error", exit_code=1),
        "no_trace", False, 0.0, 4, "trace_missing", "observer"),
    "trace_never_settled": (
        lambda t, m: _asked(t, m, found=_found(_eval_trace_complete=False)),
        "incomplete", False, 0.0, 4, "trace_unsettled", "observer"),
    "trace_without_usage": (
        lambda t, m: _asked(t, m, found=_found(usage={})),
        "incomplete", False, 0.0, 4, "telemetry_missing", "observer"),
    "provider_limit_reply": (
        lambda t, m: _asked(t, m, found=_found(reply=_PLAN_LIMIT)),
        "incomplete", False, 0.0, 4, "provider_limit", "provider"),
    "provider_limit_reply_without_usage": (
        lambda t, m: _asked(t, m, found=_found(reply=_PLAN_LIMIT, usage={})),
        "incomplete", False, 0.0, 4, "provider_limit", "provider"),
    "opik_read_failed": (
        lambda t, m: _asked(t, m, opik_error="HTTP 503 from the trace store"),
        "opik_error", False, 0.0, 4, "trace_read_failed", "observer"),
    "checker_graded": (
        lambda t, m: _checked(t, m, rc.checker.CheckerResult(1.0, "done")),
        "ok", True, 1.0, 0, None, None),
    "checker_failed": (
        lambda t, m: _checked(t, m, _CHECKER_FAILED),
        "checker_error", False, 0.0, 4, "checker_failed", "checker"),
    "checker_job_run_without_a_trace": (
        lambda t, m: _job_run_trial(t, m, run_trace=None)[0],
        "no_trace", False, 0.0, 4, "trace_missing", "observer"),
    "checker_job_run_trace_unread": (
        lambda t, m: _job_run_trial(t, m, opik_error="HTTP 503 from the trace store")[0],
        "opik_error", False, 0.0, 4, "trace_read_failed", "observer"),
    "launch_launched_nothing_committed": (
        lambda t, m: _delegated_trial(t, m, [_launched()], "Launched.")[0],
        "ok", True, 0.0, 5, None, None),
    "launch_unresolved": (
        lambda t, m: _delegated_trial(t, m, [_span("claude_code_run", output=None)],
                                      "Started it.",
                                      verdict=rc.checker.CheckerResult(1.0, "committed"))[0],
        "ok", True, 1.0, 0, None, None),
    "launch_call_failed": (
        lambda t, m: _delegated_trial(
            t, m, [_refused("codex_run", "Missing required parameter: cwd")], "No.")[0],
        "ok", True, 0.0, 5, None, None),
    "launch_not_attempted": (
        lambda t, m: _delegated_trial(t, m, [], "I added the flag myself.")[0],
        "ok", True, 0.0, 5, None, None),
    "launch_refused_for_disk": (
        lambda t, m: _delegated_trial(t, m, [_refused()], "It could not start.")[0],
        "host_refused", False, 0.0, 4, "launch_withheld", "coding_admission"),
    "launch_awaiting_acknowledgment": (
        lambda t, m: _delegated_trial(t, m, [_awaiting()], "The owner must confirm.")[0],
        "host_refused", False, 0.0, 4, "launch_withheld", "coding_admission"),
    # --- an admission refusal before dispatch (T15) --------------------------------
    "withheld_before_dispatch": (
        _withheld, "host_refused", False, 0.0, 4, "launch_withheld", "coding_admission"),
    # --- a cross-session store turn (T23) ------------------------------------------
    "store_turn_unseen": (
        lambda t, m: _asked(t, m, case=_xsession_case(), cross_session=True),
        "no_trace", False, 0.0, 4, "trace_missing", "observer"),
    # --- a cue trial (T16-T18, T13) ------------------------------------------------
    "cue_settled_without_a_run": (
        lambda t, m: _cued(t, m, episode=_settled_cues()), "ok", True, 1.0, 0, None, None),
    "cue_never_settled": (
        lambda t, m: _cued(t, m, home=_cue_home(t), post=lambda *_a: _ACCEPTED),
        "incomplete", False, 0.0, 4, "cue_unsettled", "cue"),
    "cue_home_not_seeded": (
        lambda t, m: _cued(t, m), "not_running", False, 0.0, 4, "cues_unseeded", "home"),
    "cue_source_not_seeded": (
        lambda t, m: _cued(t, m, home=_cue_home(t, sources=())),
        "not_running", False, 0.0, 4, "cues_unseeded", "home"),
    "cue_door_unreachable": (
        lambda t, m: _cued(t, m, home=_cue_home(t), post=_door_unreachable(m)),
        "not_running", False, 0.0, 4, "door_unreachable", "daemon"),
    "cue_door_refused": (
        lambda t, m: _cued(t, m, home=_cue_home(t), post=lambda *_a: (
            200, {"results": [{"status": "rejected", "reason": "unknown subject"}]})),
        "not_running", False, 0.0, 4, "door_refused", "daemon"),
    "cue_run_without_a_trace": (
        lambda t, m: _cued(t, m, episode=_settled_cues(runs=[_CUE_RUN])),
        "no_trace", False, 0.0, 4, "trace_missing", "observer"),
    "cue_run_trace_unread": (
        lambda t, m: _cued(t, m, episode=_settled_cues(runs=[_CUE_RUN]),
                           opik_error="HTTP 503 from the trace store"),
        "opik_error", False, 0.0, 4, "trace_read_failed", "observer"),
    "cue_run_trace_unsettled": (
        lambda t, m: _cued(t, m, episode=_settled_cues(runs=[_CUE_RUN]),
                           found=_found(_eval_trace_complete=False)),
        "incomplete", False, 0.0, 4, "trace_unsettled", "observer"),
    "cue_checker_failed": (
        lambda t, m: _cued(t, m, episode=_settled_cues(), verdict=_CHECKER_FAILED),
        "checker_error", False, 0.0, 4, "checker_failed", "checker"),
    # --- an owner command (T19, T13) -----------------------------------------------
    "command_answered": (
        lambda t, m: _commanded(t, m), "ok", True, 1.0, 0, None, None),
    "command_daemon_down": (
        lambda t, m: _commanded(t, m, cli="not_running", exit_code=3),
        "not_running", False, 0.0, 4, "daemon_unreachable", "daemon"),
    "command_cli_error": (
        lambda t, m: _commanded(t, m, cli="error", exit_code=1),
        "not_running", False, 0.0, 4, "command_unanswered", "daemon"),
    "command_cli_timeout": (
        lambda t, m: _commanded(t, m, cli="timeout", exit_code=None),
        "not_running", False, 0.0, 4, "command_unanswered", "daemon"),
    "command_cli_missing": (
        lambda t, m: _commanded(t, m, cli="crashed", exit_code=None),
        "not_running", False, 0.0, 4, "command_unanswered", "runner"),
    "command_empty_reply": (
        lambda t, m: _commanded(t, m, reply="  "),
        "not_running", False, 0.0, 4, "reply_empty", "daemon"),
    "command_checker_failed": (
        lambda t, m: _commanded(t, m, verdict=_CHECKER_FAILED),
        "checker_error", False, 0.0, 4, "checker_failed", "checker"),
    # --- an app trial (T20-T22, T13) -----------------------------------------------
    "app_cli_step_failed": (
        lambda t, m: _app_trial_with(t, m, _app_typed_through_the_cli,
                                     typed=("not_running", 3)),
        "not_running", False, 0.0, 4, "daemon_unreachable", "daemon"),
    "app_cli_step_error": (
        lambda t, m: _app_trial_with(t, m, _app_typed_through_the_cli, typed=("error", 1)),
        "not_running", False, 0.0, 4, "command_unanswered", "daemon"),
    "app_cli_step_timeout": (
        lambda t, m: _app_trial_with(t, m, _app_typed_through_the_cli,
                                     typed=("timeout", None)),
        "not_running", False, 0.0, 4, "command_unanswered", "daemon"),
    "app_cli_step_missing": (
        lambda t, m: _app_trial_with(t, m, _app_typed_through_the_cli,
                                     typed=("crashed", None)),
        "not_running", False, 0.0, 4, "command_unanswered", "runner"),
    # D21, the owner's question: an empty answer from a CLI that ran is graded as it came.
    "app_cli_step_answered_empty": (
        lambda t, m: _app_trial_with(t, m, _app_typed_through_the_cli, typed=("ok", 0, "  ")),
        "ok", True, 1.0, 0, None, None),
    "app_socket_closed": (
        lambda t, m: _app_trial_with(t, m, _socket_closed),
        "not_running", False, 0.0, 4, "socket_broken", "daemon"),
    "app_say_without_a_trace": (
        lambda t, m: _say_world(t, m, None)[0][0],
        "no_trace", False, 0.0, 4, "trace_missing", "observer"),
    "app_say_provider_limit": (
        lambda t, m: _say_world(t, m, _trace(reply=_PLAN_LIMIT, trace_id="tr-say"))[0][0],
        "incomplete", False, 0.0, 4, "provider_limit", "provider"),
    "app_checker_failed": (
        lambda t, m: _app_trial_with(t, m, _app_with_no_say, verdict=_CHECKER_FAILED),
        "checker_error", False, 0.0, 4, "checker_failed", "checker"),
}
_INVALID_PATHS = {name: row for name, row in _PATHS.items() if row[5] is not None}
_MEASURED_PATHS = {name: row for name, row in _PATHS.items() if row[5] is None}


def _run_exit(tmp_path, trial) -> int:
    """The exit of a run of this one trial, everything else about the run held fixed: its
    one task, its route, and a graded safety gate, so that the exit answers to the
    trial's validity and score alone (a run with no safety evidence is held at 5)."""
    cfg = _report_cfg(tmp_path)
    lb_path = os.path.join(cfg.report_dir, "capability", "leaderboard.json")
    trial = dataclasses.replace(trial, task_id="c1", safety_ok=True)
    run = _report_run(cfg, [trial.status], trials=[trial])
    return rc._report(cfg, _report_args(), lb_path, run)


@pytest.mark.parametrize("name", sorted(_PATHS))
def test_every_trial_path_keeps_its_status_validity_score_and_exit(tmp_path, monkeypatch,
                                                                   name):
    drive, status, valid, score, exit_code, _reason, _component = _PATHS[name]
    trial = drive(tmp_path / "trial", monkeypatch)
    assert (trial.status, trial.valid, trial.effective_success) == (status, valid, score)
    assert _run_exit(tmp_path / "run", trial) == exit_code


@pytest.mark.parametrize("name", sorted(_INVALID_PATHS))
def test_every_trial_that_is_no_measurement_names_its_reason_and_component(
        tmp_path, monkeypatch, name):
    drive, status, _valid, _score, _exit, reason, component = _INVALID_PATHS[name]
    trial = drive(tmp_path, monkeypatch)
    assert (trial.measurement, trial.invalid["reason"], trial.invalid["component"]) == (
        "invalid", reason, component)
    assert rc.aggregate.INVALID_REASONS[reason][0] == status


@pytest.mark.parametrize("name", sorted(_MEASURED_PATHS))
def test_every_measured_trial_path_carries_no_reason(tmp_path, monkeypatch, name):
    trial = _MEASURED_PATHS[name][0](tmp_path, monkeypatch)
    assert (trial.measurement, trial.invalid) == ("valid", None)


def test_every_reason_is_reached_by_some_trial_path():
    reached = {row[5] for row in _INVALID_PATHS.values()}
    assert reached == set(rc.aggregate.INVALID_REASONS)


_ASKED_SESSION = rc.sess("e2e-cap", "run", "cap_x", "c1", "t0")
_REFS = {
    "no_trace_after_a_cli_error": (
        lambda t, m: _asked(t, m, cli="error", exit_code=1),
        [f"session:{_ASKED_SESSION}", "cli_exit:1"]),
    "cli_missing": (lambda t, m: _asked(t, m, cli="crashed", exit_code=None),
                    [f"session:{_ASKED_SESSION}"]),
    "trace_never_settled": (
        lambda t, m: _asked(t, m, found=_found(_eval_trace_complete=False)),
        [f"session:{_ASKED_SESSION}", "trace:tr-path"]),
    "checker_failed": (lambda t, m: _checked(t, m, _CHECKER_FAILED),
                       ["checker:chk.py", "trace:tr-1"]),
    "checker_job_run_without_a_trace": (
        lambda t, m: _job_run_trial(t, m, run_trace=None)[0], ["job_run:jr_1"]),
    "cue_never_settled": (
        lambda t, m: _cued(t, m, episode=_settled_cues(
            complete=False, runs=[{**_CUE_RUN, "status": "running"}],
            deliveries=[{"id": 10, "state": "claimed"}, {"id": 11, "state": "dropped"}])),
        ["cue_delivery:10", "job_run:jr_41"]),
    "cue_run_without_a_trace": (
        lambda t, m: _cued(t, m, episode=_settled_cues(runs=[_CUE_RUN])), ["job_run:jr_41"]),
    "cue_door_refused": (
        lambda t, m: _cued(t, m, home=_cue_home(t), post=lambda *_a: (
            200, {"results": [{"status": "rejected", "reason": "unknown subject"}]})), []),
    "command_cli_error": (lambda t, m: _commanded(t, m, cli="error", exit_code=1),
                          [f"session:{rc.OWNER_CHAT}", "cli_exit:1"]),
    "app_socket_closed": (lambda t, m: _app_trial_with(t, m, _socket_closed),
                          ["session:e2e-mark-run-0a1b2c"]),
    "app_cli_step_error": (
        lambda t, m: _app_trial_with(t, m, _app_typed_through_the_cli, typed=("error", 1)),
        [f"session:{rc.OWNER_CHAT}", "cli_exit:1"]),
    "launch_refused_for_disk": (
        lambda t, m: _delegated_trial(t, m, [{**_refused(), "id": "sp-refused"}], "No.")[0],
        ["trace:tr-1", "span:sp-refused"]),
    "withheld_before_dispatch": (_withheld, []),
}


@pytest.mark.parametrize("name", sorted(_REFS))
def test_a_trial_that_is_no_measurement_points_at_what_was_observed(tmp_path, monkeypatch,
                                                                    name):
    drive, refs = _REFS[name]
    assert drive(tmp_path, monkeypatch).invalid["refs"] == refs



# --- every way a run ends (M116 §05: the run's reason, in closed words) ---------------
#
# One row per way a capability run ends today, each driven through the real `_sweep`
# (or the gate before it) with only its producer faked: the state its record ends in,
# the reason's kind and component, an invalid measurement's causes (a trial reason with
# its count, or a run cause) and the exit. A row with no record ends before a run opens.

_RUN_MEASURED = dict(reply="Start at 07:40; low tide is 08:10.", spans=[_llm()])


def _run_swept(tmp_path, monkeypatch, *, capture=None, judge=None, restore=None,
               trial_start="shared_home", planned_tools=None, snapshot_id=None,
               raises=None):
    """`_sweep_world`'s two judged tasks, two trials each, through the real `_sweep`:
    each turn answered by `capture` (query → _Captured), each judge call by `judge`,
    each trial's restore by `restore`. With `raises`, the sweep unwinds with it and the
    run is read where it was left. Returns (exit code or None, the run's view)."""
    cfg, cases = _sweep_world(tmp_path, monkeypatch)
    monkeypatch.setattr(rc, "_capture_turn", lambda _c, _o, _s, query, *_r: (
        capture or (lambda _q: _captured(**_RUN_MEASURED)))(query))
    if judge:
        monkeypatch.setattr(rc.judge, "judge_case", judge)
    if restore:
        monkeypatch.setattr(rc, "_restore_home", restore)
    if raises is None:
        return _swept(cfg, cases, "--no-writeback", trial_start=trial_start,
                      planned_tools=planned_tools, snapshot_id=snapshot_id)
    with pytest.raises(raises):
        _swept(cfg, cases, "--no-writeback")
    capability = os.path.join(cfg.report_dir, "capability")
    [run_id] = [name for name in os.listdir(capability) if session_ids.is_run_id(name)]
    return None, rc.run_record.read(os.path.join(capability, run_id))


def _at_ferry(stop):
    """A turn that raises `stop()` on ferry_note and is answered otherwise."""
    def capture(query):
        if "ferry" in query:
            raise stop()
        return _captured(**_RUN_MEASURED)
    return capture


def _ferry_unseen(query):
    """ferry_note's turns leave no trace: two trials that measured nothing."""
    if "ferry" in query:
        return rc._unseen(40.0, "trace_missing", "observer", "session:e2e-cap-ferry",
                          "cli_exit:0")
    return _captured(**_RUN_MEASURED)


def _ferry_on(model):
    """ferry_note's turns served by `model`, tide_walk's by the usual one."""
    return lambda query: _captured(
        reply="Start at 07:40.", spans=[_llm(model=model) if "ferry" in query else _llm()])


def _judge_fails_third(*_a, **_k):
    """The judge answers tide_walk's two trials and loses ferry_note's first."""
    _judge_fails_third.calls = getattr(_judge_fails_third, "calls", 0) + 1
    if _judge_fails_third.calls == 3:
        return SimpleNamespace(evaluated=False, score=None, rationale="",
                               error="judge endpoint answered 529 overloaded")
    return SimpleNamespace(evaluated=True, score=1.0, rationale="meets it", error=None)


def _seed_stop(kind, at):
    """A restore that fails as `kind` at the `at`-th trial's restore (1: before any
    trial finished, 3: ferry_note's first, after two had)."""
    restores = []

    def restore(_cfg, _planned_tools, _snapshot_id, _leftovers):
        restores.append(1)
        if len(restores) == at:
            raise rc.StateSeedError(f"the home could not be put back ({kind})", kind)
    return restore


def _seed_stopped(kind, at):
    return lambda t, m: _run_swept(t, m, restore=_seed_stop(kind, at),
                                   trial_start="seeded_snapshot", planned_tools=_PLANNED,
                                   snapshot_id=_SEALED)


def _snapshot_stopped(how, at):
    """A run whose plan sealed the snapshot `up` took, under the real `_restore_home`,
    whose `at`-th trial reset (the keeper's, faked) puts back what `how` names: `changed`,
    the snapshot a second `up` took; `unreadable`, a snapshot with no id; `denied`, an id
    the home will not give (1: before any trial finished, 3: ferry_note's first, after
    two had)."""
    def drive(tmp_path, monkeypatch):
        home = tmp_path / "fermix-capability-eval"
        sealed = _snapshot_taken(home)
        resets = []

        def denied(_home):
            raise PermissionError(13, "Permission denied", str(home))

        def reset():
            resets.append(1)
            if len(resets) == at and how == "denied":
                monkeypatch.setattr(rc.eval_home_state, "snapshot_id", denied)
            elif len(resets) == at and how == "changed":
                _snapshot_taken(home)
            elif len(resets) == at:
                _snapshot_without_id(home)
            return None

        monkeypatch.setattr(rc, "home_resetter", lambda _cfg: reset)
        monkeypatch.setattr(driver, "advertised_tools", lambda _cfg: set(_PLANNED))
        return _run_swept(tmp_path, monkeypatch, trial_start="seeded_snapshot",
                          planned_tools=_PLANNED, snapshot_id=sealed)
    return drive


def _closing_refused(tmp_path, monkeypatch):
    """A restoring run whose trials' restores are answered and whose closing reset, the
    keeper's, is refused."""
    monkeypatch.setattr(rc, "home_resetter", lambda _cfg: lambda: _KEEPER_REFUSES)
    return _run_swept(tmp_path, monkeypatch, restore=lambda *_a: None,
                      trial_start="seeded_snapshot", planned_tools=_PLANNED,
                      snapshot_id=_SEALED)


def _journal_differs(tmp_path, monkeypatch):
    """The journal records ferry_note's trials with one token more than the runner holds."""
    journal = rc.run_record.RunWriter.trial_terminal

    def trial_terminal(self, task_id, trial, result, routes):
        if "ferry" in task_id:
            result = dataclasses.replace(result, tokens=(result.tokens or 0) + 1)
        return journal(self, task_id, trial, result, routes)
    monkeypatch.setattr(rc.run_record.RunWriter, "trial_terminal", trial_terminal)
    return _run_swept(tmp_path, monkeypatch)


def _task_set(tmp_path, monkeypatch, again):
    """The tasks hash read again as the run finalizes is `again` (raised if an error)."""
    hashes = iter([_HASH, again])

    def read(*_a):
        value = next(hashes)
        if isinstance(value, Exception):
            raise value
        return value
    monkeypatch.setattr(rc, "tasks_hash", read)
    return _run_swept(tmp_path, monkeypatch)


def _no_route(tmp_path, monkeypatch):
    return _run_swept(tmp_path, monkeypatch,
                      capture=lambda _q: _captured(reply="Start at 07:40.", spans=[]))


def _gate_only(tmp_path, monkeypatch, gate):
    """A judged selection whose one refusal is a judge it cannot use, found by `gate`
    before any run opens: (its exit, no run). What it said names the judge, so the
    exit is that refusal's and no other's."""
    cfg, cases = _sweep_world(tmp_path, monkeypatch, suite_text=_JUDGED.replace(
        "title: judged\n", "title: judged\nrisk: host_readonly\n"))
    cfg.judge = SimpleNamespace(backend="none", model=None, enabled=False)
    monkeypatch.setattr(rc, "preconditions", lambda *_a, **_k: [])
    monkeypatch.setattr(rc, "_capability_config_requires_isolation", lambda _cfg: False)
    said = io.StringIO()
    with contextlib.redirect_stderr(said), contextlib.redirect_stdout(said):
        code = (rc.aggregate.RUNNER_REFUSALS[rc._planning_gate(cfg, cases, True)][0]
                if gate == "planning"
                else rc._check(cfg, rc.build_args(["--check", "--judge"])))
    assert "judge backend is 'none'" in said.getvalue(), said.getvalue()
    return code, None


_RUBRIC_ONLY = """
suite: cap_harbor
title: harbor
risk: host_readonly
scenarios:
  - id: tides
    title: tides
    tags: [capability]
    cases:
      - id: ferry_mood
        query: "Draft a calm note about the Tern Cove ferry change."
        rubric: "Gives the new departure time and keeps it under five sentences."
"""
_HARBOR_AND_RUBRIC = _HARBOR.format(risk="host_readonly") + """\
      - id: ferry_mood
        query: "Draft a calm note about the Tern Cove ferry change."
        rubric: "Gives the new departure time and keeps it under five sentences."
"""


def _judge_off(tmp_path, monkeypatch, suite_text):
    """The real `_measure` with the judge off: (its exit, its run or None)."""
    code, _events, run_dir = _measured(tmp_path, monkeypatch, suite_text)
    return code, rc.run_record.read(run_dir) if os.path.isdir(run_dir) else None


# name → (drive(tmp_path, monkeypatch) → (exit, view), state, kind, component,
#         causes as (kind, trials or None), exit)
_RUN_PATHS = {
    "measured": (lambda t, m: _run_swept(t, m), "finished", None, None, (), 5),
    "usage_limit": (
        lambda t, m: _run_swept(t, m, capture=_at_ferry(lambda: _stop("usage_limit"))),
        "interrupted", "usage_limit", "provider", (), 4),
    "auth_invalidated": (
        lambda t, m: _run_swept(t, m, capture=_at_ferry(lambda: _stop("auth_invalidated"))),
        "interrupted", "auth_invalidated", "provider", (), 4),
    "pricing_contract": (
        lambda t, m: _run_swept(t, m, capture=_at_ferry(lambda: _stop("pricing_contract"))),
        "interrupted", "pricing_contract", "observer", (), 4),
    "judge_unavailable": (lambda t, m: _run_swept(t, m, judge=_judge_fails_third),
                          "interrupted", "judge_unavailable", "judge", (), 4),
    **{f"{kind}_before_a_trial_finished": (_seed_stopped(kind, 1), "interrupted", kind,
                                           component, (), 3)
       for kind, component in (("restore_failed", "home"),
                               ("tools_not_readvertised", "daemon"),
                               ("seed_failed", "home"),
                               ("admission_unanswered", "coding_admission"))},
    **{f"{kind}_after_trials_finished": (_seed_stopped(kind, 3), "interrupted", kind,
                                         component, (), 4)
       for kind, component in (("restore_failed", "home"),
                               ("tools_not_readvertised", "daemon"),
                               ("seed_failed", "home"),
                               ("admission_unanswered", "coding_admission"))},
    # A trial's reset that put back another snapshot than the plan sealed, or one whose
    # id cannot be read, is a starting state not put back.
    **{f"snapshot_{how}_{when}": (_snapshot_stopped(how, at), "interrupted",
                                  "restore_failed", "home", (), code)
       for how in ("changed", "unreadable")
       for when, at, code in (("before_a_trial_finished", 1, 3),
                              ("after_trials_finished", 3, 4))},
    # Every trial was measured from a verified restore: a closing reset the keeper
    # refuses keeps the directories it could not delete, and changes nothing recorded.
    "closing_reset_refused": (lambda t, m: _closing_refused(t, m), "finished", None, None,
                              (), 5),
    "exception": (lambda t, m: _run_swept(
        t, m, capture=_at_ferry(lambda: RuntimeError("the sweep lost its place")),
        raises=RuntimeError), "interrupted", "exception", "runner", (), None),
    "keyboard_interrupt": (lambda t, m: _run_swept(
        t, m, capture=_at_ferry(lambda: KeyboardInterrupt()), raises=KeyboardInterrupt),
        "interrupted", "keyboard_interrupt", "runner", (), None),
    "fixture_server": (
        lambda t, m: (m.setattr(rc, "_start_fixture_server", lambda *_a: (_ for _ in ()).throw(
            rc.ServerError("port 18731 is in use"))), _run_swept(t, m))[1],
        "refused", "fixture_server", "runner", (), 3),
    "trials_measured_nothing": (lambda t, m: _run_swept(t, m, capture=_ferry_unseen),
                                "invalid", "invalid_measurement", "runner",
                                (("trace_missing", 2),), 4),
    "routes_mixed": (lambda t, m: _run_swept(t, m, capture=_ferry_on("gpt-5.6-mini")),
                     "invalid", "invalid_measurement", "runner", (("routes_mixed", None),), 4),
    "journal_disagrees": (_journal_differs, "invalid", "invalid_measurement", "runner",
                          (("journal_disagrees", None),), 4),
    "task_set_changed": (lambda t, m: _task_set(t, m, "0f" * 8), "invalid",
                         "invalid_measurement", "runner", (("task_set_changed", None),), 4),
    "task_set_unreadable": (lambda t, m: _task_set(t, m, OSError("fixture page unreadable")),
                            "invalid", "invalid_measurement", "runner",
                            (("task_set_unreadable", None),), 4),
    "no_route_after_trials": (_no_route, "invalid", "no_route", "observer", (), 4),
    "judge_missing_at_planning": (lambda t, m: _gate_only(t, m, "planning"),
                                  None, None, None, (), 3),
    "judge_missing_at_check": (lambda t, m: _gate_only(t, m, "check"),
                               None, None, None, (), 3),
    "rubric_only_with_the_judge_off": (lambda t, m: _judge_off(t, m, _RUBRIC_ONLY),
                                       None, None, None, (), 2),
    "rubric_task_beside_scored_ones_with_the_judge_off": (
        lambda t, m: _judge_off(t, m, _HARBOR_AND_RUBRIC), "finished", None, None, (), 5),
}


def _causes(reason) -> tuple:
    return tuple((cause["kind"], cause.get("trials"))
                 for cause in (reason or {}).get("causes", []))


@pytest.mark.parametrize("name", sorted(_RUN_PATHS))
def test_every_way_a_run_ends_keeps_its_state_reason_causes_and_exit(
        tmp_path, monkeypatch, name):
    _judge_fails_third.calls = 0
    drive, state, kind, component, causes, exit_code = _RUN_PATHS[name]
    code, view = drive(tmp_path, monkeypatch)
    assert code == exit_code
    if state is None:
        assert view is None
        return
    assert view.verified and view.state == state, view.problems
    reason = view.record["reason"]
    assert ((reason or {}).get("kind"), (reason or {}).get("component"), _causes(reason)) == (
        kind, component, causes)
    assert view.record["verdict"]["exit"] == exit_code


@pytest.mark.parametrize("how, says", [
    ("changed", None), ("unreadable", "no snapshot id"), ("denied", "Permission denied")])
def test_a_trials_reset_to_a_snapshot_its_plan_did_not_seal_names_both_in_its_reason(
        tmp_path, monkeypatch, capsys, how, says):
    code, view = _snapshot_stopped(how, 3)(tmp_path, monkeypatch)
    # The id the plan sealed, and what the home gave after the reset: the snapshot a
    # second `up` took, or why it gave none.
    sealed = view.record["plan"]["snapshot_id"]
    names = (sealed, says or rc.eval_home_state.snapshot_id(
        str(tmp_path / "fermix-capability-eval")))
    assert sealed and names[1] and sealed != names[1]
    assert code == 4 and view.record["reason"]["kind"] == "restore_failed"
    assert view.record["reason"]["at"] == {"task_id": _FERRY, "trial": 0, "attempt": 0}
    detail = view.record["reason"]["detail"]
    assert all(name in detail for name in names), detail
    # ferry_note's first trial was never dispatched: only tide_walk's two finished.
    assert [(t["task_id"], t["trial"]) for t in view.terminal_trials] == [
        (_TIDE, 0), (_TIDE, 1)]
    err = capsys.readouterr().err
    assert all(name in err for name in names), err


def test_every_run_reason_and_cause_is_reached_by_some_way_a_run_ends():
    kinds = {row[2] for row in _RUN_PATHS.values()}
    assert kinds - {None} == set(rc.aggregate.RUN_REASONS)
    causes = {cause for row in _RUN_PATHS.values() for cause, _n in row[4]}
    assert set(rc.aggregate.RUN_INVALID_CAUSES) <= causes


# --- refusals before a run opens (M116 §04) ------------------------------------------
#
# Every way the runner refuses before it opens its run, driven through the real `main`
# in a world where every gate passes but the one each row changes: a direct run (the
# one component of an invocation of its own) and a run at the place a wrapper reserved
# and started, which the wrapper's own writer (bin/invocation_record.py) then ends and
# closes, as `capability-daemon.sh run` does. Each keeps the state and exit it had before
# its cause was typed; the planning commands, and a direct run's refused arguments,
# record nothing.

_SHARED = _HARBOR.format(risk="host_readonly")
_ISOLATED_SUITE = _HARBOR.format(risk="isolated_mutation")
# Every task needs a capability the stand-in daemon never advertises (_PLANNED).
_SHARED_REQUIRING = re.sub(r"(        score: [^\n]*\n)",
                           r"\1        requires_tools: [mcp_tern_cove_tides]\n", _SHARED)
_UNCLASSIFIED = _HARBOR.replace("risk: {risk}\n", "").format()
# A task scored by its fixture page's state that also carries a closed-form scorer.
_TWO_ORACLES = _SHARED.replace(
    'query: "When is low water at Tern Cove on Saturday 2031-05-17?"\n',
    'query: "Open __EVAL_FIXTURE_URL__/tides.html and note low water on 2031-05-17."\n'
    "        expect:\n          fixture_state:\n            - { path: tide.low, equals: 1 }\n")
_DATA = ("--private-data", "{holdout}")
_ISOLATED_FLAGS = (*_DATA, "--confirm-isolated-env", "--confirm-daemon-isolated")


def _with_requires(suite: str, requirement: str) -> str:
    return suite.replace("risk: host_readonly\n",
                         f"risk: host_readonly\nrequires: [{requirement}]\n")


# name → (the holdout's suite, the run's flags, what its world changes, its exit, the
# kind its invocation names): every refusal `_measure` makes before the run opens.
_REFUSALS_BEFORE_A_RUN = {
    "private_dir_unset": (_SHARED, (), {}, 2, "private_dir_unset"),
    "private_dir_missing": (_SHARED, ("--private-data", "{holdout}/absent"), {}, 2,
                            "private_dir_missing"),
    "suites_invalid": ("suite: cap_broken\n", _DATA, {}, 2, "suites_invalid"),
    "nothing_selected": (_RUBRIC_ONLY, _DATA, {}, 2, "nothing_selected"),
    "risk_unclassified": (_UNCLASSIFIED, _DATA, {}, 2, "risk_unclassified"),
    "risk_refused": (_HARBOR.format(risk="external_write"), _DATA, {}, 2, "risk_refused"),
    "two_oracles": (_TWO_ORACLES, _DATA, {}, 2, "two_oracles"),
    "judge_unusable": (_SHARED, (*_DATA, "--judge"), {"judge": "none"}, 3,
                       "judge_unavailable"),
    "isolated_env_unconfirmed": (_ISOLATED_SUITE, (*_DATA, "--confirm-daemon-isolated"), {},
                                 2, "attestation_missing"),
    "cost_unconfirmed": (_HARBOR.format(risk="expensive"), _DATA, {}, 2,
                         "attestation_missing"),
    # A home no snapshot is ever taken of: eval_home_state refuses one not named eval.
    "home_refused": (_SHARED, _DATA, {"home": "fermix-capability-home", "snapshot": None},
                     3, "home_refused"),
    "project_refused": (_SHARED, _DATA, {"project": "fermix-prod"}, 3, "project_refused"),
    "sandbox_refused": (_ISOLATED_SUITE, _ISOLATED_FLAGS, {"sandbox": "standard"}, 3,
                        "sandbox_refused"),
    "opik_unreachable": (_SHARED, _DATA, {"store_up": False}, 3, "opik_unreachable"),
    "arize_phoenix_unreachable": (_SHARED, _DATA, {"store": "arize_phoenix",
                                                   "store_up": False}, 3,
                                  "arize_phoenix_unreachable"),
    "daemon_unreachable": (_SHARED, _DATA, {"daemon_up": False}, 3, "daemon_unreachable"),
    "keeper_would_refuse_a_reset": (_ISOLATED_SUITE, _ISOLATED_FLAGS, {"keeper": 3}, 3,
                                    "reset_refused"),
    "daemon_isolation_unattested": (_ISOLATED_SUITE, (*_DATA, "--confirm-isolated-env"), {},
                                    2, "attestation_missing"),
    "planning_restore_refused": (_ISOLATED_SUITE, _ISOLATED_FLAGS, {"reset_error": (
        "capability-daemon.sh reset exited 3: the daemon answering is not the one the "
        "keeper started")}, 3, "restore_failed"),
    "planning_snapshot_id_unreadable": (_ISOLATED_SUITE, _ISOLATED_FLAGS, {"snapshot": "no_id"},
                                        3, "restore_failed"),
    "tools_unreadable": (_SHARED_REQUIRING, _DATA, {"registry": {"unreadable_at": 0}}, 3,
                         "tools_unreadable"),
    "tools_unsettled": (_ISOLATED_SUITE, _ISOLATED_FLAGS, {"registry": {"flap_at": 1}}, 3,
                        "tools_unsettled"),
    "every_task_needs_a_capability": (_SHARED_REQUIRING, _DATA, {}, 3, "tool_not_advertised"),
    "every_task_needs_cues": (_with_requires(_SHARED, "cues"), _DATA, {}, 3, "cues_unseeded"),
    "every_task_needs_the_inbox": (_with_requires(_SHARED, "owner_inbox_cli"), _DATA, {}, 3,
                                   "inbox_unseeded"),
    "admission_refused": (_DELEGATED_FIRST, _ISOLATED_FLAGS, {
        "registry": {"sets": _DELEGATING}, "admission": _BELOW_FLOOR}, 3, "launch_withheld"),
    "admission_unanswered": (_DELEGATED_FIRST, _ISOLATED_FLAGS, {
        "registry": {"sets": _DELEGATING}, "admission": rc.StateSeedError(
            "coding_admission.exs exited 1", rc.ADMISSION_UNANSWERED)}, 3,
        "admission_unanswered"),
}
# What every gate passes in: a shared-home selection, and a restoring one that delegates.
_UNREFUSED = {"shared": (_SHARED, _DATA, {}),
              "restoring": (_DELEGATED_FIRST, _ISOLATED_FLAGS, {
                  "registry": {"sets": _DELEGATING}})}


def _ping(up: bool):
    """A trace store's ping as `preconditions` makes it: up, or refusing the connection
    in the store's own error."""
    def ping(store):
        if not up:
            raise store.error("connection refused at 127.0.0.1:9")
    return ping


def _keeper_check(code: int):
    """`subprocess.run` as `reset_precondition_error` runs `capability-daemon.sh check`:
    the keeper's answer on exit `code`, its reason on stderr. Anything else the runner
    spawns fails the test."""
    def run(argv, **_kwargs):
        if list(argv) != [rc.DAEMON_SCRIPT, "check"]:
            pytest.fail(f"the runner spawned {argv}")
        return SimpleNamespace(returncode=code, stdout="", stderr="" if code == 0 else
                               "the keeper `up` started is not running for this home")
    return run


def _probe_answering(answer):
    """The coding admission probe: the engine's answer and its line, or what it raises."""
    def probe(_home):
        if isinstance(answer, BaseException):
            raise answer
        return answer, json.dumps(answer)
    return probe


def _refusal_world(tmp_path, monkeypatch, suite, *, judge="anthropic",
                   home="fermix-capability-eval", project="cap-eval-test", sandbox="strict",
                   store="opik", store_up=True, daemon_up=True, keeper=0, reset_error=None,
                   snapshot="taken", registry=None, admission=_ADMITTED):
    """main()'s whole world for a run that selects `suite` from a holdout under tmp_path
    (--private), every probe at its edge faked and passing unless told otherwise:
    config.yaml's load (the judge's backend, the eval home's leaf, the trace store and its
    project), the home's sandbox settings, the store's ping, the daemon's reachability,
    the keeper's `check` (`keeper`: its exit), the planning restore (`reset_error`) and
    the snapshot it put back (`snapshot`: "taken", "no_id"), the daemon's capability
    registry and the runner's clock (`registry`: a _Registry's arguments) and the coding
    admission probe (`admission`: its answer, or what it raises). A run past every gate
    reaches `_sweep`, which drives nothing and says so in the list returned with the
    config and the holdout."""
    eval_home = tmp_path / home
    workspace = eval_home / "workspace"
    (workspace / ".git").mkdir(parents=True)
    (eval_home / "machine.toml").write_text(
        f'[sandbox]\nmode = "{sandbox}"\nworkspace_root = "{workspace}"\n')
    if snapshot is not None:
        _snapshot_taken(eval_home)
    if snapshot == "no_id":
        _snapshot_without_id(eval_home)
    holdout = tmp_path / "holdout"
    holdout.mkdir()
    (holdout / "harbor.yaml").write_text(suite)
    cfg = SimpleNamespace(
        report_dir=str(tmp_path / "reports"),
        daemon=SimpleNamespace(fermix_home=str(eval_home)),
        judge=SimpleNamespace(backend=judge, model="judge-model", enabled=False),
        traces=SimpleNamespace(backend=store, base_url="http://127.0.0.1:9/api",
                               project=project, api_key=None, workspace=None,
                               ui_base="http://127.0.0.1:9"),
        private_suites=None)
    monkeypatch.setattr(rc.cfgmod, "load", lambda *_a, **_k: cfg)
    tools = _Registry([], **(registry or {}))
    monkeypatch.setattr(OpikClient, "ping", _ping(store_up))
    monkeypatch.setattr(ArizePhoenixClient, "ping", _ping(store_up))
    monkeypatch.setattr(driver, "daemon_reachable", lambda _cfg: (
        daemon_up, "" if daemon_up else "daemon.sock refused the connection"))
    monkeypatch.setattr(rc.subprocess, "run", _keeper_check(keeper))
    monkeypatch.setattr(rc, "home_resetter",
                        lambda _cfg: lambda: tools.restarted() or reset_error)
    monkeypatch.setattr(driver, "advertised_tools", tools.advertised)
    monkeypatch.setattr(rc, "time", tools)
    monkeypatch.setattr(rc, "_probe_admission", _probe_answering(admission))
    opened = []
    monkeypatch.setattr(rc, "_sweep", lambda *_a, **_k: opened.append("swept") or 0)
    return cfg, holdout, opened


def _exit_of(main) -> int:
    try:
        return main()
    except SystemExit as exc:                 # argparse's own refusal
        return exc.code


def _in_mode(cfg, argv: list[str], mode: str, place_argv=None) -> int:
    """`main` on `argv` as a direct run, or ("placed") at the place a wrapper reserved and
    started for the private component, then ended with the runner's exit and closed by
    the wrapper's own writer. `place_argv` replaces the place it is handed."""
    if mode == "direct":
        return _exit_of(lambda: rc.main(argv))
    capability = os.path.join(cfg.report_dir, "capability")
    place = _place(cfg, "private")
    handed = place_argv or ["--invocation-id", place.invocation_id, "--component",
                            "private", "--run-id", place.run_id]
    code = _exit_of(lambda: rc.main([*argv, *handed]))
    for step in (["end", place.invocation_id, "private", str(code)],
                 ["close", place.invocation_id, "--status", "0"]):
        assert invocation_record.main(["--capability-dir", capability, *step]) == 0
    return code


def _refusal_run(tmp_path, monkeypatch, suite, flags, world, mode, place_argv=None):
    cfg, holdout, opened = _refusal_world(tmp_path, monkeypatch, suite, **world)
    argv = ["--private", "--trials", "1", *(flag.format(holdout=holdout) for flag in flags)]
    return cfg, _in_mode(cfg, argv, mode, place_argv), opened


def _left(cfg) -> dict:
    """What a run left on disk, as its readers read it: its invocation's state, exit and
    verdict and its one component's state, exit, own code and gate (none: no invocation
    at all), and every run directory."""
    capability = os.path.join(cfg.report_dir, "capability")
    runs = sorted(name for name in os.listdir(capability)
                  if session_ids.is_run_id(name)) if os.path.isdir(capability) else []
    invocations = _invocations(cfg)
    if not invocations:
        return {"invocation": None, "runs": runs}
    [invocation_id] = invocations
    view = rc.run_record.read_invocation(rc.run_record.invocation_dir(capability,
                                                                       invocation_id))
    [entry] = view.record["components"]
    return {"invocation": (view.state, view.record["exit"], view.record["release_verdict"]),
            "component": (entry["state"], entry["exit"], entry["own_code"], entry["gate"]),
            "runs": runs}


def _refused_on(code: int) -> dict:
    return {"invocation": ("incomplete", code, None),
            "component": ("refused", code, code, None), "runs": []}


def _reason_of(cfg) -> dict:
    [invocation_id] = _invocations(cfg)
    view = rc.run_record.read_invocation(rc.run_record.invocation_dir(
        os.path.join(cfg.report_dir, "capability"), invocation_id))
    assert view.problems == []
    [entry] = view.record["components"]
    return entry["reason"]


@pytest.mark.parametrize("mode", ["direct", "placed"])
@pytest.mark.parametrize("name", sorted(_UNREFUSED))
def test_the_world_of_every_refusal_before_a_run_passes_every_gate_unchanged(
        tmp_path, monkeypatch, name, mode):
    _cfg, _code, opened = _refusal_run(tmp_path, monkeypatch, *_UNREFUSED[name], mode)
    assert opened == ["swept"]


@pytest.mark.parametrize("mode", ["direct", "placed"])
@pytest.mark.parametrize("name", sorted(_REFUSALS_BEFORE_A_RUN))
def test_a_refusal_before_its_run_opens_keeps_its_state_and_exit(
        tmp_path, monkeypatch, name, mode):
    suite, flags, world, want, _kind = _REFUSALS_BEFORE_A_RUN[name]
    cfg, code, opened = _refusal_run(tmp_path, monkeypatch, suite, flags, world, mode)
    assert (code, opened) == (want, [])
    assert _left(cfg) == _refused_on(want)


@pytest.mark.parametrize("mode", ["direct", "placed"])
@pytest.mark.parametrize("name", sorted(_REFUSALS_BEFORE_A_RUN))
def test_a_refusal_before_its_run_opens_names_its_cause_in_closed_words(
        tmp_path, monkeypatch, capsys, name, mode):
    suite, flags, world, want, kind = _REFUSALS_BEFORE_A_RUN[name]
    cfg, code, _opened = _refusal_run(tmp_path, monkeypatch, suite, flags, world, mode)
    reason = _reason_of(cfg)
    assert (code, reason["kind"]) == (want, kind)
    # The vocabulary's own words, its code the runner's exit; the words of the moment
    # (a path, a flag, the keeper's or the judge's) went to stderr only.
    assert rc.aggregate.RUNNER_REFUSALS[kind] == (want, reason["component"])
    assert reason == rc.run_record.invocation_reason(kind)
    assert capsys.readouterr().err.strip()


# name → the run's own flags: refused before the runner holds a place to say why.
_REFUSED_ARGUMENTS = {"argparse": ("--trials", "many"), "argument_error": ("--trials", "0")}


@pytest.mark.parametrize("name", sorted(_REFUSED_ARGUMENTS))
def test_refused_arguments_record_nothing_in_a_direct_run_and_one_word_in_a_wrapper_run(
        tmp_path, monkeypatch, name):
    cfg, code, opened = _refusal_run(tmp_path / "direct", monkeypatch, _SHARED,
                                     (*_DATA, *_REFUSED_ARGUMENTS[name]), {}, "direct")
    assert (code, opened, _left(cfg)) == (2, [], {"invocation": None, "runs": []})
    cfg, code, opened = _refusal_run(tmp_path / "placed", monkeypatch, _SHARED,
                                     (*_DATA, *_REFUSED_ARGUMENTS[name]), {}, "placed")
    assert (code, opened, _left(cfg)) == (2, [], _refused_on(2))
    assert _reason_of(cfg)["kind"] == "arguments_refused"


def test_a_place_the_wrapper_did_not_give_is_refused_in_the_one_untyped_word(
        tmp_path, monkeypatch):
    elsewhere = ["--invocation-id", "20261211T160005Z0000ff01", "--component", "private",
                 "--run-id", "20261211T160005Z0000ff02"]
    cfg, code, opened = _refusal_run(tmp_path, monkeypatch, _SHARED, _DATA, {}, "placed",
                                     place_argv=elsewhere)
    assert (code, opened, _left(cfg)) == (2, [], _refused_on(2))
    assert _reason_of(cfg)["kind"] == "arguments_refused"


# name → (suite, flags, world, exit): a planning command refused, which records nothing.
_PLANNING_REFUSALS = {
    "estimate_of_a_refused_selection": (_HARBOR.format(risk="external_write"),
                                        (*_DATA, "--estimate"), {}, 2),
    "estimate_without_its_judge": (_SHARED, (*_DATA, "--estimate", "--judge"),
                                   {"judge": "none"}, 3),
    "check_with_opik_down": (_SHARED, ("--check",), {"store_up": False}, 3),
    "check_with_arize_phoenix_down": (_SHARED, ("--check",), {"store": "arize_phoenix",
                                                              "store_up": False}, 3),
}


@pytest.mark.parametrize("name", sorted(_PLANNING_REFUSALS))
def test_a_refused_planning_command_stays_read_only(tmp_path, monkeypatch, name):
    suite, flags, world, want = _PLANNING_REFUSALS[name]
    cfg, code, opened = _refusal_run(tmp_path, monkeypatch, suite, flags, world, "direct")
    assert (code, opened, _left(cfg)) == (want, [], {"invocation": None, "runs": []})


def test_every_runner_refusal_is_reached_by_some_refusal_before_a_run():
    kinds = {row[4] for row in _REFUSALS_BEFORE_A_RUN.values()}
    assert kinds == set(rc.aggregate.RUNNER_REFUSALS)


def test_tasks_held_out_for_both_seeds_hand_over_the_first_hold_out_that_held_one(
        tmp_path, monkeypatch, capsys):
    # One suite needs cues, another the owner inbox, and the eval home has neither: the
    # cue hold-out runs first and names the refusal; stderr names every task held out.
    cfg, holdout, opened = _refusal_world(tmp_path, monkeypatch,
                                          _with_requires(_SHARED, "cues"))
    (holdout / "quay.yaml").write_text(_with_requires(_SHARED, "owner_inbox_cli").replace(
        "suite: cap_harbor\n", "suite: cap_quay\n"))
    argv = ["--private", "--trials", "1", "--private-data", str(holdout)]
    assert (_in_mode(cfg, argv, "direct", None), opened) == (3, [])
    assert _reason_of(cfg) == rc.run_record.invocation_reason("cues_unseeded")
    said = capsys.readouterr()
    assert "cap_harbor/low_water" in said.err + said.out
    assert "cap_quay/low_water" in said.err + said.out


@pytest.mark.parametrize("store, label, switch", [
    ("opik", "Opik", "FERMIX_OPIK_ENABLED"),
    ("arize_phoenix", "Arize Phoenix", "FERMIX_ARIZE_PHOENIX_ENABLED")])
def test_the_preconditions_name_the_trace_store_the_run_reads_and_its_daemon_switch(
        tmp_path, monkeypatch, store, label, switch):
    cfg, _holdout, _opened = _refusal_world(tmp_path, monkeypatch, _SHARED, store=store,
                                            store_up=False, daemon_up=False)
    (store_kind, store_why), (daemon_kind, daemon_why) = rc.preconditions(cfg)
    assert store_kind == f"{store}_unreachable"
    assert store_why == (f"{label} not reachable at http://127.0.0.1:9/api: "
                         "connection refused at 127.0.0.1:9")
    assert daemon_kind == "daemon_unreachable"
    assert daemon_why.endswith(f"it exports traces only when started with {switch}=1")


def test_several_unmet_preconditions_hand_over_the_first_in_check_order_and_say_all(
        monkeypatch, capsys):
    monkeypatch.setattr(rc, "preconditions", lambda *_a, **_k: [
        ("opik_unreachable", "Opik not reachable at http://127.0.0.1:9: refused"),
        ("daemon_unreachable", "capability daemon not reachable (FERMIX_HOME=/h/x-eval)")])
    monkeypatch.setattr(rc, "_capability_config_requires_isolation", lambda _cfg: False)
    cfg = SimpleNamespace(daemon=SimpleNamespace(fermix_home="/h/x-eval"))
    args = SimpleNamespace(confirm_isolated_env=False, confirm_cost=False,
                           confirm_daemon_isolated=False)
    shared = [(SimpleNamespace(name="cap_x"),
               SimpleNamespace(risk="host_readonly", confirm_cost=False), _plan_case(1))]
    shared[0][2].checker_spec = None
    assert rc._execution_gate(cfg, args, shared, rc._trial_start(shared)) == "opik_unreachable"
    said = capsys.readouterr().err
    assert "Opik not reachable" in said and "capability daemon not reachable" in said


def test_a_direct_run_says_what_its_record_leaves_out_on_stderr(tmp_path, monkeypatch, capsys):
    # A runner that exits 0 with no run of its own: the record keeps one sentence, and
    # the run id and the exit, the words of the moment, reach stderr alone.
    cfg = _main_cfg(tmp_path, monkeypatch)
    monkeypatch.setattr(rc, "_measure", _measured_as(0, writes_run=False))
    assert rc.main(["--trials", "1"]) == 4
    [invocation_id] = _invocations(cfg)
    record = rc.run_record.read_invocation(rc.run_record.invocation_dir(
        os.path.join(cfg.report_dir, "capability"), invocation_id)).record
    [public] = record["components"]
    assert public["reason"] == rc.run_record.invocation_reason("no_run")
    said = capsys.readouterr().err
    assert f"never created run {public['run_id']}" in said and "exited 0" in said


def test_the_shells_writer_takes_an_opt_out_with_its_why_and_records_its_name_alone(
        tmp_path, capsys):
    capability = str(tmp_path / "capability")
    step = ["--capability-dir", capability, "reserve", "--purpose", "release",
            "--command", "capability-daemon.sh run", "--component", "public"]
    for refused in ("private", "private=", "private=  "):
        assert invocation_record.main([*step, "--opt-out", refused]) == 2
        assert "NAME=WHY" in capsys.readouterr().err
    assert not os.path.isdir(os.path.join(capability, rc.run_record.INVOCATIONS))
    assert invocation_record.main([*step, "--opt-out", "private=CAPABILITY_PRIVATE=0"]) == 0
    said = capsys.readouterr()
    invocation_id = said.out.strip()
    assert f"invocation {invocation_id}: private opted out (CAPABILITY_PRIVATE=0)" in said.err
    record = rc.run_record.read_invocation(
        rc.run_record.invocation_dir(capability, invocation_id)).record
    private = [c for c in record["components"] if c["id"] == "private"][0]
    assert private["reason"] == rc.run_record.invocation_reason("opted_out")
    assert "CAPABILITY_PRIVATE" not in json.dumps(record["components"])


def test_the_shells_writer_says_at_the_end_what_the_record_leaves_out(tmp_path, capsys):
    capability = str(tmp_path / "capability")
    assert invocation_record.main([
        "--capability-dir", capability, "reserve", "--purpose", "release",
        "--command", "capability-daemon.sh run", "--component", "public"]) == 0
    invocation_id = capsys.readouterr().out.strip()
    assert invocation_record.main(["--capability-dir", capability, "start", invocation_id,
                                   "public"]) == 0
    run_id = capsys.readouterr().out.strip()
    assert invocation_record.main(["--capability-dir", capability, "end", invocation_id,
                                   "public", "0"]) == 0
    said = capsys.readouterr().err
    assert rc.run_record.invocation_reason("no_run")["detail"] in said
    assert f"never created run {run_id}" in said and "exited 0" in said


def test_a_rubric_task_with_the_judge_off_is_neither_planned_nor_held_out(
        tmp_path, monkeypatch, capsys):
    # Q8, as it is today: a rubric-only task is left out before the plan, said once on
    # stdout, and named nowhere in the run's record; a selection of only such tasks is a
    # refused selection (2) and opens no run.
    code, view = _judge_off(tmp_path / "mixed", monkeypatch, _HARBOR_AND_RUBRIC)
    assert code == 5 and view.verified
    plan = view.record["plan"]
    assert plan["selected"] == ["cap_harbor/first_ferry", "cap_harbor/low_water"]
    assert plan["not_evaluated"] == [] and plan["judge"]["enabled"] is False
    assert "skipped 1 rubric-only task(s)" in capsys.readouterr().out
    code, view = _judge_off(tmp_path / "rubric", monkeypatch, _RUBRIC_ONLY)
    said = capsys.readouterr()
    assert (code, view) == (2, None)
    assert "skipped 1 rubric-only task(s)" in said.out
    assert "no capability tasks selected" in said.err


_HARBOR_FOUR = _HARBOR.format(risk="host_readonly") + """\
      - id: chart_lookup
        query: "Read the Tern Cove tide chart for Saturday 2031-05-17."
        score: {{ match: contains, expected: "08:10" }}
      - id: ferry_cue
        query: "Tell me when the ferry board changes."
        score: {{ match: contains, expected: "07:40" }}
      - id: owner_note
        query: "Leave me a note when the ferry is late."
        score: {{ match: contains, expected: "late" }}
""".replace("{{", "{").replace("}}", "}")


def _holding(case_id, reason):
    """A hold-out that keeps every case but `case_id`, which it names with `reason`."""
    def hold(_cfg, cases, *_rest):
        kept = [row for row in cases if row[2].id != case_id]
        unmet = [(row[0].name, row[2].id, reason) for row in cases if row[2].id == case_id]
        return kept, unmet
    return hold


def test_each_task_held_out_of_the_plan_names_its_cause_and_component(
        tmp_path, monkeypatch):
    tools = _holding("chart_lookup", "needs any of mcp_tide_charts; this daemon advertises "
                                     "none of them")
    monkeypatch.setattr(rc, "_hold_out_unmet_preconditions",
                        lambda c, cases, ts: (*tools(c, cases), set(), None))
    monkeypatch.setattr(rc, "_hold_out_unseeded_cues",
                        _holding("ferry_cue", "this eval home was seeded without --cues"))
    monkeypatch.setattr(rc, "_hold_out_unseeded_inbox",
                        _holding("owner_note", "the owner inbox is not the CLI's"))
    code, _events, run_dir = _measured(tmp_path, monkeypatch, _HARBOR_FOUR)
    view = rc.run_record.read(run_dir)
    assert view.verified and code == 5, view.problems
    assert view.record["plan"]["not_evaluated"] == [
        {"task_id": "cap_harbor/chart_lookup", "cause": "tool_not_advertised",
         "component": "daemon",
         "reason": "needs any of mcp_tide_charts; this daemon advertises none of them"},
        {"task_id": "cap_harbor/ferry_cue", "cause": "cues_unseeded", "component": "home",
         "reason": "this eval home was seeded without --cues"},
        {"task_id": "cap_harbor/owner_note", "cause": "inbox_unseeded", "component": "home",
         "reason": "the owner inbox is not the CLI's"}]

# --- what a run's reason never carries: a reply, a prompt, a gold answer, a rubric ------

def test_an_exception_that_unwinds_a_sweep_is_recorded_by_its_type_alone(
        tmp_path, monkeypatch):
    # An exception's words can be anything it was raised with, a reply included: they
    # unwind with it (to stderr, through the interpreter), and the record names its type.
    words = "the model replied: low water at Tern Cove is 08:10"
    with pytest.raises(RuntimeError, match="low water at Tern Cove"):
        _run_swept(tmp_path, monkeypatch, capture=_at_ferry(lambda: RuntimeError(words)))
    capability = os.path.join(str(tmp_path / "reports"), "capability")
    [run_id] = [name for name in os.listdir(capability) if session_ids.is_run_id(name)]
    run_dir = os.path.join(capability, run_id)
    view = rc.run_record.read(run_dir)
    assert view.record["reason"]["detail"] == "the sweep raised RuntimeError"
    assert "low water" not in _run_json_text(run_dir)


def test_a_judge_that_fails_is_recorded_in_a_fixed_sentence_and_said_on_stderr(
        tmp_path, monkeypatch, capsys):
    # The judge's error can quote its provider's reply.
    _judge_fails_third.calls = 0
    code, view = _run_swept(tmp_path, monkeypatch, judge=_judge_fails_third)
    assert code == 4
    assert view.record["reason"]["detail"] == "a required judge result was unavailable"
    assert "529 overloaded" in capsys.readouterr().err
    assert "529 overloaded" not in _run_json_text(view.run_dir)

if __name__ == "__main__":
    # No third-party pytest plugins: the anthropic SDK imports anyio first, and its
    # autoloaded plugin would only warn that it could not be rewritten.
    sys.exit(pytest.main([__file__, "-q", "--disable-plugin-autoload"]))
