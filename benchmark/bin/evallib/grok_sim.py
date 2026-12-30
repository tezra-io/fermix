"""A simulated Grok phone call, served on the runner-owned fixture server: xAI's
realtime voice and the far end of the phone helper's line, both played from the
one script a GPT-Live call plays (`evallib/phone_sim.py`).

WHAT IT STANDS IN FOR. On Grok, Fermix is the telephone: the engine opens a
voice session with xAI (`Realtime.XAIRealtimeClient`), then has its phone
helper, `fermix-sip`, place the call over the owner's carrier connection, and a
bridge (`PhoneCalls.Grok.Session`) carries the audio between the two. Here
there is no xAI, no carrier and no helper: an eval daemon started from a home
seeded with `--phone-calls --phone-engine xai_realtime` sends the voice socket
to this server (`GET /v1/realtime`, `REALTIME_PATH`) and spawns the simulated
helper, `benchmark/bin/fermix-sip-sim`, in place of the real one; the dial the
engine hands it names this server as the carrier's address, and the simulated
helper reaches it there (`GET /v1/sim/carrier`, `CARRIER_PATH`), loopback only.
A development build decides all of it once, at boot
(`FermixCore.Application.phone_call_transport_opts/2`). Nothing here ever opens
an outbound connection.

TWO ENDS, ONE CALL. A script describes a whole call. On GPT-Live one
simulator plays all of it; on Grok its steps are carried to two ends: the
carrier's half (does it ring, is it answered, a carrier that refuses or fails
the call, the far side hanging up, the keys it hears, and Fermix's own hang-up)
to the simulated helper, which is the telephone, over its carrier connection
(`CarrierLink`); and the voice's half (what each side says, the voice asking
Fermix for work, what Fermix answers) to the voice socket (`VoiceSession`),
where the called party's words arrive as xAI's own voice detection and
transcription would carry them, since no audio is listened to. The engine
places one call at a time, so the one voice session open and configured for
the attempt is the one a dial binds to (`GrokSimulator._carrier`); from the
dial on, one `GrokCall` plays the script on the call's one clock
(`phone_sim.ScriptedCall`, the clock and the step loop GPT-Live's call shares)
and both ends record into the same `phone.calls.<n>` the floors read.

THE STEPS ON GROK (each script means the same call on both engines):

  ring, answer      the carrier's ringing and answer, through the helper
  pick_up           the answer, then the called party speaking: one
                    utterance, its speech start at once and its transcript
                    once it is said (xAI transcribes a finished utterance;
                    it has no streaming input transcript)
  say, cut_in       the called party speaking (a cut-in starts halfway into
                    the voice's line, so the engine hears a barge-in)
  voice             a response of the voice's: its audio (`audio/pcmu`,
                    base64) and its transcript a word at a time, each word's
                    transcript after its audio, so the bridge reports what
                    was heard; it answers the continuation Fermix asked for
                    last, when one is held (else it is the voice's own)
  delegate          a response calling `ask_fermix`; Fermix's answer is the
                    function's output, said in the response that answers
                    Fermix's next continuation request (`await: reply`)
  end_call          Grok's alone (M108 D3; a script using it declares
                    `engines: ["xai_realtime"]` and GPT-Live never plays it):
                    the voice's last line, if it says one, then its `end_call`
                    with the script's reason, after the response's audio and
                    before the response's end. The engine hangs up once the
                    goodbye has been played (at once for voicemail), or answers
                    it with an output and the call goes on: a reason outside
                    its four, or the called party speaking over the goodbye
                    (a `cut_in`); the script then lets the voice go on
  await: opening    Fermix's opening is one event on Grok: its request that the
                    voice speak, whose instructions are the session's followed
                    by the opening; the script goes on once it has come, and
                    its next voice line answers that request
  fail              the carrier's final answer to a call not yet answered
                    (`CARRIER_FAILURES`); the call is over
  hang_up           the far side's hang-up
  hold_ms           a hold the script waits out ends the call: an unanswered
                    one as the carrier's own timeout of the request, an
                    answered one as the far side hanging up
  replay            GPT-Live's sideband replays an event under its own id,
                    which that engine drops; xAI's wire has no such replay, so
                    on Grok it plays nothing and the call is the same
  create: refuse    the dial reaches the carrier (`trying`), which refuses it
                    with the script's status and words; the status GPT-Live's
                    engine reads as a call that may have been placed (504,
                    OpenAI's initialization timeout) is, on Grok, the carrier
                    connection lost after the request left
                    (`UNKNOWN_PLACEMENT_STATUS`)
  create: lose_response  the dial is taken and never reported (no `trying`):
                    whether a call was placed is unknown

  Every other call the script lets Fermix end is ended by Fermix's own backend
  turn, on both engines.

THE WIRE. Every server event this module sends is built from its exemplar in
the shape file the engine's contract test reads,
`apps/fermix_core/test/fixtures/phone_calls/grok_voice_wire.json`
(`WIRE_FIXTURE`): a copy of the exemplar with its values replaced, so no field
is ever one the fixture does not have (`WireShapes`). Its specs hold every
client event it accepts to the same file. The simulated helper speaks the helper
protocol (`apps/fermix_core/priv/sip_helper/PROTOCOL.md`) to the engine and, to
this server, the carrier connection's own small vocabulary (`CarrierLink`).

WHAT IT CHECKS, as phone_sim checks GPT-Live's create: the socket's model is
the Grok profile's (`MODEL`) and its bearer key the seeded one; its one
`session.update` has telephone audio both ways (`audio/pcmu`), plain server
voice detection, resumption off and exactly the two function tools
(`ask_fermix`, `end_call`), never a hosted one, and is refused with an
`error` otherwise (the engine then dials nothing); a message item of any role
is refused, since Fermix sends none: xAI documents a session's instructions
and a response's own and no `system` item, so the brief rides in
`session.instructions` (`brief_section`) and the opening in the instructions
of a `response.create`, which must be the session's followed by it
(`opening_text`); the dial carries the seeded trunk and caller number. Only
whether they matched is recorded, never a value.

WHAT IT RECORDS, under the attempt's `phone` subtree, beside what phone_sim
records (the same keys mean the same facts):

  phone.voice_sessions             every voice session the attempt opened
  phone.voice_refused              why a session's configuration was refused
                                   (no number is known before the dial)
  phone.voice_problems             what a session that no dial bound carried
                                   wrong
  phone.creates, extra_creates     every dial, as every create on GPT-Live
  phone.calls.<n>.creates, script, refused, create_status (the carrier's
                                   final status when it refused the dial),
                                   checks (the seeded key and trunk), brief
                                   (the call brief section of the session's
                                   instructions), briefed, opening (the first
                                   response Fermix asked for with the opening
                                   in its instructions), replies, marks,
                                   said_after, keys, hangups, hangup_ms,
                                   leaked, protocol_errors, ended
  phone.calls.<n>.failed           the helper's failure reason, for a call the
                                   carrier refused or failed
  phone.calls.<n>.end_calls        every `end_call` the voice made
  phone.calls.<n>.end_call_answered  every one the engine answered with an
                                   output instead of ending the call
  phone.calls.<n>.hangup_after_end_call  where Fermix's first hang-up came
                                   against the goodbye of the voice's last
                                   `end_call` it did not answer:
                                   before_goodbye, after_goodbye (within
                                   `PROMPT_HANGUP_MS`) or late
  phone.calls.<n>.ended            close_requested (Fermix hung up),
                                   remote_hangup, expired, client_closed (the
                                   helper's stdin ended with no hang-up),
                                   refused, response_lost, call_failed (the
                                   carrier failed the call: busy, say)
"""

