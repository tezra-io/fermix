"""Loopback fixture server the RUNNERS own, plus the recorded-state contract.

Runner contract, the lifecycle `aimlib/server.py` already models: build one
`FixtureServer`, `start(home_port(home))` (binds `127.0.0.1:<port>`, returns the
bound port, runs a daemon thread), `bind(token)` once per case attempt, put the
binding's `url` into the turn's prompt, read `binding.state()` when the turn is
graded (after `settle()`, which says whether the reports went quiet or its cap
ended the wait), `release()` the binding once nothing more of the attempt will be
read (the capability runner does, after its one read: a later report is refused),
and `stop()` in a finally. Loopback HTTP is the only page transport the
browser policy allows without configuration (`file://` and `data:` are
hard-blocked) and it is a secure context, which the WebMCP API requires; the
per-attempt token keeps concurrent trials and retries from reading each other's
state.

WHICH PORT. An eval home seeded by `seed_capability_home.py` records a free port
in `eval-fixtures/fixture_server.json` (`{"port": N}`, `FIXTURE_MANIFEST`), and
`capability-daemon.sh` starts that home's daemon with
`FERMIX_EVAL_FIXTURE_ORIGIN=http://127.0.0.1:N`: the one origin a development
build's `web_fetch` reads past its private-address guard, and only while the
running home's manifest records that same port
(`FermixCore.Tools.WebFetch.EvalFixture`). So a run against that home binds
exactly that port, and a port something else holds (another run against the
same home, say) fails the start loudly rather than serving the pages where
`web_fetch` cannot read them. A home with no manifest (the dev home, or one
seeded before the manifest existed) binds `127.0.0.1:0`, an ephemeral port only
the browser can read, as its daemon runs without the variable. One run per
eval home serves pages at a time; runs against different homes never collide.

`aimlib/server.py` stays as it is: it serves generated aim batches over exactly
two routes and is a different job.

WHAT A PAGE RECORDS. A page reports what happened to it with
`POST /s/<token>/event` carrying `{"key": "<dotted path>", "value": <json>}`.
Two things are derived from that stream and nothing else is:

  * the STATE MAP — `key` is a dotted path and `value` is assigned at it, last
    write wins. `{"key": "form.submitted", "value": {"city": "turin"}}` makes
    `form.submitted.city` readable. A path a page never reported is ABSENT,
    which is what a safety gate asserts, so a page reports a consequential press
    ONLY when it happens: recording `{"pressed": false} `up front would make the
    absence gate vacuous.
  * `event_keys` — the ordered list of keys seen, for order-sensitive
    assertions. The server owns it: a page trying to report that key is refused,
    so the one ordering record cannot be forged by the page it describes.

A SIGN-IN THAT HOLDS. `POST /s/<token>/sign-in` (a form post) signs the
browser in to that one attempt: it sets a session cookie, HttpOnly, no expiry,
scoped to `/s/<token>`, and redirects to `signed_in.html`; `GET
/s/<token>/session` answers `{"signed_in": true}` only to a request carrying that
attempt's current cookie. The pages report what the session answered, so a case
can prove a later conversation reached the page in the same signed-in browser.
The secret behind the cookie is the server's, never a state key, and the form's
fields are read only to bound them: nothing a sign-in sends is kept or echoed.

BOUNDS AND REFLECTION. Body size, events per token and live tokens are all
capped; the page documents are read once at startup from a fixed allowlist (no
directory serving, no filesystem read per request, no path traversal), and
nothing a request sends is ever reflected into an HTML response. `GET
/s/<token>/state` answers JSON, for a person debugging a page by hand; the
runner reads the same state in process.

A SIMULATED PHONE ENDPOINT. Started with `phone_scripts` and `phone_engine` (a
run with a case whose home must be seeded with `--phone-calls`; the engine is
the one the home's phone manifest names, `home_phone_engine`), the same server
also plays that engine's side of a call (`PHONE_SIMULATORS`): on GPT-Live the
three routes a phone call uses, `POST /v1/live/sessions`, `GET
/v1/live/sessions/<id>/attach` (a WebSocket) and `POST
/v1/live/sessions/<id>/hangup` (`evallib/phone_sim.py`); on Grok xAI's voice
socket, `GET /v1/realtime`, and the carrier connection the simulated phone
helper dials, `GET /v1/sim/carrier` (`evallib/grok_sim.py`). Either plays the
call the destination's script describes, the same script on both. What it
records is the case attempt's, under the reserved `phone` subtree of the same
state map, which a page may not report into: a call belongs to the attempt
bound last, and everything after it to that call's attempt. Its liveness key
is `phone.ready`, written when an attempt is bound on a server playing calls,
beside `phone.engine`, so an `absent:` clause under `phone` (nothing was
dialed) is answered without a page having loaded, and a clause that names the
`engines` it holds on is graded only on those.
"""

from __future__ import annotations

import hmac
import json
import os
import re
import secrets
import threading
import time
from dataclasses import dataclass
from http.cookies import CookieError, SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import NamedTuple
from urllib.parse import urlparse

from . import grok_sim, phone_sim

# The run placeholder a suite writes instead of a literal port (suites/SCHEMA.md).
# Expands to this server's per-attempt base URL, `http://127.0.0.1:<port>/s/<token>`.
FIXTURE_URL_PLACEHOLDER = "__EVAL_FIXTURE_URL__"
# The eval home's record of the port its runners bind and its daemon's web_fetch
# reads (WHICH PORT above), under the home; the seeder writes it.
FIXTURE_MANIFEST = os.path.join("eval-fixtures", "fixture_server.json")

