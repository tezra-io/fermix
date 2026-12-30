#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pytest>=8"]
# ///
"""Tests for bin/tier.sh — the one definition of what each live eval tier runs.

Every assertion goes through `tier.sh --print`, which renders the argv the tier
would exec instead of execing it: no daemon, no network, no spend. The judge's
Anthropic credential is exercised with ANTHROPIC_API_KEY exported, and with a stub
`security` first on PATH that answers (or not) for the one keychain item tier.sh
may read, so no test ever reads the real keychain. Every run gets a HOME of its
own, so the operator's ~/.fermix-dev never decides which item that is. One test runs
a judged tier's `--check` on the real runner, with no Anthropic variable and a HOME
with no profile, so the judge's SDK finds no credential on this host, and an eval home
that stops the check before it would dial Opik or a daemon.

`capability-daemon.sh run` is exercised through its own `run` and EXIT trap with
startup and teardown stubbed and a stub `uv`: the invocation record is the real one
(bin/invocation_record.py, under tmp_path), each preflight check goes through the real
tier.sh to a stub that answers as the runner's --check would, and each sweep is a
stand-in runner that takes its place in the invocation and writes its run as the real
one does. Run: `uv run bin/test_tier.py`."""
from __future__ import annotations

import fcntl
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
TIER_SH = os.path.join(HERE, "tier.sh")
BENCH = os.path.dirname(HERE)
sys.path.insert(0, HERE)

from evallib import run_record as rr  # noqa: E402

# Anything the script reads must be established by the test, never inherited.
CONTROLLED = ("ANTHROPIC_API_KEY", "EVAL_JUDGE_API_KEY", "CONFIRM_DAEMON_ISOLATED",
              "CONFIRM_ISOLATED_ENV", "CONFIRM_COST", "STUB_KEYCHAIN_KEY",
              "STUB_KEYCHAIN_ITEM", "STUB_SECURITY_LOG", "HOME", "EVAL_TRACE_BACKEND",
              "OPIK_PROJECT", "ARIZE_PHOENIX_PROJECT")
KEYCHAIN_ITEM = "fermix:ANTHROPIC_API_KEY"
KEYCHAIN_SOURCE = f"<keychain {KEYCHAIN_ITEM}>"
# An invented key: it may reach the runner's environment, never any output.
INVENTED_KEY = "invented-anthropic-key-5c1e"
JUDGE_KEY = "ANTHROPIC_API_KEY"

# Holds exactly one item, the daemon's Anthropic key (STUB_KEYCHAIN_ITEM, else the
# default profile's), and answers for it only when the test sets STUB_KEYCHAIN_KEY;
# every lookup is logged when STUB_SECURITY_LOG is set.
SECURITY_STUB = """#!/bin/sh
[ -z "${STUB_SECURITY_LOG:-}" ] || printf '%s\\n' "$*" >> "$STUB_SECURITY_LOG"
item="${STUB_KEYCHAIN_ITEM:-fermix:ANTHROPIC_API_KEY}"
if [ -n "${STUB_KEYCHAIN_KEY:-}" ] && \\
   [ "$*" = "find-generic-password -s $item -a fermix -w" ]; then
  printf '%s\\n' "$STUB_KEYCHAIN_KEY"; exit 0
fi
exit 44
"""


@pytest.fixture(scope="module")
def stub_path(tmp_path_factory):
    """A PATH prefix whose `security` stands in for the keychain — the real
    keychain is never consulted by these tests."""
    d = tmp_path_factory.mktemp("stubbin")
    stub = d / "security"
    stub.write_text(SECURITY_STUB)
    stub.chmod(0o755)
    return str(d)


# A HOME with no ~/.fermix-dev: the default profile's keychain item.
BARE_HOME = tempfile.mkdtemp(prefix="tier-test-home-")


def run_print(tier, stub_path, *, args=None, **env_overrides):
    env = {k: v for k, v in os.environ.items() if k not in CONTROLLED}
    env["PATH"] = stub_path + os.pathsep + env.get("PATH", "")
    env["HOME"] = BARE_HOME
    env.update({k: v for k, v in env_overrides.items() if v is not None})
    argv = [TIER_SH] + (args if args is not None else ["--print", tier])
    return subprocess.run(argv, cwd=BENCH, env=env, capture_output=True, text=True)


def plan(tier, stub_path, args=None, **env_overrides):
    """(judge-credential marker or None, argv list) for one tier."""
    p = run_print(tier, stub_path, args=args, **env_overrides)
    assert p.returncode == 0, p.stderr
    lines = p.stdout.strip().split("\n")
    judge = None
    if lines and lines[0].startswith(f"{JUDGE_KEY}="):
        judge = lines[0].split("=", 1)[1]
        lines = lines[1:]
    return judge, lines


# --- the five tier commands -------------------------------------------------
# Each expectation is the Makefile recipe this script replaced, verbatim. A
# silent drift here is a tier that stops measuring what its name claims.

def test_regression_runs_the_host_safe_core_judged_suite(stub_path):
    judge, argv = plan("regression", stub_path, ANTHROPIC_API_KEY=INVENTED_KEY)
    assert argv == ["uv", "run", "bin/run_eval.py", "--tag", "host-safe-core",
                    "--judge", "--fail-retries", "2"]
    assert judge == "<environment>"


def test_behavioral_isolated_carries_both_attestations_and_starts_attempts_seeded(
        stub_path):
    # --reset-home: its `state:` cases (job_auto_heal) and phone cases run only with it,
    # and are NOT EVALUATED without it.
    _judge, argv = plan("behavioral-isolated", stub_path, ANTHROPIC_API_KEY=INVENTED_KEY)
    assert argv == ["uv", "run", "bin/run_eval.py", "--profile", "isolated_mutation",
                    "--all", "--judge", "--fail-retries", "2",
                    "--confirm-daemon-isolated", "--confirm-isolated-env", "--reset-home"]


def test_capability_is_bare_without_the_confirm_vars(stub_path):
    judge, argv = plan("capability", stub_path)
    assert argv == ["uv", "run", "bin/run_capability.py", "--trials", "5"]
    # Not a judged tier: it must not even mention the judge key.
    assert judge is None


def test_capability_adds_each_attestation_its_var_grants(stub_path):
    _judge, argv = plan("capability", stub_path, CONFIRM_DAEMON_ISOLATED="1",
                        CONFIRM_ISOLATED_ENV="true", CONFIRM_COST="yes")
    assert argv == ["uv", "run", "bin/run_capability.py", "--trials", "5",
                    "--confirm-daemon-isolated", "--confirm-isolated-env",
                    "--confirm-cost"]


@pytest.mark.parametrize("value", ["0", "no", "", "TRUE", "maybe"])
def test_capability_attestation_needs_an_exact_grant_word(stub_path, value):
    _judge, argv = plan("capability", stub_path, CONFIRM_COST=value)
    assert "--confirm-cost" not in argv


