"""Write side of Arize Phoenix for the capability eval: a run's results beside its traces.

evallib/experiments.py describes a capability run once (`ExperimentRecord`) and hands it
here when the run read its traces from Arize Phoenix. The task set becomes a Phoenix
dataset (datasets are global, not a project's), each task an example whose id is the
task's stable item id. The run becomes one experiment on that dataset, its metadata
{run_id, config_id}. Each trial that left a trace becomes a run of its task's example,
its repetition the trial counted from 1, carrying the trace id, its outcome and an
evaluation cap_trial_success. And the three scores become annotations on the daemon's
own traces, which the runs only name: Phoenix's UI opens a run's trace in the project
that holds it. Endpoints and shapes verified against a live Phoenix 23.2.0
(localhost:6006, no auth) on 2026-12-19:

    POST {base}/v1/datasets/upload?sync=true
         {action: "append", name, description, inputs, outputs, metadata, example_ids}
         -> {data: {dataset_id, ...}}
      `append` creates the dataset the first time. An example whose id the dataset
      holds is updated in place when its content changed (a new dataset version) and
      left alone when it did not; `update` would delete every example left out of the
      upload. For an unchanged upload Phoenix answers the dataset's FIRST version id,
      so no version id is read here: examples and experiments use the latest.
    GET  {base}/v1/datasets/{id}/examples              -> {data: {examples: [{id, node_id}]}}
      A run names its example by node_id; the example's own id answers 500.
    GET  {base}/v1/datasets/{id}/experiments?limit=&cursor=  -> {data, next_cursor}
    POST {base}/v1/datasets/{id}/experiments  {name, metadata, repetitions} -> {data: {id}}
      A second create makes a second experiment, so the run's is found by its metadata.
    GET  {base}/v1/experiments/{id}/runs?limit=&cursor=      -> {data, next_cursor}
    POST {base}/v1/experiments/{id}/runs
         {dataset_example_id, output, repetition_number, start_time, end_time, trace_id}
         -> {data: {id}}
      409 once that repetition of the example has a run: a run is never updated, so one
      that exists is read, never sent again.
    POST {base}/v1/experiment_evaluations
         {experiment_run_id, name, annotator_kind, start_time, end_time, result: {score}}
         -> {data: {id}}, upserting by (run, name)
    POST {base}/v1/trace_annotations?sync=true
         {data: [{trace_id, name, annotator_kind, identifier, result: {score}, metadata}]}
         -> {data: [{id}]}, upserting by (trace, name, identifier); 404 and nothing
         written when any trace of the batch is not in Phoenix

So a second write of the same record adds nothing: the examples are unchanged, the
experiment and its runs are found, and the evaluations and annotations are updated in
place. Reads are tried again on a server error (evallib.traces.read_json); a write
never is.
"""

from __future__ import annotations

import http.client
import json
import sys
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timedelta, timezone

from .arize_phoenix import ArizePhoenixError
from .experiments import PASS_HAT_K, TASK_SUCCESS, TRIAL_SUCCESS, ExperimentRecord
from .traces import read_json

# Every score the eval writes is computed by code, never by a person or a model.
ANNOTATOR_KIND = "CODE"
# Each listing is read whole or refused at its cap: a write that could not see every
# experiment or run might add a second one.
_EXPERIMENT_PAGE, _EXPERIMENT_PAGES = 100, 100
_RUN_PAGE, _RUN_PAGES = 1000, 50
# Annotations go this many to a request (verified live at 1000).
_ANNOTATION_BATCH = 1000


