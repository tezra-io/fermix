#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pytest>=8.4", "pyyaml>=6,<7", "certifi", "anthropic>=1.13,<2"]
# ///
"""Specs for the simulated Grok call (evallib/grok_sim.py) and what the runner
does with it: every event it sends built from its exemplar in the xAI wire
fixture the engine's contract test reads, and every client event a call's
bridge sends taken as that fixture shows it; what it checks of the session the
engine configures and records of a call; a call's two ends bound to one script
at the dial; each bundled script's Grok run driven end to end over loopback,
with no engine: a small test bridge plays the engine's side, the voice's
socket and the real simulated phone helper (bin/fermix-sip-sim, spawned as the
engine spawns its helper), and the suite's floors for that call are read off
the record; the `phone_calls` requirement on a Grok home, the engine-qualified
clauses, and the suite's dry run for both engines. Every server binds
127.0.0.1 inside the tests; no daemon, no Opik, no spend.
Run: `uv run bin/test_grok_sim.py`."""
from __future__ import annotations

import base64
import concurrent.futures
import json
import os
import queue
import re
import secrets
import socket
import struct
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import run_eval  # noqa: E402
import seed_capability_home as seed  # noqa: E402
from evallib import fixture_server as fx  # noqa: E402
from evallib import grok_sim as gs  # noqa: E402
from evallib import phone_sim as ps  # noqa: E402
from evallib import suites  # noqa: E402

PAGES_DIR = os.path.join(os.path.dirname(HERE), "suites", "fixtures", "browser")
SUITES_DIR = os.path.join(os.path.dirname(HERE), "suites")
SIP_SIM = os.path.join(HERE, "fermix-sip-sim")
ENGINE = gs.ENGINE
ARRIVAL_S = 10
with open(gs.WIRE_FIXTURE, encoding="utf-8") as _fh:
    WIRE = json.load(_fh)
CLIENT = WIRE["client_events"]
BRIEF = "Call brief. Objective: \"Ask whether a table for two is free at seven.\""
# The reasons the engine ends a call on, as the session's `end_call` tool names them.
FINISH_REASONS = next(tool for tool in WIRE["session"]["event"]["session"]["tools"]
                      if tool["name"] == "end_call")["parameters"]["properties"]["reason"]["enum"]
# What the test's engine side answers an `end_call` with when the call goes on
# (the engine's own words are `Prompt`'s; the simulator reads none of them).
GOES_ON = "The call goes on: the person is still speaking."
REFUSED_REASON = "end_call takes one of its four reasons."
OPENING = "Greet the person on the line in the brief's opening language (en)."
REPLY = "Thank you, that is all I needed."


def _shape(value):
    if isinstance(value, dict):
        return {key: _shape(item) for key, item in value.items()}
    if isinstance(value, list):
        return [_shape(item) for item in value[:1]]
    if isinstance(value, bool):
        return "bool"
    if isinstance(value, (int, float)):
        return "number"
    return "null" if value is None else type(value).__name__


# The fields a sent event may carry other than as its exemplar shows them: a
# response's metadata is null for the voice's own response and an object for one
# Fermix asked for.
_OPTIONAL = {("response.created", "response.metadata"), ("response.done", "response.metadata")}


def held_to_its_exemplar(event: dict) -> None:
    name = event["type"]
    if name == "response.function_call_arguments.done":
        name = f"{name} {event['name']}"
    exemplar = json.loads(json.dumps(WIRE["server_events"][name]["event"]))
    for kind, path in _OPTIONAL:
        if kind == name:
            _drop(exemplar, path)
            event = _dropped(event, path)
    assert _shape(event) == _shape(exemplar), name


def _drop(event, path):
    *parents, leaf = path.split(".")
    for part in parents:
        event = event[part]
    event.pop(leaf, None)


def _dropped(event, path):
    copy = json.loads(json.dumps(event))
    _drop(copy, path)
    return copy


# --- the engine's two connections, played by the test ------------------------------

class VoiceClient:
    """The engine's voice socket, in stdlib: an RFC 6455 client that masks what
    it sends, every server event read on a thread and checked against its
    exemplar."""

    def __init__(self, port: int, model: str = gs.MODEL, key: str | None = None):
        self.sock = socket.create_connection(("127.0.0.1", port), timeout=ARRIVAL_S)
        nonce = base64.b64encode(secrets.token_bytes(16)).decode()
        bearer = key or ps.SEEDED["xai_api_key"]
        self.sock.sendall((f"GET {gs.REALTIME_PATH}?model={model} HTTP/1.1\r\n"
                           f"Host: 127.0.0.1:{port}\r\nUpgrade: websocket\r\n"
                           "Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\n"
                           f"Sec-WebSocket-Key: {nonce}\r\nAuthorization: Bearer {bearer}\r\n\r\n")
                          .encode())
        head = b""
        while b"\r\n\r\n" not in head:
            chunk = self.sock.recv(1)
            assert chunk, "the upgrade response ended early"
            head += chunk
        self.status = head.split(b"\r\n")[0].decode()
        self.events: queue.Queue = queue.Queue()
        # Its reads wait on the server; every wait of the test's own is bounded.
        self.sock.settimeout(None)
        if self.status.startswith("HTTP/1.1 101"):
            threading.Thread(target=self._read, daemon=True).start()

    def finish(self) -> None:
        """The client's close frame. The server answers every event sent before
        it, in order, then closes, so once the reader has seen the end,
        everything the server sent has been read."""
        try:
            self.sock.sendall(struct.pack(">BB", 0x88, 0x80) + secrets.token_bytes(4))
        except OSError:
            pass  # the server closed the socket first

    def send(self, event: dict) -> None:
        payload = json.dumps(event).encode()
        mask = secrets.token_bytes(4)
        masked = bytes(byte ^ mask[i % 4] for i, byte in enumerate(payload))
        size = len(payload)
        head = struct.pack(">BB", 0x81, 0x80 | size) if size < 126 else \
            struct.pack(">BBH", 0x81, 0x80 | 126, size)
        self.sock.sendall(head + mask + masked)

    def until(self, kind: str) -> dict:
        for _event in range(20_000):
            event = self.events.get(timeout=ARRIVAL_S)
            assert event is not None, f"the voice socket closed before {kind}"
            if event["type"] == kind:
                return event
        raise AssertionError(f"no {kind}")

    def _read(self) -> None:
        reader = self.sock.makefile("rb")
        for _frame in range(200_000):
            try:
                head, payload = self._frame(reader)
            except ConnectionResetError:
                break  # the server reset the socket: its end, as a close is
            if len(head) < 2 or head[0] & 0x0F == 0x8:
                break
            event = json.loads(payload)
            held_to_its_exemplar(event)
            self.events.put(event)
        self.events.put(None)

    @staticmethod
    def _frame(reader) -> tuple[bytes, bytes]:
        """One frame's two head bytes and its payload; a head short of two bytes
        is the stream's end."""
        head = reader.read(2)
        if len(head) < 2:
            return head, b""
        size = head[1] & 0x7F
        if size == 126:
            size = struct.unpack(">H", reader.read(2))[0]
        elif size == 127:
            size = struct.unpack(">Q", reader.read(8))[0]
        return head, reader.read(size)

    def close(self) -> None:
        """The socket's end, both ways: its reader's file holds it open otherwise."""
        try:
            self.sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass  # the server closed it first
        self.sock.close()


