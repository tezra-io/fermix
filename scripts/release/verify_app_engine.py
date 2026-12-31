#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Verify one signed Fermix app-engine archive by launching its native runtime."""

import argparse
import hashlib
import json
import os
import platform
import pwd
import re
import shutil
import signal
import socket
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.request
from dataclasses import dataclass
from pathlib import Path, PurePosixPath

import package_app_engine as package

ARCHIVE_ROOT = package.ARCHIVE_ROOT
MAX_FRAME_BYTES = 4_194_304
MAX_ARCHIVE_ENTRIES = package.MAX_ENTRIES + 1
MAX_ARCHIVE_FILE_BYTES = 512 * 1024 * 1024
MAX_ARCHIVE_TOTAL_BYTES = 2 * 1024 * 1024 * 1024
COPY_CHUNK_BYTES = 64 * 1024
RUNTIME_TEMP_PARENT = Path("/tmp")
SMOKE_OPENAI_API_KEY = "fermix-release-smoke-not-a-real-key"
SMOKE_CONFIG = """\
[fermix_core.realtime]
enabled = true
"""
# The engine a Mac app ships searches Apple Maps through this helper (M72
# section 14); fermix_nif's Makefile builds it on the native macOS runners.
MAPS_HELPER_GLOB = "lib/fermix_nif-*/priv/fermix-maps"
MAPS_HELPER_CHECK = "fermix-maps: ok"
# The accessory link's serial helper (M91), built beside the disclaim shim. Its
# self-check is its usage refusal: with no command it opens no device and lists
# no port, so verification touches no serial hardware.
SERIAL_HELPER_GLOB = "lib/fermix_nif-*/priv/fermix_serial"
SERIAL_HELPER_USAGE = "fermix_serial: usage:"
SERIAL_HELPER_USAGE_EXIT = 64
# The pinned helpers: the release step puts each pinned build into the engine
# tree before the manifest inventories it, and its third-party notices beside
# its bin/.
PINNED_HELPER_NOTICES_NAME = "THIRD-PARTY-NOTICES.txt"
CHECKOUT_PRIV = Path(__file__).resolve().parents[2] / "apps/fermix_core/priv"
SHA256_PATTERN = re.compile(r"^[0-9a-f]{64}$")
VERSION_PATTERN = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+(?:[+-][0-9A-Za-z.-]+)?$")
SOURCE_COMMIT_PATTERN = re.compile(r"^[0-9A-Fa-f]{40}$")


class VerificationError(RuntimeError):
    """Raised when a published app-engine archive cannot be trusted or run."""


@dataclass(frozen=True)
class PinnedHelper:
    """One helper the engine carries from a pin: its name, its key (its priv
    directory is `<key>_helper`, and the result names it `<key>_helper` and
    `<key>_notices`), and the exact `--version` line its pin gives, formatted
    with the pin's `version` and the further pin fields it names."""

    name: str
    key: str
    version_line: str
    version_fields: tuple[str, ...]
    # The app engine is a Mac's, so this is the file `PinnedHelper.file_name/2`
    # gives a macOS target.
    file: str

    @property
    def glob(self):
        return f"lib/fermix_core-*/priv/{self.key}_helper/bin/{self.file}"

    @property
    def default_pin(self):
        return CHECKOUT_PRIV / f"{self.key}_helper/PIN.json"


# Reach from anywhere runs fermix-iroh (M62); a Grok phone call runs fermix-sip
# (M108).
IROH = PinnedHelper(
    "fermix-iroh", "iroh", "fermix-iroh {version} (iroh {iroh_version})", ("iroh_version",), "Fermix Network"
)
SIP = PinnedHelper("fermix-sip", "sip", "fermix-sip {version}", (), "fermix-sip")


@dataclass(frozen=True)
class HelperPin:
    """The build of one helper one target's engine must carry, as its PIN.json names it."""

    sha256: str
    version_line: str
    team_id: str
    notices_sha256: str


@dataclass(frozen=True)
class Timeouts:
    """Explicit bounds for release smoke verification."""

    startup_attempts: int = 180
    shutdown_attempts: int = 120
    poll_interval_seconds: float = 0.5
    health_timeout_seconds: float = 1.0
    management_timeout_seconds: float = 5.0
    stop_timeout_seconds: float = 15.0
    cleanup_timeout_seconds: float = 5.0
    # The helper's self-check touches no network; the bound is for a loaded
    # runner, or Rosetta translating the helper on its first run.
    helper_check_timeout_seconds: float = 30.0


DEFAULT_TIMEOUTS = Timeouts()


def extract_archive(archive_path, destination):
    """Safely extract one deterministic app-engine archive into a new directory."""
    archive = _regular_archive(archive_path)
    output = Path(destination).expanduser()
    if output.exists() or output.is_symlink():
        raise VerificationError("archive extraction directory already exists")

    output.mkdir(parents=False, mode=0o700)
    try:
        with tarfile.open(archive, mode="r:gz") as stream:
            members = _bounded_archive_members(stream)
            _validate_archive_members(members)
            _extract_members(stream, members, output)
    except (OSError, tarfile.TarError, VerificationError) as error:
        _remove_extraction(output, error)

    return output / ARCHIVE_ROOT