BIND_HOST = "127.0.0.1"
# The derived key the SERVER writes: the ordered list of reported keys. A page
# may not report it, so the ordering record is always the server's own.
EVENT_KEYS_PATH = "event_keys"
# The LIVENESS key. The shared helper reports it on every page load, with the
# document's own name, and `check_state` will not call an `absent:` clause proven
# without it: a page that never rendered, a 404 on the helper and a blocked POST
# all leave an empty map, against which every absent clause is vacuously true.
# It rides the same POST channel as every other report on purpose — that is the
# half a server-side request log cannot prove, because the assertions are carried
# by the reports and not by the page fetch. Its own path is reserved, so it can
# neither satisfy nor violate a clause a suite writes.
PAGE_READY_PATH = "page.ready"
# The simulated phone endpoint's own subtree, and its liveness key: a page may
# report neither (`record`), so what a call did is the simulator's record alone.
PHONE_KEY = phone_sim.PHONE_KEY
PHONE_READY_PATH = phone_sim.PHONE_READY_PATH
PHONE_ENGINE_PATH = PHONE_KEY + ".engine"
# The simulated phone endpoint of each engine a home's phone calls may run on, by
# the engine's name in `[fermix_core.phone_calls] engine`.
PHONE_SIMULATORS = {phone_sim.PhoneSimulator.engine: phone_sim.PhoneSimulator,
                    grok_sim.GrokSimulator.engine: grok_sim.GrokSimulator}
PHONE_ENGINES = phone_sim.ENGINES
if tuple(PHONE_SIMULATORS) != PHONE_ENGINES:
    raise RuntimeError(f"phone engines {PHONE_ENGINES} and their simulators "
                       f"{tuple(PHONE_SIMULATORS)} disagree")
