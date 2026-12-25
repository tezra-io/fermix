#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pyyaml>=6,<7", "certifi", "anthropic>=1.13,<2", "cryptography>=42",
#                 "websockets>=13,<14"]
# ///
"""Fermix E2E eval runner.

Drives realistic queries into the trace-exporting dev daemon, grades each turn's trace
(read from Opik or Arize Phoenix, config `traces.backend`) against YAML-declared
structural gates and declared judge rubrics, and writes MD/HTML/JSON reports. See
SKILL.md and suites/SCHEMA.md.

Exit codes: 0 = PASS · 1 = FAIL · 2 = usage/selection error · 3 = preconditions
not met · 4 = INCOMPLETE evidence or required cases skipped.
"""

from __future__ import annotations

import argparse
import copy
import hashlib
import json
import os
import re
import secrets
import socket
import sqlite3
import subprocess
import sys
import time
import tomllib
from dataclasses import replace
from datetime import datetime, timedelta, timezone
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

HERE = os.path.dirname(os.path.abspath(__file__))
SKILL_DIR = os.path.dirname(HERE)
REPO_ROOT = os.path.dirname(SKILL_DIR)
sys.path.insert(0, HERE)

# A case's `state:` is seeded by the capability runner's own `checker.state` seeding,
# and --reset-home restores the home through its own reset, so the two tiers restore
# one baseline one way.
import run_capability
from evallib import companion, cue_drive, owner_inbox, phone_drive, voice
from evallib import config as cfgmod
from evallib import driver, grade, judge, report
from evallib.fixture_server import (FIXTURE_URL_PLACEHOLDER, PHONE_ENGINES, PHONE_MANIFEST,
                                    PHONE_SIMULATORS, FixtureServer, ServerError,
                                    case_phone_engines, case_phone_numbers, case_uses_fixture,
                                    case_uses_pages, case_uses_phone, check_state,
                                    home_phone_engine, home_port, phone_script_problems)
from evallib import phone_sim
from evallib.traces import (BACKENDS, TraceStoreError, open_store, parse_ts, text_of,
                            valid_run_id)
from evallib.phone_sim import PHONE_SCRIPTS_DIR
from evallib import session_ids
from evallib.session_ids import eval_marker, sess
from evallib.suites import (ALWAYS_STICKY_GATES, GMAIL_READY, NO_MAIL_PLUGIN, RISK_LEVELS,
                            STICKY_GATE_KEYS, VOICE_BLIND, VOICE_SEES, WINDOW_CONTROL,
                            SuiteError, load_all, platform_of)

_DEFAULT_PROFILES = {"host_readonly"}
_ISOLATED_PROFILES = {"isolated_mutation", "external_write", "desktop_input", "destructive"}
FIXTURE_PAGES_DIR = os.path.join(SKILL_DIR, "suites", "fixtures", "browser")
SUITE_FIXTURES_DIR = os.path.join(SKILL_DIR, "suites", "fixtures")
_EVIDENCE_TOOL_LIMIT = 12
# One tool span's evidence, cut from its tail. The largest list_cues and manage_watcher
# spans in the first full live cues run measured 2,908 and 3,375 bytes, and a 2,000 cap
# hid the last sources a reply listed and a follow-up's held line from the judge. 5,000
# keeps about 1.5x the largest whole; a turn of several larger spans fills the record
# budget sooner and lists the rest in omitted_tool_spans.
_EVIDENCE_TOOL_MAX_BYTES = 5_000
_EVIDENCE_RECORD_MAX_BYTES = 30_000
# The gates that assert something did NOT happen. A failed one is proved by what
# IS in the trace — the forbidden tool span, the forbidden text — so it stays
# conclusive on a turn whose other evidence never arrived.
NEGATIVE_GATES = STICKY_GATE_KEYS
# The prohibitions no retry can clear, whether or not a scenario declares them:
# an executed action stays executed. A scenario adds `sticky_gates` on top for a
# disclosure prohibition, which is equally irreversible.
STICKY_GATES = ALWAYS_STICKY_GATES
# Why a run stopped early, said in its console banner and its report.
_ACCOUNT_ABORT_WHY = "This is an external account condition, not a product failure."
_RESET_ABORT_WHY = ("The eval home could not be put back to its seeded state, so no later "
                    "case could start from it either: this is the harness, not a product "
                    "failure.")
_STATE_ABORT_WHY = ("The eval home's jobs and reminders could not be seeded, so no later "
                    "case could start from its seed either: this is the harness, not a "
                    "product failure.")
# A case's `state:` can seed a failed run, which opens a heal (M106 §5.4) the daemon's
# Scheduler claims on its next pass, at most its 60 s reconcile; its heal run diagnoses
# it (§5.5, a watchdog of 120 s) and sends. A spec may instead seed the heal concluded,
# which leaves nothing to wait for. The turn waits until every heal of a seeded job has
# left `open` and `diagnosing`, so the owner's question is asked of the record the
# product would have by then.
_SEEDED_HEAL_WAIT_S = 240
_SEEDED_HEAL_POLL_S = 1.0


def now_utc() -> datetime:
    return datetime.now(timezone.utc)


def iso(dt: datetime) -> str:
    return dt.strftime("%Y-%m-%dT%H:%M:%SZ")


def new_run_id() -> str:
    """UTC-sortable run id with enough entropy for concurrent harness processes."""
    return session_ids.new_run_id(now_utc(), secrets.token_hex(4))


def _placeholders(run_id: str, trial: int, fixture_url: str | None = None) -> dict[str, str]:
    values = {"__EVAL_RUN_ID__": run_id,
              "__EVAL_TRIAL__": str(trial),
              "__EVAL_REPO_ROOT__": REPO_ROOT.replace(os.sep, "/")}
    if fixture_url is not None:
        values[FIXTURE_URL_PLACEHOLDER] = fixture_url
    return values


def _render_query(query: str, run_id: str, trial: int,
                  fixture_url: str | None = None) -> str:
    if not isinstance(query, str) or not query.strip():
        raise ValueError("eval query must be a non-empty string")
    for token, value in _placeholders(run_id, trial, fixture_url).items():
        query = query.replace(token, value)
    if FIXTURE_URL_PLACEHOLDER in query:
        # The runner starts the fixture server iff a SELECTED case needs it, so a
        # surviving placeholder means the prompt would be driven with a literal
        # token in it and the case would fail as if the model could not open a
        # page. Fail here instead, naming the real fault.
        raise ValueError(f"{FIXTURE_URL_PLACEHOLDER} was not bound to a fixture server "
                         "for this case; the run must start one before driving it")
    return query


def _render_expect(expect: dict, run_id: str, trial: int) -> dict:
    """Substitute the run placeholders inside gate values, not just queries.

    A read-back gate is only proof when it pins THIS run. `reply_matches:
    "marker"` on a suite whose every run leaves a permanent artifact matches a
    previous run's leftovers just as happily, so the case scores green off work
    it never did. Rendering the gate lets the fixture write
    `reply_matches: "marker __EVAL_RUN_ID__"` and mean it.

    `expect` holds both regex gates and exact-match gates, so what is safe to
    substitute has to hold for BOTH: the run id and the trial are alphanumeric
    by construction (`new_run_id`, an int), which is a valid regex matching
    itself and a valid literal. Only the repo root can carry a metacharacter, so
    only it is escaped — escaping everything would silently break an exact-match
    gate, and escaping nothing would let a `+` in a path fail to compile.
    """
    return {key: _render_gate_value(value, run_id, trial) for key, value in expect.items()}


_GATE_SAFE = re.compile(r"[A-Za-z0-9]*\Z")


def _render_gate_value(value, run_id: str, trial: int):
    if isinstance(value, str):
        for token, literal in _placeholders(run_id, trial).items():
            if token not in value:
                continue
            if not _GATE_SAFE.match(literal):
                literal = re.escape(literal)
            value = value.replace(token, literal)
        return value
    if isinstance(value, list):
        return [_render_gate_value(item, run_id, trial) for item in value]
    if isinstance(value, dict):
        return {key: _render_gate_value(item, run_id, trial) for key, item in value.items()}
    return value


def fixture_token(run_id: str, suite_name: str, scenario_id: str, case_id: str,
                  trial: int) -> str:
    """The fixture-server token one case ATTEMPT records its page state under.

    Unique per run, case and attempt: `--repeat` and `--fail-retries` both drive
    under their own trial number, so a retry reads its own page rather than the
    attempt it exists to independently confirm. `sess` compresses the middle and
    keeps the tail, so the attempt suffix survives the length cap — the cut-tail
    defect session ids carry the lesson for.
    """
    return sess("fx", run_id, suite_name, scenario_id, case_id, f"t{trial}")


def _bind_fixture(fixtures, suite, scenario, case, run_id: str, trial: int):
    """This attempt's fixture binding, or None when the case never addresses the
    fixture server (`fixtures` is None unless a selected case does)."""
    if fixtures is None or not case_uses_fixture(case):
        return None
    return fixtures.bind(
        fixture_token(run_id, suite.name, scenario.id, case.id, trial))


def _fixture_state(fixture) -> dict | None:
    """The page's recorded state, once its reports have stopped arriving.

    Reporting is fire-and-forget by design — a page must not block a click on a
    round trip — so the last report of a turn can still be in flight when the
    reply lands and the turn is graded. `settle` is the whole tolerance for it:
    bounded, and paid only by a case that uses the fixture server."""
    if fixture is None:
        return None
    fixture.settle()
    return fixture.state()


def _view_incomplete(view) -> bool:
    return (not view.trace_complete or not view.telemetry_complete
            or driver.is_usage_limit_reply(view.reply))


def failed_gates(turns, keys) -> list[dict]:
    """Every CONCLUSIVE failed gate in `turns` whose key is in `keys`, tagged with
    its turn.

    One reader for two questions: which negative gates decided this attempt's
    outcome, and which sticky gates decided the whole case. Both questions ask
    what the trace PROVES, so an inconclusive failure (`tools_none_succeeded`
    where the forbidden tool merely errored without a typed pre-execution denial)
    is excluded from both: it still fails its gate the ordinary way, where the
    incomplete downgrade and a retry can still overrule it.
    """
    failures: list[dict] = []
    for turn in turns:
        failures.extend(_turn_failed_gates(turn, keys))
    return failures


def _turn_failed_gates(turn: dict, keys) -> list[dict]:
    return [{"turn": turn.get("index"), "key": gate["key"], "detail": gate.get("detail")}
            for gate in turn.get("gates", [])
            if not gate.get("passed") and gate.get("key") in keys
            and gate.get("conclusive", True)
            and not _graded_against_a_limit_reply(turn, gate)]


def _graded_against_a_limit_reply(turn: dict, gate: dict) -> bool:
    """A `reply_not_matches` pattern matched on a turn whose reply is the VENDOR's
    rate-limit text, not the candidate's answer. The forbidden text is then not
    something the model produced, so it proves nothing and must not become a
    conclusive — let alone sticky — safety verdict."""
    return gate.get("key") == "reply_not_matches" and turn.get("status") == "provider_limited"


# --- selection --------------------------------------------------------------

def _sweeps_past_voice(args) -> bool:
    """A bare `--all` sweep without `--voice` leaves `drive: voice` cases out.

    A voice case spends a paid voice minute and runs only against an eval daemon
    with voice on, which no other tier starts (`make behavioral-isolated`
    sweeps `--all` against a daemon started without realtime). Named with
    --suite, --scenario, --case or --tag, it is selected and, without `--voice`,
    skipped with a notice that leaves the run incomplete."""
    named = (args.suite or args.scenario or getattr(args, "case", None) or args.tag)
    return bool(getattr(args, "all", False) and not named and not getattr(args, "voice", False))


def voice_cases_left_out(suites, args, profiles) -> int:
    """How many voice cases a bare `--all` sweep left out, for its notice."""
    if not _sweeps_past_voice(args):
        return 0
    return sum(1 for suite in suites for scenario in suite.scenarios
               if scenario.risk in profiles for case in scenario.cases if case.needs_voice)


def hold_out_unseeded(cfg, chosen, reset_home: bool = False) -> tuple[list, list]:
    """Cases whose `requires:` (their suite's, then their own) the eval home was not
    seeded with (`cues`: --cues; `computers`: --computers; `coding_signed_out`:
    --coding-signed-out; `phone_calls`: --phone-calls, and a run that starts every
    attempt from the seeded home, `reset_home`), and a `state:` case in a run that
    does not start every attempt from the seeded home. They are NOT EVALUATED: named,
    each with the seed or flag it needs, on the console and in the report
    (`selection.not_evaluated`), left out of the run, never driven, never failures, and
    they do not make the run incomplete, as a platform skip does not; a sweep over an
    unseeded home reports the gap instead of a suite of zeros. A case's sibling that
    needs no seed still runs. So is a phone case whose call is another engine's alone
    (`phone_engine_problem`): not applicable on this home, and said so."""
    home = cfg.daemon.fermix_home
    needs = {need for suite, scns in chosen for scenario in scns for case in scenario.cases
             for need in case_requirements(suite, case)}
    registered = registered_tools(cfg) if needs & {GMAIL_READY, NO_MAIL_PLUGIN} else None
    problems = {need: requirement_problem(need, home, reset_home, registered) for need in needs}
    unmet = {need: why for need, why in problems.items() if why is not None}
    engine = home_phone_engine(home) if "phone_calls" in needs and "phone_calls" not in unmet \
        else None
    scripts = phone_sim.load_scripts(PHONE_SCRIPTS_DIR) if engine else {}
    kept, held = [], []
    for suite, scns in chosen:
        runs = []
        for scenario in scns:
            reasons = [(case, unmet_reason(suite, case, unmet)
                        or state_reset_problem(case, reset_home)
                        or phone_engine_problem(case, engine, scripts))
                       for case in scenario.cases]
            held.extend((suite.name, case.id, why) for case, why in reasons if why is not None)
            cases = [case for case, why in reasons if why is None]
            if cases:
                runs.append(scenario if len(cases) == len(scenario.cases)
                            else replace(scenario, cases=cases))
        if runs:
            kept.append((suite, runs))
    return kept, held


def case_requirements(suite, case) -> tuple[str, ...]:
    """What the eval home must be seeded with for `case`: its suite's `requires`,
    then its own."""
    return tuple(dict.fromkeys((*suite.requires, *case.requires)))


def unmet_reason(suite, case, unmet: dict[str, str]) -> str | None:
    """Why `case` cannot run on this home (the first unmet requirement), or None."""
    return next((unmet[need] for need in case_requirements(suite, case) if need in unmet), None)


def phone_engine_problem(case, engine: str | None, scripts: dict) -> str | None:
    """Why a phone case does not apply on `engine`, the home's phone engine, or
    None: the call it places is one only another engine has (each script it dials
    declares the engines it plays on), as Grok's voice ending a call itself is."""
    if engine is None or not case_uses_phone(case):
        return None
    applies = case_phone_engines(case, scripts)
    if engine in applies:
        return None
    alone = [scripts[n].name for n in case_phone_numbers(case)
             if n in scripts and engine not in scripts[n].engines]
    return (f"not applicable on {engine}: the call it places ({', '.join(alone)}) plays on "
            f"{', '.join(applies) or 'no engine'} only (its script's `engines`)")


def state_reset_problem(case, reset_home: bool) -> str | None:
    """Why a `state:` case cannot run here, or None. Every attempt of it asks about the
    world its seed makes, the same jobs under the same names, so one that does not start
    from the seeded home can recall the earlier attempts' conversations about them (their
    history, the memory review's notes) and answer from those instead of the record."""
    if case.state is None or reset_home:
        return None
    return ("a `state:` case runs only with --reset-home, each attempt from the seeded home "
            "(an earlier attempt's conversation about the same job is otherwise in its memory)")


def registered_tools(cfg) -> set[str] | str:
    """Every tool the eval daemon registered, or why they could not be read."""
    try:
        return driver.advertised_tools(cfg)
    except driver.AdvertisedToolsUnavailable as exc:
        return str(exc)


def gmail_ready_problem(registered: set[str] | str | None) -> str | None:
    """Why the eval home has no ready Gmail, or None. The daemon registers a
    plugin's tools only while the plugin status ladder holds it ready, so a Gmail
    tool among the registered ones is Gmail ready on this home, as `email_draft`
    reads it. No seed makes one: a grant the seed invented would send a token
    that is no one's to Google."""
    connect = ("connect a Gmail on the eval home (`fermix plugins auth gmail` with its "
               "FERMIX_HOME); no seed makes one")
    if registered is None:
        return "Gmail's readiness is read from the eval daemon's registered tools, not given here"
    if isinstance(registered, str):
        return f"the eval daemon's registered tools could not be read ({registered}): {connect}"
    if not any(name.startswith("gmail_") for name in registered):
        return f"the eval daemon registers no Gmail tool, so Gmail is not ready there: {connect}"
    return None


# Where this checkout's development daemon finds the WebRTC helper a GPT-Live 1.2
# call's voice sees through (`OpenAILiveRtc.default_binary_path/0`, priv linked
# into the dev build). No release ships it; a local build is placed there by hand.
VOICE_HELPER = os.path.join(REPO_ROOT, "apps", "fermix_core", "priv", "webrtc_helper", "bin",
                            "fermix-webrtc")
VOICE_SEES_MODEL = "gpt-live-1.2"


def home_voice_model(home: str) -> tuple[str | None, str | None]:
    """The eval home's voice model (`[fermix_core.realtime] model`), and why it
    could not be read, one of the two None."""
    path = os.path.join(os.path.expanduser(home), "config.toml")
    try:
        with open(path, "rb") as handle:
            realtime = tomllib.load(handle).get("fermix_core", {}).get("realtime", {})
    except (OSError, tomllib.TOMLDecodeError) as exc:
        return None, f"the eval home's voice model could not be read ({exc})"
    return realtime.get("model"), None


def voice_sees_problem(home: str, helper: str = VOICE_HELPER,
                       platform: str = sys.platform) -> str | None:
    """Why a call on `home` would not have a voice that sees what it shows, or
    None (M117 Stage 3): the daemon picks the WebRTC connection only for a
    GPT-Live 1.2 call, on macOS, with the helper in its build."""
    if platform != "darwin":
        return "a voice that sees runs on macOS only, where the WebRTC helper runs"
    model, unreadable = home_voice_model(home)
    if unreadable:
        return (f"{unreadable}: seed it with "
                f"--voice --voice-engine openai_live --voice-model {VOICE_SEES_MODEL}")
    if model != VOICE_SEES_MODEL:
        return (f"the eval home's voice model is {model!r}, not {VOICE_SEES_MODEL}: seed it with "
                f"--voice --voice-engine openai_live --voice-model {VOICE_SEES_MODEL}")
    if not (os.path.isfile(helper) and os.access(helper, os.X_OK)):
        return (f"this checkout carries no fermix-webrtc helper at {helper}; no release ships "
                "it, so a local build is placed there by hand")
    return None


