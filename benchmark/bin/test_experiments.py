#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pytest>=8", "pyyaml>=6,<7", "certifi"]
# ///
"""Tests for evallib.experiments: the ids it mints and every request its writer sends.

Hermetic. The writer talks to a server this file starts on a loopback port of its
own, which records each request and answers only what the test scripted; a request no
test scripted is answered 500. No Opik is read or written here, on any machine: the
round trip against a live one is `bin/live_opik_writeback.py`, which runs only when
someone asks for it (`make opik-live`; `bin/test_developer_set.py` holds it out of the
tests loop). The shapes asserted here are the ones that
module's docstring lists as checked against a live Opik, so a change to one is a change
to both. Run: `uv run bin/test_experiments.py`.
"""
from __future__ import annotations

import http.server
import json
import os
import sys
import threading
import urllib.error
from types import SimpleNamespace

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import pytest  # noqa: E402

import live_opik_writeback as live  # noqa: E402  (imported, never run from here)
from evallib import experiments as ex  # noqa: E402

PREFIX = "/api/v1/private"
# Opik's own words for the failure that showed this file was once not hermetic.
OPIK_500 = {"code": 500, "message": "There was an error processing your request."}


# --- ids (pure) -------------------------------------------------------------

def test_stable_id_is_deterministic_and_v7():
    a = ex.stable_id("task:capital_france")
    b = ex.stable_id("task:capital_france")
    assert a == b
    assert a[14] == "7"                              # version nibble
    assert ex.stable_id("other") != a


def test_uuid7_is_unique_and_v7():
    assert ex.uuid7() != ex.uuid7()
    assert ex.uuid7()[14] == "7"


# --- the writer's requests, against this file's own server -------------------

class _Recorder(http.server.BaseHTTPRequestHandler):
    """Records (method, path, JSON body) and answers the next scripted (status, body)."""

    def _answer(self):
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b""
        self.server.seen.append((self.command, self.path, json.loads(raw) if raw else None))
        scripted = self.server.answers
        status, body = scripted.pop(0) if scripted else (500, "no answer scripted")
        payload = b"" if body is None else json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    do_GET = do_POST = do_PUT = do_DELETE = _answer

    def log_message(self, *_args):
        pass


@pytest.fixture(scope="module")
def _server():
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), _Recorder)
    server.seen, server.answers = [], []
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        yield server
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=10)


@pytest.fixture
def opik(_server):
    """The server with nothing seen and nothing scripted, and a writer aimed at it."""
    _server.seen.clear()
    _server.answers.clear()
    _server.writer = ex.ExperimentWriter(
        f"http://127.0.0.1:{_server.server_address[1]}{PREFIX}")
    return _server


def test_a_dataset_is_created_by_name_and_one_that_exists_is_taken(opik):
    opik.answers += [(201, None), (409, {"errors": ["Dataset already exists"]})]
    opik.writer.create_dataset("cap tasks", "ground truth")
    opik.writer.create_dataset("cap tasks", "ground truth")
    assert opik.seen == [("POST", f"{PREFIX}/datasets",
                          {"name": "cap tasks", "description": "ground truth"})] * 2


def test_a_dataset_is_looked_up_by_its_quoted_name(opik):
    opik.answers += [(200, {"content": [{"id": "d-1", "name": "cap tasks"}]}),
                     (200, {"content": []})]
    assert opik.writer.dataset_id("cap tasks") == "d-1"
    assert opik.writer.dataset_id("cap tasks") is None
    assert opik.seen == [("GET", f"{PREFIX}/datasets?name=cap%20tasks&size=1", None)] * 2


def test_a_dataset_item_is_put_as_one_sdk_item(opik):
    opik.answers += [(204, None)]
    opik.writer.upsert_dataset_item("cap tasks", "item-1", {"input": "q?", "expected": "a"})
    assert opik.seen == [("PUT", f"{PREFIX}/datasets/items", {
        "dataset_name": "cap tasks",
        "items": [{"id": "item-1", "source": "sdk", "data": {"input": "q?", "expected": "a"}}]})]


def test_an_experiment_is_created_with_metadata_only_when_given(opik):
    opik.answers += [(201, None), (409, {"errors": ["Experiment already exists"]})]
    opik.writer.create_experiment("e-1", "cfg", "cap tasks")
    opik.writer.create_experiment("e-1", "cfg", "cap tasks", metadata={"run_id": "r-1"})
    bare = {"id": "e-1", "name": "cfg", "dataset_name": "cap tasks"}
    assert opik.seen == [("POST", f"{PREFIX}/experiments", bare),
                         ("POST", f"{PREFIX}/experiments", {**bare,
                                                            "metadata": {"run_id": "r-1"}})]


