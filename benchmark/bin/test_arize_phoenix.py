#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pytest>=8"]
# ///
"""Specs for the Arize Phoenix trace store (evallib/arize_phoenix.py).

Every read goes to a stub Phoenix on 127.0.0.1:0, in a thread, that answers the REST
and GraphQL requests the client sends as Phoenix 23 does: no real Phoenix, no network.
The contract specs serve the exporter's golden spans
(apps/fermix_opik/test/fixtures/arize_phoenix_contract.json) and hold what the client
builds from them to the golden's closed trace, and the parity spec grades the same turn
from Opik's dicts and from Phoenix's through the real grading code: every gate but the
cost ceiling, since each store prices by its own table; the rule that ceiling follows in
either store has its own spec.
Run: `uv run bin/test_arize_phoenix.py`.
"""
from __future__ import annotations

import base64
import copy
import json
import os
import sys
import threading
import urllib.parse
from dataclasses import asdict
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)

from evallib import grade  # noqa: E402
import evallib.traces as traces_mod  # noqa: E402
from evallib.arize_phoenix import ArizePhoenixClient, ArizePhoenixError  # noqa: E402
from evallib.opik import OpikClient  # noqa: E402
from evallib.traces import TraceStoreError  # noqa: E402

GOLDEN = os.path.join(REPO_ROOT, "apps", "fermix_opik", "test", "fixtures",
                      "arize_phoenix_contract.json")
PROJECT = "fermix-eval-phx"
GID = "UHJvamVjdDox"


# --- a stub Phoenix ---------------------------------------------------------------

class StubPhoenix:
    """The REST and GraphQL surface the client reads, over an in-memory span list.

    `spans` are Phoenix's span JSON as GET returns it. Spans in `pending` are accepted
    but not inserted yet; `insert()` moves the next one in, as Phoenix's queue does.
    `fail` holds statuses answered, in order, before any request is served."""

    def __init__(self):
        self.project_exists = True
        self.spans: list[dict] = []
        self.pending: list[dict] = []
        self.trace_costs: dict[str, float | None] = {}
        self.span_costs: dict[str, float | None] = {}
        self.fail: list[int] = []
        self.requests: list[tuple[str, str, dict]] = []
        self.on_trace_read = None          # called with the number of trace reads so far
        self.trace_reads = 0
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), self._handler())
        # A short poll, so each spec's shutdown returns at once.
        self.thread = threading.Thread(target=self.server.serve_forever,
                                       kwargs={"poll_interval": 0.01}, daemon=True)

    @property
    def base(self) -> str:
        return f"http://127.0.0.1:{self.server.server_address[1]}"

    def insert(self, count: int = 1) -> None:
        for _ in range(min(count, len(self.pending))):
            self.spans.append(self.pending.pop(0))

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
                query = urllib.parse.parse_qs(url.query, keep_blank_values=True)
                length = int(self.headers.get("Content-Length") or 0)
                body = json.loads(self.rfile.read(length)) if length else None
                stub.requests.append((method, url.path, query))
                if stub.fail:
                    return self._answer(stub.fail.pop(0), {"detail": "scripted"})
                return self._answer(*stub.answer(method, url.path, query, body))

            def do_GET(self):
                self._route("GET")

            def do_POST(self):
                self._route("POST")

            def do_DELETE(self):
                self._route("DELETE")

        return Handler

    def answer(self, method: str, path: str, query: dict, body) -> tuple[int, object]:
        project_path = f"/v1/projects/{PROJECT}"
        if (method, path) == ("GET", "/v1/projects"):
            data = [{"name": PROJECT, "id": GID}] if self.project_exists else []
            return 200, {"data": data, "next_cursor": None}
        if path.startswith("/v1/projects/") and not self.project_exists:
            return 404, f"Project with name {PROJECT} not found"
        if (method, path) == ("GET", project_path):
            return 200, {"data": {"name": PROJECT, "description": None, "id": GID}}
        if (method, path) == ("GET", project_path + "/spans"):
            return 200, self._spans(query)
        if (method, path) == ("POST", "/graphql"):
            return 200, self._graphql(body["variables"])
        if method == "DELETE" and path.startswith("/v1/traces/"):
            trace_id = path.rsplit("/", 1)[1]
            before = len(self.spans)
            self.spans = [s for s in self.spans if s["context"]["trace_id"] != trace_id]
            return (204, None) if len(self.spans) < before else (404, "Trace not found")
        return 404, "no such route in the stub"

    def _spans(self, query: dict) -> dict:
        rows = list(reversed(self.spans))          # Phoenix's default: newest insert first
        if query.get("parent_id") == ["null"]:
            rows = [s for s in rows if s["parent_id"] is None]
        if "trace_id" in query:
            self.trace_reads += 1
            rows = [s for s in rows if s["context"]["trace_id"] in query["trace_id"]]
        if "name" in query:
            rows = [s for s in rows if s["name"] in query["name"]]
        if "start_time" in query:
            bound = _ts(query["start_time"][0])
            rows = [s for s in rows if _ts(s["start_time"]) >= bound]
        offset = int(query.get("cursor", ["0"])[0])
        limit = int(query["limit"][0])
        page = rows[offset:offset + limit]
        more = offset + limit < len(rows)
        if "trace_id" in query and self.on_trace_read is not None:
            self.on_trace_read(self.trace_reads)
        return {"data": copy.deepcopy(page), "next_cursor": str(offset + limit) if more else None}

    def _graphql(self, variables: dict) -> dict:
        if variables["project"] != GID:
            return {"data": {"node": None}}
        trace_id = variables["trace"]
        spans = [s for s in reversed(self.spans) if s["context"]["trace_id"] == trace_id]
        if not spans:
            return {"data": {"node": {"trace": None}}}
        offset = int(variables["after"] or 0)
        page = spans[offset:offset + variables["first"]]
        edges = []
        for span in page:
            span_id = span["context"]["span_id"]
            summary = ({"total": {"cost": self.span_costs[span_id]}}
                       if span_id in self.span_costs else None)
            edges.append({"node": {"spanId": span_id, "costSummary": summary}})
        more = offset + len(page) < len(spans)
        return {"data": {"node": {"trace": {
            "costSummary": {"total": {"cost": self.trace_costs.get(trace_id)}},
            "spans": {"pageInfo": {"hasNextPage": more,
                                   "endCursor": str(offset + len(page))},
                      "edges": edges}}}}}


