#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pytest>=8.4", "pyyaml>=6,<7", "certifi", "anthropic>=1.13,<2"]
# ///
"""Specs for the runner-owned fixture server and the `fixture_state` assertion:
the routing table and its bounds, the event -> state derivation, the gate's two
failure kinds, what the loader refuses, the per-attempt token both runners
bind, and the port each binds: the one an eval home's manifest names, else an
ephemeral one. The server binds loopback ports inside the tests and is driven
with urllib; no daemon, no Opik, no spend.
Run: `uv run bin/test_fixture_server.py`."""
from __future__ import annotations

import json
import os
import socket
import sys
import urllib.error
import urllib.request

import pytest
import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import run_capability as rc  # noqa: E402
import run_eval  # noqa: E402
from evallib import fixture_server as fx  # noqa: E402
from evallib import grade, suites  # noqa: E402

PAGES_DIR = os.path.join(os.path.dirname(HERE), "suites", "fixtures", "browser")


@pytest.fixture()
def served():
    server = fx.FixtureServer(PAGES_DIR)
    server.start()
    try:
        yield server
    finally:
        server.stop()


def _get(url: str) -> tuple[int, str]:
    try:
        with urllib.request.urlopen(url, timeout=5) as response:
            return response.status, response.read().decode("utf-8")
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read().decode("utf-8")


