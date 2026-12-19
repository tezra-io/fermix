#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pytest>=8.4", "pyyaml>=6,<7", "certifi", "anthropic>=1.13,<2"]
# ///
"""Specs for `drive: companion`: the suite keys, the socket client's choreography
against a scripted stand-in daemon, the attribution of turn endings, the wire
gates, and the runner's wire-only grading of a cancelled message. Pure: a local
Unix socket in a temp dir, no daemon, no Opik, no spend.
Run: `uv run bin/test_companion.py`."""
from __future__ import annotations

import hashlib
import json
import os
import shutil
import socket
import sys
import tempfile
import threading
from types import SimpleNamespace

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import pytest  # noqa: E402
import yaml  # noqa: E402

import run_eval  # noqa: E402
from evallib import companion, suites  # noqa: E402


# --- a scripted stand-in daemon ----------------------------------------------

class FakeDaemon:
    """Speaks the companion wire from a script, one connection at a time.

    Every row written is announced: a user's as a `row` with its client id, a
    command's answer and a delivery as a `row`, a turn's reply as `text_done`.
    A message whose text contains LONG runs until it is cancelled; one containing
    BLOCK runs until the message queued behind it is cancelled, then completes;
    any other completes at once, or waits in the queue while a turn runs. With
    `stray`, a job's delivery row goes out while a message waits. With
    `offline_row`, that row is written once the first connection closes. A
    message containing PICTURE sends a picture before its reply, as a media row
    with no client id, as a turn's `send_attachment` does. The hello names an
    inbox (unless `inbox` is False); an `attach_file` is checked against the
    file there, recorded with the file's mode, and the file removed, or refused
    by name with `refuse_attach`; a message's user row carries the files its
    `attach_ids` name. Every `client_hello` is kept in `hellos`."""

    def __init__(self, stray: bool = False, offline_row: str | None = None,
                 inbox: bool = True, refuse_attach: bool = False):
        self.home = tempfile.mkdtemp(prefix="cmp")
        self.path = companion.socket_path(self.home)
        self.inbox = os.path.join(self.home, "companion", "inbox") if inbox else None
        if self.inbox:
            os.makedirs(self.inbox, mode=0o700)
        self.refuse_attach = refuse_attach
        self.attached: dict[str, dict] = {}
        self.rows: list[dict] = []
        self.running: str | None = None
        self.waiting: list[str] = []
        self.stray = stray
        self.offline_row = offline_row
        self.connections = 0
        self.hellos: list[dict] = []
        self.server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.server.bind(self.path)
        self.server.listen(4)
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def close(self):
        self.server.close()
        shutil.rmtree(self.home, ignore_errors=True)

    def _serve(self):
        while True:
            try:
                conn, _ = self.server.accept()
            except OSError:
                return
            self.connections += 1
            self._handle(conn)
            conn.close()
            if self.connections == 1 and self.offline_row:
                self._append("assistant", self.offline_row)

    def _handle(self, conn):
        buffer = b""

        def send(event):
            conn.sendall(json.dumps(event).encode() + b"\n")

        while True:
            chunk = conn.recv(65536)
            if not chunk:
                return
            buffer += chunk
            while b"\n" in buffer:
                line, buffer = buffer.split(b"\n", 1)
                self._on(json.loads(line), send)

    def _append(self, role, content):
        row = {"server_seq": len(self.rows) + 1, "role": role, "content": content,
               "ts": "2026-09-26T09:00:00Z", "media_refs": []}
        self.rows.append(row)
        return row

    @staticmethod
    def _row(row, client_msg_id=None):
        event = {"type": "row", "profile_id": "main", "server_seq": row["server_seq"],
                 "role": row["role"], "text": row["content"], "ts": row["ts"]}
        if client_msg_id is not None:
            event["client_msg_id"] = client_msg_id
        return event

    def _on(self, event, send):
        kind = event["type"]
        if kind == "client_hello":
            self.hellos.append(event)
            if event["protocol_version"] not in (6, 7, 8):
                send({"type": "error", "reason": "unsupported_protocol_version"})
                return
            hello = {"type": "server_hello", "min_version": 6, "max_version": 8}
            if self.inbox:
                hello["attachments"] = {"dir": self.inbox, "max_bytes": 1_048_576}
            send(hello)
        elif kind == "attach_file":
            send(self._attach(event))
        elif kind == "command":
            send({"type": "accepted", "client_msg_id": event["client_msg_id"],
                  "duplicate": False})
            send(self._row(self._append("user", "/" + event["name"]), event["client_msg_id"]))
            send(self._row(self._append("assistant", "Started a fresh session.")))
        elif kind == "history_pull":
            send(self._page(event))
        elif kind == "history_search":
            hits = [{"server_seq": r["server_seq"], "role": r["role"], "ts": r["ts"],
                     "excerpt": r["content"], "ranges": []}
                    for r in reversed(self.rows) if event["query"] in r["content"]]
            send({"type": "search_results", "profile_id": "main", "query": event["query"],
                  "hits": hits[:event["limit"]]})
        elif kind == "msg":
            send({"type": "accepted", "client_msg_id": event["client_msg_id"],
                  "duplicate": False})
            refs = [self.attached[i]["ref"] for i in event["attach_ids"]]
            user = self._row(self._append("user", event["text"]), event["client_msg_id"])
            send({**user, "media_refs": refs, "kind": "media"} if refs else user)
            self._msg(event, send)
        elif kind == "cancel":
            self._cancel(event["client_msg_id"], send)

    def _attach(self, event):
        aid = event["attach_id"]
        path = os.path.join(self.inbox, aid)
        with open(path, "rb") as fh:
            data = fh.read()
        mode = os.stat(path).st_mode & 0o777
        os.remove(path)
        if self.refuse_attach or hashlib.sha256(data).hexdigest() != event["sha256"]:
            return {"type": "error", "reason": "request_failed",
                    "message": "This file is too large: Fermix takes files of up to 1 MB.",
                    "attach_id": aid}
        ref = {"ref": event["sha256"], "kind": event["kind"], "mime": event["mime"],
               "size_bytes": event["size_bytes"], "filename": event["name"]}
        self.attached[aid] = {"ref": ref, "mode": mode, "bytes": data}
        return {"type": "attach_status", "attach_id": aid, "status": "present"}

    def _page(self, event):
        head = len(self.rows)
        if "after_seq" in event:
            rows = [r for r in self.rows if r["server_seq"] > event["after_seq"]]
            rows = rows[:event["limit"]]
            return {"type": "history_page", "profile_id": "main", "messages": rows,
                    "history_head_seq": head,
                    "next_after_seq": rows[-1]["server_seq"] if rows else event["after_seq"]}
        rows = [r for r in self.rows if r["server_seq"] < event["before_seq"]]
        return {"type": "history_page", "profile_id": "main",
                "messages": rows[-event["limit"]:], "history_head_seq": head}

    def _msg(self, event, send):
        cid = event["client_msg_id"]
        if self.running is not None:
            self.waiting.append(cid)
            if self.stray:
                send(self._row(self._append("assistant", "your 9am summary")))
            return
        send({"type": "turn_started", "profile_id": "main", "turn_id": f"turn-{cid}",
              "in_reply_to": cid})
        send({"type": "text_delta", "turn_id": f"turn-{cid}", "text": "Working"})
        if "LONG" in event["text"] or "BLOCK" in event["text"]:
            self.running = cid
            return
        send({"type": "tool_event", "turn_id": f"turn-{cid}", "tool": "shell",
              "phase": "start"})
        if "SILENT" in event["text"]:
            send({"type": "turn_done", "turn_id": f"turn-{cid}"})
            return
        if "PICTURE" in event["text"]:
            send(self._media_row())
        self._complete(cid, send)

    def _media_row(self):
        row = self._append("assistant", "A dog")
        return {**self._row(row), "kind": "media",
                "media_refs": [{"ref": "a" * 64, "kind": "image", "mime": "image/png",
                                "size_bytes": 5}]}

    def _complete(self, cid, send):
        row = self._append("assistant", f"answer to {cid}")
        send({"type": "text_done", "turn_id": f"turn-{cid}", "server_seq": row["server_seq"],
              "text": row["content"], "blocks": [{"type": "places", "places": []}]})

    def _cancel(self, cid, send):
        if cid in self.waiting:
            self.waiting.remove(cid)
            send({"type": "turn_error", "turn_id": f"turn-{cid}", "code": "cancelled",
                  "message": "cancelled"})
            blocker, self.running = self.running, None
            self._complete(blocker, send)
        elif cid == self.running:
            self.running = None
            send({"type": "turn_error", "turn_id": f"turn-{cid}", "code": "cancelled",
                  "message": "cancelled"})


