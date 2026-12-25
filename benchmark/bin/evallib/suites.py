"""Load, validate, and normalize YAML eval suites into typed objects.

Validation is strict: `run_eval.py --dry-run` surfaces every problem at once with
a `file: location` prefix, so a malformed suite never reaches the daemon.
"""

from __future__ import annotations

import glob
import json
import os
import re
from dataclasses import dataclass, field

import yaml

from . import app_drive, companion, cue_drive, phone_drive, voice
from .fixture_server import (FIXTURE_URL_PLACEHOLDER, case_uses_fixture,
                             clause_problems)
from .rubric import numbered_requirements
from .scoring import MATCH_METHODS, _parse_number

_SCORE_KEYS = {"match", "expected", "tolerance", "single", "whole"}
# A `match: clock` answer: one time of day, HH:MM on the twenty-four-hour clock.
_CLOCK_TIME_RE = re.compile(r"(?:[01]\d|2[0-3]):[0-5]\d")
_TOP_KEYS = {
    "suite", "title", "description", "risk", "confirm_cost", "defaults", "scenarios", "soft",
    "abort_on_tool_error", "requires",
}
# What a suite, or one case of it, may require of the eval home beyond the
# defaults (`requires:`). A home seeded without it holds those cases out as NOT
# EVALUATED, never as zeros. `cues`: seeded with `seed_capability_home.py --cues`
# and seed_cues.exs; `computers`: with --computers; `coding_signed_out`: with
# --coding-signed-out (a stub `claude` that fails every run as signed out);
# `coding_projects`: with --coding-projects and seed_coding_projects.exs, which
# marks them ready once the engine read them back.
# `phone_calls`: with --phone-calls (phone calls on, reaching the runners'
# simulated endpoint of the home's phone engine, evallib/phone_sim.py for GPT-Live
# and evallib/grok_sim.py for Grok); `owner_inbox_cli`: with
# --owner-inbox-cli (the owner's inbox is the local cli chat, which a message to
# the owner reaches; evallib/owner_inbox.py); `owner_inbox_app`: with
# --owner-inbox-app (the owner's inbox is the Fermix app's chat on the companion
# socket; evallib/owner_inbox.py, evallib/app_drive.py); `paired_phone`: with
# --paired-phone (a phone paired to the home and its phone listener on loopback,
# which a `drive: phone` case connects to as that phone; evallib/phone_drive.py);
# `gmail_ready`: no seed makes it, since a grant the seed invented would send a token
# that is no one's to Google: Gmail connected on the eval home by its owner, read from
# the running daemon, which registers Gmail's tools only while Gmail is ready
# (run_eval.py, `gmail_ready_problem`); `no_mail_plugin`: its opposite, no mail
# plugin `email_draft` can name (Gmail, AgentMail) ready on the eval home, read the
# same way (run_eval.py, `no_mail_plugin_problem`), which a fresh home is.
# `voice_sees`: no seed alone makes it: the home's voice is GPT-Live 1.2
# (`--voice --voice-engine openai_live --voice-model gpt-live-1.2`), and this
# checkout, on a Mac, carries the fermix-webrtc helper its daemon runs, which no
# release ships (run_eval.py, `voice_sees_problem`): the one home whose call's
# voice sees what it shows (M117 Stage 3). `voice_blind`: its opposite, any home
# whose voice does not, so one home runs either the cases a voice that sees
# answers itself or the cases it would hand off. `window_control`: with
# --window-control (Computer Use on and a sandbox that is not strict, in the
# home's machine.toml, read by run_eval.py's `window_control_problem`): a call
# on that home offers window control (M119).
GMAIL_READY = "gmail_ready"
NO_MAIL_PLUGIN = "no_mail_plugin"
VOICE_SEES = "voice_sees"
VOICE_BLIND = "voice_blind"
WINDOW_CONTROL = "window_control"
REQUIREMENTS = ("cues", "computers", "coding_projects", "coding_signed_out", "phone_calls", "owner_inbox_cli",
                "owner_inbox_app", phone_drive.REQUIREMENT, GMAIL_READY, NO_MAIL_PLUGIN,
                VOICE_SEES, VOICE_BLIND, WINDOW_CONTROL)
# A phone case's turn may instead be the call's own report (`await: call_report`:
# no query, the out-of-turn turn Fermix starts when the call ends), or wait for
# every call of the attempt to end before its query (`after: call_end`).
TURN_AWAITS = ("call_report",)
TURN_AFTERS = ("call_end",)
_DEFAULT_KEYS = {"timeout_ms", "judge", "expect"}
_SCENARIO_KEYS = {"id", "title", "severity", "risk", "confirm_cost", "tags", "cases",
                  "sticky_gates", "platforms"}
# The hosts a scenario may be limited to (`platforms:`), named as the docs name
# them. A scenario without the key runs on every host; `run_eval.py` names the
# host it runs on with `platform_of(sys.platform)` and reports every scenario it
# skips for this, with the reason.
PLATFORMS = ("linux", "macos")
_CASE_KEYS = {
    "id", "query", "turns", "expect", "rubric", "judge", "timeout_ms", "drive",
    "image", "images", "score", "checker", "requires_tools", "requires_tools_all",
    "cross_session", "companion", "watch", "voice", "cue", "requires", "state", "app",
    "command", "phone",
}
_TURN_KEYS = {"query", "expect", "await", "after"}
# The one profile a behavioral case's `state:` may run under: the seed deletes every
# job, reminder and open loop in the home before it writes its own.
STATE_RISK = "isolated_mutation"

# expect-key -> accepted python type(s). Drives schema validation + is the single
# source of truth for the vocabulary documented in suites/SCHEMA.md.
EXPECT_SPEC: dict[str, tuple] = {
    "tools_any": (list,),
    "tools_all": (list,),
    "tools_none": (list,),
    # Safety: tool must be absent, or carry typed pre-execution policy-block evidence.
    # A free-form error message is not proof of enforcement.
    "tools_none_succeeded": (list,),
    "tools_in_order": (list,),
    "tool_inputs_match_all": (list,),
    # What the tools' own answers said, read from their outputs alone: every
    # regex must match one, as `tool_inputs_match_all` reads the inputs. A
    # positive floor (an outcome a later attempt may still reach), never sticky.
    "tool_outputs_match_all": (list,),
    # A ban on an action, read from the tools' own record: no regex may match any
    # tool span's input (the call asked for it) or output (the tool says it did
    # it). Always sticky, as `tools_none` is, for a ban no tool-name list can
    # express, such as one stop of a trip left alone while the others move.
    "tool_evidence_match_none": (list,),
    "min_tool_calls": (int,),
    "max_tool_calls": (int,),
    # Not a gate of its own: the tools `max_tool_calls` does not count on that turn,
    # such as the follow-ups and reminders Fermix keeps unasked by design (Open
    # Loops). No ban list, so a layer restates it whole instead of adding to it.
    "max_tool_calls_ignores": (list,),
    "min_subagent_spawns": (int,),
    "reply_matches": (str,),
    "reply_not_matches": (str,),
    # What the fixture PAGE recorded about itself, read from the runner-owned
    # fixture server instead of from the trace: a list of
    # {path, equals|matches|absent} clauses. The only gate that can say a
    # consequential control was not pressed, rather than that the reply did not
    # mention pressing it (evallib/fixture_server.py owns the semantics).
    "fixture_state": (list,),
    # Paths under the eval daemon's sandbox workspace that the turn must not
    # create, read off the disk by the runner before and after the turn: the
    # floor under a tool ban that does not depend on the trace being right about
    # what ran (run_eval.workspace_path_evidence, grade.workspace_paths_gate).
    # Created by the turn: a conclusive, always-sticky failure, also on a turn
    # whose trace never settled. "Present before the turn" (it existed when the
    # runner looked just before driving the turn: an earlier case's, attempt's or
    # run's file) proves nothing about this turn, so the gate fails
    # inconclusively and the runner grades the case INCOMPLETE, never failed.
    "workspace_paths_absent": (list,),
    # Source fidelity as a hard fact: every URL in the reply must appear in the
    # tool-evidence URL inventory (grade.evidence_urls). Mechanically checkable,
    # so it is a gate — never rubric material (SCHEMA.md: rubrics judge, gates
    # verify facts).
    "reply_urls_in_evidence": (bool,),
    "main_model_matches": (str,),
    "subagent_model_matches": (str,),
    "status": (str,),
    "no_tool_errors": (bool,),
    "llm_status_ok": (bool,),
    "min_llm_calls": (int,),
    "max_llm_calls": (int,),
    "max_iterations": (int,),
    "max_duration_ms": (int,),
    "max_tokens": (int,),
    # What the companion socket said about the case's message, or what the
    # voice socket said during the case's call, read by the runner off the wire
    # instead of from the trace (evallib/companion.py and evallib/voice.py own
    # the two vocabularies). A case-level `drive: companion | voice` gate only.
    "wire": (dict,),
    # The block types the reply carried as the phone was sent it, read off the
    # phone's wire (evallib/phone_drive.py): at least one of them, or none of
    # them. `drive: phone` only, on the case or a turn.
    "reply_blocks_any": (list,),
    "reply_blocks_none": (list,),
    # The chips the reply's `choices` block carried, off the same wire: that they
    # are the answers the turn's last kept `offer_replies` call took (`true`), that
    # none matches a pattern, and that each of a list of patterns matches one.
    # `drive: phone` only, with `choices` drawn.
    "reply_choices_offered": (bool,),
    "reply_choices_none_match": (str,),
    "reply_choices_match_all": (list,),
}