def test_capability_grants_are_independent(stub_path):
    _judge, argv = plan("capability", stub_path, CONFIRM_ISOLATED_ENV="1")
    assert argv == ["uv", "run", "bin/run_capability.py", "--trials", "5",
                    "--confirm-isolated-env"]


def test_capability_judged_binarizes_the_taste_axis_at_half(stub_path):
    judge, argv = plan("capability-judged", stub_path, ANTHROPIC_API_KEY=INVENTED_KEY)
    assert argv == ["uv", "run", "bin/run_capability.py", "--suite",
                    "cap_response_quality", "--trials", "5", "--judge",
                    "--threshold", "0.5"]
    assert judge == "<environment>"


def test_capability_readonly_selects_only_the_read_only_suites(stub_path):
    judge, argv = plan("capability-readonly", stub_path)
    assert argv == ["uv", "run", "bin/run_capability.py", "--trials", "5",
                    "--suite", "cap_web_research", "--suite", "cap_web_app"]
    assert judge is None


# --- the judge's Anthropic credential ----------------------------------------

def test_the_judge_key_value_is_never_printed(stub_path):
    for env in ({JUDGE_KEY: INVENTED_KEY}, {"STUB_KEYCHAIN_KEY": INVENTED_KEY}):
        p = run_print("regression", stub_path, **env)
        assert p.returncode == 0, p.stderr
        assert INVENTED_KEY not in p.stdout + p.stderr


def test_the_keychain_item_is_the_daemons_anthropic_key(stub_path, tmp_path):
    log = tmp_path / "security.log"
    judge, _argv = plan("regression", stub_path, STUB_KEYCHAIN_KEY=INVENTED_KEY,
                        STUB_SECURITY_LOG=str(log))
    assert judge == KEYCHAIN_SOURCE
    assert log.read_text().splitlines() == [
        f"find-generic-password -s {KEYCHAIN_ITEM} -a fermix -w"]


def dev_home(tmp_path, config):
    """A HOME whose ~/.fermix-dev/config.toml is `config`."""
    dev = tmp_path / "home" / ".fermix-dev"
    dev.mkdir(parents=True)
    (dev / "config.toml").write_text(config)
    return str(tmp_path / "home")


def test_a_named_dev_profile_names_the_judges_keychain_item(stub_path, tmp_path):
    # The item the dev daemon's `@keyring` resolves to (`SecretWriter.scoped_prefix`),
    # read from [fermix_core] only: another section's `profile` names nothing here.
    home = dev_home(tmp_path, '[fermix_core]\nprofile = "studio-dev"\n\n'
                              '[fermix_core.mobile]\nprofile = "extended"\n')
    item = "fermix:studio-dev:ANTHROPIC_API_KEY"
    log = tmp_path / "security.log"
    judge, _argv = plan("regression", stub_path, HOME=home, STUB_KEYCHAIN_ITEM=item,
                        STUB_KEYCHAIN_KEY=INVENTED_KEY, STUB_SECURITY_LOG=str(log))
    assert judge == f"<keychain {item}>"
    assert log.read_text().splitlines() == [f"find-generic-password -s {item} -a fermix -w"]


def test_the_general_dev_profile_keeps_the_bare_prefix(stub_path, tmp_path):
    home = dev_home(tmp_path, '[fermix_core]\nprofile = "general"\n')
    log = tmp_path / "security.log"
    judge, _argv = plan("regression", stub_path, HOME=home, STUB_KEYCHAIN_KEY=INVENTED_KEY,
                        STUB_SECURITY_LOG=str(log))
    assert judge == KEYCHAIN_SOURCE
    assert log.read_text().splitlines() == [
        f"find-generic-password -s {KEYCHAIN_ITEM} -a fermix -w"]


def test_an_exported_key_wins_and_the_keychain_is_not_read(stub_path, tmp_path):
    log = tmp_path / "security.log"
    judge, _argv = plan("regression", stub_path, ANTHROPIC_API_KEY=INVENTED_KEY,
                        STUB_KEYCHAIN_KEY="another-invented-key", STUB_SECURITY_LOG=str(log))
    assert judge == "<environment>"
    assert not log.exists()


def test_an_unanswered_keychain_leaves_the_judge_key_unset(stub_path):
    # Not fatal here: the SDK may still find an `ant auth login` profile, and the
    # runner's judge precondition refuses the run with a sentence when nothing
    # resolves.
    judge, argv = plan("regression", stub_path)
    assert judge == "<unset>"
    assert argv[:3] == ["uv", "run", "bin/run_eval.py"]


def test_the_retired_openai_judge_key_is_not_resolved(stub_path):
    # The OpenAI judge's credential is no longer resolved: an exported
    # EVAL_JUDGE_API_KEY neither feeds the judge nor is named for it.
    p = run_print("regression", stub_path, EVAL_JUDGE_API_KEY=INVENTED_KEY)
    assert p.returncode == 0, p.stderr
    assert p.stdout.splitlines()[0] == f"{JUDGE_KEY}=<unset>"
    assert "EVAL_JUDGE" not in p.stdout + p.stderr


@pytest.mark.parametrize("tier", ["capability", "capability-readonly"])
def test_an_unjudged_tier_never_reads_the_keychain(stub_path, tmp_path, tier):
    log = tmp_path / "security.log"
    judge, _argv = plan(tier, stub_path, STUB_KEYCHAIN_KEY=INVENTED_KEY,
                        STUB_SECURITY_LOG=str(log))
    assert judge is None
    assert not log.exists()


def test_the_keychain_key_reaches_the_runner_and_no_output(stub_path, tmp_path):
    # The real exec path, with a stub `uv` recording the environment it was given.
    seen = tmp_path / "runner-env"
    uv = tmp_path / "uv"
    uv.write_text(f'#!/bin/sh\nprintf "%s" "${{ANTHROPIC_API_KEY:-}}" > "{seen}"\n')
    uv.chmod(0o755)
    p = run_print(None, str(tmp_path) + os.pathsep + stub_path, args=["regression"],
                  STUB_KEYCHAIN_KEY=INVENTED_KEY)
    assert p.returncode == 0, p.stderr
    assert seen.read_text() == INVENTED_KEY
    assert INVENTED_KEY not in p.stdout + p.stderr
    assert KEYCHAIN_ITEM in p.stderr


# --- refusals ---------------------------------------------------------------

def test_an_unknown_tier_exits_2_with_a_usage_line(stub_path):
    p = run_print(None, stub_path, args=["--print", "capability-everything"])
    assert p.returncode == 2
    assert "usage:" in p.stderr
    assert p.stdout == ""


def test_a_missing_tier_exits_2_with_a_usage_line(stub_path):
    p = run_print(None, stub_path, args=[])
    assert p.returncode == 2
    assert "usage:" in p.stderr


def test_print_only_refuses_extra_arguments(stub_path):
    p = run_print(None, stub_path, args=["--print", "capability", "--trials", "9"])
    assert p.returncode == 2
    assert "usage:" in p.stderr


