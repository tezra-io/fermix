#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Hermetic tests for pin_iroh_helper.

No network, no cosign, no helper: the release is a dict of fake assets built
by pinned_helper_fakes from minimal ELF and Mach-O headers, every download goes
through a fake `fetch` and every subprocess through a fake `runner`. Run with:
  uv run scripts/release/test_pin_iroh_helper.py
"""

import contextlib
import io
import json
import subprocess
import sys
import tempfile
import unittest
from functools import partial
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import pin_iroh_helper as pin  # noqa: E402
import pinned_helper as shared  # noqa: E402
import pinned_helper_fakes as fakes  # noqa: E402
from pinned_helper_fakes import elf, fat_macho, macho, sha, with_cosign, without_cosign  # noqa: E402

TAG = "v0.1.0"
IDENTITY = "https://github.com/tezra-io/fermix-iroh/.github/workflows/release.yml@refs/tags/v0.1.0"
ISSUER = "https://token.actions.githubusercontent.com"
HELLO = b'{"event":"hello","protocol_version":1,"helper_version":"0.1.0","iroh_version":"1.3.0"}\n'
VERSION_LINE = b"fermix-iroh 0.1.0 (iroh 1.3.0)\n"
NOTICES = "fermix-iroh-THIRD-PARTY-NOTICES.txt"
NOTICES_TEXT = "MIT License\n\nCopyright (c) 2026 Tezra.io\n\n—— third-party notices ——\n".encode()
LINUX_HOST = ("Linux", "x86_64")
CHECKED_IN_PIN = Path(__file__).resolve().parents[2] / "apps/fermix_core/priv/iroh_helper/PIN.json"

# The release and the runner as fermix-iroh's: `FakeRelease()` is v0.1.0 with
# the notices, `FakeRunner()` a helper that says this hello and version line.
FakeRelease = partial(fakes.FakeRelease, pin.HELPER, TAG, notices=NOTICES_TEXT)
FakeRunner = partial(fakes.FakeRunner, hello=HELLO, version=VERSION_LINE)


def good_binaries():
    return fakes.good_binaries(pin.HELPER)


def expected_pin_text(binaries=None, notices=NOTICES_TEXT):
    digests = {asset: sha(data) for asset, data in (binaries or good_binaries()).items()}
    return f"""{{
  "schema_version": 2,
  "repository": "tezra-io/fermix-iroh",
  "tag": "v0.1.0",
  "version": "0.1.0",
  "protocol_version": 1,
  "iroh_version": "1.3.0",
  "certificate_identity": "{IDENTITY}",
  "certificate_oidc_issuer": "{ISSUER}",
  "macos_team_id": "54A57TH9BJ",
  "notices": {{
    "asset": "{NOTICES}",
    "sha256": "{sha(notices)}"
  }},
  "targets": {{
    "macos_aarch64": {{
      "asset": "fermix-iroh-macos-aarch64",
      "sha256": "{digests['fermix-iroh-macos-aarch64']}"
    }},
    "macos_x86_64": {{
      "asset": "fermix-iroh-macos-x86_64",
      "sha256": "{digests['fermix-iroh-macos-x86_64']}"
    }},
    "linux_aarch64": {{
      "asset": "fermix-iroh-linux-aarch64",
      "sha256": "{digests['fermix-iroh-linux-aarch64']}"
    }},
    "linux_x86_64": {{
      "asset": "fermix-iroh-linux-x86_64",
      "sha256": "{digests['fermix-iroh-linux-x86_64']}"
    }}
  }}
}}
"""


class PureHelpersTest(unittest.TestCase):
    def test_a_tag_is_vmajor_minor_patch_and_nothing_else(self):
        self.assertEqual(shared.version_of("v0.1.0"), "0.1.0")
        for tag in ("0.1.0", "v0.1", "v0.1.0-rc1", "", None):
            with self.subTest(tag=tag), self.assertRaisesRegex(shared.PinError, "is not a release tag"):
                shared.version_of(tag)

    def test_the_identity_is_the_tags_release_workflow(self):
        self.assertEqual(pin.HELPER.certificate_identity(TAG), IDENTITY)

    def test_sha256sums_refuses_a_malformed_or_duplicate_line(self):
        digest = "a" * 64
        self.assertEqual(shared.parse_sha256sums(f"{digest}  one\n{digest}  two\n"), {"one": digest, "two": digest})
        with self.assertRaisesRegex(shared.PinError, "line 1 is not"):
            shared.parse_sha256sums("not-a-digest  one\n")
        with self.assertRaisesRegex(shared.PinError, "names one twice"):
            shared.parse_sha256sums(f"{digest}  one\n{digest}  one\n")

    def test_a_sidecar_must_name_its_own_asset(self):
        digest = "b" * 64
        self.assertEqual(shared.parse_sidecar(f"{digest}  fermix-iroh-linux-x86_64\n", "fermix-iroh-linux-x86_64"), digest)
        with self.assertRaisesRegex(shared.PinError, "is not one"):
            shared.parse_sidecar(f"{digest}  fermix-iroh-linux-aarch64\n", "fermix-iroh-linux-x86_64")

    def test_a_static_elf_for_the_target_machine_passes(self):
        shared.check_elf("helper", elf(shared.EM_AARCH64), shared.EM_AARCH64)

    def test_an_elf_with_pt_interp_is_refused(self):
        with self.assertRaisesRegex(shared.PinError, "PT_INTERP program header, so it is dynamically linked"):
            shared.check_elf("helper", elf(shared.EM_X86_64, interp=True), shared.EM_X86_64)

    def test_an_elf_for_another_machine_is_refused(self):
        with self.assertRaisesRegex(shared.PinError, "machine 183, and its target needs machine 62"):
            shared.check_elf("helper", elf(shared.EM_AARCH64), shared.EM_X86_64)

    def test_a_32_bit_or_non_elf_file_is_refused(self):
        with self.assertRaisesRegex(shared.PinError, "not a 64-bit little-endian ELF"):
            shared.check_elf("helper", elf(elf_class=1), shared.EM_X86_64)
        with self.assertRaisesRegex(shared.PinError, "is not an ELF file"):
            shared.check_elf("helper", macho(), shared.EM_X86_64)

    def test_an_elf_whose_program_headers_run_past_the_file_is_refused(self):
        with self.assertRaisesRegex(shared.PinError, "truncated"):
            shared.check_elf("helper", elf()[:70], shared.EM_X86_64)

    def test_a_thin_mach_o_for_the_target_cpu_passes(self):
        shared.check_macho("helper", macho(shared.CPU_TYPE_X86_64), shared.CPU_TYPE_X86_64)

    def test_a_fat_mach_o_is_refused(self):
        with self.assertRaisesRegex(shared.PinError, "fat \\(universal\\) Mach-O"):
            shared.check_macho("helper", fat_macho(), shared.CPU_TYPE_ARM64)

    def test_a_mach_o_for_another_cpu_or_a_32_bit_one_is_refused(self):
        with self.assertRaisesRegex(shared.PinError, "CPU 0x01000007, and its target needs 0x0100000c"):
            shared.check_macho("helper", macho(shared.CPU_TYPE_X86_64), shared.CPU_TYPE_ARM64)
        with self.assertRaisesRegex(shared.PinError, "32-bit Mach-O"):
            shared.check_macho("helper", macho(magic=shared.MH_MAGIC), shared.CPU_TYPE_ARM64)
        with self.assertRaisesRegex(shared.PinError, "not a Mach-O file"):
            shared.check_macho("helper", elf(), shared.CPU_TYPE_ARM64)

    def test_hello_gives_the_three_versions(self):
        self.assertEqual(
            pin.HELPER.parse_hello("helper", HELLO + b'{"event":"log"}\n', "0.1.0"),
            {"protocol_version": 1, "helper_version": "0.1.0", "iroh_version": "1.3.0"},
        )

    def test_hello_refuses_a_helper_version_that_is_not_the_tag(self):
        with self.assertRaisesRegex(shared.PinError, "helper_version '0.0.9', and the tag is v0.1.0"):
            pin.HELPER.parse_hello("helper", HELLO.replace(b"0.1.0", b"0.0.9"), "0.1.0")

    def test_hello_refuses_anything_that_is_not_a_hello(self):
        for stdout, reason in (
            (b"fermix-iroh 0.1.0\n", "not JSON"),
            (b'{"event":"ready"}\n', "not a hello event"),
            (HELLO.replace(b'"protocol_version":1', b'"protocol_version":true'), "not an integer"),
            (HELLO.replace(b'"iroh_version":"1.3.0"', b'"iroh_version":""'), "not a version"),
        ):
            with self.subTest(reason=reason), self.assertRaisesRegex(shared.PinError, reason):
                pin.HELPER.parse_hello("helper", stdout, "0.1.0")

    def test_an_unreleased_host_is_refused(self):
        self.assertEqual(shared.host_target("Darwin", "arm64"), "macos_aarch64")
        with self.assertRaisesRegex(shared.PinError, "this host is FreeBSD amd64"):
            shared.host_target("FreeBSD", "amd64")

    def test_differences_name_every_changed_missing_and_extra_field(self):
        expected = {"tag": "v0.1.0", "targets": {"a": {"sha256": "1"}, "b": {"sha256": "2"}}}
        actual = {"tag": "v0.2.0", "targets": {"a": {"sha256": "1"}}, "extra": True}
        self.assertEqual(
            shared.pin_differences(expected, actual),
            [
                "tag: the pin has 'v0.2.0', the release gives 'v0.1.0'",
                "targets.b.sha256: missing from the pin",
                "extra: the pin has True, which the release does not give",
            ],
        )


class PinTestCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="fermix-iroh-pin-test-")
        self.addCleanup(self.tmp.cleanup)
        self.pin_path = Path(self.tmp.name) / "PIN.json"
        self.stdout = io.StringIO()
        self.stderr = io.StringIO()

    def run_main(self, argv, release, runner, which=with_cosign, host=LINUX_HOST):
        with contextlib.redirect_stdout(self.stdout), contextlib.redirect_stderr(self.stderr):
            return pin.main(
                [*argv, "--pin", str(self.pin_path)], fetch=release.fetch, runner=runner, which=which, host=host
            )

    def make(self, release=None, runner=None, **kwargs):
        return self.run_main(["--tag", TAG], release or FakeRelease(), runner or FakeRunner(), **kwargs)

    def assert_refused(self, code, message):
        self.assertEqual(code, 1)
        self.assertIn(message, self.stderr.getvalue())
        self.assertFalse(self.pin_path.exists(), "a refused run must write no pin")


class MakePinTest(PinTestCase):
    def test_writes_the_pin_in_its_exact_shape_and_prints_the_digests(self):
        self.assertEqual(self.make(), 0, self.stderr.getvalue())
        self.assertEqual(self.pin_path.read_text(encoding="utf-8"), expected_pin_text())
        for asset, data in good_binaries().items():
            self.assertIn(f"{sha(data)}  ", self.stdout.getvalue())
            self.assertIn(asset, self.stdout.getvalue())
        self.assertIn(f"{sha(NOTICES_TEXT)}  notices  {NOTICES}", self.stdout.getvalue())

    def test_cosign_checks_every_binary_and_the_notices_against_the_tags_identity_and_issuer(self):
        runner = FakeRunner()
        self.assertEqual(self.make(runner=runner), 0, self.stderr.getvalue())
        self.assertEqual(len(runner.cosign_calls), 5)
        for command in runner.cosign_calls:
            binary = command[-1]
            self.assertEqual(
                command,
                [
                    "/fake/bin/cosign", "verify-blob",
                    "--certificate", f"{binary}.pem",
                    "--signature", f"{binary}.sig",
                    "--certificate-identity", IDENTITY,
                    "--certificate-oidc-issuer", ISSUER,
                    binary,
                ],
            )
        self.assertEqual(
            sorted(Path(command[-1]).name for command in runner.cosign_calls), sorted([*good_binaries(), NOTICES])
        )

    # Twice: bare for the hello, then `--version` for the line the release
    # verifiers hold every tree's helper to.
    def test_runs_only_the_hosts_own_binary_with_stdin_closed_and_an_empty_environment(self):
        runner = FakeRunner()
        self.assertEqual(self.make(runner=runner, host=("Darwin", "arm64")), 0, self.stderr.getvalue())
        [(hello, hello_kwargs), (version, version_kwargs)] = runner.helper_calls
        self.assertEqual(Path(hello[0]).name, "fermix-iroh-macos-aarch64")
        self.assertEqual(hello[1:], [])
        self.assertEqual(version, [hello[0], "--version"])
        for kwargs in (hello_kwargs, version_kwargs):
            self.assertIs(kwargs["stdin"], subprocess.DEVNULL)
            self.assertEqual(kwargs["env"], {})
            self.assertEqual(kwargs["timeout"], shared.HELLO_TIMEOUT_SECONDS)

    def test_downloads_live_in_a_temporary_directory_removed_on_success_and_on_failure(self):
        for runner in (FakeRunner(), FakeRunner(hello=HELLO.replace(b"0.1.0", b"0.0.9"))):
            with self.subTest(helper_exit=runner.hello):
                self.make(runner=runner)
                self.assertTrue(runner.paths_seen)
                for path in runner.paths_seen:
                    self.assertFalse(path.parent.exists(), f"{path.parent} outlived the run")

    def test_refuses_a_sidecar_that_disagrees_with_the_binary(self):
        release = FakeRelease(sidecars={"fermix-iroh-linux-aarch64": "0" * 64})
        self.assert_refused(self.make(release), "fermix-iroh-linux-aarch64: the file hashes to")

    def test_refuses_a_sha256sums_line_that_disagrees_with_the_binary(self):
        release = FakeRelease(sums={"fermix-iroh-macos-x86_64": "f" * 64})
        self.assert_refused(self.make(release), f"and SHA256SUMS says {'f' * 64}")

    # A release without the notices cannot be pinned: every tree carries them
    # beside the helper. It is refused from SHA256SUMS, before any binary is
    # downloaded.
    def test_refuses_a_release_without_the_notices_before_downloading_a_binary(self):
        release = FakeRelease(notices=None)
        self.assert_refused(self.make(release), f"v0.1.0 publishes no {NOTICES} (SHA256SUMS does not list it)")
        self.assertEqual([url.rsplit("/", 1)[1] for url in release.fetched], ["SHA256SUMS"])

    def test_refuses_notices_whose_sidecar_or_sums_line_disagrees(self):
        for release in (FakeRelease(sidecars={NOTICES: "0" * 64}), FakeRelease(sums={NOTICES: "f" * 64})):
            with self.subTest(sidecars=release.sidecars, sums=release.sums):
                self.stderr = io.StringIO()
                self.assert_refused(self.make(release), f"{NOTICES}: the file hashes to {sha(NOTICES_TEXT)}")

    def test_refuses_notices_cosign_refuses(self):
        self.assert_refused(
            self.make(runner=FakeRunner(cosign_exit=1, cosign_refuses=NOTICES)),
            f"{NOTICES}: cosign refused the signature for {IDENTITY}",
        )

    def test_refuses_notices_that_are_not_text(self):
        for notices, message in ((b"", f"{NOTICES} is empty"), (b"\xff\xfe\x00", f"{NOTICES} is not UTF-8 text")):
            with self.subTest(notices=notices):
                self.stderr = io.StringIO()
                self.assert_refused(self.make(FakeRelease(notices=notices)), message)

    def test_refuses_a_signature_cosign_refuses(self):
        self.assert_refused(
            self.make(runner=FakeRunner(cosign_exit=1)),
            f"fermix-iroh-macos-aarch64: cosign refused the signature for {IDENTITY}",
        )

    def test_refuses_without_cosign_before_downloading_anything(self):
        release = FakeRelease()
        self.assert_refused(self.make(release, which=without_cosign), "cosign is not on PATH")
        self.assertEqual(release.fetched, [])

    def test_refuses_an_unreleased_host_before_downloading_anything(self):
        release = FakeRelease()
        self.assert_refused(self.make(release, host=("Linux", "riscv64")), "this host is Linux riscv64")
        self.assertEqual(release.fetched, [])

    def test_refuses_a_dynamically_linked_linux_helper(self):
        binaries = {**good_binaries(), "fermix-iroh-linux-x86_64": elf(shared.EM_X86_64, interp=True)}
        self.assert_refused(self.make(FakeRelease(binaries)), "fermix-iroh-linux-x86_64 has a PT_INTERP")

    def test_refuses_a_fat_macos_helper(self):
        binaries = {**good_binaries(), "fermix-iroh-macos-x86_64": fat_macho()}
        self.assert_refused(self.make(FakeRelease(binaries)), "fermix-iroh-macos-x86_64 is a fat (universal)")

    def test_refuses_a_helper_built_for_another_cpu(self):
        for asset, data, message in (
            ("fermix-iroh-macos-aarch64", macho(shared.CPU_TYPE_X86_64), "is a Mach-O for CPU 0x01000007"),
            ("fermix-iroh-linux-aarch64", elf(shared.EM_X86_64), "is an ELF for machine 62"),
        ):
            with self.subTest(asset=asset):
                self.stderr = io.StringIO()
                self.assert_refused(self.make(FakeRelease({**good_binaries(), asset: data})), f"{asset} {message}")

    def test_refuses_a_helper_whose_hello_is_not_the_tag(self):
        runner = FakeRunner(hello=HELLO.replace(b"0.1.0", b"0.1.1"))
        self.assert_refused(self.make(runner=runner), "helper_version '0.1.1', and the tag is v0.1.0")

    def test_refuses_a_helper_that_does_not_exit_cleanly_at_end_of_stdin(self):
        self.assert_refused(self.make(runner=FakeRunner(helper_exit=101)), "exited 101 at end of stdin")

    # The release verifiers require this exact line from every tree's helper,
    # so a build whose `--version` drifted from its hello is refused here, not
    # on every release's verifier.
    def test_refuses_a_helper_whose_version_line_is_not_the_one_the_verifiers_require(self):
        for printed in (
            b"fermix-iroh 0.1.0 (iroh 1.2.0)\n",
            b"fermix-iroh 0.1.1 (iroh 1.3.0)\n",
            b"fermix-iroh 0.1.0\n",
            b"fermix-iroh 0.1.0 (iroh 1.3.0)",
            b"fermix-iroh 0.1.0 (iroh 1.3.0)\nbuilt from a dirty tree\n",
        ):
            with self.subTest(printed=printed):
                self.stderr = io.StringIO()
                self.assert_refused(
                    self.make(runner=FakeRunner(version=printed)),
                    f"fermix-iroh-linux-x86_64 --version printed {printed.decode()!r}, and the release "
                    f"verifiers require exactly {VERSION_LINE.decode()!r}",
                )

    def test_refuses_a_helper_whose_version_command_fails(self):
        self.assert_refused(
            self.make(runner=FakeRunner(version=b"", version_exit=2)),
            "fermix-iroh-linux-x86_64 --version exited 2: error: unexpected argument",
        )

    def test_a_pin_path_that_cannot_be_written_is_a_sentence_not_a_traceback(self):
        self.pin_path = Path(self.tmp.name) / "missing-directory" / "PIN.json"
        self.assert_refused(self.make(), "No such file or directory")

    def test_a_refused_run_leaves_an_existing_pin_untouched(self):
        self.pin_path.write_text("the previous pin\n", encoding="utf-8")
        self.assertEqual(self.make(runner=FakeRunner(cosign_exit=1)), 1)
        self.assertEqual(self.pin_path.read_text(encoding="utf-8"), "the previous pin\n")


class CheckPinTest(PinTestCase):
    def check(self, release=None, runner=None, **kwargs):
        self.stdout, self.stderr = io.StringIO(), io.StringIO()
        return self.run_main(["--check"], release or FakeRelease(), runner or FakeRunner(), **kwargs)

    def write_pin(self, text):
        self.pin_path.write_text(text, encoding="utf-8")
        return self.pin_path.stat().st_mtime_ns

    def test_passes_on_the_pin_its_release_gives_and_changes_nothing(self):
        mtime = self.write_pin(expected_pin_text())
        runner = FakeRunner()
        self.assertEqual(self.check(runner=runner), 0, self.stderr.getvalue())
        self.assertEqual(self.pin_path.read_text(encoding="utf-8"), expected_pin_text())
        self.assertEqual(self.pin_path.stat().st_mtime_ns, mtime)
        self.assertEqual(len(runner.cosign_calls), 5)
        self.assertIn("verified for 4 targets and the notices", self.stdout.getvalue())
        self.assertEqual(runner.helper_calls, [], "--check does not run the helper")

    def test_fails_on_a_changed_digest_and_names_it(self):
        good = sha(good_binaries()["fermix-iroh-linux-x86_64"])
        self.write_pin(expected_pin_text().replace(good, "e" * 64))
        self.assertEqual(self.check(), 1)
        self.assertIn(
            f"targets.linux_x86_64.sha256: the pin has '{'e' * 64}', the release gives '{good}'",
            self.stderr.getvalue(),
        )
        self.assertIn("e" * 64, self.pin_path.read_text(encoding="utf-8"), "--check must change nothing")

    def test_fails_on_a_changed_notices_digest_and_names_it(self):
        self.write_pin(expected_pin_text().replace(sha(NOTICES_TEXT), "e" * 64))
        self.assertEqual(self.check(), 1)
        self.assertIn(
            f"notices.sha256: the pin has '{'e' * 64}', the release gives '{sha(NOTICES_TEXT)}'",
            self.stderr.getvalue(),
        )

    # A schema 1 pin names no notices; checked against a release that has
    # them, it names both gaps.
    def test_fails_on_a_pin_that_predates_the_notices(self):
        written = json.loads(expected_pin_text())
        del written["notices"]
        self.write_pin(json.dumps({**written, "schema_version": 1}, indent=2) + "\n")
        self.assertEqual(self.check(), 1)
        self.assertIn("schema_version: the pin has 1, the release gives 2", self.stderr.getvalue())
        self.assertIn("notices.sha256: missing from the pin", self.stderr.getvalue())

    def test_fails_on_a_release_without_the_notices(self):
        self.write_pin(expected_pin_text())
        self.assertEqual(self.check(FakeRelease(notices=None)), 1)
        self.assertIn(f"publishes no {NOTICES}", self.stderr.getvalue())

    def test_names_every_difference_not_only_the_first(self):
        text = expected_pin_text().replace('"macos_team_id": "54A57TH9BJ"', '"macos_team_id": "AAAAAAAAAA"')
        text = text.replace('"version": "0.1.0"', '"version": "0.1.1"')
        self.write_pin(text)
        self.assertEqual(self.check(), 1)
        self.assertIn("version: the pin has '0.1.1', the release gives '0.1.0'", self.stderr.getvalue())
        self.assertIn("macos_team_id: the pin has 'AAAAAAAAAA'", self.stderr.getvalue())

    def test_fails_on_a_release_whose_bytes_its_signatures_do_not_cover(self):
        self.write_pin(expected_pin_text())
        self.assertEqual(self.check(runner=FakeRunner(cosign_exit=1)), 1)
        self.assertIn("cosign refused the signature", self.stderr.getvalue())

    def test_fails_on_a_pin_that_is_not_in_the_written_form(self):
        self.write_pin(json.dumps(json.loads(expected_pin_text()), indent=4) + "\n")
        self.assertEqual(self.check(), 1)
        self.assertIn("is not in the form this script writes", self.stderr.getvalue())

    # Every field equal, rendered the way the script renders, in another key
    # order: the written form includes the order, so it is still not that form.
    def test_fails_on_a_pin_whose_keys_are_reordered(self):
        written = json.loads(expected_pin_text())
        for name, reordered in (
            ("top level", {"tag": written["tag"], **{k: v for k, v in written.items() if k != "tag"}}),
            ("targets", {**written, "targets": dict(reversed(list(written["targets"].items())))}),
        ):
            with self.subTest(order=name):
                self.write_pin(json.dumps(reordered, indent=2) + "\n")
                self.assertEqual(shared.pin_differences(written, reordered), [])
                self.assertEqual(self.check(), 1)
                self.assertIn("is not in the form this script writes", self.stderr.getvalue())

    def test_fails_on_a_hello_value_that_is_not_a_value(self):
        self.write_pin(expected_pin_text().replace('"protocol_version": 1', '"protocol_version": "1"'))
        self.assertEqual(self.check(), 1)
        self.assertIn("protocol_version: the pin has '1', not an integer", self.stderr.getvalue())

    def test_refuses_without_cosign(self):
        self.write_pin(expected_pin_text())
        self.assertEqual(self.check(which=without_cosign), 1)
        self.assertIn("cosign is not on PATH", self.stderr.getvalue())

    def test_refuses_a_missing_pin(self):
        self.assertEqual(self.check(), 1)
        self.assertIn("does not exist; make it with --tag", self.stderr.getvalue())


class CheckedInPinTest(unittest.TestCase):
    """The one invariant about the checked-in file itself: it is what the script
    writes, for the targets the script knows. Its bytes are proven by --check."""

    def test_the_checked_in_pin_is_in_the_form_the_script_writes(self):
        text = CHECKED_IN_PIN.read_text(encoding="utf-8")
        checked_in = json.loads(text)
        self.assertEqual(text, shared.render_pin(checked_in))
        self.assertEqual(list(checked_in["targets"]), list(pin.HELPER.targets))
        rebuilt = pin.HELPER.build_pin(
            checked_in["tag"],
            {"protocol_version": checked_in["protocol_version"], "iroh_version": checked_in["iroh_version"]},
            {target: entry["sha256"] for target, entry in checked_in["targets"].items()},
            checked_in.get("notices", {}).get("sha256"),
        )
        self.assertEqual(shared.pin_differences(rebuilt, checked_in), [])


if __name__ == "__main__":
    unittest.main()
