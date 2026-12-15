#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# ///
"""Snapshot and restore a disposable eval home's seeded state.

`capability-daemon.sh up` takes the snapshot right after seeding, with the daemon
still down, and `capability-daemon.sh reset` stops the daemon, restores it and
starts the daemon again, so each attempt of an isolated companion, phone-call or
`state:` case (`run_eval.py --reset-home`) and each trial of a `checker.state` task
(`run_capability.py`) starts from the world the seed made rather than from what the
previous case's model left behind: a watcher it created, a memory directive it
stored, a conversation about the same seeded job.

What is kept is what `seed_capability_home.reset_state` clears (`STATE_DIRS` and
`STATE_FILES`: memory.db with its -wal and -shm, the memory/ tree, skills, job runs,
journals, grants, bootstrap, browser, harness and eval-mcp, and the coding store
device/coding.db with its -wal and -shm, whose sign-in marks a run writes; the rest
of device/ is left alone) plus config.toml and
machine.toml (the sandbox the seed set, which a grant changes). An
entry absent from the snapshot is removed on restore, as the seed left it.
auth.json is not kept: the daemon may rotate an OAuth refresh token in it, and
putting the old one back would sign the eval home out.

Each snapshot carries an id of its own (`SNAPSHOT_ID`, inside the snapshot, never
restored into the home). The keeper `up` starts holds the id of the snapshot that `up`
took (bin/eval_daemon_keeper.py), and restores only that one: a snapshot taken again
since is not the world its daemon started from.

  eval_home_state.py snapshot HOME   take it (daemon down; replaces an older one)
  eval_home_state.py restore HOME    put it back (daemon down)
  eval_home_state.py check HOME      refuse unless HOME is a disposable eval home
                                     holding a snapshot; reads nothing else
  eval_home_state.py lockfile HOME   print <HOME>/owner.lock, the file whose lock
                                     marks the home's one owner (the home is made
                                     when absent)
  eval_home_state.py own HOME FD     take that lock on descriptor FD, which the
                                     calling shell opened on the file and keeps
                                     open while it owns the home; exit 3 when
                                     another owner holds it

`capability-daemon.sh` owns the home this way for the whole of an `up`, `down` or
`run`, so two of them never seed, snapshot, start or stop one home at once. The lock
belongs to the shell's open file, not to this helper, so it lasts after the helper
exits and is released when the shell's descriptor closes, on every path, a SIGKILL
included. The seed, the snapshot and a restore remove only the entries they name, so
the lock file outlives them.

Every mode first refuses a home that is not disposable, with the seeder's own guard
(`seed_capability_home.disposable_home`: the leaf names eval or e2e, the home is no
symlink, and it is never ~/.fermix, ~/.fermix-dev or ~), before it reads or writes
anything in it.
"""

from __future__ import annotations

import argparse
import fcntl
import os
import secrets
import shutil
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import seed_capability_home as seed  # noqa: E402
from evallib import safe_rm  # noqa: E402

SNAPSHOT_DIR = "eval-snapshot"
PARTIAL_DIR = "eval-snapshot.partial"
SNAPSHOT_ID = "snapshot_id"
OWNER_LOCK = "owner.lock"
# The exit of `own` when another owner holds the home: capability-daemon.sh's refusal.
OWNED_ELSEWHERE = 3
KEPT = seed.STATE_DIRS + seed.STATE_FILES + ("config.toml", seed.MACHINE_FILE)


def down_home(home: str, what: str) -> str:
    """The home as a realpath: disposable, present, and with no daemon answering it.

    memory.db is copied and replaced whole, which is consistent only while nothing
    writes it, so both directions refuse a home a daemon answers."""
    resolved = seed.disposable_home(home, what)
    if not os.path.isdir(resolved):
        seed.die(f"refusing to {what} a home that does not exist: {home}")
    if seed.daemon_answers(resolved):
        seed.die(f"a daemon is answering for {resolved}: stop it before you {what} the "
                 "seeded state, which is consistent only with the daemon down")
    return resolved


def _remove(path: str, home: str) -> None:
    """Remove one kept entry, strictly under the home, never through a symlink."""
    if os.path.islink(path):
        seed.die(f"refusing a symlink among the eval home's kept state: {path}")
    if os.path.isdir(path):
        safe_rm.rm_rf(path, home, min_below=1)
    elif os.path.exists(path):
        os.remove(safe_rm.check(path, home, min_below=1))