# --- a capability tier's place in an invocation ---------------------------------------

_PLACE = ["--invocation-id", "20261211T160000Z2ab31c48", "--component", "private",
          "--run-id", "20261211T160000Za20f3ec1"]


@pytest.mark.parametrize("tier", ["capability", "capability-judged", "capability-readonly",
                                  "capability-private"])
def test_a_capability_tier_hands_its_place_to_the_runner(stub_path, tier):
    _judge, argv = plan(tier, stub_path, ANTHROPIC_API_KEY=INVENTED_KEY,
                        args=["--print", tier, *_PLACE])
    assert argv[:3] == ["uv", "run", "bin/run_capability.py"]
    assert argv[-6:] == _PLACE


@pytest.mark.parametrize("args", [
    ["--print", "regression", *_PLACE],                          # not a capability tier
    ["--print", "capability", "--invocation-id"],                # a flag without its value
    ["--print", "capability", *_PLACE, "--trials", "9"],         # anything else
])
def test_only_the_invocation_flags_follow_a_capability_tier(stub_path, args):
    p = run_print(None, stub_path, args=args, ANTHROPIC_API_KEY=INVENTED_KEY)
    assert p.returncode == 2 and "usage:" in p.stderr and p.stdout == ""


# --- a capability tier's check ---------------------------------------------------------

_CAPABILITY_TIERS = ["capability", "capability-judged", "capability-readonly",
                     "capability-private"]


@pytest.mark.parametrize("tier", _CAPABILITY_TIERS)
def test_a_capability_tier_checks_its_own_command_in_preconditions_only_mode(stub_path, tier):
    judge, argv = plan(tier, stub_path, args=["--print", "--check", tier],
                       ANTHROPIC_API_KEY=INVENTED_KEY)
    swept_judge, swept = plan(tier, stub_path, ANTHROPIC_API_KEY=INVENTED_KEY)
    assert (judge, argv) == (swept_judge, [*swept, "--check"])


@pytest.mark.parametrize("args", [
    ["--print", "--check", "regression"],                        # not a capability tier
    ["--print", "--check", "behavioral-isolated"],
    ["--print", "--check", "capability", *_PLACE],               # a planning command: no place
    ["--print", "--check"],                                      # no tier
])
def test_check_is_a_capability_tiers_planning_command_only(stub_path, args):
    p = run_print(None, stub_path, args=args, ANTHROPIC_API_KEY=INVENTED_KEY)
    assert p.returncode == 2 and p.stdout == "" and p.stderr, p.stderr


def _recording_uv(tmp_path) -> str:
    """A PATH entry whose `uv` writes the judge's key and its argv to STUB_SEEN and exits
    0: tier.sh's real exec path, up to the runner."""
    directory = tmp_path / "recording"
    directory.mkdir()
    uv = directory / "uv"
    uv.write_text('#!/bin/sh\nprintf "%s\\n%s\\n" "${ANTHROPIC_API_KEY:-}" "$*" > "$STUB_SEEN"\n')
    uv.chmod(0o755)
    return str(directory)


@pytest.mark.parametrize("source, env", [("<environment>", {JUDGE_KEY: INVENTED_KEY}),
                                         (KEYCHAIN_SOURCE, {"STUB_KEYCHAIN_KEY": INVENTED_KEY}),
                                         (None, {})])
def test_a_tier_check_hands_the_runner_the_key_its_sweep_gets_from_the_same_source(
        stub_path, tmp_path, source, env):
    path = _recording_uv(tmp_path) + os.pathsep + stub_path
    handed = {}
    for name, args in (("check", ["--check", "capability-private"]),
                       ("sweep", ["capability-private", *_PLACE])):
        seen = tmp_path / f"{name}.seen"
        p = run_print(None, path, args=args, STUB_SEEN=str(seen), **env)
        assert p.returncode == 0, p.stderr
        assert INVENTED_KEY not in p.stdout + p.stderr
        handed[name] = (seen.read_text().splitlines()[0], p.stderr)
    assert handed["check"] == handed["sweep"]
    key, said = handed["check"]
    assert key == (INVENTED_KEY if source else "")
    assert (f"from {source}" if source else "no ANTHROPIC_API_KEY") in said


def _no_judge_credential_env(root: Path, stub_path: str, **extra) -> dict:
    """A real check's environment in which the judge finds no credential on this host: no
    ANTHROPIC_* or EVAL_JUDGE_* variable (the SDK's lookup: key, token, profile, config
    dir, federation), a HOME with no ~/.config/anthropic, the keychain stub answering
    nothing, and an eval home with no machine.toml, so the check stops on that before
    it would dial Opik or the daemon."""
    env = {k: v for k, v in os.environ.items()
           if k not in CONTROLLED and not k.startswith(("ANTHROPIC_", "EVAL_JUDGE_"))}
    home = root / "home"
    home.mkdir(parents=True)
    return {**env, **UV_ENV, "HOME": str(home), "PYTHONDONTWRITEBYTECODE": "1",
            "PATH": stub_path + os.pathsep + env["PATH"],
            "FERMIX_EVAL_HOME": str(root / "judge-eval"), "OPIK_PROJECT": "test-eval", **extra}


def test_the_runner_refuses_a_judged_check_with_no_credential_and_names_the_judge(
        tmp_path, stub_path):
    # The real tier.sh and run_capability.py: --private --judge --check reaches the
    # runner's preconditions without loading the holdout (config.yaml's dir is absent
    # under this HOME), and they name the judge only when no credential resolves.
    checked = {}
    for name, extra in (("bare", {}), ("keyed", {"STUB_KEYCHAIN_KEY": INVENTED_KEY})):
        checked[name] = subprocess.run(
            [TIER_SH, "--check", "capability-private"], cwd=BENCH, capture_output=True,
            text=True, timeout=RUN_TIMEOUT_S,
            env=_no_judge_credential_env(tmp_path / name, stub_path, **extra))
    for done in checked.values():
        assert done.returncode == 3, done.stdout + done.stderr
        assert "cannot read capability daemon config" in done.stdout   # the home's own
        assert "held-out" not in done.stdout + done.stderr
        assert INVENTED_KEY not in done.stdout + done.stderr
    assert "judge: anthropic judge found no credential" in checked["bare"].stdout
    assert "judge:" not in checked["keyed"].stdout


# --- capability-daemon.sh run: the invocation it owns ------------------------------------

DAEMON_SH = os.path.join(HERE, "capability-daemon.sh")


def _run_and_its_helpers() -> str:
    """The script's own `run`, its EXIT trap and every helper defined between them: all
    of it from teardown() to the command dispatch."""
    source = Path(DAEMON_SH).read_text()
    start = source.index("\nteardown() {\n") + 1
    return source[start:source.index('\ncase "${1:-run}" in\n')] + "\n"