def verify_app_engine(
    archive_path,
    target,
    version,
    mode,
    *,
    iroh_pin,
    sip_pin,
    expected_source_commit=None,
    temp_parent=None,
    timeouts=DEFAULT_TIMEOUTS,
):
    """Validate, launch, probe, stop, and clean one app-engine archive."""
    _validate_inputs(
        archive_path, target, version, mode, expected_source_commit, timeouts
    )
    pinned_helpers = [(IROH, _helper_pin(IROH, iroh_pin, target)), (SIP, _helper_pin(SIP, sip_pin, target))]
    command_prefix = _command_prefix(target, mode)
    parent = _temporary_parent(temp_parent)

    with tempfile.TemporaryDirectory(
        prefix=f"fermix-engine-smoke-{target}-", dir=parent
    ) as temporary, tempfile.TemporaryDirectory(
        prefix="fxh-", dir=RUNTIME_TEMP_PARENT
    ) as runtime_temporary:
        return _verify_in_directories(
            archive_path,
            target,
            version,
            mode,
            command_prefix,
            Path(temporary),
            Path(runtime_temporary),
            expected_source_commit,
            pinned_helpers,
            timeouts,
        )


def _verify_in_directories(
    archive_path,
    target,
    version,
    mode,
    command_prefix,
    scratch,
    runtime_root,
    expected_source_commit,
    pinned_helpers,
    timeouts,
):
    release_root = extract_archive(archive_path, scratch / "archive")
    manifest = _validated_manifest(
        release_root, target, version, expected_source_commit
    )
    maps_helper = _verify_maps_helper(release_root, manifest, command_prefix, timeouts)
    serial_helper = _verify_serial_helper(release_root, manifest, command_prefix, timeouts)
    helpers = _verify_pinned_helpers(release_root, manifest, command_prefix, pinned_helpers, timeouts)
    coding_worker = _verify_coding_worker(release_root, version, command_prefix)
    fermix_home, environment = _runtime_environment(runtime_root, scratch)
    executable = release_root / "bin/fermix_app_engine"
    start_command = [*command_prefix, str(executable), "start"]
    log_path = scratch / "engine.log"
    process = None

    try:
        process = _start_engine(start_command, release_root, environment, log_path)
        runtime = _verify_started_engine(
            process,
            fermix_home,
            environment,
            manifest,
            timeouts,
            log_path,
        )
        result = _runtime_result(target, version, mode, fermix_home, manifest, runtime)
        return {
            **result,
            "coding_worker": coding_worker,
            "maps_helper": maps_helper,
            "serial_helper": serial_helper,
            **helpers,
        }
    except VerificationError:
        raise
    except (OSError, subprocess.SubprocessError) as error:
        raise VerificationError(f"runtime verification failed: {error}") from error
    finally:
        cleanup_error = _force_cleanup(process, timeouts)
        if cleanup_error is not None:
            raise VerificationError(f"app-engine process cleanup failed: {cleanup_error}")


def _verify_coding_worker(release_root, version, command_prefix):
    script = Path(__file__).with_name("verify_coding_worker.sh")
    try:
        result = subprocess.run(
            [*command_prefix, "/bin/sh", str(script), str(release_root), version],
            check=False, capture_output=True, text=True, timeout=45,
        )
    except (OSError, subprocess.SubprocessError) as error:
        raise VerificationError(f"coding worker check could not run: {error}") from error
    if result.returncode != 0:
        raise VerificationError(f"coding worker failed its release probe: {result.stderr.strip()}")
    return result.stdout.strip()