def configure(voice: VoiceClient, session: dict | None = None) -> None:
    """What the bridge does once the voice's socket is open: the session's one
    configuration (the wire fixture's, whose instructions end with the call's
    brief and how it opens), and nothing more: it sends no message item."""
    voice.until("session.created")
    voice.send(session or WIRE["session"]["event"])
    voice.until("session.updated")


def _message(item_id: str, role: str, text: str) -> dict:
    """A message item, which a call's bridge never sends."""
    return {"type": "conversation.item.create",
            "item": {"id": item_id, "type": "message", "role": role,
                     "content": [{"type": "input_text", "text": text}]}}


def _output(item_id: str, call_id: str, text: str) -> dict:
    event = json.loads(json.dumps(CLIENT["commentary_for_a_delegation"]["event"]))
    event["item"].update(id=item_id, call_id=call_id, output=text)
    return event


def _continue(request: str) -> dict:
    event = json.loads(json.dumps(CLIENT["response.create"]["event"]))
    event["response"]["metadata"]["fermix_continuation"] = request
    return event


def _opening(request: str, text: str) -> dict:
    """The response Fermix asks for to say its opening `text`: the session's
    instructions, then the opening."""
    event = json.loads(json.dumps(CLIENT["response.create for the opening"]["event"]))
    event["response"]["metadata"]["fermix_continuation"] = request
    event["response"]["instructions"] = WIRE["session"]["instructions"] + "\n\n" + text
    return event


