"""A capability run's own record: the one writer and the one reader of a run directory.

A sweep leaves a durable, verifiable answer at every point, so a run that is aborted,
interrupted or killed still says what it planned, which trials finished and where it
stopped (M116 §04). Ordinary files under `<reports>/capability/<run_id>/`, no service:

  run.json      lifecycle, plan, identity and, at the end, score, verdict and the
                identity read again as the run finalized (`identity_at_end`). Replaced
                whole and atomically on every transition (a temporary file beside it,
                flushed, synced and renamed): planned → running → finished |
                interrupted | invalid. A setup refusal before any trial ends a planned
                run as refused; an interrupt before the first trial ends it interrupted.
  trials.jsonl  append-only: each trial's key before the trial is dispatched, and its
                terminal observation right after it is graded, each record flushed and
                synced. A record holds ids, categories, counts, timings and references:
                never a prompt, a reply, a gold answer, a rubric or a grader's words.
  results.json | results.invalid.json
                the arm, written at the end and tied to the run by its run id, plan
                digest and journal digest. Never both.

A run directory is named by its run id, whose shape session_ids defines for every
runner. A new run is always given the suffixed shape; both shapes are read.

One process writes a run. A record that cannot reach storage raises RunRecordError
and the writer accepts nothing more: the caller stops, says so on stderr and infers
nothing. The reader accepts a complete prefix of the journal for inspection only. A
dangling last line, a record out of sequence, a duplicate terminal key, ids that
disagree between the files or a checksum mismatch make the run invalid; a run.json
left in a nonterminal state reads as unfinished at its last durable record. The reader
never infers completion and never issues an exit code.
"""

from __future__ import annotations

import contextlib
import dataclasses
import hashlib
import json
import math
import os
import tempfile
from dataclasses import dataclass, field
from datetime import datetime, timedelta
from typing import Callable

from . import aggregate, session_ids

SCHEMA_VERSION = 1
RUN_JSON = "run.json"
JOURNAL = "trials.jsonl"
ARM = "results.json"
INVALID_ARM = "results.invalid.json"
ARMS = (ARM, INVALID_ARM)

PLANNED, RUNNING = "planned", "running"
FINISHED, INTERRUPTED, INVALID, REFUSED = "finished", "interrupted", "invalid", "refused"
TERMINAL_STATES = (FINISHED, INTERRUPTED, INVALID, REFUSED)
UNFINISHED = "unfinished"          # the reader's word for an intact, nonterminal record
_NEXT = {PLANNED: (RUNNING, REFUSED, INTERRUPTED), RUNNING: (FINISHED, INTERRUPTED, INVALID)}
# Which arm each terminal state carries: a finished run its valid arm, an invalid one
# its diagnostic arm or none (no route served it), a run that never completed none.
_ARM_FOR = {FINISHED: (ARM,), INVALID: (INVALID_ARM, None), INTERRUPTED: (None,),
            REFUSED: (None,)}

STARTED, TERMINAL = "trial_started", "trial_terminal"
# The capability runner records each trial's initial execution only; it has no
# recorded diagnostic retry, so every key's attempt is 0.
ATTEMPT = 0
_DETAIL_LIMIT = 500
# The typed trial as the journal carries it: every field of aggregate.TrialResult but
# its two free-text ones. The CLI's word and the grader's own detail can quote a reply
# or name a gold answer, and a private holdout's gold must never reach the journal.
TRIAL_FIELDS = tuple(f.name for f in dataclasses.fields(aggregate.TrialResult)
                     if f.name not in ("status_detail", "grader_detail"))


class RunRecordError(RuntimeError):
    """The run's record could not reach storage, or its id is already taken. Nothing
    more is written for the run after one."""


# --- time --------------------------------------------------------------------------

def _as_utc(moment: datetime) -> datetime:
    if not isinstance(moment, datetime) or moment.utcoffset() != timedelta(0):
        raise ValueError(f"expected an aware UTC datetime, got {moment!r}")
    return moment


def _stamp(moment: datetime) -> str:
    return _as_utc(moment).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"