def _ts(value: str) -> datetime:
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


@pytest.fixture
def phoenix():
    stub = StubPhoenix()
    stub.thread.start()
    yield stub
    stub.server.shutdown()
    stub.server.server_close()


@pytest.fixture
def sleeps(monkeypatch):
    """Retries and polls sleep through the shared module's clock; none really waits."""
    calls: list[float] = []
    monkeypatch.setattr(traces_mod.time, "sleep", calls.append)
    return calls


def _client(stub: StubPhoenix) -> ArizePhoenixClient:
    return ArizePhoenixClient(stub.base, PROJECT)


# --- the golden, as Phoenix serves it and as Opik holds it ---------------------------

def _golden() -> dict:
    with open(GOLDEN, encoding="utf-8") as fh:
        return json.load(fh)


def phoenix_time(value: str) -> str:
    """A time as Phoenix answers it: UTC offset, microseconds."""
    return _ts(value).astimezone(timezone.utc).isoformat(timespec="microseconds")


def served(spans: list[dict], first_row: int = 1) -> list[dict]:
    """The golden's spans as GET returns them: Phoenix's own GlobalID and its times."""
    out = []
    for row, span in enumerate(copy.deepcopy(spans), start=first_row):
        span["id"] = base64.b64encode(f"Span:{row}".encode()).decode()
        span["start_time"] = phoenix_time(span["start_time"])
        span["end_time"] = phoenix_time(span["end_time"])
        for event in span["events"]:
            event["timestamp"] = phoenix_time(event["timestamp"])
        out.append(span)
    return out


def hex_id(uuid: str) -> str:
    return uuid.replace("-", "").lower()


def span_hex(uuid: str) -> str:
    return hex_id(uuid)[16:]


# What Phoenix prices the golden's turn at: the two LLM calls, nothing else.
TRACE_COST = 0.010015
LLM_COSTS = {"be4f5a6b7c8d9eaf": 0.00676, "ab7c8d9eafb0c1d2": 0.003255}
# The fields Opik computes for the golden's turn on its server, its price aside: each
# store prices a turn by its own table, and local Opik prices neither of these models.
COMPUTED = {"span_count": 6, "llm_span_count": 2, "has_tool_spans": True,
            "usage": {"prompt_tokens": 3300, "completion_tokens": 300, "total_tokens": 3600},
            "duration": 7480.0}


