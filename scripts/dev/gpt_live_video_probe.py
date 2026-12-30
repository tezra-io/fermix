#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["aiortc>=1.9", "websockets>=13", "pillow>=10", "numpy>=1.26"]
# ///
"""Measure what GPT-Live-1.2 does with a picture before the engine relies on it (M117 Stage 0).

Speaks to OpenAI's Live API directly, the way the engine would: client
delegation, `store: false`, synthetic speech from macOS `say`, the fixture
labels under `benchmark/suites/fixtures/` as the picture. Every server event is
recorded with audio replaced by its size, and each scenario writes its own
`events.jsonl` under `--out`.

Scenarios (`--only` picks some; all run by default):

  ws_audio     gpt-live-1.2 on the WebSocket the engine already holds (Stage 1):
               the session starts with the engine's exact `session.start` and
               answers a spoken question.
  voices       Which of OpenAI's newer voices each Live model accepts on the
               WebSocket (each session closes at `session.started`).
  codecs       The SDP answer to a WebRTC offer that lists every audio and video
               codec aiortc can send: what OpenAI accepts.
  see_stills   A WebRTC session whose video line shows a still picture one frame
               a second, as a helper fed by the apps' stills would: does the voice
               read the label, and how soon does it read a new one?
  see_video    The same at 15 frames a second.
  handoff      A hand-off raised while the picture is shared: does the
               delegation event carry anything about the picture?
  old_model    A video offer to gpt-live-1.1: the words of the refusal.
  bare_offer   The offer a helper beside the engine would make: no data channel,
               the session's text input carrying a greeting as the engine's
               does. Does OpenAI take it, and does the voice greet?

Each checker is proven to fail on a deliberately broken record first
(`--self-test`, which spends nothing). A live run costs money: about $0.05 a
minute of audio session and $0.07 with video, and each WebRTC session is billed
at least 15 seconds at creation. All scenarios together stay well under a dollar.

Usage:
    uv run scripts/dev/gpt_live_video_probe.py --self-test
    OPENAI_API_KEY=... uv run scripts/dev/gpt_live_video_probe.py --out /tmp/gpt-live-probe
"""

import argparse
import asyncio
import base64
import fractions
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
import wave
from pathlib import Path

SESSIONS_URL = "https://api.openai.com/v1/live/sessions"
WS_URL = "wss://api.openai.com/v1/live/sessions"
ATTACH_URL = "wss://api.openai.com/v1/live/sessions/{id}/attach"
MODEL = "gpt-live-1.2"
OLD_MODEL = "gpt-live-1.1"
LIVE_MODELS = ["gpt-live-1.2", "gpt-live-1.1", "gpt-live-1"]
NEW_VOICES = ["halo", "pearl", "aabha"]
WS_RATE = 24_000
RTC_RATE = 48_000
FRAME_MS = 20
FIXTURES = Path(__file__).resolve().parents[2] / "benchmark" / "suites" / "fixtures"

INSTRUCTIONS = """You are the owner's voice companion.
When the owner shares a camera, you can see it: answer questions about what it shows yourself, briefly, and read any text on it exactly.
Hand off anything that needs an action, such as sending a message or booking something, to your backend.
Keep every reply to one or two short sentences."""

SHARING_ON = "Sharing has started. Use new frames to describe the current view. Don't announce this change."
SHARING_OFF = ("The camera is off. Treat earlier images as history. If asked what's visible now, "
               "say you have no live view. Don't announce this change.")

SAYINGS = {
    "hello": "Hi. In one short sentence, what can you help me with?",
    "label": "What does the label I'm holding up say?",
    "label_now": "And what does it say now?",
    "send": "Please email this label to my sister Wren.",
}


def log(message: str) -> None:
    print(f"[{time.strftime('%H:%M:%S')}] {message}", flush=True)


# ---------------------------------------------------------------- the record

