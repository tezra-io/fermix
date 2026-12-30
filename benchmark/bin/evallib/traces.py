"""The trace store the eval reads its evidence from: Opik or Arize Phoenix.

Every trace the harness grades is read through a `TraceStore`, chosen by the config's
`traces.backend` (`open_store`). Whichever store read them, the trace and span dicts
are in Opik's layout (the fields evallib/opik.py lists), so grading, the runners and
the reports never ask which store a trace came from.

The logic that decides WHICH trace is a turn's, and WHEN it is whole enough to grade,
exists once, here: turn, unprompted-turn, job-run and marker matching, every poll,
`await_complete` with its completeness rules, and the run-owned selection a purge
deletes. A backend supplies primitives only:

    list_candidates(after, name=, thread=)  traces that may match, started at or after
                                            `after` (a backend narrows as far as its API
                                            lets it; the match is always made here)
    get_trace(id) / get_spans(id)           one trace, and its spans
    get_trace_and_spans(id, spans_wanted)   the trace and, when `spans_wanted(trace)`,
                                            its spans, in as few reads as the store
                                            allows (what `await_complete` polls with)
    list_traces()                           every trace of the project, for a purge
    delete_traces(ids)                      remove them
    ping() / project_exists()               preflight
    trace_url(id)                           the store's page for a trace, for reports

A read that fails raises the backend's `TraceStoreError`, which names its store.
"""

from __future__ import annotations

import abc
import http.client
import json
import re
import time
import urllib.error
import urllib.request
from collections.abc import Callable
from dataclasses import dataclass
from datetime import datetime
from functools import partial

from . import session_ids


@dataclass(frozen=True)
class Store:
    """What one trace store is called, by the harness and by the engine."""
    label: str              # the name a person reads
    daemon_switch: str      # the daemon's variable that turns its export there on
    daemon_project: str     # the daemon's variable naming the project it exports to
    harness_project: str    # the harness's variable naming the project a run reads
    refusal: str            # the runner's refusal kind when the store does not answer


# Every store a run can read, by its `traces.backend` name. The daemon's variables are
# the engine's (apps/fermix_opik/lib/fermix_opik.ex); capability-daemon.sh spells them in
# its own case statements, and test_trace_store holds both in step with this table, as it
# holds each refusal to its rows in aggregate.RUNNER_REFUSALS and the run record.
BACKENDS = {
    "opik": Store(label="Opik", daemon_switch="FERMIX_OPIK_ENABLED",
                  daemon_project="FERMIX_OPIK_PROJECT", harness_project="OPIK_PROJECT",
                  refusal="opik_unreachable"),
    "arize_phoenix": Store(label="Arize Phoenix", daemon_switch="FERMIX_ARIZE_PHOENIX_ENABLED",
                           daemon_project="FERMIX_ARIZE_PHOENIX_PROJECT",
                           harness_project="ARIZE_PHOENIX_PROJECT",
                           refusal="arize_phoenix_unreachable"),
}


class TraceStoreError(Exception):
    """A read or write of the trace store failed. `store` names the store for messages."""

    store = "the trace store"

    def __init__(self, message: str, status: int | None = None):
        super().__init__(message)
        self.status = status


# Server-side statuses that say nothing about THIS request, so repeating it is the
# correct response. A self-hosted Opik sitting at its ClickHouse memory ceiling kills
# whichever query next asks for a chunk (`Code: 241 ... OvercommitTracker decision:
# Query was selected to stop`), so an innocuous 100-row trace read returns 500 because
# of load someone else generated — an open Opik UI tab polling /optimizations costs
# ~1 GiB per poll. Without a retry that collateral 500 loses a whole trial.
# 4xx is excluded on purpose: it is a statement about this request and repeating it
# only burns sweep time. Reads only: a write is never repeated.
RETRY_STATUSES = frozenset({500, 502, 503, 504})
_READ_RETRY_DELAYS_S = (0.5, 1.0)