# Resolved before any stub `uv` joins PATH: the record and the stand-in runner run on the
# real one, with its own cache and interpreters, whatever HOME the test gives the scripts.
REAL_UV = shutil.which("uv")
UV_ENV = {name: subprocess.run([REAL_UV, *verb], capture_output=True, text=True,
                               check=True).stdout.strip()
          for name, verb in (("UV_CACHE_DIR", ("cache", "dir")),
                             ("UV_PYTHON_INSTALL_DIR", ("python", "dir")))}
# How long a stand-in that hangs may take to say it started: a busy box is slow.
HANG_WAIT_S = 60
# A whole wrapper run: every step is a stub or a short local process.
RUN_TIMEOUT_S = 120

# The runner tier.sh execs, standing in for run_capability.py in a sweep: it takes the
# place tier.sh hands it, writes the run reserved for it as the real one does, and ends
# as FAKE_<COMPONENT> says. 0 or 5: a finished run with that verdict · 4: an invalid
# run · 2 or 3: a refusal before its run opens, its kind handed over at its place as the
# real one hands it (nothing_selected, daemon_unreachable) · `seed`: a run interrupted on exit 3, its
# seeded state not restored · `hang`: a trial in flight until it is killed · any other
# code: a death with a trial in flight (137 by its own SIGKILL).
STAND_IN_RUNNER = '''# /// script
# requires-python = ">=3.11"
# ///
import os, signal, sys, time
from datetime import datetime, timezone
sys.path.insert(0, os.environ["STAND_IN_BIN"])
from evallib import aggregate, run_record

argv = sys.argv[1:]
place = {flag: argv[argv.index(flag) + 1]
         for flag in ("--invocation-id", "--component", "--run-id")}
component = place["--component"]
outcome = os.environ["FAKE_" + component.upper()]
if outcome in ("2", "3"):
    run_record.hand_over_refusal(os.environ["STAND_IN_CAPABILITY"], place["--invocation-id"],
                                 component, place["--run-id"],
                                 {"2": "nothing_selected", "3": "daemon_unreachable"}[outcome])
    sys.exit(int(outcome))
task = "cap_" + component + "/one"
tasks_hash = "5eed" * 4
record = run_record.create(os.environ["STAND_IN_CAPABILITY"], place["--run-id"],
                           {"tasks": [{"task_id": task}], "trials": 1,
                            "tasks_hash": tasks_hash},
                           clock=lambda: datetime.now(timezone.utc),
                           invocation_id=place["--invocation-id"], component=component)
record.start()
if outcome == "seed":
    record.interrupt(run_record.run_reason("restore_failed", "no seeded-state snapshot"), 3)
    record.close()
    sys.exit(3)
record.trial_started(task, 0)
if outcome == "hang":
    open(os.environ["STAND_IN_HANG_MARK"], "w").close()
    time.sleep(600)
if outcome not in ("0", "4", "5"):
    if outcome == "137":
        os.kill(os.getpid(), signal.SIGKILL)
    sys.exit(int(outcome))
record.trial_terminal(task, 0, aggregate.score_trial(
    task, task_success=1.0, safety_ok=None, cost=0.0, duration_ms=1.0, tokens=1,
    tool_calls=0, status="ok", trace_id="tr-0"), ["openai/m/high"])
code = int(outcome)
identity = {"repo": None, "tasks_hash": tasks_hash, "differs": [],
            "error": "repo: a stand-in"}
if code == 4:
    record.finish(run_record.INVALID, meta={}, score=None, problems=["two routes"],
                  verdict={"exit": 4, "release_gate": None}, identity=identity,
                  reason=run_record.run_reason("invalid_measurement", "two routes",
                                               causes=[run_record.run_cause("routes_mixed")]),
                  arm_name=run_record.INVALID_ARM, arm={"valid": False})
else:
    record.finish(run_record.FINISHED, meta={}, score=None, problems=[],
                  verdict={"exit": code, "release_gate": {"passed": code == 0}},
                  identity=identity, arm_name=run_record.ARM, arm={"valid": True})
record.close()
sys.exit(code)
'''


# Each check and sweep the stub `uv` is handed, as one line of STAND_IN_LOG: what it was
# (check | sweep), then the environment a runner reads, tab-separated, then its argv.
SEEN = ('seen() {\n'
        '  printf "%s\\t" "$1" "$PWD" "${FERMIX_EVAL_HOME:-}" "${OPIK_PROJECT:-}" \\\n'
        '    "${EVAL_TRACE_BACKEND:-}" "${ARIZE_PHOENIX_PROJECT:-}" \\\n'
        '    "${CONFIRM_DAEMON_ISOLATED:-}" "${CONFIRM_ISOLATED_ENV:-}" "${CONFIRM_COST:-}" \\\n'
        '    "${ANTHROPIC_API_KEY:-}" >> "$STAND_IN_LOG"\n'
        '  shift; printf "%s\\n" "$*" >> "$STAND_IN_LOG"\n'
        '}\n')
# The runner's --check as config.yaml's judge makes it: a judged check (--judge) with no
# credential is refused on exit 3, naming the judge (the real one: below).
CHECK = ('    case " $* " in *" --judge "*) if [ -z "${ANTHROPIC_API_KEY:-}" ]; then\n'
         '      printf "preconditions:\\n  - judge: anthropic judge found no credential\\n"\n'
         '      exit 3; fi ;; esac\n')


def _uv_stub(tmp_path, *, sync_ok=True, check=0) -> None:
    """A `uv` that answers the private sync with a chosen result and each preflight check
    as the runner would (`check`, or 3 for a judged one with no credential), hands every
    sweep (it carries --invocation-id) to the stand-in runner, and every step of the
    invocation record to the real uv. It logs each check and sweep (SEEN)."""
    runner = tmp_path / "stand_in_runner.py"
    runner.write_text(STAND_IN_RUNNER)
    sync = "echo noise; echo /tmp/fermix-eval-private; exit 0" if sync_ok else "exit 3"
    uv = tmp_path / "uv"
    uv.write_text('#!/bin/sh\n' + SEEN + 'case " $* " in\n'
                  f'  *"/invocation_record.py "*) exec "{REAL_UV}" "$@" ;;\n'
                  f'  *" sync "*) {sync} ;;\n'
                  '  *" --check "*)\n    seen check "$@"\n' + CHECK + f'    exit {check} ;;\n'
                  f'  *" --invocation-id "*)\n    seen sweep "$@"\n'
                  f'    exec "{REAL_UV}" run --quiet --script "{runner}" "$@" ;;\n'
                  '  *) echo "stub uv: unexpected $*" >&2; exit 97 ;;\nesac\n')
    uv.chmod(0o755)


_SEEN_FIELDS = ("kind", "cwd", "home", "project", "backend", "phoenix_project",
                "daemon_isolated", "isolated_env", "cost", "key")


def _seen(tmp_path) -> list[dict]:
    """Every check and sweep the stub `uv` was handed, in order (none: no log)."""
    log = tmp_path / "stand-in.log"
    entries = []
    for line in log.read_text().splitlines() if log.exists() else []:
        *env, argv = line.split("\t")
        entries.append({**dict(zip(_SEEN_FIELDS, env, strict=True)), "argv": argv.split()})
    return entries


