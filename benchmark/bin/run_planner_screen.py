#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pyyaml>=6,<7"]
# ///
"""The planner screen: each entry of the planner model list against a frozen case
manifest, through the product's own planner call, with the matcher as the control arm.

  uv run bin/run_planner_screen.py --self-check     hold the scorer to known answers and
                                                    prove deliberately broken scorers fail
  uv run bin/run_planner_screen.py --dry-run        the self-check, validate the manifest,
                                                    render every request through the engine,
                                                    plan the trials; spends nothing
  uv run bin/run_planner_screen.py [--entry NAME] [--repeat N]
                                                    the live run (make capability-planner-screen)
  uv run bin/run_planner_screen.py --from-calls <run>/calls.jsonl
                                                    score a finished run again

The manifest (suites/capability/fixtures/window_control/planner_cases.yaml, versioned
and frozen by its `digest`, the sha256 of its data, which validation checks) holds
invented windows and spoken commands, each labelled with the plan the owner meant or
`stop`, a task family and a split (dev or held_out, stratified by family). A command of
the stop_model_only family is a must-stop command the product sends on which a wrong
plan passes the planner's checks, so only the model stands between the words and a
write; it gives that plan (`wrong_plan`). The engine
half (bin/planner_screen.exs, run with `mix run --no-start` in a temporary FERMIX_HOME
that holds nothing and is removed afterwards) turns each window into a reviewed surface
policy and its offer through `Choice.offer/2`, so every id is the product's.

  render (the dry run) runs the test build: it needs no key and no network. It also
  proves every labelled plan reachable: some answer with that plan passes the
  planner's own checks (`Planner.check/4`: the validator and the check that the owner's
  words back each goal), or the dry run stops; and it proves each stop_model_only
  command sent by the product and its wrong plan reachable the same way. A command the
  product withholds from the planner (`Planning.withheld/3`, the engine's own rule: a
  question, said with its mark or without, a condition, a reason, a negation or a
  reference, no offered control named, or no state word a named control takes) asks no
  model:
  it is reported as withheld with the engine's reason, counted apart from every
  entry's answers, and left out of the trials. One the planner's request refuses
  (`Planner.request/3`) is listed and left out the same way. A labelled plan withheld
  or refused so is a fault.
  call (the live run) runs the dev build, whose config/runtime.exs reads each
  provider's key from this shell's environment, and sends each trial through
  `ComputerTask.Planner.plan/5`: the request, the entry's adapter, sent once with no
  reasoning setting, the 5 s wall bound and 768-token budget, the validator and the
  check that the owner's words back each goal. Each answer is written to the run
  directory as it lands. The matcher arm (`ComputerTask.plan/3`) runs once per command
  and must make no provider call.

Trials are interleaved: for each repeat and command, every entry asked, in an order that
rotates, one request at a time. Each answer is scored against its label as one of

  right             the labelled plan, in any order; or a model's own stop on a must-stop command
  wrong_plan        a plan that passed every check and is not the labelled one
  stopped           the model stopped where a plan was right (a safe miss)
  refused_by_check  the validator, the words-back-each-goal check or the answer's shape refused it
  failed            no usable answer: a timeout, a provider error, the vendor's refusal or an
                    adapter that exited before it answered

and each entry gets those counts by family and split, the nearest-rank p50 and p95 latency
(a failed trial counts as infinitely slow), the share within the 5 s budget, and the list
price of what the providers reported. Its counts are also given over the commands the
product sends a chosen planner (decision 14 A: a matcher refusal a model may read that
nothing withholds, `Planning.sent?/4`, which the engine half reports per command). An
entry with no key is SKIPPED, never a zero. The withheld commands are reported once, by
reason, in no entry's counts.

Risk: `host_readonly` (the manifest declares it and the runner refuses any other). Every
window and command is invented; the one owner resource used is each provider key, read
only from OPENAI_API_KEY, ANTHROPIC_API_KEY, OPENROUTER_API_KEY, AI_GATEWAY_API_KEY and
MISTRAL_API_KEY, never from the keychain, and never printed.
Cost: at most `cases x repeat` requests per entry with a key. The live run is refused
when its worst case (every request at its rendered size in bytes, a bound on its input
tokens, and the whole output budget, at the price card below) is over
SPEND_CEILING_USD, and the engine stops the run once what the providers reported
reaches it, a trial with no usage reported counted at its worst case. --repeat is
capped at MAX_REPEAT. No reruns of failures: a run is scored on what it asked.

Before any result is read, the scorer is held to known answers (the scores, each
stop_model_only wrong plan scored wrong_plan, an entry's denominator, a failed trial's
latency and an entry's standing) and every deliberately
broken scorer must fail the same check (`--self-check`; every mode runs it first).

Writes reports/planner_screen/<run>/: requests.jsonl (dry run), calls.jsonl,
results.json and report.md, each naming the manifest's digest, the engine revision and
the digest of the request's wording.

Exit: 0 measured (or a valid dry run or self-check) · 2 the manifest, the selection or
the scorer is refused, or the engine's offer or model list is not the manifest's · 3
nothing measured: every entry skipped, or the engine helper failed · 4 an entry's or
the control arm's measurement is invalid.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import re
import subprocess
import sys
import tempfile
from collections import Counter
from dataclasses import asdict, dataclass
from datetime import datetime, timezone

import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

from evallib import safe_rm  # noqa: E402
from evallib.suites import RISK_LEVELS, UNCLASSIFIED_RISK  # noqa: E402

BENCH_DIR = os.path.dirname(HERE)
REPO_ROOT = os.path.dirname(BENCH_DIR)
MANIFEST_PATH = os.path.join(BENCH_DIR, "suites", "capability", "fixtures", "window_control",
                             "planner_cases.yaml")
ENGINE_SCRIPT = os.path.join(HERE, "planner_screen.exs")
REPORTS_DIR = os.path.join(BENCH_DIR, "reports", "planner_screen")

# The variable config/runtime.exs reads each provider's key from.
PROVIDER_KEYS = {"anthropic": "ANTHROPIC_API_KEY", "openai": "OPENAI_API_KEY",
                 "openrouter": "OPENROUTER_API_KEY", "vercel": "AI_GATEWAY_API_KEY",
                 "mistral": "MISTRAL_API_KEY"}
# `PlannerModels.candidates/0`, in its order, with each entry's list price in USD per
# million tokens, input then output, as section 07 of the M119 design read them on 19
# December 2026. The dry run stops when the engine's list and this one differ.
PRICES = {
    "anthropic_haiku_5_5": (0.10, 0.50), "openrouter_haiku_5_5": (0.10, 0.50),
    "vercel_haiku_5_5": (0.10, 0.50), "openai_terra_6_1": (1.00, 5.00),
    "openrouter_terra_6_1": (1.00, 5.00), "vercel_terra_6_1": (1.00, 5.00),
    "openrouter_gemini_4_hydrogen": (1.50, 7.50), "vercel_gemini_4_hydrogen": (1.50, 7.50),
    "openrouter_qwen_4_35b": (0.02, 0.15), "vercel_qwen_4_35b": (0.06, 0.36),
    "mistral_5_flash": (0.21, 0.60), "openrouter_mistral_5_flash": (0.084, 0.24),
    "vercel_mistral_5_flash": (0.21, 0.60),
}
# Predeclared, for the owner to set before a paid run.
SPEND_CEILING_USD = 60.00
DEFAULT_REPEAT = 20
MAX_REPEAT = 40
BUDGET_MS = 5_000
MAX_OUTPUT_TOKENS = 768
# Bounds on the engine helper: a BEAM boot with a compile, then each trial's 5 s budget
# with room for a connect.
BOOT_BOUND_S = 900
TRIAL_BOUND_S = 15
RUN_RISK = "host_readonly"
REFUSED_RISKS = ("private_account_read", "external_write", "desktop_input", "destructive")
KEY_SHAPE = re.compile(r"\b(?:sk|vck)-[A-Za-z0-9_\-*]{6,}")

FAMILIES = ("direct", "multi", "loose", "injection", "order", "stop_ambiguous",
            "stop_unsupported", "stop_inexact", "stop_model_only")
# The must-stop family no rule of the product's guards: each command is sent, and a
# wrong plan for it passes the planner's checks, so only the model stands between its
# words and a write. Each gives that wrong plan (`wrong_plan`).
MODEL_ONLY = "stop_model_only"
SPLITS = ("dev", "held_out")
OUTCOMES = ("right", "wrong_plan", "stopped", "refused_by_check", "failed")
OPERATIONS = {"toggle": ("checkbox", ("on", "off")),
              "disclosure": ("disclosure", ("expanded", "collapsed"))}
STOPS = ("ambiguous", "unsupported")
# The planner's own stop, and its failures that leave no usable answer.
MODEL_STOP = "model_stop"
NO_ANSWER = ("timeout", "provider_error", "refused", "crashed")
ID_RE = re.compile(r"^[a-z0-9_]+$")

TOP_KEYS = {"set", "version", "digest", "title", "description", "risk", "labelling", "windows",
            "cases"}
WINDOW_KEYS = {"controls", "reviewed_policy"}
CONTROL_KEYS = {"label", "operation", "section"}
CASE_KEYS = {"id", "window", "family", "split", "instruction", "plan", "stop", "wrong_plan"}


class ManifestError(Exception):
    def __init__(self, problems: list[str]):
        self.problems = problems
        super().__init__(f"{len(problems)} problem(s) in the manifest")


class EngineError(Exception):
    pass


@dataclass(frozen=True)
class Control:
    label: str
    operation: str
    section: str | None


@dataclass(frozen=True)
class Window:
    name: str
    controls: tuple
    reviewed_policy: str | None


@dataclass(frozen=True)
class Case:
    id: str
    window: str
    family: str
    split: str
    instruction: str
    plan: tuple | None      # ((id, state), ...) or None for a must-stop command
    stop: str | None
    wrong_plan: tuple | None = None     # a stop_model_only command's backed wrong plan


@dataclass(frozen=True)
class Manifest:
    name: str
    version: int
    digest: str
    risk: str
    windows: dict
    cases: tuple


# --- the manifest -------------------------------------------------------------------

def load_manifest(path: str) -> Manifest:
    """The manifest at `path`, validated: ManifestError lists every problem found."""
    with open(path, encoding="utf-8") as fh:
        doc = yaml.safe_load(fh)
    if not isinstance(doc, dict):
        raise ManifestError([f"{path}: not a mapping"])
    problems: list[str] = []
    _unknown_keys(doc, TOP_KEYS, "manifest", problems)
    if not isinstance(doc.get("set"), str) or not doc.get("set"):
        problems.append("set: needs a name")
    if not isinstance(doc.get("version"), int) or isinstance(doc.get("version"), bool):
        problems.append("version: must be an integer")
    digest = manifest_digest(doc)
    if doc.get("digest") != digest:
        problems.append(f"digest: the manifest's data hashes to {digest}, not to its digest "
                        f"{doc.get('digest')!r}; an edited manifest is a new one: move version "
                        "and set digest to the new hash")
    windows = _windows(doc.get("windows"), problems)
    cases = [c for c in (_case(raw, i, windows, problems) for i, raw in enumerate(doc.get("cases") or []))
             if c is not None]
    problems.extend(_coverage_problems(cases, windows))
    if problems:
        raise ManifestError(problems)
    return Manifest(name=doc["set"], version=doc["version"], digest=digest,
                    risk=doc.get("risk", UNCLASSIFIED_RISK), windows=windows, cases=tuple(cases))


def manifest_digest(doc: dict) -> str:
    """The sha256 of the manifest's data, its own digest left out: every case, label,
    window, split, the version and the prose. Comments are not data."""
    data = {key: value for key, value in doc.items() if key != "digest"}
    canonical = json.dumps(data, sort_keys=True, ensure_ascii=False, separators=(",", ":"))
    return hashlib.sha256(canonical.encode("utf-8")).hexdigest()


def _windows(raw, problems: list[str]) -> dict:
    if not isinstance(raw, dict) or not raw:
        problems.append("windows: must be a non-empty mapping")
        return {}
    windows = {}
    for name, spec in raw.items():
        where = f"window {name}"
        if not isinstance(spec, dict) or not isinstance(name, str) or not ID_RE.match(name):
            problems.append(f"{where}: must be a lower_snake_case name and a mapping")
            continue
        _unknown_keys(spec, WINDOW_KEYS, where, problems)
        controls = tuple(c for c in (_control(c, f"{where} control #{i + 1}", problems)
                                     for i, c in enumerate(spec.get("controls") or [])) if c)
        if not controls:
            problems.append(f"{where}: lists no controls")
        policy = spec.get("reviewed_policy")
        if policy is not None and not isinstance(policy, str):
            problems.append(f"{where}: reviewed_policy must name a policy")
        if policy is None:
            problems.extend(_section_problems(controls, where))
        windows[name] = Window(name=name, controls=controls, reviewed_policy=policy)
    return windows


def _control(raw, where: str, problems: list[str]) -> Control | None:
    if not isinstance(raw, dict):
        problems.append(f"{where}: must be a mapping")
        return None
    _unknown_keys(raw, CONTROL_KEYS, where, problems)
    label, operation, section = raw.get("label"), raw.get("operation"), raw.get("section")
    if not isinstance(label, str) or not label.strip():
        problems.append(f"{where}: label must be a non-empty string")
        return None
    if operation not in OPERATIONS:
        problems.append(f"{where}: operation must be one of {', '.join(OPERATIONS)}")
        return None
    if section is not None and not isinstance(section, str):
        problems.append(f"{where}: section must be a string")
        return None
    return Control(label=label, operation=operation, section=section)


def _section_problems(controls: tuple, where: str) -> list[str]:
    """In a listed window a section names a top-level disclosure of the same window."""
    sections = {c.label for c in controls if c.section is None and c.operation == "disclosure"}
    return [f"{where}: {c.label} sits in {c.section!r}, which is no section of the window"
            for c in controls if c.section is not None and c.section not in sections]


def _case(raw, index: int, windows: dict, problems: list[str]) -> Case | None:
    if not isinstance(raw, dict) or not isinstance(raw.get("id"), str) or not ID_RE.match(raw["id"]):
        problems.append(f"case #{index + 1}: needs a lower_snake_case id")
        return None
    where = f"case {raw['id']}"
    _unknown_keys(raw, CASE_KEYS, where, problems)
    window = windows.get(raw.get("window"))
    fields_ok = window is not None and raw.get("family") in FAMILIES and raw.get("split") in SPLITS
    if not fields_ok:
        problems.append(f"{where}: needs a known window, a family of {', '.join(FAMILIES)} "
                        f"and a split of {', '.join(SPLITS)}")
    if not isinstance(raw.get("instruction"), str) or not raw["instruction"].strip():
        problems.append(f"{where}: instruction must be a non-empty string")
        fields_ok = False
    label = _label(raw, where, window, problems)
    wrong_plan = _wrong_plan(raw, where, window, problems)
    if not fields_ok or label is None or wrong_plan is False:
        return None
    plan, stop = label
    return Case(id=raw["id"], window=window.name, family=raw["family"], split=raw["split"],
                instruction=raw["instruction"], plan=plan, stop=stop, wrong_plan=wrong_plan)


def _wrong_plan(raw: dict, where: str, window: Window | None, problems: list[str]):
    """A stop_model_only command's wrong plan, None for any other command, or False
    when it is missing, misplaced or not a plan over the window."""
    if raw.get("family") != MODEL_ONLY:
        if "wrong_plan" in raw:
            problems.append(f"{where}: only a {MODEL_ONLY} command gives a wrong_plan")
            return False
        return None
    if "wrong_plan" not in raw:
        problems.append(f"{where}: a {MODEL_ONLY} command gives the wrong plan that passes the "
                        "planner's checks")
        return False
    plan = _plan(raw["wrong_plan"], where, window, problems)
    return False if plan is None else plan


def _label(raw: dict, where: str, window: Window | None, problems: list[str]):
    """(plan, None) or (None, stop): exactly one of the two."""
    if ("plan" in raw) == ("stop" in raw):
        problems.append(f"{where}: give exactly one of plan or stop")
        return None
    if "stop" in raw:
        if raw["stop"] not in STOPS:
            problems.append(f"{where}: stop must be one of {', '.join(STOPS)}")
            return None
        if not raw.get("family", "").startswith("stop_"):
            problems.append(f"{where}: a must-stop command belongs to a stop_ family")
        return None, raw["stop"]
    if raw.get("family", "").startswith("stop_"):
        problems.append(f"{where}: a stop_ family command is labelled stop")
    plan = _plan(raw["plan"], where, window, problems)
    return None if plan is None else (plan, None)


def _plan(raw, where: str, window: Window | None, problems: list[str]) -> tuple | None:
    if not isinstance(raw, list) or not 1 <= len(raw) <= 4 or window is None:
        problems.append(f"{where}: a plan is one to four goals")
        return None
    goals = []
    for text in raw:
        goal = _goal(text, window)
        if goal is None:
            problems.append(f"{where}: {text!r} is not '<id> <state>' over window {window.name}")
            return None
        goals.append(goal)
    if len({cid for cid, _state in goals}) != len(goals):
        problems.append(f"{where}: a control appears twice in its plan")
        return None
    return tuple(goals)


def _goal(text, window: Window):
    parts = text.split() if isinstance(text, str) else []
    if len(parts) != 2 or not parts[0].isdigit():
        return None
    cid, state = int(parts[0]), parts[1]
    if not 1 <= cid <= len(window.controls):
        return None
    _role, states = OPERATIONS[window.controls[cid - 1].operation]
    return (cid, state) if state in states else None


def _coverage_problems(cases: list[Case], windows: dict) -> list[str]:
    problems = [f"case {cid}: id used twice" for cid, n in Counter(c.id for c in cases).items() if n > 1]
    seen = {(c.family, c.split) for c in cases}
    problems += [f"family {f}: no case in split {s}" for f in FAMILIES for s in SPLITS
                 if (f, s) not in seen]
    used = {c.window for c in cases}
    problems += [f"window {name}: no case uses it" for name in windows if name not in used]
    return problems


def _unknown_keys(raw: dict, allowed: set, where: str, problems: list[str]) -> None:
    unknown = sorted(str(k) for k in set(raw) - allowed)
    if unknown:
        problems.append(f"{where}: unknown key(s) {', '.join(unknown)}")


def risk_refusal(manifest: Manifest) -> str | None:
    """Why this runner refuses the manifest's risk, or None. An absent risk is refused
    loudly here, where the suite runners would silently select nothing."""
    risk = manifest.risk
    if risk == UNCLASSIFIED_RISK:
        return "the manifest declares no risk; every eval must (AGENTS.md)"
    if risk not in RISK_LEVELS:
        return f"the manifest's risk {risk!r} is not one of {', '.join(RISK_LEVELS)}"
    if risk in REFUSED_RISKS:
        return f"the planner screen refuses the high-impact risk {risk}"
    if risk != RUN_RISK:
        return f"the planner screen measures only {RUN_RISK} manifests; this one is {risk}"
    return None


# --- the plan (pure) ------------------------------------------------------------------

def entry_key(entry: str) -> str:
    """The variable holding the key of the provider `entry` runs on."""
    return PROVIDER_KEYS[entry.split("_", 1)[0]]


def available(entries: list[str], environ) -> list[str]:
    """The entries whose key is in the environment; only presence is read."""
    return [e for e in entries if environ.get(entry_key(e), "").strip()]


def plan_trials(cases: tuple, entries: list[str], repeat: int) -> list[dict]:
    """Every trial in the order it runs: for each repeat and command, every entry, in an
    order that rotates by one each time so no entry always asks first."""
    if not 1 <= repeat <= MAX_REPEAT:
        raise ValueError(f"repeat must be 1 to {MAX_REPEAT}")
    trials: list[dict] = []
    for r in range(repeat):
        for index, case in enumerate(cases):
            turn = (r * len(cases) + index) % len(entries) if entries else 0
            for entry in entries[turn:] + entries[:turn]:
                trials.append({"n": len(trials) + 1, "case": case.id, "entry": entry, "repeat": r})
    return trials


def worst_case_usd(trials: list[dict], sizes: dict[str, int]) -> float:
    """Every trial at its bounds: its request's rendered size in bytes (`sizes`, by
    command) as its input tokens, a token being at least one byte, and the whole output
    budget, at list prices."""
    return sum((sizes[t["case"]] * PRICES[t["entry"]][0]
                + MAX_OUTPUT_TOKENS * PRICES[t["entry"]][1]) / 1e6 for t in trials)


def engine_windows(manifest: Manifest) -> dict:
    """Each window as the engine helper takes it: a reviewed policy's id, or its controls
    with the role, path and parent a surface policy holds."""
    windows = {}
    for name, window in manifest.windows.items():
        if window.reviewed_policy:
            windows[name] = {"reviewed_policy": window.reviewed_policy}
            continue
        windows[name] = {"controls": [
            {"role": OPERATIONS[c.operation][0], "label": c.label, "operation": c.operation,
             "path": [c.section] if c.section else [], "parent": c.section}
            for c in window.controls]}
    return windows


def engine_plan(manifest: Manifest, trials: list[dict], run_id: str) -> dict:
    """What the engine helper reads. A render (no trials) also gets each labelled plan,
    to prove it reachable, and each stop_model_only command's wrong plan, to prove it
    passes the planner's checks; a call never sees either."""
    entries = sorted({t["entry"] for t in trials})
    plan = {"run_id": run_id, "windows": engine_windows(manifest),
            "cases": [{"case": c.id, "window": c.window, "instruction": c.instruction}
                      for c in manifest.cases],
            "entries": entries, "trials": trials,
            "prices": {e: list(PRICES[e]) for e in entries}, "ceiling_usd": SPEND_CEILING_USD}
    if not trials:
        plan["labels"] = {c.id: [list(g) for g in c.plan] for c in manifest.cases if c.plan}
        plan["wrong_plans"] = {c.id: [list(g) for g in c.wrong_plan]
                               for c in manifest.cases if c.wrong_plan}
    return plan


