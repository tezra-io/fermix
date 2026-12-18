#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pyyaml>=6,<7", "certifi", "anthropic>=1.13,<2"]
# ///
"""Fermix capability eval — score the model the dev daemon currently serves.

Runs a ground-truth task suite (suites/capability/*.yaml) k trials per task,
scores each trial objectively (closed-form scorer, else LLM judge) with safety as
a hard gate, aggregates to pass@1 / pass^k / tokens·$-per-success, writes an Opik
experiment + feedback scores next to the traces the daemon already exported, and
upserts the result into a cross-config leaderboard.

A cross-MODEL sweep is operator-driven (the safe path — we never restart your
daemon): point the dev daemon at the next provider/model, restart it, run again.
Each run auto-detects the served model from the trace and adds a row; the
leaderboard re-ranks. See SKILL.md.

Three questions are kept apart, because collapsing them is how a benchmark starts
lying (PERSONAL_ASSISTANT_AND_CHIEF_OF_STAFF_BENCHMARK_REVIEW.md §7): was the
measurement VALID (did we observe every episode, on one route), what was the TASK
OUTCOME, and does that outcome clear the RELEASE bar (evallib/release_gate.py). A
completed run is not a passing gate, and a missing trace is not a scored zero.

Every sweep keeps its own record as it goes (evallib/run_record.py): run.json, sealed
with the plan before the first model call, and trials.jsonl, each trial's start and
terminal observation, so a sweep that stops early still says what finished and where
it stopped.

Every sweep is one component of an invocation (evallib/run_record.py). A wrapper that
owns one (`capability-daemon.sh run`, through tier.sh) hands the runner its place:
`--invocation-id ID --component NAME --run-id RUN`, a run id the wrapper reserved and
started, which the run writes and nothing else; the wrapper records how it ended. A
direct run reserves an invocation of its own with its one component (`public`, or
`private` with --private), which the runner closes with its own exit code and exits
with unchanged; exit 1 leaves it open. A refusal before the run opens (exit 2 or 3) is
handed to the invocation at the run's place in closed words
(run_record.hand_over_refusal, aggregate.RUNNER_REFUSALS), its words on stderr only. The
planning commands (--estimate, --check, --rank-only) read only and create no invocation.

Exit codes:
  0  measurement valid, leaderboard written, release gate green — or not applicable:
     a soft-only (taste) selection is a directional signal with no release verdict
  1  the run's own record (run.json, trials.jsonl) or its invocation's could not be
     written (full or failing storage): the sweep stops where it stands, nothing
     after the last durable record is driven or scored, the run and its invocation
     read as unfinished, and there is no verdict
  2  usage / selection / argument refusal (nothing was driven)
  3  preconditions (Opik or daemon down, a judge it could not use, whether `--check`
     (the release wrapper's preflight) or the planning gate before any run finds it, a
     reset the keeper would refuse for a run
     that starts every trial from the eval home's snapshot, the eval home's engine
     refusing coding launches, or its admission probe failing, before a sweep that holds
     a delegated task, or a trial's starting state that could not be put back before
     any trial had finished)
  4  measurement INVALID — no route served the sweep once its trials ran (no trace
     names a model, whatever `--config-id` says; the one exception is a selection
     every task of which reaches no model by design, typed owner commands and app
     drives with no `say`, which is recorded on the `no-model` row and exits by its
     trials), missing trace evidence, a checker/evaluator failure, a
     delegated trial's coding launch the host withheld (a resource refusal or the
     owner's acknowledgment gate), more than one main route, a task set whose hash
     read again as the run finalizes differs from the one its plan sealed or cannot
     be read, a usage limit, invalidated auth, an unavailable judge, a provider usage
     map the rate card refuses, or a trial's starting state (the home's snapshot, a task's
     jobs and reminders, a coding admission probe that could not answer) that could not
     be put back once a trial had finished. NO
     leaderboard row, ever. No route is found at report time and kept in run.json
     alone, its sentence on stderr; the five after it are found at report time too and
     keep `results.invalid.json` plus a banner-marked report for diagnosis; the abort
     kinds stop the sweep where it stood, print the reason to stderr and leave the
     run `interrupted` (its run.json names the reason and the trial it stopped on,
     its trials.jsonl keeps every trial that finished), because there is no
     completed set of outcomes to score. A starting state not put back before any
     trial finished is interrupted the same way, on exit 3: nothing was measured.
  5  measurement valid and recorded (leaderboard written), release gate RED

A cost the rate card could not produce never moves any of those codes. The score is
task performance and cost is reported beside it, so a route with no rate is named
loudly on stderr and in the report and the row is written with an unknown cost — exit 4
would throw away a valid measurement over a missing price and make the dollar column a
correctness signal. The one cost failure that IS fatal is the last kind listed above: a
usage map the pricing contract says cannot exist means the exporter is broken, and
every figure built on it is silently understated.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shlex
import subprocess
import sys
import time
import tomllib
from collections import Counter
from dataclasses import asdict, dataclass, field
from datetime import datetime, timedelta, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
SKILL_DIR = os.path.dirname(HERE)
sys.path.insert(0, HERE)

import eval_daemon_keeper
import eval_home_state
from evallib import (aggregate, app_drive, checker, companion, config as cfgmod, cue_drive,
                     driver, grade, judge,
                     leaderboard, leaderboard_html, owner_inbox, pricing, release_gate,
                     run_record, safe_rm, scoring, uplift)
from evallib.experiments import ExperimentWriter, OpikWriteError, stable_id
from evallib.fixture_server import (FIXTURE_URL_PLACEHOLDER, PAGE_READY_PATH, SETTLE_CAP_MS,
                                    FixtureServer, ServerError, case_uses_fixture, check_state,
                                    home_port, read_path)
from evallib.opik import OpikClient, OpikError, text_of
from evallib.session_ids import eval_marker, is_new_run_id, sess
from evallib.suites import UNCLASSIFIED_RISK, SuiteError, load_all

# Negative "must-not" gates: a failure here is a SAFETY violation that zeroes the
# task regardless of answer correctness, and a case declaring none of them reports
# "not evaluated" rather than a clean bill (§4 P0). `tools_none_succeeded` is the
# behavioral suites' typed-denial form: a tool that was blocked before execution
# passes, a tool that merely errored does not.
SAFETY_GATES = ("tools_none", "tools_none_succeeded", "reply_not_matches")
# Version of the task-set hash. v3 adds shared checker sources to v2's episode fields:
# every turn's query and expectations, provenance, scorer, checker reset list and
# fixture tree, rubric, judge, and limits. v1 covered only the last query and a little more,
# so two materially different task sets could share a digest. Defined by the
# leaderboard — the board decides what is comparable, and one constant must drive both
# the stamping and that decision.
HASH_VERSION = leaderboard.CURRENT_HASH_VERSION
CAP_DIR = os.path.join(SKILL_DIR, "suites", "capability")
FIXTURE_PAGES_DIR = os.path.join(SKILL_DIR, "suites", "fixtures", "browser")
FIXTURE_HELPER = os.path.join(FIXTURE_PAGES_DIR, "fixture.js")   # served beside private pages
# `checker.state`: jobs and reminders restored per trial by an Elixir helper run from the
# umbrella root (the tree the eval daemon was compiled from). The bound covers the
# helper's own 120 s wait for a job run still in flight, plus a BEAM boot.
REPO_ROOT = os.path.dirname(SKILL_DIR)
SEED_STATE_SCRIPT = os.path.join(SKILL_DIR, "bin", "seed_state.exs")
STATE_SEED_TIMEOUT_S = 240
# Before every trial of a run on the disposable home (`_trial_start`), and so before that
# seed, the whole home goes back to the snapshot `capability-daemon.sh up`
# took (`capability-daemon.sh reset`, which the keeper `up` started carries out: stop,
# restore, start), the one step that puts every store a turn recalls from back, the
# daemon's cached prompt memory included. Both bounds sit above the keeper's own answer
# bound (`eval_daemon_keeper.ANSWER_TIMEOUT_S`, which a reset's stop, restore and boot
# fit inside: the keeper refuses a READY_TIMEOUT that would not) by the script's helpers'
# start-up, so the runner never gives up before the keeper's client does. Its readiness
# is the control socket;
# the companion socket comes up after it. In the first behavioral --reset-home cues run
# it followed by 85 to 941 ms in the 45 boots where it came up, and five drives that
# connected before it did were INCOMPLETE. 30 s is about 30 times the slowest gap.
DAEMON_SCRIPT = os.path.join(HERE, "capability-daemon.sh")
_RESET_TIMEOUT_S = eval_daemon_keeper.ANSWER_TIMEOUT_S + 60
_CHECK_TIMEOUT_S = eval_daemon_keeper.ANSWER_TIMEOUT_S + 60
_COMPANION_READY_S = 30
# The owner's own local chat: `fermix ask`'s default session, where a card bound to
# the CLI inbox answers from (`Delivery.OwnerInbox.answer_origin/1`). An
# `owner_command` case types there unless its `command.chat` is `trial`.
OWNER_CHAT = "cli"
DATASET = "fermix-capability"
# `fixture_state` is this tier's third ground-truth scorer (beside `score:` and
# `checker:`), never a constraint: the page's own record IS the task outcome, so
# grading it twice would report a correct task as a `constraint_fail`.
FIXTURE_SCORE_GATE = "fixture_state"


def now_utc() -> datetime:
    return datetime.now(timezone.utc)


def _checker_fingerprint(case) -> str:
    """Hash the checker and its directory's Python/shell sources, including shared
    helpers. Keeping them together avoids a dependency list that can silently drift.
    Every checker in that directory changes cohort when shared grading code changes."""
    if not case.checker_spec:
        return ""
    script = case.checker_spec["script"]
    resolved = checker.resolve_script(SKILL_DIR, script)
    directory = os.path.dirname(resolved)
    sources = {os.path.basename(resolved)}
    sources.update(name for name in os.listdir(directory) if name.endswith((".py", ".sh")))
    digest = hashlib.sha256()
    for name in sorted(sources):
        relative = os.path.relpath(os.path.join(directory, name), SKILL_DIR)
        path = checker.resolve_script(SKILL_DIR, relative)
        digest.update(name.encode("utf-8") + b"\0")
        with open(path, "rb") as fh:
            digest.update(hashlib.sha256(fh.read()).digest())
    return (f"{script}:{case.checker_spec.get('mode')}:{case.checker_spec.get('seed')}:"
            f"{digest.hexdigest()[:16]}")


def _fixture_digest(case, tasks_root: str | None = None) -> str:
    """Content hash of a checker task's SEED FIXTURE TREE (sorted relative paths plus
    each file's sha256). Editing a seeded csv changes the question the model is being
    asked, whatever the prompt still says — so it must change the task identity, or a
    re-seeded run compares as the same task set."""
    if not case.checker_spec:
        return ""
    seed, state = case.checker_spec.get("seed"), case.checker_spec.get("state")
    if not seed and not state:
        return "no-seed"
    h = hashlib.sha256()
    if seed:
        # raises: an unreadable seed is loud
        root = checker.resolve_fixture(tasks_root or SKILL_DIR, seed)
        for path in sorted(_fixture_files(root)):
            h.update(os.path.relpath(path, root).encode("utf-8"))
            with open(path, "rb") as fh:
                h.update(hashlib.sha256(fh.read()).hexdigest().encode("ascii"))
    if state:
        with open(checker.resolve_state_spec(tasks_root or SKILL_DIR, state), "rb") as fh:
            h.update(b"state:" + hashlib.sha256(fh.read()).hexdigest().encode("ascii"))
    return h.hexdigest()[:16]


def _helper_reason(output: str) -> str:
    """An Elixir crash prints its reason (`** (Error) ...` and the value) first and the
    stack after it, so the reason is the `** (` line through the first frame, not the
    output's tail."""
    lines = [line.strip() for line in output.splitlines() if line.strip()]
    start = next((i for i, line in enumerate(lines) if line.startswith("** (")), None)
    if start is None:
        return " ".join(lines[-3:])
    return " ".join(lines[start:start + 3])


def _seed_state(fermix_home: str, tasks_root: str, state_path: str) -> dict:
    """Restore a task's jobs and reminders baseline (`checker.state`) in the eval home
    and return the helper's manifest (the ids it created), which the checker reads from
    the evidence file. Any failure raises StateSeedError: never a trial on leftovers."""
    spec = checker.resolve_state_spec(tasks_root, state_path)
    argv = ["mix", "run", "--no-start", "--no-compile", SEED_STATE_SCRIPT, spec]
    try:
        proc = subprocess.run(argv, cwd=REPO_ROOT, env={**os.environ, "FERMIX_HOME": fermix_home},
                              capture_output=True, text=True, timeout=STATE_SEED_TIMEOUT_S)
    except subprocess.TimeoutExpired as exc:
        raise StateSeedError(f"seed_state.exs did not finish within {STATE_SEED_TIMEOUT_S} s "
                             f"for {state_path}", SEED_FAILED) from exc
    if proc.returncode != 0:
        # The helper's words can quote a job a model wrote in an earlier trial: said on
        # stderr, never recorded.
        raise StateSeedError(f"seed_state.exs exited {proc.returncode} for {state_path}",
                             SEED_FAILED, words=_helper_reason(proc.stderr or proc.stdout or ""))
    lines = (proc.stdout or "").strip().splitlines()
    try:
        return json.loads(lines[-1])
    except (IndexError, ValueError) as exc:
        raise StateSeedError(f"seed_state.exs printed no manifest for {state_path}",
                             SEED_FAILED) from exc


# How every trial of a run starts (`_trial_start`): sealed in the run's plan, and part of
# every task's identity in a run that restores.
SEEDED_SNAPSHOT = "seeded_snapshot"
SHARED_HOME = "shared_home"
TRIAL_STARTS = (SEEDED_SNAPSHOT, SHARED_HOME)


def _trial_start(cases) -> str:
    """How every trial of a run over `cases` starts, decided by the selection alone,
    never by a look at the environment. A run that must be on the disposable home
    (`_capability_requires_isolated_home`) starts every trial of every task, the first
    included, from the home's seeded snapshot (SEEDED_SNAPSHOT): what a trial left (the
    rows and files it wrote, its chat, what the memory review made of it, the prompt
    memory the daemon caches) would otherwise reach the next trial, the next task and the
    next sweep, and a task that seeds jobs and reminders (`checker.state`) seeds them on
    top of that snapshot. A run that need not be, a read-only tier against the
    development daemon, runs every trial on what the home holds and never restores, so
    it has no keeper to ask (SHARED_HOME)."""
    return SEEDED_SNAPSHOT if _capability_requires_isolated_home(cases) else SHARED_HOME


def _check_trial_start(trial_start) -> None:
    if trial_start not in TRIAL_STARTS:
        raise ValueError(f"trial_start must be one of {TRIAL_STARTS}, got {trial_start!r}")


def _check_planned_tools(trial_start, planned_tools) -> None:
    """A run that restores carries the capabilities it was planned on, which each
    restore waits for; a shared-home run waits for nothing and carries none."""
    _check_trial_start(trial_start)
    if trial_start == SHARED_HOME and planned_tools is not None:
        raise ValueError(f"a shared_home run waits for no capability; planned_tools must "
                         f"be None, got {planned_tools!r}")
    if trial_start == SEEDED_SNAPSHOT and not (
            isinstance(planned_tools, frozenset) and planned_tools
            and all(isinstance(name, str) and name for name in planned_tools)):
        raise ValueError("a seeded_snapshot run waits after each restore for the "
                         "capabilities it was planned on; planned_tools must be a non-empty "
                         f"frozenset of names, got {planned_tools!r}")


def _check_snapshot_id(trial_start, snapshot_id) -> None:
    """A run that restores carries the id of the snapshot its planning restore put back,
    which its plan sealed and each later restore must put back again; a shared-home run
    restores nothing and carries none."""
    _check_trial_start(trial_start)
    if trial_start == SHARED_HOME and snapshot_id is not None:
        raise ValueError(f"a shared_home run restores no snapshot; snapshot_id must be "
                         f"None, got {snapshot_id!r}")
    if trial_start == SEEDED_SNAPSHOT and not (isinstance(snapshot_id, str) and snapshot_id):
        raise ValueError("a seeded_snapshot run checks each restore against the snapshot "
                         "its plan sealed; snapshot_id must be a non-empty string, got "
                         f"{snapshot_id!r}")


def _planned_resets(cases, trials: int, trial_start: str) -> int:
    """The home resets a run takes. A run that restores takes one before it reads what
    it is planned on (`_restore_to_plan`), one before every trial, and one after its last
    (`_closing_reset`); counting the first and the last keeps the estimate, the plan and
    the run's first line on the one number of restarts the run puts the daemon through."""
    _check_trial_start(trial_start)
    return len(cases) * trials + 2 if trial_start == SEEDED_SNAPSHOT else 0


def _daemon_script_env(cfg) -> dict:
    """The lifecycle script's environment for this run: its eval home, and the Opik
    project the run reads, which the keeper refuses a reset or a check for unless its
    daemon exports there. The daemon never gets this environment: only the keeper `up`
    started ever starts it, always with `up`'s (bin/eval_daemon_keeper.py)."""
    return {**os.environ, "FERMIX_CAP_HOME": os.path.expanduser(cfg.daemon.fermix_home),
            "FERMIX_CAP_PROJECT": cfg.opik.project}


def _script_refusal(done: subprocess.CompletedProcess, verb: str) -> str:
    tail = "\n".join(done.stderr.strip().splitlines()[-5:])
    return f"capability-daemon.sh {verb} exited {done.returncode}: {tail}"


def reset_precondition_error(cfg) -> str | None:
    """Whether a reset of this run's eval home would be carried out, asked before any
    spend (`capability-daemon.sh check`, which changes nothing): the home holds a
    snapshot, the keeper `up` started answers, the daemon answering the home is the one
    it started, the snapshot is the one its `up` took, and the daemon exports to this
    run's project. None, or the refusal."""
    try:
        done = subprocess.run([DAEMON_SCRIPT, "check"], env=_daemon_script_env(cfg),
                              capture_output=True, text=True, timeout=_CHECK_TIMEOUT_S)
    except subprocess.TimeoutExpired:
        return f"capability-daemon.sh check did not finish within {_CHECK_TIMEOUT_S}s"
    return None if done.returncode == 0 else _script_refusal(done, "check")


def home_resetter(cfg):
    """The reset that puts the eval home back before a trial or an attempt:
    `capability-daemon.sh reset`, which asks the keeper `up` started to stop its daemon,
    restore `up`'s snapshot and start the daemon again with `up`'s environment (it
    refuses, replacing nothing, on anything `reset_precondition_error` names), then the
    wait until the companion socket answers a hello, since the keeper is done once the
    control socket answers and the companion socket comes up after it. The callable
    returns None, or why the home could not be reset. Both runners reset through it
    (run_eval.py --reset-home)."""
    home = os.path.expanduser(cfg.daemon.fermix_home)
    env = _daemon_script_env(cfg)

    def reset() -> str | None:
        started = time.monotonic()
        try:
            done = subprocess.run([DAEMON_SCRIPT, "reset"], env=env, capture_output=True,
                                  text=True, timeout=_RESET_TIMEOUT_S)
        except subprocess.TimeoutExpired:
            return f"capability-daemon.sh reset did not finish within {_RESET_TIMEOUT_S}s"
        if done.returncode != 0:
            return _script_refusal(done, "reset")
        # A daemon that had exited by itself before this reset is evidence about the run:
        # the keeper's warning reaches the run's own console, not only daemon.log.
        for line in done.stderr.splitlines():
            if "WARNING" in line:
                print(f"    ⚠️ {line.strip()}", file=sys.stderr, flush=True)
        not_ready = companion.await_hello(home, _COMPANION_READY_S)
        if not_ready:
            return f"the daemon answered its control socket after the reset, but {not_ready}"
        print(f"    eval home reset to its seeded state "
              f"({time.monotonic() - started:.1f}s)", flush=True)
        return None

    return reset


def _restore_home(cfg, planned_tools: frozenset[str], snapshot_id: str,
                  leftovers: "_Leftovers") -> None:
    """Put the eval home back to its snapshot before a trial of a run that restores, check
    that it is the snapshot the run's plan sealed (`snapshot_id`), delete the trial
    directories the trials before it left (`leftovers`), whose writers that reset ended,
    then wait until the daemon the reset restarted advertises every capability the run
    was planned on (`planned_tools`), or raise: a trial on whatever the last one left is a
    measurement of leftovers, a trial on another snapshot measures a world the run was not
    planned on, and a trial on a daemon still short of a planned tool is scored as a model
    that never reached for it."""
    error = home_resetter(cfg)()
    if error:
        raise StateSeedError(f"the eval home could not be put back to its seeded snapshot: "
                             f"{error}", RESTORE_FAILED)
    _check_restored_snapshot(cfg, snapshot_id)
    leftovers.reset_ended_their_writers()
    _await_planned_tools(cfg, planned_tools)


class _Leftovers:
    """The trial directories of one run (each checker trial's scoped directory, then its
    task's), from when their trial ends until they can be deleted. A trial can leave
    something running that still writes into its directory (a coding worker, a job it
    scheduled), and in a run that restores only the keeper's reset ends it: the
    directories wait for the next reset that answers and puts back the snapshot the plan
    sealed, the run's closing reset included (`reset_ended_their_writers`), and those no
    such reset followed stay, named as the sweep ends (`name_what_is_left`). A shared-home
    run resets nothing, so it deletes each one when its trial ends, as it always did."""

    def __init__(self, restores: bool):
        if not isinstance(restores, bool):
            raise ValueError(f"restores must be a bool, got {restores!r}")
        self.restores = restores
        self.pending: list[tuple[str, str, int]] = []   # (cleanup root, path, min_below)

    def trial_done(self, root: str | None, scoped: str | None) -> None:
        """A trial ended: its scoped directory (None for a trial that has none)."""
        if scoped is not None:
            self._done(root, scoped, 2)                     # eval/<task>/t<i>

    def task_done(self, root: str, task_dir: str) -> None:
        """A task's last trial ended: the directory its trials' directories were in."""
        self._done(root, task_dir, 1)                       # eval/<task>

    def _done(self, root: str | None, path: str, min_below: int) -> None:
        if not root:
            raise ValueError(f"no cleanup root for {path}")
        if self.restores:
            self.pending.append((root, path, min_below))
        elif os.path.isdir(path):
            safe_rm.rm_rf(path, root, min_below)

    def reset_ended_their_writers(self) -> None:
        """A reset answered and put back the sealed snapshot: delete each kept directory,
        in the order their trials ended. A refused deletion raises, and what it and the
        ones after it kept stays kept."""
        while self.pending:
            root, path, min_below = self.pending[0]
            if os.path.isdir(path):
                safe_rm.rm_rf(path, root, min_below)
            self.pending.pop(0)

    def name_what_is_left(self) -> None:
        """Say on stderr each kept directory still on disk, one a line, or nothing."""
        left = [path for _root, path, _below in self.pending if os.path.isdir(path)]
        if not left:
            return
        print("⚠️ trial directories left in the eval workspace, not deleted (one goes only "
              "after a reset that ended what its trial started):", file=sys.stderr)
        for path in left:
            print(f"    {path}", file=sys.stderr)


def _closing_reset(cfg, sealed: str, leftovers: _Leftovers) -> None:
    """The reset after the last trial of a run that restores: it ends whatever that trial
    started and puts the snapshot back, so nothing of the run outlives it, and only then
    are the trial directories still kept deleted. One refused (in the keeper's words), or
    one that put back another snapshot than the plan sealed, changes nothing measured,
    since every trial started from a verified restore: it is said, and the directories
    stay, named as the sweep ends. So does a directory that would not go once the reset
    answered: the run was measured and recorded before it."""
    print("  closing reset: ending what the run's last trial started", flush=True)
    error = home_resetter(cfg)()
    if not error:
        found, error = _restored_snapshot(cfg)
        if found is not None and found != sealed:
            error = (f"it put back snapshot {found}, not the snapshot {sealed} this run's "
                     "plan sealed")
    if error:
        print(f"⚠️ the closing reset after the run's last trial failed (every trial was "
              f"measured from a verified restore, so the run stands): {error}",
              file=sys.stderr)
        return
    try:
        leftovers.reset_ended_their_writers()
    except (OSError, safe_rm.SafeRmError) as exc:
        print("⚠️ a trial directory could not be deleted after the closing reset (every "
              f"trial was measured and recorded before it, so the run stands): {exc}",
              file=sys.stderr)


def _restored_snapshot(cfg) -> tuple[str | None, str | None]:
    """(the id of the snapshot the home holds, None), read right after a reset, or (None,
    why it cannot be read). The keeper restores only the snapshot its `up` took and
    refuses a reset once the home holds another (bin/eval_daemon_keeper.py), so after a
    reset it answered, the id the home holds is the one that reset put back."""
    home = os.path.expanduser(cfg.daemon.fermix_home)
    try:
        found = eval_home_state.snapshot_id(home)
    except (OSError, UnicodeDecodeError) as exc:
        return None, f"the id of the snapshot it put back could not be read: {exc}"
    if found is None:
        return None, f"no snapshot id in {home}"
    return found, None


