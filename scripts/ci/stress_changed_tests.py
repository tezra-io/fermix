#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Repeat the test files a change adds or edits, with every core busy, until one fails.

A flaky test is usually written with its feature and passes that change's CI,
because it fails only a few percent of the time; a month later it fails an
unrelated PR. This runs the change's own test files up to `REPEATS` times under
CPU load (one `yes` per core), so the change that wrote a flaky test is the one
that sees it. Each run is one `mix test` per app, since from the umbrella root
a file path runs only in its own app, and each run draws a fresh seed and
writes its own log, so a step killed mid-run still leaves every finished run on
disk. The load starts when a run's tests start and stops when the run ends:
Mix's start and the app's boot, which every run repeats, take about a minute
under load and a few seconds without it.

An app with more than `RUN_FILES` changed files runs them `RUN_FILES` at a
time, its runs cycling through those chunks, and each chunk gets the repeats a
whole app would. A small chunk keeps a cut run cheap: only its own files are
left unproven. The files of every chunk that never finished a run are named.

Runs go round-robin, every app once per round and the app with the fewest files
first, so a slow app cannot starve the rest of their first run under load.
`--budget-s` bounds the wall clock from the first run: an app's next run starts
only when its previous run's duration still fits what is left, and a first run,
with nothing measured, starts while any budget is left. How long a run takes is
only a guess, since chunks differ: 15 fermix_core files took 138 s and the next
15 more than 690 s. So `--limit-s`, also counted from the first run, ends the
run then going, and the script reports what did finish before the step timeout
could kill it. An app that finished a run passes, with a notice naming how many
it had if the budget or the limit stopped it short. An app that finished none
fails the step: its files were not stressed, and that is not a pass. So does a
cut run in which a test had already failed.

The base is the commit to diff against: the PR's base SHA, or the push's
`before`. A missing, all-zero or unreachable base skips with a notice, since
there is then no change to name.
"""

from __future__ import annotations

import argparse
import contextlib
import os
import re
import subprocess
import sys
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable, Iterator

from mix_test_retry import (
    Failure,
    LimitReached,
    clean,
    escape,
    is_seed_line,
    is_summary,
    parse_run,
    parse_summary,
    run_teed,
)

REPEATS = 20
MANY_FILES = 30
REPEATS_WHEN_MANY = 5
RUN_FILES = 5
PASSED = "passed"
FAILED = "failed"
NO_TESTS = "ran no tests"
BUDGET = "budget"
CUT = "cut"
_TEST_FILE = re.compile(r"^apps/(\w+)/test/.+_test\.exs$")


@dataclass
class AppStress:
    app: str
    files: list[str] = field(default_factory=list)
    # Runs that ended on their own; one the limit cut is not among them.
    runs: int = 0
    last_s: float | None = None
    # Empty while the app still repeats; FAILED, NO_TESTS, BUDGET or CUT once it stops early.
    stopped: str = ""

    @property
    def chunks(self) -> list[list[str]]:
        """The files one run takes, in order: at most `RUN_FILES` each."""
        return [self.files[i : i + RUN_FILES] for i in range(0, len(self.files), RUN_FILES)]


def planned_runs(state: AppStress, repeats: int) -> int:
    return repeats * len(state.chunks)


def run_files(state: AppStress) -> list[str]:
    """The chunk the app's next run takes: every chunk runs once before any runs twice."""
    chunks = state.chunks
    return chunks[state.runs % len(chunks)]


def unstressed_files(state: AppStress) -> list[str]:
    """The files of every chunk that never finished a run."""
    return [path for chunk in state.chunks[state.runs :] for path in chunk]


def changed_test_files(base: str) -> tuple[list[str], str]:
    """Test files added, modified or renamed since `base`, or why there is nothing to compare."""
    if not base or set(base) == {"0"}:
        return [], "no base commit (a new branch or a manual run)"
    probe = subprocess.run(["git", "cat-file", "-e", f"{base}^{{commit}}"], capture_output=True)
    if probe.returncode != 0:
        return [], f"base {base} is not in this checkout's history (a force push?)"
    diff = subprocess.run(
        ["git", "diff", "--name-only", "--diff-filter=AMR", base, "HEAD"],
        capture_output=True,
        text=True,
        check=True,
    )
    return [path for path in diff.stdout.splitlines() if _TEST_FILE.match(path)], ""


def by_app(paths: list[str]) -> dict[str, list[str]]:
    """Each app's files, the app with the fewest first: one long first run never costs the others theirs."""
    grouped: dict[str, list[str]] = {}
    for path in sorted(paths):
        match = _TEST_FILE.match(path)
        assert match, f"not an app test file: {path}"
        grouped.setdefault(match.group(1), []).append(path)
    return dict(sorted(grouped.items(), key=lambda item: (len(item[1]), item[0])))


