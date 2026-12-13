# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Fake helper releases for the pin scripts' tests (test_pin_iroh_helper.py,
test_pin_sip_helper.py): minimal ELF and Mach-O headers, a release served by
URL with honest sidecars unless a test overrides one, and a runner standing in
for cosign and the helper. Nothing here reaches the network or runs a binary."""

import hashlib
import struct
import subprocess
from pathlib import Path

import pinned_helper as shared

PT_LOAD = 1
COSIGN = "/fake/bin/cosign"


def elf(machine=shared.EM_X86_64, *, interp=False, elf_class=2):
    """A minimal ELF: header, a PT_LOAD, and (when asked) a PT_INTERP after it."""

    types = [PT_LOAD, shared.PT_INTERP] if interp else [PT_LOAD]
    ident = b"\x7fELF" + bytes([elf_class, 1, 1]) + bytes(9)
    header = struct.pack("<16sHHIQQQIHHHHHH", ident, 3, machine, 1, 0, 64, 0, 0, 64, 56, len(types), 0, 0, 0)
    tables = b"".join(struct.pack("<IIQQQQQQ", kind, 5, 0, 0, 0, 0, 0, 0) for kind in types)
    return header + tables + f"static helper for machine {machine}".encode()


def macho(cpu=shared.CPU_TYPE_ARM64, magic=shared.MH_MAGIC_64):
    return struct.pack("<IiiIIIII", magic, cpu, 0, 2, 0, 0, 0, 0) + f"thin helper for {cpu:#x}".encode()


def fat_macho():
    return struct.pack(">II", 0xCAFEBABE, 2) + bytes(40)


def good_binaries(helper):
    """{asset: bytes} of the shape each of the helper's targets needs."""

    return {
        spec["asset"]: macho(spec["cpu"]) if spec["format"] == "macho" else elf(spec["cpu"])
        for spec in helper.targets.values()
    }


def sha(data):
    return hashlib.sha256(data).hexdigest()


class FakeRelease:
    """The helper's release `tag`, its files by URL, with each sidecar and
    SHA256SUMS written honestly unless a test overrides one. `notices=None` is
    a release without them."""

    def __init__(self, helper, tag, binaries=None, *, notices, sidecars=None, sums=None):
        self.helper = helper
        self.tag = tag
        self.binaries = binaries or good_binaries(helper)
        self.notices = notices
        self.sidecars = sidecars or {}
        self.sums = sums or {}
        self.fetched = []

    def files(self):
        files, lines = {}, []
        notices = {} if self.notices is None else {self.helper.notices_asset: self.notices}
        for asset, data in sorted({**self.binaries, **notices}.items()):
            digest = self.sidecars.get(asset, sha(data))
            files[asset] = data
            files[f"{asset}.sha256"] = f"{digest}  {asset}\n".encode()
            files[f"{asset}.sig"] = b"signature"
            files[f"{asset}.pem"] = b"certificate"
            lines.append(f"{self.sums.get(asset, sha(data))}  {asset}")
        files["SHA256SUMS"] = ("\n".join(lines) + "\n").encode()
        return files

    def fetch(self, url):
        self.fetched.append(url)
        prefix = self.helper.release_url(self.tag, "")
        name = url.removeprefix(prefix)
        files = self.files()
        if not url.startswith(prefix) or name not in files:
            raise shared.PinError(f"{url} answered HTTP 404")
        return files[name]


class FakeRunner:
    """cosign answers `cosign_exit` (for `cosign_refuses` alone, when it names an
    asset); the helper prints `hello` and exits `helper_exit`, and under
    `--version` prints `version` and exits `version_exit`."""

    def __init__(self, *, hello, version, cosign_exit=0, cosign_refuses=None, helper_exit=0, version_exit=0):
        self.cosign_exit = cosign_exit
        self.cosign_refuses = cosign_refuses
        self.hello = hello
        self.helper_exit = helper_exit
        self.version = version
        self.version_exit = version_exit
        self.cosign_calls = []
        self.helper_calls = []
        self.paths_seen = []

    def __call__(self, command, **kwargs):
        if command[0] == COSIGN:
            self.cosign_calls.append(command)
            self.paths_seen.append(Path(command[-1]))
            refused = self.cosign_refuses in (None, Path(command[-1]).name)
            exit_code = self.cosign_exit if refused else 0
            stderr = "" if exit_code == 0 else "error: none of the expected identities matched"
            return subprocess.CompletedProcess(command, exit_code, "", stderr)
        self.helper_calls.append((command, kwargs))
        self.paths_seen.append(Path(command[0]))
        if command[1:] == ["--version"]:
            stderr = b"" if self.version_exit == 0 else b"error: unexpected argument"
            return subprocess.CompletedProcess(command, self.version_exit, self.version, stderr)
        return subprocess.CompletedProcess(command, self.helper_exit, self.hello, b"")


def with_cosign(name):
    return COSIGN if name == "cosign" else None


def without_cosign(_name):
    return None
