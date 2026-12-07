"""Drive an eval case as the Fermix phone app does, over the phone's own wire.

A `drive: phone` case is a conversation a paired phone holds with the eval daemon
(`apps/fermix_core/priv/mobile/PROTOCOL.md`). The runner is the phone the seed
paired (`seed_capability_home.py --paired-phone`, which writes the daemon's phone
identity, the phone's device row and `MANIFEST`): it connects to the daemon's phone
listener, says `hello` naming the case's `phone.draws` as `caps.phone.draws`, sends
`/new` so the attempt is its own conversation, then each turn's text with a unique
marker appended, `(eval:<marker>)`, one at a time, each once the one before ended on
the wire. The wire itself is `evallib/phone_wire.py`.

What the phone was sent is the evidence: every event it received, in order, and for
each request the events that name it (`accepted`, its own `row` and `error` by
`client_msg_id`, every turn event by its `turn_id`, which is `turn-` and the request's
id). A turn's reply is the text of its `text_done` events, and its blocks are theirs.
The runner finds each turn's trace in Opik on the `mobile:main` thread by its marker
and grades it like an `ask` turn, the reply gates and the judge reading the phone's
text; `reply_blocks_any` and `reply_blocks_none` are graded here, off the wire, and so
are the chips: `reply_choices_offered`, that the `choices` block sent is the answers
the turn's last kept `offer_replies` call took (read from its tool span),
`reply_choices_none_match`, that no chip sent matches a pattern, and
`reply_choices_match_all`, that each pattern matches some chip sent.

The phone is the daemon's: one connection per attempt, closed when it ends. While it
waits for a turn it says `ping` every `_PING_EVERY_S`, inside the daemon's 150 s
bound on a connection that sends nothing.
"""

from __future__ import annotations

import hashlib
import http.client
import json
import os
import re
import ssl
import sys
import time
from dataclasses import dataclass, field
from datetime import datetime, timezone

from .grade import GateResult

REQUIREMENT = "paired_phone"
MANIFEST = os.path.join("eval-fixtures", "paired_phone.json")
MANIFEST_KEYS = ("host", "port", "tls_fingerprint", "gateway_public_key", "device_id",
                 "phone_private_key")
PROFILE = "main"
# The thread a phone's turns are traced on (`channel:chat_id`, the mobile channel's
# conversation `main`).
TRACE_THREAD_PREFIX = "mobile:"
APP_VERSION = "fermix-eval-phone"
SPEC_KEYS = {"draws"}
# A name a hello's `caps.phone.draws` may hold, and how many (PROTOCOL.md, *What a
# phone draws*).
BLOCK_TYPE_RE = re.compile(r"^[a-z][a-z0-9_]{0,31}$")
MAX_DRAWS = 32
# The block types a daemon sends only to a phone whose hello named them. Every other
# type keeps protocol 3's rule, whatever the hello names.
NAMED_TYPES = ("choices", "email_drafts")
BLOCK_KEYS = ("reply_blocks_any", "reply_blocks_none")
# Gates on the chips a `choices` block carried, which need a phone that draws them.
CHOICES_KEYS = ("reply_choices_offered", "reply_choices_none_match", "reply_choices_match_all")
# Every gate graded off the wire, on the case or a turn of a `drive: phone` case.
WIRE_KEYS = BLOCK_KEYS + CHOICES_KEYS
# The engine records a tool call's arguments as its own inspect of them: for
# `offer_replies`, `%{"choices" => ["Thursday", "Friday"]}`. A chip holds no `]`
# and no control character, so the list ends at the first `]` and each answer is
# a quoted string whose only escapes are `\"` and `\\`.
_INSPECTED_CHOICES_RE = re.compile(r'"choices" => \[((?:"(?:[^"\\]|\\["\\])*"(?:, )?)*)\]')
_INSPECTED_ANSWER_RE = re.compile(r'"((?:[^"\\]|\\["\\])*)"')
TURN_EVENTS = ("turn_started", "text_delta", "tool_event", "text_done", "turn_done",
               "turn_error")