class Record:
    """Every event one scenario saw, in order, with audio replaced by its size."""

    def __init__(self, name: str):
        self.name = name
        self.started = time.monotonic()
        self.events: list[dict] = []

    def add(self, source: str, event) -> None:
        kept = dict(event) if isinstance(event, dict) else {"raw": event}
        for field in ("audio", "delta"):
            value = kept.get(field)
            if kept.get("type", "").endswith(("audio.append", "audio.delta")) and isinstance(value, str):
                kept[field] = f"<{len(value)} base64 chars>"
        kept["_source"] = source
        kept["_t_ms"] = round((time.monotonic() - self.started) * 1000)
        self.events.append(kept)

    def of(self, kind: str) -> list[dict]:
        return [event for event in self.events if event.get("type") == kind]

    def assistant_text(self, after_ms: int = 0, until_ms: int | None = None) -> str:
        return "".join(event.get("delta", "") for event in self.of("session.output_transcript.delta")
                       if event["_t_ms"] >= after_ms and (until_ms is None or event["_t_ms"] < until_ms))

    def write(self, out: Path) -> None:
        folder = out / self.name
        folder.mkdir(parents=True, exist_ok=True)
        with (folder / "events.jsonl").open("w") as handle:
            for event in self.events:
                handle.write(json.dumps(event) + "\n")


# ---------------------------------------------------------------- checkers

def check_ws_audio(record: Record) -> tuple[bool, str]:
    started = record.of("session.started")
    errors = record.of("error")
    said = record.assistant_text()
    if errors:
        return False, f"error: {errors[0].get('error')}"
    if not started:
        return False, "no session.started"
    if not said.strip():
        return False, "started, but no assistant transcript"
    return True, f"started as {started[0].get('session', {}).get('model')}; said {said[:120]!r}"


def check_voices(results: dict) -> tuple[bool, str]:
    if not results:
        return False, "no voice was tried"
    refused = {key: value for key, value in results.items() if value != "started"}
    summary = ", ".join(f"{key}={value}" for key, value in results.items())
    return (not refused, summary)


def check_codecs(answer_sdp: str) -> tuple[bool, str]:
    sections = parse_sdp(answer_sdp)
    audio = sections.get("audio", {})
    video = sections.get("video", {})
    if not audio.get("codecs"):
        return False, "the answer accepts no audio codec"
    if not video.get("codecs") or video.get("port") == "0":
        return False, f"the answer refuses video (port {video.get('port')}); audio {audio.get('codecs')}"
    return True, (f"audio {audio['codecs']} ({audio.get('direction')}); "
                  f"video {video['codecs']} ({video.get('direction')})")


def check_sees(record: Record, marks: dict) -> tuple[bool, str]:
    first = record.assistant_text(marks.get("label", 0), marks.get("label_now"))
    second = record.assistant_text(marks.get("label_now", 10**9))
    seen_alpha = re.search(r"(?i)alpha", first) is not None
    seen_bravo = re.search(r"(?i)bravo", second) is not None
    detail = f"first answer {first[:100]!r}; after the switch {second[:100]!r}"
    return (seen_alpha and seen_bravo, detail)


def check_handoff(record: Record) -> tuple[bool, str]:
    created = record.of("session.delegation.created")
    if not created:
        return False, "no delegation was raised"
    keys = sorted(created[0].get("delegation", {}).keys())
    text = json.dumps(created[0])
    pictured = re.search(r"(?i)image|frame|video|jpeg|png", text) is not None
    return (not pictured, f"delegation keys {keys}; picture fields {'present' if pictured else 'absent'}")


def check_old_model(status: int, body: str) -> tuple[bool, str]:
    if 200 <= status < 300:
        return False, f"{status}: the older model accepted a video offer"
    return True, f"{status}: {body[:300]}"


def check_bare_offer(record: Record) -> tuple[bool, str]:
    responses = record.of("http.response")
    if not responses or not 200 <= responses[0].get("status", 0) < 300:
        return False, f"refused: {responses[0] if responses else 'no response'}"
    if not record.of("session.started"):
        return False, "accepted, but no session.started on the sideband"
    said = record.assistant_text()
    if not said.strip():
        return False, "started, but the voice said nothing to its greeting"
    return True, f"started without a data channel; greeted {said[:100]!r}"