# --- bytes on disk -----------------------------------------------------------------

def _write_all(handle, data: bytes) -> None:
    """Write every byte or raise. A raw file may take fewer bytes than offered; one
    that takes none would loop forever, so that is an error too."""
    view = memoryview(data)
    while view:                      # each pass writes at least one byte or raises
        written = handle.write(view)
        if not written:
            raise OSError(f"{handle.name}: the write accepted no bytes")
        view = view[written:]


def _fsync_dir(path: str) -> None:
    descriptor = os.open(path, os.O_RDONLY)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def _replace_bytes(path: str, data: bytes) -> None:
    """Replace `path` whole: a temporary file beside it, written, flushed and synced,
    renamed over it, then the directory synced so the rename is durable. A failure
    leaves the destination as it was and removes the temporary file."""
    directory = os.path.dirname(os.path.abspath(path))
    descriptor, temporary = tempfile.mkstemp(
        dir=directory, prefix=f".{os.path.basename(path)}.", suffix=".tmp")
    try:
        with open(descriptor, "wb", buffering=0) as handle:
            _write_all(handle, data)
            os.fsync(handle.fileno())
        os.replace(temporary, path)
    except BaseException:
        with contextlib.suppress(FileNotFoundError):
            os.unlink(temporary)
        raise
    _fsync_dir(directory)


def _read_bytes(path: str) -> bytes | None:
    if not os.path.exists(path):
        return None
    with open(path, "rb") as handle:
        return handle.read()


def _sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _pretty(value, *, allow_nan: bool = False) -> bytes:
    return (json.dumps(value, indent=2, allow_nan=allow_nan) + "\n").encode("utf-8")


def _line(value: dict) -> bytes:
    return (json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False)
            + "\n").encode("utf-8")


def plan_digest(plan: dict) -> str:
    """The digest that ties the arm to the plan run.json sealed."""
    return _sha256(json.dumps(plan, sort_keys=True, separators=(",", ":"),
                              allow_nan=False).encode("utf-8"))


def finite(value):
    """inf (`*_per_success` when nothing passed) has no JSON form: it is written as
    null, the way the leaderboard store writes it."""
    if isinstance(value, float) and not math.isfinite(value):
        return None
    if isinstance(value, dict):
        return {k: finite(v) for k, v in value.items()}
    if isinstance(value, list):
        return [finite(v) for v in value]
    return value


# --- the typed trial ---------------------------------------------------------------

def trial_fields(trial: aggregate.TrialResult) -> dict:
    """One trial as the journal records it (TRIAL_FIELDS)."""
    if not isinstance(trial, aggregate.TrialResult):
        raise TypeError(f"trial_fields: expected a TrialResult, got {type(trial).__name__}")
    fields = {name: getattr(trial, name) for name in TRIAL_FIELDS}
    if fields["unpriced_routes"] is not None:
        fields["unpriced_routes"] = list(fields["unpriced_routes"])
    return fields


def trial_from_fields(fields: dict) -> aggregate.TrialResult:
    """The typed trial back from its journal record, free text empty."""
    return aggregate.TrialResult(**{name: fields[name] for name in TRIAL_FIELDS})


def _check_plan(plan) -> None:
    """A plan names its runnable tasks (unique `task_id`s) and the trials each runs."""
    if not isinstance(plan, dict):
        raise ValueError(f"plan must be a map, got {type(plan).__name__}")
    tasks = plan.get("tasks")
    if not isinstance(tasks, list) or not tasks or not all(
            isinstance(t, dict) and isinstance(t.get("task_id"), str) and t["task_id"]
            for t in tasks):
        raise ValueError("plan: `tasks` must be a non-empty list of {task_id, ...}")
    names = [t["task_id"] for t in tasks]
    if len(set(names)) != len(names):
        raise ValueError(f"plan: duplicate task ids in {names}")
    trials = plan.get("trials")
    if not isinstance(trials, int) or isinstance(trials, bool) or trials < 1:
        raise ValueError(f"plan: `trials` must be a positive int, got {trials!r}")
    plan_digest(plan)                # raises on anything JSON cannot hold


