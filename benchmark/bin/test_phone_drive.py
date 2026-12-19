#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pytest>=8.4", "pyyaml>=6,<7", "certifi", "anthropic>=1.13,<2",
#                 "cryptography>=42", "websockets>=13,<14"]
# ///
"""Specs for `drive: phone`: the phone's Noise IK against the engine's own vectors,
the frame codec against the engine's fixtures, `event_part` runs, the suite keys,
the two block gates, the drive against a stand-in daemon that speaks TLS, the
WebSocket and Noise as the phone listener does, and the runner's grading of what
the phone was sent. Pure: loopback sockets and temp dirs, no daemon, no Opik, no
spend. Run: `uv run bin/test_phone_drive.py`."""
from __future__ import annotations

import base64
import json
import os
import ssl
import sys
import tempfile
import threading
import time
from types import SimpleNamespace

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import pytest  # noqa: E402
import yaml  # noqa: E402
from websockets.sync.server import serve  # noqa: E402

import run_eval  # noqa: E402
import seed_capability_home as seed  # noqa: E402
from evallib import phone_drive, phone_wire, suites  # noqa: E402

MOBILE = os.path.join(os.path.dirname(os.path.dirname(HERE)), "apps", "fermix_core", "priv",
                      "mobile")


def _vector(pattern: str) -> dict:
    with open(os.path.join(MOBILE, "noise_vectors.json"), encoding="utf-8") as fh:
        return next(v for v in json.load(fh)["vectors"] if v["pattern"] == pattern)


def _jsonl(name: str) -> list[dict]:
    with open(os.path.join(MOBILE, "fixtures", name), encoding="utf-8") as fh:
        return [json.loads(line) for line in fh if line.strip()]


class Responder:
    """IK as the daemon runs it, from the wire module's own state: what the stand-in
    daemon answers with, held to the vectors as the initiator is."""

    def __init__(self, static_private: bytes, ephemeral_private: bytes | None = None):
        self.static_private = static_private
        self.ephemeral_private = ephemeral_private or seed.x25519_pair()[0]
        self.state = phone_wire.initial_state(phone_wire.public_key(static_private))
        self.remote_ephemeral = self.remote_static = None

    def read_first(self, message: bytes) -> bytes:
        assert message[:5] == phone_wire.PRELUDE
        body = message[5:]
        self.remote_ephemeral = body[:32]
        self.state.mix_hash(self.remote_ephemeral)
        self.state.mix_key(phone_wire.dh(self.static_private, self.remote_ephemeral))
        self.remote_static = self.state.decrypt_and_hash(body[32:80])
        self.state.mix_key(phone_wire.dh(self.static_private, self.remote_static))
        return self.state.decrypt_and_hash(body[80:])

    def write_second(self, payload: bytes = b"") -> tuple[bytes, phone_wire.Transport]:
        ephemeral = phone_wire.public_key(self.ephemeral_private)
        self.state.mix_hash(ephemeral)
        self.state.mix_key(phone_wire.dh(self.ephemeral_private, self.remote_ephemeral))
        self.state.mix_key(phone_wire.dh(self.ephemeral_private, self.remote_static))
        sealed = self.state.encrypt_and_hash(payload)
        first, second = self.state.split()
        return ephemeral + sealed, phone_wire.Transport(second, first, self.state.handshake_hash)


# --- Noise against the engine's vectors ---------------------------------------

def test_the_phone_runs_ik_byte_for_byte_as_the_engines_vectors_say():
    v, h = _vector("ik"), bytes.fromhex
    phone = phone_wire.Initiator(h(v["init_static_private"]), h(v["resp_static_public"]),
                                 h(v["init_ephemeral_private"]))
    first, second = v["handshake_messages"]

    assert phone.write_first(h(first["payload"])).hex() == first["wire"]
    payload, transport = phone.read_second(h(second["wire"]))

    assert payload == h(second["payload"])
    assert transport.handshake_hash.hex() == v["handshake_hash"]
    assert phone_wire.sas(transport.handshake_hash) == v["sas"]
    for message in v["transport_messages"]:
        assert transport.send_cipher.nonce == message["nonce"]
        assert transport.encrypt(h(message["plaintext"])).hex() == message["ciphertext"]


def test_the_stand_in_daemon_answers_ik_byte_for_byte_as_the_vectors_say():
    v, h = _vector("ik"), bytes.fromhex
    daemon = Responder(h(v["resp_static_private"]), h(v["resp_ephemeral_private"]))
    first, second = v["handshake_messages"]

    assert daemon.read_first(h(first["wire"])) == h(first["payload"])
    assert daemon.remote_static.hex() == v["init_static_public"]
    wire, transport = daemon.write_second(h(second["payload"]))

    assert wire.hex() == second["wire"]
    assert transport.handshake_hash.hex() == v["handshake_hash"]
    for message in v["transport_messages"]:
        assert transport.decrypt(h(message["ciphertext"])) == h(message["plaintext"])


def test_rekey_turns_the_key_as_the_vector_says_and_keeps_the_nonce():
    v, h = _vector("ik"), bytes.fromhex
    phone = phone_wire.Initiator(h(v["init_static_private"]), h(v["resp_static_public"]),
                                 h(v["init_ephemeral_private"]))
    phone.write_first(h(v["handshake_messages"][0]["payload"]))
    _payload, transport = phone.read_second(h(v["handshake_messages"][1]["wire"]))
    for message in v["transport_messages"]:
        transport.encrypt(h(message["plaintext"]))

    transport.send_cipher.rekey()

    assert transport.send_cipher.key.hex() == v["rekey"]["key"]
    assert transport.send_cipher.nonce == v["rekey"]["nonce"]
    assert transport.encrypt(h(v["rekey"]["plaintext"])).hex() == v["rekey"]["ciphertext"]