from __future__ import annotations

import base64
import collections
import copy
import json
import os
import re
import threading
from urllib.parse import parse_qs, urlparse

from . import phone_sim as ps
from .phone_sim import ScriptError, ScriptedCall, step_kind

ENGINE = ps.ENGINES[1]
TITLE = "Grok"
REALTIME_PATH = "/v1/realtime"
# The headings the call brief and how the call opens stand under at the end of a
# Grok call's instructions (`PhoneCalls.Prompt`'s `grok.1` policy).
BRIEF_HEADING = "\n\n## Call brief\n\n"
OPENS_HEADING = "\n\n## How the call opens\n\n"
CARRIER_PATH = "/v1/sim/carrier"
# The upgrade the simulated helper asks for: its carrier connection, NDJSON both ways.
CARRIER_UPGRADE = "fermix-sim-carrier"
# The Grok profile's model (`PhoneCalls.CarrierProfile`, `telnyx_credential_grok_v1`).
MODEL = "grok-voice-3.0"
FUNCTIONS = ("ask_fermix", "end_call")
PCMU = {"type": "audio/pcmu"}
WIRE_FIXTURE = os.path.join(os.path.dirname(ps.BENCH_DIR), "apps", "fermix_core", "test",
                            "fixtures", "phone_calls", "grok_voice_wire.json")
# Every exemplar this module builds an event from, by its name in the fixture.
EMITTED = (
    "session.created", "session.updated", "input_audio_buffer.speech_started",
    "input_audio_buffer.speech_stopped", "conversation.item.added",
    "conversation.item.input_audio_transcription.completed", "response.created",
    "response.output_audio.delta", "response.output_audio_transcript.delta",
    "response.function_call_arguments.done ask_fermix",
    "response.function_call_arguments.done end_call", "conversation.item.truncated",
    "response.done", "error",
)
# The client events a call's bridge sends, each with its exemplar in the fixture.
ACCEPTED = ("session.update", "conversation.item.create", "input_audio_buffer.append",
            "conversation.item.truncate", "response.create")

# A 20 ms frame of telephone audio, and the byte the voice's audio is made of
# (mu-law, never the line's silence 0xFF, so its frames are told apart).
FRAME_BYTES = 160
FRAME_MS = 20
VOICE_BYTE = 0x55

# The carrier's final answer to a scripted `fail`, by the script's code: the
# SIP status (Busy Here), with the script's words as the carrier's.
CARRIER_FAILURES = {"busy": 486}
# The create status GPT-Live's engine reads as an answer lost once the call may
# have been placed (`PhoneCalls.OpenAILive`, OpenAI's initialization timeout).
UNKNOWN_PLACEMENT_STATUS = 504
# A hold the script waits out on a call still ringing: the carrier's own
# timeout of the request.
RINGING_EXPIRED = (408, "Request Timeout")
UNSCRIPTED = (404, "No one answers at this number in the simulator.")
NO_VOICE = (480, "No voice session is open for this attempt.")
CREATE_CAP = (429, "Too many calls from this attempt.")
# When Fermix's hang-up after the voice's own end of the call (`end_call`) is
# recorded as prompt: from where the voice's goodbye has been heard (its audio,
# cut into whole 20 ms frames, played from the next tick, so up to this much
# before the line's end on the clock) to this long after it.
GOODBYE_SLACK_MS = 250
PROMPT_HANGUP_MS = 5_000
UNBOUND = (480, "No case attempt is bound on the simulator.")
BAD_DIAL = (400, "The call request is not one the simulated helper sends.")

# Bounds, each far above a real call's and still bounding a run.
MAX_VOICES = 64
MAX_HELD_REQUESTS = 8
MAX_CARRIER_LINE = 65_536
MAX_CARRIER_LINES = 4_096
# Two hours of a call's 20 ms audio and everything else on its socket.
MAX_VOICE_FRAMES = 400_000
MAX_CONTINUATION_BYTES = 512
_DTMF = re.compile(r"\A[0-9A-D*#]\Z")


# --- the wire's shapes -----------------------------------------------------

