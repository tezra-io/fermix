#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Run the umbrella suite; rerun a few failed tests once and flag them as flaky.

The first run is the ordinary `mix test --warnings-as-errors`. When it fails
with at most `--max-flaky` failed tests and nothing else wrong, each failed test
reruns once on its own, selected in its file by its exact name. A `path:line`
cannot prove this: ExUnit resolves a line to the nearest test above it, which
can be a different test, and one line can generate several. If every rerun
executed its test and passed, the failures are flaky: each one becomes a
`::warning` annotation titled "Flaky test", a row in the job summary and an
entry in the flaky JSON, and the step passes.

Everything else stays red: a suite that aborted (warnings, compile errors), an
app whose suite never printed its summary, more failures than the cap, a
failure ExUnit did not name with a test location, a rerun that fails again,
and a rerun that skipped its test or selected none.

`mix test --failed` cannot do the rerun. From the umbrella root it runs zero
tests and exits 0, and one umbrella run records every app's failures in the
first app's manifest, so `mix do --app <app> test --failed` finds nothing for
any later app.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import select
import subprocess
import sys
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import IO, Callable, Iterator

MAX_FLAKY_DEFAULT = 5
ANNOTATION_TITLE = "Flaky test"

_PREFIX = re.compile(r"^(\d{4}-\d\d-\d\dT[\d:.]+Z )?(##\[(error|warning)\])?")
_SECTION = re.compile(r"^==> (\w+)\s*$")
_SEED = re.compile(r"Running ExUnit with seed: (\d+)")
_SUMMARY = re.compile(r"\b\d+ (?:doctests?|propert(?:y|ies)|tests?), .*\b\d+ failures?\b")
_COUNT = re.compile(r"(\d+) (doctests?|properties|property|tests?|failures?|invalid|skipped)\b")
_HEADER = re.compile(r"^\s+\d+\) (test|doctest|property) (.+) \(([\w.]+)\)\s*$")
_LOCATION = re.compile(r"^\s+((?:apps/\w+/)?test/\S+\.exs):(\d+)\s*$")
_ABORTED = (
    "Test suite aborted",
    "== Compilation error",
    "(CompileError)",
    "(SyntaxError)",
)


@dataclass
class Failure:
    app: str
    kind: str
    name: str
    module: str
    path: str = ""
    line: int = 0


@dataclass
class AppRun:
    started: bool = False
    ran: int | None = None
    failed: int = 0


@dataclass
class Run:
    apps: dict[str, AppRun] = field(default_factory=dict)
    failures: list[Failure] = field(default_factory=list)
    aborted: str = ""
    seed: str = ""


def is_summary(line: str) -> bool:
    return bool(_SUMMARY.search(line))


def is_seed_line(line: str) -> bool:
    """Whether `line` is ExUnit's seed line, printed as an app's tests start."""
    return bool(_SEED.search(line))


def clean(line: str) -> str:
    return _PREFIX.sub("", line.rstrip("\n"), count=1)


def parse_summary(line: str) -> tuple[int, int]:
    """Tests that executed and tests that failed, from one ExUnit summary line.

    ExUnit's total includes skipped tests and leaves out excluded ones.
    """
    total = failed = skipped = 0
    for number, word in _COUNT.findall(line):
        if word.startswith(("failure", "invalid")):
            failed += int(number)
        elif word == "skipped":
            skipped += int(number)
        else:
            total += int(number)
    return total - skipped, failed


def parse_run(text: str, app: str = "") -> Run:
    """Read one `mix test` log. `app` names the app when the log has no `==>` header."""
    run = Run()
    current = app
    pending: Failure | None = None
    for raw in text.splitlines():
        line = clean(raw)
        current, pending = _read_line(run, line, current, pending)
    return run


def _read_line(run: Run, line: str, current: str, pending: Failure | None):
    section = _SECTION.match(line)
    if section:
        return section.group(1), None
    if any(marker in line for marker in _ABORTED) and not run.aborted:
        run.aborted = line.strip()
    seed = _SEED.search(line)
    if seed:
        run.seed = run.seed or seed.group(1)
        run.apps.setdefault(current, AppRun()).started = True
        return current, None
    if _SUMMARY.search(line):
        ran, failed = parse_summary(line)
        app_run = run.apps.setdefault(current, AppRun())
        app_run.ran, app_run.failed = ran, failed
        return current, None
    return current, _read_failure(run, line, current, pending)