def read_json(url: str, headers: dict, timeout: float, error: type[TraceStoreError],
              body: dict | None = None) -> dict:
    """One read: a GET, or with `body` a POST that only reads (a GraphQL query). A
    transport failure or a RETRY_STATUSES answer is tried again, three attempts in all;
    anything else raises `error` at once."""
    method = "GET" if body is None else "POST"
    data = None if body is None else json.dumps(body).encode()
    if body is not None:
        headers = {**headers, "Content-Type": "application/json"}
    attempts = len(_READ_RETRY_DELAYS_S) + 1
    for attempt in range(attempts):
        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return json.load(resp)
        except urllib.error.HTTPError as exc:
            if exc.code not in RETRY_STATUSES:
                raise error(f"{method} {url}: HTTP {exc.code}: {exc.reason}",
                            status=exc.code) from exc
            if attempt + 1 == attempts:
                raise error(f"{method} {url}: HTTP {exc.code}: {exc.reason} "
                            f"({attempts} attempts)", status=exc.code) from exc
            time.sleep(_READ_RETRY_DELAYS_S[attempt])
        except (json.JSONDecodeError, UnicodeDecodeError) as exc:
            raise error(f"{method} {url}: bad JSON: {exc}") from exc
        except (OSError, http.client.HTTPException) as exc:
            if attempt + 1 == attempts:
                raise error(f"{method} {url} failed after {attempts} attempts: {exc}") from exc
            time.sleep(_READ_RETRY_DELAYS_S[attempt])
    raise AssertionError("unreachable: every attempt returns or raises")


# --- trace fields, the same for every store -----------------------------------

_CORRELATION_KEYS = ("eval_run_id", "case_id", "turn_index")
THREAD_OPERATORS = ("equals", "starts_with", "ends_with")


def check_thread(thread: tuple[str, str] | None) -> None:
    """A candidate filter's thread: None, or (one of THREAD_OPERATORS, a non-empty value)."""
    if thread is None:
        return
    if (not isinstance(thread, tuple) or len(thread) != 2 or thread[0] not in THREAD_OPERATORS
            or not isinstance(thread[1], str) or not thread[1]):
        raise ValueError(f"thread must be (one of {THREAD_OPERATORS}, a non-empty value), "
                         f"got {thread!r}")


def valid_run_id(run_id: str) -> bool:
    """Accept current entropy-suffixed ids and legacy timestamp-only ids for purge."""
    return session_ids.is_run_id(run_id)


def parse_ts(value: str | None) -> datetime | None:
    if not value:
        return None
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None


def trace_status(trace: dict) -> str:
    """Derive ok/error: Opik omits a top-level status; failure carries error_info."""
    if trace.get("status") in ("ok", "error"):
        return trace["status"]
    return "error" if trace.get("error_info") else "ok"


def text_of(field) -> str:
    """input/output may be {'text': ...} or {'value': ...} or a bare string."""
    if isinstance(field, dict):
        return str(field.get("text", field.get("value", "")))
    if field is None:
        return ""
    return str(field)


# The manifest a turn with attachments composes under the user's words (M67,
# `FermixCore.Attachments.Manifest`): a blank line, then this header.
_MANIFEST_HEADER = "[attachments]\n"


def _user_words(text: str) -> str:
    """The user's own words of a turn's input, without its attachment manifest."""
    if text.startswith(_MANIFEST_HEADER):
        return ""
    return text.partition("\n\n" + _MANIFEST_HEADER)[0]


def _chat_id(thread_id: str | None) -> str | None:
    if not thread_id or ":" not in thread_id:
        return thread_id
    return thread_id.split(":", 1)[1]


def _session_has_run_id(session: str, run_id: str) -> bool:
    return run_id in session.split("-")


def _operator_trace_has_run_id(trace: dict, run_id: str) -> bool:
    """True only for the exact marker format printed by an operator eval run."""
    if not isinstance(run_id, str):
        return False
    text = " ".join(text_of(trace.get("input")).split())
    pattern = rf"\(eval:e2e-mark-{re.escape(run_id)}-[A-Fa-f0-9]{{6}}\)"
    return re.search(pattern, text) is not None


def _matches_correlation(trace: dict, correlation: dict | None) -> bool:
    if correlation is None:
        return True
    metadata = trace.get("metadata") or {}
    return all(metadata.get(key) == correlation[key] for key in _CORRELATION_KEYS)


def _validate_correlation(correlation: dict | None) -> None:
    if correlation is None:
        return
    missing = [key for key in _CORRELATION_KEYS if key not in correlation]
    if missing:
        raise ValueError(f"correlation missing required keys: {missing}")


def _completion_issues(trace: dict, spans: list[dict], stable: bool) -> list[str]:
    issues: list[str] = []
    count = trace.get("span_count")
    if trace.get("end_time") is None:
        issues.append("trace end_time missing")
    if isinstance(count, bool) or not isinstance(count, int) or count < 1:
        issues.append("trace span_count missing or invalid")
    elif len(spans) < count:
        issues.append(f"only {len(spans)} of {count} spans retrievable")
    unfinished = [span.get("id") or span.get("name") or "unknown"
                  for span in spans if span.get("end_time") is None]
    if unfinished:
        issues.append(f"span end_time missing: {unfinished[:5]}")
    if not stable:
        issues.append("span_count not stable across consecutive reads")
    # What a store whose one read of a trace can itself be partial says about that
    # read (Arize Phoenix: the trace's own fields were computed from fewer spans than
    # it declares). Opik computes them on its server and says nothing here.
    issues.extend(trace.get("_store_issues") or [])
    return issues


