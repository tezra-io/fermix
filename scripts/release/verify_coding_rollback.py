#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Rehearse a rollback to the target release and back, on one synthetic home.

The target seeds the home, the candidate upgrades it, the target takes it back,
and the candidate starts on it twice more. The target must open each device
store exactly when it knows every floor in it and refuse it by floor otherwise,
refuse a one-shot run while it cannot read the coding ledger, write a message
the candidate reads back, and save a setting. No settings stamp may go down, no
store may lose a floor, and no coding record may change (docs/RELEASING.md,
Rollback).
"""

import argparse
import contextlib
import hashlib
import re
import shutil
import sqlite3
import subprocess
import tempfile
from pathlib import Path

import rollback_target


HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
# The seed and the rollback run on the target, which may predate Code.
FIXTURES = {"seed": "coding_baseline.exs", "rollback": "coding_target.exs"}
EVAL = """
[path,_stage]=System.argv()
true=Code.prepend_path(Path.join(System.user_home!(),"modules"))
:ok=FermixCore.BootProfile.remember(:app_engine)
Application.put_env(:fermix_core,:secret_writer,FermixTestSupport.SecretWriterStub)
Code.require_file(path)
"""


def checkpointed(path: Path) -> sqlite3.Connection:
    """A read-only connection to a store every engine process has closed."""
    # Refuse any uncheckpointed sidecar before opening a snapshot that cannot
    # create SQLite WAL or SHM files.
    for suffix in ("-wal", "-journal"):
        sidecar = path.with_name(path.name + suffix)
        if sidecar.exists() and sidecar.stat().st_size:
            raise ValueError(f"{path.name} failed to checkpoint at shutdown")
    uri = path.resolve(strict=True).as_uri() + "?mode=ro&immutable=1"
    return sqlite3.connect(uri, uri=True)


def snapshot(path: Path) -> str:
    """Compare logical records. SQLite may legitimately rewrite a page."""
    digest = hashlib.sha256()
    with contextlib.closing(checkpointed(path)) as db:
        if db.execute("PRAGMA integrity_check").fetchall() != [("ok",)]:
            raise ValueError(f"integrity check failed for {path.name}")
        if db.execute("PRAGMA foreign_key_check").fetchone():
            raise ValueError(f"broken foreign key in {path.name}")
        tables = db.execute(
            "SELECT name FROM sqlite_master WHERE type='table' AND name GLOB 'coding_*' ORDER BY name"
        ).fetchall()
        if not tables:
            raise ValueError(f"missing coding records in {path.name}")
        for (table,) in tables:
            if not re.fullmatch("coding_[a-z_]+", table):
                raise ValueError("unexpected fixture table")
            rows = sorted(repr(row) for row in db.execute(f'SELECT * FROM "{table}"'))
            digest.update(repr((table, rows)).encode())
    return digest.hexdigest()


def store_floor(path: Path) -> frozenset[int]:
    """The floors a store holds (StoreFloor): one row each, none for a store no migration raised."""
    with contextlib.closing(checkpointed(path)) as db:
        named = db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='store_floor'")
        if named.fetchone() is None:
            raise ValueError(f"{path.name} has no store floor table")
        rows = db.execute("SELECT floor FROM store_floor").fetchall()
    if not all(isinstance(floor, int) and floor > 0 for (floor,) in rows):
        raise ValueError(f"{path.name} holds a store floor that is not a whole number above 0")
    return frozenset(floor for (floor,) in rows)


def settings_stamp(path: Path) -> int:
    """The settings generation a file is stamped with, 0 for none (Setup.SettingsGeneration)."""
    if not path.exists():
        return 0
    table = ""
    for line in path.read_text(encoding="utf-8").splitlines():
        header = re.fullmatch(r"\s*\[([^\]]+)\]\s*", line)
        if header:
            table = header.group(1).strip()
            continue
        found = re.fullmatch(r"\s*generation\s*=\s*(.*?)\s*", line)
        if table == "fermix_core.settings" and found:
            if not found.group(1).isdigit():
                raise ValueError(f"{path.name} generation is not a whole number")
            return int(found.group(1))
    return 0


def marks(home: Path) -> dict[str, int | frozenset[int]]:
    """Each settings file's stamp and each store's floors."""
    return {
        "config.toml": settings_stamp(home / "config.toml"),
        "machine.toml": settings_stamp(home / "machine.toml"),
        "memory.db": store_floor(home / "memory.db"),
        "coding.db": store_floor(home / "device/coding.db"),
        "history.db": store_floor(home / "device/history.db"),
    }


def stamped(found: dict[str, int | frozenset[int]]) -> None:
    for name in ("config.toml", "machine.toml"):
        if found[name] < 1:
            raise ValueError(f"the candidate saved {name} without a settings generation")


def never_lowered(before: dict, after: dict) -> None:
    """A stamp never goes down, and a store's floors are only ever added to."""
    for name, value in before.items():
        if isinstance(value, int) and after[name] < value:
            raise ValueError(f"{name} went from {value} to {after[name]} across rollback")
        if isinstance(value, frozenset) and not value <= after[name]:
            raise ValueError(f"{name} lost floor(s) {sorted(value - after[name])} across rollback")