@pytest.fixture
def daemon():
    made = []

    def start(**kwargs):
        fake = FakeDaemon(**kwargs)
        made.append(fake)
        return fake

    yield start
    for fake in made:
        fake.close()


def _drive(fake, spec, text="hello"):
    return companion.drive(fake.home, spec, text, "e2e-mark-run1-abc123", timeout_s=5)


# --- the choreography ----------------------------------------------------------

def test_a_completed_turn_is_recorded_event_by_event_with_its_reads(daemon):
    fake = daemon()
    evidence = _drive(fake, {"reads": ["history_after", "history_before", "search"]})

    assert evidence.ok, evidence.error
    assert evidence.target.types() == {"accepted", "row", "turn_started", "text_delta",
                                       "tool_event", "text_done"}
    assert evidence.target.reply() == "answer to e2e-mark-run1-abc123-msg"
    assert evidence.reads == {"history_after": True, "history_before": True, "search": True}
    # `/new` went first, so the attempt is its own conversation.
    assert [row["content"] for row in fake.rows[:3]] == [
        "/new", "Started a fresh session.", "hello (eval:e2e-mark-run1-abc123)"]


def test_a_running_turn_is_cancelled_by_its_client_message_id(daemon):
    evidence = _drive(daemon(), {"cancel": "running"}, text="LONG essay")

    assert evidence.ok, evidence.error
    assert evidence.target.types() == {"accepted", "row", "turn_started", "text_delta",
                                       "turn_error"}
    assert evidence.target.error_code() == "cancelled"


