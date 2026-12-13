# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""The one way a helper the engine's release trees carry is pinned.

`pin_iroh_helper.py` (fermix-iroh, M62 stage 5) and `pin_sip_helper.py`
(fermix-sip, M108) are this module given one `Helper` each: the helper's name,
its repository, its pin, what its `hello` adds to the protocol version and the
exact line its `--version` prints. Each script's docstring states the proofs a
pin is made from; they are the same for every helper, and they live here.

Every download goes through `fetch` and every subprocess through `runner`, so
the whole flow is reachable from a test with no network and no cosign.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import platform
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request
from dataclasses import dataclass
from pathlib import Path

# 2 since a pin names the notices: a reader that knows only 1 would place a
# helper without them, so it refuses this pin instead.
SCHEMA_VERSION = 2
RELEASE_WORKFLOW = ".github/workflows/release.yml"
OIDC_ISSUER = "https://token.actions.githubusercontent.com"
MACOS_TEAM_ID = "54A57TH9BJ"
TAG_RE = re.compile(r"^v(?P<version>\d+\.\d+\.\d+)$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")

# The protocols give a helper 10 s to say hello and 5 s to exit after a
# shutdown, which end of stdin is; past both it is not a helper that works.
# `--version` runs under the same bound.
HELLO_TIMEOUT_SECONDS = 15
DOWNLOAD_TIMEOUT_SECONDS = 120

ELF_MAGIC = b"\x7fELF"
ELF_CLASS_64 = 2
ELF_DATA_LSB = 1
ELF_HEADER = struct.Struct("<16sHHIQQQIHHHHHH")
ELF_PROGRAM_HEADER = struct.Struct("<IIQQQQQQ")
PT_INTERP = 3
PN_XNUM = 0xFFFF
EM_X86_64 = 62
EM_AARCH64 = 183

MH_MAGIC_64 = 0xFEEDFACF
MH_MAGIC = 0xFEEDFACE
FAT_MAGICS = (0xCAFEBABE, 0xCAFEBABF)
CPU_TYPE_X86_64 = 0x01000007
CPU_TYPE_ARM64 = 0x0100000C

# Target keys are the Burrito target aliases the release already uses; the
# order here is the order a pin lists them in. Each asset is `<name>-<suffix>`.
TARGET_SHAPES = {
    "macos_aarch64": {"suffix": "macos-aarch64", "format": "macho", "cpu": CPU_TYPE_ARM64},
    "macos_x86_64": {"suffix": "macos-x86_64", "format": "macho", "cpu": CPU_TYPE_X86_64},
    "linux_aarch64": {"suffix": "linux-aarch64", "format": "elf", "cpu": EM_AARCH64},
    "linux_x86_64": {"suffix": "linux-x86_64", "format": "elf", "cpu": EM_X86_64},
}

HOST_TARGETS = {
    ("Darwin", "arm64"): "macos_aarch64",
    ("Darwin", "x86_64"): "macos_x86_64",
    ("Linux", "aarch64"): "linux_aarch64",
    ("Linux", "arm64"): "linux_aarch64",
    ("Linux", "x86_64"): "linux_x86_64",
}

SIDECARS = (".sha256", ".sig", ".pem")


class PinError(Exception):
    """The pin cannot be made or checked; the message names the target and the stage."""