def _annotate_completion(trace: dict, complete: bool, issues: list[str]) -> dict:
    annotated = {key: value for key, value in trace.items() if key != "_store_issues"}
    annotated["_eval_trace_complete"] = complete
    annotated["_eval_trace_issues"] = list(issues)
    return annotated


def _poll(find, timeout_s: float, interval_s: float):
    """Call `find` until it returns a trace or `timeout_s` elapses (then None)."""
    if timeout_s < 0 or interval_s <= 0:
        raise ValueError("timeout_s must be non-negative and interval_s must be positive")
    deadline = time.monotonic() + timeout_s
    while True:
        hit = find()
        if hit is not None:
            return hit
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return None
        time.sleep(min(interval_s, remaining))


def _ready(trace: dict, prev_count: int | None) -> bool:
    """Whether a read of a trace is worth its spans: closed, with the same positive
    span_count as the read before it."""
    count = trace.get("span_count")
    return (type(count) is int and count == prev_count and count > 0
            and trace.get("end_time") is not None)


def _started_before(trace: dict, after: datetime | None) -> bool:
    if after is None:
        return False
    started = parse_ts(trace.get("start_time"))
    return started is None or started < after


class TraceStore(abc.ABC):
    """One project of one trace store. Subclasses supply the primitives below."""

    backend: str                      # one of BACKENDS
    error: type[TraceStoreError]      # what its reads raise

    @property
    def label(self) -> str:
        return BACKENDS[self.backend].label

    @property
    def daemon_switch(self) -> str:
        """The daemon's variable that turns its export to this store on."""
        return BACKENDS[self.backend].daemon_switch

    # --- primitives -------------------------------------------------------------

    @abc.abstractmethod
    def list_candidates(self, after: datetime | None, *, name: str | None = None,
                        thread: tuple[str, str] | None = None) -> list[dict]:
        """Traces started at or after `after` that may carry `name` and a thread_id
        matching `thread` (operator, value), the operator one of THREAD_OPERATORS. A
        backend may return more than match, never fewer, and refuses partial evidence."""

    @abc.abstractmethod
    def get_trace(self, trace_id: str) -> dict:
        """The trace, with the fields Opik computes on its server."""

    @abc.abstractmethod
    def get_spans(self, trace_id: str) -> list[dict]:
        """Every span of the trace (the trace's own row is not one)."""

    def get_trace_and_spans(self, trace_id: str,
                            spans_wanted: Callable[[dict], bool]) -> tuple[dict, list[dict]]:
        """The trace and, when `spans_wanted(trace)`, its spans ([] otherwise). Here the
        two reads, the spans only when wanted (Opik: a trace and its spans are separate
        reads, and the spans the costlier one); a store whose trace read already holds
        its spans returns them from that one read."""
        trace = self.get_trace(trace_id)
        return trace, (self.get_spans(trace_id) if spans_wanted(trace) else [])

    @abc.abstractmethod
    def list_traces(self) -> list[dict]:
        """Every trace of the project, with id, thread_id and input, for a purge."""

    @abc.abstractmethod
    def delete_traces(self, ids: list[str]) -> int:
        """Delete the traces; the number deleted."""

    @abc.abstractmethod
    def ping(self) -> bool:
        """True when the store answers; raises otherwise."""

    @abc.abstractmethod
    def project_exists(self) -> bool:
        """Whether the store holds the project yet."""

    @abc.abstractmethod
    def trace_url(self, trace_id: str) -> str:
        """A link to the trace, for reports."""

    # --- correlation ------------------------------------------------------------

    def find_turn_trace(self, session: str, query: str, after: datetime | None,
                        seen_ids: set[str], correlation: dict | None = None) -> dict | None:
        """Unique unseen main trace with exact session, query, and optional metadata.

        Each `fermix ask --session S` turn becomes one `agent:main` trace under
        thread_id `<channel>:S`. Multi-turn cases reuse S. A match is accepted only
        when the normalized input is exact; a sole or merely-containing candidate
        is not enough. A turn with attachments is matched on the words above its
        `[attachments]` manifest. Once Fermix exports eval metadata, `correlation` must contain
        exact `eval_run_id`, `case_id`, and `turn_index` values.
        """
        _validate_correlation(correlation)
        qn = " ".join(query.split()).strip().lower()
        if not session or not qn:
            raise ValueError("session and query must be non-empty")
        candidates = []
        for t in self.list_candidates(after, thread=("ends_with", session), name="agent:main"):
            if t.get("id") in seen_ids:
                continue
            # Grade ONLY the main turn. Background sub-traces that share the
            # thread_id — `memory_review:*`, `soul_curation:*` — are not the turn;
            # they run after it (so they're newer) and carry no/other input, so
            # without this filter the recency tiebreaker can mis-select them.
            if t.get("name") != "agent:main":
                continue
            if _chat_id(t.get("thread_id")) != session or _started_before(t, after):
                continue
            if not _matches_correlation(t, correlation):
                continue
            inp = " ".join(_user_words(text_of(t.get("input"))).split()).strip().lower()
            if inp == qn:
                candidates.append(t)
        return candidates[0] if len(candidates) == 1 else None

    def poll_for_turn(self, session: str, query: str, after: datetime | None,
                      seen_ids: set[str], timeout_s: float, interval_s: float,
                      correlation: dict | None = None) -> dict | None:
        """Block until the turn's trace appears in the store or timeout elapses."""
        return _poll(lambda: self.find_turn_trace(session, query, after, seen_ids,
                                                  correlation), timeout_s, interval_s)

    def find_unprompted_turn_trace(self, session: str, after: datetime | None,
                                   seen_ids: set[str], asked: list[str]) -> dict | None:
        """The unique unseen main turn on `session`'s thread that no runner query
        started: the turn Fermix itself starts in the conversation, a finished
        phone call's report (`await: call_report`). Its input is Fermix's notice,
        so it is told apart from the case's own turns by not being one of `asked`
        (each query this attempt drove), never by Fermix's wording."""
        if not session:
            raise ValueError("session must be non-empty")
        asked_norm = {" ".join(query.split()).strip().lower() for query in asked}
        candidates = []
        for t in self.list_candidates(after, thread=("ends_with", session), name="agent:main"):
            if t.get("id") in seen_ids or t.get("name") != "agent:main":
                continue
            if _chat_id(t.get("thread_id")) != session or _started_before(t, after):
                continue
            words = " ".join(_user_words(text_of(t.get("input"))).split()).strip().lower()
            if words and words not in asked_norm:
                candidates.append(t)
        return candidates[0] if len(candidates) == 1 else None

    def poll_for_unprompted_turn(self, session: str, after: datetime | None,
                                 seen_ids: set[str], asked: list[str], timeout_s: float,
                                 interval_s: float) -> dict | None:
        """Block until that turn's trace appears in the store or timeout elapses."""
        return _poll(lambda: self.find_unprompted_turn_trace(session, after, seen_ids, asked),
                     timeout_s, interval_s)

    def find_job_run_trace(self, job_id: str, run_id: str,
                           after: datetime | None) -> dict | None:
        """The trace of one scheduled run: a job run exports under thread_id = its job
        id, with the run id in the trace metadata (fermix_opik). A cue run (`drive:
        cue`) has no user turn to find it by, so this is how it is found."""
        if not job_id or not run_id:
            raise ValueError("job_id and run_id must be non-empty")
        hits = [t for t in self.list_candidates(after, thread=("equals", job_id))
                if t.get("thread_id") == job_id
                and (t.get("metadata") or {}).get("run_id") == run_id]
        return hits[0] if len(hits) == 1 else None

    def poll_for_job_run(self, job_id: str, run_id: str, after: datetime | None,
                         timeout_s: float, interval_s: float) -> dict | None:
        """Block until the run's trace appears in the store or timeout elapses."""
        return _poll(lambda: self.find_job_run_trace(job_id, run_id, after),
                     timeout_s, interval_s)

    def find_marker_trace(self, thread_prefix: str, marker: str, after: datetime | None,
                          seen_ids: set[str]) -> dict | None:
        """Unique unseen trace on a `<thread_prefix>*` thread containing `marker`.

        Operator-assisted cases (e.g. a real Telegram message for the streaming
        suite) can't be correlated by session — the operator's chat owns the
        thread_id. The runner embeds a unique marker in the message text instead.
        """
        mk = marker.lower()
        if not thread_prefix or not mk:
            raise ValueError("thread_prefix and marker must be non-empty")
        candidates = []
        for t in self.list_candidates(after, thread=("starts_with", thread_prefix)):
            if t.get("id") in seen_ids:
                continue
            if not (t.get("thread_id") or "").startswith(thread_prefix):
                continue
            if _started_before(t, after):
                continue
            if mk in " ".join(text_of(t.get("input")).split()).lower():
                candidates.append(t)
        return candidates[0] if len(candidates) == 1 else None

    def poll_for_marker(self, thread_prefix: str, marker: str, after: datetime | None,
                        seen_ids: set[str], timeout_s: float, interval_s: float) -> dict | None:
        """Block until a marker-bearing trace appears on the thread prefix, or timeout."""
        return _poll(lambda: self.find_marker_trace(thread_prefix, marker, after, seen_ids),
                     timeout_s, interval_s)

    def await_complete(self, trace: dict, settle_s: float = 60.0,
                       interval_s: float = 2.0) -> tuple[dict, list[dict]]:
        """Wait until a found trace is fully flushed before grading it.

        A store takes a trace and its spans in separate pieces (Opik in separate
        batches, Arize Phoenix from an insertion queue), so a trace can be discoverable
        (even with its final reply text) while its spans, usage, and cost are still
        landing — grading then would see 0 tools / $0 (a false fail). Re-fetch until
        the turn has closed (`end_time` set), `span_count >= 1`, all spans are
        retrievable, and `span_count` is stable across two reads. The returned trace is
        annotated with `_eval_trace_complete`; timing out returns explicit incomplete
        evidence, never an unmarked best-effort success.
        """
        if not trace.get("id"):
            raise ValueError("trace must contain an id")
        if settle_s < 0 or interval_s <= 0:
            raise ValueError("settle_s must be non-negative and interval_s must be positive")
        tid = trace["id"]
        deadline = time.monotonic() + settle_s
        max_polls = max(2, int(settle_s / interval_s) + 2)
        prev_count: int | None = None
        full, spans = trace, []
        for _attempt in range(max_polls):
            full, spans = self.get_trace_and_spans(tid, partial(_ready, prev_count=prev_count))
            count = full.get("span_count")
            stable = type(count) is int and count == prev_count
            issues = _completion_issues(full, spans, stable)
            if not issues:
                return _annotate_completion(full, True, []), spans
            prev_count = count if isinstance(count, int) else None
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return _annotate_completion(full, False, issues), spans
            time.sleep(min(interval_s, remaining))
        issues = _completion_issues(full, spans, False)
        issues.append("trace settlement poll cap reached")
        return _annotate_completion(full, False, issues), spans

    # --- cleanup ----------------------------------------------------------------

    def eval_trace_ids(self, prefixes: tuple[str, ...] = ("e2e-",)) -> list[str]:
        """Ids of traces whose thread chat_id starts with one of `prefixes`.

        The skill's own turns use sessions `e2e-<suite>-…` and `e2e-judge-…`, so
        `("e2e-",)` selects exactly what this skill created — never your real
        Telegram/CLI/job traces.
        """
        return [t["id"] for t in self.list_traces()
                if any((_chat_id(t.get("thread_id")) or "").startswith(p) for p in prefixes)]

    def eval_trace_ids_for_run(self, run_id: str) -> list[str]:
        """Ids of eval-owned CLI/judge sessions and exact-marked operator turns."""
        if not valid_run_id(run_id):
            raise ValueError(
                "run_id must look like 20260715T151102Z01234567 "
                "(legacy timestamp-only ids are also accepted)")
        ids: list[str] = []
        for trace in self.list_traces():
            chat = _chat_id(trace.get("thread_id")) or ""
            session_owned = chat.startswith("e2e-") and _session_has_run_id(chat, run_id)
            if session_owned or _operator_trace_has_run_id(trace, run_id):
                ids.append(trace["id"])
        return ids


def open_store(traces_cfg) -> TraceStore:
    """The store `traces_cfg` (config.TracesCfg) names, reading its project."""
    # The backends subclass TraceStore, so they are imported where they are chosen.
    from .arize_phoenix import ArizePhoenixClient
    from .opik import OpikClient

    if traces_cfg.backend == "opik":
        return OpikClient(traces_cfg.base_url, traces_cfg.project,
                          api_key=traces_cfg.api_key, workspace=traces_cfg.workspace,
                          ui_base=traces_cfg.ui_base)
    if traces_cfg.backend == "arize_phoenix":
        return ArizePhoenixClient(traces_cfg.base_url, traces_cfg.project)
    raise ValueError(f"trace backend must be one of {list(BACKENDS)}, got "
                     f"{traces_cfg.backend!r}")
