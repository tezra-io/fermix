#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Rehearse a rollback to the target release and back, on one synthetic home.

The target seeds the home, the candidate upgrades it, the target takes it back,
and the candidate starts on it twice more. The target must open each store
exactly when it knows every floor in it and refuse it by floor otherwise,
refuse a one-shot run while it cannot read the coding ledger, write a message
the candidate reads back, and save a setting. No settings stamp may go down, no
store may lose a floor, and no coding record may change (docs/RELEASING.md,
Rollback). A target that cannot read memory.db does not start, so the candidate
has no target: it is its own rollback floor, which rollback_target.json says.

With --source every stage runs on this checkout's test build instead, in every
role, and the target stage runs once more for each store (coding.db, history.db,
then memory.db), each on its own copy of the upgraded home holding a floor no
engine knows in that store, so the target must refuse that store by that floor
and leave it unchanged; refusing memory.db, it starts nothing and changes
nothing in the home. That is the gate before a tag (rollback_rehearsal_test.exs):
it proves the fixtures and this script run against the tree, not that two
releases can trade a home.

The seed writes the target's settings registry beside the home, and the
candidate's settings step writes one key and one guarded value it lacks, and one
key a declaration records, each of which must come back after the target's save.
On one build the target's registry is the candidate's own, so the source run
takes the last key of each table and the last value of each guard from it.
"""

import argparse
import contextlib
import hashlib
import json
import os
import re
import shutil
import sqlite3
import subprocess
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import NamedTuple

import rollback_target


HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
COMMIT = r"[0-9a-f]{40}"
# On one build, a floor no engine knows is the only way to make its target refuse.
UNKNOWN_FLOOR = 9001
# Each store's file in a home, in the order the target reports them.
STORES = {"memory.db": "memory.db", "coding.db": "device/coding.db", "history.db": "device/history.db"}
OUTCOME = r"(opened|refused:\d+)"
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
    stamps = {name: settings_stamp(home / name) for name in ("config.toml", "machine.toml")}
    return stamps | {store: store_floor(home / file) for store, file in STORES.items()}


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


@dataclass(frozen=True)
class Engine:
    """A build the fixtures run in: a packaged app engine's release eval, or this checkout's test build."""

    argv: tuple[str, ...]
    commit: str = COMMIT  # the source commit its receipts carry
    source: bool = False


# A test build carries no source commit, and its fixtures load the isolated
# secret writer it compiled in.
SOURCE = Engine(("mix", "run", "--no-start", "--no-compile", "--no-deps-check", "-e"), commit="", source=True)


def packaged(path: Path) -> Engine:
    return Engine((str(path.resolve(strict=True)), "eval"))


def receipt(stage: str, output: str, commit: str = COMMIT) -> tuple[str, ...]:
    # The target may predate Code: it reports its build and what it did with each store, in
    # STORES' order; one that refused memory.db started nothing else, and reports it alone.
    stores = rf"memory\.db={OUTCOME}(?: coding\.db={OUTCOME} history\.db={OUTCOME})?"
    rest = stores if stage == "rollback" else r"(\S+) (\S+)"
    matches = re.findall(rf"^verified-{stage} ({commit}) {rest}$", output, re.M)
    if len(matches) != 1:
        raise ValueError(f"expected a single receipt for {stage}")
    if stage == "rollback" and (matches[0][1] == "opened") != bool(matches[0][2]):
        raise ValueError("the target reports every store once memory.db opened, and memory.db alone otherwise")
    return matches[0]


def outcomes(rest: tuple[str, ...]) -> str:
    """The target's receipt, less its build, as `store outcome` for each store it reported."""
    return ", ".join(f"{store} {outcome}" for store, outcome in zip(STORES, rest) if outcome)


def unexpected_errors(output: str) -> list[str]:
    """Error lines, less the refusal the target expected and said in its own words."""
    said = re.findall(r"^rollback-refusal (.+)$", output, re.M)
    return [line for line in output.splitlines() if "[error]" in line and not any(s in line for s in said)]


def distinct_builds(commits: list[str]) -> None:
    if len(commits) != 4 or commits[0] == commits[1] or commits[2:] != [commits[0]] * 2:
        raise ValueError("expected a candidate, a distinct target and two returns to the candidate")


def unchanged(records: list[tuple]) -> None:
    if len(records) != 4 or len({record[2:] for record in records}) != 1:
        raise ValueError("a coding record changed across rollback")
    if len({records[stage][:2] for stage in (0, 2, 3)}) != 1:
        raise ValueError("a receipt or executor identity changed across rollback")


def compare(commits: list[str], records: list[tuple]) -> None:
    distinct_builds(commits)
    unchanged(records)