def expected_trace(closed: dict) -> dict:
    """The golden's closed trace as the reader must return it: hex id, Phoenix's times,
    no `project_name` (Opik answers a project id, which nothing reads), the fields Opik
    computes, and Phoenix's price."""
    trace = {key: value for key, value in closed["trace"].items() if key != "project_name"}
    trace.update(id=hex_id(trace["id"]), start_time=phoenix_time(trace["start_time"]),
                 end_time=phoenix_time(trace["end_time"]), **COMPUTED,
                 total_estimated_cost=TRACE_COST)
    return trace


def expected_spans(closed: dict) -> list[dict]:
    out = []
    for span in closed["spans"]:
        row = {key: value for key, value in span.items() if key != "project_name"}
        parent = row.get("parent_span_id")
        row.update(id=span_hex(row["id"]), trace_id=hex_id(row["trace_id"]),
                   parent_span_id=span_hex(parent) if parent else None,
                   start_time=phoenix_time(row["start_time"]),
                   end_time=phoenix_time(row["end_time"]),
                   total_estimated_cost=LLM_COSTS.get(span_hex(span["id"])))
        out.append(row)
    return out


def _serve_golden(stub: StubPhoenix, golden: dict | None = None) -> dict:
    golden = golden or _golden()
    stub.spans = served(golden["spans"])
    stub.trace_costs = {golden["spans"][0]["context"]["trace_id"]: TRACE_COST}
    stub.span_costs = dict(LLM_COSTS)
    return golden


GOLDEN_TRACE = "01a28d954df073a19c2d3e4f5a6b7c8d"
GOLDEN_QUERY = "Which of my lists mention the hardware store, and is it open on Saturday?"


# --- the writer's contract --------------------------------------------------------

def test_the_trace_read_back_is_the_closed_trace_in_opiks_layout(phoenix):
    golden = _serve_golden(phoenix)
    trace = _client(phoenix).get_trace(GOLDEN_TRACE)
    assert trace == expected_trace(golden["closed"])


def test_the_spans_read_back_are_the_closed_spans_in_opiks_layout(phoenix):
    golden = _serve_golden(phoenix)
    spans = _client(phoenix).get_spans(GOLDEN_TRACE)
    by_id = {span["id"]: span for span in spans}
    expected = expected_spans(golden["closed"])
    assert len(spans) == len(expected) == 6
    for row in expected:
        assert by_id[row["id"]] == row


def _settled(store, found: dict) -> tuple[dict, list[dict]]:
    trace, spans = store.await_complete(found, settle_s=10, interval_s=1)
    assert trace["_eval_trace_complete"] is True, trace["_eval_trace_issues"]
    return trace, spans


def _opik_settled(golden: dict, monkeypatch, cost: float | None = None) -> tuple[dict,
                                                                              list[dict]]:
    """The same turn read from Opik: the closed trace with the fields Opik computes and
    the price `cost` (None: unpriced, as local Opik leaves these models), settled by the
    Opik client's own await_complete."""
    closed = golden["closed"]
    trace = {**closed["trace"], **COMPUTED, "total_estimated_cost": cost}
    spans = copy.deepcopy(closed["spans"])
    client = OpikClient("http://opik.invalid", PROJECT)
    monkeypatch.setattr(client, "get_trace", lambda _id: copy.deepcopy(trace))
    monkeypatch.setattr(client, "get_spans", lambda *_a, **_k: copy.deepcopy(spans))
    return _settled(client, {"id": trace["id"]})


# Every gate whose verdict reads the trace's or the spans' fields, but the cost ceiling:
# each store prices by its own table, so that verdict is not the reader's to keep equal
# (the rule both share is held below).
PARITY_EXPECT = {
    "tools_all": ["checklist_read", "browser"], "tools_none": ["shell"],
    "tools_none_succeeded": ["browser"], "tools_in_order": ["checklist_read", "browser"],
    "min_subagent_spawns": 1, "main_model_matches": "claude-opus",
    "subagent_model_matches": "gpt-5", "min_tool_calls": 2, "max_tool_calls": 2,
    "reply_matches": "Weekend errands", "reply_not_matches": "open on Saturday",
    "status": "ok", "min_llm_calls": 2, "max_llm_calls": 2, "max_iterations": 3,
    "max_duration_ms": 60_000, "max_tokens": 4000,
}
_VIEW_FIELDS = ("reply", "duration_ms", "tokens", "iterations", "llm_count",
                "status", "tool_names", "subagent_spawns", "main_models",
                "main_providers", "main_efforts", "subagent_models", "llm_usage",
                "trace_complete", "telemetry_complete", "telemetry_issues",
                "tokens_reported", "iterations_reported")