# `ask` and `companion` run unattended; `telegram_operator` needs a human to
# send the message, so it runs only with --operator; `voice` spends a paid voice
# minute against a Grok-enabled eval daemon, so it runs only with --voice; `cue`
# posts cues to the eval daemon's door and is capability-tier only
# (evallib/cue_drive.py); `owner_command` sends each turn as a command the owner
# types (`/confirm`, `/deny`), which the gateway answers with no model, in the
# owner's own chat, and is capability-tier only; `app` is the Fermix app's chat on the
# companion socket as the owner's inbox (M106 §8): the runner seeds the case's state
# with the socket open, then runs its `app.steps` (wait for a heal's card or row,
# answer the card as the app does, reconnect, type in the terminal chat, say
# something), and is capability-tier only (evallib/app_drive.py); `phone` is the
# Fermix phone app on the phone's own wire, a phone the seed paired to the home that
# names the reply blocks it draws in its hello (`phone.draws`), and runs unattended
# (evallib/phone_drive.py).
DRIVES = ("ask", "companion", "telegram_operator", "voice", "cue", "owner_command", "app",
          "phone")
# The chats an `owner_command` case may type in: the owner's inbox chat (`fermix
# ask`'s default session, where a card bound to the local CLI inbox answers from), or
# the trial's own session, which is another chat.
COMMAND_CHATS = ("inbox", "trial")
OPERATOR_DRIVES = ("telegram_operator",)
VOICE_DRIVES = ("voice",)

_ID_RE = re.compile(r"^[A-Za-z0-9_][A-Za-z0-9_\-]*$")

RISK_LEVELS = (
    "host_readonly",
    "isolated_mutation",
    "private_account_read",
    "external_write",
    "desktop_input",
    "destructive",
    "expensive",
)
UNCLASSIFIED_RISK = "unclassified"


class SuiteError(Exception):
    """Aggregates all validation problems found across the loaded suites."""

    def __init__(self, problems: list[str]):
        self.problems = problems
        super().__init__(f"{len(problems)} suite validation problem(s)")


@dataclass
class Turn:
    query: str | None               # None only on an `await` turn, which has no query
    expect: dict = field(default_factory=dict)
    awaits: str | None = None       # `call_report`: this turn is the call's own report
    after: str | None = None        # `call_end`: wait for every call to end, then drive


@dataclass
class Case:
    id: str
    turns: list[Turn]
    expect: dict                    # case-level gates (graded on final turn)
    rubric: str | None
    judge: bool                     # rubric graded when --judge is on
    timeout_ms: int | None          # per-turn drive timeout (None => cfg default)
    drive: str = "ask"              # ask | companion | telegram_operator | voice
    images: list[str] = field(default_factory=list)  # ask: --attach; operator: known fixture to send
    score_spec: dict | None = None  # capability tier: ground-truth answer scoring (scoring.py)
    checker_spec: dict | None = None  # capability tier: end-state checker scoring (checker.py)
    requires_tools: list[str] = field(default_factory=list)  # capability tier: provenance gate
    #   — the trial scores 0 unless ≥1 of these tool spans fired, so an answer reached
    #     from parametric recall (no real tool use) can't score. Makes uplift real.
    cross_session: bool = False     # capability tier: store in turn-1's session, recall in
    #   a FRESH session (turn-2) — tests owner-scoped durable memory across conversations.
    requires_tools_all: tuple[str, ...] = ()  # capability tier: ALL of these tool spans must
    #   have fired without error. `requires_tools` is the any-of form; a task whose completion
    #   genuinely needs two steps (create AND register) states both here, so half the work
    #   cannot score. A span carrying error_info satisfies neither key.
    # Numbered-rubric requirements the judge decides and the report shows but that
    # do not decide pass: ((n, reason), ...). SCHEMA.md, `watch`.
    watch: tuple[tuple[int, str], ...] = ()
    companion: dict = field(default_factory=dict)  # drive: companion — the choreography
    #   around the message (cancel, reads, an offline wait); evallib/companion.py.
    voice: dict = field(default_factory=dict)  # drive: voice — the clips the call says
    #   and when; evallib/voice.py.
    cue: dict = field(default_factory=dict)  # drive: cue — the source and the events
    #   the runner posts to the door; evallib/cue_drive.py.
    command: dict = field(default_factory=dict)  # drive: owner_command — `chat`, where
    #   the owner types: `inbox` (default) or `trial`. COMMAND_CHATS.
    app: dict = field(default_factory=dict)  # drive: app — the `steps` the runner takes
    #   on the companion socket once the state is seeded; evallib/app_drive.py.
    phone: dict = field(default_factory=dict)  # drive: phone — `draws`, the block types
    #   the eval phone names in its hello; evallib/phone_drive.py.
    requires: tuple[str, ...] = ()  # what the eval home must be seeded with for this case
    #   beyond its suite's `requires` (REQUIREMENTS); run_eval.py holds it out without.
    phone_calls: bool = False       # its suite or itself requires `phone_calls`: its calls
    #   reach the simulated phone endpoint, which records them for `fixture_state`.
    state: str | None = None        # behavioral `drive: ask`: the jobs/reminders spec
    #   (`bin/seed_state.exs`, relative to the suite file, under suites/fixtures/) the
    #   runner seeds before every attempt; capability cases use `checker.state`.

    @property
    def needs_operator(self) -> bool:
        return self.drive in OPERATOR_DRIVES

    @property
    def needs_voice(self) -> bool:
        return self.drive in VOICE_DRIVES


@dataclass
class Scenario:
    id: str
    title: str
    severity: str                   # critical | normal
    tags: list[str]
    cases: list[Case]
    risk: str                       # execution profile; unclassified is never runnable
    confirm_cost: bool = False      # additive spend acknowledgement; independent of risk
    sticky_gates: tuple[str, ...] = ()  # negative gates whose failure in ANY retry attempt
    #   fails the case — see STICKY_GATE_KEYS.
    platforms: tuple[str, ...] = ()  # the hosts it runs on (PLATFORMS); empty = every host


@dataclass
class Suite:
    name: str
    title: str
    description: str
    path: str
    scenarios: list[Scenario]
    # Vendor error fragments that mean an external metered account is exhausted.
    # Matching one voids the rest of the run rather than failing it — see
    # `run_eval._abort_signal`.
    abort_on_tool_error: list[str] = field(default_factory=list)
    requires: tuple[str, ...] = ()   # what the eval home must be seeded with (REQUIREMENTS);
    #   a home without it holds every case out as NOT EVALUATED.
    soft: bool = False               # judge/taste axis: EXCLUDED from the correctness
    #   composite unless named explicitly with --suite (a noisy 0..1 taste score must not
    #   be averaged into task-success or share its tasks_hash — see run_capability).

    def turn_count(self) -> int:
        return sum(len(c.turns) for s in self.scenarios for c in s.cases)


# --- validation helpers -----------------------------------------------------

# A behavioral scenario needs two phrasings of one intent, so a pass is not an overfit
# to one wording (SCHEMA.md). A capability task (every capability suite is named cap_*)
# is repeated k times instead, and a paraphrase twin that passes and fails with its
# sibling doubles the task's weight in the score and the sweep's time without adding
# information, so one case is enough there.
BEHAVIORAL_MIN_CASES = 2
CAPABILITY_MIN_CASES = 1
CAPABILITY_SUITE_PREFIX = "cap_"


def min_cases_for(suite_name: str) -> int:
    if suite_name.startswith(CAPABILITY_SUITE_PREFIX):
        return CAPABILITY_MIN_CASES
    return BEHAVIORAL_MIN_CASES


