#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Hermetic tests for the checks verify_linux_package.sh runs on a built
package: the Landlock shim check and the pinned helper check are the script's
own `landlock_shim_check` and `pinned_helper_check` texts, run against a fake
payload that a stand-in `fermix` names, the check of what the package needs is
its `curl_dependency_check`, run against stand-ins for the package tools, and
the pins are read by the script itself, which stops before it would install
anything."""

import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("verify_linux_package.sh")
COPYRIGHT = Path(__file__).resolve().parents[2] / "packaging/linux/copyright"
DOC_DIR = "/usr/share/doc/fermix"
IROH_LICENSE_LINE = "One crate in the helper, attohttpc, is under the Mozilla Public License 2.0."
SIP_LICENSE_LINE = "One module in the helper, diago, is under the Mozilla Public License 2.0."


def script_text(variable):
    lines = SCRIPT.read_text(encoding="utf-8").splitlines()
    start = lines.index(f"{variable}='")
    end = lines.index("'", start + 1)
    return "\n".join(lines[start + 1 : end]) + "\n"


def landlock_shim_check():
    return script_text("landlock_shim_check")


def script_function(name):
    """One function of the script, from its `name() {` line to its closing `}`."""
    lines = SCRIPT.read_text(encoding="utf-8").splitlines()
    start = lines.index(f"{name}() {{")
    end = lines.index("}", start + 1)
    return "\n".join(lines[start : end + 1]) + "\n"


def sha256(data):
    return hashlib.sha256(data).hexdigest()


class WorkerPackageTest(unittest.TestCase):
    def test_both_installed_package_families_probe_the_extracted_worker(self):
        body = SCRIPT.read_text(encoding="utf-8")
        self.assertIn("verify_coding_worker.sh", body)
        self.assertIn('sh -c "$WORKER_CHECK" worker-check "$(fermix maintenance directory)" "$PRODUCT_VERSION"', body)
        self.assertIn('sh "$worker_check" "$(fermix maintenance directory)" "$version"', body)


class CurlDependencyCheckTest(unittest.TestCase):
    """What the package asks its package manager for, read as `dpkg-deb` and
    `rpm` print it. The stand-ins answer exactly the one form of each that the
    check uses (anything else exits 64)."""

    READS = {"deb": ("dpkg-deb", "-f {package} Depends"), "rpm": ("rpm", "-qp --requires {package}")}

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="fermix-linux-package-curl-")
        self.bin = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def _run(self, kind, needs, status=0):
        package = f"/invented/fermix.{kind}"
        name, asked = self.READS[kind]
        tool = self.bin / name
        tool.write_text(
            f'#!/bin/sh\n[ "$*" = "{asked.format(package=package)}" ] || exit 64\n'
            f"cat <<'NEEDS'\n{needs}\nNEEDS\nexit {status}\n",
            encoding="utf-8",
        )
        tool.chmod(0o755)
        return subprocess.run(
            ["sh", "-c", script_text("curl_dependency_check"), "curl-dependency-check", kind, package],
            env={**os.environ, "PATH": f"{self.bin}:{os.environ['PATH']}"},
            text=True,
            capture_output=True,
            check=False,
        )

    def test_accepts_a_package_that_asks_for_curl(self):
        rpm = "/bin/sh\n/usr/bin/curl\nrpmlib(CompressedFileNames) <= 3.0.4-1"
        for kind, needs in (("deb", "curl"), ("deb", "libc6 (>= 2.31), curl"), ("rpm", rpm)):
            with self.subTest(kind=kind, needs=needs):
                result = self._run(kind, needs)

                self.assertEqual(result.returncode, 0, result.stderr)

    def test_rejects_a_package_that_does_not(self):
        for kind, needs, said in (
            ("deb", "", "must depend on the package curl, and depends on: nothing"),
            ("deb", "libcurl4, curlftpfs", "must depend on the package curl, and depends on: libcurl4, curlftpfs"),
            ("rpm", "", "must require /usr/bin/curl, and requires: nothing"),
            ("rpm", "/bin/sh\ncurl", "must require /usr/bin/curl, and requires: /bin/sh curl"),
        ):
            with self.subTest(kind=kind, needs=needs):
                result = self._run(kind, needs)

                self.assertNotEqual(result.returncode, 0)
                self.assertIn(said, result.stderr)

    def test_rejects_a_package_that_cannot_be_read(self):
        for kind, needs in (("deb", "curl"), ("rpm", "/usr/bin/curl")):
            with self.subTest(kind=kind):
                result = self._run(kind, needs, status=1)

                self.assertNotEqual(result.returncode, 0)
                self.assertIn("could not say what the package needs", result.stderr)

    # The installs bring curl themselves, so it is the package that is read.
    def test_both_families_are_checked_before_they_are_installed(self):
        body = SCRIPT.read_text(encoding="utf-8")
        for check, install in (
            ('sh -c "$CURL_DEPENDENCY_CHECK" curl-dependency-check rpm /pkg.rpm', "dnf install -y /pkg.rpm"),
            ('sh -c "$curl_dependency_check" curl-dependency-check deb "$package"', 'apt-get install -y "$package"'),
        ):
            with self.subTest(install=install):
                self.assertEqual(body.count(check), 1)
                self.assertLess(body.index(check), body.index(install))
        self.assertIn('-e CURL_DEPENDENCY_CHECK="$curl_dependency_check"', body)


class LandlockShimCheckTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="fermix-linux-package-verify-")
        self.base = Path(self.tmp.name)
        self.payload = self.base / "payload"
        self.payload.mkdir()
        self.bin = self.base / "bin"
        self.bin.mkdir()
        fermix = self.bin / "fermix"
        fermix.write_text(
            '#!/bin/sh\n[ "$*" = "maintenance directory" ] || exit 64\n'
            f"printf '%s\\n' '{self.payload}'\n",
            encoding="utf-8",
        )
        fermix.chmod(0o755)

    def tearDown(self):
        self.tmp.cleanup()

    def _shim(self, answer, version="0.9.0", executable=True):
        priv = self.payload / "lib" / f"fermix_nif-{version}" / "priv"
        priv.mkdir(parents=True, exist_ok=True)
        shim = priv / "fermix_landlock"
        shim.write_text(f'#!/bin/sh\n[ "$*" = "--abi" ] || exit 64\n{answer}\n', encoding="utf-8")
        shim.chmod(0o755 if executable else 0o644)
        return shim

    def _run(self):
        return subprocess.run(
            ["sh", "-c", landlock_shim_check(), "landlock-shim-check"],
            env={**os.environ, "PATH": f"{self.bin}:{os.environ['PATH']}"},
            text=True,
            capture_output=True,
            check=False,
        )

    def test_accepts_a_shim_that_answers_its_abi(self):
        shim = self._shim("printf 'fermix_landlock: abi 6\\n'\nexit 0")

        result = self._run()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, f"Landlock shim: {shim} (fermix_landlock: abi 6)\n")

    def test_accepts_a_shim_that_says_landlock_is_unavailable_here(self):
        self._shim("printf 'fermix_landlock: Landlock is unavailable on this kernel (x)\\n' >&2\nexit 69")

        result = self._run()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("(fermix_landlock: Landlock is unavailable on this kernel (x))", result.stdout)

    # A kernel below the shim's floor (a stock Debian 12's Linux 6.1) answers the same
    # way: the shim runs, and says why commands cannot.
    def test_accepts_a_shim_whose_kernel_is_below_its_floor(self):
        self._shim("printf 'fermix_landlock: Landlock ABI 2 is below 3 (Linux before 6.2)\\n' >&2\nexit 69")

        result = self._run()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("(fermix_landlock: Landlock ABI 2 is below 3 (Linux before 6.2))", result.stdout)

    def test_rejects_a_payload_without_the_shim(self):
        (self.payload / "lib" / "fermix_nif-0.9.0" / "priv").mkdir(parents=True)

        result = self._run()

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must carry exactly one Landlock shim", result.stderr)
        self.assertIn("found 0", result.stderr)

    def test_rejects_a_payload_with_two_shims(self):
        self._shim("printf 'fermix_landlock: abi 6\\n'", version="0.9.0")
        self._shim("printf 'fermix_landlock: abi 6\\n'", version="0.8.0")

        result = self._run()

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("found 2", result.stderr)

    def test_rejects_a_shim_that_is_not_an_executable_regular_file(self):
        self._shim("printf 'fermix_landlock: abi 6\\n'", executable=False)
        not_executable = self._run()

        shim = self.payload / "lib" / "fermix_nif-0.9.0" / "priv" / "fermix_landlock"
        target = self.base / "elsewhere"
        shim.rename(target)
        target.chmod(0o755)
        shim.symlink_to(target)
        symlink = self._run()

        for result in (not_executable, symlink):
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Landlock shim is not an executable regular file", result.stderr)

    def test_rejects_a_shim_that_does_not_answer_its_contract(self):
        for answer in ("printf 'Segmentation fault\\n' >&2\nexit 139", "exit 0", "printf 'abi 6\\n'\nexit 0"):
            with self.subTest(answer=answer):
                self._shim(answer)

                result = self._run()

                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Landlock shim --abi must print its ABI", result.stderr)


class PinnedHelperCheckTest(unittest.TestCase):
    """The check each installed package runs once per pinned helper, with the
    package's documents in a directory of the test's own and the real
    copyright file in it."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="fermix-linux-package-helper-")
        self.base = Path(self.tmp.name)
        self.payload = self.base / "payload"
        self.doc = self.base / "doc"
        self.bin = self.base / "bin"
        for directory in (self.payload, self.doc, self.bin):
            directory.mkdir()
        shutil.copyfile(COPYRIGHT, self.doc / "copyright")
        fermix = self.bin / "fermix"
        fermix.write_text(
            '#!/bin/sh\n[ "$*" = "maintenance directory" ] || exit 64\n'
            f"printf '%s\\n' '{self.payload}'\n",
            encoding="utf-8",
        )
        fermix.chmod(0o755)
        self._coreutils()
        self.helpers = {
            "fermix-iroh": ("iroh_helper", "fermix-iroh 0.1.0 (iroh 1.3.0)", IROH_LICENSE_LINE),
            "fermix-sip": ("sip_helper", "fermix-sip 0.4.2", SIP_LICENSE_LINE),
        }
        for name in self.helpers:
            self._helper(name)

    def tearDown(self):
        self.tmp.cleanup()

    # The check runs on Linux, with coreutils' `stat -c %a` and `sha256sum`.
    # These stand-ins answer exactly those two forms (anything else exits 64),
    # so the check runs the same on a Mac, whose `stat` takes other options.
    def _coreutils(self):
        for name, body in (
            (
                "stat",
                'if sys.argv[1:3] != ["-c", "%a"] or len(sys.argv) != 4:\n    sys.exit(64)\n'
                'print(format(stat.S_IMODE(os.stat(sys.argv[3]).st_mode), "o"))\n',
            ),
            (
                "sha256sum",
                "if len(sys.argv) != 2:\n    sys.exit(64)\n"
                'print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest() + "  " + sys.argv[1])\n',
            ),
        ):
            tool = self.bin / name
            tool.write_text(f"#!{sys.executable}\nimport hashlib, os, stat, sys\n{body}", encoding="utf-8")
            tool.chmod(0o755)

    # One helper as the package carries it: in the payload with its notices
    # beside it, and its notices as the package's own document.
    def _helper(self, name, version="0.9.0", version_line=None, executable=True):
        directory, pinned_line, _license = self.helpers[name]
        priv = self.payload / "lib" / f"fermix_core-{version}" / "priv" / directory
        (priv / "bin").mkdir(parents=True, exist_ok=True)
        helper = priv / "bin" / name
        helper.write_text(
            f'#!/bin/sh\n[ "$*" = "--version" ] || exit 64\nprintf "%s\\n" "{version_line or pinned_line}"\n',
            encoding="utf-8",
        )
        helper.chmod(0o755 if executable else 0o644)
        for notices in (priv / "THIRD-PARTY-NOTICES.txt", self.doc / f"{name}-THIRD-PARTY-NOTICES.txt"):
            notices.write_text(f"notices for {name}\n", encoding="utf-8")
            notices.chmod(0o644)
        return helper

    # The six lines `pinned_helper_expected` prints for a helper, from the
    # bytes this fixture placed unless a test names others.
    def _expected(self, name, helper_sha256=None, notices_sha256=None):
        directory, version_line, license_line = self.helpers[name]
        helper = self.payload / "lib/fermix_core-0.9.0/priv" / directory / "bin" / name
        lines = [
            name,
            directory,
            helper_sha256 or sha256(helper.read_bytes()),
            version_line,
            notices_sha256 or sha256(f"notices for {name}\n".encode()),
            license_line,
        ]
        return "\n".join(lines) + "\n"

    def _run(self, name, **expected):
        check = script_text("pinned_helper_check")
        self.assertEqual(check.count(f"\ndoc={DOC_DIR}\n"), 1)
        check = check.replace(f"\ndoc={DOC_DIR}\n", f"\ndoc='{self.doc}'\n")
        return subprocess.run(
            ["sh", "-c", check, "pinned-helper-check", self._expected(name, **expected)],
            env={**os.environ, "PATH": f"{self.bin}:{os.environ['PATH']}"},
            text=True,
            capture_output=True,
            check=False,
        )

    def test_accepts_each_pinned_helper_against_the_packages_copyright_file(self):
        for name, (directory, version_line, _license) in self.helpers.items():
            with self.subTest(name=name):
                result = self._run(name)

                self.assertEqual(result.returncode, 0, result.stderr)
                helper = self.payload / "lib/fermix_core-0.9.0/priv" / directory / "bin" / name
                self.assertEqual(
                    result.stdout,
                    f"{name} helper: {helper} ({version_line})\n"
                    f"{name} notices: {self.doc / f'{name}-THIRD-PARTY-NOTICES.txt'}\n",
                )

    def test_rejects_a_payload_without_exactly_one_sip_helper(self):
        self._helper("fermix-sip", version="0.8.0")
        two = self._run("fermix-sip")
        shutil.rmtree(self.payload / "lib/fermix_core-0.8.0")
        (self.payload / "lib/fermix_core-0.9.0/priv/sip_helper/bin/fermix-sip").unlink()
        none = self._run("fermix-sip", helper_sha256="a" * 64)

        for result, found in ((two, "found 2"), (none, "found 0")):
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("must carry exactly one fermix-sip helper (lib/fermix_core-*/priv/sip_helper/bin/fermix-sip", result.stderr)
            self.assertIn(found, result.stderr)

    def test_rejects_a_sip_helper_that_is_not_the_pinned_runnable_build(self):
        not_executable = self._helper("fermix-sip", executable=False)
        result = self._run("fermix-sip")
        self.assertIn(f"the bundled fermix-sip helper is not an executable file: {not_executable}", result.stderr)

        self._helper("fermix-sip")
        result = self._run("fermix-sip", helper_sha256="a" * 64)
        self.assertIn(f"the bundled fermix-sip helper is not the pinned build: expected sha256 {'a' * 64}", result.stderr)

        self._helper("fermix-sip", version_line="fermix-sip 0.4.2 (sip 1.0.0)")
        result = self._run("fermix-sip")
        self.assertIn(
            'the bundled fermix-sip helper --version must print exactly "fermix-sip 0.4.2", '
            'got "fermix-sip 0.4.2 (sip 1.0.0)"',
            result.stderr,
        )

    def test_rejects_sip_notices_that_are_not_the_pinned_regular_files(self):
        beside = self.payload / "lib/fermix_core-0.9.0/priv/sip_helper/THIRD-PARTY-NOTICES.txt"
        document = self.doc / "fermix-sip-THIRD-PARTY-NOTICES.txt"

        result = self._run("fermix-sip", notices_sha256="b" * 64)
        self.assertIn(f"the fermix-sip notices at {beside} are not the pinned ones", result.stderr)

        document.chmod(0o600)
        result = self._run("fermix-sip")
        self.assertIn(f"the fermix-sip notices at {document} must be mode 0644, found 600", result.stderr)

        beside.unlink()
        result = self._run("fermix-sip")
        self.assertIn(f"the fermix-sip third-party notices are not a regular file at {beside}", result.stderr)

    # The copyright file must name the phone helper, its notices and its one
    # MPL 2.0 module, not only fermix-iroh's.
    def test_rejects_a_copyright_file_that_names_only_the_iroh_helper(self):
        copyright = self.doc / "copyright"
        text = copyright.read_text(encoding="utf-8")
        start = text.index(" /usr/bin/fermix also contains the fermix-sip helper")
        end = text.index(" .\n", text.index(SIP_LICENSE_LINE))
        copyright.write_text(text[:start] + text[end:], encoding="utf-8")

        self.assertEqual(self._run("fermix-iroh").returncode, 0)
        result = self._run("fermix-sip")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(
            f'{self.doc}/copyright does not name the fermix-sip helper and its notices: '
            'no line has "/usr/bin/fermix also contains the fermix-sip helper"',
            result.stderr,
        )


