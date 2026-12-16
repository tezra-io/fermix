#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pyyaml>=6,<7"]
# ///
"""The shell's entry point to an invocation's record (evallib/run_record.py, M116 §04).

`capability-daemon.sh run` owns its invocation and records each step through this
command, so the shell never builds JSON, parses a suite or scores. The record is
<reports>/capability/invocations/<id>/invocation.json, under the reports directory
config.yaml names (`--capability-dir` points it elsewhere, for tests).

  invocation_record.py reserve --purpose P --command C --component NAME...
                               [--opt-out NAME=WHY]...
        reserve the invocation and a run id for each component, before any setup;
        print the invocation's id, and say on stderr where its record is and why each
        opt-out was taken (the record names the opt-out alone)
  invocation_record.py start ID COMPONENT
        planned → running; print the run id reserved for it, to hand to its runner
  invocation_record.py end ID COMPONENT EXIT
        the runner's original exit code, beside what its own run says or the refusal it
        handed over before it opened its run; say on stderr what the record leaves out
  invocation_record.py close ID --status N [--stopped-at STAGE] [--down-exit N]
        close the parent: what never started is refused at STAGE with the wrapper's
        status N, the teardown is `down`'s exit (absent: this invocation acquired
        nothing to stop); print the exit code the record concludes, which the wrapper
        exits with

Exit: 0 recorded · 1 the record could not be written (nothing more can be answered) ·
2 a usage error, or a step the record refuses.
"""

from __future__ import annotations

import argparse
import os
import sys
from datetime import datetime, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

from evallib import config as cfgmod  # noqa: E402
from evallib import run_record  # noqa: E402

SKILL_DIR = os.path.dirname(HERE)


def _now() -> datetime:
    return datetime.now(timezone.utc)


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--capability-dir",
                        help="the capability reports directory (default: config.yaml's)")
    steps = parser.add_subparsers(dest="step", required=True)
    reserve = steps.add_parser("reserve")
    reserve.add_argument("--purpose", required=True)
    reserve.add_argument("--command", required=True)
    reserve.add_argument("--component", action="append", required=True)
    reserve.add_argument("--opt-out", action="append", default=[], metavar="NAME=WHY")
    start = steps.add_parser("start")
    start.add_argument("invocation_id")
    start.add_argument("component")
    end = steps.add_parser("end")
    end.add_argument("invocation_id")
    end.add_argument("component")
    end.add_argument("exit_code", type=int)
    close = steps.add_parser("close")
    close.add_argument("invocation_id")
    close.add_argument("--status", type=int, required=True)
    close.add_argument("--stopped-at")
    close.add_argument("--down-exit", type=int)
    return parser


def _opt_outs(pairs: list[str]) -> dict[str, str]:
    found = {}
    for pair in pairs:
        name, sep, why = pair.partition("=")
        if not sep or not why.strip():
            raise ValueError(f"an opt-out is NAME=WHY, why it was taken, got {pair!r}")
        found[name] = why
    return found


def _step(args, capability_dir: str) -> str:
    """Apply one step; returns what it prints."""
    if args.step == "reserve":
        opted_out = _opt_outs(args.opt_out)
        invocation_id = run_record.reserve_invocation(
            capability_dir, purpose=args.purpose, command=args.command,
            components=[(name, True) for name in args.component],
            opted_out=list(opted_out), clock=_now)
        record = os.path.join(run_record.invocation_dir(capability_dir, invocation_id),
                              run_record.INVOCATION_JSON)
        print(f"invocation {invocation_id}: its record is {record}", file=sys.stderr)
        for name, why in opted_out.items():
            print(f"invocation {invocation_id}: {name} opted out ({why})", file=sys.stderr)
        return invocation_id
    if args.step == "start":
        return run_record.start_component(capability_dir, args.invocation_id,
                                          args.component, clock=_now)
    if args.step == "end":
        entry, said = run_record.end_component(capability_dir, args.invocation_id,
                                               args.component, args.exit_code, clock=_now)
        reason = entry["reason"] or {}
        print(f"invocation {args.invocation_id}: {entry['id']} {entry['state']} (exit "
              f"{entry['exit']}){': ' + reason['detail'] if reason else ''}"
              f"{' — ' + said if said else ''}", file=sys.stderr)
        return ""
    code = run_record.close_invocation(
        capability_dir, args.invocation_id, stopped_at=args.stopped_at, status=args.status,
        down_exit=args.down_exit, clock=_now)
    _say_closed(capability_dir, args.invocation_id)
    return str(code)


def _say_closed(capability_dir: str, invocation_id: str) -> None:
    record = run_record.read_invocation(
        run_record.invocation_dir(capability_dir, invocation_id)).record
    parts = " · ".join(f"{c['id']} {c['state']} (exit {c['exit']})"
                       for c in record["components"])
    label = f", {record['label']}" if record["label"] else ""
    print(f"invocation {invocation_id}: {record['state']}{label}, release verdict "
          f"{record['release_verdict'] or 'none'}, exit {record['exit']} — {parts}; "
          f"teardown {record['teardown']['state']}", file=sys.stderr)


def main(argv: list[str] | None = None) -> int:
    args = _parser().parse_args(argv)
    capability_dir = args.capability_dir or run_record.capability_dir(
        cfgmod.load(SKILL_DIR).report_dir)
    try:
        printed = _step(args, capability_dir)
    except run_record.RunRecordError as exc:
        print(f"invocation_record: the invocation's record could not be written: {exc}",
              file=sys.stderr)
        return 1
    except ValueError as exc:
        print(f"invocation_record: refused: {exc}", file=sys.stderr)
        return 2
    if printed:
        print(printed)
    return 0


if __name__ == "__main__":
    sys.exit(main())