def test_a_trace_is_linked_by_its_id_alone(opik):
    # The trace the daemon exported is named, never sent again: an item carrying a
    # trace payload would duplicate it.
    opik.answers += [(204, None), (204, None)]
    opik.writer.link_trace("e-1", "item-1", "t-1", item_id="x-1")
    opik.writer.link_trace("e-1", "item-1", "t-1")
    [(method, path, named), (_method, _path, minted)] = opik.seen
    assert (method, path) == ("POST", f"{PREFIX}/experiments/items")
    assert named == {"experiment_items": [{"id": "x-1", "experiment_id": "e-1",
                                           "dataset_item_id": "item-1", "trace_id": "t-1"}]}
    [item] = minted["experiment_items"]
    assert set(item) == {"id", "experiment_id", "dataset_item_id", "trace_id"}
    assert item["id"][14] == "7"


def test_feedback_scores_carry_the_project_and_go_a_thousand_at_a_time(opik):
    # Opik answers 204 and drops a score with no project_name, so the writer stamps it.
    opik.answers += [(204, None), (204, None)]
    scores = [{"id": f"t-{n}", "name": "cap", "value": 1.0, "source": "sdk"}
              for n in range(1001)]
    opik.writer.put_feedback_scores(scores, "proj-x")
    assert [(method, path, len(body["scores"])) for method, path, body in opik.seen] == [
        ("PUT", f"{PREFIX}/traces/feedback-scores", 1000),
        ("PUT", f"{PREFIX}/traces/feedback-scores", 1)]
    sent = [score for _method, _path, body in opik.seen for score in body["scores"]]
    assert sent == [{**score, "project_name": "proj-x"} for score in scores]
    assert "project_name" not in scores[0]           # the caller's rows are left alone


def test_a_score_an_experiment_and_a_dataset_are_deleted_by_id(opik):
    opik.answers += [(204, None)] * 3
    opik.writer.delete_feedback_score("t-1", "cap")
    opik.writer.delete_experiment("e-1")
    opik.writer.delete_dataset("d-1")
    assert opik.seen == [
        ("POST", f"{PREFIX}/traces/t-1/feedback-scores/delete", {"name": "cap"}),
        ("POST", f"{PREFIX}/experiments/delete", {"ids": ["e-1"]}),
        ("DELETE", f"{PREFIX}/datasets/d-1", None)]


WRITER_CALLS = {
    "create_dataset": lambda w: w.create_dataset("cap tasks"),
    "dataset_id": lambda w: w.dataset_id("cap tasks"),
    "upsert_dataset_item": lambda w: w.upsert_dataset_item("cap tasks", "item-1", {}),
    "delete_dataset": lambda w: w.delete_dataset("d-1"),
    "create_experiment": lambda w: w.create_experiment("e-1", "cfg", "cap tasks"),
    "link_trace": lambda w: w.link_trace("e-1", "item-1", "t-1"),
    "delete_experiment": lambda w: w.delete_experiment("e-1"),
    "put_feedback_scores": lambda w: w.put_feedback_scores([{"id": "t-1"}], "proj-x"),
    "delete_feedback_score": lambda w: w.delete_feedback_score("t-1", "cap"),
}


def test_every_call_of_the_writer_is_held_to_its_failure_here():
    public = {name for name, value in vars(ex.ExperimentWriter).items()
              if callable(value) and not name.startswith("_")}
    assert public == set(WRITER_CALLS)


@pytest.mark.parametrize("name", sorted(WRITER_CALLS))
def test_an_answer_a_call_does_not_take_raises_with_its_status_and_words(opik, name):
    opik.answers += [(500, OPIK_500)]
    with pytest.raises(ex.OpikWriteError) as raised:
        WRITER_CALLS[name](opik.writer)
    assert "HTTP 500" in str(raised.value)
    assert "error processing your request" in str(raised.value)
    assert len(opik.seen) == 1                       # said once, never tried again


@pytest.mark.parametrize("name", sorted(set(WRITER_CALLS) - {"create_dataset",
                                                             "create_experiment"}))
def test_only_the_two_creates_take_a_conflict(opik, name):
    opik.answers += [(409, {"errors": ["conflict"]})]
    with pytest.raises(ex.OpikWriteError, match="HTTP 409"):
        WRITER_CALLS[name](opik.writer)


@pytest.mark.parametrize("failure", [
    urllib.error.URLError(ConnectionRefusedError(61, "Connection refused")),
    TimeoutError("The read operation timed out"),    # an OSError, not a URLError
])
def test_a_server_that_cannot_be_reached_or_read_raises_the_writers_own_error(
        monkeypatch, failure):
    def refuse(_request, timeout=None):
        raise failure

    monkeypatch.setattr(ex.urllib.request, "urlopen", refuse)
    with pytest.raises(ex.OpikWriteError) as raised:
        ex.ExperimentWriter("http://opik.invalid/api/v1/private").dataset_id("cap tasks")
    assert raised.value.__cause__ is failure


