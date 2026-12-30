#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pytest>=8", "pyyaml>=6,<7", "certifi"]
# ///
"""The Arize Phoenix write-back against a LIVE Phoenix, run only when asked for.

This is not a developer test: `make tests`, the gate and CI never run it, and it never
starts because a port happens to answer. `make arize-phoenix-live` (or
`EVAL_TRACE_BACKEND=arize_phoenix uv run bin/live_arize_phoenix_writeback.py`) is the
one way in.

It WRITES to the Arize Phoenix a runner would write to: config.yaml's `arize_phoenix`
section under the runners' own environment (ARIZE_PHOENIX_BASE_URL). Everything it
makes is its own, named for this run alone (`fermix-writeback-probe-<run>`, so two runs
at once share nothing): a project holding three invented traces, and, through
evallib.experiments.write, a dataset of two invented tasks, the experiment of an
invented run, its runs and evaluations, and annotations on those traces. It never
writes to the project config.yaml names, and it deletes everything it made before it
ends.

Asked for, it runs: a Phoenix that cannot be reached fails here and is never skipped.
It proves what the hermetic specs cannot: that a live Phoenix takes the requests
`bin/test_arize_phoenix_experiments.py` holds the writer to, that every score lands
where the writer says, that a second write of the same run adds nothing, that a task
whose definition changed is updated in place, and that an annotation on a trace
Phoenix does not hold is refused.
"""
from __future__ import annotations

import dataclasses
import json
import os
import secrets
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timedelta, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
SKILL_DIR = os.path.dirname(HERE)
sys.path.insert(0, HERE)

import pytest  # noqa: E402

from evallib import arize_phoenix_experiments as phx  # noqa: E402
from evallib import config as cfgmod  # noqa: E402
from evallib import experiments as ex  # noqa: E402
from evallib.arize_phoenix import ArizePhoenixClient, ArizePhoenixError  # noqa: E402

# Phoenix inserts the spans it accepts from a queue: the project is read until its
# traces show, at most this many times, this far apart.
TRACE_READS = 40
TRACE_READ_GAP_S = 0.25


@pytest.fixture(scope="module")
def phoenix():
    traces = cfgmod.load(SKILL_DIR).traces
    if traces.backend != "arize_phoenix":
        raise RuntimeError(f"traces.backend is {traces.backend}; run with "
                           "EVAL_TRACE_BACKEND=arize_phoenix (make arize-phoenix-live sets it)")
    return traces


@pytest.fixture
def probe():
    """This run's own name, for every project and dataset it makes."""
    return f"fermix-writeback-probe-{ex.uuid7()[-12:]}"


def _call(base: str, method: str, path: str, body=None, params=None) -> tuple[int, object]:
    """One request; its status and its JSON (or text) answer."""
    url = base + path + ("?" + urllib.parse.urlencode(params, doseq=True) if params else "")
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(url, data=data, method=method,
                                 headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=20) as resp:
            raw = resp.read().decode()
            status = resp.status
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read().decode(errors="replace")[:300]
    return status, (json.loads(raw) if raw.strip() else None)


def _ok(answer: tuple[int, object], status: int = 200):
    assert answer[0] == status, answer
    return answer[1]


# --- the invented world -------------------------------------------------------

def _post_traces(base: str, project: str, trace_ids: list[str]) -> None:
    """Make the project and one closed invented turn per trace id, then wait until
    Phoenix shows them all."""
    _ok(_call(base, "POST", "/v1/projects", {"name": project,
                                            "description": "live write-back check"}))
    now = datetime.now(timezone.utc)
    spans = [{"name": "agent:main", "span_kind": "AGENT", "parent_id": None,
              "context": {"trace_id": trace_id, "span_id": secrets.token_hex(8)},
              "start_time": now.isoformat(), "end_time": (now + timedelta(seconds=2)).isoformat(),
              "status_code": "OK", "status_message": "", "events": [],
              "attributes": {"session.id": "cli:e2e-writeback-probe", "fermix.span_count": 0,
                             "input.value": "When does the harbor ferry leave on Saturday?",
                             "output.value": "The ferry leaves at 07:40."}}
             for trace_id in trace_ids]
    _ok(_call(base, "POST", f"/v1/projects/{project}/spans", {"data": spans}), 202)
    reader = ArizePhoenixClient(base, project)
    for _ in range(TRACE_READS):
        if {t["id"] for t in reader.list_traces()} == set(trace_ids):
            return
        time.sleep(TRACE_READ_GAP_S)
    raise AssertionError(f"Phoenix showed the traces of {project} in no "
                         f"{TRACE_READS} reads")