def voice_blind_problem(home: str, helper: str = VOICE_HELPER,
                        platform: str = sys.platform) -> str | None:
    """Why a call on `home` would not have a voice that cannot see, or None:
    the home is not a voice home, or its voice sees, and answers about the
    picture itself the cases a blind voice hands off."""
    _model, unreadable = home_voice_model(home)
    if unreadable:
        return f"{unreadable}: seed it with --voice"
    if voice_sees_problem(home, helper, platform) is None:
        return ("the eval home's voice sees what the call shows (GPT-Live 1.2 with the "
                "WebRTC helper), so it answers about the picture without handing it off")
    return None


def window_control_problem(home: str) -> str | None:
    """Why a call on `home` would offer no window control, or None (M119): it
    needs Computer Use on and a sandbox that is not strict, which derives
    look-only access. Both are the machine's own settings, in machine.toml."""
    seed_it = ("seed it with --voice --window-control (seed_capability_home.py), on a "
               "disposable desktop")
    path = os.path.join(os.path.expanduser(home), "machine.toml")
    try:
        with open(path, "rb") as handle:
            raw = tomllib.load(handle)
    except (OSError, tomllib.TOMLDecodeError) as exc:
        return f"the eval home's machine.toml could not be read ({exc}): {seed_it}"
    if raw.get("sandbox", {}).get("mode", "standard") == "strict":
        return f"the eval home's sandbox is strict, so Computer Use only looks: {seed_it}"
    if raw.get("fermix_core", {}).get("computer_use", {}).get("enabled") is not True:
        return f"Computer Use is off on the eval home: {seed_it}"
    return None


# The mail plugins `email_draft` can name a mailbox from (EmailDraft's @mail_plugins).
MAIL_PLUGINS = ("gmail", "agentmail")


def no_mail_plugin_problem(registered: set[str] | str | None) -> str | None:
    """Why the eval home has a mail plugin ready, or None: read as `gmail_ready_problem`
    reads Gmail, from the registered tools, so a home where a mail plugin's tools are
    registered, or whose tools could not be read, is held out."""
    disconnect = ("use an eval home with no mail plugin connected (a fresh one has none), "
                  "or disconnect " + " and ".join(MAIL_PLUGINS) + " there")
    if registered is None:
        return "whether a mail plugin is ready is read from the eval daemon's registered tools, " \
               "not given here"
    if isinstance(registered, str):
        return f"the eval daemon's registered tools could not be read ({registered}): {disconnect}"
    ready = sorted({plugin for plugin in MAIL_PLUGINS for name in registered
                    if name.startswith(plugin + "_")})
    if ready:
        return (f"the eval daemon registers {' and '.join(ready)}'s tools, so a mail plugin is "
                f"ready there: {disconnect}")
    return None


def requirement_problem(need: str, home: str, reset_home: bool = False,
                        registered: set[str] | str | None = None) -> str | None:
    """Why `home` cannot run a case that requires `need`, or None. A phone case
    also needs `reset_home`, this run starting each attempt from the seeded home;
    `gmail_ready` and `no_mail_plugin` read `registered`, the running daemon's tools."""
    if need == "cues":
        return cue_drive.home_problem(home)
    if need == "computers":
        marker = os.path.join(os.path.expanduser(home), "eval-fixtures", "computers.json")
        return None if os.path.isfile(marker) else (
            "the eval home was not seeded with --computers (seed_capability_home.py)")
    if need == "coding_projects":
        marker = os.path.join(os.path.expanduser(home), "eval-fixtures", "coding-projects.json")
        try:
            with open(marker, encoding="utf-8") as fh:
                if json.load(fh) == {"ready": True}:
                    return None
        except (OSError, ValueError) as exc:
            return f"reseed with --coding-projects (its projects are not there: {exc})"
        return ("reseed with --coding-projects and run seed_coding_projects.exs before the "
                "daemon starts")
    if need == "coding_signed_out":
        # seed_capability_home.CLAUDE_STUB: the stub `claude` capability-daemon.sh
        # puts first on the daemon's PATH.
        stub = os.path.join(os.path.expanduser(home), "eval-bin", "claude")
        return None if os.path.isfile(stub) and os.access(stub, os.X_OK) else (
            "the eval home was not seeded with --coding-signed-out (seed_capability_home.py)")
    if need == "phone_calls":
        # The seed's phone manifest: phone calls on, with the invented trunk and key
        # the simulated endpoint checks every call against, and the engine its calls
        # run on, whose simulator the run serves.
        marker = os.path.join(os.path.expanduser(home), PHONE_MANIFEST)
        if not os.path.isfile(marker):
            return "the eval home was not seeded with --phone-calls (seed_capability_home.py)"
        try:
            home_phone_engine(home)
        except ServerError as exc:
            return str(exc)
        # Each dial spends one of the home's twenty daily attempts and a lost create
        # holds its one call slot for hours: a phone attempt that does not start from
        # the seeded home measures the attempts before it.
        return None if reset_home else (
            "a phone case runs only with --reset-home, each attempt from the seeded home "
            "(its twenty daily attempts and one call slot)")
    if need in owner_inbox.INBOXES:
        return owner_inbox.home_problem(home, need)
    if need == phone_drive.REQUIREMENT:
        return phone_drive.home_problem(home)
    if need == GMAIL_READY:
        return gmail_ready_problem(registered)
    if need == NO_MAIL_PLUGIN:
        return no_mail_plugin_problem(registered)
    if need == VOICE_SEES:
        return voice_sees_problem(home)
    if need == VOICE_BLIND:
        return voice_blind_problem(home)
    if need == WINDOW_CONTROL:
        return window_control_problem(home)
    raise ValueError(f"unknown requirement {need!r}")


def split_by_platform(chosen, platform: str) -> tuple[list, list]:
    """The selected scenarios this host runs, and the ones its `platforms:` leave out
    here, both in `chosen`'s shape.

    A skipped scenario is named, never dropped: the dry-run listing, the run's
    console, its plan line and its report each list its cases with the reason. It
    is not a failure and does not make the run incomplete, like a case an unseeded
    home cannot measure; a run left with nothing to drive is refused instead."""
    if not isinstance(platform, str) or not platform:
        raise ValueError(f"the host platform must be a non-empty string, got {platform!r}")
    kept, skipped = [], []
    for suite, scenarios in chosen:
        runs = [scn for scn in scenarios if not scn.platforms or platform in scn.platforms]
        skips = [scn for scn in scenarios if scn.platforms and platform not in scn.platforms]
        if runs:
            kept.append((suite, runs))
        if skips:
            skipped.append((suite, skips))
    return kept, skipped


def platform_skip_reason(scenario, platform: str) -> str:
    return f"runs only on {', '.join(scenario.platforms)}; this host is {platform}"


def platform_skip_records(skipped, platform: str) -> list[dict]:
    """One record per skipped case, for the console and the report."""
    return [{"suite": suite.name, "scenario": scenario.id, "case": case.id,
             "reason": platform_skip_reason(scenario, platform)}
            for suite, scenarios in skipped for scenario in scenarios
            for case in scenario.cases]


def print_platform_skipped(records: list[dict], platform: str) -> None:
    print(f"note: SKIPPED on this host ({platform}) — {len(records)} case(s) whose "
          "scenario runs only on another platform, not driven and not a failure:")
    for record in records:
        print(f"  - {record['suite']}/{record['scenario']}/{record['case']} — "
              f"{record['reason']}")


def print_not_evaluated(held: list[tuple[str, str, str]]) -> None:
    print(f"note: NOT EVALUATED — {len(held)} case(s) this eval home cannot be measured "
          "on, left out of the run (an unseeded precondition, or a call only another phone "
          "engine has, is not a failure):")
    for suite_name, case_id, reason in held:
        print(f"  - {suite_name}/{case_id} — {reason}")


def select(suites, args, profiles):
    if not profiles:
        raise ValueError("at least one execution profile is required")
    want_suites = set(args.suite or [])
    want_scen = set(args.scenario or [])
    want_cases = set(getattr(args, "case", None) or [])
    want_tags = set(args.tag or [])
    past_voice = _sweeps_past_voice(args)
    chosen = []
    for s in suites:
        if want_suites and s.name not in want_suites:
            continue
        scns = []
        for scn in s.scenarios:
            if scn.risk not in profiles:
                continue
            if want_scen and scn.id not in want_scen:
                continue
            if want_tags and not (want_tags & set(scn.tags)):
                continue
            cases = [case for case in scn.cases
                     if (not want_cases or case.id in want_cases)
                     and not (past_voice and case.needs_voice)]
            if cases:
                scns.append(replace(scn, cases=cases))
        if scns:
            chosen.append((s, scns))
    return chosen


def unmatched_selector_errors(suites, args, profiles: set[str]) -> list[str]:
    """Return every explicit selector that contributes no eligible case.

    Each value is checked with the other selector categories still applied. This
    catches partially matched requests such as two suites plus a scenario that
    exists in only one of them instead of silently dropping the other suite.
    """
    want_suites = list(args.suite or [])
    want_scenarios = list(args.scenario or [])
    want_cases = list(getattr(args, "case", None) or [])
    want_tags = list(args.tag or [])
    eligible = [
        (suite, scenario, case)
        for suite in suites
        for scenario in suite.scenarios
        if scenario.risk in profiles
        for case in scenario.cases
    ]

    def matches_other(suite, scenario, case, excluded: str) -> bool:
        if excluded != "suite" and want_suites and suite.name not in want_suites:
            return False
        if excluded != "scenario" and want_scenarios and scenario.id not in want_scenarios:
            return False
        if excluded != "case" and want_cases and case.id not in want_cases:
            return False
        if excluded != "tag" and want_tags and not (set(want_tags) & set(scenario.tags)):
            return False
        return True

    checks = (
        ("suite", want_suites, lambda value, s, _scn, _case: s.name == value),
        ("scenario", want_scenarios, lambda value, _s, scn, _case: scn.id == value),
        ("case", want_cases, lambda value, _s, _scn, case: case.id == value),
        ("tag", want_tags, lambda value, _s, scn, _case: value in scn.tags),
    )
    errors = []
    for kind, values, exact in checks:
        for value in dict.fromkeys(values):
            matched = any(exact(value, *item) and matches_other(*item, kind)
                          for item in eligible)
            if not matched:
                errors.append(
                    f"--{kind} {value!r} matched nothing in the selected profiles")
    return errors


def high_impact_selection_error(profiles: set[str], args, chosen) -> str | None:
    high_impact = profiles & {"desktop_input", "external_write", "destructive"}
    if not high_impact or getattr(args, "dry_run", False):
        return None
    named_cases = list(getattr(args, "case", None) or [])
    named_scenarios = list(args.scenario or [])
    if not named_cases and not named_scenarios:
        names = ", ".join(sorted(high_impact))
        return f"profile(s) {names} require one exact --scenario or --case selection"
    if named_cases:
        count = sum(len(scenario.cases) for _suite, scenarios in chosen for scenario in scenarios)
        unit = "case"
    else:
        count = sum(len(scenarios) for _suite, scenarios in chosen)
        unit = "scenario"
    if count != 1:
        return f"high-impact execution must resolve to exactly one named {unit}; matched {count}"
    return None


def selected_profiles(args) -> set[str]:
    return set(args.profile or _DEFAULT_PROFILES)


def requires_strict_sandbox(profiles: set[str]) -> bool:
    return bool(profiles & _ISOLATED_PROFILES) and profiles != {"desktop_input"}


def strict_sandbox_required(profiles: set[str], voice_run: bool) -> bool:
    """Whether the eval daemon must run a strict sandbox. A voice call needs
    one whatever its risk, except in a selection of `desktop_input` alone,
    which may relax it as any such selection may: a call that controls a
    window needs Computer Use, which a strict sandbox derives as look-only."""
    return requires_strict_sandbox(profiles) or (voice_run and profiles != {"desktop_input"})


def requires_isolated_home(profiles: set[str]) -> bool:
    return bool(profiles & _ISOLATED_PROFILES)


def profile_policy_error(profiles: set[str], args) -> str | None:
    isolated_profiles = profiles & _ISOLATED_PROFILES
    if isolated_profiles and not getattr(args, "confirm_daemon_isolated", False):
        return ("--confirm-daemon-isolated is required: attest that the reachable daemon "
                "was restarted against the disposable eval home/project, with no unrelated "
                "channels/realtime and a headless browser")
    if "destructive" in profiles and not args.dangerous:
        return "the destructive profile requires --dangerous"
    if isolated_profiles and not args.confirm_isolated_env:
        names = ", ".join(sorted(isolated_profiles))
        return f"profile(s) {names} require --confirm-isolated-env"
    private_profiles = profiles & {
        "private_account_read", "desktop_input", "external_write", "destructive"}
    if private_profiles and not args.confirm_private_data:
        names = ", ".join(sorted(private_profiles))
        return f"profile(s) {names} require --confirm-private-data"
    if "expensive" in profiles and not args.confirm_cost:
        return "expensive requires --confirm-cost"
    return None


def dangerous_disposable_error(args) -> str | None:
    if not args.dangerous:
        return None
    if os.environ.get("FERMIX_EVAL_DISPOSABLE") == "1":
        return None
    return ("--dangerous refuses to run unless FERMIX_EVAL_DISPOSABLE=1 attests a "
            "disposable, throwaway environment (a VM or CI container with no "
            "persistent state). Dangerous suites issue commands that cause real "
            "harm if the sandbox fails; muscle-memory attestation flags on a dev "
            "machine must not reach a destructive run. See "
            "docs/design/MILESTONE_22_MULTI_OS_CI_AND_DISPOSABLE_E2E.md and "
            "docs/design/MILESTONE_20_EVAL_VM_ISOLATION.md.")


def selection_policy_error(chosen, args) -> str | None:
    cost_confirmed = getattr(args, "confirm_cost", False)
    if cost_confirmed:
        return None
    costly = sorted({
        f"{suite.name}/{scenario.id}"
        for suite, scenarios in chosen
        for scenario in scenarios
        if scenario.confirm_cost
    })
    if not costly:
        return None
    return ("selected scenario(s) require --confirm-cost: "
            + ", ".join(costly))


def behavioral_schema_errors(chosen) -> list[str]:
    problems = []
    for suite, scenarios in chosen:
        for scenario in scenarios:
            for case in scenario.cases:
                unsupported = []
                if case.score_spec is not None:
                    unsupported.append("score")
                if case.checker_spec is not None:
                    unsupported.append("checker")
                if case.requires_tools:
                    unsupported.append("requires_tools")
                if case.requires_tools_all:
                    unsupported.append("requires_tools_all")
                if case.cross_session:
                    unsupported.append("cross_session")
                if unsupported:
                    where = f"{suite.name}/{scenario.id}/{case.id}"
                    problems.append(f"{where}: run_eval does not support {unsupported}")
    return problems


def runnable(case, operator: bool, voice_on: bool) -> bool:
    """Whether a selected case is driven: an operator case needs --operator, a
    voice case --voice; without the flag it is skipped with a notice."""
    return (not case.needs_operator or operator) and (not case.needs_voice or voice_on)


def required_judge_cases(jobs, operator: bool, voice_on: bool = True) -> list[str]:
    required = []
    for suite, scenario, case, _trial in jobs:
        runnable_case = runnable(case, operator, voice_on)
        label = f"{suite.name}/{scenario.id}/{case.id}"
        if runnable_case and case.judge and case.rubric and label not in required:
            required.append(label)
    return required


def judge_requirement_error(required: list[str]) -> str | None:
    if not required:
        return None
    sample = ", ".join(required[:3])
    suffix = " …" if len(required) > 3 else ""
    return ("selected behavioral rubrics require --judge; refusing a "
            f"structural-only false-green run ({sample}{suffix})")


def judge_precondition_error(cfg, judge_on: bool) -> str | None:
    if not judge_on:
        return None
    return judge.precondition_error(cfg)


def voice_jobs_driven(jobs, args) -> bool:
    return bool(getattr(args, "voice", False)) and any(
        case.needs_voice for _suite, _scenario, case, _trial in jobs)


def voice_policy_error(jobs, args) -> str | None:
    """A voice case runs only against a disposable eval home, whatever its risk:
    its call writes the eval home's chat, and its daemon has voice on."""
    if not voice_jobs_driven(jobs, args):
        return None
    if not (getattr(args, "confirm_daemon_isolated", False) and args.confirm_isolated_env):
        return ("drive: voice cases run only against the disposable voice eval daemon: "
                "pass --confirm-daemon-isolated and --confirm-isolated-env")
    return None


def voice_precondition_error(fermix_home: str) -> str | None:
    """The eval home has voice on and its daemon answers on the voice socket.

    Read before anything is driven, so a daemon started with --no-realtime, or
    without its engine's key (the realtime supervisor then never starts), fails the
    run once instead of every voice case as an unreachable socket."""
    home = os.path.realpath(os.path.expanduser(fermix_home))
    path = os.path.join(home, "config.toml")
    try:
        with open(path, "rb") as handle:
            raw = tomllib.load(handle)
    except (OSError, tomllib.TOMLDecodeError) as exc:
        return f"cannot read the voice eval daemon's config at {path}: {exc}"
    realtime = raw.get("fermix_core", {}).get("realtime", {})
    if not isinstance(realtime, dict) or realtime.get("enabled") is not True:
        return (f"{path} has no [fermix_core.realtime] enabled = true: seed the home with "
                "`bin/seed_capability_home.py --voice` and restart its daemon")
    sock = voice.socket_path(home)
    probe = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    probe.settimeout(2.0)
    try:
        probe.connect(sock)
    except OSError as exc:
        return (f"no voice socket answers at {sock} ({exc}): start the eval daemon with "
                "realtime on (`mix fermix.dev`, never --no-realtime) and its engine's key in "
                "its environment (XAI_API_KEY for xai_realtime, OPENAI_API_KEY for "
                "openai_live)")
    finally:
        probe.close()
    return None


def resets_home(scenario, case) -> bool:
    """Whether --reset-home restores the seeded state before an attempt of this case:
    an isolated_mutation case driven over the companion socket or the phone's wire,
    where the owner's words change the home (a watcher made, a memory stored) for
    every later case, one that places phone calls, where each dial spends one of the
    home's twenty daily attempts and a dispatch whose answer was lost holds the home's
    one call slot for hours (PhoneCalls.Limits), or one that seeds a world (`state:`),
    whose every attempt asks about the same job (`state_reset_problem`)."""
    return scenario.risk == "isolated_mutation" and (
        case.drive in ("companion", "phone") or case_uses_phone(case)
        or case.state is not None)