def _script(*, up: str, down_exit: int, own: int) -> str:
    """The real run(), its EXIT trap and its helpers (the preflight, each sweep and the
    one component-to-tier mapping), with startup and teardown stubbed: `up`
    runs `up` (a fresh up acquires the home: acquired=1), `down` says it cleaned, and
    own_home stands in for the home's owner lock (tested on its own, below). The record
    is the real one, under the test's own reports directory."""
    return ('set -euo pipefail\n'
            'invocation_id=""\nstage=""\nacquired=0\n'
            'log() { printf "%s\\n" "$*" >&2; }\n'
            f'up() {{ {up}; printf "up seed_args=%s\\n" "${{FERMIX_CAP_SEED_ARGS:-}}"; }}\n'
            f'down() {{ printf "cleaned\\n"; return {down_exit}; }}\n'
            f'own_home() {{ return {own}; }}\n'
            'record() { "$BIN_DIR/invocation_record.py" --capability-dir "$STAND_IN_CAPABILITY" '
            '"$@"; }\n'
            + _run_and_its_helpers() + 'run\n')


def _wrapper_env(tmp_path, stub_path, *, public, private, opt_out,
                 judge_key=INVENTED_KEY, backend="opik") -> dict:
    """The wrapper's environment: the judge's key exported unless `judge_key` is None, and
    the keychain stub answering nothing, so None leaves the judge with no credential."""
    env = {**{k: v for k, v in os.environ.items() if k not in CONTROLLED}, **UV_ENV,
           "HOME": BARE_HOME, "BENCH": BENCH, "BIN_DIR": HERE,
           "HOME_DIR": str(tmp_path / "disposable-eval"), "PROJECT": "test-eval",
           "BACKEND": backend,
           "STAND_IN_BIN": HERE, "STAND_IN_CAPABILITY": str(_capability(tmp_path)),
           "STAND_IN_HANG_MARK": str(tmp_path / "hanging"),
           "STAND_IN_LOG": str(tmp_path / "stand-in.log"),
           "FAKE_PUBLIC": str(public), "FAKE_PRIVATE": str(private),
           "PATH": str(tmp_path) + os.pathsep + stub_path + os.pathsep + os.environ["PATH"]}
    if judge_key is not None:
        env[JUDGE_KEY] = judge_key
    if opt_out:
        env["CAPABILITY_PRIVATE"] = "0"
    return env


def _capability(tmp_path) -> Path:
    return tmp_path / "reports" / "capability"


def _wrapper_run(tmp_path, stub_path, *, public=0, private=0, sync_ok=True, check=0,
                 up="acquired=1", down_exit=0, own=0, opt_out=False, judge_key=INVENTED_KEY,
                 backend="opik"):
    """The wrapper's run, to its end. Returns the finished process."""
    _uv_stub(tmp_path, sync_ok=sync_ok, check=check)
    env = _wrapper_env(tmp_path, stub_path, public=public, private=private, opt_out=opt_out,
                       judge_key=judge_key, backend=backend)
    return subprocess.run(["bash", "-c", _script(up=up, down_exit=down_exit, own=own)],
                          env=env, capture_output=True, text=True, timeout=RUN_TIMEOUT_S)


def _view(tmp_path) -> "rr.InvocationView":
    """The one invocation the run reserved, as the reader reads it."""
    directory = _capability(tmp_path) / rr.INVOCATIONS
    [invocation_id] = os.listdir(directory)
    return rr.read_invocation(str(directory / invocation_id))


def _component(view, name: str) -> dict:
    [entry] = [c for c in view.record["components"] if c["id"] == name]
    return entry


def _outcomes(view) -> dict:
    return {c["id"]: (c["state"], c["exit"]) for c in view.record["components"]}


def _auto_run_with_private(tmp_path, stub_path, *, sync_ok=True, public=0, private=0):
    """The real run() body with startup stubbed and a fake `uv` that answers the sync,
    the preflight, the public sweep and the --private sweep with chosen codes."""
    return _wrapper_run(tmp_path, stub_path, public=public, private=private, sync_ok=sync_ok)


@pytest.mark.parametrize("check_exit,run_exit,down_exit,want", [
    (0, 0, 0, 0), (0, 2, 0, 2), (0, 4, 0, 4), (0, 5, 0, 5), (3, 0, 0, 3),
    # A teardown that fails (a daemon the script did not start still answers) is kept
    # beside the run's result: a red or refused run keeps its code, and a green one is
    # no longer a complete success.
    (0, 5, 3, 5), (0, 0, 3, 3), (3, 0, 3, 3)])
def test_auto_run_keeps_its_exit_code_beside_its_cleanup_and_always_cleans_up(
        tmp_path, stub_path, check_exit, run_exit, down_exit, want):
    result = _wrapper_run(tmp_path, stub_path, public=run_exit, check=check_exit,
                          down_exit=down_exit, opt_out=True)
    assert result.returncode == want, result.stderr
    assert result.stdout.splitlines().count("cleaned") == 1
    view = _view(tmp_path)
    assert view.record["exit"] == want
    assert view.record["teardown"] == {"state": "failed" if down_exit else "finished",
                                       "exit": down_exit}
    assert ("not a complete success" in result.stderr) == bool(down_exit)


@pytest.mark.parametrize("public,private,want", [(0, 0, 0), (5, 0, 5), (0, 5, 5),
                                                 (5, 4, 4), (3, 5, 3), (0, 2, 2)])
def test_auto_run_scores_the_private_suites_and_keeps_the_worse_code(
        tmp_path, stub_path, public, private, want):
    result = _auto_run_with_private(tmp_path, stub_path, public=public, private=private)
    assert result.returncode == want, result.stderr
    assert "up seed_args= --private-dir /tmp/fermix-eval-private" in result.stdout
    assert result.stdout.splitlines().count("cleaned") == 1
    view = _view(tmp_path)
    assert (view.record["exit"], view.record["release_verdict"]) == (
        want, {0: "pass", 5: "red"}.get(want))
    assert [c["exit"] for c in view.record["components"]] == [public, private]


# A private sweep that dies writes no terminal result: 1 is an uncaught Python exception,
# 137 a SIGKILL. The runner's own codes are 0, 2, 3, 4 and 5.
@pytest.mark.parametrize("died", [1, 137])
def test_auto_run_is_never_green_when_the_private_sweep_dies(tmp_path, stub_path, died):
    result = _auto_run_with_private(tmp_path, stub_path, public=0, private=died)
    if f"private runner exited with code {died}" not in result.stderr:
        pytest.fail(f"the private sweep never ran: {result.stderr}")
    assert result.returncode != 0, result.stderr
    # The half stage 0 could not write: the invocation says the same.
    view = _view(tmp_path)
    private = _component(view, "private")
    assert private["required"] and private["state"] != rr.FINISHED, private
    assert private["exit"] == died                         # the original, never rewritten
    assert view.record["state"] != rr.COMPLETE and view.record["release_verdict"] is None
    assert view.record["exit"] == result.returncode == 4