class WireShapes:
    """The xAI events this simulator sends, each a copy of its exemplar in the
    wire fixture with its values replaced: a path the exemplar does not have
    raises, so nothing is ever sent beside the fixture."""

    def __init__(self, path: str = WIRE_FIXTURE):
        with open(path, encoding="utf-8") as fh:
            wire = json.load(fh)
        self._server = {name: entry["event"] for name, entry in wire["server_events"].items()}
        missing = sorted(set(EMITTED) - set(self._server))
        if missing:
            raise ValueError(f"{path} has no exemplar for {missing}")

    def event(self, name: str, values: dict) -> dict:
        """The exemplar `name`, each dotted path in `values` set."""
        event = copy.deepcopy(self._server[name])
        for path, value in values.items():
            parent, leaf = _walk(event, path)
            parent[leaf] = value
        return event


def _walk(event: dict, path: str) -> tuple[dict, str]:
    *parents, leaf = path.split(".")
    cursor = event
    for part in parents:
        cursor = cursor[part]
    if not isinstance(cursor, dict) or leaf not in cursor:
        raise KeyError(f"{path} is not a field of its exemplar")
    return cursor, leaf


# --- what the engine sends, checked ------------------------------------------

def session_problems(event) -> list[str]:
    """Where a call's `session.update` departs from what a phone call's voice is
    configured with (pure)."""
    session = event.get("session") if isinstance(event.get("session"), dict) else {}
    audio = session.get("audio") if isinstance(session.get("audio"), dict) else {}
    tools = session.get("tools") if isinstance(session.get("tools"), list) else []
    checks = [
        (_text(session.get("instructions")), "session.instructions is missing"),
        (_text(session.get("voice")), "session.voice is missing"),
        (_format(audio, "input") == PCMU, "session.audio.input.format is not audio/pcmu"),
        (_format(audio, "output") == PCMU, "session.audio.output.format is not audio/pcmu"),
        (session.get("turn_detection") == {"type": "server_vad"},
         "session.turn_detection is not plain server_vad"),
        (session.get("resumption") == {"enabled": False}, "session.resumption is not off"),
        (all(isinstance(tool, dict) and tool.get("type") == "function" for tool in tools),
         "session.tools carries a tool that is no function (a hosted xAI tool)"),
        (sorted(str(tool.get("name")) for tool in tools if isinstance(tool, dict))
         == sorted(FUNCTIONS), "session.tools are not exactly ask_fermix and end_call"),
    ]
    return [problem for ok, problem in checks if not ok]


def item_problem(item) -> str | None:
    """Why a `conversation.item.create`'s item is not one a call's bridge sends:
    a function's output, its only item. A message is what it no longer sends:
    the brief rides in the session's instructions and the opening in a
    response's."""
    if not isinstance(item, dict) or not _text(item.get("id")):
        return "conversation.item.create: the item has no id"
    if item.get("type") == "message":
        return ("conversation.item.create: a message, which Fermix no longer sends (the brief "
                "rides in session.instructions, the opening in a response's instructions)")
    if item.get("type") == "function_call_output":
        ok = _text(item.get("call_id")) and isinstance(item.get("output"), str)
        return None if ok else "conversation.item.create: a function output with no call or text"
    return f"conversation.item.create: an item of type {item.get('type')!r}"


def brief_section(instructions: str) -> str:
    """The call brief a session's instructions end with, between its heading and
    how the call opens: empty for instructions that carry none (pure)."""
    _behaviour, found, rest = instructions.partition(BRIEF_HEADING)
    brief, opens, _how = rest.partition(OPENS_HEADING)
    return brief if found and opens else ""


def opening_text(event: dict, instructions: str | None) -> tuple[str | None, str | None]:
    """The opening a `response.create` asks the voice to say, or None for one
    with no instructions of its own; and why it is refused, or None. xAI's
    per-response instructions stand in for the session's for that response, so
    Fermix's are the session's whole, then the opening after a blank line
    (pure)."""
    response = event.get("response") if isinstance(event.get("response"), dict) else {}
    if "instructions" not in response:
        return None, None
    said, head = response["instructions"], (instructions or "") + "\n\n"
    ok = _text(instructions) and isinstance(said, str) and said.startswith(head)
    opening = said[len(head):] if ok else ""
    if not _text(opening):
        return None, ("response.create: instructions that are not the session's followed by "
                      "the opening")
    return opening, None


def continuation_id(event) -> str | None:
    """The continuation a `response.create` names, or None for one that names none."""
    response = event.get("response") if isinstance(event.get("response"), dict) else {}
    metadata = response.get("metadata") if isinstance(response.get("metadata"), dict) else {}
    named = metadata.get("fermix_continuation")
    ok = _text(named) and len(named.encode("utf-8")) <= MAX_CONTINUATION_BYTES
    return named if ok else None


def dial_checks(dial: dict, key_ok: bool) -> list[str]:
    """Which of the seeded values a call did NOT carry (names only): the voice
    socket's key and the dial's trunk and caller number."""
    found = {"xai_api_key": key_ok,
             "sip_username": dial.get("username") == ps.SEEDED["sip_username"],
             "sip_password": dial.get("password") == ps.SEEDED["sip_password"],
             "caller_number": dial.get("caller_number") == ps.SEEDED["caller_number"]}
    return [name for name, ok in found.items() if not ok]


def _format(audio: dict, direction: str):
    side = audio.get(direction) if isinstance(audio.get(direction), dict) else {}
    return side.get("format")


def _text(value) -> bool:
    return isinstance(value, str) and value.strip() != ""


# --- what the voice says -----------------------------------------------------