@dataclass(frozen=True)
class Helper:
    """One pinned helper, as the pin script for it names it.

    `hello_fields` are what its `hello` declares beside `protocol_version` and
    `helper_version`, each a non-empty version string the pin records after
    `protocol_version`; `version_line` is the exact `--version` output, formatted
    with `version` and those fields.
    """

    name: str
    script: str
    repository: str
    pin_path: Path
    hello_fields: tuple[str, ...]
    version_line: str

    @property
    def targets(self) -> dict[str, dict]:
        """{target: {asset, format, cpu}} in the order a pin lists them."""

        return {
            target: {"asset": f"{self.name}-{shape['suffix']}", "format": shape["format"], "cpu": shape["cpu"]}
            for target, shape in TARGET_SHAPES.items()
        }

    @property
    def notices_asset(self) -> str:
        """The third-party notices of what is compiled into the helper: one file
        for all four targets, which every tree carries beside it."""

        return f"{self.name}-THIRD-PARTY-NOTICES.txt"

    def certificate_identity(self, tag: str) -> str:
        return f"https://github.com/{self.repository}/{RELEASE_WORKFLOW}@refs/tags/{tag}"

    def release_url(self, tag: str, name: str) -> str:
        return f"https://github.com/{self.repository}/releases/download/{tag}/{name}"

    def expected_version_line(self, version: str, hello: dict) -> str:
        return self.version_line.format(version=version, **{field: hello[field] for field in self.hello_fields})

    def parse_hello(self, asset: str, stdout: bytes, version: str) -> dict:
        """`protocol_version`, `helper_version` and the helper's own fields from its first line."""

        try:
            first = stdout.decode("utf-8").split("\n", 1)[0]
            hello = json.loads(first)
        except (UnicodeDecodeError, json.JSONDecodeError):
            raise PinError(f"{asset}'s first stdout line is not JSON: {stdout[:200]!r}") from None
        if not isinstance(hello, dict) or hello.get("event") != "hello":
            raise PinError(f"{asset}'s first stdout line is not a hello event: {first!r}")
        protocol, helper = hello.get("protocol_version"), hello.get("helper_version")
        if not _integer(protocol):
            raise PinError(f"{asset}'s hello carries protocol_version {protocol!r}, not an integer")
        for field in self.hello_fields:
            if not _text(hello.get(field)):
                raise PinError(f"{asset}'s hello carries {field} {hello.get(field)!r}, not a version")
        if helper != version:
            raise PinError(f"{asset}'s hello reports helper_version {helper!r}, and the tag is v{version}")
        return {
            "protocol_version": protocol,
            "helper_version": helper,
            **{field: hello[field] for field in self.hello_fields},
        }

    def build_pin(self, tag: str, hello: dict, digests: dict[str, str], notices_sha256: str) -> dict:
        """The pin in its one key order; `hello` gives `protocol_version` and the
        helper's own fields, `digests` is {target: sha256}."""

        return {
            "schema_version": SCHEMA_VERSION,
            "repository": self.repository,
            "tag": tag,
            "version": version_of(tag),
            "protocol_version": hello.get("protocol_version"),
            **{field: hello.get(field) for field in self.hello_fields},
            "certificate_identity": self.certificate_identity(tag),
            "certificate_oidc_issuer": OIDC_ISSUER,
            "macos_team_id": MACOS_TEAM_ID,
            "notices": {"asset": self.notices_asset, "sha256": notices_sha256},
            "targets": {
                target: {"asset": spec["asset"], "sha256": digests[target]} for target, spec in self.targets.items()
            },
        }

    def hello_field_problems(self, pin: dict) -> list[str]:
        """`--check` does not re-run the hello, so the values it gave must at least be values."""

        problems = []
        if "protocol_version" in pin and not _integer(pin["protocol_version"]):
            problems.append(f"protocol_version: the pin has {pin['protocol_version']!r}, not an integer")
        for field in self.hello_fields:
            if field in pin and not _text(pin[field]):
                problems.append(f"{field}: the pin has {pin[field]!r}, not a version")
        return problems


def _integer(value) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _text(value) -> bool:
    return isinstance(value, str) and bool(value)


# ── pure helpers (no network, no subprocess, no filesystem) ─────────────────


def version_of(tag: str) -> str:
    """`0.1.0` for `v0.1.0`; anything else is refused."""

    match = TAG_RE.match(tag or "")
    if match is None:
        raise PinError(f"tag {tag!r} is not a release tag of the form vMAJOR.MINOR.PATCH")
    return match["version"]