def test_a_direction_rekeys_where_the_daemon_does():
    key = bytes(range(32))
    sender = phone_wire.Transport(phone_wire.CipherState(key), phone_wire.CipherState(key), b"")
    witness = phone_wire.CipherState(key)
    sender.send_frames = phone_wire.REKEY_AFTER_FRAMES - 1
    assert sender.encrypt(b"last before") == witness.encrypt(b"", b"last before")

    witness.rekey()
    assert sender.encrypt(b"first after") == witness.encrypt(b"", b"first after")
    assert sender.send_frames == 1


def test_a_tampered_frame_or_a_zero_key_is_refused():
    key = bytes(32)
    sealed = phone_wire.CipherState(key).encrypt(b"", b"frame")
    with pytest.raises(phone_wire.WireError, match="authentication"):
        phone_wire.CipherState(key).decrypt(b"", sealed[:-1] + bytes([sealed[-1] ^ 1]))
    with pytest.raises(phone_wire.WireError, match="invalid remote key"):
        phone_wire.dh(seed.x25519_pair()[0], bytes(32))


# --- frames against the engine's fixtures --------------------------------------

@pytest.mark.parametrize("name", ["client_events.jsonl", "server_events.jsonl"])
def test_every_golden_header_is_one_frame_the_codec_reads_back(name):
    for header in _jsonl(name):
        decoded, raw = phone_wire.decode_frame(phone_wire.encode_frame(header))
        assert (decoded, raw) == (header, b""), header["t"]


@pytest.mark.parametrize("name", ["client_binary_frames.jsonl", "server_binary_frames.jsonl"])
def test_every_golden_binary_frame_keeps_its_raw_tail(name):
    for frame in _jsonl(name):
        raw = base64.b64decode(frame["bytes_b64"])
        assert phone_wire.decode_frame(phone_wire.encode_frame(frame["header"], raw)) == (
            frame["header"], raw)


def test_the_golden_event_part_run_is_the_one_event_it_carries():
    run = phone_wire.PartRun()
    frames = [f for f in _jsonl("server_binary_frames.jsonl") if f["header"]["t"] == "event_part"]
    events = [run.feed(f["header"], base64.b64decode(f["bytes_b64"])) for f in frames]

    assert events[0] is None and not run.open()
    assert events[1] == {"t": "text_done", "turn_id": "turn-client-6", "server_seq": 19,
                         "text": "A reply sent as two parts", "v": 2,
                         "seq": frames[0]["header"]["seq"]}


def _part(seq, index, count, raw=b"x"):
    return {"v": 3, "t": "event_part", "seq": seq, "index": index, "count": count}, raw


@pytest.mark.parametrize("frames, fragment", [
    ([_part(1, 0, 2), _part(2, 2, 2)], "out of order"),
    ([_part(1, 0, 2), _part(3, 1, 2)], "out of order"),
    ([_part(1, 0, 2), _part(2, 1, 3)], "count 3"),
    ([_part(1, 0, 19)], "count 19"),
    ([_part(1, 0, 2, b"")], "no tail"),
    ([_part(1, 0, 2), ({"v": 3, "t": "pong", "seq": 2}, b"")], "inside an event_part run"),
])
def test_a_broken_event_part_run_is_a_wire_error(frames, fragment):
    run = phone_wire.PartRun()
    with pytest.raises(phone_wire.WireError, match=fragment):
        for header, raw in frames:
            run.feed(header, raw)


def test_a_frame_past_its_bounds_is_refused_both_ways():
    with pytest.raises(phone_wire.WireError, match="over 4096"):
        phone_wire.encode_frame({"v": 3, "t": "msg", "seq": 1, "text": "x" * 5000})
    with pytest.raises(phone_wire.WireError, match="header length"):
        phone_wire.decode_frame(b"\x00\x00\x00\x09{}")
    header = b'{"v":3,"t":"ping","seq":"1"}'
    with pytest.raises(phone_wire.WireError, match="without `v`, `t` and `seq`"):
        phone_wire.decode_frame(len(header).to_bytes(4, "big") + header)


# --- a stand-in daemon ---------------------------------------------------------