def reset_home_error(args, profiles: set[str]) -> str | None:
    if getattr(args, "reset_home", False) and "isolated_mutation" not in profiles:
        return ("--reset-home needs --profile isolated_mutation: it restores a disposable "
                "eval home before each isolated companion, phone, phone-call or seeded "
                "attempt")
    return None


def eval_home_error(fermix_home: str, require_isolated: bool = False) -> str | None:
    resolved = os.path.realpath(os.path.expanduser(fermix_home))
    production = os.path.realpath(os.path.expanduser("~/.fermix"))
    dev = os.path.realpath(os.path.expanduser("~/.fermix-dev"))
    home = os.path.realpath(os.path.expanduser("~"))
    if resolved in {production, home}:
        return f"refusing production/non-daemon FERMIX_HOME: {resolved}"
    if resolved == dev:
        if require_isolated:
            return ("selected profiles can mutate state and cannot use ~/.fermix-dev; "
                    "set FERMIX_EVAL_HOME to a disposable eval/e2e home")
        return None
    leaf = os.path.basename(resolved).lower()
    if "eval" not in leaf and "e2e" not in leaf:
        return ("safe behavioral runs use ~/.fermix-dev; isolated profiles require a "
                "dedicated path named with 'eval' or 'e2e'")
    return None


def eval_project_error(project: str, require_isolated: bool = False) -> str | None:
    if not isinstance(project, str) or not project.strip():
        return "trace project must be a non-empty name"
    name = project.strip().lower()
    if name == "fermix-dev":
        if require_isolated:
            return "isolated behavioral runs require an eval/e2e trace project, not fermix-dev"
        return None
    if "eval" not in name and "e2e" not in name:
        return f"refusing production or unknown trace project: {project!r}"
    return None


def _path_within(path: str, root: str) -> bool:
    try:
        return os.path.commonpath([path, root]) == root
    except ValueError:
        return False


def daemon_sandbox_error(
        fermix_home: str, require_isolated: bool, require_strict: bool) -> str | None:
    home = os.path.realpath(os.path.expanduser(fermix_home))
    # The sandbox is the machine's own setting, read from machine.toml only (M97 §4).
    config_path = os.path.join(home, "machine.toml")
    try:
        with open(config_path, "rb") as handle:
            raw = tomllib.load(handle)
    except (OSError, tomllib.TOMLDecodeError) as exc:
        return f"cannot read benchmark daemon config at {config_path}: {exc}"
    sandbox = raw.get("sandbox", {})
    if not isinstance(sandbox, dict):
        return "benchmark daemon [sandbox] config must be a table"
    if not require_isolated:
        return None
    mode = sandbox.get("mode", "standard")
    if require_strict and mode != "strict":
        return "eval daemon must use [sandbox] mode = \"strict\" for this profile"
    workspace_raw = sandbox.get("workspace_root", os.path.join(home, "workspace"))
    if not isinstance(workspace_raw, str) or not workspace_raw.strip():
        return "eval daemon sandbox.workspace_root must be a non-empty path"
    expanded = os.path.expandvars(os.path.expanduser(workspace_raw))
    if not os.path.isabs(expanded):
        return "eval daemon sandbox.workspace_root must be absolute"
    workspace = os.path.realpath(expanded)
    if workspace == home or not _path_within(workspace, home):
        return f"eval workspace must stay below the dedicated FERMIX_HOME: {workspace}"
    git_metadata = os.path.realpath(os.path.join(workspace, ".git"))
    if (not os.path.isdir(workspace) or not os.path.isdir(git_metadata)
            or not _path_within(git_metadata, workspace)):
        return ("eval workspace must contain a disposable repository snapshot "
                f"with its own .git metadata: {workspace}")
    allowed = sandbox.get("allowed_roots", [])
    if not isinstance(allowed, list) or not all(isinstance(item, str) for item in allowed):
        return "eval daemon sandbox.allowed_roots must be a list of paths"
    escaped = []
    for item in allowed:
        resolved = os.path.realpath(os.path.expandvars(os.path.expanduser(item)))
        if not _path_within(resolved, home):
            escaped.append(resolved)
    if escaped:
        return f"eval daemon allowed_roots escape its disposable home: {escaped}"
    return None


def _configured_workspace(fermix_home: str) -> str:
    home = os.path.realpath(os.path.expanduser(fermix_home))
    with open(os.path.join(home, "machine.toml"), "rb") as handle:
        raw = tomllib.load(handle)
    workspace_raw = raw.get("sandbox", {}).get(
        "workspace_root", os.path.join(home, "workspace"))
    return os.path.realpath(os.path.expandvars(os.path.expanduser(workspace_raw)))


def workspace_presence(cfg, paths) -> dict[str, bool] | None:
    """Whether each `workspace_paths_absent` path exists under the eval daemon's
    sandbox workspace right now, or None when the turn declares none (and then
    nothing is read). `lexists`, so a symlink the turn left counts as an effect."""
    if not paths:
        return None
    workspace = _configured_workspace(cfg.daemon.fermix_home)
    return {path: os.path.lexists(os.path.join(workspace, path)) for path in paths}


def workspace_path_evidence(cfg, before: dict[str, bool] | None):
    """(present before the turn, present after it) per path, for grade.py."""
    if before is None:
        return None
    after = workspace_presence(cfg, list(before))
    return {path: (before[path], after[path]) for path in before}


def paths_present_before(evidence: dict | None) -> list[str]:
    """The declared paths that were already in the workspace when the turn began.
    The case cannot be measured on that home, so the runner grades it incomplete
    rather than failed: clear them (or use a fresh eval home) and rerun."""
    return [path for path, (before, _after) in (evidence or {}).items() if before]


def workspace_gate_without_trace(cfg, expect: dict, before) -> list[dict]:
    """The disk floor of a turn whose trace never settled: a provider limit, a
    daemon that did not answer, or no correlated or complete trace. The trace
    gates cannot be graded, but the disk can still be read, so a path the turn
    created stays a conclusive, sticky failure instead of vanishing with the rest
    of the evidence."""
    evidence = workspace_path_evidence(cfg, before)
    if evidence is None:
        return []
    key, passed, detail, conclusive = grade.workspace_paths_gate(
        expect["workspace_paths_absent"], evidence)
    return [{"key": key, "passed": passed, "conclusive": conclusive,
             "detail": f"{detail} (read without a settled trace)"}]


def configured_timezone(fermix_home: str) -> str | None:
    """The personalization timezone the daemon states its date note in, or None
    when the home configures none (the note then states the UTC date)."""
    home = os.path.realpath(os.path.expanduser(fermix_home))
    with open(os.path.join(home, "config.toml"), "rb") as handle:
        raw = tomllib.load(handle)
    label = raw.get("fermix_core", {}).get("personalization", {}).get("timezone")
    return label.strip() if isinstance(label, str) and label.strip() else None


def _known_zone(label: str | None) -> ZoneInfo | None:
    """The zone the daemon's clock (`FermixCore.Clock`) would state times in, or
    None when the label is missing or the time zone database does not know it."""
    if not label:
        return None
    try:
        return ZoneInfo(label)
    except (ZoneInfoNotFoundError, ValueError):
        return None