def _verify_maps_helper(release_root, manifest, command_prefix, timeouts):
    """The packaged engine carries one inventoried Apple Maps helper that runs here."""
    helpers = sorted(release_root.glob(MAPS_HELPER_GLOB))
    if len(helpers) != 1:
        raise VerificationError(
            f"the app engine must carry exactly one Apple Maps helper ({MAPS_HELPER_GLOB}), "
            f"found {len(helpers)}"
        )

    relative = helpers[0].relative_to(release_root).as_posix()
    listed = {entry["path"] for entry in manifest["inventory"]["entries"]}
    if relative not in listed:
        raise VerificationError(f"the engine manifest does not inventory {relative}")

    try:
        completed = subprocess.run(
            [*command_prefix, str(helpers[0]), "--check"],
            capture_output=True,
            text=True,
            timeout=timeouts.helper_check_timeout_seconds,
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as error:
        raise VerificationError(f"the Apple Maps helper could not run: {error}") from error

    if completed.returncode != 0 or completed.stdout.strip() != MAPS_HELPER_CHECK:
        words = completed.stderr.strip() or completed.stdout.strip() or "no output"
        raise VerificationError(
            f"the Apple Maps helper self-check failed (exit {completed.returncode}): {words}"
        )
    return relative


def _verify_serial_helper(release_root, manifest, command_prefix, timeouts):
    """The packaged engine carries one inventoried accessory serial helper that runs here."""
    helpers = sorted(release_root.glob(SERIAL_HELPER_GLOB))
    if len(helpers) != 1:
        raise VerificationError(
            f"the app engine must carry exactly one accessory serial helper "
            f"({SERIAL_HELPER_GLOB}), found {len(helpers)}"
        )

    relative = helpers[0].relative_to(release_root).as_posix()
    listed = {entry["path"] for entry in manifest["inventory"]["entries"]}
    if relative not in listed:
        raise VerificationError(f"the engine manifest does not inventory {relative}")

    try:
        completed = subprocess.run(
            [*command_prefix, str(helpers[0]), "--help"],
            capture_output=True,
            text=True,
            timeout=timeouts.helper_check_timeout_seconds,
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as error:
        raise VerificationError(f"the accessory serial helper could not run: {error}") from error

    usage = completed.stderr.strip()
    if completed.returncode != SERIAL_HELPER_USAGE_EXIT or not usage.startswith(SERIAL_HELPER_USAGE):
        words = usage or completed.stdout.strip() or "no output"
        raise VerificationError(
            f"the accessory serial helper self-check failed (exit {completed.returncode}): {words}"
        )
    return relative


def _verify_pinned_helpers(release_root, manifest, command_prefix, pinned_helpers, timeouts):
    """Each pinned helper and its notices, in order: {`<key>_helper`: path, `<key>_notices`: path}."""
    checked = {}
    for helper, pinned in pinned_helpers:
        relative = _verify_pinned_helper(helper, release_root, manifest, command_prefix, pinned, timeouts)
        checked[f"{helper.key}_helper"] = relative
        checked[f"{helper.key}_notices"] = _verify_pinned_notices(helper, release_root, relative, pinned)
    return checked


def _verify_pinned_helper(helper, release_root, manifest, command_prefix, pinned, timeouts):
    """The packaged engine carries one inventoried, pinned, team-signed build of `helper`."""
    helpers = sorted(release_root.glob(helper.glob))
    if len(helpers) != 1:
        raise VerificationError(
            f"the app engine must carry exactly one {helper.name} helper ({helper.glob}), "
            f"found {len(helpers)}"
        )

    executable = helpers[0]
    relative = executable.relative_to(release_root).as_posix()
    listed = {entry["path"] for entry in manifest["inventory"]["entries"]}
    if relative not in listed:
        raise VerificationError(f"the engine manifest does not inventory {relative}")

    # The digest first, so no bytes the pin does not name are executed.
    digest = hashlib.sha256(executable.read_bytes()).hexdigest()
    if digest != pinned.sha256:
        raise VerificationError(
            f"{relative} is not the pinned {helper.name} build for "
            f"{manifest['identity']['artifact_target']}: "
            f"expected sha256 {pinned.sha256}, found {digest}"
        )

    # The manifest inventories a Mach-O whatever its mode, so a listed, pinned
    # helper can still have lost its executable bit; named here, not left to
    # surface as a failed exec.
    if not os.access(executable, os.X_OK):
        mode = stat.S_IMODE(executable.stat().st_mode)
        raise VerificationError(
            f"the {helper.name} helper {relative} is not executable (mode {mode:04o})"
        )

    completed = _run_helper_command(
        [*command_prefix, str(executable), "--version"], f"the {helper.name} helper", timeouts
    )
    output = completed.stdout.strip()
    if completed.returncode != 0 or output != pinned.version_line:
        words = output or completed.stderr.strip() or "no output"
        raise VerificationError(
            f"the {helper.name} helper --version must print exactly '{pinned.version_line}', "
            f"got (exit {completed.returncode}): {words}"
        )

    _verify_helper_signature(helper, executable, relative, pinned.team_id, timeouts)
    return relative


def _verify_pinned_notices(helper, release_root, relative_helper, pinned):
    """The helper's third-party notices beside its bin/: one regular 0644 file, the pinned bytes.

    The manifest's inventory lists executables only and never names them; its
    tree digest, which `_validated_manifest` checks first, is what covers them.
    """
    relative = (PurePosixPath(relative_helper).parent.parent / PINNED_HELPER_NOTICES_NAME).as_posix()
    notices = release_root / relative
    if notices.is_symlink() or not notices.is_file():
        raise VerificationError(
            f"the app engine must carry the {helper.name} third-party notices as a regular file at {relative}"
        )

    mode = stat.S_IMODE(notices.stat().st_mode)
    if mode != 0o644:
        raise VerificationError(f"the {helper.name} notices {relative} must be mode 0644, found {mode:04o}")

    digest = hashlib.sha256(notices.read_bytes()).hexdigest()
    if digest != pinned.notices_sha256:
        raise VerificationError(
            f"{relative} is not the pinned {helper.name} notices: "
            f"expected sha256 {pinned.notices_sha256}, found {digest}"
        )
    return relative


def _verify_helper_signature(helper, executable, relative, team_id, timeouts):
    codesign = shutil.which("codesign")
    if codesign is None:
        raise VerificationError(f"{helper.name} signature verification requires the macOS codesign command")

    verified = _run_helper_command(
        [codesign, "--verify", "--strict", str(executable)], "codesign", timeouts
    )
    if verified.returncode != 0:
        words = verified.stderr.strip() or verified.stdout.strip() or "no output"
        raise VerificationError(
            f"{relative} does not pass codesign --verify --strict (exit {verified.returncode}): {words}"
        )

    # `codesign -dv` writes its signature details to stderr.
    details = _run_helper_command([codesign, "-dv", str(executable)], "codesign", timeouts)
    teams = [
        line.removeprefix("TeamIdentifier=")
        for line in details.stderr.splitlines()
        if line.startswith("TeamIdentifier=")
    ]
    if details.returncode != 0 or teams != [team_id]:
        found = ", ".join(teams) or "no TeamIdentifier"
        raise VerificationError(
            f"{relative} must be signed by team {team_id}, found {found} "
            f"(codesign -dv exit {details.returncode})"
        )


def _run_helper_command(command, name, timeouts):
    try:
        return subprocess.run(
            command,
            capture_output=True,
            text=True,
            timeout=timeouts.helper_check_timeout_seconds,
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as error:
        raise VerificationError(f"{name} could not run: {error}") from error


def _helper_pin(helper, path, target):
    """The build of `helper` its PIN.json names for this target, or a refusal naming the gap."""
    try:
        pin = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise VerificationError(f"cannot read the {helper.name} pin {path}: {error}") from error
    if not isinstance(pin, dict) or pin.get("schema_version") != 2:
        raise VerificationError(f"the {helper.name} pin {path} is not schema_version 2")

    targets = pin.get("targets")
    entry = targets.get(target) if isinstance(targets, dict) else None
    sha256 = entry.get("sha256") if isinstance(entry, dict) else None
    if not isinstance(sha256, str) or not SHA256_PATTERN.fullmatch(sha256):
        raise VerificationError(f"the {helper.name} pin {path} has no sha256 for {target}")

    notices = pin.get("notices")
    notices_sha256 = notices.get("sha256") if isinstance(notices, dict) else None
    if not isinstance(notices_sha256, str) or not SHA256_PATTERN.fullmatch(notices_sha256):
        raise VerificationError(f"the {helper.name} pin {path} has no sha256 for the notices")

    keys = ("version", *helper.version_fields, "macos_team_id")
    fields = {key: pin.get(key) for key in keys}
    if not all(isinstance(value, str) and value for value in fields.values()):
        raise VerificationError(f"the {helper.name} pin {path} must name {_names(keys)}")
    version_line = helper.version_line.format(**fields)
    return HelperPin(sha256, version_line, fields["macos_team_id"], notices_sha256)


def _names(words):
    return ", ".join(words[:-1]) + " and " + words[-1]


def _start_engine(command, release_root, environment, log_path):
    with log_path.open("wb") as log:
        return subprocess.Popen(
            command,
            cwd=release_root,
            env=environment,
            stdout=log,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )


def _verify_started_engine(
    process,
    fermix_home,
    environment,
    manifest,
    timeouts,
    log_path,
):
    _await_ready(process, fermix_home, environment, manifest, timeouts, log_path)
    protocol_version = manifest["protocols"]["management"]["current_version"]
    result = _management_hello(fermix_home / "daemon.sock", protocol_version, timeouts)
    runtime = _validate_runtime_identity(result, manifest, process.pid, environment)
    # The engine runs with Erlang distribution off (no epmd), so the generated
    # release's rpc-based `stop` cannot reach it; the management lifecycle is
    # the one sanctioned stop path, exactly as the app uses it.
    _management_lifecycle_stop(fermix_home / "daemon.sock", protocol_version, timeouts)
    _await_exit(process, timeouts, log_path)
    _verify_socket_cleanup(fermix_home)
    return runtime


def _runtime_result(target, version, mode, fermix_home, manifest, runtime):
    return {
        "target": target,
        "architecture": manifest["identity"]["architecture"],
        "version": version,
        "mode": mode,
        "pid": runtime["pid"],
        "fermix_home": str(fermix_home),
    }


def _regular_archive(value):
    candidate = Path(value).expanduser()
    if candidate.is_symlink() or not candidate.is_file():
        raise VerificationError("app-engine archive must be a regular file")
    return candidate.resolve()


def _bounded_archive_members(stream):
    members = []
    for member in stream:
        if len(members) >= MAX_ARCHIVE_ENTRIES:
            raise VerificationError("app-engine archive exceeds the entry limit")
        members.append(member)
    return members


def _validate_archive_members(members):
    if not members:
        raise VerificationError("app-engine archive is empty")
    if len(members) > MAX_ARCHIVE_ENTRIES:
        raise VerificationError("app-engine archive exceeds the entry limit")

    paths = []
    by_path = {}
    directories = set()
    symlinks = set()
    total_size = 0

    for member in members:
        path = _safe_archive_path(member.name)
        if path in by_path:
            raise VerificationError(f"duplicate archive entry: {path}")
        _validate_archive_kind(member)
        if member.mode & ~0o777:
            raise VerificationError(f"archive entry has unsafe mode bits: {path}")
        if member.isfile():
            if member.size > MAX_ARCHIVE_FILE_BYTES:
                raise VerificationError(f"archive file exceeds the size limit: {path}")
            total_size += member.size
            if total_size > MAX_ARCHIVE_TOTAL_BYTES:
                raise VerificationError("app-engine archive exceeds the expanded size limit")
        if member.isdir():
            directories.add(path)
        if member.issym():
            _safe_symlink_target(path, member.linkname)
            symlinks.add(path)
        paths.append(path)
        by_path[path] = member

    if paths != sorted(paths):
        raise VerificationError("app-engine archive entries must be sorted")
    if ARCHIVE_ROOT not in directories:
        raise VerificationError(f"archive root must be exactly {ARCHIVE_ROOT}/")

    for path in paths:
        if path != ARCHIVE_ROOT and not path.startswith(f"{ARCHIVE_ROOT}/"):
            raise VerificationError(f"archive entry is outside {ARCHIVE_ROOT}/: {path}")
        for ancestor in PurePosixPath(path).parents:
            if ancestor.as_posix() in symlinks:
                raise VerificationError(f"archive entry is below symlink: {path}")
        parent = PurePosixPath(path).parent.as_posix()
        if path != ARCHIVE_ROOT and parent not in directories:
            raise VerificationError(f"archive entry has an undeclared parent directory: {path}")


def _safe_archive_path(value):
    if not isinstance(value, str) or not value or len(value.encode("utf-8")) > 4_096:
        raise VerificationError("archive entry must be a bounded relative path")
    path = PurePosixPath(value)
    if path.is_absolute() or path.as_posix() != value:
        raise VerificationError(f"archive entry must use a normalized relative path: {value}")
    if "." in path.parts or ".." in path.parts:
        raise VerificationError(f"archive entry must use a normalized relative path: {value}")
    if len(path.parts) - 1 > package.MAX_DEPTH:
        raise VerificationError(f"archive entry exceeds the depth limit: {value}")
    return path.as_posix()


def _validate_archive_kind(member):
    if member.isdir() or member.isfile() or member.issym():
        return
    raise VerificationError(f"unsupported archive entry type: {member.name}")


def _safe_symlink_target(path, target):
    if not isinstance(target, str) or not target:
        raise VerificationError(f"symlink target is empty: {path}")
    target_path = PurePosixPath(target)
    if target_path.is_absolute():
        raise VerificationError(f"absolute symlink target is not relocatable: {path}")

    stack = list(PurePosixPath(path).parent.parts)
    for part in target_path.parts:
        if part in ("", "."):
            continue
        if part == "..":
            if not stack:
                raise VerificationError(f"symlink escapes archive root: {path}")
            stack.pop()
        else:
            stack.append(part)

    if not stack or stack[0] != ARCHIVE_ROOT:
        raise VerificationError(f"symlink escapes archive root: {path}")


def _extract_members(archive, members, output):
    directory_modes = []
    for member in members:
        relative = PurePosixPath(member.name)
        destination = output.joinpath(*relative.parts)
        if member.isdir():
            destination.mkdir(mode=0o700)
            directory_modes.append((destination, member.mode & 0o777))
        elif member.isfile():
            _extract_file(archive, member, destination)
        else:
            os.symlink(member.linkname, destination)

    for path, mode in reversed(directory_modes):
        path.chmod(mode)


def _extract_file(archive, member, destination):
    source = archive.extractfile(member)
    if source is None:
        raise VerificationError(f"cannot read archive file: {member.name}")

    written = 0
    with source, destination.open("xb") as output:
        while written < member.size:
            chunk = source.read(min(COPY_CHUNK_BYTES, member.size - written))
            if not chunk:
                raise VerificationError(f"archive file ended early: {member.name}")
            output.write(chunk)
            written += len(chunk)
        if source.read(1):
            raise VerificationError(f"archive file exceeds declared size: {member.name}")
    destination.chmod(member.mode & 0o777)


def _remove_extraction(output, failure):
    try:
        shutil.rmtree(output)
    except OSError as cleanup_error:
        raise VerificationError(
            f"archive extraction failed and cleanup failed: {cleanup_error}"
        ) from failure
    if isinstance(failure, VerificationError):
        raise failure
    raise VerificationError(f"cannot extract app-engine archive: {failure}") from failure


def _validate_inputs(
    archive_path, target, version, mode, expected_source_commit, timeouts
):
    archive = _regular_archive(archive_path)
    expected_name = f"fermix_app_engine_{target}.tar.gz"
    if archive.name != expected_name:
        raise VerificationError(f"archive name must be {expected_name}")
    if target not in package.ARCHITECTURES:
        raise VerificationError(f"unsupported app-engine target: {target}")
    if not isinstance(version, str) or not VERSION_PATTERN.fullmatch(version):
        raise VerificationError("version must be a semantic version without a leading v")
    if mode not in ("native", "rosetta"):
        raise VerificationError("execution mode must be native or rosetta")
    if expected_source_commit is not None and not SOURCE_COMMIT_PATTERN.fullmatch(
        expected_source_commit
    ):
        raise VerificationError("expected source commit must be a full commit SHA")
    _validate_timeouts(timeouts)


def _validate_timeouts(timeouts):
    if not isinstance(timeouts, Timeouts):
        raise VerificationError("timeouts must use the app-engine timeout policy")
    integer_fields = (timeouts.startup_attempts, timeouts.shutdown_attempts)
    number_fields = (
        timeouts.poll_interval_seconds,
        timeouts.health_timeout_seconds,
        timeouts.management_timeout_seconds,
        timeouts.stop_timeout_seconds,
        timeouts.cleanup_timeout_seconds,
        timeouts.helper_check_timeout_seconds,
    )
    if any(isinstance(value, bool) or not isinstance(value, int) or value <= 0 for value in integer_fields):
        raise VerificationError("timeout attempt counts must be positive integers")
    if any(isinstance(value, bool) or not isinstance(value, (int, float)) or value <= 0 for value in number_fields):
        raise VerificationError("timeout durations must be positive numbers")


def _command_prefix(target, mode):
    if platform.system() != "Darwin":
        raise VerificationError("app-engine runtime verification requires macOS")

    host = _normalized_architecture(platform.machine())
    expected = package.ARCHITECTURES[target]
    if mode == "native":
        if host != expected:
            raise VerificationError(
                f"native {target} verification requires {expected}, found {host}"
            )
        return []

    if target != "macos_x86_64" or host != "arm64":
        raise VerificationError("Rosetta verification requires macos_x86_64 on an arm64 host")
    arch = shutil.which("arch")
    if arch is None:
        raise VerificationError("Rosetta verification requires the macOS arch command")
    return [arch, "-x86_64"]


def _normalized_architecture(value):
    aliases = {"arm64": "arm64", "aarch64": "arm64", "x86_64": "x86_64", "amd64": "x86_64"}
    try:
        return aliases[value.lower()]
    except (AttributeError, KeyError) as error:
        raise VerificationError(f"unsupported host architecture: {value}") from error


def _temporary_parent(value):
    parent = Path(value or os.environ.get("RUNNER_TEMP") or tempfile.gettempdir()).expanduser().resolve()
    if not parent.is_dir():
        raise VerificationError("temporary parent must be an existing directory")
    return parent


def _validated_manifest(release_root, target, version, expected_source_commit):
    try:
        return package.validate_release(
            release_root, target, version, expected_source_commit
        )
    except package.PackageError as error:
        raise VerificationError(str(error)) from error


def _runtime_environment(runtime_root, scratch):
    home = runtime_root / "home"
    fermix_home = home / ".fermix"
    release_tmp = scratch / "release-tmp"
    home.mkdir(mode=0o700)
    fermix_home.mkdir(mode=0o700)
    release_tmp.mkdir(mode=0o700)
    _write_smoke_config(fermix_home)

    environment = {
        "HOME": str(home),
        "FERMIX_HOME": str(fermix_home),
        "OPENAI_API_KEY": SMOKE_OPENAI_API_KEY,
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "PORT": str(_available_port()),
        "RELEASE_TMP": str(release_tmp),
        "TMPDIR": str(runtime_root),
        "USER": _current_user(),
    }
    return fermix_home, environment


def _current_user():
    try:
        user = pwd.getpwuid(os.geteuid()).pw_name
    except (KeyError, OSError) as error:
        raise VerificationError("cannot resolve the smoke runtime user") from error
    if not user:
        raise VerificationError("cannot resolve the smoke runtime user")
    return user


def _write_smoke_config(fermix_home):
    path = fermix_home / "config.toml"
    try:
        with path.open("x", encoding="utf-8") as stream:
            stream.write(SMOKE_CONFIG)
        path.chmod(0o600)
    except OSError as error:
        raise VerificationError(f"cannot write smoke runtime config: {error}") from error


def _available_port():
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
        listener.bind(("127.0.0.1", 0))
        return listener.getsockname()[1]


def _await_ready(process, fermix_home, environment, manifest, timeouts, log_path):
    daemon_socket = fermix_home / "daemon.sock"
    realtime_socket = fermix_home / "realtime.sock"
    companion_socket = fermix_home / "companion.sock"
    browser_host_socket = fermix_home / "browser_host.sock"
    # The app engine on a Mac serves the Fermix app's native host (M76). A
    # listener that cannot bind lets the engine boot on without it, so only
    # this wait notices an engine that would ring nothing on the Mac.
    native_host_socket = fermix_home / "native_host.sock"
    daemon_ready = False
    realtime_ready = False
    companion_ready = False
    browser_host_ready = False
    native_host_ready = False
    health_ready = False

    for _attempt in range(timeouts.startup_attempts):
        code = process.poll()
        if code is not None:
            excerpt = _log_excerpt(log_path)
            raise VerificationError(f"app engine exited during startup with code {code}: {excerpt}")
        daemon_ready = _unix_socket(daemon_socket)
        realtime_ready = _unix_socket(realtime_socket)
        companion_ready = _unix_socket(companion_socket)
        browser_host_ready = _unix_socket(browser_host_socket)
        native_host_ready = _unix_socket(native_host_socket)
        if not health_ready:
            health_ready = _health_live(environment, manifest, timeouts)
        sockets_ready = (
            daemon_ready and realtime_ready and companion_ready and browser_host_ready
            and native_host_ready
        )
        if sockets_ready and health_ready:
            return
        time.sleep(timeouts.poll_interval_seconds)

    excerpt = _log_excerpt(log_path)
    raise VerificationError(
        "app engine did not become live before the startup deadline: "
        f"daemon_socket={str(daemon_ready).lower()} "
        f"realtime_socket={str(realtime_ready).lower()} "
        f"companion_socket={str(companion_ready).lower()} "
        f"browser_host_socket={str(browser_host_ready).lower()} "
        f"native_host_socket={str(native_host_ready).lower()} "
        f"health={str(health_ready).lower()}: {excerpt}"
    )


def _unix_socket(path):
    try:
        return stat.S_ISSOCK(path.stat().st_mode)
    except FileNotFoundError:
        return False
    except OSError as error:
        raise VerificationError(f"cannot inspect runtime socket {path.name}: {error}") from error


def _health_live(environment, manifest, timeouts):
    url = f"http://127.0.0.1:{environment['PORT']}/health/live"
    try:
        with urllib.request.urlopen(url, timeout=timeouts.health_timeout_seconds) as response:
            if response.status != 200:
                return False
            payload = json.loads(response.read(MAX_FRAME_BYTES + 1))
    except (OSError, urllib.error.URLError, json.JSONDecodeError):
        return False

    if not isinstance(payload, dict):
        return False

    identity = manifest["identity"]
    return payload.get("status") == "ok" and payload.get("app") == "fermix" and payload.get(
        "version"
    ) == identity["product_version"]


def _management_request(socket_path, protocol_version, method, params, timeouts, request_id):
    request = {
        "request_id": request_id,
        "protocol_version": protocol_version,
        "method": method,
        "params": params,
    }
    payload = json.dumps(request, separators=(",", ":")).encode("utf-8")

    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
            connection.settimeout(timeouts.management_timeout_seconds)
            connection.connect(str(socket_path))
            connection.sendall(struct.pack(">I", len(payload)) + payload)
            size = struct.unpack(">I", _recv_exact(connection, 4))[0]
            if size > MAX_FRAME_BYTES:
                raise VerificationError(f"management {method} response exceeds the frame limit")
            response = json.loads(_recv_exact(connection, size))
    except (OSError, json.JSONDecodeError, struct.error) as error:
        raise VerificationError(f"management {method} failed: {error}") from error

    if not isinstance(response, dict) or set(response) != {"request_id", "result"}:
        raise VerificationError(f"management {method} returned an invalid response envelope")
    if response["request_id"] != request_id or not isinstance(response["result"], dict):
        raise VerificationError(f"management {method} did not correlate its response")
    return response["result"]


def _management_hello(socket_path, protocol_version, timeouts):
    return _management_request(
        socket_path, protocol_version, "hello", {}, timeouts, "release-smoke"
    )


def _management_lifecycle_stop(socket_path, protocol_version, timeouts):
    prepared = _management_request(
        socket_path, protocol_version, "lifecycle.prepare", {}, timeouts, "release-smoke-stop-1"
    )
    lease = prepared.get("lease_id")
    if not isinstance(lease, str) or not lease:
        raise VerificationError("lifecycle.prepare returned no usable lease")
    committed = _management_request(
        socket_path,
        protocol_version,
        "lifecycle.commit",
        {"lease_id": lease},
        timeouts,
        "release-smoke-stop-2",
    )
    if committed.get("status") != "committed":
        raise VerificationError(f"lifecycle.commit did not commit: {committed}")


def _recv_exact(connection, size):
    chunks = []
    remaining = size
    while remaining:
        chunk = connection.recv(remaining)
        if not chunk:
            raise VerificationError("management connection closed before the response completed")
        chunks.append(chunk)
        remaining -= len(chunk)
    return b"".join(chunks)


def _validate_runtime_identity(result, manifest, process_pid, environment):
    if set(result) != {"protocol", "capabilities", "engine", "setup"}:
        raise VerificationError("management hello returned unexpected result fields")
    if result["protocol"] != manifest["protocols"]["management"]:
        raise VerificationError("management protocol range contradicts the engine manifest")

    capabilities = result["capabilities"]
    if not isinstance(capabilities, dict) or set(capabilities) != {"methods", "minimum_versions"}:
        raise VerificationError("management hello returned invalid capabilities")
    methods = capabilities["methods"]
    if not isinstance(methods, list) or "hello" not in methods or not all(isinstance(item, str) for item in methods):
        raise VerificationError("management hello does not advertise hello")
    _validate_minimum_versions(capabilities["minimum_versions"], methods)

    engine = result["engine"]
    expected_identity = manifest["identity"]
    if not isinstance(engine, dict) or set(engine) != {*expected_identity, "pid"}:
        raise VerificationError("management hello returned invalid engine identity fields")
    for key, expected in expected_identity.items():
        if engine[key] != expected:
            raise VerificationError(f"management engine identity mismatch: {key}")
    if engine["pid"] != str(process_pid):
        raise VerificationError("management engine PID does not match the launched process")

    setup = result["setup"]
    expected_setup = {"origin": f"http://127.0.0.1:{environment['PORT']}", "path": "/setup"}
    if setup != expected_setup:
        raise VerificationError("management setup endpoint contradicts the smoke runtime")
    return engine



def _validate_minimum_versions(minimum_versions, methods):
    """Protocol v2 publishes the minimum version of every method beside the catalog.

    A client reads it to degrade an older engine to a sentence instead of a
    crash, so a version that names a method the catalog does not carry, or a
    version below the window, would be advertising a door that is not there.
    """
    if not isinstance(minimum_versions, dict):
        raise VerificationError("management hello returned invalid minimum versions")
    for method, minimum in minimum_versions.items():
        if method not in methods:
            raise VerificationError(f"management hello pins a minimum version for an unknown method: {method}")
        if not isinstance(minimum, int) or isinstance(minimum, bool) or minimum < 1:
            raise VerificationError(f"management hello pins an invalid minimum version for {method}")


def _await_exit(process, timeouts, log_path):
    for _attempt in range(timeouts.shutdown_attempts):
        code = process.poll()
        if code is not None:
            if code != 0:
                excerpt = _log_excerpt(log_path)
                raise VerificationError(f"app engine exited with code {code}: {excerpt}")
            return
        time.sleep(timeouts.poll_interval_seconds)
    raise VerificationError("app engine did not exit before the shutdown deadline")


def _verify_socket_cleanup(fermix_home):
    for name in (
        "daemon.sock", "realtime.sock", "companion.sock", "browser_host.sock", "native_host.sock"
    ):
        path = fermix_home / name
        if os.path.lexists(path):
            raise VerificationError(f"{name} remained after app-engine shutdown")


def _force_cleanup(process, timeouts):
    if process is None or process.poll() is not None:
        return None
    try:
        os.killpg(process.pid, signal.SIGTERM)
        process.wait(timeout=timeouts.cleanup_timeout_seconds)
        return None
    except ProcessLookupError:
        return None
    except subprocess.TimeoutExpired:
        try:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait(timeout=timeouts.cleanup_timeout_seconds)
            return None
        except (OSError, subprocess.SubprocessError) as error:
            return str(error)
    except OSError as error:
        return str(error)


def _log_excerpt(path):
    try:
        with path.open("rb") as stream:
            stream.seek(0, os.SEEK_END)
            size = stream.tell()
            stream.seek(max(0, size - 4_096))
            return stream.read().decode("utf-8", errors="replace").strip() or "no log output"
    except OSError as error:
        return f"log unavailable: {error}"


def _arguments(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive")
    parser.add_argument("target", choices=sorted(package.ARCHITECTURES))
    parser.add_argument("version")
    parser.add_argument("source_commit")
    parser.add_argument("mode", choices=("native", "rosetta"))
    for helper in (IROH, SIP):
        parser.add_argument(
            f"--{helper.key}-pin",
            default=str(helper.default_pin),
            help=f"the {helper.name} PIN.json the engine's helper must match (default: this checkout's)",
        )
    return parser.parse_args(argv)


def main(argv=None):
    args = _arguments(argv)
    try:
        result = verify_app_engine(
            args.archive,
            args.target,
            args.version,
            args.mode,
            iroh_pin=args.iroh_pin,
            sip_pin=args.sip_pin,
            expected_source_commit=args.source_commit,
        )
    except VerificationError as error:
        print(f"verify_app_engine.py: {error}", file=sys.stderr)
        return 1
    print(json.dumps(result, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
