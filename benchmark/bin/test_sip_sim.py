#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pytest>=8.4"]
# ///
"""Specs for the simulated phone helper (bin/fermix-sip-sim): that it starts
where the engine starts its helper (no arguments, an empty environment, no
PATH), and that it is a faithful peer of the helper protocol
(apps/fermix_core/priv/sip_helper/PROTOCOL.md), every event it writes held to
the shape of the engine's own fixture of that event and every op fixture the
engine's codec writes accepted, its order, its 20 ms clock, its keys, its
hang-ups, its exit codes and its refusals. The test plays the engine on the
helper's stdin and stdout and the carrier on a loopback listener; nothing
leaves 127.0.0.1. Run: `uv run bin/test_sip_sim.py`."""
from __future__ import annotations

import json
import os
import queue
import re
import signal
import socket
import subprocess
import sys
import threading

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
SIM = os.path.join(HERE, "fermix-sip-sim")
REPO = os.path.dirname(os.path.dirname(HERE))
FIXTURES = os.path.join(REPO, "apps", "fermix_core", "priv", "sip_helper", "fixtures")
ARRIVAL_S = 10
SILENCE = json.load(open(os.path.join(FIXTURES, "audio_heard.json")))["pcmu"]


def fixture(name: str) -> dict:
    with open(os.path.join(FIXTURES, name + ".json"), encoding="utf-8") as fh:
        return json.load(fh)


def _shape(value):
    if isinstance(value, dict):
        return {key: _shape(item) for key, item in value.items()}
    if isinstance(value, bool):
        return "bool"
    if isinstance(value, int):
        return "int"
    return "null" if value is None else type(value).__name__


# Each event the helper may write, by its fixtures: the shape it must have
# (a `failed` whose carrier gave no status carries `null` there).
EVENT_FIXTURES = {
    "hello": ["hello"], "trying": ["trying"], "ringing": ["ringing"],
    "answered": ["answered"], "audio": ["audio_heard"], "key_sent": ["key_sent"],
    "key_failed": ["key_failed"], "no_media": ["no_media"],
    "failed": ["failed_rejected", "failed_media_not_agreed", "failed_unreachable"],
    "ended": ["ended_local", "ended_remote"], "log": ["log"], "error": ["error"],
}
CALL_ID = re.compile(r"\A[\x21-\x7E]{1,255}\Z")


def held_to_its_fixture(event: dict) -> None:
    """The event has the shape of one of its kind's fixtures, and the values the
    protocol bounds."""
    shapes = [_shape(fixture(name)) for name in EVENT_FIXTURES[event["event"]]]
    assert _shape(event) in shapes, event
    if event["event"] == "trying":
        assert CALL_ID.match(event["call_id"])
    if event["event"] == "audio":
        assert re.fullmatch(r"[A-Za-z0-9+/]{213}[AQgw]==", event["pcmu"])
    if event["event"] == "failed":
        assert event["sent"] == (event["reason"] != "unreachable")
        assert (event["status"] is None) == (event["reason"] != "rejected")
    if event["event"] in ("failed", "log", "error"):
        text = event.get("detail", event.get("message"))
        assert len(text.encode("utf-8")) <= 512


class Helper:
    """The engine's side: the helper spawned as PhoneLeg spawns it, its events
    read in order on a thread, each checked against its fixture."""

    def __init__(self, args=()):
        self.proc = subprocess.Popen([SIM, *args], env={}, stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        self.events: queue.Queue = queue.Queue()
        self.seen: list[dict] = []
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self) -> None:
        for raw in self.proc.stdout:
            assert raw.endswith(b"\n")
            self.events.put(json.loads(raw))
        self.events.put(None)

    def send(self, op) -> None:
        """One line: an op as the engine's codec writes it, or the bytes given."""
        line = op if isinstance(op, bytes) else json.dumps(op, separators=(",", ":")).encode()
        self.proc.stdin.write(line + b"\n")
        self.proc.stdin.flush()

    def next(self, skip_audio: bool = True) -> dict | None:
        for _event in range(10_000):
            event = self.events.get(timeout=ARRIVAL_S)
            if event is not None:
                held_to_its_fixture(event)
                self.seen.append(event)
            if event is None or not (skip_audio and event["event"] == "audio"):
                return event
        raise AssertionError("no event but audio within the bound")

    def until(self, name: str) -> dict:
        for _event in range(10_000):
            event = self.next()
            assert event is not None, f"the helper ended before {name}"
            if event["event"] == name:
                return event
        raise AssertionError(f"no {name}")

    def last(self) -> dict:
        """The helper's last event, then its end: nothing follows it."""
        final = self.next()
        assert self.next() is None, "an event followed the last one"
        return final

    def close_stdin(self) -> None:
        self.proc.stdin.close()

    def exit_code(self) -> int:
        return self.proc.wait(timeout=ARRIVAL_S)