def _read_failure(run: Run, line: str, current: str, pending: Failure | None):
    header = _HEADER.match(line)
    if header:
        failure = Failure(current, header.group(1), header.group(2), header.group(3))
        run.failures.append(failure)
        return failure
    location = _LOCATION.match(line)
    if pending is not None and location:
        path = location.group(1)
        pending.path = path if path.startswith("apps/") else f"apps/{pending.app}/{path}"
        pending.line = int(location.group(2))
        return None
    return pending


def retry_refusal(run: Run, max_flaky: int) -> str:
    """Why this run's failures stay red, or empty when each can be rerun by name."""
    if run.aborted:
        return f"the suite aborted: {run.aborted}"
    unfinished = sorted(app for app, a in run.apps.items() if a.started and a.ran is None)
    if unfinished:
        return f"no ExUnit summary for {', '.join(unfinished)}: the suite did not finish"
    total = sum(a.failed for a in run.apps.values())
    if total == 0:
        return "mix test failed with no failed tests, so there is nothing to rerun"
    if total > max_flaky:
        return f"{total} tests failed; more than {max_flaky} is not treated as flaky"
    if len(run.failures) != total:
        return f"ExUnit named {len(run.failures)} of {total} failures; only a named test can be rerun"
    unplaced = [f"{f.module} {f.name}" for f in run.failures if not f.path]
    if unplaced:
        return f"no test location for {', '.join(unplaced)}"
    return ""


def rerun_command(failure: Failure) -> list[str]:
    """`mix test` of exactly this test: ExUnit tags every test with its full name."""
    selector = f"test:{failure.kind} {failure.name}"
    return ["mix", "test", "--warnings-as-errors", failure.path, "--only", selector]


def check_rerun(failure: Failure, rerun: Run, code: int) -> str:
    """Empty when the rerun executed this test and it passed, else why it proves nothing."""
    test = f'{failure.module} {failure.kind} "{failure.name}"'
    app_run = rerun.apps.get(failure.app)
    if code != 0:
        return f"{test}: the rerun failed again (exit {code})"
    if app_run is None or app_run.ran is None:
        return f"{test}: the rerun printed no ExUnit summary"
    if app_run.failed:
        return f"{test}: failed again on the rerun"
    if app_run.ran == 0:
        return f"{test}: did not run on the rerun (skipped, or no test has that name)"
    return ""


def escape(value: str, prop: bool = False) -> str:
    value = value.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
    return value.replace(":", "%3A").replace(",", "%2C") if prop else value


def annotation(failure: Failure) -> str:
    where = f"{failure.path}:{failure.line}" if failure.path else failure.app
    message = f'{failure.module} {failure.kind} "{failure.name}" ({where}) failed, then passed on rerun'
    props = [f"title={escape(ANNOTATION_TITLE, prop=True)}"]
    if failure.path:
        props = [f"file={escape(failure.path, prop=True)}", f"line={failure.line}", *props]
    return f"::warning {','.join(props)}::{escape(message)}"


def summary_markdown(failures: list[Failure], seed: str) -> str:
    rows = [f"| `{f.module}` | {f.name} | `{f.path}:{f.line}` |" for f in failures]
    return "\n".join(
        [
            f"### {len(failures)} flaky test(s): failed, then passed on rerun (seed {seed})",
            "",
            "| Module | Test | Location |",
            "|---|---|---|",
            *rows,
            "",
        ]
    )


Runner = Callable[[list[str], Path], int]


class LimitReached(Exception):
    """A command was still running at its time limit, and was killed."""