def _record(probe: str, traces: list[str], walk_input: str) -> ex.ExperimentRecord:
    walk = ex.TaskRecord(item_id=ex.stable_id(f"{probe}:harbor_walk"), trace_id=traces[0],
                         data={"input": walk_input, "expected": "07:40",
                               "suite": "cap_tide", "method": "contains"},
                         task_success=0.5, pass_hat_k=0.0,
                         trials=(ex.TrialTrace(0, traces[0], 1.0, 2400.0),
                                 ex.TrialTrace(1, traces[1], 0.0, 1900.0)))
    ferry = ex.TaskRecord(item_id=ex.stable_id(f"{probe}:ferry_note"), trace_id=traces[2],
                          data={"input": "draft a note about the ferry change",
                                "expected": "rubric", "suite": "cap_judged", "method": "judge"},
                          task_success=1.0, pass_hat_k=1.0,
                          trials=(ex.TrialTrace(0, traces[2], 1.0, 1200.0),))
    return ex.ExperimentRecord(dataset=probe, description="live write-back check",
                               config_id="probe/model-x/high", run_id=f"live-{probe[-12:]}",
                               repetitions=2, tasks=(walk, ferry))


# --- what Phoenix holds -------------------------------------------------------

def _dataset_id(base: str, name: str) -> str | None:
    datasets = _ok(_call(base, "GET", "/v1/datasets", params={"name": name}))["data"]
    return datasets[0]["id"] if datasets else None


def _held(base: str, project: str, dataset_id: str, record: ex.ExperimentRecord) -> dict:
    """Everything the write left, read back on Phoenix's own endpoints."""
    examples = _ok(_call(base, "GET", f"/v1/datasets/{dataset_id}/examples"))["data"]["examples"]
    by_node = {e["node_id"]: e["id"] for e in examples}
    experiments = _ok(_call(base, "GET", f"/v1/datasets/{dataset_id}/experiments",
                            params={"limit": 100}))["data"]
    [experiment] = experiments
    runs = _ok(_call(base, "GET", f"/v1/experiments/{experiment['id']}/runs",
                     params={"limit": 100}))["data"]
    evaluated = _ok(_call(base, "GET", f"/v1/experiments/{experiment['id']}/json"))
    traces = sorted({t.trace_id for task in record.tasks for t in task.trials})
    annotations = _ok(_call(base, "GET", f"/v1/projects/{project}/trace_annotations",
                            params={"trace_ids": traces, "limit": 100}))["data"]
    versions = _ok(_call(base, "GET", f"/v1/datasets/{dataset_id}/versions"))["data"]
    return {
        "examples": sorted((e["id"], json.dumps([e["input"], e["output"], e["metadata"]]))
                           for e in examples),
        "experiment": (experiment["id"], experiment["name"], experiment["metadata"],
                       experiment["repetitions"]),
        "experiment_project": experiment["project_name"],
        "runs": sorted((by_node[r["dataset_example_id"]], r["repetition_number"],
                        r["trace_id"], json.dumps(r["output"]), r["id"]) for r in runs),
        "evaluations": sorted((r["example_id"], r["repetition_number"], a["name"],
                               a["annotator_kind"], a["score"])
                              for r in evaluated for a in r["annotations"]),
        "annotations": sorted((a["trace_id"], a["name"], a["identifier"], a["annotator_kind"],
                               a["result"]["score"], json.dumps(a["metadata"], sort_keys=True),
                               a["id"])
                              for a in annotations),
        "versions": len(versions)}


def _expected(record: ex.ExperimentRecord, experiment_id: str) -> dict:
    """What `_held` must read for `record`, apart from ids Phoenix assigns."""
    walk, ferry = record.tasks
    meta = json.dumps(record.metadata, sort_keys=True)
    scored = [(walk.trace_id, "cap_task_success", 0.5), (walk.trace_id, "cap_pass_hat_k", 0.0),
              (ferry.trace_id, "cap_task_success", 1.0), (ferry.trace_id, "cap_pass_hat_k", 1.0),
              *[(t.trace_id, "cap_trial_success", t.success) for task in record.tasks
                for t in task.trials]]
    return {
        "experiment": (experiment_id, record.name, record.metadata, record.repetitions),
        "runs": sorted((task.item_id, t.trial + 1, t.trace_id, json.dumps({"success": t.success}))
                       for task in record.tasks for t in task.trials),
        "evaluation_scores": sorted((t.trial + 1, "cap_trial_success", "CODE", t.success)
                                    for task in record.tasks for t in task.trials),
        "annotations": sorted((trace, name, record.dataset, "CODE", score, meta)
                              for trace, name, score in scored)}


