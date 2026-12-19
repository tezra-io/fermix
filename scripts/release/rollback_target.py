#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Print the release a candidate's rollback is rehearsed against (docs/RELEASING.md, Rollback).

The target is the oldest release whose settings generation and store floors the
candidate's data satisfy, named in rollback_target.json by its tag and source
commit. The first floor-aware release names none: nothing older reads its data,
and rolling back below it is not supported. It prints the tag, or an empty line
with a notice for the first floor-aware release, and refuses any other file.
"""

import json
import re
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
TAG = re.compile(r"^v\d+\.\d+\.\d+$")
COMMIT = re.compile(r"^[0-9a-f]{40}$")
FIRST = (
    "This candidate is the first floor-aware release: no older release reads its "
    "settings and stores, and rolling back below it is not supported, so there is "
    "no rollback to rehearse."
)


def load(path: Path) -> dict | None:
    """The target's tag and commit, or None for the first floor-aware release."""
    data = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(data, dict) or set(data) != {"first_floor_aware", "tag", "commit"}:
        raise ValueError(f"{path.name} holds first_floor_aware, tag and commit, and nothing else")
    first, tag, commit = data["first_floor_aware"], data["tag"], data["commit"]
    if first is True and tag is None and commit is None:
        return None
    if first is True:
        raise ValueError(f"{path.name} names a target and says the candidate is the first floor-aware release")
    if first is not False:
        raise ValueError(f"{path.name} first_floor_aware is true or false")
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
    if target is None:
        print(f"::notice::{FIRST}", file=sys.stderr)
        print("")
    else:
        print(target["tag"])