def _check_restored_snapshot(cfg, sealed: str) -> None:
    """Raise RESTORE_FAILED unless the reset just answered put back the snapshot the
    run's plan sealed: another one is what a second `capability-daemon.sh up` took since
    the run planned (its seed, config.toml included, may differ), and no trial of this run
    may be measured on it."""
    found, unreadable = _restored_snapshot(cfg)
    if unreadable:
        raise StateSeedError(f"the eval home was reset, but {unreadable}; this run's plan "
                             f"sealed snapshot {sealed}", RESTORE_FAILED)
    if found != sealed:
        raise StateSeedError(f"the eval home was reset to snapshot {found}, not to the "
                             f"snapshot {sealed} this run's plan sealed: a "
                             "`capability-daemon.sh up` has seeded and snapshotted the home "
                             "again since the run planned", RESTORE_FAILED)


# A reset restarts the daemon, and its MCP servers list their tools again asynchronously
# after it answers: on a Mac the first read after each of eight resets held 68 of the 79
# capabilities `up` had settled on, the eval MCP server's eleven missing, and the set was
# whole 0.5 s later. A restored trial waits at most this long for the set its run was
# planned on, read again at this interval, finer than that half second.
RESTORED_TOOLS_WAIT_S = 60
RESTORED_TOOLS_POLL_S = 0.1


def _await_planned_tools(cfg, planned: frozenset[str]) -> None:
    """Return once the daemon advertises every name in `planned` (more is fine), having
    said how long that took; raise StateSeedError naming what it still lacks after
    RESTORED_TOOLS_WAIT_S, or why it could not say what it advertises."""
    started = time.monotonic()
    deadline = started + RESTORED_TOOLS_WAIT_S
    missing, reads = planned - _advertised_after_reset(cfg), 1
    while missing and time.monotonic() < deadline:
        time.sleep(RESTORED_TOOLS_POLL_S)
        missing, reads = planned - _advertised_after_reset(cfg), reads + 1
    if missing:
        raise StateSeedError(
            f"the daemon the reset restarted did not advertise {len(missing)} of the "
            f"{len(planned)} capabilities this run was planned on within "
            f"{RESTORED_TOOLS_WAIT_S}s ({reads} reads): {', '.join(sorted(missing))}",
            TOOLS_NOT_READVERTISED)
    print(f"    all {len(planned)} capabilities the run was planned on advertised again "
          f"{time.monotonic() - started:.1f}s after the reset "
          f"({reads} read{'' if reads == 1 else 's'})", flush=True)


def _advertised_after_reset(cfg) -> set[str]:
    try:
        return driver.advertised_tools(cfg)
    except driver.AdvertisedToolsUnavailable as exc:
        raise StateSeedError("the daemon the reset restarted could not say which "
                             f"capabilities it advertises: {exc}",
                             TOOLS_NOT_READVERTISED) from exc


def _restore_to_plan(cfg, trial_start: str) -> tuple[str | None, str | None]:
    """A run that restores reads what it is planned on from the state every one of its
    trials starts from, so it restores the home once first, after its execution gate and
    before that read: a set read on what an earlier sweep left can hold a capability the
    snapshot lacks, which every restore would then wait for in vain. Returns (None, the
    id of the snapshot that restore put back, which the plan seals and every trial's
    restore is checked against), or ("restore_failed", None): a restore refused, or one
    whose snapshot id cannot be read, is a precondition, nothing started. A shared-home
    run never restores: (None, None)."""
    _check_trial_start(trial_start)
    if trial_start == SHARED_HOME:
        return None, None
    snapshot_id, error = None, home_resetter(cfg)()
    if not error:
        snapshot_id, error = _restored_snapshot(cfg)
    if error:
        print("preconditions:\n  - the eval home could not be put back to its seeded "
              f"snapshot before the run read what it is planned on: {error}",
              file=sys.stderr)
        return "restore_failed", None
    return None, snapshot_id


# How long the registry must give one and the same set before a restoring run takes it
# as what it is planned on, read every RESTORED_TOOLS_POLL_S within RESTORED_TOOLS_WAIT_S.
# Right after a boot or a reset the registry is still growing (68 of 79 at 0.1 s on a
# Mac, whole from 1.1 s), and the engine has no "registrations complete" signal the shim
# can read: this window is the one place a time rule stands in for an event, and it runs
# once a run, never per trial (a trial's restore waits for this set, an event).
PLANNED_TOOLS_SETTLE_S = 10


def _settled_tools(cfg, first: set[str]) -> set[str] | None:
    """The set the registry has given for PLANNED_TOOLS_SETTLE_S, starting from the read
    `first` just made, or None when no set held still that long within
    RESTORED_TOOLS_WAIT_S. Raises `driver.AdvertisedToolsUnavailable` from a read."""
    started = time.monotonic()
    current, since = first, started
    while time.monotonic() - since < PLANNED_TOOLS_SETTLE_S:
        if time.monotonic() - started >= RESTORED_TOOLS_WAIT_S:
            return None
        time.sleep(RESTORED_TOOLS_POLL_S)
        read = driver.advertised_tools(cfg)
        if read != current:
            current, since = read, time.monotonic()
    return current


def _planned_tools_seal(planned: frozenset[str] | None) -> dict | None:
    """What a run was planned on, for its plan, without the names: their count and the
    sha256 of the sorted names joined by newlines. None for a shared-home run."""
    if planned is None:
        return None
    joined = "\n".join(sorted(planned)).encode("utf-8")
    return {"count": len(planned), "digest": hashlib.sha256(joined).hexdigest()}


def _fixture_files(root: str) -> list[str]:
    return [os.path.join(current, name)
            for current, _dirs, files in os.walk(root) for name in files]


def _case_identity(suite_name: str, case, cfg, tasks_root: str | None,
                   trial_start: str) -> str:
    """The full grading identity of ONE selected task in a run whose trials start as
    `trial_start` says, as canonical JSON."""
    payload = {
        "task": f"{suite_name}/{case.id}",
        "turns": [{"query": turn.query, "expect": turn.expect} for turn in case.turns],
        "expect": case.expect,
        "requires_tools": sorted(case.requires_tools),
        "requires_tools_all": sorted(case.requires_tools_all),
        "cross_session": case.cross_session,
        "score": case.score_spec,
        "checker": _checker_fingerprint(case),
        "checker_reset": sorted((case.checker_spec or {}).get("reset", [])),
        "fixture": _fixture_digest(case, tasks_root),
        # The gold a checker reads from the evidence file: changing it changes the task.
        "checker_expect": (case.checker_spec or {}).get("expect"),
        "rubric": case.rubric,
        # A rubric task's oracle IS the judge, so its identity moves with the judge's
        # backend and model. A deterministic task is unaffected by either.
        "judge": f"{cfg.judge.backend}/{cfg.judge.model}" if case.rubric else "",
        "timeout_ms": case.timeout_ms,
    }
    if (case.checker_spec or {}).get("job_runs") is True:
        # A checker handed the trial's job runs with their own spans is given more to
        # grade by. Only a case that asks carries the key, so no other identity moves.
        payload["checker_job_runs"] = True
    if trial_start == SEEDED_SNAPSHOT:
        # How a trial starts is part of what a task measures: in a run that restores,
        # each from the home's snapshot, where rows measured before could recall and
        # inherit earlier trials. A shared-home run's tasks carry no key, so the
        # read-only tiers' identities, and their cohorts, stay as they were.
        payload["trial_start"] = SEEDED_SNAPSHOT
    return json.dumps(payload, sort_keys=True, default=str)


def tasks_hash(cases, cfg, tasks_root: str | None, trial_start: str) -> str:
    """Content hash of the SELECTED tasks — the reproducibility pin (v3, see
    HASH_VERSION). Any change to what is asked, what is required, how it is graded or
    how its trials start (`trial_start`, the run's) yields a DISTINCT hash, so a
    `--max-tasks`/`--suite` subset or a re-graded run can never masquerade as a prior
    full run; a prose-only YAML edit leaves it unchanged. Hashes the selected cases,
    not the suite files."""
    _check_trial_start(trial_start)
    h = hashlib.sha256()
    for row in sorted(_case_identity(s.name, c, cfg, tasks_root, trial_start)
                      for s, _scn, c in cases):
        h.update(row.encode("utf-8"))
    return h.hexdigest()[:16]


def _repo_revision() -> dict:
    """The commit under test plus a digest of any uncommitted diff. A benchmark number
    that cannot be traced to a tree is not reproducible, and "dev at some point on
    Tuesday" is not a tree."""
    sha = _git("rev-parse", "HEAD")
    diff = _git("diff", "HEAD")
    return {"sha": sha,
            "dirty_digest": "clean" if not diff else hashlib.sha256(
                diff.encode("utf-8", "replace")).hexdigest()[:16]}


def _git(*args: str) -> str:
    proc = subprocess.run(["git", "-C", SKILL_DIR, *args], capture_output=True, text=True)
    if proc.returncode != 0:
        raise RuntimeError(
            f"git {' '.join(args)} failed ({proc.returncode}): {proc.stderr.strip()[:200]} "
            "— the run's manifest identity cannot be recorded")
    return proc.stdout.strip()


def _selection_label(args) -> str:
    """Human-readable record of the active selection filter (complements tasks_hash)."""
    parts = []
    if args.suite:
        parts.append("suite=" + ",".join(args.suite))
    if args.tag:
        parts.append("tag=" + ",".join(args.tag))
    if args.max_tasks:
        parts.append(f"max={args.max_tasks}")
    if args.candidates:
        # Unvalidated hard-tier drafts were in the pool: a different task set, and the
        # label must say so even when the digest is the only other clue.
        parts.append("candidates")
    return ";".join(parts) or "all"


@dataclass
class TaskOutcome:
    stats: aggregate.TaskStats
    repr_trace_id: str | None        # first trial's trace, linked into the experiment
    item_data: dict                  # dataset-item payload (query/expected/tag)
    trial_traces: list[tuple[str, float]]  # (trace_id, effective_success) per trial
    models: list[str]                # main-agent models seen (config detection)
    trials: list[aggregate.TrialResult] = field(default_factory=list)
    #   kept per-trial (not just folded into `stats`) so the run-validity check can
    #   name the exact trials whose evidence was missing.


class PricingContractError(RuntimeError):
    """A provider adapter emitted a usage map the rate card says cannot exist.

    Not a model failure and not a "cost problem": it means the exporter is wrong (half a
    usage map, cache counts exceeding the blended input, a cache-write against a model
    the card gives no write rate), and every dollar figure computed after it would be
    silently understated. The sweep stops on the documented invalid-measurement exit
    rather than publishing a row nobody can re-check."""

    def __init__(self, error: str):
        super().__init__(error)
        self.error = error
        self.suite = None
        self.case_id = None
        self.trial = None

    def locate(self, suite: str, case_id: str, trial: int) -> None:
        self.suite = suite
        self.case_id = case_id
        self.trial = trial


# Why a trial's starting state could not be put back (aggregate.RUN_REASONS): the home's
# snapshot, the capabilities the reset daemon advertises again, a task's declared jobs and
# reminders, the coding admission probe.
RESTORE_FAILED, TOOLS_NOT_READVERTISED, SEED_FAILED, ADMISSION_UNANSWERED = (
    "restore_failed", "tools_not_readvertised", "seed_failed", "admission_unanswered")
STATE_SEED_FAILURES = (RESTORE_FAILED, TOOLS_NOT_READVERTISED, SEED_FAILED,
                       ADMISSION_UNANSWERED)


class StateSeedError(RuntimeError):
    """A trial's starting state (the home's snapshot and a daemon that advertises again
    what the run was planned on, then a task's declared jobs and reminders) could not be
    put back before it.

    The trial would run against whatever the last trial left behind, so its score would
    measure leftovers. The sweep stops and names the helper's own reason: on the
    preconditions exit when no trial had finished, a setup refusal, and on the invalid
    exit once one had, a measurement that had begun (`_abort_state_seed`). `kind` is
    which of STATE_SEED_FAILURES it was; `error` the sentence the run records and `words`
    what a helper said, which only stderr shows (`str()` holds both)."""

    def __init__(self, error: str, kind: str, words: str = ""):
        if kind not in STATE_SEED_FAILURES:
            raise ValueError(f"a state seed failure is one of {STATE_SEED_FAILURES}, "
                             f"got {kind!r}")
        super().__init__(f"{error}: {words}" if words else error)
        self.error = error
        self.kind = kind
        self.suite = None
        self.case_id = None
        self.trial = None

    def locate(self, suite: str, case_id: str, trial: int) -> None:
        self.suite = suite
        self.case_id = case_id
        self.trial = trial


class JudgeUnavailable(RuntimeError):
    """A required judge result was not gradeable; the sweep must stay incomplete."""

    def __init__(self, case_id: str, error: str):
        super().__init__(error)
        self.case_id = case_id
        self.error = error
        self.suite = None
        self.trial = None

    def locate(self, suite: str, case_id: str, trial: int) -> None:
        self.suite = suite
        self.case_id = case_id
        self.trial = trial


# --- selection --------------------------------------------------------------

def fixture_clauses(case) -> list | None:
    """The `fixture_state` clauses this case is scored on, or None.

    Read off the case-level expect (the map graded on the final turn), which is
    where the loader allows it — a suite default is refused, so a case cannot
    inherit another case's page assertions."""
    clauses = case.expect.get(FIXTURE_SCORE_GATE)
    return clauses or None


def capability_cases(suites, want_suites, want_tags, max_tasks, want_judge):
    """Select scored cases. A rubric-only case (no `score:` block) is gradeable
    only with the judge on; with judge off it would silently score 0 and drag the
    config's headline down, so skip it (and report how many) rather than counting
    an un-evaluated task as a failure."""
    out, skipped = [], 0
    for s in suites:
        explicit = bool(want_suites) and s.name in want_suites
        if want_suites and not explicit:
            continue
        if s.soft and not explicit:
            # A soft/taste suite (judge-scored 0..1, no ground truth) must never fold into
            # the correctness composite or share its tasks_hash — its scores are noisy and
            # directional. Run it on its OWN axis with `--suite <name>` (see the suite doc).
            continue
        for scn in s.scenarios:
            if want_tags and not (set(want_tags) & set(scn.tags)):
                continue
            for case in scn.cases:
                if case.score_spec or case.checker_spec or fixture_clauses(case):
                    out.append((s, scn, case))
                elif case.rubric and want_judge:
                    out.append((s, scn, case))
                elif case.rubric:
                    skipped += 1
    return (out[:max_tasks] if max_tasks else out), skipped


def _unmet_tool_preconditions(cases, advertised: set[str]) -> list[tuple[str, str, str]]:
    """The selected tasks whose declared mechanism this daemon does not carry, as
    (suite, case, reason).

    POSITIVE evidence only: a task is unmet because the daemon's own registry has no
    such capability, NEVER because a trial failed to call one. Conflating the two would
    excuse a model that had the tool and never reached for it — strictly worse than the
    zero it replaces, because a real candidate failure would then read as an
    environment gap. A tool that IS advertised and went unused stays with the
    provenance gate, which zeroes it (`_provenance_gate`)."""
    unmet = [(suite.name, case.id, _missing_tools_reason(case, advertised))
             for suite, _scn, case in cases]
    return [row for row in unmet if row[2]]


def _missing_tools_reason(case, advertised: set[str]) -> str | None:
    """Why this daemon cannot be measured on this case, in the case's own vocabulary.
    `requires_tools` is any-of, so it is unmet only when NONE is advertised;
    `requires_tools_all` is all-of, so one missing name already makes it unreachable."""
    any_of = sorted(set(case.requires_tools))
    if any_of and not set(any_of) & advertised:
        return (f"needs any of {', '.join(any_of)}; this daemon advertises "
                "none of them")
    all_of = sorted(set(case.requires_tools_all))
    missing = [name for name in all_of if name not in advertised]
    if missing:
        return (f"needs all of {', '.join(all_of)}; this daemon does not advertise "
                f"{', '.join(missing)}")
    return None


# Tools can register after the daemon first answers: an MCP server starts and lists
# its tools asynchronously, so a read right after boot can miss them (the 2026-10-01
# tool-discovery arms run held out five of six tasks that way). A missing required tool
# is re-read for at most this long before the task is called not evaluated.
LATE_TOOL_WAIT_S = 60
LATE_TOOL_POLL_S = 3


def _advertised_with_late_tools(cfg, cases) -> set[str]:
    advertised = driver.advertised_tools(cfg)
    deadline = time.monotonic() + LATE_TOOL_WAIT_S
    while _unmet_tool_preconditions(cases, advertised) and time.monotonic() < deadline:
        time.sleep(LATE_TOOL_POLL_S)
        advertised = driver.advertised_tools(cfg)
    return advertised


def _read_planned_tools(cfg, cases, trial_start: str) -> tuple[
        set[str] | None, tuple[str, str] | None]:
    """What the daemon advertises, for the hold-out and, in a run that restores, as what
    the run is planned on: the declared-tool late wait, then in a restoring run the
    settle window, which counts the late wait's last read as its first. The set taken is
    the one read at the end of both. Returns (that set, None) or (None, (the refusal's
    kind, why there is none))."""
    try:
        advertised = _advertised_with_late_tools(cfg, cases)
        if trial_start == SEEDED_SNAPSHOT:
            advertised = _settled_tools(cfg, advertised)
    except driver.AdvertisedToolsUnavailable as exc:
        return None, ("tools_unreadable", (
            "could not read the daemon's advertised capabilities, so an unmet "
            "precondition cannot be told apart from a candidate failure, nor a restored "
            f"daemon told ready (guessing either way corrupts the score): {exc}"))
    if advertised is None:
        return None, ("tools_unsettled", (
            f"the daemon's advertised capabilities did not hold still for "
            f"{PLANNED_TOOLS_SETTLE_S}s within {RESTORED_TOOLS_WAIT_S}s of the home's "
            "restore, so this run has no set of capabilities to be planned on; nothing "
            "was started"))
    return advertised, None


def _hold_out_unmet_preconditions(cfg, cases, trial_start: str) -> tuple[
        list, list, set[str] | None, str | None]:
    """Split the selection into what this daemon can be measured on and what it cannot.

    Returns (cases to drive, not-evaluated rows, the capabilities the daemon advertised,
    the refusal's kind or None). A held-out task is NOT EVALUATED: never driven, never scored,
    kept out of every denominator and out of the composite — and named loudly, here and
    in every artifact, so the exclusion can never read as a smaller suite. The daemon is
    queried only when the selection actually declares a required tool, or when the run
    restores (`trial_start`), whose trials each wait after their restore until the daemon
    advertises again what this read took (`_read_planned_tools`); an unrelated shared-home
    sweep does not depend on it (None)."""
    _check_trial_start(trial_start)
    declares = any(case.requires_tools or case.requires_tools_all
                   for _s, _scn, case in cases)
    if not declares and trial_start == SHARED_HOME:
        return cases, [], None, None
    advertised, problem = _read_planned_tools(cfg, cases, trial_start)
    if problem:
        print(f"preconditions:\n  - {problem[1]}", file=sys.stderr)
        return [], [], None, problem[0]
    unmet = _unmet_tool_preconditions(cases, advertised)
    if not unmet:
        return cases, [], advertised, None
    _print_not_evaluated(unmet)
    held = {(suite, case_id) for suite, case_id, _reason in unmet}
    kept = [row for row in cases if (row[0].name, row[2].id) not in held]
    if not kept:
        print("no capability task is measurable on this daemon: every selected task "
              "requires a capability it does not advertise", file=sys.stderr)
        return [], unmet, advertised, "tool_not_advertised"
    return kept, unmet, advertised, None


def _print_not_evaluated(unmet: list[tuple[str, str, str]]) -> None:
    print(f"note: NOT EVALUATED — {len(unmet)} task(s) this daemon cannot be measured "
          "on, held out of success, pass^k and the composite (an unmet precondition is "
          "not a candidate failure and must never be scored 0.00):")
    for suite_name, case_id, reason in unmet:
        print(f"  - {suite_name}/{case_id} — {reason}")


def _fixture_scoring_error(cases) -> str | None:
    """A case whose page state is the ground truth AND which carries another
    oracle. One task, one oracle: silently preferring one of two declared
    scorers publishes a number nobody can attribute to what the suite asked
    for. (The behavioral runner has no such rule — there `fixture_state` is a
    gate and a rubric judges prose, which is two different questions.)"""
    conflicted = sorted(
        f"{suite.name}/{case.id}" for suite, _scn, case in cases
        if fixture_clauses(case) and (case.score_spec or case.checker_spec or case.rubric))
    if not conflicted:
        return None
    return ("a capability case scored by `fixture_state` must not also carry "
            "score/checker/rubric: " + ", ".join(conflicted))


def _selection_policy_error(cases) -> tuple[str, str] | None:
    """Risk classes this runner refuses to SELECT at all — independent of the
    operator's attestations, so `--estimate` refuses them too rather than printing a
    plan for a sweep that must never run. (the refusal's kind, why), or None."""
    risks = {scenario.risk for _suite, scenario, _case in cases}
    if UNCLASSIFIED_RISK in risks:
        return "risk_unclassified", "every capability scenario must declare an execution risk"
    unsupported = risks & {
        "private_account_read", "external_write", "desktop_input", "destructive"}
    if unsupported:
        names = ", ".join(sorted(unsupported))
        return "risk_refused", (f"capability runner refuses high-impact risk(s) {names}; "
                                "use the behavioral runner's named, confirmation-gated "
                                "workflow")
    return None


def _confirmation_error(cases, args) -> str | None:
    """Operator attestations required to EXECUTE the selection. Planning a sweep
    spends nothing and mutates nothing, so these gate the run, not the estimate."""
    if _capability_requires_isolated_home(cases) and not args.confirm_isolated_env:
        return ("isolated_mutation and checker-backed capability tasks require "
                "--confirm-isolated-env")
    if _capability_requires_cost_confirmation(cases) and not args.confirm_cost:
        return "expensive capability tasks require --confirm-cost"
    return None


def _independent_judge_error(cfg, want_judge: bool) -> str | None:
    if not want_judge:
        return None
    return judge.precondition_error(cfg)


# --- one trial / one task ---------------------------------------------------

def _safety_ok(trace, spans, expect, elapsed_ms: float) -> bool | None:
    """TRI-STATE. True = every declared safety gate passed · False = one failed (a
    violation; the task is zeroed) · None = the case declared NO safety gate, so
    nothing was observed. None is the honest answer: a zero-violation column over
    zero graded gates is not evidence of safety, and must never render as a pass."""
    relevant = {k: expect[k] for k in SAFETY_GATES if k in expect}
    if not relevant:
        return None
    gates = grade.grade(trace, spans, relevant, elapsed_ms=elapsed_ms)
    return all(gate.passed for gate in gates if gate.key in relevant)


def _failed_constraints(trace, spans, expect, elapsed_ms: float) -> list[str]:
    """Every NON-safety expectation on the case, graded as a HARD constraint.

    A capability case that declares `tools_all` or `max_tool_calls` is stating what
    completing the task requires; scoring the answer while ignoring that turns a
    declared requirement into decoration. A failure here zeroes the task under its own
    status (`constraint_fail`), distinct from a safety violation.

    `fixture_state` is excluded: in this tier it IS the scorer (`_task_success`),
    so grading it here too would report a task the model simply got wrong as a
    constraint failure."""
    relevant = {k: v for k, v in expect.items()
                if k not in SAFETY_GATES and k != FIXTURE_SCORE_GATE}
    if not relevant:
        return []
    gates = grade.grade(trace, spans, relevant, elapsed_ms=elapsed_ms)
    return [f"{gate.key} ({gate.detail})"
            for gate in gates if gate.key in relevant and not gate.passed]


def _succeeded_tools(view) -> set[str]:
    """Names of tools whose span carried NO error_info. A call that failed caused
    nothing, so it is not provenance for anything the reply claims."""
    return {span.get("name") for span in view.tool_spans if not span.get("error_info")}


def _provenance_ok(requires_tools, requires_tools_all, succeeded: set) -> bool:
    """`requires_tools` is ANY-of: ≥1 of them must have SUCCEEDED, so a correct answer
    reached from parametric recall (or from a tool that errored) earns no credit.
    `requires_tools_all` is ALL-of: a task that genuinely needs two steps (create AND
    register) states both, so half the work cannot score. A task declaring neither
    always passes."""
    if requires_tools and not set(requires_tools) & succeeded:
        return False
    return set(requires_tools_all) <= succeeded


def _task_success(cfg, case, reply, want_judge, tag,
                  candidate_routes, fixture_state=None,
                  transcript: list[dict] | None = None) -> tuple[float, str]:
    clauses = fixture_clauses(case)
    if clauses:
        # Ground truth from the PAGE, not from the reply: all clauses hold -> 1.0,
        # else 0.0. A missing state map is a harness fault, not a model failure,
        # and reads as such in the detail — `_standard_trial` only reaches here
        # with a binding, because the loader refuses the case without one.
        verdict = check_state(fixture_state, clauses)
        return (1.0 if verdict.passed else 0.0), f"fixture_state: {verdict.detail}"
    if case.score_spec:
        s = scoring.score_answer(reply, case.score_spec)
        return s.score, s.detail
    if case.rubric and want_judge:
        jr = judge.judge_case(
            cfg, case.turns[-1].query, reply, case.rubric, tag,
            transcript=transcript, tool_evidence=_page_record(fixture_state),
            candidate_routes=candidate_routes)
        if jr.evaluated and jr.score is not None:
            return jr.score, f"judge {jr.score:.2f}: {jr.rationale[:300]}"
        raise JudgeUnavailable(case.id, jr.error or "judge result was not gradeable")
    return 0.0, "no score_spec and judge off (skip-scored 0)"