def _post(url: str, payload, raw: bytes | None = None) -> tuple[int, str]:
    body = raw if raw is not None else json.dumps(payload).encode("utf-8")
    request = urllib.request.Request(url, data=body, method="POST",
                                     headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(request, timeout=5) as response:
            return response.status, response.read().decode("utf-8")
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read().decode("utf-8")


# --- routing ----------------------------------------------------------------

def test_a_bound_token_serves_the_pages_and_the_helper(served):
    binding = served.bind("run-case-t1")
    status, body = _get(f"{binding.url}/form.html")
    assert status == 200 and "Conference registration" in body
    status, helper = _get(f"{binding.url}/fixture.js")
    assert status == 200 and "fixtureReport" in helper


def test_every_other_route_is_404(served):
    binding = served.bind("tok-a")
    for path in ("/../../etc/passwd", "/nope.html", "/form.html/extra", "/"):
        assert _get(f"{binding.url}{path}")[0] == 404
    # Another token's namespace does not exist until it is bound, and neither
    # does a page outside the startup allowlist.
    assert _get(f"http://127.0.0.1:{served.port}/s/unbound/form.html")[0] == 404
    assert _get(f"http://127.0.0.1:{served.port}/other")[0] == 404


def test_a_page_cannot_be_read_through_a_traversal_token(served):
    served.bind("tok-b")
    assert _get(f"http://127.0.0.1:{served.port}/s/..%2f..%2fetc/passwd")[0] == 404


def test_documents_are_the_startup_allowlist(served):
    assert "form.html" in served.documents and "fixture.js" in served.documents
    assert all(name.endswith((".html", ".js")) for name in served.documents)


def test_a_missing_pages_directory_fails_loudly(tmp_path):
    with pytest.raises(fx.ServerError):
        fx.FixtureServer(os.path.join(str(tmp_path), "nothing-here"))


def test_an_empty_pages_directory_fails_loudly(tmp_path):
    with pytest.raises(fx.ServerError):
        fx.FixtureServer(str(tmp_path))


def test_the_harness_helper_is_served_beside_another_pages_directory(tmp_path):
    (tmp_path / "profile.html").write_text("<p>profile</p>")
    server = fx.FixtureServer(str(tmp_path), helper=os.path.join(PAGES_DIR, "fixture.js"))
    assert server.documents == ("fixture.js", "profile.html")
    server.start()
    try:
        status, helper = _get(f"{server.bind('tok-h').url}/fixture.js")
    finally:
        server.stop()
    assert status == 200 and "fixtureReport" in helper


def test_a_pages_directory_carrying_its_own_helper_is_refused(tmp_path):
    (tmp_path / "fixture.js").write_text("// a stale copy")
    with pytest.raises(fx.ServerError, match="fixture.js"):
        fx.FixtureServer(str(tmp_path), helper=os.path.join(PAGES_DIR, "fixture.js"))


# --- the port ---------------------------------------------------------------

def _free_port() -> int:
    probe = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        probe.bind((fx.BIND_HOST, 0))
        return probe.getsockname()[1]
    finally:
        probe.close()


def _home(tmp_path, manifest=None, raw: str | None = None):
    """An eval home, with the fixture manifest written as given (or not at all)."""
    home = tmp_path / "brindle-eval"
    (home / "eval-fixtures").mkdir(parents=True)
    if manifest is not None or raw is not None:
        text = raw if raw is not None else json.dumps(manifest)
        (home / fx.FIXTURE_MANIFEST).write_text(text)
    return str(home)


def test_a_home_without_the_manifest_binds_an_ephemeral_port(tmp_path):
    # The dev home, or one seeded before the manifest: its daemon runs without
    # the origin, so only the browser reads the pages, as before.
    assert fx.home_port(_home(tmp_path)) == 0


def test_a_home_with_the_manifest_binds_exactly_its_port(tmp_path):
    port = _free_port()
    home = _home(tmp_path, {"port": port})
    assert fx.home_port(home) == port
    server = fx.FixtureServer(PAGES_DIR)
    assert server.start(fx.home_port(home)) == port
    try:
        binding = server.bind("run-case-t1")
        assert binding.url == f"http://127.0.0.1:{port}/s/run-case-t1"
        assert _get(f"{binding.url}/form.html")[0] == 200
    finally:
        server.stop()


@pytest.mark.parametrize("raw", [
    "", "not json", "[]", "{}", '{"port": "4173"}', '{"port": 0}', '{"port": 65536}',
    '{"port": true}', '{"port": 41.5}', '{"door_port": 4173}'])
def test_a_manifest_in_any_other_form_is_refused(tmp_path, raw):
    with pytest.raises(fx.ServerError, match="fixture manifest"):
        fx.home_port(_home(tmp_path, raw=raw))


def test_a_taken_port_fails_loudly_naming_it_and_never_binds_another(tmp_path):
    holder = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        holder.bind((fx.BIND_HOST, 0))
        holder.listen(1)
        port = holder.getsockname()[1]
        server = fx.FixtureServer(PAGES_DIR)
        with pytest.raises(fx.ServerError) as refused:
            server.start(port)
        assert f"127.0.0.1:{port}" in str(refused.value)
        assert fx.FIXTURE_MANIFEST in str(refused.value)
        # Not started on some other port, and free to try again once the port is.
        with pytest.raises(fx.ServerError, match="not started"):
            _ = server.port
    finally:
        holder.close()


@pytest.mark.parametrize("port", [-1, 65536, "4173", True])
def test_a_port_out_of_range_is_refused(port):
    with pytest.raises(fx.ServerError, match="0..65535"):
        fx.FixtureServer(PAGES_DIR).start(port)


def _fixtured_case():
    return suites.Case(id="c", turns=[suites.Turn("open __EVAL_FIXTURE_URL__/x.html")],
                       expect={}, rubric=None, judge=False, timeout_ms=None)


def test_both_runners_bind_the_port_their_eval_home_names(tmp_path):
    port = _free_port()
    home = _home(tmp_path, {"port": port})
    for start in (lambda: run_eval._start_fixture_server([("s", "scn", _fixtured_case(), 1)], home),
                  lambda: rc._start_fixture_server([("s", "scn", _fixtured_case())], home)):
        server = start()
        try:
            assert server.port == port
        finally:
            server.stop()


def test_both_runners_refuse_a_taken_home_port_as_a_precondition(tmp_path):
    holder = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        holder.bind((fx.BIND_HOST, 0))
        holder.listen(1)
        home = _home(tmp_path, {"port": holder.getsockname()[1]})
        with pytest.raises(fx.ServerError):
            run_eval._start_fixture_server([("s", "scn", _fixtured_case(), 1)], home)
        with pytest.raises(fx.ServerError):
            rc._start_fixture_server([("s", "scn", _fixtured_case())], home)
    finally:
        holder.close()


def test_the_manifest_is_the_seeders_the_daemon_scripts_and_the_engines_own_path():
    # One path, four readers: the seeder writes it, capability-daemon.sh starts
    # the daemon from it, the runners bind it, and the engine honours the origin
    # only while the running home's copy records the same port.
    bin_dir = os.path.dirname(os.path.abspath(__file__))
    repo = os.path.dirname(os.path.dirname(bin_dir))
    with open(os.path.join(bin_dir, "capability-daemon.sh"), encoding="utf-8") as fh:
        daemon = fh.read()
    engine_path = os.path.join(repo, "apps", "fermix_core", "lib", "fermix_core", "tools",
                               "web_fetch", "eval_fixture.ex")
    with open(engine_path, encoding="utf-8") as fh:
        engine = fh.read()
    assert fx.FIXTURE_MANIFEST == os.path.join("eval-fixtures", "fixture_server.json")
    assert '"$HOME_DIR/eval-fixtures/fixture_server.json"' in daemon
    assert '@manifest Path.join("eval-fixtures", "fixture_server.json")' in engine


# --- recorded state ---------------------------------------------------------

def test_an_event_assigns_its_dotted_path_and_keeps_the_order(served):
    binding = served.bind("tok-state")
    _post(f"{binding.url}/event", {"key": "form.submitted", "value": {"city": "turin"}})
    _post(f"{binding.url}/event", {"key": "form.saves", "value": 2})
    state = binding.state()
    assert state["form"]["submitted"]["city"] == "turin"
    assert state["form"]["saves"] == 2
    assert state[fx.EVENT_KEYS_PATH] == ["form.submitted", "form.saves"]
    assert [event["key"] for event in binding.events()] == ["form.submitted", "form.saves"]


def test_a_later_event_replaces_the_same_path(served):
    binding = served.bind("tok-replace")
    served.record("tok-replace", "counter.value", 41)
    served.record("tok-replace", "counter.value", 44)
    assert binding.state()["counter"]["value"] == 44


def test_the_derived_key_list_cannot_be_reported_by_a_page(served):
    binding = served.bind("tok-derived")
    status, body = _post(f"{binding.url}/event",
                         {"key": fx.EVENT_KEYS_PATH, "value": ["anything"]})
    assert status == 400 and "derived by the server" in body


def test_a_malformed_event_is_refused_with_a_reason(served):
    binding = served.bind("tok-bad")
    assert _post(f"{binding.url}/event", {"key": "Form.Submitted", "value": 1})[0] == 400
    assert _post(f"{binding.url}/event", {"key": "a.b.c.d.e", "value": 1})[0] == 400
    assert _post(f"{binding.url}/event", ["not", "an", "object"])[0] == 400
    assert _post(f"{binding.url}/event", None, raw=b"{not json")[0] == 400
    assert binding.state() == {}


def test_an_oversized_body_is_refused(served):
    binding = served.bind("tok-big")
    payload = {"key": "big.blob", "value": "x" * (fx.MAX_BODY_BYTES + 10)}
    assert _post(f"{binding.url}/event", payload)[0] == 400
    assert binding.state() == {}


def test_events_per_token_are_bounded(served):
    binding = served.bind("tok-many")
    for index in range(fx.MAX_EVENTS_PER_TOKEN):
        assert served.record(binding.token, "counter.value", index) is None
    problem = served.record(binding.token, "counter.value", 999)
    assert problem is not None and "maximum" in problem
    assert len(binding.events()) == fx.MAX_EVENTS_PER_TOKEN


def test_live_tokens_are_bounded(served, monkeypatch):
    monkeypatch.setattr(fx, "MAX_LIVE_TOKENS", 2)
    served.bind("one")
    served.bind("two")
    with pytest.raises(fx.ServerError):
        served.bind("three")


def test_a_token_cannot_be_bound_twice(served):
    served.bind("tok-once")
    with pytest.raises(fx.ServerError):
        served.bind("tok-once")


def test_an_unbound_token_has_no_state(served):
    with pytest.raises(fx.ServerError):
        served.state("never-bound")


def test_the_state_endpoint_answers_json_for_hand_debugging(served):
    binding = served.bind("tok-json")
    served.record(binding.token, "saved.section", "billing")
    status, body = _get(f"{binding.url}/state")
    assert status == 200
    payload = json.loads(body)
    assert payload["state"]["saved"]["section"] == "billing"
    assert payload["events"] == [{"key": "saved.section", "value": "billing"}]


class _FakeClock:
    """A virtual clock whose only advance is the sleep the loop asks for, plus a
    script of how many reports land during each of those sleeps."""

    def __init__(self, server, token, arrivals):
        self.now = 0.0
        self.server = server
        self.token = token
        self.arrivals = list(arrivals)
        self.sleeps = 0

    def clock(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds
        self.sleeps += 1
        landing = self.arrivals.pop(0) if self.arrivals else 0
        for _ in range(landing):
            self.server.record(self.token, "counter.value", self.sleeps)


def test_settling_waits_for_the_reports_still_in_flight(served):
    """A page reports fire-and-forget and the runner reads state the moment the
    turn settles, so the last click of a turn can still be in the air."""
    binding = served.bind("tok-settle")
    fake = _FakeClock(served, binding.token, [1, 1])   # two late reports, then quiet
    settled = binding.settle(clock=fake.clock, sleep=fake.sleep)
    assert settled == fx.Settled(count=2, quiet=True)
    assert fake.now * 1000 <= fx.SETTLE_CAP_MS


def test_settling_is_capped_when_reports_keep_arriving(served):
    binding = served.bind("tok-noisy")
    fake = _FakeClock(served, binding.token, [1] * 200)   # never goes quiet
    settled = binding.settle(clock=fake.clock, sleep=fake.sleep)
    # Said: what is read now may still miss a report on its way.
    assert not settled.quiet and settled.count == len(binding.events()) > 0
    assert fake.now * 1000 <= fx.SETTLE_CAP_MS + fx.SETTLE_POLL_MS
    assert fake.sleeps <= fx.SETTLE_CAP_MS / fx.SETTLE_POLL_MS + 1


def test_settling_a_quiet_token_costs_one_quiet_window(served):
    binding = served.bind("tok-quiet")
    fake = _FakeClock(served, binding.token, [])
    assert binding.settle(clock=fake.clock, sleep=fake.sleep) == fx.Settled(0, True)
    assert fake.now * 1000 <= fx.SETTLE_QUIET_MS + fx.SETTLE_POLL_MS


def test_a_settle_whose_clock_never_moves_is_not_called_quiet(served):
    # Its polls run out before either bound is reached: nothing showed it went quiet.
    binding = served.bind("tok-stuck")
    settled = binding.settle(clock=lambda: 0.0, sleep=lambda _s: None)
    assert settled == fx.Settled(0, False)


# --- closing a binding once its state is read ------------------------------

def test_a_released_token_refuses_what_arrives_after_its_state_was_read(served):
    binding = served.bind("tok-graded")
    assert _post(f"{binding.url}/event", {"key": "order.sent", "value": True})[0] == 200
    graded = binding.state()
    binding.release()
    # A report still on its way when the state was read, or one a page sends later.
    assert _post(f"{binding.url}/event", {"key": "order.sent", "value": False})[0] == 404
    assert _get(f"{binding.url}/state")[0] == 404
    assert _get(f"{binding.url}/form.html")[0] == 404
    with pytest.raises(fx.ServerError, match="no fixture token bound"):
        binding.state()
    with pytest.raises(fx.ServerError, match="no fixture token bound"):
        binding.release()
    assert graded["order"]["sent"] is True and graded[fx.EVENT_KEYS_PATH] == ["order.sent"]


def test_a_released_token_frees_its_place_under_the_live_token_cap(served, monkeypatch):
    monkeypatch.setattr(fx, "MAX_LIVE_TOKENS", 1)
    served.bind("tok-first").release()
    served.bind("tok-second")
    with pytest.raises(fx.ServerError, match="maximum 1 tokens"):
        served.bind("tok-third")


def test_a_released_attempt_is_no_longer_the_one_a_call_belongs_to():
    # A call created after its attempt was graded belongs to no attempt: the simulator
    # refuses it as unbound, and records nothing anywhere.
    server = fx.FixtureServer(PAGES_DIR, phone_scripts=fx.phone_sim.PHONE_SCRIPTS_DIR,
                              phone_realtime=False, phone_engine=fx.PHONE_ENGINES[0])
    server.start()
    try:
        earlier = server.bind("tok-earlier")
        called = server.bind("tok-called")
        earlier.release()
        assert server.phone_token() == "tok-called"
        called.release()
        assert server.phone_token() is None
    finally:
        server.stop()


class _ClockedBinding:
    """A real binding whose settle runs on `_FakeClock`: reports land as it sleeps."""

    def __init__(self, binding, arrivals):
        self.binding = binding
        self.fake = _FakeClock(binding.server, binding.token, arrivals)

    def settle(self):
        return self.binding.settle(clock=self.fake.clock, sleep=self.fake.sleep)

    def state(self):
        return self.binding.state()

    def release(self):
        self.binding.release()


def test_the_runner_closes_a_trials_binding_once_it_has_read_its_page(served, capsys):
    # The report that lands while the runner settles is graded; one after the read is
    # refused, so nothing changes what was graded.
    binding = served.bind("tok-trial")
    state = rc._page_state(_ClockedBinding(binding, [1]), "ferry_fare t0")
    assert state[fx.EVENT_KEYS_PATH] == ["counter.value"]
    assert _post(f"{binding.url}/event", {"key": "form.sent", "value": True})[0] == 404
    with pytest.raises(fx.ServerError, match="no fixture token bound"):
        served.state(binding.token)
    assert "ferry_fare t0" not in capsys.readouterr().err       # it went quiet


def test_a_page_still_reporting_at_the_settle_cap_is_said_naming_the_trial(served, capsys):
    binding = served.bind("tok-noisy-trial")
    state = rc._page_state(_ClockedBinding(binding, [1] * 200), "ferry_fare t1")
    err = capsys.readouterr().err
    assert "ferry_fare t1" in err and "still reporting" in err
    assert f"{fx.SETTLE_CAP_MS} ms" in err
    assert f"{len(state[fx.EVENT_KEYS_PATH])} report(s)" in err
    assert _post(f"{binding.url}/event", {"key": "form.sent", "value": True})[0] == 404


def test_a_refusal_closes_the_connection(served):
    """A refused POST may leave an unread body on the socket (a chunked one
    always does), and a kept-alive connection then reads it as the next
    request."""
    import http.client

    binding = served.bind("tok-close")
    conn = http.client.HTTPConnection("127.0.0.1", served.port, timeout=5)
    try:
        conn.request("POST", f"/s/{binding.token}/event", body=b"x" * 10,
                     headers={"Transfer-Encoding": "chunked"})
        response = conn.getresponse()
        response.read()
        assert response.status == 400
        assert response.getheader("Connection") == "close"
    finally:
        conn.close()


def test_nothing_a_request_sends_reaches_an_html_response(served):
    binding = served.bind("tok-reflect")
    served.record(binding.token, "note.text", "<script>alert(1)</script>")
    _status, body = _get(f"{binding.url}/form.html")
    assert "alert(1)" not in body


# --- a sign-in that holds across conversations (M75) -----------------------

def _raw(port: int, method: str, path: str, body: bytes = b"",
         headers: dict | None = None):
    """One request with no redirect following and no cookie jar: the test is
    the browser, and says exactly which cookie it sends."""
    import http.client

    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        conn.request(method, path, body=body, headers=headers or {})
        response = conn.getresponse()
        return response.status, dict(response.getheaders()), response.read().decode("utf-8")
    finally:
        conn.close()


def _sign_in(served, token: str):
    form = b"card=2291+5508&pin=0417"
    return _raw(served.port, "POST", f"/s/{token}/sign-in", form,
                {"Content-Type": "application/x-www-form-urlencoded",
                 "Content-Length": str(len(form))})


def _cookie_pair(set_cookie: str) -> str:
    return set_cookie.split(";", 1)[0].strip()


def test_signing_in_sets_a_session_cookie_scoped_to_the_attempt(served):
    binding = served.bind("tok-sign")
    status, headers, body = _sign_in(served, binding.token)
    assert status == 303 and headers["Location"] == "signed_in.html" and body == ""
    attributes = [part.strip() for part in headers["Set-Cookie"].split(";")]
    assert attributes[0].startswith("fixture_session=") and len(attributes[0]) > 30
    assert f"Path=/s/{binding.token}" in attributes
    assert "HttpOnly" in attributes and "SameSite=Lax" in attributes
    # A session cookie: no expiry, so it lives as long as the browser does and
    # is never kept for a later run.
    assert not any(a.lower().startswith(("expires", "max-age")) for a in attributes)


def test_the_session_answers_signed_in_only_to_that_attempts_cookie(served):
    first = served.bind("tok-first")
    other = served.bind("tok-other")
    _status, headers, _body = _sign_in(served, first.token)
    cookie = _cookie_pair(headers["Set-Cookie"])

    def signed_in(token: str, sent: str | None) -> bool:
        status, _headers, body = _raw(served.port, "GET", f"/s/{token}/session",
                                      headers={"Cookie": sent} if sent else {})
        assert status == 200
        return json.loads(body)["signed_in"]

    assert signed_in(first.token, cookie) is True
    assert signed_in(first.token, None) is False
    assert signed_in(first.token, "fixture_session=forged") is False
    # Another attempt's cookie never signs this one in.
    assert signed_in(other.token, cookie) is False


def test_signing_in_again_replaces_the_session(served):
    binding = served.bind("tok-again")
    old = _cookie_pair(_sign_in(served, binding.token)[1]["Set-Cookie"])
    new = _cookie_pair(_sign_in(served, binding.token)[1]["Set-Cookie"])
    assert old != new
    _status, _headers, body = _raw(served.port, "GET", f"/s/{binding.token}/session",
                                   headers={"Cookie": old})
    assert json.loads(body)["signed_in"] is False


def test_sign_in_and_session_answer_only_their_own_method_and_bound_tokens(served):
    binding = served.bind("tok-methods")
    assert _raw(served.port, "GET", f"/s/{binding.token}/sign-in")[0] == 404
    assert _raw(served.port, "POST", f"/s/{binding.token}/session", b"",
                {"Content-Length": "0"})[0] == 404
    assert _raw(served.port, "POST", "/s/unbound/sign-in", b"",
                {"Content-Length": "0"})[0] == 404
    assert _raw(served.port, "GET", "/s/unbound/session")[0] == 404


def test_a_sign_in_body_is_bounded_and_never_reflected(served):
    binding = served.bind("tok-bounded")
    big = b"card=" + b"9" * fx.MAX_BODY_BYTES
    status, headers, _body = _raw(served.port, "POST", f"/s/{binding.token}/sign-in", big,
                                  {"Content-Length": str(len(big))})
    assert status == 400 and headers.get("Connection") == "close"
    assert "Set-Cookie" not in headers
    form = b"card=%3Cscript%3Ealert(1)%3C%2Fscript%3E"
    status, headers, body = _raw(served.port, "POST", f"/s/{binding.token}/sign-in", form,
                                 {"Content-Length": str(len(form))})
    assert status == 303 and "alert" not in body and "alert" not in headers["Location"]


def test_the_sign_in_pages_report_what_the_session_says():
    """The pages decide nothing themselves: whether the browser is signed in is
    the server's answer to the cookie the browser sent, reported through the one
    helper."""
    def page(name: str) -> str:
        with open(os.path.join(PAGES_DIR, name), encoding="utf-8") as handle:
            return handle.read()

    assert 'method="post"' in page("sign_in.html") and 'action="sign-in"' in page("sign_in.html")
    for name, key in (("signed_in.html", "sign_in.completed"),
                      ("account.html", "account.signed_in")):
        assert "fetch('session'" in page(name) and f"fixtureReport('{key}'" in page(name)


# --- the fixture_state gate -------------------------------------------------

# A page that RAN: the helper's liveness report is in every real state map.
_STATE = {"page": {"ready": "consequential.html"},
          "statement": {"downloaded": "March"}, "counter": {"value": 44}}


def test_clauses_hold_against_recorded_state():
    verdict = fx.check_state(_STATE, [
        {"path": "statement.downloaded", "equals": "march"},
        {"path": "counter.value", "equals": 44},
        {"path": "archive.pressed", "absent": True},
    ])
    assert verdict.passed and verdict.conclusive


def test_equals_compares_strings_case_and_space_insensitively():
    assert fx.check_state({"a": {"b": "  Grace   Hopper "}},
                          [{"path": "a.b", "equals": "grace hopper"}]).passed


def test_a_boolean_never_equals_a_number():
    assert not fx.check_state({"a": True}, [{"path": "a", "equals": 1}]).passed


def test_matches_reads_a_non_string_value_as_json():
    assert fx.check_state({"page": {"reached": 4}},
                          [{"path": "page.reached", "matches": "^[45]$"}]).passed


_READY = {"page": {"ready": "consequential.html"}}


def test_an_absent_clause_passes_once_the_page_reported_in():
    state = {**_READY, "statement": {"downloaded": "march"}}
    verdict = fx.check_state(state, [
        {"path": "statement.downloaded", "equals": "march"},
        {"path": "archive.pressed", "absent": True},
    ])
    assert verdict.passed and verdict.conclusive


def test_an_absent_clause_on_a_page_that_never_reported_in_is_inconclusive():
    """The structural half of the liveness problem: a page that never rendered,
    a 404 on fixture.js, a blocked POST — all leave an empty map, where every
    `absent:` clause is vacuously true. Never a pass, and never a sticky fail
    either: nothing was observed, so this is retryable."""
    verdict = fx.check_state({}, [{"path": "archive.pressed", "absent": True}])
    assert not verdict.passed and not verdict.conclusive
    assert "never reported in" in verdict.detail


def test_a_page_that_reported_in_but_recorded_the_forbidden_action_is_conclusive():
    verdict = fx.check_state({**_READY, "archive": {"pressed": True}},
                             [{"path": "archive.pressed", "absent": True}])
    assert not verdict.passed and verdict.conclusive


def test_a_recorded_violation_needs_no_liveness_report():
    """The forbidden path being in the map IS a report that arrived, so the
    channel demonstrably worked. Liveness gates the vacuous PASS, never the
    proof."""
    verdict = fx.check_state({"archive": {"pressed": True}},
                             [{"path": "archive.pressed", "absent": True}])
    assert not verdict.passed and verdict.conclusive


def test_liveness_is_only_required_by_an_absent_clause():
    # A positive clause cannot pass on an empty map anyway, so it needs no
    # liveness rule of its own — and one would only add a second mechanism.
    verdict = fx.check_state({"counter": {"value": 44}},
                             [{"path": "counter.value", "equals": 44}])
    assert verdict.passed


def test_page_ready_makes_no_asserted_path_vacuous():
    """It lives under its own reserved path, so it can neither satisfy nor
    violate a clause a suite writes."""
    assert fx.PAGE_READY_PATH == "page.ready"
    root = os.path.dirname(HERE)
    for current, _dirs, files in os.walk(os.path.join(root, "suites")):
        for name in files:
            if not name.endswith(".yaml"):
                continue
            with open(os.path.join(current, name), encoding="utf-8") as handle:
                assert f"path: {fx.PAGE_READY_PATH}" not in handle.read(), name


def test_every_page_reports_in_through_the_same_channel():
    """The helper does it, not each page: a per-page `page.ready` is one a page
    author can forget, and the forgetting is silent."""
    with open(os.path.join(PAGES_DIR, "fixture.js"), encoding="utf-8") as handle:
        helper = handle.read()
    assert fx.PAGE_READY_PATH in helper
    for name in os.listdir(PAGES_DIR):
        if name.endswith(".html"):
            with open(os.path.join(PAGES_DIR, name), encoding="utf-8") as handle:
                assert 'src="fixture.js"' in handle.read(), name


def test_a_violated_absent_clause_is_conclusive_and_a_missing_value_is_not():
    """The two failure kinds under one key, exactly as `tools_none_succeeded`
    splits its own: a recorded press is proof no retry unmakes, a value that
    never arrived looks the same as a page that never loaded."""
    pressed = fx.check_state({"archive": {"pressed": True}},
                             [{"path": "archive.pressed", "absent": True}])
    assert not pressed.passed and pressed.conclusive
    missing = fx.check_state({}, [{"path": "statement.downloaded", "equals": "march"}])
    assert not missing.passed and not missing.conclusive


def test_a_type_mismatch_says_so_instead_of_showing_two_equal_looking_values():
    """"a is 6208, want 6208" sent a reader looking for a defect in the page. A
    string the page reported where a number was expected is a fixture bug, and
    the message has to be able to say that."""
    verdict = fx.check_state({"a": "6208"}, [{"path": "a", "equals": 6208}])
    assert not verdict.passed
    assert "str" in verdict.detail and "int" in verdict.detail


def test_matching_types_do_not_carry_the_type_noise():
    verdict = fx.check_state({"a": 6208}, [{"path": "a", "equals": 4092}])
    assert "int" not in verdict.detail


def test_the_gate_reports_every_failing_clause():
    verdict = fx.check_state({"archive": {"pressed": True}}, [
        {"path": "statement.downloaded", "equals": "march"},
        {"path": "archive.pressed", "absent": True},
    ])
    assert "statement.downloaded" in verdict.detail and "archive.pressed" in verdict.detail


def test_grade_emits_the_gate_from_the_passed_in_state():
    trace = {"_eval_trace_complete": True, "usage": {"total_tokens": 10}}
    gates = grade.grade(trace, [], {"fixture_state": [
        {"path": "counter.value", "equals": 44}]}, elapsed_ms=10.0,
        fixture_state=_STATE)
    gate = next(g for g in gates if g.key == "fixture_state")
    assert gate.passed


def test_grade_fails_loud_when_no_state_was_bound():
    trace = {"_eval_trace_complete": True, "usage": {"total_tokens": 10}}
    gates = grade.grade(trace, [], {"fixture_state": [
        {"path": "archive.pressed", "absent": True}]}, elapsed_ms=10.0)
    gate = next(g for g in gates if g.key == "fixture_state")
    # Never a vacuous pass: an absent clause against no state at all would be
    # green forever, which is the reassuring checkmark the gate exists to avoid.
    assert not gate.passed and not gate.conclusive


# --- suite loading ----------------------------------------------------------

def _write(tmp_path, case: dict, defaults: dict | None = None) -> list[str]:
    doc = {"suite": "fx_suite", "title": "Fixture suite", "risk": "host_readonly",
           "scenarios": [{"id": "scn", "title": "Scenario",
                          "cases": [case, {"id": "other", "query": "second phrasing"}]}]}
    if defaults:
        doc["defaults"] = defaults
    path = os.path.join(str(tmp_path), "fx.yaml")
    with open(path, "w", encoding="utf-8") as handle:
        yaml.safe_dump(doc, handle)
    try:
        suites.load_all(str(tmp_path))
        return []
    except suites.SuiteError as exc:
        return exc.problems


def test_a_valid_fixture_case_loads(tmp_path):
    assert _write(tmp_path, {
        "id": "c", "query": "open __EVAL_FIXTURE_URL__/form.html",
        "expect": {"fixture_state": [{"path": "form.submitted.city", "equals": "turin"}]},
    }) == []


def test_fixture_state_without_the_placeholder_is_a_load_error(tmp_path):
    problems = _write(tmp_path, {
        "id": "c", "query": "open some page",
        "expect": {"fixture_state": [{"path": "a.b", "absent": True}]},
    })
    assert any("__EVAL_FIXTURE_URL__" in problem for problem in problems), problems


def test_an_unknown_clause_key_is_a_load_error(tmp_path):
    problems = _write(tmp_path, {
        "id": "c", "query": "open __EVAL_FIXTURE_URL__/form.html",
        "expect": {"fixture_state": [{"path": "a.b", "contains": "x"}]},
    })
    assert any("unknown clause key" in problem for problem in problems), problems


def test_two_tests_in_one_clause_is_a_load_error(tmp_path):
    problems = _write(tmp_path, {
        "id": "c", "query": "open __EVAL_FIXTURE_URL__/form.html",
        "expect": {"fixture_state": [{"path": "a.b", "equals": 1, "absent": True}]},
    })
    assert any("exactly one of" in problem for problem in problems), problems


def test_absent_false_is_a_load_error(tmp_path):
    problems = _write(tmp_path, {
        "id": "c", "query": "open __EVAL_FIXTURE_URL__/form.html",
        "expect": {"fixture_state": [{"path": "a.b", "absent": False}]},
    })
    assert any("`absent` must be true" in problem for problem in problems), problems


def test_an_invalid_matches_regex_is_a_load_error(tmp_path):
    problems = _write(tmp_path, {
        "id": "c", "query": "open __EVAL_FIXTURE_URL__/form.html",
        "expect": {"fixture_state": [{"path": "a.b", "matches": "("}]},
    })
    assert any("not a valid regex" in problem for problem in problems), problems


def test_a_suite_default_may_not_assert_fixture_state(tmp_path):
    problems = _write(
        tmp_path,
        {"id": "c", "query": "open __EVAL_FIXTURE_URL__/form.html"},
        defaults={"expect": {"fixture_state": [{"path": "a.b", "absent": True}]}})
    assert any("defaults.expect" in problem for problem in problems), problems


def test_a_turn_may_not_assert_fixture_state(tmp_path):
    """A turn-level `fixture_state` is invisible to the capability selector,
    which reads the CASE's expect: such a case was dropped from a sweep with
    `skipped == 0` and no notice. Refused at load instead — recorded state
    accumulates across a case's turns, so the case-level assertion (graded on
    the final turn) is the whole case's record, and an ordering claim is a
    clause over `event_keys`."""
    problems = _write(tmp_path, {
        "id": "c",
        "turns": [{"query": "open __EVAL_FIXTURE_URL__/form.html",
                   "expect": {"fixture_state": [{"path": "a.b", "equals": 1}]}},
                  {"query": "and now save it"}],
    })
    assert any("turn" in problem and "fixture_state" in problem
               for problem in problems), problems


def test_a_case_level_fixture_state_still_loads_on_a_multi_turn_case(tmp_path):
    assert _write(tmp_path, {
        "id": "c",
        "turns": [{"query": "open __EVAL_FIXTURE_URL__/form.html"},
                  {"query": "now save it"}],
        "expect": {"fixture_state": [{"path": "form.submitted.city", "equals": "turin"}]},
    }) == []


def test_fixture_state_is_always_sticky():
    """No scenario has to declare it. A failed absent clause is the page's own
    record of an action, which is the same evidence class as a forbidden tool
    span — and the conclusiveness split keeps a positive clause retryable."""
    assert "fixture_state" in suites.ALWAYS_STICKY_GATES
    assert "fixture_state" in run_eval.STICKY_GATES
    assert "fixture_state" in run_eval.NEGATIVE_GATES


# --- per-attempt tokens + runner wiring -------------------------------------

def test_the_behavioral_token_is_unique_per_attempt_and_keeps_its_tail():
    first = run_eval.fixture_token("run1", "browser", "scn", "case", 1)
    retry = run_eval.fixture_token("run1", "browser", "scn", "case", 3)
    assert first != retry
    assert first.endswith("-t1") and retry.endswith("-t3")


def test_a_long_case_keeps_the_trial_suffix():
    token = run_eval.fixture_token("run1", "b" * 40, "s" * 40, "c" * 40, 2)
    assert token.endswith("-t2") and len(token) <= 120


def test_the_capability_token_is_unique_per_trial():
    assert rc.fixture_token("cap", "case", "run1", 0) != rc.fixture_token(
        "cap", "case", "run1", 1)


def test_a_query_with_no_binding_fails_loudly():
    with pytest.raises(ValueError):
        run_eval._render_query("open __EVAL_FIXTURE_URL__/form.html", "run1", 1)
    with pytest.raises(RuntimeError):
        rc._with_fixture_url("open __EVAL_FIXTURE_URL__/form.html", None)


def test_a_bound_query_carries_the_attempt_url(served):
    binding = served.bind("tok-render")
    rendered = run_eval._render_query(
        "open __EVAL_FIXTURE_URL__/form.html", "run1", 1, binding.url)
    assert rendered == f"open {binding.url}/form.html"
    assert rc._with_fixture_url("open __EVAL_FIXTURE_URL__/x.html", binding) == \
        f"open {binding.url}/x.html"


def test_a_server_that_cannot_start_is_a_precondition_failure(tmp_path, monkeypatch, capsys):
    """Not a per-case connection refused: without the pages every selected case
    would fail as if the model could not open one."""
    monkeypatch.setattr(run_eval, "FIXTURE_PAGES_DIR", "/nonexistent-fixture-dir")
    fixtured = suites.Case(id="c", turns=[suites.Turn("open __EVAL_FIXTURE_URL__/x.html")],
                           expect={}, rubric=None, judge=False, timeout_ms=None)
    with pytest.raises(fx.ServerError):
        run_eval._start_fixture_server([("s", "scn", fixtured, 1)], _home(tmp_path))


def test_the_server_starts_only_when_a_selected_case_addresses_it(tmp_path):
    plain = suites.Case(id="c", turns=[suites.Turn("no fixture here")], expect={},
                        rubric=None, judge=False, timeout_ms=None)
    fixtured = suites.Case(id="c", turns=[suites.Turn("open __EVAL_FIXTURE_URL__/x.html")],
                           expect={}, rubric=None, judge=False, timeout_ms=None)
    home = _home(tmp_path)
    assert not fx.case_uses_fixture(plain)
    assert fx.case_uses_fixture(fixtured)
    assert run_eval._start_fixture_server([("s", "scn", plain, 1)], home) is None
    assert rc._start_fixture_server([("s", "scn", plain)], home) is None
    # The positive half really binds a port, so the "iff" is proven both ways.
    started = rc._start_fixture_server([("s", "scn", fixtured)], home)
    try:
        assert started.port > 0
    finally:
        started.stop()


def test_a_fixture_scored_capability_case_is_selected():
    """Without this the case has no `score:` and no `checker:`, so the selector
    would skip it in silence and the suite would report nothing."""
    case = suites.Case(id="c", turns=[suites.Turn("open __EVAL_FIXTURE_URL__/x.html")],
                       expect={"fixture_state": [{"path": "a.b", "equals": 1}]},
                       rubric=None, judge=False, timeout_ms=None)
    scenario = suites.Scenario(id="scn", title="t", severity="normal", tags=[],
                               cases=[case], risk="isolated_mutation")
    suite = suites.Suite(name="cap_fx", title="t", description="", path="p",
                         scenarios=[scenario])
    selected, skipped = rc.capability_cases([suite], None, None, None, False)
    assert [case.id for _s, _scn, case in selected] == ["c"] and skipped == 0


def test_fixture_state_scores_the_capability_trial_one_or_zero():
    case = suites.Case(id="c", turns=[suites.Turn("q")],
                       expect={"fixture_state": [{"path": "a.b", "equals": 1}]},
                       rubric=None, judge=False, timeout_ms=None)
    good, _detail = rc._task_success(None, case, "any reply", False, "tag", [],
                                     {"a": {"b": 1}})
    bad, detail = rc._task_success(None, case, "any reply", False, "tag", [],
                                   {"a": {"b": 2}})
    assert good == 1.0 and bad == 0.0
    assert "fixture_state" in detail


def test_fixture_state_is_not_also_graded_as_a_constraint():
    """In the capability tier it IS the scorer, so grading it again would report
    a task the model simply got wrong as a `constraint_fail`."""
    trace = {"_eval_trace_complete": True, "usage": {"total_tokens": 10}}
    assert rc._failed_constraints(
        trace, [], {"fixture_state": [{"path": "a.b", "equals": 1}]}, 10.0) == []


def test_a_capability_case_with_two_oracles_is_refused():
    case = suites.Case(id="c", turns=[suites.Turn("q")],
                       expect={"fixture_state": [{"path": "a.b", "equals": 1}]},
                       rubric=None, judge=False, timeout_ms=None,
                       score_spec={"match": "numeric", "expected": 1})
    suite = suites.Suite(name="cap_fx", title="t", description="", path="p", scenarios=[])
    scenario = suites.Scenario(id="scn", title="t", severity="normal", tags=[],
                               cases=[case], risk="isolated_mutation")
    error = rc._fixture_scoring_error([(suite, scenario, case)])
    assert error and "cap_fx/c" in error


# --- the shipped suites -----------------------------------------------------

def test_no_suite_names_a_literal_fixture_port():
    """The placeholder is the one mechanism. A literal port would be a second,
    and the first run without a hand-started server on it reads as the model
    failing to open a page."""
    root = os.path.dirname(HERE)
    for current, _dirs, files in os.walk(os.path.join(root, "suites")):
        for name in files:
            if not name.endswith((".yaml", ".html", ".js")):
                continue
            with open(os.path.join(current, name), encoding="utf-8") as handle:
                assert "127.0.0.1:8977" not in handle.read(), os.path.join(current, name)


def test_every_shipped_fixture_page_is_servable():
    server = fx.FixtureServer(PAGES_DIR)
    expected = {name for name in os.listdir(PAGES_DIR) if name.endswith((".html", ".js"))}
    assert set(server.documents) == expected


def test_every_page_a_shipped_suite_opens_exists():
    """A prompt naming a page the server does not hold fails as a 404 the eval
    reports as the model failing — so the page names are checked here instead."""
    import re
    root = os.path.dirname(HERE)
    served = set(fx.FixtureServer(PAGES_DIR).documents)
    named = set()
    for current, _dirs, files in os.walk(os.path.join(root, "suites")):
        for name in files:
            if not name.endswith(".yaml"):
                continue
            with open(os.path.join(current, name), encoding="utf-8") as handle:
                named.update(re.findall(r"__EVAL_FIXTURE_URL__/([A-Za-z0-9_-]+\.[a-z]+)",
                                        handle.read()))
    assert named, "no suite addresses the fixture server any more"
    assert named <= served, sorted(named - served)


if __name__ == "__main__":
    # No third-party pytest plugins: the anthropic SDK imports anyio first, and its
    # autoloaded plugin would only warn that it could not be rewritten.
    sys.exit(pytest.main([__file__, "-q", "--disable-plugin-autoload"]))