def receipt(stage: str, output: str) -> tuple[str, ...]:
    # The target may predate Code: it reports its build and what it did with the coding store.
    rest = r"coding\.db=(opened|refused:\d+)" if stage == "rollback" else r"(\S+) (\S+)"
    matches = re.findall(rf"^verified-{stage} ([0-9a-f]{{40}}) {rest}$", output, re.M)
    if len(matches) != 1:
        raise ValueError(f"expected a single receipt for {stage}")
    return matches[0]


def unexpected_errors(output: str) -> list[str]:
    """Error lines, less the refusal the target expected and said in its own words."""
    said = re.findall(r"^rollback-refusal (.+)$", output, re.M)
    return [line for line in output.splitlines() if "[error]" in line and not any(s in line for s in said)]


def compare(commits: list[str], records: list[tuple]) -> None:
    if len(commits) != 4 or commits[0] == commits[1] or commits[2:] != [commits[0]] * 2:
        raise ValueError("expected a candidate, a distinct target and two returns to the candidate")
    if len(records) != 4 or len({record[2:] for record in records}) != 1:
        raise ValueError("a coding record changed across rollback")
    if len({records[stage][:2] for stage in (0, 2, 3)}) != 1:
        raise ValueError("a receipt or executor identity changed across rollback")


def run(root: Path, binary: Path, stage: str) -> str:
    env = {
        "PATH": "/bin:/usr/bin", "HOME": str(root), "USER": "fixture",
        "FERMIX_HOME": str(root / "home"), "RELEASE_TMP": str(root / "runtime"),
        "LANG": "en_US.UTF-8", "ERL_FLAGS": "+S 2:2 +fnu", "ERL_CRASH_DUMP": "/dev/null",
    }
    fixture = HERE / "fixtures" / FIXTURES.get(stage, "coding_rollback.exs")
    call = subprocess.run(
        [str(binary.resolve(strict=True)), "eval", EVAL, str(fixture), stage],
        env=env, cwd=root, text=True, capture_output=True, check=False, timeout=120,
    )
    if call.returncode or call.stderr or unexpected_errors(call.stdout):
        raise ValueError(f"stage {stage} failed\n{call.stderr[-2400:]}\n{call.stdout[-1200:]}")
    return call.stdout


def rehearse(root: Path, old: Path, reader: Path, candidate: Path, target: dict) -> None:
    modules = root / "modules"
    modules.mkdir()
    for name in ["SecretWriterStub", "SecretWriterStub.TableOwner"]:
        beam = f"Elixir.FermixTestSupport.{name}.beam"
        shutil.copyfile(REPO / "_build/test/lib/fermix_core/ebin" / beam, modules / beam)

    if run(root, old, "seed").strip() != "baseline-ready " + target["commit"]:
        raise ValueError(f"the seed must run on the rollback target {target['tag']}")
    builds, records, seen, outcome = [], [], None, None
    stages = [("upgrade", candidate), ("rollback", reader)] + [("forward", candidate)] * 2
    for stage, binary in stages:
        build, *identity = receipt(stage, run(root, binary, stage))
        builds.append(build)
        if stage == "rollback":
            outcome, identity = identity[0], [None, None]
        home = root / "home"
        found = marks(home)
        if seen is None:
            stamped(found)
        else:
            never_lowered(seen, found)
        seen = found
        executor, notice = identity
        records.append((executor, notice, snapshot(home / "memory.db"), snapshot(home / "device/coding.db")))
    compare(builds, records)
    print(
        f"Verified candidate {builds[0]} with target {target['tag']} ({builds[1]}, coding.db {outcome}) "
        "and two forward starts"
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for argument in ("baseline", "reader", "candidate"):
        parser.add_argument(argument, type=Path, help="path to the extracted app-engine executable")
    args = parser.parse_args()
    try:
        target = rollback_target.load(HERE / "rollback_target.json")
    except ValueError as error:
        raise SystemExit(str(error)) from error
    if target is None:
        raise SystemExit(rollback_target.FIRST)
    with tempfile.TemporaryDirectory(prefix="fermix-rollback-") as folder:
        rehearse(Path(folder), args.baseline, args.reader, args.candidate, target)
