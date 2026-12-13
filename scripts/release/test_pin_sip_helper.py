#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Hermetic tests for pin_sip_helper.

The proofs themselves are `pinned_helper.py`'s, which test_pin_iroh_helper.py
holds in full; these hold what is the phone helper's own: its assets, its
signing identity, a `hello` with no upstream version, the exact
`fermix-sip <version>` line and the pin those make. No network, no cosign, no
helper (pinned_helper_fakes). Run with:
  uv run scripts/release/test_pin_sip_helper.py
"""

import contextlib
import io
import json
import sys
import tempfile
import unittest
from functools import partial
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import pin_sip_helper as pin  # noqa: E402
import pinned_helper as shared  # noqa: E402
import pinned_helper_fakes as fakes  # noqa: E402
from pinned_helper_fakes import sha, with_cosign  # noqa: E402

TAG = "v0.7.3"
IDENTITY = "https://github.com/tezra-io/fermix-sip/.github/workflows/release.yml@refs/tags/v0.7.3"
ISSUER = "https://token.actions.githubusercontent.com"
HELLO = b'{"event":"hello","protocol_version":1,"helper_version":"0.7.3"}\n'
VERSION_LINE = b"fermix-sip 0.7.3\n"
NOTICES = "fermix-sip-THIRD-PARTY-NOTICES.txt"
NOTICES_TEXT = b"THIRD-PARTY NOTICES\n\ninvented notices for a phone helper\n"
MAC_HOST = ("Darwin", "arm64")
CHECKED_IN_PIN = Path(__file__).resolve().parents[2] / "apps/fermix_core/priv/sip_helper/PIN.json"

FakeRelease = partial(fakes.FakeRelease, pin.HELPER, TAG, notices=NOTICES_TEXT)
FakeRunner = partial(fakes.FakeRunner, hello=HELLO, version=VERSION_LINE)


def expected_pin_text():
    digests = {asset: sha(data) for asset, data in fakes.good_binaries(pin.HELPER).items()}
    return f"""{{
  "schema_version": 2,
  "repository": "tezra-io/fermix-sip",
  "tag": "v0.7.3",
  "version": "0.7.3",
  "protocol_version": 1,
  "certificate_identity": "{IDENTITY}",
  "certificate_oidc_issuer": "{ISSUER}",
  "macos_team_id": "54A57TH9BJ",
  "notices": {{
    "asset": "{NOTICES}",
    "sha256": "{sha(NOTICES_TEXT)}"
  }},
  "targets": {{
    "macos_aarch64": {{
      "asset": "fermix-sip-macos-aarch64",
      "sha256": "{digests['fermix-sip-macos-aarch64']}"
    }},
    "macos_x86_64": {{
      "asset": "fermix-sip-macos-x86_64",
      "sha256": "{digests['fermix-sip-macos-x86_64']}"
    }},
    "linux_aarch64": {{
      "asset": "fermix-sip-linux-aarch64",
      "sha256": "{digests['fermix-sip-linux-aarch64']}"
    }},
    "linux_x86_64": {{
      "asset": "fermix-sip-linux-x86_64",
      "sha256": "{digests['fermix-sip-linux-x86_64']}"
    }}
  }}
}}
"""


class SipHelperTest(unittest.TestCase):
    def test_the_identity_is_the_sip_tags_release_workflow(self):
        self.assertEqual(pin.HELPER.certificate_identity(TAG), IDENTITY)

    def test_its_hello_gives_the_protocol_and_helper_versions_and_nothing_else(self):
        self.assertEqual(
            pin.HELPER.parse_hello("helper", HELLO + b'{"event":"log"}\n', "0.7.3"),
            {"protocol_version": 1, "helper_version": "0.7.3"},
        )

    def test_its_hello_must_name_the_tag_and_an_integer_protocol(self):
        for stdout, reason in (
            (HELLO.replace(b"0.7.3", b"0.7.2"), "helper_version '0.7.2', and the tag is v0.7.3"),
            (HELLO.replace(b'"protocol_version":1', b'"protocol_version":"1"'), "not an integer"),
            (b"fermix-sip 0.7.3\n", "not JSON"),
        ):
            with self.subTest(reason=reason), self.assertRaisesRegex(shared.PinError, reason):
                pin.HELPER.parse_hello("helper", stdout, "0.7.3")


class PinTestCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="fermix-sip-pin-test-")
        self.addCleanup(self.tmp.cleanup)
        self.pin_path = Path(self.tmp.name) / "PIN.json"
        self.stdout = io.StringIO()
        self.stderr = io.StringIO()

    def run_main(self, argv, release, runner, host=MAC_HOST):
        self.stdout, self.stderr = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(self.stdout), contextlib.redirect_stderr(self.stderr):
            return pin.main(
                [*argv, "--pin", str(self.pin_path)], fetch=release.fetch, runner=runner, which=with_cosign, host=host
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
        self.assertIn(f"{sha(NOTICES_TEXT)}  notices  {NOTICES}", self.stdout.getvalue())
        self.assertIn(f"wrote {self.pin_path} for tezra-io/fermix-sip v0.7.3", self.stdout.getvalue())

    def test_cosign_checks_every_sip_asset_against_the_sip_tags_identity(self):
        runner = FakeRunner()
        self.assertEqual(self.make(runner=runner), 0, self.stderr.getvalue())
        self.assertEqual(
            sorted(Path(command[-1]).name for command in runner.cosign_calls),
            sorted([*fakes.good_binaries(pin.HELPER), NOTICES]),
        )
        for command in runner.cosign_calls:
            self.assertEqual(command[command.index("--certificate-identity") + 1], IDENTITY)

    def test_runs_the_hosts_own_sip_binary_for_its_hello_and_its_version(self):
        runner = FakeRunner()
        self.assertEqual(self.make(runner=runner, host=("Linux", "aarch64")), 0, self.stderr.getvalue())
        [(hello, _), (version, _)] = runner.helper_calls
        self.assertEqual(Path(hello[0]).name, "fermix-sip-linux-aarch64")
        self.assertEqual(version, [hello[0], "--version"])

    # The release verifiers require this exact line from every tree's phone
    # helper, so a build whose `--version` says anything more is refused here.
    def test_refuses_a_version_line_that_is_not_exactly_the_helper_and_its_version(self):
        for printed in (
            b"fermix-sip 0.7.3 (sip 1.0.0)\n",
            b"fermix-sip 0.7.2\n",
            b"fermix-sip 0.7.3",
            b"fermix-iroh 0.7.3\n",
        ):
            with self.subTest(printed=printed):
                self.assert_refused(
                    self.make(runner=FakeRunner(version=printed)),
                    f"fermix-sip-macos-aarch64 --version printed {printed.decode()!r}, and the release "
                    f"verifiers require exactly {VERSION_LINE.decode()!r}",
                )

    def test_refuses_a_release_without_the_sip_notices(self):
        release = FakeRelease(notices=None)
        self.assert_refused(self.make(release), f"v0.7.3 publishes no {NOTICES} (SHA256SUMS does not list it)")

    def test_downloads_only_from_the_sip_release(self):
        release = FakeRelease()
        self.assertEqual(self.make(release), 0, self.stderr.getvalue())
        prefix = "https://github.com/tezra-io/fermix-sip/releases/download/v0.7.3/"
        self.assertEqual([url for url in release.fetched if not url.startswith(prefix)], [])
        self.assertIn(prefix + "fermix-sip-linux-x86_64.sig", release.fetched)


class CheckPinTest(PinTestCase):
    def check(self, release=None, runner=None):
        return self.run_main(["--check"], release or FakeRelease(), runner or FakeRunner())

    def test_passes_on_the_pin_its_release_gives_and_changes_nothing(self):
        self.pin_path.write_text(expected_pin_text(), encoding="utf-8")
        mtime = self.pin_path.stat().st_mtime_ns
        runner = FakeRunner()
        self.assertEqual(self.check(runner=runner), 0, self.stderr.getvalue())
        self.assertEqual(self.pin_path.stat().st_mtime_ns, mtime)
        self.assertEqual(runner.helper_calls, [], "--check does not run the helper")
        self.assertIn("verified for 4 targets and the notices", self.stdout.getvalue())

    # A phone helper's hello names no upstream version, so a pin that carries
    # one carries a value no release gives.
    def test_fails_on_a_pin_that_carries_a_field_the_release_does_not_give(self):
        written = json.loads(expected_pin_text())
        self.pin_path.write_text(json.dumps({**written, "iroh_version": "1.3.0"}, indent=2) + "\n", encoding="utf-8")
        self.assertEqual(self.check(), 1)
        self.assertIn(
            "pin_sip_helper.py: PIN.json differs: iroh_version: the pin has '1.3.0', which the release does not give",
            self.stderr.getvalue(),
        )

    def test_fails_on_a_changed_digest_and_a_protocol_that_is_not_an_integer(self):
        good = sha(fakes.good_binaries(pin.HELPER)["fermix-sip-linux-x86_64"])
        text = expected_pin_text().replace(good, "e" * 64).replace('"protocol_version": 1', '"protocol_version": "1"')
        self.pin_path.write_text(text, encoding="utf-8")
        self.assertEqual(self.check(), 1)
        self.assertIn(f"targets.linux_x86_64.sha256: the pin has '{'e' * 64}', the release gives '{good}'", self.stderr.getvalue())
        self.assertIn("protocol_version: the pin has '1', not an integer", self.stderr.getvalue())


class CheckedInPinTest(unittest.TestCase):
    """The checked-in pin is what the script writes, for the targets it knows.
    Its bytes are proven by --check, its protocol by the engine's own test."""

    def test_the_checked_in_pin_is_in_the_form_the_script_writes(self):
        text = CHECKED_IN_PIN.read_text(encoding="utf-8")
        checked_in = json.loads(text)
        self.assertEqual(text, shared.render_pin(checked_in))
        self.assertEqual(list(checked_in["targets"]), list(pin.HELPER.targets))
        rebuilt = pin.HELPER.build_pin(
            checked_in["tag"],
            {"protocol_version": checked_in["protocol_version"]},
            {target: entry["sha256"] for target, entry in checked_in["targets"].items()},
            checked_in["notices"]["sha256"],
        )
        self.assertEqual(shared.pin_differences(rebuilt, checked_in), [])


if __name__ == "__main__":
    unittest.main()