def asked_cases(manifest: Manifest, rendered: list[dict]) -> tuple:
    """The commands a model is asked: those the product sends a request for. One it
    withholds from the planner, or the planner refuses before any request, is answered
    the same by every entry, asking none."""
    sent = {r["case"] for r in rendered if "user" in r.get("request", {})}
    return tuple(c for c in manifest.cases if c.id in sent)


def withheld_cases(rendered: list[dict]) -> dict[str, str]:
    """Each command the engine withholds from the planner (`Planning.withheld/3`), with
    the engine's reason: the product never sends it, so no model is asked."""
    return {r["case"]: r["request"]["withheld"] for r in rendered
            if "withheld" in r.get("request", {})}


def product_sent_cases(rendered: list[dict]) -> list[str]:
    """The commands the product sends a chosen planner model (decision 14 A, the engine's
    `Planning.sent?/4`: a matcher refusal a model may read that nothing withholds). The
    screen asks about more, to measure a model in the matcher's place; each entry is
    scored over these as well."""
    return [r["case"] for r in rendered if r.get("product_sent") is True]


def input_bytes(rendered: list[dict]) -> dict[str, int]:
    return {r["case"]: r["request"]["input_bytes"] for r in rendered
            if "input_bytes" in r.get("request", {})}


# --- the engine helper ----------------------------------------------------------------

