"""A capability run's own record and its invocation's: the one writer and the one reader
of a run directory, and of the invocation every run belongs to.

A sweep leaves a durable, verifiable answer at every point, so a run that is aborted,
interrupted or killed still says what it planned, which trials finished and where it
stopped (M116 §04). Ordinary files under `<reports>/capability/<run_id>/`, no service:

  run.json      lifecycle, plan, identity and, at the end, score, verdict and the
                identity read again as the run finalized (`identity_at_end`). Replaced
                whole and atomically on every transition (a temporary file beside it,
                flushed, synced and renamed): planned → running → finished |
                interrupted | invalid. A setup refusal before any trial ends a planned
                run as refused; an interrupt before the first trial ends it interrupted.
                A run that ends other than finished says why in closed words: a kind
                of aggregate.RUN_REASONS for that state, the one component it names,
                references and the sentence that says it (`run_reason`), never a
                reply, a prompt, a gold answer or a rubric. An invalid measurement
                lists its causes: its trials' reasons, each once with how many trials
                gave it, read from the journal, then the run's own
                (aggregate.RUN_INVALID_CAUSES, `run_cause`). A task the plan holds out
                names its cause and component (aggregate.NOT_EVALUATED_CAUSES).
  trials.jsonl  append-only: each trial's key before the trial is dispatched, and its
                terminal observation right after it is graded, each record flushed and
                synced. A record holds ids, categories, counts, timings and references:
                never a prompt, a reply, a gold answer, a rubric, a grader's words or any
                other sentence. A trial that measured nothing says why in closed words
                (`measurement`, `invalid`: aggregate.INVALID_REASONS).
  results.json | results.invalid.json
                the arm, written at the end and tied to the run by its run id, plan
                digest and journal digest. Never both.

A run directory is named by its run id, whose shape session_ids defines for every
runner. A new run is always given the suffixed shape; both shapes are read. Its run.json
names the invocation it belongs to and its component there.

An invocation is one command and the work it requested
(`<reports>/capability/invocations/<invocation_id>/invocation.json`, see below), owned
by the program that started it: the release wrapper, or a direct run of the runner for
its own one component. The wrapper's shell records each step through
bin/invocation_record.py. Why a component ended other than as its run says is in the
run reason's shape, in closed words (aggregate.INVOCATION_REASONS) and one sentence per
word: a runner that refuses before it opens its run hands its kind over at its place
(`hand_over_refusal`), and the words of the moment reach stderr only.

One process writes a run. A record that cannot reach storage raises RunRecordError
and the writer accepts nothing more: the caller stops, says so on stderr and infers
nothing. The reader accepts a complete prefix of the journal for inspection only. A
dangling last line, a record out of sequence, a duplicate terminal key, a terminal trial
that breaks score_trial's rules, ids that disagree between the files, a reason outside
the closed words or trial causes its journal does not give, or a checksum
mismatch make the run invalid; a run.json of another record version (RUN_SCHEMA_VERSION)
is refused, an older run included, rather than read; a run.json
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
import re
import secrets
import tempfile
from dataclasses import dataclass, field
from datetime import datetime, timedelta
from typing import Callable, NamedTuple

from . import aggregate, session_ids

# run.json and its journal lines carry the run record's version; the invocation record
# keeps its own. 2: a journaled trial carries its measurement and why it measured nothing
# (`measurement`, `invalid`), and its launch references spans where it held a sentence.
# 3: a run's reason is typed (kind, component, refs; an invalid measurement's causes),
# and a task held out of the plan names its cause and component.
RUN_SCHEMA_VERSION = 3
# The invocation's: 2: a component's reason is the run reason's shape (kind, component,
# refs, detail), its kind closed (aggregate.INVOCATION_REASONS) and its detail that
# kind's one sentence; an opt-out records no words of its own.
INVOCATION_SCHEMA_VERSION = 2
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
    """The typed trial back from its journal record, free text empty. A record that
    breaks score_trial's rules is refused (ValueError)."""
    aggregate.check_trial_record(fields)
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
    for held in plan.get("not_evaluated", []):
        _check_held_out(held)
    plan_digest(plan)                # raises on anything JSON cannot hold


_HELD_OUT_KEYS = frozenset({"task_id", "cause", "component", "reason"})


def _check_held_out(held) -> None:
    """A task held out NOT EVALUATED names its cause and component in closed words
    (aggregate.NOT_EVALUATED_CAUSES) beside the sentence that says it."""
    if not (isinstance(held, dict) and set(held) == _HELD_OUT_KEYS
            and isinstance(held["task_id"], str) and isinstance(held["reason"], str)
            and aggregate.NOT_EVALUATED_CAUSES.get(held["cause"]) == held["component"]
            and held["component"] is not None):
        raise ValueError("plan: a task held out is {task_id, cause, component, reason} with "
                         f"a cause of {sorted(aggregate.NOT_EVALUATED_CAUSES)} and its "
                         f"component, got {held!r}")


def _planned_keys(plan: dict) -> set[tuple]:
    return {(task["task_id"], trial, ATTEMPT)
            for task in plan["tasks"] for trial in range(plan["trials"])}


_INVALID_MEASUREMENT = "invalid_measurement"
_REASON_KEYS = frozenset({"kind", "component", "refs", "detail"})
_CAUSE_KEYS = frozenset({"kind", "component", "refs"})


def run_reason(kind: str, detail: str, refs=(), causes=()) -> dict:
    """Why a run ended other than measured, in closed words: a kind of
    aggregate.RUN_REASONS, the one component it names, references and the sentence that
    says it. An invalid measurement also names the causes beside its trials (`run_cause`);
    the writer adds its trials' own, read from its journal."""
    if kind not in aggregate.RUN_REASONS:
        raise ValueError(f"unknown run reason {kind!r}; known: {sorted(aggregate.RUN_REASONS)}")
    reason = {"kind": kind, "component": aggregate.RUN_REASONS[kind][1],
              "refs": list(refs), "detail": detail}
    return {**reason, "causes": list(causes)} if kind == _INVALID_MEASUREMENT else reason