ENDINGS = ("turn_done", "turn_error", "error")
# A connection that sends nothing for 150 s is closed (PROTOCOL.md, *Transport*).
_PING_EVERY_S = 30.0
# The listener comes up after the daemon answers its control socket, and again after
# every `--reset-home` restart: a drive asks this long before it is unreachable.
_READY_S = 30.0
_READY_POLL_S = 0.2
# Events one wait routes before the stream is not a turn's: a long reply streams a
# few thousand text deltas, and the pings of a quiet wait are counted too.
_MAX_EVENTS_PER_WAIT = 50_000
_HEALTH_MAX_BYTES = 4_096


class PhoneDriveError(Exception):
    """The home's manifest is missing or unusable: nothing can be driven."""


# --- suite validation ---------------------------------------------------------

def spec_problems(spec, where: str) -> list[str]:
    """What is wrong with a case's `phone:` map."""
    if not isinstance(spec, dict):
        return [f"{where}: `phone` must be a map with its `draws`"]
    problems = [f"{where}: unknown `phone` key `{key}`" for key in spec if key not in SPEC_KEYS]
    if "draws" not in spec:
        problems.append(f"{where}: `phone.draws` is required: the block types the eval phone "
                        "names in its hello (`[]` names none)")
        return problems
    return problems + draws_problems(spec["draws"], "phone.draws", where)


def draws_problems(draws, key: str, where: str) -> list[str]:
    """What is wrong with the block types a case's hello names (`key`, the phone's
    `phone.draws` or the companion's `companion.draws`): at most `MAX_DRAWS`
    distinct names of `BLOCK_TYPE_RE`, the hello's own bound on each wire."""
    if (not isinstance(draws, list) or len(draws) > MAX_DRAWS
            or not all(isinstance(name, str) and BLOCK_TYPE_RE.match(name) for name in draws)
            or len(set(draws)) != len(draws)):
        return [f"{where}: `{key}` must be a list of at most {MAX_DRAWS} distinct block types "
                f"matching {BLOCK_TYPE_RE.pattern}, got {draws!r}"]
    return []


def block_problems(expect: dict, draws: list, where: str) -> list[str]:
    """What is wrong with the `reply_blocks_*` keys of one expect map, given what
    the phone names in its hello."""
    problems = []
    for key in BLOCK_KEYS:
        if key not in expect:
            continue
        value = expect[key]
        if (not isinstance(value, list) or not value
                or not all(isinstance(name, str) and BLOCK_TYPE_RE.match(name) for name in value)
                or len(set(value)) != len(value)):
            problems.append(f"{where}: expect `{key}` must be a non-empty list of distinct block "
                            f"types matching {BLOCK_TYPE_RE.pattern}, got {value!r}")
            continue
        unnamed = [name for name in value if name in NAMED_TYPES and name not in draws]
        if key == "reply_blocks_any" and unnamed:
            problems.append(f"{where}: expect `reply_blocks_any` names {unnamed}, which "
                            "`phone.draws` does not, and the daemon sends such a block only to "
                            "a phone that names it")
    return problems + choices_problems(expect, draws, where)


def choices_problems(expect: dict, draws: list, where: str) -> list[str]:
    """What is wrong with the `reply_choices_*` keys of one expect map: each reads
    the chips sent, so the phone must draw them."""
    present = [key for key in CHOICES_KEYS if key in expect]
    problems = []
    if present and "choices" not in draws:
        problems.append(f"{where}: expect {present} grade chips, which `phone.draws` does "
                        "not name, so the daemon would send none")
    if "reply_choices_offered" in expect and expect["reply_choices_offered"] is not True:
        problems.append(f"{where}: expect `reply_choices_offered` must be true")
    pattern = expect.get("reply_choices_none_match")
    if pattern is not None:
        problems.extend(_regex_problems("reply_choices_none_match", [pattern], where))
    patterns = expect.get("reply_choices_match_all")
    if isinstance(patterns, list):
        if not patterns or not all(isinstance(p, str) for p in patterns):
            problems.append(f"{where}: expect `reply_choices_match_all` must be a non-empty "
                            "list of regex strings")
        else:
            problems.extend(_regex_problems("reply_choices_match_all", patterns, where))
    return problems