# --- a capability run, described once, written to the run's store ----------------

T1, T2, T3 = "0196e4a1-0000-7000-8000-00000000000a", "0196e4a1-0000-7000-8000-00000000000b", \
    "0196e4a1-0000-7000-8000-00000000000c"


def _record(**changes) -> ex.ExperimentRecord:
    """harbor_walk, both trials traced, and ferry_note, whose trials left no trace."""
    walk = ex.TaskRecord(item_id=ex.stable_id("cap_tide:harbor_walk"), trace_id=T1,
                         data={"input": "plan a harbor walk", "expected": "07:40",
                               "suite": "cap_tide", "method": "contains"},
                         task_success=0.5, pass_hat_k=0.0,
                         trials=(ex.TrialTrace(0, T1, 1.0, 2000.0),
                                 ex.TrialTrace(1, T2, 0.0, 1500.0)))
    ferry = ex.TaskRecord(item_id=ex.stable_id("cap_judged:ferry_note"), trace_id=None,
                          data={"input": "draft a ferry note", "expected": "rubric",
                                "suite": "cap_judged", "method": "judge"},
                          task_success=0.0, pass_hat_k=0.0, trials=())
    fields = dict(dataset="fermix-capability",
                  description="Fermix capability tasks (ground-truth scored)",
                  config_id="openai/gpt-x/high", run_id="20261219T080000Z0000abcd",
                  repetitions=2, tasks=(walk, ferry))
    fields.update(changes)
    return ex.ExperimentRecord(**fields)


def test_the_record_names_its_experiment_for_the_configuration_and_the_run():
    record = _record()
    assert record.name == "openai/gpt-x/high"
    assert record.metadata == {"run_id": "20261219T080000Z0000abcd",
                               "config_id": "openai/gpt-x/high"}
    assert list(record.metadata) == ["run_id", "config_id"]   # Opik's body, key for key


@pytest.mark.parametrize("build, words", [
    (lambda: ex.TrialTrace(-1, T1, 1.0, 1.0), "trial"),
    (lambda: ex.TrialTrace(0, "", 1.0, 1.0), "trace_id"),
    (lambda: ex.TaskRecord(item_id="i", trace_id=None, data={"input": "q"},
                           task_success=0.0, pass_hat_k=0.0, trials=()), "expected"),
    (lambda: _record(repetitions=0), "repetitions"),
    (lambda: _record(config_id=""), "config_id"),
    (lambda: _record(tasks=_record().tasks[:1] * 2), "item ids"),
])
def test_a_record_that_could_not_be_written_whole_is_refused_where_it_is_built(build, words):
    with pytest.raises(ValueError, match=words):
        build()


def test_write_hands_the_record_to_the_writer_of_the_runs_store(monkeypatch):
    from evallib import arize_phoenix_experiments
    calls = []
    monkeypatch.setattr(ex, "write_opik", lambda cfg, record: calls.append(
        ("opik", cfg, record)) or "opik-experiment")
    monkeypatch.setattr(arize_phoenix_experiments, "write", lambda cfg, record: calls.append(
        ("arize_phoenix", cfg, record)) or "phoenix-experiment")
    record = _record()
    opik, phoenix = SimpleNamespace(backend="opik"), SimpleNamespace(backend="arize_phoenix")
    assert ex.write(opik, record) == "opik-experiment"
    assert ex.write(phoenix, record) == "phoenix-experiment"
    assert calls == [("opik", opik, record), ("arize_phoenix", phoenix, record)]
    with pytest.raises(ValueError, match="trace backend must be one of"):
        ex.write(SimpleNamespace(backend="langfuse"), record)


def _opik_cfg(server):
    return SimpleNamespace(backend="opik", project="cap-proj", api_key=None, workspace=None,
                           base_url=f"http://127.0.0.1:{server.server_address[1]}{PREFIX}")