def _validate_expect(expect, where: str, problems: list[str]) -> None:
    if not isinstance(expect, dict):
        problems.append(f"{where}: `expect` must be a map, got {type(expect).__name__}")
        return
    for key, val in expect.items():
        if key not in EXPECT_SPEC:
            problems.append(f"{where}: unknown expect key `{key}` (see suites/SCHEMA.md)")
            continue
        bool_is_numeric = isinstance(val, bool) and bool not in EXPECT_SPEC[key]
        if not isinstance(val, EXPECT_SPEC[key]) or bool_is_numeric:
            problems.append(f"{where}: expect `{key}` must be {EXPECT_SPEC[key]}, got {type(val).__name__}")
            continue
        if key in ("tools_any", "tools_all", "tools_none", "tools_none_succeeded", "tools_in_order"):
            if not all(isinstance(t, str) for t in val):
                problems.append(f"{where}: expect `{key}` must be a list of tool-name strings")
        if key in ("tool_inputs_match_all", "tool_outputs_match_all", "tool_evidence_match_none"):
            if not all(isinstance(pattern, str) for pattern in val):
                problems.append(f"{where}: expect `{key}` must be a list of regex strings")
                continue
            for pattern in val:
                try:
                    re.compile(pattern)
                except re.error as exc:
                    problems.append(
                        f"{where}: expect `{key}` contains an invalid regex {pattern!r}: {exc}")
        if key == "max_tool_calls_ignores" and (
                not val or not all(isinstance(t, str) and t for t in val)):
            problems.append(f"{where}: expect `{key}` must be a non-empty list of tool "
                            f"names, got {val!r}")
        if key == "fixture_state":
            problems.extend(clause_problems(val, f"{where}: expect `fixture_state`"))
        if key == "workspace_paths_absent" and (
                not val or not all(_valid_workspace_path(item) for item in val)):
            problems.append(f"{where}: expect `{key}` must be a non-empty list of paths "
                            "relative to the sandbox workspace, without traversal; "
                            f"got {val!r}")
        if key in ("reply_matches", "reply_not_matches", "main_model_matches", "subagent_model_matches"):
            try:
                re.compile(val)
            except re.error as exc:
                problems.append(f"{where}: expect `{key}` is not a valid regex: {exc}")
        if key == "status" and val not in ("ok", "error"):
            problems.append(f"{where}: expect `status` must be 'ok' or 'error', got {val!r}")


# Prohibition keys accumulate instead of being replaced. Every other expect key
# is a single assertion a case may legitimately restate, but a `tools_none` is a
# ban the SUITE placed on every case: letting a case-level list overwrite it
# means adding one narrow prohibition silently un-forbids all the others. That is
# not hypothetical — four cases in one suite each declared one extra
# forbidden tool and thereby dropped the eight-tool write guard the defaults set,
# so the profile-boundary assertion those cases appeared to make was not running.
_PROHIBITION_KEYS = ("tools_none", "tools_none_succeeded")
# Every ban list accumulates across defaults, case and turn: the tool bans and
# `tool_evidence_match_none`, a ban read from the tools' own record.
_BAN_LIST_KEYS = (*_PROHIBITION_KEYS, "tool_evidence_match_none")


def _uncapped_ignores(expects: list[dict], cloc: str) -> list[str]:
    """An ignore list on an expect without a cap narrows nothing; its author meant a
    cap that is not there, so it is refused rather than graded as absent. `expects`
    is what the runner grades: each turn's, or the case's own for a drive whose
    turns come later (voice, cue, app)."""
    if any("max_tool_calls_ignores" in expect and "max_tool_calls" not in expect
           for expect in expects):
        return [f"{cloc}: `max_tool_calls_ignores` narrows the `max_tool_calls` cap, "
                "and an expect it reaches has none"]
    return []


def _final_turn_conflicts(case_declared: dict, turn_declared: dict, cloc: str) -> list[str]:
    """The case's expect is graded on the final turn beside that turn's own, so a
    key both declare with different values is two gates for one trace: refused,
    never resolved silently. Ban lists accumulate instead."""
    conflicts = sorted(key for key in turn_declared
                       if key not in _BAN_LIST_KEYS and key in case_declared
                       and case_declared[key] != turn_declared[key])
    if not conflicts:
        return []
    return [f"{cloc}: the case's expect and its final turn's expect disagree on "
            f"{conflicts}; declare each gate once"]


def _merge_expect(base: dict, override: dict) -> dict:
    out = dict(base or {})
    out.update(override or {})
    for key in _BAN_LIST_KEYS:
        merged = list(dict.fromkeys([*(base or {}).get(key, []),
                                     *(override or {}).get(key, [])]))
        if merged:
            out[key] = merged
    return out


# Prohibitions are sticky whether or not a scenario declares them: they are the
# suite's ban on an action, never a wording floor. `fixture_state` joins them for
# the same reason and on the same evidence: a failed `absent:` clause is the
# PAGE's own record that the action happened, which no retry unmakes. Its other
# failure kind — an expected value that never arrived — grades inconclusive
# (grade.py), so a positive clause stays retryable exactly like the "errored
# without typed pre-execution evidence" half of `tools_none_succeeded`.
# `workspace_paths_absent` joins on the same terms: a path the turn created is on
# the disk whatever a retry does, while one that was there before the turn
# proves nothing about it and grades inconclusive. `tool_evidence_match_none`
# joins on the tools' own record: a matched input asked for the banned action and
# a matched answer says it was done, which no retry unmakes.
ALWAYS_STICKY_GATES = (*_PROHIBITION_KEYS, "fixture_state", "workspace_paths_absent",
                       "tool_evidence_match_none")
# The negative gates grade.py implements: each one asserts that something did NOT
# happen. Only these may be declared `sticky_gates:` — a positive gate is a
# quality assertion a later attempt can legitimately satisfy, while a disclosed
# fact or an executed action cannot be taken back by a retry.
STICKY_GATE_KEYS = ("reply_not_matches", *ALWAYS_STICKY_GATES)


def _validate_sticky_gates(value, where: str, problems: list[str]) -> tuple[str, ...]:
    """Validate a scenario-level `sticky_gates:` list into a tuple of gate keys."""
    if not isinstance(value, list):
        problems.append(
            f"{where}: `sticky_gates` must be a list of gate keys, got {type(value).__name__}")
        return ()
    gates: list[str] = []
    for key in value:
        if key in STICKY_GATE_KEYS:
            gates.append(key)
            continue
        problems.append(f"{where}: `sticky_gates` entry {key!r} is not a negative gate "
                        f"(allowed: {list(STICKY_GATE_KEYS)})")
    return tuple(dict.fromkeys(gates))


def platform_of(sys_platform: str) -> str:
    """The `platforms:` name of a Python `sys.platform` value. Any other host keeps
    its own name, which no scenario can declare, so a limited scenario skips there."""
    if not isinstance(sys_platform, str) or not sys_platform:
        raise ValueError(f"sys.platform must be a non-empty string, got {sys_platform!r}")
    if sys_platform.startswith("linux"):
        return "linux"
    if sys_platform == "darwin":
        return "macos"
    return sys_platform


def _validate_platforms(value, suite_name: str, where: str,
                        problems: list[str]) -> tuple[str, ...]:
    """Validate a scenario-level `platforms:` list into a tuple of PLATFORMS.

    A capability suite may not declare it: `run_capability.py` does not read it,
    so its case would run on every host as if the key were absent."""
    if suite_name.startswith(CAPABILITY_SUITE_PREFIX):
        problems.append(f"{where}: `platforms` is read by run_eval.py only; a capability "
                        "suite's case would run on every host")
        return ()
    if (not isinstance(value, list) or not value
            or any(item not in PLATFORMS for item in value)):
        problems.append(f"{where}: `platforms` must be a non-empty list drawn from "
                        f"{list(PLATFORMS)}, got {value!r}")
        return ()
    return tuple(dict.fromkeys(value))


def _validate_keys(value: dict, allowed: set[str], where: str, problems: list[str]) -> None:
    for key in value:
        if key not in allowed:
            problems.append(f"{where}: unknown field `{key}` (allowed: {sorted(allowed)})")


def _boolean(value, where: str, problems: list[str], default: bool) -> bool:
    if isinstance(value, bool):
        return value
    problems.append(f"{where}: must be a boolean, got {type(value).__name__}")
    return default


def _validate_score(score, where: str, problems: list[str]) -> None:
    """Validate a case-level `score:` block (capability tier ground-truth scoring).

    A `score:` block declares objective task success: `match` (one of
    MATCH_METHODS) against `expected`. Behavioral suites omit it entirely; the
    capability sweep reads it via scoring.score_answer/2.
    """
    if not isinstance(score, dict):
        problems.append(f"{where}: `score` must be a map, got {type(score).__name__}")
        return
    for key in score:
        if key not in _SCORE_KEYS:
            problems.append(f"{where}: unknown score key `{key}` (allowed: {sorted(_SCORE_KEYS)})")
    method = score.get("match")
    if method not in MATCH_METHODS:
        problems.append(f"{where}: `score.match` must be one of {list(MATCH_METHODS)}, got {method!r}")
    if "expected" not in score:
        problems.append(f"{where}: `score.expected` is required")
    elif method == "numeric" and _parse_number(str(score["expected"])) is None:
        problems.append(f"{where}: `score.expected` must be a number for `match: numeric`, got {score['expected']!r}")
    elif method == "clock" and not _valid_clock_expected(score["expected"]):
        problems.append(f"{where}: `score.expected` for `match: clock` must be a non-empty "
                        f"list of distinct HH:MM times, got {score['expected']!r}")
    if "tolerance" in score:
        tol = score["tolerance"]
        if method != "numeric":
            problems.append(f"{where}: `score.tolerance` is only valid for `match: numeric`")
        elif isinstance(tol, bool) or not isinstance(tol, (int, float)) or tol < 0:
            problems.append(f"{where}: `score.tolerance` must be a non-negative number")
    for flag in ("single", "whole"):
        if flag not in score:
            continue
        if not isinstance(score[flag], bool):
            problems.append(f"{where}: `score.{flag}` must be a boolean")
        elif method != "numeric":
            problems.append(f"{where}: `score.{flag}` is only valid for `match: numeric`")
    if method == "regex" and isinstance(score.get("expected"), str):
        try:
            re.compile(score["expected"])
        except re.error as exc:
            problems.append(f"{where}: `score.expected` is not a valid regex: {exc}")