def test_auto_run_stays_green_when_the_private_sweep_finishes_green(tmp_path, stub_path):
    result = _auto_run_with_private(tmp_path, stub_path, public=0, private=0)
    assert "private runner exited with code 0" in result.stderr
    assert result.returncode == 0, result.stderr
    view = _view(tmp_path)
    assert (view.state, view.record["release_verdict"]) == (rr.COMPLETE, "pass")
    assert _outcomes(view) == {"public": (rr.FINISHED, 0), "private": (rr.FINISHED, 0)}
    assert view.record["teardown"] == {"state": "finished", "exit": 0}
    assert all(run.verified for run in view.runs.values())
    assert view.record["purpose"] == "release" and view.record["label"] is None
    # Where the record is, said by the one that wrote it, never spelled by the shell.
    assert str(Path(view.invocation_dir, rr.INVOCATION_JSON)) in result.stderr


def test_a_run_its_runner_ended_on_its_own_exit_3_gives_the_parent_3(tmp_path, stub_path):
    # A seeded state the runner could not restore: interrupted, and the runner's own 3.
    result = _wrapper_run(tmp_path, stub_path, public="seed", private=0)
    assert result.returncode == 3, result.stderr
    view = _view(tmp_path)
    assert _outcomes(view) == {"public": (rr.INTERRUPTED, 3), "private": (rr.FINISHED, 0)}
    assert (view.state, view.record["exit"], view.record["release_verdict"]) == (
        rr.INCOMPLETE, 3, None)


def test_a_failed_private_sync_starts_nothing(tmp_path, stub_path):
    result = _auto_run_with_private(tmp_path, stub_path, sync_ok=False)
    assert result.returncode == 3
    assert "up seed_args" not in result.stdout
    view = _view(tmp_path)
    assert view.record["stopped_at"] == {"stage": "private_sync", "status": 3}
    for entry in view.record["components"]:
        assert (entry["state"], entry["exit"], entry["reason"]["kind"]) == (
            rr.REFUSED, 3, "private_sync")
    assert view.record["teardown"] == {"state": "not_acquired", "exit": None}
    assert "cleaned" not in result.stdout and view.runs == {}
    assert (view.record["exit"], view.record["release_verdict"]) == (3, None)


@pytest.mark.parametrize("public, verdict", [(0, "pass"), (5, "red")])
def test_an_opted_out_private_component_is_recorded_and_the_verdict_is_public_only(
        tmp_path, stub_path, public, verdict):
    result = _wrapper_run(tmp_path, stub_path, public=public, opt_out=True)
    assert result.returncode == public, result.stderr
    assert "up seed_args=\n" in result.stdout + "\n" and "--private-dir" not in result.stdout
    view = _view(tmp_path)
    private = _component(view, "private")
    assert (private["state"], private["required"], private["run_id"]) == (
        rr.OPTED_OUT, False, None)
    assert private["reason"] == rr.invocation_reason("opted_out")
    assert "private opted out (CAPABILITY_PRIVATE=0)" in result.stderr   # its words: stderr
    assert (view.record["label"], view.record["release_verdict"], view.state) == (
        "public-only", verdict, rr.COMPLETE)


def test_a_public_sweep_that_fails_its_preflight_is_refused_with_its_reason(
        tmp_path, stub_path):
    result = _wrapper_run(tmp_path, stub_path, check=3)
    assert result.returncode == 3, result.stderr
    assert [s["kind"] for s in _seen(tmp_path)] == ["check"]    # the first failure ends it
    view = _view(tmp_path)
    assert view.record["stopped_at"] == {"stage": "preflight", "status": 3}
    assert {c["id"]: (c["state"], c["reason"]["kind"]) for c in view.record["components"]} == {
        "public": (rr.REFUSED, "preflight"), "private": (rr.REFUSED, "preflight")}
    assert view.runs == {} and view.record["teardown"] == {"state": "finished", "exit": 0}
    assert result.stdout.splitlines().count("cleaned") == 1


def _component_of(entry: dict) -> str:
    """The component a check or a sweep was for: its --component, else (a check) whether
    it runs the private holdout."""
    argv = entry["argv"]
    if "--component" in argv:
        return argv[argv.index("--component") + 1]
    return "private" if "--private" in argv else "public"


def _env_of(entry: dict) -> dict:
    return {name: entry[name] for name in _SEEN_FIELDS[1:]}


def _without_place(argv: list[str]) -> list[str]:
    flags = ("--invocation-id", "--component", "--run-id")
    return [arg for before, arg in zip([None, *argv], argv)
            if arg not in flags and before not in flags]


def test_a_private_sweep_whose_judge_has_no_credential_stops_the_run_before_any_sweep(
        tmp_path, stub_path):
    result = _wrapper_run(tmp_path, stub_path, judge_key=None)
    assert result.returncode == 3, result.stderr
    assert [(s["kind"], _component_of(s)) for s in _seen(tmp_path)] == [
        ("check", "public"), ("check", "private")]                  # and no sweep
    assert "judge" in result.stdout
    view = _view(tmp_path)
    assert view.record["stopped_at"] == {"stage": "preflight", "status": 3}
    assert {c["id"]: (c["state"], c["reason"]["kind"]) for c in view.record["components"]} == {
        "public": (rr.REFUSED, "preflight"), "private": (rr.REFUSED, "preflight")}
    assert view.runs == {} and (view.state, view.record["exit"]) == (rr.INCOMPLETE, 3)
    assert result.stdout.splitlines().count("cleaned") == 1


def test_each_requested_component_is_checked_first_as_its_sweep_will_run(tmp_path, stub_path):
    result = _wrapper_run(tmp_path, stub_path)
    assert result.returncode == 0, result.stderr
    seen = _seen(tmp_path)
    assert [(s["kind"], _component_of(s)) for s in seen] == [
        ("check", "public"), ("check", "private"), ("sweep", "public"), ("sweep", "private")]
    for check, sweep in zip(seen[:2], seen[2:]):
        # One environment, the judge's key included, and the sweep's own command.
        assert _env_of(check) == _env_of(sweep)
        assert check["argv"] == [*_without_place(sweep["argv"]), "--check"]
    assert seen[1]["key"] == INVENTED_KEY and "--judge" in seen[1]["argv"]


@pytest.mark.parametrize("backend, opik_project, phoenix_project", [
    ("opik", "test-eval", ""), ("arize_phoenix", "", "test-eval")])
def test_every_check_and_sweep_reads_the_store_and_project_the_daemon_exports_to(
        tmp_path, stub_path, backend, opik_project, phoenix_project):
    result = _wrapper_run(tmp_path, stub_path, backend=backend)
    assert result.returncode == 0, result.stderr
    seen = _seen(tmp_path)
    assert len(seen) == 4
    assert {(s["backend"], s["project"], s["phoenix_project"]) for s in seen} == {
        (backend, opik_project, phoenix_project)}


