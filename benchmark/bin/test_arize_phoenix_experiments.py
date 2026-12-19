#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pytest>=8"]
# ///
"""Specs for the Arize Phoenix experiment writer (evallib/arize_phoenix_experiments.py).

Every write goes to a stub Phoenix on 127.0.0.1:0, in a thread, that keeps datasets,
experiments, runs, evaluations and trace annotations in memory and answers as the live
Phoenix 23.2.0 did when the module's docstring was checked against it: an `append`
upload creates the dataset and upserts examples by id, a run names its example by
node id and a second run in the same slot is refused with 409, an evaluation upserts by
(run, name), an annotation by (trace, name, identifier), and a batch naming a trace
Phoenix does not hold is refused whole with 404. No real Phoenix, no network; the round
trip against a live one is `bin/live_arize_phoenix_writeback.py`, run only when asked.
Run: `uv run bin/test_arize_phoenix_experiments.py`.
"""
from __future__ import annotations

import copy
import json
import os
import sys
import threading
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from types import SimpleNamespace

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import evallib.traces as traces_mod  # noqa: E402
from evallib import arize_phoenix_experiments as phx  # noqa: E402
from evallib.experiments import ExperimentRecord, TaskRecord, TrialTrace  # noqa: E402

DATASET = "fermix-capability"
T_A1, T_A2, T_B1 = "a" * 32, "b" * 32, "c" * 32


# --- a stub Phoenix -----------------------------------------------------------------