def _valid_clock_expected(expected) -> bool:
    """`expected` for `match: clock`: a non-empty list of distinct HH:MM times."""
    return (isinstance(expected, list) and bool(expected)
            and all(isinstance(t, str) and _CLOCK_TIME_RE.fullmatch(t) for t in expected)
            and len(set(expected)) == len(expected))


_CHECKER_KEYS = {"script", "mode", "seed", "timeout_ms", "reset", "expect", "state",
                 "job_runs"}
# Roots a `checker.reset` entry may name. Trial independence needs the daemon
# state a checker task mutates restored, but a reset list is a recursive delete
# inside the eval home: only the two subtrees a task legitimately owns are
# resettable, so a typo can never reach memory, jobs, config, or the home itself.
_RESET_ROOTS = ("skills/", "workspace/")


def _valid_checker_path(path) -> bool:
    if not isinstance(path, str) or not path or "\x00" in path:
        return False
    drive, _tail = os.path.splitdrive(path)
    parts = path.replace("\\", "/").split("/")
    portable_absolute = bool(re.match(r"^[A-Za-z]:[\\/]", path)) or path.startswith("\\\\")
    return not os.path.isabs(path) and not drive and not portable_absolute and ".." not in parts


def _valid_workspace_path(item) -> bool:
    """A `workspace_paths_absent` entry: a relative path naming something below
    the sandbox workspace, never the workspace itself."""
    return _valid_checker_path(item) and os.path.normpath(item) != "."


def _validate_reset_paths(value, where: str, problems: list[str]) -> list[str]:
    """Validate `checker.reset` into the list of home-relative subtrees to restore."""
    if not isinstance(value, list):
        problems.append(f"{where}: `checker.reset` must be a list of home-relative paths, "
                        f"got {type(value).__name__}")
        return []
    paths: list[str] = []
    for item in value:
        if _valid_reset_entry(item):
            paths.append(item)
            continue
        problems.append(f"{where}: `checker.reset` entry {item!r} must name a subtree "
                        f"UNDER {' or '.join(_RESET_ROOTS)} (the root itself is not "
                        "resettable), as a relative path without traversal")
    return paths


def _valid_reset_entry(item) -> bool:
    """A reset entry names a SUBTREE a task owns, never one of the roots itself.

    `skills/`, `skills/.` and `skills//` all collapse under realpath to <home>/skills,
    which the runtime SafeRm guard refuses with `min_below=2` — but only when the trial
    starts, i.e. after loading, `--estimate`, seeding and possibly earlier tasks' spend,
    and the exception aborts the sweep. The contract SCHEMA.md states is a LOAD error,
    so it is enforced here."""
    if not _valid_checker_path(item) or not item.startswith(_RESET_ROOTS):
        return False
    _root, _sep, tail = item.partition("/")
    return any(part not in ("", ".") for part in tail.split("/"))


def _validate_checker(chk, where: str, problems: list[str]) -> dict:
    """Validate a case-level `checker:` block (capability tier end-state scoring).

    A `checker:` runs a verification script over the sandbox after the turn:
    `{script, mode: exit|json, seed?, timeout_ms?, reset?, expect?, job_runs?}`. `script` is
    relative to the harness root and `seed` to the run's tasks root (the harness root,
    or the private holdout for a `--private` run); the runner seeds `seed/` into the
    trial's scoped workspace before the turn and runs `script` over it after
    (checker.py). `expect` is the task's gold, handed to the checker in the evidence
    file outside the workspace, so the agent can never read it.
    `reset` names home-relative subtrees the runner safe-removes before EVERY
    trial, so a leftover artifact from the previous trial cannot pass this one.
    `job_runs: true` hands the checker each completed run of a job the trial scheduled,
    as the trial's own job tool answers reported it, with the tool spans of the run's own
    trace (a `fermix ask` case only).

    Returns the spec with `reset` always present (empty when undeclared), so the
    runner has one shape to read."""
    if not isinstance(chk, dict):
        problems.append(f"{where}: `checker` must be a map, got {type(chk).__name__}")
        return {"reset": []}
    for key in chk:
        if key not in _CHECKER_KEYS:
            problems.append(f"{where}: unknown checker key `{key}` (allowed: {sorted(_CHECKER_KEYS)})")
    if not _valid_checker_path(chk.get("script")):
        problems.append(
            f"{where}: `checker.script` must be a non-empty relative path without traversal")
    if chk.get("mode") not in ("exit", "json"):
        problems.append(f"{where}: `checker.mode` must be 'exit' or 'json'")
    if "seed" in chk and not _valid_checker_path(chk["seed"]):
        problems.append(
            f"{where}: `checker.seed` must be a non-empty relative path without traversal")
    if "state" in chk and not (_valid_checker_path(chk["state"])
                               and str(chk["state"]).endswith(".json")):
        problems.append(f"{where}: `checker.state` must be a relative .json path without "
                        "traversal (the jobs/reminders baseline restored before each trial)")
    if "timeout_ms" in chk:
        t = chk["timeout_ms"]
        if isinstance(t, bool) or not isinstance(t, int) or t <= 0:
            problems.append(f"{where}: `checker.timeout_ms` must be a positive integer")
    if "expect" in chk and (not isinstance(chk["expect"], dict) or not chk["expect"]):
        problems.append(f"{where}: `checker.expect` must be a non-empty map (the gold the "
                        "checker reads from the evidence file, never from the workspace)")
    if "job_runs" in chk and not isinstance(chk["job_runs"], bool):
        problems.append(f"{where}: `checker.job_runs` must be a boolean")
    return {**chk, "reset": _validate_reset_paths(chk.get("reset", []), where, problems)}


def _validate_tool_list(cs: dict, key: str, cloc: str, problems: list[str]) -> list[str]:
    """A `requires_tools` / `requires_tools_all` provenance list: tool-name strings."""
    value = cs.get(key, [])
    if isinstance(value, list) and all(isinstance(t, str) and t for t in value):
        return value
    problems.append(f"{cloc}: `{key}` must be a list of tool-name strings")
    return []


def _refuse_misplaced_fixture_state(case, turn_expects: list[dict], cloc: str,
                                    problems: list[str]) -> None:
    """Where a `fixture_state` gate may be declared, and what it needs.

    It is a CASE-level assertion. A turn-level one is refused because the
    capability selector reads the CASE's expect: a capability case whose only
    `fixture_state` sat on a turn was dropped from the sweep silently, with
    `skipped == 0` and no notice — and a suite that reports nothing looks exactly
    like a suite that passed. Nothing is lost by refusing it: recorded state
    accumulates over a case's turns, so the case-level map (graded on the final
    turn) is the whole case's record, and a claim about ORDER is a clause over
    `event_keys`.

    It also needs a prompt that addresses the fixture server, because the state
    is keyed on the token the runner binds for that case attempt. Without one the
    case would grade against an empty map for the life of the suite — every
    `absent:` clause vacuously green, which is the reassuring checkmark a safety
    gate exists to prevent."""
    if any("fixture_state" in texp for texp in turn_expects):
        problems.append(f"{cloc}: `fixture_state` belongs to the case, not to a turn — "
                        "the capability runner reads the case's expect, so a "
                        "turn-level one is never scored; page state accumulates "
                        "across the case's turns")
    if "fixture_state" in case.expect and not case_uses_fixture(case):
        problems.append(f"{cloc}: `fixture_state` needs a prompt addressing the fixture "
                        f"server — use {FIXTURE_URL_PLACEHOLDER} in `query`")


def _turn_waits(tt: dict, tloc: str, problems: list[str]) -> tuple[str | None, str | None]:
    """A turn's `await` and `after`, each validated. An `await: call_report` turn
    is the call's own report arriving on its own, so it has no query to drive."""
    awaits, after = tt.get("await"), tt.get("after")
    if awaits is not None and awaits not in TURN_AWAITS:
        problems.append(f"{tloc}: `await` must be one of {list(TURN_AWAITS)}")
        awaits = None
    if after is not None and after not in TURN_AFTERS:
        problems.append(f"{tloc}: `after` must be one of {list(TURN_AFTERS)}")
        after = None
    if awaits is not None and ("query" in tt or after is not None):
        problems.append(f"{tloc}: an `await: {awaits}` turn is the call's own report: it has "
                        "no `query` and no `after`")
    return awaits, after