def test_a_waiting_cancel_names_the_turn_it_never_saw_start(daemon):
    spec = {"cancel": "waiting", "blocker": "BLOCK story"}
    evidence = _drive(daemon(), spec, text="quick question")

    assert evidence.ok, evidence.error
    # The cancelled message's own row was announced although it never ran.
    assert evidence.target.types() == {"accepted", "row", "turn_error"}
    assert evidence.target.error_code() == "cancelled"
    assert {"turn_started", "text_done"} <= evidence.blocker.types()


def test_a_picture_the_turn_sends_is_kept_with_its_request(daemon):
    evidence = _drive(daemon(), {}, text="PICTURE of a dog")

    assert evidence.ok, evidence.error
    assert evidence.target.media_rows() == 1
    assert evidence.target.reply() == "answer to e2e-mark-run1-abc123-msg"


# Companion protocol 7: a case's picture rides its message as a file the owner
# attached, handed over through the inbox the hello named, as the app does.
def test_a_cases_picture_is_handed_over_through_the_inbox_and_named_in_its_message(daemon):
    fake = daemon()
    picture = os.path.join(os.path.dirname(HERE), "suites", "fixtures", "red_square.png")

    evidence = companion.drive(fake.home, {}, "What colour?", "e2e-mark-run1-abc123",
                               timeout_s=5, attachments=[picture])

    assert evidence.ok, evidence.error
    [(aid, held)] = fake.attached.items()
    assert aid.startswith("eval-")
    assert held["mode"] == 0o600
    with open(picture, "rb") as fh:
        assert held["bytes"] == fh.read()
    assert held["ref"]["kind"] == "image" and held["ref"]["mime"] == "image/png"
    assert held["ref"]["filename"] == "red_square.png"
    assert os.listdir(fake.inbox) == []
    [user] = [e for e in evidence.target.events if e["type"] == "row"]
    assert user["media_refs"] == [held["ref"]]
    # The owner's own row is not a picture the turn sent.
    assert evidence.target.media_rows() == 0
    assert evidence.target.reply() == "answer to e2e-mark-run1-abc123-msg"