def _planned_keys(plan: dict) -> set[tuple]:
    return {(task["task_id"], trial, ATTEMPT)
            for task in plan["tasks"] for trial in range(plan["trials"])}


def _reason(reason: dict) -> dict:
    if not (isinstance(reason, dict) and isinstance(reason.get("kind"), str)
            and reason["kind"] and isinstance(reason.get("detail"), str)):
        raise ValueError(f"a reason is {{kind, detail}} with a named kind, got {reason!r}")
    return {"kind": reason["kind"], "detail": reason["detail"][:_DETAIL_LIMIT]}


_IDENTITY_KEYS = {"repo", "tasks_hash", "differs", "error"}


def _identity(identity: dict) -> dict:
    """The identity a run read again as it finalized, beside the one its plan sealed:
    what it read (None where the read failed), the names of what differs (empty when
    nothing does) and the error that stopped the read, if one did. A record, not a
    verdict: nothing here changes the run's state or exit."""
    if not (isinstance(identity, dict) and set(identity) == _IDENTITY_KEYS
            and isinstance(identity["differs"], list)
            and all(isinstance(name, str) for name in identity["differs"])
            and (identity["error"] is None or isinstance(identity["error"], str))):
        raise ValueError(f"identity_at_end is {{{', '.join(sorted(_IDENTITY_KEYS))}}}, "
                         f"got {identity!r}")
    error = identity["error"]
    return {**identity, "error": None if error is None else error[:_DETAIL_LIMIT]}


def _exit(code: int | None) -> int | None:
    if code is not None and (not isinstance(code, int) or isinstance(code, bool)):
        raise ValueError(f"an exit code is an int or None, got {code!r}")
    return code


# --- the writer --------------------------------------------------------------------

def create(capability_dir: str, run_id: str, plan: dict, *,
           clock: Callable[[], datetime], invocation_id: str | None = None) -> "RunWriter":
    """Create a run's directory exclusively and seal its plan in run.json (`planned`),
    before the run's first model call. A taken id is refused, never reused."""
    if not session_ids.is_new_run_id(run_id):
        raise ValueError(f"a new run id is <UTC second>Z<8 hex>, got {run_id!r}")
    if invocation_id is not None and not session_ids.is_new_run_id(invocation_id):
        raise ValueError(f"an invocation id is <UTC second>Z<8 hex>, got {invocation_id!r}")
    _check_plan(plan)
    run_dir = os.path.join(capability_dir, run_id)
    now = _stamp(clock())
    record = {"schema_version": SCHEMA_VERSION, "invocation_id": invocation_id,
              "run_id": run_id, "state": PLANNED, "created_utc": now, "updated_utc": now,
              "plan": plan, "plan_digest": plan_digest(plan), "reason": None,
              "journal": None, "arm": None, "trials": None, "meta": None, "score": None,
              "problems": [], "verdict": None, "identity_at_end": None}
    try:
        os.makedirs(capability_dir, exist_ok=True)
        os.mkdir(run_dir)
    except FileExistsError as exc:
        raise RunRecordError(f"run directory {run_dir} already exists: a run id is never "
                             "reused") from exc
    except OSError as exc:
        raise RunRecordError(f"cannot create run directory {run_dir}: {exc}") from exc
    try:
        _replace_bytes(os.path.join(run_dir, RUN_JSON), _pretty(record))
        journal = open(os.path.join(run_dir, JOURNAL), "xb", buffering=0)
    except OSError as exc:
        raise RunRecordError(f"cannot seal the plan of run {run_id} in {run_dir}: {exc}") from exc
    try:
        _fsync_dir(run_dir)
        _fsync_dir(capability_dir)
    except OSError as exc:
        journal.close()
        raise RunRecordError(f"cannot sync run directory {run_dir}: {exc}") from exc
    return RunWriter(run_dir, record, journal, clock)