def output_lines(out: IO[bytes], limit_s: float | None, clock: Callable[[], float]) -> Iterator[str]:
    """The lines of `out` as they arrive, or `LimitReached` once `limit_s` is over.

    It waits for output, never for the end of it past the limit: a process the
    command left behind can hold the pipe open long after the command is dead.
    An unfinished line is yielded before the limit's error: ExUnit prints a dot
    per test on one line, so it is what shows how far a cut run came.
    """
    deadline = None if limit_s is None else clock() + limit_s
    held = b""
    while True:
        left = None if deadline is None else deadline - clock()
        if left is not None and (left <= 0 or not select.select([out], [], [], left)[0]):
            if held:
                yield held.decode("utf-8", "replace") + "\n"
            raise LimitReached(f"still running after {limit_s:.0f} s")
        chunk = os.read(out.fileno(), 65536)
        *lines, held = (held + chunk).split(b"\n")
        yield from (line.decode("utf-8", "replace") + "\n" for line in lines)
        if not chunk:
            break
    if held:
        yield held.decode("utf-8", "replace")


def run_teed(
    command: list[str],
    log: Path,
    on_line: Callable[[str], None] | None = None,
    limit_s: float | None = None,
    clock: Callable[[], float] = time.monotonic,
) -> int:
    """Run `command` with MIX_ENV=test, streaming its output to stdout and `log`.

    Each line is flushed to both as it arrives: under Actions both are block
    buffered, and a step killed by its timeout would lose every line still held.
    `on_line` sees each line once it is in the log. If it raises, or the command
    runs for `limit_s`, the command is killed before the error propagates.
    """
    env = {**os.environ, "MIX_ENV": "test"}
    with log.open("w", encoding="utf-8", buffering=1) as sink:
        proc = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=env)
        assert proc.stdout is not None
        try:
            for line in output_lines(proc.stdout, limit_s, clock):
                sys.stdout.write(line)
                sys.stdout.flush()
                sink.write(line)
                if on_line is not None:
                    on_line(line)
        except BaseException:
            proc.kill()
            proc.wait()
            raise
        finally:
            proc.stdout.close()
        return proc.wait()


def retry_failures(failures: list[Failure], log: Path, runner: Runner) -> str:
    for number, failure in enumerate(failures, start=1):
        rerun_log = log.with_name(f"{log.stem}-rerun-{number}{log.suffix}")
        print(f"\n== Rerunning {failure.module} {failure.kind} \"{failure.name}\" once ==", flush=True)
        code = runner(rerun_command(failure), rerun_log)
        reason = check_rerun(failure, parse_run(rerun_log.read_text(errors="replace"), failure.app), code)
        if reason:
            return reason
    return ""


def report_flaky(run: Run, flaky_json: Path | None) -> None:
    for failure in run.failures:
        print(annotation(failure), flush=True)
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a", encoding="utf-8") as out:
            out.write(summary_markdown(run.failures, run.seed))
    output = os.environ.get("GITHUB_OUTPUT")
    if output:
        with open(output, "a", encoding="utf-8") as out:
            out.write("flaky=true\n")
    if flaky_json is not None:
        entries = [f.__dict__ for f in run.failures]
        flaky_json.write_text(json.dumps({"seed": run.seed, "flaky": entries}, indent=2) + "\n")


def main(argv: list[str], runner: Runner = run_teed) -> int:
    args = parse_args(argv)
    code = runner(["mix", "test", "--warnings-as-errors", *args.mix_args], args.log)
    if code == 0:
        return 0
    first = parse_run(args.log.read_text(errors="replace"))
    refusal = retry_refusal(first, args.max_flaky)
    if refusal:
        print(f"\nNot retried: {refusal}.", flush=True)
        return code
    reason = retry_failures(first.failures, args.log, runner)
    if reason:
        print(f"\nNot flaky: {reason}.", flush=True)
        return 1
    report_flaky(first, args.flaky_json)
    print(f"\n{len(first.failures)} flaky test(s) passed on rerun; see the annotations.", flush=True)
    return 0


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.add_argument("--log", type=Path, required=True, help="where the first run's output goes")
    parser.add_argument("--flaky-json", type=Path, help="where to write the flaky tests, if any")
    parser.add_argument("--max-flaky", type=int, default=MAX_FLAKY_DEFAULT)
    parser.add_argument("mix_args", nargs="*", help="extra `mix test` arguments, after --")
    args = parser.parse_args(argv)
    if args.max_flaky < 1:
        parser.error("--max-flaky must be at least 1")
    return args


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