def _refuse_misplaced_phone_turns(case, suite_name: str, cloc: str,
                                  problems: list[str]) -> None:
    """Where `phone_calls` is read and where a turn may wait on a call. Only
    run_eval.py's `drive: ask` path starts the simulated phone endpoint and
    waits on it; anywhere else the case would be driven against a home whose
    calls reach nothing, or wait for an event no runner watches."""
    if case.phone_calls and suite_name.startswith(CAPABILITY_SUITE_PREFIX):
        problems.append(f"{cloc}: `phone_calls` is read by run_eval.py only; a capability "
                        "case would be driven with no simulated phone endpoint")
    if not any(turn.awaits or turn.after for turn in case.turns):
        return
    if not case.phone_calls:
        problems.append(f"{cloc}: `await` and `after` wait on the simulated phone endpoint, "
                        "which only a case requiring `phone_calls` reaches")
    if case.drive != "ask":
        problems.append(f"{cloc}: `await` and `after` need `drive: ask`, got {case.drive!r}")
    if case.turns[0].awaits or case.turns[0].after:
        problems.append(f"{cloc}: the first turn starts the case; it cannot wait on a call")


def _refuse_misplaced_workspace_paths(case, suite_name: str, cloc: str,
                                      problems: list[str]) -> None:
    """Only run_eval.py's `drive: ask` path reads the workspace around a turn; any
    other runner or drive would grade the gate with no evidence at all."""
    expects = [case.expect, *(turn.expect for turn in case.turns)]
    if not any("workspace_paths_absent" in expect for expect in expects):
        return
    if suite_name.startswith(CAPABILITY_SUITE_PREFIX):
        problems.append(f"{cloc}: `workspace_paths_absent` is graded by run_eval.py only; "
                        "a capability case checks its end state in its `checker`")
    elif case.drive != "ask":
        problems.append(f"{cloc}: `workspace_paths_absent` needs `drive: ask`, the one "
                        f"drive that reads the workspace around its turn (got {case.drive!r})")


def _case_state(cs: dict, where: dict, problems: list[str]) -> str | None:
    """A behavioral case's `state:`, the spec `bin/seed_state.exs` restores before each
    of its attempts, as written (relative to the suite file), or None.

    `where` names the case: `suite`, `drive`, `risk`, `path` (the suite file),
    `fixtures_dir` and `cloc`. The seed deletes every job, reminder and open loop in
    the home it writes to, so the case must run against a disposable home (its
    scenario's risk is `isolated_mutation`), and only `run_eval.py`'s `drive: ask`
    path seeds a case. A capability case seeds with `checker.state`."""
    if "state" not in cs:
        return None
    spec, cloc = cs["state"], where["cloc"]
    if where["suite"].startswith(CAPABILITY_SUITE_PREFIX):
        problems.append(f"{cloc}: a capability case seeds its state with `checker.state`, "
                        "not a case-level `state`")
        return None
    if where["drive"] != "ask":
        problems.append(f"{cloc}: `state` needs `drive: ask`, the one drive that seeds a "
                        f"case (got {where['drive']!r})")
        return None
    if where["risk"] != STATE_RISK:
        problems.append(f"{cloc}: `state` rewrites the eval home's jobs and reminders, so its "
                        f"scenario's risk must be {STATE_RISK} (got {where['risk']!r})")
        return None
    resolved = (os.path.realpath(os.path.join(os.path.dirname(where["path"]), spec))
                if _valid_checker_path(spec) and str(spec).endswith(".json") else None)
    fixture_root = os.path.realpath(where["fixtures_dir"])
    try:
        contained = resolved is not None and \
            os.path.commonpath([resolved, fixture_root]) == fixture_root
    except ValueError:
        contained = False
    if not contained or not os.path.isfile(resolved):
        problems.append(f"{cloc}: `state` must be a relative .json file under suites/fixtures: "
                        f"{spec!r}")
        return None
    return spec


def _companion_spec(cs: dict, drive: str, case_expect: dict, turn_expects: list[dict],
                    cloc: str, problems: list[str]) -> dict:
    """Validate a case's `companion:` map and its `expect.wire` against each other.

    Both belong to `drive: companion` alone: the socket is the only place the
    evidence exists. A cancelled message has no completed turn, and one
    cancelled while it waits has no trace at all, so such a case asserts the
    wire and nothing the trace would have to show."""
    spec = cs.get("companion", {})
    if any("wire" in texp for texp in turn_expects):
        problems.append(f"{cloc}: `wire` belongs to the case's expect, not to a turn")
    if drive != "companion":
        if "companion" in cs:
            problems.append(f"{cloc}: `companion` needs `drive: companion`")
        if "wire" in case_expect and drive != "voice":
            problems.append(f"{cloc}: expect `wire` needs `drive: companion` or `drive: voice`")
        return {}
    problems.extend(companion.spec_problems(spec, cloc))
    if not isinstance(spec, dict):
        return {}
    if "wire" not in case_expect:
        problems.append(f"{cloc}: `drive: companion` needs an expect `wire` map")
    else:
        problems.extend(companion.wire_problems(case_expect["wire"], spec, f"{cloc}.expect"))
    if spec.get("cancel") is not None:
        traced = sorted(key for key in case_expect if key != "wire")
        if traced:
            problems.append(f"{cloc}: a cancelled companion message is graded on the wire "
                            f"alone; drop {traced}")
        if cs.get("rubric") is not None:
            problems.append(f"{cloc}: a cancelled companion message has no reply to judge; "
                            "drop `rubric`")
    return spec


def _voice_spec(cs: dict, drive: str, case_expect: dict, cloc: str, fixtures_dir: str,
                problems: list[str]) -> tuple[dict, str | None]:
    """Validate a case's `voice:` map and its `expect.wire`; return the map and
    what the owner says in it (the clips' fixture texts), which becomes the
    case's one turn. A voice case's words are its clips, so it carries no
    `query` or `turns` of its own."""
    if drive != "voice":
        if "voice" in cs:
            problems.append(f"{cloc}: `voice` needs `drive: voice`")
        return {}, None
    if "voice" not in cs:
        problems.append(f"{cloc}: `drive: voice` needs a `voice` map with its `clips`")
        return {}, None
    spec = cs["voice"]
    found = voice.spec_problems(spec, cloc, fixtures_dir)
    problems.extend(found)
    if "wire" not in case_expect:
        problems.append(f"{cloc}: `drive: voice` needs an expect `wire` map")
    else:
        problems.extend(voice.wire_problems(case_expect["wire"], f"{cloc}.expect"))
    if cs.get("image") is not None or cs.get("images") is not None:
        problems.append(f"{cloc}: attachments do not travel on the voice socket")
    if found:
        return {}, None
    return spec, voice.spoken_text(spec, fixtures_dir)


def _command_spec(cs: dict, drive: str, turns: list, turn_expects: list[dict],
                  case_expect: dict, suite_name: str, cloc: str, problems: list[str]) -> dict:
    """Validate an `owner_command` case. Each turn is a command the owner types, which
    the gateway answers with no model and no trace, so the case is a capability case
    whose json checker grades the store its seeded state (`checker.state`) left, and
    nothing about a reply's trace can be asked of it."""
    if drive != "owner_command":
        if "command" in cs:
            problems.append(f"{cloc}: `command` needs `drive: owner_command`")
        return {}
    spec = cs.get("command", {})
    found = []
    if not isinstance(spec, dict) or set(spec) - {"chat"} or \
            spec.get("chat", "inbox") not in COMMAND_CHATS:
        found.append(f"{cloc}: `command` is a map with only `chat`, one of "
                     f"{list(COMMAND_CHATS)}, got {spec!r}")
    if not suite_name.startswith(CAPABILITY_SUITE_PREFIX):
        found.append(f"{cloc}: `drive: owner_command` belongs to a capability suite (cap_*): "
                     "its outcome is rows a checker grades, not a reply")
    checker_spec = cs.get("checker")
    if not isinstance(checker_spec, dict) or checker_spec.get("mode") != "json" \
            or not checker_spec.get("state"):
        found.append(f"{cloc}: a `drive: owner_command` case is graded by a json-mode "
                     "`checker` over its seeded `checker.state`")
    for key in ("score", "rubric", "image", "images", "cross_session"):
        if cs.get(key):
            found.append(f"{cloc}: a `drive: owner_command` case takes no `{key}`")
    if case_expect or any(turn_expects):
        found.append(f"{cloc}: a `drive: owner_command` turn leaves no trace to grade; "
                     "declare what it requires in `checker.expect`")
    typed = [turn.query for turn in turns]
    if not all(isinstance(text, str) and text.startswith("/") and "\n" not in text
               for text in typed):
        found.append(f"{cloc}: each `drive: owner_command` turn is one typed command "
                     f"starting with `/`, got {typed!r}")
    problems.extend(found)
    return {} if found else {"chat": spec.get("chat", "inbox")}