def run_cause(kind: str, refs=()) -> dict:
    """One cause of an invalid measurement beside its trials (aggregate.RUN_INVALID_CAUSES)."""
    if kind not in aggregate.RUN_INVALID_CAUSES:
        raise ValueError(f"unknown cause {kind!r}; known: {sorted(aggregate.RUN_INVALID_CAUSES)}")
    return {"kind": kind, "component": aggregate.RUN_INVALID_CAUSES[kind], "refs": list(refs)}


def _reason(reason, state: str) -> dict:
    """The reason a run ends in `state` for, as the writer takes it: `run_reason`'s
    shape, a kind of that state, its own component, references of the closed kinds, and
    for an invalid measurement only run causes, each once. The sentence is cut to
    _DETAIL_LIMIT."""
    _check_reason(reason, state)
    causes = reason.get("causes", [])
    for cause in causes:
        _check_cause(cause, trial=False)
    if len({cause["kind"] for cause in causes}) != len(causes):
        raise ValueError(f"an invalid measurement names each cause once, got {causes!r}")
    return {**reason, "detail": reason["detail"][:_DETAIL_LIMIT]}


def _check_reason(reason, state: str, extra: frozenset = frozenset()) -> None:
    kind = reason.get("kind") if isinstance(reason, dict) else None
    keys = _REASON_KEYS | extra | ({"causes"} if kind == _INVALID_MEASUREMENT else set())
    if not (isinstance(reason, dict) and set(reason) == keys
            and isinstance(reason["detail"], str)):
        raise ValueError(f"a {state} run's reason is {{{', '.join(sorted(keys))}}}, "
                         f"got {reason!r}")
    if aggregate.RUN_REASONS.get(kind, (None, None)) != (state, reason["component"]):
        raise ValueError(f"a {state} run's reason is a kind of that state with its own "
                         f"component (aggregate.RUN_REASONS), got {kind!r} naming "
                         f"{reason['component']!r}")
    aggregate.check_refs(reason["refs"])
    if kind == _INVALID_MEASUREMENT and not isinstance(reason["causes"], list):
        raise ValueError(f"an invalid measurement's causes are a list, got {reason['causes']!r}")


def _check_cause(cause, *, trial: bool) -> None:
    """A run cause (aggregate.RUN_INVALID_CAUSES), or a trial reason with the component
    those trials named and how many there were (`trials`)."""
    keys = _CAUSE_KEYS | ({"trials"} if trial else set())
    if not (isinstance(cause, dict) and set(cause) == keys and _named(cause, trial)):
        raise ValueError(f"a cause is {{{', '.join(sorted(keys))}}} in closed words with its "
                         f"own component, got {cause!r}")
    aggregate.check_refs(cause["refs"])
    if trial and not (isinstance(cause["trials"], int) and not isinstance(cause["trials"], bool)
                      and cause["trials"] > 0):
        raise ValueError(f"a trial cause counts its trials, got {cause!r}")


def _named(cause: dict, trial: bool) -> bool:
    """Whether a cause's component is one its kind may name."""
    if trial:
        return cause["component"] in aggregate.INVALID_REASONS.get(cause["kind"], (None, ()))[1]
    return cause["component"] is not None and \
        aggregate.RUN_INVALID_CAUSES.get(cause["kind"]) == cause["component"]


def _trial_causes(results: list[dict]) -> list[dict]:
    """The reasons a run's trials measured nothing, from their journaled records: one
    cause per reason and component, in aggregate.INVALID_REASONS order, with how many
    trials gave it and the first MAX_REFS of those trials' own references, each once."""
    found: dict[tuple, list] = {}
    for result in results:
        if result["measurement"] == "invalid":
            key = (result["invalid"]["reason"], result["invalid"]["component"])
            found.setdefault(key, []).append(result["invalid"]["refs"])
    order = {reason: index for index, reason in enumerate(aggregate.INVALID_REASONS)}
    return [{"kind": reason, "component": component,
             "refs": list(dict.fromkeys(ref for refs in found[(reason, component)]
                                        for ref in refs))[:aggregate.MAX_REFS],
             "trials": len(found[(reason, component)])}
            for reason, component in sorted(found, key=lambda key: (
                order[key[0]], aggregate.COMPONENTS.index(key[1])))]


_IDENTITY_KEYS = {"repo", "tasks_hash", "differs", "error"}