class RunWriter:
    """The one process writing one run directory, from its sealed plan to its terminal
    state. A context manager: the journal's descriptor is closed on every path. Once a
    record fails to reach storage every later call raises RunRecordError, so nothing
    is written after a failure and nothing is inferred from one."""

    def __init__(self, run_dir: str, record: dict, journal, clock: Callable[[], datetime]):
        self.run_dir = run_dir
        self._record = record
        self._journal = journal
        self._clock = clock
        self._sequence = 0
        self._open: tuple | None = None      # the trial in flight: started, not terminal
        self._terminal: set[tuple] = set()
        self._failure: str | None = None

    def __enter__(self) -> "RunWriter":
        return self

    def __exit__(self, *_exc) -> bool:
        self.close()
        return False

    @property
    def run_id(self) -> str:
        return self._record["run_id"]

    @property
    def state(self) -> str:
        return self._record["state"]

    @property
    def terminal(self) -> bool:
        return self.state in TERMINAL_STATES

    @property
    def trials_terminal(self) -> int:
        return len(self._terminal)

    def close(self) -> None:
        self._journal.close()

    def start(self) -> None:
        """planned → running: the first trial is about to be dispatched."""
        self._transition(RUNNING)

    def trial_started(self, task_id: str, trial: int) -> None:
        """A trial's unique key, recorded before the trial is dispatched."""
        key = self._key(task_id, trial)
        if self.state != RUNNING or self._open is not None or key in self._terminal:
            raise ValueError(f"run {self.run_id}: cannot start {key} (state {self.state}, "
                             f"in flight {self._open})")
        self._append({"event": STARTED, **_key_fields(key)})
        self._open = key

    def trial_terminal(self, task_id: str, trial: int, result: aggregate.TrialResult,
                       routes) -> None:
        """The trial's terminal observation, appended right after it is graded and
        before anything aggregates it: the typed trial and the routes that served it."""
        key = self._key(task_id, trial)
        if key != self._open:
            raise ValueError(f"run {self.run_id}: {key} is not the trial in flight "
                             f"({self._open})")
        routes = sorted(set(routes))
        if not all(isinstance(route, str) and route for route in routes):
            raise ValueError(f"routes must be non-empty names, got {routes!r}")
        self._append({"event": TERMINAL, **_key_fields(key), "routes": routes,
                      "result": trial_fields(result)})
        self._open = None
        self._terminal.add(key)

    def finish(self, state: str, *, meta: dict, score: dict | None, problems: list[str],
               verdict: dict, identity: dict, reason: dict | None = None,
               arm_name: str | None = None, arm: dict | None = None) -> None:
        """running → finished | invalid, once every planned trial is terminal: seal the
        journal, write the arm tied to this run, then replace run.json with the
        terminal state, both checksums and the identity read again at the end."""
        self._require_next(state)
        if state not in (FINISHED, INVALID) or arm_name not in _ARM_FOR[state]:
            raise ValueError(f"a {state} run cannot carry the arm {arm_name!r}")
        if (arm is None) != (arm_name is None):
            raise ValueError("an arm needs both its name and its payload")
        identity = _identity(identity)
        reason = None if reason is None else _reason(reason)
        missing = _planned_keys(self._record["plan"]) - self._terminal
        if self._open is not None or missing:
            raise ValueError(f"run {self.run_id}: {len(missing)} planned trial(s) have no "
                             f"terminal record (in flight {self._open})")
        journal = self._seal_journal()
        arm_record = None if arm is None else self._write_arm(arm_name, arm, journal)
        self._transition(state, reason=reason, journal=journal, arm=arm_record,
                         trials=self._counts(), meta=meta, score=finite(score),
                         problems=list(problems), verdict=verdict,
                         identity_at_end=identity)

    def interrupt(self, reason: dict, exit_code: int | None) -> None:
        """planned | running → interrupted: an abort, an exception or an interrupt
        unwound the sweep. Names the reason and the trial it stopped on, keeps every
        trial that finished, and seals the journal so nothing is appended after."""
        self._require_next(INTERRUPTED)
        stopped = {**_reason(reason),
                   "at": None if self._open is None else _key_fields(self._open)}
        journal = self._seal_journal()
        self._transition(INTERRUPTED, reason=stopped, journal=journal, trials=self._counts(),
                         verdict={"exit": _exit(exit_code), "release_gate": None})

    def refuse(self, reason: dict, exit_code: int) -> None:
        """planned → refused: setup refused the run before any trial."""
        self._require_next(REFUSED)
        stopped = _reason(reason)
        journal = self._seal_journal()
        self._transition(REFUSED, reason=stopped, journal=journal, trials=self._counts(),
                         verdict={"exit": _exit(exit_code), "release_gate": None})

    # --- internals ---

    def _key(self, task_id: str, trial: int) -> tuple:
        plan = self._record["plan"]
        if task_id not in {task["task_id"] for task in plan["tasks"]}:
            raise ValueError(f"run {self.run_id}: {task_id!r} is not a task of its plan")
        if not isinstance(trial, int) or isinstance(trial, bool) or not 0 <= trial < plan["trials"]:
            raise ValueError(f"run {self.run_id}: trial {trial!r} is outside its plan's "
                             f"{plan['trials']} trial(s)")
        return (task_id, trial, ATTEMPT)

    def _counts(self) -> dict:
        return {"planned": len(_planned_keys(self._record["plan"])),
                "terminal": len(self._terminal)}

    def _require_next(self, state: str) -> None:
        if state not in _NEXT.get(self.state, ()):
            raise ValueError(f"run {self.run_id}: {self.state} → {state} is not a transition")

    @contextlib.contextmanager
    def _storage(self, what: str):
        if self._failure is not None:
            raise RunRecordError(f"{self.run_dir}: nothing more is written after "
                                 f"{self._failure}")
        try:
            yield
        except OSError as exc:
            self._failure = f"{what}: {exc}"
            raise RunRecordError(f"{self.run_dir}: {self._failure}") from exc

    def _append(self, fields: dict) -> None:
        data = _line({"schema_version": SCHEMA_VERSION, "sequence": self._sequence + 1,
                      "utc": _stamp(self._clock()),
                      "invocation_id": self._record["invocation_id"], "run_id": self.run_id,
                      **fields})
        with self._storage(f"cannot append to {JOURNAL}"):
            _write_all(self._journal, data)
            os.fsync(self._journal.fileno())
        self._sequence += 1

    def _seal_journal(self) -> dict:
        """Sync and close the journal: its digest ties the arm and run.json to it."""
        path = os.path.join(self.run_dir, JOURNAL)
        with self._storage(f"cannot seal {JOURNAL}"):
            os.fsync(self._journal.fileno())
            self._journal.close()
            data = _read_bytes(path)
        return {"file": JOURNAL, "records": self._sequence, "sha256": _sha256(data or b"")}

    def _write_arm(self, name: str, arm: dict, journal: dict) -> dict:
        tie = {"run_id": self.run_id, "plan_digest": self._record["plan_digest"],
               "journal_digest": journal["sha256"]}
        if not isinstance(arm, dict) or set(arm) & set(tie):
            raise ValueError(f"an arm is a map without {sorted(tie)}, which the record adds")
        # The arm keeps the JSON its readers always parsed (Python's, which takes a
        # non-finite number); run.json and the journal take none.
        data = _pretty({**arm, **tie}, allow_nan=True)
        with self._storage(f"cannot write {name}"):
            _replace_bytes(os.path.join(self.run_dir, name), data)
        return {"file": name, "sha256": _sha256(data)}

    def _transition(self, state: str, **fields) -> None:
        self._require_next(state)
        record = {**self._record, **fields, "state": state,
                  "updated_utc": _stamp(self._clock())}
        data = _pretty(record)
        with self._storage(f"cannot write {RUN_JSON} ({state})"):
            _replace_bytes(os.path.join(self.run_dir, RUN_JSON), data)
        self._record = record