def host_target(system: str, machine: str) -> str:
    target = HOST_TARGETS.get((system, machine))
    if target is None:
        raise PinError(
            f"this host is {system} {machine}, and the helper is released for "
            f"{', '.join(TARGET_SHAPES)}; make the pin on one of those"
        )
    return target


def parse_sha256sums(text: str) -> dict[str, str]:
    """{asset name: digest} from a `SHA256SUMS` body of `<digest>  <name>` lines."""

    sums: dict[str, str] = {}
    for number, line in enumerate(text.splitlines(), start=1):
        fields = line.split()
        if len(fields) != 2 or not SHA256_RE.match(fields[0]):
            raise PinError(f"SHA256SUMS line {number} is not `<sha256>  <name>`: {line!r}")
        digest, name = fields
        if name in sums:
            raise PinError(f"SHA256SUMS names {name} twice")
        sums[name] = digest
    return sums


def parse_sidecar(text: str, asset: str) -> str:
    """The digest a `<asset>.sha256` sidecar pins: one `<digest>  <asset>` line."""

    lines = text.splitlines()
    fields = lines[0].split() if len(lines) == 1 else []
    if len(fields) != 2 or not SHA256_RE.match(fields[0]) or fields[1] != asset:
        raise PinError(f"{asset}.sha256 is not one `<sha256>  {asset}` line: {text!r}")
    return fields[0]


def agree_digests(asset: str, actual: str, sidecar: str, sums: dict[str, str]) -> str:
    listed = sums.get(asset)
    if listed is None:
        raise PinError(f"SHA256SUMS does not list {asset}")
    if not actual == sidecar == listed:
        raise PinError(
            f"{asset}: the file hashes to {actual}, its .sha256 says {sidecar} "
            f"and SHA256SUMS says {listed}; the three must agree"
        )
    return actual


def check_elf(asset: str, data: bytes, machine: int) -> None:
    """A 64-bit little-endian ELF for `machine` with no `PT_INTERP` program header."""

    if len(data) < ELF_HEADER.size or data[:4] != ELF_MAGIC:
        raise PinError(f"{asset} is not an ELF file")
    ident, _, e_machine, _, _, phoff, _, _, _, phentsize, phnum, _, _, _ = ELF_HEADER.unpack_from(data)
    if ident[4] != ELF_CLASS_64 or ident[5] != ELF_DATA_LSB:
        raise PinError(f"{asset} is not a 64-bit little-endian ELF (class {ident[4]}, data {ident[5]})")
    if e_machine != machine:
        raise PinError(f"{asset} is an ELF for machine {e_machine}, and its target needs machine {machine}")
    if phentsize != ELF_PROGRAM_HEADER.size or phnum in (0, PN_XNUM):
        raise PinError(f"{asset} has a program header table this check cannot read ({phnum} of {phentsize} bytes)")
    if phoff + phnum * phentsize > len(data):
        raise PinError(f"{asset} is truncated: its program header table ends past the file")
    for index in range(phnum):
        (p_type, *_rest) = ELF_PROGRAM_HEADER.unpack_from(data, phoff + index * phentsize)
        if p_type == PT_INTERP:
            raise PinError(
                f"{asset} has a PT_INTERP program header, so it is dynamically linked; "
                "the trees carry only a static helper"
            )


def check_macho(asset: str, data: bytes, cpu: int) -> None:
    """A thin 64-bit Mach-O for exactly `cpu`; a fat (universal) file is refused."""

    if len(data) < 8:
        raise PinError(f"{asset} is not a Mach-O file")
    (big_endian_magic,) = struct.unpack_from(">I", data)
    magic, cputype = struct.unpack_from("<Ii", data)
    if big_endian_magic in FAT_MAGICS:
        raise PinError(f"{asset} is a fat (universal) Mach-O; the trees carry one thin binary per target")
    if magic == MH_MAGIC:
        raise PinError(f"{asset} is a 32-bit Mach-O")
    if magic != MH_MAGIC_64:
        raise PinError(f"{asset} is not a Mach-O file")
    if cputype != cpu:
        raise PinError(f"{asset} is a Mach-O for CPU {cputype:#010x}, and its target needs {cpu:#010x}")