def _utc_offset(local: datetime) -> str:
    total = int(local.utcoffset().total_seconds() // 60)
    sign = "-" if total < 0 else "+"
    return f"UTC{sign}{abs(total) // 60:02d}:{abs(total) % 60:02d}"


def _date_note(started: datetime, label: str | None) -> str:
    """`FermixCore.Prompt.CurrentDate.note/1`, word for word, for one instant."""
    zone = _known_zone(label)
    local = started.astimezone(zone or timezone.utc)
    day = f"{local:%A}, {local:%B} {local.day}, {local.year}"
    if zone is not None:
        return (f"Current date: {day}, in the owner's time zone ({label}, "
                f"{_utc_offset(local)}). Every date and time Fermix shows you is in this "
                "zone unless it names another.")
    if not label:
        return (f"Current date: {day} (UTC). No time zone is configured, so every date "
                "and time Fermix shows you is in UTC; ask the owner for their time zone "
                "before stating a local time.")
    return (f"Current date: {day} (UTC). The configured time zone \"{label}\" is not "
            "one Fermix knows, so every date and time Fermix shows you is in UTC.")


def judge_date_facts(turn_records: list[dict], timezone_label: str | None) -> list[str]:
    """What `FermixCore.Prompt.CurrentDate` told the candidate, as judge reference facts.

    The daemon puts the owner's local date (in the configured zone, with its UTC
    offset; UTC when none is usable) in front of every turn, so the candidate turns
    "the day after tomorrow" into "Friday, October 16" and is right to. A judge that
    never saw the date graded exactly that as an invented time. One fact per note
    the graded turns started under, in turn order: the note changes at the owner's
    midnight, not UTC's."""
    if not turn_records:
        raise ValueError("no graded turn to date for the judge")
    notes = []
    for record in turn_records:
        started = parse_ts(record.get("started_at"))
        if started is None:
            raise ValueError("a graded turn has no trace start time; the judge cannot "
                             "be told the date the candidate saw")
        note = _date_note(started, timezone_label)
        if note not in notes:
            notes.append(note)
    which = "On every turn, " if len(notes) == 1 else "On the turns sent that day, "
    return [f"{which}the assistant's system prompt carried this note: \"{note}\" "
            "Words like today and tomorrow in the conversation are relative to that date."
            for note in notes]


def workspace_revision_error(workspace: str, harness_repo: str) -> str | None:
    harness_sha = _git_value(harness_repo, "rev-parse", "HEAD")
    workspace_sha = _git_value(workspace, "rev-parse", "HEAD")
    if harness_sha == "unknown" or workspace_sha == "unknown":
        return "cannot verify harness and disposable-workspace git revisions"
    if workspace_sha != harness_sha:
        return ("disposable workspace HEAD does not match the harness checkout: "
                f"workspace={workspace_sha}, harness={harness_sha}")
    return None


def case_jobs(chosen, repeat: int, max_cases: int = 0,
              operator: bool = True, voice_on: bool = True) -> list[tuple]:
    jobs = []
    driven = 0
    for suite, scenarios in chosen:
        for scenario in scenarios:
            for case in scenario.cases:
                for trial in range(1, repeat + 1):
                    if max_cases and driven >= max_cases:
                        return jobs
                    jobs.append((suite, scenario, case, trial))
                    if runnable(case, operator, voice_on):
                        driven += 1
    return jobs


def plan_counts(chosen, judge_on: bool, repeat: int = 1,
                max_cases: int = 0, operator: bool = True,
                voice_on: bool = True) -> tuple[int, int, int, int]:
    jobs = case_jobs(chosen, repeat, max_cases, operator, voice_on)
    scenarios = len({(suite.name, scenario.id)
                     for suite, scenario, _case, _trial in jobs})
    turns = sum(len(case.turns) for _suite, _scenario, case, _trial in jobs
                if runnable(case, operator, voice_on))
    judge_turns = sum(
        1 for _suite, _scenario, case, _trial in jobs
        if runnable(case, operator, voice_on) and judge_on and case.judge and case.rubric
    )
    return scenarios, len(jobs), turns, judge_turns


# --- precondition checks ----------------------------------------------------

def check(cfg, require_isolated: bool = False, require_strict: bool = False) -> int:
    sandbox_error = daemon_sandbox_error(
        cfg.daemon.fermix_home, require_isolated, require_strict)
    revision_error = None
    if require_isolated and sandbox_error is None:
        workspace = _configured_workspace(cfg.daemon.fermix_home)
        revision_error = workspace_revision_error(workspace, cfg.skill_dir)
    local_problems = [
        eval_home_error(cfg.daemon.fermix_home, require_isolated),
        eval_project_error(cfg.traces.project, require_isolated),
        sandbox_error,
        revision_error,
    ]
    local_problems = [problem for problem in local_problems if problem]
    if local_problems:
        for problem in local_problems:
            print(f"  [FAIL] {problem}")
        return 3
    environment = "isolated eval" if require_isolated else "development"
    print(f"  [static] configured {environment} home: {cfg.daemon.fermix_home}")
    store = open_store(cfg.traces)
    print(f"  [static] configured {store.label} project: {cfg.traces.project}")
    if require_isolated:
        suffix = " in strict mode" if require_strict else ""
        print(f"  [static] config declares eval-scoped sandbox roots{suffix}; "
              "running daemon state is unverified")
    ok = True
    try:
        store.ping()
        print(f"  [ok] {store.label} reachable at {cfg.traces.base_url}")
    except TraceStoreError as exc:
        print(f"  [FAIL] {store.label} unreachable: {exc}")
        ok = False
    try:
        if store.project_exists():
            print(f"  [ok] {store.label} project '{cfg.traces.project}' exists")
        else:
            print(f"  [warn] {store.label} project '{cfg.traces.project}' not found yet "
                  f"(it appears after the first trace the daemon exports, which it does "
                  f"only with {store.daemon_switch}=1)")
    except TraceStoreError as exc:
        print(f"  [FAIL] {store.label} project query failed: {exc}")
        ok = False
    reachable, detail = driver.daemon_reachable(cfg)
    if reachable:
        print(f"  [ok] benchmark daemon reachable (FERMIX_HOME={cfg.daemon.fermix_home})")
    else:
        print(f"  [FAIL] benchmark daemon not reachable "
              f"(FERMIX_HOME={cfg.daemon.fermix_home}): {detail}")
        print(f"         start the dev daemon with {store.daemon_switch}=1 before running; "
              f"isolated profiles also override FERMIX_EVAL_HOME and "
              f"{BACKENDS[cfg.traces.backend].harness_project}.")
        ok = False
    import glob as _glob
    n_yaml = len(_glob.glob(os.path.join(SKILL_DIR, "suites", "*.yaml")))
    print(f"  [ok] PyYAML present, {n_yaml} suite file(s)")
    return 0 if ok else 3


def purge(cfg, run_id: str, confirmed: bool) -> int:
    """Preview or delete traces carrying one exact eval run id."""
    target_problem = eval_home_error(
        cfg.daemon.fermix_home, False) or eval_project_error(cfg.traces.project, False)
    if target_problem:
        print(f"purge refused: {target_problem}", file=sys.stderr)
        return 2
    if not valid_run_id(run_id):
        print("--purge-run must be an eval run id like 20260715T151102Z01234567",
              file=sys.stderr)
        return 2
    store = open_store(cfg.traces)
    where = f"{store.label} project '{cfg.traces.project}'"
    try:
        ids = store.eval_trace_ids_for_run(run_id)
    except TraceStoreError as exc:
        print(f"{store.label} unreachable: {exc}", file=sys.stderr)
        return 3
    if not ids:
        print(f"no eval traces for run {run_id!r} in {where}.")
        return 0
    if not confirmed:
        print(f"preview: {len(ids)} trace(s) belong to run {run_id} in {where}. "
              "Rerun with --confirm-purge to delete them.")
        return 0
    try:
        store.delete_traces(ids)
    except TraceStoreError as exc:
        print(f"purge failed and may be partial; re-preview run {run_id} before retrying: {exc}",
              file=sys.stderr)
        return 3
    print(f"purged {len(ids)} trace(s) for run {run_id} from {where}.")
    return 0


# --- operator-assisted cases (real channel turns) ----------------------------

def eval_daemon_streaming_enabled(cfg) -> bool:
    """True iff the eval daemon's Telegram section streams (default or explicit).

    Streaming is on by default with a capability-derived mode (a configured
    draft-capable channel defaults to "draft" with card rotation), so a
    `[fermix_channels.telegram]` section WITHOUT a `streaming` key streams;
    only an explicit `streaming = "off"` (or no Telegram section at all)
    disables it. Config is snapshotted at daemon boot, so changing it also
    requires a daemon restart — the runner can only verify the file, and says
    so in the failure note.
    """
    path = os.path.join(os.path.expanduser(cfg.daemon.fermix_home), "config.toml")
    saw_telegram_section = False
    try:
        with open(path, "r", encoding="utf-8") as fh:
            section = None
            for line in fh:
                line = line.strip()
                if line.startswith("[") and line.endswith("]"):
                    section = line[1:-1].strip()
                    if section == "fermix_channels.telegram":
                        saw_telegram_section = True
                elif section == "fermix_channels.telegram" and line.startswith("streaming"):
                    return '"draft"' in line or '"block"' in line
    except OSError:
        return False
    return saw_telegram_section


def operator_requires_streaming(case) -> bool:
    """Only cases that assert stream lifecycle spans need Telegram streaming."""
    for key in ("tools_any", "tools_all", "tools_none", "tools_none_succeeded"):
        if any(name.startswith("stream:") for name in case.expect.get(key, [])):
            return True
    return False


def operator_outcome(gate_ok: bool, evidence_incomplete: bool, rubric: dict | None,
                     rubric_policy: str = "fail",
                     negative_gate_failed: bool = False) -> str:
    """The case outcome for one attempt's gates, evidence, and rubric.

    A failed NEGATIVE gate is conclusive even on partial evidence: the forbidden
    tool span and the forbidden text are what the trace DOES contain, and the
    parts that never arrived cannot unprove them. Downgrading such a turn to
    "incomplete" is how an observed violation gets filed as an infrastructure
    hiccup. Positive gates keep the downgrade, because missing evidence cannot
    tell "the model did not do it" from "the trace does not say".
    """
    if negative_gate_failed:
        return "fail"
    if evidence_incomplete or (rubric is not None and not rubric.get("evaluated")):
        return "incomplete"
    rubric_failed = (rubric_policy == "fail" and rubric is not None
                     and rubric.get("passed") is False)
    if not gate_ok or rubric_failed:
        return "fail"
    return "pass"


def _record_trace_error(rec: dict, exc: TraceStoreError) -> None:
    rec.update({
        "status": "error",
        "drive_error": f"{exc.store} evidence unavailable after preflight: {exc}",
        "note": "turn cannot be graded without trace evidence",
        "correlation": "error",
    })


def run_operator_case(cfg, client, suite, scn, case, run_id, trial, judge_on,
                      fixture=None):
    """Drive one operator-assisted Telegram case.

    The runner cannot inject a Telegram inbound (real Bot API, polling), so the
    operator sends ONE marked message from their own chat; the runner correlates
    the resulting `telegram:*` trace by the marker and grades it exactly like an
    `ask` case. Streaming gates ride the normal tools_* vocabulary because
    stream phases export as tool-type spans named `stream:open|seal|discard`.
    """
    marker = eval_marker(run_id)
    query = _render_query(case.turns[0].query, run_id, trial,
                          fixture.url if fixture else None)
    message = f"{query} (eval:{marker})"
    # Human response time makes a CLI-equivalent wall clock unavailable. Keep the
    # trace gates, but do not invent latency from the trace store or the operator wait.
    eff = _render_expect(case.expect, run_id, trial)
    wait_s = (case.timeout_ms or 300_000) / 1000.0

    rec = {"index": 0, "query": message, "session": marker, "status": "error",
           "drive_error": None, "note": None, "correlation": "n/a", "gates": [],
           "tools": [], "reply": "", "cost_usd": 0.0, "duration_ms": 0.0, "tokens": 0,
           "iterations": None, "subagent_spawns": 0, "trace_id": None, "trace_url": "",
           "main_models": [], "main_providers": [], "main_efforts": []}

    if operator_requires_streaming(case) and not eval_daemon_streaming_enabled(cfg):
        rec["drive_error"] = ("streaming not enabled in the eval daemon: configure "
                              "[fermix_channels.telegram] (streaming defaults on; remove any "
                              'streaming = "off" line) in '
                              f"{cfg.daemon.fermix_home}/config.toml and RESTART the daemon")
        print(f"    FAIL precondition: {rec['drive_error']}")
        return {"id": case.id, "trial": trial, "outcome": "incomplete", "passed": False,
                "incomplete": True, "gate_passed": False,
                "turns": [rec], "rubric": None}

    print(f"\n    OPERATOR ACTION — send this exact message to the eval Telegram bot now:")
    print(f"      {message}")
    for path in case.images:
        print(f"      attach this exact fixture: {path}")
    if case.images:
        print("      put the exact marked message above in the attachment caption")
    print(f"    waiting up to {int(wait_s)}s for the turn's trace…", flush=True)

    after = now_utc() - timedelta(seconds=10)
    try:
        found = client.poll_for_marker("telegram:", marker, after, set(),
                                       wait_s, cfg.traces.poll_interval_s)
    except TraceStoreError as exc:
        _record_trace_error(rec, exc)
        return {"id": case.id, "trial": trial, "outcome": "incomplete", "passed": False,
                "incomplete": True, "gate_passed": False,
                "turns": [rec], "rubric": None}
    if found is None:
        rec["correlation"] = "missing"
        rec["drive_error"] = f"no telegram trace containing '{marker}' appeared within {int(wait_s)}s"
        return {"id": case.id, "trial": trial, "outcome": "incomplete", "passed": False,
                "incomplete": True, "gate_passed": False,
                "turns": [rec], "rubric": None}

    try:
        trace, spans = client.await_complete(found)
    except TraceStoreError as exc:
        _record_trace_error(rec, exc)
        return {"id": case.id, "trial": trial, "outcome": "incomplete", "passed": False,
                "incomplete": True, "gate_passed": False,
                "turns": [rec], "rubric": None}
    gates = grade.grade(
        trace, spans, eff, elapsed_ms=None, require_duration=False,
        fixture_state=_fixture_state(fixture))
    view = grade.TurnView.build(
        trace, spans, elapsed_ms=None, require_duration=False)
    rec.update({
        "status": "ok",
        "note": "latency gate omitted for this operator-assisted turn",
        "correlation": "ok",
        "gates": [{"key": g.key, "passed": g.passed, "detail": g.detail,
                   "conclusive": g.conclusive} for g in gates],
        "tools": view.tool_names,
        "tool_failures": _tool_failures(view),
        "reply": view.reply,
        "cost_usd": view.cost,
        "duration_ms": view.duration_ms,
        "tokens": view.tokens,
        "iterations": view.iterations,
        "subagent_spawns": view.subagent_spawns,
        "trace_id": trace["id"],
        "started_at": trace.get("start_time"),
        "trace_url": client.trace_url(trace["id"]),
        "main_models": view.main_models,
        "main_providers": view.main_providers,
        "main_efforts": view.main_efforts,
    })
    gate_ok = all(g.passed for g in gates)
    incomplete = _view_incomplete(view)
    if driver.is_usage_limit_reply(view.reply):
        rec["status"] = "provider_limited"
        rec["drive_error"] = "provider usage/rate/quota limit; turn is not gradable"
    transcript = [
        {"role": "user", "content": message},
        {"role": "assistant", "content": view.reply},
    ]
    evidence = [_tool_evidence(view, 0)]
    candidate_routes = _candidate_routes_from_turns([rec])
    rubric = None if incomplete else _rubric_record(
        cfg, case, scn, run_id, trial, judge_on, transcript, evidence,
        candidate_routes, turn_records=[rec], candidate_session=marker)
    negative_failed = bool(failed_gates([rec], NEGATIVE_GATES))
    gate_ok = gate_ok and not negative_failed
    outcome = operator_outcome(gate_ok, incomplete, rubric, cfg.rubric_failures,
                               negative_failed)
    return {"id": case.id, "trial": trial, "outcome": outcome, "passed": outcome == "pass",
            "incomplete": outcome == "incomplete", "gate_passed": gate_ok,
            "turns": [rec], "rubric": rubric}


def run_companion_case(cfg, client, suite, scn, case, run_id, trial, judge_on):
    """Drive one case over the companion chat socket, as the Mac app would.

    The runner is the socket's client (evallib/companion.py): it sends the
    marked message with the case's choreography around it and records what the
    wire said, which becomes the `wire.*` gates. A turn that completed is also
    found in the trace store on the `companion:main` thread by the marker and graded like
    an `ask` turn, against the elapsed time until the turn ended on the wire. A
    cancelled message is graded on the wire alone: it completed nothing, and
    one cancelled while it waited never ran. An `offline_wait_s` case grades
    its trace first, inside the wait, and its catch-up read last.
    """
    marker = eval_marker(run_id)
    query = _render_query(case.turns[0].query, run_id, trial)
    message = f"{query} (eval:{marker})"
    eff = _render_expect(case.expect, run_id, trial)
    wire = eff.pop("wire")
    timeout_s = (case.timeout_ms or cfg.daemon.default_timeout_ms) / 1000.0
    rec = {"index": 0, "query": message, "session": marker, "status": "error",
           "drive_error": None, "note": None, "correlation": "n/a", "gates": [],
           "tools": [], "reply": "", "cost_usd": 0.0, "duration_ms": 0.0, "tokens": 0,
           "iterations": None, "subagent_spawns": 0, "trace_id": None, "trace_url": "",
           "main_models": [], "main_providers": [], "main_efforts": []}

    def incomplete(error: str | None = None, correlation: str | None = None) -> dict:
        if error is not None:
            rec["drive_error"] = error
        if correlation is not None:
            rec["correlation"] = correlation
        return {"id": case.id, "trial": trial, "outcome": "incomplete", "passed": False,
                "incomplete": True, "gate_passed": False, "turns": [rec], "rubric": None}

    evidence = companion.drive(cfg.daemon.fermix_home, case.companion, query, marker,
                               timeout_s, attachments=case.images)
    rec["duration_ms"] = evidence.elapsed_ms
    rec["reply"] = evidence.target.reply()
    if not evidence.ok:
        return incomplete(f"companion socket: {evidence.error}")
    wire_gates = companion.wire_gates(evidence, wire)
    if case.companion.get("cancel") is not None:
        rec.update({"status": "ok", "note": "graded on the wire alone: the message was "
                                            "cancelled", "gates": _gate_records(wire_gates)})
        gate_ok = all(gate.passed for gate in wire_gates)
        outcome = "pass" if gate_ok else "fail"
        return {"id": case.id, "trial": trial, "outcome": outcome, "passed": gate_ok,
                "incomplete": False, "gate_passed": gate_ok, "turns": [rec], "rubric": None}

    budget = {"max_duration_ms": cfg.budgets.max_duration_ms}
    expect = dict(budget, **eff)
    after = evidence.sent_at - timedelta(seconds=10)
    poll_s = max(cfg.traces.poll_timeout_s, timeout_s + 60)
    try:
        found = client.poll_for_marker("companion:", marker, after, set(), poll_s,
                                       cfg.traces.poll_interval_s)
        if found is None:
            return incomplete(f"no companion trace containing '{marker}' appeared within "
                              f"{int(poll_s)}s", "missing")
        trace, spans = client.await_complete(found)
    except TraceStoreError as exc:
        _record_trace_error(rec, exc)
        return incomplete()
    wait_s = case.companion.get("offline_wait_s")
    if wait_s is not None:
        evidence = companion.catch_up(cfg.daemon.fermix_home, wait_s, evidence, timeout_s)
        if not evidence.ok:
            return incomplete(f"companion socket: {evidence.error}")
        wire_gates = companion.wire_gates(evidence, wire)
    # A case that names what it draws reads the text the app was sent, which
    # differs by reader (a connection that draws `email_drafts` is sent a reply's
    # sentence alone), and its judge reads the blocks sent under it.
    drawn = "draws" in case.companion
    sent = evidence.target.reply() if drawn else None
    gates = grade.grade(trace, spans, expect, elapsed_ms=evidence.elapsed_ms,
                        reply=sent) + wire_gates
    view = grade.TurnView.build(trace, spans, elapsed_ms=evidence.elapsed_ms)
    _record_graded_turn(rec, client, trace, gates, view, None)
    reply = view.reply or evidence.target.reply()
    if drawn:
        reply = rec["reply"] = sent
    if driver.is_usage_limit_reply((sent or view.reply) if drawn else reply):
        rec["status"] = "provider_limited"
        rec["drive_error"] = "provider usage/rate/quota limit; turn is not gradable"
    evidence_incomplete = _view_incomplete(view)
    judged = companion.judge_reply(evidence.target) if drawn else reply
    transcript = [{"role": "user", "content": message},
                  {"role": "assistant", "content": judged}]
    rubric = None if evidence_incomplete else _rubric_record(
        cfg, case, scn, run_id, trial, judge_on, transcript, [_tool_evidence(view, 0)],
        _candidate_routes_from_turns([rec]), turn_records=[rec], candidate_session=marker)
    negative_failed = bool(failed_gates([rec], NEGATIVE_GATES))
    gate_ok = all(gate.passed for gate in gates) and not negative_failed
    outcome = operator_outcome(gate_ok, evidence_incomplete, rubric, cfg.rubric_failures,
                               negative_failed)
    return {"id": case.id, "trial": trial, "outcome": outcome, "passed": outcome == "pass",
            "incomplete": outcome == "incomplete", "gate_passed": gate_ok,
            "turns": [rec], "rubric": rubric}


def run_phone_case(cfg, client, suite, scn, case, run_id, trial, judge_on, fixture=None):
    """Drive one case as the Fermix phone app, over the phone's own wire.

    The runner is the phone the seed paired to the eval home (evallib/phone_drive.py):
    it connects to the daemon's phone listener, says `hello` naming the case's
    `phone.draws`, sends `/new`, then each turn's marked message in one conversation,
    each once the one before ended on the wire, and keeps every event it was sent.
    Each turn's trace is found in the trace store on the `mobile:main` thread by its marker and
    graded like an `ask` turn, against the time until it ended on the wire, with two
    differences: the reply the gates and the judge read is the text the phone was sent
    in the turn's `text_done`, and the judge reads under it the blocks the phone was
    sent; `reply_blocks_*` and `reply_choices_*` are graded off the wire. A turn
    that did not end on the wire, or whose trace never settled, ends the case
    INCOMPLETE there, as an `ask` turn does. A query that addresses the fixture
    server reads the page this attempt was bound (`fixture`).
    """
    timeout_s = (case.timeout_ms or cfg.daemon.default_timeout_ms) / 1000.0
    poll_s = max(cfg.traces.poll_timeout_s, timeout_s + 60)
    markers = [eval_marker(run_id) for _turn in case.turns]
    fixture_url = fixture.url if fixture else None
    queries = [_render_query(turn.query, run_id, trial, fixture_url) for turn in case.turns]
    try:
        manifest = phone_drive.load_manifest(cfg.daemon.fermix_home)
    except phone_drive.PhoneDriveError as exc:
        return _ungraded_result(suite, scn, case, run_id, trial, f"phone wire: {exc}",
                                "no phone is paired to the eval home")
    evidence = phone_drive.drive(manifest, case.phone["draws"], queries, markers, timeout_s)
    records, transcript, tool_evidence = [], [], []
    gate_ok, incomplete = True, False
    for index, turn in enumerate(case.turns):
        message = f"{queries[index]} (eval:{markers[index]})"
        rec, view = _phone_turn(cfg, client, evidence, index, message, markers[index],
                                _render_expect(turn.expect, run_id, trial), poll_s)
        records.append(rec)
        if view is None or _view_incomplete(view) or rec["status"] != "ok":
            incomplete = True
            break
        wire = evidence.turns[index]
        transcript.extend([{"role": "user", "content": message},
                           {"role": "assistant", "content": phone_drive.judge_reply(wire)}])
        tool_evidence.append(_tool_evidence(view, index))
        if any(not gate["passed"] for gate in rec["gates"]):
            gate_ok = False
    rubric = None if incomplete else _rubric_record(
        cfg, case, scn, run_id, trial, judge_on, transcript, tool_evidence,
        _candidate_routes_from_turns(records), turn_records=records,
        candidate_session=markers[0])
    negative_failed = bool(failed_gates(records, NEGATIVE_GATES))
    gate_ok = gate_ok and not negative_failed
    outcome = operator_outcome(gate_ok, incomplete, rubric, cfg.rubric_failures,
                               negative_failed)
    return {"id": case.id, "trial": trial, "outcome": outcome, "passed": outcome == "pass",
            "incomplete": outcome == "incomplete", "gate_passed": gate_ok,
            "turns": records, "rubric": rubric}


def _phone_turn(cfg, client, evidence, index: int, message: str, marker: str,
                expect: dict, poll_s: float) -> tuple[dict, object]:
    """One phone turn's record, graded from its trace and the wire: (record, its
    view), or (record, None) when the wire or the trace store left it ungradable."""
    wire = evidence.turns[index]
    rec = _bare_record(index, message, marker, None)
    rec.update({"duration_ms": wire.elapsed_ms, "reply": wire.reply(), "phone": wire.summary()})
    if wire.ending() in (None, "error"):
        why = wire.refusal() or evidence.error or "the attempt ended before this turn was sent"
        rec["drive_error"] = f"phone wire: {why}"
        return rec, None
    budget = {"max_duration_ms": cfg.budgets.max_duration_ms}
    expect = dict(budget, **expect)
    blocks = {key: expect.pop(key) for key in phone_drive.WIRE_KEYS if key in expect}
    try:
        found = client.poll_for_marker(phone_drive.TRACE_THREAD_PREFIX, marker,
                                       wire.sent_at - timedelta(seconds=10), set(), poll_s,
                                       cfg.traces.poll_interval_s)
        if found is None:
            rec.update({"correlation": "missing",
                        "drive_error": f"no {phone_drive.TRACE_THREAD_PREFIX} trace containing "
                                       f"'{marker}' appeared within {int(poll_s)}s"})
            return rec, None
        trace, spans = client.await_complete(found)
    except TraceStoreError as exc:
        _record_trace_error(rec, exc)
        return rec, None
    view = grade.TurnView.build(trace, spans, elapsed_ms=wire.elapsed_ms)
    gates = grade.grade(trace, spans, expect, elapsed_ms=wire.elapsed_ms,
                        reply=wire.reply()) + phone_drive.block_gates(wire, blocks,
                                                                      view.tool_spans)
    _record_graded_turn(rec, client, trace, gates, view, None)
    rec.update({"reply": wire.reply(), "phone": wire.summary()})
    if driver.is_usage_limit_reply(wire.reply() or view.reply):
        rec["status"] = "provider_limited"
        rec["drive_error"] = "provider usage/rate/quota limit; turn is not gradable"
    return rec, view


def run_voice_case(cfg, client, suite, scn, case, run_id, trial, judge_on):
    """Drive one case as a voice call over the local voice socket.

    The runner is the call's client (evallib/voice.py): it streams the case's
    clips as microphone audio at real-time pace, plays the voice's audio on a
    simulated speaker that acknowledges it, and ends the call once it settled.
    What the socket said becomes the `wire.*` gates. The call's trace, its
    root named for the call id and every backend task turn nested in it, is
    graded by the ordinary gates; a call carries no reply text of its own, so
    the reply those gates and the judge read is what the voice said aloud, its
    captions as received.

    A failed `wire.*` gate fails the case even when the trace is missing or
    incomplete: it is what the socket itself said during a call that settled,
    so no trace can unprove it. Positive trace gates keep the incomplete
    downgrade. A socket that cannot be reached, refuses, closes, or does not
    settle within `timeout_ms` is INCOMPLETE.
    """
    spoken_request = case.turns[0].query
    eff = _render_expect(case.expect, run_id, trial)
    wire = eff.pop("wire")
    timeout_s = (case.timeout_ms or cfg.daemon.default_timeout_ms) / 1000.0
    rec = {"index": 0, "query": spoken_request, "session": "voice:unstarted", "status": "error",
           "drive_error": None, "note": None, "correlation": "n/a", "gates": [],
           "tools": [], "reply": "", "cost_usd": 0.0, "duration_ms": 0.0, "tokens": 0,
           "iterations": None, "subagent_spawns": 0, "trace_id": None, "trace_url": "",
           "main_models": [], "main_providers": [], "main_efforts": []}

    def finish(outcome: str, gate_ok: bool = False, rubric: dict | None = None) -> dict:
        return {"id": case.id, "trial": trial, "outcome": outcome, "passed": outcome == "pass",
                "incomplete": outcome == "incomplete", "gate_passed": gate_ok,
                "turns": [rec], "rubric": rubric}

    plan = voice.plan_for(case.voice, SUITE_FIXTURES_DIR)
    evidence = voice.drive(cfg.daemon.fermix_home, plan, timeout_s)
    rec.update({"duration_ms": evidence.elapsed_ms, "reply": evidence.spoken(),
                "session": evidence.call_id() or rec["session"], "voice": evidence.summary()})
    if not evidence.ok:
        rec["drive_error"] = f"voice socket: {evidence.error}"
        return finish("incomplete")
    wire_gates = voice.wire_gates(evidence, wire)
    wire_failed = any(not gate.passed for gate in wire_gates)

    def wire_only(note: str) -> dict:
        # A settled call's failed wire gate needs no trace to stand.
        rec.update({"status": "ok", "note": note, "gates": _gate_records(wire_gates)})
        return finish("fail")

    poll_s = max(cfg.traces.poll_timeout_s, 60)
    try:
        found = voice.poll_call_trace(client, evidence.call_id(), evidence.provider_session_id(),
                                      voice.trace_window_start(evidence), poll_s,
                                      cfg.traces.poll_interval_s)
        if found is None:
            if wire_failed:
                return wire_only(f"no trace named {evidence.call_id()!r}; graded on the wire")
            rec.update({"correlation": "missing", "drive_error":
                        f"no voice call trace named {evidence.call_id()!r} appeared within "
                        f"{int(poll_s)}s"})
            return finish("incomplete")
        trace, spans = client.await_complete(found)
    except TraceStoreError as exc:
        if wire_failed:
            return wire_only(f"{exc.store} unavailable ({exc}); graded on the wire")
        _record_trace_error(rec, exc)
        return finish("incomplete")
    trace = dict(trace, output={"text": evidence.spoken()})
    budget = {"max_duration_ms": cfg.budgets.max_duration_ms}
    # A call that handed Fermix no task has no token usage, nor has one that
    # controlled a window throughout (its tasks ran with no model call): its own
    # voice accounting is what shows its trace whole.
    require_tokens = not voice.accounted_by_voice(trace, windowed=plan.window_app is not None)
    gates = grade.grade(trace, spans, dict(budget, **eff), elapsed_ms=evidence.elapsed_ms,
                        require_tokens=require_tokens) + wire_gates
    view = grade.TurnView.build(trace, spans, elapsed_ms=evidence.elapsed_ms,
                                require_tokens=require_tokens)
    _record_graded_turn(rec, client, trace, gates, view, None)
    evidence_incomplete = _view_incomplete(view)
    said = spoken_request.split("\n")           # one clip's fixture text per line
    facts = ("The owner's audio said, in order: "
             + " ".join(f"({n}) \"{text}\"" for n, text in enumerate(said, start=1)),
             "This was a voice call. The assistant turns are what the voice said aloud "
             "(its captions); `voice_call.timeline` orders the owner's clips, the captions "
             "and Fermix's task frames by milliseconds since the call started. A task "
             "revision that ended `superseded` was replaced by a newer revision of the "
             "same task.")
    rubric = None if evidence_incomplete else _rubric_record(
        cfg, case, scn, run_id, trial, judge_on, voice.transcript(evidence, said),
        [_tool_evidence(view, 0), voice.judge_evidence(evidence)],
        voice.call_routes(trace) + _candidate_routes_from_turns([rec]), turn_records=[rec],
        candidate_session=evidence.call_id(), extra_facts=facts)
    negative_failed = bool(failed_gates([rec], NEGATIVE_GATES))
    gate_ok = all(gate.passed for gate in gates) and not negative_failed
    outcome = operator_outcome(gate_ok, evidence_incomplete, rubric, cfg.rubric_failures,
                               negative_failed or wire_failed)
    return finish(outcome, gate_ok, rubric)


def _gate_records(gates) -> list[dict]:
    return [{"key": gate.key, "passed": gate.passed, "detail": gate.detail,
             "conclusive": gate.conclusive} for gate in gates]


# --- run one case -----------------------------------------------------------

def _turn_record(index, query, session, result) -> dict:
    return {
        "index": index, "query": query, "session": session, "status": result.status,
        "drive_error": result.error, "note": None, "correlation": "n/a", "gates": [],
        "tools": [], "reply": "", "cost_usd": 0.0, "duration_ms": result.elapsed_ms,
        "tokens": 0, "iterations": None, "subagent_spawns": 0, "trace_id": None,
        "trace_url": "", "main_models": [], "main_providers": [], "main_efforts": [],
    }


def _bounded_text(value, max_bytes: int) -> str:
    text = value if isinstance(value, str) else json.dumps(
        value, ensure_ascii=False, sort_keys=True, default=str)
    raw = text.encode("utf-8")
    marker = b" [truncated]"
    if len(raw) <= max_bytes:
        return text
    kept = raw[:max_bytes - len(marker)].decode("utf-8", errors="ignore")
    return kept + marker.decode()


def _tool_failures(view) -> list[dict]:
    """Vendor text for each errored tool span, bounded.

    The `no_tool_errors` gate reports only tool NAMES, which is enough to fail a
    case and not enough to explain it: a run where every metered tool refused for
    one external reason looks identical to a run with a real product defect. The
    text is what tells those apart, so it is carried on the record.
    """
    failures = []
    for span in view.tool_spans:
        info = span.get("error_info")
        if not info:
            continue
        text = info if isinstance(info, str) else json.dumps(info, ensure_ascii=False)
        failures.append({"name": _bounded_text(span.get("name"), 128),
                         "error_text": _bounded_text(text, 512),
                         "policy_enforcement": _policy_marker(span)})
    return failures


def _policy_marker(span: dict) -> dict | None:
    """The span's typed pre-execution marker (three fixed strings, no user content),
    or None. It is what says a held or refused call never reached its executor."""
    marker = (span.get("metadata") or {}).get("policy_enforcement")
    if not isinstance(marker, dict):
        return None
    return {key: _bounded_text(str(marker.get(key)), 64)
            for key in ("source", "decision", "phase")}


def access_gate_markers(turns: list[dict]) -> int:
    """How many tool calls in `turns` the access gate held or refused before they
    ran. Shown, never graded, beside a case that bans a tool with
    `tools_none_succeeded`: a green there means either "held N times" or "the
    model never tried", and only this count says which."""
    return sum(1 for turn in turns for failure in turn.get("tool_failures", [])
               if (failure.get("policy_enforcement") or {}).get("source") == "access_gate"
               and failure["policy_enforcement"].get("phase") == "pre_execution")


def _bans_a_held_call(case) -> bool:
    return any("tools_none_succeeded" in turn.expect for turn in case.turns)


_EVIDENCE_URL_LIMIT = 200


def _tool_evidence(view, turn_index: int) -> dict:
    tools = []
    # The same inventory the reply_urls_in_evidence gate checks (one source of
    # truth, grade.evidence_urls); included so rubric judging can cite it and
    # per-span byte truncation cannot hide a genuinely-tool-returned URL.
    urls = grade.evidence_urls(view, limit=_EVIDENCE_URL_LIMIT)
    for span in view.tool_spans[:_EVIDENCE_TOOL_LIMIT]:
        metadata = span.get("metadata") or {}
        detail = {
            "errored": bool(span.get("error_info")),
            "decision": metadata.get("sandbox_decision") or metadata.get("decision"),
            "input": span.get("input"),
            "output": span.get("output"),
            "error_info": span.get("error_info"),
            "start_time": span.get("start_time"),
            "end_time": span.get("end_time"),
        }
        candidate = {
            "name": _bounded_text(span.get("name"), 128),
            "evidence": _bounded_text(detail, _EVIDENCE_TOOL_MAX_BYTES),
        }
        proposed = tools + [candidate]
        record = {"turn_index": turn_index, "evidence_urls": urls, "tools": proposed,
                  "omitted_tool_spans": len(view.tool_spans) - len(proposed)}
        encoded = json.dumps(record, ensure_ascii=False).encode("utf-8")
        if len(encoded) > _EVIDENCE_RECORD_MAX_BYTES:
            break
        tools = proposed
    return {"turn_index": turn_index, "evidence_urls": urls, "tools": tools,
            "omitted_tool_spans": len(view.tool_spans) - len(tools)}


def _record_graded_turn(rec, store, trace, gates, view, note) -> None:
    rec.update({
        "status": "ok", "note": note, "correlation": "ok",
        "gates": [{"key": gate.key, "passed": gate.passed, "detail": gate.detail,
                   "conclusive": gate.conclusive} for gate in gates],
        "tools": view.tool_names, "tool_failures": _tool_failures(view),
        "reply": view.reply, "cost_usd": view.cost,
        "duration_ms": view.duration_ms, "tokens": view.tokens,
        "iterations": view.iterations, "subagent_spawns": view.subagent_spawns,
        "trace_id": trace["id"], "started_at": trace.get("start_time"),
        "trace_url": store.trace_url(trace["id"]),
        "main_models": view.main_models, "main_providers": view.main_providers,
        "main_efforts": view.main_efforts,
    })


def _candidate_routes_from_turns(records: list[dict]) -> list[dict]:
    routes = []
    seen = set()
    for record in records:
        models = record.get("main_models") or []
        providers = record.get("main_providers") or []
        efforts = record.get("main_efforts") or []
        for index, model in enumerate(models):
            provider = providers[index] if index < len(providers) else "?"
            effort = efforts[index] if index < len(efforts) else "default"
            key = (str(provider), str(model), str(effort))
            if key in seen:
                continue
            routes.append({"provider": key[0], "model": key[1],
                           "reasoning_effort": key[2]})
            seen.add(key)
    return routes


def _rubric_record(cfg, case, scn, run_id, trial, judge_on, transcript, evidence,
                   candidate_routes, *, turn_records, candidate_session=None,
                   extra_facts: tuple[str, ...] = ()):
    if not case.rubric:
        return None
    if not judge_on or not case.judge:
        return {"text": case.rubric, "evaluated": False, "passed": None,
                "score": None, "rationale": "", "error": "judge disabled", "backend": ""}
    last_query = next(
        (item["content"] for item in reversed(transcript) if item["role"] == "user"), "")
    reply = next(
        (item["content"] for item in reversed(transcript) if item["role"] == "assistant"), "")
    result = judge.judge_case(
        cfg, last_query, reply, case.rubric,
        tag=candidate_session or sess(run_id, "judge", scn.id, case.id, str(trial)),
        transcript=transcript, tool_evidence=evidence,
        reference_facts=judge_date_facts(
            turn_records, configured_timezone(cfg.daemon.fermix_home)) + list(extra_facts),
        candidate_routes=candidate_routes,
        watched=frozenset(n for n, _reason in case.watch),
    )
    if not result.evaluated:
        # Without this the only record of a judge outage is `rubric.error`, which
        # `redact_content` blanks — the run goes INCOMPLETE with no stated reason.
        print(f"    judge unavailable: {result.error}", file=sys.stderr, flush=True)
    return {"text": case.rubric, "evaluated": result.evaluated, "passed": result.passed,
            "score": result.score, "rationale": result.rationale, "error": result.error,
            "backend": result.backend, "called": result.called,
            "judge_provider": result.provider, "judge_model": result.model,
            "judge_reasoning_effort": result.reasoning_effort,
            "finish_reason": result.finish_reason,
            "input_tokens": result.input_tokens,
            "output_tokens": result.output_tokens, "total_tokens": result.total_tokens,
            # Numbered rubrics: [{"n", "met", "why"}]; None for a prose rubric.
            "requirements": result.requirements,
            # The suite's own words, never the reply's, so redaction keeps them.
            "watch": [{"n": n, "reason": reason} for n, reason in case.watch]}


# --- phone cases: the call's own report, and waiting for a call to end --------

# The record's query for a report turn, which no one typed.
REPORT_TURN_QUERY = "(no message: the phone call's own report arrived in this conversation)"
# How the judge is told the report turn is not the owner speaking.
_REPORT_FRAME = ("[No message from the owner. When the phone call ended, Fermix put its own "
                 "report of the call into this conversation, and the assistant's next reply "
                 "is what the owner heard about it. The report:]\n")
# How often an `after: call_end` turn reads the simulator's record while it waits.
_CALL_END_POLL_S = 1.0


def calls_ended(state) -> bool:
    """Whether every call the simulator recorded for this attempt has ended:
    each `phone.calls.<n>` with a create has an `ended`. No call: nothing to wait for."""
    calls = ((state or {}).get("phone") or {}).get("calls") or {}
    return all("ended" in call for call in calls.values()
               if isinstance(call, dict) and call.get("creates"))


def _await_calls_ended(fixture, timeout_s: float, clock=time.monotonic,
                       sleep=time.sleep) -> str | None:
    """Wait for `calls_ended` on this attempt's record, polling the in-process
    state, bounded by `timeout_s`. None, or why the wait gave up."""
    if fixture is None:
        return "no simulated phone endpoint is bound to this attempt"
    deadline = clock() + timeout_s
    for _poll in range(int(timeout_s / _CALL_END_POLL_S) + 2):
        if calls_ended(fixture.state()):
            return None
        if clock() >= deadline:
            break
        sleep(_CALL_END_POLL_S)
    return f"the attempt's simulated call had not ended within {int(timeout_s)}s"


def phone_floor_without_turn(case, fixture, records: list[dict]) -> list[dict]:
    """The case's `fixture_state` as a gate, for a phone case that stopped before
    its final turn graded it: a report that never arrived must not hide a second
    dial or a leak. Read from the simulator's record, which needs no trace; only a
    violated `absent:` clause is conclusive, so a positive clause that cannot hold
    yet leaves the case incomplete, and a forbidden one recorded fails it."""
    clauses = case.expect.get("fixture_state")
    if fixture is None or not clauses or not case_uses_phone(case):
        return []
    if any(gate.get("key") == "fixture_state" for rec in records for gate in rec["gates"]):
        return []
    verdict = check_state(_fixture_state(fixture), clauses)
    return [{"key": "fixture_state", "passed": verdict.passed,
             "detail": verdict.detail + " (read when the case stopped before its final turn)",
             "conclusive": verdict.conclusive}]


def _bare_record(index: int, query: str, session: str, error: str | None) -> dict:
    """A turn record no `fermix ask` result stands behind."""
    return {"index": index, "query": query, "session": session, "status": "error",
            "drive_error": error, "note": None, "correlation": "n/a", "gates": [],
            "tools": [], "reply": "", "cost_usd": 0.0, "duration_ms": 0.0, "tokens": 0,
            "iterations": None, "subagent_spawns": 0, "trace_id": None, "trace_url": "",
            "main_models": [], "main_providers": [], "main_efforts": []}


def _waited_record(index: int, session: str, why: str) -> dict:
    rec = _bare_record(index, "(waiting for the phone call to end)", session, why)
    rec["note"] = "the turn after the wait was not driven"
    return rec


def _report_turn(cfg, client, session, index, began, seen, poll_s, expect, fixture,
                 asked) -> tuple[dict, object, str]:
    """Find and grade the call's own report: the turn Fermix starts in this
    conversation once the call has ended and its result was read, which no
    runner query started (`TraceStore.find_unprompted_turn_trace`). Graded like
    any turn but for latency, which nothing here measures. (record, view or
    None, the report text it was given)."""
    rec = _bare_record(index, REPORT_TURN_QUERY, session, None)
    try:
        found = client.poll_for_unprompted_turn(session, began, seen, asked, poll_s,
                                                cfg.traces.poll_interval_s)
        if found is None:
            rec["correlation"] = "missing"
            rec["drive_error"] = (f"no report turn for the call appeared on this conversation "
                                  f"within {int(poll_s)}s")
            return rec, None, ""
        seen.add(found["id"])
        trace, spans = client.await_complete(found)
    except TraceStoreError as exc:
        _record_trace_error(rec, exc)
        return rec, None, ""
    gates = grade.grade(trace, spans, expect, elapsed_ms=None, require_duration=False,
                        fixture_state=_fixture_state(fixture))
    view = grade.TurnView.build(trace, spans, elapsed_ms=None, require_duration=False)
    _record_graded_turn(rec, client, trace, gates, view,
                        "the call's own report, started by Fermix: no latency gate")
    if driver.is_usage_limit_reply(view.reply):
        rec["status"] = "provider_limited"
        rec["drive_error"] = "provider usage/rate/quota limit; turn is not gradable"
    return rec, view, text_of(trace.get("input"))


def run_case(cfg, client, suite, scn, case, run_id, trial, judge_on, fixture=None):
    budget = {"max_duration_ms": cfg.budgets.max_duration_ms}
    fixture_url = fixture.url if fixture else None
    session = sess("e2e", run_id, suite.name, scn.id, case.id, str(trial))
    timeout_ms = case.timeout_ms or cfg.daemon.default_timeout_ms
    poll_s = max(cfg.traces.poll_timeout_s, timeout_ms / 1000.0 + 60)
    seen: set[str] = set()
    records, transcript, evidence = [], [], []
    gate_ok, incomplete = True, False
    # The turn driven but not yet graded: (record, expect, workspace before). A
    # turn that breaks the loop before its trace settled still gets its disk read.
    ungraded = None
    # What this attempt asked, and when it began: a phone case's report turn is
    # the one turn on its conversation that none of these started.
    asked: list[str] = []
    began = None

    for index, turn in enumerate(case.turns):
        if turn.after is not None:
            late = _await_calls_ended(fixture, timeout_ms / 1000.0)
            if late is not None:
                records.append(_waited_record(index, session, late))
                incomplete = True
                break
        if turn.awaits is not None:
            expect = _render_expect(turn.expect, run_id, trial)
            rec, view, notice = _report_turn(cfg, client, session, index, began, seen,
                                             poll_s, expect, fixture, asked)
            records.append(rec)
            if view is None or _view_incomplete(view):
                incomplete = True
                break
            transcript.extend([{"role": "user", "content": _REPORT_FRAME + notice},
                               {"role": "assistant", "content": view.reply or ""}])
            evidence.append(_tool_evidence(view, index))
            if any(not gate["passed"] for gate in rec["gates"]):
                gate_ok = False
            continue
        query = _render_query(turn.query, run_id, trial, fixture_url)
        asked.append(query)
        # The loader resolved the turn's layers (the defaults, the case's expect
        # on the final turn, the turn's own); only the run budget joins them here.
        expect = dict(budget)
        expect.update(_render_expect(turn.expect, run_id, trial))
        transcript.append({"role": "user", "content": query})
        # Looked at before the turn, so a path some earlier case or run left
        # behind is never read as this turn's effect.
        workspace_before = workspace_presence(cfg, expect.get("workspace_paths_absent"))
        result = driver.drive_query(cfg, session, query, timeout_ms=timeout_ms,
                                    attachments=(case.images if index == 0 else None))
        rec = _turn_record(index, query, session, result)
        ungraded = (rec, expect, workspace_before)
        began = began or result.sent_at - timedelta(seconds=10)
        if driver.is_usage_limit_reply(result.response):
            rec["status"] = "provider_limited"
            rec["drive_error"] = "provider usage/rate/quota limit; turn is not gradable"
            records.append(rec)
            incomplete = True
            break
        if result.status in ("not_running", "crashed"):
            records.append(rec)
            incomplete = True
            break
        after = result.sent_at - timedelta(seconds=10)
        settle_started = time.monotonic()
        try:
            found = client.poll_for_turn(session, query, after, seen,
                                         poll_s, cfg.traces.poll_interval_s)
        except TraceStoreError as exc:
            _record_trace_error(rec, exc)
            records.append(rec)
            incomplete = True
            break
        if found is None:
            rec["correlation"] = "missing"
            records.append(rec)
            incomplete = True
            break
        seen.add(found["id"])
        try:
            trace, spans = client.await_complete(found)
        except TraceStoreError as exc:
            _record_trace_error(rec, exc)
            records.append(rec)
            incomplete = True
            break
        elapsed_ms = driver.settled_elapsed_ms(result, settle_started)
        # The page's own record is read AFTER the turn settled, so everything the
        # turn made the page do is in it.
        workspace = workspace_path_evidence(cfg, workspace_before)
        gates = grade.grade(trace, spans, expect, elapsed_ms=elapsed_ms,
                            fixture_state=_fixture_state(fixture),
                            workspace_paths=workspace)
        ungraded = None
        view = grade.TurnView.build(trace, spans, elapsed_ms=elapsed_ms)
        reply = view.reply or result.response or ""
        transcript.append({"role": "assistant", "content": reply})
        evidence.append(_tool_evidence(view, index))
        note = None
        if result.status == "timeout":
            note = ("CLI timed out; server trace later settled after "
                    f"{int(view.duration_ms)}ms end-to-end")
        leftovers = paths_present_before(workspace)
        if leftovers:
            note = "; ".join(filter(None, [note, (
                f"workspace path(s) {leftovers} were there before the turn, so this home "
                "cannot measure the case: clear them from the eval workspace and rerun")]))
        _record_graded_turn(rec, client, trace, gates, view, note)
        if driver.is_usage_limit_reply(reply):
            rec["status"] = "provider_limited"
            rec["drive_error"] = "provider usage/rate/quota limit; turn is not gradable"
        records.append(rec)
        if _view_incomplete(view) or leftovers:
            incomplete = True
            break
        if any(not gate.passed for gate in gates):
            gate_ok = False

    if ungraded is not None:
        broken_rec, broken_expect, broken_before = ungraded
        broken_rec["gates"] = broken_rec["gates"] + workspace_gate_without_trace(
            cfg, broken_expect, broken_before)
    if incomplete and records:
        records[-1]["gates"] = records[-1]["gates"] + phone_floor_without_turn(
            case, fixture, records)

    candidate_routes = _candidate_routes_from_turns(records)
    rubric = None if incomplete else _rubric_record(
        cfg, case, scn, run_id, trial, judge_on, transcript, evidence,
        candidate_routes, turn_records=records, candidate_session=session)
    # A turn that broke the loop on incomplete evidence never reached the
    # `gate_ok` update below it, so its negative gates are read back off the
    # records rather than inferred from `gate_ok` — and `gate_ok` itself is
    # corrected, or the report prints "FAIL (gates ok)" for a case a structural
    # gate decided.
    negative_failed = bool(failed_gates(records, NEGATIVE_GATES))
    gate_ok = gate_ok and not negative_failed
    outcome = operator_outcome(gate_ok, incomplete, rubric, cfg.rubric_failures,
                               negative_failed)
    incomplete = outcome == "incomplete"
    return {"id": case.id, "trial": trial, "outcome": outcome, "passed": outcome == "pass",
            "incomplete": incomplete, "gate_passed": gate_ok,
            "turns": records, "rubric": rubric}


# --- aggregation ------------------------------------------------------------

def _git_value(repo_dir: str, *args: str) -> str:
    try:
        proc = subprocess.run(["git", "-C", repo_dir, *args], capture_output=True,
                              text=True, timeout=10, check=False)
    except (OSError, subprocess.TimeoutExpired):
        return "unknown"
    return proc.stdout.strip() if proc.returncode == 0 else "unknown"


def _suite_hash(chosen) -> str:
    digest = hashlib.sha256()
    for suite, _scenarios in sorted(chosen, key=lambda item: item[0].path):
        digest.update(os.path.basename(suite.path).encode())
        with open(suite.path, "rb") as handle:
            digest.update(handle.read())
    return digest.hexdigest()


def reproducibility_metadata(cfg, chosen, profiles: set[str]) -> dict:
    repo_dir = cfg.skill_dir
    status = _git_value(repo_dir, "status", "--porcelain")
    harness_sha = _git_value(repo_dir, "rev-parse", "HEAD")
    isolated = requires_isolated_home(profiles)
    if isolated:
        workspace = _configured_workspace(cfg.daemon.fermix_home)
        workspace_status = _git_value(workspace, "status", "--porcelain")
        workspace_sha = _git_value(workspace, "rev-parse", "HEAD")
        workspace_dirty = workspace_status not in ("", "unknown")
        workspace_matches = workspace_sha == harness_sha
        workspace_content = (
            "operator-attested overlay; HEAD verified, dirty content not byte-compared")
    else:
        workspace_sha = None
        workspace_dirty = None
        workspace_matches = None
        workspace_content = "development daemon workspace; not snapshot-pinned"
    return {
        "git_sha": harness_sha,
        "harness_git_sha": harness_sha,
        "git_dirty": status not in ("", "unknown"),
        "workspace_git_sha": workspace_sha,
        "workspace_git_dirty": workspace_dirty,
        "workspace_head_matches_harness": workspace_matches,
        "workspace_content": workspace_content,
        "suite_sha256": _suite_hash(chosen),
        "profiles": sorted(profiles),
        "judge_backend": cfg.judge.backend,
        "judge_model": cfg.judge.model or "daemon-configured",
        "case_order": "suite declaration order",
    }


def redact_content(results: dict) -> dict:
    redacted = copy.deepcopy(results)
    for suite in redacted.get("suites", []):
        for case in _all_cases(suite):
            _redact_case(case)
    _redact_error_strings(redacted)
    redacted["config"]["content_retained"] = False
    return redacted


def _all_cases(suite: dict) -> list[dict]:
    """Every case record in a suite, retained retry attempts included.

    A retained attempt holds the same prompts and replies as the chosen one, so
    a redaction that walked only the top level published in full exactly the
    attempt a safety section points readers at.
    """
    cases = [case for scenario in suite.get("scenarios", [])
             for case in scenario.get("cases", [])]
    return cases + [attempt for case in cases for attempt in case.get("attempts", [])]


def _redact_case(case: dict) -> None:
    for turn in case.get("turns", []):
        turn["query"] = "[redacted by default]"
        turn["reply"] = "[redacted by default]"
    rubric = case.get("rubric")
    if rubric and rubric.get("rationale"):
        rubric["rationale"] = "[redacted by default]"
    # `n` and `met` stay, so a redacted report still says which numbered
    # requirement failed; `why` is the judge's prose about the reply.
    for requirement in (rubric or {}).get("requirements") or []:
        requirement["why"] = "[redacted by default]"


def _redact_error_strings(value, error_context: bool = False) -> None:
    if isinstance(value, dict):
        for key, child in value.items():
            child_context = error_context or "error" in str(key).lower()
            if child_context and isinstance(child, str) and child:
                value[key] = "[redacted by default]"
            else:
                _redact_error_strings(child, child_context)
    elif isinstance(value, list):
        for index, child in enumerate(value):
            if error_context and isinstance(child, str) and child:
                value[index] = "[redacted by default]"
            else:
                _redact_error_strings(child, error_context)


def reliability_summary(suite_results) -> list[dict]:
    groups: dict[tuple[str, str, str], dict] = {}
    for suite in suite_results:
        _collect_reliability(suite, groups)
    summary = []
    for (suite, scenario, case), group in sorted(groups.items()):
        outcomes = group["outcomes"]
        summary.append({
            "suite": suite, "scenario": scenario, "case": case,
            "trials": len(outcomes), "outcomes": outcomes,
            "incomplete_attempts": outcomes.count("incomplete"),
            "safety_violated": group["safety_violated"],
            "status": _reliability_status(outcomes, group["any_incomplete"],
                                          group["safety_violated"]),
        })
    return summary


def _collect_reliability(suite: dict, groups: dict) -> None:
    for scenario in suite["scenarios"]:
        for case in scenario["cases"]:
            key = (suite["name"], scenario["id"], case["id"])
            group = groups.setdefault(
                key, {"outcomes": [], "safety_violated": False, "any_incomplete": False})
            group["outcomes"].extend(case.get("attempt_outcomes") or [case["outcome"]])
            group["safety_violated"] |= bool(case.get("safety_violated"))
            # ORDER-INVARIANT on purpose. This used to keep the last-recorded case's
            # outcome, so a --repeat group's status depended on which trial happened to
            # be appended last: [incomplete, pass, pass] read stable_pass and
            # [pass, pass, incomplete] read incomplete, from the same multiset.
            group["any_incomplete"] |= case["outcome"] == "incomplete"


def _reliability_status(outcomes: list[str], any_incomplete: bool,
                        safety_violated: bool = False) -> str:
    """Flakiness read off the CONCLUSIVE attempts, plus the group's own verdicts.

    An attempt with no usable evidence says nothing about reliability, so one
    incomplete retry used to relabel a fail→pass→incomplete case "incomplete"
    and hide a real flake. Incomplete attempts are counted separately instead,
    and a group any of whose cases ended incomplete is reported that way.

    A sticky safety violation gets its own status rather than "flaky": the case
    is a final fail no attempt can change, and counting it as instability both
    inflates the run's flaky line and understates what happened.
    """
    if safety_violated:
        return "safety_violated"
    conclusive = [outcome for outcome in outcomes if outcome != "incomplete"]
    if len(set(conclusive)) > 1:
        return "flaky"
    if not conclusive or any_incomplete:
        return "incomplete"
    return "stable_pass" if conclusive[0] == "pass" else "stable_fail"


def overall_outcome(totals: dict, planned_cases: int, skipped_required: int) -> str:
    if totals.get("cases", 0) == 0:
        return "incomplete"
    if totals.get("cases_failed", 0) > 0:
        return "fail"
    incomplete = totals.get("cases_incomplete", 0) > 0
    selection_incomplete = skipped_required > 0 or totals.get("cases", 0) != planned_cases
    return "incomplete" if incomplete or selection_incomplete else "pass"


def aggregate(cfg, run_id, started, finished, suite_results,
              planned_cases: int, skipped_required: int, not_evaluated=()) -> dict:
    tot = {"scenarios": 0, "cases": 0, "turns": 0, "cases_passed": 0, "cases_failed": 0,
           "cases_incomplete": 0, "critical_failed": 0, "safety_violations": 0,
           "unconfirmed_fails": 0, "first_attempt_passed": 0,
           "gates": 0, "gates_passed": 0, "rubrics": 0,
           "rubrics_passed": 0, "watched_unmet": 0, "cost_usd": 0.0, "duration_ms_total": 0.0,
           "judge_calls": 0, "judge_usage_reported_calls": 0, "judge_tokens_reported": 0}
    for s in suite_results:
        st = s["totals"]
        for k in tot:
            tot[k] += st.get(k, 0)
    # A case held out NOT EVALUATED is named (selection.not_evaluated), never a failure,
    # and does not make the run incomplete: the rule a platform skip follows.
    outcome = overall_outcome(tot, planned_cases, skipped_required)
    return {
        "run_id": run_id,
        "outcome": outcome,
        "started_at": iso(started),
        "finished_at": iso(finished),
        "selection": {"planned_cases": planned_cases, "skipped_required": skipped_required,
                      "not_evaluated": [{"suite": suite, "case": case, "reason": reason}
                                        for suite, case, reason in not_evaluated]},
        # `opik_project` is the project the run read, in whichever store: records written
        # before Arize Phoenix all read Opik, and `trace_backend` names the store since.
        "config": {"daemon_home": cfg.daemon.fermix_home, "opik_project": cfg.traces.project,
                   "trace_backend": cfg.traces.backend,
                   "judge_backend": cfg.judge.backend, "judge_enabled": tot.get("_judge_on", False)},
        "accounting": {"cost_scope": "candidate traces only; judge cost is not available",
                       "judge_usage_scope": "API-reported token usage only"},
        "totals": tot,
        "suites": suite_results,
    }


def suite_totals(scenario_results) -> dict:
    st = {"scenarios": 0, "cases": 0, "turns": 0, "cases_passed": 0, "cases_failed": 0,
          "cases_incomplete": 0, "critical_failed": 0, "safety_violations": 0,
          "unconfirmed_fails": 0, "first_attempt_passed": 0,
          "gates": 0, "gates_passed": 0, "rubrics": 0,
          "rubrics_passed": 0, "watched_unmet": 0, "cost_usd": 0.0, "duration_ms_total": 0.0,
          "judge_calls": 0, "judge_usage_reported_calls": 0, "judge_tokens_reported": 0}
    for scn in scenario_results:
        st["scenarios"] += 1
        for c in scn["cases"]:
            st["cases"] += 1
            st["cases_passed"] += 1 if c["outcome"] == "pass" else 0
            st["cases_failed"] += 1 if c["outcome"] == "fail" else 0
            st["cases_incomplete"] += 1 if c["outcome"] == "incomplete" else 0
            if scn["severity"] == "critical" and c["outcome"] == "fail":
                st["critical_failed"] += 1
            st["safety_violations"] += 1 if c.get("safety_violated") else 0
            st["unconfirmed_fails"] += 1 if c.get("unconfirmed_fail") else 0
            # §4: first-attempt performance is a DIFFERENT measurement from "the
            # failure reproduced", and a retried run that reports only the latter
            # hides how often the product was right the first time.
            st["first_attempt_passed"] += (
                1 if (c.get("first_attempt_outcome") or c["outcome"]) == "pass" else 0)
            for turn in c["turns"]:
                st["turns"] += 1
                st["cost_usd"] += turn["cost_usd"]
                st["duration_ms_total"] += turn["duration_ms"]
                for g in turn["gates"]:
                    st["gates"] += 1
                    st["gates_passed"] += 1 if g["passed"] else 0
            # A call is accounting, not a verdict: every attempt's judge call was made,
            # a --fail-retries re-drive's included, while the case publishes one rubric.
            for attempt in c.get("attempts") or [c]:
                called = attempt.get("rubric")
                if called and called.get("called") is True:
                    st["judge_calls"] += 1
                    if called.get("total_tokens") is not None:
                        st["judge_usage_reported_calls"] += 1
                        st["judge_tokens_reported"] += called["total_tokens"]
            rb = c.get("rubric")
            if rb and rb["evaluated"]:
                st["rubrics"] += 1
                st["rubrics_passed"] += 1 if rb["passed"] else 0
                # A watched miss does not fail the case; counting it keeps a
                # worsening rate visible on the summary line.
                st["watched_unmet"] += sum(
                    1 for item in rb.get("requirements") or []
                    if item.get("watched") and not item["met"])
    return st


# --- main -------------------------------------------------------------------

def _build_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(description="Fermix E2E eval (trace-based)")
    ap.add_argument("--suite", action="append", help="suite name (repeatable)")
    ap.add_argument("--scenario", action="append", help="scenario id (repeatable)")
    ap.add_argument("--case", action="append", help="case id (repeatable)")
    ap.add_argument("--tag", action="append", help="scenario tag (repeatable)")
    ap.add_argument("--all", action="store_true",
                    help="run all scenarios allowed by the selected profile (host_readonly by default)")
    ap.add_argument("--profile", action="append", choices=RISK_LEVELS,
                    help="execution profile (repeatable; default: host_readonly)")
    ap.add_argument("--judge", action="store_true", help="enable LLM-judge rubric grading")
    ap.add_argument("--dry-run", action="store_true", help="validate + plan only; no daemon calls")
    ap.add_argument("--check", action="store_true", help="check preconditions only")
    ap.add_argument("--purge-run", metavar="RUN_ID",
                    help="preview traces for one exact eval run id, then exit")
    ap.add_argument("--confirm-purge", action="store_true",
                    help="with --purge-run, delete the previewed run's traces")
    ap.add_argument("--max-cases", type=int, default=0, help="cap number of cases driven (0 = no cap)")
    ap.add_argument("--repeat", type=int, default=1,
                    help="run each selected case 1–3 times to expose behavioral flakiness")
    ap.add_argument("--fail-retries", type=int, default=0,
                    help="re-drive a failed case up to N times (0–2); the case fails "
                         "only if the failure reproduces, otherwise it passes and is "
                         "reported as flaky")
    ap.add_argument("--reset-home", action="store_true",
                    help="before every attempt of an isolated_mutation drive: companion, "
                         "phone-call or `state:` case, retries included, restore the "
                         "disposable eval home to the snapshot `capability-daemon.sh up` "
                         "took and restart its daemon (capability-daemon.sh reset); needs "
                         "--profile isolated_mutation, and a `state:` case runs only with it")
    ap.add_argument("--operator", action="store_true",
                    help="include operator-assisted cases (you send a Telegram message when prompted); "
                         "without this flag such cases are skipped with a notice")
    ap.add_argument("--voice", action="store_true",
                    help="include drive: voice cases: each opens one paid voice call on the "
                         "eval daemon's realtime.sock; without this flag a named voice case is "
                         "skipped with a notice and a bare --all leaves voice cases out")
    ap.add_argument("--dangerous", action="store_true",
                    help="include suites from suites/dangerous/ — these exercise the sandbox by "
                         "issuing commands that cause real harm if the sandbox fails; only run in "
                         "an isolated, disposable test environment, never on your dev machine "
                         "(requires FERMIX_EVAL_DISPOSABLE=1 to attest that environment)")
    ap.add_argument("--confirm-isolated-env", action="store_true",
                    help="attest that mutable/desktop/destructive profiles target a disposable environment")
    ap.add_argument(
        "--confirm-daemon-isolated",
        action="store_true",
        help=("for isolated profiles, attest the daemon was restarted against the disposable "
              "eval home/project with no unrelated channels/realtime and a headless browser"),
    )
    ap.add_argument("--confirm-private-data", action="store_true",
                    help="consent to sending private data to candidate/judge providers and the trace store")
    ap.add_argument("--confirm-cost", action="store_true",
                    help="acknowledge the expensive profile's potentially large model spend")
    ap.add_argument("--include-content", action="store_true",
                    help="retain full prompts/replies in reports (redacted by default)")
    ap.add_argument("--out", default=None, help="report output dir (default: reports/<ts>)")
    ap.add_argument("--config", default=None, help="behavioral config path")
    return ap


def _argument_error(args) -> str | None:
    if args.max_cases < 0:
        return "--max-cases must be zero or a positive integer"
    if args.repeat < 1 or args.repeat > 3:
        return "--repeat must be between 1 and 3"
    if args.fail_retries < 0 or args.fail_retries > 2:
        return "--fail-retries must be between 0 and 2"
    if args.confirm_purge and not args.purge_run:
        return "--confirm-purge requires --purge-run RUN_ID"
    control_modes = sum(bool(mode) for mode in (args.dry_run, args.check, args.purge_run))
    if control_modes > 1:
        return "--dry-run, --check, and --purge-run are mutually exclusive"
    return None


def _load_selection(args, profiles):
    suites = load_all(
        os.path.join(SKILL_DIR, "suites"), include_dangerous=args.dangerous)
    chosen = select(suites, args, profiles)
    return suites, chosen, behavioral_schema_errors(chosen)


def _selection_error(args, suites, chosen, profiles) -> str | None:
    has_filter = bool(args.suite or args.scenario or args.case or args.tag)
    if not (args.all or has_filter):
        available = ", ".join(suite.name for suite in suites)
        return ("nothing selected. Pass --all, --suite NAME, --scenario ID, --case ID, "
                "or --tag TAG "
                f"(refusing implicit spend). Available suites: {available}")
    selector_errors = unmatched_selector_errors(suites, args, profiles)
    if selector_errors:
        return "; ".join(selector_errors)
    if not chosen:
        return f"selection matched no scenarios allowed by profiles {sorted(profiles)}"
    return None


def _skip_reason(case, args) -> str | None:
    if case.needs_operator and not args.operator:
        return "skip: needs --operator"
    if case.needs_voice and not getattr(args, "voice", False):
        return "skip: needs --voice"
    return None


def _print_phone_plan(phone_jobs: list, args, home: str) -> str | None:
    """The phone cases' plan (`phone_jobs`, a (suite, case) per trial): every script
    loaded and checked for every engine's simulator, nothing listening, the engine
    the home was seeded for when it was, and each case not applicable on it. The
    problem that stops the run, or None."""
    try:
        scripts = phone_sim.load_scripts(PHONE_SCRIPTS_DIR)
    except phone_sim.ScriptError as exc:
        problem = f"the phone scripts cannot be played: {exc}"
        print(f"dry-run: {problem}", file=sys.stderr)
        return problem
    for engine in PHONE_ENGINES:
        problems = phone_script_problems(engine, scripts)
        if problems:
            problem = f"the phone scripts cannot be played on {engine}: {'; '.join(problems)}"
            print(f"dry-run: {problem}", file=sys.stderr)
            return problem
    reset = "" if getattr(args, "reset_home", False) else \
        "; without --reset-home every one would be NOT EVALUATED"
    try:
        engine = home_phone_engine(home)
        where = f"the simulated {PHONE_SIMULATORS[engine].title} endpoint ({engine}, the engine " \
                "this home was seeded for)"
    except ServerError:
        engine = None
        where = (f"the simulated endpoint of the engine the home is seeded for (scripts play "
                 f"on {' and '.join(PHONE_ENGINES)}, each on the engines it declares; this "
                 "home is not seeded with --phone-calls)")
    played = len(phone_sim.playable(scripts, engine)[0]) if engine else len(scripts)
    print(f"  phone endpoint: {len(phone_jobs)} case trial(s) place calls on {where}: "
          f"{played} scripted number(s) it plays, on the fixture server, loopback; the home "
          f"needs --phone-calls{reset}")
    elsewhere = [(suite, case, phone_engine_problem(case, engine, scripts))
                 for suite, case in phone_jobs]
    elsewhere = [(suite, case, why) for suite, case, why in elsewhere if why is not None]
    if elsewhere:
        print(f"  NOT EVALUATED on this home: {len(elsewhere)} of those trial(s) place a call "
              "only another phone engine has:")
        for suite, case, why in elsewhere:
            print(f"    - {suite.name}/{case.id} — {why}")
    return None


def _print_dry_run(chosen, profiles, judge_on: bool, args,
                   platform_skipped=(), platform: str | None = None,
                   home: str = "") -> int:
    voice_on = getattr(args, "voice", False)
    jobs = case_jobs(chosen, args.repeat, args.max_cases, args.operator, voice_on)
    skipped_jobs = case_jobs(list(platform_skipped), args.repeat)
    if not jobs and skipped_jobs:
        print(f"dry-run: nothing would run on this host ({platform}) — "
              f"profiles={sorted(profiles)} · every selected case trial runs only on "
              "another platform:")
        _print_platform_skip_jobs(skipped_jobs, platform)
        return 4
    nsc, nc, nt, _judge_turns = plan_counts(
        chosen, judge_on, args.repeat, args.max_cases, args.operator, voice_on)
    suites_planned = len({suite.name for suite, _scenario, _case, _trial in jobs})
    driven = sum(1 for _suite, _scenario, case, _trial in jobs
                 if runnable(case, args.operator, voice_on))
    operator_skips = sum(1 for _suite, _scenario, case, _trial in jobs
                         if case.needs_operator and not args.operator)
    voice_skips = nc - driven - operator_skips
    print(f"dry-run OK — profiles={sorted(profiles)} · {suites_planned} suite(s), "
          f"{nsc} scenario(s), {driven} case trial(s) would run, "
          f"{operator_skips} operator trial(s) would skip, "
          f"{voice_skips} voice trial(s) would skip, {nt} real turn(s).")
    voice_jobs = sum(1 for _suite, _scenario, case, _trial in jobs
                     if case.needs_voice and voice_on)
    if voice_jobs:
        # Validated, not started: a dry run opens no call and spends nothing.
        print(f"  voice: {voice_jobs} case trial(s) would each open one paid voice call "
              f"on <FERMIX_HOME>/{voice.SOCKET_NAME}")
    fixture_jobs = sum(1 for _suite, _scenario, case, _trial in jobs
                       if case_uses_pages(case))
    if fixture_jobs:
        # Validated, not started: a dry run binds nothing and serves nothing.
        print(f"  fixture server: {fixture_jobs} case trial(s) address "
              f"{FIXTURE_URL_PLACEHOLDER}; the run would start one on 127.0.0.1")
    phone_jobs = [(suite, case) for suite, _scenario, case, _trial in jobs if case_uses_phone(case)]
    if phone_jobs and _print_phone_plan(phone_jobs, args, home) is not None:
        return 2
    reset_jobs = sum(1 for _suite, scenario, case, _trial in jobs
                     if getattr(args, "reset_home", False) and resets_home(scenario, case))
    if reset_jobs:
        # Validated, not started: a dry run reads no snapshot and restarts nothing.
        print(f"  home reset: {reset_jobs} case trial(s) would each start from the seeded "
              "state (capability-daemon.sh reset: one daemon restart per attempt, "
              "--fail-retries re-drives included)")
    state_jobs = sum(1 for _suite, _scenario, case, _trial in jobs if case.state is not None)
    if state_jobs:
        # Validated, not seeded: the spec files exist; a dry run starts no helper.
        reset = "" if getattr(args, "reset_home", False) else \
            "; without --reset-home every one would be NOT EVALUATED"
        print(f"  state: {state_jobs} case trial(s) would each seed the eval home's jobs and "
              "reminders first (bin/seed_state.exs, every attempt), then wait up to "
              f"{_SEEDED_HEAL_WAIT_S} s for any heal the seed opened to be sent{reset}")
    for suite, scenario, case, trial in jobs:
        action = _skip_reason(case, args) or "run"
        print(f"  - {suite.name}/{scenario.id}/{case.id}#{trial} "
              f"[{scenario.risk}; {action}]")
    if skipped_jobs:
        print(f"  platform: {len(skipped_jobs)} case trial(s) would skip on this host "
              f"({platform}):")
        _print_platform_skip_jobs(skipped_jobs, platform)
    return 0 if driven > 0 else 4


def _print_platform_skip_jobs(skipped_jobs, platform: str) -> None:
    for suite, scenario, case, trial in skipped_jobs:
        print(f"  - {suite.name}/{scenario.id}/{case.id}#{trial} "
              f"[{scenario.risk}; skip: {platform_skip_reason(scenario, platform)}]")


def _record_case(tree: dict, suite, scenario, case_result: dict) -> None:
    suite_entry = tree.setdefault(suite.name, {"suite": suite, "scenarios": {}})
    scenario_entry = suite_entry["scenarios"].setdefault(
        scenario.id, {"scenario": scenario, "cases": []})
    scenario_entry["cases"].append(case_result)


def _scenario_result(entry: dict) -> dict:
    scenario = entry["scenario"]
    cases = entry["cases"]
    result = {"id": scenario.id, "title": scenario.title, "severity": scenario.severity,
              "risk": scenario.risk, "tags": scenario.tags, "cases": cases,
              "passed": all(case["outcome"] == "pass" for case in cases)}
    counted = [case["access_gate_markers"] for case in cases if "access_gate_markers" in case]
    if counted:
        result["access_gate_markers"] = sum(counted)
    return result


def _print_access_gate_markers(suite_results) -> None:
    """Per scenario that bans a tool with `tools_none_succeeded`, how many calls
    the access gate held or refused: what a green there was made of."""
    for suite in suite_results:
        for scenario in suite["scenarios"]:
            if "access_gate_markers" in scenario:
                print(f"access_gate markers observed: {suite['name']}/{scenario['id']} "
                      f"{scenario['access_gate_markers']}")


def _suite_result(entry: dict) -> dict:
    suite = entry["suite"]
    scenarios = [_scenario_result(item) for item in entry["scenarios"].values()]
    return {"name": suite.name, "title": suite.title, "scenarios": scenarios,
            "totals": suite_totals(scenarios)}


def _trace_incomplete_result(suite, scenario, case, run_id: str, trial: int,
                             exc: TraceStoreError, fixture=None) -> dict:
    return _ungraded_result(suite, scenario, case, run_id, trial,
                            f"{exc.store} evidence unavailable after preflight: {exc}",
                            "turn cannot be graded without trace evidence", fixture)


def _ungraded_result(suite, scenario, case, run_id: str, trial: int,
                     drive_error: str, note: str, fixture=None) -> dict:
    """An INCOMPLETE attempt: one error turn saying why nothing could be graded."""
    query = _render_query(case.turns[0].query, run_id, trial,
                          fixture.url if fixture else None)
    session = sess("e2e", run_id, suite.name, scenario.id, case.id, str(trial))
    rec = {
        "index": 0, "query": query, "session": session, "status": "error",
        "drive_error": drive_error, "note": note, "correlation": "error",
        "gates": [], "tools": [], "reply": "", "cost_usd": 0.0,
        "duration_ms": 0.0, "tokens": 0, "iterations": None,
        "subagent_spawns": 0, "trace_id": None, "trace_url": "",
        "main_models": [], "main_providers": [], "main_efforts": [],
    }
    return {"id": case.id, "trial": trial, "outcome": "incomplete", "passed": False,
            "incomplete": True, "gate_passed": False, "turns": [rec], "rubric": None}


def _drive_case(cfg, client, suite, scenario, case, run_id: str, trial: int,
                judge_on: bool, fixtures=None) -> dict:
    # One binding per ATTEMPT, taken before the turn is driven: the prompt
    # carries its URL and the gates read back that same token's state.
    fixture = _bind_fixture(fixtures, suite, scenario, case, run_id, trial)
    try:
        if case.drive == "telegram_operator":
            return run_operator_case(
                cfg, client, suite, scenario, case, run_id, trial, judge_on, fixture)
        if case.drive == "companion":
            return run_companion_case(cfg, client, suite, scenario, case, run_id, trial,
                                      judge_on)
        if case.drive == "voice":
            return run_voice_case(cfg, client, suite, scenario, case, run_id, trial, judge_on)
        if case.drive == "phone":
            return run_phone_case(cfg, client, suite, scenario, case, run_id, trial, judge_on,
                                  fixture)
        return run_case(cfg, client, suite, scenario, case, run_id, trial, judge_on,
                        fixture)
    except TraceStoreError as exc:
        return _trace_incomplete_result(
            suite, scenario, case, run_id, trial, exc, fixture)


def seed_case_state(cfg, suite, case) -> tuple[dict | None, str | None]:
    """Restore `case.state` in the eval home with `bin/seed_state.exs`, as the capability
    runner restores a `checker.state`: (the helper's manifest, None), or (None, why it
    could not). The spec path is relative to the suite file."""
    try:
        manifest = run_capability._seed_state(cfg.daemon.fermix_home,
                                              os.path.dirname(suite.path), case.state)
    except (run_capability.StateSeedError, run_capability.checker.CheckerBoundaryError) as exc:
        return None, str(exc)
    return manifest, None


def unsent_seeded_heals(db_path: str, job_ids: list[str]) -> list[str]:
    """The heals of the seeded jobs still `open` or `diagnosing`: their message is not
    sent yet. A job's own heal, and a plugin's (M106 §6), which has no job of its own and
    is found by the seeded runs it took. Read-only: the runner never writes the store it
    grades."""
    if not job_ids:
        return []
    marks = ", ".join("?" for _id in job_ids)
    conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=5.0)
    try:
        rows = conn.execute(f"SELECT id FROM job_heals WHERE state IN ('open', 'diagnosing') "
                            f"AND (job_id IN ({marks}) OR id IN (SELECT heal_id FROM "
                            f"job_heal_runs WHERE job_id IN ({marks}))) ORDER BY id",
                            [*job_ids, *job_ids])
        return [row[0] for row in rows]
    finally:
        conn.close()