class Carrier:
    """The simulated helper's carrier, on loopback: takes one connection, its
    upgrade, and its call request, then says what the test tells it."""

    def __init__(self):
        self.listener = socket.socket()
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(1)
        self.listener.settimeout(ARRIVAL_S)
        self.port = self.listener.getsockname()[1]
        self.conn = None
        self.reader = None

    def accept(self) -> dict:
        self.conn, _addr = self.listener.accept()
        self.conn.settimeout(ARRIVAL_S)
        self.reader = self.conn.makefile("rb")
        request = self.reader.readline()
        assert request == b"GET /v1/sim/carrier HTTP/1.1\r\n"
        headers = [self.reader.readline() for _line in range(4)]
        assert b"Upgrade: fermix-sim-carrier\r\n" in headers and headers[-1] == b"\r\n"
        self.conn.sendall(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: fermix-sim-carrier\r\n"
                          b"Connection: Upgrade\r\n\r\n")
        return self.heard()

    def say(self, **message) -> None:
        self.conn.sendall((json.dumps(message) + "\n").encode())

    def heard(self) -> dict | None:
        line = self.reader.readline()
        return json.loads(line) if line else None

    def drop(self) -> None:
        self.conn.shutdown(socket.SHUT_RDWR)
        self.conn.close()

    def close(self) -> None:
        for sock in (self.conn, self.listener):
            if sock is not None:
                sock.close()


def dial(port: int, **changes) -> dict:
    """The engine's stand-in dial fixture, to the test's carrier."""
    op = fixture("dial_stand_in")
    op["server"]["port"] = port
    op.update(changes)
    return op


@pytest.fixture()
def carrier():
    served = Carrier()
    yield served
    served.close()


def _answered(carrier) -> Helper:
    helper = Helper()
    assert helper.next() == fixture("hello") | {"helper_version": "0.0.0-sim"}
    helper.send(dial(carrier.port))
    assert carrier.accept()["op"] == "dial"
    carrier.say(carrier="trying")
    helper.until("trying")
    carrier.say(carrier="answered")
    helper.until("answered")
    return helper


# --- the world it starts in -----------------------------------------------------

def test_it_starts_with_no_path_and_an_empty_environment_as_the_engine_starts_it():
    """The engine spawns its helper with no arguments and every variable unset,
    PATH included (`PhoneLeg`): `env -i` is that world."""
    version = subprocess.run(["/usr/bin/env", "-i", SIM, "--version"], capture_output=True,
                             timeout=ARRIVAL_S)
    assert version.returncode == 0 and version.stdout == b"fermix-sip 0.0.0-sim\n"
    other = subprocess.run(["/usr/bin/env", "-i", SIM, "--verbose"], capture_output=True,
                           timeout=ARRIVAL_S)
    assert other.returncode == 2 and other.stdout == b""
    # Its stdin at its end before any dial: hello, then exit 0 with no other event.
    quiet = subprocess.run(["/usr/bin/env", "-i", SIM], input=b"", capture_output=True,
                           timeout=ARRIVAL_S)
    assert quiet.returncode == 0
    [hello] = [json.loads(line) for line in quiet.stdout.splitlines()]
    assert _shape(hello) == _shape(fixture("hello")) and hello["protocol_version"] == 1