def _key_fields(key: tuple) -> dict:
    return {"task_id": key[0], "trial": key[1], "attempt": key[2]}


# --- the reader --------------------------------------------------------------------

@dataclass
class RunView:
    """What one run directory durably says. `state` is the reader's answer: the
    recorded terminal state when the record verifies, `unfinished` for an intact record
    in a nonterminal state, `invalid` when the record itself cannot be trusted
    (`problems` says why). The journal's complete prefix is kept for inspection."""
    run_dir: str
    run_id: str
    state: str
    recorded_state: str | None
    record: dict | None
    terminal_trials: list[dict] = field(default_factory=list)
    open_trials: list[dict] = field(default_factory=list)
    position: dict | None = None           # the last durable journal record
    problems: list[str] = field(default_factory=list)

    @property
    def verified(self) -> bool:
        """A terminal record whose files all agree."""
        return not self.problems and self.recorded_state in TERMINAL_STATES


def read(run_dir: str) -> RunView:
    """Read and verify one run directory. Never infers completion, never an exit code."""
    if not os.path.isdir(run_dir):
        raise FileNotFoundError(f"no run directory at {run_dir}")
    run_id = os.path.basename(os.path.normpath(run_dir))
    problems = [] if session_ids.is_run_id(run_id) else [f"{run_id!r} is not a run id"]
    raw = _read_bytes(os.path.join(run_dir, RUN_JSON))
    data = _read_bytes(os.path.join(run_dir, JOURNAL))
    record = None
    if raw is None and data:
        problems.append(f"{JOURNAL} holds records but there is no {RUN_JSON}")
    if raw is not None:
        record, record_problems = _parse_record(raw, run_id)
        problems += record_problems
    if record is None:
        # A directory a crash left before its plan was sealed: nothing durable says
        # anything about it, which reads as unfinished, never as complete.
        return RunView(run_dir, run_id, INVALID if problems else UNFINISHED, None, None,
                       problems=problems)
    if data is None and record["state"] in TERMINAL_STATES:
        problems.append(f"a {record['state']} {RUN_JSON} without its {JOURNAL}")
    lines, parse_problems = _parse_journal(data or b"")
    terminal, opened, position, replay_problems = _replay(lines, record)
    problems += parse_problems + replay_problems
    if record["state"] in TERMINAL_STATES:
        problems += _terminal_problems(run_dir, record, data or b"", terminal)
    state = INVALID if problems else (
        record["state"] if record["state"] in TERMINAL_STATES else UNFINISHED)
    return RunView(run_dir, run_id, state, record["state"], record,
                   list(terminal.values()), opened, position, problems)