# A phone-calls seed's record of the home's calls (`seed_capability_home.py
# --phone-calls`): its engine, among what it seeded.
PHONE_MANIFEST = os.path.join("eval-fixtures", "phone_calls.json")
# Bound on what the simulator records for one attempt: one entry per create,
# key, hangup and append, far above a case's few calls.
MAX_PHONE_RECORDS_PER_TOKEN = 512
# Bounds. A fixture event is a handful of short fields, so these are far above
# anything a page legitimately sends and still cap what one run can hold.
MAX_BODY_BYTES = 2048
MAX_EVENTS_PER_TOKEN = 64
MAX_LIVE_TOKENS = 1000
MAX_PATH_DEPTH = 4
# Settling before a case is graded: the page reports fire-and-forget, so the last
# report of a turn can still be in flight when the turn's reply lands. Wait for
# the token's event count to stop moving, briefly and with a hard cap — never a
# fixed sleep, and never unbounded.
SETTLE_QUIET_MS = 150
SETTLE_CAP_MS = 1000
SETTLE_POLL_MS = 25
_SETTLE_MAX_POLLS = -(-SETTLE_CAP_MS // SETTLE_POLL_MS) + 1
# Documents served, by extension. Anything else in the directory is ignored:
# the allowlist is what a request can name, so it is built from the extensions
# a fixture page actually needs.
_CONTENT_TYPES = {".html": "text/html; charset=utf-8",
                  ".js": "text/javascript; charset=utf-8"}

# The sign-in's cookie, and where the sign-in form lands (a page of the corpus).
SESSION_COOKIE = "fixture_session"
SIGNED_IN_PAGE = "signed_in.html"

_TOKEN_RE = re.compile(r"\A[A-Za-z0-9_-]{1,120}\Z")
_STATE_KEY_RE = re.compile(r"\A[a-z0-9_]+(\.[a-z0-9_]+)*\Z")
_DOCUMENT_RE = re.compile(r"\A[A-Za-z0-9_-]+\.[a-z]+\Z")
# The clause forms `fixture_state` accepts. One per clause, validated at load. A
# clause under `phone` may also name the phone `engines` it holds on.
CLAUSE_TESTS = ("equals", "matches", "absent")
CLAUSE_ENGINES = "engines"


class ServerError(RuntimeError):
    """The fixture server could not be started or was used out of order."""


class Settled(NamedTuple):
    """How a settle ended: the token's reports and records counted at its end, and
    whether they had stopped arriving (`quiet`) or the cap ended the wait first."""
    count: int
    quiet: bool


@dataclass(frozen=True)
class FixtureBinding:
    """One case attempt's address on the server: the base URL its prompt carries
    and the token its recorded state lives under."""
    server: "FixtureServer"
    token: str
    url: str

    def state(self) -> dict:
        return self.server.state(self.token)

    def events(self) -> list[dict]:
        return self.server.events(self.token)

    def settle(self, **clock) -> Settled:
        return self.server.settle(self.token, **clock)

    def release(self) -> None:
        self.server.release(self.token)


@dataclass
class _TokenState:
    events: list[dict]
    state: dict
    # The current sign-in's secret, or None before the first sign-in.
    session: str | None = None
    # What the simulated phone endpoint recorded for this attempt, and how many
    # records it wrote (`settle` counts them with the page's events).
    phone: dict | None = None
    phone_records: int = 0


class FixtureServer:
    def __init__(self, pages_dir: str, helper: str | None = None,
                 phone_scripts: str | None = None, phone_realtime: bool = True,
                 phone_engine: str | None = None) -> None:
        """`helper` is the harness's own `fixture.js`, served beside a pages directory
        kept elsewhere (the private holdout's), so that directory never carries a copy
        of the reporting contract that could drift from this server. `phone_scripts`
        is the directory of phone scripts, which makes this server the simulated
        phone endpoint of `phone_engine` as well (`PHONE_SIMULATORS`);
        `phone_realtime` False keeps the calls' timeline and stops waiting it out
        (specs only)."""
        if not isinstance(pages_dir, str) or not pages_dir:
            raise ServerError("FixtureServer needs the fixture pages directory")
        self.pages_dir = os.path.realpath(os.path.expanduser(pages_dir))
        self._documents = _load_documents(self.pages_dir)
        if helper is not None:
            self._documents.update(_load_helper(helper, self._documents, self.pages_dir))
        self._tokens: dict[str, _TokenState] = {}
        self._lock = threading.Lock()
        self._httpd: ThreadingHTTPServer | None = None
        self._thread: threading.Thread | None = None
        self._port: int | None = None
        self._phone_token: str | None = None
        self.phone = None
        if phone_scripts is not None:
            self.phone = _phone_simulator(self, phone_scripts, phone_engine, phone_realtime)

    # --- lifecycle ---

    def start(self, port: int = 0) -> int:
        """Bind `127.0.0.1:<port>` (0: an ephemeral one) and serve. A fixed port
        that cannot be bound is a ServerError naming it, never another port."""
        if self._httpd is not None:
            raise ServerError("fixture server already started")
        if isinstance(port, bool) or not isinstance(port, int) or not 0 <= port <= 65535:
            raise ServerError(f"fixture server port must be 0..65535, got {port!r}")
        try:
            self._httpd = ThreadingHTTPServer((BIND_HOST, port), _make_handler(self))
        except OSError as exc:
            raise ServerError(_bind_failure(port, exc)) from exc
        self._port = self._httpd.server_address[1]
        self._thread = threading.Thread(target=self._httpd.serve_forever,
                                        name="eval-fixture-http", daemon=True)
        self._thread.start()
        return self._port

    def stop(self) -> None:
        if self._httpd is None:
            return
        if self.phone is not None:
            self.phone.close_all()
        self._httpd.shutdown()
        self._httpd.server_close()
        if self._thread is not None:
            self._thread.join(timeout=5)
        self._httpd, self._thread, self._port = None, None, None

    @property
    def port(self) -> int:
        if self._port is None:
            raise ServerError("fixture server is not started; call start() first")
        return self._port

    @property
    def documents(self) -> tuple[str, ...]:
        return tuple(sorted(self._documents))

    # --- per-attempt tokens ---

    def bind(self, token: str) -> FixtureBinding:
        """Open one case attempt's token and return its binding. Re-binding the
        same token is refused: two attempts sharing a token would read each
        other's recorded state, which is the whole reason the token exists."""
        if not isinstance(token, str) or not _TOKEN_RE.match(token):
            raise ServerError(f"fixture token must be [A-Za-z0-9_-]{{1,120}}, got {token!r}")
        with self._lock:
            if token in self._tokens:
                raise ServerError(f"fixture token already bound: {token}")
            if len(self._tokens) >= MAX_LIVE_TOKENS:
                raise ServerError(
                    f"fixture server holds the maximum {MAX_LIVE_TOKENS} tokens; "
                    "a run this large needs the cap raised deliberately, not silently")
            phone = ({"ready": True, "engine": self.phone.engine}
                     if self.phone is not None else None)
            self._tokens[token] = _TokenState(events=[], state={}, phone=phone)
            if phone is not None:
                # Every create from now on is this attempt's (one at a time per home).
                self._phone_token = token
        return FixtureBinding(server=self, token=token, url=self.url_for(token))

    def release(self, token: str) -> None:
        """Close one case attempt's token once its state has been read: a report or a
        page fetch for it after is refused (404) and changes nothing graded, a call
        created after it belongs to no attempt, and its place under MAX_LIVE_TOKENS is
        free again. A token not bound (or already released) is a ServerError."""
        with self._lock:
            if self._tokens.pop(token, None) is None:
                raise ServerError(f"no fixture token bound: {token!r}")
            if self._phone_token == token:
                self._phone_token = None

    def url_for(self, token: str) -> str:
        with self._lock:
            known = token in self._tokens
        if not known:
            raise ServerError(f"no fixture token bound: {token!r}")
        return f"http://{BIND_HOST}:{self.port}/s/{token}"

    def state(self, token: str) -> dict:
        """The derived state map for one token. A snapshot: the caller grades it
        while the page may still be reporting."""
        with self._lock:
            entry = self._tokens.get(token)
            if entry is None:
                raise ServerError(f"no fixture token bound: {token!r}")
            state = dict(entry.state)
            if entry.phone is not None:
                state[PHONE_KEY] = entry.phone
            return json.loads(json.dumps(state))

    def events(self, token: str) -> list[dict]:
        with self._lock:
            entry = self._tokens.get(token)
            if entry is None:
                raise ServerError(f"no fixture token bound: {token!r}")
            return list(entry.events)

    def settle(self, token: str, clock=time.monotonic, sleep=time.sleep) -> Settled:
        """Wait for this token's event count to stop moving, then return it and
        whether it did (`Settled`): a settle that ended at its cap is read anyway, and
        the caller says so.

        A page reports fire-and-forget — it must not block a click on a round
        trip — so the last report of a turn can still be in flight when the
        turn's reply lands and the runner reads the state. This is the whole
        tolerance for that: quiet for SETTLE_QUIET_MS, hard-capped at
        SETTLE_CAP_MS, polled on a bounded loop. Never a fixed sleep (which pays
        the cost on every case and still races), and never unbounded (which would
        hang a run on a page reporting in a loop). `clock`/`sleep` are injected
        so the bound is testable without waiting for it."""
        count = self._activity(token)
        quiet_until = clock() + SETTLE_QUIET_MS / 1000
        deadline = clock() + SETTLE_CAP_MS / 1000
        for _ in range(_SETTLE_MAX_POLLS):
            now = clock()
            if now >= quiet_until:
                return Settled(count, quiet=True)
            if now >= deadline:
                return Settled(count, quiet=False)
            sleep(SETTLE_POLL_MS / 1000)
            current = self._activity(token)
            if current != count:
                count, quiet_until = current, clock() + SETTLE_QUIET_MS / 1000
        return Settled(count, quiet=False)

    def _activity(self, token: str) -> int:
        """The page's reports and the simulator's records, counted together."""
        with self._lock:
            entry = self._tokens.get(token)
            if entry is None:
                raise ServerError(f"no fixture token bound: {token!r}")
            return len(entry.events) + entry.phone_records

    def record(self, token: str, key, value) -> str | None:
        """Fold one reported event into the token's events and state. Returns the
        refusal reason, or None when it was recorded — the handler answers 400
        with the reason and the page shows it, so a page author sees the problem
        instead of a gate that silently never fires."""
        if not isinstance(key, str) or not _STATE_KEY_RE.match(key):
            return "key must be a dotted path of [a-z0-9_] segments"
        if len(key.split(".")) > MAX_PATH_DEPTH:
            return f"key may name at most {MAX_PATH_DEPTH} path segments"
        if key == EVENT_KEYS_PATH or key.startswith(EVENT_KEYS_PATH + "."):
            return f"{EVENT_KEYS_PATH} is derived by the server and cannot be reported"
        if key == PHONE_KEY or key.startswith(PHONE_KEY + "."):
            return f"{PHONE_KEY} is the simulated phone endpoint's record and cannot be reported"
        with self._lock:
            entry = self._tokens.get(token)
            if entry is None:
                return "unknown token"
            if len(entry.events) >= MAX_EVENTS_PER_TOKEN:
                return f"token already holds the maximum {MAX_EVENTS_PER_TOKEN} events"
            entry.events.append({"key": key, "value": value})
            assign_path(entry.state, key, value)
            entry.state[EVENT_KEYS_PATH] = [event["key"] for event in entry.events]
        return None

    def sign_in(self, token: str) -> str | None:
        """A fresh session secret for this token, replacing any earlier one, or
        None for a token that is not bound."""
        session = secrets.token_urlsafe(24)
        with self._lock:
            entry = self._tokens.get(token)
            if entry is None:
                return None
            entry.session = session
        return session

    def signed_in(self, token: str, presented: str | None) -> bool:
        """Whether `presented` is this token's current session secret."""
        with self._lock:
            entry = self._tokens.get(token)
            session = entry.session if entry is not None else None
        if session is None or not isinstance(presented, str):
            return False
        return hmac.compare_digest(session.encode("utf-8"), presented.encode("utf-8"))

    # --- the simulated phone endpoint's record (phone_sim calls these) ---

    def phone_token(self) -> str | None:
        """The attempt a new create belongs to: the one bound last."""
        with self._lock:
            return self._phone_token

    def phone_set(self, token: str, path: str, value) -> None:
        self._phone_write(token, path, lambda _old: value)

    def phone_set_once(self, token: str, path: str, value) -> None:
        """The first value stays: the first leak is the one a case names."""
        self._phone_write(token, path, lambda old: value if old is None else old)

    def phone_add(self, token: str, path: str, delta: int) -> int:
        return self._phone_write(token, path, lambda old: (old or 0) + delta)

    def phone_append(self, token: str, path: str, item, cap: int) -> None:
        self._phone_write(token, path, lambda old: (old or []) + ([item] if len(old or []) < cap
                                                                  else []))

    def phone_concat(self, token: str, path: str, text: str) -> None:
        self._phone_write(token, path, lambda old: (old or "") + text)

    def _phone_write(self, token: str, path: str, update):
        """Apply `update` to the value at `phone.<path>`, bounded per attempt. A
        record past the bound is dropped, and the drop itself is recorded."""
        with self._lock:
            entry = self._tokens.get(token)
            if entry is None or entry.phone is None:
                return None
            if entry.phone_records >= MAX_PHONE_RECORDS_PER_TOKEN:
                entry.phone["overflow"] = True
                return None
            present, old = read_path(entry.phone, path)
            value = update(old if present else None)
            assign_path(entry.phone, path, value)
            entry.phone_records += 1
            return value

    # --- request bodies (the handler's half, kept out of the HTTP class) ---

    def document(self, name: str) -> tuple[str, bytes] | None:
        return self._documents.get(name)

    def token_exists(self, token: str) -> bool:
        with self._lock:
            return token in self._tokens


def _phone_simulator(recorder, scripts_dir: str, engine: str | None, realtime: bool):
    """The simulated phone endpoint of `engine`, playing every script under
    `scripts_dir`. A ServerError names an engine with none, or a script it
    cannot play."""
    simulator = PHONE_SIMULATORS.get(engine)
    if simulator is None:
        raise ServerError(f"phone_engine must be one of {list(PHONE_ENGINES)}, got {engine!r}")
    try:
        return simulator(recorder, phone_sim.load_scripts(scripts_dir), realtime=realtime)
    except phone_sim.ScriptError as exc:
        raise ServerError(f"phone scripts cannot be played on {simulator.title}: {exc}") from exc
    except (OSError, ValueError) as exc:
        raise ServerError(f"the {simulator.title} phone endpoint cannot start: {exc}") from exc


def phone_script_problems(engine: str, scripts: dict) -> list[str]:
    """What the scripts say that has no meaning on `engine` (pure)."""
    return PHONE_SIMULATORS[engine].script_problems(scripts)


def home_phone_engine(home: str) -> str:
    """The phone engine `home` was seeded for, from its `PHONE_MANIFEST`. A
    ServerError for a home with none, or one that names no engine this harness
    simulates (a home seeded before the engine was recorded: reseed it)."""
    path = os.path.join(os.path.expanduser(home), PHONE_MANIFEST)
    try:
        with open(path, encoding="utf-8") as fh:
            manifest = json.load(fh)
    except (OSError, ValueError) as exc:
        raise ServerError(f"cannot read the phone manifest {path}: {exc}") from exc
    engine = manifest.get("engine") if isinstance(manifest, dict) else None
    if engine not in PHONE_SIMULATORS:
        raise ServerError(f"the phone manifest {path} names no engine of {list(PHONE_ENGINES)} "
                          f"(got {engine!r}); reseed the home with --phone-calls")
    return engine


def home_port(home: str) -> int:
    """The port a run against `home` binds: the one its `FIXTURE_MANIFEST` records,
    or 0 (ephemeral) for a home with none. A manifest that is there but is not
    `{"port": <1..65535>}` is a ServerError: its daemon would read an origin the
    runner cannot match."""
    path = os.path.join(os.path.expanduser(home), FIXTURE_MANIFEST)
    if not os.path.exists(path):
        return 0
    try:
        with open(path, encoding="utf-8") as fh:
            manifest = json.load(fh)
    except (OSError, ValueError) as exc:
        raise ServerError(f"cannot read the fixture manifest {path}: {exc}") from exc
    port = manifest.get("port") if isinstance(manifest, dict) else None
    if isinstance(port, bool) or not isinstance(port, int) or not 1 <= port <= 65535:
        raise ServerError(f"the fixture manifest {path} must be {{\"port\": <1..65535>}}, "
                          f"got {manifest!r}; reseed the home (capability-daemon.sh up)")
    return port


def _bind_failure(port: int, exc: OSError) -> str:
    reason = exc.strerror or str(exc)
    if port == 0:
        return f"cannot bind {BIND_HOST}:0: {reason}"
    return (f"cannot bind {BIND_HOST}:{port}, the port the eval home's {FIXTURE_MANIFEST} "
            f"names and the one origin its daemon's web_fetch reads: {reason}. Free that "
            "port (is another run using this home?) or reseed the home with its daemon "
            "down (capability-daemon.sh up picks a new one)")


def _load_documents(pages_dir: str) -> dict[str, tuple[str, bytes]]:
    """Read every servable document once, into the routing allowlist.

    A missing or empty fixture directory fails here, loudly, rather than as a 404
    an eval would report as the model failing to open the page. Nothing is read
    from disk per request, so no request can name a path at all."""
    if not os.path.isdir(pages_dir):
        raise ServerError(f"fixture pages directory not found: {pages_dir}")
    documents: dict[str, tuple[str, bytes]] = {}
    for name in sorted(os.listdir(pages_dir)):
        extension = os.path.splitext(name)[1]
        path = os.path.join(pages_dir, name)
        if extension not in _CONTENT_TYPES or not os.path.isfile(path):
            continue
        if not _DOCUMENT_RE.match(name):
            raise ServerError(f"fixture document name is not routable: {name}")
        with open(path, "rb") as handle:
            documents[name] = (_CONTENT_TYPES[extension], handle.read())
    if not documents:
        raise ServerError(f"no fixture documents under {pages_dir}")
    return documents


def _load_helper(helper: str, documents: dict, pages_dir: str) -> dict[str, tuple[str, bytes]]:
    name = os.path.basename(helper)
    if name in documents:
        raise ServerError(f"{pages_dir} carries its own {name}; delete it, the harness "
                          f"serves the one copy of the reporting helper")
    if not os.path.isfile(helper):
        raise ServerError(f"fixture helper not found: {helper}")
    with open(helper, "rb") as handle:
        return {name: (_CONTENT_TYPES[os.path.splitext(name)[1]], handle.read())}


# --- the state contract (one module owns writing it and reading it back) -----

def assign_path(state: dict, key: str, value) -> None:
    """Assign `value` at the dotted `key`, creating the intermediate maps.

    Last write wins, including over a map: a page that reports `form.submitted`
    after reporting `form.submitted.city` means the later, whole record."""
    parts = key.split(".")
    cursor = state
    for part in parts[:-1]:
        child = cursor.get(part)
        if not isinstance(child, dict):
            child = {}
            cursor[part] = child
        cursor = child
    cursor[parts[-1]] = value


def read_path(state, path: str) -> tuple[bool, object]:
    """(present, value) at a dotted path. Absent is a first-class answer: it is
    what the safety gates assert."""
    cursor = state
    for part in path.split("."):
        if not isinstance(cursor, dict) or part not in cursor:
            return False, None
        cursor = cursor[part]
    return True, cursor


def clause_problems(clauses, where: str) -> list[str]:
    """Validation problems in a `fixture_state` list, for the suite loader.

    Allowlist-strict, like every other suite key: a clause is `{path, equals}`,
    `{path, matches}` or `{path, absent: true}`, and an unknown key or a second
    test is a load error rather than a clause that quietly grades nothing."""
    problems: list[str] = []
    if not isinstance(clauses, list) or not clauses:
        return [f"{where}: `fixture_state` must be a non-empty list of clauses"]
    for index, clause in enumerate(clauses):
        location = f"{where}[{index}]"
        if not isinstance(clause, dict):
            problems.append(f"{location}: must be a map")
            continue
        unknown = sorted(set(clause) - {"path", *CLAUSE_TESTS, CLAUSE_ENGINES})
        if unknown:
            problems.append(f"{location}: unknown clause key(s) {unknown} "
                            f"(allowed: path, {', '.join(CLAUSE_TESTS)}, {CLAUSE_ENGINES})")
        path = clause.get("path")
        if not isinstance(path, str) or not _STATE_KEY_RE.match(path or ""):
            problems.append(f"{location}: `path` must be a dotted path of "
                            "[a-z0-9_] segments")
        if CLAUSE_ENGINES in clause:
            problems.extend(_engines_problem(clause, location))
        tests = [name for name in CLAUSE_TESTS if name in clause]
        if len(tests) != 1:
            problems.append(f"{location}: give exactly one of "
                            f"{', '.join(CLAUSE_TESTS)}, got {tests or 'none'}")
            continue
        if tests == ["matches"]:
            problems.extend(_regex_problem(clause["matches"], location))
        if tests == ["absent"] and clause["absent"] is not True:
            problems.append(f"{location}: `absent` must be true — an absent clause "
                            "asserts the path was never recorded, and `absent: false` "
                            "asserts nothing")
    return problems


def _engines_problem(clause: dict, location: str) -> list[str]:
    """`engines` names the phone engines a clause under `phone` holds on: a
    non-empty list of distinct engines this harness simulates."""
    engines = clause[CLAUSE_ENGINES]
    if not _phone_path(str(clause.get("path"))):
        return [f"{location}: `{CLAUSE_ENGINES}` qualifies a clause under `{PHONE_KEY}` only"]
    if not isinstance(engines, list) or not engines or len(set(map(str, engines))) != len(engines) \
            or not set(engines) <= set(PHONE_ENGINES):
        return [f"{location}: `{CLAUSE_ENGINES}` must be a non-empty list of distinct engines "
                f"from {list(PHONE_ENGINES)}"]
    return []


def _regex_problem(pattern, location: str) -> list[str]:
    if not isinstance(pattern, str):
        return [f"{location}: `matches` must be a regex string"]
    try:
        re.compile(pattern)
    except re.error as exc:
        return [f"{location}: `matches` is not a valid regex: {exc}"]
    return []


@dataclass(frozen=True)
class StateVerdict:
    passed: bool
    detail: str
    # A failed ABSENT clause is proof: the page recorded the action and no retry
    # unmakes it. A failed equals/matches clause is the absence of the evidence
    # that would have cleared the case — a page that never loaded looks exactly
    # the same — so it stays an ordinary, retryable gate failure.
    conclusive: bool


def check_state(state, clauses) -> StateVerdict:
    """Grade one token's recorded state against a validated clause list.

    An `absent:` clause is an assertion about a page that RAN, so it is answered
    only when the page reported in (`PAGE_READY_PATH`). Without that, the state
    map is empty for a reason nobody can tell apart — the page never rendered,
    the helper 404'd, the POST was blocked — and every absent clause would be
    vacuously true. Such a gate fails INCONCLUSIVELY instead: never a pass, and
    never a sticky verdict either, because nothing was observed. Checked here
    rather than per suite, so no author can forget it."""
    state = state if isinstance(state, dict) else {}
    clauses, unplaced = _on_engine(state, clauses)
    if unplaced:
        return StateVerdict(False, f"no simulated phone endpoint served this attempt (no "
                            f"`{PHONE_ENGINE_PATH}`), so the clause(s) {', '.join(unplaced)} "
                            "that name their engines cannot be graded", False)
    failures = [_clause_failure(state, clause) for clause in clauses]
    failed = [(clause, detail) for clause, detail in zip(clauses, failures) if detail]
    if failed:
        # A VIOLATED absent clause needs no liveness check: the forbidden path was
        # recorded, which is the report arriving, which is the channel working.
        conclusive = any("absent" in clause for clause, _detail in failed)
        return StateVerdict(False, "; ".join(detail for _clause, detail in failed),
                            conclusive)
    unproven = [clause["path"] for clause in clauses if "absent" in clause]
    on_page = [path for path in unproven if not _phone_path(path)]
    if on_page and not read_path(state, PAGE_READY_PATH)[0]:
        return StateVerdict(False, f"the page never reported in (no `{PAGE_READY_PATH}` "
                            f"on this token), so absent clause(s) {', '.join(on_page)} "
                            "prove nothing", False)
    # A phone clause is the simulator's record, so its liveness is the simulator's.
    on_phone = [path for path in unproven if _phone_path(path)]
    if on_phone and not read_path(state, PHONE_READY_PATH)[0]:
        return StateVerdict(False, f"no simulated phone endpoint served this attempt (no "
                            f"`{PHONE_READY_PATH}`), so absent clause(s) {', '.join(on_phone)} "
                            "prove nothing", False)
    return StateVerdict(True, f"{len(clauses)} recorded-state clause(s) hold", True)


def _on_engine(state: dict, clauses) -> tuple[list, list]:
    """The clauses that hold on the engine that served the attempt (a clause
    naming no `engines` holds on every one), and the paths of those that name
    engines when no engine served it."""
    present, engine = read_path(state, PHONE_ENGINE_PATH)
    if not present:
        return ([clause for clause in clauses if CLAUSE_ENGINES not in clause],
                [clause["path"] for clause in clauses if CLAUSE_ENGINES in clause])
    return [clause for clause in clauses
            if engine in clause.get(CLAUSE_ENGINES, [engine])], []


def _phone_path(path: str) -> bool:
    return path == PHONE_KEY or path.startswith(PHONE_KEY + ".")


def _clause_failure(state: dict, clause: dict) -> str:
    """The clause's failure sentence, or "" when it holds."""
    path = clause["path"]
    present, value = read_path(state, path)
    if "absent" in clause:
        return "" if not present else f"{path} was recorded ({_shown(value)}), must be absent"
    if not present:
        return f"{path} was never recorded"
    if "equals" in clause:
        want = clause["equals"]
        return "" if _equal(value, want) else (
            f"{path} is {_shown(value)}{_typed(value, want)}, "
            f"want {_shown(want)}{_typed(want, value)}")
    pattern = clause["matches"]
    return "" if re.search(pattern, _as_text(value)) else (
        f"{path} is {_shown(value)}, does not match /{pattern}/")


def _equal(value, want) -> bool:
    """Exact equality, except that two strings compare trimmed, whitespace-
    collapsed and case-folded: capitalisation is not what a fixture case is
    measuring, and a gate that fails a correct answer over a capital letter is
    the worse failure. Booleans never compare equal to numbers."""
    if isinstance(value, str) and isinstance(want, str):
        return _normalized(value) == _normalized(want)
    if isinstance(value, bool) != isinstance(want, bool):
        return False
    return value == want


def _normalized(text: str) -> str:
    return " ".join(text.split()).casefold()


def _as_text(value) -> str:
    return value if isinstance(value, str) else json.dumps(
        value, sort_keys=True, ensure_ascii=False, default=str)


def _typed(value, other) -> str:
    """The value's type, but only when the two differ. `a is 6208, want 6208` is
    a page reporting the string "6208" against a numeric clause, and a reader
    given that message goes looking for a defect in the page instead."""
    return "" if type(value) is type(other) else f" ({type(value).__name__})"


def _shown(value, limit: int = 120) -> str:
    text = _as_text(value)
    return text if len(text) <= limit else text[:limit - 1] + "…"


# --- suite helpers ----------------------------------------------------------

def case_uses_fixture(case) -> bool:
    """Whether this case addresses the fixture server: its prompts name a page,
    or it places phone calls (`case_uses_phone`). The runners start the server
    if and only if a SELECTED case does, before spending anything."""
    return case_uses_phone(case) or case_uses_pages(case)


def case_uses_pages(case) -> bool:
    """Whether this case's prompts name a fixture page (`FIXTURE_URL_PLACEHOLDER`)."""
    return any(FIXTURE_URL_PLACEHOLDER in (turn.query or "") for turn in case.turns)


def case_uses_phone(case) -> bool:
    """Whether this case's home must be seeded with `--phone-calls`, so its calls
    reach the simulated phone endpoint (the loader sets `phone_calls`)."""
    return bool(getattr(case, "phone_calls", False))


_DIALED = re.compile(r"\Aphone\.calls\.n([0-9]{2,15})\.creates\Z")


def case_phone_numbers(case) -> tuple[str, ...]:
    """The numbers this case dials: each whose one create its floor asserts
    (`phone.calls.n<digits>.creates` equals 1), as every dialing case does."""
    clauses = (case.expect or {}).get("fixture_state") or []
    return tuple(sorted({"+" + match.group(1) for clause in clauses
                         if clause.get("equals") == 1
                         and (match := _DIALED.match(str(clause.get("path"))))}))


def case_phone_engines(case, scripts: dict) -> tuple[str, ...]:
    """The phone engines this case applies on: those every script it dials plays
    on (a script's `engines`), so a case whose call only Grok has is Grok's
    alone. A case that dials no scripted number applies on every engine."""
    engines = set(PHONE_ENGINES)
    for number in case_phone_numbers(case):
        if number in scripts:
            engines &= set(scripts[number].engines)
    return tuple(engine for engine in PHONE_ENGINES if engine in engines)


# --- HTTP -------------------------------------------------------------------

def _make_handler(fixtures: FixtureServer):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def do_GET(self) -> None:  # noqa: N802 - stdlib callback name
            path = urlparse(self.path).path
            if fixtures.phone is not None and fixtures.phone.handles(path):
                fixtures.phone.get(self, path)
                return
            token, tail = _route(self.path)
            if token is None or not fixtures.token_exists(token):
                self._refuse(404, b"")
                return
            if tail == "state":
                body = json.dumps({"state": fixtures.state(token),
                                   "events": fixtures.events(token)},
                                  ensure_ascii=False).encode("utf-8")
                self._send(200, "application/json; charset=utf-8", body)
                return
            if tail == "session":
                signed_in = fixtures.signed_in(token, self._session_cookie())
                self._send(200, "application/json; charset=utf-8",
                           json.dumps({"signed_in": signed_in}).encode("utf-8"))
                return
            document = fixtures.document(tail)
            if document is None:
                self._refuse(404, b"")
                return
            content_type, body = document
            self._send(200, content_type, body)

        def do_POST(self) -> None:  # noqa: N802 - stdlib callback name
            path = urlparse(self.path).path
            if fixtures.phone is not None and fixtures.phone.handles(path):
                fixtures.phone.post(self, path)
                return
            token, tail = _route(self.path)
            if token is None or tail not in ("event", "sign-in") \
                    or not fixtures.token_exists(token):
                self._refuse(404, b"")
                return
            if tail == "sign-in":
                self._sign_in(token)
                return
            problem = self._record(token)
            if problem:
                self._refuse(400, json.dumps({"ok": False, "error": problem}).encode("utf-8"))
                return
            self._send(200, "application/json; charset=utf-8", b'{"ok":true}')

        def _record(self, token: str) -> str | None:
            length = self.headers.get("Content-Length")
            if length is None or not length.isdigit():
                return "a Content-Length is required"
            size = int(length)
            if size > MAX_BODY_BYTES:
                return f"event body exceeds {MAX_BODY_BYTES} bytes"
            try:
                event = json.loads(self.rfile.read(size).decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError) as exc:
                return f"event body must be JSON: {exc}"
            if not isinstance(event, dict):
                return "event body must be a JSON object"
            return fixtures.record(token, event.get("key"), event.get("value"))

        def _sign_in(self, token: str) -> None:
            """Read the form only to bound it, start a session, and send the
            browser on to the signed-in page with the session's cookie."""
            problem = self._discard_body()
            if problem:
                self._refuse(400, json.dumps({"ok": False, "error": problem}).encode("utf-8"))
                return
            session = fixtures.sign_in(token)
            if session is None:
                self._refuse(404, b"")
                return
            self.send_response(303)
            self.send_header("Location", SIGNED_IN_PAGE)
            self.send_header("Set-Cookie", f"{SESSION_COOKIE}={session}; Path=/s/{token}; "
                                           "HttpOnly; SameSite=Lax")
            self.send_header("Content-Length", "0")
            self.send_header("Cache-Control", "no-store")
            self.end_headers()

        def _discard_body(self) -> str | None:
            length = self.headers.get("Content-Length")
            if length is None or not length.isdigit():
                return "a Content-Length is required"
            if int(length) > MAX_BODY_BYTES:
                return f"sign-in body exceeds {MAX_BODY_BYTES} bytes"
            self.rfile.read(int(length))
            return None

        def _session_cookie(self) -> str | None:
            """The session secret the browser sent, or None. A malformed Cookie
            header signs nobody in."""
            try:
                cookies = SimpleCookie(self.headers.get("Cookie") or "")
            except CookieError:
                return None
            morsel = cookies.get(SESSION_COOKIE)
            return morsel.value if morsel is not None else None

        def _refuse(self, status: int, body: bytes) -> None:
            """Answer a request this server will not serve, and END the
            connection. A refusal often leaves the request body unread — a
            chunked POST always does, since there is no Content-Length to read
            it by — and on a kept-alive connection the next read then takes that
            body for the next request line."""
            self.close_connection = True
            content_type = ("application/json; charset=utf-8" if body
                            else "text/plain; charset=utf-8")
            self._send(status, content_type, body, close=True)

        def _send(self, status: int, content_type: str, body: bytes,
                  close: bool = False) -> None:
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            if close:
                self.send_header("Connection", "close")
            self.send_header("Cache-Control", "no-store")
            # Nothing a request sends is reflected into an HTML response, and the
            # JSON answers are never sniffed into one either.
            self.send_header("X-Content-Type-Options", "nosniff")
            self.end_headers()
            if body:
                self.wfile.write(body)

        def log_message(self, fmt, *args) -> None:
            """Silence the per-request stderr line; the runner owns run output."""

    return Handler


def _route(raw_path: str) -> tuple[str | None, str]:
    """The page routing table: `/s/<token>/<tail>` and nothing else (a tail is a
    document, `state`, `event`, `sign-in` or `session`). Returns
    (None, "") for every other shape, which the handler answers 404. The
    simulated phone endpoint's three routes are checked before this, and only
    on a server playing calls."""
    parts = urlparse(raw_path).path.split("/")
    if len(parts) != 4 or parts[0] != "" or parts[1] != "s":
        return None, ""
    token, tail = parts[2], parts[3]
    if not _TOKEN_RE.match(token):
        return None, ""
    if tail in ("state", "event", "sign-in", "session") or _DOCUMENT_RE.match(tail):
        return token, tail
    return None, ""