def _assert_landed(held: dict, record: ex.ExperimentRecord, experiment_id: str) -> None:
    want = _expected(record, experiment_id)
    assert [example_id for example_id, _content in held["examples"]] == sorted(
        task.item_id for task in record.tasks)
    assert held["experiment"] == want["experiment"]
    assert [run[:4] for run in held["runs"]] == want["runs"]
    assert sorted(e[1:] for e in held["evaluations"]) == want["evaluation_scores"]
    assert [a[:6] for a in held["annotations"]] == want["annotations"]


# --- the check ----------------------------------------------------------------

def test_a_run_is_written_once_found_again_and_removed(phoenix, probe, capsys):
    traces = [secrets.token_hex(16) for _ in range(3)]
    store = dataclasses.replace(phoenix, project=probe)
    base = phoenix.base_url
    left: list[str] = []
    experiment_project = None
    try:
        _post_traces(base, probe, traces)
        record = _record(probe, traces, "plan a harbor walk around low tide")
        experiment_id = ex.write(store, record)
        assert capsys.readouterr().err == ""
        assert experiment_id is not None
        dataset_id = _dataset_id(base, probe)
        first = _held(base, probe, dataset_id, record)
        experiment_project = first["experiment_project"]
        _assert_landed(first, record, experiment_id)

        # The same run again: everything is found, nothing is added or made twice.
        assert ex.write(store, record) == experiment_id
        assert capsys.readouterr().err == ""
        assert _held(base, probe, dataset_id, record) == first

        # A task whose definition changed: its example is updated in place.
        changed = _record(probe, traces, "plan a harbor walk around high tide")
        assert ex.write(store, changed) == experiment_id
        assert capsys.readouterr().err == ""
        third = _held(base, probe, dataset_id, changed)
        _assert_landed(third, changed, experiment_id)
        assert third["versions"] == first["versions"] + 1
        assert {k: v for k, v in third.items() if k not in ("examples", "versions")} == {
            k: v for k, v in first.items() if k not in ("examples", "versions")}
    finally:
        left += _remove(base, probe, experiment_project)
        assert not left, "removal not confirmed, look in Phoenix for: " + "; ".join(left)


def _remove(base: str, probe: str, experiment_project: str | None) -> list[str]:
    """Delete the dataset (its experiments go with it) and the project (its traces and
    annotations go with it), then read that each is gone; what is left, by name."""
    left = []
    dataset_id = _dataset_id(base, probe)
    if dataset_id is not None:
        status, said = _call(base, "DELETE", f"/v1/datasets/{dataset_id}")
        if status != 204 or _dataset_id(base, probe) is not None:
            left.append(f"dataset {probe} ({status}: {said})")
    status, said = _call(base, "DELETE", f"/v1/projects/{probe}")
    if status not in (204, 404) or _call(base, "GET", f"/v1/projects/{probe}")[0] != 404:
        left.append(f"project {probe} ({status}: {said})")
    if experiment_project is not None and \
            _call(base, "GET", f"/v1/projects/{experiment_project}")[0] != 404:
        left.append(f"project {experiment_project}, the experiment's own")
    return left


def test_an_annotation_on_a_trace_phoenix_does_not_hold_is_refused(phoenix, probe):
    # Refused whole with Phoenix's own 404, and nothing is made.
    writer = phx.ArizePhoenixExperimentWriter(phoenix.base_url)
    with pytest.raises(ArizePhoenixError, match=r"POST /v1/trace_annotations: HTTP 404"):
        writer.annotate_traces([{"trace_id": secrets.token_hex(16), "name": probe,
                                 "annotator_kind": "CODE", "identifier": probe,
                                 "result": {"score": 1.0}}])


if __name__ == "__main__":
    sys.exit(pytest.main([__file__, "-q"]))