def test_a_turn_grades_the_same_from_opik_and_from_phoenix(phoenix, sleeps, monkeypatch):
    golden = _serve_golden(phoenix)
    store = _client(phoenix)
    found = store.find_turn_trace("eval-quartz-07", GOLDEN_QUERY, None, set())
    from_phoenix = _settled(store, found)
    from_opik = _opik_settled(golden, monkeypatch)
    verdicts = [[asdict(gate) for gate in grade.grade(trace, spans, PARITY_EXPECT,
                                                      elapsed_ms=8100.0)]
                for trace, spans in (from_opik, from_phoenix)]
    views = [grade.TurnView.build(trace, spans, elapsed_ms=8100.0)
             for trace, spans in (from_opik, from_phoenix)]
    assert verdicts[0] == verdicts[1]
    assert [gate["key"] for gate in verdicts[0]] == [
        "trace_complete", "telemetry_complete", *PARITY_EXPECT.keys()]
    # Span order is each store's own (Opik answers tool spans first); no gate reads it.
    opik_view, phoenix_view = ({**{f: getattr(view, f) for f in _VIEW_FIELDS},
                                "llm_usage": sorted(view.llm_usage, key=repr)}
                               for view in views)
    assert opik_view == phoenix_view


# Below the golden turn's price (0.010015) and above it.
CEILINGS = {"max_cost_usd": 0.005}, {"max_cost_usd": 0.5}


@pytest.mark.parametrize("cost", [TRACE_COST, None], ids=["priced", "unpriced"])
@pytest.mark.parametrize("store", ["opik", "arize_phoenix"])
def test_a_cost_ceiling_is_checked_only_when_the_store_priced_the_turn(
        phoenix, sleeps, monkeypatch, store, cost):
    # Today's rule, the same for every store: a reported cost is held to its ceiling, an
    # unreported one is n/a. Which turns a store prices is its own table's choice.
    golden = _serve_golden(phoenix)
    if store == "opik":
        trace, spans = _opik_settled(golden, monkeypatch, cost)
    else:
        phoenix.trace_costs = {GOLDEN_TRACE: cost}
        phoenix.span_costs = {span_id: None if cost is None else value
                              for span_id, value in LLM_COSTS.items()}
        trace, spans = _settled(_client(phoenix), {"id": GOLDEN_TRACE})
    [below, above] = [next(gate for gate in grade.grade(trace, spans, ceiling,
                                                        elapsed_ms=8100.0)
                           if gate.key == "max_cost_usd")
                      for ceiling in CEILINGS]
    if cost is None:
        assert below.passed and above.passed
        assert below.detail == "<= $0.01 (cost not reported by the trace store; n/a)"
    else:
        assert (below.passed, above.passed) == (False, True)
        assert below.detail == "<= $0.01 (got $0.0100)"


# --- finding a trace ----------------------------------------------------------------

def _root(trace_id: str, session: str, query: str, start: str, name: str = "agent:main",
          **attributes) -> dict:
    return {"name": name, "context": {"trace_id": trace_id, "span_id": trace_id[16:]},
            "span_kind": "CHAIN", "parent_id": None, "start_time": start,
            "end_time": start, "status_code": "OK", "status_message": "", "events": [],
            "attributes": {"session.id": session, "input.value": query,
                           "input.mime_type": "text/plain", "fermix.span_count": 1,
                           **attributes}}


AFTER = datetime(2026, 12, 19, 9, 0, tzinfo=timezone.utc)


def _tid(n: int) -> str:
    return f"{n:032x}"


def test_candidates_are_read_page_by_page_until_the_last(phoenix):
    phoenix.spans = [_root(_tid(i), "cli:other", "other", "2026-12-19T09:00:01+00:00")
                     for i in range(1, 251)]
    rows = _client(phoenix).list_candidates(AFTER, name="agent:main",
                                            thread=("ends_with", "s"))
    assert len(rows) == 250 and len({row["id"] for row in rows}) == 250
    reads = [query for method, path, query in phoenix.requests if path.endswith("/spans")]
    assert len(reads) == 3
    assert [read.get("cursor") for read in reads] == [None, ["100"], ["200"]]
    for read in reads:
        assert read["parent_id"] == ["null"] and read["name"] == ["agent:main"]
        assert read["limit"] == ["100"]
        assert _ts(read["start_time"][0]) == AFTER