def test_it_is_the_system_interpreters_script_with_the_standard_library_only():
    source = open(SIM, encoding="utf-8").read()
    assert source.startswith("#!/usr/bin/python3\n") and os.access(SIM, os.X_OK)
    imports = set(re.findall(r"^import (\w+)|^from (\w+)", source, re.M))
    names = {name for pair in imports for name in pair if name}
    assert names <= {"__future__", "base64", "collections", "json", "os", "re", "secrets",
                     "select", "signal", "socket", "sys", "threading", "time"}, names


# --- a call, in the protocol's order --------------------------------------------

def test_a_whole_call_writes_each_event_as_its_fixture_in_the_protocols_order(carrier):
    helper = Helper()
    try:
        assert helper.next()["event"] == "hello"
        helper.send(dial(carrier.port))
        relayed = carrier.accept()
        stand_in = fixture("dial_stand_in")
        assert relayed == {"op": "dial", **{key: stand_in[key] for key in (
            "destination", "caller_number", "username", "password")}}
        # Nothing is said before the carrier has taken the request.
        carrier.say(carrier="trying")
        trying = helper.next()
        assert trying["event"] == "trying"
        carrier.say(carrier="ringing")
        assert helper.next() == fixture("ringing")
        carrier.say(carrier="answered")
        assert helper.next(skip_audio=False) == fixture("answered")
        # From the answer, the line's 20 ms frames, each the line's silence.
        frames = [helper.next(skip_audio=False) for _tick in range(5)]
        assert frames == [fixture("audio_heard")] * 5
        helper.send(fixture("audio_play"))
        helper.send(fixture("clear"))
        helper.send(fixture("key"))
        assert carrier.heard() == {"op": "key", "key": "5"}
        assert helper.until("key_sent") == fixture("key_sent")
        carrier.say(carrier="bye")
        ended = helper.until("ended")
        assert ended["by"] == "remote" and ended["acknowledged"] is True
        assert ended["duration_ms"] > 0
        assert helper.next() is None and helper.exit_code() == 0
    finally:
        helper.proc.kill()
    names = [event["event"] for event in helper.seen]
    assert names.count("trying") == names.count("ringing") == names.count("answered") == 1
    assert names.index("answered") < names.index("audio")


def test_every_op_the_engines_codec_writes_is_taken(carrier):
    """The engine's op fixtures, as its codec writes them: a dial to the real
    carrier (refused without a word sent), a stand-in's dial, a frame, a clear, a
    key and a hang-up."""
    helper = Helper()
    try:
        helper.next()
        helper.send(fixture("dial"))
        failed = helper.last()
        assert failed["event"] == "failed" and failed["reason"] == "unreachable"
        assert failed["sent"] is False and helper.exit_code() == 0
    finally:
        helper.proc.kill()
    helper = _answered(carrier)
    try:
        for name in ("audio_play", "clear", "key"):
            helper.send(fixture(name))
        helper.until("key_sent")
        helper.send(fixture("hangup"))
        assert carrier.heard() == {"op": "key", "key": "5"}
        assert carrier.heard() == {"op": "hangup"}
        carrier.say(carrier="ok")
        assert helper.until("ended") == fixture("ended_local") | {"duration_ms":
                                                                   helper.seen[-1]["duration_ms"]}
        assert helper.next() is None and helper.exit_code() == 0
    finally:
        helper.proc.kill()


def test_a_call_withdrawn_before_its_answer_lasted_no_time(carrier):
    helper = Helper()
    try:
        helper.next()
        helper.send(dial(carrier.port))
        carrier.accept()
        carrier.say(carrier="trying")
        helper.until("trying")
        carrier.say(carrier="ringing")
        helper.until("ringing")
        helper.send(fixture("hangup"))
        assert carrier.heard() == {"op": "hangup"}
        carrier.say(carrier="ok")
        assert helper.last() == fixture("ended_local")
        assert helper.exit_code() == 0
    finally:
        helper.proc.kill()