class StubPhoenix:
    """The write surface the writer uses, over in-memory state, as Phoenix 23 answers.

    `fail` maps (method, path) to a status answered once, before that request is served.
    `traces` holds the trace ids Phoenix has, which annotations may name."""

    def __init__(self):
        self.datasets: dict[str, dict] = {}         # by name
        self.experiments: list[dict] = []           # oldest first
        self.runs: dict[str, list[dict]] = {}       # by experiment id
        self.evaluations: dict[tuple, dict] = {}    # by (run id, name)
        self.annotations: dict[tuple, dict] = {}    # by (trace id, name, identifier)
        self.traces = {T_A1, T_A2, T_B1}
        self.fail: dict[tuple[str, str], int] = {}
        self.requests: list[tuple[str, str, dict, object]] = []
        self.rows = 0
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), self._handler())
        self.thread = threading.Thread(target=self.server.serve_forever,
                                       kwargs={"poll_interval": 0.01}, daemon=True)

    @property
    def base(self) -> str:
        return f"http://127.0.0.1:{self.server.server_address[1]}"

    def posted(self, path: str) -> list:
        return [body for method, p, _q, body in self.requests if (method, p) == ("POST", path)]

    def _row(self, kind: str) -> str:
        self.rows += 1
        return f"{kind}:{self.rows}"

    def _handler(self):
        stub = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_args):
                pass

            def _answer(self, status: int, body=None) -> None:
                payload = b"" if body is None else (
                    body.encode() if isinstance(body, str) else json.dumps(body).encode())
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

            def _route(self, method: str):
                url = urllib.parse.urlsplit(self.path)
                path = urllib.parse.unquote(url.path)
                query = urllib.parse.parse_qs(url.query, keep_blank_values=True)
                length = int(self.headers.get("Content-Length") or 0)
                body = json.loads(self.rfile.read(length)) if length else None
                stub.requests.append((method, path, query, body))
                status = stub.fail.pop((method, path), None)
                if status is not None:
                    return self._answer(status, "scripted failure")
                return self._answer(*stub.answer(method, path, query, body))

            def do_GET(self):
                self._route("GET")

            def do_POST(self):
                self._route("POST")

        return Handler

    def answer(self, method: str, path: str, query: dict, body) -> tuple[int, object]:
        parts = path.strip("/").split("/")
        if (method, path) == ("POST", "/v1/datasets/upload"):
            return self._upload(query, body)
        if method == "GET" and parts[:2] == ["v1", "datasets"] and parts[3:] == ["examples"]:
            return self._examples(parts[2])
        if parts[:2] == ["v1", "datasets"] and parts[3:] == ["experiments"]:
            if method == "GET":
                return 200, self._page(list(reversed(self._of_dataset(parts[2]))), query)
            return self._create_experiment(parts[2], body)
        if parts[:2] == ["v1", "experiments"] and parts[3:] == ["runs"]:
            if method == "GET":
                return 200, self._page(self.runs.get(parts[2], []), query)
            return self._create_run(parts[2], body)
        if (method, path) == ("POST", "/v1/experiment_evaluations"):
            return self._evaluate(body)
        if (method, path) == ("POST", "/v1/trace_annotations"):
            return self._annotate(query, body)
        return 404, "no such route in the stub"

    def _dataset_by_id(self, dataset_id: str) -> dict | None:
        return next((d for d in self.datasets.values() if d["id"] == dataset_id), None)

    def _upload(self, query: dict, body: dict) -> tuple[int, object]:
        if query.get("sync") != ["true"] or body.get("action") != "append":
            return 422, "the stub serves a synchronous append only"
        dataset = self.datasets.get(body["name"])
        if dataset is None:
            dataset = {"id": self._row("Dataset"), "description": body.get("description"),
                       "examples": {}, "versions": 0}
            self.datasets[body["name"]] = dataset
        changed = False
        for i, example_id in enumerate(body["example_ids"]):
            content = {"input": body["inputs"][i], "output": body["outputs"][i],
                       "metadata": body["metadata"][i]}
            known = dataset["examples"].get(example_id)
            if known is None:
                dataset["examples"][example_id] = {"node_id": self._row("DatasetExample"),
                                                   **content}
                changed = True
            elif {k: known[k] for k in content} != content:
                known.update(content)
                changed = True
        dataset["versions"] += int(changed)
        # Phoenix answers an unchanged upload with the dataset's FIRST version.
        version = dataset["versions"] if changed else 1
        return 200, {"data": {"dataset_id": dataset["id"], "version_id": f"Version:{version}"}}

    def _examples(self, dataset_id: str) -> tuple[int, object]:
        dataset = self._dataset_by_id(dataset_id)
        if dataset is None:
            return 404, "Dataset does not exist"
        examples = [{"id": example_id, **copy.deepcopy(example)}
                    for example_id, example in dataset["examples"].items()]
        return 200, {"data": {"dataset_id": dataset_id, "examples": examples}}

    def _of_dataset(self, dataset_id: str) -> list[dict]:
        return [e for e in self.experiments if e["dataset_id"] == dataset_id]

    def _create_experiment(self, dataset_id: str, body: dict) -> tuple[int, object]:
        if self._dataset_by_id(dataset_id) is None:
            return 422, f"Invalid dataset ID format: {dataset_id}"
        experiment = {"id": self._row("Experiment"), "dataset_id": dataset_id,
                      "name": body.get("name"), "metadata": body.get("metadata") or {},
                      "repetitions": body.get("repetitions", 1),
                      "project_name": f"Experiment-{self.rows:024x}"}
        self.experiments.append(experiment)
        return 200, {"data": copy.deepcopy(experiment)}

    def _create_run(self, experiment_id: str, body: dict) -> tuple[int, object]:
        nodes = {example["node_id"] for dataset in self.datasets.values()
                 for example in dataset["examples"].values()}
        if body["dataset_example_id"] not in nodes:
            return 500, "Internal Server Error"     # Phoenix's answer to a bare example id
        runs = self.runs.setdefault(experiment_id, [])
        for run in runs:
            if (run["dataset_example_id"], run["repetition_number"]) == (
                    body["dataset_example_id"], body["repetition_number"]):
                return 409, (f"Experiment run {run['id']} already exists with a successful "
                             "result and cannot be updated")
        run = {**body, "id": self._row("ExperimentRun"), "experiment_id": experiment_id}
        runs.append(run)
        return 200, {"data": {"id": run["id"]}}

    def _evaluate(self, body: dict) -> tuple[int, object]:
        key = (body["experiment_run_id"], body["name"])
        known = self.evaluations.get(key)
        row = known["id"] if known else self._row("ExperimentEvaluation")
        self.evaluations[key] = {**body, "id": row}
        return 200, {"data": {"id": row}}

    def _annotate(self, query: dict, body: dict) -> tuple[int, object]:
        if query.get("sync") != ["true"]:
            return 200, {"data": []}                # Phoenix's asynchronous answer
        unknown = list(dict.fromkeys(row["trace_id"] for row in body["data"]
                                     if row["trace_id"] not in self.traces))
        if unknown:
            return 404, f"Traces with IDs {', '.join(unknown)} do not exist."
        ids = []
        for row in body["data"]:
            key = (row["trace_id"], row["name"], row.get("identifier", ""))
            known = self.annotations.get(key)
            ids.append({"id": known["id"] if known else self._row("TraceAnnotation")})
            self.annotations[key] = {**row, "id": ids[-1]["id"]}
        return 200, {"data": ids}

    @staticmethod
    def _page(rows: list[dict], query: dict) -> dict:
        offset = int(query.get("cursor", ["0"])[0])
        limit = int(query["limit"][0])
        page = rows[offset:offset + limit]
        more = offset + limit < len(rows)
        return {"data": copy.deepcopy(page), "next_cursor": str(offset + limit) if more else None}