class ArizePhoenixExperimentWriter:
    """Transport for the endpoints above. `write` decides what a record sends."""

    def __init__(self, base_url: str, timeout_s: float = 10.0):
        if not isinstance(base_url, str) or not base_url.strip():
            raise ValueError("Arize Phoenix base_url must be a non-empty string")
        self.base = base_url.rstrip("/")
        self.timeout = timeout_s

    def _url(self, path: str, params: dict | None = None) -> str:
        return self.base + path + ("?" + urllib.parse.urlencode(params) if params else "")

    def _get(self, path: str, params: dict | None = None) -> dict:
        return read_json(self._url(path, params), {"Accept": "application/json"},
                         self.timeout, ArizePhoenixError)

    def _post(self, path: str, body: dict, params: dict | None = None):
        """One POST, never repeated: the `data` of Phoenix's answer."""
        req = urllib.request.Request(
            self._url(path, params), data=json.dumps(body).encode(), method="POST",
            headers={"Content-Type": "application/json", "Accept": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as resp:
                raw = resp.read()
        except urllib.error.HTTPError as exc:
            raise ArizePhoenixError(f"POST {path}: HTTP {exc.code}: {exc.read(300)!r}",
                                    status=exc.code) from exc
        except (OSError, http.client.HTTPException) as exc:
            raise ArizePhoenixError(f"POST {path}: {exc}") from exc
        try:
            payload = json.loads(raw)
        except (json.JSONDecodeError, UnicodeDecodeError) as exc:
            raise ArizePhoenixError(f"POST {path}: bad JSON: {exc}") from exc
        if not isinstance(payload, dict) or "data" not in payload:
            raise ArizePhoenixError(f"POST {path}: answered without data: {payload!r:.200}")
        return payload["data"]

    def _pages(self, path: str, limit: int, max_pages: int) -> list[dict]:
        """Every row of a cursor listing, or an error at the page cap."""
        rows, cursor = [], None
        for page in range(1, max_pages + 1):
            payload = self._get(path, {"limit": limit, **({"cursor": cursor} if cursor else {})})
            data = payload.get("data")
            if not isinstance(data, list) or not all(isinstance(row, dict) for row in data):
                raise ArizePhoenixError(f"GET {path}: page {page} has no list of rows")
            rows.extend(data)
            cursor = payload.get("next_cursor")
            if not cursor:
                return rows
        raise ArizePhoenixError(f"GET {path}: page cap reached ({max_pages} pages of {limit}); "
                                "refusing to write from a partial listing")

    def upsert_examples(self, dataset: str, description: str, examples: dict) -> str:
        """Upload `examples` (the upload's inputs, outputs, metadata and example_ids) to
        the dataset, created on first use; the dataset's id."""
        path = "/v1/datasets/upload"
        body = {"action": "append", "name": dataset, "description": description, **examples}
        return _text(self._post(path, body, {"sync": "true"}), "dataset_id", f"POST {path}")

    def example_node_ids(self, dataset_id: str) -> dict[str, str]:
        """Each example of the dataset's latest version: its id -> its node id."""
        path = f"/v1/datasets/{_quote(dataset_id)}/examples"
        examples = (self._get(path).get("data") or {}).get("examples")
        if not isinstance(examples, list) or not all(isinstance(e, dict) for e in examples):
            raise ArizePhoenixError(f"GET {path}: answered without a list of examples")
        return {_text(e, "id", f"GET {path}"): _text(e, "node_id", f"GET {path}")
                for e in examples}

    def experiments(self, dataset_id: str) -> list[dict]:
        return self._pages(f"/v1/datasets/{_quote(dataset_id)}/experiments",
                           _EXPERIMENT_PAGE, _EXPERIMENT_PAGES)

    def create_experiment(self, dataset_id: str, name: str, metadata: dict,
                          repetitions: int) -> str:
        path = f"/v1/datasets/{_quote(dataset_id)}/experiments"
        body = {"name": name, "metadata": metadata, "repetitions": repetitions}
        return _text(self._post(path, body), "id", f"POST {path}")

    def runs(self, experiment_id: str) -> list[dict]:
        return self._pages(f"/v1/experiments/{_quote(experiment_id)}/runs",
                           _RUN_PAGE, _RUN_PAGES)

    def create_run(self, experiment_id: str, run: dict) -> str:
        path = f"/v1/experiments/{_quote(experiment_id)}/runs"
        return _text(self._post(path, run), "id", f"POST {path}")

    def upsert_evaluation(self, evaluation: dict) -> None:
        path = "/v1/experiment_evaluations"
        _text(self._post(path, evaluation), "id", f"POST {path}")

    def annotate_traces(self, annotations: list[dict]) -> None:
        path = "/v1/trace_annotations"
        for start in range(0, len(annotations), _ANNOTATION_BATCH):
            batch = annotations[start:start + _ANNOTATION_BATCH]
            data = self._post(path, {"data": batch}, {"sync": "true"})
            if not isinstance(data, list) or len(data) != len(batch):
                raise ArizePhoenixError(f"POST {path}: answered {data!r:.200} for "
                                        f"{len(batch)} annotations")


def write(traces_cfg, record: ExperimentRecord) -> str | None:
    """Write `record` to the Arize Phoenix `traces_cfg` names; the experiment's id. A
    failure before the experiment and its runs exist is said on stderr and returns None;
    one while the scores are written is said and keeps the id."""
    writer = ArizePhoenixExperimentWriter(traces_cfg.base_url)
    at = datetime.now(timezone.utc)
    try:
        experiment_id, runs = _experiment(writer, record, at)
    except ArizePhoenixError as exc:
        print(f"  ! Arize Phoenix writeback failed (scores still local): {exc}",
              file=sys.stderr)
        return None
    evaluations = [_evaluation(run_id, success, at) for run_id, success in runs]
    annotations = _annotations(record)
    try:
        for evaluation in evaluations:
            writer.upsert_evaluation(evaluation)
        writer.annotate_traces(annotations)
    except ArizePhoenixError as exc:
        print(f"  ! Arize Phoenix scores not all written ({len(evaluations)} evaluations, "
              f"{len(annotations)} trace annotations): {exc}", file=sys.stderr)
    return experiment_id


def _experiment(writer: ArizePhoenixExperimentWriter, record: ExperimentRecord,
                at: datetime) -> tuple[str, list[tuple[str, float]]]:
    """The dataset, the run's experiment and a run per traced trial, each found or
    made; the experiment's id and each trial's (run id, success)."""
    dataset_id = writer.upsert_examples(record.dataset, record.description, _examples(record))
    node_ids = writer.example_node_ids(dataset_id)
    missing = [task.item_id for task in record.tasks if task.item_id not in node_ids]
    if missing:
        raise ArizePhoenixError(f"dataset {record.dataset!r} holds no example {missing[:3]} "
                                "after its upload")
    experiment_id = (_found_experiment(writer.experiments(dataset_id), record)
                     or writer.create_experiment(dataset_id, record.name, record.metadata,
                                                 record.repetitions))
    existing = _runs_by_slot(writer.runs(experiment_id))
    runs = [(_trial_run(writer, experiment_id, existing,
                        (node_ids[task.item_id], trial.trial + 1), trial, at), trial.success)
            for task in record.tasks for trial in task.trials]
    return experiment_id, runs


def _trial_run(writer: ArizePhoenixExperimentWriter, experiment_id: str, existing: dict,
               slot: tuple[str, int], trial, at: datetime) -> str:
    """The id of the trial's run: the one its slot (example, repetition) holds, which
    must carry the trial's trace, or a new one."""
    run = existing.get(slot)
    if run is None:
        return writer.create_run(experiment_id, _run(slot, trial, at))
    if run.get("trace_id") != trial.trace_id:
        raise ArizePhoenixError(f"experiment {experiment_id}: example {slot[0]} repetition "
                                f"{slot[1]} already holds trace {run.get('trace_id')}, not "
                                f"{trial.trace_id}")
    return run["id"]


# --- what a record sends (pure) ----------------------------------------------------

def _examples(record: ExperimentRecord) -> dict:
    """The upload's columns: each task's input, its expected answer, the rest of its
    item data as metadata, and its stable item id as the example's id."""
    return {"inputs": [{"input": task.data["input"]} for task in record.tasks],
            "outputs": [{"expected": task.data["expected"]} for task in record.tasks],
            "metadata": [{k: v for k, v in task.data.items() if k not in ("input", "expected")}
                         for task in record.tasks],
            "example_ids": [task.item_id for task in record.tasks]}


def _found_experiment(experiments: list[dict], record: ExperimentRecord) -> str | None:
    """The id of the experiment whose metadata names this run, None when there is none."""
    matches = [e for e in experiments
               if (e.get("metadata") or {}).get("run_id") == record.run_id
               and (e.get("metadata") or {}).get("config_id") == record.config_id]
    if len(matches) > 1:
        raise ArizePhoenixError(f"{len(matches)} experiments on dataset {record.dataset!r} "
                                f"carry run {record.run_id} of {record.config_id}; refusing "
                                "to choose one")
    return _text(matches[0], "id", "an experiment") if matches else None


def _runs_by_slot(runs: list[dict]) -> dict[tuple[str, int], dict]:
    slots = {}
    for run in runs:
        slot = (run.get("dataset_example_id"), run.get("repetition_number"))
        if slot in slots:
            raise ArizePhoenixError(f"two runs hold example {slot[0]} repetition {slot[1]}")
        _text(run, "id", "a run")
        slots[slot] = run
    return slots


def _run(slot: tuple[str, int], trial, at: datetime) -> dict:
    """A trial's run: ending as it is written, as long as the trial took."""
    return {"dataset_example_id": slot[0], "output": {"success": trial.success},
            "repetition_number": slot[1],
            "start_time": _iso(at - timedelta(milliseconds=trial.duration_ms)),
            "end_time": _iso(at), "trace_id": trial.trace_id}


def _evaluation(run_id: str, success: float, at: datetime) -> dict:
    return {"experiment_run_id": run_id, "name": TRIAL_SUCCESS,
            "annotator_kind": ANNOTATOR_KIND, "start_time": _iso(at), "end_time": _iso(at),
            "result": {"score": success}}


def _annotations(record: ExperimentRecord) -> list[dict]:
    """The three scores on the daemon's traces."""
    rows = []
    for task in record.tasks:
        if task.trace_id:
            rows += [_annotation(record, task.trace_id, TASK_SUCCESS, task.task_success),
                     _annotation(record, task.trace_id, PASS_HAT_K, task.pass_hat_k)]
        rows += [_annotation(record, trial.trace_id, TRIAL_SUCCESS, trial.success)
                 for trial in task.trials]
    return rows


def _annotation(record: ExperimentRecord, trace_id: str, name: str, score: float) -> dict:
    """One score on one trace, identified by the dataset's name: a second write updates
    the eval's own annotation, and never one a person made in the UI under that name."""
    return {"trace_id": trace_id, "name": name, "annotator_kind": ANNOTATOR_KIND,
            "identifier": record.dataset, "result": {"score": score},
            "metadata": record.metadata}


def _iso(moment: datetime) -> str:
    return moment.astimezone(timezone.utc).isoformat(timespec="milliseconds")


def _quote(value: str) -> str:
    return urllib.parse.quote(value, safe="")


def _text(row, key: str, where: str) -> str:
    value = row.get(key) if isinstance(row, dict) else None
    if not isinstance(value, str) or not value:
        raise ArizePhoenixError(f"{where}: answered without a {key}")
    return value