def parse_sdp(sdp: str) -> dict:
    """Per media kind: its port, direction and the codec names it lists."""
    sections: dict = {}
    current = None
    for line in sdp.splitlines():
        if line.startswith("m="):
            kind, port = line[2:].split(" ")[:2]
            current = sections.setdefault(kind, {"port": port, "codecs": [], "direction": None})
        elif current is not None and line.startswith("a=rtpmap:"):
            name = line.split(" ", 1)[1].split("/")[0]
            if name not in current["codecs"] and name not in ("rtx", "red", "ulpfec"):
                current["codecs"].append(name)
        elif current is not None and line[2:] in ("sendrecv", "sendonly", "recvonly", "inactive"):
            current["direction"] = line[2:]
    return sections


def self_test() -> int:
    """Each checker must fail on a broken record before a live run is believed."""
    failures = []

    empty = Record("t")
    if check_ws_audio(empty)[0]:
        failures.append("ws_audio passed with no events")
    silent = Record("t")
    silent.add("ws", {"type": "session.started", "session": {"id": "s", "model": MODEL}})
    if check_ws_audio(silent)[0]:
        failures.append("ws_audio passed with no transcript")

    if check_voices({"gpt-live-1/halo": "error: invalid voice"})[0]:
        failures.append("voices passed with a refusal")

    refused_video = "m=audio 9 UDP\r\na=rtpmap:111 opus/48000/2\r\nm=video 0 UDP\r\na=rtpmap:96 VP8/90000\r\n"
    if check_codecs(refused_video)[0]:
        failures.append("codecs passed with video refused")

    blind = Record("t")
    blind.add("rtc", {"type": "session.output_transcript.delta", "delta": "I can't see anything."})
    if check_sees(blind, {"label": 0, "label_now": 5})[0]:
        failures.append("sees passed without reading the label")
    stale = Record("t")
    stale.add("rtc", {"type": "session.output_transcript.delta", "delta": "It says ALPHA 42."})
    stale.events[-1]["_t_ms"] = 10
    stale.add("rtc", {"type": "session.output_transcript.delta", "delta": "Still ALPHA."})
    stale.events[-1]["_t_ms"] = 9000
    if check_sees(stale, {"label": 0, "label_now": 5000})[0]:
        failures.append("sees passed when the new label was never read")

    if check_handoff(Record("t"))[0]:
        failures.append("handoff passed with no delegation")
    pictured = Record("t")
    pictured.add("rtc", {"type": "session.delegation.created",
                         "delegation": {"id": "d", "target": "client", "images": ["x"]}})
    if check_handoff(pictured)[0]:
        failures.append("handoff passed with a picture field")

    if check_old_model(201, "{}")[0]:
        failures.append("old_model passed when the offer was accepted")

    refused_bare = Record("t")
    refused_bare.add("http", {"type": "http.response", "status": 400, "body": "no data channel"})
    if check_bare_offer(refused_bare)[0]:
        failures.append("bare_offer passed when the offer was refused")
    mute_bare = Record("t")
    mute_bare.add("http", {"type": "http.response", "status": 201, "body": {}})
    mute_bare.add("sideband", {"type": "session.started", "session": {"id": "s"}})
    if check_bare_offer(mute_bare)[0]:
        failures.append("bare_offer passed when the voice never greeted")

    for failure in failures:
        print(f"FAIL {failure}")
    print("self-test:", "ok" if not failures else f"{len(failures)} checker(s) do not fail")
    return 1 if failures else 0


# ---------------------------------------------------------------- fixtures

def make_clips(rate: int) -> dict[str, bytes]:
    """PCM16 mono at `rate` for each saying, from macOS `say`."""
    clips = {}
    with tempfile.TemporaryDirectory() as folder:
        for key, text in SAYINGS.items():
            aiff = Path(folder) / f"{key}.aiff"
            wav = Path(folder) / f"{key}.wav"
            subprocess.run(["say", "-v", "Samantha", "-o", str(aiff), text], check=True)
            subprocess.run(["afconvert", "-f", "WAVE", "-d", f"LEI16@{rate}", "-c", "1",
                            str(aiff), str(wav)], check=True)
            with wave.open(str(wav)) as handle:
                clips[key] = handle.readframes(handle.getnframes())
    return clips