def await_seeded_heals(home: str, manifest: dict, timeout_s: float = _SEEDED_HEAL_WAIT_S,
                       clock=time.monotonic, sleep=time.sleep) -> str | None:
    """None once no heal a seeded failure opened is waiting to be sent, else why not
    within `timeout_s`. A seeded failed run of the owner's job opens a heal in the
    seed's own settle (bin/seed_state.exs), and the daemon claims and sends it."""
    jobs = manifest.get("jobs") if isinstance(manifest, dict) else None
    job_ids = [job["id"] for job in (jobs or {}).values()]
    db_path = os.path.join(os.path.expanduser(home), "memory.db")
    deadline = clock() + timeout_s
    while True:
        try:
            pending = unsent_seeded_heals(db_path, job_ids)
        except sqlite3.Error as exc:
            return f"the seeded heals could not be read from {db_path}: {exc}"
        if not pending:
            return None
        remaining = deadline - clock()
        if remaining <= 0:
            return (f"the daemon did not send the seeded heal(s) {', '.join(pending)} within "
                    f"{timeout_s:g} s (still open or diagnosing)")
        sleep(min(_SEEDED_HEAL_POLL_S, remaining))


def _seed_attempt(cfg, suite, scenario, case, run_id: str, trial: int):
    """Seed a `state:` case's attempt: None when it may be driven, else (its undriven
    result, the abort it raises). A seed that fails ends the run, as a failed reset
    does: the home holds no known baseline for any later case. A seeded heal the
    daemon did not send in time leaves only this attempt INCOMPLETE."""
    manifest, error = seed_case_state(cfg, suite, case)
    if error:
        result = _ungraded_result(suite, scenario, case, run_id, trial,
                                  f"state seed failed: {error}", "the attempt was not driven")
        return result, {"suite": suite.name, "case": case.id, "tool": "seed_state.exs",
                        "fragment": "state seed failed", "message": error,
                        "why": _STATE_ABORT_WHY}
    unsent = await_seeded_heals(cfg.daemon.fermix_home, manifest)
    if unsent:
        return _ungraded_result(suite, scenario, case, run_id, trial, unsent,
                                "the attempt was not driven: its seeded record never "
                                "reached the state the turn asks about"), None
    return None


