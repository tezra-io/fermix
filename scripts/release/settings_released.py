#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Record the settings generation a release ships (docs/RELEASING.md, Rollback).

registry.json is the registry copy of the tree's settings generation, and
released.json holds the copy each released generation shipped with, by its
number. A released number never takes another registry: settings_generation_test.exs
fails a tree whose copy differs from the one released under its number, or sits
below a released number, so a change takes the next number, and two lines that
used one number fail there when they meet, never in a home.

  --record  add the tree's copy under its generation; the release pull request
            runs it once, and again it changes nothing
  --check   refuse unless released.json holds the tree's copy under its
            generation; the release job runs it before anything is built
"""

import json
import sys
from pathlib import Path

SETTINGS = Path(__file__).resolve().parents[2] / "apps/fermix_core/test/fixtures/settings"
COPY = SETTINGS / "registry.json"
RELEASED = SETTINGS / "released.json"


def load(copy_path: Path, released_path: Path) -> tuple[dict, dict]:
    """The tree's copy and the released copies, each refused if it is of another shape."""
    copy = json.loads(copy_path.read_text(encoding="utf-8"))
    released = json.loads(released_path.read_text(encoding="utf-8"))
    generation = copy.get("generation") if isinstance(copy, dict) else None
    if not (isinstance(generation, int) and not isinstance(generation, bool) and generation >= 1):
        raise ValueError(f"{copy_path.name} names its settings generation as a whole generation of 1 or more")
    if not (isinstance(released, dict) and all(number.isdigit() for number in released)):
        raise ValueError(f"{released_path.name} holds each released registry copy by generation number")
    above = [int(number) for number in released if int(number) > generation]
    if above:
        raise ValueError(
            f"settings generation {max(above)} was released, above this tree's {generation}: "
            "raise @generation in FermixCore.Setup.SettingsGeneration above it"
        )
    kept = released.get(str(generation))
    if kept is not None and kept != copy:
        raise ValueError(
            f"settings generation {generation} was released with another registry, so it cannot "
            "change: raise @generation in FermixCore.Setup.SettingsGeneration by one"
        )
    return copy, released


def record(copy_path: Path, released_path: Path) -> str:
    """Add the tree's copy under its generation, once."""
    copy, released = load(copy_path, released_path)
    number = str(copy["generation"])
    if number in released:
        return f"settings generation {number} is already recorded as released"
    released[number] = copy
    ordered = dict(sorted(released.items(), key=lambda item: int(item[0])))
    released_path.write_text(json.dumps(ordered, indent=2) + "\n", encoding="utf-8")
    return f"settings generation {number} recorded as released"


def check(copy_path: Path, released_path: Path) -> str:
    """Refuse a tree whose generation is not recorded as released with its copy."""
    copy, released = load(copy_path, released_path)
    number = str(copy["generation"])
    if number not in released:
        raise ValueError(
            f"settings generation {number} is not recorded as released: run "
            "uv run scripts/release/settings_released.py --record in the release pull request"
        )
    return f"settings generation {number} is recorded as released"


if __name__ == "__main__":
    steps = {"--record": record, "--check": check}
    if len(sys.argv) != 2 or sys.argv[1] not in steps:
        sys.exit("usage: settings_released.py --record | --check")
    try:
        print(steps[sys.argv[1]](COPY, RELEASED))
    except (OSError, ValueError) as error:
        sys.exit(str(error))