@pytest.fixture
def phoenix():
    stub = StubPhoenix()
    stub.thread.start()
    yield stub
    stub.server.shutdown()
    stub.server.server_close()


@pytest.fixture(autouse=True)
def no_sleep(monkeypatch):
    """A read retried after a 5xx sleeps through the shared module's clock; none waits."""
    calls: list[float] = []
    monkeypatch.setattr(traces_mod.time, "sleep", calls.append)
    return calls


def _cfg(stub: StubPhoenix):
    return SimpleNamespace(backend="arize_phoenix", base_url=stub.base, project="fermix-cap",
                           ui_base=stub.base)


def _record(**task_a_changes) -> ExperimentRecord:
    """Two tasks: harbor_walk, its two trials traced, and ferry_note, one trial traced."""
    task_a = dict(item_id="item-a", trace_id=T_A1, task_success=0.5, pass_hat_k=0.0,
                  data={"input": "plan a harbor walk", "expected": "07:40",
                        "suite": "cap_tide", "method": "contains"},
                  trials=(TrialTrace(0, T_A1, 1.0, 2000.0), TrialTrace(1, T_A2, 0.0, 1500.0)))
    task_a.update(task_a_changes)
    task_b = TaskRecord(item_id="item-b", trace_id=T_B1, task_success=1.0, pass_hat_k=1.0,
                        data={"input": "draft a ferry note", "expected": "rubric",
                              "suite": "cap_judged", "method": "judge"},
                        trials=(TrialTrace(0, T_B1, 1.0, 900.0),))
    return ExperimentRecord(dataset=DATASET, description="Fermix capability tasks",
                            config_id="openai/gpt-x/high", run_id="20261219T080000Z0000abcd",
                            repetitions=2, tasks=(TaskRecord(**task_a), task_b))


def _state(stub: StubPhoenix) -> dict:
    """What Phoenix holds, as counts: the thing a second write must not move."""
    dataset = stub.datasets[DATASET]
    return {"examples": len(dataset["examples"]), "versions": dataset["versions"],
            "experiments": len(stub.experiments),
            "runs": sum(len(runs) for runs in stub.runs.values()),
            "evaluations": len(stub.evaluations), "annotations": len(stub.annotations)}


# --- a first write ------------------------------------------------------------------

def test_a_first_write_records_the_task_set_the_run_its_trials_and_every_score(
        phoenix, capsys):
    experiment_id = phx.write(_cfg(phoenix), _record())
    assert capsys.readouterr().err == ""

    [upload] = phoenix.posted("/v1/datasets/upload")
    assert upload == {
        "action": "append", "name": DATASET, "description": "Fermix capability tasks",
        "inputs": [{"input": "plan a harbor walk"}, {"input": "draft a ferry note"}],
        "outputs": [{"expected": "07:40"}, {"expected": "rubric"}],
        "metadata": [{"suite": "cap_tide", "method": "contains"},
                     {"suite": "cap_judged", "method": "judge"}],
        "example_ids": ["item-a", "item-b"]}

    [experiment] = phoenix.experiments
    assert experiment_id == experiment["id"]
    assert (experiment["name"], experiment["metadata"], experiment["repetitions"]) == (
        "openai/gpt-x/high",
        {"run_id": "20261219T080000Z0000abcd", "config_id": "openai/gpt-x/high"}, 2)

    examples = phoenix.datasets[DATASET]["examples"]
    runs = phoenix.runs[experiment_id]
    # Each trial is a run of its task's example, named by the example's node id, its
    # repetition the trial counted from 1, carrying its trace and its outcome.
    assert [(r["dataset_example_id"], r["repetition_number"], r["trace_id"], r["output"])
            for r in runs] == [
        (examples["item-a"]["node_id"], 1, T_A1, {"success": 1.0}),
        (examples["item-a"]["node_id"], 2, T_A2, {"success": 0.0}),
        (examples["item-b"]["node_id"], 1, T_B1, {"success": 1.0})]
    assert all(r["start_time"] < r["end_time"] for r in runs)

    assert {(run, name): (e["annotator_kind"], e["result"])
            for (run, name), e in phoenix.evaluations.items()} == {
        (runs[0]["id"], "cap_trial_success"): ("CODE", {"score": 1.0}),
        (runs[1]["id"], "cap_trial_success"): ("CODE", {"score": 0.0}),
        (runs[2]["id"], "cap_trial_success"): ("CODE", {"score": 1.0})}

    assert {key: (a["annotator_kind"], a["result"], a["metadata"])
            for key, a in phoenix.annotations.items()} == {
        (T_A1, "cap_task_success", DATASET): ("CODE", {"score": 0.5}, experiment["metadata"]),
        (T_A1, "cap_pass_hat_k", DATASET): ("CODE", {"score": 0.0}, experiment["metadata"]),
        (T_A1, "cap_trial_success", DATASET): ("CODE", {"score": 1.0}, experiment["metadata"]),
        (T_A2, "cap_trial_success", DATASET): ("CODE", {"score": 0.0}, experiment["metadata"]),
        (T_B1, "cap_task_success", DATASET): ("CODE", {"score": 1.0}, experiment["metadata"]),
        (T_B1, "cap_pass_hat_k", DATASET): ("CODE", {"score": 1.0}, experiment["metadata"]),
        (T_B1, "cap_trial_success", DATASET): ("CODE", {"score": 1.0}, experiment["metadata"])}