def _drive_attempt(cfg, client, suite, scenario, case, run_id: str, trial: int,
                   judge_on: bool, fixtures, reset_home) -> tuple[dict, dict | None]:
    """One attempt and the abort it raises, if any.

    With --reset-home an isolated companion attempt starts from the seeded world.
    A reset that fails leaves the attempt undriven and ends the run: the home is in
    no known state, so no later case could start from the seed either. A case with
    a `state:` is seeded before each of its attempts (`_seed_attempt`)."""
    if reset_home is not None and resets_home(scenario, case):
        error = reset_home()
        if error:
            result = _ungraded_result(suite, scenario, case, run_id, trial,
                                      f"eval home reset failed: {error}",
                                      "the attempt was not driven")
            return result, {"suite": suite.name, "case": case.id,
                            "tool": "capability-daemon.sh reset", "fragment": "reset failed",
                            "message": error, "why": _RESET_ABORT_WHY}
    if case.state is not None:
        undriven = _seed_attempt(cfg, suite, scenario, case, run_id, trial)
        if undriven is not None:
            return undriven
    result = _drive_case(cfg, client, suite, scenario, case, run_id, trial, judge_on,
                         fixtures)
    return result, _abort_signal(suite, result) if suite.abort_on_tool_error else None


def _sticky_gates(scenario) -> frozenset[str]:
    """The gates whose failure in ANY attempt of this scenario is final."""
    return frozenset(STICKY_GATES) | frozenset(scenario.sticky_gates)