def test_a_refused_file_or_a_hello_with_no_inbox_leaves_the_attempt_ungradable(daemon):
    picture = os.path.join(os.path.dirname(HERE), "suites", "fixtures", "red_square.png")

    refused = companion.drive(daemon(refuse_attach=True).home, {}, "What colour?",
                              "e2e-mark-run1-abc123", timeout_s=5, attachments=[picture])
    assert not refused.ok
    assert "attach_file refused" in refused.error and "1 MB" in refused.error

    no_inbox = companion.drive(daemon(inbox=False).home, {}, "What colour?",
                               "e2e-mark-run1-abc123", timeout_s=5, attachments=[picture])
    assert not no_inbox.ok
    assert "offered no attachment inbox" in no_inbox.error


def test_a_picture_with_two_requests_open_belongs_to_neither(daemon):
    spec = {"cancel": "waiting", "blocker": "BLOCK story"}
    fake = daemon()
    conn_events = []
    original = fake._msg

    def msg_with_picture(event, send):
        original(event, send)
        if fake.waiting and not conn_events:
            conn_events.append(True)
            send(fake._media_row())

    fake._msg = msg_with_picture
    evidence = _drive(fake, spec, text="quick question")

    assert evidence.ok, evidence.error
    assert evidence.target.media_rows() == 0
    assert evidence.blocker.media_rows() == 0


def test_a_turn_that_writes_no_reply_ends_on_its_turn_done(daemon):
    evidence = _drive(daemon(), {}, text="SILENT please")

    assert evidence.ok, evidence.error
    assert "turn_done" in evidence.target.types()


def test_a_replys_blocks_are_kept_with_its_text_done(daemon):
    evidence = _drive(daemon(), {})

    assert evidence.target.block_types() == {"places"}
    assert evidence.target.blocks() == [{"type": "places", "places": []}]


# A case that names the block types it draws says them in its hello, at the first
# version that sends a type by name; one that names none says the driver's own.
def test_a_case_that_names_draws_says_them_in_a_version_8_hello(daemon):
    fake = daemon()

    named = _drive(fake, {"draws": ["choices", "email_drafts"]})
    none = _drive(fake, {"draws": []})
    plain = _drive(fake, {})

    assert named.ok and none.ok and plain.ok
    assert fake.hellos == [
        {"type": "client_hello", "protocol_version": 8, "draws": ["choices", "email_drafts"]},
        {"type": "client_hello", "protocol_version": 8, "draws": []},
        {"type": "client_hello", "protocol_version": 7}]


def test_a_stray_announcement_never_ends_a_watched_request(daemon):
    spec = {"cancel": "waiting", "blocker": "BLOCK story"}
    evidence = _drive(daemon(stray=True), spec, text="quick question")

    assert evidence.ok, evidence.error
    assert "text_done" not in evidence.target.types()
    assert evidence.target.error_code() == "cancelled"


def test_catch_up_reads_what_the_timeline_gained_with_no_client(daemon):
    fake = daemon(offline_row="fern-run1-1 there are 96 days left")
    evidence = _drive(fake, {"offline_wait_s": 1})

    evidence = companion.catch_up(fake.home, 1, evidence, timeout_s=5)

    assert evidence.ok, evidence.error
    assert evidence.offline_rows == ["fern-run1-1 there are 96 days left"]
    assert fake.connections == 2


def test_a_missing_socket_is_evidence_not_an_exception():
    home = tempfile.mkdtemp(prefix="cmp")
    try:
        evidence = companion.drive(home, {}, "hello", "e2e-mark-x", timeout_s=1)
    finally:
        shutil.rmtree(home, ignore_errors=True)
    assert not evidence.ok
    assert "cannot connect" in evidence.error