def _identity(identity: dict) -> dict:
    """The identity a run read again as it finalized, beside the one its plan sealed:
    what it read (None where the read failed), the names of what differs (empty when
    nothing does) and the errors that stopped a read, if any did. The repo revision is
    a record only; the task set decides whether the run may finish (finish)."""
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
           clock: Callable[[], datetime], invocation_id: str | None = None,
           component: str | None = None) -> "RunWriter":
    """Create a run's directory exclusively and seal its plan in run.json (`planned`),
    before the run's first model call. A taken id is refused, never reused. A run that
    belongs to an invocation names it and its component there, both or neither."""
    if not session_ids.is_new_run_id(run_id):
        raise ValueError(f"a new run id is <UTC second>Z<8 hex>, got {run_id!r}")
    if invocation_id is not None and not session_ids.is_new_run_id(invocation_id):
        raise ValueError(f"an invocation id is <UTC second>Z<8 hex>, got {invocation_id!r}")
    if (invocation_id is None) != (component is None) or (
            component is not None and not is_name(component)):
        raise ValueError(f"a run names its invocation and its component together, and a "
                         f"component is a short lowercase name: got {invocation_id!r}, "
                         f"{component!r}")
    _check_plan(plan)
    run_dir = os.path.join(capability_dir, run_id)
    now = _stamp(clock())
    record = {"schema_version": RUN_SCHEMA_VERSION, "invocation_id": invocation_id,
              "component": component, "run_id": run_id, "state": PLANNED,
              "created_utc": now, "updated_utc": now,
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
        self._results: list[dict] = []       # the journaled trials, in journal order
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
        fields = trial_fields(result)
        self._append({"event": TERMINAL, **_key_fields(key), "routes": routes,
                      "result": fields})
        self._open = None
        self._terminal.add(key)
        self._results.append(fields)

    def finish(self, state: str, *, meta: dict, score: dict | None, problems: list[str],
               verdict: dict, identity: dict, reason: dict | None = None,
               arm_name: str | None = None, arm: dict | None = None) -> None:
        """running → finished | invalid, once every planned trial is terminal: seal the
        journal, write the arm tied to this run, then replace run.json with the
        terminal state, both checksums and the identity read again at the end. A run
        finishes only with the task set its plan sealed, read again unchanged: one that
        changed or could not be read again is an invalid run."""
        self._require_next(state)
        if state not in (FINISHED, INVALID) or arm_name not in _ARM_FOR[state]:
            raise ValueError(f"a {state} run cannot carry the arm {arm_name!r}")
        if (arm is None) != (arm_name is None):
            raise ValueError("an arm needs both its name and its payload")
        identity = _identity(identity)
        sealed = self._record["plan"].get("tasks_hash")
        if state == FINISHED and (identity["tasks_hash"] is None
                                  or identity["tasks_hash"] != sealed):
            raise ValueError(f"run {self.run_id} cannot finish: its task set read again is "
                             f"{identity['tasks_hash']!r}, not the {sealed!r} its plan sealed")
        reason = self._finished_reason(state, reason)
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
        stopped = {**_reason(reason, INTERRUPTED),
                   "at": None if self._open is None else _key_fields(self._open)}
        journal = self._seal_journal()
        self._transition(INTERRUPTED, reason=stopped, journal=journal, trials=self._counts(),
                         verdict={"exit": _exit(exit_code), "release_gate": None})

    def refuse(self, reason: dict, exit_code: int) -> None:
        """planned → refused: setup refused the run before any trial."""
        self._require_next(REFUSED)
        stopped = _reason(reason, REFUSED)
        journal = self._seal_journal()
        self._transition(REFUSED, reason=stopped, journal=journal, trials=self._counts(),
                         verdict={"exit": _exit(exit_code), "release_gate": None})

    # --- internals ---

    def _finished_reason(self, state: str, reason) -> dict | None:
        """A finished run has no reason and no trial that measured nothing; an invalid one
        has its reason, and its trials' reasons, read from the journal, are the first
        causes of an invalid measurement and none of any other kind."""
        trials = _trial_causes(self._results)
        if state == FINISHED:
            if reason is not None or trials:
                raise ValueError(f"run {self.run_id}: a finished run carries no reason and no "
                                 f"trial that measured nothing, got {reason!r} and {trials!r}")
            return None
        reason = _reason(reason, state)
        if reason["kind"] != _INVALID_MEASUREMENT:
            if trials:
                raise ValueError(f"run {self.run_id}: a run whose trials measured nothing is "
                                 f"an {_INVALID_MEASUREMENT}, not {reason['kind']}")
            return reason
        causes = trials + reason["causes"]
        if not causes:
            raise ValueError(f"run {self.run_id}: an {_INVALID_MEASUREMENT} names a cause")
        return {**reason, "causes": causes}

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
        data = _line({"schema_version": RUN_SCHEMA_VERSION, "sequence": self._sequence + 1,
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
    if not isinstance(record, dict):
        return None, [f"{RUN_JSON} is not a run record"]
    if record.get("schema_version") != RUN_SCHEMA_VERSION:
        return None, [f"{RUN_JSON} is a schema {record.get('schema_version')!r} run record: "
                      f"this reader reads schema {RUN_SCHEMA_VERSION} only, and refuses an "
                      "older run rather than read it"]
    if record.get("state") not in (PLANNED, RUNNING, *TERMINAL_STATES):
        return None, [f"{RUN_JSON} records an unknown state {record.get('state')!r}"]
    try:
        _check_plan(record.get("plan"))
    except ValueError as exc:
        return None, [f"{RUN_JSON} carries no usable plan: {exc}"]
    problems = [problem for problem in (_reason_problem(record),) if problem]
    if record.get("run_id") != run_id:
        problems.append(f"{RUN_JSON} names run {record.get('run_id')!r} in directory {run_id!r}")
    if plan_digest(record["plan"]) != record.get("plan_digest"):
        problems.append(f"{RUN_JSON}'s plan does not match the plan digest it sealed")
    return record, problems


def _reason_problem(record: dict) -> str | None:
    """Why run.json's reason does not hold, if it does not: none before a run ends or
    once it finished, a typed one otherwise (`_check_reason`), an interrupt's naming the
    trial it stopped on, an invalid measurement's causes each a trial or a run cause."""
    state, reason = record["state"], record.get("reason")
    if state not in (INTERRUPTED, INVALID, REFUSED):
        return None if reason is None else f"a {state} {RUN_JSON} carries a reason"
    try:
        _check_reason(reason, state, frozenset({"at"}) if state == INTERRUPTED else frozenset())
        for cause in reason.get("causes", []):
            _check_cause(cause, trial=isinstance(cause, dict)
                         and cause.get("kind") in aggregate.INVALID_REASONS)
    except ValueError as exc:
        return f"{RUN_JSON}'s reason does not hold: {exc}"
    return None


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
    if line.get("schema_version") != RUN_SCHEMA_VERSION:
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
    try:
        aggregate.check_trial_record(result)
    except ValueError as exc:
        return f"{key}'s terminal record does not hold: {exc}"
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
        if _recorded_trial_causes(record) != _trial_causes(
                [line["result"] for line in terminal.values()]):
            problems.append(f"{RUN_JSON}'s trial causes are not the reasons its journaled "
                            "trials measured nothing for")
    return problems


def _recorded_trial_causes(record: dict) -> list:
    reason = record.get("reason")
    causes = reason.get("causes") if isinstance(reason, dict) else None
    return [cause for cause in causes if isinstance(cause, dict)
            and cause.get("kind") in aggregate.INVALID_REASONS] if isinstance(causes, list) else []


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


# --- the invocation: one command, the work it requested, and how it ended ---------
#
# <capability_dir>/invocations/<invocation_id>/invocation.json, written only by the
# program that owns the invocation (M116 §04): the release wrapper's shell through
# bin/invocation_record.py, or run_capability.py for the one component of a direct run.
# Each component's run id is reserved here before the component starts and handed to
# its runner, which owns that run directory: the parent finds every child by name,
# never by scanning for the newest directory. Every step replaces the file whole. A
# runner that refuses before it opens its run leaves `<run_id>.refusal.json` beside the
# record instead, its kind alone, for the owner that ends the component: the one file
# here its owner does not write.

CAPABILITY = "capability"
INVOCATIONS = "invocations"
INVOCATION_JSON = "invocation.json"
OPTED_OUT = "opted_out"
REFUSAL_SUFFIX = ".refusal.json"
COMPLETE, INCOMPLETE = "complete", "incomplete"
TEARDOWN_FINISHED, TEARDOWN_FAILED, NOT_ACQUIRED = "finished", "failed", "not_acquired"
# A component: planned → running → finished | interrupted | invalid, or refused when its
# runner refused before any trial; planned → refused when the invocation stopped before
# it started. An explicit exclusion is opted_out from its reservation on.
_COMPONENT_NEXT = {PLANNED: (RUNNING, REFUSED),
                   RUNNING: (FINISHED, INTERRUPTED, INVALID, REFUSED)}
_COMPONENT_STATES = (PLANNED, RUNNING, *TERMINAL_STATES, OPTED_OUT)
_NAME = re.compile(r"[a-z][a-z0-9_]{0,31}")
# The exit codes the runner documents for each way a component ends (run_capability.py):
# a component keeps the code its run and its runner agree on only when it is one of these.
_OWN_CODES = {FINISHED: (0, 5), INVALID: (4,), INTERRUPTED: (3, 4), REFUSED: (2, 3)}
# The one sentence of each kind of aggregate.INVOCATION_REASONS. The words of the moment
# (a path, an exit code, a keeper's or a judge's words, a flag) never reach the record:
# the runner says its own on stderr, and the owner says the rest (`end_component`).
_INVOCATION_DETAILS = {
    "private_dir_unset": "--private named no held-out directory: config.yaml sets no "
                         "private_suites.dir and no --private-data was given",
    "private_dir_missing": "the held-out directory --private names does not exist",
    "suites_invalid": "a capability suite of the selection did not load",
    "nothing_selected": "no capability task was selected (a task needs a `score:` block, "
                        "or --judge for a rubric)",
    "risk_unclassified": "a selected scenario declares no execution risk",
    "risk_refused": "the selection holds a risk this runner never selects "
                    "(private_account_read, external_write, desktop_input, destructive)",
    "two_oracles": "a selected task scored by its fixture page's state also carries "
                   "another scorer",
    "attestation_missing": "the selection needs an operator attestation that was not "
                           "given (--confirm-isolated-env, --confirm-cost or "
                           "--confirm-daemon-isolated)",
    "judge_unavailable": "the selection needs a judge that cannot be used: its backend, "
                         "its model or a credential it signs in with is missing",
    "home_refused": "the configured FERMIX_HOME is one this runner never drives: "
                    "production, the account's home, one not named for eval or e2e, or "
                    "the development home for a selection that mutates state",
    "project_refused": "the configured trace project is one this runner never writes to",
    "sandbox_refused": "the eval home's sandbox settings (machine.toml) are unreadable, or "
                       "not the strict, home-scoped ones the selection needs",
    "opik_unreachable": "Opik did not answer at the configured address",
    "arize_phoenix_unreachable": "Arize Phoenix did not answer at the configured address",
    "daemon_unreachable": "the capability daemon did not answer for the configured "
                          "FERMIX_HOME",
    "reset_refused": "the keeper `capability-daemon.sh up` started would refuse a reset "
                     "of the eval home (`capability-daemon.sh check`)",
    "restore_failed": "the eval home could not be put back to its seeded snapshot before "
                      "the run read what it is planned on, or the id of the snapshot it "
                      "put back could not be read",
    "tools_unreadable": "the daemon could not say which capabilities it advertises",
    "tools_unsettled": "the capabilities the daemon advertises did not hold still after "
                       "the eval home's restore",
    "tool_not_advertised": "every selected task requires a capability the daemon does not "
                           "advertise",
    "cues_unseeded": "every selected task left was held out for a seed the eval home "
                     "lacks, cues (--cues) among them",
    "inbox_unseeded": "every selected task left was held out for the owner inbox "
                      "(--owner-inbox-cli or --owner-inbox-app) the eval home lacks",
    "launch_withheld": "the eval home's engine refuses every coding launch, and the "
                       "selection delegates to a coding run",
    "admission_unanswered": "the coding admission probe of the eval home's engine gave "
                            "no answer",
    "home_owner": "another owner holds the eval home, so nothing was started",
    "private_sync": "the private suite sync failed, so nothing was started",
    "daemon_up": "the eval daemon was not started for this invocation: `up` failed or "
                 "refused the home",
    "preflight": "the preflight (`tier.sh --check` for each component to be swept, in "
                 "sweep order: the eval home's isolation settings, Opik and the daemon "
                 "reachable, and the judge's credential for the judged private tier, or "
                 "for any tier when config.yaml enables the judge) failed before any sweep",
    "stage_refused": "a stage before any sweep exited 2, a refusal of its command or its "
                     "arguments (its `stage:` reference names the stage)",
    "arguments_refused": "the runner exited 2 and handed over no refusal: it refused its "
                         "arguments or the place it was handed before it held a place to "
                         "say why",
    "not_started": "the invocation ended before this component started",
    "opted_out": "the invocation's command left this component out by request",
    "no_run": "the runner exited, and neither created its run nor handed over a refusal: "
              "there is no result of its own",
    "runner_died": "the runner exited with its run unfinished",
    "exit_disagrees": "the runner's exit code is not the one its run recorded, or the one "
                      "its refusal ends on",
    "record_unverified": "the component's own record does not verify: its run, or the "
                         "refusal it handed over",
    "wrapper_ended": "the invocation ended before this component's runner did: no end was "
                     "recorded for it",
}


def is_name(value) -> bool:
    """A component, purpose or stage name: a short lowercase path segment."""
    return isinstance(value, str) and _NAME.fullmatch(value) is not None


def capability_dir(report_dir: str) -> str:
    """Where every capability record lives under the reports directory config.yaml
    names: the runs, by run id, and their invocations. The one definition."""
    return os.path.join(report_dir, CAPABILITY)


def invocation_dir(capability_dir: str, invocation_id: str) -> str:
    if not session_ids.is_new_run_id(invocation_id):
        raise ValueError(f"an invocation id is <UTC second>Z<8 hex>, got {invocation_id!r}")
    return os.path.join(capability_dir, INVOCATIONS, invocation_id)


def reserve_invocation(capability_dir: str, *, purpose: str, command: str,
                       components: list[tuple[str, bool]], opted_out: list[str],
                       clock: Callable[[], datetime]) -> str:
    """Create an invocation's directory exclusively and record what it requested, in
    order, with a distinct run id reserved for each component and every explicit
    opt-out by name (why it was taken is its owner's to say), before any setup. Returns
    the invocation's id."""
    _check_request(purpose, command, components, opted_out)
    now = _as_utc(clock())
    invocation_id = session_ids.new_run_id(now, secrets.token_hex(4))
    run_ids = [session_ids.new_run_id(now, secrets.token_hex(4)) for _ in components]
    _check_free(capability_dir, invocation_id, run_ids)
    record = _requested(invocation_id, purpose, command, components, opted_out, run_ids,
                        _stamp(now))
    directory = invocation_dir(capability_dir, invocation_id)
    try:
        os.makedirs(os.path.dirname(directory), exist_ok=True)
        os.mkdir(directory)
    except FileExistsError as exc:
        raise RunRecordError(f"invocation directory {directory} already exists: an "
                             "invocation id is never reused") from exc
    except OSError as exc:
        raise RunRecordError(f"cannot create invocation directory {directory}: {exc}") from exc
    _store(directory, record)
    return invocation_id


def _check_request(purpose, command, components, opted_out) -> None:
    names = [name for name, _required in components]
    if not is_name(purpose):
        raise ValueError(f"a purpose is a short lowercase name, got {purpose!r}")
    if not isinstance(command, str) or not command.strip():
        raise ValueError(f"an invocation names the command that started it, got {command!r}")
    if not names or not all(is_name(name) for name in [*names, *opted_out]):
        raise ValueError(f"components are short lowercase names: {names}, {list(opted_out)}")
    every = [*names, *opted_out]
    if len(set(every)) != len(every):
        raise ValueError(f"a component is requested once, or opted out: {names}, "
                         f"{list(opted_out)}")
    if not all(isinstance(required, bool) for _name, required in components) or not any(
            required for _name, required in components):
        raise ValueError(f"an invocation requires at least one component: {components}")


def _check_free(capability_dir: str, invocation_id: str, run_ids: list[str]) -> None:
    """Reserved ids differ from each other and from every run on disk. A collision is
    refused, never resolved by drawing again."""
    if len({invocation_id, *run_ids}) != len(run_ids) + 1:
        raise RunRecordError(f"reserved ids collide ({invocation_id}, {run_ids}): nothing "
                             "was reserved; run the command again")
    taken = [run_id for run_id in run_ids
             if os.path.exists(os.path.join(capability_dir, run_id))]
    if taken:
        raise RunRecordError(f"reserved run id(s) {taken} are taken by runs on disk: "
                             "nothing was reserved; run the command again")


def _requested(invocation_id, purpose, command, components, opted_out, run_ids,
               now: str) -> dict:
    entries = [_entry(name, required, run_id, PLANNED, None)
               for (name, required), run_id in zip(components, run_ids)]
    entries += [_entry(name, False, None, OPTED_OUT, invocation_reason("opted_out"))
                for name in opted_out]
    # What the verdict covers when something requested was left out: "public-only".
    label = "-".join(name for name, _required in components) + "-only" if opted_out else None
    return {"schema_version": INVOCATION_SCHEMA_VERSION, "invocation_id": invocation_id,
            "purpose": purpose, "command": command, "started_utc": now, "updated_utc": now,
            "components": entries, "label": label, "state": RUNNING, "stopped_at": None,
            "teardown": None, "exit": None, "release_verdict": None}


def _entry(name: str, required: bool, run_id: str | None, state: str, reason) -> dict:
    """`exit` is the runner's exit code as given; `own_code` the code of its own, the one
    its run recorded and its runner exited with (None: it has none)."""
    return {"id": name, "required": required, "run_id": run_id, "state": state,
            "exit": None, "own_code": None, "gate": None, "reason": reason}


def _store(directory: str, record: dict) -> None:
    try:
        _replace_bytes(os.path.join(directory, INVOCATION_JSON), _pretty(record))
        _fsync_dir(os.path.dirname(directory))
    except OSError as exc:
        raise RunRecordError(f"cannot write {INVOCATION_JSON} in {directory}: {exc}") from exc


def _load(capability_dir: str, invocation_id: str) -> tuple[str, dict]:
    """The open invocation, for its owner's next step. One missing, unreadable or
    already closed is refused: a step is never applied to a guess."""
    directory = invocation_dir(capability_dir, invocation_id)
    try:
        raw = _read_bytes(os.path.join(directory, INVOCATION_JSON))
    except OSError as exc:
        raise RunRecordError(f"cannot read invocation {invocation_id}: {exc}") from exc
    if raw is None:
        raise ValueError(f"invocation {invocation_id} has no record at {directory}")
    record, problems = _parse_invocation(raw, invocation_id)
    if problems:
        raise ValueError(f"invocation {invocation_id}'s record cannot be used: "
                         f"{'; '.join(problems)}")
    if record["state"] != RUNNING:
        raise ValueError(f"invocation {invocation_id} is closed ({record['state']}): its "
                         "record takes no more steps")
    return directory, record


def _parse_invocation(raw: bytes, invocation_id: str) -> tuple[dict | None, list[str]]:
    try:
        record = json.loads(raw)
    except ValueError as exc:
        return None, [f"{INVOCATION_JSON} is not JSON: {exc}"]
    if not isinstance(record, dict):
        return None, [f"{INVOCATION_JSON} is not an invocation record"]
    if record.get("schema_version") != INVOCATION_SCHEMA_VERSION:
        return None, [f"{INVOCATION_JSON} is a schema {record.get('schema_version')!r} "
                      f"invocation record: this reader reads schema "
                      f"{INVOCATION_SCHEMA_VERSION} only, and refuses an older invocation "
                      "rather than read it"]
    if record.get("state") not in (RUNNING, COMPLETE, INCOMPLETE):
        return None, [f"{INVOCATION_JSON} records an unknown state {record.get('state')!r}"]
    components = record.get("components")
    if not isinstance(components, list) or not all(
            isinstance(c, dict) and is_name(c.get("id")) and c.get("state") in _COMPONENT_STATES
            for c in components):
        return None, [f"{INVOCATION_JSON} carries no usable components"]
    if record.get("invocation_id") != invocation_id:
        return record, [f"{INVOCATION_JSON} names invocation {record.get('invocation_id')!r} "
                        f"in directory {invocation_id!r}"]
    return record, []


def _component_entry(record: dict, component: str) -> dict:
    found = [entry for entry in record["components"] if entry["id"] == component]
    if not found:
        raise ValueError(f"invocation {record['invocation_id']} requested no component "
                         f"{component!r}")
    return found[0]


def _move(entry: dict, state: str) -> None:
    if state not in _COMPONENT_NEXT.get(entry["state"], ()):
        raise ValueError(f"component {entry['id']} cannot go from {entry['state']} to {state}")
    entry["state"] = state


def _save(directory: str, record: dict, clock: Callable[[], datetime]) -> None:
    record["updated_utc"] = _stamp(clock())
    _store(directory, record)


def invocation_reason(kind: str, refs=()) -> dict:
    """Why a component ended other than as its own run says, in the run reason's shape: a
    kind of aggregate.INVOCATION_REASONS, the one component it names, references and that
    kind's one sentence, never the words of the moment."""
    if kind not in aggregate.INVOCATION_REASONS:
        raise ValueError(f"unknown invocation reason {kind!r}; known: "
                         f"{sorted(aggregate.INVOCATION_REASONS)}")
    reason = {"kind": kind, "component": aggregate.INVOCATION_REASONS[kind][1],
              "refs": list(refs), "detail": _INVOCATION_DETAILS[kind]}
    aggregate.check_refs(reason["refs"])
    return reason


def hand_over_refusal(capability_dir: str, invocation_id: str, component: str,
                      run_id: str, kind: str) -> None:
    """A runner's refusal before it opened its run, left at the place its invocation gave
    it for the owner that ends the component (`end_component`): `<run_id>.refusal.json`
    beside the record, its kind of aggregate.RUNNER_REFUSALS alone, whose code,
    component and sentence are the vocabulary's. Raises RunRecordError when it cannot
    reach storage."""
    if kind not in aggregate.RUNNER_REFUSALS:
        raise ValueError(f"a runner hands over a refusal of aggregate.RUNNER_REFUSALS, got "
                         f"{kind!r}")
    if not is_name(component) or not session_ids.is_new_run_id(run_id):
        raise ValueError(f"a place is a component name and a reserved run id, got "
                         f"{component!r}, {run_id!r}")
    path = os.path.join(invocation_dir(capability_dir, invocation_id),
                        run_id + REFUSAL_SUFFIX)
    try:
        _replace_bytes(path, _pretty(_handed(invocation_id, component, run_id, kind)))
    except OSError as exc:
        raise RunRecordError(f"cannot hand over the refusal at {path}: {exc}") from exc


def _handed(invocation_id: str, component: str, run_id: str, kind) -> dict:
    return {"schema_version": INVOCATION_SCHEMA_VERSION, "invocation_id": invocation_id,
            "component": component, "run_id": run_id, "kind": kind}


def _handed_over(directory: str, invocation_id: str, entry: dict) -> tuple[
        str | None, str | None]:
    """(the kind the component's runner handed over, None), (None, None) when it handed
    none, or (None, why what it left cannot be read)."""
    name = entry["run_id"] + REFUSAL_SUFFIX
    try:
        raw = _read_bytes(os.path.join(directory, name))
        handed = None if raw is None else json.loads(raw)
    except (OSError, ValueError) as exc:
        return None, f"{name} cannot be read: {exc}"
    if raw is None:
        return None, None
    kind = handed.get("kind") if isinstance(handed, dict) else None
    if handed != _handed(invocation_id, entry["id"], entry["run_id"], kind) or (
            kind not in aggregate.RUNNER_REFUSALS):
        return None, f"{name} is not this component's refusal in closed words"
    return kind, None


def start_component(capability_dir: str, invocation_id: str, component: str, *,
                    clock: Callable[[], datetime]) -> str:
    """planned → running, just before the component's runner is started with the run id
    reserved for it. Returns that run id."""
    directory, record = _load(capability_dir, invocation_id)
    entry = _component_entry(record, component)
    _move(entry, RUNNING)
    _save(directory, record, clock)
    return entry["run_id"]


def end_component(capability_dir: str, invocation_id: str, component: str, exit_code: int,
                  *, clock: Callable[[], datetime]) -> tuple[dict, str | None]:
    """running → what the component's own run says, or the refusal its runner handed
    over before it opened its run, beside its runner's original exit code, kept as
    given. Finished only for a verified finished run whose verdict is that code: a runner
    with no terminal result of its own is never finished. Returns the component as ended
    and the words of the moment its record leaves out, for its owner to say on stderr
    (None: none)."""
    directory, record = _load(capability_dir, invocation_id)
    entry = _component_entry(record, component)
    if entry["state"] != RUNNING:
        raise ValueError(f"component {component} is {entry['state']}, not running: only a "
                         "started component ends")
    if not isinstance(exit_code, int) or isinstance(exit_code, bool):
        raise ValueError(f"a runner's exit code is an int, got {exit_code!r}")
    ending = _outcome(capability_dir, directory, invocation_id, entry, exit_code)
    _move(entry, ending.state)
    entry.update(exit=exit_code, own_code=ending.own_code, gate=ending.gate,
                 reason=ending.reason)
    _save(directory, record, clock)
    return entry, ending.said


class _Ending(NamedTuple):
    """How a component ends: its state, its own code, its gate, its reason, and the words
    of the moment its owner says beside it (None: none)."""
    state: str
    own_code: int | None
    gate: str | None
    reason: dict | None
    said: str | None


def _outcome(capability_dir: str, directory: str, invocation_id: str, entry: dict,
             exit_code: int) -> _Ending:
    """A component's end, from its own run and its runner's exit. The own code is the exit
    its terminal run recorded when the runner exited with it; a run that recorded none
    (an exception, an interrupt) leaves it None."""
    run_id = entry["run_id"]
    run_dir = os.path.join(capability_dir, run_id)
    if not os.path.isdir(run_dir):
        return _without_run(directory, invocation_id, entry, exit_code)
    view = read(run_dir)
    if view.problems:
        return _Ending(INVALID, None, None, invocation_reason("record_unverified"),
                       f"run {run_id}: {'; '.join(view.problems)}")
    if view.state == UNFINISHED:
        return _Ending(INTERRUPTED, None, None, invocation_reason("runner_died"), (
            f"the runner exited {exit_code} with run {run_id} still {view.recorded_state}, "
            f"{_last_record(view.position)}"))
    verdict = view.record.get("verdict") or {}
    recorded = verdict.get("exit")
    if recorded is not None and recorded != exit_code:
        return _Ending(INVALID, None, None, invocation_reason("exit_disagrees"), (
            f"the runner exited {exit_code} but run {run_id} ended {view.state} with the "
            f"verdict exit {recorded}"))
    gate = None if view.state != FINISHED or verdict.get("release_gate") is None else (
        "red" if recorded == 5 else "pass")
    return _Ending(view.state, recorded, gate, view.record.get("reason"), None)


def _without_run(directory: str, invocation_id: str, entry: dict,
                 exit_code: int) -> _Ending:
    """A runner that never created its run: the refusal it handed over before it opened
    it, on the code that refusal ends on; an exit 2 with none, the one word for a refusal
    before it held its place (arguments_refused); any other exit, no result of its own."""
    run_id = entry["run_id"]
    kind, unreadable = _handed_over(directory, invocation_id, entry)
    if unreadable:
        return _Ending(INVALID, None, None, invocation_reason("record_unverified"),
                       unreadable)
    if kind is None and exit_code != 2:
        return _Ending(INTERRUPTED, None, None, invocation_reason("no_run"), (
            f"the runner exited {exit_code} and never created run {run_id}"))
    kind = kind or "arguments_refused"
    code = aggregate.INVOCATION_REASONS[kind][0]
    if code != exit_code:
        return _Ending(INVALID, None, None, invocation_reason("exit_disagrees"), (
            f"the runner exited {exit_code} but handed over {kind}, a refusal on {code}"))
    return _Ending(REFUSED, exit_code, None, invocation_reason(kind), None)


def _last_record(position: dict | None) -> str:
    if position is None:
        return "before its first trial record"
    return (f"its last durable record {position['event']} of {position['task_id']} trial "
            f"{position['trial']} at {position['utc']}")


def close_invocation(capability_dir: str, invocation_id: str, *, stopped_at: str | None,
                     status: int | None, down_exit: int | None,
                     clock: Callable[[], datetime]) -> int:
    """Close the parent, on every path its owner still acts on. A component never
    started is refused at the stage the invocation stopped in, with that stage's exit
    `status`; one started and never seen to end is interrupted; the teardown is kept
    beside the results (`down_exit` None: this invocation acquired nothing to stop);
    then the state, release verdict and exit are concluded once, from the record alone.
    Returns that exit, which the owner exits with."""
    if stopped_at is not None and stopped_at not in aggregate.WRAPPER_STAGES:
        raise ValueError(f"a stage is one of {sorted(aggregate.WRAPPER_STAGES)}, got "
                         f"{stopped_at!r}")
    status, down_exit = _exit(status), _exit(down_exit)
    directory, record = _load(capability_dir, invocation_id)
    for entry in record["components"]:
        _settle(entry, stopped_at, status)
    record["stopped_at"] = None if stopped_at is None else {"stage": stopped_at,
                                                            "status": status}
    record["teardown"] = {"state": NOT_ACQUIRED if down_exit is None else (
        TEARDOWN_FINISHED if down_exit == 0 else TEARDOWN_FAILED), "exit": down_exit}
    state, code, verdict = _conclude(record["components"], record["teardown"])
    record.update(state=state, exit=code, release_verdict=verdict)
    _save(directory, record, clock)
    return code


def _settle(entry: dict, stopped_at: str | None, status: int | None) -> None:
    """A component the invocation's end found still planned or running."""
    if entry["state"] == RUNNING:
        _move(entry, INTERRUPTED)
        entry["reason"] = invocation_reason("wrapper_ended")
        return
    if entry["state"] != PLANNED:
        return
    _move(entry, REFUSED)
    if stopped_at is None:
        entry["reason"] = invocation_reason("not_started")
        return
    # A stage before any sweep that failed is a precondition (3), unless its own command
    # exited 2: a refusal, in the one word for a stage that refused.
    reason = (invocation_reason("stage_refused", [f"stage:{stopped_at}"]) if status == 2
              else invocation_reason(stopped_at))
    entry.update(exit=status, own_code=aggregate.INVOCATION_REASONS[reason["kind"]][0],
                 reason=reason)


def _conclude(components: list[dict], teardown: dict) -> tuple[str, int, str | None]:
    """(state, exit, release verdict), from the record alone. Each required component
    gives its own code (_component_code); the exit takes the first of 4, 3, 2, 5 among
    them, else 0, and a failed teardown makes a 0 a 3 while keeping any other code. The
    verdict is what was measured, given only when every required component finished on
    0 or 5 with a gate; the state is complete only then, and only with a teardown that
    did not fail."""
    required = [entry for entry in components if entry["required"]]
    codes = {_component_code(entry) for entry in required}
    code = next((c for c in (4, 3, 2, 5) if c in codes), 0)
    failed = teardown["state"] == TEARDOWN_FAILED
    if failed and code == 0:
        code = 3
    measured = all(entry["state"] == FINISHED and _component_code(entry) in (0, 5)
                   for entry in required)
    gates = [entry["gate"] for entry in required]
    verdict = None if not measured or None in gates else ("red" if "red" in gates else "pass")
    return (COMPLETE if measured and not failed else INCOMPLETE), code, verdict


def _component_code(entry: dict) -> int:
    """What one required component gives its parent: its own code, when the runner
    documents that code for the way it ended (_OWN_CODES); anything else, a component
    without a terminal result of its own, is 4."""
    own = entry["own_code"]
    return own if own in _OWN_CODES.get(entry["state"], ()) else 4


def placement_problem(capability_dir: str, invocation_id: str, component: str,
                      run_id: str) -> str | None:
    """Why a runner may not take this place in an invocation, or None: the invocation
    exists, requested the component, reserved this run id for it and started it."""
    directory = invocation_dir(capability_dir, invocation_id)
    raw = _read_bytes(os.path.join(directory, INVOCATION_JSON))
    if raw is None:
        return f"invocation {invocation_id} has no record at {directory}"
    record, problems = _parse_invocation(raw, invocation_id)
    if problems:
        return f"invocation {invocation_id}'s record cannot be read: {'; '.join(problems)}"
    found = [entry for entry in record["components"] if entry["id"] == component]
    if not found:
        return f"invocation {invocation_id} requested no component {component!r}"
    if found[0]["run_id"] != run_id:
        return (f"invocation {invocation_id} reserved run {found[0]['run_id']} for "
                f"{component}, not {run_id}")
    if found[0]["state"] != RUNNING or record["state"] != RUNNING:
        return (f"component {component} of invocation {invocation_id} is "
                f"{found[0]['state']}, not running: its owner starts it before handing it "
                "over")
    return None


@dataclass
class InvocationView:
    """What one invocation directory durably says. `state` is the reader's answer: the
    end its owner recorded (complete | incomplete) when the record and its components'
    runs agree, `unfinished` while it is open, `invalid` when it cannot be trusted
    (`problems` says why). `runs` holds each component's run, read through `read`."""
    invocation_dir: str
    invocation_id: str
    state: str
    record: dict | None
    runs: dict = field(default_factory=dict)
    problems: list[str] = field(default_factory=list)


def read_invocation(directory: str) -> InvocationView:
    """Read one invocation and each of its components' runs. Never infers completion
    and never issues an exit code: an open record reads unfinished whatever its runs
    say, and only a closed one carries the exit its owner concluded."""
    if not os.path.isdir(directory):
        raise FileNotFoundError(f"no invocation directory at {directory}")
    invocation_id = os.path.basename(os.path.normpath(directory))
    raw = _read_bytes(os.path.join(directory, INVOCATION_JSON))
    if raw is None:
        # Created, then stopped before its request was written: it says nothing.
        return InvocationView(directory, invocation_id, UNFINISHED, None)
    record, problems = _parse_invocation(raw, invocation_id)
    if record is None:
        return InvocationView(directory, invocation_id, INVALID, None, problems=problems)
    capability_dir = os.path.dirname(os.path.dirname(os.path.abspath(directory)))
    runs = {entry["id"]: read(os.path.join(capability_dir, entry["run_id"]))
            for entry in record["components"]
            if session_ids.is_run_id(entry.get("run_id"))
            and os.path.isdir(os.path.join(capability_dir, entry["run_id"]))}
    problems += _claim_problems(record, runs) + _reason_problems(record, runs)
    state = INVALID if problems else (
        record["state"] if record["state"] in (COMPLETE, INCOMPLETE) else UNFINISHED)
    return InvocationView(directory, invocation_id, state, record, runs, problems)


def _claim_problems(record: dict, runs: dict) -> list[str]:
    """What the record says of a component that its own run does not bear out."""
    problems = []
    for entry in record["components"]:
        run = runs.get(entry["id"])
        place = None if run is None or run.record is None else (
            run.record.get("invocation_id"), run.record.get("component"))
        if place is not None and place != (record["invocation_id"], entry["id"]):
            problems.append(f"component {entry['id']}'s run {run.run_id} names another place "
                            f"{place}")
        if entry["state"] == FINISHED and (run is None or not run.verified
                                           or run.state != FINISHED):
            problems.append(f"component {entry['id']} is recorded finished but its run "
                            f"{entry['run_id']} reads {'nothing' if run is None else run.state}")
    return problems


def _reason_problems(record: dict, runs: dict) -> list[str]:
    """A component's reason is its own run's, as that run recorded it, or a kind of
    aggregate.INVOCATION_REASONS in its one sentence: never other words."""
    problems = []
    for entry in record["components"]:
        reason, run = entry.get("reason"), runs.get(entry["id"])
        own = None if run is None or run.record is None else run.record.get("reason")
        if reason == own or reason == _closed(reason):
            continue
        problems.append(f"component {entry['id']} gives a reason outside the closed words "
                        f"(aggregate.INVOCATION_REASONS) that is not its run's own")
    return problems


def _closed(reason) -> dict | None:
    """The reason in its closed words, rebuilt from its kind and references, or None."""
    kind = reason.get("kind") if isinstance(reason, dict) else None
    if kind not in aggregate.INVOCATION_REASONS or not isinstance(reason.get("refs"), list):
        return None
    try:
        return invocation_reason(kind, reason["refs"])
    except ValueError:
        return None