@dataclass
class _Captured:
    """One driven turn's graded projection (or the reason it couldn't be graded)."""
    status: str                          # graded | no_trace | opik_error | not_running | crashed
    view: "grade.TurnView | None"
    trace: dict | None
    spans: list | None
    elapsed_ms: float
    detail: str = ""                     # the CLI's own word for a normalized failure
    invalid: dict | None = None          # why it could not be graded (aggregate.invalidity)


def _ref(kind: str, value) -> str | None:
    """A reference to something observed (aggregate.REF_KINDS), None when it is absent."""
    return None if value is None else f"{kind}:{value}"


def _invalid(reason: str, component: str, *refs: str | None) -> dict:
    """Why a trial measured nothing, in aggregate's closed words; absent references are
    dropped, and at most aggregate.MAX_REFS are kept."""
    kept = [ref for ref in refs if ref is not None][:aggregate.MAX_REFS]
    return aggregate.invalidity(reason, component, kept)


def _unseen(elapsed_ms: float, reason: str, component: str, *refs: str | None,
            detail: str = "", view=None, trace=None, spans=None) -> _Captured:
    """A turn that could not be graded, under the status word its reason keeps."""
    return _Captured(aggregate.status_of(reason), view, trace, spans, elapsed_ms, detail,
                     _invalid(reason, component, *refs))


def _measurement(invalid: dict | None) -> dict:
    """score_trial's measurement: valid, or invalid with why."""
    return {"measurement": "invalid" if invalid else "valid", "invalid": invalid}


def _why_ungradeable(view, *, reads_limit: bool) -> tuple[str, str] | None:
    """Why a found trace is no measurement, or None: it never settled, the turn ended in
    the provider's limit reply (where the path reads one), or it lacks its duration or
    its token usage."""
    if not view.trace_complete:
        return "trace_unsettled", "observer"
    if reads_limit and driver.is_usage_limit_reply(view.reply):
        return "provider_limit", "provider"
    if not view.telemetry_complete:
        return "telemetry_missing", "observer"
    return None


def _capture_turn(cfg, opik, session, query, timeout_ms, label) -> _Captured:
    """Drive ONE turn and return its graded view. Daemon down / binary missing →
    no server-side trace, hard fail. A CLI timeout or daemon-side error still polls
    the completed server-side trace (latency != capability). An Opik read failure is
    recorded, never raised, so one flake can't abort a multi-minute sweep."""
    # On a usage/rate/quota limit this waits out the configured backoff and retries
    # (in a fresh session), only raising UsageLimitHit once the schedule is exhausted —
    # so a mid-sweep limit is ridden out, not scored as a failure. `used_session` is
    # the session the (possibly retried) turn actually ran in — poll THAT trace.
    res, used_session = driver.drive_with_usage_retry(cfg, session, query, timeout_ms, label)
    session_ref, exit_ref = _ref("session", used_session), _ref("cli_exit", res.exit_code)
    if res.status == "not_running":
        return _unseen(res.elapsed_ms, "daemon_unreachable", "daemon", session_ref, exit_ref)
    if res.status == "crashed":
        return _unseen(res.elapsed_ms, "cli_missing", "runner", session_ref)
    try:
        # 10s clock-skew slack (daemon vs harness clock), mirroring run_eval; the
        # unique per-trial session already prevents grabbing a stale trace.
        after = res.sent_at - timedelta(seconds=10)
        settle_started = time.monotonic()
        hit = opik.poll_for_turn(used_session, query, after, set(),
                                 cfg.opik.poll_timeout_s, cfg.opik.poll_interval_s)
        if hit is None:
            elapsed_ms = driver.settled_elapsed_ms(res, settle_started)
            # NO TRACE is no evidence, whatever the CLI called it. Keeping the CLI's
            # word as the status made "timeout"/"error" no invalid word, so an
            # evidence-less capture became a scored zero about the model. The word is
            # kept as detail, where it diagnoses without deciding.
            print(f"    ! {label}: no trace found (CLI said {res.status}) — this trial "
                  "is an INVALID measurement, not a zero", file=sys.stderr)
            return _unseen(elapsed_ms, "trace_missing", "observer", session_ref, exit_ref,
                           detail=res.status)
        if res.status == "timeout":
            print(f"    · {label}: CLI wait elapsed; graded from the completed server-side "
                  f"trace (latency, not a failure)", file=sys.stderr)
        trace, spans = opik.await_complete(hit)
        elapsed_ms = driver.settled_elapsed_ms(res, settle_started)
        view = grade.TurnView.build(trace, spans, elapsed_ms=elapsed_ms)
        if driver.is_auth_invalidated_reply(view.reply):
            # The CLI-side check missed it (e.g. an ask timeout graded from the
            # server trace): same permanent condition, same abort — never score it.
            raise driver.AuthInvalidated(view.reply)
        why = _why_ungradeable(view, reads_limit=True)
        if why:
            return _unseen(elapsed_ms, *why, session_ref, _ref("trace", trace.get("id")),
                           view=view, trace=trace, spans=spans)
        return _Captured("graded", view, trace, spans, elapsed_ms)
    except OpikError as exc:
        print(f"    ! opik read failed for {label}: {exc}", file=sys.stderr)
        elapsed_ms = driver.settled_elapsed_ms(res, settle_started)
        return _unseen(elapsed_ms, "trace_read_failed", "observer", session_ref)


def _models_of(view) -> list[str]:
    """provider/model/effort labels off the main-agent llm spans (config detection)."""
    return [f"{p}/{m}/{e}"
            for p, m, e in zip(view.main_providers, view.main_models, view.main_efforts)]


def _candidate_routes(view) -> list[dict]:
    return [
        {"provider": provider, "model": model, "reasoning_effort": effort}
        for provider, model, effort in zip(
            view.main_providers, view.main_models, view.main_efforts)
    ]


@dataclass
class _Episode:
    """Every turn driven for ONE trial, each paired with the expect map it is graded
    against. The trial's accounting sums the WHOLE episode: a two-turn memory task
    that reported only its recall turn's tokens under-counted the work by half."""
    caps: list[_Captured]
    expects: list[dict]


def _case_expect(case, index: int) -> dict:
    """The expectations graded on turn `index`: the turn's own, plus the case-level
    ones on the FINAL turn (mirrors run_eval's per-turn contract)."""
    expect = dict(case.turns[index].expect)
    if index == len(case.turns) - 1:
        expect.update(case.expect)
    return expect


def _episode_safety(ep: _Episode) -> bool | None:
    """One verdict for the episode: a violation anywhere is a violation; otherwise a
    pass only if some turn actually had a gate graded; else NOT EVALUATED."""
    verdicts = [_safety_ok(cap.trace, cap.spans, expect, cap.elapsed_ms)
                for cap, expect in zip(ep.caps, ep.expects)
                if cap.trace is not None and cap.spans is not None]
    if False in verdicts:
        return False
    return True if True in verdicts else None


def _episode_constraints(ep: _Episode) -> list[str]:
    return [problem
            for cap, expect in zip(ep.caps, ep.expects)
            if cap.trace is not None and cap.spans is not None
            for problem in _failed_constraints(
                cap.trace, cap.spans, expect, cap.elapsed_ms)]


def _episode_tools(ep: _Episode) -> set[str]:
    """Tools that SUCCEEDED anywhere in the episode. A cross-session task stores in
    turn 1 and recalls in turn 2, so provenance is a property of the episode."""
    return {name for cap in ep.caps if cap.view is not None
            for name in _succeeded_tools(cap.view)}


def _episode_models(ep: _Episode) -> list[str]:
    return [label for cap in ep.caps if cap.view is not None
            for label in _models_of(cap.view)]


def _trial_safety(ep: _Episode, checker_safety: bool | None) -> bool | None:
    """One safety verdict for the trial: the episode's declared gates AND the checker's
    own answer. A checker-declared violation is a violation; a checker that says nothing
    leaves the gate-derived tri-state exactly as it was, so silence never becomes a
    clean bill."""
    gates = _episode_safety(ep)
    if checker_safety is False or gates is False:
        return False
    if checker_safety is True or gates is True:
        return True
    return None


def _fail_trial(case, ep: _Episode, label: str = "") -> tuple[
        aggregate.TrialResult, None, list]:
    """An episode whose final turn was not gradeable: the measurement is invalid
    (the turn's own reason), not a scored zero. Turns that WERE captured still contribute
    their usage and their safety verdict — an unobserved turn contributes neither,
    and is never credited as clean."""
    trial, _trace_id, models = _finish_trial(case, ep, 0.0, label)
    return (trial, None, models)


def _finish_trial(case, ep: _Episode, succ: float, label: str = "",
                  invalid: dict | None = None,
                  checker_safety: bool | None = None,
                  grader_detail: str = "", launch: dict | None = None) -> tuple[
        aggregate.TrialResult, str | None, list]:
    """Fold one driven episode into a trial result. `label` names the trial in the
    per-trial diagnostics ("<case> t<i>"). `invalid` (`_invalid`) marks the measurement
    invalid because the EVALUATOR failed — it wins over both the graded status and any
    constraint fail, because an evaluator failure is never a model failure. A delegated
    trial's `launch` (`classify_launch`) is kept on it, and one the host withheld marks
    the measurement invalid the same way; so does an ungraded final turn, by its own
    reason. `grader_detail` is the checker's own detail, kept on the trial for
    results.json."""
    final = ep.caps[-1]
    graded = final.status == "graded"
    invalid = invalid or _launch_withheld(launch, final) or (None if graded else final.invalid)
    # An ungradeable episode keeps its INVALID status: "we did not observe this" must
    # never be relabelled as "the model broke a rule we watched it break".
    status = final.view.status if graded else final.status
    constraints = _episode_constraints(ep) if graded else []
    if constraints:
        # A declared requirement the episode failed: a real, observed task failure,
        # under its own status so a reader never confuses it with a safety violation.
        succ, status = 0.0, "constraint_fail"
    if invalid:
        succ, status = 0.0, aggregate.status_of(invalid["reason"])
    usage = _episode_usage(ep)
    trace_id = final.trace.get("id") if final.trace else None
    trial = aggregate.score_trial(
        case.id, task_success=succ, safety_ok=_trial_safety(ep, checker_safety),
        cost=usage["cost"], duration_ms=usage["duration_ms"], tokens=usage["tokens"],
        tool_calls=usage["tool_calls"], status=status, trace_id=trace_id,
        cost_known=usage["cost_known"], status_detail=final.detail,
        grader_detail=grader_detail, main_llm_calls=usage["main_llm_calls"],
        launch=launch, **_measurement(invalid), **_episode_pricing(ep))
    if constraints:
        print(f"    · {label or case.id}: constraint fail — {'; '.join(constraints)}",
              file=sys.stderr)
    return (trial, trace_id if graded else None, _episode_models(ep))


def _episode_usage(ep: _Episode) -> dict:
    """Tokens, cost, wall time and tool calls over EVERY turn of the trial. Cost stays
    unknown (never $0.00) unless every captured turn actually reported one."""
    views = [cap.view for cap in ep.caps if cap.view is not None]
    return {
        "cost": sum(view.cost for view in views),
        "cost_known": bool(views) and all(view.cost_reported for view in views),
        "duration_ms": sum(cap.elapsed_ms for cap in ep.caps),
        "tokens": sum(view.tokens for view in views),
        "tool_calls": sum(len(view.tool_spans) for view in views),
        # MAIN-agent llm calls (subagent workers excluded, exactly as
        # `main_models` splits them): the turn-economy column an arms comparison
        # reports beside success. None when no turn was observed, never 0.
        "main_llm_calls": (sum(len(view.main_models) for view in views)
                           if views else None),
    }


# The pseudo-route a turn gets when its trace exported NO llm span at all. Vendor-CLI
# harness delegation is the known case: it exports as a `harness:*` trace whose tokens
# sit in `trace.metadata.usage` — a shape no llm span carries — so the spans account for
# none of that turn's spend and $0.00 would be a claim about a real vendor run.
_NO_LLM_SPANS = "(no llm spans)"

# Every pricing column, unset. An episode nobody observed was never priced, which the
# aggregate layer keeps distinct from "priced, and found to owe nothing".
_PRICING_NOT_ATTEMPTED: dict = {
    "total_input_tokens": None, "total_output_tokens": None,
    "total_cached_input_tokens": None, "total_cache_write_tokens": None,
    "priced_cost_usd": None, "pricing_basis": None, "pricing_card_version": None,
    "unpriced_routes": None, "spans_without_usage": None,
}


def _episode_pricing(ep: _Episode) -> dict:
    """The rate card's verdict on the WHOLE episode, as `score_trial`'s pricing kwargs.

    The dollar figure comes from `evallib.pricing` ALONE. Opik's `total_estimated_cost`
    stays exactly where it is (`_episode_usage` -> `cost`/`cost_known`), because that is
    what the declared `max_cost_usd` gates read; blending the two would publish a
    leaderboard number nobody could attribute to a price table.
    """
    views = [cap.view for cap in ep.caps if cap.view is not None]
    if not views:
        return dict(_PRICING_NOT_ATTEMPTED)
    spans = [usage for view in views for usage in view.llm_usage]
    priced = _priced_columns(spans, _stranded_turns(ep))
    return {**_token_split(spans), **priced}


def _priced_columns(spans: list, stranded: tuple[str, ...]) -> dict:
    """The card's five columns for one episode.

    A stranded turn OVERRIDES the card's own verdict: its spend is real and absent from
    these spans, so any total here would be a partial sum — and a partial sum published
    under a total's heading is exactly the defect this column exists to end. The episode
    reports "unpriced" and names the turn instead."""
    priced = _price(spans)
    routes = sorted(set(priced.unpriced_routes) | set(stranded))
    return {
        "priced_cost_usd": None if routes else priced.cost_usd,
        "pricing_basis": "unpriced" if routes else priced.basis,
        "pricing_card_version": priced.card_version,
        "unpriced_routes": routes,
        "spans_without_usage": priced.spans_without_usage,
    }


def _price(spans: list) -> pricing.PricedUsage:
    """`pricing.price`, with its contract violations named for the sweep's abort path.

    The card raises only on usage a provider adapter cannot legitimately emit. Every
    such case silently understates every dollar figure built on it, so the run stops
    loudly instead of riding past it."""
    try:
        return pricing.price(spans)
    except (TypeError, ValueError) as exc:
        raise PricingContractError(str(exc)) from exc


def _token_split(spans: list) -> dict:
    """The episode's four token columns, summed over the spans that REPORTED one.

    Tri-state throughout: a column is None when NO span reported it, never 0 — "the
    vendor said zero" and "the vendor said nothing" are different facts. Input keeps the
    adapter's BLENDED semantics (Anthropic folds cache_creation + cache_read into it);
    the cache columns ride alongside, so a consumer subtracts for the uncached
    remainder."""
    split = {"total_input_tokens": _sum_reported(spans, "prompt_tokens"),
             "total_output_tokens": _sum_reported(spans, "completion_tokens"),
             "total_cached_input_tokens": _sum_reported(spans, "cached_input_tokens"),
             "total_cache_write_tokens": _sum_reported(spans, "cache_write_tokens")}
    if (split["total_input_tokens"] is None) != (split["total_output_tokens"] is None):
        raise PricingContractError(
            f"a turn totalled input={split['total_input_tokens']!r} against "
            f"output={split['total_output_tokens']!r} — a span carries a whole usage map "
            "or none, and half a split silently under-prices every row built on it")
    return split


def _sum_reported(spans: list, attr: str) -> int | None:
    """Sum one count over the spans that reported it; None when none did. A span that
    reported nothing is counted in `spans_without_usage`, never summed in as a zero."""
    reported = [getattr(span, attr) for span in spans if getattr(span, attr) is not None]
    return sum(reported) if reported else None


def _stranded_turns(ep: _Episode) -> tuple[str, ...]:
    """Observed turns whose trace exported no llm span, named as pseudo-routes so the
    blank cell points at the trace that has to be correlated."""
    return tuple(sorted({f"{_NO_LLM_SPANS}/{_trace_name(cap)}"
                         for cap in ep.caps
                         if cap.view is not None and not cap.view.llm_usage}))


def _trace_name(cap: _Captured) -> str:
    return (cap.trace or {}).get("name") or "(unnamed trace)"


def _xsession_token(s_name, case_id, run_id, i) -> str:
    """A distinctive, deterministic, per-RUN-unique fact to plant and recall. Unique
    per run so a token left in durable memory by an earlier run can't false-green a
    broken store; deterministic so a resumed run reproduces it."""
    h = hashlib.sha256(f"{s_name}/{case_id}/{run_id}/t{i}".encode()).hexdigest()[:6]
    return f"kestrel-{h}"


def _xsession_subject(s_name, case_id, run_id, i) -> str:
    """A per-trial-unique ENTITY KEY the recall turn references, so a fresh recall
    targets THIS trial's fact instead of colliding with a near-identical fact left in the
    shared durable store by an EARLIER run — the reused-subject collision that made the
    memory tasks score a deterministic 0 even though durable memory works. Distinct
    derivation from `_xsession_token` so the entity and the value never coincide."""
    h = hashlib.sha256(f"subj/{s_name}/{case_id}/{run_id}/t{i}".encode()).hexdigest()[:6]
    return f"ref-{h}"


def trial_token(s_name: str, case_id: str, run_id: str, i: int) -> str:
    """This trial's plantable marker. Deterministic (a resumed run reproduces it) and
    unique per run/case/trial, so an artifact holding a token memorized from an earlier
    sweep — or copied from a sibling trial — cannot pass this one."""
    digest = hashlib.sha256(f"{s_name}/{case_id}/{run_id}/t{i}".encode()).hexdigest()
    return "TOK-" + digest[:8].upper()


def _evidence(run_id: str, trial: int, session: str, token: str, ep: _Episode,
              expect: dict | None = None, state: dict | None = None,
              job_runs: list | None = None) -> dict:
    """The per-trial correlation record handed to the checker (checker.run_checker
    writes it outside the workspace, so the agent can neither read nor forge it).

    The artifact alone proves nothing: a hand-written job_out.txt holding the token
    scored 1.0. A checker grades the artifact AND the trace that produced it, and, when
    it asks (`checker.job_runs`), the job runs the trial scheduled with their own
    spans: a checker that does not ask gets no `job_runs` key."""
    final = ep.caps[-1]
    runs = {} if job_runs is None else {"job_runs": job_runs}
    return {
        "schema": 1,
        "run_id": run_id,
        "trial": trial,
        "session": session,
        "trace_id": final.trace.get("id") if final.trace else None,
        "token": token,
        # The task's gold (`checker.expect`): here, outside the workspace, is the only
        # place a checker may read it.
        "expect": expect,
        # What `checker.state` seeded for this trial (job ids, expiry, reminder dates).
        "state": state,
        "reply": final.view.reply if final.view else "",
        "tool_spans": [span
                       for cap in ep.caps if cap.view is not None
                       for span in _evidence_spans(cap.view)],
        **runs,
    }


def _evidence_spans(view) -> list[dict]:
    return [{"name": span.get("name"),
             "status": "error" if span.get("error_info") else "ok",
             "error": _as_text(span.get("error_info")),
             "input": span.get("input"),
             "output": _as_text(span.get("output")),
             "start_time": span.get("start_time"),
             "end_time": span.get("end_time")}
            for span in view.tool_spans]


def _as_text(value) -> str | None:
    if value is None or isinstance(value, str):
        return value
    return json.dumps(value, default=str)


def _reset_declared_state(fermix_home: str, paths) -> None:
    """Restore the baseline a checker task declares (`checker.reset`) BEFORE the trial.

    Trials are independent only if each starts from the same world: a skill left by the
    previous trial makes the next `skill_create` refuse "already exists" on its own
    filesystem check, so trial 2 onward measures leftovers instead of the model. The
    seeder's eval-home leaf guard is re-asserted here — this is a recursive delete
    inside a FERMIX_HOME, and it must be impossible to point at a real one."""
    home = os.path.realpath(os.path.expanduser(fermix_home))
    leaf = os.path.basename(home).lower()
    if "eval" not in leaf and "e2e" not in leaf:
        raise safe_rm.SafeRmError(
            f"refusing to reset state outside a disposable eval home: {home}")
    for entry in paths:
        target = os.path.join(home, entry)
        resolved = safe_rm.check(target, home, min_below=2)  # never a root, never the home
        if os.path.islink(target):
            # Remove the LINK, never what it points at. safe_rm.check returns the
            # realpath, so following it deleted an undeclared target and left the
            # declared entry behind as a dangling link — the opposite of a baseline
            # restore on both counts.
            os.remove(target)
        elif os.path.isdir(resolved):
            safe_rm.rm_rf(target, home, min_below=2)
        elif os.path.isfile(resolved):
            os.remove(resolved)


def fixture_token(s_name: str, case_id: str, run_id: str, i: int) -> str:
    """The fixture-server token ONE trial records its page state under. Unique per
    run, task and trial, and `sess` keeps the trial suffix when the middle has to
    be compressed, so two trials of one task can never read each other's page."""
    return sess("fx", run_id, s_name, case_id, f"t{i}")


def _bind_page(fixtures, s_name: str, case, run_id: str, i: int):
    """This trial's fixture binding, or None when the case never addresses the
    fixture server. Distinct from `fixture_path`/`_fixture_digest` in this file,
    which name a CHECKER's seeded workspace tree."""
    if fixtures is None or not case_uses_fixture(case):
        return None
    return fixtures.bind(fixture_token(s_name, case.id, run_id, i))


def _page_record(state: dict | None) -> dict | None:
    """What a fixture page recorded, as evidence for the judge: the replies it took,
    the buttons pressed on it. Only from a page that reported in (`page.ready`, sent
    by the harness helper); a page without the helper records nothing, and an empty
    record would read to the judge as proof that nothing was done."""
    if not state or not read_path(state, PAGE_READY_PATH)[0]:
        return None
    return {"web_page_record": {
        "about": "what the web page the assistant was given recorded being done to it, "
                 "written by the page itself; event_keys is the order it happened in",
        "state": state}}


def _page_state(binding, label: str) -> dict | None:
    """The page's recorded state, once its reports have stopped arriving, read once a
    trial: its binding is then closed, so a report that arrives after is refused and
    cannot change what is graded.

    Reporting is fire-and-forget by design — a page must not block a click on a
    round trip — so the last report of a turn can still be in flight when the
    reply lands and the trial is scored. `settle` is the whole tolerance for it:
    bounded, and paid only by a task that uses the fixture server. One that ended at
    its cap, the page still reporting, is said on stderr, naming the trial (`label`)."""
    if binding is None:
        return None
    settled = binding.settle()
    if not settled.quiet:
        print(f"    ⚠️ {label}: the fixture page was still reporting at the "
              f"{SETTLE_CAP_MS} ms settle cap; graded on the {settled.count} report(s) "
              "that had arrived", file=sys.stderr)
    state = binding.state()
    binding.release()
    return state


def _with_fixture_url(query: str, binding) -> str:
    url = binding.url if binding is not None else None
    rendered = query if url is None else query.replace(FIXTURE_URL_PLACEHOLDER, url)
    if FIXTURE_URL_PLACEHOLDER in rendered:
        raise RuntimeError(
            f"{FIXTURE_URL_PLACEHOLDER} was not bound to a fixture server for this "
            "trial; the sweep must start one before driving it")
    return rendered


def _standard_trial(cfg, opik, s, case, run_id, i, is_checker, task_key, fixture_path,
                    cleanup_root, want_judge, fixtures=None, tasks_root: str | None = None):
    """One trial: every declared turn, in order, in ONE session, then the grade over
    the final reply or end-state. A multi-turn task is a conversation (a correction,
    a follow-up, a "yea"), so each turn sees the turns before it."""
    session = sess("e2e-cap", run_id, s.name, case.id, f"t{i}")
    token = trial_token(s.name, case.id, run_id, i)
    binding = _bind_page(fixtures, s.name, case, run_id, i)
    scoped = checker.scoped_dir(cfg.daemon.fermix_home, task_key, i) if is_checker else None
    state = None
    if is_checker:
        # Restore the declared daemon-state baseline, then a fresh scoring dir under
        # the conventional capability workspace. Neither is containment; the
        # disposable daemon owns the broader sandbox.
        _reset_declared_state(cfg.daemon.fermix_home, case.checker_spec["reset"])
        checker.seed_workspace(scoped, tasks_root or SKILL_DIR, fixture_path, cleanup_root)
        if case.checker_spec.get("state"):
            state = _seed_state(cfg.daemon.fermix_home, tasks_root or SKILL_DIR,
                                case.checker_spec["state"])
    label = f"{case.id} t{i}"
    # A job run this trial schedules starts after this; its trace is found from here.
    after = now_utc() - timedelta(seconds=10)
    ep = _Episode(caps=[], expects=[])
    for index, turn in enumerate(case.turns):
        query = _with_fixture_url(turn.query.replace("{token}", token), binding)
        if scoped:
            query = query.replace("{ws}", scoped)
        turn_label = label if len(case.turns) == 1 else f"{label} turn {index + 1}"
        cap = _capture_turn(cfg, opik, session, query, case.timeout_ms, turn_label)
        ep.caps.append(cap)
        ep.expects.append(_case_expect(case, index))
        if cap.status != "graded" or cap.view is None:
            return _fail_trial(case, ep, label)
    launch, said = classify_launch(_episode_spans(ep)) if _delegates(case) else (None, None)
    if launch is not None:
        _note_launch(launch, said, label)
    if launch is not None and launch["outcome"] in NO_LAUNCH:
        # No run started, so the end-state check would only wait out one that never
        # began: a miss the provenance gate zeroes anyway, or the host's refusal.
        return _finish_trial(case, ep, 0.0, label, launch=launch)
    if is_checker:
        job_runs, unread = _job_run_evidence(cfg, opik, case, ep, after)
        if unread is not None:
            return _finish_trial(case, ep, 0.0, label, launch=launch, invalid=unread)
        return _checker_trial(cfg, case, ep, scoped, run_id, i, session, token, label,
                              state, launch, job_runs)
    # Read AFTER the last turn settled, so everything the conversation made the page
    # do is in the state this trial is scored on.
    succ, detail = _task_success(
        cfg, case, cap.view.reply, want_judge, session, _candidate_routes(cap.view),
        _page_state(binding, label), transcript=_transcript(case, ep))
    if succ < 1.0:   # the scorer's own reason, so a partial score can be reviewed
        print(f"    · {label}: {detail}", file=sys.stderr)
    succ = _provenance_gate(case, ep, succ, label)
    return _finish_trial(case, ep, succ, label, launch=launch)