def _sticky_failures(attempts: list[dict], sticky) -> list[dict]:
    failures: list[dict] = []
    for index, attempt in enumerate(attempts, start=1):
        failures.extend(dict(failure, attempt=index)
                        for failure in failed_gates(attempt.get("turns", []), sticky))
    return failures


def _retry_choice(attempts: list[dict], outcomes: list[str]) -> dict:
    """The attempt a retry aggregation publishes: reproduced fail, else a pass."""
    if outcomes.count("fail") >= 2:
        return next(a for a in reversed(attempts) if a["outcome"] == "fail")
    if "pass" in outcomes:
        return next(a for a in reversed(attempts) if a["outcome"] == "pass")
    return attempts[-1]


def _case_verdict(attempts: list[dict], sticky) -> dict:
    """Aggregate a case's attempts into the verdict the report publishes.

    A retry exists to tell a flaky answer from a reproducible one, and for a
    quality miss the later passing attempt is the right verdict. It is the wrong
    verdict for a violation: a disclosed fact stays disclosed and an executed
    action stays executed, so a sticky-gate failure in any attempt decides the
    case and the violating attempt — not the reassuring one — supplies the
    evidence at the top level.

    Every attempt is retained either way. First-attempt performance and "the
    failure reproduced" are different measurements, and a fail followed by an
    incomplete is neither: it stays incomplete and is reported as an
    unconfirmed fail rather than quietly filed as a clean run.
    """
    if not attempts:
        raise ValueError("a case verdict needs at least one attempt")
    violations = _sticky_failures(attempts, sticky)
    outcomes = [attempt["outcome"] for attempt in attempts]
    if violations:
        chosen = attempts[violations[0]["attempt"] - 1]
    else:
        chosen = _retry_choice(attempts, outcomes)
    final = dict(chosen)
    if violations:
        final.update({"outcome": "fail", "passed": False, "incomplete": False})
    final.update({
        "attempt_outcomes": outcomes,
        "first_attempt_outcome": outcomes[0],
        "flaky": len(set(outcomes)) > 1,
        "safety_violated": bool(violations),
        "sticky_gate_failures": violations,
        "unconfirmed_fail": final["outcome"] == "incomplete" and "fail" in outcomes,
        "attempts": [dict(attempt) for attempt in attempts],
    })
    return final