def test_the_opik_write_sends_what_it_always_sent(opik, capsys):
    # The requests write_opik sent from bin/run_capability.py, before the write-back
    # took a store-neutral record: same endpoints, ids, score names, values and order.
    opik.answers += [(201, None), (201, None), (204, None), (204, None), (204, None),
                     (204, None)]
    record = _record()
    experiment_id = ex.stable_id("cap:openai/gpt-x/high:20261219T080000Z0000abcd")
    assert ex.write(_opik_cfg(opik), record) == experiment_id
    assert capsys.readouterr().err == ""
    walk, ferry = record.tasks
    [dataset, experiment, walk_item, link, ferry_item, scores] = opik.seen
    assert dataset == ("POST", f"{PREFIX}/datasets", {
        "name": "fermix-capability",
        "description": "Fermix capability tasks (ground-truth scored)"})
    assert experiment == ("POST", f"{PREFIX}/experiments", {
        "id": experiment_id, "name": "openai/gpt-x/high", "dataset_name": "fermix-capability",
        "metadata": {"run_id": "20261219T080000Z0000abcd", "config_id": "openai/gpt-x/high"}})
    assert walk_item == ("PUT", f"{PREFIX}/datasets/items", {
        "dataset_name": "fermix-capability",
        "items": [{"id": walk.item_id, "source": "sdk", "data": walk.data}]})
    [item] = link[2]["experiment_items"]
    assert link[:2] == ("POST", f"{PREFIX}/experiments/items") and item["id"][14] == "7"
    assert {k: v for k, v in item.items() if k != "id"} == {
        "experiment_id": experiment_id, "dataset_item_id": walk.item_id, "trace_id": T1}
    assert ferry_item == ("PUT", f"{PREFIX}/datasets/items", {
        "dataset_name": "fermix-capability",
        "items": [{"id": ferry.item_id, "source": "sdk", "data": ferry.data}]})
    assert scores == ("PUT", f"{PREFIX}/traces/feedback-scores", {"scores": [
        {"id": T1, "name": "cap_task_success", "value": 0.5, "source": "sdk",
         "project_name": "cap-proj"},
        {"id": T1, "name": "cap_pass_hat_k", "value": 0.0, "source": "sdk",
         "project_name": "cap-proj"},
        {"id": T1, "name": "cap_trial_success", "value": 1.0, "source": "sdk",
         "project_name": "cap-proj"},
        {"id": T2, "name": "cap_trial_success", "value": 0.0, "source": "sdk",
         "project_name": "cap-proj"}]})


def test_an_opik_failure_before_the_experiment_exists_returns_no_id_and_says_so(opik, capsys):
    opik.answers += [(500, OPIK_500)]
    assert ex.write(_opik_cfg(opik), _record()) is None
    err = capsys.readouterr().err
    assert err.startswith("  ! Opik writeback failed (scores still local): POST /datasets: "
                          "HTTP 500") and err.count("\n") == 1
    assert len(opik.seen) == 1


def test_an_opik_scores_failure_after_the_experiment_exists_keeps_its_id(opik, capsys):
    opik.answers += [(201, None), (201, None), (204, None), (204, None), (204, None),
                     (500, OPIK_500)]
    experiment_id = ex.stable_id("cap:openai/gpt-x/high:20261219T080000Z0000abcd")
    assert ex.write(_opik_cfg(opik), _record()) == experiment_id
    err = capsys.readouterr().err
    assert err.startswith("  ! 4 feedback scores dropped: PUT /traces/feedback-scores: "
                          "HTTP 500") and err.count("\n") == 1


# --- what the live check leaves behind, with no Opik ---------------------------

class _Trace:
    """A reader whose trace holds the score for its first `reads_held` reads."""

    def __init__(self, reads_held: int):
        self.reads_held, self.reads = reads_held, 0

    def get_trace(self, _trace_id):
        self.reads += 1
        held = self.reads <= self.reads_held
        return {"feedback_scores": [{"name": "s-1"}] if held else []}


class _Deletes:
    def __init__(self):
        self.deleted = []

    def delete_feedback_score(self, trace_id, name):
        self.deleted.append((trace_id, name))


@pytest.fixture
def no_gap(monkeypatch):
    monkeypatch.setattr(live.time, "sleep", lambda _seconds: None)


def test_a_removal_opik_did_not_take_is_asked_for_again_and_then_said(no_gap):
    asked = []

    def slow_twice():
        asked.append(1)
        if len(asked) < live.REMOVAL_TRIES:
            raise ex.OpikWriteError("POST /x: timed out")

    assert live._removal("score s-1", slow_twice) == [] and len(asked) == live.REMOVAL_TRIES

    def never():
        asked.append(1)
        raise ex.OpikWriteError("POST /x: HTTP 500: 'down'")

    del asked[:]
    assert live._removal("score s-1", never) == ["score s-1 (POST /x: HTTP 500: 'down')"]
    assert len(asked) == live.REMOVAL_TRIES


def test_a_score_is_removed_only_once_the_trace_is_read_without_it(no_gap):
    writer, trace = _Deletes(), _Trace(reads_held=3)
    live._remove_score(writer, trace, "t-1", "s-1")
    assert writer.deleted == [("t-1", "s-1")] and trace.reads == 4
    stuck = _Trace(reads_held=10 ** 6)
    with pytest.raises(ex.OpikWriteError, match="still on the trace"):
        live._remove_score(writer, stuck, "t-1", "s-1")
    assert stuck.reads == live.SCORE_READS


if __name__ == "__main__":
    sys.exit(pytest.main([__file__, "-q"]))
