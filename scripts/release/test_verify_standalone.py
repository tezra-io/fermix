#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Hermetic tests for standalone release smoke verification."""

import hashlib
import json
import os
import struct
import subprocess
import tempfile
import time
import unittest
from dataclasses import dataclass
from pathlib import Path

SCRIPT = Path(__file__).with_name("verify_standalone.sh")
VERSION = "0.9.0"
IROH_VERSION_LINE = "fermix-iroh 0.1.0 (iroh 1.3.0)"
IROH_TEAM_ID = "ABCDE12345"
SIP_VERSION_LINE = "fermix-sip 0.4.2"
SIP_TEAM_ID = "FGHIJ67890"
TARGETS = ("linux_aarch64", "linux_x86_64", "macos_aarch64", "macos_x86_64")


@dataclass
class HelperFixture:
    """One pinned helper the stub unpacks: where it lies, the pin a run writes
    for it, and the source files whose bytes that pin names (or, for
    `other_bytes`, does not)."""

    key: str
    version_line: str
    other_version_line: str
    team_id: str
    pin_fields: dict
    pin: Path
    source: Path
    notices_source: Path
    pinned_digest: str | None = None
    pinned_notices_digest: str | None = None

    @property
    def name(self):
        return f"fermix-{self.key}"

    @property
    def dir(self):
        return f"{self.key}_helper"

    # The file a target's tree holds the helper as (`PinnedHelper.file_name/2`).
    def file(self, target):
        return "Fermix Network" if self.key == "iroh" and target.startswith("macos_") else self.name


class VerifyStandaloneTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="fermix-standalone-verify-")
        self.base = Path(self.tmp.name)
        self.artifact = self.base / "fermix_macos_aarch64"
        self.pin = self.base / "PIN.json"
        self.helpers = {
            "iroh": HelperFixture(
                "iroh",
                IROH_VERSION_LINE,
                "fermix-iroh 0.1.0 (iroh 1.2.0)",
                IROH_TEAM_ID,
                {"tag": "v0.1.0", "version": "0.1.0", "iroh_version": "1.3.0"},
                self.pin,
                self.base / "helper-payload" / "fermix-iroh",
                self.base / "helper-payload" / "THIRD-PARTY-NOTICES.txt",
            ),
            "sip": HelperFixture(
                "sip",
                SIP_VERSION_LINE,
                "fermix-sip 0.4.2 (sip 1.0.0)",
                SIP_TEAM_ID,
                {"tag": "v0.4.2", "version": "0.4.2"},
                self.base / "SIP_PIN.json",
                self.base / "sip-payload" / "fermix-sip",
                self.base / "sip-payload" / "THIRD-PARTY-NOTICES.txt",
            ),
        }
        self.empty_payload = self.base / "empty-payload"
        self.codesign_bin = self.base / "codesign-bin"
        self.codesign_log = self.base / "codesign.log"

    def tearDown(self):
        self.tmp.cleanup()

    def test_runs_version_and_packaged_disclaim_check_for_macos(self):
        self._write_artifact(create_disclaim=True)

        result = self._run("macos_aarch64")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"fermix {VERSION}", result.stdout)
        self.assertIn("would perform this transaction:", result.stdout)
        self.assertIn("coding worker 0.9.0 verified", result.stdout)
        self.assertIn("disclaim: ok", result.stdout)

    def test_rejects_macos_artifact_without_packaged_disclaim(self):
        self._write_artifact(create_disclaim=False)

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("disclaim shim not found", result.stderr)

    def test_rejects_non_executable_packaged_disclaim(self):
        self._write_artifact(create_disclaim=True, disclaim_executable=False)

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("disclaim shim is not executable", result.stderr)

    def test_rejects_packaged_disclaim_that_fails_its_self_check(self):
        self._write_artifact(create_disclaim=True, disclaim_exit=1)

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("disclaim shim self-check failed", result.stderr)

    # M91: the accessory serial helper ships beside the shim in every macOS
    # payload; its self-check is its usage refusal, which opens no device and
    # lists nothing.
    def test_runs_the_packaged_serial_helpers_usage_check_for_macos(self):
        self._write_artifact(create_disclaim=True)

        result = self._run("macos_aarch64")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("fermix_serial: usage:", result.stdout)

    def test_rejects_macos_artifact_without_packaged_serial_helper(self):
        self._write_artifact(create_disclaim=True, serial_helper="missing")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("accessory serial helper not found", result.stderr)

    def test_rejects_non_executable_packaged_serial_helper(self):
        self._write_artifact(create_disclaim=True, serial_helper="not_executable")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("accessory serial helper is not executable", result.stderr)

    def test_rejects_a_serial_helper_that_does_not_refuse_bad_arguments(self):
        self._write_artifact(create_disclaim=True, serial_helper="accepts_anything")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("accessory serial helper self-check failed", result.stderr)

    def test_linux_artifact_refuses_not_macos_and_needs_no_disclaim(self):
        self.artifact = self.base / "fermix_linux_x86_64"
        self._write_artifact(create_disclaim=False, migrate="refused:not_macos")

        result = self._run("linux_x86_64")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"fermix {VERSION}", result.stdout)
        self.assertIn("refused (not_macos)", result.stdout)

    def test_rejects_version_output_that_does_not_match(self):
        self._write_artifact(create_disclaim=True, version="0.8.0")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("--version output does not contain 0.9.0", result.stderr)

    # The class this stage exists for: an Always On owner's documented command,
    # run from the home they log in to, which the engine account cannot open.
    def test_rejects_an_artifact_that_crashes_in_a_directory_it_cannot_open(self):
        self._write_artifact(create_disclaim=True, closed_cwd="crashes")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("run from a directory this account cannot open, the artifact must refuse", result.stderr)
        self.assertIn("Crash dump is being written", result.stderr)

    def test_rejects_an_artifact_that_starts_in_a_directory_it_cannot_open(self):
        self._write_artifact(create_disclaim=True, closed_cwd="starts")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("(it exited 0)", result.stderr)

    def test_a_refusal_in_a_directory_it_cannot_open_passes(self):
        self._write_artifact(create_disclaim=True)

        result = self._run("macos_aarch64")

        self.assertEqual(result.returncode, 0, result.stderr)
        # macOS's /bin/sh reports the unreadable directory before the stand-in's first line.
        self.assertRegex(
            result.stdout, r"closed working directory: (?:shell-init: [^\n]*\n)?fermix: Fermix cannot start in "
        )

    # The class this stage exists for: a verb that waits for ever on a print
    # nobody answers, once its reader has gone (`fermix devices | head -1`).
    def test_a_verb_whose_output_nobody_reads_ends_quietly(self):
        self._write_artifact(create_disclaim=True)

        result = self._run("macos_aarch64")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("unread output: exit 141", result.stdout)

    def test_rejects_a_verb_that_fails_when_nobody_reads_its_output(self):
        for unread, said in (("crashes", "(it was: exit 1)"), ("talks", "Writer crashed")):
            with self.subTest(unread=unread):
                self._write_artifact(create_disclaim=True, unread=unread)

                result = self._run("macos_aarch64")

                self.assertNotEqual(result.returncode, 0)
                self.assertIn("with nobody reading its output, --version must end quietly", result.stderr)
                self.assertIn(said, result.stderr)

    def test_rejects_unknown_target_before_running_artifact(self):
        marker = self.base / "ran"
        self._write_artifact(create_disclaim=False, marker=marker)

        result = self._run("windows_x86_64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unsupported standalone target", result.stderr)
        self.assertFalse(marker.exists())

    def test_rejects_missing_non_regular_and_symlink_artifacts(self):
        missing = self._run("macos_aarch64")
        self.assertNotEqual(missing.returncode, 0)
        self.assertIn("regular file", missing.stderr)

        self.artifact.mkdir()
        directory = self._run("macos_aarch64")
        self.assertNotEqual(directory.returncode, 0)
        self.assertIn("regular file", directory.stderr)

        self.artifact.rmdir()
        target = self.base / "target"
        target.write_text("artifact\n", encoding="utf-8")
        self.artifact.symlink_to(target)
        symlink = self._run("macos_aarch64")
        self.assertNotEqual(symlink.returncode, 0)
        self.assertIn("regular file", symlink.stderr)

    def test_rejects_wrong_argument_count(self):
        result = subprocess.run(
            [str(SCRIPT), str(self.artifact), "macos_aarch64"],
            text=True,
            capture_output=True,
            check=False,
        )

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("usage:", result.stderr)

    # ── the migrate-to-app preflight stage ────────────────────────────────

    # The class this stage exists for: the packaged binary reading the release
    # it boots out of as somebody else's `fermix` on PATH.
    def test_rejects_a_binary_that_refuses_its_own_launcher_on_path(self):
        self._write_artifact(create_disclaim=True, migrate="refused:foreign_cli_target")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("foreign_cli_target", result.stderr)
        self.assertIn("own launcher", result.stderr)

    def test_rejects_a_refusal_from_a_stage_before_the_path_probe(self):
        self._write_artifact(create_disclaim=True, migrate="refused:no_formula_install")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("refused the throwaway world (no_formula_install)", result.stderr)

    def test_rejects_a_probe_failure(self):
        self._write_artifact(create_disclaim=True, migrate="probe_failed")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("could not read the throwaway world", result.stderr)

    def test_rejects_a_plan_that_does_not_name_the_packaged_launcher(self):
        self._write_artifact(create_disclaim=True, migrate="plan_without_packaged_launcher")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("did not name the unpacked release's own launcher", result.stderr)

    def test_rejects_a_migrate_verb_that_exits_zero_without_a_plan(self):
        self._write_artifact(create_disclaim=True, migrate="silent_success")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("plan must exit 2, got 0", result.stderr)

    def test_rejects_a_linux_binary_that_does_not_refuse_not_macos(self):
        self.artifact = self.base / "fermix_linux_x86_64"
        self._write_artifact(create_disclaim=False)

        result = self._run("linux_x86_64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must refuse not_macos", result.stderr)

    # The stub brew answers the three invocations the preflight makes and
    # refuses every other argv, so a brew call added later cannot pass this
    # gate unanswered. The plan behaviour runs all three; this artifact also
    # asserts the refusal, and exits 7 when the stub answered anyway.
    def test_the_stub_brew_answers_the_preflight_argv_and_refuses_the_rest(self):
        self._write_artifact(create_disclaim=True, migrate="strict_brew")

        result = self._run("macos_aarch64")

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("would perform this transaction:", result.stdout)

    # ── the tree-less plugins auth clear stage ────────────────────────────

    # The class this stage exists for: a keychain helper run under a command
    # host that a tree-less verb never has.
    def test_rejects_a_plugins_verb_that_asks_for_a_command_host(self):
        self._write_artifact(create_disclaim=True, plugins_clear="needs_command_host")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("under a command host this tree-less verb does not have", result.stderr)

    def test_rejects_a_plugins_verb_that_fails_in_the_throwaway_world(self):
        self._write_artifact(create_disclaim=True, plugins_clear="refused")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must exit 0 in the throwaway world, got 1", result.stderr)

    def test_rejects_a_plugins_verb_that_never_reaches_the_keychain_helper(self):
        self._write_artifact(create_disclaim=True, plugins_clear="no_helper")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("this stage proved nothing", result.stderr)

    # The stage runs before migrate-to-app, which ends the script on Linux.
    def test_linux_artifact_runs_the_plugins_stage_too(self):
        self.artifact = self.base / "fermix_linux_x86_64"
        self._write_artifact(
            create_disclaim=False,
            migrate="refused:not_macos",
            plugins_clear="needs_command_host",
        )

        result = self._run("linux_x86_64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("under a command host this tree-less verb does not have", result.stderr)

    # The stand-in keychain answers the one delete the verb makes and refuses
    # every other argv, so a keychain call added later cannot pass unanswered.
    # This artifact asserts the refusal, and exits 7 when the stand-in answered.
    def test_the_stand_in_keychain_answers_the_delete_and_refuses_the_rest(self):
        self._write_artifact(create_disclaim=True, plugins_clear="strict_keychain")

        result = self._run("macos_aarch64")

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("deleted the stored api key for discord", result.stdout)

    # ── the tree-less computer join stage ─────────────────────────────────

    # M102 J2: the verb joins through the running Fermix, so with none it
    # refuses by name, asking the keychain nothing and writing nothing.
    def test_a_join_with_no_fermix_running_is_refused_before_it_asks_anything(self):
        self._write_artifact(create_disclaim=True)

        result = self._run("macos_aarch64")

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(
            "fermix computer join: Fermix is not running here. Start it, then run this again.",
            result.stdout,
        )

    # The verb as it was: it joined tree-less, with no Fermix to carry the
    # join on, and so could not join a computer its server had removed.
    def test_rejects_a_join_that_joins_with_no_fermix_running(self):
        self._write_artifact(create_disclaim=True, computer_join="joins_treeless")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("computer join with no Fermix running must exit 1, got 0", result.stderr)

    def test_rejects_a_join_that_asks_the_keychain_before_it_finds_fermix(self):
        self._write_artifact(create_disclaim=True, computer_join="asks_keychain")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("computer join with no Fermix running asked the keychain", result.stderr)

    def test_rejects_a_refused_join_that_leaves_a_join_behind(self):
        self._write_artifact(create_disclaim=True, computer_join="leaves_join")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("computer join with no Fermix running wrote a join", result.stderr)

    def test_rejects_a_join_refused_in_other_words(self):
        self._write_artifact(create_disclaim=True, computer_join="no_code_first")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("did not say that Fermix is not running", result.stderr)

    def test_rejects_a_join_that_asks_for_a_command_host(self):
        self._write_artifact(create_disclaim=True, computer_join="needs_command_host")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn(
            "computer join ran its keychain helper under a command host", result.stderr
        )

    # The stage runs before migrate-to-app, which ends the script on Linux.
    def test_linux_artifact_runs_the_computer_join_stage_too(self):
        self.artifact = self.base / "fermix_linux_x86_64"
        self._write_artifact(
            create_disclaim=False,
            migrate="refused:not_macos",
            computer_join="joins_treeless",
        )

        result = self._run("linux_x86_64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("computer join with no Fermix running must exit 1, got 0", result.stderr)

    # ── the tree-less auth logout stage ───────────────────────────────────

    def test_rejects_a_logout_that_does_not_report_the_removed_entry(self):
        self._write_artifact(create_disclaim=True, auth_logout="silent")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("auth logout did not report the removed entry", result.stderr)

    def test_rejects_a_logout_that_leaves_the_tokens(self):
        self._write_artifact(create_disclaim=True, auth_logout="keeps_tokens")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("left the ChatGPT tokens in auth.json", result.stderr)

    def test_rejects_a_logout_that_keeps_the_registration(self):
        self._write_artifact(create_disclaim=True, auth_logout="keeps_registration")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("left the ChatGPT registration in auth.json", result.stderr)

    def test_rejects_a_logout_that_leaves_a_lockfile(self):
        self._write_artifact(create_disclaim=True, auth_logout="leaves_lock")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("auth logout left a lockfile behind", result.stderr)

    # ── the browser-bridge pump stage ─────────────────────────────────────

    # The class this stage exists for: a verb whose stdout IS a wire, started by
    # a browser with no shell environment, in a release that installs its own
    # stdout log handler after the config provider has already logged.
    def test_rejects_a_pump_that_writes_to_stdout(self):
        self._write_artifact(create_disclaim=True, browser_bridge="noisy_stdout")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("wrote to stdout, which is the native-messaging wire", result.stderr)

    # The other half of the same file: the manifest decides which extension may
    # connect, and the pump has to read the same list Chrome does.
    def test_rejects_a_pump_that_admits_an_unlisted_origin(self):
        self._write_artifact(create_disclaim=True, browser_bridge="admits_any_origin")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("admitted an unlisted origin", result.stderr)

    def test_rejects_an_install_that_writes_no_manifest(self):
        self._write_artifact(create_disclaim=True, browser_bridge="no_manifest")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("wrote no manifest", result.stderr)

    # The stage runs before migrate-to-app, which ends the script on Linux, so a
    # Linux artifact walks it too.
    def test_linux_artifact_runs_the_browser_bridge_stage_too(self):
        self.artifact = self.base / "fermix_linux_x86_64"
        self._write_artifact(
            create_disclaim=False,
            migrate="refused:not_macos",
            browser_bridge="noisy_stdout",
        )

        result = self._run("linux_x86_64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("wrote to stdout, which is the native-messaging wire", result.stderr)

    # ── the TLS stage ────────────────────────────────────────────────────
    # Every certificate is decoded by OTP's asn1 native library, so a release
    # holding the build machine's copy fails every HTTPS connection; the stage
    # makes one, the manifest check, from the artifact the release publishes.

    def test_a_manifest_check_over_https_passes(self):
        self._write_artifact(create_disclaim=True)

        result = self._run("macos_aarch64")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("fermix upgrade: already on the latest version", result.stdout)

    def test_rejects_an_artifact_that_cannot_reach_the_manifest_over_https(self):
        self._write_artifact(create_disclaim=True, upgrade="tls_fails")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("could not reach the release manifest over HTTPS", result.stderr)
        self.assertIn("tls_alert", result.stderr)

    def test_rejects_a_manifest_check_that_reports_no_version(self):
        self._write_artifact(create_disclaim=True, upgrade="silent")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("did not report a version", result.stderr)

    # ── the settings no-daemon stage ──────────────────────────────────────

    def test_settings_with_no_daemon_refuses_with_exit_3_and_one_json_object(self):
        self._write_artifact(create_disclaim=True)

        result = self._run("macos_aarch64")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("settings change only through it", result.stdout)

    # The release that lacks the verb: the dispatcher's unknown-command exit.
    def test_rejects_an_artifact_without_the_settings_verb(self):
        self._write_artifact(create_disclaim=True, settings="unknown_verb")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must exit 3, got 2", result.stderr)

    # Exit 1 is the older management clients' not-running code; settings
    # reserves 3 for it so a script can tell "no daemon" from "refused".
    def test_rejects_a_settings_verb_that_exits_1_with_no_daemon(self):
        self._write_artifact(create_disclaim=True, settings="exit_one")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must exit 3, got 1", result.stderr)

    # The class this stage exists for: boot logging on stdout in the packaged
    # runtime, ahead of the one JSON object a script parses.
    def test_rejects_settings_json_with_a_log_line_on_stdout(self):
        self._write_artifact(create_disclaim=True, settings="noisy_stdout")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must print exactly", result.stderr)

    def test_rejects_settings_that_prints_its_sentence_on_stdout(self):
        self._write_artifact(create_disclaim=True, settings="human_stdout")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must print exactly", result.stderr)

    def test_rejects_settings_that_does_not_say_why_on_stderr(self):
        self._write_artifact(create_disclaim=True, settings="silent")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("did not say on stderr why it changed nothing", result.stderr)

    # The stage runs before migrate-to-app, which ends the script on Linux.
    def test_linux_artifact_runs_the_settings_stage_too(self):
        self.artifact = self.base / "fermix_linux_x86_64"
        self._write_artifact(
            create_disclaim=False,
            migrate="refused:not_macos",
            settings="exit_one",
        )

        result = self._run("linux_x86_64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must exit 3, got 1", result.stderr)

    # ── the fermix status and lock stage ──────────────────────────────────

    def test_status_reads_the_daemons_lock_beside_a_stale_socket(self):
        self._write_artifact(create_disclaim=True)

        result = self._run("macos_aarch64")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("fermix: not running", result.stdout)
        self.assertIn("could not tell whether it is running: its control socket", result.stdout)

    # The class this stage exists for: a refused socket read as stopped while a
    # daemon holds its lock. The stand-in it started ends with the run's
    # directory, though the stage failed while it ran.
    def test_rejects_a_status_that_ignores_the_lock_and_leaves_no_stand_in(self):
        self._write_artifact(create_disclaim=True, status="ignores_lock")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("whose lock another process holds must exit 1, got 3", result.stderr)
        holder = int((self.base / "holder.pid").read_text(encoding="utf-8"))
        self.assertTrue(self._ends(holder), f"the stand-in daemon {holder} outlived the run")

    # The NIF the read needs, missing from the packaged runtime: every lock is
    # unreadable, so even a crashed daemon's home reads as could not tell.
    def test_rejects_a_status_whose_lock_read_fails(self):
        self._write_artifact(create_disclaim=True, status="lock_unreadable")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("a lock nothing holds must exit 3, got 1", result.stderr)

    def test_rejects_an_artifact_without_the_status_verb(self):
        self._write_artifact(create_disclaim=True, status="unknown_verb")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("a lock nothing holds must exit 3, got 2", result.stderr)

    # The stage runs before migrate-to-app, which ends the script on Linux.
    def test_linux_artifact_runs_the_status_lock_stage_too(self):
        self.artifact = self.base / "fermix_linux_x86_64"
        self._write_artifact(create_disclaim=False, migrate="refused:not_macos", status="ignores_lock")

        result = self._run("linux_x86_64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("whose lock another process holds must exit 1, got 3", result.stderr)

    # ── a second engine on the held home ─────────────────────────────────

    def test_a_second_engine_on_a_held_home_is_refused_and_leaves_it_as_it_was(self):
        self._write_artifact(create_disclaim=True)

        result = self._run("macos_aarch64")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("{another_daemon_running,", result.stdout)

    def test_rejects_a_second_engine_that_exits_zero(self):
        self._write_artifact(create_disclaim=True, run="exits_zero")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("another engine holds must exit non-zero, got 0", result.stderr)

    def test_rejects_a_second_engine_refused_for_another_reason(self):
        self._write_artifact(create_disclaim=True, run="other_reason")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("did not name the running engine as its reason (exit 1)", result.stderr)

    # The class this stage exists for: an engine that reaches the home before
    # it finds the lock held.
    def test_rejects_a_second_engine_that_writes_the_home_before_it_stops(self):
        self._write_artifact(create_disclaim=True, run="writes_home")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("another engine holds changed the home", result.stderr)
        self.assertIn("fermix.db", result.stderr)

    def test_rejects_a_second_engine_that_leaves_a_process_and_ends_it(self):
        self._write_artifact(create_disclaim=True, run="lingers")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("exited (1) and left a process running", result.stderr)
        lingering = int((self.base / "lingering.pid").read_text(encoding="utf-8"))
        self.assertTrue(self._ends(lingering), f"the process {lingering} the run left outlived the stage")

    def test_linux_artifact_runs_the_second_engine_stage_too(self):
        self.artifact = self.base / "fermix_linux_x86_64"
        self._write_artifact(create_disclaim=False, migrate="refused:not_macos", run="exits_zero")

        result = self._run("linux_x86_64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("another engine holds must exit non-zero, got 0", result.stderr)

    # Whether `pid` has ended, looked at every 0.1 s for 10 s at most.
    @staticmethod
    def _ends(pid):
        for _ in range(100):
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return True
            time.sleep(0.1)
        return False

    # ── the fermix always-on no-daemon stage ──────────────────────────────

    # Every release build serves Always On, and its verb needs the engine: with
    # no daemon a step refuses engine_stopped and writes nothing.
    def test_always_on_in_a_release_reaches_for_the_engine_and_writes_nothing(self):
        self._write_artifact(create_disclaim=True)

        result = self._run("macos_aarch64")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("fermix always-on: Fermix is not running from this home", result.stdout)
        self.assertNotIn("not in this release", result.stdout)

    # A release that still refuses Always On, as every build did before it
    # shipped.
    def test_rejects_a_release_whose_always_on_still_refuses(self):
        self._write_artifact(create_disclaim=True, always_on="refuses_unreleased")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("with no daemon must print exactly the engine_stopped envelope", result.stderr)

    # The release that lacks the verb: the dispatcher's unknown-command exit.
    def test_rejects_an_artifact_without_the_always_on_verb(self):
        self._write_artifact(create_disclaim=True, always_on="unknown_verb")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("fermix always-on own-server with no daemon must exit 1, got 2", result.stderr)

    # The class this stage exists for: a step that answers as done with no
    # engine to take it.
    def test_rejects_an_always_on_step_that_succeeds_with_no_daemon(self):
        self._write_artifact(create_disclaim=True, always_on="acts")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must exit 1, got 0", result.stderr)

    def test_rejects_always_on_json_with_a_log_line_on_stdout(self):
        self._write_artifact(create_disclaim=True, always_on="noisy_stdout")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must print exactly the engine_stopped envelope", result.stderr)

    def test_rejects_always_on_that_does_not_say_why_on_stderr(self):
        self._write_artifact(create_disclaim=True, always_on="silent")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("did not say on stderr why it took no step", result.stderr)

    def test_rejects_always_on_that_writes_a_home_with_no_daemon(self):
        self._write_artifact(create_disclaim=True, always_on="writes_home")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn(
            "fermix always-on wrote more than the boot's secret_key_base into", result.stderr
        )

    # The stage runs before migrate-to-app, which ends the script on Linux.
    def test_linux_artifact_runs_the_always_on_stage_too(self):
        self.artifact = self.base / "fermix_linux_x86_64"
        self._write_artifact(create_disclaim=False, migrate="refused:not_macos", always_on="acts")

        result = self._run("linux_x86_64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must exit 1, got 0", result.stderr)

    # ── the fermix home stage ─────────────────────────────────────────────

    def test_home_exports_imports_and_marks_moved_once(self):
        self._write_artifact(create_disclaim=True)

        result = self._run("macos_aarch64")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("primary epoch: 5", result.stdout)
        self.assertIn("at primary epoch 6.", result.stdout)

    # The release that lacks the verb: the dispatcher's unknown-command exit.
    def test_rejects_an_artifact_without_the_home_verb(self):
        self._write_artifact(create_disclaim=True, home="unknown_verb")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("fermix home export must exit 0 in the throwaway world, got 2", result.stderr)

    def test_rejects_a_mark_moved_that_marks_a_moved_home_again(self):
        self._write_artifact(create_disclaim=True, home="marks_twice")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("a second fermix home mark-moved must exit 1, got 0", result.stderr)

    def test_rejects_a_mark_moved_that_writes_no_marker(self):
        self._write_artifact(create_disclaim=True, home="not_moved")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("fermix home mark-moved wrote no marker", result.stderr)

    # Home status is Always On's screen, which every release build serves: a
    # release that still refuses it, as every build did before it shipped.
    def test_rejects_a_release_whose_home_status_still_refuses(self):
        self._write_artifact(create_disclaim=True, home="status_refuses_unreleased")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("fermix home status with no daemon must exit 0, got 1", result.stderr)

    def test_rejects_a_home_status_that_answers_no_update_ceiling(self):
        self._write_artifact(create_disclaim=True, home="status_without_ceiling")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must answer the home's role and update ceiling", result.stderr)

    # The Linux package's first find: with Fermix stopped, the warning that the
    # home's computers could not be listed reached stdout ahead of the JSON.
    def test_rejects_home_status_json_with_a_log_line_on_stdout(self):
        self._write_artifact(create_disclaim=True, home="status_logs_on_stdout")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn(
            "in a home that never started must print exactly one JSON document on stdout",
            result.stderr,
        )
        self.assertIn("stdout is not one JSON document", result.stderr)

    def test_rejects_a_home_status_that_refuses_with_another_code(self):
        self._write_artifact(create_disclaim=True, home="status_other_refusal")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("fermix home status with no daemon must exit 0, got 1", result.stderr)

    # A settings file an earlier release wrote still carries a table this one
    # retired, Always On's test switch above all: the release boots on it,
    # names it once on stderr, and leaves the file as it is.
    def test_a_retired_settings_table_boots_and_is_named_once_on_stderr(self):
        self._write_artifact(create_disclaim=True)

        result = self._run("macos_aarch64")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.count(self._RETIRED_ALWAYS_ON), 1, result.stdout)

    def test_rejects_a_release_that_refuses_a_retired_settings_table(self):
        self._write_artifact(create_disclaim=True, home="status_retired_refuses")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("whose settings carry a retired table must exit 0, got 1", result.stderr)

    # The class this stage exists for: a notice said by every settings load,
    # which a verb, the setup page and the app repeat.
    def test_rejects_a_release_that_names_a_retired_table_on_every_load(self):
        self._write_artifact(create_disclaim=True, home="status_retired_twice")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("exactly once on stderr, named it 2 times", result.stderr)

    def test_rejects_a_release_that_never_names_a_retired_table(self):
        self._write_artifact(create_disclaim=True, home="status_retired_silent")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("exactly once on stderr, named it 0 times", result.stderr)

    def test_rejects_a_release_that_names_a_retired_table_on_stdout(self):
        self._write_artifact(create_disclaim=True, home="status_retired_on_stdout")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn(
            "whose settings carry a retired table must print exactly one JSON document",
            result.stderr,
        )

    # Only a settings save drops a retired table; a read leaves the file alone.
    def test_rejects_a_release_whose_home_status_rewrites_the_settings(self):
        self._write_artifact(create_disclaim=True, home="status_retired_rewrites")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("fermix home status changed the settings of", result.stderr)

    # The class the enroll stage exists for: the packaged binary taking a code
    # file that holds no enrollment code and making the home a candidate anyway.
    def test_rejects_an_enroll_that_accepts_an_invalid_code(self):
        self._write_artifact(create_disclaim=True, home="enroll_accepts")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("fermix home enroll with an invalid code must exit 1, got 0", result.stderr)

    def test_rejects_an_enroll_refusal_that_leaves_a_home_behind(self):
        self._write_artifact(create_disclaim=True, home="enroll_leaves_home")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn(
            "fermix home enroll left more than the boot's secret_key_base at", result.stderr
        )

    # The state a refusal must never leave: a role in the home's settings.
    def test_rejects_an_enroll_refusal_that_writes_a_role(self):
        self._write_artifact(create_disclaim=True, home="enroll_writes_role")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn(
            "fermix home enroll left more than the boot's secret_key_base at", result.stderr
        )

    def test_rejects_an_enroll_refusal_that_removes_the_code_file(self):
        self._write_artifact(create_disclaim=True, home="enroll_consumes")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("fermix home enroll removed the code file it refused", result.stderr)

    # The stage runs before migrate-to-app, which ends the script on Linux.
    def test_linux_artifact_runs_the_home_stage_too(self):
        self.artifact = self.base / "fermix_linux_x86_64"
        self._write_artifact(create_disclaim=False, migrate="refused:not_macos", home="unknown_verb")

        result = self._run("linux_x86_64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("fermix home export must exit 0 in the throwaway world, got 2", result.stderr)

    # Every run passes its own pins, written for the target it verifies, and
    # puts a stand-in `codesign` first on PATH: the macOS rows must not depend on
    # the host's signing tools, and a Linux host has none. `pin_entry` and
    # `pin_changes` are fermix-iroh's pin's, `sip_pin_entry` and
    # `sip_pin_changes` fermix-sip's; `codesign` applies to `codesign_helper`.
    #
    # The stub resolves its payload directory the way Burrito does, so the
    # host's own data-directory overrides are dropped: one would move the
    # stub's unpack out of the throwaway world and onto the host. A test that
    # needs one passes it in `extra_env`.
    def _run(
        self,
        target,
        artifact=None,
        cwd=None,
        codesign="team",
        pin_entry=True,
        pin_changes=None,
        extra_env=None,
        sip_pin_entry=True,
        sip_pin_changes=None,
        codesign_helper="iroh",
    ):
        self._write_pin(self.helpers["iroh"], target, pin_entry, pin_changes)
        self._write_pin(self.helpers["sip"], target, sip_pin_entry, sip_pin_changes)
        self._write_codesign(codesign, codesign_helper)
        environment = {
            name: value for name, value in os.environ.items() if name not in ("XDG_DATA_HOME", "FERMIX_INSTALL_DIR")
        }
        pins = [str(self.helpers["iroh"].pin), str(self.helpers["sip"].pin)]
        return subprocess.run(
            [str(SCRIPT), artifact or str(self.artifact), target, VERSION, *pins],
            cwd=cwd,
            env={**environment, "PATH": f"{self.codesign_bin}:{os.environ['PATH']}", **(extra_env or {})},
            text=True,
            capture_output=True,
            check=False,
        )

    # The staged-asset stage passes the bare downloaded file name from the
    # working directory; a name with no slash must not be looked up on PATH.
    def test_accepts_a_bare_artifact_name_in_the_working_directory(self):
        self._write_artifact(create_disclaim=True)

        result = self._run("macos_aarch64", artifact=self.artifact.name, cwd=self.artifact.parent)

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"fermix {VERSION}", result.stdout)

    # ── the bundled fermix-iroh helper stage ──────────────────────────────

    def test_checks_the_pinned_signed_helper_on_macos(self):
        self._write_artifact(create_disclaim=True)

        result = self._run("macos_aarch64")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"({IROH_VERSION_LINE})", result.stdout)
        calls = self.codesign_log.read_text(encoding="utf-8").splitlines()
        iroh_calls = [call.split(" /", 1)[0] for call in calls if call.endswith("/bin/Fermix Network")]
        self.assertEqual(iroh_calls, ["--verify --strict", "-dv"])

    # The stage runs before migrate-to-app, which ends the script on Linux, and
    # a Linux tree carries no signature to check.
    def test_linux_artifact_checks_the_helper_without_codesign(self):
        self.artifact = self.base / "fermix_linux_aarch64"
        self._write_artifact(create_disclaim=False, migrate="refused:not_macos")

        result = self._run("linux_aarch64")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"({IROH_VERSION_LINE})", result.stdout)
        self.assertFalse(self.codesign_log.exists())

    # ── the bundled Landlock shim stage (Linux) ───────────────────────────

    def test_linux_artifact_checks_the_landlock_shim(self):
        self.artifact = self.base / "fermix_linux_x86_64"
        self._write_artifact(create_disclaim=False, migrate="refused:not_macos")

        result = self._run("linux_x86_64")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertRegex(
            result.stdout,
            r"Landlock shim: .+/lib/fermix_nif-0\.9\.0/priv/fermix_landlock \(fermix_landlock: abi 6\)\n",
        )

    # A release runner whose kernel has no Landlock still proves the shim runs.
    def test_accepts_a_shim_that_says_landlock_is_unavailable_here(self):
        self.artifact = self.base / "fermix_linux_aarch64"
        self._write_artifact(create_disclaim=False, migrate="refused:not_macos", landlock_shim="unavailable")

        result = self._run("linux_aarch64")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("(fermix_landlock: Landlock is unavailable on this kernel", result.stdout)

    def test_rejects_a_linux_release_without_the_landlock_shim(self):
        self.artifact = self.base / "fermix_linux_x86_64"
        self._write_artifact(create_disclaim=False, migrate="refused:not_macos", landlock_shim="missing")

        result = self._run("linux_x86_64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must carry exactly one Landlock shim", result.stderr)
        self.assertIn("found 0", result.stderr)

    def test_rejects_a_linux_release_with_two_landlock_shims(self):
        self.artifact = self.base / "fermix_linux_x86_64"
        self._write_artifact(create_disclaim=False, migrate="refused:not_macos", landlock_shim="two")

        result = self._run("linux_x86_64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("found 2", result.stderr)

    def test_rejects_a_landlock_shim_that_is_not_an_executable_file(self):
        for behaviour in ("not_executable", "symlink"):
            with self.subTest(behaviour=behaviour):
                self.artifact = self.base / "fermix_linux_x86_64"
                self._write_artifact(create_disclaim=False, migrate="refused:not_macos", landlock_shim=behaviour)

                result = self._run("linux_x86_64")

                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Landlock shim is not an executable regular file", result.stderr)

    def test_rejects_a_dynamically_linked_landlock_shim_before_running_it(self):
        self.artifact = self.base / "fermix_linux_x86_64"
        self._write_artifact(create_disclaim=False, migrate="refused:not_macos", landlock_shim="dynamic")

        result = self._run("linux_x86_64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Landlock shim is dynamically linked", result.stderr)

    def test_rejects_a_landlock_shim_that_does_not_answer_its_abi(self):
        for behaviour in ("wrong_answer", "silent_success"):
            with self.subTest(behaviour=behaviour):
                self.artifact = self.base / "fermix_linux_x86_64"
                self._write_artifact(create_disclaim=False, migrate="refused:not_macos", landlock_shim=behaviour)

                result = self._run("linux_x86_64")

                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Landlock shim --abi must print its ABI", result.stderr)

    def test_a_macos_release_needs_no_landlock_shim(self):
        self._write_artifact(create_disclaim=True)

        result = self._run("macos_aarch64")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("Landlock shim", result.stdout)

    def test_rejects_a_release_without_the_helper(self):
        self._write_artifact(create_disclaim=True, iroh_helper="missing")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must carry exactly one fermix-iroh helper", result.stderr)
        self.assertIn("found 0: none", result.stderr)

    # The name macOS would show its owner is the file's, so a Mac's tree that
    # still places the helper as `fermix-iroh` is refused.
    def test_rejects_a_mac_release_whose_helper_has_its_release_name(self):
        self._write_artifact(create_disclaim=True, iroh_helper="release_name")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("priv/iroh_helper/bin/Fermix Network under", result.stderr)
        self.assertIn("found 0: none", result.stderr)

    def test_rejects_a_linux_release_without_the_helper(self):
        self.artifact = self.base / "fermix_linux_x86_64"
        self._write_artifact(create_disclaim=False, migrate="refused:not_macos", iroh_helper="missing")

        result = self._run("linux_x86_64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must carry exactly one fermix-iroh helper", result.stderr)

    def test_rejects_a_release_with_two_helpers(self):
        self._write_artifact(create_disclaim=True, iroh_helper="two")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must carry exactly one fermix-iroh helper", result.stderr)
        self.assertIn("found 2:", result.stderr)
        self.assertIn("fermix_core-0.8.0", result.stderr)

    def test_rejects_a_helper_that_is_not_executable(self):
        self._write_artifact(create_disclaim=True, iroh_helper="not_executable")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("fermix-iroh helper is not executable", result.stderr)

    def test_rejects_a_helper_whose_digest_is_not_the_pinned_one(self):
        self._write_artifact(create_disclaim=True, iroh_helper="other_bytes")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("is not the pinned macos_aarch64 build", result.stderr)
        self.assertIn(f"expected sha256 {self.helpers['iroh'].pinned_digest}", result.stderr)
        self.assertIn(f"found {self._sha256(self.helpers['iroh'].source)}", result.stderr)

    def test_rejects_a_linux_helper_whose_digest_is_not_the_pinned_one(self):
        self.artifact = self.base / "fermix_linux_x86_64"
        self._write_artifact(create_disclaim=False, migrate="refused:not_macos", iroh_helper="other_bytes")

        result = self._run("linux_x86_64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("is not the pinned linux_x86_64 build", result.stderr)

    # The pin names a digest per target; the one for another target is not this
    # tree's, so a stage that read the wrong entry fails here.
    def test_rejects_a_helper_pinned_for_another_target(self):
        self._write_artifact(create_disclaim=True)

        result = self._run("macos_x86_64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("is not the pinned macos_x86_64 build", result.stderr)

    def test_rejects_a_helper_whose_version_is_not_the_pinned_one(self):
        self._write_artifact(create_disclaim=True, iroh_helper="other_version")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f"--version must print exactly '{IROH_VERSION_LINE}'", result.stderr)
        self.assertIn("got 'fermix-iroh 0.1.0 (iroh 1.2.0)'", result.stderr)

    def test_rejects_a_helper_whose_version_command_fails(self):
        self._write_artifact(create_disclaim=True, iroh_helper="version_fails")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("fermix-iroh helper --version failed", result.stderr)

    def test_rejects_a_macos_helper_that_fails_strict_signature_verification(self):
        self._write_artifact(create_disclaim=True)

        result = self._run("macos_aarch64", codesign="unsigned")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("does not pass codesign --verify --strict", result.stderr)
        self.assertIn("code object is not signed at all", result.stderr)

    def test_rejects_a_macos_helper_signed_by_another_team(self):
        self.artifact = self.base / "fermix_macos_x86_64"
        self._write_artifact(create_disclaim=True)

        result = self._run("macos_x86_64", codesign="other_team")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f"must be signed by team {IROH_TEAM_ID}, found ZYXWV98765", result.stderr)

    # The stage asks the wrapper where it unpacked its payload; a wrapper that
    # cannot say is a refusal, not a search of whatever lies under the home.
    def test_rejects_a_wrapper_that_cannot_name_its_payload_directory(self):
        self._write_artifact(create_disclaim=True, maintenance="fails")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("maintenance directory did not name the unpacked payload", result.stderr)

    def test_rejects_a_payload_directory_that_does_not_exist(self):
        self._write_artifact(create_disclaim=True, maintenance="names_a_missing_directory")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f"the unpacked payload directory does not exist: {self.base / 'no-such-payload'}", result.stderr)

    # The run above still unpacked a helper under the isolated home, so a stage
    # that searched the home would pass; only the directory the wrapper names
    # counts.
    def test_rejects_a_payload_directory_the_wrapper_names_without_the_helper(self):
        self._write_artifact(create_disclaim=True, maintenance="names_an_empty_directory")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must carry exactly one fermix-iroh helper", result.stderr)
        self.assertIn(f"under {self.empty_payload}), found 0: none", result.stderr)

    # Burrito unpacks into $XDG_DATA_HOME/.burrito on Linux when it is set,
    # outside the isolated home; the stage follows the wrapper there.
    def test_finds_the_helper_where_the_wrapper_unpacked_it_outside_the_home(self):
        self.artifact = self.base / "fermix_linux_x86_64"
        data_home = self.base / "xdg-data"
        self._write_artifact(create_disclaim=False, migrate="refused:not_macos")

        result = self._run("linux_x86_64", extra_env={"XDG_DATA_HOME": str(data_home)})

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(
            f"fermix-iroh helper: {data_home}/.burrito/fermix_erts-15.2.7_{VERSION}/lib/fermix_core-{VERSION}/",
            result.stdout,
        )

    def test_rejects_a_missing_pin_before_running_the_artifact(self):
        marker = self.base / "ran"
        self._write_artifact(create_disclaim=True, marker=marker)
        self._write_codesign("team")

        result = subprocess.run(
            [str(SCRIPT), str(self.artifact), "macos_aarch64", VERSION, str(self.base / "absent.json")],
            text=True,
            capture_output=True,
            check=False,
        )

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("iroh helper pin not found", result.stderr)
        self.assertFalse(marker.exists())

    def test_rejects_a_pin_without_this_target_before_running_the_artifact(self):
        marker = self.base / "ran"
        self._write_artifact(create_disclaim=True, marker=marker)

        result = self._run("macos_aarch64", pin_entry=False)

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("has no sha256 for macos_aarch64", result.stderr)
        self.assertFalse(marker.exists())

    # A pin from before the notices names none, so it cannot say which bytes
    # the payload must carry beside the helper.
    def test_rejects_a_pin_without_the_notices_before_running_the_artifact(self):
        for changes, message in (
            ({"notices": None}, "has no sha256 for the notices"),
            ({"schema_version": 1}, "is not schema_version 2"),
        ):
            with self.subTest(changes=changes):
                marker = self.base / "ran"
                self._write_artifact(create_disclaim=True, marker=marker)

                result = self._run("macos_aarch64", pin_changes=changes)

                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)
                self.assertFalse(marker.exists())

    # ── the fermix-iroh third-party notices beside the helper ─────────────

    def test_checks_the_pinned_notices_beside_the_helper(self):
        for target in ("macos_aarch64", "linux_x86_64"):
            with self.subTest(target=target):
                self.artifact = self.base / f"fermix_{target}"
                linux = target.startswith("linux_")
                self._write_artifact(create_disclaim=not linux, migrate="refused:not_macos" if linux else "plan")

                result = self._run(target)

                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertRegex(
                    result.stdout, r"fermix-iroh notices: .+/fermix_core-0\.9\.0/priv/iroh_helper/THIRD-PARTY-NOTICES\.txt\n"
                )

    def test_rejects_a_release_without_the_notices(self):
        for target in ("macos_aarch64", "linux_x86_64"):
            with self.subTest(target=target):
                self.artifact = self.base / f"fermix_{target}"
                linux = target.startswith("linux_")
                self._write_artifact(
                    create_disclaim=not linux, migrate="refused:not_macos" if linux else "plan", iroh_notices="missing"
                )

                result = self._run(target)

                self.assertNotEqual(result.returncode, 0)
                self.assertIn("must carry the fermix-iroh third-party notices as a regular file", result.stderr)

    def test_rejects_notices_that_are_a_symbolic_link(self):
        self._write_artifact(create_disclaim=True, iroh_notices="symlink")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must carry the fermix-iroh third-party notices as a regular file", result.stderr)

    def test_rejects_notices_whose_digest_is_not_the_pinned_one(self):
        self._write_artifact(create_disclaim=True, iroh_notices="other_bytes")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("the fermix-iroh notices are not the pinned ones", result.stderr)
        self.assertIn(f"expected sha256 {self.helpers['iroh'].pinned_notices_digest}", result.stderr)
        self.assertIn(f"found {self._sha256(self.helpers['iroh'].notices_source)}", result.stderr)

    def test_rejects_notices_that_are_not_mode_0644(self):
        self._write_artifact(create_disclaim=True, iroh_notices="executable")

        result = self._run("macos_aarch64")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("the fermix-iroh notices must be mode 0644, found 0755", result.stderr)

    # ── the bundled fermix-sip phone helper stage ─────────────────────────
    # The same per-helper stage as fermix-iroh's, run after it, held to the
    # phone helper's own pin, path, version line and team.

    def test_checks_the_pinned_signed_sip_helper_and_its_notices_after_the_iroh_one(self):
        self._write_artifact(create_disclaim=True)

        result = self._run("macos_aarch64")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertRegex(
            result.stdout,
            r"fermix-sip helper: .+/fermix_core-0\.9\.0/priv/sip_helper/bin/fermix-sip \(fermix-sip 0\.4\.2\)\n"
            r"fermix-sip notices: .+/fermix_core-0\.9\.0/priv/sip_helper/THIRD-PARTY-NOTICES\.txt\n",
        )
        self.assertLess(result.stdout.index("fermix-iroh notices:"), result.stdout.index("fermix-sip helper:"))
        calls = self.codesign_log.read_text(encoding="utf-8").splitlines()
        self.assertEqual(
            [(call.split(" /", 1)[0], call.rsplit("/", 1)[1]) for call in calls],
            [
                ("--verify --strict", "Fermix Network"),
                ("-dv", "Fermix Network"),
                ("--verify --strict", "fermix-sip"),
                ("-dv", "fermix-sip"),
            ],
        )

    def test_linux_artifact_checks_the_sip_helper_without_codesign(self):
        self.artifact = self.base / "fermix_linux_x86_64"
        self._write_artifact(create_disclaim=False, migrate="refused:not_macos")

        result = self._run("linux_x86_64")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"({SIP_VERSION_LINE})", result.stdout)
        self.assertIn("fermix-sip notices: ", result.stdout)
        self.assertFalse(self.codesign_log.exists())

    def test_rejects_a_sip_helper_that_is_not_the_pinned_runnable_build(self):
        for behaviour, messages in (
            ("missing", ["must carry exactly one fermix-sip helper (lib/fermix_core-*/priv/sip_helper/bin/fermix-sip", "found 0: none"]),
            ("two", ["must carry exactly one fermix-sip helper", "found 2:", "fermix_core-0.8.0"]),
            ("not_executable", ["the bundled fermix-sip helper is not executable"]),
            ("other_bytes", ["the bundled fermix-sip helper is not the pinned macos_aarch64 build", "(from "]),
            ("other_version", [f"fermix-sip helper --version must print exactly '{SIP_VERSION_LINE}'", "got 'fermix-sip 0.4.2 (sip 1.0.0)'"]),
            ("version_fails", ["the bundled fermix-sip helper --version failed"]),
        ):
            with self.subTest(behaviour=behaviour):
                self._write_artifact(create_disclaim=True, sip_helper=behaviour)

                result = self._run("macos_aarch64")

                self.assertNotEqual(result.returncode, 0)
                for message in messages:
                    self.assertIn(message, result.stderr)
                if behaviour == "other_bytes":
                    self.assertIn(f"expected sha256 {self.helpers['sip'].pinned_digest}", result.stderr)

    def test_rejects_a_macos_sip_helper_unsigned_or_signed_by_another_team(self):
        for behaviour, message in (
            ("unsigned", "the bundled fermix-sip helper does not pass codesign --verify --strict"),
            ("other_team", f"the bundled fermix-sip helper must be signed by team {SIP_TEAM_ID}, found ZYXWV98765"),
        ):
            with self.subTest(behaviour=behaviour):
                self._write_artifact(create_disclaim=True)

                result = self._run("macos_aarch64", codesign=behaviour, codesign_helper="sip")

                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)

    def test_rejects_sip_notices_that_are_not_the_pinned_regular_file(self):
        for notices, message in (
            ("missing", "must carry the fermix-sip third-party notices as a regular file beside the helper"),
            ("symlink", "must carry the fermix-sip third-party notices as a regular file beside the helper"),
            ("executable", "the fermix-sip notices must be mode 0644, found 0755"),
            ("other_bytes", "the fermix-sip notices are not the pinned ones"),
        ):
            with self.subTest(notices=notices):
                self._write_artifact(create_disclaim=True, sip_notices=notices)

                result = self._run("macos_aarch64")

                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)

    def test_rejects_a_sip_pin_it_cannot_use_before_running_the_artifact(self):
        for options, message in (
            ({"sip_pin_entry": False}, "has no sha256 for macos_aarch64"),
            ({"sip_pin_changes": {"notices": None}}, "has no sha256 for the notices"),
            ({"sip_pin_changes": {"schema_version": 1}}, "is not schema_version 2"),
            ({"sip_pin_changes": {"version": None}}, "must name version and macos_team_id"),
        ):
            with self.subTest(options=options, message=message):
                marker = self.base / "ran"
                marker.unlink(missing_ok=True)
                self._write_artifact(create_disclaim=True, marker=marker)

                result = self._run("macos_aarch64", **options)

                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)
                self.assertIn("the sip helper pin cannot be used", result.stderr)
                self.assertFalse(marker.exists())

    def test_rejects_a_missing_sip_pin_before_running_the_artifact(self):
        marker = self.base / "ran"
        self._write_artifact(create_disclaim=True, marker=marker)
        self._write_pin(self.helpers["iroh"], "macos_aarch64")

        result = subprocess.run(
            [
                str(SCRIPT),
                str(self.artifact),
                "macos_aarch64",
                VERSION,
                str(self.helpers["iroh"].pin),
                str(self.base / "absent-sip.json"),
            ],
            text=True,
            capture_output=True,
            check=False,
        )

        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f"sip helper pin not found: {self.base / 'absent-sip.json'}", result.stderr)
        self.assertFalse(marker.exists())

    # A helper's pin as its pin script writes it: one digest per target, the
    # target under test holding this tree's helper and every other target a
    # different build's.
    def _write_pin(self, helper, target, pin_entry=True, pin_changes=None):
        digests = {name: hashlib.sha256(f"another build for {name}".encode()).hexdigest() for name in TARGETS}
        if helper.pinned_digest is not None:
            digests[self._artifact_target()] = helper.pinned_digest
        if not pin_entry:
            del digests[target]
        pin = {
            "schema_version": 2,
            "repository": f"tezra-io/{helper.name}",
            "tag": helper.pin_fields["tag"],
            "version": helper.pin_fields["version"],
            "protocol_version": 1,
            **{key: value for key, value in helper.pin_fields.items() if key not in ("tag", "version")},
            "certificate_identity": (
                f"https://github.com/tezra-io/{helper.name}/.github/workflows/release.yml"
                f"@refs/tags/{helper.pin_fields['tag']}"
            ),
            "certificate_oidc_issuer": "https://token.actions.githubusercontent.com",
            "macos_team_id": helper.team_id,
            "notices": {"asset": f"{helper.name}-THIRD-PARTY-NOTICES.txt", "sha256": helper.pinned_notices_digest},
            "targets": {name: {"asset": f"{helper.name}-{name}", "sha256": digests[name]} for name in digests},
        }
        # A change to None drops the key, as a pin from before it would.
        for key, value in (pin_changes or {}).items():
            if value is None:
                del pin[key]
            else:
                pin[key] = value
        helper.pin.write_text(json.dumps(pin, indent=2) + "\n", encoding="utf-8")

    def _artifact_target(self):
        return self.artifact.name.removeprefix("fermix_")

    # A stand-in for the two codesign calls the stage makes on each helper it
    # found, and nothing else: any other argv exits 64, so a codesign call added
    # later cannot pass this gate unanswered. Each helper is signed by its pin's
    # team; `behaviour` applies to the helper `helper` names alone. Every call
    # is recorded.
    def _write_codesign(self, behaviour, helper="iroh"):
        cases = "".join(
            self._codesign_case(fixture, behaviour if key == helper else "team")
            for key, fixture in self.helpers.items()
        )
        self.codesign_bin.mkdir(exist_ok=True)
        script = self.codesign_bin / "codesign"
        script.write_text(
            "#!/bin/sh\n"
            f"printf '%s\\n' \"$*\" >> '{self.codesign_log}'\n"
            'case "$*" in\n'
            f"{cases}"
            "  *) printf 'stand-in codesign: unexpected path: %s\\n' \"$*\" >&2 ; exit 64 ;;\n"
            "esac\n"
            'if [ "$#" -eq 3 ] && [ "$1" = "--verify" ] && [ "$2" = "--strict" ]; then\n'
            '    [ "$unsigned" = no ] && exit 0\n'
            "    printf '%s: code object is not signed at all\\n' \"$3\" >&2\n"
            "    exit 1\n"
            "fi\n"
            'if [ "$#" -eq 2 ] && [ "$1" = "-dv" ]; then\n'
            "  printf 'Executable=%s\\nIdentifier=%s\\n' \"$2\" \"$identifier\" >&2\n"
            "  printf 'TeamIdentifier=%s\\n' \"$team\" >&2\n"
            "  exit 0\n"
            "fi\n"
            "printf 'stand-in codesign: unexpected invocation: codesign %s\\n' \"$*\" >&2\n"
            "exit 64\n",
            encoding="utf-8",
        )
        script.chmod(0o755)

    @staticmethod
    def _codesign_case(helper, behaviour):
        team = "ZYXWV98765" if behaviour == "other_team" else helper.team_id
        unsigned = "yes" if behaviour == "unsigned" else "no"
        return (
            f"  *' '*/fermix_core-*/priv/{helper.dir}/bin/'{helper.file("macos_aarch64")}') "
            f"identifier={helper.name} team={team} unsigned={unsigned} ;;\n"
        )

    @staticmethod
    def _sha256(path):
        return hashlib.sha256(path.read_bytes()).hexdigest()

    def _write_artifact(
        self,
        *,
        create_disclaim,
        disclaim_executable=True,
        disclaim_exit=0,
        version=VERSION,
        marker=None,
        migrate="plan",
        plugins_clear="forgets",
        computer_join="refuses_stopped",
        auth_logout="removes",
        browser_bridge="works",
        settings="refuses",
        upgrade="checks",
        always_on="stops",
        home="carries",
        status="reads_lock",
        run="refuses",
        iroh_helper="pinned",
        iroh_notices="pinned",
        sip_helper="pinned",
        sip_notices="pinned",
        maintenance="answers",
        landlock_shim="answers",
        closed_cwd="refuses",
        serial_helper="answers",
        unread="ends",
    ):
        setup = self._disclaim_setup(create_disclaim, disclaim_executable, disclaim_exit, version)
        setup += self._serial_helper_setup(create_disclaim, serial_helper, version)
        helper_setup = 'mkdir -p "$payload/lib"\n'
        helper_setup += self._helper_setup(self.helpers["iroh"], iroh_helper, iroh_notices, version)
        helper_setup += self._helper_setup(self.helpers["sip"], sip_helper, sip_notices, version)
        helper_setup += (
            f'mkdir -p "$payload/lib/fermix_core-{version}/ebin" "$payload/releases/{version}" "$payload/erts-16/bin"\n'
            f'touch "$payload/releases/{version}/coding.boot"\n'
            "printf '#!/bin/sh\\necho fermix-coding-ok\\n' > \"$payload/erts-16/bin/erlexec\"\n"
            'chmod +x "$payload/erts-16/bin/erlexec"\n'
        )
        helper_setup += self._landlock_shim_setup(landlock_shim, version)
        marker_line = "" if marker is None else f"touch '{marker}'\n"
        self.empty_payload.mkdir(exist_ok=True)
        self.artifact.write_text(
            "#!/bin/sh\n"
            "set -eu\n"
            f"{marker_line}"
            f"{self._closed_cwd_behaviour(closed_cwd)}"
            f"{self._BOOT_KEY}"
            f"{self._payload_line(version)}"
            'if [ "${1:-}" = "maintenance" ]; then\n'
            f"{self._maintenance_behaviour(maintenance)}"
            "fi\n"
            f"{setup}\n"
            f"{helper_setup}"
            'if [ "${1:-}" = "migrate-to-app" ]; then\n'
            f"{self._migrate_behaviour(migrate, version)}"
            "fi\n"
            'if [ "${1:-}" = "plugins" ]; then\n'
            f"{self._plugins_clear_behaviour(plugins_clear)}"
            "fi\n"
            'if [ "${1:-}" = "computer" ]; then\n'
            f"{self._computer_join_behaviour(computer_join)}"
            "fi\n"
            'if [ "${1:-}" = "auth" ]; then\n'
            f"{self._auth_logout_behaviour(auth_logout)}"
            "fi\n"
            'if [ "${1:-}" = "browser" ]; then\n'
            f"{self._browser_behaviour(browser_bridge)}"
            "fi\n"
            'if [ "${1:-}" = "browser-bridge" ]; then\n'
            f"{self._pump_behaviour(browser_bridge)}"
            "fi\n"
            'if [ "${1:-}" = "settings" ]; then\n'
            f"{self._settings_behaviour(settings)}"
            "fi\n"
            'if [ "${1:-}" = "upgrade" ]; then\n'
            f"{self._upgrade_behaviour(upgrade)}"
            "fi\n"
            'if [ "${1:-}" = "always-on" ]; then\n'
            f"{self._always_on_behaviour(always_on)}"
            "fi\n"
            'if [ "${1:-}" = "home" ]; then\n'
            f"{self._home_behaviour(home)}"
            "fi\n"
            'if [ "${1:-}" = "status" ]; then\n'
            f"{self._status_behaviour(status)}"
            "fi\n"
            'if [ "${1:-}" = "run" ]; then\n'
            f"{self._run_behaviour(run)}"
            "fi\n"
            f"{self._version_behaviour(unread, version)}",
            encoding="utf-8",
        )
        self.artifact.chmod(0o755)

    # The version line, and how the verb ends when nobody reads it. The BEAM
    # ignores SIGPIPE, so the print fails in it rather than ending it.
    @staticmethod
    def _version_behaviour(unread, version):
        end = {
            "ends": "exit 141",
            "crashes": "exit 1",
            "talks": "{ echo 'Writer crashed (:epipe)' >&2; exit 141; }",
        }[unread]
        return f"trap '' PIPE\nprintf 'fermix {version}\\n' 2>/dev/null || {end}\n"

    # Run from a directory this account cannot search: the wrapper's plugin
    # refuses in its one sentence before anything starts, or, without it, the
    # interactive-mode VM stops with a crash dump.
    @staticmethod
    def _closed_cwd_behaviour(closed_cwd):
        answer = {
            "refuses": (
                "  printf 'fermix: Fermix cannot start in %s, because the account running it cannot open that "
                "directory. Run the command from one it can open, such as /.\\n' \"$PWD\" >&2\n"
                "  exit 1\n"
            ),
            "crashes": (
                "  echo 'Kernel pid terminated (logger) ({badarg,[{persistent_term,get,[code_server]}]})' >&2\n"
                "  echo 'Crash dump is being written to: erl_crash.dump...' >&2\n"
                "  exit 1\n"
            ),
            "starts": "  exit 0\n",
        }[closed_cwd]
        return f"if [ ! -x . ]; then\n{answer}fi\n"

    # The real verb's shape: the one keychain delete, named by the throwaway
    # home's own profile, answered "not found" by the stand-in on PATH.
    # ── the browser-bridge stub ───────────────────────────────────────────
    # The install writes a manifest in BOTH the macOS and the Linux location,
    # because the stage picks the one its TARGET names while these tests run on
    # whatever host they run on. The wrapper names this artifact as its
    # launcher, which is the one path a real install has to get right.
    def _browser_behaviour(self, browser_bridge):
        if browser_bridge == "no_manifest":
            return (
                "  printf 'Installed the Fermix browser bridge for chrome.\\n'\n"
                "  exit 0\n"
            )
        return (
            '  if [ "$2" = "bridge" ] && [ "$3" = "install" ]; then\n'
            '    mac="$HOME/Library/Application Support/Google/Chrome/NativeMessagingHosts"\n'
            '    lin="$HOME/.config/google-chrome/NativeMessagingHosts"\n'
            '    mkdir -p "$mac" "$lin" "$FERMIX_HOME/bin"\n'
            '    for dir in "$mac" "$lin"; do\n'
            '      printf \'{"name":"ai.fermix.bridge","type":"stdio","path":"%s",'
            '"allowed_origins":["chrome-extension://%s/"]}\\n\''
            ' "$FERMIX_HOME/bin/fermix-browser-bridge-chrome" "$7" > "$dir/ai.fermix.bridge.json"\n'
            "    done\n"
            '    printf \'#!/bin/sh\\nexec \'"\'"\'%s\'"\'"\' browser-bridge --manifest'
            ' \'"\'"\'%s\'"\'"\' "$@"\\n\' "$0" "$mac/ai.fermix.bridge.json"'
            ' > "$FERMIX_HOME/bin/fermix-browser-bridge-chrome"\n'
            '    chmod +x "$FERMIX_HOME/bin/fermix-browser-bridge-chrome"\n'
            "    printf 'Installed the Fermix browser bridge for chrome.\\n'\n"
            "    exit 0\n"
            "  fi\n"
            '  if [ "$2" = "bridge" ] && [ "$3" = "status" ]; then\n'
            "    printf 'chrome: installed\\n'\n"
            '    printf \'  Launcher: %s (present)\\n\' "$FERMIX_HOME/bin/fermix-browser-bridge-chrome"\n'
            "    printf 'Daemon: not reachable. Start it with `fermix run`.\\n'\n"
            "    exit 0\n"
            "  fi\n"
            "  exit 64\n"
        )

    def _pump_behaviour(self, browser_bridge):
        noise = (
            "  printf 'boot warning nobody asked for\\n'\n"
            if browser_bridge == "noisy_stdout"
            else ""
        )
        admitted = (
            "  "
            if browser_bridge == "admits_any_origin"
            else '  if grep -Fq "$4" "$3"; then\n  '
        )
        tail = "" if browser_bridge == "admits_any_origin" else (
            "  else\n"
            '    printf \'fermix browser-bridge: %s is not listed in %s.\\n\' "$4" "$3" >&2\n'
            "    exit 1\n"
            "  fi\n"
        )
        return (
            f"{noise}"
            f"{admitted}"
            "  printf 'fermix browser-bridge: the Fermix daemon is not running"
            " — start it with `fermix run`\\n' >&2\n"
            "    exit 1\n"
            f"{tail}"
        )

    # The real verb's shape with no daemon: one JSON object on stdout, the
    # sentence on stderr, exit 3. The argv is pinned so a stage that stops
    # asking for `--json` cannot pass against this stub.
    def _settings_behaviour(self, settings):
        if settings == "unknown_verb":
            return (
                "  printf 'fermix: unknown command: settings\\n' >&2\n"
                "  exit 2\n"
            )
        argv = '  [ "$*" = "settings --json" ] || exit 64\n'
        noise = "  printf 'boot notice nobody asked for\\n'\n"
        json = "  printf '{\"error\":{\"code\":\"not_running\"}}\\n'\n"
        sentence = (
            "  printf 'fermix settings: the Fermix daemon is not running,"
            " and settings change only through it.\\n'"
        )
        if settings == "refuses":
            return argv + json + sentence + " >&2\n" + "  exit 3\n"
        if settings == "exit_one":
            return argv + json + sentence + " >&2\n" + "  exit 1\n"
        if settings == "noisy_stdout":
            return argv + noise + json + sentence + " >&2\n" + "  exit 3\n"
        if settings == "human_stdout":
            return argv + sentence + "\n" + "  exit 3\n"
        if settings == "silent":
            return argv + json + "  exit 3\n"
        raise ValueError(f"unknown settings behaviour: {settings}")

    # The real verb's shape: the manifest fetched over HTTPS and the version
    # named on stdout, or the transport's refusal on stderr and exit 1. The
    # argv is pinned so a stage that stops asking for `--check` cannot pass.
    def _upgrade_behaviour(self, upgrade):
        argv = '  [ "$*" = "upgrade --check" ] || exit 64\n'
        if upgrade == "checks":
            return argv + "  printf 'fermix upgrade: already on the latest version (0.0.1).\\n'\n  exit 0\n"
        if upgrade == "tls_fails":
            return (
                argv
                + "  printf 'fermix upgrade: check failed: {:tls_alert, {:bad_certificate, ~c\"TLS client\"}}\\n' >&2\n"
                + "  exit 1\n"
            )
        if upgrade == "silent":
            return argv + "  exit 0\n"
        raise ValueError(f"unknown upgrade behaviour: {upgrade}")

    # The real verb's shape in a release with no daemon: the engine_stopped
    # envelope alone on stdout and the sentence on stderr, exit 1 and nothing
    # written. The argv is pinned so a stage that stops asking for `--json`
    # cannot pass against it.
    def _always_on_behaviour(self, always_on):
        if always_on == "unknown_verb":
            return "  printf 'fermix: unknown command: always-on\\n' >&2\n  exit 2\n"
        argv = '  [ "$*" = "always-on own-server --json" ] || exit 64\n'
        envelope, said = self._always_on_refusal(
            "engine_stopped",
            "Fermix is not running from this home, and this needs it. Start it, then try again.",
        )
        unreleased, unreleased_said = self._always_on_refusal(
            "always_on_unavailable", "Always On is not in this release of Fermix yet."
        )
        shapes = {
            "stops": envelope + said + "  exit 1\n",
            "refuses_unreleased": unreleased + unreleased_said + "  exit 1\n",
            "acts": '  printf \'{"ok":true,"result":{}}\\n\'\n' + said + "  exit 0\n",
            "noisy_stdout": "  printf 'boot notice nobody asked for\\n'\n" + envelope + said + "  exit 1\n",
            "silent": envelope + "  exit 1\n",
            "writes_home": '  printf \'[fermix_core.engine]\\n\' > "$FERMIX_HOME/config.toml"\n'
            + envelope
            + said
            + "  exit 1\n",
        }
        if always_on not in shapes:
            raise ValueError(f"unknown always-on behaviour: {always_on}")
        return argv + shapes[always_on]

    # What every boot of the real release writes before any verb runs
    # (`config/runtime.exs`, `SecretKeyBase.read_or_create!/1`): the home the
    # environment names, created if it is missing, and its `secret_key_base`.
    _BOOT_KEY = (
        'if [ -n "${FERMIX_HOME:-}" ] && [ ! -e "$FERMIX_HOME/secret_key_base" ]; then\n'
        '  mkdir -p "$FERMIX_HOME"\n'
        "  printf 'invented-boot-key\\n' > \"$FERMIX_HOME/secret_key_base\"\n"
        "fi\n"
    )

    # One refusal's envelope on stdout and its sentence on stderr, as the
    # verb prints them.
    def _always_on_refusal(self, code, sentence):
        envelope = (
            '  printf \'{"error":{"code":"' + code + '","sentence":"'
            + sentence
            + '"},"ok":false,"schema_version":1}\\n\'\n'
        )
        return envelope, f"  printf 'fermix always-on: {sentence}\\n' >&2\n"

    # The real verb's shape beside a socket no daemon listens on: the lock is
    # read for real, a SQLite read refused while the stage's stand-in daemon
    # holds it, so a stand-in that holds nothing fails the stage. Not running
    # is exit 3, could not tell exit 1, as `StatusCommand` answers. The
    # broken shapes are the client before the lock (a refused socket is always
    # not running) and one whose lock read fails (always could not tell); the
    # first leaves the stand-in's PID beside the test, which checks it ends.
    def _status_behaviour(self, status):
        if status == "unknown_verb":
            return "  printf 'fermix: unknown command: status\\n' >&2\n  exit 2\n"
        not_running = "    printf 'fermix: not running\\n' >&2\n    exit 3\n"
        could_not_tell = (
            "    printf 'fermix status: Fermix could not tell whether it is running: its control socket "
            "turned the connection away while Fermix holds its lock, as a Fermix too busy to answer "
            "does\\n' >&2\n    exit 1\n"
        )
        start = (
            '  [ "$*" = "status" ] || exit 64\n'
            '  [ -S "$FERMIX_HOME/daemon.sock" ] || { printf \'no stale socket\\n\' >&2; exit 70; }\n'
        )
        if status == "ignores_lock":
            keep_pid = f"  cp \"$(dirname \"$FERMIX_HOME\")/lock-holder.pid\" '{self.base}/holder.pid' 2>/dev/null || :\n"
            return start + keep_pid + not_running
        if status == "lock_unreadable":
            return (
                start
                + "  printf 'fermix status: Fermix could not tell whether it is running: its lock "
                "%s could not be read (:nif_not_loaded)\\n' \"$FERMIX_HOME/daemon.sock.lock\" >&2\n"
                + "  exit 1\n"
            )
        if status != "reads_lock":
            raise ValueError(f"unknown status behaviour: {status}")
        probe = (
            '  lock="$(uv run --no-project python - "$FERMIX_HOME/daemon.sock.lock" <<\'PY\'\n'
            "import sqlite3, sys\n"
            "try:\n"
            "    lock = sqlite3.connect(sys.argv[1], timeout=0)\n"
            "    lock.execute('SELECT count(*) FROM sqlite_master').fetchall()\n"
            "    lock.close()\n"
            "    print('free')\n"
            "except sqlite3.OperationalError as error:\n"
            "    print('held' if 'locked' in str(error) else 'unreadable')\n"
            "PY\n"
            ')"\n'
        )
        return (
            start
            + probe
            + '  if [ "$lock" = held ]; then\n'
            + could_not_tell
            + "  fi\n"
            + '  if [ "$lock" = free ]; then\n'
            + not_running
            + "  fi\n"
            + "  printf 'fermix status: the lock could not be read\\n' >&2\n  exit 1\n"
        )

    # The real boot's shape on a home another engine holds: the lock is read
    # for real, and while the stage's stand-in holds it the boot stops with the
    # application's reason, as the release's VM prints it. The broken shapes:
    # one that exits 0, one that stops for another reason, one that writes the
    # home before it stops (an engine from before the lock moved), and one
    # that leaves a process behind, whose PID it keeps beside the test.
    def _run_behaviour(self, run):
        refused = (
            "  printf 'Kernel pid terminated (application_controller) ({application_start_failure,"
            "fermix_core,{{another_daemon_running,<<\"%s\">>},start}})\\n' \"$FERMIX_HOME/daemon.sock\"\n"
            "  exit 1\n"
        )
        start = '  [ "$*" = "run" ] || exit 64\n'
        if run == "exits_zero":
            return start + "  exit 0\n"
        if run == "other_reason":
            return (
                start
                + "  printf 'Kernel pid terminated (application_controller) ({application_start_failure,"
                "fermix_web,{eaddrinuse,start}})\\n'\n  exit 1\n"
            )
        if run == "writes_home":
            return start + "  printf 'invented' > \"$FERMIX_HOME/fermix.db\"\n" + refused
        if run == "lingers":
            return start + f"  sleep 30 &\n  printf '%s' \"$!\" > '{self.base}/lingering.pid'\n" + refused
        if run != "refuses":
            raise ValueError(f"unknown run behaviour: {run}")
        probe = (
            '  lock="$(uv run --no-project python - "$FERMIX_HOME/daemon.sock.lock" <<\'PY\'\n'
            "import sqlite3, sys\n"
            "try:\n"
            "    lock = sqlite3.connect(sys.argv[1], timeout=0)\n"
            "    lock.execute('SELECT count(*) FROM sqlite_master').fetchall()\n"
            "    lock.close()\n"
            "    print('free')\n"
            "except sqlite3.OperationalError as error:\n"
            "    print('held' if 'locked' in str(error) else 'unreadable')\n"
            "PY\n"
            ')"\n'
        )
        not_held = "  printf 'fake run: the lock was %s, not held\\n' \"$lock\" >&2\n  exit 70\n"
        return start + probe + '  if [ "$lock" = held ]; then\n' + refused + "  fi\n" + not_held

    # The real verbs' shapes in the throwaway world: export seals the home the
    # environment names, import makes the next primary with the home's own path
    # moved, and mark-moved writes the marker once and refuses the second time.
    def _home_behaviour(self, home):
        if home == "unknown_verb":
            return "  printf 'fermix: unknown command: home\\n' >&2\n  exit 2\n"
        export = (
            '  if [ "$2" = "export" ]; then\n'
            '    [ "$4" = "--passphrase-file" ] || exit 64\n'
            '    epoch="$(cat "$FERMIX_HOME/mobile/primary_epoch")"\n'
            '    printf \'sealed\\n\' > "$3"\n'
            "    printf 'Exported %s to %s\\n  primary epoch: %s\\n' \"$FERMIX_HOME\" \"$3\" \"$epoch\"\n"
            "    exit 0\n"
            "  fi\n"
        )
        moved_path = "" if home == "not_moved" else (
            '    printf \'{"ok":true}\\n\' > "$FERMIX_HOME/moved.json"\n'
        )
        restored = (
            '  if [ "$2" = "import" ]; then\n'
            '    [ "$4" = "--into" ] && [ "$6" = "--passphrase-file" ] || exit 64\n'
            '    mkdir -p "$5/mobile"\n'
            "    printf '6\\n' > \"$5/mobile/primary_epoch\"\n"
            "    printf '[fermix_channels.signal]\\ncli_path = \"%s/bin/signal-cli\"\\n' \"$5\""
            ' > "$5/config.toml"\n'
            "    printf 'Restored 2 files into %s at primary epoch 6.\\n' \"$5\"\n"
            "    exit 0\n"
            "  fi\n"
        )
        marked = (
            '  [ "$*" = "home mark-moved --to verify-host --json" ] || exit 64\n'
            '  if [ -e "$FERMIX_HOME/moved.json" ]; then\n'
            '    printf \'{"error":{"code":"already_moved","sentence":"moved"},"ok":false}\\n\'\n'
            "    exit 1\n"
            "  fi\n"
            f"{moved_path}"
            '  printf \'{"ok":true,"result":{"epoch":5}}\\n\'\n'
            "  exit 0\n"
        )
        refusal = (
            '    printf \'{"error":{"code":"always_on_unavailable","sentence":"Always On is not in '
            'this release of Fermix yet."},"ok":false,"schema_version":1}\\n\'\n'
        )
        # A home that never started has no epoch yet.
        answers = (
            '    epoch="$(cat "$FERMIX_HOME/mobile/primary_epoch" 2>/dev/null || printf null)"\n'
            '    printf \'{"ok":true,"result":{"epoch":%s,"role":"primary","update_ceiling":null}}\\n\' "$epoch"\n'
            "    exit 0\n"
        )
        # What a release whose logger handler stayed on stdout prints.
        logs_on_stdout = (
            "    printf '01:53:12.322 [warning] home status: the home'\"'\"'s computers could not"
            " be listed: :not_running\\n'\n"
            + answers
        )
        no_ceiling = (
            '    epoch="$(cat "$FERMIX_HOME/mobile/primary_epoch")"\n'
            '    printf \'{"ok":true,"result":{"epoch":%s,"role":"primary"}}\\n\' "$epoch"\n'
            "    exit 0\n"
        )
        other = (
            '    printf \'{"error":{"code":"home_status_unavailable","sentence":"Fermix could not '
            'read this home\'"\'"\'s status."},"ok":false,"schema_version":1}\\n\'\n'
        )
        status_body = {
            "status_refuses_unreleased": refusal + "    exit 1\n",
            "status_other_refusal": other + "    exit 1\n",
            "status_without_ceiling": no_ceiling,
            "status_logs_on_stdout": logs_on_stdout,
        }.get(home, answers)
        status = (
            '  if [ "$2" = "status" ]; then\n'
            '    [ "$3" = "--json" ] || exit 64\n'
            + self._retired_table_behaviour(home)
            + status_body
            + "  fi\n"
        )
        if home == "marks_twice":
            marked = (
                '  : > "$FERMIX_HOME/moved.json"\n'
                '  printf \'{"ok":true,"result":{"epoch":5}}\\n\'\n'
                "  exit 0\n"
            )
        enroll = self._enroll_behaviour(home)
        if home in (
            "carries",
            "marks_twice",
            "not_moved",
            "status_refuses_unreleased",
            "status_other_refusal",
            "status_without_ceiling",
            "status_logs_on_stdout",
            "status_retired_refuses",
            "status_retired_twice",
            "status_retired_silent",
            "status_retired_on_stdout",
            "status_retired_rewrites",
            "enroll_accepts",
            "enroll_leaves_home",
            "enroll_writes_role",
            "enroll_consumes",
        ):
            return export + restored + status + enroll + marked
        raise ValueError(f"unknown home behaviour: {home}")

    # The retired Always On table's notice, as a release logs it.
    _RETIRED_ALWAYS_ON = "config.toml [fermix_core.always_on] is retired"

    # What the real release does with a settings file that still carries the
    # retired `[fermix_core.always_on]` table: it boots on it and names it once,
    # at warning, on stderr under `--json`, and leaves the file as it is. Each
    # other shape is one way a release could get that wrong.
    def _retired_table_behaviour(self, home):
        notice = (
            "printf '07:04:22.349 [warning] " + self._RETIRED_ALWAYS_ON + ": every build of "
            "Fermix serves Always On, so the table is ignored, and the next settings save writes "
            "the file without it.\\n'"
        )
        effect = {
            "status_retired_refuses": (
                '      printf \'{"error":{"code":"config_invalid","sentence":"config.toml has an '
                'unknown table."},"ok":false,"schema_version":1}\\n\'\n'
                "      exit 1\n"
            ),
            "status_retired_twice": f"      {notice} >&2\n      {notice} >&2\n",
            "status_retired_silent": "",
            "status_retired_on_stdout": f"      {notice}\n",
            "status_retired_rewrites": (
                '      printf \'[fermix_core]\\n\' > "$FERMIX_HOME/config.toml"\n'
                f"      {notice} >&2\n"
            ),
        }.get(home, f"      {notice} >&2\n")
        return (
            "    if grep -Fqx '[fermix_core.always_on]' \"$FERMIX_HOME/config.toml\" 2>/dev/null; then\n"
            + (effect or "      :\n")
            + "    fi\n"
        )

    # The real verb refuses a code file that holds no enrollment code: one
    # sentence on stderr, exit 1, and the home and the code file as it found
    # them. Each other shape is one way a release could get that wrong.
    @staticmethod
    def _enroll_behaviour(home):
        refusal = (
            "    printf 'fermix home enroll: That is not an enrollment code Fermix opened (json). "
            "Copy the code again.\\n' >&2\n"
            "    exit 1\n"
        )
        effect = {
            "enroll_accepts": (
                '    mkdir -p "$FERMIX_HOME/candidate"\n'
                '    rm -f "$4"\n'
                "    printf 'This home is now a candidate of studio-mac.\\n'\n"
                "    exit 0\n"
            ),
            "enroll_leaves_home": '    mkdir -p "$FERMIX_HOME/logs"\n' + refusal,
            "enroll_writes_role": (
                '    printf \'[fermix_core.engine]\\nrole = "candidate"\\n\' > "$FERMIX_HOME/config.toml"\n'
                + refusal
            ),
            "enroll_consumes": '    rm -f "$4"\n' + refusal,
        }.get(home, refusal)
        return (
            '  if [ "$2" = "enroll" ]; then\n'
            '    [ "$3" = "--code-file" ] && [ -f "$4" ] || exit 64\n'
            f"{effect}"
            "  fi\n"
        )

    # The release reads the dev plugin folder from machine.toml only (M97 §4).
    # Its boot also moves one an older home kept in config.toml, which this
    # stand-in does not do, so it finds the plugin only where the stage must
    # write the folder now.
    def _plugins_clear_behaviour(self, plugins_clear):
        forget = (
            '  [ "$*" = "plugins auth clear discord" ] || exit 64\n'
            '  if ! grep -Fq \'dev_local = \' "$FERMIX_HOME/machine.toml" 2>/dev/null; then\n'
            "    printf 'fermix plugins: no plugin named discord\\n' >&2\n"
            "    exit 1\n"
            "  fi\n"
            "  profile=\"$(sed -n 's/^profile = \"\\(.*\\)\"$/\\1/p'"
            ' "$FERMIX_HOME/config.toml")"\n'
            "  delete_status=0\n"
            '  security delete-generic-password -a fermix -s "fermix:$profile:FERMIX_PLUGIN_DISCORD"'
            " >/dev/null || delete_status=$?\n"
            '  [ "$delete_status" -eq 44 ] || exit 3\n'
        )
        forgotten = (
            "  printf 'deleted the stored api key for discord"
            " — revoke it with the provider too\\n'\n"
            "  exit 0\n"
        )
        if plugins_clear == "forgets":
            return forget + forgotten
        if plugins_clear == "strict_keychain":
            return self._unknown_keychain_argv_is_refused() + forget + forgotten
        if plugins_clear == "no_helper":
            return forgotten
        if plugins_clear == "needs_command_host":
            return (
                "  printf 'fermix: unexpected error — CommandRunner: command host supervisor"
                " FermixCore.CommandHost.Supervisor is not running.\\n' >&2\n"
                "  exit 1\n"
            )
        if plugins_clear == "refused":
            return (
                "  printf 'fermix plugins: {:keychain_delete_failed, FERMIX_PLUGIN_DISCORD}\\n' >&2\n"
                "  exit 1\n"
            )
        raise ValueError(f"unknown plugins clear behaviour: {plugins_clear}")

    # The real verb's shape: it takes no argument, and with no Fermix running
    # it refuses in its own sentence, before it reads the code or asks the
    # keychain anything, and writes nothing. The broken shapes each break one
    # of those.
    def _computer_join_behaviour(self, computer_join):
        argv = '  [ "$*" = "computer join" ] || exit 64\n'
        stopped = (
            "  printf 'fermix computer join: Fermix is not running here. Start it, then run"
            " this again.\\n' >&2\n"
            "  exit 1\n"
        )
        service = (
            "  profile=\"$(sed -n 's/^profile = \"\\(.*\\)\"$/\\1/p'"
            ' "$FERMIX_HOME/config.toml")"\n'
            '  service="fermix:$profile:device:desktop_key"\n'
        )
        find = (
            '  security find-generic-password -a fermix -s "$service" -g >/dev/null 2>&1'
            " || true\n"
        )
        join = (
            '  mkdir -p "$FERMIX_HOME/device"\n'
            "  (umask 077; printf '{\"v\": 1, \"phase\": \"dialing\"}\\n'"
            ' > "$FERMIX_HOME/device/join.json")\n'
        )
        if computer_join == "refuses_stopped":
            return argv + stopped
        # The verb as it was: it read the code, made the key and wrote the
        # join with no Fermix running, and said the next start carries it on.
        if computer_join == "joins_treeless":
            return (
                argv
                + '  IFS= read -r code || code=""\n'
                + service
                + find
                + join
                + "  printf 'This computer joins your Fermix on verify-server when Fermix"
                " starts here.\\n'\n"
                + "  exit 0\n"
            )
        if computer_join == "asks_keychain":
            return argv + service + find + stopped
        if computer_join == "leaves_join":
            return argv + join + stopped
        if computer_join == "no_code_first":
            return (
                argv
                + "  printf 'fermix computer join: No code was read. Paste the code from Add a"
                " computer when this asks for it, or pipe it in.\\n' >&2\n"
                + "  exit 1\n"
            )
        if computer_join == "needs_command_host":
            return (
                "  printf 'fermix: unexpected error — CommandRunner: command host supervisor"
                " FermixCore.CommandHost.Supervisor is not running.\\n' >&2\n"
                "  exit 1\n"
            )
        raise ValueError(f"unknown computer join behaviour: {computer_join}")

    # The real verb's shape: the seeded ChatGPT sign-in leaves auth.json with
    # its registration; the sentence says so, and no lockfile stays beside
    # auth.json. `keeps_registration` is what an older build did: it cleared
    # the tokens and kept the client, signed out.
    def _auth_logout_behaviour(self, auth_logout):
        argv = '  [ "$*" = "auth logout" ] || exit 64\n'
        removed = (
            "  printf '{\"version\": 2, \"providers\": {}}\\n'"
            ' > "$FERMIX_HOME/auth.json"\n'
        )
        signed_out = (
            "  printf '{\"version\": 2, \"providers\": {\"chatgpt\": "
            "{\"auth_mode\": \"oauth_siwc\", \"status\": \"signed_out\", "
            "\"client_id\": \"verify-client\", "
            "\"tokens\": {\"access_token\": null, \"refresh_token\": null}}}}\\n'"
            ' > "$FERMIX_HOME/auth.json"\n'
        )
        reported = (
            "  printf 'Logged out of ChatGPT. Removed its sign-in from %s.\\n'"
            ' "$FERMIX_HOME/auth.json"\n'
        )
        lock = '  : > "$FERMIX_HOME/auth.json.lock"\n'
        done = "  exit 0\n"
        if auth_logout == "removes":
            return argv + removed + reported + done
        if auth_logout == "silent":
            return argv + removed + done
        if auth_logout == "keeps_tokens":
            return argv + reported + done
        if auth_logout == "keeps_registration":
            return argv + signed_out + reported + done
        if auth_logout == "leaves_lock":
            return argv + removed + lock + reported + done
        raise ValueError(f"unknown auth logout behaviour: {auth_logout}")

    def _unknown_keychain_argv_is_refused(self):
        return (
            "  keychain_status=0\n"
            "  security find-generic-password -a fermix -s unexpected -w >/dev/null 2>&1"
            " || keychain_status=$?\n"
            '  [ "$keychain_status" -ne 0 ] || exit 7\n'
        )

    def _migrate_behaviour(self, migrate, version):
        if migrate.startswith("refused:"):
            return self._refusal(migrate.split(":", 1)[1])
        if migrate == "probe_failed":
            return (
                "  printf 'fermix migrate-to-app: could not inspect this account"
                " — brew --prefix: exit 1\\n' >&2\n"
                "  exit 1\n"
            )
        if migrate == "silent_success":
            return "  exit 0\n"
        if migrate == "plan_without_packaged_launcher":
            return self._plan(version, packaged_launcher=False)
        if migrate == "strict_brew":
            return self._unknown_brew_argv_is_refused() + self._plan(version)
        if migrate == "plan":
            return self._plan(version)
        raise ValueError(f"unknown migrate behaviour: {migrate}")

    def _refusal(self, code):
        return (
            f"  printf 'fermix migrate-to-app: refused ({code})\\n' >&2\n"
            "  printf '  inspected fact\\n' >&2\n"
            "  printf 'Remediation sentence.\\n' >&2\n"
            "  exit 1\n"
        )

    def _unknown_brew_argv_is_refused(self):
        return (
            "  brew_status=0\n"
            "  brew unexpected-subcommand >/dev/null 2>&1 || brew_status=$?\n"
            '  [ "$brew_status" -ne 0 ] || exit 7\n'
        )

    # The real plan's shape, including the `fermix` binaries the preflight
    # found on PATH: the unpacked release's own launcher first, because
    # `erlexec` prepends `$ROOTDIR/bin`, then the Homebrew one.
    def _plan(self, version, packaged_launcher=True):
        launcher = (
            f'"$HOME/Library/Application Support/.burrito/fermix_erts-15.2.7_{version}/bin/fermix, "'
            if packaged_launcher
            else '""'
        )
        return (
            "  brew --prefix >/dev/null\n"
            "  brew list --formula --versions fermix >/dev/null\n"
            "  brew services list >/dev/null\n"
            "  command -v fermix >/dev/null\n"
            "  printf 'fermix migrate-to-app would perform this transaction:\\n'\n"
            '  printf \'  Fermix home: %s\\n\' "$FERMIX_HOME"\n'
            "  printf '  launch agent: %s (none installed)\\n'"
            ' "$HOME/Library/LaunchAgents/io.tezra.fermix.plist"\n'
            "  printf '  daemon: not running\\n'\n"
            "  printf '  `fermix` on PATH: %s%s\\n'"
            f' {launcher} "$(command -v fermix)"\n'
            f"  printf '  Homebrew formula: fermix {version}\\n'\n"
            "  printf '  application: /Applications/Fermix.app (the cask installs it)\\n'\n"
            "  printf '\\nNothing has changed."
            " Re-run as `fermix migrate-to-app --yes` to perform it.\\n'\n"
            "  exit 2\n"
        )

    def _disclaim_setup(self, create_disclaim, executable, exit_code, version):
        if not create_disclaim:
            return ""

        # The unpacked release's layout, with the application directory
        # versioned as a release names it; the source tree's unversioned
        # apps/fermix_nif/priv is not what a release carries.
        mode = "chmod +x \"$cache/disclaim\"" if executable else "chmod -x \"$cache/disclaim\""
        return f'''cache="$HOME/Library/Application Support/.burrito/release/lib/fermix_nif-{version}/priv"
mkdir -p "$cache"
cat > "$cache/disclaim" <<'SHIM'
#!/bin/sh
[ "$1" = "--check" ] || exit 2
printf 'disclaim: ok\\n'
exit {exit_code}
SHIM
{mode}'''

    # The accessory serial helper beside the shim (macOS payloads only): it
    # answers bad arguments with its usage and exit 64, as `fermix_serial`
    # does, unless the test breaks it.
    def _serial_helper_setup(self, create_disclaim, behaviour, version):
        if not create_disclaim or behaviour == "missing":
            return ""

        answer = (
            "exit 0"
            if behaviour == "accepts_anything"
            else "printf 'fermix_serial: usage: fermix_serial list | fermix_serial open <path>\\n' >&2\nexit 64"
        )
        mode = "chmod -x" if behaviour == "not_executable" else "chmod +x"
        return f'''
cache="$HOME/Library/Application Support/.burrito/release/lib/fermix_nif-{version}/priv"
mkdir -p "$cache"
cat > "$cache/fermix_serial" <<'SERIAL'
#!/bin/sh
{answer}
SERIAL
{mode} "$cache/fermix_serial"'''

    # ── the Burrito wrapper's payload directory ───────────────────────────
    # Where the wrapper unpacks its payload, resolved as Burrito 1.5's
    # `getAppDataDir` resolves it: the macOS application-support directory, or
    # on Linux `$XDG_DATA_HOME` when it is set and `~/.local/share` when not.
    def _payload_line(self, version):
        base = (
            "${XDG_DATA_HOME:-$HOME/.local/share}/.burrito"
            if self._artifact_target().startswith("linux_")
            else "$HOME/Library/Application Support/.burrito"
        )
        return f'payload="{base}/fermix_erts-15.2.7_{version}"\n'

    # The wrapper's own verb, answered before anything is unpacked, as Burrito
    # answers it: the payload directory on stdout, exit 0. The argv is pinned so
    # a stage that asks for anything else cannot pass against this stub.
    def _maintenance_behaviour(self, maintenance):
        argv = '  [ "$*" = "maintenance directory" ] || exit 64\n'
        if maintenance == "answers":
            return argv + "  printf '%s\\n' \"$payload\"\n  exit 0\n"
        if maintenance == "fails":
            return argv + "  printf 'stand-in wrapper: cannot resolve the install directory\\n' >&2\n  exit 1\n"
        if maintenance == "names_an_empty_directory":
            return argv + f"  printf '%s\\n' '{self.empty_payload}'\n  exit 0\n"
        if maintenance == "names_a_missing_directory":
            return argv + f"  printf '%s\\n' '{self.base / 'no-such-payload'}'\n  exit 0\n"
        raise ValueError(f"unknown maintenance behaviour: {maintenance}")

    # ── the pinned helper stubs ───────────────────────────────────────────
    # Every run of the stub unpacks its payload where the wrapper names it, and
    # each helper and its notices into that payload from source files whose
    # bytes the helper's pin names (or, for `other_bytes`, does not). A release
    # without a helper still unpacks its payload.
    def _helper_setup(self, helper, behaviour, notices, version):
        version_line = helper.other_version_line if behaviour == "other_version" else helper.version_line
        answer = "exit 70" if behaviour == "version_fails" else f"printf '%s\\n' '{version_line}'"
        helper.source.parent.mkdir(exist_ok=True)
        helper.source.write_text(f'#!/bin/sh\n[ "$*" = "--version" ] || exit 64\n{answer}\n', encoding="utf-8")
        helper.pinned_digest = (
            hashlib.sha256(f"another {helper.name} build".encode()).hexdigest()
            if behaviour == "other_bytes"
            else self._sha256(helper.source)
        )
        helper.notices_source.write_text(f"MIT License\n\nnotices for {helper.name}\n", encoding="utf-8")
        helper.pinned_notices_digest = (
            hashlib.sha256(b"other notices").hexdigest() if notices == "other_bytes" else self._sha256(helper.notices_source)
        )
        if behaviour == "missing":
            return ""

        file = helper.name if behaviour == "release_name" else helper.file(self._artifact_target())
        app_versions = [version, "0.8.0"] if behaviour == "two" else [version]
        mode = "-x" if behaviour == "not_executable" else "+x"
        lines = []
        for app_version in app_versions:
            lines += [
                f'bin="$payload/lib/fermix_core-{app_version}/priv/{helper.dir}/bin"',
                'mkdir -p "$bin"',
                f"cp '{helper.source}' \"$bin/{file}\"",
                f'chmod {mode} "$bin/{file}"',
                *self._notices_lines(helper, notices),
            ]
        return "\n".join(lines) + "\n"

    @staticmethod
    def _notices_lines(helper, notices):
        target = '"$bin/../THIRD-PARTY-NOTICES.txt"'
        if notices == "missing":
            return []
        if notices == "symlink":
            return [f"ln -sf '{helper.notices_source}' {target}"]
        mode = "0755" if notices == "executable" else "0644"
        return [f"cp '{helper.notices_source}' {target}", f"chmod {mode} {target}"]

    # ── the Landlock shim stub (Linux targets) ────────────────────────────
    # Where the NIF build puts it in the unpacked payload. The stub answers
    # `--abi` the way the shim does; `dynamic` is an ELF header naming a
    # program interpreter, which the stage must refuse before running it. A
    # macOS tree carries no shim.
    def _landlock_shim_setup(self, behaviour, version):
        if not self._artifact_target().startswith("linux_") or behaviour == "missing":
            return ""

        answers = {
            "answers": "printf 'fermix_landlock: abi 6\\n'\nexit 0",
            "unavailable": "printf 'fermix_landlock: Landlock is unavailable on this kernel (Function not implemented)\\n' >&2\nexit 69",
            "wrong_answer": "printf 'Segmentation fault\\n' >&2\nexit 139",
            "silent_success": "exit 0",
        }
        source = self.base / "landlock-payload" / "fermix_landlock"
        source.parent.mkdir(exist_ok=True)
        if behaviour == "dynamic":
            source.write_bytes(self._elf_naming_an_interpreter())
        else:
            answer = answers.get(behaviour, answers["answers"])
            source.write_text(f'#!/bin/sh\n[ "$*" = "--abi" ] || exit 64\n{answer}\n', encoding="utf-8")

        app_versions = [version, "0.8.0"] if behaviour == "two" else [version]
        lines = []
        for app_version in app_versions:
            target = f'"$payload/lib/fermix_nif-{app_version}/priv/fermix_landlock"'
            lines.append(f'mkdir -p "$payload/lib/fermix_nif-{app_version}/priv"')
            if behaviour == "symlink":
                lines.append(f"ln -sf '{source}' {target}")
            else:
                lines.append(f"cp '{source}' {target}")
                lines.append(f"chmod {'-x' if behaviour == 'not_executable' else '+x'} {target}")
        return "\n".join(lines) + "\n"

    # A 64-bit little-endian ELF header and one program header of type
    # PT_INTERP (3): what a shim linked against a C library carries.
    @staticmethod
    def _elf_naming_an_interpreter():
        ident = b"\x7fELF" + bytes([2, 1, 1]) + bytes(9)
        header = ident + struct.pack("<HHIQQQIHHHHHH", 2, 62, 1, 0, 64, 0, 0, 64, 56, 1, 64, 0, 0)
        program_header = struct.pack("<IIQQQQQQ", 3, 4, 120, 0, 0, 28, 28, 1)
        return header + program_header + b"/lib/ld-linux-x86-64.so.2\0\0\0"


if __name__ == "__main__":
    unittest.main()