# --- the wire gates -----------------------------------------------------------

def _evidence(types, code=None, blocker=None, reads=None, rows=None, blocks=None,
              media=False):
    target = companion.TurnWire("m")
    target.events = [{"type": t, **({"code": code} if t == "turn_error" else {}),
                      **({"blocks": blocks} if t == "text_done" and blocks else {})}
                     for t in types]
    if media:
        target.events.append({"type": "row", "role": "assistant", "kind": "media",
                              "media_refs": [{"ref": "a" * 64}]})
    blocker_wire = None
    if blocker is not None:
        blocker_wire = companion.TurnWire("b")
        blocker_wire.events = [{"type": t} for t in blocker]
    return companion.Evidence(True, None, None, 0.0, target, blocker_wire, reads or {},
                              offline_rows=rows or [])


def test_wire_gates_pass_on_the_evidence_they_describe():
    evidence = _evidence(["accepted", "turn_error"], code="cancelled",
                         blocker=["turn_started", "text_done"],
                         reads={"search": True}, rows=["bread-run1-1 leaves"])
    wire = {"events_all": ["accepted", "turn_error"], "events_none": ["text_done"],
            "error_code": "cancelled", "blocker_events_all": ["text_done"],
            "reads_find_marker": True, "offline_row_matches": "(?i)BREAD-run1-1"}
    placed = _evidence(["text_done"], blocks=[{"type": "places", "places": []}])
    pictured = _evidence(["text_done"], media=True)

    assert all(g.passed for g in companion.wire_gates(placed, {"text_done_blocks": ["places"]}))
    media_gates = companion.wire_gates(pictured, {"media_row": True})
    assert [g.key for g in media_gates] == ["wire.media_row"]
    assert all(g.passed for g in media_gates)

    gates = companion.wire_gates(evidence, wire)

    assert [g.key for g in gates] == [f"wire.{key}" for key in wire]
    assert all(g.passed for g in gates), [g.detail for g in gates if not g.passed]


def test_wire_gates_fail_on_what_the_wire_did_not_say():
    evidence = _evidence(["accepted", "turn_started", "text_done"],
                         reads={"history_after": True, "search": False})
    wire = {"events_all": ["turn_error"], "events_none": ["text_done"],
            "error_code": "cancelled", "reads_find_marker": True,
            "offline_row_matches": "fern", "text_done_blocks": ["places"],
            "media_row": True}

    gates = {g.key: g for g in companion.wire_gates(evidence, wire)}

    assert not any(g.passed for g in gates.values())
    assert "wire.media_row" in gates
    assert "missed=['search']" in gates["wire.reads_find_marker"].detail


# --- the suite keys -----------------------------------------------------------

def _load(tmp_path, cases):
    doc = {"suite": "spec_companion", "title": "Spec", "risk": "isolated_mutation",
           "scenarios": [{"id": "scn", "title": "Scenario", "cases": cases}]}
    with open(os.path.join(str(tmp_path), "spec.yaml"), "w", encoding="utf-8") as fh:
        yaml.safe_dump(doc, fh)
    return suites.load_all(str(tmp_path))


def _problems(tmp_path, cases):
    with pytest.raises(suites.SuiteError) as exc:
        _load(tmp_path, cases)
    return exc.value.problems


def _case(cid, **extra):
    return {"id": cid, "query": "hello", "drive": "companion",
            "expect": {"wire": {"events_all": ["text_done"]}}, **extra}


def test_a_companion_case_loads_unattended_with_its_spec(tmp_path):
    cases = [_case("a", companion={"reads": ["search"]},
                   expect={"status": "ok", "wire": {"reads_find_marker": True}}),
             _case("b")]

    case = _load(tmp_path, cases)[0].scenarios[0].cases[0]

    assert case.drive == "companion"
    assert not case.needs_operator
    assert case.companion == {"reads": ["search"]}
    assert case.expect["wire"] == {"reads_find_marker": True}