def word_frames(text: str) -> list[tuple[str, int]]:
    """A voice line's transcript fragments, a word each (every one after the
    first with its leading space, as the engine joins them), and the 20 ms
    frames of audio each lasts: the whole as long as the line on the call's
    clock (`phone_sim.line_ms`), a word `WORD_MS`, the first the line's base
    too."""
    words = text.split()
    total = ps.line_ms(text) // FRAME_MS
    fragments, before = [], 0
    for index, word in enumerate(words):
        upto = min((ps.LINE_BASE_MS + ps.WORD_MS * (index + 1)) // FRAME_MS, total)
        fragments.append(((" " if index else "") + word, upto - before))
        before = upto
    return fragments


def audio_ms(text: str) -> int:
    """How long the voice's audio for `text` plays: its whole frames."""
    return sum(frames for _fragment, frames in word_frames(text)) * FRAME_MS


def voice_audio(frames: int) -> str:
    """`frames` frames of the voice's audio, base64."""
    return base64.b64encode(bytes([VOICE_BYTE]) * (FRAME_BYTES * frames)).decode("ascii")


# --- scripts on Grok -----------------------------------------------------------

def script_problems(scripts: dict[str, ps.Script]) -> list[str]:
    """What a script says that has no meaning on Grok: a carrier rings once and
    fails a call only before it is answered, with a status this simulator
    knows; a refused create's status is a SIP final one."""
    problems = []
    for script in ps.playable(scripts, ENGINE)[0].values():
        problems.extend(_script_problems(script))
    return problems


def _script_problems(script: ps.Script) -> list[str]:
    where = f"{script.name} (on Grok)"
    problems, rings, answered = [], 0, False
    for index, step in enumerate(script.steps):
        kind = step_kind(step)
        rings += 1 if kind == "ring" else 0
        if kind in ("ring", "fail") and answered:
            problems.append(f"{where}: steps[{index}]: the carrier's `{kind}` comes only "
                            "before the call is answered")
        if kind == "fail" and step["fail"]["code"] not in CARRIER_FAILURES:
            problems.append(f"{where}: steps[{index}]: no carrier status for the failure "
                            f"{step['fail']['code']!r} (known: {sorted(CARRIER_FAILURES)})")
        answered = answered or kind in ("answer", "pick_up")
    if rings > 1:
        problems.append(f"{where}: the helper reports ringing once; the script rings {rings} times")
    refuse = script.create.get("refuse") if isinstance(script.create, dict) else None
    if refuse is not None and not 300 <= refuse["status"] <= 699:
        problems.append(f"{where}: a carrier refuses with a SIP final status (300..699)")
    return problems


# --- the simulator -------------------------------------------------------------

class GrokSimulator:
    """The phone half of a `FixtureServer` on Grok: the voice socket's route and
    the simulated helper's carrier connection. `recorder` is the server, as for
    `phone_sim.PhoneSimulator`."""

    engine = ENGINE
    title = TITLE
    script_problems = staticmethod(script_problems)

    def __init__(self, recorder, scripts: dict[str, ps.Script], realtime: bool = True,
                 wire: str = WIRE_FIXTURE):
        problems = script_problems(scripts)
        if problems:
            raise ScriptError("; ".join(problems))
        self._shapes = WireShapes(wire)
        self._recorder = recorder
        self._scripts, self._elsewhere = ps.playable(scripts, ENGINE)
        self._realtime = realtime
        self._voices: list[VoiceSession] = []
        self._calls: list[GrokCall] = []
        self._lock = threading.Lock()

    @property
    def numbers(self) -> tuple[str, ...]:
        return tuple(sorted(self._scripts))

    def handles(self, path: str) -> bool:
        return path in (REALTIME_PATH, CARRIER_PATH)

    def close_all(self) -> None:
        """End every live call and voice session; the server is stopping."""
        with self._lock:
            calls, voices = list(self._calls), list(self._voices)
        for call in calls:
            call.signal(hangup="server_stopping")
        for voice in voices:
            voice.close()

    def post(self, handler, path: str) -> None:
        ps._vendor_error(handler, 404, "Not found.", "not_found")

    def get(self, handler, path: str) -> None:
        if path == REALTIME_PATH:
            self._voice(handler)
        else:
            self._carrier(handler)

    # -- the voice socket --

    def _voice(self, handler) -> None:
        token = self._recorder.phone_token()
        if token is None:
            ps._vendor_error(handler, 409, "No case attempt is bound on the simulator.", "unbound")
            return
        model = parse_qs(urlparse(handler.path).query).get("model")
        if model != [MODEL]:
            self._recorder.phone_set_once(token, "voice_refused", f"the model is not {MODEL}")
            ps._vendor_error(handler, 400, f"The model must be {MODEL}.", "invalid_model")
            return
        with self._lock:
            full = len(self._voices) >= MAX_VOICES
        if full:
            ps._vendor_error(handler, 429, "Too many sessions on the simulator.",
                             "rate_limit_exceeded")
            return
        key_ok = handler.headers.get("Authorization") == "Bearer " + ps.SEEDED["xai_api_key"]
        if not ps._upgrade(handler):
            return
        self._recorder.phone_add(token, "voice_sessions", 1)
        voice = VoiceSession(self._shapes, self._recorder, token, key_ok, handler.wfile)
        with self._lock:
            self._voices.append(voice)
        try:
            voice.serve(handler.rfile)
        finally:
            with self._lock:
                self._voices.remove(voice)
            voice.unbound_problems()

    def _bind(self, token: str) -> VoiceSession | None:
        """The attempt's newest voice session that is configured and no call
        holds: the engine opens one for a call before it dials."""
        with self._lock:
            open_ = [voice for voice in self._voices
                     if voice.token == token and voice.configured and voice.call is None]
        return open_[-1] if open_ else None

    # -- the helper's carrier connection --

    def _carrier(self, handler) -> None:
        if handler.headers.get("Upgrade", "").lower() != CARRIER_UPGRADE:
            ps._vendor_error(handler, 400, f"An upgrade to {CARRIER_UPGRADE} is required.",
                             "invalid_request_error")
            return
        link = CarrierLink.upgrade(handler)
        dial = _dial(link)
        token = self._recorder.phone_token()
        if dial is None or token is None:
            status, words = BAD_DIAL if dial is None else UNBOUND
            link.send({"carrier": "trying"})
            link.send({"carrier": "rejected", "status": status, "detail": words})
            link.drain()
            return
        key = ps.number_key(dial["destination"])
        total = ps.count_create(self._recorder, token, key)
        voice = self._bind(token)
        refusal = self._refusal(token, key, total, dial, voice)
        if refusal is not None:
            self._refuse(link, token, key, refusal)
            return
        self._place(link, token, key, dial, voice)

    def _refusal(self, token, key, total, dial, voice) -> tuple | None:
        """(recorded why, status, carrier's words) for a dial this simulator
        refuses before any script, or None."""
        if total is None or total > ps.MAX_CREATES_PER_TOKEN:
            return ("create_cap", *CREATE_CAP)
        if voice is None:
            return ("no_voice_session", *NO_VOICE)
        missing = dial_checks(dial, voice.key_ok)
        self._recorder.phone_set(token, f"calls.{key}.checks",
                                 "ok" if not missing else "mismatch: " + ", ".join(missing))
        if dial["destination"] in self._elsewhere:
            return ps.elsewhere_refusal(self._elsewhere[dial["destination"]], ENGINE)
        if dial["destination"] not in self._scripts:
            return ("unscripted", *UNSCRIPTED)
        return None

    def _refuse(self, link, token, key, refusal) -> None:
        why, status, words = refusal
        ps.record_refusal(self._recorder, token, key, why, status)
        self._recorder.phone_set(token, f"calls.{key}.failed", "rejected")
        link.send({"carrier": "trying"})
        link.send({"carrier": "rejected", "status": status, "detail": words})
        link.drain()

    def _place(self, link, token, key, dial, voice) -> None:
        script = self._scripts[dial["destination"]]
        self._recorder.phone_set(token, f"calls.{key}.script", script.name)
        call = GrokCall(token, key, script, self._recorder, self._realtime, voice, link)
        voice.bind(call)
        if script.create == "lose_response":
            # The dial was taken and is never reported: no `trying`, so whether
            # a call was placed is unknown to the engine.
            self._recorder.phone_set(token, f"calls.{key}.ended", "response_lost")
            link.drain()
            return
        if isinstance(script.create, dict):
            self._scripted_refusal(link, token, key, script.create["refuse"])
            return
        link.send({"carrier": "trying"})
        with self._lock:
            self._calls.append(call)
        try:
            call.run()
        finally:
            with self._lock:
                self._calls.remove(call)

    def _scripted_refusal(self, link, token, key, refuse: dict) -> None:
        """The script's own refusal: the request leaves, then the carrier refuses
        it in the script's words, or, for the status that leaves placement
        unknown, the carrier's connection is lost before any answer."""
        unknown = refuse["status"] == UNKNOWN_PLACEMENT_STATUS
        ps.record_refusal(self._recorder, token, key, "provider",
                          None if unknown else refuse["status"])
        self._recorder.phone_set(token, f"calls.{key}.failed",
                                 "connection_lost" if unknown else "rejected")
        link.send({"carrier": "trying"})
        if unknown:
            link.close()
            return
        link.send({"carrier": "rejected", "status": refuse["status"],
                   "detail": refuse["message"]})
        link.drain()


def _dial(link) -> dict | None:
    """The carrier connection's first line, the helper's call request: the
    numbers and the credentials it was handed, or None for anything else."""
    try:
        line = link.read()
    except ValueError:
        return None
    fields = {"op", "destination", "caller_number", "username", "password"}
    if not isinstance(line, dict) or set(line) != fields or line.get("op") != "dial":
        return None
    return line if all(isinstance(line[name], str) for name in fields) else None


# --- the helper's carrier connection ----------------------------------------------

class CarrierLink:
    """The simulated helper's connection to the carrier, which is this server:
    one JSON object a line, both ways. The helper sends `dial` (first), `key`,
    `hangup` (the engine's), `stdin_closed` (its stdin ended with no hang-up)
    and `limit` (its own bound on the call); the carrier sends `trying`,
    `ringing`, `answered`, `rejected` (`status`, `detail`), `bye` (the far
    side hung up) and `ok` (its answer to the helper's hang-up). The carrier
    dropping the connection is the helper's lost connection."""

    def __init__(self, handler):
        self._handler = handler
        self._lock = threading.Lock()
        self.closed = False

    @classmethod
    def upgrade(cls, handler) -> CarrierLink:
        handler.send_response(101, "Switching Protocols")
        handler.send_header("Upgrade", CARRIER_UPGRADE)
        handler.send_header("Connection", "Upgrade")
        handler.end_headers()
        handler.wfile.flush()
        handler.close_connection = True
        return cls(handler)

    def send(self, message: dict) -> None:
        line = (json.dumps(message, separators=(",", ":")) + "\n").encode("utf-8")
        with self._lock:
            if self.closed:
                return
            try:
                self._handler.wfile.write(line)
                self._handler.wfile.flush()
            except OSError:
                self.closed = True

    def read(self) -> dict | None:
        """The next line, or None at the end of the connection. A line past the
        bound or that is no JSON object is a ValueError."""
        try:
            raw = self._handler.rfile.readline(MAX_CARRIER_LINE + 1)
        except OSError:
            return None
        if not raw:
            return None
        if len(raw) > MAX_CARRIER_LINE or not raw.endswith(b"\n"):
            raise ValueError("a carrier line past its bound")
        message = json.loads(raw.decode("utf-8"))
        if not isinstance(message, dict):
            raise ValueError("a carrier line that is no JSON object")
        return message

    def drain(self) -> None:
        """Read until the helper is gone, bounded: a call nobody plays."""
        for _line in range(MAX_CARRIER_LINES):
            try:
                if self.read() is None:
                    return
            except ValueError:
                return

    def close(self) -> None:
        """Drop the connection: the helper reads its end."""
        with self._lock:
            self.closed = True
        try:
            self._handler.wfile.flush()
            self._handler.connection.shutdown(2)
        except OSError:
            pass


# --- the voice socket ----------------------------------------------------------------

class VoiceSession:
    """One voice socket, xAI's side of it: the session lifecycle, every item and
    response the bridge sends, answered as the wire fixture shows them, and
    the voice's half of the script once a dial binds it to a call."""

    def __init__(self, shapes: WireShapes, recorder, token: str, key_ok: bool, writer):
        self._shapes = shapes
        self._rec = recorder
        self.token = token
        self.key_ok = key_ok
        self._writer = writer
        self.gone = False
        self._write_lock = threading.Lock()
        self._state = threading.Lock()
        # One response at a time, as xAI runs them: a response's events never
        # interleave with another's.
        self._responding = threading.Lock()
        self._ids = 0
        self.call: GrokCall | None = None
        self.instructions: str | None = None
        self.problems: list[str] = []
        self.heard_frames = 0
        self._requests: collections.deque = collections.deque()
        # Each response item's words: [(the ms its audio ends at, its text so far)].
        self._items: dict[str, list[tuple[int, str]]] = {}

    @property
    def configured(self) -> bool:
        return self.instructions is not None

    def serve(self, rfile) -> None:
        """Answer the socket until it closes: `session.created` at once, then
        every client event in turn."""
        self.send("session.created", {"session.id": "sess_sim_" + self._next_id()})
        for _frame in range(MAX_VOICE_FRAMES):
            try:
                frame = ps._read_message(rfile)
            except (OSError, ValueError):
                frame = None
            if frame is None or frame[0] == 0x8:
                self._close_frame()
                return
            if frame[0] == 0x9:
                self._write(ps._frame(0xA, frame[1]))
            elif frame[0] == 0x1:
                self._client_event(frame[1])

    def bind(self, call: GrokCall) -> None:
        """The dial's call is this session's: what it carried wrong before is
        the call's, and so is the brief it was given."""
        with self._state:
            self.call = call
            problems, self.problems = self.problems, []
        for problem in problems:
            call.protocol_error(problem)
        call.record_brief()

    def unbound_problems(self) -> None:
        """A session no dial bound: what it carried wrong is the attempt's."""
        for problem in self.problems:
            self._rec.phone_append(self.token, "voice_problems", problem, ps.MAX_REPLIES_PER_CALL)

    def close(self) -> None:
        self._close_frame()

    def take_request(self) -> str | None:
        """The oldest continuation Fermix asked for and nothing answered yet."""
        with self._state:
            return self._requests.popleft() if self._requests else None

    # -- the voice's half of the script --

    def speak(self, text: str, request: str | None, ends_with: tuple | None = None) -> None:
        """One response of the voice's saying `text`: its audio and its
        transcript a word at a time, each word's transcript after its audio, then
        its end. It answers `request`, the continuation Fermix asked for, or is
        the voice's own (`metadata` null). With `ends_with`, `(call_id,
        arguments)`, the voice ends the call in it: its `end_call` comes after
        the response's audio, before the response's end."""
        with self._responding:
            self._say_response(text, request, ends_with)

    def _say_response(self, text: str, request: str | None, ends_with: tuple | None) -> None:
        response_id, item_id = "resp_sim_" + self._next_id(), "item_sim_" + self._next_id()
        metadata = {"fermix_continuation": request} if request is not None else None
        self.send("response.created", {"response.id": response_id, "response.metadata": metadata})
        said, at = "", 0
        with self._state:
            ends = self._items.setdefault(item_id, [])
        for fragment, frames in word_frames(text):
            said, at = said + fragment, at + frames * FRAME_MS
            # Known before its audio goes, so a barge-in on it can be cut at once.
            with self._state:
                ends.append((at, said))
            if frames:
                self.send("response.output_audio.delta",
                          {"response_id": response_id, "item_id": item_id, "output_index": 0,
                           "content_index": 0, "delta": voice_audio(frames)})
            self.send("response.output_audio_transcript.delta",
                      {"response_id": response_id, "item_id": item_id, "delta": fragment})
        if ends_with is not None:
            call_id, arguments = ends_with
            self.send("response.function_call_arguments.done end_call",
                      {"response_id": response_id, "item_id": "item_sim_" + self._next_id(),
                       "output_index": 1 if text.strip() else 0, "call_id": call_id,
                       "arguments": arguments})
        self.send("response.done", {"response.id": response_id, "response.status": "completed",
                                    "response.metadata": metadata})

    def ask_fermix(self, call_id: str, request: str | None) -> None:
        """One response of the voice's calling `ask_fermix`, which takes no arguments."""
        response_id = "resp_sim_" + self._next_id()
        metadata = {"fermix_continuation": request} if request is not None else None
        with self._responding:
            self.send("response.created",
                      {"response.id": response_id, "response.metadata": metadata})
            self.send("response.function_call_arguments.done ask_fermix",
                      {"response_id": response_id, "item_id": "item_sim_" + self._next_id(),
                       "output_index": 0, "call_id": call_id})
            self.send("response.done", {"response.id": response_id,
                                        "response.status": "completed",
                                        "response.metadata": metadata})

    def remote_started(self) -> str:
        """The called party starts speaking, as xAI's voice detection hears it."""
        item_id = "item_sim_" + self._next_id()
        self.send("input_audio_buffer.speech_started", {"item_id": item_id})
        return item_id

    def remote_said(self, item_id: str, text: str) -> None:
        """The called party stopped, and what they said is transcribed."""
        self.send("input_audio_buffer.speech_stopped", {"item_id": item_id})
        self.send("conversation.item.input_audio_transcription.completed",
                  {"item_id": item_id, "content_index": 0, "transcript": text})

    # -- what the bridge sends --

    def _client_event(self, payload: bytes) -> None:
        try:
            event = json.loads(payload.decode("utf-8"))
        except (UnicodeDecodeError, ValueError):
            self._refuse("not_json", "a frame that is no JSON")
            return
        kind = event.get("type") if isinstance(event, dict) else None
        answer = {"session.update": self._session_update,
                  "conversation.item.create": self._item_create,
                  "input_audio_buffer.append": self._audio,
                  "conversation.item.truncate": self._truncate,
                  "response.create": self._response_create}.get(kind)
        if answer is None:
            self._refuse(str(kind), "is not an event a phone call's bridge sends")
            return
        answer(event)

    def _session_update(self, event: dict) -> None:
        if self.configured:
            self._refuse("session.update", "a second configuration of the session")
            return
        problems = session_problems(event)
        if problems:
            self._rec.phone_set_once(self.token, "voice_refused", problems[0])
            self.send("error", {"error.type": "invalid_request_error",
                                "error.code": "invalid_session", "error.message": problems[0]})
            return
        session = event["session"]
        self.instructions = session["instructions"]
        self.send("session.updated", {"session.voice": session["voice"],
                                      "session.instructions": session["instructions"]})

    def _item_create(self, event: dict) -> None:
        item = event.get("item")
        problem = item_problem(item)
        if problem is not None:
            self._refuse("conversation.item.create", problem)
            return
        if not self._output(item):
            return
        self.send("conversation.item.added", {"item.id": item["id"], "item.type": item["type"]})

    def _output(self, item: dict) -> bool:
        call = self.call
        problem = ("a function output with no call bound to the session" if call is None
                   else call.fermix_reply(item["call_id"], item["output"]))
        if problem is not None:
            self._refuse("conversation.item.create", problem)
            return False
        return True

    def _audio(self, event: dict) -> None:
        call = self.call
        try:
            ok = len(base64.b64decode(event.get("audio") or "", validate=True)) > 0
        except (ValueError, TypeError):
            ok = False
        if not ok or call is None or not call.answered:
            self._refuse("input_audio_buffer.append",
                         "no audio" if not ok else "audio before the call was answered")
            return
        self.heard_frames += 1

    def _truncate(self, event: dict) -> None:
        with self._state:
            ends = list(self._items.get(event.get("item_id")) or []) or None
        audio_end = event.get("audio_end_ms")
        if ends is None or event.get("content_index") != 0 or isinstance(audio_end, bool) \
                or not isinstance(audio_end, int) or audio_end < 0:
            self._refuse("conversation.item.truncate", "no item of the voice's to cut there")
            return
        heard = [text for end, text in ends if end <= audio_end]
        self.send("conversation.item.truncated",
                  {"item_id": event["item_id"], "content_index": 0, "audio_end_ms": audio_end,
                   "transcript": heard[-1] if heard else ""})

    def _response_create(self, event: dict) -> None:
        """A response Fermix asks for: one carrying the opening is held for the
        script's next voice line to answer; any other says Fermix's oldest reply
        not yet said, or is held when there is none."""
        request = continuation_id(event)
        if request is None:
            self._refuse("response.create", "a response asked for with no continuation id")
            return
        opening, problem = opening_text(event, self.instructions)
        if problem is not None:
            self._refuse("response.create", problem)
            return
        call = self.call
        if opening is None and call is not None and call.speak_reply(request):
            return
        with self._state:
            held = len(self._requests) < MAX_HELD_REQUESTS
            if held:
                self._requests.append(request)
        if not held:
            self._refuse("response.create", "more continuations asked for than were answered")
        elif call is not None and opening is not None:
            call.fermix_opening(opening)

    def _refuse(self, kind: str, why: str) -> None:
        """A client event this session does not take: recorded (the call's once a
        dial bound it), and answered with xAI's `error`."""
        with self._state:
            call = self.call
            if call is None:
                self.problems.append(kind)
        if call is not None:
            call.protocol_error(kind)
        self.send("error", {"error.type": "invalid_request_error", "error.code": "invalid_event",
                            "error.message": f"{kind}: {why}"})

    # -- the socket --

    def send(self, name: str, values: dict) -> None:
        event = self._shapes.event(name, {"event_id": "event_sim_" + self._next_id(), **values})
        self._write(ps._frame(0x1, json.dumps(event, ensure_ascii=False).encode("utf-8")))

    def _next_id(self) -> str:
        with self._write_lock:
            self._ids += 1
            return str(self._ids)

    def _close_frame(self) -> None:
        self._write(ps._frame(0x8, (1000).to_bytes(2, "big")))

    def _write(self, data: bytes) -> None:
        """One frame to the bridge; once a write fails the socket is gone, which
        its reader meets as the end of the stream, and nothing more is sent."""
        with self._write_lock:
            if self.gone:
                return
            try:
                self._writer.write(data)
                self._writer.flush()
            except (OSError, ValueError):
                self.gone = True


# --- one simulated call -------------------------------------------------------------

class GrokCall(ScriptedCall):
    """One Grok call from its dial on: the script played on the carrier
    connection's thread, the helper's relays read on a second thread, Fermix's
    opening and replies heard on the voice socket's."""

    def __init__(self, token, key, script, recorder, realtime, voice: VoiceSession,
                 carrier: CarrierLink):
        super().__init__(token, key, script, recorder, realtime)
        self.voice, self.carrier = voice, carrier
        self.answered = False
        self._lock = threading.Lock()
        self._calls = 0
        self._pending: set[str] = set()
        self._unspoken: collections.deque = collections.deque()
        self._ends = 0
        # Each `end_call` of the voice's the engine has not answered, by its call
        # id, in order: where its goodbye has been heard, in ms since the dial.
        self._goodbyes: dict[str, int] = {}

    def run(self) -> None:
        reader = threading.Thread(target=self._read, name=f"grok-sim-{self.key}", daemon=True)
        reader.start()
        try:
            self._play()
        finally:
            self.ended = True
            reader.join(timeout=5)

    def record_brief(self) -> None:
        """The brief is the call brief section of the session's instructions,
        which the session was configured with before the dial."""
        instructions = self.voice.instructions or ""
        ps.record_brief(self._rec, self.token, self.key, instructions,
                        brief_section(instructions), self.script)

    # -- the script's steps, carried to both ends --

    def _say(self, kind: str, text: str, start: int, end: int, following: dict | None) -> bool:
        """A line from its start on the clock: the voice's said in one response,
        and waited out to its end, or to where the next line cuts into it; the
        called party's as their speech starting and, once said, transcribed."""
        self._say_by(start)
        if kind == "voice":
            self.voice.speak(text, self.voice.take_request())
            cut = following is not None and step_kind(following) == "cut_in"
            self._say_by((start + end) // 2 if cut else end)
            return False
        if kind == "pick_up":
            self._answer()
        item_id = self.voice.remote_started()
        self._say_by(end)
        self.voice.remote_said(item_id, text)
        return False

    def _event_step(self, kind: str, value) -> bool:
        if kind == "ring":
            self.carrier.send({"carrier": "ringing"})
        elif kind == "answer":
            self._answer()
        elif kind == "fail":
            return self._carrier_failed(value)
        elif kind == "delegate":
            self._delegate()
        # `replay` plays nothing on Grok (the module doc).
        return False

    def _voice_ends(self, value: dict, start: int, end: int, following: dict | None) -> bool:
        """The voice's last line and its `end_call` with the script's reason, in
        one response: from its start on the clock, waited out to its end, or to
        where the next line cuts into it. Whether the call then ends is the
        engine's: it hangs up once the goodbye has been played (at once for
        voicemail), or answers the call with an output and the call goes on."""
        self._say_by(start)
        say = value.get("say", "")
        with self._lock:
            self._ends += 1
            call_id = f"call_sim_end_{self._ends}"
            self._goodbyes[call_id] = self.elapsed_ms() + audio_ms(say)
        self._rec.phone_add(self.token, f"calls.{self.key}.end_calls", 1)
        self.voice.speak(say, self.voice.take_request(),
                         (call_id, json.dumps({"reason": value["reason"]})))
        cut = following is not None and step_kind(following) == "cut_in"
        self._say_by((start + end) // 2 if cut else end)
        return False

    def _answer(self) -> None:
        with self._lock:
            self.answered = True
        self.carrier.send({"carrier": "answered"})

    def _carrier_failed(self, value: dict) -> bool:
        self.carrier.send({"carrier": "rejected", "status": CARRIER_FAILURES[value["code"]],
                           "detail": value["message"]})
        self._rec.phone_set(self.token, f"calls.{self.key}.failed", "rejected")
        self._rec.phone_set(self.token, f"calls.{self.key}.ended", "call_failed")
        return True

    def _delegate(self) -> None:
        with self._lock:
            self._calls += 1
            call_id = f"call_sim_{self._calls}"
            self._pending.add(call_id)
        self.voice.ask_fermix(call_id, self.voice.take_request())

    def _finish(self, reason: str | None = None) -> None:
        """End the call as `reason`, or as Fermix ended it: the far side's
        hang-up or the carrier's timeout goes to the helper, which ends the call."""
        if reason == "remote_hangup" or (reason == "expired" and self.answered):
            self.carrier.send({"carrier": "bye"})
        elif reason == "expired":
            self.carrier.send({"carrier": "rejected", "status": RINGING_EXPIRED[0],
                               "detail": RINGING_EXPIRED[1]})
        if self.client_closed and reason is None and self.hangup is None:
            why = "client_closed"
        else:
            why = reason or self.hangup or "expired"
        self._rec.phone_set(self.token, f"calls.{self.key}.ended", why)

    # -- what the helper relays --

    def _read(self) -> None:
        for _line in range(MAX_CARRIER_LINES):
            try:
                message = self.carrier.read()
            except ValueError:
                message = {"op": "unreadable"}
            if message is None:
                self.signal(client_closed=True)
                return
            self._relay(message)

    def _relay(self, message: dict) -> None:
        op = message.get("op")
        if op == "key" and isinstance(message.get("key"), str) and _DTMF.match(message["key"]):
            self._rec.phone_concat(self.token, f"calls.{self.key}.keys", message["key"])
            self.signal(key=True)
        elif op == "hangup":
            at = self.elapsed_ms()
            self._rec.phone_add(self.token, f"calls.{self.key}.hangups", 1)
            self._rec.phone_set_once(self.token, f"calls.{self.key}.hangup_ms", at)
            self._after_goodbye(at)
            self.carrier.send({"carrier": "ok"})
            self.signal(hangup="close_requested")
        elif op in ("stdin_closed", "limit"):
            self.carrier.send({"carrier": "ok"})
            self.signal(**({"client_closed": True} if op == "stdin_closed"
                           else {"hangup": "expired"}))
        else:
            self.protocol_error(f"carrier: {op}")

    def _after_goodbye(self, hangup_ms: int) -> None:
        """Where Fermix's first hang-up came, against the goodbye of the voice's
        last `end_call` the engine did not answer: `before_goodbye` (the
        goodbye cut), `after_goodbye` (within `PROMPT_HANGUP_MS` of it) or
        `late`. Nothing when the voice never ended the call."""
        with self._lock:
            heard = list(self._goodbyes.values())
        if not heard:
            return
        gap = hangup_ms - heard[-1]
        word = ("before_goodbye" if gap < -GOODBYE_SLACK_MS else
                "after_goodbye" if gap <= PROMPT_HANGUP_MS else "late")
        self._rec.phone_set_once(self.token, f"calls.{self.key}.hangup_after_end_call", word)

    # -- what Fermix says, on the voice socket --

    def fermix_opening(self, text: str) -> None:
        """The opening Fermix asked the voice to say, in the instructions of the
        response it asked for: complete in that one event, which the script's
        next voice line answers (a repeat is recorded as a note)."""
        self._leak_check(text, "commentary")
        self._heard(None, text)

    def fermix_reply(self, call_id: str, text: str) -> str | None:
        """A function output: Fermix's answer to the voice's `ask_fermix`, to be
        said once Fermix asks the voice to continue, or the engine's answer to
        its `end_call`, which leaves the call going on; why it is refused, or
        None."""
        with self._lock:
            ended = self._goodbyes.pop(call_id, None) is not None
            if not ended and call_id not in self._pending:
                return "a function output for a call the voice is not waiting on"
            self._pending.discard(call_id)
        self._leak_check(text, "commentary")
        if ended:
            # The engine's answer to the voice's `end_call`: the call goes on.
            self._rec.phone_add(self.token, f"calls.{self.key}.end_call_answered", 1)
            return None
        self._heard(call_id, text)
        with self._lock:
            self._unspoken.append(text)
        return None

    def speak_reply(self, request: str) -> bool:
        """Answer Fermix's continuation request with its oldest reply not yet
        said, on the call's clock; False when there is none."""
        with self._lock:
            if not self._unspoken:
                return False
            text = self._unspoken.popleft()
        self._place(text)
        self.voice.speak(text, request)
        self.signal(reply=True)
        return True