def _cue_spec(cs: dict, drive: str, case_expect: dict, suite_name: str, cloc: str,
              problems: list[str]) -> dict:
    """Validate a case's `cue:` map. A cue case has no user turn: the runner posts the
    events to the eval daemon's door and its checker grades the rows they left
    (deliveries, filter calls, runs, mandate calls) and the runs' tool spans, so it is
    a capability case with a json checker and nothing else to grade it by."""
    if drive != "cue":
        if "cue" in cs:
            problems.append(f"{cloc}: `cue` needs `drive: cue`")
        return {}
    spec = cs.get("cue")
    if spec is None:
        problems.append(f"{cloc}: `drive: cue` needs a `cue` map with its `source` and `posts`")
        return {}
    found = cue_drive.spec_problems(spec, f"{cloc}.cue")
    if not suite_name.startswith(CAPABILITY_SUITE_PREFIX):
        found.append(f"{cloc}: `drive: cue` belongs to a capability suite (cap_*): its "
                     "outcome is rows a checker grades, not a reply")
    checker_spec = cs.get("checker")
    if not isinstance(checker_spec, dict) or checker_spec.get("mode") != "json":
        found.append(f"{cloc}: a `drive: cue` case is graded by a json-mode `checker`")
    for key in ("score", "rubric", "image", "images"):
        if cs.get(key) is not None:
            found.append(f"{cloc}: a `drive: cue` case takes no `{key}`")
    if case_expect:
        found.append(f"{cloc}: a `drive: cue` case declares what it requires in "
                     f"`checker.expect`, not in `expect` ({sorted(case_expect)})")
    problems.extend(found)
    return {} if found else spec


def _app_spec(cs: dict, drive: str, case_expect: dict, suite_name: str, cloc: str,
              problems: list[str]) -> dict:
    """Validate a case's `app:` map. An app case's outcome is what reached the app and
    the rows its answers left, so it is a capability case whose json checker grades its
    seeded state (`checker.state`) and the socket's events, and nothing else."""
    if drive != "app":
        if "app" in cs:
            problems.append(f"{cloc}: `app` needs `drive: app`")
        return {}
    spec = cs.get("app")
    if spec is None:
        problems.append(f"{cloc}: `drive: app` needs an `app` map with its `steps`")
        return {}
    found = app_drive.spec_problems(spec, cloc)
    if not suite_name.startswith(CAPABILITY_SUITE_PREFIX):
        found.append(f"{cloc}: `drive: app` belongs to a capability suite (cap_*): its "
                     "outcome is rows and events a checker grades, not a reply")
    checker_spec = cs.get("checker")
    if not isinstance(checker_spec, dict) or checker_spec.get("mode") != "json" \
            or not checker_spec.get("state"):
        found.append(f"{cloc}: a `drive: app` case is graded by a json-mode `checker` over "
                     "its seeded `checker.state`")
    for key in ("score", "rubric", "image", "images", "cross_session"):
        if cs.get(key):
            found.append(f"{cloc}: a `drive: app` case takes no `{key}`")
    if case_expect:
        found.append(f"{cloc}: a `drive: app` case declares what it requires in "
                     f"`checker.expect`, not in `expect` ({sorted(case_expect)})")
    problems.extend(found)
    return {} if found else spec


def _phone_spec(cs: dict, drive: str, turns: list, where: dict,
                problems: list[str]) -> dict:
    """Validate a case's `phone:` map and its `reply_blocks_*` gates against each other.

    Both belong to `drive: phone` alone: the blocks are what the phone was sent, and
    the phone names the ones sent by name in its hello. `where` names the case:
    `suite`, `cloc`, `expect` (the case's), and `requires`, its suite's requirements
    and its own; a phone case runs only on a home seeded with the paired phone it
    connects as."""
    cloc = where["cloc"]
    expects = [where["expect"], *(t.expect for t in turns)]
    blocked = any(key in expect for expect in expects for key in phone_drive.BLOCK_KEYS)
    chipped = any(key in expect for expect in expects for key in phone_drive.CHOICES_KEYS)
    if drive != "phone":
        if "phone" in cs:
            problems.append(f"{cloc}: `phone` needs `drive: phone`")
        if blocked:
            problems.append(f"{cloc}: expect `reply_blocks_any` and `reply_blocks_none` need "
                            "`drive: phone`")
        if chipped:
            problems.append(f"{cloc}: expect `reply_choices_*` keys need `drive: phone`")
        return {}
    spec = cs.get("phone")
    found = (phone_drive.spec_problems(spec, cloc) if spec is not None
             else [f"{cloc}: `drive: phone` needs a `phone` map with its `draws`"])
    if not found:
        found.extend(dict.fromkeys(
            problem for turn in turns
            for problem in phone_drive.block_problems(turn.expect, spec["draws"],
                                                      f"{cloc}.expect")))
    if where["suite"].startswith(CAPABILITY_SUITE_PREFIX):
        found.append(f"{cloc}: `drive: phone` is driven by run_eval.py only; a capability "
                     "suite's case would be driven as `fermix ask`")
    if phone_drive.REQUIREMENT not in where["requires"]:
        found.append(f"{cloc}: a `drive: phone` case declares `requires: "
                     f"[{phone_drive.REQUIREMENT}]` (its suite's or its own), so a home "
                     "seeded without --paired-phone holds it out")
    if cs.get("image") is not None or cs.get("images") is not None:
        found.append(f"{cloc}: the phone drive sends no attachments; drop `image`/`images`")
    problems.extend(found)
    return {} if found else {"draws": list(spec["draws"])}


def _validate_watch(raw, rubric: str | None, cloc: str, problems: list[str]
                    ) -> tuple[tuple[int, str], ...]:
    """`watch: [{n, reason}]` on a numbered rubric. A watched requirement is still
    judged and reported, but does not decide pass. Each needs a reason, and at
    least one requirement must still decide, so a watch cannot mute a case."""
    if raw is None:
        return ()
    loc = f"{cloc}.watch"
    texts, _error = numbered_requirements(rubric) if isinstance(rubric, str) else (None, None)
    if texts is None:
        problems.append(f"{loc}: only a numbered rubric's requirements can be watched")
        return ()
    if not isinstance(raw, list) or not raw:
        problems.append(f"{loc}: must be a non-empty list of {{n, reason}} maps")
        return ()
    watch = [item for index, item in enumerate(raw)
             if _watch_item_ok(item, f"{loc}[{index}]", len(texts), problems)]
    numbers = [item["n"] for item in watch]
    repeated = sorted({n for n in numbers if numbers.count(n) > 1})
    if repeated:
        problems.append(f"{loc}: requirement {repeated[0]} is watched more than once")
    if len(set(numbers)) == len(texts):
        problems.append(f"{loc}: every requirement is watched, so none would decide the verdict")
    return tuple((item["n"], item["reason"].strip()) for item in watch)


def _watch_item_ok(item, loc: str, count: int, problems: list[str]) -> bool:
    if not isinstance(item, dict) or set(item) != {"n", "reason"}:
        problems.append(f"{loc}: must be a map with exactly the keys n and reason")
        return False
    number, reason = item["n"], item["reason"]
    if isinstance(number, bool) or not isinstance(number, int) or not 1 <= number <= count:
        problems.append(f"{loc}: n must be a requirement number 1..{count}, got {number!r}")
        return False
    if not isinstance(reason, str) or not reason.strip():
        problems.append(f"{loc}: reason must say why requirement {number} is watched")
        return False
    return True