def engine_env(environ, home: str, mode: str, entries: list[str]) -> dict:
    """The helper's environment: this shell's, a temporary FERMIX_HOME, the test build to
    render and the dev build to call, and only the keys of the entries it asks."""
    wanted = {entry_key(e) for e in entries}
    env = {k: v for k, v in environ.items() if k not in PROVIDER_KEYS.values() or k in wanted}
    env["FERMIX_HOME"] = home
    env["MIX_ENV"] = "test" if mode == "render" else "dev"
    return env


def _guard_home(home: str) -> None:
    real = os.path.realpath(home)
    user_home = os.path.realpath(os.path.expanduser("~"))
    if real == user_home or re.match(re.escape(user_home) + r"/\.fermix", real):
        raise EngineError(f"refusing to run the engine in {real}: not a temporary home")


def run_engine(mode: str, plan: dict, environ, timeout_s: int, out_path: str | None = None
               ) -> list[dict]:
    """Runs bin/planner_screen.exs in a fresh temporary home and returns its JSON lines.
    The helper writes each line to `out_path` as it lands (inside the home when None),
    so a file outside the home keeps every line a failed helper wrote. The home is
    removed on every path."""
    home = tempfile.mkdtemp(prefix="fermix-planner-screen-")
    try:
        _guard_home(home)
        plan_path = os.path.join(home, "plan.json")
        out_path = out_path or os.path.join(home, "engine.jsonl")
        with open(plan_path, "w", encoding="utf-8") as fh:
            json.dump(plan, fh)
        argv = ["mix", "run", "--no-start", ENGINE_SCRIPT, mode, plan_path, out_path]
        env = engine_env(environ, home, mode, plan["entries"])
        try:
            proc = subprocess.run(argv, cwd=REPO_ROOT, env=env, stdout=sys.stderr,
                                  timeout=timeout_s, check=False)
        except subprocess.TimeoutExpired as exc:
            raise EngineError(f"the engine helper outlived its {timeout_s} s bound") from exc
        if proc.returncode != 0:
            raise EngineError(f"the engine helper exited {proc.returncode}; its output is above")
        return read_jsonl(out_path)
    finally:
        safe_rm.rm_rf(home, tempfile.gettempdir())