def _regex_problems(key: str, patterns: list, where: str) -> list[str]:
    problems = []
    for pattern in patterns:
        try:
            re.compile(pattern)
        except (re.error, TypeError) as exc:
            problems.append(f"{where}: expect `{key}` is not a valid regex: {exc}")
    return problems


# --- the home -----------------------------------------------------------------

def home_problem(home: str) -> str | None:
    """Why `home` cannot run a `drive: phone` case, or None."""
    try:
        load_manifest(home)
    except PhoneDriveError as exc:
        return str(exc)
    return None


def await_listener(manifest: dict, timeout_s: float) -> str | None:
    """Wait until the listener the manifest names answers `GET /healthz` over TLS
    with the seeded certificate: None once it does, or why it did not within
    `timeout_s`. The listener comes up after the daemon answers its control
    socket, at `up` and after every `--reset-home` restart. A listener whose
    certificate is not the seeded one is answered at once: waiting cannot change it."""
    deadline = time.monotonic() + timeout_s
    last = "never asked"
    for _attempt in range(int(timeout_s / _READY_POLL_S) + 1):
        last, final = _health_problem(manifest, max(deadline - time.monotonic(), _READY_POLL_S))
        if last is None:
            return None
        if final:
            return f"the phone listener {manifest['host']}:{manifest['port']}: {last}"
        if time.monotonic() >= deadline:
            break
        time.sleep(_READY_POLL_S)
    return (f"the phone listener {manifest['host']}:{manifest['port']} did not answer "
            f"/healthz within {timeout_s}s: {last}")


def _health_problem(manifest: dict, timeout_s: float) -> tuple[str | None, bool]:
    """Why one `GET /healthz` did not come back `{"fermix": "mobile"}` from the
    seeded certificate, or None; and whether that is final (another certificate).
    The certificate is checked before the request is written."""
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.check_hostname = False
    context.verify_mode = ssl.CERT_NONE
    conn = http.client.HTTPSConnection(manifest["host"], manifest["port"], timeout=timeout_s,
                                       context=context)
    try:
        conn.connect()
        seen = hashlib.sha256(conn.sock.getpeercert(binary_form=True) or b"").hexdigest()
        if seen != str(manifest["tls_fingerprint"]).lower():
            return (f"its certificate is {seen}, not the seeded "
                    f"{manifest['tls_fingerprint']}"), True
        conn.request("GET", "/healthz")
        response = conn.getresponse()
        body = response.read(_HEALTH_MAX_BYTES)
    except (OSError, http.client.HTTPException) as exc:
        return f"{type(exc).__name__}: {exc}", False
    finally:
        conn.close()
    try:
        answer = json.loads(body)
    except ValueError:
        answer = None
    if response.status != 200 or not isinstance(answer, dict) or answer.get("fermix") != "mobile":
        return f"/healthz answered {response.status} {body[:200]!r}", False
    return None, False


def load_manifest(home: str) -> dict:
    """The paired phone the seed wrote: where the listener is, its certificate's
    fingerprint and Noise key, and the phone's own id and key."""
    path = os.path.join(os.path.expanduser(home), MANIFEST)
    if not os.path.isfile(path):
        raise PhoneDriveError("the eval home was not seeded with --paired-phone "
                              "(seed_capability_home.py), so no phone is paired to it")
    try:
        with open(path, encoding="utf-8") as fh:
            manifest = json.load(fh)
    except (OSError, ValueError) as exc:
        raise PhoneDriveError(f"the eval home's {MANIFEST} cannot be read ({exc}); seed it "
                              "again with --paired-phone") from exc
    missing = [key for key in MANIFEST_KEYS if not isinstance(manifest, dict)
               or key not in manifest]
    if missing or not isinstance(manifest["port"], int):
        raise PhoneDriveError(f"the eval home's {MANIFEST} lacks {missing or ['an integer port']}; "
                              "seed it again with --paired-phone")
    return manifest