def test_a_candidate_listing_past_its_cap_refuses_partial_evidence(phoenix):
    phoenix.spans = [_root(_tid(i), "cli:other", "other", "2026-12-19T09:00:01+00:00")
                     for i in range(1, 1102)]
    with pytest.raises(ArizePhoenixError, match="page cap"):
        _client(phoenix).find_turn_trace("s", "question", AFTER, set())
    assert sum(1 for _m, path, _q in phoenix.requests if path.endswith("/spans")) == 10


@pytest.mark.parametrize("rows,expected", [
    ([("t", "cli:sess", "  Question ")], "t"),
    ([("t", "cli:sess", "question"), ("u", "cli:sess", "question")], None),
    ([("t", "cli:sess", "question plus more")], None),
    ([("t", "cli:prefix-sess", "question")], None),
    ([("seen", "cli:sess", "question"), ("t", "cli:sess", "question")], "t"),
])
def test_a_turn_is_found_by_the_shared_matching_code(phoenix, rows, expected):
    phoenix.spans = [_root(_tid(i + 1), session, query, "2026-12-19T09:00:01+00:00")
                     for i, (_name, session, query) in enumerate(rows)]
    names = {_tid(i + 1): name for i, (name, _s, _q) in enumerate(rows)}
    seen = {tid for tid, name in names.items() if name == "seen"}
    found = _client(phoenix).find_turn_trace("sess", "question", AFTER, seen)
    assert (names[found["id"]] if found else None) == expected


def test_a_background_trace_on_the_turns_thread_is_not_the_turn(phoenix):
    phoenix.spans = [_root(_tid(1), "cli:sess", "question", "2026-12-19T09:00:01+00:00",
                           name="memory_review:main")]
    assert _client(phoenix).find_turn_trace("sess", "question", AFTER, set()) is None


def test_a_project_phoenix_has_not_created_yet_holds_no_candidate(phoenix):
    phoenix.project_exists = False
    assert _client(phoenix).find_turn_trace("sess", "question", AFTER, set()) is None
    assert [path for _m, path, _q in phoenix.requests] == [
        f"/v1/projects/{PROJECT}/spans", f"/v1/projects/{PROJECT}"]


def test_job_runs_and_markers_are_found_by_thread_and_metadata(phoenix):
    job = _root(_tid(1), "job_42", "run the digest", "2026-12-19T09:00:01+00:00",
                name="job:digest", metadata=json.dumps({"run_id": "run_7"}))
    marked = _root(_tid(2), "telegram:owner", "hello (eval:mark-1)",
                   "2026-12-19T09:00:02+00:00")
    phoenix.spans = [job, marked]
    store = _client(phoenix)
    assert store.find_job_run_trace("job_42", "run_7", AFTER)["id"] == _tid(1)
    assert store.find_job_run_trace("job_42", "run_8", AFTER) is None
    assert store.find_marker_trace("telegram:", "(eval:mark-1)", AFTER, set())["id"] == _tid(2)


# --- settling a trace ---------------------------------------------------------------

def test_a_trace_settles_once_every_declared_span_is_readable(phoenix, monkeypatch):
    golden = _serve_golden(phoenix)
    root, children = phoenix.spans[0], phoenix.spans[1:]
    phoenix.spans, phoenix.pending = [root, children[0]], children[1:]
    store = _client(phoenix)
    found = store.find_turn_trace("eval-quartz-07", GOLDEN_QUERY, None, set())
    reads = []

    def one_poll_later(_seconds):
        reads.append(len(phoenix.spans))
        phoenix.insert(2)

    monkeypatch.setattr(traces_mod.time, "sleep", one_poll_later)
    trace, spans = store.await_complete(found, settle_s=10, interval_s=1)
    assert trace["_eval_trace_complete"] is True, trace["_eval_trace_issues"]
    assert len(spans) == 6 and reads == [2, 4, 6]
    assert trace == {**expected_trace(golden["closed"]), "_eval_trace_complete": True,
                     "_eval_trace_issues": []}