class PinReadingTest(unittest.TestCase):
    """The script reads both pins before it installs anything: a deb run with
    no RUNNER_TEMP stops right after them, and a stand-in `sudo` refuses, so
    nothing here can install a package."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="fermix-linux-package-pins-")
        self.base = Path(self.tmp.name)
        self.package = self.base / "fermix_9.9.9_amd64.deb"
        self.package.write_bytes(b"not a package")
        self.bin = self.base / "bin"
        self.bin.mkdir()
        sudo = self.bin / "sudo"
        sudo.write_text("#!/bin/sh\necho 'stand-in sudo: refused' >&2\nexit 99\n", encoding="utf-8")
        sudo.chmod(0o755)

    def tearDown(self):
        self.tmp.cleanup()

    def _pin(self, filename, name, extra, changes=None):
        pin = {
            "schema_version": 2,
            "repository": f"tezra-io/{name}",
            "tag": "v0.4.2",
            "version": "0.4.2",
            **extra,
            "notices": {"asset": f"{name}-THIRD-PARTY-NOTICES.txt", "sha256": "c" * 64},
            "targets": {"linux_x86_64": {"asset": f"{name}-linux-x86_64", "sha256": "d" * 64}},
        }
        for key, value in (changes or {}).items():
            if value is None:
                del pin[key]
            else:
                pin[key] = value
        path = self.base / filename
        path.write_text(json.dumps(pin), encoding="utf-8")
        return path

    def _run(self, sip_changes=None, sip_pin=None):
        iroh_pin = self._pin("IROH.json", "fermix-iroh", {"iroh_version": "1.3.0"})
        sip_pin = sip_pin or self._pin("SIP.json", "fermix-sip", {}, sip_changes)
        environment = {key: value for key, value in os.environ.items() if key != "RUNNER_TEMP"}
        return subprocess.run(
            [str(SCRIPT), str(self.package), "deb", "9.9.9", str(iroh_pin), str(sip_pin)],
            env={**environment, "PATH": f"{self.bin}:{os.environ['PATH']}"},
            text=True,
            capture_output=True,
            check=False,
        )

    # What the script hands the helper check for each helper, from the script's
    # own reader: the version line is each helper's template filled from its pin.
    def test_hands_the_check_each_helpers_six_lines(self):
        reader = "".join(script_function(name) for name in ("fail", "json_field", "pinned_helper_expected"))
        iroh_pin = self._pin("IROH.json", "fermix-iroh", {"iroh_version": "1.3.0"})
        sip_pin = self._pin("SIP.json", "fermix-sip", {})
        for arguments, expected in (
            (
                ["fermix-iroh", "iroh", str(iroh_pin), "fermix-iroh {version} (iroh {iroh_version})", "iroh line"],
                ["fermix-iroh", "iroh_helper", "d" * 64, "fermix-iroh 0.4.2 (iroh 1.3.0)", "c" * 64, "iroh line"],
            ),
            (
                ["fermix-sip", "sip", str(sip_pin), "fermix-sip {version}", "sip line"],
                ["fermix-sip", "sip_helper", "d" * 64, "fermix-sip 0.4.2", "c" * 64, "sip line"],
            ),
        ):
            with self.subTest(helper=arguments[0]):
                result = subprocess.run(
                    ["bash", "-c", f'set -euo pipefail\ntarget=linux_x86_64\n{reader}pinned_helper_expected "$@"', "reader", *arguments],
                    text=True,
                    capture_output=True,
                    check=False,
                )

                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.splitlines(), expected)

    def test_reads_both_pins_and_stops_before_installing(self):
        result = self._run()

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("RUNNER_TEMP must name a writable directory", result.stderr)
        self.assertNotIn("stand-in sudo", result.stderr)

    def test_refuses_a_sip_pin_it_cannot_use(self):
        for changes, message in (
            ({"schema_version": 1}, "is not schema_version 2"),
            ({"targets": {}}, "has no sha256 for linux_x86_64"),
            ({"notices": None}, "has no sha256 for the notices"),
            ({"version": None}, "must name version"),
        ):
            with self.subTest(message=message):
                result = self._run(sip_changes=changes)

                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"the sip helper pin {self.base / 'SIP.json'} {message}", result.stderr)
                self.assertIn("the sip helper pin cannot be used", result.stderr)
                self.assertNotIn("RUNNER_TEMP", result.stderr)

        result = self._run(sip_pin=self.base / "absent.json")
        self.assertIn(f"sip helper pin not found: {self.base / 'absent.json'}", result.stderr)


if __name__ == "__main__":
    unittest.main()