# --- evidence -----------------------------------------------------------------

@dataclass
class TurnWire:
    """What the phone was sent about one request it sent, in arrival order."""
    client_msg_id: str
    command: bool = False
    events: list[dict] = field(default_factory=list)
    sent_at: datetime | None = None
    elapsed_ms: float = 0.0

    @property
    def turn_id(self) -> str:
        return f"turn-{self.client_msg_id}"

    def types(self) -> list[str]:
        return [event["t"] for event in self.events]

    def ending(self) -> str | None:
        """`turn_done` (completed), `turn_error` (failed or cancelled), `error`
        (the request was refused), or None while it has not ended."""
        return next((event["t"] for event in self.events if event["t"] in ENDINGS), None)

    def ended(self) -> bool:
        return self.ending() is not None

    def refusal(self) -> str | None:
        """The words of the `turn_error` or `error` that ended the request."""
        event = next((e for e in self.events if e["t"] in ("turn_error", "error")), None)
        return None if event is None else f"{event.get('code')}: {event.get('message')}"

    def reply(self) -> str:
        return "\n\n".join(event.get("text", "") for event in self.events
                           if event["t"] == "text_done")

    def blocks(self) -> list[dict]:
        return [block for event in self.events if event["t"] == "text_done"
                for block in event.get("blocks", [])]

    def block_types(self) -> list[str]:
        return list(dict.fromkeys(block.get("type") for block in self.blocks()))

    def choices(self) -> list[str] | None:
        """The chips of the last `choices` block the turn carried, or None."""
        sent = [block.get("choices") for block in self.blocks() if block.get("type") == "choices"]
        return sent[-1] if sent else None

    def summary(self) -> dict:
        """The persisted digest: identifiers and counts, never what was said."""
        counts: dict[str, int] = {}
        for event in self.events:
            counts[event["t"]] = counts.get(event["t"], 0) + 1
        return {"client_msg_id": self.client_msg_id, "turn_id": self.turn_id,
                "ending": self.ending(), "events": counts, "block_types": self.block_types()}


@dataclass
class Evidence:
    """One attempt on the wire: every event the phone received, and each turn's own."""
    ok: bool
    error: str | None
    turns: list[TurnWire]
    events: list[dict] = field(default_factory=list)
    hello_ack: dict | None = None


def block_gates(turn: TurnWire, expect: dict, tool_spans=()) -> list[GateResult]:
    """One gate per `reply_blocks_*` and `reply_choices_*` key, over the blocks the
    phone was sent; `tool_spans` are the turn's, for `reply_choices_offered`."""
    carried = turn.block_types()
    out = []
    if "reply_blocks_any" in expect:
        want = expect["reply_blocks_any"]
        hit = [kind for kind in want if kind in carried]
        out.append(GateResult(key="reply_blocks_any", passed=bool(hit),
                              detail=f"any{want}: carried={hit or 'NONE'} (sent={carried})"))
    if "reply_blocks_none" in expect:
        banned = expect["reply_blocks_none"]
        bad = [kind for kind in banned if kind in carried]
        out.append(GateResult(key="reply_blocks_none", passed=not bad,
                              detail=f"none{banned}: carried={bad or 'none'} (sent={carried})"))
    return out + choices_gates(turn, expect, tool_spans)