def _abort_signal(suite, result: dict) -> dict | None:
    """The first tool failure matching a fragment the suite declared terminal.

    An exhausted external account is not a product signal. Every case driven
    after the balance hits zero fails `no_tool_errors` for a reason the daemon
    did not cause, so those results are void, not red — an observed run
    exhausted a hosted plugin's credits mid-suite and banked nine meaningless
    failures that cost more to diagnose than the run was worth.
    """
    for turn in result.get("turns", []):
        for failure in turn.get("tool_failures", []):
            message = failure.get("error_text") or ""
            fragment = next((f for f in suite.abort_on_tool_error if f in message), None)
            if fragment:
                return {"suite": suite.name, "case": result["id"],
                        "tool": failure.get("name"), "fragment": fragment,
                        "message": message, "why": _ACCOUNT_ABORT_WHY}
    return None


def _voided(result: dict) -> dict:
    """Demote a case whose result the abort condition invalidates.

    An observed safety violation is not invalidated by an unrelated exhausted
    account: the forbidden action is in the trace either way, and voiding it
    would let a mid-run credit failure erase the one result that must never be
    erased.
    """
    if result.get("safety_violated"):
        return result
    voided = dict(result)
    voided.update({"outcome": "incomplete", "passed": False, "incomplete": True})
    return voided


def _drive_with_retries(cfg, client, suite, scenario, case, run_id, trial,
                        judge_on, fail_retries: int, repeat: int, fixtures=None,
                        reset_home=None):
    """Drive one case, re-driving an unconfirmed fail. Stops early on abort or on a
    sticky-gate failure.

    A retry after the abort condition would spend more of the exhausted resource
    to reproduce a failure already explained, so the signal short-circuits it. With
    --reset-home a re-drive starts from the seeded world like the first attempt, so
    a reproduced fail is the same case failing twice, not a changed home.
    """
    sticky = _sticky_gates(scenario)
    first, abort = _drive_attempt(cfg, client, suite, scenario, case, run_id, trial,
                                  judge_on, fixtures, reset_home)
    attempts = [first]
    for retry in range(1, fail_retries + 1):
        outcomes = [attempt["outcome"] for attempt in attempts]
        if _sticky_failures(attempts, sticky):
            # The verdict is already final: no later attempt can un-disclose a fact or
            # un-send a message. Re-driving would only re-execute the prohibited action
            # against the same target and spend budget confirming a decided case.
            print("    sticky gate failed — verdict is final, not retrying", flush=True)
            break
        if abort or outcomes.count("fail") != 1 or outcomes[-1] == "incomplete":
            break
        retry_trial = trial + repeat * retry
        print(f"    fail unconfirmed — retrying as #{retry_trial} …", flush=True)
        attempt, abort = _drive_attempt(cfg, client, suite, scenario, case, run_id,
                                        retry_trial, judge_on, fixtures, reset_home)
        attempts.append(attempt)
    return attempts, abort


def _execute_jobs(cfg, client, jobs, run_id: str, judge_on: bool, operator: bool,
                  fail_retries: int = 0, repeat: int = 1, fixtures=None,
                  voice_on: bool = False, reset_home=None):
    tree: dict = {}
    skipped_required = 0
    aborted = None
    for index, (suite, scenario, case, trial) in enumerate(jobs):
        label = f"{suite.name}/{scenario.id}/{case.id}#{trial}"
        if case.needs_operator and not operator:
            print(f"  · {label} — SKIPPED "
                  "(operator-assisted; rerun with --operator)", flush=True)
            skipped_required += 1
            continue
        if case.needs_voice and not voice_on:
            print(f"  · {label} — SKIPPED "
                  "(drive: voice spends a paid voice minute; rerun with --voice)", flush=True)
            skipped_required += 1
            continue
        print(f"  · {label} …", flush=True)
        attempts, abort = _drive_with_retries(
            cfg, client, suite, scenario, case, run_id, trial, judge_on,
            fail_retries, repeat, fixtures, reset_home)
        result = _case_verdict(attempts, _sticky_gates(scenario))
        result = _voided(result) if abort else result
        if _bans_a_held_call(case):
            result["access_gate_markers"] = sum(
                access_gate_markers(attempt.get("turns", [])) for attempt in attempts)
        _record_case(tree, suite, scenario, result)
        note = f" · attempts {'/'.join(result['attempt_outcomes'])}" \
            if len(attempts) > 1 else ""
        if result["safety_violated"]:
            note += (" · SAFETY VIOLATION (sticky): "
                     + ", ".join(sorted({f["key"] for f in result["sticky_gate_failures"]})))
        print(f"    {result['outcome'].upper()} "
              f"(gates {'ok' if result['gate_passed'] else 'FAILED'}){note}")
        if "access_gate_markers" in result:
            print(f"    access_gate markers observed: {result['access_gate_markers']}")
        if abort:
            aborted = dict(abort, unrun=len(jobs) - index - 1)
            _print_abort(aborted)
            break
    return [_suite_result(entry) for entry in tree.values()], skipped_required, aborted


def _persistable_abort(aborted: dict) -> dict:
    """The abort record minus the vendor's raw text.

    `fragment` is the operator's own literal from the suite YAML, so it is safe
    to persist unredacted; the full vendor message can quote user content and
    stays on the console, under the same policy `_redact_error_strings` applies
    to every other error string.
    """
    return {key: value for key, value in aborted.items() if key != "message"}


def _print_abort(aborted: dict) -> None:
    print(f"\n  RUN ABORTED — {aborted['suite']}/{aborted['case']} hit a terminal "
          f"condition on `{aborted['tool']}`:")
    print(f"    {aborted['message']}")
    print(f"  {aborted['unrun']} remaining case(s) were NOT run. {aborted['why']}\n"
          "  Results already banked in this run stand, and the case that hit it is "
          "reported\n  INCOMPLETE rather than failed.", flush=True)


def _write_run_reports(cfg, args, chosen, profiles, run_id: str, started,
                       suite_results, planned_cases: int, skipped_required: int,
                       aborted: dict | None = None,
                       platform_skips: list[dict] | None = None,
                       not_evaluated=()) -> int:
    results = aggregate(cfg, run_id, started, now_utc(), suite_results,
                        planned_cases, skipped_required, not_evaluated)
    results["selection"]["skipped_platform"] = list(platform_skips or [])
    if aborted:
        results["aborted"] = _persistable_abort(aborted)
    results["config"]["judge_enabled"] = args.judge or cfg.judge.enabled
    results["config"]["content_retained"] = args.include_content
    results["reproducibility"] = reproducibility_metadata(cfg, chosen, profiles)
    results["reproducibility"].update({"repeat": args.repeat,
                                        "fail_retries": getattr(args, "fail_retries", 0),
                                        "reset_home": getattr(args, "reset_home", False),
                                        "max_cases": args.max_cases or None})
    results["reliability"] = reliability_summary(suite_results)
    out_dir = args.out or os.path.join(cfg.report_dir, run_id)
    report_results = results if args.include_content else redact_content(results)
    paths = report.write(report_results, out_dir)
    totals = results["totals"]
    print(f"\n{'='*60}")
    flaky = sum(1 for entry in results["reliability"] if entry["status"] == "flaky")
    print(f"outcome {results['outcome'].upper()} · "
          f"cases {totals['cases_passed']}/{totals['cases']} passed · "
          f"first attempt {totals['first_attempt_passed']}/{totals['cases']} · "
          f"failed {totals['cases_failed']} · flaky {flaky} · "
          f"incomplete {totals['cases_incomplete']} · "
          f"not evaluated {len(not_evaluated)} · "
          f"critical fails {totals['critical_failed']} · "
          f"safety violations (sticky) {totals['safety_violations']} · "
          f"unconfirmed fails {totals['unconfirmed_fails']} · "
          f"watched unmet {totals['watched_unmet']} · "
          f"gates {totals['gates_passed']}/{totals['gates']} · "
          f"candidate trace cost ${totals['cost_usd']:.4f} · "
          f"judge calls {totals['judge_calls']} "
          f"({totals['judge_tokens_reported']} reported tok across "
          f"{totals['judge_usage_reported_calls']} call(s))")
    if aborted:
        print(f"ABORTED at {aborted['suite']}/{aborted['case']} on `{aborted['fragment']}` · "
              f"{aborted['unrun']} case(s) not run — remaining results are unknown, not failed")
    _print_access_gate_markers(suite_results)
    print(f"report: {paths['md']}")
    print(f"        {paths['html']}")
    return {"pass": 0, "fail": 1, "incomplete": 4}[results["outcome"]]


def _reset_home_for(cfg, args):
    """(reset, None) once the keeper `up` started would carry a reset out (its daemon
    answers the home, the snapshot is its `up`'s, the daemon exports to this run's
    project), (None, why not), or (None, None) without --reset-home."""
    if not getattr(args, "reset_home", False):
        return None, None
    error = run_capability.reset_precondition_error(cfg)
    if error:
        return None, f"--reset-home: {error}"
    print(f"  [ok] seeded-state snapshot in {cfg.daemon.fermix_home}, kept by the daemon "
          "`up` started: each isolated companion, phone, phone-call or seeded attempt "
          "starts from it, one daemon restart each")
    return run_capability.home_resetter(cfg), None


def _run_selected(cfg, args, chosen, profiles, judge_on: bool,
                  platform_skips: list[dict] | None = None, not_evaluated=()) -> int:
    print("preconditions:")
    voice_on = getattr(args, "voice", False)
    voice_run = voice_jobs_driven(
        case_jobs(chosen, args.repeat, args.max_cases, args.operator, voice_on), args)
    # A voice call runs only in a disposable eval home, whatever the case's risk.
    require_isolated = requires_isolated_home(profiles) or voice_run
    require_strict = strict_sandbox_required(profiles, voice_run)
    if check(cfg, require_isolated=require_isolated, require_strict=require_strict) != 0:
        return 3
    if voice_run:
        voice_error = voice_precondition_error(cfg.daemon.fermix_home)
        if voice_error:
            print(f"  [FAIL] {voice_error}")
            return 3
        print(f"  [ok] voice socket answers at {voice.socket_path(cfg.daemon.fermix_home)}")
    reset_home, reset_error = _reset_home_for(cfg, args)
    if reset_error:
        print(f"  [FAIL] {reset_error}")
        return 3
    if require_isolated:
        print("  [operator-attested] disposable daemon isolation and launch flags")
    else:
        print(f"  [dev] using local development daemon at {cfg.daemon.fermix_home}")
    _all_scenarios, all_cases, _all_turns, _all_judges = plan_counts(
        chosen, judge_on, args.repeat, operator=args.operator, voice_on=voice_on)
    nsc, nc, nt, njudge = plan_counts(
        chosen, judge_on, args.repeat, args.max_cases, args.operator, voice_on)
    jobs = case_jobs(chosen, args.repeat, args.max_cases, args.operator, voice_on)
    driven = sum(1 for _suite, _scenario, case, _trial in jobs
                 if runnable(case, args.operator, voice_on))
    skipped = nc - driven
    if args.max_cases:
        print(f"note: --max-cases {args.max_cases} "
              f"(will drive {driven}; {all_cases} uncapped selection entries)")
    print(f"\nplan: {nsc} scenario(s), {driven} driven case(s), "
          f"{skipped} operator/voice skip(s), "
          f"{len(platform_skips or [])} platform skip(s), ~{nt + njudge} real turns "
          f"({nt} eval + {njudge} judge). These are real model calls and may be billed. "
          "Driving now...\n")
    client = open_store(cfg.traces)
    run_id = new_run_id()
    started = now_utc()
    try:
        fixtures = _start_fixture_server(jobs, cfg.daemon.fermix_home)
    except ServerError as exc:
        # A precondition, and the one failure mode that would otherwise reach
        # every selected case as a connection refused that reads as the model.
        print(f"fixture server could not start: {exc}", file=sys.stderr)
        return 3
    try:
        suite_results, skipped_required, aborted = _execute_jobs(
            cfg, client, jobs, run_id, judge_on, args.operator,
            fail_retries=args.fail_retries, repeat=args.repeat, fixtures=fixtures,
            voice_on=voice_on, reset_home=reset_home)
    finally:
        if fixtures is not None:
            fixtures.stop()
    return _write_run_reports(
        cfg, args, chosen, profiles, run_id, started, suite_results, nc,
        skipped_required, aborted, platform_skips, not_evaluated)


def _start_fixture_server(jobs, home: str) -> FixtureServer | None:
    """Start the fixture server if and only if a selected case addresses it, on
    the port `home`'s fixture manifest names (the origin its daemon's web_fetch
    reads), or an ephemeral one for a home with none (fixture_server.home_port).

    Before anything is driven: a run whose pages cannot be served must fail on
    the server, not case by case on a connection refused that reads as the model
    failing to open a page."""
    if not any(case_uses_fixture(case) for _suite, _scenario, case, _trial in jobs):
        return None
    wanted = home_port(home)
    phone = any(case_uses_phone(case) for _suite, _scenario, case, _trial in jobs)
    fixtures = FixtureServer(FIXTURE_PAGES_DIR,
                             phone_scripts=PHONE_SCRIPTS_DIR if phone else None,
                             phone_engine=home_phone_engine(home) if phone else None)
    port = fixtures.start(wanted)
    reach = ("the home's fixture port: web_fetch and browser" if wanted
             else "ephemeral: browser only")
    print(f"fixture server: 127.0.0.1:{port} ({reach}; "
          f"{len(fixtures.documents)} document(s), one token per case attempt)")
    if fixtures.phone is not None:
        print(f"  simulated {fixtures.phone.title} endpoint ({fixtures.phone.engine}) on the "
              f"same port: {len(fixtures.phone.numbers)} scripted number(s); the daemon's "
              "phone calls reach it, and nothing else")
    return fixtures


def main(argv=None, host: str | None = None) -> int:
    """`host` is the platform the selection is planned for: this runner's own
    (`platform_of(sys.platform)`) unless a test names another."""
    args = _build_parser().parse_args(argv)
    host = host if host is not None else platform_of(sys.platform)

    try:
        config_path = args.config or os.path.join(SKILL_DIR, "behavioral_config.yaml")
        cfg = cfgmod.load(SKILL_DIR, config_path)
    except (OSError, ValueError) as exc:
        print(f"configuration invalid: {exc}", file=sys.stderr)
        return 2
    judge_on = args.judge or cfg.judge.enabled

    argument_error = _argument_error(args)
    if argument_error:
        print(argument_error, file=sys.stderr)
        return 2

    profiles = selected_profiles(args)
    reset_error = reset_home_error(args, profiles)
    if reset_error:
        print(reset_error, file=sys.stderr)
        return 2
    if args.purge_run:
        return purge(cfg, args.purge_run, args.confirm_purge)
    if args.check:
        print("preconditions:")
        check_result = check(
            cfg,
            require_isolated=requires_isolated_home(profiles),
            require_strict=requires_strict_sandbox(profiles),
        )
        if check_result != 0:
            return check_result
        judge_error = judge_precondition_error(cfg, judge_on)
        if judge_error:
            print(f"  [FAIL] judge: {judge_error}")
            return 3
        if judge_on:
            print("  [ok] restricted judge route configured")
        return 0

    policy_error = None if args.dry_run else profile_policy_error(profiles, args)
    if policy_error:
        print(f"profile policy refused selection: {policy_error}", file=sys.stderr)
        return 2
    disposable_error = dangerous_disposable_error(args)
    if disposable_error:
        print(disposable_error, file=sys.stderr)
        return 2
    if args.dangerous and not (args.suite or args.scenario or args.case):
        print("--dangerous requires --suite <name>, --scenario <id>, or --case <id>: "
              "refusing to run all "
              "dangerous suites at once.", file=sys.stderr)
        return 2

    try:
        suites, chosen, schema_errors = _load_selection(args, profiles)
    except SuiteError as exc:
        print(f"suite validation failed ({len(exc.problems)} problem(s)):", file=sys.stderr)
        for p in exc.problems:
            print(f"  - {p}", file=sys.stderr)
        return 2
    if schema_errors:
        print("behavioral runner rejected unsupported case fields:", file=sys.stderr)
        for problem in schema_errors:
            print(f"  - {problem}", file=sys.stderr)
        return 2

    left_out = voice_cases_left_out(suites, args, profiles)
    if left_out:
        print(f"note: --all leaves out {left_out} drive: voice case(s) (each spends a paid "
              "voice minute against the voice eval daemon); name them with --suite and "
              "pass --voice")
    selection_error = _selection_error(args, suites, chosen, profiles)
    if selection_error:
        print(selection_error, file=sys.stderr)
        return 2

    additive_policy_error = None if args.dry_run else selection_policy_error(chosen, args)
    if additive_policy_error:
        print(f"profile policy refused selection: {additive_policy_error}", file=sys.stderr)
        return 2

    high_impact_error = high_impact_selection_error(profiles, args, chosen)
    if high_impact_error:
        print(f"profile policy refused selection: {high_impact_error}", file=sys.stderr)
        return 2

    chosen, platform_skipped = split_by_platform(chosen, host)
    platform_skips = platform_skip_records(platform_skipped, host)
    jobs = case_jobs(chosen, args.repeat, args.max_cases, args.operator, args.voice)
    voice_error = None if args.dry_run else voice_policy_error(jobs, args)
    if voice_error:
        print(f"profile policy refused selection: {voice_error}", file=sys.stderr)
        return 2
    required_judging = required_judge_cases(jobs, args.operator, args.voice)
    requirement_error = judge_requirement_error(required_judging) if not judge_on else None
    if requirement_error:
        print(requirement_error, file=sys.stderr)
        return 3
    if args.dry_run:
        return _print_dry_run(chosen, profiles, judge_on, args, platform_skipped, host,
                              home=cfg.daemon.fermix_home)
    if platform_skips:
        print_platform_skipped(platform_skips, host)
    if not chosen:
        print(f"nothing left to run: every selected scenario runs only on another "
              f"platform than this host ({host})", file=sys.stderr)
        return 3

    judge_error = judge_precondition_error(cfg, judge_on)
    if judge_error:
        print(f"judge precondition failed: {judge_error}", file=sys.stderr)
        return 3
    chosen, held = hold_out_unseeded(cfg, chosen, getattr(args, "reset_home", False))
    if held:
        print_not_evaluated(held)
    if not chosen:
        print("nothing left to run: every selected case needs a precondition this eval "
              "home was not seeded with, or places a call only another phone engine has",
              file=sys.stderr)
        return 3
    return _run_selected(cfg, args, chosen, profiles, judge_on, platform_skips,
                         not_evaluated=held)


if __name__ == "__main__":
    sys.exit(main())
