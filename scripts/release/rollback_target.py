#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Print the release a candidate's rollback is rehearsed against (docs/RELEASING.md, Rollback).

The target is the oldest release whose settings generation and store floors the
candidate's data satisfy, named in rollback_target.json by its tag and source
commit. Two candidates name none, because no older release reads their data:
the first floor-aware release (every engine released before it checks neither
floors nor the settings generation), and a release that raises a memory.db
floor, which names that floor too (an older engine cannot start on its home, so
it is its own rollback floor). The release job checks either claim
against the code (rollback_target_test.exs). Each names its own version, so a
later release cannot keep the claim. It prints the tag, or an empty line
with a notice when there is no target, and refuses any other file.
"""

import json
import re
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
FIELDS = {"first_floor_aware", "raises_memory_floor", "tag", "commit"}
TAG = re.compile(r"^v\d+\.\d+\.\d+$")
VERSION = re.compile(r"^\d+\.\d+\.\d+$")
COMMIT = re.compile(r"^[0-9a-f]{40}$")
FIRST = (
    "This candidate, {version}, is the first floor-aware release: no older release reads its "
    "settings and stores, and rolling back below it is not supported, so there is "
    "no rollback to rehearse."
)
OWN_FLOOR = (
    "This candidate, {version}, raises memory.db floor {floor}: no older release can "
    "start on a home it ran on, so it is its own rollback floor, rolling back below it "
    "is not supported, and there is no rollback to rehearse."
)


def own_floor(name: str, raised: object) -> str:
    """The notice for a release that raises a memory.db floor, from its version and that floor."""
    if not (isinstance(raised, dict) and set(raised) == {"version", "floor"}):
        raise ValueError(f"{name} raises_memory_floor holds version and floor, and nothing else")
    version, floor = raised["version"], raised["floor"]
    if not (isinstance(version, str) and VERSION.match(version)):
        raise ValueError(f"{name} raises_memory_floor names the release as X.Y.Z, its own version")
    if not (type(floor) is int and floor > 0):
        raise ValueError(f"{name} raises_memory_floor names the floor as a whole number above 0")
    return OWN_FLOOR.format(version=version, floor=floor)


def load(path: Path) -> dict | str:
    """The target's tag and commit, or the notice saying why no older release reads the data."""
    data = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(data, dict) or set(data) != FIELDS:
        raise ValueError(f"{path.name} holds {', '.join(sorted(FIELDS))}, and nothing else")
    first, raised, tag, commit = (data[field] for field in ("first_floor_aware", "raises_memory_floor", "tag", "commit"))
    if first is not None and not (isinstance(first, str) and VERSION.match(first)):
        raise ValueError(f"{path.name} first_floor_aware names the release as X.Y.Z, its own version, or is null")
    if raised is not None and (first or tag is not None or commit is not None):
        raise ValueError(f"{path.name} says the candidate raises a memory.db floor, and says something else beside it")
    if raised is not None:
        return own_floor(path.name, raised)
    if first and tag is None and commit is None:
        return FIRST.format(version=first)
    if first:
        raise ValueError(f"{path.name} names a target and says the candidate is the first floor-aware release")
    if tag is None:
        raise ValueError(
            f"{path.name} names no rollback target: name the oldest release whose settings "
            "generation and store floors this candidate's data satisfy, by its tag and source commit"
        )
    if not (isinstance(tag, str) and TAG.match(tag) and isinstance(commit, str) and COMMIT.match(commit)):
        raise ValueError(f"{path.name} names a target as a vX.Y.Z tag and its 40-character source commit")
    return {"tag": tag, "commit": commit}


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: rollback_target.py <rollback_target.json>")
    try:
        target = load(Path(sys.argv[1]))
    except (OSError, ValueError) as error:
        sys.exit(str(error))
    if isinstance(target, str):
        print(f"::notice::{target}", file=sys.stderr)
        print("")
    else:
        print(target["tag"])