def test_a_companion_case_that_draws_a_named_block_may_expect_it(tmp_path):
    cases = [_case("a", companion={"draws": ["choices"]},
                   expect={"wire": {"text_done_blocks": ["choices", "places"]}}),
             _case("b", companion={"draws": []}, expect={"wire": {"text_done_blocks": ["places"]}})]

    first, second = _load(tmp_path, cases)[0].scenarios[0].cases

    assert first.companion == {"draws": ["choices"]}
    assert second.companion == {"draws": []}


def test_companion_keys_are_refused_off_the_companion_drive(tmp_path):
    cases = [{"id": "a", "query": "hello", "companion": {"reads": ["search"]},
              "expect": {"wire": {"events_all": ["text_done"]}}}, _case("b")]

    problems = _problems(tmp_path, cases)

    assert any("`companion` needs `drive: companion`" in p for p in problems)
    assert any("expect `wire` needs `drive: companion`" in p for p in problems)


def test_a_companion_case_needs_its_wire_and_one_turn(tmp_path):
    cases = [{"id": "a", "drive": "companion", "turns": [{"query": "one"}, {"query": "two"}]},
             _case("b")]

    problems = _problems(tmp_path, cases)

    assert any("supports only single-turn" in p for p in problems)
    assert any("needs an expect `wire` map" in p for p in problems)


def test_a_cancelled_message_is_graded_on_the_wire_alone(tmp_path):
    cases = [_case("a", companion={"cancel": "running"}, rubric="Judge the reply.",
                   expect={"status": "ok", "wire": {"error_code": "cancelled"}}),
             _case("b")]

    problems = _problems(tmp_path, cases)

    assert any("graded on the wire alone; drop ['status']" in p for p in problems)
    assert any("no reply to judge" in p for p in problems)


@pytest.mark.parametrize("spec, fragment", [
    ({"cancel": "later"}, "`companion.cancel` must be one of"),
    ({"cancel": "waiting"}, "needs a `blocker` message"),
    ({"blocker": "x"}, "only goes with `cancel: waiting`"),
    ({"reads": ["history_sideways"]}, "`companion.reads` must be a list"),
    ({"offline_wait_s": 0}, "`companion.offline_wait_s` must be an integer"),
    ({"cancel": "running", "reads": ["search"]}, "go without `cancel`"),
    ({"surprise": 1}, "unknown `companion` key `surprise`"),
    ({"draws": "choices"}, "`companion.draws` must be a list"),
    ({"draws": ["Choices"]}, "`companion.draws` must be a list"),
    ({"draws": ["choices", "choices"]}, "distinct"),
    ({"draws": [f"t{i}" for i in range(33)]}, "at most 32"),
    ({"draws": ["email_drafts"], "offline_wait_s": 1}, "`companion.draws` goes without"),
])
def test_a_malformed_companion_spec_is_named(tmp_path, spec, fragment):
    assert any(fragment in p for p in _problems(tmp_path, [_case("a", companion=spec),
                                                            _case("b")]))


@pytest.mark.parametrize("wire, fragment", [
    ({"events_all": ["text_finished"]}, "`wire.events_all` must be a non-empty list"),
    ({"reads_find_marker": True}, "needs `companion.reads`"),
    ({"offline_row_matches": "fern"}, "needs `companion.offline_wait_s`"),
    ({"offline_row_matches": "("}, "not a valid regex"),
    ({"blocker_events_all": ["text_done"]}, "needs `companion.cancel: waiting`"),
    ({"text_done_blocks": []}, "`wire.text_done_blocks` must be a non-empty list"),
    ({"media_row": False}, "`wire.media_row` must be true"),
    ({"text_done_blocks": ["choices"]}, "which `companion.draws` does not name"),
    ({"latency": 1}, "unknown `wire` key `latency`"),
])
def test_a_malformed_wire_map_is_named(tmp_path, wire, fragment):
    cases = [_case("a", expect={"wire": wire}), _case("b")]
    assert any(fragment in p for p in _problems(tmp_path, cases))