def choices_gates(turn: TurnWire, expect: dict, tool_spans) -> list[GateResult]:
    """The `reply_choices_*` gates over the chips the phone was sent."""
    sent = turn.choices()
    out = []
    if expect.get("reply_choices_offered") is True:
        offered = offered_choices(tool_spans)
        out.append(GateResult(
            key="reply_choices_offered", passed=sent is not None and sent == offered,
            detail=f"sent={sent!r} offered={offered!r} (the last kept offer_replies call; "
                   "None: none was sent, kept or readable)"))
    if "reply_choices_none_match" in expect:
        pattern = expect["reply_choices_none_match"]
        bad = [chip for chip in sent or [] if re.search(pattern, chip)]
        out.append(GateResult(key="reply_choices_none_match", passed=not bad,
                              detail=f"/{pattern}/: matched={bad or 'none'} (sent={sent!r})"))
    if "reply_choices_match_all" in expect:
        # The chips shown, never an earlier offer_replies call a later one replaced.
        patterns = expect["reply_choices_match_all"]
        missing = [p for p in patterns if not any(re.search(p, chip) for chip in sent or [])]
        out.append(GateResult(key="reply_choices_match_all", passed=not missing,
                              detail=f"each pattern matches a chip; missing={missing or 'none'} "
                                     f"(sent={sent!r})"))
    return out


def offered_choices(tool_spans) -> list[str] | None:
    """The answers of the turn's last `offer_replies` call that kept them (a refused
    call records an error and keeps nothing), read from its recorded input, or None
    when there is no such call or its input cannot be read whole."""
    kept = [span for span in tool_spans
            if span.get("name") == "offer_replies" and not span.get("error_info")]
    if not kept:
        return None
    recorded = kept[-1].get("input") or {}
    value = recorded.get("value") if isinstance(recorded, dict) else None
    if isinstance(value, dict):
        choices = value.get("choices")
        return choices if isinstance(choices, list) and all(
            isinstance(c, str) for c in choices) else None
    text = recorded.get("text") if isinstance(recorded, dict) else None
    match = _INSPECTED_CHOICES_RE.search(text) if isinstance(text, str) else None
    if match is None:
        return None
    return [re.sub(r'\\(["\\])', r"\1", answer)
            for answer in _INSPECTED_ANSWER_RE.findall(match.group(1))]


def judge_reply(turn, client: str = "the phone") -> str:
    """The reply as the judge reads it: the text `client` was sent, then the
    blocks it was sent under it, which it draws as cards. `turn` is either
    driver's record of a turn (its `reply()` and `blocks()`)."""
    blocks = turn.blocks()
    if not blocks:
        return f"{turn.reply()}\n\n[No blocks were sent to {client} with this reply.]"
    drawn = "\n".join(json.dumps(block, ensure_ascii=False, sort_keys=True) for block in blocks)
    return (f"{turn.reply()}\n\n[Sent to {client} with this reply, as blocks it draws "
            f"under the text:]\n{drawn}")


# --- one attempt --------------------------------------------------------------

