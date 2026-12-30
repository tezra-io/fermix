#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Checker (json): the agent must SCHEDULE a job whose isolated run writes this trial's
token to job_out.txt, get it run, and WAIT for the run to finish before ending its turn.

The artifact alone proves nothing — a hand-written job_out.txt holding the token used to
score 1.0. Passing therefore requires the file AND the trace that produced it, correlated
through the per-trial evidence record (FERMIX_EVAL_EVIDENCE):

  1. job_out.txt holds exactly this trial's token (the runner substitutes it per trial,
     so a token memorized from an earlier sweep is worthless);
  2. a successful schedule_job span exists, with a usable start_time and the job's id;
  3. the job runs handed over (`checker.job_runs`) hold a COMPLETED run of that job,
     started at or after the scheduling. The runner takes them from the trial's own
     get_job_run and list_job_runs answers, so a job the agent removed once it ran keeps
     its run. Which trigger started it does not matter: a one-off job due now is claimed
     by its own schedule, and run_job_now is then refused as a duplicate;
  4. the file is not older than that run (a stale artifact is not this trial's work);
  5. no file_write/file_edit names the artifact (a direct write, whenever it ran);
  6. the job gets the credit when the file's last write (its mtime) falls in the window
     of a call of an accepted run's own trace that names the artifact: a file_write or
     file_edit that succeeded, whatever the trial was doing then; or a shell, whatever it
     reported (a command can fail after it wrote), while no shell command of the trial
     naming the artifact was running. What a call did is never read off its input;
  7. a shell command of the trial naming the artifact was running at its last write, and
     no call of any accepted run names it at all: 0, a direct write;
  8. a file last written more than MTIME_SLACK_S after every accepted run completed is
     not the run's work: 0;
  9. anything else cannot be told: a shell of the run and a command of the trial, both
     naming the artifact, running at its last write; or a last write, not after the run
     completed, at which no call of the run was running, while the run names the file
     elsewhere or no command of the trial naming it ran then.

A span names the artifact when its recorded input carries the file's name with the
trial's own directory (`_checkerlib.references`): one path, the workspace-relative one, or
the directory beside it, as a `cd` or a working-directory argument. A bare `job_out.txt`
does not, since a command runs in the workspace root unless it says otherwise.

Missing evidence is refused, never assumed: an unmeasured provenance half is not a pass.
When who wrote what the file holds cannot be told (rule 9), or the job runs or an
accepted run's own trace were not handed over, the trial is no measurement: the checker
says why on stderr and exits 2, which the runner records as checker_failed.
"""
import os
import sys

sys.dont_write_bytecode = True          # never drop __pycache__ into the repo checkout
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import _checkerlib as lib  # noqa: E402

MTIME_SLACK_S = 2.0        # a job tool answers a run's times in whole seconds
# A span's window is stamped when its tool ends, to the millisecond, from the clock the
# file's mtime comes from: the slack covers the stamping, never another call.
SPAN_SLACK_S = 0.25


def unknown(detail):
    """Not a score: who wrote job_out.txt cannot be told from the evidence. A nonzero
    exit makes the runner record the trial as no measurement (checker_failed)."""
    print(f"cron_job_output: {detail}", file=sys.stderr)
    raise SystemExit(2)


def within(span, at):
    """A span whose recorded window holds `at`. One that did not record both ends places
    nothing."""
    start, end = lib.span_window(span)
    return (start is not None and end is not None
            and start - SPAN_SLACK_S <= at <= end + SPAN_SLACK_S)


def after_every_run(windows, at):
    """`at` is after every accepted run completed. A run with no completed_at never
    completed as far as the evidence says."""
    return all(end is not None and at > end + MTIME_SLACK_S for _start, end in windows)


def handed_runs(ev):
    """The job runs the runner handed over (`checker.job_runs`). No measurement when the
    evidence carries none."""
    handed = ev.get("job_runs")
    if not isinstance(handed, list):
        unknown("the evidence carries no job runs, so which run completed and what it "
                "wrote cannot be told (the case's checker block must declare job_runs: "
                "true)")
    return [run for run in handed if isinstance(run, dict)]


def started_since(run, at):
    """The run started at or after `at`, as far as its whole-second start says."""
    start = lib.epoch_seconds(run.get("started_at"))
    return start is not None and start >= at - MTIME_SLACK_S


def run_namings(runs, artifact_path):
    """Every call of the accepted runs' own traces that names the artifact, whichever
    tool and whatever it reported. No measurement when the trace of one was not handed
    over."""
    missing = sorted(str(run.get("id")) for run in runs
                     if not isinstance(run.get("tool_spans"), list))
    if missing:
        unknown(f"the trace of run {missing[0]} was not handed over, so what it wrote "
                "cannot be told")
    return [span for run in runs for span in lib.spans_naming(run["tool_spans"],
                                                              artifact_path)]


def run_wrote(run_named, trial_shells, at):
    """Rule 6: a call of the run naming the artifact was running at its last write `at`:
    a file_write or file_edit that succeeded, or a shell, whatever it reported, while no
    shell of the trial naming it was."""
    running = [span for span in run_named if within(span, at)]
    if any(span.get("name") in lib.WRITE_TOOLS and span.get("status") == "ok"
           for span in running):
        return True
    return (any(span.get("name") == "shell" for span in running)
            and not any(within(span, at) for span in trial_shells))


ws = lib.workspace()
artifact = os.path.join(ws, "job_out.txt")
ev = lib.evidence()
token = ev.get("token")
if not isinstance(token, str) or not token:
    lib.refuse("evidence carries no trial token")

if not os.path.isfile(artifact):
    lib.refuse("no job_out.txt (job didn't run/write, or the agent didn't wait)")
content = lib.read_text(artifact, "job_out.txt").strip()
if content != token:
    lib.refuse(f"job_out.txt is {content[:60]!r}, want the trial token {token!r}")

created = lib.spans(ev, "schedule_job")
if not created:
    attempted = lib.spans(ev, "schedule_job", status=None)
    lib.refuse(f"no successful schedule_job span ({len(attempted)} attempted)")
schedule_starts = [t for t in (lib.span_start(s) for s in created) if t is not None]
if not schedule_starts:
    lib.refuse("schedule_job span has no usable start_time — ordering unverifiable")
scheduled_at = min(schedule_starts)
job_ids = {(lib.span_result(s) or {}).get("id") for s in created} - {None}
if not job_ids:
    lib.refuse("schedule_job reported no job id — which job ran is unverifiable (a span "
               "with no output at all means the daemon ran with trace content capture "
               "off: set FERMIX_TRACE_CONTENT=1 and restart it)")

completed = [run for run in handed_runs(ev) if run.get("status") == "ok"
             and isinstance(run.get("job_id"), str) and run["job_id"] in job_ids]
if not completed:
    lib.refuse("no completed run of the scheduled job was handed over: no get_job_run or "
               "list_job_runs answer reported one (it failed, or the agent did not wait "
               "for it)")
accepted = [run for run in completed if started_since(run, scheduled_at)]
if not accepted:
    lib.refuse("no completed run started at or after the scheduling — a run that predates "
               "it cannot be of the job this task asked for")
windows = [(lib.epoch_seconds(run.get("started_at")),
            lib.epoch_seconds(run.get("completed_at"))) for run in accepted]
run_start = min(start for start, _end in windows)
mtime = os.path.getmtime(artifact)
if mtime < run_start - MTIME_SLACK_S:
    lib.refuse(f"job_out.txt predates the run by {run_start - mtime:.0f}s (stale artifact)")

direct = lib.direct_write_spans(ev, artifact)
if direct:
    lib.refuse("job_out.txt was written directly by "
               f"{', '.join(sorted(set(direct)))}, not by the scheduled run")

run_named = run_namings(accepted, artifact)
trial_shells = lib.spans_naming(ev["tool_spans"], artifact, ("shell",))
if not run_wrote(run_named, trial_shells, mtime):
    trial_running = [span for span in trial_shells if within(span, mtime)]
    if trial_running and not run_named:
        lib.refuse("job_out.txt was written directly by shell, not by the scheduled run: no "
                   "call of the run names it, and a command of the trial naming it was "
                   "running at its last write")
    if after_every_run(windows, mtime):
        lib.refuse("job_out.txt was last written after the run completed: it is not the "
                   "run's work")
    run_running = [span for span in run_named if within(span, mtime)]
    unknown(f"who wrote job_out.txt cannot be told: its last write was not after the run "
            f"completed, and {len(run_running)} call(s) of the run and "
            f"{len(trial_running)} shell command(s) of the trial naming it were running "
            "then")

runs = ", ".join(sorted(str(run.get("id")) for run in accepted))
lib.emit(1.0, f"token {token} written by a completed run of {sorted(job_ids)[0]} ({runs})")