def test_a_companion_case_may_attach_a_fixture(tmp_path):
    fixtures = tmp_path / "fixtures"
    fixtures.mkdir()
    (fixtures / "pic.png").write_bytes(b"png")
    cases = [_case("a", image="fixtures/pic.png"), _case("b")]

    case = _load(tmp_path, cases)[0].scenarios[0].cases[0]

    assert case.images == [os.path.realpath(str(fixtures / "pic.png"))]


def test_the_shipped_companion_suite_loads():
    suites_dir = os.path.join(os.path.dirname(HERE), "suites")
    loaded = [s for s in suites.load_all(suites_dir) if s.name == "companion"]
    assert loaded and all(scn.risk == "isolated_mutation" for scn in loaded[0].scenarios)
    assert all(case.drive == "companion"
               for scn in loaded[0].scenarios for case in scn.cases)


# --- the runner ---------------------------------------------------------------

def test_the_runner_plans_companion_cases_without_an_operator(tmp_path):
    loaded = _load(tmp_path, [_case("a"), _case("b")])
    chosen = [(loaded[0], loaded[0].scenarios)]

    _scenarios, jobs, turns, _judge = run_eval.plan_counts(chosen, False, operator=False)

    assert (jobs, turns) == (2, 2)


def test_a_cancelled_case_is_graded_from_the_wire_without_opik(tmp_path, monkeypatch):
    loaded = _load(tmp_path, [
        _case("a", companion={"cancel": "running"},
              expect={"wire": {"events_all": ["turn_error"], "error_code": "cancelled"}}),
        _case("b")])
    suite, scenario = loaded[0], loaded[0].scenarios[0]
    evidence = _evidence(["accepted", "turn_started", "turn_error"], code="cancelled")
    monkeypatch.setattr(companion, "drive", lambda *args, **kwargs: evidence)
    cfg = SimpleNamespace(daemon=SimpleNamespace(fermix_home="/nowhere",
                                                 default_timeout_ms=1000))

    class NoOpik:
        def __getattr__(self, name):
            raise AssertionError(f"a cancelled case must not read Opik ({name})")

    result = run_eval.run_companion_case(cfg, NoOpik(), suite, scenario, scenario.cases[0],
                                         "run1", 1, judge_on=False)

    assert result["outcome"] == "pass"
    assert [g["key"] for g in result["turns"][0]["gates"]] == ["wire.events_all",
                                                              "wire.error_code"]


class FakeOpik:
    """Every marker's trace is at hand, its output the reply as the engine stored it."""

    def __init__(self, stored):
        self.stored, self.asked = stored, []

    def poll_for_marker(self, prefix, marker, after, seen, timeout_s, interval_s):
        self.asked.append(prefix)
        return {"id": f"trace-{marker}"}

    def trace_url(self, trace_id):
        return f"http://store/traces/{trace_id}"

    def await_complete(self, found):
        trace = {"id": found["id"], "output": {"text": self.stored},
                 "_eval_trace_complete": True, "total_estimated_cost": 0.01,
                 "usage": {"total_tokens": 10}, "metadata": {"iterations": 1},
                 "start_time": "2026-12-06T10:00:00Z"}
        return trace, [{"type": "llm", "metadata": {"status": "ok"}, "model": "m"}]


DRAFTS = {"type": "email_drafts", "drafts": [{"draft_id": "dr_1", "to": ["anna@example.com"]}]}
STORED = "Drafted. Send it?\n\nEmail draft from Gmail, not sent\n\n- To: anna@example.com"


def _sent(text, blocks):
    """A completed turn's evidence: the text and blocks its `text_done` carried."""
    target = companion.TurnWire("m")
    target.events = [{"type": "accepted"}, {"type": "turn_started"},
                     {"type": "text_done", "text": text, "blocks": blocks, "server_seq": 4}]
    return companion.Evidence(True, None, run_eval.now_utc(), 1200.0, target)