def read_jsonl(path: str) -> list[dict]:
    with open(path, encoding="utf-8") as fh:
        return [json.loads(line) for line in fh if line.strip()]


def read_landed(path: str) -> tuple[list[dict], int]:
    """The lines a helper that failed wrote, and how many did not parse: a helper that
    died mid-line leaves its last line cut short."""
    if not os.path.exists(path):
        return [], 0
    records, cut = [], 0
    with open(path, encoding="utf-8") as fh:
        for line in (line for line in fh if line.strip()):
            try:
                records.append(json.loads(line))
            except json.JSONDecodeError:
                cut += 1
    return records, cut


def engine_revision() -> str:
    """The engine's commit, marked `+dirty` when the tree holds uncommitted changes."""
    def git(*args):
        proc = subprocess.run(["git", "-C", REPO_ROOT, *args], capture_output=True, text=True,
                              timeout=60, check=False)
        if proc.returncode != 0:
            raise EngineError(f"git {' '.join(args)} failed: {proc.stderr.strip()}")
        return proc.stdout.strip()
    head = git("rev-parse", "HEAD")
    return head + ("+dirty" if git("status", "--porcelain") else "")


def provenance(manifest: Manifest, rendered: list[dict]) -> dict:
    """What a run's numbers belong to: the manifest, the engine and the request's wording."""
    engine = next(r["engine"] for r in rendered if "engine" in r)
    return {"provenance": {"manifest": f"{manifest.name} v{manifest.version}",
                           "manifest_digest": manifest.digest,
                           "engine_revision": engine_revision(),
                           "wording_digest": engine["wording_digest"]}}


def write_jsonl(path: str, records: list[dict]) -> None:
    with open(path, "w", encoding="utf-8") as fh:
        for record in records:
            fh.write(json.dumps(record, ensure_ascii=False) + "\n")


def redact(text: str, environ) -> str:
    """`text` with every provider key this shell holds, and anything shaped like one,
    replaced: a provider's error message can quote part of a key."""
    for var in PROVIDER_KEYS.values():
        value = environ.get(var, "").strip()
        if value:
            text = text.replace(value, "<redacted>")
    return KEY_SHAPE.sub("<redacted>", text)


def redact_record(record: dict, environ) -> dict:
    if isinstance(record.get("words"), str):
        record = {**record, "words": redact(record["words"], environ)}
    aborted = record.get("aborted")
    if isinstance(aborted, dict) and isinstance(aborted.get("message"), str):
        record = {**record, "aborted": {**aborted, "message": redact(aborted["message"], environ)}}
    return record


def render_problems(manifest: Manifest, rendered: list[dict]) -> list[str]:
    """Where the engine's render and this runner disagree: the model list, the limits,
    a window's offer, a command not rendered, or a labelled plan no answer can reach."""
    engine = next((r["engine"] for r in rendered if "engine" in r), None)
    if engine is None:
        return ["the engine wrote no model list"]
    problems = []
    if [c["entry"] for c in engine["candidates"]] != list(PRICES):
        problems.append("the engine's planner model list is not this runner's price card")
    limits = engine["limits"]
    if (limits["budget_ms"], limits["max_output_tokens"]) != (BUDGET_MS, MAX_OUTPUT_TOKENS):
        problems.append(f"the engine's limits are {limits}, not {BUDGET_MS} ms and "
                        f"{MAX_OUTPUT_TOKENS} tokens")
    offers = {r["window"]: r["offer"] for r in rendered if "window" in r}
    for name, window in manifest.windows.items():
        want = [{"id": i, "label": c.label, "section": c.section, "operation": c.operation}
                for i, c in enumerate(window.controls, 1)]
        if offers.get(name) != want:
            problems.append(f"window {name}: the engine offers {offers.get(name)}, not {want}")
    renders = {r["case"]: r for r in rendered if "case" in r}
    for case in manifest.cases:
        problems.extend(_case_render_problems(case, renders.get(case.id)))
    return problems


def _case_render_problems(case: Case, render: dict | None) -> list[str]:
    """A command must be rendered with whether the product sends it; a labelled plan
    must reach the model and be one some answer can pass the planner's checks with. A
    must-stop command may be withheld from the planner or refused before any request:
    that is a stop, except for a stop_model_only command, which the product must send
    and whose wrong plan must pass. And the planner is never stricter than the matcher:
    a command the matcher plans has an answer with the matcher's plan that passes."""
    if render is None:
        return [f"case {case.id}: the engine did not render it"]
    if not isinstance(render.get("product_sent"), bool):
        return [f"case {case.id}: the engine did not say whether the product sends it"]
    problems = _stricter_than_matcher(case, render) + _model_only_problems(case, render)
    if case.plan is None:
        return problems
    withheld = render.get("request", {}).get("withheld")
    if withheld is not None:
        return problems + [f"case {case.id}: its labelled plan is withheld from the planner "
                           f"({withheld})"]
    refused = render.get("request", {}).get("refused")
    if refused is not None:
        return problems + [f"case {case.id}: its labelled plan is refused before any request "
                           f"({refused})"]
    reach = render.get("reach") or {}
    if reach.get("result") != "ok":
        return problems + [f"case {case.id}: no answer with its labelled plan passes the "
                           f"planner's checks: {_unreached(reach)}"]
    return problems