def check_shape(helper: Helper, target: str, data: bytes) -> None:
    spec = helper.targets[target]
    if spec["format"] == "elf":
        check_elf(spec["asset"], data, spec["cpu"])
    else:
        check_macho(spec["asset"], data, spec["cpu"])


def check_notices(helper: Helper, data: bytes) -> None:
    """The notices are text a reader can open: non-empty and UTF-8."""

    if not data:
        raise PinError(f"{helper.notices_asset} is empty")
    try:
        data.decode("utf-8")
    except UnicodeDecodeError as error:
        raise PinError(f"{helper.notices_asset} is not UTF-8 text: {error}") from None


def render_pin(pin: dict) -> str:
    return json.dumps(pin, indent=2) + "\n"


def pin_differences(expected: dict, actual: dict) -> list[str]:
    """One sentence per field where the checked-in pin differs from the release."""

    want, have = _flatten(expected), _flatten(actual)
    differences = []
    for key in list(want) + [k for k in have if k not in want]:
        if key not in have:
            differences.append(f"{key}: missing from the pin")
        elif key not in want:
            differences.append(f"{key}: the pin has {have[key]!r}, which the release does not give")
        elif want[key] != have[key] or type(want[key]) is not type(have[key]):
            differences.append(f"{key}: the pin has {have[key]!r}, the release gives {want[key]!r}")
    return differences


def _flatten(value, prefix: str = "") -> dict:
    if not isinstance(value, dict):
        return {prefix: value}
    flat = {}
    for key, inner in value.items():
        flat.update(_flatten(inner, f"{prefix}.{key}" if prefix else key))
    return flat


# ── effectful (network, cosign, the helper, the filesystem) ─────────────────


def http_get(url: str) -> bytes:
    try:
        with urllib.request.urlopen(url, timeout=DOWNLOAD_TIMEOUT_SECONDS) as response:
            return response.read()
    except urllib.error.HTTPError as error:
        raise PinError(f"{url} answered HTTP {error.code}") from None
    except urllib.error.URLError as error:
        raise PinError(f"{url} could not be fetched: {error.reason}") from None


def resolve_cosign(which) -> str:
    cosign = which("cosign")
    if cosign is None:
        raise PinError("cosign is not on PATH; a pin is only made from signatures cosign has verified")
    return cosign


def download(helper: Helper, tag: str, name: str, workdir: Path, fetch) -> Path:
    path = workdir / name
    path.write_bytes(fetch(helper.release_url(tag, name)))
    return path


def cosign_verify(helper: Helper, cosign: str, tag: str, binary: Path, runner) -> None:
    identity = helper.certificate_identity(tag)
    command = [
        cosign, "verify-blob",
        "--certificate", f"{binary}.pem",
        "--signature", f"{binary}.sig",
        "--certificate-identity", identity,
        "--certificate-oidc-issuer", OIDC_ISSUER,
        str(binary),
    ]
    result = runner(command, capture_output=True, text=True, check=False)
    if result.returncode != 0:
        raise PinError(
            f"{binary.name}: cosign refused the signature for {identity} "
            f"(exit {result.returncode}): {(result.stderr or '').strip()}"
        )


def verify_asset(
    helper: Helper, asset: str, tag: str, sums: dict, workdir: Path, *, cosign: str, fetch, runner
) -> tuple[Path, str]:
    """Proofs 1 and 2 for one asset: (the download, its agreed digest)."""

    path = download(helper, tag, asset, workdir, fetch)
    for suffix in SIDECARS:
        download(helper, tag, asset + suffix, workdir, fetch)
    sidecar = parse_sidecar((workdir / f"{asset}.sha256").read_text(encoding="utf-8"), asset)
    digest = agree_digests(asset, hashlib.sha256(path.read_bytes()).hexdigest(), sidecar, sums)
    cosign_verify(helper, cosign, tag, path, runner)
    return path, digest