def test_a_public_only_run_checks_no_judge_and_needs_no_credential(tmp_path, stub_path):
    result = _wrapper_run(tmp_path, stub_path, opt_out=True, judge_key=None)
    assert result.returncode == 0, result.stderr
    seen = _seen(tmp_path)
    assert [(s["kind"], _component_of(s)) for s in seen] == [
        ("check", "public"), ("sweep", "public")]
    assert "--judge" not in seen[0]["argv"] and seen[0]["key"] == ""


@pytest.mark.parametrize("private, want, verdict", [(0, 3, "pass"), (5, 5, "red")])
def test_a_teardown_that_fails_is_kept_beside_the_result_and_never_a_complete_success(
        tmp_path, stub_path, private, want, verdict):
    result = _wrapper_run(tmp_path, stub_path, public=0, private=private, down_exit=3)
    assert result.returncode == want, result.stderr
    view = _view(tmp_path)
    assert view.record["exit"] == want
    assert view.record["teardown"] == {"state": "failed", "exit": 3}
    assert (view.state, view.record["release_verdict"]) == (rr.INCOMPLETE, verdict)
    assert _outcomes(view) == {"public": (rr.FINISHED, 0), "private": (rr.FINISHED, private)}


@pytest.mark.parametrize("up, want", [("return 3", 3), (":", 0)])
def test_a_daemon_this_invocation_did_not_start_is_never_torn_down(
        tmp_path, stub_path, up, want):
    # `up` refused the home (something of an earlier up runs), or found it already up:
    # either way the daemon is another owner's, and this run leaves it running.
    result = _wrapper_run(tmp_path, stub_path, up=up)
    assert result.returncode == want, result.stderr
    assert "cleaned" not in result.stdout
    view = _view(tmp_path)
    assert view.record["teardown"] == {"state": "not_acquired", "exit": None}
    if want:
        assert view.record["stopped_at"] == {"stage": "daemon_up", "status": 3}
        assert {c["reason"]["kind"] for c in view.record["components"]} == {"daemon_up"}
    else:
        assert view.state == rr.COMPLETE


def test_a_home_another_owner_holds_is_refused_before_anything_starts(tmp_path, stub_path):
    result = _wrapper_run(tmp_path, stub_path, own=3)
    assert result.returncode == 3, result.stderr
    assert "up seed_args" not in result.stdout and "cleaned" not in result.stdout
    view = _view(tmp_path)
    assert view.record["stopped_at"] == {"stage": "home_owner", "status": 3}
    assert view.record["teardown"] == {"state": "not_acquired", "exit": None}


# name → (what the wrapper's run is given, its exit, each component's (state, exit, own
# code), the stage it stopped in and that stage's status, each component's reason as
# (kind, refs), None for none): every way `run` ends a component that opened no run of
# its own, through its own shell and the real record.
_REFUSED_AT = {"public": ("refused", 3, 3), "private": ("refused", 3, 3)}
_WRAPPER_STOPS = {
    "another_owner": ({"own": 3}, 3, _REFUSED_AT, ("home_owner", 3),
                      ("home_owner", [])),
    "private_sync_failed": ({"sync_ok": False}, 3, _REFUSED_AT, ("private_sync", 3),
                            ("private_sync", [])),
    "up_refused_the_home": ({"up": "return 3"}, 3, _REFUSED_AT, ("daemon_up", 3),
                            ("daemon_up", [])),
    "up_failed": ({"up": "return 1"}, 3, {
        "public": ("refused", 1, 3), "private": ("refused", 1, 3)}, ("daemon_up", 1),
        ("daemon_up", [])),
    "up_refused_its_arguments": ({"up": "return 2"}, 2, {
        "public": ("refused", 2, 2), "private": ("refused", 2, 2)}, ("daemon_up", 2),
        ("stage_refused", ["stage:daemon_up"])),
    "preflight_unmet": ({"check": 3}, 3, _REFUSED_AT, ("preflight", 3), ("preflight", [])),
    "preflight_failed": ({"check": 1}, 3, {
        "public": ("refused", 1, 3), "private": ("refused", 1, 3)}, ("preflight", 1),
        ("preflight", [])),
    "preflight_refused": ({"check": 2}, 2, {
        "public": ("refused", 2, 2), "private": ("refused", 2, 2)}, ("preflight", 2),
        ("stage_refused", ["stage:preflight"])),
    "private_opted_out": ({"opt_out": True}, 0, {
        "public": ("finished", 0, 0), "private": ("opted_out", None, None)}, None,
        {"public": None, "private": ("opted_out", [])}),
    "public_refused_before_its_run": ({"public": 3}, 3, {
        "public": ("refused", 3, 3), "private": ("finished", 0, 0)}, None,
        {"public": ("daemon_unreachable", []), "private": None}),
}


@pytest.mark.parametrize("name", sorted(_WRAPPER_STOPS))
def test_every_way_the_wrapper_ends_a_component_without_a_run_keeps_its_state_and_exit(
        tmp_path, stub_path, name):
    given, want, components, stopped_at, _reasons = _WRAPPER_STOPS[name]
    result = _wrapper_run(tmp_path, stub_path, **given)
    assert result.returncode == want, result.stderr
    view = _view(tmp_path)
    assert (view.state, view.record["exit"]) == (
        rr.COMPLETE if want == 0 else rr.INCOMPLETE, want)
    assert {c["id"]: (c["state"], c["exit"], c["own_code"])
            for c in view.record["components"]} == components
    assert view.record["stopped_at"] == (
        None if stopped_at is None else {"stage": stopped_at[0], "status": stopped_at[1]})


@pytest.mark.parametrize("name", sorted(_WRAPPER_STOPS))
def test_every_way_the_wrapper_ends_a_component_without_a_run_names_it_in_closed_words(
        tmp_path, stub_path, name):
    given, want, _components, _stopped_at, reasons = _WRAPPER_STOPS[name]
    result = _wrapper_run(tmp_path, stub_path, **given)
    assert result.returncode == want, result.stderr
    view = _view(tmp_path)
    assert view.problems == []
    each = reasons if isinstance(reasons, dict) else {"public": reasons, "private": reasons}
    assert {c["id"]: c["reason"] for c in view.record["components"]} == {
        name: None if why is None else rr.invocation_reason(*why) for name, why in each.items()}


