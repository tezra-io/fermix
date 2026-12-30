#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Structural tests for native app-engine release automation."""

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
RELEASE_WORKFLOW = ROOT / ".github/workflows/release.yml"
CI_WORKFLOW = ROOT / ".github/workflows/ci.yml"
LINUX_PACKAGES_WORKFLOW = ROOT / ".github/workflows/linux-packages.yml"
NIF_MAKEFILE = ROOT / "apps/fermix_nif/Makefile"
FIRST_BOOT_TEST = ROOT / "packaging/cloud/test/first_boot_test.sh"
FULL_SHA = re.compile(r"^[0-9a-f]{40}$")
USES = re.compile(r"^\s*-?\s*uses:\s*([^\s#]+)", re.MULTILINE)


class ReleaseWorkflowTest(unittest.TestCase):
    def setUp(self):
        self.release = RELEASE_WORKFLOW.read_text(encoding="utf-8")
        self.ci = CI_WORKFLOW.read_text(encoding="utf-8")
        self.linux_packages = LINUX_PACKAGES_WORKFLOW.read_text(encoding="utf-8")

    def test_external_actions_are_pinned_in_release_and_ci(self):
        for path, contents in (
            (RELEASE_WORKFLOW, self.release),
            (CI_WORKFLOW, self.ci),
            (LINUX_PACKAGES_WORKFLOW, self.linux_packages),
        ):
            for reference in USES.findall(contents):
                if reference.startswith("./"):
                    continue
                with self.subTest(workflow=path.name, reference=reference):
                    self.assertIn("@", reference)
                    revision = reference.rsplit("@", 1)[1]
                    self.assertRegex(revision, FULL_SHA)

    def test_builds_both_app_engines_natively_and_hands_them_off(self):
        self.assertIn("{ os: macos-15, target: macos_aarch64 }", self.release)
        self.assertIn("{ os: macos-15-intel, target: macos_x86_64 }", self.release)
        self.assertIn("macos_aarch64", self.release)
        self.assertIn("macos_x86_64", self.release)
        self.assertIn("scripts/release/build_app_engine.sh", self.release)
        self.assertIn("actions/upload-artifact@", self.release)
        self.assertIn("actions/download-artifact@", self.release)
        self.assertIn("app_engine_out", self.release)

    def test_publication_keeps_engine_archives_outside_standalone_feed(self):
        self.assertIn("./scripts/release/build_releases_json.sh > burrito_out/releases.json", self.release)
        self.assertIn("burrito_out/releases.json", self.release)
        self.assertRegex(
            self.release,
            r"app_engine_out/fermix_app_engine_\*",
            "the release candidate must publish app-engine archives and their sidecars",
        )
        self.assertNotRegex(
            self.release,
            r"build_releases_json\.sh\s*>\s*app_engine_out",
            "app-engine archives must never enter the standalone releases.json feed",
        )

    def test_verifies_exact_tag_bound_identity_for_every_engine(self):
        self.assertIn("target: macos_aarch64", self.release)
        self.assertIn("target: macos_x86_64", self.release)
        self.assertIn("fermix_app_engine_${{ matrix.target }}.tar.gz", self.release)
        self.assertIn("--certificate-identity ", self.release)
        self.assertIn(
            ".github/workflows/release.yml@refs/tags/${{ github.ref_name }}",
            self.release,
        )
        self.assertNotIn("--certificate-identity-regexp", self.release)

    def test_runtime_smokes_bind_every_engine_to_the_workflow_source_commit(self):
        source_bindings = re.findall(
            r"^\s+SOURCE_COMMIT: \$\{\{ github\.sha \}\}$",
            self.release,
            re.MULTILINE,
        )
        self.assertEqual(len(source_bindings), 2)
        self.assertEqual(self.release.count('"$SOURCE_COMMIT"'), 2)

    def test_every_release_rehearses_its_rollback_before_staging(self):
        job = self.release.split("  rollback-rehearsal:\n", 1)[1].split("\n  stage-release:\n", 1)[0]
        self.assertIn("needs: [preflight, verify-candidate, rollback-rehearsal]", self.release)
        self.assertIn(
            "uv run scripts/release/rollback_target.py scripts/release/rollback_target.json", job
        )
        self.assertIn('gh release download "$TARGET"', job)
        self.assertIn("cosign verify-blob", job)
        self.assertIn("refs/tags/${{ steps.target.outputs.tag }}", job)
        self.assertIn("uv run scripts/release/verify_coding_rollback.py", job)
        self.assertIn("mix compile --warnings-as-errors", job)

    # A release no older release reads (the first floor-aware one, or one that
    # raises a memory.db floor) names no target, and the target script prints an
    # empty tag for it, so it rehearses nothing: its claim is held to the code by
    # a step that fails, never by a notice alone.
    def test_a_claim_that_no_older_release_reads_the_data_is_checked_by_a_step_that_can_fail(self):
        job = self.release.split("  rollback-rehearsal:\n", 1)[1].split("\n  stage-release:\n", 1)[0]
        steps = job.split("\n      - ")
        claim = [step for step in steps if "rollback_target_test.exs" in step]
        self.assertEqual(len(claim), 1, "one step checks the claim that no older release reads the data")
        self.assertIn("if: steps.target.outputs.tag == ''", claim[0])
        self.assertIn(
            "mix test --warnings-as-errors apps/fermix_core/test/fermix_core/release/rollback_target_test.exs",
            claim[0],
        )
        for step in steps:
            if "erlef/setup-beam@" in step or "mix compile --warnings-as-errors" in step:
                with self.subTest(step=step.splitlines()[0]):
                    self.assertNotIn("if:", step, "the claim check needs the build as much as the rehearsal")

    def test_every_step_that_needs_a_target_skips_when_there_is_none(self):
        job = self.release.split("  rollback-rehearsal:\n", 1)[1].split("\n  stage-release:\n", 1)[0]
        needs_target = ("download-artifact@", "cosign-installer@", "gh release download", "verify_coding_rollback.py")
        steps = [step for step in job.split("\n      - ") if any(use in step for use in needs_target)]
        self.assertEqual(len(steps), 4)
        for step in steps:
            with self.subTest(step=step.splitlines()[0]):
                self.assertIn("if: steps.target.outputs.tag != ''", step)

    def test_ci_runs_intel_and_release_script_tests_as_required_gates(self):
        self.assertIn("macos-15-intel", self.ci)
        self.assertIn('for t in scripts/release/test_*.py; do echo "== $t =="; uv run "$t" || exit 1; done', self.ci)
        self.assertRegex(self.ci, r"needs:\s*\[[^\]]*release-scripts[^\]]*\]")
        self.assertIn("${{ needs.release-scripts.result }}", self.ci)

    # first-boot.sh runs as root on every Always On server and writes the
    # update script each one runs, so its tests run on every pull request,
    # shellcheck and the container scenarios included, and the gate needs them.
    def test_ci_runs_the_always_on_first_boot_tests_as_a_required_gate(self):
        job = self._job("first-boot", self.ci)
        image = re.search(r"^image=(\S+)$", FIRST_BOOT_TEST.read_text(encoding="utf-8"), re.MULTILINE)
        self.assertIsNotNone(image, "first_boot_test.sh names no image")
        pull = f"        run: docker pull {image.group(1)}\n"
        run = "        run: sh packaging/cloud/test/first_boot_test.sh\n"
        self.assertIn("    runs-on: ubuntu-24.04\n", job)
        self.assertIn("sudo apt-get install -y shellcheck\n", job)
        self.assertIn(pull, job)
        self.assertIn(run, job)
        self.assertLess(job.index(pull), job.index(run))
        self.assertRegex(self.ci, r"needs:\s*\[[^\]]*\bfirst-boot\b[^\]]*\]")
        self.assertIn("FIRST_BOOT_RESULT: ${{ needs.first-boot.result }}\n", self.ci)
        self.assertIn('[ "$FIRST_BOOT_RESULT" = "success" ] || exit 1\n', self.ci)

    # The Apple Maps helper is built by the Makefile on CI's macOS legs and on
    # the app-engine release runners alike; the CI step's own copy of the flags
    # is what holds the line if the Makefile's are loosened.
    def test_ci_compiles_the_apple_maps_helper_with_the_makefile_flags(self):
        makefile = NIF_MAKEFILE.read_text(encoding="utf-8")
        flags = re.search(r"^MAPS_SWIFTFLAGS = (.+)$", makefile, re.MULTILINE)
        self.assertIsNotNone(flags, "the Makefile names no MAPS_SWIFTFLAGS")
        expected = flags.group(1).replace("$(MAPS_ARCH)", "$(uname -m)")
        self.assertIn("-warnings-as-errors", expected)
        self.assertIn("-apple-macos15.0", expected)
        compiles = [
            line.strip().replace('"', "").rstrip(" \\")
            for line in self.ci.splitlines()
            if line.strip().startswith("swiftc -") and "--version" not in line
        ]
        self.assertEqual(compiles, [f"swiftc {expected}"])
        self.assertIn("if: runner.os == 'macOS'", self.ci)
        self.assertIn('"$helper" --check', self.ci)

    def test_refuses_to_replace_an_already_published_release(self):
        self.assertGreaterEqual(
            self.release.count("Refuse published release replacement"),
            2,
        )
        self.assertEqual(
            self.release.count("scripts/release/refuse_published_release.sh"),
            2,
        )
        self.assertNotIn("github.run_attempt", self.release)

    def test_refuses_a_tag_whose_commit_is_not_on_main_before_building(self):
        preflight = self._job("preflight")

        # Ancestry needs main's history; a depth-one checkout cannot decide it.
        self.assertRegex(
            preflight,
            r"uses: actions/checkout@[0-9a-f]{40} # v\S+\n\s+with:\n(?:\s+#[^\n]*\n)*\s+fetch-depth: 0\n",
        )
        self.assertIn("COMMIT: ${{ github.sha }}", preflight)
        self.assertIn('scripts/release/refuse_unmerged_tag.sh "$COMMIT"', preflight)
        for job in ("standalone", "linux-packages", "app-engine"):
            with self.subTest(job=job):
                self.assertIn("needs: preflight\n", self._job(job))

    # The build jobs compare each helper's and its notices' digests with its pin
    # and nothing more, so preflight, which every build needs, is where their
    # signatures are checked: fermix-iroh's and the fermix-sip phone helper's.
    def test_preflight_verifies_each_pinned_helper_against_its_signatures(self):
        preflight = self._job("preflight")
        installer = re.search(r"uses: sigstore/cosign-installer@[0-9a-f]{40} # v\S+\n", self._job("sign-candidate"))
        self.assertIsNotNone(installer, "sign-candidate installs no pinned cosign")
        self.assertIn(installer.group(0), preflight)
        self.assertIn("- uses: astral-sh/setup-uv@d4b2f3b6ecc6e67c4457f6d3e41ec42d3d0fcb86 # v5.4.2\n", preflight)
        for script in ("pin_iroh_helper.py", "pin_sip_helper.py"):
            with self.subTest(script=script):
                check = f"        run: uv run scripts/release/{script} --check\n"
                self.assertEqual(preflight.count(check), 1)
                self.assertLess(preflight.index(installer.group(0)), preflight.index(check))
                self.assertLess(preflight.index("astral-sh/setup-uv@"), preflight.index(check))
        self.assertNotIn("continue-on-error", preflight)

    # A tag ships its settings generation only once the release pull request
    # recorded that generation's registry copy as released, so the number can
    # never take another registry; checked before anything is built.
    def test_preflight_refuses_a_settings_generation_not_recorded_as_released(self):
        preflight = self._job("preflight")
        check = "        run: uv run scripts/release/settings_released.py --check\n"
        self.assertEqual(preflight.count(check), 1)
        self.assertLess(preflight.index("astral-sh/setup-uv@"), preflight.index(check))
        for job in ("standalone", "linux-packages", "app-engine"):
            with self.subTest(job=job):
                self.assertIn("needs: preflight\n", self._job(job))

    def test_only_publishing_waits_on_the_release_environment(self):
        environments = re.findall(
            r"^  ([a-z][a-z0-9-]*):\n(?:    [^\n]*\n|\s*\n)*?    environment: (\S+)\n",
            self.release,
            re.MULTILINE,
        )
        # One approval per release: only promote waits on `release`; the tap job
        # runs after it in `homebrew`, which holds the tap credential.
        self.assertEqual(environments, [("promote", "release"), ("homebrew", "homebrew")])
        self.assertEqual(self.release.count("secrets.HOMEBREW_TAP_TOKEN"), 1)
        self.assertIn("secrets.HOMEBREW_TAP_TOKEN", self._job("homebrew"))

    def test_verifies_the_exact_push_authorized_draft_release(self):
        self.assertIn("release_id: ${{ steps.release.outputs.id }}", self.release)
        self.assertIn(
            "RELEASE_ID: ${{ needs.stage-release.outputs.release_id }}",
            self.release,
        )
        self.assertRegex(
            self.release,
            re.compile(
                r"verify-published:.*?permissions:\n\s+contents: write",
                re.DOTALL,
            ),
        )
        self.assertIn("/releases/$RELEASE_ID", self.release)
        self.assertNotIn('gh release download "$TAG_NAME"', self.release)

    def test_candidate_and_staged_jobs_share_standalone_verification(self):
        self.assertGreaterEqual(
            self.release.count("scripts/release/verify_standalone.sh"),
            2,
        )

    def test_signed_candidate_can_be_replaced_by_a_same_run_job_retry(self):
        self.assertIn(
            "name: signed-release-candidate\n          overwrite: true",
            self.release,
        )

    def test_builds_both_linux_packages_from_the_tag_the_engines_come_from(self):
        self.assertRegex(
            self.release,
            r"\n  linux-packages:\n    name: Build Linux packages \(\$\{\{ matrix.target \}\}\)\n    needs: preflight\n",
        )
        self.assertIn("scripts/release/build_linux_packages.sh", self.release)
        # One job per target: a second build in the same checkout refuses on
        # the first build's leftovers, which is what a shared job did.
        self.assertIn("target: [linux_x86_64, linux_aarch64]", self.release)
        self.assertNotIn("for target in linux_x86_64 linux_aarch64; do", self.release)
        self.assertIn("FERMIX_BUILD_ID: release-${{ github.run_id }}", self.release)
        self.assertIn("name: linux-packages-${{ matrix.target }}\n", self.release)
        self.assertIn("pattern: linux-packages-*\n          path: linux_packages\n          merge-multiple: true", self.release)
        self.assertIn("packaging/linux/out/packages/*.deb", self.release)
        self.assertIn("packaging/linux/out/packages/*.rpm", self.release)
        # patchelf is what points the packaged interpreters at the loader the
        # package materialises; without it the release step refuses.
        self.assertIn("patchelf", self.release)

    def test_every_package_is_signed_beside_the_binaries_of_the_same_tag(self):
        self.assertIn("needs: [standalone, linux-packages, app-engine]", self.release)
        self.assertIn("linux_packages/fermix_*.deb", self.release)
        self.assertIn("linux_packages/fermix-*.rpm", self.release)
        self.assertIn('[ "${#unsigned[@]}" -eq 11 ]', self.release)
        self.assertIn("linux_packages/fermix*", self.release)

    # The regular installer's --always-on runs the release's own copy of the
    # Always On server script, so every release signs it beside the binaries,
    # hashes it, verifies it and publishes it as fermix_always_on.sh.
    def test_every_release_signs_and_publishes_the_always_on_server_script(self):
        sign = self._job("sign-candidate")
        copy = "cp packaging/cloud/first-boot.sh always_on/fermix_always_on.sh"
        self.assertIn(copy, sign)
        self.assertLess(sign.index(copy), sign.index("- name: Sign, hash, and verify candidate artifacts"))
        signing = sign.split("- name: Sign, hash, and verify candidate artifacts", 1)[1]
        self.assertIn("            always_on/fermix_always_on.sh\n          )", signing)
        self.assertIn(
            "Expected four standalone, four package and two app-engine artifacts and the Always On "
            "server script, found ${#unsigned[@]}",
            signing,
        )
        upload = sign.split("name: signed-release-candidate", 1)[1]
        self.assertIn("            always_on/fermix_always_on.sh*\n", upload)
        files = self._job("stage-release").split("files: |", 1)[1]
        self.assertIn("            always_on/fermix_always_on.sh*\n", files)
        self.assertNotIn("burrito_out/fermix_always_on", self.release)

    def test_both_verification_jobs_check_the_always_on_script_against_the_tagged_source(self):
        row = "{ name: always-on-script, os: ubuntu-24.04, kind: always_on }"
        self.assertEqual(self.release.count(row), 2)
        for job, artifact, variable in (
            ("verify-candidate", "always_on/fermix_always_on.sh", "CANDIDATE_ARTIFACT"),
            ("verify-published", "fermix_always_on.sh", "STAGED_ARTIFACT"),
        ):
            with self.subTest(job=job):
                body = self._job(job)
                self.assertIn(row, body)
                self.assertIn(f'always_on) artifact="{artifact}" ;;', body)
                self.assertIn(
                    "      - name: Compare the Always On server script with the tag's first boot\n"
                    "        if: matrix.kind == 'always_on'\n"
                    f'        run: cmp "${variable}" packaging/cloud/first-boot.sh\n',
                    body,
                )

    # An Always On server installs an update only once the cosign its package
    # ships verifies the release's signature, and that cosign is not the one
    # that signed it, so both verification jobs run the server's own check
    # on each deb (verify_update_signature.sh), after the runner's cosign
    # has checked the same signature.
    def test_each_deb_is_checked_as_an_always_on_server_s_update_checks_it(self):
        for job, variable in (("verify-candidate", "CANDIDATE_ARTIFACT"), ("verify-published", "STAGED_ARTIFACT")):
            with self.subTest(job=job):
                body = self._job(job)
                step = (
                    "      - name: Check the deb's signature as an Always On server's update does\n"
                    "        if: matrix.kind == 'deb'\n"
                    "        env:\n"
                    "          TAG_NAME: ${{ github.ref_name }}\n"
                    '        run: scripts/release/verify_update_signature.sh "$' + variable + '" "${TAG_NAME#v}"\n'
                )
                self.assertIn(step, body)
                self.assertLess(body.index("cosign verify-blob"), body.index(step))

    def test_the_release_feed_is_generated_where_both_halves_are_present(self):
        self.assertIn("PACKAGES_DIR: linux_packages", self.release)
        self.assertRegex(
            self.release,
            re.compile(
                r"sign-candidate:.*?PACKAGES_DIR: linux_packages.*?verify-candidate:",
                re.DOTALL,
            ),
            "releases.json must be built in the job that holds the packages",
        )

    def test_both_verification_jobs_install_every_package_on_a_real_host(self):
        for row in (
            "{ name: deb-linux-x64, os: ubuntu-24.04, kind: deb, target: linux_x86_64, package_arch: amd64, mode: native }",
            "{ name: deb-linux-arm64, os: ubuntu-24.04-arm, kind: deb, target: linux_aarch64, package_arch: arm64, mode: native }",
            "{ name: rpm-linux-x64, os: ubuntu-24.04, kind: rpm, target: linux_x86_64, package_arch: x86_64, mode: native }",
            "{ name: rpm-linux-arm64, os: ubuntu-24.04-arm, kind: rpm, target: linux_aarch64, package_arch: aarch64, mode: native }",
        ):
            with self.subTest(row=row):
                self.assertEqual(self.release.count(row), 2)

        self.assertEqual(self.release.count("scripts/release/verify_linux_package.sh"), 2)

    def test_the_staged_release_carries_the_packages(self):
        self.assertRegex(
            self.release,
            re.compile(r"files: \|\n(?:\s+\S+\n)*\s+linux_packages/fermix\*", re.MULTILINE),
        )

    def test_a_branch_can_build_packages_without_signing_or_publishing(self):
        self.assertIn("workflow_dispatch:", self.linux_packages)
        self.assertIn("pull_request:", self.linux_packages)
        for path in (
            "packaging/linux/**",
            "scripts/release/build_linux_packages.sh",
            "scripts/release/linux_packages.py",
            "mix.exs",
        ):
            with self.subTest(path=path):
                self.assertIn(f"- {path}", self.linux_packages)

        self.assertIn("FERMIX_BUILD_ID: pr-${{ github.run_id }}", self.linux_packages)
        self.assertIn('\'["linux_x86_64","linux_aarch64"]\'', self.linux_packages)
        self.assertNotIn("if: github.event_name", self.linux_packages)
        self.assertIn("scripts/release/build_linux_packages.sh", self.linux_packages)
        self.assertNotIn("cosign", self.linux_packages)
        self.assertNotIn("softprops/action-gh-release", self.linux_packages)

    # The package build places the pinned helpers, so a pin bump, a change to
    # the steps that place them (each helper's and the one mechanism they
    # share) or to the verifier builds the packages, and the x86_64 deb is
    # installed and verified before any tag.
    def test_a_helper_pin_change_builds_and_verifies_the_packages(self):
        paths = re.search(r"\n  pull_request:\n    paths:\n((?:      - \S+\n)+)", self.linux_packages)
        self.assertIsNotNone(paths, "linux-packages.yml has no pull_request paths filter")
        for path in (
            "apps/fermix_core/priv/iroh_helper/PIN.json",
            "apps/fermix_core/lib/fermix_core/release/iroh_helper.ex",
            "apps/fermix_core/priv/sip_helper/PIN.json",
            "apps/fermix_core/lib/fermix_core/release/sip_helper.ex",
            "apps/fermix_core/lib/fermix_core/release/pinned_helper.ex",
            "scripts/release/verify_linux_package.sh",
        ):
            with self.subTest(path=path):
                self.assertIn(f"      - {path}\n", paths.group(1))

        step = re.search(
            r"\n      - name: Install and run the deb\n(.*?)(?=\n      - |\Z)", self.linux_packages, re.DOTALL
        )
        self.assertIsNotNone(step, "linux-packages.yml installs and verifies no deb")
        body = step.group(1)
        self.assertIn("        if: matrix.target == 'linux_x86_64'\n", body)
        self.assertIn("""awk -F '"' '/^      version:/ { print $2; exit }' mix.exs""", body)
        self.assertIn(
            "          scripts/release/verify_linux_package.sh \\\n"
            '            "packaging/linux/out/packages/fermix_${version}_amd64.deb" \\\n'
            "            deb \\\n"
            '            "$version"',
            body,
        )
        self.assertLess(
            self.linux_packages.index("- name: Build the package target"),
            self.linux_packages.index("- name: Install and run the deb"),
        )
        # One run of the verifier; its only other mention is the paths filter.
        self.assertEqual(body.count("scripts/release/verify_linux_package.sh"), 1)
        self.assertEqual(self.linux_packages.count("scripts/release/verify_linux_package.sh"), 2)

    def test_the_advertised_installer_is_run_against_the_published_release(self):
        job = re.search(r"\n  installer:\n(.*?)\n  homebrew:\n", self.release, re.DOTALL)
        self.assertIsNotNone(job, "release.yml has no installer job ahead of homebrew")
        body = job.group(1)

        # The installer downloads from the public release URLs, which a draft
        # does not have.
        self.assertIn("needs: promote\n", body)
        self.assertIn("if: ${{ !contains(github.ref_name, '-') }}", body)
        for row in (
            "{ name: deb-linux-x64, os: ubuntu-24.04, kind: deb }",
            "{ name: deb-linux-arm64, os: ubuntu-24.04-arm, kind: deb }",
            "{ name: rpm-linux-x64, os: ubuntu-24.04, kind: rpm }",
            "{ name: rpm-linux-arm64, os: ubuntu-24.04-arm, kind: rpm }",
        ):
            with self.subTest(row=row):
                self.assertIn(row, body)
        # fermix.ai lists the release only once the site pins it, so the
        # installer is handed the table built from the rail's own signed files,
        # each checked with cosign first, and the table is what it runs against.
        self.assertIn("name: signed-release-candidate\n", body)
        self.assertIn("sigstore/cosign-installer@", body)
        build = 'scripts/release/build_install_table.sh . "${TAG_NAME#v}" > "$RUNNER_TEMP/install-releases"'
        self.assertIn(build, body)
        self.assertIn("scripts/release/verify_installer.sh", body)
        self.assertLess(body.index(build), body.index("scripts/release/verify_installer.sh"))
        self.assertIn('"$RUNNER_TEMP/install-releases"\n', body.split("scripts/release/verify_installer.sh", 1)[1])
        # Nothing may wait on a job that can only run once the release is out.
        self.assertNotRegex(self.release, r"needs:[^\n]*\binstaller\b")

    def test_homebrew_formula_is_installed_and_reports_the_release_version(self):
        self.assertIn("runs-on: macos-15", self.release)
        # Homebrew 6 refuses a tap it was not told to trust, and the tap's cask
        # shares the formula's name, so the step trusts the formula and names it.
        self.assertIn("brew trust --formula tezra-io/tap/fermix", self.release)
        self.assertIn("brew info --formula --json=v2 tezra-io/tap/fermix", self.release)
        self.assertIn("brew install --formula tezra-io/tap/fermix", self.release)
        self.assertIn('fermix --version | grep -F "$version"', self.release)
        # The step runs its own `brew update` before each read. Homebrew's
        # auto-update, started by `brew tap` or `brew trust`, held the update
        # lock when the loop's next one ran ("Another `brew update` process is
        # already running", v0.18.0's release), so the job turns it off.
        self.assertIn('HOMEBREW_NO_AUTO_UPDATE: "1"', self._job("homebrew"))
        # The check loop needs only the tap's newest formula, so it pulls the
        # tap with git and never takes Homebrew's update lock again: the one
        # `brew update` is the one that brings `brew trust`.
        self.assertIn('tap_repo="$(brew --repository tezra-io/tap)"', self._job("homebrew"))
        self.assertIn('git -C "$tap_repo" pull --ff-only', self._job("homebrew"))
        self.assertEqual(self._job("homebrew").count("brew update >/dev/null"), 1)

    def _job(self, name, workflow=None):
        job = re.search(
            rf"^  {re.escape(name)}:\n(.*?)(?=^  [a-z][a-z0-9-]*:\n|\Z)",
            self.release if workflow is None else workflow,
            re.DOTALL | re.MULTILINE,
        )
        self.assertIsNotNone(job, f"the workflow has no {name} job")
        return job.group(1)


if __name__ == "__main__":
    unittest.main()