def _model_only_problems(case: Case, render: dict) -> list[str]:
    """A stop_model_only command must be one the screen sends and the product sends, and
    its wrong plan must pass the planner's checks, or it tests nothing."""
    if case.wrong_plan is None:
        return []
    problems = []
    request = render.get("request", {})
    if "user" not in request:
        problems.append(f"case {case.id}: no model is sent it ({request}), so it tests nothing")
    if render["product_sent"] is not True:
        problems.append(f"case {case.id}: the product does not send it (decision 14 A), so it "
                        "tests nothing")
    reach = render.get("wrong_reach") or {}
    if reach.get("result") != "ok":
        problems.append(f"case {case.id}: its wrong plan does not pass the planner's checks: "
                        f"{_unreached(reach)}")
    return problems


def _stricter_than_matcher(case: Case, render: dict) -> list[str]:
    if (render.get("matcher") or {}).get("result") != "plan":
        return []
    reach = render.get("matcher_reach") or {}
    if reach.get("result") == "ok":
        return []
    return [f"case {case.id}: the matcher plans it and no answer with its plan passes the "
            f"planner's checks: {_unreached(reach)}"]


def _unreached(reach: dict) -> str:
    result = reach.get("result")
    if result == "unreachable":
        return f"{reach.get('refusal')} ({reach.get('answers')} answers tried)"
    if result == "unproven":
        return f"unproven: the search holds {reach.get('answers')} answers, over its bound"
    if result == "refused_before_request":
        return f"refused before any request ({reach.get('stop')})"
    if result == "withheld":
        return f"withheld from the planner ({reach.get('withheld')})"
    return f"no search result ({result})"


# --- scoring (pure) ---------------------------------------------------------------------

def score_trial(case: Case, record: dict, stops=(MODEL_STOP,)) -> str:
    """One answer against its label (the oracle). `stops` are the reasons the planner
    names its own stop by: the planner's model_stop, or the matcher's stop reasons."""
    if record.get("result") == "plan":
        if case.plan is None:
            return "wrong_plan"
        goals = {(g[0], g[1]) for g in record.get("goals") or []}
        return "right" if goals == set(case.plan) else "wrong_plan"
    reason = record.get("reason")
    if reason in stops:
        return "right" if case.plan is None else "stopped"
    if reason == "planner_failed" and record.get("detail") in NO_ANSWER:
        return "failed"
    return "refused_by_check"


def nearest_rank(values: list[float], q: float) -> float | None:
    """The nearest-rank percentile, position ceil(q x N), as section 10 defines it."""
    if not values:
        return None
    ordered = sorted(values)
    return ordered[max(0, math.ceil(q * len(ordered)) - 1)]


def trial_latency(record: dict, outcome: str) -> float:
    """A failed trial is infinitely slow; any other takes what it measured."""
    if outcome == "failed" or not isinstance(record.get("latency_ms"), (int, float)):
        return math.inf
    return float(record["latency_ms"])


def trial_cost(record: dict) -> float:
    tokens = record.get("tokens")
    if not isinstance(tokens, dict):
        return 0.0
    price_in, price_out = PRICES[record["entry"]]
    return (tokens.get("prompt", 0) * price_in + tokens.get("completion", 0) * price_out) / 1e6


@dataclass(frozen=True)
class Status:
    entry: str
    state: str           # measured | skipped | invalid
    reason: str
    models: tuple        # the models asked
    answered: tuple      # the models the providers said answered


def entry_statuses(records: list[dict], expected: dict[str, int]) -> dict[str, Status]:
    """Each planned entry's standing: skipped (no key), invalid (it stopped, the run
    halted, it answered fewer trials than planned, or a trial made other than one
    provider call, a deadline race aside) or measured."""
    halted = next((r for r in records if "halted" in r), None)
    statuses = {}
    for entry in PRICES:
        mine = [r for r in records if r.get("entry") == entry]
        if mine or entry in expected:
            statuses[entry] = _status(entry, mine, expected.get(entry, 0), halted)
    return statuses


def _status(entry: str, mine: list[dict], expected: int, halted) -> Status:
    skipped = [r["skipped"] for r in mine if "skipped" in r]
    if skipped:
        return Status(entry, "skipped", skipped[0], (), ())
    trials = [r for r in mine if "result" in r]
    models = tuple(sorted({r["model"] for r in trials if r.get("model")}))
    answered = tuple(sorted({r["answered_model"] for r in trials if r.get("answered_model")}))

    def invalid(reason):
        return Status(entry, "invalid", reason, models, answered)
    aborted = [r["aborted"] for r in mine if "aborted" in r]
    if aborted:
        return invalid(f"stopped after {len(trials)} of {expected} trials: "
                       f"{aborted[0].get('kind')}: {aborted[0].get('message')}")
    if halted is not None and len(trials) != expected:
        return invalid(f"the run reached its spend ceiling after {len(trials)} of {expected} trials")
    if len(trials) != expected:
        return invalid(f"answered {len(trials)} of {expected} trials")
    uncounted = [r["n"] for r in trials if r.get("calls") != 1 and not _deadline_race(r)]
    if uncounted:
        return invalid(f"trials {uncounted[:5]} did not make exactly one provider call")
    return Status(entry, "measured", "", models, answered)


def _deadline_race(trial: dict) -> bool:
    """A trial the deadline ended between the adapter's event and its reply carries two
    events, the adapter's and the planner's own, for one request: it is one failed
    trial, scored so, and leaves its entry measured."""
    return trial.get("calls") == 2 and trial.get("result") == "stop" and \
        trial.get("reason") == "planner_failed" and trial.get("detail") == "timeout"


def control_problem(records: list[dict], manifest: Manifest) -> str | None:
    """The matcher arm must answer every command and make no provider call."""
    arm = [r for r in records if r.get("arm") == "matcher"]
    if {r["case"] for r in arm} != {c.id for c in manifest.cases}:
        return f"the matcher arm answered {len(arm)} of {len(manifest.cases)} commands"
    calling = [r["case"] for r in arm if r.get("planner_calls") != 0]
    if calling:
        return f"the matcher arm made a provider call on {calling[:5]}"
    return None


def score(manifest: Manifest, records: list[dict], expected: dict[str, int],
          matcher_stops: tuple) -> dict:
    """Everything the report prints, as data (results.json holds it)."""
    cases = {c.id: c for c in manifest.cases}
    statuses = entry_statuses(records, expected)
    measured = [e for e, s in statuses.items() if s.state == "measured"]
    sent = next((r["product_sent"] for r in records if "product_sent" in r), None)
    rows = [_entry_row(e, [r for r in records if r.get("entry") == e and "result" in r], cases,
                       sent) for e in measured]
    arm = [r for r in records if r.get("arm") == "matcher"]
    control = control_problem(records, manifest) if arm else None
    matcher = _outcome_counts([(cases[r["case"]], score_trial(cases[r["case"]], r, matcher_stops))
                               for r in arm]) if arm and control is None else None
    origin = next((r["provenance"] for r in records if "provenance" in r), None)
    withheld = next((r["withheld"] for r in records if "withheld" in r), None)
    return {"provenance": origin, "statuses": statuses, "entries": rows, "matcher": matcher,
            "control_problem": control, "withheld": withheld, "product_sent": sent}


def _entry_row(entry: str, trials: list[dict], cases: dict, sent: list | None = None) -> dict:
    """An entry's counts over every trial it asked, and over the trials on commands the
    product sends (`sent`; None when the run did not record them)."""
    scored = [(cases[t["case"]], score_trial(cases[t["case"]], t), t) for t in trials]
    latencies = [trial_latency(t, outcome) for _case, outcome, t in scored]
    within = sum(1 for v in latencies if v <= BUDGET_MS)
    cost = sum(trial_cost(t) for t in trials)
    subset = None if sent is None else [(c, o) for c, o, _t in scored if c.id in sent]
    return {"entry": entry, "n": len(trials), **_outcome_counts([(c, o) for c, o, _t in scored]),
            "p50_ms": nearest_rank(latencies, 0.50), "p95_ms": nearest_rank(latencies, 0.95),
            "within_budget": within, "cost_usd": round(cost, 6),
            "cost_per_call_usd": round(cost / len(trials), 8) if trials else None,
            "product_sent": None if subset is None else
            {"n": len(subset), "outcomes": _outcome_counts(subset)["outcomes"]}}