def test_a_task_no_trial_of_which_left_a_trace_is_an_example_with_no_run_or_score(phoenix):
    experiment_id = phx.write(_cfg(phoenix), _record(trace_id=None, trials=()))
    assert set(phoenix.datasets[DATASET]["examples"]) == {"item-a", "item-b"}
    assert [r["trace_id"] for r in phoenix.runs[experiment_id]] == [T_B1]
    assert {trace for trace, _name, _identifier in phoenix.annotations} == {T_B1}


# --- a second write -----------------------------------------------------------------

def test_a_second_write_of_the_same_run_finds_everything_and_adds_nothing(phoenix, capsys):
    first = phx.write(_cfg(phoenix), _record())
    before = _state(phoenix)
    phoenix.requests.clear()
    assert phx.write(_cfg(phoenix), _record()) == first
    assert capsys.readouterr().err == ""
    assert _state(phoenix) == before
    # The experiment and its runs were read, never made again.
    posted = {path for method, path, _q, _b in phoenix.requests if method == "POST"}
    assert posted == {"/v1/datasets/upload", "/v1/experiment_evaluations",
                      "/v1/trace_annotations"}


def test_a_task_whose_definition_changed_is_updated_in_place(phoenix):
    phx.write(_cfg(phoenix), _record())
    before = _state(phoenix)
    node = phoenix.datasets[DATASET]["examples"]["item-a"]["node_id"]
    changed = {"input": "plan a harbor walk at dawn", "expected": "06:10",
               "suite": "cap_tide", "method": "contains"}
    phx.write(_cfg(phoenix), _record(data=changed))
    example = phoenix.datasets[DATASET]["examples"]["item-a"]
    assert (example["node_id"], example["input"], example["output"]) == (
        node, {"input": "plan a harbor walk at dawn"}, {"expected": "06:10"})
    assert _state(phoenix) == {**before, "versions": before["versions"] + 1}


def test_the_runs_experiment_is_found_by_its_metadata_on_any_page(phoenix, monkeypatch):
    monkeypatch.setattr(phx, "_EXPERIMENT_PAGE", 2)
    first = phx.write(_cfg(phoenix), _record())
    dataset_id = phoenix.datasets[DATASET]["id"]
    for n in range(5):                              # newer experiments of other runs
        phoenix._create_experiment(dataset_id, {"name": "openai/gpt-x/high",
                                                "metadata": {"run_id": f"other-{n}",
                                                             "config_id": "openai/gpt-x/high"}})
    assert phx.write(_cfg(phoenix), _record()) == first
    assert len(phoenix.experiments) == 6


# --- refusals: said once on stderr, nothing guessed ---------------------------------

def test_a_failure_before_the_experiment_exists_returns_no_id_and_says_so(phoenix, capsys):
    phoenix.fail[("POST", "/v1/datasets/upload")] = 503
    assert phx.write(_cfg(phoenix), _record()) is None
    err = capsys.readouterr().err
    assert err.startswith("  ! Arize Phoenix writeback failed (scores still local): ")
    assert "POST /v1/datasets/upload: HTTP 503" in err and err.count("\n") == 1
    # A write is never repeated, and nothing after it was tried.
    assert [(m, p) for m, p, _q, _b in phoenix.requests] == [("POST", "/v1/datasets/upload")]


