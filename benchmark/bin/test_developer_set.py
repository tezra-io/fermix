#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pytest>=8"]
# ///
"""Tests for the developer tests as a set: `make tests` is the same run on every
machine, and a run that passes prints nothing of the code it tests.

Each rule here was broken once and went unseen, because the run stayed green.

  * A test file ran its writes whenever a local Opik answered and skipped otherwise:
    the gate wrote to the developer's own Opik and CI ran a smaller set. Two more
    tests read the leaderboard store a capability run leaves under reports/ and
    skipped where there was none.
  * Two tests of a failure path let the service's own report of it (a logged
    traceback, a line on stderr) reach the run's output. CI read the traceback as an
    error and marked the service's source line on every green run, where a real one
    would have been lost beside it.

Pure: it reads the test files and the Makefile. Run: `uv run bin/test_developer_set.py`.
"""
from __future__ import annotations

import glob
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))

import pytest  # noqa: E402

# The checks that write to a live trace store, each run only when asked for.
LIVE_CHECKS = [os.path.join(HERE, name)
               for name in ("live_opik_writeback.py", "live_arize_phoenix_writeback.py")]
# A skip, matched by the call's own name so an import under another name is caught too.
SKIP = re.compile(r"\bskipif\(|\.skip\(|\bimportorskip\(|\.skipTest\(|"
                  r"\bmark\.skip\b|\bunittest\.skip")
# How a test file runs itself, with what it hands the runner.
RUNS_ITSELF = re.compile(r"\b(pytest|unittest)\.main\(([^)]*)\)")


def _test_files() -> dict[str, str]:
    """Every developer test file's source, by file name."""
    files = {}
    for path in sorted(glob.glob(os.path.join(HERE, "test_*.py"))):
        with open(path, encoding="utf-8") as fh:
            files[os.path.basename(path)] = fh.read()
    return files


# --- the same set on every machine -------------------------------------------

def test_no_developer_test_skips_by_what_the_machine_holds():
    # A test that must read a store or a service makes its own.
    skips = {name: len(SKIP.findall(source)) for name, source in _test_files().items()}
    assert {name: count for name, count in skips.items() if count} == {}


def test_the_tests_loop_runs_every_test_file_and_nothing_else():
    # `make tests` is what the gate and CI run.
    with open(os.path.join(os.path.dirname(HERE), "Makefile"), encoding="utf-8") as fh:
        [loop] = [line for line in fh.read().splitlines()
                  if line.lstrip().startswith("@for t in ")]
    named = loop.split(" in ", 1)[1].split(";", 1)[0].split()
    files = [name[len("test_"):-len(".py")] for name in _test_files()]
    assert sorted(named) == sorted(files)


@pytest.mark.parametrize("live_check", LIVE_CHECKS, ids=os.path.basename)
def test_a_live_check_is_no_test_file_and_never_decides_whether_to_run(live_check):
    # It writes to a live store, so it runs only when asked for: it is not in the loop
    # above, and asked for, it runs. A store that is down is its failure; no skip hides it.
    assert os.path.isfile(live_check) and not os.path.basename(live_check).startswith("test_")
    with open(live_check, encoding="utf-8") as fh:
        assert not SKIP.search(fh.read())


# --- a run that passes prints nothing of the code it tests --------------------

def _loud(source: str) -> str | None:
    """Why a test file's passing run could print what the code under test says, or None.
    pytest holds a passing test's output unless told not to; unittest holds it only when
    its runner buffers."""
    runs = RUNS_ITSELF.findall(source)
    if len(runs) != 1:
        return f"runs itself {len(runs)} time(s), want once, with pytest or unittest"
    runner, handed = runs[0]
    if runner == "unittest" and handed.replace(" ", "") != "buffer=True":
        return f"unittest is handed ({handed}), want (buffer=True)"
    if runner == "pytest" and ('"-s"' in handed or "capture" in handed):
        return f"pytest is told to let output through: ({handed})"
    return None


def test_a_passing_test_file_prints_nothing_of_the_code_it_tests():
    # What the code under test logs or prints on a failure path is held, and shown
    # again only when the test fails. A test of that path reads it and asserts it.
    loud = {name: _loud(source) for name, source in _test_files().items()}
    assert {name: why for name, why in loud.items() if why} == {}


# (runner, what it is handed, loud): spelled apart, so this file's own source holds
# one run of itself and no more.
@pytest.mark.parametrize("runner, handed, loud", [
    ("unittest", "buffer=True", False),
    ("pytest", '[__file__, "-q", "--disable-plugin-autoload"]', False),
    ("unittest", "", True),
    ("unittest", "verbosity=2", True),
    ("pytest", '[__file__, "-q", "-s"]', True),
    ("pytest", '[__file__, "--capture=no"]', True),
])
def test_what_counts_as_a_loud_test_file(runner, handed, loud):
    assert (_loud(f"{runner}.main({handed})") is not None) == loud
    assert _loud("print('ran nothing')") is not None
    assert _loud(f"{runner}.main({handed})\n{runner}.main({handed})") is not None


if __name__ == "__main__":
    sys.exit(pytest.main([__file__, "-q"]))