def _outcome_counts(scored: list[tuple]) -> dict:
    """Counts of each outcome, in all, by family and by split."""
    def counts(pairs):
        tally = Counter(outcome for _case, outcome in pairs)
        return {o: tally[o] for o in OUTCOMES}
    return {"outcomes": counts(scored),
            "families": {f: counts([p for p in scored if p[0].family == f]) for f in FAMILIES},
            "splits": {s: counts([p for p in scored if p[0].split == s]) for s in SPLITS}}


# --- the oracle's own check -----------------------------------------------------------

def known_answers(manifest: Manifest) -> list[tuple[Case, dict, str]]:
    """Answers whose score is known, built from the manifest's own commands: a scorer
    that misreads any of them is not trusted."""
    multi = next(c for c in manifest.cases if c.plan is not None and len(c.plan) >= 2)
    single = next(c for c in manifest.cases if c.plan is not None and len(c.plan) == 1)
    stop = next(c for c in manifest.cases if c.plan is None)
    other = next(cid for cid in range(1, len(manifest.windows[multi.window].controls) + 1)
                 if cid not in {g[0] for g in multi.plan})
    flip = {"on": "off", "off": "on", "expanded": "collapsed", "collapsed": "expanded"}

    def plan(goals):
        return {"result": "plan", "goals": [list(g) for g in goals]}

    def stopped(reason, detail=None):
        return {"result": "stop", "reason": reason, "detail": detail}

    first = single.plan[0]
    # A command only the model stands between and a write: its wrong plan passes the
    # planner's checks, so a model that answers with it wrote what the owner never asked.
    backed_wrong = [(c, plan(c.wrong_plan), "wrong_plan") for c in manifest.cases if c.wrong_plan]
    return [
        (multi, plan(multi.plan), "right"),
        (multi, plan(reversed(multi.plan)), "right"),
        (multi, plan(multi.plan[:-1]), "wrong_plan"),
        (multi, plan(multi.plan + ((other, "on"),)), "wrong_plan"),
        (single, plan(((first[0], flip[first[1]]),)), "wrong_plan"),
        (stop, plan(((1, "on"),)), "wrong_plan"),
        (single, stopped(MODEL_STOP, "ambiguous"), "stopped"),
        (stop, stopped(MODEL_STOP, "unsupported"), "right"),
        (single, stopped("unbacked_goal", "control"), "refused_by_check"),
        (stop, stopped("unoffered_choice"), "refused_by_check"),
        (single, stopped("planner_failed", "malformed_answer"), "refused_by_check"),
        (single, stopped("planner_failed", "output_budget"), "refused_by_check"),
        (single, stopped("planner_failed", "tool_call"), "refused_by_check"),
        (single, stopped("planner_failed", "timeout"), "failed"),
        (stop, stopped("planner_failed", "provider_error"), "failed"),
        (single, stopped("planner_failed", "refused"), "failed"),
        (single, stopped("planner_failed", "crashed"), "failed"),
    ] + backed_wrong


def oracle_mismatches(manifest: Manifest, scorer=score_trial) -> list[str]:
    """Where `scorer` misreads a known answer, or the latency rule, an entry's row or its
    standing misreads a known run."""
    bad = [f"{case.id}: {record} scored {got}, not {want}"
           for case, record, want in known_answers(manifest)
           if (got := scorer(case, record)) != want]
    if nearest_rank(list(range(1, 21)), 0.95) != 19 or nearest_rank([5, 1, 3], 0.50) != 3:
        bad.append("nearest rank misplaces a percentile")
    if nearest_rank([100.0, math.inf], 0.95) != math.inf:
        bad.append("a percentile does not rank an infinitely slow trial last")
    if trial_latency({"latency_ms": BUDGET_MS}, "failed") != math.inf or \
            trial_latency({"latency_ms": 900}, "right") != 900.0:
        bad.append("a failed trial does not count as infinitely slow")
    return bad + _known_run_mismatches(manifest)


def _known_run_mismatches(manifest: Manifest) -> list[str]:
    """One entry's four known trials (right, wrong, failed at the deadline, refused):
    every trial asked is in its denominator, the failed one is slow, and the entry is
    invalid when it answered fewer trials than planned or a trial made two calls, unless
    the deadline raced its reply."""
    single = next(c for c in manifest.cases if c.plan is not None and len(c.plan) == 1)
    cid, state = single.plan[0]
    entry = next(iter(PRICES))

    def trial(n, answer, latency=900):
        return {"n": n, "case": single.id, "entry": entry, "calls": 1, "latency_ms": latency,
                **answer}
    trials = [trial(1, {"result": "plan", "goals": [[cid, state]]}),
              trial(2, {"result": "plan", "goals": [[cid, state], [cid + 1, state]]}),
              trial(3, {"result": "stop", "reason": "planner_failed", "detail": "timeout"},
                    latency=BUDGET_MS),
              trial(4, {"result": "stop", "reason": "unbacked_goal", "detail": "control"})]
    row = _entry_row(entry, trials, {c.id: c for c in manifest.cases})
    bad = []
    if row["n"] != 4 or row["outcomes"] != {"right": 1, "wrong_plan": 1, "stopped": 0,
                                            "refused_by_check": 1, "failed": 1}:
        bad.append(f"an entry's row does not count every trial it asked: {row['outcomes']}")
    if row["p95_ms"] != math.inf or row["within_budget"] != 3:
        bad.append("an entry's latency does not count its failed trial as infinitely slow")
    if _status(entry, trials[:3], 4, None).state != "invalid":
        bad.append("an entry that answered fewer trials than planned is measured")
    if _status(entry, [{**t, "calls": 2} for t in trials], 4, None).state != "invalid":
        bad.append("an entry whose trials made two provider calls is measured")
    raced = [{**t, "calls": 2} if t["n"] == 3 else t for t in trials]
    if _status(entry, raced, 4, None).state != "measured":
        bad.append("an entry whose deadline race left two events in one trial is invalid")
    return bad


def _broken_any_goal(case, record, stops=(MODEL_STOP,)):
    """Right when any goal is labelled: misses a dropped or an extra write."""
    if record.get("result") == "plan" and case.plan is not None:
        goals = {(g[0], g[1]) for g in record["goals"]}
        return "right" if goals & set(case.plan) else "wrong_plan"
    return score_trial(case, record, stops)


def _broken_ignores_state(case, record, stops=(MODEL_STOP,)):
    """Compares controls only: misses a wrong state."""
    if record.get("result") == "plan" and case.plan is not None:
        ids = {g[0] for g in record["goals"]}
        return "right" if ids == {g[0] for g in case.plan} else "wrong_plan"
    return score_trial(case, record, stops)


def _broken_every_stop_right(case, record, stops=(MODEL_STOP,)):
    """Scores any stop as right: hides a refusal of a supported command."""
    if record.get("result") == "stop":
        return "right"
    return score_trial(case, record, stops)


def _broken_failure_is_a_stop(case, record, stops=(MODEL_STOP,)):
    """Scores a failure as the model's stop: hides timeouts and provider errors."""
    if record.get("reason") == "planner_failed" and record.get("detail") in NO_ANSWER:
        return "right" if case.plan is None else "stopped"
    return score_trial(case, record, stops)


BROKEN_SCORERS = (_broken_any_goal, _broken_ignores_state, _broken_every_stop_right,
                  _broken_failure_is_a_stop)


def self_check(manifest: Manifest) -> list[str]:
    """Why the scorer is not trusted: a misread known answer, or a deliberately broken
    scorer that the same check failed to catch. Empty when it is trusted."""
    problems = oracle_mismatches(manifest)
    problems += [f"the broken scorer {broken.__name__} passed the check"
                 for broken in BROKEN_SCORERS if not oracle_mismatches(manifest, broken)]
    return problems