def _parse_record(raw: bytes, run_id: str) -> tuple[dict | None, list[str]]:
    try:
        record = json.loads(raw)
    except ValueError as exc:
        return None, [f"{RUN_JSON} is not JSON: {exc}"]
    if not isinstance(record, dict) or record.get("schema_version") != SCHEMA_VERSION:
        return None, [f"{RUN_JSON} is not a schema {SCHEMA_VERSION} run record"]
    if record.get("state") not in (PLANNED, RUNNING, *TERMINAL_STATES):
        return None, [f"{RUN_JSON} records an unknown state {record.get('state')!r}"]
    try:
        _check_plan(record.get("plan"))
    except ValueError as exc:
        return None, [f"{RUN_JSON} carries no usable plan: {exc}"]
    problems = []
    if record.get("run_id") != run_id:
        problems.append(f"{RUN_JSON} names run {record.get('run_id')!r} in directory {run_id!r}")
    if plan_digest(record["plan"]) != record.get("plan_digest"):
        problems.append(f"{RUN_JSON}'s plan does not match the plan digest it sealed")
    return record, problems


def _parse_journal(data: bytes) -> tuple[list[dict], list[str]]:
    """The journal's whole lines, up to the first that is not a JSON object. A last
    line without its newline is a dangling partial record."""
    *complete, tail = data.split(b"\n")
    problems = ([f"{JOURNAL} ends in a dangling partial record ({len(tail)} bytes after "
                 "its last newline)"] if tail else [])
    records = []
    for number, line in enumerate(complete, start=1):
        try:
            value = json.loads(line)
        except ValueError:
            value = None
        if not isinstance(value, dict):
            return records, [f"{JOURNAL} line {number} is not a record", *problems]
        records.append(value)
    return records, problems