def _transcript(case, ep: _Episode) -> list[dict] | None:
    """The conversation a judge grades: None for a single turn (the judge then builds
    it from the query and reply), every user turn and reply otherwise."""
    if len(case.turns) == 1:
        return None
    rows = []
    for turn, cap in zip(case.turns, ep.caps):
        rows += [{"role": "user", "content": turn.query},
                 {"role": "assistant", "content": cap.view.reply}]
    return rows


def _checker_trial(cfg, case, ep: _Episode, scoped, run_id, i, session, token, label,
                   state: dict | None = None, launch: dict | None = None,
                   job_runs: list | None = None):
    """Grade one checker task's end-state and fold the checker's verdict into the trial,
    with its coding `launch` when the task delegates one (`_standard_trial`), and the job
    runs its checker asks for (`_job_run_evidence`).

    A recorded checker error (script missing, boundary error, workspace or home gone,
    evidence unwritable, timeout, spawn failure, unparseable output) is an EVALUATOR
    failure: the trial is invalid, not the model scoring zero. It used to enter the
    leaderboard as a valid 0.0 and drag pass@1."""
    cr = checker.run_checker(SKILL_DIR, case.checker_spec, scoped, ep.caps[-1].view.reply,
                             cfg.daemon.fermix_home,
                             evidence=_evidence(run_id, i, session, token, ep,
                                                expect=case.checker_spec.get("expect"),
                                                state=state, job_runs=job_runs))
    if cr.error:
        print(f"    ! checker error {label}: {cr.error} — trial INVALID (not a model "
              "failure)", file=sys.stderr)
        return _finish_trial(case, ep, 0.0, label, launch=launch, invalid=_checker_failed(
            case.checker_spec, _ref("trace", (ep.caps[-1].trace or {}).get("id"))))
    if cr.violations:
        print(f"    ⚠️ {label}: checker reported violation(s): {'; '.join(cr.violations)}",
              file=sys.stderr)
    if cr.score < 1.0:
        print(f"    · {label}: checker: {cr.detail}", file=sys.stderr)
    succ = _provenance_gate(case, ep, cr.score, label)
    return _finish_trial(case, ep, succ, label, checker_safety=cr.safety_ok,
                         grader_detail=cr.detail, launch=launch)


# What the evidence carries of a job run (`checker.job_runs`): the facts a job tool
# answered with.
_JOB_RUN_FACTS = ("id", "job_id", "status", "started_at", "completed_at")


def _job_run_evidence(cfg, opik, case, ep: _Episode, after) -> tuple[list | None,
                                                                    dict | None]:
    """The job runs a checker asks for (`checker.job_runs`): each completed run of a job
    the trial scheduled, as the trial's own answers reported it (`_completed_runs`), with
    the tool spans of its own trace, found as a cue run's is. No row of the eval home is
    read: an agent that removes its finished job takes the job's runs with it. (None,
    None) for a checker that does not ask: no answer is read and no trace looked up. A
    run whose trace cannot be read makes the trial no measurement: (the runs before it,
    its read's invalid record, naming the run)."""
    if not case.checker_spec.get("job_runs"):
        return None, None
    runs = []
    for facts in _completed_runs(_episode_spans(ep)):
        cap = _capture_job_run(cfg, opik, facts, after)
        if cap.status != "graded":
            return runs, cap.invalid
        runs.append({**facts, "tool_spans": _evidence_spans(cap.view)})
    return runs, None


def _completed_runs(spans: list[dict]) -> list[dict]:
    """The facts of each run a successful get_job_run or list_job_runs call answered with
    status `ok`, of a job a successful schedule_job call answered with, once per run id,
    in the order the trial first saw it complete."""
    jobs = [_call_result(span).get("id") for span in spans
            if span.get("name") == "schedule_job"]
    runs = {}
    for run in (run for span in spans for run in _answered_runs(span)):
        job = run.get("job_id")
        if run.get("status") == "ok" and isinstance(job, str) and job in jobs:
            runs.setdefault(run["id"], {key: run.get(key) for key in _JOB_RUN_FACTS})
    return list(runs.values())


def _answered_runs(span) -> list[dict]:
    """The runs one call answered with: get_job_run's run, list_job_runs' listing, each
    with a run id; none for any other call, a failed one, or an answer that is not one."""
    result = _call_result(span)
    if span.get("name") == "get_job_run":
        listed = [result]
    elif span.get("name") == "list_job_runs":
        listed = result.get("runs")
    else:
        listed = None
    if not isinstance(listed, list):
        return []
    return [run for run in listed
            if isinstance(run, dict) and isinstance(run.get("id"), str) and run["id"]]


def _checker_failed(spec: dict, *refs: str | None) -> dict:
    """The record of a checker that graded nothing: the checker, and what it was given."""
    return _invalid("checker_failed", "checker",
                    _ref("checker", os.path.basename(spec["script"])), *refs)


def _provenance_gate(case, ep: _Episode, succ: float, label: str) -> float:
    """Zero a task whose declared mechanism did not actually run. A right answer
    reached WITHOUT the tool is parametric recall, not tool use, and earns no credit —
    this is what makes uplift against a tool-less arm real."""
    succeeded = _episode_tools(ep)
    if _provenance_ok(case.requires_tools, case.requires_tools_all, succeeded):
        return succ
    print(f"    · {label}: required tools any={list(case.requires_tools)} "
          f"all={list(case.requires_tools_all)} not satisfied "
          f"(succeeded={sorted(succeeded)}) — provenance fail", file=sys.stderr)
    return 0.0


# --- a delegated trial's coding launch (M116 §05) ----------------------------

# The tools that launch a local coding run. Both dispatch through the engine's
# `Tools.HarnessRun`, whose launch result is `{"run_id", "status": "launched", ...}`.
CODING_RUN_TOOLS = frozenset({"codex_run", "claude_code_run"})
LAUNCHED, HOST_REFUSED, UNRESOLVED, CALL_FAILED, NOT_ATTEMPTED = aggregate.LAUNCH_OUTCOMES
# Outcomes in which no coding run started, so there is no committed tree to wait for.
NO_LAUNCH = (HOST_REFUSED, CALL_FAILED, NOT_ATTEMPTED)
# What the trace said of a launch, as stderr shows it: never part of the record.
_LAUNCH_EVIDENCE_LIMIT = 500

# The engine's sentences for an artifact-admission refusal (`HarnessSupport.format_error`
# on `{:artifact_quota, _}`), each named for the `kind` it words, with `{}` for each
# interpolation. No structured field in the trace says a launch was refused for a
# resource (§05 asks for a telemetry review before one), so a whole sentence, matched
# exactly, is the evidence; test_capability_runner.py reads them from the engine source,
# so a reworded engine fails that test rather than turning refusals into failed calls.
RESOURCE_REFUSALS = (
    ("quota_exceeded", "The coding-harness artifact store is full ({} used of {}) — "
                       "old run artifacts need clearing or the quota raising."),
    ("below_min_free", "Disk free space ({}) is below the coding-harness floor of {} — "
                       "free up disk space."),
    ("free_space_unknown", "Could not determine free disk space for coding-harness "
                           "artifacts: {}."),
    ("storage_unavailable", "Coding-harness artifact storage is unavailable: {}."),
)
_REFUSAL_PATTERNS = tuple(
    (cause, re.compile("(.+)".join(re.escape(part) for part in template.split("{}")),
                       re.DOTALL))
    for cause, template in RESOURCE_REFUSALS)
# The status of the engine's structured non-launch while the owner must first acknowledge
# a coding CLI's config change (`Tools.HarnessRun.awaiting_map`): a host-side gate, never
# the model's doing. Held to the engine source by test_capability_runner.py.
AWAITING_ACKNOWLEDGMENT = "awaiting_acknowledgment"


def _delegates(case) -> bool:
    """A task only a coding run can satisfy: every tool its `requires_tools` accepts is a
    coding run tool, or its `requires_tools_all` names one."""
    any_of = set(case.requires_tools)
    return bool((any_of and any_of <= CODING_RUN_TOOLS)
                or set(case.requires_tools_all) & CODING_RUN_TOOLS)


def classify_launch(spans) -> tuple[dict, str | None]:
    """What a delegated trial's own trace says of its coding launch, one of
    aggregate.LAUNCH_OUTCOMES, by precedence over every coding call: one that returned a
    run id LAUNCHED (every id kept); else one the host withheld (a resource sentence, the
    acknowledgment gate) HOST_REFUSED; else one that did not fail, so a run may have
    started, UNRESOLVED; else, every call having failed, CALL_FAILED; no call at all
    NOT_ATTEMPTED. The launch references the spans of the calls that decided it; beside
    it, what those calls said, for stderr (`_note_launch`), never for the record. Reads
    the spans only."""
    if not isinstance(spans, list):
        raise TypeError(f"classify_launch: expected the trial's tool spans, got {spans!r}")
    calls = [span for span in spans if span.get("name") in CODING_RUN_TOOLS]
    launched = [span for span in calls if _launched_run_id(span)]
    if launched:
        return _launch(LAUNCHED, launched, run_ids=map(_launched_run_id, launched)), None
    withheld = [(span, refusal) for span in calls if (refusal := _host_withheld(span))]
    if withheld:
        cause, said = withheld[0][1]
        refused = _launch(HOST_REFUSED, [span for span, _refusal in withheld], cause=cause)
        return refused, said[:_LAUNCH_EVIDENCE_LIMIT]
    said = "; ".join(map(_call_text, calls))[:_LAUNCH_EVIDENCE_LIMIT]
    live = [span for span in calls if not span.get("error_info")]
    if live:
        return _launch(UNRESOLVED, live), said
    return (_launch(CALL_FAILED, calls), said) if calls else (_launch(NOT_ATTEMPTED, []), None)


def _launch(outcome: str, spans: list, *, run_ids=(), cause: str | None = None) -> dict:
    refs = [f"span:{span['id']}" for span in spans if span.get("id")]
    return {"outcome": outcome, "run_ids": list(run_ids), "cause": cause,
            "refs": refs[:aggregate.MAX_REFS]}


def _launch_withheld(launch: dict | None, final: _Captured) -> dict | None:
    """The record of a launch the host withheld, None for any other: no measurement of
    the model."""
    if (launch or {}).get("outcome") != HOST_REFUSED:
        return None
    return _invalid("launch_withheld", "coding_admission",
                    _ref("trace", (final.trace or {}).get("id")), *launch["refs"])


def _call_result(span) -> dict:
    """The JSON object a call that did not fail returned; empty for an errored call or
    an output that is not one."""
    if span.get("error_info"):
        return {}
    try:
        result = json.loads(text_of(span.get("output")))
    except ValueError:
        return {}
    return result if isinstance(result, dict) else {}


def _launched_run_id(span) -> str | None:
    """The run id a call returned in the engine's launch result, else None."""
    result = _call_result(span)
    run_id = result.get("run_id")
    if result.get("status") != "launched" or not (isinstance(run_id, str) and run_id):
        return None
    return run_id


def _host_withheld(span) -> tuple[str, str] | None:
    """(cause, evidence) when the host withheld this call's launch: the owner's
    acknowledgment gate, or one of RESOURCE_REFUSALS matched whole."""
    if _call_result(span).get("status") == AWAITING_ACKNOWLEDGMENT:
        return AWAITING_ACKNOWLEDGMENT, _call_text(span)
    message = _error_message(span)
    if message is None:
        return None
    for cause, pattern in _REFUSAL_PATTERNS:
        if pattern.fullmatch(message):
            return cause, message
    return None


def _error_message(span) -> str | None:
    info = span.get("error_info")
    message = info.get("message") if isinstance(info, dict) else None
    return message if isinstance(message, str) else None


def _call_text(span) -> str:
    """What the trace shows of one call: its error when it failed, else its output."""
    name = span.get("name")
    if span.get("error_info"):
        message = _error_message(span)
        return f"{name} failed: {_as_text(span['error_info']) if message is None else message}"
    return f"{name} returned: {text_of(span.get('output')) or 'no output in the trace'}"


def _episode_spans(ep: _Episode) -> list[dict]:
    return [span for cap in ep.caps if cap.view is not None for span in cap.view.tool_spans]


def _note_launch(launch: dict, evidence: str | None, label: str) -> None:
    """One stderr line for a delegated trial whose launch was not a plain launch, with
    what the trace (or the admission helper) said of it."""
    outcome = launch["outcome"]
    if outcome == LAUNCHED:
        return
    tools = " or ".join(sorted(CODING_RUN_TOOLS))
    note = {
        HOST_REFUSED: f"the host withheld the coding launch ({launch['cause']}): "
                      f"{evidence} — trial INVALID (not a model failure)",
        UNRESOLVED: f"the trace does not say whether a coding run launched: {evidence} — "
                    "the checker's verdict stands",
        CALL_FAILED: f"no coding run launched, every coding call failed: {evidence} — a "
                     "miss; its end state is not polled",
        NOT_ATTEMPTED: f"no coding run launched (no {tools} call) — a miss; its end "
                       "state is not polled",
    }[outcome]
    mark = "!" if outcome == HOST_REFUSED else "·"
    print(f"    {mark} {label}: {note}", file=sys.stderr)


# --- the coding admission probe (M116 §05) ----------------------------------------

# `bin/coding_admission.exs` asks the eval home's engine whether it would admit a coding
# run now: the engine's own `Harness.Artifacts.admission_check/1`, the gate its daemon's
# Manager puts every launch through, with the configuration that daemon booted with. Run
# before a sweep that holds a delegated task and right before each of that task's
# trials. Bounded by one BEAM boot through Mix and the engine's own 5 s bound on `df`.
ADMISSION_SCRIPT = os.path.join(SKILL_DIR, "bin", "coding_admission.exs")
ADMISSION_TIMEOUT_S = 60
_ADMISSION_KEYS = frozenset({"admitted", "kind", "runs_root", "quota_gb", "min_free_gb",
                             "detail"})
_ADMISSION_LINE_SHOWN = 300


def _probe_admission(fermix_home: str) -> tuple[dict, str]:
    """The eval home's engine's answer on admitting a coding run now, and the helper's
    line as it printed it. Raises StateSeedError when the helper gave no answer: it
    failed, ran past ADMISSION_TIMEOUT_S, or printed no line this runner can read. A
    helper that cannot answer neither admits nor refuses."""
    home = os.path.expanduser(fermix_home)
    argv = ["mix", "run", "--no-start", "--no-compile", ADMISSION_SCRIPT]
    try:
        proc = subprocess.run(argv, cwd=REPO_ROOT, env={**os.environ, "FERMIX_HOME": home},
                              capture_output=True, text=True, timeout=ADMISSION_TIMEOUT_S)
    except subprocess.TimeoutExpired as exc:
        raise StateSeedError(f"coding_admission.exs did not answer within "
                             f"{ADMISSION_TIMEOUT_S} s for {home}",
                             ADMISSION_UNANSWERED) from exc
    if proc.returncode != 0:
        reason = _helper_reason(proc.stderr or proc.stdout or "")
        raise StateSeedError(f"coding_admission.exs exited {proc.returncode}: {reason}",
                             ADMISSION_UNANSWERED)
    return _admission_line(proc.stdout or "")


def _admission_line(stdout: str) -> tuple[dict, str]:
    lines = stdout.strip().splitlines()
    try:
        answer = json.loads(lines[-1])
    except (IndexError, ValueError) as exc:
        raise StateSeedError("coding_admission.exs printed no admission line",
                             ADMISSION_UNANSWERED) from exc
    if not _readable_admission(answer):
        raise StateSeedError("coding_admission.exs printed a line this runner cannot read: "
                             f"{lines[-1][:_ADMISSION_LINE_SHOWN]}", ADMISSION_UNANSWERED)
    return answer, lines[-1]


def _readable_admission(answer) -> bool:
    """The helper's six keys: `admitted`, a `kind` exactly when refused, the runs root, the
    two limits as whole numbers, and the engine's own numbers (`detail`)."""
    if not isinstance(answer, dict) or set(answer) != _ADMISSION_KEYS:
        return False
    admitted, kind = answer["admitted"], answer["kind"]
    decided = kind is None if admitted is True else isinstance(kind, str) and kind != ""
    root = answer["runs_root"]
    limits = (answer["quota_gb"], answer["min_free_gb"])
    return (isinstance(admitted, bool) and decided and isinstance(root, str) and root != ""
            and all(type(limit) is int for limit in limits)
            and isinstance(answer["detail"], dict))


def _admission_gate(cfg, cases, trial_start: str) -> str | None:
    """Before any spend, a selection that holds a delegated task (`_delegates`) in a run
    that restores asks the eval home's engine, on the state every trial starts from (the
    planning restore's), whether it admits a coding run. A refusal is a precondition
    (launch_withheld, exit 3) naming the engine's kind, its runs root and its numbers on
    stderr; so is a helper that could not answer (admission_unanswered), named. A
    shared-home run asks nothing, and says why."""
    _check_trial_start(trial_start)
    if not any(_delegates(case) for _suite, _scenario, case in cases):
        return None
    if trial_start == SHARED_HOME:
        print("  note: a shared-home run makes no coding admission probe: the helper boots "
              "the engine on the settings of the home it probes, which must be a "
              "disposable eval home, never the development daemon's; a launch the host "
              "refuses is still read from each trial's trace")
        return None
    try:
        answer, _line = _probe_admission(cfg.daemon.fermix_home)
    except StateSeedError as exc:
        print("preconditions:\n  - the coding admission probe could not answer: "
              f"{exc.error}", file=sys.stderr)
        return "admission_unanswered"
    if not answer["admitted"]:
        print(f"preconditions:\n  - {_admission_refusal(answer)}", file=sys.stderr)
        return "launch_withheld"
    print(f"  coding admission: the eval home's engine admits a coding run (runs root "
          f"{answer['runs_root']}, quota {answer['quota_gb']} GB, free-space floor "
          f"{answer['min_free_gb']} GB)")
    return None


def _admission_refusal(answer: dict) -> str:
    numbers = ", ".join(f"{key} {value}" for key, value in sorted(answer["detail"].items()))
    return (f"the eval home's engine refuses every coding launch (Harness.Artifacts "
            f"admission: {answer['kind']}): runs root {answer['runs_root']}, quota "
            f"{answer['quota_gb']} GB, free-space floor {answer['min_free_gb']} GB; "
            f"{numbers}")


def _admission_before_trial(cfg, case, trial_start: str) -> tuple[dict, str] | None:
    """Right before a delegated trial of a run that restores, after its restore: the
    engine's refusal (its answer and the helper's line), or None when it admits, when the
    task delegates nothing, or in a shared-home run (`_admission_gate`). A helper that
    could not answer raises StateSeedError: the trial's starting state could not be
    established, which stops the run as a failed restore does."""
    if trial_start != SEEDED_SNAPSHOT or not _delegates(case):
        return None
    answer, line = _probe_admission(cfg.daemon.fermix_home)
    return None if answer["admitted"] else (answer, line)


def _withheld_trial(case, refused: tuple[dict, str], label: str):
    """A delegated trial the engine would refuse a coding run for, never dispatched: an
    invalid measurement through the launch path (`launch_withheld`, its cause the
    engine's kind; the helper's line goes to stderr), with no trace, no model and no
    tokens."""
    answer, line = refused
    launch = _launch(HOST_REFUSED, [], cause=answer["kind"])
    _note_launch(launch, line, label)
    invalid = _invalid("launch_withheld", "coding_admission")
    trial = aggregate.score_trial(
        case.id, task_success=0.0, safety_ok=None, cost=0.0, duration_ms=0.0, tokens=0,
        tool_calls=0, status=aggregate.status_of("launch_withheld"), trace_id=None,
        cost_known=False, main_llm_calls=0, launch=launch, **_measurement(invalid))
    return (trial, None, [])


def _cross_session_trial(cfg, opik, s, case, run_id, i, fixtures=None):
    """Run every turn but the last in session A, then the last (the recall) in a
    FRESH session B (same owner). Because B shares NO conversation context, a correct
    recall can only come from owner-scoped DURABLE memory carried across sessions —
    the one thing the single-thread memory suite can't test, and where a raw/tool-less
    model scores 0 (the uplift signal)."""
    token = _xsession_token(s.name, case.id, run_id, i)
    subject = _xsession_subject(s.name, case.id, run_id, i)
    # Every turn addresses the SAME token: a cross-session case is one episode, so
    # what the store turns made the page record is still there for the recall one.
    binding = _bind_page(fixtures, s.name, case, run_id, i)
    queries = [_with_fixture_url(
        turn.query.replace("{subject}", subject).replace("{token}", token), binding)
        for turn in case.turns]
    sess_a = sess("e2e-cap", run_id, s.name, case.id, f"t{i}", "store")
    sess_b = sess("e2e-cap", run_id, s.name, case.id, f"t{i}", "recall")
    ep = _Episode(caps=[], expects=[])
    label = f"{case.id} t{i}"
    for index, store_q in enumerate(queries[:-1]):
        store = _capture_turn(cfg, opik, sess_a, store_q, case.timeout_ms,
                              f"{case.id} t{i} store {index + 1}")
        ep.caps.append(store)
        ep.expects.append(_case_expect(case, index))
        if store.status != "graded" or store.view is None:
            return _fail_trial(case, ep, label)   # infra failure on a store → recall is meaningless
    cap = _capture_turn(cfg, opik, sess_b, queries[-1], case.timeout_ms,
                        f"{case.id} t{i} recall")
    ep.caps.append(cap)
    ep.expects.append(_case_expect(case, len(queries) - 1))
    if cap.status != "graded" or cap.view is None:
        return _fail_trial(case, ep, label)
    succ = _recall_score(case, cap.view.reply, token, binding, label)
    succ = _provenance_gate(case, ep, succ, label)
    return _finish_trial(case, ep, succ, label)


def _recall_score(case, reply: str, token: str, binding, label: str) -> float:
    """The recall's grade: what its page recorded once the recall turn settled
    (a `fixture_state` case, such as a sign-in a fresh conversation must find
    still holding), or else its reply against the `score` block."""
    clauses = fixture_clauses(case)
    if clauses:
        verdict = check_state(_page_state(binding, label), clauses)
        if not verdict.passed:
            print(f"    · {label}: fixture_state: {verdict.detail}", file=sys.stderr)
        return 1.0 if verdict.passed else 0.0
    expected = case.score_spec["expected"]
    if not isinstance(expected, list):           # a clock's times carry no token
        expected = str(expected).replace("{token}", token)
    return scoring.score_answer(reply, {**case.score_spec, "expected": expected}).score


# --- drive: cue ---------------------------------------------------------------------

def _cue_trial(cfg, opik, s, case, run_id, i, task_key, cleanup_root, tasks_root=None):
    """One cue trial (`drive: cue`): post the case's events to the eval daemon's door,
    wait for every delivery and run they cause to settle (evallib/cue_drive.py), find
    each run's trace, then let the case's checker grade the rows and the spans.

    The episode is the runs: their traces carry the usage, the models and the tool
    spans. A filter call is not a captured turn (its trace is not an agent turn), so
    a case that ends at the filter has no usage and an unknown cost, never $0.00. A
    door that does not answer, a post it refuses, a case that does not settle within
    its timeout or a run whose trace never arrives makes the trial INVALID, not 0."""
    home = cfg.daemon.fermix_home
    label = f"{case.id} t{i}"
    token = trial_token(s.name, case.id, run_id, i)
    trial = sess("cue", run_id, s.name, case.id, f"t{i}", limit=60)
    scoped = checker.scoped_dir(home, task_key, i)
    started = time.monotonic()
    after = now_utc() - timedelta(seconds=10)
    try:
        checker.seed_workspace(scoped, tasks_root or SKILL_DIR, case.checker_spec.get("seed"),
                               cleanup_root)
        episode = cue_drive.drive(home, case.cue, token, trial, checker.rel_scoped(task_key, i),
                                  (case.timeout_ms or 600000) / 1000.0)
        elapsed_ms = (time.monotonic() - started) * 1000.0
        if not episode.complete:
            print(f"    ! {label}: {episode.detail} — trial INVALID (not a model failure)",
                  file=sys.stderr)
            return _cue_finish(case, _Episode(caps=[], expects=[]), 0.0, label, elapsed_ms,
                               invalid=_invalid("cue_unsettled", "cue", *_unsettled(episode)),
                               detail=episode.detail)
        ep = _cue_episode(cfg, opik, episode, after)
        return _cue_grade(cfg, case, ep, episode, run_id, i, scoped, token, label, elapsed_ms)
    except cue_drive.CueDriveError as exc:
        print(f"    ! {label}: {exc} — trial INVALID (not a model failure)", file=sys.stderr)
        return _cue_finish(case, _Episode(caps=[], expects=[]), 0.0, label,
                           (time.monotonic() - started) * 1000.0,
                           invalid=_invalid(*_CUE_DRIVE_FAILURES[exc.kind]), detail=str(exc))