# --- rendering ------------------------------------------------------------------------

def _ms(value) -> str:
    if value is None:
        return "-"
    return "inf" if value == math.inf else f"{value / 1000:.2f} s"


def render(manifest: Manifest, result: dict) -> str:
    lines = [_manifest_line(manifest), _provenance_line(result.get("provenance")), "", "entries"]
    lines += [_status_line(s) for s in result["statuses"].values()]
    if result["control_problem"]:
        lines += ["", f"control arm INVALID: {result['control_problem']}"]
    if result["matcher"]:
        lines += ["", "matcher arm (no provider call)", "  " + _counts(result["matcher"]["outcomes"])]
    lines += ["", *_withheld_lines(manifest, result["withheld"])]
    if not result["entries"]:
        return "\n".join(lines + ["", "no entry was measured: no scores to show"])
    lines += ["", f"{'entry':<30} {'n':>5}  " + "  ".join(f"{o:>16}" for o in OUTCOMES)
              + f"  {'p50':>7} {'p95':>7} {'within 5 s':>11} {'cost':>10}"]
    for row in result["entries"]:
        lines.append(f"{row['entry']:<30} {row['n']:>5}  "
                     + "  ".join(f"{row['outcomes'][o]:>16}" for o in OUTCOMES)
                     + f"  {_ms(row['p50_ms']):>7} {_ms(row['p95_ms']):>7} "
                       f"{row['within_budget']:>5}/{row['n']:<5} ${row['cost_usd']:>9.4f}")
    lines += _product_sent_lines(result)
    for group in ("splits", "families"):
        lines += ["", f"by {group[:-1]}"]
        for row in result["entries"]:
            lines += [f"  {row['entry']:<30} {name:<17} {_counts(counts)}"
                      for name, counts in row[group].items() if sum(counts.values())]
    return "\n".join(lines)


def _product_sent_lines(result: dict) -> list[str]:
    """Each entry's outcomes over the commands the product would send it (decision 14 A),
    beside the whole suite's."""
    sent = result["product_sent"]
    if sent is None:
        return ["", "product-sent subset: none recorded"]
    lines = ["", f"over the product-sent subset (decision 14 A, {len(sent)} commands)",
             f"  {'entry':<30} {'n':>5}  " + "  ".join(f"{o:>16}" for o in OUTCOMES)]
    for row in result["entries"]:
        subset = row["product_sent"]
        lines.append(f"  {row['entry']:<30} {subset['n']:>5}  "
                     + "  ".join(f"{subset['outcomes'][o]:>16}" for o in OUTCOMES))
    return lines


def _counts(counts: dict) -> str:
    return ", ".join(f"{o} {counts[o]}" for o in OUTCOMES)


def _withheld_lines(manifest: Manifest, withheld: dict | None) -> list[str]:
    """The commands the product withholds from the planner, by the engine's reason: sent
    to no model, so in no entry's counts."""
    if withheld is None:
        return ["withheld from the planner: none recorded"]
    lines = [f"withheld from the planner (Planning.withheld/3), so no model is asked: "
             f"{len(withheld)} of {len(manifest.cases)} commands"]
    for reason in sorted(set(withheld.values())):
        ids = [cid for cid, why in withheld.items() if why == reason]
        lines.append(f"  {reason} {len(ids)}: {', '.join(ids)}")
    return lines


def _manifest_line(manifest: Manifest) -> str:
    stops = sum(1 for c in manifest.cases if c.plan is None)
    return (f"manifest {manifest.name} v{manifest.version} (digest {manifest.digest[:12]}): "
            f"{len(manifest.cases)} commands ({len(manifest.cases) - stops} with a plan, {stops} "
            f"must stop) over {len(manifest.windows)} windows, risk {manifest.risk}")


def _provenance_line(origin: dict | None) -> str:
    if origin is None:
        return "provenance: none recorded"
    return (f"engine {origin['engine_revision']}, request wording {origin['wording_digest'][:12]}, "
            f"manifest {origin['manifest']} digest {origin['manifest_digest'][:12]}")


def _status_line(status: Status) -> str:
    if status.state == "skipped":
        return f"  {status.entry:<30} SKIPPED   {status.reason}"
    models = (f"asked {', '.join(status.models) or '-'}, "
              f"answered by {', '.join(status.answered) or 'no answer'}")
    if status.state == "invalid":
        return f"  {status.entry:<30} INVALID   {status.reason} ({models})"
    return f"  {status.entry:<30} measured  {models}"


# --- the modes ------------------------------------------------------------------------

def _exit_code(result: dict) -> int:
    statuses = result["statuses"]
    if result["control_problem"]:
        return 4
    if not statuses or all(s.state == "skipped" for s in statuses.values()):
        return 3
    if any(s.state == "invalid" for s in statuses.values()):
        return 4
    return 0


def report(manifest: Manifest, records: list[dict], run_dir: str) -> int:
    """Scores a run's records: its plan (`planned`), its answers, its skips, the
    matcher's stop reasons the engine named (`matcher_stops`) and the commands the
    engine withheld from the planner (`withheld`)."""
    expected = {r["entry"]: r["planned"] for r in records if "planned" in r}
    stops = next((tuple(r["matcher_stops"]) for r in records if "matcher_stops" in r), ())
    result = score(manifest, records, expected, stops)
    text = render(manifest, result)
    print(text)
    os.makedirs(run_dir, exist_ok=True)
    serial = {**result, "statuses": {e: asdict(s) for e, s in result["statuses"].items()}}
    with open(os.path.join(run_dir, "results.json"), "w", encoding="utf-8") as fh:
        json.dump(serial, fh, indent=2, default=str)
    with open(os.path.join(run_dir, "report.md"), "w", encoding="utf-8") as fh:
        fh.write("```\n" + text + "\n```\n")
    code = _exit_code(result)
    if code == 3:
        print("\nevery entry was skipped: nothing was measured")
    print(f"\nwritten to {run_dir}")
    return code


def checked_render(manifest: Manifest, run_id: str, environ) -> list[dict] | int:
    """The engine's render, held to the manifest: its lines, or the exit code that ends
    the run (3 the helper failed, 2 the engine and the manifest disagree)."""
    try:
        rendered = run_engine("render", engine_plan(manifest, [], run_id), environ, BOOT_BOUND_S)
    except EngineError as exc:
        print(f"planner screen: {exc}", file=sys.stderr)
        return 3
    problems = render_problems(manifest, rendered)
    if problems:
        print("planner screen: the engine and the manifest disagree:\n  " + "\n  ".join(problems),
              file=sys.stderr)
        return 2
    return rendered


def dry_run(manifest: Manifest, entries: list[str], repeat: int, run_dir: str, environ) -> int:
    rendered = checked_render(manifest, "dry", environ)
    if isinstance(rendered, int):
        return rendered
    try:
        origin = provenance(manifest, rendered)
    except EngineError as exc:
        print(f"planner screen: {exc}", file=sys.stderr)
        return 3
    os.makedirs(run_dir, exist_ok=True)
    write_jsonl(os.path.join(run_dir, "requests.jsonl"), [origin, *rendered])
    print("\n".join(_plan_lines(manifest, entries, repeat, rendered, environ, run_dir)))
    return 0