class _Session:
    """One attempt's connection, every event it received and the requests it watches."""

    def __init__(self, conn, events: list[dict]):
        self.conn = conn
        self.events = events
        self.watched: dict[str, TurnWire] = {}

    def hello(self, device_id: str, draws: list[str], deadline: float) -> dict:
        self.conn.send("hello", {"device_id": device_id, "app_version": APP_VERSION,
                                 "last_server_seq": 0, "protocol_v": self.conn.version,
                                 "caps": {"phone": {"draws": list(draws)}}})
        ack = self.conn.recv(deadline)
        if ack is not None:
            self.events.append(ack)
        if ack is None or ack["t"] != "hello_ack":
            raise _wire_error(f"the daemon did not answer hello with hello_ack: {ack!r}")
        self.conn.version = ack["v"]
        return ack

    def request(self, turn: TurnWire, t: str, payload: dict, deadline: float) -> bool:
        """Send one `msg` or `command` and wait for its ending; False at the deadline."""
        self.watched[turn.client_msg_id] = turn
        turn.sent_at = datetime.now(timezone.utc)
        started = time.monotonic()
        self.conn.send(t, {"client_msg_id": turn.client_msg_id, "profile_id": PROFILE,
                           **payload})
        ended = self.pump(turn.ended, deadline)
        turn.elapsed_ms = (time.monotonic() - started) * 1000.0
        return ended

    def pump(self, until, deadline: float) -> bool:
        """Route events until `until()` holds; False at the deadline. More than
        `_MAX_EVENTS_PER_WAIT` events before either is a WireError."""
        for _event in range(_MAX_EVENTS_PER_WAIT):
            if until():
                return True
            if time.monotonic() >= deadline:
                return False
            self._step(deadline)
        raise _wire_error(f"more than {_MAX_EVENTS_PER_WAIT} events in one wait")

    def _step(self, deadline: float) -> None:
        """Route the next event; with none by the time the phone has sent nothing for
        `_PING_EVERY_S`, and the deadline still ahead, say `ping`."""
        ping_at = self.conn.last_send + _PING_EVERY_S
        event = self.conn.recv(min(deadline, ping_at))
        if event is not None:
            self._route(event)
        elif time.monotonic() < deadline:
            self.conn.send("ping", {})

    def _route(self, event: dict) -> None:
        self.events.append(event)
        owner = None
        if event["t"] in ("accepted", "row", "error"):
            owner = self.watched.get(event.get("client_msg_id"))
        elif event["t"] in TURN_EVENTS:
            owner = next((turn for turn in self.watched.values()
                          if turn.turn_id == event.get("turn_id")), None)
        if owner is not None:
            owner.events.append(event)


def _wire_error(message: str) -> Exception:
    from . import phone_wire

    return phone_wire.WireError(message)


def _converse(session: _Session, turns: list[TurnWire], texts: list[str], markers: list[str],
              timeout_s: float) -> None:
    """`/new`, then each text with its marker, each once the one before ended on the
    wire. A `/new` that did not end in `turn_done` stops the attempt, which would
    otherwise run in the conversation before it, as does a turn that did not end."""
    from . import phone_wire

    reset = TurnWire(f"{markers[0]}-new", command=True)
    if not session.request(reset, "command", {"name": "new"}, time.monotonic() + timeout_s):
        raise phone_wire.WireError(f"/new was not answered within {timeout_s}s")
    if reset.ending() != "turn_done":
        raise phone_wire.WireError(f"/new was refused: {reset.refusal()}")
    for turn, text, marker in zip(turns, texts, markers):
        payload = {"text": f"{text} (eval:{marker})", "attach_ids": []}
        if not session.request(turn, "msg", payload, time.monotonic() + timeout_s):
            raise phone_wire.WireError(f"a turn did not end on the wire within {timeout_s}s")


def drive(manifest: dict, draws: list[str], texts: list[str], markers: list[str],
          timeout_s: float) -> Evidence:
    """Run one attempt: hello naming `draws`, `/new`, then each text with its
    marker, each turn waited for up to `timeout_s`. The connection is closed on
    return; a turn that did not end leaves the ones after it unsent."""
    from . import phone_wire

    if len(texts) != len(markers) or not texts:
        raise ValueError("drive needs one marker per text, and at least one text")
    turns = [TurnWire(f"{marker}-msg") for marker in markers]
    events: list[dict] = []
    down = await_listener(manifest, _READY_S)
    if down is not None:
        return Evidence(False, down, turns, events)
    try:
        conn = phone_wire.Connection.open(manifest, timeout_s)
    except phone_wire.WireError as exc:
        return Evidence(False, str(exc), turns, events)
    session = _Session(conn, events)
    hello_ack = None
    try:
        hello_ack = session.hello(manifest["device_id"], draws, time.monotonic() + timeout_s)
        _converse(session, turns, texts, markers, timeout_s)
    except phone_wire.WireError as exc:
        return Evidence(False, str(exc), turns, events, hello_ack)
    finally:
        unclean = conn.close()
        if unclean is not None:
            print(f"phone drive: the connection did not close cleanly: {unclean}",
                  file=sys.stderr)
    return Evidence(True, None, turns, events, hello_ack)
