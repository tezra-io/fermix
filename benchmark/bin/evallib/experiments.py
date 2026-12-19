"""The capability eval's results, written back to the trace store beside the traces.

A capability run is described once, whichever store it read (`ExperimentRecord`, built
by bin/run_capability.py): the task set as a dataset, the run as one experiment with
metadata {run_id, config_id}, and three scores on the daemon's own traces,
cap_task_success and cap_pass_hat_k on each task's representative trace and
cap_trial_success on each trial's. `write` hands the record to the writer of the run's
`traces.backend`, as evallib.traces.open_store chooses the reader: `write_opik` below, or
evallib/arize_phoenix_experiments.py. The runner saves its leaderboard first, so a write
that fails is said once on stderr and tolerated: the row keeps no experiment id when the
experiment could not be written, and keeps it when only the scores could not.

The rest is the write side of the Opik REST API. Endpoints + shapes verified against the
live self-hosted build (localhost:5173, no auth) on 2026-06-28:

    POST   {base}/datasets                         {name, description}      -> 201
    DELETE {base}/datasets/{id}                                              -> 204
    GET    {base}/datasets?name=NAME                                         -> {content:[...]}
    PUT    {base}/datasets/items                    {dataset_name, items:[{id, source, data}]}
    POST   {base}/experiments                       {id, name, dataset_name} -> 201
    POST   {base}/experiments/delete               {ids:[...]}              -> 204
    POST   {base}/experiments/items                {experiment_items:[{id, experiment_id,
                                                     dataset_item_id, trace_id}]} -> 204
    PUT    {base}/traces/feedback-scores           {scores:[{id, name, value, source, reason?}]}
    POST   {base}/traces/{id}/feedback-scores/delete {name}                  -> 204

Linking an ALREADY-EXISTING trace by `trace_id` into an experiment item is the
load-bearing capability (finding #1) and returns 204 — no trace re-send. Scores
are plain REST, so no Python SDK is required. `ExperimentWriter` is pure transport;
`write_opik` decides what a record sends.
"""

from __future__ import annotations

import hashlib
import json
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from dataclasses import dataclass

from .traces import BACKENDS

# The three scores a capability run writes on the daemon's traces, in either store.
TASK_SUCCESS, PASS_HAT_K, TRIAL_SUCCESS = "cap_task_success", "cap_pass_hat_k", "cap_trial_success"


class OpikWriteError(Exception):
    pass


# Fixed namespace + a forced version-7 nibble make ids DETERMINISTIC (so re-runs
# upsert instead of duplicating) while satisfying Opik's "must be UUIDv7" check.
def stable_id(text: str) -> str:
    b = bytearray(hashlib.sha256(text.encode("utf-8")).digest()[:16])
    b[6] = (b[6] & 0x0F) | 0x70      # version 7
    b[8] = (b[8] & 0x3F) | 0x80      # RFC-4122 variant
    return str(uuid.UUID(bytes=bytes(b)))


def uuid7() -> str:
    """Time-ordered v7 (non-deterministic) for one-off ids."""
    ms = int(time.time() * 1000)
    rand = uuid.uuid4().int & ((1 << 74) - 1)
    val = ((ms & ((1 << 48) - 1)) << 80) | (0x7 << 76) | (((rand >> 64) & 0xFFF) << 64) \
        | (0b10 << 62) | (rand & ((1 << 62) - 1))
    return str(uuid.UUID(int=val))


# --- a capability run, as the trace store records it --------------------------

def _require_text(value, where: str) -> None:
    if not isinstance(value, str) or not value:
        raise ValueError(f"{where} must be a non-empty string, got {value!r}")


@dataclass(frozen=True)
class TrialTrace:
    """One trial whose turn left a trace: its number (0 for the first), the trace, its
    effective success (cap_trial_success) and its wall clock."""
    trial: int
    trace_id: str
    success: float
    duration_ms: float

    def __post_init__(self):
        if type(self.trial) is not int or self.trial < 0:
            raise ValueError(f"trial must be a non-negative integer, got {self.trial!r}")
        _require_text(self.trace_id, "trace_id")