def picture(name: str):
    from PIL import Image
    import numpy

    image = Image.open(FIXTURES / name).convert("RGB").resize((640, 320))
    return numpy.asarray(image)


# ---------------------------------------------------------------- the WebSocket

async def ws_session(api_key: str, record: Record, model: str, voice: str,
                     clips: list[tuple[str, bytes]] | None, linger_s: float, marks: dict) -> None:
    import websockets

    headers = {"Authorization": f"Bearer {api_key}"}
    async with websockets.connect(WS_URL, additional_headers=headers, max_size=2**24) as socket:
        start = {"type": "session.start", "event_id": "ev_start", "session": {
            "model": model, "instructions": INSTRUCTIONS,
            "audio": {"format": {"type": "audio/pcm", "rate": WS_RATE}, "output": {"voice": voice}},
            "delegation": {"type": "client"}, "store": False}}
        await socket.send(json.dumps(start))
        reader = asyncio.create_task(read_ws(socket, record))
        started = await wait_for(record, ("session.started", "error"), 10)
        if clips and started == "session.started":
            for key, pcm in clips:
                marks[key] = round((time.monotonic() - record.started) * 1000)
                await stream_ws_audio(socket, pcm + bytes(WS_RATE * 2 * 3))
            await asyncio.sleep(linger_s)
        await socket.send(json.dumps({"type": "session.close", "event_id": "ev_close"}))
        await wait_for(record, ("session.closed",), 10)
        reader.cancel()


async def read_ws(socket, record: Record) -> None:
    async for message in socket:
        record.add("ws", json.loads(message))


async def stream_ws_audio(socket, pcm: bytes) -> None:
    step = WS_RATE * 2 // 10
    for offset in range(0, len(pcm), step):
        chunk = pcm[offset:offset + step]
        await socket.send(json.dumps({"type": "session.input_audio.append",
                                      "audio": base64.b64encode(chunk).decode()}))
        await asyncio.sleep(0.1)


async def wait_for(record: Record, kinds: tuple, timeout_s: float) -> str | None:
    deadline = time.monotonic() + timeout_s
    seen = 0
    while time.monotonic() < deadline:
        for event in record.events[seen:]:
            if event.get("type") in kinds:
                return event["type"]
        seen = len(record.events)
        await asyncio.sleep(0.05)
    return None


# ---------------------------------------------------------------- WebRTC

def media_tracks():
    """Audio from queued clips (silence between), video from the current picture."""
    import av
    import numpy
    from aiortc import MediaStreamTrack

    class Mic(MediaStreamTrack):
        kind = "audio"

        def __init__(self):
            super().__init__()
            self.queue = bytearray()
            self.samples = 0
            self.begun = None

        def say(self, pcm: bytes) -> None:
            self.queue.extend(pcm)

        async def recv(self):
            per_frame = RTC_RATE * FRAME_MS // 1000
            if self.begun is None:
                self.begun = time.monotonic()
            wait = self.begun + self.samples / RTC_RATE - time.monotonic()
            if wait > 0:
                await asyncio.sleep(wait)
            chunk = bytes(self.queue[:per_frame * 2])
            del self.queue[:per_frame * 2]
            chunk = chunk.ljust(per_frame * 2, b"\x00")
            frame = av.AudioFrame.from_ndarray(
                numpy.frombuffer(chunk, dtype=numpy.int16).reshape(1, -1), format="s16", layout="mono")
            frame.sample_rate = RTC_RATE
            frame.pts = self.samples
            frame.time_base = fractions.Fraction(1, RTC_RATE)
            self.samples += per_frame
            return frame

    class Camera(MediaStreamTrack):
        kind = "video"

        def __init__(self, fps: float, image):
            super().__init__()
            self.fps = fps
            self.image = image
            self.count = 0
            self.begun = None

        async def recv(self):
            if self.begun is None:
                self.begun = time.monotonic()
            wait = self.begun + self.count / self.fps - time.monotonic()
            if wait > 0:
                await asyncio.sleep(wait)
            frame = av.VideoFrame.from_ndarray(self.image, format="rgb24")
            frame.pts = int(self.count * 90_000 / self.fps)
            frame.time_base = fractions.Fraction(1, 90_000)
            self.count += 1
            return frame

    return Mic, Camera