def verify_release(
    helper: Helper, tag: str, workdir: Path, *, cosign: str, fetch, runner
) -> tuple[dict[str, tuple[Path, str]], str]:
    """({target: (binary, digest)} for every target, the notices' digest), each proven by proofs 1 to 3."""

    effects = {"cosign": cosign, "fetch": fetch, "runner": runner}
    sums = parse_sha256sums(download(helper, tag, "SHA256SUMS", workdir, fetch).read_text(encoding="utf-8"))
    if helper.notices_asset not in sums:
        raise PinError(
            f"{tag} publishes no {helper.notices_asset} (SHA256SUMS does not list it); "
            "every tree carries the helper's third-party notices beside it"
        )
    verified = {}
    for target, spec in helper.targets.items():
        binary, digest = verify_asset(helper, spec["asset"], tag, sums, workdir, **effects)
        check_shape(helper, target, binary.read_bytes())
        verified[target] = (binary, digest)
    notices, notices_sha256 = verify_asset(helper, helper.notices_asset, tag, sums, workdir, **effects)
    check_notices(helper, notices.read_bytes())
    return verified, notices_sha256


def run_helper(binary: Path, arguments: list[str], runner):
    """Run the helper with stdin closed and an empty environment, under the hello's bound."""

    return runner(
        [str(binary), *arguments],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        env={},
        timeout=HELLO_TIMEOUT_SECONDS,
        check=False,
    )


def read_hello(helper: Helper, binary: Path, version: str, runner) -> dict:
    """Run the helper with stdin closed (end of stdin is a shutdown) and read its hello."""

    binary.chmod(0o755)
    try:
        result = run_helper(binary, [], runner)
    except subprocess.TimeoutExpired:
        raise PinError(f"{binary.name} did not exit within {HELLO_TIMEOUT_SECONDS} s of end of stdin") from None
    if result.returncode != 0:
        stderr = (result.stderr or b"").decode("utf-8", "replace").strip()
        raise PinError(f"{binary.name} exited {result.returncode} at end of stdin: {stderr}")
    return helper.parse_hello(binary.name, result.stdout or b"", version)


def read_version_line(helper: Helper, binary: Path, version: str, hello: dict, runner) -> None:
    """Run `--version` the way the hello ran and require the exact line the release verifiers require."""

    expected = helper.expected_version_line(version, hello)
    try:
        result = run_helper(binary, ["--version"], runner)
    except subprocess.TimeoutExpired:
        raise PinError(f"{binary.name} --version did not exit within {HELLO_TIMEOUT_SECONDS} s") from None
    if result.returncode != 0:
        stderr = (result.stderr or b"").decode("utf-8", "replace").strip()
        raise PinError(f"{binary.name} --version exited {result.returncode}: {stderr}")
    printed = (result.stdout or b"").decode("utf-8", "replace")
    if printed != expected:
        raise PinError(
            f"{binary.name} --version printed {printed!r}, and the release verifiers require exactly {expected!r}"
        )


def write_atomic(path: Path, text: str) -> None:
    """tmp-write and rename in the destination dir, so a failed run never leaves a torn pin."""

    tmp = path.with_name(path.name + ".tmp")
    try:
        tmp.write_text(text, encoding="utf-8")
        os.replace(tmp, path)
    finally:
        tmp.unlink(missing_ok=True)