def _replay(lines: list[dict], record: dict) -> tuple[dict, list[dict], dict | None, list[str]]:
    """Walk the records in order: (terminal records by key, trials in flight, the last
    durable position, problems). The walk stops at the first record that breaks the
    journal's rules; what came before it is the complete prefix."""
    planned = _planned_keys(record["plan"])
    started: dict[tuple, dict] = {}
    terminal: dict[tuple, dict] = {}
    position = None
    for sequence, line in enumerate(lines, start=1):
        problem = _line_problem(line, sequence, record, planned) or _apply(
            line, started, terminal)
        if problem:
            opened = [entry for key, entry in started.items() if key not in terminal]
            return terminal, opened, position, [f"{JOURNAL} record {sequence}: {problem}"]
        position = {name: line.get(name) for name in
                    ("sequence", "utc", "event", "task_id", "trial", "attempt")}
    opened = [entry for key, entry in started.items() if key not in terminal]
    return terminal, opened, position, []


def _line_key(line: dict) -> tuple:
    return (line.get("task_id"), line.get("trial"), line.get("attempt"))


def _line_problem(line: dict, sequence: int, record: dict, planned: set) -> str | None:
    if line.get("schema_version") != SCHEMA_VERSION:
        return f"schema_version {line.get('schema_version')!r}"
    if line.get("sequence") != sequence:
        return f"sequence {line.get('sequence')!r} where {sequence} was due"
    if (line.get("run_id"), line.get("invocation_id")) != (
            record["run_id"], record.get("invocation_id")):
        return (f"its ids (run {line.get('run_id')!r}, invocation "
                f"{line.get('invocation_id')!r}) disagree with {RUN_JSON}")
    if _line_key(line) not in planned:
        return f"{_line_key(line)} is not a trial of the plan"
    if line.get("event") not in (STARTED, TERMINAL) or not isinstance(line.get("utc"), str):
        return f"event {line.get('event')!r} at {line.get('utc')!r} is not a trial record"
    return None


def _apply(line: dict, started: dict, terminal: dict) -> str | None:
    key = _line_key(line)
    if line["event"] == STARTED:
        if key in started:
            return f"{key} started twice"
        started[key] = line
        return None
    if key in terminal:
        return f"a duplicate terminal record for {key}"
    if key not in started:
        return f"{key} is terminal without a start"
    result = line.get("result")
    if not (isinstance(result, dict) and all(name in result for name in TRIAL_FIELDS)
            and isinstance(line.get("routes"), list)):
        return f"{key}'s terminal record lacks its typed trial"
    terminal[key] = line
    return None


def _terminal_problems(run_dir: str, record: dict, data: bytes, terminal: dict) -> list[str]:
    journal = record.get("journal") if isinstance(record.get("journal"), dict) else {}
    problems = []
    if journal.get("sha256") != _sha256(data):
        problems.append(f"{JOURNAL} does not match the checksum {RUN_JSON} sealed")
    problems += _arm_problems(run_dir, record, journal.get("sha256"))
    if record["state"] in (FINISHED, INVALID):
        missing = _planned_keys(record["plan"]) - set(terminal)
        if missing:
            problems.append(f"a {record['state']} run lacks terminal records for "
                            f"{len(missing)} planned trial(s)")
    return problems