def test_an_answer_that_crosses_the_hang_up_ends_the_call_at_once_with_no_answered(carrier):
    helper = Helper()
    try:
        helper.next()
        helper.send(dial(carrier.port))
        carrier.accept()
        carrier.say(carrier="trying")
        helper.until("trying")
        helper.send(fixture("hangup"))
        assert carrier.heard() == {"op": "hangup"}
        carrier.say(carrier="answered")
        assert helper.last() == fixture("ended_local")
    finally:
        helper.proc.kill()
    assert "answered" not in [event["event"] for event in helper.seen]


def test_the_carriers_refusal_is_failed_in_its_status_and_words(carrier):
    helper = Helper()
    try:
        helper.next()
        helper.send(dial(carrier.port))
        carrier.accept()
        carrier.say(carrier="trying")
        rejected = fixture("failed_rejected")
        carrier.say(carrier="rejected", status=rejected["status"], detail=rejected["detail"])
        helper.until("trying")
        assert helper.last() == rejected
        assert helper.exit_code() == 0
    finally:
        helper.proc.kill()


def test_a_connection_lost_after_the_request_left_and_after_the_answer(carrier):
    helper = Helper()
    try:
        helper.next()
        helper.send(dial(carrier.port))
        carrier.accept()
        carrier.say(carrier="trying")
        helper.until("trying")
        carrier.drop()
        failed = helper.last()
        assert failed["reason"] == "connection_lost" and failed["sent"] is True
        assert failed["status"] is None
    finally:
        helper.proc.kill()
    second = Carrier()
    helper = _answered(second)
    try:
        second.drop()
        ended = helper.until("ended")
        assert ended["by"] == "connection_lost" and ended["acknowledged"] is False
    finally:
        helper.proc.kill()
        second.close()


def test_the_end_of_stdin_and_a_termination_signal_hang_up_the_call(carrier):
    helper = _answered(carrier)
    try:
        helper.close_stdin()
        assert carrier.heard() == {"op": "stdin_closed"}
        carrier.say(carrier="ok")
        ended = helper.until("ended")
        assert ended["by"] == "local" and ended["acknowledged"] is True
        assert helper.exit_code() == 0
    finally:
        helper.proc.kill()
    second = Carrier()
    helper = _answered(second)
    try:
        helper.proc.send_signal(signal.SIGTERM)
        assert second.heard() == {"op": "stdin_closed"}
        second.say(carrier="ok")
        assert helper.until("ended")["by"] == "local"
        assert helper.exit_code() == 0
    finally:
        helper.proc.kill()
        second.close()


def test_a_hang_up_the_carrier_never_answers_is_an_unacknowledged_end(carrier):
    helper = _answered(carrier)
    try:
        helper.send(fixture("hangup"))
        assert carrier.heard() == {"op": "hangup"}
        ended = helper.until("ended")
        assert ended["by"] == "local" and ended["acknowledged"] is False
    finally:
        helper.proc.kill()


def test_its_own_bound_on_the_call_hangs_up_as_its_limit(carrier):
    helper = Helper()
    try:
        helper.next()
        helper.send(dial(carrier.port, max_call_ms=300))
        carrier.accept()
        carrier.say(carrier="trying")
        carrier.say(carrier="answered")
        assert carrier.heard() == {"op": "limit"}
        carrier.say(carrier="ok")
        ended = helper.until("ended")
        assert ended["by"] == "limit" and ended["acknowledged"] is True
    finally:
        helper.proc.kill()


def test_keys_queued_when_the_call_ends_fail_as_call_ended(carrier):
    helper = _answered(carrier)
    try:
        for index in range(1, 4):
            helper.send({"op": "key", "id": f"k{index}", "key": str(index)})
        helper.send(fixture("hangup"))
        failures = []
        for _event in range(3):
            event = helper.next()
            if event["event"] == "key_failed":
                failures.append(event)
        assert failures and all(event["reason"] == "call_ended" for event in failures)
        helper.send({"op": "key", "id": "k9", "key": "9"})
        assert helper.until("key_failed") == {"event": "key_failed", "id": "k9",
                                              "reason": "call_ended"}
    finally:
        helper.proc.kill()