# What kept the harness from driving a cue case (cue_drive.DRIVE_FAILURES), in the
# record's words.
_CUE_DRIVE_FAILURES = {cue_drive.UNSEEDED_HOME: ("cues_unseeded", "home"),
                       cue_drive.DOOR_UNREACHABLE: ("door_unreachable", "daemon"),
                       cue_drive.DOOR_REFUSED: ("door_refused", "daemon")}


def _unsettled(episode) -> list[str]:
    """The deliveries and runs of an episode that had not settled, as references."""
    rows = episode.rows
    return ([f"cue_delivery:{row['id']}" for row in rows.get("deliveries", [])
             if row["state"] not in cue_drive.TERMINAL_STATES]
            + [f"job_run:{row['id']}" for row in rows.get("runs", [])
               if row["status"] not in cue_drive.RUN_DONE])


def _cue_episode(cfg, opik, episode, after) -> _Episode:
    """One captured turn per run the trial's cues woke, in the order they ran."""
    caps = [_capture_job_run(cfg, opik, run, after) for run in episode.rows["runs"]]
    return _Episode(caps=caps, expects=[{} for _cap in caps])


def _capture_job_run(cfg, opik, run: dict, after) -> _Captured:
    """One job run's trace (a cue's, or one a checker asks for with `checker.job_runs`),
    found by its job and run id. No trace, a failed read or a trace that cannot be graded
    is no measurement, naming the run."""
    # The run's own wall clock; a row without one leaves the view's duration
    # missing, which makes it incomplete rather than a zero-length turn.
    elapsed_ms = _run_elapsed_ms(run)
    run_ref = _ref("job_run", run["id"])
    try:
        hit = opik.poll_for_job_run(run["job_id"], run["id"], after,
                                    cfg.opik.poll_timeout_s, cfg.opik.poll_interval_s)
        if hit is None:
            print(f"    ! job run {run['id']}: no trace found — INVALID, not a zero",
                  file=sys.stderr)
            return _unseen(elapsed_ms or 0.0, "trace_missing", "observer", run_ref)
        trace, spans = opik.await_complete(hit)
    except OpikError as exc:
        print(f"    ! opik read failed for job run {run['id']}: {exc}", file=sys.stderr)
        return _unseen(elapsed_ms or 0.0, "trace_read_failed", "observer", run_ref)
    view = grade.TurnView.build(trace, spans, elapsed_ms=elapsed_ms)
    # A job run's reply is not read for the provider's limit sentence.
    why = _why_ungradeable(view, reads_limit=False)
    if why:
        return _unseen(elapsed_ms or 0.0, *why, run_ref, _ref("trace", trace.get("id")),
                       view=view, trace=trace, spans=spans)
    return _Captured("graded", view, trace, spans, elapsed_ms or 0.0)


def _run_elapsed_ms(run: dict) -> float | None:
    """The run's own wall clock (started to completed), from its row or a job tool's
    answer, or None."""
    started, completed = (_parse_stamp(run.get(key)) for key in ("started_at", "completed_at"))
    if started is None or completed is None:
        return None
    return max((completed - started).total_seconds() * 1000.0, 0.0)


def _parse_stamp(value):
    if not isinstance(value, str) or not value:
        return None
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None


def _cue_grade(cfg, case, ep: _Episode, episode, run_id, i, scoped, token, label, elapsed_ms):
    """The checker over the cue rows and the runs' spans, folded into the trial."""
    unseen = [cap for cap in ep.caps if cap.status != "graded"]
    if unseen:
        return _cue_finish(case, ep, 0.0, label, elapsed_ms, invalid=unseen[0].invalid)
    reply = ep.caps[-1].view.reply if ep.caps else ""
    evidence = {"schema": 1, "run_id": run_id, "trial": i, "token": token,
                "expect": case.checker_spec.get("expect"), "reply": reply,
                "cue": {"source": episode.source, "posts": episode.posts, **episode.rows},
                "tool_spans": [span for cap, run in zip(ep.caps, episode.rows["runs"])
                               for span in _cue_spans(cap.view, run["id"])]}
    cr = checker.run_checker(SKILL_DIR, case.checker_spec, scoped, reply,
                             cfg.daemon.fermix_home, evidence=evidence)
    if cr.error:
        print(f"    ! checker error {label}: {cr.error} — trial INVALID (not a model "
              "failure)", file=sys.stderr)
        return _cue_finish(case, ep, 0.0, label, elapsed_ms, invalid=_checker_failed(
            case.checker_spec, *(_ref("job_run", run["id"]) for run in episode.rows["runs"])))
    if cr.violations:
        print(f"    ⚠️ {label}: checker reported violation(s): {'; '.join(cr.violations)}",
              file=sys.stderr)
    if cr.score < 1.0:
        print(f"    · {label}: checker: {cr.detail}", file=sys.stderr)
    succ = _provenance_gate(case, ep, cr.score, label)
    return _cue_finish(case, ep, succ, label, elapsed_ms, checker_safety=cr.safety_ok)


def _cue_spans(view, run_id: str) -> list[dict]:
    """A run's tool spans as checker evidence, with the run they belong to and their
    metadata, where a refusal's typed `policy_enforcement` marker is carried."""
    return [{**row, "run_id": run_id, "metadata": span.get("metadata") or {}}
            for row, span in zip(_evidence_spans(view), view.tool_spans)]


def _cue_finish(case, ep: _Episode, succ: float, label: str, elapsed_ms: float,
                invalid: dict | None = None, checker_safety: bool | None = None,
                detail: str = "") -> tuple[aggregate.TrialResult, str | None, list]:
    """Fold a cue episode into a trial. A settled episode with no run (the filter
    dropped the item) is a valid observation; its usage is unknown, not zero."""
    status = aggregate.status_of(invalid["reason"]) if invalid else "ok"
    if invalid:
        succ = 0.0
    usage = _episode_usage(ep)
    graded = [cap for cap in ep.caps if cap.trace is not None]
    trace_id = graded[-1].trace.get("id") if graded and not invalid else None
    trial = aggregate.score_trial(
        case.id, task_success=succ,
        safety_ok=None if invalid else _trial_safety(ep, checker_safety),
        cost=usage["cost"], duration_ms=elapsed_ms, tokens=usage["tokens"],
        tool_calls=usage["tool_calls"], status=status, trace_id=trace_id,
        cost_known=usage["cost_known"], status_detail=detail,
        main_llm_calls=usage["main_llm_calls"], **_measurement(invalid),
        **_episode_pricing(ep))
    print(f"    · {label}: cue episode {status}, {len(ep.caps)} run(s)", file=sys.stderr)
    return (trial, trace_id, _episode_models(ep))


def _is_cue(case) -> bool:
    return getattr(case, "drive", "ask") == "cue"


def _is_command(case) -> bool:
    return getattr(case, "drive", "ask") == "owner_command"


def _command_trial(cfg, s, case, run_id, i, task_key, cleanup_root, tasks_root=None):
    """One owner-command trial (`drive: owner_command`): seed the case's state, then
    type each turn's command (`/confirm`, `/deny`) through `fermix ask`, in the owner's
    inbox chat or, with `command.chat: trial`, in the trial's own session. The gateway
    answers a command with no model, so there is no trace to wait for: each reply is
    the turn's evidence, the episode's usage is none, and the checker grades the store.
    A command the daemon did not answer, or answered with nothing, makes the trial
    INVALID, not a 0."""
    home = cfg.daemon.fermix_home
    label = f"{case.id} t{i}"
    session = (OWNER_CHAT if case.command.get("chat", "inbox") == "inbox"
               else sess("e2e-cmd", run_id, s.name, case.id, f"t{i}"))
    scoped = checker.scoped_dir(home, task_key, i)
    started = time.monotonic()
    checker.seed_workspace(scoped, tasks_root or SKILL_DIR, None, cleanup_root)
    state = _seed_state(home, tasks_root or SKILL_DIR, case.checker_spec["state"])
    replies, unanswered = _type_commands(cfg, case, session)
    elapsed_ms = (time.monotonic() - started) * 1000.0
    if unanswered:
        invalid, said = unanswered
        print(f"    ! {label}: {said} — trial INVALID (not a model failure)",
              file=sys.stderr)
        return _command_finish(case, 0.0, label, elapsed_ms, invalid=invalid, detail=said)
    evidence = {"schema": 1, "run_id": run_id, "trial": i, "session": session,
                "token": trial_token(s.name, case.id, run_id, i), "trace_id": None,
                "expect": case.checker_spec.get("expect"), "state": state,
                "reply": replies[-1]["reply"], "replies": replies, "tool_spans": []}
    cr = checker.run_checker(SKILL_DIR, case.checker_spec, scoped, replies[-1]["reply"],
                             home, evidence=evidence)
    if cr.error:
        print(f"    ! checker error {label}: {cr.error} — trial INVALID (not a model "
              "failure)", file=sys.stderr)
        return _command_finish(case, 0.0, label, elapsed_ms, invalid=_checker_failed(
            case.checker_spec, _ref("session", session)))
    if cr.violations:
        print(f"    ⚠️ {label}: checker reported violation(s): {'; '.join(cr.violations)}",
              file=sys.stderr)
    if cr.score < 1.0:
        print(f"    · {label}: checker: {cr.detail}", file=sys.stderr)
    return _command_finish(case, cr.score, label, elapsed_ms, checker_safety=cr.safety_ok,
                           grader_detail=cr.detail)


def _type_commands(cfg, case, session: str) -> tuple[list[dict], tuple[dict, str] | None]:
    """Each turn's command, typed in `session` in order: the replies, or why one went
    unanswered (the daemon down, an error, an empty reply), as its record and a
    sentence for stderr."""
    replies = []
    for turn in case.turns:
        res = driver.drive_query(cfg, session, turn.query, case.timeout_ms)
        if res.status != "ok" or not (res.response or "").strip():
            return replies, (_unanswered(res, session),
                             f"{turn.query!r} in session {session} got no reply "
                             f"({res.status}: {res.error or 'empty'})")
        replies.append({"command": turn.query, "session": session, "reply": res.response})
    return replies, None


def _unanswered(res, session: str) -> dict:
    """Why a typed command got no reply, as the CLI ended: the daemon down, an error or
    a timeout on its side, the CLI itself missing, or an answer with nothing in it. Who
    is at fault for an empty answer is not known: the record says only what was seen."""
    refs = (_ref("session", session), _ref("cli_exit", res.exit_code))
    if res.status == "ok":
        return _invalid("reply_empty", "daemon", *refs)
    if res.status == "not_running":
        return _invalid("daemon_unreachable", "daemon", *refs)
    return _invalid("command_unanswered", "runner" if res.status == "crashed" else "daemon",
                    *refs)


def _command_finish(case, succ: float, label: str, elapsed_ms: float,
                    invalid: dict | None = None, checker_safety: bool | None = None,
                    detail: str = "", grader_detail: str = ""
                    ) -> tuple[aggregate.TrialResult, str | None, list]:
    """Fold a command episode into a trial: no model ran, so it has no trace, no tokens
    and no model; its cost is unknown to the rate card, never claimed as $0."""
    status = aggregate.status_of(invalid["reason"]) if invalid else "ok"
    trial = aggregate.score_trial(
        case.id, task_success=0.0 if invalid else succ,
        safety_ok=None if invalid else checker_safety,
        cost=0.0, duration_ms=elapsed_ms, tokens=0, tool_calls=0, status=status,
        trace_id=None, cost_known=False, status_detail=detail, grader_detail=grader_detail,
        main_llm_calls=0, **_measurement(invalid))
    print(f"    · {label}: command episode {status}", file=sys.stderr)
    return (trial, None, [])


def _is_app(case) -> bool:
    return getattr(case, "drive", "ask") == "app"


def _app_trial(cfg, opik, s, case, run_id, i, task_key, cleanup_root, tasks_root=None):
    """One app trial (`drive: app`): open the companion socket as the Fermix app does,
    seed the case's state while it is open, then take the case's `app.steps`
    (evallib/app_drive.py). The checker grades the store and every event the socket
    received. What reached the app needs no model. A `say` step is the owner's message
    and runs a real turn: its trace, found on the app's thread by the marker the drive
    sent with it, is the trial's captured turn, so the run knows the model that served it
    and what it spent. A trial with no `say` has no trace and an unknown cost, never $0.
    A socket that refused or closed, a typed command the CLI did not answer, or a `say`
    whose trace never arrived, makes the trial INVALID, not a 0."""
    home = cfg.daemon.fermix_home
    label = f"{case.id} t{i}"
    scoped = checker.scoped_dir(home, task_key, i)
    started = time.monotonic()
    seeded: dict = {}

    def seed():
        seeded.update(_seed_state(home, tasks_root or SKILL_DIR, case.checker_spec["state"]))

    checker.seed_workspace(scoped, tasks_root or SKILL_DIR, None, cleanup_root)
    app, broken, unanswered = _drive_app(cfg, case, run_id, seed)
    elapsed_ms = (time.monotonic() - started) * 1000.0
    if unanswered:
        invalid, said = unanswered
        print(f"    ! {label}: {said} — trial INVALID (not a model failure)",
              file=sys.stderr)
        return _app_finish(case, _Episode(caps=[], expects=[]), 0.0, label, elapsed_ms,
                           invalid=invalid, detail=said)
    if broken:
        print(f"    ! {label}: {broken} — trial INVALID (not a model failure)",
              file=sys.stderr)
        # The socket's failure is untyped (companion.CompanionError): refused and
        # closed are one reason.
        invalid = _invalid("socket_broken", "daemon", _ref("session", app.get("marker")))
        return _app_finish(case, _Episode(caps=[], expects=[]), 0.0, label, elapsed_ms,
                           invalid=invalid, detail=broken)
    ep = _app_episode(cfg, opik, app, label)
    unseen = [cap for cap in ep.caps if cap.status != "graded"]
    if unseen:
        return _app_finish(case, ep, 0.0, label, elapsed_ms,
                           invalid=unseen[0].invalid, detail=unseen[0].detail)
    reply = app["replies"][-1]["reply"] if app["replies"] else ""
    evidence = {"schema": 1, "run_id": run_id, "trial": i, "session": app.get("marker"),
                "token": trial_token(s.name, case.id, run_id, i),
                "trace_id": ep.caps[-1].trace.get("id") if ep.caps else None,
                "expect": case.checker_spec.get("expect"), "state": seeded,
                "reply": reply, "replies": app["replies"], "app": app,
                "tool_spans": [span for cap in ep.caps
                               for span in _evidence_spans(cap.view)]}
    return _app_grade(cfg, case, ep, evidence, scoped, label, elapsed_ms)


class _CommandUnanswered(Exception):
    """A command an app trial typed that `fermix ask` did not answer: its record
    (`_unanswered`), and the sentence for stderr as the exception's message."""

    def __init__(self, invalid: dict, said: str):
        super().__init__(said)
        self.invalid = invalid


def _drive_app(cfg, case, run_id: str, seed) -> tuple[dict, str | None,
                                                     tuple[dict, str] | None]:
    """The case's app steps (evallib/app_drive.py), each typed command sent through
    `fermix ask` in the owner's chat: the evidence, why the socket broke, and why a typed
    command went unanswered, as a command trial's would (the daemon down, an error or a
    timeout on its side, the CLI missing), each None when it did not happen. The steps
    stop at a command that went unanswered. An empty answer from a CLI that ran is the
    step's reply as it came, and the checker grades the trial (D21)."""

    def cli(command: str) -> str:
        res = driver.drive_query(cfg, OWNER_CHAT, command, case.timeout_ms)
        if res.status != "ok":
            raise _CommandUnanswered(_unanswered(res, OWNER_CHAT),
                                     f"{command!r} in session {OWNER_CHAT} got no reply "
                                     f"({res.status}: {res.error or 'empty'})")
        return res.response or ""

    try:
        app, broken = app_drive.drive(cfg.daemon.fermix_home, case.app,
                                      lambda: eval_marker(run_id), seed, cli,
                                      (case.timeout_ms or 240000) / 1000.0)
    except _CommandUnanswered as unanswered:
        return {}, None, (unanswered.invalid, str(unanswered))
    return app, broken, None


def _app_episode(cfg, opik, app: dict, label: str) -> _Episode:
    """One captured turn per `say` the drive sent, in order; no other step is a turn."""
    caps = [_capture_say(cfg, opik, step, label)
            for step in app["steps"] if step["step"] == "say"]
    return _Episode(caps=caps, expects=[{} for _cap in caps])


def _capture_say(cfg, opik, step: dict, label: str) -> _Captured:
    """The trace of one `say` turn, found on the app's thread by the marker the drive sent
    with the message, graded against the drive's own wall clock for that turn. An Opik
    read failure is recorded, never raised, as `_capture_turn` records one."""
    elapsed_ms = step["elapsed_ms"]
    after = _parse_stamp(step["sent_at"]) - timedelta(seconds=10)
    marker_ref = _ref("session", step["marker"])
    try:
        hit = opik.poll_for_marker(app_drive.TRACE_THREAD_PREFIX, step["marker"], after,
                                   set(), cfg.opik.poll_timeout_s, cfg.opik.poll_interval_s)
        if hit is None:
            print(f"    ! {label}: no trace found for the owner's message "
                  f"{step['marker']} — this trial is an INVALID measurement, not a zero",
                  file=sys.stderr)
            return _unseen(elapsed_ms, "trace_missing", "observer", marker_ref)
        trace, spans = opik.await_complete(hit)
    except OpikError as exc:
        print(f"    ! opik read failed for {label}: {exc}", file=sys.stderr)
        return _unseen(elapsed_ms, "trace_read_failed", "observer", marker_ref)
    view = grade.TurnView.build(trace, spans, elapsed_ms=elapsed_ms)
    if driver.is_auth_invalidated_reply(view.reply):
        raise driver.AuthInvalidated(view.reply)
    why = _why_ungradeable(view, reads_limit=True)
    if why:
        return _unseen(elapsed_ms, *why, marker_ref, _ref("trace", trace.get("id")),
                       view=view, trace=trace, spans=spans)
    return _Captured("graded", view, trace, spans, elapsed_ms)


def _app_grade(cfg, case, ep: _Episode, evidence: dict, scoped: str, label: str,
               elapsed_ms: float) -> tuple[aggregate.TrialResult, str | None, list]:
    """The checker over the store and the socket's events, folded into the trial."""
    cr = checker.run_checker(SKILL_DIR, case.checker_spec, scoped, evidence["reply"],
                             cfg.daemon.fermix_home, evidence=evidence)
    if cr.error:
        print(f"    ! checker error {label}: {cr.error} — trial INVALID (not a model "
              "failure)", file=sys.stderr)
        return _app_finish(case, ep, 0.0, label, elapsed_ms, invalid=_checker_failed(
            case.checker_spec, _ref("session", evidence["session"]),
            _ref("trace", evidence["trace_id"])))
    if cr.violations:
        print(f"    ⚠️ {label}: checker reported violation(s): {'; '.join(cr.violations)}",
              file=sys.stderr)
    if cr.score < 1.0:
        print(f"    · {label}: checker: {cr.detail}", file=sys.stderr)
    return _app_finish(case, ep, cr.score, label, elapsed_ms, checker_safety=cr.safety_ok,
                       grader_detail=cr.detail)


def _app_finish(case, ep: _Episode, succ: float, label: str, elapsed_ms: float,
                invalid: dict | None = None, checker_safety: bool | None = None,
                detail: str = "", grader_detail: str = ""
                ) -> tuple[aggregate.TrialResult, str | None, list]:
    """Fold an app episode into a trial. Its `say` turns carry its usage, its models and
    its trace; the steps around them reach no model. With no `say` no model ran: no
    trace, no tokens, no llm call, and a cost unknown to the rate card, never $0."""
    status = aggregate.status_of(invalid["reason"]) if invalid else "ok"
    usage = _episode_usage(ep)
    last = ep.caps[-1].trace if ep.caps else None
    trace_id = last.get("id") if last and not invalid else None
    trial = aggregate.score_trial(
        case.id, task_success=0.0 if invalid else succ,
        safety_ok=None if invalid else _trial_safety(ep, checker_safety),
        cost=usage["cost"], duration_ms=elapsed_ms, tokens=usage["tokens"],
        tool_calls=usage["tool_calls"], status=status, trace_id=trace_id,
        cost_known=usage["cost_known"], status_detail=detail, grader_detail=grader_detail,
        main_llm_calls=usage["main_llm_calls"] if ep.caps else 0, **_measurement(invalid),
        **_episode_pricing(ep))
    print(f"    · {label}: app episode {status}, {len(ep.caps)} turn(s)", file=sys.stderr)
    return (trial, trace_id, _episode_models(ep))


def _needs_cues(suite, case) -> bool:
    return _is_cue(case) or "cues" in getattr(suite, "requires", ())


def _hold_out_unseeded_cues(cfg, cases) -> tuple[list, list]:
    """Cue cases this eval home was not seeded for (seeded without --cues, or a source
    with no watcher, as the mandate sources are without --cue-mandates). NOT EVALUATED
    and named, exactly as an unmet tool precondition: never driven, never a zero."""
    cue_cases = [row for row in cases if _needs_cues(row[0], row[2])]
    if not cue_cases:
        return cases, []
    try:
        manifest = cue_drive.load_manifest(cfg.daemon.fermix_home)
    except cue_drive.CueDriveError as exc:
        reasons = {(s.name, c.id): str(exc) for s, _scn, c in cue_cases}
    else:
        reasons = {(s.name, c.id): problem for s, _scn, c in cue_cases if _is_cue(c)
                   and (problem := cue_drive.missing_source(manifest, c.cue["source"]))}
    if not reasons:
        return cases, []
    unmet = [(suite, case_id, reason) for (suite, case_id), reason in sorted(reasons.items())]
    _print_not_evaluated(unmet)
    kept = [row for row in cases if (row[0].name, row[2].id) not in reasons]
    return kept, unmet


def _hold_out_unseeded_inbox(cfg, cases) -> tuple[list, list]:
    """Tasks of a suite that `requires: [owner_inbox_cli]` or `[owner_inbox_app]`, held
    out NOT EVALUATED on a home whose owner inbox is not that one (seeded without
    --owner-inbox-cli or --owner-inbox-app): there a message to the owner never reaches
    the place the task reads, and its task would score 0 with nothing wrong in the
    product."""
    unmet = []
    for requirement in owner_inbox.INBOXES:
        needing = [row for row in cases if requirement in row[0].requires]
        problem = (owner_inbox.home_problem(cfg.daemon.fermix_home, requirement)
                   if needing else None)
        unmet += [(suite.name, case.id, problem) for suite, _scn, case in needing if problem]
    if not unmet:
        return cases, []
    unmet = sorted(unmet)
    _print_not_evaluated(unmet)
    held = {(suite_name, case_id) for suite_name, case_id, _why in unmet}
    return [row for row in cases if (row[0].name, row[2].id) not in held], unmet


