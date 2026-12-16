#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Exercise extracted Elixir engine releases against the same synthetic home."""

import argparse
import contextlib
import hashlib
import json
import re
import shutil
import sqlite3
import subprocess
import tempfile
from pathlib import Path


HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
EVAL = """
[path,_stage]=System.argv()
true=Code.prepend_path(Path.join(System.user_home!(),"modules"))
:ok=FermixCore.BootProfile.remember(:app_engine)
Application.put_env(:fermix_core,:secret_writer,FermixTestSupport.SecretWriterStub)
Code.require_file(path)
"""


def snapshot(path: Path) -> str:
    """Compare logical records. SQLite may legitimately rewrite a page."""
    digest = hashlib.sha256()
    # Every engine process has exited. Refuse any uncheckpointed sidecar
    # before opening a snapshot that cannot create SQLite WAL or SHM files.
    for suffix in ("-wal", "-journal"):
        sidecar = path.with_name(path.name + suffix)
        if sidecar.exists() and sidecar.stat().st_size:
            raise ValueError(f"{path.name} failed to checkpoint at shutdown")
    uri = path.resolve(strict=True).as_uri() + "?mode=ro&immutable=1"
    with contextlib.closing(sqlite3.connect(uri, uri=True)) as db:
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


def receipt(stage: str, output: str) -> tuple[str, str, str]:
    matches = re.findall(rf"^verified-{stage} ([0-9a-f]{{40}}) (\S+) (\S+)$", output, re.M)
    if len(matches) != 1:
        raise ValueError(f"expected a single receipt for {stage}")
    return matches[0]


def compare(commits: list[str], keys: list[tuple]) -> None:
    if len(commits) != 4 or commits[0] == commits[1] or commits[2:] != [commits[0]] * 2:
        raise ValueError("expected a candidate, a distinct reader and two returns to the candidate")
    if len(keys) != 4 or len(set(keys)) != 1:
        raise ValueError("a record, receipt or executor identity changed across rollback")


def run(root: Path, binary: Path, stage: str) -> str:
    env = {
        "PATH": "/bin:/usr/bin", "HOME": str(root), "USER": "fixture",
        "FERMIX_HOME": str(root / "home"), "RELEASE_TMP": str(root / "runtime"),
        "LANG": "en_US.UTF-8", "ERL_FLAGS": "+S 2:2 +fnu", "ERL_CRASH_DUMP": "/dev/null",
    }
    fixture = HERE / "fixtures" / ("coding_baseline.exs" if stage == "seed" else "coding_rollback.exs")
    call = subprocess.run(
        [str(binary.resolve(strict=True)), "eval", EVAL, str(fixture), stage],
        env=env, cwd=root, text=True, capture_output=True, check=False, timeout=120,
    )
    if call.returncode or call.stderr or "[error]" in call.stdout:
        raise ValueError(f"stage {stage} failed\n{call.stderr[-2400:]}\n{call.stdout[-1200:]}")
    return call.stdout


def rehearse(root: Path, old: Path, reader: Path, candidate: Path) -> None:
    modules = root / "modules"
    modules.mkdir()
    for name in ["SecretWriterStub", "SecretWriterStub.TableOwner"]:
        beam = f"Elixir.FermixTestSupport.{name}.beam"
        shutil.copyfile(REPO / "_build/test/lib/fermix_core/ebin" / beam, modules / beam)

    source = json.loads((REPO / "test/released_contracts/v0.22.1/SOURCE.json").read_text())
    if run(root, old, "seed").strip() != "baseline-ready " + source["commit"]:
        raise ValueError("the baseline fixture requires the pinned pre-Code engine")
    builds, records = [], []
    stages = [("upgrade", candidate), ("rollback", reader)] + [("forward", candidate)] * 2
    for stage, binary in stages:
        build, executor, notice = receipt(stage, run(root, binary, stage))
        builds.append(build)
        home = root / "home"
        records.append((executor, notice, snapshot(home / "memory.db"), snapshot(home / "device/coding.db")))
    compare(builds, records)
    print(f"Verified candidate {builds[0]} with reader {builds[1]} and two forward starts")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for argument in ("baseline", "reader", "candidate"):
        parser.add_argument(argument, type=Path, help="path to the extracted app-engine executable")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="fermix-rollback-") as folder:
        rehearse(Path(folder), args.baseline, args.reader, args.candidate)