def repeats_for(file_count: int) -> int:
    return REPEATS_WHEN_MANY if file_count > MANY_FILES else REPEATS


def tests_ran(text: str) -> int:
    return sum(parse_summary(line)[0] for line in map(clean, text.splitlines()) if is_summary(line))


def fits(last_s: float | None, elapsed_s: float, budget_s: float) -> bool:
    """Whether an app's next run may start: one as long as its previous run must end inside the budget."""
    assert budget_s > 0 and elapsed_s >= 0, (budget_s, elapsed_s)
    if last_s is None:
        return elapsed_s < budget_s
    assert last_s >= 0, last_s
    return elapsed_s + last_s <= budget_s


RunOnce = Callable[[AppStress], str]


def round_robin(
    apps: dict[str, list[str]], repeats: int, budget_s: float, run_once: RunOnce, clock: Callable[[], float]
) -> list[AppStress]:
    """Rounds of every still-repeating app once while its next run fits, until each chunk ran `repeats` times."""
    assert repeats >= 1 and budget_s > 0, (repeats, budget_s)
    states = [AppStress(app, files) for app, files in apps.items()]
    start = clock()
    for _ in range(max((planned_runs(s, repeats) for s in states), default=0)):
        for state in [s for s in states if not s.stopped and s.runs < planned_runs(s, repeats)]:
            _take_turn(state, clock() - start, budget_s, run_once, clock)
    return states


def _take_turn(state: AppStress, elapsed_s: float, budget_s: float, run_once: RunOnce, clock: Callable[[], float]):
    if not fits(state.last_s, elapsed_s, budget_s):
        state.stopped = BUDGET
        return
    began = clock()
    outcome = run_once(state)
    if outcome == CUT:
        state.stopped = CUT
        return
    state.runs += 1
    state.last_s = clock() - began
    if outcome != PASSED:
        state.stopped = outcome


def failure_annotation(failure: Failure, number: int, seed: str) -> str:
    where = f"{failure.path}:{failure.line}" if failure.path else failure.app
    message = (
        f'{failure.module} {failure.kind} "{failure.name}" ({where}) failed when its file was '
        f"repeated under CPU load (run {number}, seed {seed}). See AGENTS.md, Tests under load."
    )
    props = [f"title={escape('Flaky under load', prop=True)}"]
    if failure.path:
        props = [f"file={escape(failure.path, prop=True)}", f"line={failure.line}", *props]
    return f"::error {','.join(props)}::{escape(message)}"


def run_once(state: AppStress, repeats: int, log_dir: Path, limit_s: float) -> str:
    """One `mix test` of the app's files into its own log, killed after `limit_s`.

    A run that executes no test is a visible warning.
    """
    number = state.runs + 1
    log = log_dir / f"stress-{state.app}-{number}.log"
    files = run_files(state)
    command = ["mix", "test", "--warnings-as-errors", "--max-failures", "1", *files]
    planned = planned_runs(state, repeats)
    print(
        f"\n== {state.app}: {len(files)} of {len(state.files)} file(s), run {number} of up to {planned} under load ==",
        flush=True,
    )
    cut = False
    code = 0
    try:
        with load_from_first_test() as on_line:
            code = run_teed(command, log, on_line, limit_s)
    except LimitReached as reached:
        cut = True
        print(f"\n== {state.app}: run {number} cut, {reached} ==", flush=True)
    text = log.read_text(errors="replace")
    run = parse_run(text, state.app)
    for failure in run.failures:
        print(failure_annotation(failure, number, run.seed), flush=True)
    if code != 0 and not run.failures:
        print(f"::error title=Stress run failed::{escape(state.app)}: exit {code} with no failed test named; see the log", flush=True)
    if code != 0 or run.failures:
        return FAILED
    if cut:
        return CUT
    if tests_ran(text) == 0:
        print(f"::warning title=Stress ran no tests::{escape(state.app)}: {escape(' '.join(files))}", flush=True)
        return NO_TESTS
    return PASSED


def describe(state: AppStress, repeats: int) -> str:
    """One summary line: how many runs the app had under load, and why it stopped."""
    planned = planned_runs(state, repeats)
    if state.stopped == FAILED:
        return f"{state.app}: failed on run {state.runs} of {planned}"
    if state.stopped == NO_TESTS:
        return f"{state.app}: ran no tests"
    if state.stopped == BUDGET and state.runs == 0:
        return f"{state.app}: never ran; the budget was spent before its first run"
    if state.stopped == CUT and state.runs == 0:
        return f"{state.app}: finished no run; the time limit cut its first"
    stopped = {
        BUDGET: ", then the budget stopped it",
        CUT: f", then the time limit cut run {state.runs + 1}",
    }.get(state.stopped, "")
    return f"{state.app}: {state.runs} of {planned} runs passed{stopped}"