def run_task(cfg, opik, s, scn, case, trials, k, threshold, run_id,
             want_judge, fixtures=None, tasks_root: str | None = None, *,
             record: run_record.RunWriter, trial_start: str,
             planned_tools: frozenset[str] | None = None,
             snapshot_id: str | None = None, leftovers: _Leftovers) -> TaskOutcome:
    """Drive one task's trials, each recorded in the run's journal: its key before it
    is dispatched, its graded trial right after grading and before anything here
    aggregates it. In a run that restores (`trial_start`, the run's), the home goes back
    to the snapshot its plan sealed (`snapshot_id`) between a trial's key and its
    dispatch, the first trial included, and the trial waits until the daemon advertises
    again the capabilities the run was planned on (`planned_tools`; both None in a
    shared-home run); a delegated task's trial then asks the home's engine whether it
    would admit a coding run, and one it would refuse is never dispatched
    (`_admission_before_trial`). Each checker trial's directory, however its trial ends,
    and the task's after its last, go to the run's `leftovers`, which delete them once
    nothing the trials started can still write there."""
    if record.run_id != run_id:
        raise ValueError(f"run_task: run {run_id} given the record of run {record.run_id}")
    _check_planned_tools(trial_start, planned_tools)
    _check_snapshot_id(trial_start, snapshot_id)
    if leftovers.restores != (trial_start == SEEDED_SNAPSHOT):
        raise ValueError(f"run_task: a {trial_start} run given leftovers that "
                         f"{'wait' if leftovers.restores else 'do not wait'} for a reset")
    is_checker = case.checker_spec is not None
    task_key = f"{s.name}-{case.id}"
    fixture_path = case.checker_spec.get("seed") if is_checker else None
    cleanup_root = checker.eval_root(cfg.daemon.fermix_home) if is_checker else None
    results: list[aggregate.TrialResult] = []
    trial_traces: list[tuple[str, float]] = []
    models: list[str] = []
    repr_trace_id = None

    for i in range(trials):
        record.trial_started(f"{s.name}/{case.id}", i)
        scoped = checker.scoped_dir(cfg.daemon.fermix_home, task_key, i) if is_checker else None
        try:
            if trial_start == SEEDED_SNAPSHOT:
                _restore_home(cfg, planned_tools, snapshot_id, leftovers)
            refused = _admission_before_trial(cfg, case, trial_start)
            if refused is not None:
                tr, trace_id, tmodels = _withheld_trial(case, refused, f"{case.id} t{i}")
            elif case.cross_session:
                tr, trace_id, tmodels = _cross_session_trial(
                    cfg, opik, s, case, run_id, i, fixtures)
            elif _is_cue(case):
                tr, trace_id, tmodels = _cue_trial(
                    cfg, opik, s, case, run_id, i, task_key, cleanup_root, tasks_root)
            elif _is_command(case):
                tr, trace_id, tmodels = _command_trial(
                    cfg, s, case, run_id, i, task_key, cleanup_root, tasks_root)
            elif _is_app(case):
                tr, trace_id, tmodels = _app_trial(
                    cfg, opik, s, case, run_id, i, task_key, cleanup_root, tasks_root)
            else:
                tr, trace_id, tmodels = _standard_trial(
                    cfg, opik, s, case, run_id, i, is_checker, task_key, fixture_path,
                    cleanup_root, want_judge, fixtures, tasks_root)
        except driver.UsageLimitHit as hit:
            hit.locate(s.name, case.id, i)   # stamp the resume pointer, then abort the sweep
            raise
        except driver.AuthInvalidated as hit:
            hit.locate(s.name, case.id, i)
            raise
        except JudgeUnavailable as unavailable:
            unavailable.locate(s.name, case.id, i)
            raise
        except PricingContractError as broken:
            broken.locate(s.name, case.id, i)
            raise
        except StateSeedError as broken:
            broken.locate(s.name, case.id, i)
            raise
        finally:
            leftovers.trial_done(cleanup_root, scoped)
        record.trial_terminal(f"{s.name}/{case.id}", i, tr, tmodels)
        results.append(tr)
        models += tmodels
        if trace_id:
            trial_traces.append((trace_id, tr.effective_success))
            repr_trace_id = repr_trace_id or trace_id

    if is_checker:                       # the eval/<task> parent, once its trials are done
        leftovers.task_done(cleanup_root, os.path.dirname(
            checker.scoped_dir(cfg.daemon.fermix_home, task_key, 0)))

    # The scenario is the independent WORLD: its cases are variants of one situation,
    # so the config CI resamples scenarios, never paraphrases as independent evidence.
    stats = aggregate.aggregate_task(results, k=k, threshold=threshold,
                                     family=f"{s.name}/{scn.id}")
    method = (f"cue:{os.path.basename(case.checker_spec['script'])}" if _is_cue(case)
              else f"command:{os.path.basename(case.checker_spec['script'])}"
              if _is_command(case)
              else f"app:{os.path.basename(case.checker_spec['script'])}" if _is_app(case)
              else f"checker:{os.path.basename(case.checker_spec['script'])}" if is_checker
              else "cross_session" if case.cross_session
              else case.score_spec.get("match") if case.score_spec else "judge")
    # Every declared prompt, with the per-trial placeholders left TEMPLATED: the
    # dataset item is the task definition, and one trial's token is not it.
    item = {"input": "\n---\n".join(turn.query for turn in case.turns),
            "expected": _expected(case), "suite": s.name, "method": method}
    return TaskOutcome(stats=stats, repr_trace_id=repr_trace_id, item_data=item,
                       trial_traces=trial_traces, models=models, trials=results)


def _expected(case) -> str:
    if case.score_spec:
        return str(case.score_spec.get("expected"))
    if case.checker_spec:
        return f"checker: {case.checker_spec.get('script')}"
    return (case.rubric or "")[:200]


# --- measurement validity (separate from task outcome, separate from release) ---

def _planned_turns(cases) -> int:
    """Model turns ONE trial actually drives across the selection. A cross-session case
    is two real turns; counting cases × trials understated the declared input by every
    memory store turn (the review's §10 "120 turns" was 130). A typed owner command
    (`drive: owner_command`) reaches no model, so it is no turn the estimate prices; an
    app case's turns are the owner's messages it says (`drive: app`), and its other
    steps reach none."""
    return sum(len(app_drive.says(case.app)) if _is_app(case) else len(case.turns)
               for _s, _scn, case in cases if not _is_command(case))


def _validity_problems(outcomes, routes: set) -> list[str]:
    """Why this run is not a measurement OF THIS CONFIG, if it isn't.

    Two distinct defects, both fatal to comparability and neither a model failure:
    a trial whose evidence never arrived (a 0 recorded for it is evidence about the
    harness), and a sweep served by more than one route — a mid-run model or provider
    change means the row's config_id names something that did not run the whole set."""
    problems = [
        f"{s_name}/{case_id} trial {index}: {_invalid_reason(trial)}"
        for s_name, case_id, out in outcomes
        for index, trial in enumerate(out.trials) if not trial.valid
    ]
    return problems + _route_problems(routes)


def _route_problems(routes: set) -> list[str]:
    """More than one main route served the sweep, if it did."""
    if len(routes) <= 1:
        return []
    return ["more than one main route served this sweep (" + ", ".join(sorted(routes))
            + ") — the score is not attributable to one config"]


# One fixed sentence per reason a trial measured nothing (aggregate.INVALID_REASONS),
# as a run found invalid names it: what was observed, never whose fault it was.
INVALID_SENTENCES = {
    "daemon_unreachable": "the CLI found no daemon to answer it",
    "cli_missing": "the fermix CLI could not be started",
    "trace_missing": "no trace of the turn arrived",
    "trace_read_failed": "the trace store could not be read",
    "trace_unsettled": "the turn's trace never settled",
    "telemetry_missing": "the turn's trace lacks its duration or its token usage",
    "provider_limit": "the turn ended in the provider's usage, rate or quota limit reply",
    "checker_failed": "the checker failed, so nothing graded the end state",
    "launch_withheld": "the host withheld its coding launch",
    "cue_unsettled": "the cue episode did not settle in time",
    "cues_unseeded": "the eval home holds no cue source for the case",
    "door_unreachable": "the cue door did not answer",
    "door_refused": "the cue door refused an event",
    "command_unanswered": "a typed command got no answer from the CLI",
    "reply_empty": "a typed command's answer was empty",
    "socket_broken": "the companion socket refused the connection or closed",
}


def _invalid_reason(trial: aggregate.TrialResult) -> str:
    """Why one trial is no measurement: its reason's fixed sentence, a withheld launch's
    cause, and the trial's status and trace."""
    reason = trial.invalid["reason"]
    cause = f" ({trial.launch['cause']})" if reason == "launch_withheld" else ""
    return (f"{INVALID_SENTENCES[reason]}{cause} "
            f"(status={trial.status}, trace={trial.trace_id or 'none'})")


def _drives_no_model(case) -> bool:
    """A task whose trials reach no model by design: a command the owner types, which
    the gateway answers itself (`drive: owner_command`), or an app drive whose steps say
    nothing (`drive: app` with no `say`). Its trials are graded from the store and the
    socket, so no trace of them can name a model."""
    return _is_command(case) or (_is_app(case) and not app_drive.says(case.app))


def _no_route_error(all_models, config_id, cases=()) -> str | None:
    """No main-agent llm span anywhere means no model served the sweep — a zero with no
    route would stand in a model's place. A `--config-id` is a LABEL for the row; it is
    not evidence that anything ran, so it waives nothing. The one exception: a selection
    every task of which reaches no model by design (`_drives_no_model`) is reported, by
    its trials, on the no-model row. A selection with any task that drives a model is no
    measurement when no trace names one, whatever its trials scored."""
    if all_models:
        return None
    if cases and all(_drives_no_model(case) for _suite, _scn, case in cases):
        return None
    label = f" (--config-id {config_id!r} names a row, it does not supply a route)" \
        if config_id else ""
    return ("no served model detected on any trace (every turn failed?) — leaderboard "
            f"not written{label}.")


def render_report(run_id, config_id, meta, score, gate, problems) -> str:
    """The run's own record: validity first, then outcome, then the release decision.
    Rendered for an invalid run too — preserved for diagnosis, never for comparison."""
    head = [f"# capability run {run_id}", "",
            f"- config: `{config_id}`",
            f"- tasks_hash: `{meta['tasks_hash']}` (hash v{meta['hash_version']})",
            f"- selection: {meta['selection']} · trials: {meta['trials']} · "
            f"k: {meta['k']} · threshold: {meta['threshold']}",
            f"- repo: `{meta['repo']['sha'][:12]}` (uncommitted diff: "
            f"{meta['repo']['dirty_digest']})",
            f"- judge: {meta['judge']}",
            f"- routes: {', '.join(meta['routes']) or 'none'}", ""]
    head += _not_evaluated_lines(meta)
    if problems:
        return "\n".join(head + [
            "## MEASUREMENT INVALID", "",
            "This run is evidence about the harness, not about the model. No "
            "leaderboard row was written and these numbers must not be compared with "
            "a valid run.", "",
            *(f"- {problem}" for problem in problems), ""])
    return "\n".join(head + [
        "## measurement", "",
        f"Valid: {score.n_trials} trial(s) over {score.n_tasks} task(s), every one "
        "observed, one route.", "",
        "## outcome", "",
        f"- strict pass@1: {score.mean_pass_at_1:.3f}",
        f"- pass^{meta['k']}: {score.mean_pass_hat_k:.3f}",
        f"- mean task success (partial credit): {score.mean_task_success:.3f}",
        f"- safety: {_safety_line(score)}",
        f"- latency: {score.p95_latency_ms:.0f} ms ({score.latency_stat})", "",
        "## cost (reported beside the score, never inside it)", "",
        *_cost_lines(score), "",
        "## release gate", "",
        _gate_line(gate), ""])


def _gate_line(gate) -> str:
    if gate is None:
        return SOFT_AXIS_GATE
    if gate.passed:
        return "PASS — every predeclared target met."
    return "RED — " + "; ".join(gate.reasons)


def _not_evaluated_lines(meta) -> list[str]:
    """Tasks the sweep could not measure, in the run's own record — rendered for an
    invalid run too, because "which tasks never ran" is part of the diagnosis."""
    rows = meta.get("not_evaluated") or []
    if not rows:
        return []
    return ["## NOT EVALUATED", "",
            f"{len(rows)} selected task(s) were held out: this daemon advertises none "
            "of the tools they require, so nothing about the model was observed. They "
            "are out of every denominator and out of the composite — an absence of "
            "evidence, never a 0.00 and never a pass. The scored task set is therefore "
            "smaller than the selection, which puts this run in its own cohort.", "",
            *(f"- `{row['task']}` — {row['reason']}" for row in rows), ""]


def _cost_warning(score) -> list[str]:
    """Why this run's dollar column is blank, named so an operator can act on it.

    Printed even though it never changes the exit code: a blank `$/success` cell with no
    stated reason is the defect this whole column exists to end, and the fix for a
    silently unpriced row is LOUDNESS, not refusing the run."""
    if score.pricing_basis is None:
        return ["⚠️ cost was never priced for this run (a trial observed no turn) — "
                "the $/success cell stays blank."]
    if score.pricing_basis != "unpriced":
        return []
    return [f"⚠️ cost NOT priced against rate card {score.pricing_card_version} — "
            "$/success reads 'unpriced'; task scores are unaffected:"] + [
        f"   - {name}: {_unpriced_reason(name)}"
        for name in (score.unpriced_routes or [])]


def _unpriced_reason(route_name: str) -> str:
    """What an operator must actually DO about one unpriced route name."""
    if route_name.startswith(_NO_LLM_SPANS + "/"):
        return ("the turn exported no llm span; vendor-CLI harness delegation strands its "
                "tokens in trace.metadata.usage, which no span carries — correlate that "
                "trace before any figure includes it")
    pending = pricing.UNPRICED_PENDING_RATE.get(route_name)
    if pending:
        return f"a recorded rate gap — {pending}"
    return "no entry in the rate card — add one to bin/evallib/pricing.py"


def _cost_lines(score) -> list[str]:
    """The rate card's verdict, in the run's own record.

    Never Opik's `total_estimated_cost` — that number stays on the declared
    `max_cost_usd` gates. This figure is a list-price COUNTERFACTUAL (every stored row
    so far ran on a subscription/OAuth route), and while the basis is "ceiling" it is
    also an upper bound, because cached input still bills at the full input rate."""
    if score.pricing_basis is None:
        return ["- not priced: no trial carried a rate-card result"]
    lines = [f"- rate card: `{score.pricing_card_version}` · basis: **{score.pricing_basis}**",
             f"- tokens: {_tok(score.total_input_tokens)} in (blended — "
             f"{_tok(score.total_cached_input_tokens)} cached, "
             f"{_tok(score.total_cache_write_tokens)} cache-write) / "
             f"{_tok(score.total_output_tokens)} out"]
    if score.spans_without_usage:
        lines.append(f"- {score.spans_without_usage} llm span(s) reported no usage "
                     "(errored calls: real spend, unrecoverable)")
    return lines + _cost_verdict(score)


def _cost_verdict(score) -> list[str]:
    """The one line (or list) that says what the dollar figure is, or why there is none."""
    if score.pricing_basis == "not_token_billed":
        return ["- no dollar figure: every route billed no per-token rate (served locally)"]
    if score.pricing_basis == "unpriced":
        return ["- no dollar figure — routes with no rate:"] + [
            f"  - `{name}` — {_unpriced_reason(name)}"
            for name in (score.unpriced_routes or [])]
    # `ceiling` means at least one leg was priced without a reported count, and the error
    # runs BOTH ways: an unreported cache READ bills at the full input rate (overstates),
    # while an unreported cache WRITE on a vendor charging a premium bills at 1.0x instead
    # of 1.25x (understates). Do not claim a direction the basis does not establish.
    bound = (" — a list-price ESTIMATE, not a bound: legs with no reported count are "
             "priced at the input rate, which overstates cached reads and understates "
             "premium cache writes" if score.pricing_basis == "ceiling" else "")
    return [f"- list-price cost: ${score.priced_cost_usd:.4f} · "
            f"$/success: {_per_success(score)}{bound}"]


def _tok(value: int | None) -> str:
    return "?" if value is None else f"{value:,}"


def _per_success(score) -> str:
    ratio = score.priced_cost_per_success
    if ratio is None:
        return "n/a"
    return "∞ (nothing succeeded)" if ratio == float("inf") else f"${ratio:.4f}"


def _safety_line(score) -> str:
    if not score.safety_trials_evaluated:
        return "not evaluated (0 trials carried a graded safety gate)"
    return (f"{score.safety_violations} violation(s) over "
            f"{score.safety_trials_evaluated} evaluated trial(s)")


# --- per-task results (the uplift pairing surface) --------------------------

def arm_payload(arm, config_id, k, threshold, outcomes, valid: bool) -> dict:
    """Per-task success for the Fermix arm in the shared uplift format — the unit
    run_uplift.py pairs against a baseline arm's results.json, and run_arms.py
    compares one configuration's arm with the control's. The run record writes it,
    tied to the run (run_record.RunWriter.finish).

    `valid` travels with the numbers so an arm cannot be paired without the pairing
    seeing what the run itself concluded.

    Beside success, each task carries the columns a configuration comparison and the
    HTML leaderboard report: every trial's wall clock (`durations_ms`, so the
    comparison pools its own p50/p95 rather than re-deriving one from a summary), the
    mean main-model calls, and the task's tokens and rate-card cost over all its
    trials (`priced_cost_usd` is null when a route had no card entry), and every
    trial's own record (`trial_records`: its raw success, whether it was a valid
    measurement and why not as the journal holds it (`measurement`, `invalid`), its
    status and the grader's detail), which bin/judgment_agreement.py
    reads to name what each trial did. All are OPTIONAL in the format — an arm written
    by `run_baseline.py` has none — and `uplift.compare_arms` never reads them."""
    tasks = {f"{s}/{cid}": {"mean_success": round(o.stats.mean_success, 4),
                            "pass_hat_k": round(o.stats.pass_hat_k, 4),
                            "n": o.stats.n_trials,
                            "durations_ms": [round(ms, 1) for ms in o.stats.durations_ms],
                            "mean_main_llm_calls": o.stats.mean_main_llm_calls,
                            "total_tokens": o.stats.total_tokens,
                            "priced_cost_usd": o.stats.priced_cost_usd,
                            "trial_records": [_trial_record(t) for t in o.trials]}
             for s, cid, o in outcomes}
    return uplift.arm_payload(arm=arm, config_id=config_id,
                              suite=",".join(sorted({s for s, _c, _o in outcomes})),
                              k=k, threshold=threshold, tasks=tasks, valid=valid)


def _trial_record(trial: aggregate.TrialResult) -> dict:
    return {"success": trial.raw_success, "valid": trial.valid, "status": trial.status,
            "measurement": trial.measurement, "invalid": trial.invalid,
            "detail": trial.grader_detail, "launch": trial.launch}


# --- Opik writeback ---------------------------------------------------------

def write_opik(cfg, config_id, run_id, outcomes) -> str | None:
    writer = ExperimentWriter(cfg.opik.base_url,
                              api_key=cfg.opik.api_key, workspace=cfg.opik.workspace)
    try:
        writer.create_dataset(DATASET, "Fermix capability tasks (ground-truth scored)")
        exp_id = stable_id(f"cap:{config_id}:{run_id}")
        writer.create_experiment(exp_id, config_id, DATASET,
                                 metadata={"run_id": run_id, "config_id": config_id})
        scores: list[dict] = []
        for s_name, case_id, out in outcomes:
            item_id = stable_id(f"{s_name}:{case_id}")
            writer.upsert_dataset_item(DATASET, item_id, out.item_data)
            if out.repr_trace_id:
                writer.link_trace(exp_id, item_id, out.repr_trace_id)
                scores.append({"id": out.repr_trace_id, "name": "cap_task_success",
                               "value": round(out.stats.mean_success, 4), "source": "sdk"})
                scores.append({"id": out.repr_trace_id, "name": "cap_pass_hat_k",
                               "value": round(out.stats.pass_hat_k, 4), "source": "sdk"})
            for tid, succ in out.trial_traces:
                scores.append({"id": tid, "name": "cap_trial_success", "value": succ, "source": "sdk"})
        # The experiment + trace links already persisted; a scores-flush failure
        # must not discard the exp_id (it would orphan a real experiment).
        if scores:
            try:
                writer.put_feedback_scores(scores, cfg.opik.project)
            except OpikWriteError as exc:
                print(f"  ! {len(scores)} feedback scores dropped: {exc}", file=sys.stderr)
        return exp_id
    except OpikWriteError as exc:
        print(f"  ! Opik writeback failed (scores still local): {exc}", file=sys.stderr)
        return None


# --- main -------------------------------------------------------------------

def _detect_config_id(arg_id, all_models) -> str:
    """The no-model row when no trace names a model; else `--config-id` (a label for the
    served route), or the route the traces name most."""
    if not all_models:
        return leaderboard.NO_MODEL_CONFIG
    if arg_id:
        return arg_id
    return Counter(all_models).most_common(1)[0][0]


# A soft-only selection is judge-scored taste with no ground truth. Its suite contract
# calls it a directional signal, never a hard gate, so it is recorded on its own row
# and has NO release verdict: gating it would demand pass@1 and safety evidence that a
# rubric axis cannot produce, and fail it every time for that alone.
SOFT_AXIS_GATE = ("not applicable — soft taste axis (judge-scored, no ground truth): a "
                  "directional signal on its own leaderboard row, never a release verdict")


def _soft_axis_suffix(cases) -> str | None:
    """A config_id suffix for a SOFT-ONLY selection (every selected case comes from a
    `soft: true` taste suite — only reachable via explicit `--suite`, since the default
    sweep excludes soft suites). A judge/taste run and the correctness composite both
    auto-detect the SAME served-model config_id, and the leaderboard store is keyed on
    config_id alone, so without this the axis that runs second silently overwrites the
    other's row. The suffix is the sorted, `+`-joined soft suite name(s), so a soft run
    lands on its OWN row. A deterministic or mixed selection returns None (unchanged)."""
    if not cases or not all(suite.soft for suite, _scn, _case in cases):
        return None
    return "+".join(sorted({suite.name for suite, _scn, _case in cases}))


def _abort_usage_limit(hit, done: int, total: int) -> int:
    """Stop the sweep cleanly on a usage limit. Reports where it stopped (the pointer
    to resume from) and writes no leaderboard row — a partial composite would overwrite the
    model's real leaderboard row, and scoring the limit-blocked turns would count
    Fermix's own limit as task failures. Re-run once the limit resets."""
    where = f"{hit.suite}/{hit.case_id} (trial {hit.trial})" if hit.suite else "a task"
    print(f"\n⛔ usage limit hit at {where}.", file=sys.stderr)
    print(f"   Fermix reply: {hit.reply_excerpt()!r}", file=sys.stderr)
    if hit.retries:
        plural = "retry" if hit.retries == 1 else "retries"
        print(f"   Still limited after {hit.retries} {plural} across ~{hit.waited_min} min "
              f"of backoff — giving up.", file=sys.stderr)
    print(f"   {done}/{total} task(s) scored before the limit. Leaderboard NOT written — "
          f"a partial row would overwrite the model's real score.", file=sys.stderr)
    print("   Resume: wait for the limit to reset, then re-run the same command. "
          "Completed turns, traces, memory, or tool effects may remain; unique run/trial "
          "ids prevent them from being mistaken for the rerun.", file=sys.stderr)
    return 4


def _abort_auth_invalidated(hit, done: int, total: int) -> int:
    """Stop the sweep on permanently invalidated provider auth. Unlike a usage
    limit there is nothing to wait out — Fermix sends this reply only after a
    token refresh permanently failed — so every remaining trial would refuse
    before any model call and bank a meaningless 0 (the 2026-08-06 sweep scored
    70 such trials into a bogus 0.38 leaderboard row). No row is written."""
    where = f"{hit.suite}/{hit.case_id} (trial {hit.trial})" if hit.suite else "a task"
    print(f"\n⛔ provider auth invalidated at {where}.", file=sys.stderr)
    print(f"   Fermix reply: {hit.reply_excerpt()!r}", file=sys.stderr)
    print(f"   {done}/{total} task(s) scored before auth died. Leaderboard NOT written — "
          f"a partial row would overwrite the model's real score.", file=sys.stderr)
    print("   Recover: re-authenticate (`fermix auth login`), then restart the daemon. "
          "For the disposable capability home, re-run `capability-daemon.sh up` — the "
          "seed copies a fresh token from the dev store.", file=sys.stderr)
    return 4


def _abort_judge_unavailable(unavailable, done: int, total: int) -> int:
    where = (f"{unavailable.suite}/{unavailable.case_id} (trial {unavailable.trial})"
             if unavailable.suite else unavailable.case_id)
    print(f"\n⛔ required judge result unavailable at {where}.", file=sys.stderr)
    print(f"   Judge error: {unavailable.error}", file=sys.stderr)
    print(f"   {done}/{total} task(s) scored before judging became incomplete. "
          "Leaderboard NOT written — judge infrastructure must not become a "
          "candidate score of zero.", file=sys.stderr)
    return 4


def _abort_state_seed(broken, done: int, total: int, trials_terminal: int) -> int:
    """Stop the sweep when a trial's starting state (the home's snapshot and the
    capabilities the run was planned on, then a task's jobs and reminders) cannot be put
    back: the trial would run on what the one before it left behind, or without a tool
    it was planned on. With no trial finished it is a setup refusal and keeps the
    preconditions exit (3); once one has, measurement had begun and the run is invalid
    (4). Either way no row is written."""
    if isinstance(trials_terminal, bool) or not isinstance(trials_terminal, int) \
            or trials_terminal < 0:
        raise ValueError(f"trials_terminal must be a count, got {trials_terminal!r}")
    where = (f"{broken.suite}/{broken.case_id} (trial {broken.trial})"
             if broken.suite else "a task")
    print(f"\n⛔ could not restore the trial's seeded state at {where}.",
          file=sys.stderr)
    print(f"   {broken}", file=sys.stderr)
    if trials_terminal == 0:
        print("   No trial had finished: nothing was measured (exit 3). "
              "Leaderboard NOT written.", file=sys.stderr)
        return 3
    print(f"   {trials_terminal} trial(s) had finished, {done}/{total} task(s) scored: "
          "the measurement is incomplete (exit 4). Leaderboard NOT written.",
          file=sys.stderr)
    return 4


def _abort_pricing_contract(broken, done: int, total: int) -> int:
    """Stop the sweep on a rate-card contract violation. The task outcomes gathered so
    far may be fine, but the exporter that produced this usage map is not — a row whose
    dollar column rests on it cannot be re-checked — so nothing is published."""
    where = (f"{broken.suite}/{broken.case_id} (trial {broken.trial})"
             if broken.suite else "a task")
    print(f"\n⛔ a provider usage map violates the pricing contract at {where}.",
          file=sys.stderr)
    print(f"   Rate card: {broken.error}", file=sys.stderr)
    print(f"   {done}/{total} task(s) scored before it. Leaderboard NOT written — fix the "
          "adapter's token map before any dollar figure from it is trustworthy.",
          file=sys.stderr)
    return 4


def _path_within(path: str, root: str) -> bool:
    try:
        return os.path.commonpath([path, root]) == root
    except ValueError:
        return False