def _hanging_wrapper(tmp_path, stub_path, out) -> subprocess.Popen:
    """The wrapper in a process group of its own, once its public sweep has started a
    trial that does not end by itself."""
    _uv_stub(tmp_path)
    env = _wrapper_env(tmp_path, stub_path, public="hang", private=0, opt_out=False)
    mark = tmp_path / "hanging"
    proc = subprocess.Popen(["bash", "-c", _script(up="acquired=1", down_exit=0, own=0)],
                            env=env, stdout=out, stderr=subprocess.DEVNULL,
                            start_new_session=True)
    deadline = time.monotonic() + HANG_WAIT_S
    while not mark.exists() and proc.poll() is None and time.monotonic() < deadline:
        time.sleep(0.05)
    if not mark.exists():
        os.killpg(proc.pid, signal.SIGKILL)
        proc.wait(timeout=RUN_TIMEOUT_S)
        pytest.fail("the public sweep never started")
    return proc


def test_a_wrapper_stopped_by_a_signal_exits_with_the_code_its_record_concludes(
        tmp_path, stub_path):
    # A cancelled job signals the whole group, the sweep with the wrapper: the trap
    # closes the record, and the shell exits with its code, never as killed.
    with open(tmp_path / "stdout", "w") as out:
        proc = _hanging_wrapper(tmp_path, stub_path, out)
        try:
            os.killpg(proc.pid, signal.SIGTERM)
            code = proc.wait(timeout=RUN_TIMEOUT_S)
        finally:
            if proc.poll() is None:
                os.killpg(proc.pid, signal.SIGKILL)
                proc.wait(timeout=RUN_TIMEOUT_S)
    view = _view(tmp_path)
    assert code == view.record["exit"] == 4
    assert _outcomes(view) == {"public": (rr.INTERRUPTED, None),
                               "private": (rr.REFUSED, None)}
    assert _component(view, "public")["reason"] == rr.invocation_reason("wrapper_ended")
    assert _component(view, "private")["reason"] == rr.invocation_reason("not_started")
    assert (tmp_path / "stdout").read_text().splitlines().count("cleaned") == 1


def test_a_wrapper_killed_mid_sweep_leaves_its_invocation_unfinished(tmp_path, stub_path):
    proc = _hanging_wrapper(tmp_path, stub_path, subprocess.DEVNULL)
    os.killpg(proc.pid, signal.SIGKILL)           # no trap runs: nothing can be written
    proc.wait(timeout=RUN_TIMEOUT_S)
    view = _view(tmp_path)
    assert view.state == rr.UNFINISHED and view.record["exit"] is None
    assert _outcomes(view) == {"public": (rr.RUNNING, None), "private": (rr.PLANNED, None)}
    assert view.runs["public"].state == rr.UNFINISHED


# --- one place for capability records -------------------------------------------------

_NO_RECORD = re.compile(r"invocation (\S+) has no record at (\S+)")


def _looked_in(argv: list[str]) -> tuple[str, str]:
    """Where a real command looked for an invocation that does not exist, as it says
    when it refuses (exit 2): its test seam left out, so it reads the real config.yaml."""
    env = {**{k: v for k, v in os.environ.items() if k not in CONTROLLED}, **UV_ENV,
           "HOME": BARE_HOME, "PYTHONDONTWRITEBYTECODE": "1"}
    done = subprocess.run(argv, cwd=BENCH, env=env, capture_output=True, text=True,
                          timeout=RUN_TIMEOUT_S)
    assert done.returncode == 2, done.stderr
    [found] = _NO_RECORD.findall(done.stderr)
    return found


def _tree(path: str) -> list:
    return sorted((root, sorted(dirs), sorted(files)) for root, dirs, files in os.walk(path))


def test_the_record_entry_point_and_the_runner_look_for_an_invocation_in_one_place():
    absent, run_id = "20261211T160000Z0badc0de", "20261211T160000Z0badc0df"
    reports = os.path.join(BENCH, "reports")
    before = _tree(reports)
    entry_point = _looked_in([os.path.join(HERE, "invocation_record.py"), "start", absent,
                              "public"])
    runner = _looked_in([REAL_UV, "run", "--quiet", "bin/run_capability.py",   # as tier.sh
                         "--invocation-id", absent, "--component", "public", "--run-id", run_id])
    assert entry_point == runner and runner[0] == absent
    assert runner[1] == rr.invocation_dir(os.path.join(reports, "capability"), absent)
    assert _tree(reports) == before                          # neither wrote anything


# --- the home's owner lock, through the real script -----------------------------------

def _orphan_sleeper() -> int:
    """A process standing in for the first owner's keeper, not this test's child, so the
    script's own `kill -0` sees it go when it is stopped."""
    out = subprocess.run(["bash", "-c", "sleep 300 >/dev/null 2>&1 & echo $!"],
                         capture_output=True, text=True, check=True)
    return int(out.stdout)


def _alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


def _daemon_sh(verb: str, home: Path):
    env = {**{k: v for k, v in os.environ.items() if k not in CONTROLLED}, **UV_ENV,
           "HOME": BARE_HOME, "FERMIX_CAP_HOME": str(home)}
    return subprocess.run([DAEMON_SH, verb], env=env, capture_output=True, text=True,
                          timeout=RUN_TIMEOUT_S)


def test_a_second_owner_of_a_home_is_refused_and_leaves_the_first_owners_daemon_alone(
        tmp_path):
    home = tmp_path / "lock-eval"
    home.mkdir()
    keeper = _orphan_sleeper()
    try:
        (home / "keeper.pid").write_text(f"{keeper}\n")
        with open(home / "owner.lock", "a") as held:          # the first owner, running
            fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
            for verb in ("down", "up"):
                result = _daemon_sh(verb, home)
                assert result.returncode == 3, result.stderr
                assert "owns" in result.stderr
            assert _alive(keeper) and (home / "keeper.pid").exists()
            assert sorted(os.listdir(home)) == ["keeper.pid", "owner.lock"]   # nothing seeded
        # The first owner has gone (its descriptor closed, as at its exit): free again.
        result = _daemon_sh("down", home)
        assert result.returncode == 0, result.stderr
        deadline = time.monotonic() + HANG_WAIT_S
        while _alive(keeper) and time.monotonic() < deadline:
            time.sleep(0.05)
        assert not _alive(keeper)
    finally:
        if _alive(keeper):
            os.kill(keeper, signal.SIGKILL)


def test_the_owner_lock_refuses_a_home_that_is_not_disposable_before_it_writes(tmp_path):
    home = tmp_path / "plain-home"
    home.mkdir()
    result = _daemon_sh("down", home)
    assert result.returncode == 3, result.stderr
    assert os.listdir(home) == []


def test_capability_private_runs_the_holdout_judged(stub_path):
    judge, argv = plan("capability-private", stub_path, ANTHROPIC_API_KEY=INVENTED_KEY,
                       CONFIRM_DAEMON_ISOLATED="1", CONFIRM_ISOLATED_ENV="1",
                       CONFIRM_COST="1")
    assert judge == "<environment>"
    assert argv[:3] == ["uv", "run", "bin/run_capability.py"]
    assert {"--private", "--judge", "--confirm-daemon-isolated", "--confirm-isolated-env",
            "--confirm-cost"} <= set(argv)


if __name__ == "__main__":
    sys.exit(pytest.main([__file__, "-q"]))