def test_a_read_phoenix_could_not_answer_is_tried_again(phoenix, no_sleep):
    examples = "/v1/datasets/Dataset:1/examples"
    phoenix.fail[("GET", examples)] = 503
    assert phx.write(_cfg(phoenix), _record()) is not None
    assert [p for m, p, _q, _b in phoenix.requests if m == "GET"].count(examples) == 2
    assert no_sleep == [0.5]


def test_a_scores_failure_after_the_experiment_exists_keeps_its_id(phoenix, capsys):
    phoenix.traces.discard(T_B1)                     # a trace Phoenix does not hold
    experiment_id = phx.write(_cfg(phoenix), _record())
    assert experiment_id == phoenix.experiments[0]["id"]
    err = capsys.readouterr().err
    assert err.startswith("  ! Arize Phoenix scores not all written (3 evaluations, "
                          "7 trace annotations): ")
    assert f"Traces with IDs {T_B1} do not exist" in err and err.count("\n") == 1
    assert len(phoenix.evaluations) == 3 and phoenix.annotations == {}


def test_two_experiments_for_one_run_are_refused_not_chosen_between(phoenix, capsys):
    phx.write(_cfg(phoenix), _record())
    dataset_id = phoenix.datasets[DATASET]["id"]
    phoenix._create_experiment(dataset_id, copy.deepcopy(phoenix.experiments[0]))
    phoenix.requests.clear()
    assert phx.write(_cfg(phoenix), _record()) is None
    assert "2 experiments on dataset 'fermix-capability' carry run " \
           "20261219T080000Z0000abcd of openai/gpt-x/high" in capsys.readouterr().err
    assert not phoenix.posted(f"/v1/experiments/{phoenix.experiments[0]['id']}/runs")


def test_a_listing_past_its_page_cap_is_refused_before_anything_is_created(
        phoenix, monkeypatch, capsys):
    phx.write(_cfg(phoenix), _record())
    monkeypatch.setattr(phx, "_EXPERIMENT_PAGE", 1)
    monkeypatch.setattr(phx, "_EXPERIMENT_PAGES", 1)
    dataset_id = phoenix.datasets[DATASET]["id"]
    phoenix._create_experiment(dataset_id, {"name": "x", "metadata": {}})
    assert phx.write(_cfg(phoenix), _record()) is None
    assert "page cap reached (1 pages of 1)" in capsys.readouterr().err
    assert len(phoenix.experiments) == 2


def test_a_trial_slot_holding_another_trace_is_refused(phoenix, capsys):
    experiment_id = phx.write(_cfg(phoenix), _record())
    phoenix.runs[experiment_id][1]["trace_id"] = "d" * 32
    assert phx.write(_cfg(phoenix), _record()) is None
    err = capsys.readouterr().err
    assert f"repetition 2 already holds trace {'d' * 32}, not {T_A2}" in err


def test_an_answer_without_what_phoenix_promises_is_an_error_not_a_guess(phoenix, capsys,
                                                                         monkeypatch):
    monkeypatch.setattr(phoenix, "_upload", lambda _q, _b: (200, {"data": {}}))
    assert phx.write(_cfg(phoenix), _record()) is None
    assert "POST /v1/datasets/upload: answered without a dataset_id" in \
        capsys.readouterr().err


def test_a_phoenix_that_cannot_be_reached_is_said_once(capsys):
    cfg = SimpleNamespace(backend="arize_phoenix", base_url="http://127.0.0.1:9",
                          project="fermix-cap")
    assert phx.write(cfg, _record()) is None
    err = capsys.readouterr().err
    assert err.startswith("  ! Arize Phoenix writeback failed (scores still local): "
                          "POST /v1/datasets/upload: ")
    assert err.count("\n") == 1


def test_annotations_go_a_thousand_to_a_request(phoenix):
    trials = tuple(TrialTrace(n, f"{n:032x}", 1.0, 10.0) for n in range(1200))
    phoenix.traces.update(trial.trace_id for trial in trials)
    phx.write(_cfg(phoenix), _record(trials=trials))
    sizes = [len(body["data"]) for body in phoenix.posted("/v1/trace_annotations")]
    assert sizes == [1000, 205]       # 2 + 1200 on harbor_walk, 3 on ferry_note
    assert all(query == {"sync": ["true"]} for method, path, query, _b in phoenix.requests
               if path == "/v1/trace_annotations")


if __name__ == "__main__":
    sys.exit(pytest.main([__file__, "-q"]))