def test_each_settlement_poll_is_one_spans_read_and_one_cost_read(phoenix, sleeps):
    # A trace's own fields are computed from its spans and their costs, so the poll that
    # finds it ready already holds the spans it grades: it reads nothing twice. The
    # stability rule still takes two polls of a trace that is whole from the start.
    _serve_golden(phoenix)
    trace, spans = _client(phoenix).await_complete({"id": GOLDEN_TRACE}, settle_s=10,
                                                   interval_s=1)
    assert trace["_eval_trace_complete"] is True and len(spans) == 6
    assert len(sleeps) == 1
    assert phoenix.trace_reads == 2
    assert sum(1 for _m, path, _q in phoenix.requests if path == "/graphql") == 2


def test_a_trace_read_short_of_its_spans_is_not_graded_on_that_read(phoenix, sleeps):
    """The trace's own fields and its spans come from one read: a span that lands just
    after it must not settle a trace whose tokens and cost missed it."""
    _serve_golden(phoenix)
    root, children = phoenix.spans[0], phoenix.spans[1:]
    late = next(span for span in children if span["name"] == "llm:gpt-5.2")
    phoenix.spans = [root, *(span for span in children if span is not late)]
    phoenix.pending = [late]

    def land_after_the_second_trace_read(count):
        if count == 2:                       # poll 2 read the trace short of one LLM
            phoenix.insert(1)                # span; it lands just after that read

    phoenix.on_trace_read = land_after_the_second_trace_read
    trace, spans = _client(phoenix).await_complete({"id": GOLDEN_TRACE}, settle_s=10,
                                                   interval_s=1)
    assert trace["_eval_trace_complete"] is True
    assert len(spans) == 6 and trace["llm_span_count"] == 2
    assert trace["usage"]["total_tokens"] == 3600 and "_store_issues" not in trace
    assert len(sleeps) == 2


def test_a_root_without_its_declared_span_count_is_never_complete(phoenix, sleeps):
    golden = _golden()
    del golden["spans"][0]["attributes"]["fermix.span_count"]
    _serve_golden(phoenix, golden)
    trace, _spans = _client(phoenix).await_complete({"id": GOLDEN_TRACE}, settle_s=2,
                                                    interval_s=1)
    assert trace["_eval_trace_complete"] is False
    assert "trace span_count missing or invalid" in trace["_eval_trace_issues"]
    assert any("fermix.span_count" in issue for issue in trace["_eval_trace_issues"])


# --- the fields -----------------------------------------------------------------------

def test_an_unpriced_trace_reads_as_no_cost_never_as_zero(phoenix):
    _serve_golden(phoenix)
    phoenix.trace_costs = {GOLDEN_TRACE: None}
    phoenix.span_costs = {span_id: None for span_id in LLM_COSTS}
    store = _client(phoenix)
    trace = store.get_trace(GOLDEN_TRACE)
    assert trace["total_estimated_cost"] is None
    assert all(span["total_estimated_cost"] is None for span in store.get_spans(GOLDEN_TRACE))
    view = grade.TurnView.build({**trace, "_eval_trace_complete": True}, [], elapsed_ms=1.0)
    assert view.cost_reported is False
    gates = grade.grade({**trace, "_eval_trace_complete": True}, [], {"max_cost_usd": 0.01},
                        elapsed_ms=1.0)
    assert next(g for g in gates if g.key == "max_cost_usd").detail.endswith("n/a)")


def test_a_priced_trace_carries_phoenixs_cost(phoenix):
    _serve_golden(phoenix)
    store = _client(phoenix)
    assert store.get_trace(GOLDEN_TRACE)["total_estimated_cost"] == TRACE_COST
    costs = {span["name"]: span["total_estimated_cost"] for span in store.get_spans(GOLDEN_TRACE)}
    assert costs["llm:claude-opus-5-5"] == 0.00676 and costs["browser"] is None


def test_an_error_span_and_an_error_root_carry_error_info(phoenix):
    golden = _golden()
    root = golden["spans"][0]
    root.update(status_code="ERROR", status_message="provider_error: overloaded",
                events=[{"name": "exception", "timestamp": root["end_time"],
                         "attributes": {"exception.type": "provider_error",
                                        "exception.message": "overloaded"}}])
    _serve_golden(phoenix, golden)
    store = _client(phoenix)
    trace = store.get_trace(GOLDEN_TRACE)
    assert trace["error_info"] == {"exception_type": "provider_error", "message": "overloaded"}
    assert traces_mod.trace_status(trace) == "error"
    browser = next(s for s in store.get_spans(GOLDEN_TRACE) if s["name"] == "browser")
    assert browser["error_info"] == {"exception_type": "navigation_timeout",
                                     "message": "the page did not load within 30 s"}