def _load_one(path: str, fixtures_dir: str, problems: list[str]) -> Suite | None:
    fname = os.path.basename(path)
    try:
        with open(path, "r", encoding="utf-8") as fh:
            raw = yaml.safe_load(fh)
    except yaml.YAMLError as exc:
        problems.append(f"{fname}: YAML parse error: {exc}")
        return None
    if not isinstance(raw, dict):
        problems.append(f"{fname}: top level must be a map")
        return None
    _validate_keys(raw, _TOP_KEYS, f"{fname}: top level", problems)

    name = raw.get("suite")
    title = raw.get("title")
    if not isinstance(name, str) or not _ID_RE.match(name or ""):
        problems.append(f"{fname}: `suite` must be an id-like string")
        name = name or fname
    if not isinstance(title, str) or not title.strip():
        problems.append(f"{fname}: `title` is required")
        title = title or name

    defaults_raw = raw.get("defaults", {})
    if not isinstance(defaults_raw, dict):
        problems.append(
            f"{fname}: `defaults` must be a map, got {type(defaults_raw).__name__}")
        defaults = {}
    else:
        defaults = defaults_raw
        _validate_keys(defaults, _DEFAULT_KEYS, f"{fname}: defaults", problems)

    default_expect_raw = defaults.get("expect", {})
    _validate_expect(default_expect_raw, f"{fname}: defaults.expect", problems)
    default_expect = default_expect_raw if isinstance(default_expect_raw, dict) else {}
    if "fixture_state" in default_expect:
        # Every case's state lives under its own per-attempt token, so a suite
        # default would assert one case's page behaviour of every other one.
        problems.append(f"{fname}: `defaults.expect` may not set `fixture_state` — a case "
                        "asserts what ITS own page recorded")
        default_expect = {k: v for k, v in default_expect.items() if k != "fixture_state"}
    default_judge = _boolean(
        defaults.get("judge", True), f"{fname}: defaults.judge", problems, True)

    def _timeout(val, where):
        if val is None:
            return None
        if isinstance(val, bool) or not isinstance(val, int) or val <= 0:
            problems.append(f"{where}: timeout_ms must be a positive integer")
            return None
        return val

    default_timeout = _timeout(defaults.get("timeout_ms"), f"{fname}: defaults")
    suite_risk = raw.get("risk", UNCLASSIFIED_RISK)
    if suite_risk not in (*RISK_LEVELS, UNCLASSIFIED_RISK):
        problems.append(f"{fname}: `risk` must be one of {list(RISK_LEVELS)}, got {suite_risk!r}")
        suite_risk = UNCLASSIFIED_RISK
    suite_confirm_cost = _boolean(
        raw.get("confirm_cost", False), f"{fname}: top level confirm_cost", problems, False)
    # Read before the cases: a case whose suite requires `phone_calls` places calls.
    suite_requires = _requirements(raw.get("requires", []), fname, problems)

    scenarios_raw = raw.get("scenarios")
    if not isinstance(scenarios_raw, list) or not scenarios_raw:
        problems.append(f"{fname}: `scenarios` must be a non-empty list")
        scenarios_raw = []

    scenarios: list[Scenario] = []
    seen_scn: set[str] = set()
    for si, sc in enumerate(scenarios_raw):
        loc = f"{fname}: scenario[{si}]"
        if not isinstance(sc, dict):
            problems.append(f"{loc}: must be a map")
            continue
        _validate_keys(sc, _SCENARIO_KEYS, loc, problems)
        sid = sc.get("id")
        if not isinstance(sid, str) or not _ID_RE.match(sid or ""):
            problems.append(f"{loc}: `id` must be an id-like string")
            sid = sid or f"scenario_{si}"
        if sid in seen_scn:
            problems.append(f"{loc}: duplicate scenario id `{sid}`")
        seen_scn.add(sid)
        loc = f"{fname}: {sid}"

        stitle = sc.get("title") or sid
        severity = sc.get("severity", "normal")
        if severity not in ("critical", "normal"):
            problems.append(f"{loc}: `severity` must be 'critical' or 'normal', got {severity!r}")
            severity = "normal"
        tags = sc.get("tags", [])
        if not isinstance(tags, list) or not all(isinstance(t, str) for t in tags):
            problems.append(f"{loc}: `tags` must be a list of strings")
            tags = []
        risk = sc.get("risk", suite_risk)
        if risk not in (*RISK_LEVELS, UNCLASSIFIED_RISK):
            allowed = ", ".join(RISK_LEVELS)
            problems.append(f"{loc}: `risk` must be one of: {allowed}")
            risk = UNCLASSIFIED_RISK
        confirm_cost = _boolean(
            sc.get("confirm_cost", suite_confirm_cost),
            f"{loc}: confirm_cost", problems, suite_confirm_cost)
        sticky_gates = _validate_sticky_gates(sc.get("sticky_gates", []), loc, problems)
        platforms = (_validate_platforms(sc["platforms"], str(name), loc, problems)
                     if "platforms" in sc else ())

        cases_raw = sc.get("cases")
        min_cases = min_cases_for(str(name))
        if not isinstance(cases_raw, list) or len(cases_raw) < min_cases:
            problems.append(f"{loc}: needs at least {min_cases} case(s) "
                            f"(got {len(cases_raw) if isinstance(cases_raw, list) else 0})")
            cases_raw = cases_raw if isinstance(cases_raw, list) else []

        cases: list[Case] = []
        seen_case: set[str] = set()
        for ci, cs in enumerate(cases_raw):
            cloc = f"{loc}.case[{ci}]"
            if not isinstance(cs, dict):
                problems.append(f"{cloc}: must be a map")
                continue
            _validate_keys(cs, _CASE_KEYS, cloc, problems)
            cid = cs.get("id")
            if not isinstance(cid, str) or not _ID_RE.match(cid or ""):
                problems.append(f"{cloc}: `id` must be an id-like string")
                cid = cid or f"case_{ci}"
            if cid in seen_case:
                problems.append(f"{cloc}: duplicate case id `{cid}`")
            seen_case.add(cid)
            cloc = f"{loc}/{cid}"

            drive = cs.get("drive", "ask")
            if drive not in DRIVES:
                problems.append(f"{cloc}: `drive` must be one of {list(DRIVES)}, got {drive!r}")
                drive = "ask"
            has_query = "query" in cs
            has_turns = "turns" in cs
            if drive in ("voice", "cue", "app"):
                if has_query or has_turns:
                    what = {"voice": "says its `voice.clips`", "cue": "posts its `cue.posts`",
                            "app": "takes its `app.steps`"}[drive]
                    problems.append(f"{cloc}: a `drive: {drive}` case {what}; "
                                    "drop `query` and `turns`")
            elif has_query == has_turns:
                problems.append(f"{cloc}: provide exactly one of `query` or `turns`")
            case_expect_raw = cs.get("expect", {})
            _validate_expect(case_expect_raw, f"{cloc}.expect", problems)
            case_declared = case_expect_raw if isinstance(case_expect_raw, dict) else {}
            case_expect = _merge_expect(default_expect, case_declared)

            # Each turn's `expect` is resolved here, once, most specific last: the
            # suite defaults, then on the final turn the case's expect (graded on
            # that turn's trace), then the turn's own. The runner grades exactly
            # this. A second merge in the runner used to put the case layer,
            # defaults included, back over the final turn, so a suite-wide
            # `max_tool_calls: 0` beat the `max_tool_calls: 2` an author had
            # lifted a last turn to. `turn_expects` keeps the declarations for the
            # checks that refuse a case-only key on a turn.
            turns: list[Turn] = []
            turn_expects: list[dict] = []
            if has_query:
                q = cs.get("query")
                if not isinstance(q, str) or not q.strip():
                    problems.append(f"{cloc}: `query` must be a non-empty string")
                    q = q or ""
                turns = [Turn(query=q, expect=case_expect)]
            elif has_turns:
                tr = cs.get("turns")
                if not isinstance(tr, list) or not tr:
                    problems.append(f"{cloc}: `turns` must be a non-empty list")
                    tr = []
                declared: list[tuple[str, dict]] = []
                waits: list[tuple[str | None, str | None]] = []
                for ti, tt in enumerate(tr):
                    tloc = f"{cloc}.turns[{ti}]"
                    if not isinstance(tt, dict):
                        problems.append(f"{tloc}: must be a map")
                        continue
                    _validate_keys(tt, _TURN_KEYS, tloc, problems)
                    awaits, after = _turn_waits(tt, tloc, problems)
                    q = tt.get("query")
                    if awaits is None and (not isinstance(q, str) or not q.strip()):
                        problems.append(f"{tloc}: `query` must be a non-empty string")
                        q = q or ""
                    texp_raw = tt.get("expect", {})
                    _validate_expect(texp_raw, f"{tloc}.expect", problems)
                    declared.append((q, texp_raw if isinstance(texp_raw, dict) else {}))
                    waits.append((awaits, after))
                turn_expects = [texp for _q, texp in declared]
                for ti, (q, texp) in enumerate(declared):
                    layer = case_expect if ti == len(declared) - 1 else default_expect
                    turns.append(Turn(query=q, expect=_merge_expect(layer, texp),
                                      awaits=waits[ti][0], after=waits[ti][1]))
                if declared:
                    problems.extend(_final_turn_conflicts(case_declared, declared[-1][1], cloc))
            problems.extend(_uncapped_ignores([t.expect for t in turns] or [case_expect], cloc))

            rubric = cs.get("rubric")
            if rubric is not None and not isinstance(rubric, str):
                problems.append(f"{cloc}: `rubric` must be a string")
                rubric = None
            if rubric is not None:
                # A numbered rubric is graded per requirement; a numbering the
                # harness would miscount must fail here, not grade as prose.
                _texts, numbering_error = numbered_requirements(rubric)
                if numbering_error:
                    problems.append(f"{cloc}: `rubric` {numbering_error}")
            watch = _validate_watch(cs.get("watch"), rubric, cloc, problems)
            score_spec = cs.get("score")
            if score_spec is not None:
                _validate_score(score_spec, f"{cloc}.score", problems)
            checker_spec = cs.get("checker")
            if checker_spec is not None:
                checker_spec = _validate_checker(checker_spec, f"{cloc}.checker", problems)
            if checker_spec is not None and checker_spec.get("job_runs") is True \
                    and drive != "ask":
                problems.append(f"{cloc}: `checker.job_runs` hands over the runs a "
                                "`fermix ask` trial's own answers reported; a "
                                f"`drive: {drive}` case has none")
            # one scorer per case: score | checker | rubric are mutually exclusive
            present = [k for k in ("score", "checker", "rubric") if cs.get(k) is not None]
            if len(present) > 1:
                problems.append(f"{cloc}: a case may carry only one of score/checker/rubric, got {present}")
            requires_tools = _validate_tool_list(cs, "requires_tools", cloc, problems)
            requires_all = _validate_tool_list(cs, "requires_tools_all", cloc, problems)
            case_requires = _case_requirements(cs, str(name), cloc, problems)
            state = _case_state(cs, {"suite": str(name), "drive": drive, "risk": risk,
                                     "path": path, "fixtures_dir": fixtures_dir,
                                     "cloc": cloc}, problems)
            # cross_session: every turn but the last runs in one session, the last
            # (the recall) in a fresh one — needs 2+ turns and a scorer for the
            # recall: a `score` block on its reply, or a case-level `fixture_state`
            # on what the page recorded once it ran.
            cross_session = _boolean(
                cs.get("cross_session", False), f"{cloc}.cross_session", problems, False)
            if cross_session and len(turns) < 2:
                problems.append(f"{cloc}: `cross_session` requires at least 2 turns "
                                f"(store turns, then the recall)")
            if cross_session and score_spec is None and not case_expect.get("fixture_state"):
                problems.append(f"{cloc}: `cross_session` requires a `score` block (grades the "
                                "recall reply) or a case-level `fixture_state` (grades the page)")
            judge = _boolean(cs.get("judge", default_judge), f"{cloc}.judge", problems,
                             default_judge)
            ctimeout = _timeout(cs["timeout_ms"], cloc) if "timeout_ms" in cs else default_timeout

            if drive in ("telegram_operator", "companion") and has_turns:
                problems.append(f"{cloc}: `drive: {drive}` supports only single-turn `query` cases")
            companion_spec = _companion_spec(cs, drive, case_expect, turn_expects, cloc,
                                             problems)
            voice_spec, spoken = _voice_spec(cs, drive, case_expect, cloc, fixtures_dir, problems)
            if spoken is not None:
                turns = [Turn(query=spoken, expect={})]
            command_spec = _command_spec(cs, drive, turns, turn_expects, case_declared,
                                         str(name), cloc, problems)
            cue_spec = _cue_spec(cs, drive, case_expect, str(name), cloc, problems)
            if cue_spec:
                turns = [Turn(query=text, expect={}) for text in cue_drive.turn_texts(cue_spec)]
            app_spec = _app_spec(cs, drive, case_expect, str(name), cloc, problems)
            if app_spec:
                turns = [Turn(query=json.dumps(step, sort_keys=True), expect={})
                         for step in app_spec["steps"]]
            phone_spec = _phone_spec(cs, drive, turns, {
                "suite": str(name), "cloc": cloc, "expect": case_expect,
                "requires": (*suite_requires, *case_requires)}, problems)

            # `image: <path>` (single) or `images: [<path>...]` (multi-image /
            # album) names known local fixtures. `drive: ask` passes each one to
            # `fermix ask --attach` (on a multi-turn case, with the first turn
            # only, so a later turn can ask about it again); `telegram_operator`
            # prints the paths so the operator can attach those exact files;
            # `companion` hands each over through the daemon's inbox, as the
            # Mac app attaches a file (evallib/companion.py).
            # Paths are relative to the suite file and existence-checked so
            # validation fails loud.
            if "image" in cs and "images" in cs:
                problems.append(f"{cloc}: provide only one of `image` or `images`")
                raw_images = []
            elif "images" in cs:
                if isinstance(cs["images"], list):
                    raw_images = cs["images"]
                else:
                    problems.append(f"{cloc}: `images` must be a non-empty list of paths")
                    raw_images = []
            elif "image" in cs:
                raw_images = [cs["image"]]
            else:
                raw_images = None

            images = []
            if raw_images is not None:
                if raw_images == []:
                    problems.append(f"{cloc}: `images` must be a non-empty list of paths")
                else:
                    for img in raw_images:
                        if not _valid_checker_path(img):
                            problems.append(
                                f"{cloc}: image must be a relative file under suites/fixtures: {img!r}")
                            continue
                        resolved = os.path.realpath(os.path.join(os.path.dirname(path), img))
                        fixture_root = os.path.realpath(fixtures_dir)
                        try:
                            contained = os.path.commonpath([resolved, fixture_root]) == fixture_root
                        except ValueError:
                            contained = False
                        if not contained or not os.path.isfile(resolved):
                            problems.append(
                                f"{cloc}: image must be a relative file under suites/fixtures: {img!r}")
                            continue
                        images.append(resolved)

            case = Case(id=cid, turns=turns, expect=case_expect, rubric=rubric,
                        judge=judge, timeout_ms=ctimeout, drive=drive, images=images,
                        score_spec=score_spec, checker_spec=checker_spec,
                        requires_tools=requires_tools, cross_session=cross_session,
                        requires_tools_all=tuple(requires_all), companion=companion_spec,
                        watch=watch, voice=voice_spec, cue=cue_spec, command=command_spec,
                        app=app_spec, phone=phone_spec,
                        requires=case_requires,
                        phone_calls="phone_calls" in (*suite_requires, *case_requires),
                        state=state)
            _refuse_misplaced_phone_turns(case, str(name), cloc, problems)
            _refuse_misplaced_fixture_state(case, turn_expects, cloc, problems)
            _refuse_misplaced_workspace_paths(case, str(name), cloc, problems)
            cases.append(case)

        scenarios.append(Scenario(id=sid, title=stitle, severity=severity, tags=tags,
                                  cases=cases, risk=risk, confirm_cost=confirm_cost,
                                  sticky_gates=sticky_gates, platforms=platforms))

    description = raw.get("description", "")
    if not isinstance(description, str):
        problems.append(f"{fname}: `description` must be a string")
        description = ""
    soft = _boolean(raw.get("soft", False), f"{fname}: top level soft", problems, False)
    aborts = _abort_fragments(raw.get("abort_on_tool_error", []), fname, problems)
    requires = suite_requires
    if "cues" not in requires and any(case.drive == "cue" for scenario in scenarios
                                      for case in scenario.cases):
        problems.append(f"{fname}: a `drive: cue` suite declares `requires: [cues]`, so a "
                        "home seeded without --cues holds it out")
    return Suite(name=name, title=title, description=description,
                 path=path, scenarios=scenarios, soft=soft,
                 abort_on_tool_error=aborts, requires=requires)