class FakeDaemon:
    """The phone listener from a script: TLS with its own certificate, `/healthz`,
    the WebSocket at `/ws`, and Noise IK for the one phone it has paired.

    hello is answered with a hello_ack sent as a two-frame event_part run. `/new` is
    answered as a phone's command is: accepted, the owner's row, the answer's
    text_done and turn_done. A message is accepted, its row announced, a job's row
    that names no request goes out, its turn streams and ends; one asking OFFER is
    sent a `choices` block when the hello named `choices`, and an `email_drafts` block
    is sent for DRAFT when it named that; a turn's text_done is sent in three
    WebSocket fragments. HANG runs and never ends; REFUSE is answered with an `error`
    naming the request, and so is `/new` while `refuse_new` is set. `ping` is
    answered `pong`."""

    def __init__(self):
        self.dir = tempfile.mkdtemp(prefix="phn")
        key_pem, cert_pem, self.fingerprint = seed.tls_identity()
        for name, data in (("tls.key", key_pem), ("tls.crt", cert_pem)):
            with open(os.path.join(self.dir, name), "wb") as fh:
                fh.write(data)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(os.path.join(self.dir, "tls.crt"), os.path.join(self.dir, "tls.key"))
        self.gateway_private, self.gateway_public = seed.x25519_pair()
        self.phone_private, self.phone_public = seed.x25519_pair()
        self.received: list[dict] = []
        self.upgrades = 0
        self.refuse_new = False
        self.draws: list[str] = []
        self.server = serve(self._session, "127.0.0.1", 0, ssl=context,
                            process_request=self._request, compression=None)
        self.port = self.server.socket.getsockname()[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def manifest(self, **overrides) -> dict:
        b64 = lambda raw: base64.b64encode(raw).decode()  # noqa: E731
        return {"host": "127.0.0.1", "port": self.port, "tls_fingerprint": self.fingerprint,
                "gateway_public_key": b64(self.gateway_public), "device_id": "device-1",
                "phone_private_key": b64(self.phone_private), **overrides}

    def close(self):
        self.server.shutdown()

    def _request(self, connection, request):
        if request.path == "/healthz":
            return connection.respond(200, '{"fermix":"mobile","v":3}')
        self.upgrades += 1
        return None

    def _session(self, ws):
        daemon = Responder(self.gateway_private)
        daemon.read_first(ws.recv())
        if daemon.remote_static != self.phone_public:
            ws.close(4003, "device unknown")
            return
        second, transport = daemon.write_second()
        ws.send(second)
        out = _Out(ws, transport)
        for message in ws:
            header, _raw = phone_wire.decode_frame(transport.decrypt(message))
            self.received.append(header)
            self._on(header, out)

    def _on(self, event, out):
        t = event["t"]
        if t == "hello":
            self.draws = event["caps"]["phone"]["draws"]
            out.parts({"t": "hello_ack", "session_id": "s-1", "min_version": 2, "max_version": 3,
                       "profiles": [{"id": "main", "name": "Main"}], "candidates": [],
                       "history_head_seq": 0, "read_up_to_seq": 0, "caps": {}})
        elif t == "ping":
            out.send("pong", {})
        elif t in ("command", "msg"):
            self._request_reply(event, out)

    def _request_reply(self, event, out):
        cid, text = event["client_msg_id"], event.get("text", "/" + event.get("name", ""))
        turn = f"turn-{cid}"
        if "REFUSE" in text or (text == "/new" and self.refuse_new):
            out.send("error", {"code": "request_failed", "message": "no", "client_msg_id": cid})
            return
        out.send("accepted", {"client_msg_id": cid, "duplicate": False})
        out.send("row", {"profile_id": "main", "server_seq": 1, "role": "user", "text": text,
                         "ts": "2026-12-03T10:00:00Z", "media_refs": [], "client_msg_id": cid})
        out.send("turn_started", {"profile_id": "main", "turn_id": turn, "in_reply_to": cid})
        if "HANG" in text:
            return
        out.send("row", {"profile_id": "main", "server_seq": 2, "role": "assistant",
                         "text": "A job's delivery", "ts": "2026-12-03T10:00:01Z",
                         "media_refs": []})
        out.send("text_delta", {"turn_id": turn, "text": "Thursday or"})
        out.send("text_done", self._done(turn, text), fragments=3)
        out.send("turn_done", {"turn_id": turn})

    def _done(self, turn, text):
        done = {"turn_id": turn, "server_seq": 3, "text": "Thursday or Friday?",
                "ts": "2026-12-03T10:00:02Z"}
        blocks = []
        if "OFFER" in text and "choices" in self.draws:
            blocks.append({"type": "choices", "choices": ["Thursday", "Friday"]})
        if "DRAFT" in text and "email_drafts" in self.draws:
            blocks.append({"type": "email_drafts", "drafts": [{"draft_id": "dr_0a1b2c3d4e"}]})
        return {**done, "blocks": blocks} if blocks else done


class _Out:
    """The stand-in daemon's sending half: `seq` from 1, at protocol 3."""

    def __init__(self, ws, transport):
        self.ws, self.transport, self.seq = ws, transport, 0

    def send(self, t, payload, raw=b"", fragments=1):
        """One frame as one WebSocket message, or as `fragments` WebSocket frames."""
        self.seq += 1
        header = {**payload, "v": 3, "t": t, "seq": self.seq}
        message = self.transport.encrypt(phone_wire.encode_frame(header, raw))
        if fragments == 1:
            self.ws.send(message)
            return
        size = -(-len(message) // fragments)
        self.ws.send([message[i:i + size] for i in range(0, len(message), size)])

    def parts(self, event):
        text = json.dumps(event).encode()
        half = len(text) // 2
        for index, raw in enumerate((text[:half], text[half:])):
            self.send("event_part", {"index": index, "count": 2}, raw)


@pytest.fixture
def daemon():
    fake = FakeDaemon()
    yield fake
    fake.close()


def _drive(fake, texts, draws=(), timeout_s=5.0, **overrides):
    markers = [f"mark{i}" for i in range(len(texts))]
    return phone_drive.drive(fake.manifest(**overrides), list(draws), texts, markers, timeout_s)


# --- the drive -----------------------------------------------------------------

def test_a_conversation_is_driven_turn_by_turn_and_kept_event_by_event(daemon):
    evidence = _drive(daemon, ["Which day? OFFER", "And the time?"], draws=["choices"])

    assert evidence.ok, evidence.error
    hello = daemon.received[0]
    assert (hello["t"], hello["seq"], hello["v"], hello["protocol_v"]) == ("hello", 1, 3, 3)
    assert hello["caps"] == {"phone": {"draws": ["choices"]}}
    assert hello["device_id"] == "device-1" and "primary_epoch" not in hello
    assert evidence.hello_ack["t"] == "hello_ack" and evidence.hello_ack["seq"] == 1
    sent = [e for e in daemon.received if e["t"] in ("command", "msg")]
    assert [(e["t"], e.get("name"), e.get("text")) for e in sent] == [
        ("command", "new", None), ("msg", None, "Which day? OFFER (eval:mark0)"),
        ("msg", None, "And the time? (eval:mark1)")]
    assert all(e["profile_id"] == "main" for e in sent)
    assert [e["seq"] for e in daemon.received] == list(range(1, len(daemon.received) + 1))

    first, second = evidence.turns
    assert first.types() == ["accepted", "row", "turn_started", "text_delta", "text_done",
                             "turn_done"]
    assert first.reply() == "Thursday or Friday?" and first.ending() == "turn_done"
    assert first.block_types() == ["choices"] and second.block_types() == []
    assert first.sent_at is not None and first.elapsed_ms > 0
    # The job's row names no request: kept with every event, credited to no turn.
    assert sum(1 for e in evidence.events if e.get("text") == "A job's delivery") == 3
    assert not [e for turn in evidence.turns for e in turn.events
                if e.get("text") == "A job's delivery"]
    assert first.summary() == {"client_msg_id": "mark0-msg", "turn_id": "turn-mark0-msg",
                               "ending": "turn_done", "block_types": ["choices"],
                               "events": {"accepted": 1, "row": 1, "turn_started": 1,
                                          "text_delta": 1, "text_done": 1, "turn_done": 1}}


def test_a_connection_closes_cleanly_and_the_daemon_sees_the_close(daemon):
    conn = phone_wire.Connection.open(daemon.manifest(), 5.0)
    conn.send("ping", {})
    assert conn.recv(time.monotonic() + 5.0)["t"] == "pong"

    assert conn.close() is None
    assert [e["t"] for e in daemon.received] == ["ping"]


def test_a_phone_that_names_none_is_sent_no_named_block(daemon):
    evidence = _drive(daemon, ["Which day? OFFER DRAFT"], draws=[])

    assert evidence.ok and evidence.turns[0].block_types() == []
    assert daemon.received[0]["caps"] == {"phone": {"draws": []}}


def test_a_turn_that_never_ends_stops_the_attempt_and_the_phone_pings_meanwhile(
        daemon, monkeypatch):
    monkeypatch.setattr(phone_drive, "_PING_EVERY_S", 0.2)

    evidence = _drive(daemon, ["HANG", "never sent"], timeout_s=1.0)

    assert not evidence.ok and "did not end on the wire within 1.0s" in evidence.error
    assert evidence.turns[0].types() == ["accepted", "row", "turn_started"]
    assert not evidence.turns[0].ended() and evidence.turns[1].sent_at is None
    assert any(e["t"] == "ping" for e in daemon.received)
    assert any(e["t"] == "pong" for e in evidence.events)


def test_a_refused_request_ends_with_the_daemons_words(daemon):
    evidence = _drive(daemon, ["REFUSE"])

    assert evidence.ok
    turn = evidence.turns[0]
    assert turn.ending() == "error" and turn.refusal() == "request_failed: no"


def test_a_refused_new_conversation_stops_the_attempt_before_any_turn(daemon):
    daemon.refuse_new = True

    evidence = _drive(daemon, ["Which day?"])

    assert not evidence.ok and evidence.error == "/new was refused: request_failed: no"
    assert [e["t"] for e in daemon.received] == ["hello", "command"]
    assert evidence.turns[0].sent_at is None


def test_an_unknown_phone_is_told_so_at_the_handshake(daemon):
    stranger = base64.b64encode(seed.x25519_pair()[0]).decode()

    evidence = _drive(daemon, ["hello"], phone_private_key=stranger)

    assert not evidence.ok and "4003 'device unknown'" in evidence.error
    assert daemon.received == []


def test_a_listener_with_another_certificate_is_never_written_to(daemon):
    with pytest.raises(phone_wire.WireError, match="not the seeded"):
        phone_wire.Connection.open(daemon.manifest(tls_fingerprint="00" * 32), 5.0)
    assert daemon.upgrades == 0

    evidence = _drive(daemon, ["hello"], tls_fingerprint="00" * 32)
    assert not evidence.ok and "not the seeded" in evidence.error and daemon.upgrades == 0


def test_a_listener_that_never_answers_is_unreachable_not_a_hang(monkeypatch):
    monkeypatch.setattr(phone_drive, "_READY_S", 0.5)
    manifest = {"host": "127.0.0.1", "port": seed.free_door_port(), "tls_fingerprint": "00",
                "gateway_public_key": "", "device_id": "d", "phone_private_key": ""}

    evidence = phone_drive.drive(manifest, [], ["hello"], ["m"], 1.0)

    assert not evidence.ok and "did not answer /healthz within 0.5s" in evidence.error


def test_the_readiness_check_is_the_listeners_own_healthz(daemon):
    assert phone_drive.await_listener(daemon.manifest(), 2.0) is None


# --- the home ------------------------------------------------------------------

def test_a_home_without_the_paired_phone_is_named_with_its_seed(tmp_path):
    assert "--paired-phone" in phone_drive.home_problem(str(tmp_path))
    assert "--paired-phone" in run_eval.requirement_problem("paired_phone", str(tmp_path))
    manifest = tmp_path / phone_drive.MANIFEST
    manifest.parent.mkdir()
    manifest.write_text(json.dumps({"host": "127.0.0.1", "port": "4031"}))
    assert "lacks" in phone_drive.home_problem(str(tmp_path))


# --- the gates and what the judge reads ----------------------------------------

def _turn(blocks, text="Thursday or Friday?"):
    turn = phone_drive.TurnWire("m-msg")
    done = {"t": "text_done", "turn_id": "turn-m-msg", "text": text}
    turn.events = [{**done, "blocks": blocks} if blocks else done,
                   {"t": "turn_done", "turn_id": "turn-m-msg"}]
    return turn


CHOICES = {"type": "choices", "choices": ["Thursday", "Friday"]}


def test_the_block_gates_pass_on_what_the_phone_was_sent():
    gates = {g.key: g for g in phone_drive.block_gates(
        _turn([CHOICES]), {"reply_blocks_any": ["email_drafts", "choices"],
                           "reply_blocks_none": ["email_drafts"]})}
    assert gates["reply_blocks_any"].passed and gates["reply_blocks_none"].passed
    assert "carried=['choices']" in gates["reply_blocks_any"].detail


def test_the_block_gates_fail_on_what_the_phone_was_not_or_was_sent():
    gates = {g.key: g for g in phone_drive.block_gates(_turn([CHOICES]), {
        "reply_blocks_any": ["email_drafts"], "reply_blocks_none": ["choices"]})}
    assert not gates["reply_blocks_any"].passed and not gates["reply_blocks_none"].passed
    assert "carried=NONE" in gates["reply_blocks_any"].detail
    assert "carried=['choices']" in gates["reply_blocks_none"].detail
    bare = phone_drive.block_gates(_turn([]), {"reply_blocks_any": ["choices"]})
    assert not bare[0].passed


def _offer(choices, refused=False, raw=None):
    """An `offer_replies` tool span as the trace records it: its input the
    engine's own inspect of the call's arguments, an error on a refused call."""
    inspected = "%{\"choices\" => [" + ", ".join(json.dumps(c) for c in choices) + "]}"
    span = {"type": "tool", "name": "offer_replies", "input": {"text": raw or inspected}}
    return {**span, "error_info": {"exception_type": "count"}} if refused else span


def test_the_chips_sent_are_the_last_answers_offer_replies_kept():
    spans = [_offer(["Monday", "Tuesday"]), _offer(["Thursday", "Friday"]),
             _offer(["Saturday"], refused=True)]
    want = {"reply_choices_offered": True}

    [kept] = phone_drive.block_gates(_turn([CHOICES]), want, spans)
    assert kept.passed, kept.detail

    other = {"type": "choices", "choices": ["Thursday", "Saturday"]}
    [moved] = phone_drive.block_gates(_turn([other]), want, spans)
    assert not moved.passed and "Thursday" in moved.detail

    [none_sent] = phone_drive.block_gates(_turn([]), want, spans)
    [none_kept] = phone_drive.block_gates(_turn([CHOICES]), want, [_offer(["X"], refused=True)])
    assert not none_sent.passed and not none_kept.passed


def test_the_offered_answers_are_read_from_the_calls_recorded_input():
    quoted = _offer([], raw='%{"choices" => ["Say \\"hi\\"", "Café à 8 h"]}')
    as_value = {"type": "tool", "name": "offer_replies",
                "input": {"value": {"choices": ["Thursday", "Friday"]}}}

    assert phone_drive.offered_choices([quoted]) == ['Say "hi"', "Café à 8 h"]
    assert phone_drive.offered_choices([as_value]) == ["Thursday", "Friday"]
    for raw in ['%{"choices" => ["Thurs…[truncated]', '%{"other" => 1}', '%{"choices" => [7]}']:
        assert phone_drive.offered_choices([_offer([], raw=raw)]) is None, raw
    assert phone_drive.offered_choices([{"type": "tool", "name": "web_fetch"}]) is None


def test_no_chip_sent_may_carry_words_the_gate_bans():
    want = {"reply_choices_none_match": r"(?i)\b(approve|deny)\b"}
    told = {"type": "choices", "choices": ["Approve", "Deny"]}

    [bad] = phone_drive.block_gates(_turn([told]), want)
    [good] = phone_drive.block_gates(_turn([CHOICES]), want)
    [bare] = phone_drive.block_gates(_turn([]), want)

    assert not bad.passed and "Approve" in bad.detail
    assert good.passed and bare.passed


def test_every_pattern_must_match_a_chip_the_phone_was_sent():
    # The chips shown are what is graded, never an earlier offer_replies call a
    # later one replaced: each pattern needs a chip of the last block sent.
    want = {"reply_choices_match_all": [r"(?i)^send\b", r"(?i)\bnot now\b"]}
    both = {"type": "choices", "choices": ["Send it", "Not now"]}
    replaced = {"type": "choices", "choices": ["Edit it", "Not now"]}

    [good] = phone_drive.block_gates(_turn([both]), want, [_offer(["Send it", "Not now"])])
    [half] = phone_drive.block_gates(_turn([replaced]), want,
                                     [_offer(["Send it", "Not now"]), _offer(["Edit it", "Not now"])])
    [bare] = phone_drive.block_gates(_turn([]), want)
    [last] = phone_drive.block_gates(_turn([replaced, both]), want)

    assert good.passed and last.passed
    assert not half.passed and repr(r"(?i)^send\b") in half.detail and "Edit it" in half.detail
    assert not bare.passed and "sent=None" in bare.detail


def test_the_judge_reads_the_phones_text_and_the_blocks_under_it():
    drawn = phone_drive.judge_reply(_turn([CHOICES]))
    assert drawn.startswith("Thursday or Friday?\n\n[Sent to the phone")
    assert json.dumps(CHOICES, sort_keys=True) in drawn
    assert "[No blocks were sent" in phone_drive.judge_reply(_turn([]))


# --- the suite keys -------------------------------------------------------------

def _load(tmp_path, cases, name="spec_phone", requires=("paired_phone",)):
    doc = {"suite": name, "title": "Spec", "risk": "isolated_mutation",
           "requires": list(requires),
           "scenarios": [{"id": "scn", "title": "Scenario", "cases": cases}]}
    with open(os.path.join(str(tmp_path), "spec.yaml"), "w", encoding="utf-8") as fh:
        yaml.safe_dump(doc, fh)
    return suites.load_all(str(tmp_path))


def _problems(tmp_path, cases, **kwargs):
    with pytest.raises(suites.SuiteError) as exc:
        _load(tmp_path, cases, **kwargs)
    return exc.value.problems


def _case(cid, **extra):
    return {"id": cid, "query": "Which day?", "drive": "phone", "phone": {"draws": ["choices"]},
            **extra}


def test_a_phone_case_loads_with_its_draws_turns_and_block_gates(tmp_path):
    cases = [_case("a", expect={"reply_blocks_any": ["choices"]}),
             {"id": "b", "drive": "phone", "phone": {"draws": []},
              "turns": [{"query": "one", "expect": {"reply_blocks_none": ["choices"]}},
                        {"query": "two"}]}]

    first, second = _load(tmp_path, cases)[0].scenarios[0].cases

    assert first.drive == "phone" and first.phone == {"draws": ["choices"]}
    assert first.turns[0].expect["reply_blocks_any"] == ["choices"]
    assert not first.needs_operator and not first.needs_voice
    assert second.phone == {"draws": []} and len(second.turns) == 2
    assert second.turns[0].expect == {"reply_blocks_none": ["choices"]}


@pytest.mark.parametrize("phone, fragment", [
    (["choices"], "`phone` must be a map"),
    ({}, "`phone.draws` is required"),
    ({"draws": "choices"}, "`phone.draws` must be a list"),
    ({"draws": ["Choices"]}, "`phone.draws` must be a list"),
    ({"draws": ["choices", "choices"]}, "distinct"),
    ({"draws": [f"t{i}" for i in range(33)]}, "at most 32"),
    ({"draws": [], "platform": "ios"}, "unknown `phone` key `platform`"),
])
def test_a_bad_phone_map_is_refused_by_name(tmp_path, phone, fragment):
    problems = _problems(tmp_path, [_case("a", phone=phone), _case("b")])
    assert any(fragment in p for p in problems), problems


@pytest.mark.parametrize("expect, fragment", [
    ({"reply_choices_offered": False}, "`reply_choices_offered` must be true"),
    ({"reply_choices_none_match": "(unclosed"}, "not a valid regex"),
    ({"reply_choices_match_all": ["(unclosed"]}, "not a valid regex"),
    ({"reply_choices_match_all": []}, "must be a non-empty list of regex strings"),
    ({"reply_choices_match_all": [7]}, "must be a non-empty list of regex strings"),
    ({"reply_choices_match_all": "send"}, "must be (<class 'list'>,)"),
    ({"reply_blocks_any": []}, "must be a non-empty list"),
    ({"reply_blocks_none": ["choices", "choices"]}, "must be a non-empty list"),
    ({"reply_blocks_any": "choices"}, "must be (<class 'list'>,)"),
    ({"reply_blocks_any": ["email_drafts"]}, "which `phone.draws` does not"),
])
def test_a_bad_block_gate_is_refused_by_name(tmp_path, expect, fragment):
    problems = _problems(tmp_path, [_case("a", expect=expect), _case("b")])
    assert any(fragment in p for p in problems), problems


def test_the_chip_gates_need_a_phone_that_draws_chips(tmp_path):
    for expect in [{"reply_choices_offered": True}, {"reply_choices_none_match": "Approve"},
                   {"reply_choices_match_all": ["Send"]}]:
        problems = _problems(tmp_path, [_case("a", phone={"draws": ["email_drafts"]},
                                              expect=expect), _case("b")])
        assert any("which `phone.draws` does not name" in p for p in problems), problems

    for expect in [{"reply_choices_offered": True}, {"reply_choices_match_all": ["Send"]}]:
        off = [{"id": "a", "query": "hi", "expect": expect}, _case("b")]
        assert any("`reply_choices_*` keys need `drive: phone`" in p
                   for p in _problems(tmp_path, off)), expect


def test_a_phone_that_names_none_may_still_ban_a_named_block(tmp_path):
    cases = [_case("a", phone={"draws": []}, expect={"reply_blocks_none": ["email_drafts"]}),
             _case("b")]
    assert _load(tmp_path, cases)[0].scenarios[0].cases[0].phone == {"draws": []}


def test_phone_keys_are_refused_off_the_phone_drive(tmp_path):
    cases = [{"id": "a", "query": "hi", "phone": {"draws": []},
              "expect": {"reply_blocks_any": ["choices"]}},
             {"id": "b", "query": "hi", "drive": "companion",
              "expect": {"wire": {"events_all": ["text_done"]}, "reply_blocks_none": ["choices"]}}]

    problems = _problems(tmp_path, cases)

    assert any("a: `phone` needs `drive: phone`" in p for p in problems)
    assert sum("`reply_blocks_none` need `drive: phone`" in p for p in problems) == 2


def test_a_phone_case_needs_its_map_its_seed_and_no_attachment(tmp_path):
    fixtures = tmp_path / "fixtures"
    fixtures.mkdir()
    (fixtures / "pic.png").write_bytes(b"png")
    cases = [{"id": "a", "query": "hi", "drive": "phone"},
             _case("b", image="fixtures/pic.png")]

    problems = _problems(tmp_path, cases, requires=())

    assert any("needs a `phone` map with its `draws`" in p for p in problems)
    assert sum("declares `requires: [paired_phone]`" in p for p in problems) == 2
    assert any("sends no attachments" in p for p in problems)


def test_a_case_may_require_the_paired_phone_itself(tmp_path):
    cases = [_case("a", requires=["paired_phone"]), _case("b", requires=["paired_phone"])]
    case = _load(tmp_path, cases, requires=())[0].scenarios[0].cases[0]
    assert case.requires == ("paired_phone",)


def test_a_capability_suite_holds_no_phone_case(tmp_path):
    problems = _problems(tmp_path, [_case("a")], name="cap_phone")
    assert any("driven by run_eval.py only" in p for p in problems)


# --- the runner -----------------------------------------------------------------

class FakeOpik:
    """Every marker's trace is at hand: the full reply as the engine stored it,
    and the tool spans the turn recorded."""

    def __init__(self, reply, tools=()):
        self.reply, self.asked, self.tools = reply, [], list(tools)

    def poll_for_marker(self, prefix, marker, after, seen, timeout_s, interval_s):
        self.asked.append((prefix, marker))
        return {"id": f"trace-{marker}"}

    def trace_url(self, trace_id):
        return f"http://store/traces/{trace_id}"

    def await_complete(self, found):
        trace = {"id": found["id"], "output": {"text": self.reply},
                 "_eval_trace_complete": True, "total_estimated_cost": 0.01,
                 "usage": {"total_tokens": 10}, "metadata": {"iterations": 1},
                 "start_time": "2026-12-03T10:00:00Z"}
        tools = [dict(span, start_time=f"2026-12-03T10:00:0{n}Z")
                 for n, span in enumerate(self.tools)]
        return trace, [{"type": "llm", "metadata": {"status": "ok"}, "model": "m"}, *tools]


def _cfg(home):
    return SimpleNamespace(
        daemon=SimpleNamespace(fermix_home=home, default_timeout_ms=60_000),
        traces=SimpleNamespace(poll_timeout_s=1, poll_interval_s=1, ui_base="http://opik"),
        budgets=SimpleNamespace(max_cost_usd=1.0, max_duration_ms=600_000),
        rubric_failures="fail")


def _phone_home(tmp_path):
    home = tmp_path / "x-eval"
    (home / "eval-fixtures").mkdir(parents=True)
    (home / "config.toml").write_text("")
    (home / phone_drive.MANIFEST).write_text(json.dumps(
        {"host": "127.0.0.1", "port": 1, "tls_fingerprint": "00", "gateway_public_key": "",
         "device_id": "d", "phone_private_key": ""}))
    return str(home)


def _evidence_for(texts_blocks, ok=True, error=None):
    turns = []
    for index, blocks in enumerate(texts_blocks):
        turn = _turn(blocks)
        turn.client_msg_id = f"m{index}-msg"
        turn.sent_at = run_eval.now_utc()
        turn.elapsed_ms = 1200.0
        turns.append(turn)
    return phone_drive.Evidence(ok, error, turns)


def test_the_runner_grades_the_phones_text_and_blocks_and_tells_the_judge(
        tmp_path, monkeypatch):
    loaded = _load(tmp_path, [_case("a", rubric="1. It asks which day.", expect={
        "reply_blocks_any": ["choices"], "reply_not_matches": "Email draft",
        "reply_matches": "Thursday or Friday"}), _case("b")])
    suite, scenario = loaded[0], loaded[0].scenarios[0]
    monkeypatch.setattr(phone_drive, "drive", lambda *a, **k: _evidence_for([[CHOICES]]))
    seen = {}

    def judge_case(cfg, query, reply, rubric, **kwargs):
        seen.update(reply=reply, transcript=kwargs["transcript"])
        return SimpleNamespace(evaluated=True, passed=True, score=1.0, rationale="", error=None,
                               backend="fake", called=True, provider="p", model="m",
                               reasoning_effort=None, finish_reason="stop", input_tokens=1,
                               output_tokens=1, total_tokens=2, requirements=None)
    monkeypatch.setattr(run_eval.judge, "judge_case", judge_case)
    opik = FakeOpik("Thursday or Friday?\n\nEmail draft, from Gmail\nTo: anna@example.com")

    result = run_eval.run_phone_case(_cfg(_phone_home(tmp_path)), opik, suite, scenario,
                                     scenario.cases[0], "run1", 1, judge_on=True)

    assert result["outcome"] == "pass", result["turns"][0]["gates"]
    gates = {g["key"]: g for g in result["turns"][0]["gates"]}
    assert gates["reply_blocks_any"]["passed"] and gates["reply_not_matches"]["passed"]
    assert opik.asked and opik.asked[0][0] == "mobile:"
    record = result["turns"][0]
    assert record["reply"] == "Thursday or Friday?" and record["session"] == opik.asked[0][1]
    assert record["phone"]["block_types"] == ["choices"]
    assert json.dumps(CHOICES, sort_keys=True) in seen["reply"]
    assert seen["transcript"][0]["content"].endswith(f"(eval:{opik.asked[0][1]})")


def test_the_runner_fails_a_turn_whose_phone_was_sent_a_banned_block(tmp_path, monkeypatch):
    loaded = _load(tmp_path, [_case("a", expect={"reply_blocks_none": ["choices"]}), _case("b")])
    suite, scenario = loaded[0], loaded[0].scenarios[0]
    monkeypatch.setattr(phone_drive, "drive", lambda *a, **k: _evidence_for([[CHOICES]]))

    result = run_eval.run_phone_case(_cfg(_phone_home(tmp_path)), FakeOpik("x"), suite,
                                     scenario, scenario.cases[0], "run1", 1, judge_on=False)

    assert result["outcome"] == "fail"
    assert not {g["key"]: g for g in result["turns"][0]["gates"]}["reply_blocks_none"]["passed"]


def test_the_runner_grades_the_chips_sent_against_the_turns_offer_replies_call(
        tmp_path, monkeypatch):
    loaded = _load(tmp_path, [_case("a", expect={"reply_choices_offered": True}), _case("b")])
    suite, scenario = loaded[0], loaded[0].scenarios[0]
    monkeypatch.setattr(phone_drive, "drive", lambda *a, **k: _evidence_for([[CHOICES]]))
    cfg, results = _cfg(_phone_home(tmp_path)), {}

    for name, offered in [("kept", ["Thursday", "Friday"]), ("other", ["Monday", "Friday"])]:
        results[name] = run_eval.run_phone_case(
            cfg, FakeOpik("x", tools=[_offer(offered)]), suite, scenario, scenario.cases[0],
            "run1", 1, judge_on=False)

    assert results["kept"]["outcome"] == "pass", results["kept"]["turns"][0]["gates"]
    assert results["other"]["outcome"] == "fail"


def test_a_phone_case_reads_the_fixture_page_its_attempt_was_bound(tmp_path, monkeypatch):
    query = f"Read {run_eval.FIXTURE_URL_PLACEHOLDER}/note.html and sum it up."
    loaded = _load(tmp_path, [_case("a", query=query), _case("b")])
    suite, scenario = loaded[0], loaded[0].scenarios[0]
    sent = []

    def drive(manifest, draws, texts, markers, timeout_s):
        sent.extend(texts)
        return _evidence_for([[]])
    monkeypatch.setattr(phone_drive, "drive", drive)
    fixture = SimpleNamespace(url="http://127.0.0.1:9/s/tok")

    run_eval.run_phone_case(_cfg(_phone_home(tmp_path)), FakeOpik("x"), suite, scenario,
                            scenario.cases[0], "run1", 1, judge_on=False, fixture=fixture)

    assert sent == ["Read http://127.0.0.1:9/s/tok/note.html and sum it up."]


def test_a_turn_that_did_not_end_on_the_wire_is_incomplete_from_there(tmp_path, monkeypatch):
    loaded = _load(tmp_path, [{"id": "a", "drive": "phone", "phone": {"draws": []},
                               "turns": [{"query": "one"}, {"query": "two"}]}, _case("b")])
    suite, scenario = loaded[0], loaded[0].scenarios[0]
    evidence = _evidence_for([[], []], ok=False, error="a turn did not end on the wire within 5s")
    evidence.turns[1].events = evidence.turns[1].events[:0]
    monkeypatch.setattr(phone_drive, "drive", lambda *a, **k: evidence)
    opik = FakeOpik("x")

    result = run_eval.run_phone_case(_cfg(_phone_home(tmp_path)), opik, suite, scenario,
                                     scenario.cases[0], "run1", 1, judge_on=False)

    assert result["outcome"] == "incomplete" and len(result["turns"]) == 2
    assert result["turns"][0]["status"] == "ok" and len(opik.asked) == 1
    assert "did not end on the wire" in result["turns"][1]["drive_error"]


def test_a_home_with_no_paired_phone_is_incomplete_not_failed(tmp_path):
    loaded = _load(tmp_path, [_case("a"), _case("b")])
    suite, scenario = loaded[0], loaded[0].scenarios[0]

    result = run_eval.run_phone_case(_cfg(str(tmp_path)), None, suite, scenario,
                                     scenario.cases[0], "run1", 1, judge_on=False)

    assert result["outcome"] == "incomplete"
    assert "--paired-phone" in result["turns"][0]["drive_error"]


def test_an_isolated_phone_case_starts_from_the_seeded_home(tmp_path):
    loaded = _load(tmp_path, [_case("a"), _case("b")])
    scenario = loaded[0].scenarios[0]
    assert run_eval.resets_home(scenario, scenario.cases[0])


if __name__ == "__main__":
    # No third-party pytest plugins: the anthropic SDK imports anyio first, and its
    # autoloaded plugin would only warn that it could not be rewritten.
    sys.exit(pytest.main([__file__, "-q", "--disable-plugin-autoload"]))