@dataclass(frozen=True)
class TaskRecord:
    """One task: its dataset item (`item_id`, the same in every run, and `data`, which
    holds at least `input` and `expected`), its representative trace (the first trial's,
    None when no trial left one) with cap_task_success and cap_pass_hat_k, and each
    trial that left a trace."""
    item_id: str
    data: dict
    trace_id: str | None
    task_success: float
    pass_hat_k: float
    trials: tuple[TrialTrace, ...]

    def __post_init__(self):
        _require_text(self.item_id, "item_id")
        missing = [key for key in ("input", "expected") if key not in self.data]
        if missing:
            raise ValueError(f"task {self.item_id}: item data lacks {missing}")


@dataclass(frozen=True)
class ExperimentRecord:
    """A capability run as a trace store records it: the task set as the dataset
    `dataset`, the run as one experiment named for its configuration with metadata
    {run_id, config_id}, `repetitions` trials per task, and each task's scores."""
    dataset: str
    description: str
    config_id: str
    run_id: str
    repetitions: int
    tasks: tuple[TaskRecord, ...]

    def __post_init__(self):
        for name in ("dataset", "config_id", "run_id"):
            _require_text(getattr(self, name), name)
        if type(self.repetitions) is not int or self.repetitions < 1:
            raise ValueError(f"repetitions must be a positive integer, got {self.repetitions!r}")
        item_ids = [task.item_id for task in self.tasks]
        if len(set(item_ids)) != len(item_ids):
            raise ValueError(f"the tasks' item ids repeat: {item_ids}")

    @property
    def name(self) -> str:
        return self.config_id

    @property
    def metadata(self) -> dict:
        return {"run_id": self.run_id, "config_id": self.config_id}


def write(traces_cfg, record: ExperimentRecord) -> str | None:
    """Write `record` to the store `traces_cfg` (config.TracesCfg) names; the
    experiment's id, or None when the experiment could not be written (said on
    stderr)."""
    # The Phoenix writer reads this module's record, so it is imported where it is chosen.
    from . import arize_phoenix_experiments

    if traces_cfg.backend == "opik":
        return write_opik(traces_cfg, record)
    if traces_cfg.backend == "arize_phoenix":
        return arize_phoenix_experiments.write(traces_cfg, record)
    raise ValueError(f"trace backend must be one of {list(BACKENDS)}, got "
                     f"{traces_cfg.backend!r}")


# --- Opik ---------------------------------------------------------------------