def test_a_full_play_queue_gives_its_oldest_frame_way_and_says_so_once(carrier):
    helper = _answered(carrier)
    try:
        for _frame in range(250):
            helper.send(fixture("audio_play"))
        log = helper.until("log")
        assert log["level"] == "warn"
        helper.send(fixture("hangup"))
        carrier.say(carrier="ok")
        helper.until("ended")
    finally:
        helper.proc.kill()
    assert [event["event"] for event in helper.seen].count("log") == 1


# --- what it refuses --------------------------------------------------------------

@pytest.mark.parametrize("line, problem", [
    (b'{"op":"answer"}', "an unknown op"),
    (b'{"op":"hangup","now":true}', "unknown field"),
    (b'{"op":"key","id":"k1"}', "without key"),
    (b'{"op":"hangup","op":"hangup"}', "a repeated field"),
    (b'["hangup"]', "not a JSON object"),
    (b"not json", "not JSON"),
    (b'{"op":"\xff"}', "not UTF-8"),
    (b'{"op":"clear"}', "before dial"),
    (b'{"op":"hangup"}', "hangup before dial"),
])
def test_a_line_the_protocol_refuses_before_any_dial_is_a_bad_request(line, problem):
    helper = Helper()
    try:
        helper.next()
        helper.send(line)
        error = helper.last()
        assert error["event"] == "error" and error["code"] == "bad_request"
        assert problem in error["message"]
        assert helper.exit_code() == 1
    finally:
        helper.proc.kill()


@pytest.mark.parametrize("change", [
    {"max_call_ms": 0}, {"max_call_ms": 1.5}, {"max_call_ms": "60000"},
    {"destination": "2125550100"}, {"username": "two\nlines"}, {"password": ""},
    {"server": {"host": "127.0.0.1", "port": True}}, {"stun": {"host": "x"}},
])
def test_a_dial_with_a_value_outside_the_protocol_is_a_bad_request(carrier, change):
    helper = Helper()
    try:
        helper.next()
        helper.send(dial(carrier.port, **change))
        error = helper.last()
        assert error["code"] == "bad_request" and helper.exit_code() == 1
    finally:
        helper.proc.kill()


def test_audio_or_a_key_before_the_answer_and_a_second_dial_are_bad_requests(carrier):
    for op in (fixture("audio_play"), fixture("key"), None):
        listener = Carrier()
        helper = Helper()
        try:
            helper.next()
            helper.send(dial(listener.port))
            listener.accept()
            listener.say(carrier="trying")
            helper.until("trying")
            helper.send(op or dial(listener.port))
            error = helper.until("error")
            assert error["code"] == "bad_request"
            # It ends its call first: the carrier hears the hang-up.
            assert listener.heard() == {"op": "hangup"}
            assert helper.exit_code() == 1
        finally:
            helper.proc.kill()
            listener.close()


def test_a_line_past_its_bound_or_a_last_line_with_no_break_is_a_bad_request():
    helper = Helper()
    try:
        helper.next()
        helper.send(b'{"op":"' + b"x" * 70_000 + b'"}')
        assert helper.last()["code"] == "bad_request"
    finally:
        helper.proc.kill()
    helper = Helper()
    try:
        helper.next()
        helper.proc.stdin.write(b'{"op":"hangup"}')
        helper.close_stdin()
        assert "line break" in helper.last()["message"]
        assert helper.exit_code() == 1
    finally:
        helper.proc.kill()


def test_it_reaches_no_carrier_but_a_loopback_one_and_asks_no_stun_server(carrier):
    """A dial naming the real carrier, or any address-discovery server, is a
    request that never left: no connection is opened."""
    for op in (fixture("dial"), dial(carrier.port, stun={"host": "stun.telnyx.com",
                                                          "port": 3478})):
        helper = Helper()
        try:
            helper.next()
            helper.send(op)
            failed = helper.last()
            assert (failed["sent"], failed["reason"]) == (False, "unreachable")
        finally:
            helper.proc.kill()
    carrier.listener.settimeout(0.2)
    with pytest.raises(socket.timeout):
        carrier.listener.accept()


if __name__ == "__main__":
    sys.exit(pytest.main([__file__, "-q", "--disable-plugin-autoload"]))