def post_session(api_key: str, body: dict) -> tuple[int, dict | str]:
    request = urllib.request.Request(SESSIONS_URL, data=json.dumps(body).encode(), method="POST",
                                     headers={"Authorization": f"Bearer {api_key}",
                                              "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(request, timeout=20) as response:
            return response.status, json.loads(response.read())
    except urllib.error.HTTPError as error:
        return error.code, error.read().decode(errors="replace")


GREETING = "Greet the owner in one short casual line, then listen."


def webrtc_body(model: str, sdp: str, greet: bool = False) -> dict:
    session = {"model": model, "instructions": INSTRUCTIONS, "audio": {"output": {"voice": "marin"}},
               "delegation": {"type": "client"}, "store": False}
    if greet:
        session["input"] = [{"type": "message", "role": "developer",
                             "content": [{"type": "input_text", "text": GREETING}]}]
    return {"session": session, "transport": {"type": "webrtc", "sdp": sdp}}


class RtcCall:
    """One WebRTC session: a peer connection, its data channel and a sideband."""

    def __init__(self, api_key: str, record: Record, model: str, video_fps: float | None,
                 data_channel: bool = True, greet: bool = False):
        from aiortc import RTCPeerConnection

        self.api_key = api_key
        self.record = record
        self.model = model
        self.video_fps = video_fps
        self.data_channel = data_channel
        self.greet = greet
        self.pc = RTCPeerConnection()
        Mic, Camera = media_tracks()
        self.mic = Mic()
        self.camera_class = Camera
        self.camera = None
        self.video = None
        self.channel = None
        self.sideband = None
        self.tasks: list[asyncio.Task] = []
        self.answer_sdp = ""
        self.offer_sdp = ""
        self.heard_bytes = 0
        self.heard_frames = 0
        self.silent_frames = 0

    async def offer(self) -> str:
        self.pc.addTrack(self.mic)
        if self.video_fps is not None:
            self.video = self.pc.addTransceiver("video", direction="sendonly")
        if self.data_channel:
            self.channel = self.pc.createDataChannel("oai-events")

            @self.channel.on("message")
            def on_message(message):
                self.record.add("dc", json.loads(message))

        @self.pc.on("track")
        def on_track(track):
            if track.kind == "audio":
                self.tasks.append(asyncio.create_task(self.listen(track)))

        await self.pc.setLocalDescription(await self.pc.createOffer())
        self.offer_sdp = self.pc.localDescription.sdp
        return self.offer_sdp

    async def listen(self, track) -> None:
        """Count what the voice's track delivers: frames, and frames that are silence."""
        import numpy

        while True:
            frame = await track.recv()
            samples = frame.to_ndarray()
            self.heard_frames += 1
            self.silent_frames += int(not numpy.any(numpy.abs(samples) > 64))
            self.heard_bytes += samples.nbytes

    async def open(self) -> tuple[int, dict | str]:
        from aiortc import RTCSessionDescription

        status, body = await asyncio.to_thread(post_session, self.api_key,
                                               webrtc_body(self.model, self.offer_sdp, self.greet))
        shown = dict(body) if isinstance(body, dict) else body
        if isinstance(shown, dict) and isinstance(shown.get("transport"), dict):
            self.answer_sdp = shown["transport"].get("sdp", "")
            shown = {**shown, "transport": {**shown["transport"], "sdp": f"<{len(self.answer_sdp)} chars>"}}
        self.record.add("http", {"type": "http.response", "status": status, "body": shown})
        if 200 <= status < 300 and self.answer_sdp:
            await self.pc.setRemoteDescription(RTCSessionDescription(self.answer_sdp, "answer"))
        return status, body

    async def attach(self, session_id: str) -> None:
        import websockets

        self.sideband = await websockets.connect(ATTACH_URL.format(id=session_id), max_size=2**24,
                                                 additional_headers={"Authorization": f"Bearer {self.api_key}"})

        async def read():
            async for message in self.sideband:
                self.record.add("sideband", json.loads(message))

        self.tasks.append(asyncio.create_task(read()))

    async def command(self, event: dict) -> None:
        self.record.add("sent", event)
        await self.sideband.send(json.dumps(event))

    async def share(self, image) -> None:
        if self.camera is None:
            self.camera = self.camera_class(self.video_fps, image)
            self.video.sender.replaceTrack(self.camera)
            await self.command({"type": "session.instructions.append", "event_id": "ev_share_on",
                                "delegation_id": None, "content": SHARING_ON})
        else:
            self.camera.image = image

    async def close(self) -> None:
        if self.sideband is not None:
            await self.command({"type": "session.close", "event_id": "ev_close"})
            await wait_for(self.record, ("session.closed",), 10)
        for task in self.tasks:
            task.cancel()
        if self.sideband is not None:
            await self.sideband.close()
        await self.pc.close()


async def rtc_seeing(api_key: str, record: Record, fps: float, clips: dict, marks: dict) -> None:
    call = RtcCall(api_key, record, MODEL, fps)
    await call.offer()
    status, body = await call.open()
    if not 200 <= status < 300:
        await call.pc.close()
        return
    await call.attach(body["session"]["id"])
    await wait_for(record, ("session.started",), 15)
    await call.share(picture("text_alpha.png"))
    await asyncio.sleep(3)
    marks["label"] = round((time.monotonic() - record.started) * 1000)
    call.mic.say(clips["label"])
    await asyncio.sleep(len(clips["label"]) / (RTC_RATE * 2) + 7)
    await call.share(picture("text_bravo.png"))
    await asyncio.sleep(1.5)
    marks["label_now"] = round((time.monotonic() - record.started) * 1000)
    call.mic.say(clips["label_now"])
    await asyncio.sleep(len(clips["label_now"]) / (RTC_RATE * 2) + 7)
    marks["heard_bytes"] = call.heard_bytes
    marks["heard_frames"] = call.heard_frames
    marks["silent_frames"] = call.silent_frames
    await call.close()


async def rtc_handoff(api_key: str, record: Record, clips: dict, marks: dict) -> None:
    call = RtcCall(api_key, record, MODEL, 1.0)
    await call.offer()
    status, body = await call.open()
    if not 200 <= status < 300:
        await call.pc.close()
        return
    await call.attach(body["session"]["id"])
    await wait_for(record, ("session.started",), 15)
    await call.share(picture("text_alpha.png"))
    await asyncio.sleep(3)
    marks["send"] = round((time.monotonic() - record.started) * 1000)
    call.mic.say(clips["send"])
    raised = await wait_for(record, ("session.delegation.created",), 20)
    if raised:
        delegation = record.of("session.delegation.created")[0]["delegation"]["id"]
        await call.command({"type": "session.commentary.append", "event_id": "ev_done",
                            "delegation_id": delegation, "content": "Sent the label to Wren by email."})
        await asyncio.sleep(6)
    await call.close()


async def rtc_codecs(api_key: str, record: Record) -> str:
    call = RtcCall(api_key, record, MODEL, 1.0)
    await call.offer()
    status, body = await call.open()
    if 200 <= status < 300:
        await call.attach(body["session"]["id"])
        await wait_for(record, ("session.started",), 15)
    await call.close()
    return call.answer_sdp


async def rtc_bare_offer(api_key: str, record: Record) -> None:
    call = RtcCall(api_key, record, MODEL, 1.0, data_channel=False, greet=True)
    await call.offer()
    status, body = await call.open()
    if not 200 <= status < 300:
        await call.pc.close()
        return
    await call.attach(body["session"]["id"])
    await wait_for(record, ("session.started",), 15)
    await asyncio.sleep(8)
    await call.close()


async def rtc_old_model(api_key: str, record: Record) -> tuple[int, str]:
    call = RtcCall(api_key, record, OLD_MODEL, 1.0)
    await call.offer()
    status, body = await call.open()
    if 200 <= status < 300:
        await call.attach(body["session"]["id"])
        await call.close()
    else:
        await call.pc.close()
    return status, body if isinstance(body, str) else json.dumps(body)


# ---------------------------------------------------------------- the run

async def run(api_key: str, out: Path, only: set[str]) -> int:
    results = []

    def report(name: str, outcome: tuple[bool, str]) -> None:
        results.append((name, *outcome))
        log(f"{'PASS' if outcome[0] else 'FAIL'} {name}: {outcome[1]}")

    ws_clips = make_clips(WS_RATE)
    rtc_clips = make_clips(RTC_RATE)

    if "ws_audio" in only:
        record, marks = Record("ws_audio"), {}
        await ws_session(api_key, record, MODEL, "marin", [("hello", ws_clips["hello"])], 6, marks)
        record.write(out)
        report("ws_audio", check_ws_audio(record))

    if "voices" in only:
        outcomes = {}
        for model in LIVE_MODELS:
            for voice in NEW_VOICES:
                record = Record(f"voices/{model}-{voice}")
                await ws_session(api_key, record, model, voice, None, 0, {})
                record.write(out)
                errors = record.of("error")
                outcomes[f"{model}/{voice}"] = ("started" if record.of("session.started")
                                                else f"error: {errors[0].get('error') if errors else 'none'}")
        report("voices", check_voices(outcomes))

    if "codecs" in only:
        record = Record("codecs")
        answer = await rtc_codecs(api_key, record)
        record.write(out)
        (out / "codecs" / "answer.sdp").write_text(answer)
        report("codecs", check_codecs(answer))

    for name, fps in (("see_stills", 1.0), ("see_video", 15.0)):
        if name in only:
            record, marks = Record(name), {}
            await rtc_seeing(api_key, record, fps, rtc_clips, marks)
            record.write(out)
            (out / name / "marks.json").write_text(json.dumps(marks))
            report(name, check_sees(record, marks))

    if "handoff" in only:
        record, marks = Record("handoff"), {}
        await rtc_handoff(api_key, record, rtc_clips, marks)
        record.write(out)
        report("handoff", check_handoff(record))

    if "old_model" in only:
        record = Record("old_model")
        status, body = await rtc_old_model(api_key, record)
        record.write(out)
        report("old_model", check_old_model(status, body))

    if "bare_offer" in only:
        record = Record("bare_offer")
        await rtc_bare_offer(api_key, record)
        record.write(out)
        report("bare_offer", check_bare_offer(record))

    (out / "summary.json").write_text(json.dumps(
        [{"scenario": name, "pass": ok, "detail": detail} for name, ok, detail in results], indent=2))
    return 0 if all(ok for _, ok, _ in results) else 1


SCENARIOS = ["ws_audio", "voices", "codecs", "see_stills", "see_video", "handoff", "old_model",
             "bare_offer"]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--out", type=Path)
    parser.add_argument("--only", nargs="*", choices=SCENARIOS)
    args = parser.parse_args()
    if args.self_test:
        return self_test()
    if args.out is None:
        parser.error("--out is required for a live run")
    api_key = os.environ.get("OPENAI_API_KEY")
    if not api_key:
        parser.error("set OPENAI_API_KEY")
    args.out.mkdir(parents=True, exist_ok=True)
    log(f"window opens {time.strftime('%Y-%m-%dT%H:%M:%S%z')}")
    code = asyncio.run(run(api_key, args.out, set(args.only or SCENARIOS)))
    log(f"window closes {time.strftime('%Y-%m-%dT%H:%M:%S%z')}")
    return code


if __name__ == "__main__":
    sys.exit(main())