# A case that names what it draws is graded on the text the app was sent, as the
# phone's is: a session that draws `email_drafts` is sent the reply's sentence
# alone, where the trace holds the stored text with each draft's words; and the
# judge reads the blocks sent under it.
def test_a_case_that_names_draws_is_graded_on_what_the_app_was_sent(tmp_path, monkeypatch):
    expect = {"reply_not_matches": "Email draft", "reply_matches": "Send it",
              "wire": {"text_done_blocks": ["email_drafts"]}}
    loaded = _load(tmp_path, [_case("a", companion={"draws": ["email_drafts"]}, expect=expect,
                                    rubric="1. It asks whether to send."),
                              _case("b", expect={**expect,
                                                 "wire": {"events_all": ["text_done"]}})])
    suite, scenario = loaded[0], loaded[0].scenarios[0]
    monkeypatch.setattr(companion, "drive",
                        lambda *a, **k: _sent("Drafted. Send it?", [DRAFTS]))
    seen = {}

    def judge_case(cfg, query, reply, rubric, **kwargs):
        seen["reply"] = reply
        return SimpleNamespace(evaluated=True, passed=True, score=1.0, rationale="", error=None,
                               backend="fake", called=True, provider="p", model="m",
                               reasoning_effort=None, finish_reason="stop", input_tokens=1,
                               output_tokens=1, total_tokens=2, requirements=None)
    monkeypatch.setattr(run_eval.judge, "judge_case", judge_case)
    home = tmp_path / "x-eval"
    home.mkdir()
    (home / "config.toml").write_text("")
    cfg = SimpleNamespace(
        daemon=SimpleNamespace(fermix_home=str(home), default_timeout_ms=60_000),
        traces=SimpleNamespace(poll_timeout_s=1, poll_interval_s=1, ui_base="http://opik"),
        budgets=SimpleNamespace(max_cost_usd=1.0, max_duration_ms=600_000),
        rubric_failures="fail")

    drawn = run_eval.run_companion_case(cfg, FakeOpik(STORED), suite, scenario,
                                        scenario.cases[0], "run1", 1, judge_on=True)
    plain = run_eval.run_companion_case(cfg, FakeOpik(STORED), suite, scenario,
                                        scenario.cases[1], "run1", 1, judge_on=False)

    assert drawn["outcome"] == "pass", drawn["turns"][0]["gates"]
    assert drawn["turns"][0]["reply"] == "Drafted. Send it?"
    assert json.dumps(DRAFTS, ensure_ascii=False, sort_keys=True) in seen["reply"]
    assert seen["reply"].startswith("Drafted. Send it?\n\n[Sent to the app")
    gates = {g["key"]: g["passed"] for g in plain["turns"][0]["gates"]}
    assert gates["reply_not_matches"] is False
    assert plain["turns"][0]["reply"] == STORED

    # A case that names nothing records the trace's reply, as it always has,
    # even where the trace recorded none and the wire carried text.
    unrecorded = run_eval.run_companion_case(cfg, FakeOpik(""), suite, scenario,
                                             scenario.cases[1], "run1", 1, judge_on=False)
    assert unrecorded["turns"][0]["reply"] == ""


def test_an_unreachable_socket_is_incomplete_not_failed(tmp_path, monkeypatch):
    loaded = _load(tmp_path, [_case("a"), _case("b")])
    suite, scenario = loaded[0], loaded[0].scenarios[0]
    lost = companion.Evidence(False, "cannot connect to /x: refused", None, 0.0,
                              companion.TurnWire("m"))
    monkeypatch.setattr(companion, "drive", lambda *args, **kwargs: lost)
    cfg = SimpleNamespace(daemon=SimpleNamespace(fermix_home="/x", default_timeout_ms=1000))

    result = run_eval.run_companion_case(cfg, None, suite, scenario, scenario.cases[0],
                                         "run1", 1, judge_on=False)

    assert result["outcome"] == "incomplete"
    assert "cannot connect" in result["turns"][0]["drive_error"]


if __name__ == "__main__":
    # No third-party pytest plugins: the anthropic SDK imports anyio first, and its
    # autoloaded plugin would only warn that it could not be rewritten.
    sys.exit(pytest.main([__file__, "-q", "--disable-plugin-autoload"]))