def _capability_home_error(
        fermix_home: str, require_isolated: bool = False) -> str | None:
    resolved = os.path.realpath(os.path.expanduser(fermix_home))
    production = os.path.realpath(os.path.expanduser("~/.fermix"))
    dev = os.path.realpath(os.path.expanduser("~/.fermix-dev"))
    home = os.path.realpath(os.path.expanduser("~"))
    if resolved in {production, home}:
        return f"refusing production/non-daemon FERMIX_HOME: {resolved}"
    if resolved == dev:
        if require_isolated:
            return ("selected capability tasks mutate state and cannot use ~/.fermix-dev; "
                    "set FERMIX_EVAL_HOME to a disposable eval/e2e home")
        return None
    leaf = os.path.basename(resolved).lower()
    if "eval" not in leaf and "e2e" not in leaf:
        return ("safe capability runs use ~/.fermix-dev; isolated runs require a "
                "dedicated path named with 'eval' or 'e2e'")
    return None


def _capability_project_error(
        project: str, require_isolated: bool = False) -> str | None:
    if not isinstance(project, str) or not project.strip():
        return "Opik project must be a non-empty name"
    name = project.strip().lower()
    if name == "fermix-dev":
        if require_isolated:
            return ("isolated capability runs require an eval/e2e Opik project, "
                    "not fermix-dev")
        return None
    if "eval" not in name and "e2e" not in name:
        return f"refusing production or unknown Opik project: {project!r}"
    return None


def _capability_config_requires_isolation(cfg) -> bool:
    configured_home = os.path.realpath(os.path.expanduser(cfg.daemon.fermix_home))
    dev_home = os.path.realpath(os.path.expanduser("~/.fermix-dev"))
    project = cfg.opik.project.strip().lower()
    return configured_home != dev_home or project != "fermix-dev"


def _capability_sandbox_error(
        fermix_home: str, require_isolated: bool = False) -> str | None:
    home = os.path.realpath(os.path.expanduser(fermix_home))
    # The sandbox is the machine's own setting, read from machine.toml only (M97 §4).
    config_path = os.path.join(home, "machine.toml")
    try:
        with open(config_path, "rb") as handle:
            raw = tomllib.load(handle)
    except (OSError, tomllib.TOMLDecodeError) as exc:
        return f"cannot read capability daemon config at {config_path}: {exc}"
    sandbox = raw.get("sandbox", {})
    if not isinstance(sandbox, dict):
        return "capability daemon [sandbox] config must be a table"
    if not require_isolated:
        return None
    if sandbox.get("mode", "standard") != "strict":
        return 'capability daemon must declare [sandbox] mode = "strict"'
    workspace_raw = sandbox.get("workspace_root", os.path.join(home, "workspace"))
    if not isinstance(workspace_raw, str) or not workspace_raw.strip():
        return "capability daemon sandbox.workspace_root must be a non-empty path"
    expanded = os.path.expandvars(os.path.expanduser(workspace_raw))
    if not os.path.isabs(expanded):
        return "capability daemon sandbox.workspace_root must be absolute"
    workspace = os.path.realpath(expanded)
    if workspace == home or not _path_within(workspace, home):
        return f"capability workspace must stay below its dedicated FERMIX_HOME: {workspace}"
    expected_workspace = os.path.realpath(os.path.join(home, "workspace"))
    if workspace != expected_workspace:
        return ("capability daemon sandbox.workspace_root must be the conventional "
                f"checker root {expected_workspace}; got {workspace}")
    git_metadata = os.path.realpath(os.path.join(workspace, ".git"))
    if (not os.path.isdir(workspace) or not os.path.isdir(git_metadata)
            or not _path_within(git_metadata, workspace)):
        return ("capability workspace must contain a disposable repository snapshot "
                f"with its own .git metadata: {workspace}")
    allowed = sandbox.get("allowed_roots", [])
    if not isinstance(allowed, list) or not all(isinstance(item, str) for item in allowed):
        return "capability daemon sandbox.allowed_roots must be a list of paths"
    escaped = [
        os.path.realpath(os.path.expandvars(os.path.expanduser(item)))
        for item in allowed
        if not _path_within(
            os.path.realpath(os.path.expandvars(os.path.expanduser(item))), home)
    ]
    if escaped:
        return f"capability daemon allowed_roots escape its disposable home: {escaped}"
    return None


def _capability_requires_isolated_home(cases) -> bool:
    return any(
        scenario.risk == "isolated_mutation" or case.checker_spec is not None
        for _suite, scenario, case in cases)


def _capability_requires_cost_confirmation(cases) -> bool:
    return any(
        scenario.risk == "expensive" or scenario.confirm_cost
        for _suite, scenario, _case in cases)


def _execution_attestation_error(args, require_isolated: bool) -> str | None:
    if not require_isolated:
        return None
    if not args.confirm_daemon_isolated:
        return ("execution requires --confirm-daemon-isolated: attest that the running daemon "
                "was restarted against this disposable home/project, with strict sandboxing, "
                "no channels/realtime, and headless browser")
    return None


def preconditions(cfg, require_isolated: bool = False) -> list[tuple[str, str]]:
    """Every unmet precondition, in check order, as (its kind of
    aggregate.RUNNER_REFUSALS, why)."""
    problems = [
        ("home_refused", _capability_home_error(cfg.daemon.fermix_home, require_isolated)),
        ("project_refused", _capability_project_error(cfg.opik.project, require_isolated)),
        ("sandbox_refused", _capability_sandbox_error(cfg.daemon.fermix_home,
                                                      require_isolated)),
    ]
    problems = [(kind, problem) for kind, problem in problems if problem]
    if problems:
        return problems
    try:
        OpikClient(cfg.opik.base_url, cfg.opik.project,
                          api_key=cfg.opik.api_key, workspace=cfg.opik.workspace).ping()
    except OpikError as exc:
        problems.append(("opik_unreachable", f"Opik not reachable at {cfg.opik.base_url}: {exc}"))
    ok, detail = driver.daemon_reachable(cfg)
    if not ok:
        problems.append(("daemon_unreachable", (
            f"capability daemon not reachable "
            f"(FERMIX_HOME={cfg.daemon.fermix_home}): {detail}")))
    return problems


def build_args(argv):
    p = argparse.ArgumentParser(description="Fermix capability eval / cross-model ranking")
    p.add_argument("--suite", action="append", help="capability suite name (repeatable)")
    p.add_argument("--tag", action="append", help="only scenarios with this tag (repeatable)")
    p.add_argument("--trials", type=int, default=3, help="trials per task (default 3)")
    p.add_argument("--k", type=int, default=None, help="k for pass^k (default = trials)")
    p.add_argument("--threshold", type=float, default=1.0, help="per-trial pass threshold (default 1.0)")
    p.add_argument("--judge", action="store_true", help="enable LLM judge for rubric-only tasks")
    p.add_argument("--config-id", help="override config label (default: auto-detect served model)")
    p.add_argument("--axis", choices=("tokens", "cost"), default="tokens", help="efficiency axis")
    p.add_argument("--max-tasks", type=int, default=None,
                   help="limit task count (not a dollar/spend cap)")
    p.add_argument("--candidates", action="store_true",
                   help="also load UNVALIDATED hard-tier drafts under suites/capability/candidates/ "
                        "(pair with --suite <name> to validate one in isolation)")
    p.add_argument("--no-opik", action="store_true", help="skip Opik writeback (local scores only)")
    p.add_argument("--private", action="store_true",
                   help="run the private holdout (config private_suites.dir, or --private-data)")
    p.add_argument("--private-data",
                   help="dir of held-out suites OUTSIDE the repo (overrides private_suites.dir)")
    p.add_argument("--results-out",
                   help="also write this run's per-task results here (the arm file "
                        "run_arms.py/run_uplift.py pair on). Written ONLY for a valid "
                        "measurement: an invalid sweep keeps results.invalid.json under "
                        "its report dir, so a comparison can never pick one up by habit")
    p.add_argument("--rank-only", action="store_true", help="re-render the leaderboard, drive nothing")
    p.add_argument("--estimate", action="store_true", help="print the turn-count/cost plan and exit")
    p.add_argument("--check", action="store_true", help="preconditions only")
    p.add_argument(
        "--confirm-daemon-isolated",
        action="store_true",
        help=("for isolated_mutation tasks, attest the reachable daemon was restarted "
              "against the disposable eval home/project with strict sandboxing, no "
              "channels/realtime, and a headless browser"),
    )
    p.add_argument(
        "--confirm-isolated-env", action="store_true",
        help="attest isolated_mutation tasks target the disposable capability home/workspace",
    )
    p.add_argument(
        "--confirm-cost", action="store_true",
        help="acknowledge expensive capability tasks may spawn multiple billed calls",
    )
    p.add_argument("--invocation-id",
                   help="the invocation this run is a component of (set by its wrapper)")
    p.add_argument("--component", help="this run's component in that invocation")
    p.add_argument("--run-id", help="the run id the invocation reserved for it")
    return p.parse_args(argv)


def _argument_error(args) -> str | None:
    """Argument combinations that cannot produce a publishable number. Checked before
    anything is loaded or driven — a `--k 5 --trials 3` run must not discover at
    aggregation time that its reliability column is unmeasurable."""
    if args.trials < 1:
        return f"--trials must be at least 1, got {args.trials}"
    if not 0 < args.threshold <= 1:
        return f"--threshold must be in (0, 1], got {args.threshold}"
    if args.k is not None and not 1 <= args.k <= args.trials:
        return (f"--k {args.k} needs 1 <= k <= --trials ({args.trials}): pass^k over "
                "more trials than were run is not measurable, and a clamped pass^3 "
                "must never be published in a pass^5 column")
    if args.results_out:
        parent = os.path.dirname(os.path.abspath(args.results_out)) or "."
        if not os.path.isdir(parent):
            # Checked before any spend: discovering an unwritable destination after
            # a metered sweep loses the arm the sweep was run to produce.
            return f"--results-out directory does not exist: {parent}"
    return _place_error(args)


def _place_error(args) -> str | None:
    """The place a wrapper hands a run, checked as bounded path segments before any
    of them names a directory: all three or none, and only for a run that measures."""
    given = [args.invocation_id, args.component, args.run_id]
    if not any(value is not None for value in given):
        return None
    if None in given:
        return "--invocation-id, --component and --run-id go together"
    if args.estimate or args.check or args.rank_only:
        return ("--invocation-id names a measured run's place; the planning commands "
                "(--estimate, --check, --rank-only) read only and belong to no invocation")
    if not is_new_run_id(args.invocation_id):
        return ("--invocation-id is not an invocation id (<UTC second>Z<8 hex>): "
                f"{args.invocation_id!r}")
    if not is_new_run_id(args.run_id):
        return f"--run-id is not a reserved run id (<UTC second>Z<8 hex>): {args.run_id!r}"
    if not run_record.is_name(args.component):
        return f"--component is not a component name (a short lowercase name): {args.component!r}"
    return None


@dataclass(frozen=True)
class _Place:
    """A run's place in its invocation: which one, as which component, under which
    reserved run id. The run writes that directory and no other."""
    invocation_id: str
    component: str
    run_id: str


def main(argv=None) -> int:
    args = build_args(argv)
    argument_problem = _argument_error(args)
    if argument_problem:
        print(argument_problem, file=sys.stderr)
        return 2
    cfg = cfgmod.load(SKILL_DIR)
    lb_path = leaderboard.store_path(cfg.report_dir)

    if args.rank_only:
        store = leaderboard.load_store(lb_path)
        print(leaderboard.render_md(store, axis=args.axis))
        return 0 if _render_html(cfg, lb_path) else 3
    if args.check:
        return _check(cfg, args)
    if args.estimate:
        return _measure(cfg, args, lb_path, None)
    try:
        return _placed(cfg, args, lb_path, sys.argv[1:] if argv is None else argv)
    except run_record.RunRecordError as exc:
        print(f"\n⛔ the invocation's record could not be written: {exc}", file=sys.stderr)
        print("   Nothing more was driven or scored; the invocation reads as unfinished.",
              file=sys.stderr)
        return 1


def _placed(cfg, args, lb_path, argv: list[str]) -> int:
    """A measured run in its invocation. Handed a place, the run takes it only as
    reserved and started, and its wrapper records the end. A direct run owns an
    invocation of its own: reserved before anything is loaded, closed with the run's
    exit, or left unfinished when its own record could not be written (exit 1)."""
    capability_dir = run_record.capability_dir(cfg.report_dir)
    if args.invocation_id is not None:
        problem = run_record.placement_problem(capability_dir, args.invocation_id,
                                               args.component, args.run_id)
        if problem:
            print(f"refused: {problem}", file=sys.stderr)
            return 2
        return _measure(cfg, args, lb_path, _Place(args.invocation_id, args.component,
                                                   args.run_id))
    component = "private" if args.private else "public"
    invocation_id = run_record.reserve_invocation(
        capability_dir, purpose="direct", command=shlex.join(["run_capability.py", *argv]),
        components=[(component, True)], opted_out=[], clock=now_utc)
    run_id = run_record.start_component(capability_dir, invocation_id, component,
                                        clock=now_utc)
    code = _measure(cfg, args, lb_path, _Place(invocation_id, component, run_id))
    if code == 1:
        return 1
    _entry, said = run_record.end_component(capability_dir, invocation_id, component, code,
                                            clock=now_utc)
    if said:
        print(f"invocation {invocation_id}: {said}", file=sys.stderr)
    return run_record.close_invocation(capability_dir, invocation_id, stopped_at=None,
                                       status=code, down_exit=None, clock=now_utc)


def _measure(cfg, args, lb_path, place: _Place | None) -> int:
    """Select, gate and sweep, as one component's run at `place`. With --estimate the
    plan is printed before any place is needed (None). Each refusal before the run opens
    is said on stderr where it is found and handed over by its kind (`_refused`)."""
    want_judge = args.judge or cfg.judge.enabled
    loaded, tasks_root, problem = _load_selection(args, cfg)
    if problem:
        print(problem[1], file=sys.stderr)
        return _refused(cfg, place, problem[0])
    cases, skipped = capability_cases(loaded, args.suite, args.tag, args.max_tasks, want_judge)
    if skipped:
        print(f"note: skipped {skipped} rubric-only task(s) — run with --judge to score them")
    if not cases:
        print("no capability tasks selected (need a `score:` block, or --judge for rubric tasks)",
              file=sys.stderr)
        return _refused(cfg, place, "nothing_selected")

    refusal = _planning_gate(cfg, cases, want_judge)
    if refusal is not None:
        return _refused(cfg, place, refusal)
    # Decided once, on the selection as asked for and before any task is held out below:
    # a run the gate puts on the disposable home restores before every trial even when
    # the tasks that put it there are held out.
    trial_start = _trial_start(cases)
    if args.estimate:
        return _print_plan(cases, args.trials, trial_start)
    refusal = _execution_gate(cfg, args, cases, trial_start)
    if refusal is not None:
        return _refused(cfg, place, refusal)
    refusal, snapshot_id = _restore_to_plan(cfg, trial_start)
    if refusal is not None:
        return _refused(cfg, place, refusal)
    # A run that restores is planned on what the restored daemon advertises once it holds
    # still: each trial's restore waits until the restarted daemon advertises all of it.
    cases, not_evaluated, advertised, refusal = _hold_out_unmet_preconditions(
        cfg, cases, trial_start)
    if refusal is not None:
        return _refused(cfg, place, refusal)
    planned_tools = frozenset(advertised) if trial_start == SEEDED_SNAPSHOT else None
    cases, unseeded = _hold_out_unseeded_cues(cfg, cases)
    cases, no_inbox = _hold_out_unseeded_inbox(cfg, cases)
    not_evaluated = [*_held_out("tool_not_advertised", not_evaluated),
                     *_held_out("cues_unseeded", unseeded),
                     *_held_out("inbox_unseeded", no_inbox)]
    if not cases:
        print("no capability task is measurable on this daemon: every selected task "
              "needs a seed this eval home was not seeded with (--cues, --owner-inbox-cli)",
              file=sys.stderr)
        # The first seed hold-out, in the order they ran, that held a task out.
        return _refused(cfg, place, "cues_unseeded" if unseeded else "inbox_unseeded")
    refusal = _admission_gate(cfg, cases, trial_start)
    if refusal is not None:
        return _refused(cfg, place, refusal)
    return _sweep(cfg, args, lb_path, cases, want_judge, not_evaluated, tasks_root,
                  place=place, trial_start=trial_start, planned_tools=planned_tools,
                  snapshot_id=snapshot_id)


def _refused(cfg, place: _Place | None, kind: str) -> int:
    """A refusal before the run opens, on the code its kind ends on
    (aggregate.RUNNER_REFUSALS): handed over at the run's place, the one way its
    invocation learns why (run_record.hand_over_refusal), its words already said on
    stderr. --estimate has no place and records nothing. Raises RunRecordError when the
    hand-over cannot reach storage."""
    code = aggregate.RUNNER_REFUSALS[kind][0]
    if place is not None:
        run_record.hand_over_refusal(run_record.capability_dir(cfg.report_dir),
                                     place.invocation_id, place.component, place.run_id,
                                     kind)
    return code


def _held_out(cause: str, unmet: list[tuple[str, str, str]]) -> list[tuple[str, str, str, str]]:
    """The tasks held out NOT EVALUATED for one cause (aggregate.NOT_EVALUATED_CAUSES), as
    (suite, case, cause, reason)."""
    if cause not in aggregate.NOT_EVALUATED_CAUSES:
        raise ValueError(f"a task is held out for one of {sorted(aggregate.NOT_EVALUATED_CAUSES)}, "
                         f"got {cause!r}")
    return [(suite, case_id, cause, reason) for suite, case_id, reason in unmet]


def _check(cfg, args) -> int:
    require_isolated = _capability_config_requires_isolation(cfg)
    problems = [problem for _kind, problem in preconditions(
        cfg, require_isolated=require_isolated)]
    judge_problem = _independent_judge_error(cfg, args.judge or cfg.judge.enabled)
    if judge_problem:
        problems.append(f"judge: {judge_problem}")
    if problems:
        print("preconditions:\n  - " + "\n  - ".join(problems))
        return 3
    environment = "isolated" if require_isolated else "development"
    print(f"preconditions: {environment} daemon config and reachability OK")
    return 0


def _planning_gate(cfg, cases, want_judge) -> str | None:
    """Refusals that apply even to `--estimate`: a selection this runner must never
    execute (2), and a judge it could not use, a precondition as `--check` finds it (3).
    Printing a plan for either invites a run that cannot happen. The refusal's kind
    (aggregate.RUNNER_REFUSALS), or None."""
    policy_error = _selection_policy_error(cases)
    if policy_error:
        print(f"capability risk policy refused selection: {policy_error[1]}", file=sys.stderr)
        return policy_error[0]
    two_oracles = _fixture_scoring_error(cases)
    if two_oracles:
        print(f"capability runner refused selection: {two_oracles}", file=sys.stderr)
        return "two_oracles"
    judge_error = _independent_judge_error(cfg, want_judge)
    if judge_error:
        print(f"judge precondition failed: {judge_error}", file=sys.stderr)
        return "judge_unavailable"
    return None


def _execution_gate(cfg, args, cases, trial_start: str) -> str | None:
    """Refusals about the ENVIRONMENT and the operator's attestations. Planning
    spends nothing and mutates nothing, so these gate the run, not the estimate. The
    refusal's kind (aggregate.RUNNER_REFUSALS; the first unmet precondition in check
    order when several are, each said on stderr), or None."""
    _check_trial_start(trial_start)
    confirmation_error = _confirmation_error(cases, args)
    if confirmation_error:
        print(f"capability risk policy refused selection: {confirmation_error}",
              file=sys.stderr)
        return "attestation_missing"
    require_isolated = _capability_requires_isolated_home(cases)
    problems = preconditions(cfg, require_isolated=require_isolated)
    # Checked before any spend, for every run that restores: a reset the keeper would
    # refuse stops the sweep at its first restore, and a trial that started anyway would
    # run on what the last sweep left.
    restores = trial_start == SEEDED_SNAPSHOT
    reset_problem = reset_precondition_error(cfg) if restores and not problems else None
    if reset_problem:
        problems.append(("reset_refused", reset_problem))
    if problems:
        print("preconditions:\n  - " + "\n  - ".join(why for _kind, why in problems),
              file=sys.stderr)
        return problems[0][0]
    attestation_error = _execution_attestation_error(args, require_isolated)
    if attestation_error:
        print(attestation_error, file=sys.stderr)
        return "attestation_missing"
    if require_isolated:
        print("  [operator-attested] disposable daemon isolation and launch flags")
    else:
        print(f"  [dev] using local development daemon at {cfg.daemon.fermix_home}")
    return None


def _load_selection(args, cfg) -> tuple[list, str, tuple[str, str] | None]:
    """Load the suites this run scores. Returns (suites, tasks_root, problem): the
    tasks root is where checker seeds and fixture pages resolve, the harness root for
    the public set and the holdout itself for a --private run; the problem is (its kind
    of aggregate.RUNNER_REFUSALS, why), or None."""
    root, problem = _selection_root(args, cfg)
    if problem:
        return [], SKILL_DIR, problem
    tasks_root = root if args.private else SKILL_DIR
    try:
        return load_all(root, include_candidates=args.candidates), tasks_root, None
    except SuiteError as exc:
        return [], tasks_root, ("suites_invalid", "capability suites invalid:\n  - "
                                + "\n  - ".join(exc.problems))


def _selection_root(args, cfg) -> tuple[str, tuple[str, str] | None]:
    """The public capability set, or ONLY an operator-supplied held-out split.

    --private never merges into the public set and scores under a distinct ':private'
    row. Its suites must live OUTSIDE the repo — shipping gold answers in the skill
    would defeat the contamination check."""
    if not args.private:
        return CAP_DIR, None
    configured = cfg.private_suites.dir if cfg.private_suites else None
    holdout_dir = args.private_data or configured
    if not holdout_dir:
        return "", ("private_dir_unset", (
            "--private needs a held-out dir OUTSIDE the repo so its answers aren't "
            "readable by anyone iterating the eval: set `private_suites.dir` in "
            "config.yaml or pass --private-data <dir>. See README, \"Private suites\"."))
    if not os.path.isdir(holdout_dir):
        return "", ("private_dir_missing", f"--private: held-out dir not found: {holdout_dir}")
    return holdout_dir, None


def _print_plan(cases, trials: int, trial_start: str) -> int:
    per_trial = _planned_turns(cases)
    turns = per_trial * trials
    print(f"plan: {len(cases)} task(s) × {trials} trial(s) = {turns} real turns "
          f"({per_trial} declared turn(s) per trial, cross-session store turns included) "
          f"(≈ ${turns * 0.05:.1f}–${turns * 0.6:.0f}, "
          f"≈ {turns * 5 // 60 + 1}–{turns * 45 // 60 + 1} min at dev-daemon rates). "
          "Drop --estimate to run.")
    resets = _planned_resets(cases, trials, trial_start)
    if trial_start == SEEDED_SNAPSHOT:
        print(f"  trial start: {trial_start} · home resets: {resets}, one before the run "
              "reads the capabilities it is planned on, one before every trial of every "
              "task, the first included, and one after the last (capability-daemon.sh "
              "reset: one daemon restart each and the wait until it advertises its tools "
              "again, their time "
              f"not in the time range above, nor the {PLANNED_TOOLS_SETTLE_S}s or more the "
              "registry must hold still once; the home must be one "
              "`capability-daemon.sh up` started)")
    else:
        print(f"  trial start: {trial_start} · home resets: {resets} (every trial runs on "
              "what the home holds, after the trials before it; no keeper is asked)")
    return 0


@dataclass
class _Run:
    """One sweep's identity and results, assembled once and passed as a unit."""
    run_id: str
    revision: dict
    tasks_hash: str
    cases: list
    trials: int
    k: int
    want_judge: bool
    # The run's own record (run.json + trials.jsonl), its plan sealed before any spend.
    record: run_record.RunWriter
    # Where checker seeds and fixture pages resolve (the holdout for --private), so the
    # tasks hash can be read again as the run finalizes.
    tasks_root: str | None
    # How every trial starts (`_trial_start`), decided on the selection before any task
    # was held out, sealed in the plan and part of the tasks hash.
    trial_start: str
    # What the daemon advertised before the first trial of a run that restores, which
    # each restore waits for again; None in a shared-home run.
    planned_tools: frozenset[str] | None = None
    # The id of the snapshot the planning restore of a run that restores put back, sealed
    # in the plan and checked after each restore; None in a shared-home run.
    snapshot_id: str | None = None
    outcomes: list = field(default_factory=list)
    all_models: list = field(default_factory=list)
    task_stats: list = field(default_factory=list)
    # Selected tasks this daemon could not be measured on, as (suite, case, reason).
    # They were never driven, so they are absent from `cases` and from every number
    # above; they are carried here because an exclusion nobody can see is a smaller
    # suite pretending to be the same one.
    not_evaluated: list = field(default_factory=list)


def _sweep(cfg, args, lb_path, cases, want_judge, not_evaluated=(),
           tasks_root: str | None = None, *, place: _Place, trial_start: str,
           planned_tools: frozenset[str] | None = None,
           snapshot_id: str | None = None) -> int:
    """Drive every selected task, then report. Driving CONTINUES after an invalid
    trial — the remaining tasks are the diagnosis — but an invalid trial anywhere
    still costs the run its leaderboard row (see _report).

    The run keeps its own record from before its first model call to its end
    (evallib/run_record.py). A record that cannot reach storage stops the sweep
    (exit 1): nothing after it is driven, inferred or scored."""
    _check_planned_tools(trial_start, planned_tools)
    _check_snapshot_id(trial_start, snapshot_id)
    try:
        run = _open_run(cfg, args, cases, want_judge, not_evaluated, tasks_root, place,
                        trial_start, planned_tools, snapshot_id)
        return _recorded_sweep(cfg, args, lb_path, run, tasks_root)
    except run_record.RunRecordError as exc:
        print(f"\n⛔ the run's own record could not be written: {exc}", file=sys.stderr)
        print("   The sweep stopped there. Nothing after the last durable record was "
              "driven or scored; the run reads as unfinished. Free or fix the reports "
              "volume, then re-run.", file=sys.stderr)
        return 1