def _copy(source: str, dest: str) -> None:
    if os.path.islink(source):
        seed.die(f"refusing a symlink among the eval home's kept state: {source}")
    # A kept entry may sit below the home's top (device/coding.db); its folder is
    # private, as the engine makes it.
    os.makedirs(os.path.dirname(dest), mode=0o700, exist_ok=True)
    if os.path.isdir(source):
        shutil.copytree(source, dest, symlinks=True)
    else:
        shutil.copy2(source, dest)


def snapshot(home: str) -> str:
    """Copy the seeded state into `<home>/eval-snapshot`, replacing an older one."""
    resolved = down_home(home, "snapshot")
    if not os.path.isfile(os.path.join(resolved, "config.toml")):
        seed.die(f"no config.toml in {resolved}: snapshot a home the seeder has seeded")
    partial = os.path.join(resolved, PARTIAL_DIR)
    final = os.path.join(resolved, SNAPSHOT_DIR)
    _remove(partial, resolved)
    os.mkdir(partial)
    for name in KEPT:
        source = os.path.join(resolved, name)
        if os.path.lexists(source):
            _copy(source, os.path.join(partial, name))
    with open(os.path.join(partial, SNAPSHOT_ID), "w", encoding="utf-8") as fh:
        fh.write(secrets.token_hex(8) + "\n")
    _remove(final, resolved)
    os.rename(partial, final)
    return final


def restore(home: str) -> None:
    """Put every kept entry back as the snapshot holds it, and remove the rest."""
    resolved = down_home(home, "restore")
    saved = snapshot_path(resolved)
    for name in KEPT:
        live = os.path.join(resolved, name)
        _remove(live, resolved)
        kept = os.path.join(saved, name)
        if os.path.lexists(kept):
            _copy(kept, live)


def snapshot_id(home: str) -> str | None:
    """The id the home's snapshot was taken with, or None when it holds no snapshot
    or one taken before snapshots carried an id."""
    path = os.path.join(os.path.expanduser(home), SNAPSHOT_DIR, SNAPSHOT_ID)
    if not os.path.isfile(path):
        return None
    with open(path, encoding="utf-8") as fh:
        return fh.read().strip() or None


def snapshot_path(home: str) -> str:
    """`<home>/eval-snapshot`, refused unless the home is disposable and holds one."""
    resolved = seed.disposable_home(home, "reset")
    saved = os.path.join(resolved, SNAPSHOT_DIR)
    if not os.path.isfile(os.path.join(saved, "config.toml")):
        seed.die(f"no seeded-state snapshot in {resolved}: run `capability-daemon.sh down`, "
                 "then `up`, which takes one once seeding ends")
    return saved


def owner_lock_path(home: str) -> str:
    """`<home>/owner.lock`, refused unless the home is disposable and the file is no
    symlink; the home is made when absent, so a fresh machine's first `up` has one."""
    resolved = seed.disposable_home(home, "own")
    os.makedirs(resolved, mode=0o700, exist_ok=True)
    path = os.path.join(resolved, OWNER_LOCK)
    if os.path.islink(path):
        seed.die(f"refusing a symlinked owner lock: {path}")
    return path


def own(home: str, fd: int) -> str:
    """Take the home's owner lock on `fd`, an open descriptor on owner_lock_path(home)
    that the caller keeps; another owner's lock refuses (exit OWNED_ELSEWHERE)."""
    path = owner_lock_path(home)
    try:
        same = os.path.samestat(os.fstat(fd), os.stat(path))
    except OSError as exc:
        seed.die(f"cannot compare descriptor {fd} with {path}: {exc}")
    if not same:
        seed.die(f"descriptor {fd} is not open on {path}")
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        print(f"eval_home_state: another `capability-daemon.sh up`, `down` or `run` owns "
              f"{os.path.dirname(path)} ({path} is locked); wait for it to end, then run "
              "this again", file=sys.stderr)
        raise SystemExit(OWNED_ELSEWHERE)
    return path


def main(argv: list[str] | None = None) -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("mode", choices=("snapshot", "restore", "check", "lockfile", "own"))
    parser.add_argument("home")
    parser.add_argument("fd", nargs="?", type=int)
    args = parser.parse_args(argv)
    if (args.fd is None) != (args.mode != "own"):
        parser.error("own takes the descriptor FD, and only own does")
    if args.mode == "lockfile":
        print(owner_lock_path(args.home))
    elif args.mode == "own":
        own(args.home, args.fd)
    elif args.mode == "snapshot":
        print(f"snapshot of the seeded state: {snapshot(args.home)}")
    elif args.mode == "restore":
        restore(args.home)
        print(f"restored the seeded state of {seed.disposable_home(args.home, 'restore')}")
    else:
        print(f"seeded-state snapshot: {snapshot_path(args.home)}")


if __name__ == "__main__":
    main()