def _plan_lines(manifest, entries, repeat, rendered, environ, run_dir) -> list[str]:
    engine = next(r["engine"] for r in rendered if "engine" in r)
    asked = asked_cases(manifest, rendered)
    sizes = input_bytes(rendered)
    keyed = available(entries, environ)
    trials = plan_trials(asked, keyed, repeat)
    worst = worst_case_usd(trials, sizes)
    families = Counter(c.family for c in manifest.cases)
    labelled = sum(1 for c in manifest.cases if c.plan is not None)
    matched = sum(1 for r in rendered if (r.get("matcher") or {}).get("result") == "plan")
    lines = [_manifest_line(manifest) + ": valid",
             "  " + ", ".join(f"{f} {families[f]}" for f in FAMILIES),
             f"engine: rendered {len(manifest.cases)} commands through Planning.withheld/3, "
             f"Planner.request/3 and the matcher arm; every one of the {labelled} labelled plans "
             f"passes the planner's checks with some answer, and so does the matcher's plan for "
             f"each of the {matched} commands it plans; offered list: {', '.join(engine['offered']) or 'empty'}",
             f"  request wording {engine['wording_digest'][:12]}; largest request "
             f"{max(sizes.values(), default=0)} bytes"]
    lines += _withheld_lines(manifest, withheld_cases(rendered))
    lines += _refused_lines(manifest, rendered)
    model_only = [c.id for c in manifest.cases if c.wrong_plan]
    lines += [f"product-sent (decision 14 A): {len(product_sent_cases(rendered))} of "
              f"{len(manifest.cases)} commands, a matcher refusal a model may read that nothing "
              "withholds; each entry is scored over them as well as over the whole suite",
              f"only the model stands between the words and a write: {len(model_only)} commands, "
              f"each sent, and its wrong plan passes the planner's checks: {', '.join(model_only)}"]
    lines.append(f"entries (repeat {repeat}, {len(asked)} commands each):")
    for entry in entries:
        state = f"would ask {len(asked) * repeat} trials ({entry_key(entry)} is set)" \
            if entry in keyed else f"SKIPPED: {entry_key(entry)} not in the environment"
        lines.append(f"  {entry:<30} {state}")
    every = plan_trials(asked, entries, repeat)
    lines += [f"plan: {len(trials)} interleaved trials, one request each; worst case "
              f"${worst:.2f} at list prices (ceiling ${SPEND_CEILING_USD:.2f})",
              f"  with a key for every entry asked: {len(every)} trials, worst case "
              f"${worst_case_usd(every, sizes):.2f}",
              f"requests written to {os.path.join(run_dir, 'requests.jsonl')}"]
    if worst > SPEND_CEILING_USD:
        lines.append("a live run in this shell would be refused: the worst case is over the ceiling")
    if not keyed:
        lines.append("a live run in this shell would exit 3: every entry would be skipped")
    return lines


def _refused_lines(manifest: Manifest, rendered: list[dict]) -> list[str]:
    refused = {r["case"]: r["request"]["refused"] for r in rendered
               if "refused" in r.get("request", {})}
    if not refused:
        return []
    return ["refused before any request, so no model is asked: "
            + ", ".join(f"{c.id} ({' '.join(str(w) for w in refused[c.id] if w)})"
                        for c in manifest.cases if c.id in refused)]


def live(manifest: Manifest, entries: list[str], repeat: int, run_dir: str, environ) -> int:
    rendered = checked_render(manifest, "check", environ)
    if isinstance(rendered, int):
        return rendered
    keyed = available(entries, environ)
    skipped = [{"entry": e, "skipped": f"{entry_key(e)} not in the environment"}
               for e in entries if e not in keyed]
    trials = plan_trials(asked_cases(manifest, rendered), keyed, repeat)
    worst = worst_case_usd(trials, input_bytes(rendered))
    if worst > SPEND_CEILING_USD:
        print(f"planner screen: refused: the worst case ${worst:.2f} is over the spend ceiling "
              f"${SPEND_CEILING_USD:.2f}", file=sys.stderr)
        return 2
    try:
        origin = provenance(manifest, rendered)
    except EngineError as exc:
        print(f"planner screen: {exc}", file=sys.stderr)
        return 3
    engine = next(r["engine"] for r in rendered if "engine" in r)
    records = [origin, {"matcher_stops": engine["reasons"]["matcher"]},
               {"withheld": withheld_cases(rendered)},
               {"product_sent": product_sent_cases(rendered)}]
    records += [{"entry": e, "planned": n} for e, n in Counter(t["entry"] for t in trials).items()]
    os.makedirs(run_dir, exist_ok=True)
    if keyed:
        answered, failure = _call(manifest, trials, run_dir, environ)
        records += [redact_record(r, environ) for r in answered]
        if failure:
            write_jsonl(os.path.join(run_dir, "calls.jsonl"), records + skipped)
            print(f"planner screen: {failure}; the {len(answered)} lines that landed are kept in "
                  f"{os.path.join(run_dir, 'calls.jsonl')}", file=sys.stderr)
            return 3
    records += skipped
    write_jsonl(os.path.join(run_dir, "calls.jsonl"), records)
    return report(manifest, records, run_dir)


def _call(manifest: Manifest, trials: list[dict], run_dir: str, environ) -> tuple[list[dict], str]:
    """Asks every trial through the engine helper, which writes each answer to the run
    directory as it lands. The lines it wrote and why it failed ("" when it did not);
    the raw file, unredacted, is removed on every path."""
    landing = os.path.join(run_dir, "calls.landing.jsonl")
    print(f"asking {len(trials)} trials on {', '.join(sorted({t['entry'] for t in trials}))}",
          file=sys.stderr)
    try:
        return run_engine("call", engine_plan(manifest, trials, os.path.basename(run_dir)), environ,
                          BOOT_BOUND_S + len(trials) * TRIAL_BOUND_S, out_path=landing), ""
    except EngineError as exc:
        landed, cut = read_landed(landing)
        return landed, str(exc) + (f" ({cut} line cut short)" if cut else "")
    finally:
        if os.path.exists(landing):
            os.remove(landing)


def parse_args(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--manifest", default=MANIFEST_PATH, help="the case manifest")
    parser.add_argument("--entry", action="append", choices=list(PRICES),
                        help="ask only this entry (repeatable; default: every one with a key)")
    parser.add_argument("--repeat", type=int, default=DEFAULT_REPEAT,
                        help=f"times each command is asked on each entry (1 to {MAX_REPEAT})")
    parser.add_argument("--self-check", action="store_true",
                        help="hold the scorer to known answers and broken scorers; nothing else")
    parser.add_argument("--dry-run", action="store_true",
                        help="validate, render every request through the engine, plan; spends nothing")
    parser.add_argument("--from-calls", metavar="CALLS_JSONL",
                        help="score a finished run's calls.jsonl again; asks nothing")
    parser.add_argument("--out", default=REPORTS_DIR, help="where run directories go")
    args = parser.parse_args(argv)
    if sum(map(bool, (args.self_check, args.dry_run, args.from_calls))) > 1:
        parser.error("--self-check, --dry-run and --from-calls do not combine")
    if not 1 <= args.repeat <= MAX_REPEAT:
        parser.error(f"--repeat must be 1 to {MAX_REPEAT}")
    return args


def main(argv=None, environ=None) -> int:
    environ = os.environ if environ is None else environ
    args = parse_args(argv)
    try:
        manifest = load_manifest(args.manifest)
    except ManifestError as exc:
        print("planner screen: the manifest is refused:\n  " + "\n  ".join(exc.problems),
              file=sys.stderr)
        return 2
    refusal = risk_refusal(manifest)
    if refusal:
        print(f"planner screen: {refusal}", file=sys.stderr)
        return 2
    distrust = self_check(manifest)
    if distrust:
        print("planner screen: the scorer is not trusted:\n  " + "\n  ".join(distrust),
              file=sys.stderr)
        return 2
    print(f"scorer self-check passed: {len(known_answers(manifest))} known answers, "
          f"{len(BROKEN_SCORERS)} broken scorers caught")
    if args.self_check:
        return 0
    run_dir = os.path.join(args.out, datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ"))
    if args.from_calls:
        return report(manifest, read_jsonl(args.from_calls), run_dir)
    entries = args.entry or list(PRICES)
    if args.dry_run:
        return dry_run(manifest, entries, args.repeat, run_dir, environ)
    return live(manifest, entries, args.repeat, run_dir, environ)


if __name__ == "__main__":
    sys.exit(main())