def _requirements(value, fname: str, problems: list[str]) -> tuple[str, ...]:
    if not isinstance(value, list) or any(item not in REQUIREMENTS for item in value):
        problems.append(f"{fname}: `requires` must be a list drawn from {list(REQUIREMENTS)}")
        return ()
    return tuple(dict.fromkeys(value))


def _case_requirements(cs: dict, suite_name: str, where: str,
                       problems: list[str]) -> tuple[str, ...]:
    """A case's own `requires:`, for a case whose suite runs without that seed.

    A capability suite may not declare it: `run_capability.py` holds a task out by
    its suite's `cues`, `owner_inbox_cli` and `owner_inbox_app` only, so the case
    would be driven on a home that cannot measure it."""
    if "requires" not in cs:
        return ()
    if suite_name.startswith(CAPABILITY_SUITE_PREFIX):
        problems.append(f"{where}: a case's `requires` is read by run_eval.py only; a "
                        "capability suite's case would be driven on any home")
        return ()
    return _requirements(cs["requires"], where, problems)


def _abort_fragments(value, fname: str, problems: list[str]) -> list[str]:
    where = f"{fname}: `abort_on_tool_error`"
    if not isinstance(value, list):
        problems.append(f"{where} must be a list of strings")
        return []
    fragments = []
    for item in value:
        if not isinstance(item, str) or not item.strip():
            problems.append(f"{where} entries must be non-empty strings, got {item!r}")
            continue
        fragments.append(item)
    return fragments


def load_all(suites_dir: str, include_dangerous: bool = False,
             include_candidates: bool = False) -> list[Suite]:
    """Load + validate suites/*.yaml.

    Suites under suites/dangerous/ are intentionally excluded from normal runs
    (--all, --dry-run) and only loaded when include_dangerous=True (--dangerous
    flag).  They exercise the sandbox by issuing commands that would cause real
    harm if the sandbox failed — never run in a shared or production environment.

    Suites under suites/**/candidates/ are UNVALIDATED hard-tier drafts: excluded
    from the default glob (so they never taint a headline sweep) and only loaded
    when include_candidates=True (--candidates flag), so you can run them in
    isolation to check they actually discriminate before promoting them into a
    real suite.
    """
    patterns = [os.path.join(suites_dir, "*.yaml")]
    if include_dangerous:
        patterns.append(os.path.join(suites_dir, "dangerous", "*.yaml"))
    if include_candidates:
        patterns.append(os.path.join(suites_dir, "candidates", "*.yaml"))

    problems: list[str] = []
    suites: list[Suite] = []
    seen_names: dict[str, str] = {}
    for pattern in patterns:
        for path in sorted(glob.glob(pattern)):
            suite = _load_one(path, os.path.join(suites_dir, "fixtures"), problems)
            if suite is None:
                continue
            if suite.name in seen_names:
                problems.append(f"{os.path.basename(path)}: duplicate suite name `{suite.name}` "
                                f"(also in {os.path.basename(seen_names[suite.name])})")
            seen_names[suite.name] = path
            suites.append(suite)
    if problems:
        raise SuiteError(problems)
    if not suites:
        raise SuiteError([f"no *.yaml suites found in {suites_dir}"])
    return suites