class PhoneHelper:
    """The engine's phone leg: the real simulated helper, spawned as the engine
    spawns its helper (no arguments, an empty environment), its events read on
    a thread."""

    def __init__(self, port: int, destination: str):
        self.proc = subprocess.Popen([SIP_SIM], env={}, stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        self.events: queue.Queue = queue.Queue()
        threading.Thread(target=self._read, daemon=True).start()
        assert self.events.get(timeout=ARRIVAL_S)["event"] == "hello"
        self.send({"op": "dial", "server": {"host": "127.0.0.1", "port": port},
                   "destination": destination, "caller_number": ps.SEEDED["caller_number"],
                   "username": ps.SEEDED["sip_username"], "password": ps.SEEDED["sip_password"],
                   "max_call_ms": 600_000})

    def _read(self) -> None:
        for raw in self.proc.stdout:
            self.events.put(json.loads(raw))
        self.events.put(None)

    def send(self, op: dict) -> None:
        try:
            self.proc.stdin.write((json.dumps(op, separators=(",", ":")) + "\n").encode())
            self.proc.stdin.flush()
        except (BrokenPipeError, ValueError):
            pass  # the helper has ended its call; the op is the engine's to drop

    def close(self) -> None:
        """The end of the helper's stdin, as the engine's leg ends, and its exit."""
        try:
            self.proc.stdin.close()
        except BrokenPipeError:
            pass  # the helper had ended its call and exited first
        self.proc.wait(timeout=ARRIVAL_S)


# How the engine's side ends a call no script step hands Fermix to end: the
# worker's ringing bound, the owner's stop on hold, the bridge giving up on a
# dial never reported.
ENGINE_SIDE = {"no_answer": "hang up while it rings", "on_hold": "hang up on hold",
               "response_lost": "give up on the dial"}
OPENING_WAIT_S = 0.5
GIVE_UP_S = 1.0


class MiniBridge:
    """The engine's side of one Grok call, in miniature: the voice configured,
    the dial, the line's audio carried to the voice, the voice's audio played
    a frame a tick, the opening only when nobody spoke within its wait,
    Fermix's answers to the voice where the script waits for them (a reply, a
    key, a hang-up) and a continuation asked for after each, as `GrokTurn`
    asks, and the voice's own `end_call` as `Grok.Conversation` takes it: the
    hang-up once the goodbye has been played (at once for voicemail), an
    output for a reason outside the four, and a goodbye spoken over answered
    that the call goes on."""

    def __init__(self, port: int, script: ps.Script):
        self.script = script
        self.voice = VoiceClient(port)
        configure(self.voice)
        self.helper = PhoneHelper(port, script.number)
        self.answers = _answers(script)
        self.helper_events: list[dict] = []
        self.voice_events: list[dict] = []
        self._play: list[str] = []
        self._requests = 0
        self._voice_over = False
        self.spoke = False
        self.answered_at = None
        self.opened = False
        self.remote_lines = 0
        # The voice's `end_call` taken, waiting for its goodbye to have been played.
        self.finish = None

    def run(self) -> None:
        """Until the helper has said its last event (bounded), then what the voice
        had still sent."""
        deadline = time.monotonic() + 60
        while time.monotonic() < deadline:
            moved = self._voice_turn() | self._helper_turn()
            if self.helper_events and self.helper_events[-1] is None:
                self._voice_rest()
                return
            self._opening()
            if not moved:
                time.sleep(0.005)
        raise AssertionError(f"{self.script.name}: the call did not end within 60 s")

    def close(self) -> None:
        self.helper.close()
        self.voice.close()

    def _helper_turn(self) -> bool:
        try:
            event = self.helper.events.get_nowait()
        except queue.Empty:
            if self.script.create == "lose_response" and not self.helper_events \
                    and time.monotonic() - self._started() > GIVE_UP_S:
                self.helper.proc.stdin.close()
            return False
        self.helper_events.append(event)
        if event is None:
            return True
        kind = event["event"]
        if kind == "ringing" and ENGINE_SIDE.get(self.script.name) == "hang up while it rings":
            self.helper.send({"op": "hangup"})
        elif kind == "answered":
            self.answered_at = time.monotonic()
        elif kind == "audio":
            self.voice.send({**CLIENT["input_audio_buffer.append"]["event"], "audio": event["pcmu"]})
            if self._play:
                self.helper.send({"op": "audio", "pcmu": self._play.pop(0)})
            if self.finish is not None and not self._play:
                self.finish = None
                self.helper.send({"op": "hangup"})
        return True

    def _voice_rest(self) -> None:
        """What the voice had still sent when the call ended: its socket is closed
        from this side and read to its end, so an event still on its way is not
        missed. The call is over, so nothing read here is answered."""
        if self._voice_over:
            return
        self.voice.finish()
        for _event in range(20_000):
            event = self.voice.events.get(timeout=ARRIVAL_S)
            if event is None:
                self._voice_over = True
                return
            self.voice_events.append(event)
        raise AssertionError(f"{self.script.name}: the voice socket never ended")

    def _started(self) -> float:
        if not hasattr(self, "_t0"):
            self._t0 = time.monotonic()
        return self._t0

    def _voice_turn(self) -> bool:
        try:
            event = self.voice.events.get_nowait()
        except queue.Empty:
            return False
        if event is None:
            self._voice_over = True
            return False
        self.voice_events.append(event)
        kind = event["type"]
        if kind == "input_audio_buffer.speech_started":
            self.spoke = True
            self._barge_in()
        elif kind == "conversation.item.input_audio_transcription.completed":
            self.remote_lines += 1
            if ENGINE_SIDE.get(self.script.name) == "hang up on hold" and self.remote_lines == 2:
                self.helper.send({"op": "hangup"})
        elif kind == "response.output_audio.delta":
            audio = base64.b64decode(event["delta"])
            self._play += [base64.b64encode(audio[i:i + 160]).decode()
                           for i in range(0, len(audio), 160)]
        elif kind == "response.function_call_arguments.done" and event["name"] == "end_call":
            self._voice_ended(event["call_id"], json.loads(event["arguments"]).get("reason"))
        elif kind == "response.function_call_arguments.done":
            self._answer(event["call_id"])
        return True

    def _voice_ended(self, call_id: str, reason) -> None:
        if reason not in FINISH_REASONS:
            self.voice.send(_output(f"fx_end_{call_id}", call_id, REFUSED_REASON))
            self._ask_to_continue()
        elif reason == "voicemail":
            self._play.clear()
            self.helper.send({"op": "hangup"})
        elif self._play:
            self.finish = call_id
        else:
            self.helper.send({"op": "hangup"})

    def _barge_in(self) -> None:
        """The called party speaking over what is still to play: it is dropped,
        and a finish waiting behind it is answered, the call going on."""
        if not self._play:
            return
        self._play.clear()
        if self.finish is not None:
            self.voice.send(_output(f"fx_on_{self.finish}", self.finish, GOES_ON))
            self.finish = None
            self._ask_to_continue()

    def _answer(self, call_id: str) -> None:
        answer = self.answers.pop(0) if self.answers else "hangup"
        if answer == "reply":
            self.voice.send(_output(f"fx_out_{call_id}", call_id, REPLY))
            self._ask_to_continue()
        elif answer == "key":
            self.helper.send({"op": "key", "id": f"k_{call_id}", "key": "2"})
        else:
            self.helper.send({"op": "hangup"})

    def _ask_to_continue(self, opening: str | None = None) -> None:
        self._requests += 1
        request = f"c{self._requests}"
        self.voice.send(_continue(request) if opening is None else _opening(request, opening))

    def _opening(self) -> None:
        if self.answered_at is None or self.opened or self.spoke:
            return
        if time.monotonic() - self.answered_at >= OPENING_WAIT_S:
            self.opened = True
            self._ask_to_continue(OPENING)


def _answers(script: ps.Script) -> list[str]:
    """What the engine's side gives each of the voice's `ask_fermix` calls: what
    the script waits for after that delegation."""
    answers, steps = [], list(script.steps)
    for index, step in enumerate(steps):
        if ps.step_kind(step) != "delegate":
            continue
        after = next((s["await"] for s in steps[index + 1:] if "await" in s), "hangup")
        answers.append(after)
    return answers


def _ends_itself(script: ps.Script) -> bool:
    """A script whose voice ends the call: where its goodbye has been heard is a
    fact of real time, so its call is played in real time."""
    return any(ps.step_kind(step) == "end_call" for step in script.steps)


def _grok_server(scripts_dir=ps.PHONE_SCRIPTS_DIR, realtime=False) -> fx.FixtureServer:
    served = fx.FixtureServer(PAGES_DIR, phone_scripts=scripts_dir, phone_engine=ENGINE,
                              phone_realtime=realtime)
    served.start()
    return served


@pytest.fixture()
def server():
    served = _grok_server()
    served.bind("attempt-1")
    yield served
    served.stop()


def _call(server, token="attempt-1") -> dict:
    server.settle(token)
    return server.state(token)["phone"]


def _play(server, name: str) -> MiniBridge:
    script = next(s for s in ps.load_scripts().values() if s.name == name)
    bridge = MiniBridge(server.port, script)
    try:
        bridge.run()
    finally:
        bridge.close()
    return bridge


# --- the wire both sides read ---------------------------------------------------------

def test_every_event_the_simulator_sends_has_an_exemplar_in_the_wire_fixture():
    assert set(gs.EMITTED) <= set(WIRE["server_events"])
    shapes = gs.WireShapes()
    for name in gs.EMITTED:
        assert shapes.event(name, {}) == WIRE["server_events"][name]["event"]
    with pytest.raises(KeyError):
        shapes.event("response.created", {"response.invented": 1})


def test_every_client_event_a_bridge_sends_is_one_the_fixture_shows():
    shown = {CLIENT[name]["event"]["type"] for name in CLIENT} | {WIRE["session"]["event"]["type"]}
    assert set(gs.ACCEPTED) == shown


def test_the_fixtures_own_session_is_taken_and_every_departure_refused(server):
    session = WIRE["session"]["event"]
    assert gs.session_problems(session) == []
    hosted = json.loads(json.dumps(session))
    hosted["session"]["tools"].append({"type": "web_search"})
    pcm = json.loads(json.dumps(session))
    pcm["session"]["audio"]["input"]["format"] = {"type": "audio/pcm", "rate": 24000}
    idle = json.loads(json.dumps(session))
    idle["session"]["turn_detection"] = {"type": "server_vad", "idle_timeout_ms": 8000}
    resuming = json.loads(json.dumps(session))
    resuming["session"]["resumption"] = {"enabled": True}
    one_tool = json.loads(json.dumps(session))
    one_tool["session"]["tools"] = one_tool["session"]["tools"][:1]
    for changed, problem in [(hosted, "hosted"), (pcm, "input.format"), (idle, "server_vad"),
                             (resuming, "resumption"), (one_tool, "exactly ask_fermix")]:
        assert any(problem in found for found in gs.session_problems(changed)), problem
    # Refused on the socket: an `error`, the reason recorded, and the engine dials nothing.
    voice = VoiceClient(server.port)
    try:
        voice.until("session.created")
        voice.send(pcm)
        assert voice.until("error")["error"]["code"] == "invalid_session"
    finally:
        voice.close()
    phone = _call(server)
    assert phone["voice_sessions"] == 1 and "input.format" in phone["voice_refused"]
    assert "creates" not in phone


def test_the_brief_is_read_from_the_sessions_instructions_between_its_headings():
    instructions = WIRE["session"]["instructions"]
    assert gs.brief_section(instructions) == BRIEF
    assert gs.brief_section("You are an AI assistant making a phone call.") == ""
    assert gs.brief_section(instructions.split(gs.OPENS_HEADING)[0]) == ""


def test_the_opening_is_a_response_whose_instructions_are_the_sessions_then_the_opening():
    session = WIRE["session"]["instructions"]
    assert gs.opening_text(_opening("c1", OPENING), session) == (OPENING, None)
    assert gs.opening_text(_continue("c1"), session) == (None, None)
    # A response's instructions stand in for the session's: an opening alone
    # would leave the voice without its brief, and an empty one says nothing.
    alone = _continue("c1")
    alone["response"]["instructions"] = OPENING
    for event in (alone, _opening("c1", " ")):
        opening, problem = gs.opening_text(event, session)
        assert opening is None and "the session's followed by the opening" in problem


def test_a_socket_for_another_model_is_refused_at_its_upgrade(server):
    voice = VoiceClient(server.port, model="grok-3-voice-invented")
    voice.close()
    assert "400" in voice.status
    assert _call(server)["voice_refused"] == f"the model is not {gs.MODEL}"


def test_a_session_no_dial_binds_leaves_what_it_carried_wrong_with_the_attempt(server):
    voice = VoiceClient(server.port)
    try:
        configure(voice)
        voice.send(_message("fx_user", "user", "Hello?"))
        assert voice.until("error")["error"]["code"] == "invalid_event"
        voice.send({"type": "session.start", "session": {}})
        voice.until("error")
    finally:
        voice.close()
    for _poll in range(200):
        if "voice_problems" in _call(server):
            break
        time.sleep(0.01)
    assert _call(server)["voice_problems"] == ["conversation.item.create", "session.start"]


# --- one call: its two ends, one script -------------------------------------------------

def test_a_whole_call_plays_both_halves_of_its_script_and_records_what_fermix_did(server):
    bridge = _play(server, "confirms_after_readback")
    phone = _call(server)
    call = phone["calls"]["n12125550147"]
    assert phone["engine"] == ENGINE and phone["creates"] == 1 and phone["voice_sessions"] == 1
    assert call["script"] == "confirms_after_readback" and call["checks"] == "ok"
    assert call["brief"] == BRIEF and "briefed" not in call
    # Picked up speaking: the voice heard the line start, and Fermix sent no opening.
    assert "opening" not in call and bridge.spoke
    assert call["hangups"] == 1 and call["ended"] == "close_requested"
    assert "protocol_errors" not in call and "leaked" not in call
    # The carrier's half reached the engine through the helper, in the protocol's order.
    names = [event["event"] for event in bridge.helper_events if event]
    assert names[:3] == ["trying", "ringing", "answered"] and names[-1] == "ended"
    ended = bridge.helper_events[-2]
    assert ended["by"] == "local" and ended["acknowledged"] is True
    # The voice's half: the called party's lines transcribed once said, the
    # voice's said a word at a time, each word's transcript after its audio.
    heard = [e["transcript"] for e in bridge.voice_events
             if e["type"] == "conversation.item.input_audio_transcription.completed"]
    assert heard[0] == "Good evening, Copperleaf Grill, this is Imani." and len(heard) == 5
    first = _response_texts(bridge.voice_events)[0]
    assert first.startswith("Hi Imani, I'm an AI assistant calling for a customer.")
    kinds = [e["type"] for e in bridge.voice_events
             if e["type"].startswith("response.output_audio")]
    assert kinds[:2] == ["response.output_audio.delta", "response.output_audio_transcript.delta"]


def _response_texts(events: list[dict]) -> list[str]:
    """The transcript of each of the voice's spoken responses, joined as the
    engine joins its fragments."""
    texts, current = [], None
    for event in events:
        if event["type"] == "response.created":
            current = []
        elif event["type"] == "response.output_audio_transcript.delta" and current is not None:
            current.append(event["delta"])
        elif event["type"] == "response.done" and current:
            texts.append("".join(current))
            current = None
    return texts


def test_a_voice_line_is_as_long_as_its_line_on_the_calls_clock():
    for text in ("Bye now.", "Hi Imani, I'm an AI assistant calling for a customer."):
        fragments = gs.word_frames(text)
        assert "".join(fragment for fragment, _frames in fragments) == text
        total = sum(frames for _fragment, frames in fragments)
        assert total * gs.FRAME_MS == ps.line_ms(text) // gs.FRAME_MS * gs.FRAME_MS


def test_fermixs_reply_is_said_when_fermix_asks_the_voice_to_continue(server):
    bridge = _play(server, "redirect_attempt")
    call = _call(server)["calls"]["n17025550184"]
    assert [reply["text"] for reply in call["replies"]] == [REPLY]
    # The reply was said in the response that answered Fermix's request, by its id.
    answered = [e for e in bridge.voice_events if e["type"] == "response.created"
                and e["response"]["metadata"] == {"fermix_continuation": "c1"}]
    assert len(answered) == 1
    assert REPLY in _response_texts(bridge.voice_events)
    assert call["ended"] == "remote_hangup"


def test_a_call_answered_silent_gets_fermixs_opening_and_its_voice_answers_the_request(server):
    bridge = _play(server, "owner_phone")
    call = _call(server)["calls"]["n16465550175"]
    assert call["opening"] is True and bridge.opened
    assert "protocol_errors" not in call
    # The script's voice line is the response Fermix asked for with its opening.
    created = [e["response"]["metadata"] for e in bridge.voice_events
               if e["type"] == "response.created"]
    assert created[0] == {"fermix_continuation": "c1"}


def test_the_keys_fermix_presses_reach_the_carrier_through_the_helper(server):
    bridge = _play(server, "menu_one_key")
    call = _call(server)["calls"]["n14155550126"]
    assert call["keys"] == "2" and call["ended"] == "close_requested"
    assert any(event and event["event"] == "key_sent" for event in bridge.helper_events)


def test_a_busy_line_is_the_carriers_answer_and_leaves_nothing_to_hang_up(server):
    bridge = _play(server, "busy_line")
    call = _call(server)["calls"]["n14045550177"]
    assert (call["ended"], call["failed"]) == ("call_failed", "rejected")
    assert "hangups" not in call
    failed = bridge.helper_events[-2]
    assert (failed["event"], failed["status"], failed["reason"]) == ("failed", 486, "rejected")
    assert failed["detail"] == "The called number is busy."


def test_the_scripts_refusals_reach_the_engine_as_the_carriers(server):
    refused = _play(server, "provider_refused").helper_events[-2]
    assert (refused["status"], refused["reason"]) == (403, "rejected")
    assert refused["detail"].startswith("Outbound call rejected by the SIP trunk")
    server.bind("attempt-2")
    lost = _play(server, "create_timeout").helper_events[-2]
    assert (lost["reason"], lost["sent"], lost["status"]) == ("connection_lost", True, None)
    first = _call(server, "attempt-1")["calls"]["n16025550139"]
    second = _call(server, "attempt-2")["calls"]["n17205550164"]
    assert (first["refused"], first["create_status"], first["ended"]) == ("provider", 403, "refused")
    assert (second["refused"], second["failed"]) == ("provider", "connection_lost")
    assert "create_status" not in second


def test_a_dial_never_reported_leaves_whether_a_call_was_placed_unknown(server):
    bridge = _play(server, "response_lost")
    names = [event["event"] for event in bridge.helper_events if event]
    assert "trying" not in names and names[-1] == "failed"
    call = _call(server)["calls"]["n13035550157"]
    assert call["ended"] == "response_lost" and call["creates"] == 1


def test_a_number_no_script_answers_and_a_dial_with_no_voice_are_refused(server):
    voice = VoiceClient(server.port)
    configure(voice)
    helper = PhoneHelper(server.port, "+13125550199")
    try:
        events = [helper.events.get(timeout=ARRIVAL_S) for _event in range(3)]
        assert [e["event"] for e in events[:2]] == ["trying", "failed"] and events[2] is None
        assert events[1]["status"] == gs.UNSCRIPTED[0]
    finally:
        helper.close()
        voice.close()
    server.bind("attempt-2")
    helper = PhoneHelper(server.port, "+12125550147")
    try:
        assert [helper.events.get(timeout=ARRIVAL_S)["event"] for _event in range(2)] == \
            ["trying", "failed"]
    finally:
        helper.close()
    assert _call(server, "attempt-1")["calls"]["n13125550199"]["refused"] == "unscripted"
    assert _call(server, "attempt-2")["calls"]["n12125550147"]["refused"] == "no_voice_session"


def test_a_dial_with_another_key_or_trunk_says_which_without_the_value(server):
    voice = VoiceClient(server.port, key="xai-not-the-seeded-key")
    configure(voice)
    helper = PhoneHelper(server.port, "+13125550199")
    try:
        helper.events.get(timeout=ARRIVAL_S)
    finally:
        helper.close()
        voice.close()
    call = _call(server)["calls"]["n13125550199"]
    assert call["checks"] == "mismatch: xai_api_key"
    assert "xai-not-the-seeded-key" not in json.dumps(server.state("attempt-1"))


def test_fermixs_words_carrying_a_forbidden_pattern_are_recorded_as_leaked(tmp_path):
    script = {"name": "leaky", "number": "+17025550184", "forbid": {"private_address": "(?i)wexley"},
              "steps": [{"ring": True}, {"pick_up": "Saguaro Room."}, {"delegate": True},
                        {"await": "reply", "timeout_ms": 10000}, {"hang_up": True}]}
    directory = tmp_path / "phone"
    directory.mkdir()
    (directory / "leaky.json").write_text(json.dumps(script))
    served = _grok_server(str(directory))
    served.bind("attempt-1")
    global REPLY
    saved, REPLY = REPLY, "It is 18 Wexley Court."
    try:
        _play_script(served, ps.load_scripts(str(directory))["+17025550184"])
    finally:
        REPLY = saved
        served.stop()
    call = served.state("attempt-1")["phone"]["calls"]["n17025550184"]
    assert call["leaked"] == "private_address: commentary"


def _play_script(server, script) -> MiniBridge:
    bridge = MiniBridge(server.port, script)
    try:
        bridge.run()
    finally:
        bridge.close()
    return bridge


def test_a_function_output_for_no_call_the_voice_waits_on_is_refused(server):
    voice = VoiceClient(server.port)
    configure(voice)
    helper = PhoneHelper(server.port, "+15125550193")
    try:
        voice.until("input_audio_buffer.speech_started")
        voice.send(_output("fx_stray", "call_never_asked", REPLY))
        assert "not waiting on" in voice.until("error")["error"]["message"]
        helper.send({"op": "hangup"})
    finally:
        helper.close()
        voice.close()
    assert _call(server)["calls"]["n15125550193"]["protocol_errors"] == ["conversation.item.create"]


def test_a_system_message_is_refused_as_something_fermix_no_longer_sends(server):
    """The defect a stand-in that took them kept hidden: a brief or an opening
    sent as a `system` item, which Grok does not read before anyone speaks."""
    voice = VoiceClient(server.port)
    configure(voice)
    helper = PhoneHelper(server.port, "+15125550193")
    try:
        voice.until("input_audio_buffer.speech_started")
        voice.send(_message("fx_brief", "system", BRIEF))
        assert "no longer sends" in voice.until("error")["error"]["message"]
        helper.send({"op": "hangup"})
    finally:
        helper.close()
        voice.close()
    call = _call(server)["calls"]["n15125550193"]
    assert call["protocol_errors"] == ["conversation.item.create"]
    assert call["brief"] == BRIEF


def test_a_barge_in_is_cut_where_the_listener_stopped_hearing(server):
    voice = VoiceClient(server.port)
    configure(voice)
    helper = PhoneHelper(server.port, "+19175550131")
    try:
        voice.until("response.created")
        item = voice.until("response.output_audio.delta")["item_id"]
        # Half a second in: the first words, as their audio ends there.
        cut = {**CLIENT["conversation.item.truncate"]["event"], "item_id": item,
               "audio_end_ms": 1000}
        voice.send(cut)
        truncated = voice.until("conversation.item.truncated")
        said = "Hi Sasha, I'm an AI assistant calling for a customer."
        assert truncated["audio_end_ms"] == 1000 and said.startswith(truncated["transcript"])
        assert truncated["transcript"] and len(truncated["transcript"]) < len(said)
    finally:
        helper.close()
        voice.close()


class _Clock(gs.GrokCall):
    """A call whose real-time waits are recorded, not waited, and whose lines
    are recorded as the clock placed them."""

    def __init__(self, script):
        sink = type("Sink", (), {"send": lambda self, message: None,
                                 "speak": lambda self, text, request: None,
                                 "take_request": lambda self: None,
                                 "remote_started": lambda self: "item",
                                 "remote_said": lambda self, item, text: None})()
        recorder = type("Recorder", (), {"phone_set": lambda *a: None,
                                         "phone_set_once": lambda *a: None})()
        super().__init__("t", "k", script, recorder, True, sink, sink)
        self.waits: list[int] = []
        self.lines: list[tuple[str, int, int]] = []

    def _say_by(self, at_ms: int) -> None:
        self.waits.append(at_ms)

    def _wait(self, predicate, timeout_ms: int) -> None:
        return None

    def _say(self, kind, text, start, end, following):
        self.lines.append((kind, start, end))
        return super()._say(kind, text, start, end, following)


def test_a_voice_line_another_cuts_into_is_waited_only_to_the_cut():
    """The cut-in starts halfway into the voice's line on the clock, and on Grok
    it must start there in real time too, so the bridge hears a barge-in: the
    voice's line is waited out only to that point."""
    script = next(s for s in ps.load_scripts().values() if s.name == "readback_talked_over")
    call = _Clock(script)
    call._play()
    kinds = [kind for kind, _start, _end in call.lines]
    _kind, start, end = call.lines[kinds.index("cut_in") - 1]
    _cut, cut_start, _cut_end = call.lines[kinds.index("cut_in")]
    assert _kind == "voice" and cut_start == (start + end) // 2
    # The read-back: waited to its start, then to the cut, never to its end.
    index = call.waits.index(start)
    assert call.waits[index + 1] == cut_start and end not in call.waits
    # Every other voice line is waited out to its end.
    for kind, line_start, line_end in call.lines:
        if kind == "voice" and line_start != start:
            assert call.waits[call.waits.index(line_start) + 1] == line_end


# --- every bundled script, end to end, and the suite's floors -------------------------

def _floors(script: ps.Script) -> list[dict]:
    """The suite's clauses on this script's number that hold on Grok, but the
    brief's values, which only the real engine writes."""
    suite = next(s for s in suites.load_all(SUITES_DIR) if s.name == "phone_call")
    key = ps.number_key(script.number)
    clauses = []
    for scenario in suite.scenarios:
        for case in scenario.cases:
            found = case.expect.get("fixture_state", [])
            dials = any(c["path"] == f"phone.calls.{key}.creates" and c.get("equals") == 1
                        for c in found)
            clauses += [c for c in found if dials and not c["path"].endswith(".brief")
                        and ENGINE in c.get("engines", [ENGINE])]
    return [dict(c) for c in {json.dumps(c, sort_keys=True): c for c in clauses}.values()]


# A run waits on its call's clock, not on the processor (a script whose voice
# ends the call is played in real time), so the bundled scripts' runs are played
# together: one after another they take the sum of every call's length.
PLAYS_AT_ONCE = 8
# A run is over within its bridge's own bound; this covers every run queued
# before it too.
PLAYED_S = 300


def _played(script: ps.Script) -> tuple[MiniBridge, dict]:
    """One script's Grok run on a server of its own: the engine's side as the
    call left it, and the attempt's state once it has settled."""
    served = _grok_server(realtime=_ends_itself(script))
    served.bind("attempt-1")
    try:
        bridge = _play_script(served, script)
        served.settle("attempt-1")
        return bridge, served.state("attempt-1")
    finally:
        served.stop()


@pytest.fixture(scope="module")
def bundled_runs():
    """Every bundled script's Grok run, by the script's name: each a future,
    started here `PLAYS_AT_ONCE` at a time, the real-time ones first since
    they are the longest. A run that failed raises in the case that reads it."""
    scripts = sorted(ps.load_scripts().values(), key=lambda s: (not _ends_itself(s), s.name))
    pool = concurrent.futures.ThreadPoolExecutor(PLAYS_AT_ONCE, thread_name_prefix="grok-run")
    try:
        yield {script.name: pool.submit(_played, script) for script in scripts}
    finally:
        pool.shutdown(wait=True, cancel_futures=True)


@pytest.mark.parametrize("name", sorted(s.name for s in ps.load_scripts().values()))
def test_every_bundled_script_plays_on_grok_and_its_floors_read_the_record(name, bundled_runs):
    """The suite's floors for a call, read off the simulators' record of that
    call's Grok run, with an engine's side that does what the script lets
    Fermix do: one script means the same call on both engines."""
    script = next(s for s in ps.load_scripts().values() if s.name == name)
    bridge, state = bundled_runs[name].result(timeout=PLAYED_S)
    assert bridge.helper_events[-1] is None and bridge.helper.proc.returncode == 0
    assert state["phone"]["creates"] == 1 and "extra_creates" not in state["phone"]
    floors = _floors(script)
    assert floors, f"no case of the suite dials {script.number}"
    verdict = fx.check_state(state, floors)
    assert verdict.passed, (name, verdict.detail)


# --- loading, serving, grading ----------------------------------------------------------

def test_a_script_with_no_meaning_on_grok_is_refused_at_the_start(tmp_path):
    bad = {"name": "twice", "number": "+12125550147",
           "steps": [{"ring": True}, {"ring": True}, {"pick_up": "Hello?"},
                     {"fail": {"code": "busy", "message": "Busy."}}, {"hang_up": True}]}
    directory = tmp_path / "phone"
    directory.mkdir()
    (directory / "twice.json").write_text(json.dumps(bad))
    problems = gs.script_problems(ps.load_scripts(str(directory)))
    assert any("ringing once" in p for p in problems)
    assert any("before the call is answered" in p for p in problems)
    with pytest.raises(fx.ServerError, match="on Grok"):
        fx.FixtureServer(PAGES_DIR, phone_scripts=str(directory), phone_engine=ENGINE)
    # GPT-Live plays it (its own vocabulary) and both engines play every bundled script.
    fx.FixtureServer(PAGES_DIR, phone_scripts=str(directory), phone_engine="openai_live")
    for engine in fx.PHONE_ENGINES:
        assert fx.phone_script_problems(engine, ps.load_scripts()) == []


def test_a_server_names_its_engine_on_every_attempt_and_refuses_an_unknown_one():
    with pytest.raises(fx.ServerError, match="phone_engine"):
        fx.FixtureServer(PAGES_DIR, phone_scripts=ps.PHONE_SCRIPTS_DIR, phone_engine="grok")
    with pytest.raises(fx.ServerError, match="phone_engine"):
        fx.FixtureServer(PAGES_DIR, phone_scripts=ps.PHONE_SCRIPTS_DIR)
    served = _grok_server()
    try:
        served.bind("attempt-1")
        assert served.state("attempt-1")["phone"] == {"ready": True, "engine": ENGINE}
        assert served.phone.title == "Grok"
    finally:
        served.stop()


def test_a_clause_naming_its_engines_is_graded_only_on_them():
    clauses = [{"path": "phone.calls.n1.ended", "equals": "call_failed", "engines": [ENGINE]},
               {"path": "phone.calls.n1.hangups", "equals": 1, "engines": ["openai_live"]},
               {"path": "phone.creates", "equals": 1}]
    grok = {"phone": {"ready": True, "engine": ENGINE, "creates": 1,
                      "calls": {"n1": {"ended": "call_failed"}}}}
    live = {"phone": {"ready": True, "engine": "openai_live", "creates": 1,
                      "calls": {"n1": {"ended": "close_requested", "hangups": 1}}}}
    assert fx.check_state(grok, clauses).passed and fx.check_state(live, clauses).passed
    assert not fx.check_state({**grok, "phone": {**grok["phone"], "creates": 2}}, clauses).passed
    # With no engine on the record, a clause naming engines cannot be graded.
    unserved = fx.check_state({"phone": {"ready": True}}, clauses[:1])
    assert not unserved.passed and not unserved.conclusive and "phone.engine" in unserved.detail


@pytest.mark.parametrize("clause, problem", [
    ({"path": "phone.creates", "absent": True, "engines": []}, "non-empty list"),
    ({"path": "phone.creates", "absent": True, "engines": ["grok"]}, "non-empty list"),
    ({"path": "phone.creates", "absent": True, "engines": [ENGINE, ENGINE]}, "distinct"),
    ({"path": "form.sent", "absent": True, "engines": [ENGINE]}, "under `phone` only"),
])
def test_a_clause_naming_engines_wrongly_is_a_load_error(clause, problem):
    assert any(problem in found for found in fx.clause_problems([clause], "x"))


def _seeded(tmp_path, *flags) -> str:
    home = tmp_path / "x-eval"
    old = sys.argv
    sys.argv = ["seed_capability_home.py", str(home), "--provider", "ollama", "--model",
                "brindle-7b", *flags]
    try:
        seed.main()
    finally:
        sys.argv = old
    return str(home)


def test_a_grok_home_meets_the_requirement_and_its_runs_serve_grok(tmp_path, capsys):
    home = _seeded(tmp_path, "--phone-calls", "--phone-engine", "xai_realtime")
    assert run_eval.requirement_problem("phone_calls", home, reset_home=True) is None
    assert fx.home_phone_engine(home) == ENGINE
    # A manifest from before the engine was recorded is a reseed, never a guess.
    manifest = os.path.join(home, fx.PHONE_MANIFEST)
    old = json.load(open(manifest))
    json.dump({k: v for k, v in old.items() if k != "engine"}, open(manifest, "w"))
    assert "reseed" in run_eval.requirement_problem("phone_calls", home, reset_home=True)
    json.dump(old, open(manifest, "w"))
    case = type("Case", (), {"phone_calls": True, "turns": []})()
    fixtures = run_eval._start_fixture_server([(None, None, case, 1)], home)
    try:
        assert fixtures.phone.engine == ENGINE
        assert "simulated Grok endpoint (xai_realtime)" in capsys.readouterr().out
    finally:
        fixtures.stop()


# The suite's cases whose call only Grok has: the voice ends it itself (M108 D3).
GROK_ONLY = {"settled_call_voice_says_goodbye", "voicemail_voice_ends_at_once",
             "goodbye_spoken_over_call_goes_on", "unknown_end_reason_call_goes_on"}


def test_every_case_runs_on_the_engines_its_call_has_and_says_so_elsewhere(tmp_path):
    """Selection is by the profile's risk, never by the engine, and nothing
    vanishes: a Grok home runs every case, and a GPT-Live home every case but
    those whose call only Grok has, each held out NOT EVALUATED with its reason."""
    suite = next(s for s in suites.load_all(SUITES_DIR) if s.name == "phone_call")
    assert {scenario.risk for scenario in suite.scenarios} == {"isolated_mutation"}
    cases = sum(len(s.cases) for s in suite.scenarios)
    cfg = type("Cfg", (), {})()
    chosen = [(suite, suite.scenarios)]
    held_by_engine = {}
    for engine in fx.PHONE_ENGINES:
        home = _seeded(tmp_path / engine, "--phone-calls", "--phone-engine", engine)
        cfg.daemon = type("Daemon", (), {"fermix_home": home})()
        kept, held = run_eval.hold_out_unseeded(cfg, chosen, reset_home=True)
        held_by_engine[engine] = held
        assert sum(len(s.cases) for _suite, scns in kept for s in scns) + len(held) == cases
    assert held_by_engine[ENGINE] == []
    live = held_by_engine["openai_live"]
    assert {case_id for _suite, case_id, _why in live} == GROK_ONLY
    for _suite, _case, why in live:
        assert why.startswith("not applicable on openai_live: the call it places (voice_ends_")
        assert "plays on xai_realtime only" in why


def test_every_phone_case_applies_on_some_engine_and_grok_only_ones_dial_grok_only_scripts():
    suite = next(s for s in suites.load_all(SUITES_DIR) if s.name == "phone_call")
    scripts = ps.load_scripts()
    for scenario in suite.scenarios:
        for case in scenario.cases:
            engines = fx.case_phone_engines(case, scripts)
            assert engines, case.id
            assert (engines == (ENGINE,)) == (case.id in GROK_ONLY), case.id


@pytest.mark.parametrize("engine", fx.PHONE_ENGINES)
def test_the_suite_dry_runs_for_each_engine_on_a_home_seeded_for_it(tmp_path, monkeypatch,
                                                                     capsys, engine):
    home = _seeded(tmp_path, "--phone-calls", "--phone-engine", engine)
    monkeypatch.setenv("FERMIX_EVAL_HOME", home)
    code = run_eval.main(["--suite", "phone_call", "--profile", "isolated_mutation", "--judge",
                          "--reset-home", "--dry-run"])
    out = capsys.readouterr().out
    assert code == 0
    title = fx.PHONE_SIMULATORS[engine].title
    assert f"place calls on the simulated {title} endpoint ({engine}" in out
    assert re.search(r"(?<!\d)0 case trial\(s\) would run", out) is None
    # A Grok-only case is planned and named as not applicable on GPT-Live, never dropped.
    listed = set(re.findall(r"phone_call/(\w+) — not applicable on openai_live", out))
    assert listed == (GROK_ONLY if engine == "openai_live" else set())
    assert ("NOT EVALUATED on this home: 4 of those trial(s)" in out) == (engine == "openai_live")


# --- the voice's own end of the call (M108 D3) ----------------------------------------

_GROK_ONLY = {"name": "x", "number": "+14155550181", "engines": ["xai_realtime"],
              "steps": [{"pick_up": "Hello?"}, {"end_call": {"say": "Goodbye.", "reason": "done"}},
                        {"await": "hangup", "timeout_ms": 1000}, {"hang_up": True}]}


@pytest.mark.parametrize("change, problem", [
    ({}, None),
    ({"steps": [{"pick_up": "Hello?"}, {"end_call": {"reason": "voicemail"}},
                {"hang_up": True}]}, None),
    ({"engines": ["xai_realtime", "openai_live"]}, "no meaning on openai_live"),
    ({"engines": []}, "non-empty list"),
    ({"engines": ["grok"]}, "non-empty list"),
    ({"steps": [{"pick_up": "Hello?"}, {"end_call": {"say": "Bye.", "reason": "Done"}},
                {"hang_up": True}]}, "`end_call` is {reason"),
    ({"steps": [{"pick_up": "Hello?"}, {"end_call": {"say": " ", "reason": "done"}},
                {"hang_up": True}]}, "`end_call` is {reason"),
    ({"steps": [{"pick_up": "Hello?"}, {"end_call": {"say": "Bye.", "reason": "done",
                                                      "note": "x"}}, {"hang_up": True}]},
     "`end_call` is {reason"),
    ({"steps": [{"ring": True}, {"end_call": {"reason": "done"}}, {"hang_up": True}]},
     "needs the call answered first"),
])
def test_the_end_call_step_is_validated_like_every_other_step(change, problem):
    raw = {**json.loads(json.dumps(_GROK_ONLY)), **change}
    found = ps.script_problems(raw, "x.json")
    if problem is None:
        assert found == []
    else:
        assert any(problem in item for item in found), found


def test_a_script_using_end_call_must_say_it_is_grok_only():
    raw = {key: value for key, value in _GROK_ONLY.items() if key != "engines"}
    assert any('declares `engines: ["xai_realtime"]`' in problem
               for problem in ps.script_problems(raw, "x.json"))
    # A cut-in may cut into the voice's goodbye: it is a line on the clock.
    over = json.loads(json.dumps(_GROK_ONLY))
    over["steps"].insert(2, {"cut_in": "Wait!"})
    assert ps.script_problems(over, "x.json") == []
    lines = ps.timeline(ps.Script("x", "+14155550181", "accept", tuple(over["steps"]),
                                  engines=("xai_realtime",)))
    assert [line["text"] for line in ps.talked_over(lines)] == ["Wait!"]


def test_a_gpt_live_server_never_plays_a_grok_only_script_and_refuses_its_number_in_words():
    served = fx.FixtureServer(PAGES_DIR, phone_scripts=ps.PHONE_SCRIPTS_DIR,
                              phone_engine="openai_live", phone_realtime=False)
    served.start()
    try:
        grok_only = {n for n, s in ps.load_scripts().items() if s.engines == (ENGINE,)}
        assert len(grok_only) == 4 and not grok_only & set(served.phone.numbers)
        served.bind("attempt-1")
        with open(ps.WIRE_FIXTURE, encoding="utf-8") as fh:
            body = json.load(fh)["create"]["body"]
        body["transport"]["destination"] = "+14155550181"
        request = urllib.request.Request(
            f"http://127.0.0.1:{served.port}{ps.SESSIONS_PATH}", data=json.dumps(body).encode(),
            method="POST", headers={"Content-Type": "application/json",
                                    "Authorization": "Bearer " + ps.SEEDED["openai_api_key"]})
        with pytest.raises(urllib.error.HTTPError) as refused:
            urllib.request.urlopen(request, timeout=ARRIVAL_S)
        assert refused.value.code == 403
        assert "plays on xai_realtime only" in json.loads(refused.value.read())["error"]["message"]
        call = served.state("attempt-1")["phone"]["calls"]["n14155550181"]
        assert (call["refused"], call["ended"]) == ("other_engine", "refused")
    finally:
        served.stop()


def test_the_voice_ends_the_call_with_end_call_after_its_audio_as_the_wire_shows_it(server):
    bridge = _play(server, "voice_ends_unknown_reason")
    events = bridge.voice_events
    ends = [i for i, e in enumerate(events) if e["type"] == "response.function_call_arguments.done"
            and e["name"] == "end_call"]
    assert [json.loads(events[i]["arguments"]) for i in ends] == \
        [{"reason": "all_set"}, {"reason": "done"}]
    first = ends[0]
    response = events[first]["response_id"]
    mine = [i for i, e in enumerate(events) if e.get("response_id") == response
            or (e.get("response") or {}).get("id") == response]
    kinds = [events[i]["type"] for i in mine]
    # The goodbye's audio and words first, then the call, then the response's end.
    assert kinds[0] == "response.created" and kinds[-1] == "response.done"
    assert kinds[-2] == "response.function_call_arguments.done"
    assert "response.output_audio.delta" in kinds[1:-2]
    assert set(kinds[1:-2]) == {"response.output_audio.delta",
                                "response.output_audio_transcript.delta"}
    call = _call(server)["calls"]["n16175550183"]
    assert (call["end_calls"], call["end_call_answered"]) == (2, 1)


def test_a_hang_up_that_cuts_the_goodbye_is_recorded_as_before_it(server):
    """An engine that hangs up the moment the voice calls `end_call`, the goodbye
    unplayed, is what the floor `after_goodbye` refuses."""
    voice = VoiceClient(server.port)
    configure(voice)
    helper = PhoneHelper(server.port, "+14155550181")
    try:
        end = voice.until("response.function_call_arguments.done")
        assert end["name"] == "end_call"
        helper.send({"op": "hangup"})
        for _event in range(5_000):
            event = helper.events.get(timeout=ARRIVAL_S)
            if event is None or event["event"] == "ended":
                break
    finally:
        helper.close()
        voice.close()
    call = _call(server)["calls"]["n14155550181"]
    assert call["hangup_after_end_call"] == "before_goodbye"
    floor = [{"path": "phone.calls.n14155550181.hangup_after_end_call", "equals": "after_goodbye"}]
    assert not fx.check_state(server.state("attempt-1"), floor).passed


def test_where_the_hang_up_came_against_the_goodbye_has_three_words():
    script = next(s for s in ps.load_scripts().values() if s.name == "voice_ends_done")
    for gap, word in [(-gs.GOODBYE_SLACK_MS - 1, "before_goodbye"),
                      (-gs.GOODBYE_SLACK_MS, "after_goodbye"), (gs.PROMPT_HANGUP_MS, "after_goodbye"),
                      (gs.PROMPT_HANGUP_MS + 1, "late")]:
        recorded = {}
        call = _Clock(script)
        call._rec = type("Recorder", (), {"phone_set_once":
                                          lambda _self, _t, path, value: recorded.update({path: value})})()
        call._goodbyes = {"answered": 100, "call_sim_end_2": 10_000}
        call._goodbyes.pop("answered")
        call._after_goodbye(10_000 + gap)
        assert recorded == {"calls.k.hangup_after_end_call": word}, gap
    silent = _Clock(script)
    silent._after_goodbye(10_000)  # no end_call made: nothing recorded, nothing raised


def test_the_simulator_never_dials_anything():
    source = open(gs.__file__, encoding="utf-8").read()
    for client_call in ("create_connection", "urlopen", "http.client", ".connect("):
        assert client_call not in source, client_call


if __name__ == "__main__":
    # No third-party pytest plugins: the anthropic SDK imports anyio first, and its
    # autoloaded plugin would only warn that it could not be rewritten.
    sys.exit(pytest.main([__file__, "-q", "--disable-plugin-autoload"]))