def make_pin(helper: Helper, tag: str, pin_path: Path, *, fetch, runner, which, host) -> dict:
    """`--tag`: prove the release, read the host binary's hello and `--version`, write the pin."""

    version = version_of(tag)
    cosign = resolve_cosign(which)
    own_target = host_target(*host)
    with tempfile.TemporaryDirectory(prefix=f"{helper.name}-pin-") as tmp:
        verified, notices_sha256 = verify_release(helper, tag, Path(tmp), cosign=cosign, fetch=fetch, runner=runner)
        hello = read_hello(helper, verified[own_target][0], version, runner)
        read_version_line(helper, verified[own_target][0], version, hello, runner)
    digests = {target: digest for target, (_, digest) in verified.items()}
    pin = helper.build_pin(tag, hello, digests, notices_sha256)
    write_atomic(pin_path, render_pin(pin))
    return pin


def load_pin(pin_path: Path) -> tuple[dict, str]:
    try:
        text = pin_path.read_text(encoding="utf-8")
        pin = json.loads(text)
    except FileNotFoundError:
        raise PinError(f"{pin_path} does not exist; make it with --tag") from None
    except json.JSONDecodeError as error:
        raise PinError(f"{pin_path} is not JSON: {error}") from None
    if not isinstance(pin, dict):
        raise PinError(f"{pin_path} is not a JSON object")
    return pin, text


def check_pin(helper: Helper, pin_path: Path, *, fetch, runner, which) -> list[str]:
    """`--check`: every difference between the checked-in pin and the release it names."""

    pin, text = load_pin(pin_path)
    tag = pin.get("tag")
    version_of(tag)
    cosign = resolve_cosign(which)
    with tempfile.TemporaryDirectory(prefix=f"{helper.name}-pin-check-") as tmp:
        verified, notices_sha256 = verify_release(helper, tag, Path(tmp), cosign=cosign, fetch=fetch, runner=runner)
    digests = {target: digest for target, (_, digest) in verified.items()}
    # The hello is not re-run here, so the values it gave are taken from the
    # pin; the engine's own tests hold them to what it speaks.
    hello = {field: pin.get(field) for field in ("protocol_version", *helper.hello_fields)}
    expected = helper.build_pin(tag, hello, digests, notices_sha256)
    differences = pin_differences(expected, pin) + helper.hello_field_problems(pin)
    # Compared with the pin as this script would write it, not as the file's
    # own keys order it, so a hand-reordered pin is not the written form.
    if not differences and text != render_pin(expected):
        differences.append(f"{pin_path.name} is not in the form this script writes; regenerate it with --tag {tag}")
    return differences


def main(
    helper: Helper, description: str, argv=None, *, fetch=http_get, runner=subprocess.run, which=shutil.which, host=None
) -> int:
    parser = argparse.ArgumentParser(description=description, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--tag", help=f"the {helper.name} release tag to pin, vX.Y.Z")
    mode.add_argument("--check", action="store_true", help="verify the checked-in pin; change nothing")
    parser.add_argument("--pin", type=Path, default=helper.pin_path, help="the pin file (default: the checkout's)")
    arguments = parser.parse_args(argv)
    host = host or (platform.system(), platform.machine())
    effects = {"fetch": fetch, "runner": runner, "which": which}
    try:
        if arguments.check:
            return report_check(helper, arguments.pin, check_pin(helper, arguments.pin, **effects))
        pin = make_pin(helper, arguments.tag, arguments.pin, host=host, **effects)
    except (PinError, OSError) as error:
        print(f"{helper.script}: {error}", file=sys.stderr)
        return 1
    for target, entry in pin["targets"].items():
        print(f"{entry['sha256']}  {target}  {entry['asset']}")
    print(f"{pin['notices']['sha256']}  notices  {pin['notices']['asset']}")
    print(f"wrote {arguments.pin} for {helper.repository} {pin['tag']}")
    return 0


def report_check(helper: Helper, pin_path: Path, differences: list[str]) -> int:
    if differences:
        for difference in differences:
            print(f"{helper.script}: {pin_path.name} differs: {difference}", file=sys.stderr)
        return 1
    print(
        f"{pin_path} matches its release: digests, signatures and shapes verified for "
        f"{len(helper.targets)} targets and the notices"
    )
    return 0