def stop_annotation(state: AppStress, repeats: int, budget_s: float) -> str:
    """The annotation for an app the budget or the time limit stopped short of `repeats`, else empty."""
    if state.stopped not in (BUDGET, CUT):
        return ""
    if state.runs == 0:
        return unproven_annotation(state, budget_s)
    title, why = {
        BUDGET: (
            "Stress budget reached",
            f"another would not fit the {budget_s:g} s budget (its last run took {state.last_s:.0f} s)",
        ),
        CUT: ("Stress run cut", f"run {state.runs + 1} was still going at the time limit"),
    }[state.stopped]
    message = f"{state.app}: {state.runs} of {planned_runs(state, repeats)} runs under load passed; {why}."
    unstressed = unstressed_files(state)
    if unstressed:
        message += (
            f" {len(unstressed)} of its {len(state.files)} changed test files never finished a run under load; "
            "the step log lists them."
        )
    return f"::notice title={escape(title, prop=True)}::{escape(message)}"


def unproven_annotation(state: AppStress, budget_s: float) -> str:
    """The error for an app that finished no run at all."""
    title, message = {
        BUDGET: (
            "Stress budget spent",
            f"{state.app} never ran under load: the first runs of the apps before it spent the {budget_s:g} s "
            f"budget, so its {len(state.files)} changed test file(s) were not stressed.",
        ),
        CUT: (
            "Stress run cut",
            f"{state.app} never finished a run under load: its first was still going at the time limit, "
            f"so its {len(state.files)} changed test file(s) are not proven.",
        ),
    }[state.stopped]
    return f"::error title={escape(title, prop=True)}::{escape(message)}"


def exit_status(states: list[AppStress]) -> int:
    return 1 if any(s.stopped == FAILED or s.runs == 0 for s in states) else 0


def report(states: list[AppStress], repeats: int, budget_s: float, elapsed_s: float) -> int:
    print(f"\n== Stress under load: {elapsed_s:.0f} s of the {budget_s:g} s budget ==", flush=True)
    for state in states:
        print(describe(state, repeats), flush=True)
    for state in states:
        for path in unstressed_files(state):
            print(f"not stressed: {path}", flush=True)
    for state in states:
        annotation = stop_annotation(state, repeats, budget_s)
        if annotation:
            print(annotation, flush=True)
    return exit_status(states)


def start_burners() -> list[subprocess.Popen]:
    return [subprocess.Popen(["yes"], stdout=subprocess.DEVNULL) for _ in range(os.cpu_count() or 1)]


def stop(burners: list[subprocess.Popen]) -> None:
    for burner in burners:
        burner.kill()
    for burner in burners:
        burner.wait()


@contextlib.contextmanager
def load_from_first_test() -> Iterator[Callable[[str], None]]:
    """A line hook for one run that starts the burners at ExUnit's seed line; they stop when the block exits."""
    burners: list[subprocess.Popen] = []

    def on_line(line: str) -> None:
        if not burners and is_seed_line(line):
            burners.extend(start_burners())

    try:
        yield on_line
    finally:
        stop(burners)


def main(argv: list[str], clock: Callable[[], float] = time.monotonic) -> int:
    args = parse_args(argv)
    files, skipped = changed_test_files(args.base)
    if skipped:
        print(f"::notice title=Stress skipped::{escape(skipped)}", flush=True)
        return 0
    if not files:
        print("No test files changed; nothing to stress.", flush=True)
        return 0
    repeats = repeats_for(len(files))
    args.log_dir.mkdir(parents=True, exist_ok=True)
    start = clock()

    def run_within_limit(state: AppStress) -> str:
        return run_once(state, repeats, args.log_dir, args.limit_s - (clock() - start))

    states = round_robin(by_app(files), repeats, args.budget_s, run_within_limit, clock)
    return report(states, repeats, args.budget_s, clock() - start)


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.add_argument("--base", default="", help="commit to diff against (PR base SHA or push `before`)")
    parser.add_argument("--log-dir", type=Path, required=True)
    parser.add_argument(
        "--budget-s",
        type=float,
        required=True,
        help="seconds after which no run starts",
    )
    parser.add_argument(
        "--limit-s",
        type=float,
        required=True,
        help="seconds after which the run then going is killed; keep it under the step timeout",
    )
    args = parser.parse_args(argv)
    if args.budget_s <= 0:
        parser.error("--budget-s must be positive")
    if args.limit_s <= args.budget_s:
        parser.error("--limit-s must be longer than --budget-s")
    return args


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