def stage_env(root: Path, engine: Engine) -> dict[str, str]:
    env = {
        "PATH": "/bin:/usr/bin", "HOME": str(root), "USER": "fixture",
        "FERMIX_HOME": str(root / "home"), "RELEASE_TMP": str(root / "runtime"),
        "LANG": "en_US.UTF-8", "ERL_FLAGS": "+S 2:2 +fnu", "ERL_CRASH_DUMP": "/dev/null",
    }
    if engine.source:
        # mix and Erlang come from the caller's PATH, and Mix keeps Hex under
        # the caller's own home (MIX_HOME, or ~/.mix as Mix itself reads it).
        mix_home = os.environ.get("MIX_HOME") or str(Path.home() / ".mix")
        env |= {"PATH": os.environ["PATH"], "MIX_ENV": "test", "MIX_HOME": mix_home}
    return env


def stage_stderr(stderr: str, engine: Engine) -> str:
    """What a stage said on stderr, less Mix's note that it waited its turn for the build lock.

    A source-tree stage shares the checkout's build with any other mix command running beside
    it, and Mix takes that build's lock even for --no-compile. When it waits it says so here and
    names each umbrella app on stdout; neither is a failure, and every receipt is read by its line.
    """
    if not engine.source:
        return stderr
    plain = re.sub(r"\x1b\[[0-9;]*m", "", stderr)
    return re.sub(r"^Waiting for lock on the build directory \(held by process \d+\)\n?", "", plain, flags=re.M)


def run(root: Path, engine: Engine, stage: str) -> str:
    fixture = HERE / "fixtures" / FIXTURES.get(stage, "coding_rollback.exs")
    call = subprocess.run(
        [*engine.argv, EVAL, str(fixture), stage],
        env=stage_env(root, engine), cwd=REPO if engine.source else root,
        text=True, capture_output=True, check=False, timeout=120,
    )
    if call.returncode or stage_stderr(call.stderr, engine) or unexpected_errors(call.stdout):
        raise ValueError(f"stage {stage} failed\n{call.stderr[-2400:]}\n{call.stdout[-1200:]}")
    return call.stdout


def install_secret_writer(root: Path) -> None:
    modules = root / "modules"
    modules.mkdir()
    for name in ["SecretWriterStub", "SecretWriterStub.TableOwner"]:
        beam = f"Elixir.FermixTestSupport.{name}.beam"
        shutil.copyfile(REPO / "_build/test/lib/fermix_core/ebin" / beam, modules / beam)


def seeded(root: Path, engine: Engine, commit: str, name: str) -> None:
    if len(re.findall(rf"^baseline-ready {commit}$", run(root, engine, "seed"), re.M)) != 1:
        raise ValueError(f"the seed must run on the rollback target {name}")


class Stage(NamedTuple):
    build: str
    receipt: tuple[str, ...]  # the rest of the stage's receipt
    marks: dict
    records: tuple  # executor, notice, and the two stores' coding digests


def stage(root: Path, engine: Engine, name: str) -> Stage:
    build, *rest = receipt(name, run(root, engine, name), engine.commit)
    home = root / "home"
    executor, notice = rest if name != "rollback" else (None, None)
    digests = (snapshot(home / "memory.db"), snapshot(home / "device/coding.db"))
    return Stage(build, tuple(rest), marks(home), (executor, notice, *digests))


def started(rollback: Stage) -> None:
    """A target that refused memory.db did not start: the candidate raises a floor it lacks."""
    if rollback.receipt[0] != "opened":
        raise ValueError(
            f"the target cannot start on this candidate's home (memory.db {rollback.receipt[0]}): "
            "the candidate raises a memory.db floor, so it is its own rollback floor; say so in "
            "rollback_target.json (raises_memory_floor)"
        )


def back_and_forth(root: Path, target: Engine, candidate: Engine, upgraded: Stage) -> list[Stage]:
    """The target takes the upgraded home back and the candidate starts on it twice more."""
    stamped(upgraded.marks)
    done = [upgraded]
    for name, engine in [("rollback", target), ("forward", candidate), ("forward", candidate)]:
        done.append(stage(root, engine, name))
        if name == "rollback":
            started(done[-1])
        never_lowered(done[-2].marks, done[-1].marks)
    return done


def rehearse(root: Path, old: Engine, reader: Engine, candidate: Engine, target: dict) -> str:
    install_secret_writer(root)
    seeded(root, old, target["commit"], target["tag"])
    done = back_and_forth(root, reader, candidate, stage(root, candidate, "upgrade"))
    compare([s.build for s in done], [s.records for s in done])
    return (
        f"Verified candidate {done[0].build} with target {target['tag']} ({done[1].build}, "
        f"{outcomes(done[1].receipt)}) and two forward starts; kept across the rollback: "
        f"{settings_written(root, every_kind=False)}"
    )


def untouched(home: Path, store: str) -> dict[str, bytes]:
    """The files a target that refused `store` may not change: that store, or the whole home for memory.db."""
    if store == "memory.db":
        files = sorted(path for path in home.rglob("*") if path.is_file())
    else:
        file = home / STORES[store]
        files = sorted(file.parent.glob(file.name + "*"))
    return {str(path.relative_to(home)): path.read_bytes() for path in files}