class ExperimentWriter:
    def __init__(self, base_url: str, timeout_s: float = 10.0,
                 api_key: str | None = None, workspace: str | None = None):
        self.base = base_url.rstrip("/")
        self.timeout = timeout_s
        self.api_key = api_key or None
        self.workspace = workspace or None

    def _request(self, method: str, path: str, body: dict | None = None) -> tuple[int, object]:
        data = json.dumps(body).encode() if body is not None else None
        headers = {"Content-Type": "application/json", "Accept": "application/json"}
        # Hosted Opik (Comet cloud) auth; a local unauthenticated Opik adds none.
        if self.api_key:
            headers["authorization"] = self.api_key
        if self.workspace:
            headers["Comet-Workspace"] = self.workspace
        req = urllib.request.Request(self.base + path, data=data, method=method,
                                     headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as resp:
                raw = resp.read().decode(errors="replace")
                return resp.status, (json.loads(raw) if raw.strip() else {})
        except urllib.error.HTTPError as exc:
            return exc.code, exc.read().decode(errors="replace")[:400]
        except OSError as exc:
            # OSError covers URLError (connect phase) AND a read-phase
            # socket.timeout — which is TimeoutError (an OSError, NOT a URLError)
            # since Python 3.10. Catching only URLError would let a read timeout
            # escape raw, past callers' `except OpikWriteError`.
            raise OpikWriteError(f"{method} {path}: {exc}") from exc

    def _expect(self, method: str, path: str, body: dict | None, ok: tuple[int, ...]) -> object:
        status, payload = self._request(method, path, body)
        if status not in ok:
            raise OpikWriteError(f"{method} {path}: HTTP {status}: {payload!r}")
        return payload

    # --- datasets -------------------------------------------------------------

    def create_dataset(self, name: str, description: str = "") -> None:
        """Idempotent: 201 on create, 409 if it already exists (both fine)."""
        self._expect("POST", "/datasets", {"name": name, "description": description}, (201, 409))

    def dataset_id(self, name: str) -> str | None:
        payload = self._expect("GET", f"/datasets?name={urllib.parse.quote(name)}&size=1", None, (200,))
        content = payload.get("content", []) if isinstance(payload, dict) else []
        return content[0]["id"] if content else None

    def upsert_dataset_item(self, dataset_name: str, item_id: str, data: dict) -> None:
        self._expect("PUT", "/datasets/items",
                     {"dataset_name": dataset_name,
                      "items": [{"id": item_id, "source": "sdk", "data": data}]},
                     (204,))

    def delete_dataset(self, dataset_id: str) -> None:
        self._expect("DELETE", f"/datasets/{dataset_id}", None, (204,))

    # --- experiments ----------------------------------------------------------

    def create_experiment(self, experiment_id: str, name: str, dataset_name: str,
                          metadata: dict | None = None) -> None:
        body = {"id": experiment_id, "name": name, "dataset_name": dataset_name}
        if metadata:
            body["metadata"] = metadata
        self._expect("POST", "/experiments", body, (201, 409))

    def link_trace(self, experiment_id: str, dataset_item_id: str, trace_id: str,
                   item_id: str | None = None) -> None:
        """Attach an already-existing trace to an experiment (the finding-#1 path).
        Do NOT pass a `trace`/`evaluate_task_result` payload — that would duplicate
        the trace the daemon already exported."""
        self._expect("POST", "/experiments/items",
                     {"experiment_items": [{"id": item_id or uuid7(),
                                            "experiment_id": experiment_id,
                                            "dataset_item_id": dataset_item_id,
                                            "trace_id": trace_id}]},
                     (204,))

    def delete_experiment(self, experiment_id: str) -> None:
        self._expect("POST", "/experiments/delete", {"ids": [experiment_id]}, (204,))

    # --- feedback scores ------------------------------------------------------

    def put_feedback_scores(self, scores: list[dict], project_name: str) -> None:
        """Batch-attach scores to existing traces. Each: {id (trace uuid), name,
        value, source, reason?}. Opik caps a batch; chunk at 1000.

        `project_name` is REQUIRED and stamped onto every score: the batch
        endpoint returns 204 but SILENTLY DROPS scores that omit it (verified
        2026-06-28). Passing it here makes that misuse impossible."""
        stamped = [{**s, "project_name": project_name} for s in scores]
        for start in range(0, len(stamped), 1000):
            self._expect("PUT", "/traces/feedback-scores",
                         {"scores": stamped[start:start + 1000]}, (204,))

    def delete_feedback_score(self, trace_id: str, name: str) -> None:
        self._expect("POST", f"/traces/{trace_id}/feedback-scores/delete", {"name": name}, (204,))


def write_opik(traces_cfg, record: ExperimentRecord) -> str | None:
    """The record as an Opik dataset, an experiment linking each task's representative
    trace, and feedback scores on the project's traces; the experiment's id."""
    writer = ExperimentWriter(traces_cfg.base_url,
                              api_key=traces_cfg.api_key, workspace=traces_cfg.workspace)
    try:
        writer.create_dataset(record.dataset, record.description)
        exp_id = stable_id(f"cap:{record.config_id}:{record.run_id}")
        writer.create_experiment(exp_id, record.name, record.dataset, metadata=record.metadata)
        scores: list[dict] = []
        for task in record.tasks:
            writer.upsert_dataset_item(record.dataset, task.item_id, task.data)
            if task.trace_id:
                writer.link_trace(exp_id, task.item_id, task.trace_id)
                scores.append({"id": task.trace_id, "name": TASK_SUCCESS,
                               "value": task.task_success, "source": "sdk"})
                scores.append({"id": task.trace_id, "name": PASS_HAT_K,
                               "value": task.pass_hat_k, "source": "sdk"})
            for trial in task.trials:
                scores.append({"id": trial.trace_id, "name": TRIAL_SUCCESS,
                               "value": trial.success, "source": "sdk"})
        # The experiment + trace links already persisted; a scores-flush failure
        # must not discard the exp_id (it would orphan a real experiment).
        if scores:
            try:
                writer.put_feedback_scores(scores, traces_cfg.project)
            except OpikWriteError as exc:
                print(f"  ! {len(scores)} feedback scores dropped: {exc}", file=sys.stderr)
        return exp_id
    except OpikWriteError as exc:
        print(f"  ! Opik writeback failed (scores still local): {exc}", file=sys.stderr)
        return None