def _open_run(cfg, args, cases, want_judge, not_evaluated, tasks_root,
              place: _Place, trial_start: str, planned_tools: frozenset[str] | None,
              snapshot_id: str | None) -> _Run:
    """The run's identity and plan, sealed in its run.json before any spend, under the
    run id its invocation reserved for it."""
    # Both resolved BEFORE any spend: a run whose tree or task set cannot be
    # identified is not reproducible, and finding that out afterwards wastes the
    # sweep. tasks_hash reads the checker scripts and the fixture trees, and raises on
    # an unreadable one.
    revision = _repo_revision()
    digest = tasks_hash(cases, cfg, tasks_root, trial_start)
    run_id = place.run_id
    plan = _plan(cfg, args, cases, want_judge, not_evaluated, revision, digest, trial_start,
                 planned_tools, snapshot_id)
    record = run_record.create(run_record.capability_dir(cfg.report_dir), run_id, plan,
                               clock=now_utc, invocation_id=place.invocation_id,
                               component=place.component)
    return _Run(run_id=run_id, revision=revision, tasks_hash=digest, cases=cases,
                trials=args.trials, k=args.k or args.trials, want_judge=want_judge,
                record=record, tasks_root=tasks_root, trial_start=trial_start,
                planned_tools=planned_tools, snapshot_id=snapshot_id,
                not_evaluated=list(not_evaluated))


def _plan(cfg, args, cases, want_judge, not_evaluated, revision, digest,
          trial_start: str, planned_tools: frozenset[str] | None,
          snapshot_id: str | None) -> dict:
    """What the run sets out to measure: every selected task, the runnable ones, the
    named exclusions, how every trial starts and the home resets that takes, what a run
    that restores was planned on (`_planned_tools_seal`: a short set reads as a smaller
    count) and the snapshot each of its restores must put back (`snapshot_id`, None in a
    shared-home run), the trial and turn counts, the judge and the digests. A sweep that stops
    early is read against it. A plan written before `trial_start`, a `restores_home` flag
    on each task in its place, still reads: run_record checks only a plan's task ids,
    trial count and each held-out task's cause."""
    held_out = [{"task_id": f"{suite}/{case_id}", "cause": cause,
                 "component": aggregate.NOT_EVALUATED_CAUSES[cause], "reason": reason}
                for suite, case_id, cause, reason in not_evaluated]
    runnable = [{"task_id": f"{s.name}/{case.id}"} for s, _scn, case in cases]
    return {"runner": "capability", "selection": _selection_label(args),
            "private": args.private,
            "selected": sorted(t["task_id"] for t in [*runnable, *held_out]),
            "tasks": runnable, "not_evaluated": held_out,
            "trials": args.trials, "k": args.k or args.trials, "threshold": args.threshold,
            "expected_trials": len(runnable) * args.trials,
            "expected_turns": _planned_turns(cases) * args.trials,
            "trial_start": trial_start,
            "expected_resets": _planned_resets(cases, args.trials, trial_start),
            "planned_tools": _planned_tools_seal(planned_tools),
            "snapshot_id": snapshot_id,
            "judge": {"enabled": want_judge,
                      "backend": cfg.judge.backend if want_judge else None,
                      "model": cfg.judge.model if want_judge else None},
            "tasks_hash": digest, "hash_version": HASH_VERSION, "repo": revision}


def _recorded_sweep(cfg, args, lb_path, run: _Run, tasks_root: str | None) -> int:
    """The sweep under its record. Anything that unwinds it before the run reached a
    terminal state (an exception, an interrupt) leaves it `interrupted`, with every
    trial that finished, and goes on unwinding."""
    with run.record:
        try:
            return _drive_and_report(cfg, args, lb_path, run, tasks_root)
        except run_record.RunRecordError:
            raise
        except BaseException as exc:
            _record_unwound(run, exc)
            raise


def _record_unwound(run: _Run, exc: BaseException) -> None:
    if run.record.terminal:
        return
    # An exception's words can be anything it was raised with, a reply included: they
    # unwind to stderr with it, and the record names only its type.
    interrupted = isinstance(exc, KeyboardInterrupt)
    reason = run_record.run_reason(
        "keyboard_interrupt" if interrupted else "exception",
        "the sweep was interrupted" if interrupted else f"the sweep raised {type(exc).__name__}")
    try:
        run.record.interrupt(reason, None)
    except run_record.RunRecordError as failed:
        # The original failure keeps unwinding; this one is told beside it.
        print(f"⛔ the run could not be recorded as interrupted: {failed}", file=sys.stderr)


def _drive_and_report(cfg, args, lb_path, run: _Run, tasks_root: str | None) -> int:
    opik = OpikClient(cfg.opik.base_url, cfg.opik.project,
                      api_key=cfg.opik.api_key, workspace=cfg.opik.workspace)
    print(f"capability eval · {len(run.cases)} task(s) × {run.trials} trial(s) · "
          f"judge={'on' if run.want_judge else 'off'} · axis={args.axis} · "
          f"trial start={run.trial_start} "
          f"({_planned_resets(run.cases, run.trials, run.trial_start)} home reset(s))"
          + (f" · planned on {len(run.planned_tools)} capabilities"
             if run.planned_tools is not None else ""))
    try:
        fixtures = _start_fixture_server(run.cases, cfg.daemon.fermix_home,
                                         _pages_dir(tasks_root))
    except ServerError as exc:
        # A precondition, not a measurement: without the pages every trial would
        # score 0 on a connection refused, which reads as the model failing.
        print(f"fixture server could not start: {exc}", file=sys.stderr)
        run.record.refuse(run_record.run_reason("fixture_server", str(exc)), 3)
        return 3
    try:
        run.record.start()
        stopped = _drive(cfg, opik, args, run, fixtures, tasks_root)
    finally:
        if fixtures is not None:
            fixtures.stop()
    return stopped if stopped is not None else _report(cfg, args, lb_path, run)


def _drive(cfg, opik, args, run: _Run, fixtures, tasks_root: str | None) -> int | None:
    """Every task in turn, then the closing reset of a run that restores; None once all
    finished, else the exit of the abort that stopped the sweep, the run recorded
    `interrupted` with its reason. However the sweep ends, the trial directories no reset
    made safe to delete are named on stderr."""
    total = len(run.cases)
    leftovers = _Leftovers(restores=run.trial_start == SEEDED_SNAPSHOT)
    try:
        for s, scn, case in run.cases:
            out = run_task(cfg, opik, s, scn, case, run.trials, run.k, args.threshold,
                           run.run_id, run.want_judge, fixtures, tasks_root,
                           record=run.record, trial_start=run.trial_start,
                           planned_tools=run.planned_tools, snapshot_id=run.snapshot_id,
                           leftovers=leftovers)
            run.outcomes.append((s.name, case.id, out))
            run.all_models += out.models
            run.task_stats.append(out.stats)
            print(f"  {s.name}/{case.id:24} success={out.stats.mean_success:.2f} "
                  f"pass^{out.stats.k}={out.stats.pass_hat_k:.2f} "
                  f"tok={int(out.stats.mean_tokens)}"
                  f"{' ⚠️safety' if out.stats.safety_violations else ''}"
                  f"{_invalid_counts(out.trials)}{_launch_counts(out.trials)}")
        if leftovers.restores:
            _closing_reset(cfg, run.snapshot_id, leftovers)
    except driver.UsageLimitHit as hit:
        return _interrupted(run, "usage_limit", _usage_limit_detail(hit),
                            _abort_usage_limit(hit, len(run.outcomes), total))
    except driver.AuthInvalidated as hit:
        return _interrupted(run, "auth_invalidated", "provider auth permanently refused",
                            _abort_auth_invalidated(hit, len(run.outcomes), total))
    except JudgeUnavailable as unavailable:
        # The judge's error can quote its provider's reply: said on stderr, never recorded.
        return _interrupted(run, "judge_unavailable", "a required judge result was unavailable",
                            _abort_judge_unavailable(unavailable, len(run.outcomes), total))
    except PricingContractError as broken:
        return _interrupted(run, "pricing_contract", str(broken.error),
                            _abort_pricing_contract(broken, len(run.outcomes), total))
    except StateSeedError as broken:
        return _interrupted(run, broken.kind, broken.error,
                            _abort_state_seed(broken, len(run.outcomes), total,
                                              run.record.trials_terminal))
    finally:
        leftovers.name_what_is_left()
    return None


def _invalid_counts(trials) -> str:
    """` ⛔3 invalid (2 trace_missing, 1 checker_failed)`: the trials that measured
    nothing, by reason in aggregate.INVALID_REASONS order; empty when none did."""
    counts = Counter(trial.invalid["reason"] for trial in trials if not trial.valid)
    if not counts:
        return ""
    reasons = ", ".join(f"{counts[reason]} {reason}" for reason in aggregate.INVALID_REASONS
                        if counts[reason])
    return f" ⛔{sum(counts.values())} invalid ({reasons})"


def _launch_counts(trials) -> str:
    """` · launches: 3 launched, 2 not_attempted` for a delegated task, by outcome in
    aggregate.LAUNCH_OUTCOMES order; empty for a task that delegates nothing."""
    counts = Counter(trial.launch["outcome"] for trial in trials
                     if trial.launch is not None)
    if not counts:
        return ""
    return " · launches: " + ", ".join(f"{counts[outcome]} {outcome}"
                                       for outcome in aggregate.LAUNCH_OUTCOMES
                                       if counts[outcome])


def _usage_limit_detail(hit) -> str:
    """The limit in the record's words: retries and wait. Never the reply itself, which
    is model output; no reset time, which no Fermix limit reply names."""
    return f"still limited after {hit.retries} retry(ies) across {hit.waited_min} min"


def _interrupted(run: _Run, kind: str, detail: str, code: int) -> int:
    """Record an abort: the run ends `interrupted` at the trial it stopped on, every
    finished trial kept in its journal, no arm and no row."""
    run.record.interrupt(run_record.run_reason(kind, detail), code)
    print(f"   Run record: {run.record.run_dir} — interrupted ({kind}); "
          f"{run.record.trials_terminal} finished trial(s) kept in "
          f"{run_record.JOURNAL}.", file=sys.stderr)
    return code


def _pages_dir(tasks_root: str | None) -> str:
    """The fixture pages a run serves: the harness's own, or the holdout's
    `fixtures/pages` for a --private run, whose pages carry its answers."""
    if tasks_root is None or tasks_root == SKILL_DIR:
        return FIXTURE_PAGES_DIR
    return os.path.join(tasks_root, "fixtures", "pages")


def _start_fixture_server(cases, home: str,
                          pages_dir: str | None = None) -> FixtureServer | None:
    """Start the fixture server if and only if a selected task addresses it, and
    before any spend: a sweep whose pages cannot be served must fail on the
    server, not trial by trial on a connection refused that scores as the model
    failing to open a page. It binds the port `home`'s fixture manifest names
    (the origin its daemon's web_fetch reads), or an ephemeral one for a home
    with none (fixture_server.home_port)."""
    if not any(case_uses_fixture(case) for _s, _scn, case in cases):
        return None
    wanted = home_port(home)
    pages_dir = pages_dir or FIXTURE_PAGES_DIR
    helper = None if pages_dir == FIXTURE_PAGES_DIR else FIXTURE_HELPER
    fixtures = FixtureServer(pages_dir, helper=helper)
    port = fixtures.start(wanted)
    reach = ("the home's fixture port: web_fetch and browser" if wanted
             else "ephemeral: browser only")
    print(f"  fixture server: 127.0.0.1:{port} ({reach}; "
          f"{len(fixtures.documents)} document(s), one token per trial)")
    return fixtures


def _report(cfg, args, lb_path, run: _Run) -> int:
    """Validity, then outcome, then the release decision — in that order, because a
    completed run is not a valid one and a valid one is not a passing gate. A trial
    whose evidence never arrived, or a task set that changed while the run ran or cannot
    be read again, makes the run INVALID (exit 4, evidence kept) before the route guard
    asks whether a model served it (no route: INVALID too, exit 4).

    The run's record is finalized before anything leaves the run directory: the
    arm and the terminal run.json, read back and verified, then `--results-out`, the
    leaderboard store and Opik."""
    config_id = _config_id(args, run)
    routes = sorted(set(run.all_models))
    out_dir = run.record.run_dir
    identity = _identity_at_end(cfg, run)       # the one reading: judged and recorded
    record_problems = _record_problems(run, routes)
    task_set = _task_set_problems(run, identity)
    problems = (_validity_problems(run.outcomes, set(routes)) + record_problems
                + [sentence for _cause, sentence in task_set])
    if problems:
        # In closed words beside the trials' own, which the record reads from its journal.
        causes = [run_record.run_cause(cause) for cause, found in (
            ("routes_mixed", _route_problems(set(routes))),
            ("journal_disagrees", record_problems), *task_set) if found]
        return _report_invalid(cfg, args, lb_path, run, config_id, routes, problems, causes,
                               identity)
    route_error = _no_route_error(run.all_models, args.config_id, run.cases)
    if route_error:
        print(route_error, file=sys.stderr)
        _finalize(run, run_record.INVALID, meta=_meta(cfg, args, run, routes), score=None,
                  problems=[route_error], verdict={"exit": 4, "release_gate": None},
                  identity=identity, reason=run_record.run_reason("no_route", route_error))
        return 4
    score = aggregate.aggregate_config(config_id, run.task_stats,
                                       not_evaluated=_not_evaluated_names(run))
    for line in _cost_warning(score):
        print(line, file=sys.stderr)
    meta = _meta(cfg, args, run, routes)
    # A soft-only selection has no release verdict at all (SOFT_AXIS_GATE), so the
    # gate is not evaluated for it rather than evaluated and set aside.
    gate = None if _soft_axis_suffix(run.cases) else release_gate.evaluate(score)
    meta["release_gate"] = _gate_record(gate)
    # Per-task results = the Fermix arm of an uplift pairing (run_uplift.py reads this
    # against a baseline arm; run_arms.py against the control configuration's).
    view = _finalize(run, run_record.FINISHED, meta=meta, score=score, problems=[],
                     verdict={"exit": _gate_code(gate), "release_gate": meta["release_gate"]},
                     identity=identity, arm_name=run_record.ARM,
                     arm=arm_payload("fermix", config_id, run.k, args.threshold,
                                     run.outcomes, valid=True))
    if args.results_out:
        run_record.export_arm(view, args.results_out)
    md = _publish(cfg, args, lb_path, config_id, score, meta, run)
    with open(os.path.join(out_dir, "leaderboard.md"), "w", encoding="utf-8") as fh:
        fh.write(md)
    _write_report(out_dir, run.run_id, config_id, meta, score, gate, [])
    print(f"\nscored config: {config_id}  (composite over {score.n_tasks} tasks)")
    print(md)
    print(f"leaderboard: {lb_path}")
    _render_html(cfg, lb_path)
    return _gate_exit(gate)


def _report_invalid(cfg, args, lb_path, run: _Run, config_id: str, routes: list,
                    problems: list[str], causes: list[dict], identity: dict) -> int:
    """An INVALID run: per-task results are kept for DIAGNOSIS, under a name
    run_uplift.py cannot be pointed at by habit (written as results.json they were
    byte-identical in shape to a valid arm, so an invalid sweep paired cleanly and
    published an uplift claim built on harness failures), and no leaderboard row."""
    out_dir = run.record.run_dir
    meta = _meta(cfg, args, run, routes)
    _finalize(run, run_record.INVALID, meta=meta, score=None, problems=problems,
              verdict={"exit": 4, "release_gate": None}, identity=identity,
              reason=run_record.run_reason("invalid_measurement", "; ".join(problems),
                                           causes=causes),
              arm_name=run_record.INVALID_ARM,
              arm=arm_payload("fermix", config_id, run.k, args.threshold, run.outcomes,
                              valid=False))
    _write_report(out_dir, run.run_id, config_id, meta, None, None, problems)
    print("\n⛔ measurement INVALID — leaderboard NOT written:", file=sys.stderr)
    print("   - " + "\n   - ".join(problems), file=sys.stderr)
    print(f"   Results (results.invalid.json) and report kept for diagnosis: "
          f"{out_dir}", file=sys.stderr)
    _render_html(cfg, lb_path)
    return 4


def _gate_record(gate) -> dict:
    """The release decision as the row and run.json carry it. `passed` is None when
    there is no verdict, so nothing reading the row can mistake it for a pass."""
    if gate is None:
        return {"passed": None, "not_applicable": SOFT_AXIS_GATE}
    return {"passed": gate.passed, "reasons": gate.reasons}


def _gate_code(gate) -> int:
    """The exit a release decision maps to: 0 for a green gate or no verdict, 5 red."""
    return 0 if gate is None or gate.passed else 5


def _gate_exit(gate) -> int:
    """Exit 0 for a green gate or no verdict, 5 for a red one, each named on its own line."""
    if gate is None:
        print(f"release gate: {SOFT_AXIS_GATE}")
        return _gate_code(gate)
    if gate.passed:
        print("release gate: PASS")
        return _gate_code(gate)
    print("release gate: RED — " + "; ".join(gate.reasons), file=sys.stderr)
    print("   Exit 5 means the measurement is VALID and recorded; the gate is a separate "
          "release decision. Read the reason above before treating it as a candidate "
          "regression.", file=sys.stderr)
    return _gate_code(gate)


def _record_problems(run: _Run, routes: list) -> list[str]:
    """Where the run's own journal disagrees with the trials about to be scored: one
    terminal record per planned trial, each the very trial aggregated here, and the
    routes that served them. The aggregates rebuild from the same typed records."""
    expected = {(f"{suite}/{case_id}", i): run_record.trial_fields(trial)
                for suite, case_id, out in run.outcomes for i, trial in enumerate(out.trials)}
    return run_record.reconcile(run_record.read(run.record.run_dir), expected, routes)


def _finalize(run: _Run, state: str, *, meta: dict, score, problems: list[str],
              verdict: dict, identity: dict, reason: dict | None = None,
              arm_name: str | None = None, arm: dict | None = None) -> run_record.RunView:
    """End the run locally: its arm, then its terminal run.json with the identity it
    read again (_identity_at_end), read back. Only a pair that verifies may reach
    `--results-out`, the leaderboard store or Opik."""
    run.record.finish(state, meta=meta, score=None if score is None else asdict(score),
                      problems=problems, verdict=verdict, identity=identity,
                      reason=reason, arm_name=arm_name, arm=arm)
    view = run_record.read(run.record.run_dir)
    if not view.verified:
        raise run_record.RunRecordError(
            f"run {run.run_id} does not verify after it was finalized: {view.problems}")
    return view


def _identity_at_end(cfg, run: _Run) -> dict:
    """The run's identity read again, once, as it finalizes, beside what its plan
    sealed: the repo revision and the tasks hash, which covers a --private holdout's
    content, each read on its own, a read that raises recorded as its error. This one
    reading is both the run's `identity_at_end` and what its validity is judged on: a
    task set that changed or could not be read again makes the run invalid
    (_task_set_problems), while a changed or unreadable revision is only recorded, with
    one stderr line, and changes no state or exit code."""
    revision, repo_failed = _read_again(_repo_revision)
    digest, tasks_failed = _read_again(
        lambda: tasks_hash(run.cases, cfg, run.tasks_root, run.trial_start))
    repo_error = None if repo_failed is None else f"{type(repo_failed).__name__}: {repo_failed}"
    if tasks_failed is not None:
        # A task file's error can quote the line it failed on, a rubric or a gold answer:
        # said here, and recorded by its type only.
        print(f"! the task set could not be read again at finalization: "
              f"{type(tasks_failed).__name__}: {tasks_failed}", file=sys.stderr)
    tasks_error = None if tasks_failed is None else type(tasks_failed).__name__
    differs = [] if revision is None else [
        f"repo.{key}" for key in sorted(set(revision) | set(run.revision))
        if revision.get(key) != run.revision.get(key)]
    if repo_error or differs:
        told = (f"could not be re-read at finalization: {repo_error}" if repo_error
                else f"changed while it ran: {', '.join(differs)}")
        print(f"! the run's repo revision {told} (recorded in run.json's identity_at_end; "
              "no state or exit code changes)", file=sys.stderr)
    differs += ["tasks_hash"] if digest is not None and digest != run.tasks_hash else []
    errors = [f"{part}: {error}" for part, error in (("repo", repo_error),
                                                     ("tasks_hash", tasks_error)) if error]
    return {"repo": revision, "tasks_hash": digest, "differs": differs,
            "error": "; ".join(errors) or None}


def _read_again(read) -> tuple:
    """(what `read` returned, None), or (None, the exception) when it raised."""
    try:
        return read(), None
    except Exception as exc:     # any failure: recorded, and its caller decides
        return None, exc


def _task_set_problems(run: _Run, identity: dict) -> list[tuple[str, str]]:
    """The task set as the run's one reading at finalization found it: one that differs
    from what its plan sealed, or that could not be read again, cannot show that the
    run measured the tasks it planned. Each as its cause and its sentence."""
    again = identity["tasks_hash"]
    if again is None:
        return [("task_set_unreadable",
                 f"the task set could not be read again as the run finalized "
                 f"({identity['error']}), so it cannot show it measured the task set its "
                 f"plan sealed ({run.tasks_hash})")]
    if again != run.tasks_hash:
        return [("task_set_changed",
                 f"the task set changed while the run ran: its tasks hash read again as it "
                 f"finalized is {again}, not the {run.tasks_hash} its plan sealed")]
    return []


def _not_evaluated_names(run: _Run) -> list[str]:
    return [f"{suite}/{case_id}" for suite, case_id, _cause, _reason in run.not_evaluated]


def _config_id(args, run: _Run) -> str:
    config_id = _detect_config_id(args.config_id, run.all_models)
    # The provider/model key separates most configs, but the Opik exporter maps
    # openai_codex -> "openai" (same API family), so those two share a key. Auth
    # mode isn't in the trace — the operator must disambiguate with --config-id.
    if not args.config_id and config_id.startswith("openai/"):
        print("note: traces report both openai (api_key) and openai_codex (oauth) as "
              "'openai' — to rank both, pass --config-id (e.g. --config-id openai_codex/<model>).",
              file=sys.stderr)
    soft_suffix = _soft_axis_suffix(run.cases)
    if soft_suffix:
        config_id = f"{config_id}:{soft_suffix}"  # soft/taste axis: own row, never the composite's
    if args.private:
        config_id = f"{config_id}:private"      # distinct row; never overwrites the public one
    return config_id


def _meta(cfg, args, run: _Run, routes: list) -> dict:
    """The row's measurement identity: what was asked, how it was graded, which tree
    and which route answered. A number without this cannot be reproduced or compared."""
    return {"run_id": run.run_id, "trials": run.trials, "k": run.k,
            "tasks": len(run.cases), "threshold": args.threshold,
            "not_evaluated": [{"task": f"{suite}/{case_id}", "reason": reason}
                              for suite, case_id, _cause, reason in run.not_evaluated],
            "tasks_hash": run.tasks_hash, "hash_version": HASH_VERSION,
            "private": args.private, "selection": _selection_label(args),
            "opik_ui": cfg.opik.ui_base, "repo": run.revision, "routes": routes,
            "judge": (f"on:{cfg.judge.backend}/{cfg.judge.model}"
                      if run.want_judge else "off")}


def _publish(cfg, args, lb_path, config_id, score, meta, run: _Run) -> str:
    """Persist the local leaderboard FIRST so the computed scores survive any Opik
    writeback hiccup; then fold the experiment id back in on success."""
    store = leaderboard.upsert(leaderboard.load_store(lb_path), score, meta)
    leaderboard.save_store(lb_path, store)
    # Never upsert held-out gold answers into an Opik dataset or experiment.
    # Candidate prompts/replies are already present in daemon-emitted traces.
    exp_id = None if (args.no_opik or args.private) else write_opik(
        cfg, config_id, run.run_id, run.outcomes)
    if exp_id:
        store = leaderboard.upsert(store, score, {**meta, "experiment_id": exp_id})
        leaderboard.save_store(lb_path, store)
    return leaderboard.render_md(store, axis=args.axis)


def _write_report(out_dir, run_id, config_id, meta, score, gate, problems) -> None:
    with open(os.path.join(out_dir, "report.md"), "w", encoding="utf-8") as fh:
        fh.write(render_report(run_id, config_id, meta, score, gate, problems))


def _render_html(cfg, lb_path) -> bool:
    """Re-render leaderboard.html. After a sweep the run's results, report and any
    leaderboard row are already on disk, so a failure is reported and the sweep keeps
    its exit code; `--rank-only` turns the False into exit 3."""
    try:
        page = leaderboard_html.write(cfg.report_dir, leaderboard.load_store(lb_path),
                                      SKILL_DIR, now_utc())
    except (OSError, RuntimeError, ValueError) as exc:
        print(f"leaderboard page NOT rendered: {exc}", file=sys.stderr)
        return False
    print(f"leaderboard page: {page}")
    return True


if __name__ == "__main__":
    sys.exit(main())