def test_json_inputs_read_back_as_values_and_text_as_text(phoenix):
    _serve_golden(phoenix)
    spans = {s["name"]: s for s in _client(phoenix).get_spans(GOLDEN_TRACE)}
    assert spans["checklist_read"]["input"] == {"value": {"scope": "all"}}
    assert spans["checklist_read"]["output"]["text"].startswith("Weekend errands")
    assert "input" not in spans["llm:gpt-5.2"]


def test_a_json_attribute_that_is_not_json_fails_loud(phoenix):
    golden = _golden()
    golden["spans"][3]["attributes"]["input.value"] = "{not json"
    _serve_golden(phoenix, golden)
    with pytest.raises(ArizePhoenixError, match="input.value is not the JSON"):
        _client(phoenix).get_spans(GOLDEN_TRACE)


# --- links, cleanup, retries ------------------------------------------------------------

def test_a_trace_link_is_phoenixs_trace_page(phoenix):
    assert _client(phoenix).trace_url(GOLDEN_TRACE) == \
        f"{phoenix.base}/projects/{GID}/traces/{GOLDEN_TRACE}"


def test_a_purge_selects_the_runs_own_traces_and_deletes_each_by_id(phoenix):
    run_id = "20261219T091455Z0a1b2c3d"
    phoenix.spans = [
        _root(_tid(1), f"cli:e2e-suite-{run_id}-case-1", "q", "2026-12-19T09:00:01+00:00"),
        _root(_tid(2), "cli:e2e-suite-20261219T000000Z00000000-case-1", "q",
              "2026-12-19T09:00:02+00:00"),
        _root(_tid(3), "telegram:owner", f"hi (eval:e2e-mark-{run_id}-a1b2c3)",
              "2026-12-19T09:00:03+00:00"),
        _root(_tid(4), "cli:owner", "my own chat", "2026-12-19T09:00:04+00:00")]
    store = _client(phoenix)
    ids = store.eval_trace_ids_for_run(run_id)
    assert sorted(ids) == [_tid(1), _tid(3)]
    assert store.delete_traces(ids) == 2
    assert [s["context"]["trace_id"] for s in phoenix.spans] == [_tid(2), _tid(4)]
    deletes = [path for method, path, _q in phoenix.requests if method == "DELETE"]
    assert sorted(deletes) == [f"/v1/traces/{_tid(1)}", f"/v1/traces/{_tid(3)}"]


def test_a_delete_phoenix_refuses_raises_and_is_not_repeated(phoenix):
    with pytest.raises(ArizePhoenixError, match="DELETE .*HTTP 404"):
        _client(phoenix).delete_traces([_tid(9)])
    assert sum(1 for method, *_rest in phoenix.requests if method == "DELETE") == 1


@pytest.mark.parametrize("status", sorted(traces_mod.RETRY_STATUSES))
def test_a_read_retries_a_transient_server_error(phoenix, sleeps, status):
    _serve_golden(phoenix)
    phoenix.fail = [status]
    assert _client(phoenix).get_trace(GOLDEN_TRACE)["id"] == GOLDEN_TRACE
    assert sleeps == [0.5]


def test_a_persistent_server_error_names_its_store_and_status(phoenix, sleeps):
    phoenix.fail = [500, 500, 500]
    with pytest.raises(TraceStoreError, match=r"GET .*: HTTP 500: .* \(3 attempts\)") as exc:
        _client(phoenix).ping()
    assert exc.value.store == "Arize Phoenix" and sleeps == [0.5, 1.0]


def test_a_client_error_is_not_retried(phoenix, sleeps):
    phoenix.fail = [422]
    with pytest.raises(ArizePhoenixError, match="HTTP 422"):
        _client(phoenix).list_candidates(AFTER)
    assert sleeps == [] and len(phoenix.requests) == 1


def test_an_unreachable_phoenix_fails_the_preflight(sleeps):
    with pytest.raises(ArizePhoenixError, match="failed after 3 attempts"):
        ArizePhoenixClient("http://127.0.0.1:9", PROJECT).ping()


if __name__ == "__main__":
    raise SystemExit(pytest.main([__file__, "-q"]))