def _arm_problems(run_dir: str, record: dict, journal_digest: str | None) -> list[str]:
    present = [name for name in ARMS if os.path.exists(os.path.join(run_dir, name))]
    arm = record.get("arm") if isinstance(record.get("arm"), dict) else None
    named = arm.get("file") if arm else None
    if len(present) > 1:
        return [f"both {ARM} and {INVALID_ARM} exist"]
    if named not in _ARM_FOR[record["state"]]:
        return [f"a {record['state']} run cannot carry the arm {named!r}"]
    if named is None:
        return [f"{present[0]} exists but {RUN_JSON} names no arm"] if present else []
    if present != [named]:
        return [f"{RUN_JSON} names {named}, which is missing"]
    data = _read_bytes(os.path.join(run_dir, named)) or b""
    if _sha256(data) != arm.get("sha256"):
        return [f"{named} does not match the checksum {RUN_JSON} sealed"]
    tie = {"run_id": record["run_id"], "plan_digest": record.get("plan_digest"),
           "journal_digest": journal_digest}
    try:
        payload = json.loads(data)
    except ValueError:
        payload = None
    if not isinstance(payload, dict) or {k: payload.get(k) for k in tie} != tie:
        return [f"{named}'s run id, plan digest or journal digest disagree with {RUN_JSON}"]
    return []


def summary(run_dir: str) -> dict | None:
    """A run.json's identity, score and invalidity reasons in either shape: the one
    written before the run record ({meta, score, problems}) and the run record's own,
    which keeps those three keys. None for a run that wrote no run.json."""
    path = os.path.join(run_dir, RUN_JSON)
    raw = _read_bytes(path)
    if raw is None:
        return None
    value = json.loads(raw)
    if not isinstance(value, dict):
        raise ValueError(f"{path}: expected a JSON object")
    return {"meta": value.get("meta"), "score": value.get("score"),
            "problems": value.get("problems") or []}


def reconcile(view: RunView, expected: dict, routes) -> list[str]:
    """Why the journal disagrees with the trials the runner holds, if it does: one
    terminal record per planned trial, each equal to the trial the runner aggregates
    (`expected` maps (task_id, trial) to `trial_fields`), and the routes it saw."""
    if view.record is None:
        return [*view.problems, f"{view.run_dir} holds no run record to reconcile"]
    problems = list(view.problems)
    planned = {(task, trial) for task, trial, _attempt in _planned_keys(view.record["plan"])}
    journaled = {(t["task_id"], t["trial"]): t["result"] for t in view.terminal_trials}
    for name, keys in (("the runner's trials", set(expected)),
                       ("the journal's terminal records", set(journaled))):
        if keys != planned:
            problems.append(f"{name} do not match the plan: missing "
                            f"{sorted(planned - keys)[:5]}, unplanned {sorted(keys - planned)[:5]}")
    differing = sorted(key for key in set(expected) & set(journaled)
                       if expected[key] != journaled[key])
    if differing:
        problems.append(f"journaled trial(s) differ from the runner's: {differing[:5]}")
    seen = sorted({route for t in view.terminal_trials for route in t["routes"]})
    if seen != sorted(set(routes)):
        problems.append(f"the journal's routes {seen} are not the routes served {sorted(set(routes))}")
    return problems


def trials_by_task(view: RunView) -> dict[str, list[aggregate.TrialResult]]:
    """Every journaled trial, typed again, per task in trial order: what the
    aggregates are rebuilt from."""
    out: dict[str, list] = {}
    for line in sorted(view.terminal_trials, key=lambda t: (t["task_id"], t["trial"])):
        out.setdefault(line["task_id"], []).append(trial_from_fields(line["result"]))
    return out


def export_arm(view: RunView, destination: str) -> None:
    """Copy a verified run's arm byte for byte to `destination` (`--results-out`),
    replacing it atomically. Only a terminal, verified pair is ever exported."""
    arm = (view.record or {}).get("arm")
    if not view.verified or not arm:
        raise ValueError(f"run {view.run_id} is not a verified pair with an arm "
                         f"({view.state}: {view.problems})")
    data = _read_bytes(os.path.join(view.run_dir, arm["file"]))
    if data is None or _sha256(data) != arm["sha256"]:
        raise RunRecordError(f"{arm['file']} of run {view.run_id} changed after it verified")
    try:
        _replace_bytes(destination, data)
    except OSError as exc:
        raise RunRecordError(f"cannot write {destination}: {exc}") from exc