def refused_by_unknown_floor(root: Path, engine: Engine, store: str) -> str:
    """The target stage again, on a copy of the upgraded home whose `store` holds a floor no engine knows."""
    copy = root / f"unknown-floor-{store}"
    shutil.copytree(root / "home", copy / "home")
    shutil.copytree(root / "modules", copy / "modules")
    with contextlib.closing(sqlite3.connect(copy / "home" / STORES[store])) as db:
        db.execute("INSERT INTO store_floor (floor) VALUES (?)", (UNKNOWN_FLOOR,))
        db.commit()
    before = untouched(copy / "home", store)
    output = run(copy, engine, "rollback")
    said = dict(zip(STORES, receipt("rollback", output, engine.commit)[1:]))
    if said[store] != f"refused:{UNKNOWN_FLOOR}":
        raise ValueError(f"the target opened a {store} holding floor {UNKNOWN_FLOOR}")
    if untouched(copy / "home", store) != before:
        raise ValueError(f"the target changed the home after refusing {store}")
    if store == "coding.db" and not re.search(r"^rollback-refusal \S", output, re.M):
        raise ValueError("the target refused coding.db without refusing a one-shot run")
    return store


def older(registry: dict) -> dict:
    """The target's registry less the last key of each table and the last value of each guard."""

    def fewer(domain: dict) -> dict:
        if "values" in domain:
            return domain | {"values": domain["values"][:-1]}
        if "each" in domain:
            return domain | {"each": fewer(domain["each"])}
        return domain

    return {
        file: {
            "files": {table: keys[:-1] if isinstance(keys, list) else keys for table, keys in held["files"].items()},
            "guards": {
                table: {key: fewer(domain) for key, domain in keys.items()} for table, keys in held["guards"].items()
            },
        }
        for file, held in registry.items()
    }


KINDS = ("key", "value", "record")


def kept_settings(written: list[dict], every_kind: bool) -> str:
    """What the settings step wrote and the target's save kept, each by its kind, file, table and key."""
    missing = [kind for kind in KINDS if kind not in {item["kind"] for item in written}]
    if every_kind and missing:
        raise ValueError(f"the settings step wrote no {', '.join(missing)} the target lacks")
    return ", ".join(
        f"{item['kind']} {item['file']} [{item['table']}] {item['key']} = {item['raw']}"
        + (f" ({entry_text(item['entry'])})" if "entry" in item else "")
        for item in written
    )


def entry_text(entry: dict) -> str:
    """A record entry by its table, key, action and any switch; a path with a segment a dot would split is shown whole."""
    path = entry["path"]
    bare = all(re.fullmatch(r"[A-Za-z0-9_-]+", part) for part in path)
    table = f"[{'.'.join(path)}]" if bare else json.dumps(path)
    return " ".join([table, entry["key"], entry["action"], *([entry["switch"]] if "switch" in entry else [])])


def settings_written(root: Path, every_kind: bool) -> str:
    return kept_settings(json.loads((root / "rehearsal_settings.json").read_text(encoding="utf-8")), every_kind)


def rehearse_source(root: Path) -> str:
    install_secret_writer(root)
    seeded(root, SOURCE, "", "source tree")
    dumped = root / "target_registry.json"
    dumped.write_text(json.dumps(older(json.loads(dumped.read_text(encoding="utf-8")))), encoding="utf-8")
    upgraded = stage(root, SOURCE, "upgrade")
    refused = [refused_by_unknown_floor(root, SOURCE, store) for store in ("coding.db", "history.db", "memory.db")]
    done = back_and_forth(root, SOURCE, SOURCE, upgraded)
    unchanged([s.records for s in done])
    return (
        f"Verified the source tree in every role: {outcomes(done[1].receipt)}; "
        f"refused by unknown floor {UNKNOWN_FLOOR}: {', '.join(refused)}; "
        f"kept across the rollback: {settings_written(root, every_kind=True)}"
    )


def main() -> str:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", action="store_true", help="run every stage on this checkout's test build")
    for argument in ("baseline", "reader", "candidate"):
        parser.add_argument(argument, type=Path, nargs="?", help="path to the extracted app-engine executable")
    args = parser.parse_args()
    engines = (args.baseline, args.reader, args.candidate)
    given = [engine for engine in engines if engine is not None]
    if (args.source and given) or (not args.source and len(given) != 3):
        parser.error("give --source alone, or the baseline, reader and candidate engines")
    with tempfile.TemporaryDirectory(prefix="fermix-rollback-") as folder:
        if args.source:
            return rehearse_source(Path(folder))
        try:
            target = rollback_target.load(HERE / "rollback_target.json")
        except ValueError as error:
            raise SystemExit(str(error)) from error
        if isinstance(target, str):
            raise SystemExit(target)
        return rehearse(Path(folder), *map(packaged, engines), target)


if __name__ == "__main__":
    print(main())
