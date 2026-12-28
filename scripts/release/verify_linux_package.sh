#!/usr/bin/env bash
# Install one built fermix package and prove the engine inside it runs.
#
# The deb rows install on the runner itself, where a systemd user manager and
# `loginctl enable-linger` are available, so the whole service transaction is
# exercised: bind a home whose path contains a space and a percent character,
# enable the unit, prove the daemon answers from that home, then disable it.
#
# The rpm rows install inside a Fedora container, where there is no user
# service manager at all. That is not a degraded deb row: it is the state a
# container has, and the engine must answer it with the structured
# `user_manager_unreachable` error rather than reporting an inactive service.

set -euo pipefail

fail() {
  printf 'error: %s\n' "$1" >&2
  exit 1
}

usage() {
  printf 'usage: %s <package> <deb|rpm> <version> [<iroh-helper-pin> [<sip-helper-pin>]]\n' "$0" >&2
  exit 2
}

[ "$#" -ge 3 ] && [ "$#" -le 5 ] || usage

package="$1"
kind="$2"
version="$3"
# The helpers the package must carry are the ones this checkout pins.
checkout_priv="$(cd "$(dirname "$0")/../.." && pwd -P)/apps/fermix_core/priv"
worker_check="$(cd "$(dirname "$0")" && pwd -P)/verify_coding_worker.sh"
iroh_pin="${4:-$checkout_priv/iroh_helper/PIN.json}"
sip_pin="${5:-$checkout_priv/sip_helper/PIN.json}"

[ -f "$package" ] || fail "package not found: $package"
[ -n "$version" ] || fail "expected version must not be empty"
package="$(cd "$(dirname "$package")" && pwd)/$(basename "$package")"

# The package file name is the version rule's own evidence: a Debian revision
# would show up here as a `-<n>` before the architecture.
case "$kind" in
  deb)
    expected_prefix="fermix_${version}_"
    case "$(basename "$package")" in
      "${expected_prefix}"*) ;;
      *) fail "deb name $(basename "$package") does not start with $expected_prefix" ;;
    esac
    ;;
  rpm)
    expected_prefix="fermix-${version}-1."
    case "$(basename "$package")" in
      "${expected_prefix}"*) ;;
      *) fail "rpm name $(basename "$package") does not start with $expected_prefix" ;;
    esac
    ;;
  *) fail "unsupported package kind: $kind" ;;
esac

# The architecture in the package's name names the helper build it must carry.
package_arch="$(basename "$package")"
package_arch="${package_arch#"$expected_prefix"}"
package_arch="${package_arch%".$kind"}"
case "$kind:$package_arch" in
  deb:amd64|rpm:x86_64) target=linux_x86_64 ;;
  deb:arm64|rpm:aarch64) target=linux_aarch64 ;;
  *) fail "cannot tell the target of $(basename "$package"): architecture '$package_arch' is not a $kind architecture fermix ships" ;;
esac

# One reader for the shared envelope: a string prints as itself and everything
# else as its JSON spelling, so `true` is `true` and a missing key is empty.
json_field() {
  uv run --no-project python -c '
import json, sys
cursor = json.loads(sys.argv[1])
for key in sys.argv[2].split("."):
    if not isinstance(cursor, dict) or key not in cursor:
        print("")
        raise SystemExit(0)
    cursor = cursor[key]
print(cursor if isinstance(cursor, str) else json.dumps(cursor))
' "$1" "$2"
}

# What the helper check expects of one pinned helper for this target, read
# from its pin before anything is installed, as the six lines the check takes:
# the helper's name, its priv directory, its digest, the exact `--version`
# line it prints, the digest of its notices, and the copyright file's line for
# the one component in it under the MPL 2.0. Its arguments are the helper's
# name, the short name its refusals call it by, its pin, its `--version` line
# with the pin fields it names in braces (`fermix-sip {version}`) and that
# copyright line.
pinned_helper_expected() {
  local name="$1" label="$2" pin="$3" version_line="$4" license_line="$5"
  local pin_json sha256 notices_sha256 field value named="" missing=""
  [ -f "$pin" ] || fail "$label helper pin not found: $pin"
  pin_json="$(cat "$pin")"
  [ "$(json_field "$pin_json" schema_version)" = 2 ] ||
    fail "the $label helper pin $pin is not schema_version 2"
  sha256="$(json_field "$pin_json" "targets.$target.sha256")"
  printf '%s\n' "$sha256" | grep -Eqx '[0-9a-f]{64}' ||
    fail "the $label helper pin $pin has no sha256 for $target"
  notices_sha256="$(json_field "$pin_json" notices.sha256)"
  printf '%s\n' "$notices_sha256" | grep -Eqx '[0-9a-f]{64}' ||
    fail "the $label helper pin $pin has no sha256 for the notices"
  for field in $(printf '%s\n' "$version_line" | grep -o '{[a-z_]*}' | tr -d '{}'); do
    named="${named:+$named and }$field"
    value="$(json_field "$pin_json" "$field")"
    [ -n "$value" ] || missing=yes
    version_line="${version_line//"{$field}"/$value}"
  done
  [ -z "$missing" ] || fail "the $label helper pin $pin must name $named"
  printf '%s\n' "$name" "${label}_helper" "$sha256" "$version_line" "$notices_sha256" "$license_line"
}

iroh_expected="$(pinned_helper_expected fermix-iroh iroh "$iroh_pin" 'fermix-iroh {version} (iroh {iroh_version})' \
  "One crate in the helper, attohttpc, is under the Mozilla Public License 2.0.")" ||
  fail "the iroh helper pin cannot be used (the reason is above)"
sip_expected="$(pinned_helper_expected fermix-sip sip "$sip_pin" 'fermix-sip {version}' \
  "One module in the helper, diago, is under the Mozilla Public License 2.0.")" ||
  fail "the sip helper pin cannot be used (the reason is above)"

# The helper check both families run on the installed package, once per pinned
# helper: on the runner for a deb, and inside the container for an rpm, where
# only coreutils can be relied on, so it is POSIX sh with sha256sum. Its one
# argument is the six lines `pinned_helper_expected` printed. The Burrito
# wrapper names the directory it unpacked its payload into, so the helper is
# looked for exactly where the `fermix --version` before it put it. The digest
# is checked before the helper runs, so no unpinned bytes are executed. The
# helper's third-party notices are checked twice, beside it in the payload and
# as the package's own document, and the copyright file must name the helper,
# its licence, that document and the one component in it under the MPL 2.0.
# scripts/release/test_verify_linux_package.py runs this check against fake
# payloads.
# shellcheck disable=SC2016
pinned_helper_check='
set -eu
fail() { printf "error: %s\n" "$1" >&2; exit 1; }
field() { printf "%s\n" "$1" | sed -n "$2p"; }
name="$(field "$1" 1)"
dir="$(field "$1" 2)"
expected_sha256="$(field "$1" 3)"
expected_version="$(field "$1" 4)"
expected_notices_sha256="$(field "$1" 5)"
license_line="$(field "$1" 6)"
doc=/usr/share/doc/fermix
doc_notices="$doc/$name-THIRD-PARTY-NOTICES.txt"
copyright="$doc/copyright"
check_notices() {
  [ -f "$1" ] && [ ! -L "$1" ] || fail "the $name third-party notices are not a regular file at $1"
  mode="$(stat -c %a "$1")" || fail "cannot read the mode of the $name notices at $1"
  [ "$mode" = 644 ] || fail "the $name notices at $1 must be mode 0644, found $mode"
  actual="$(sha256sum "$1" | cut -d " " -f 1)"
  [ "$actual" = "$expected_notices_sha256" ] ||
    fail "the $name notices at $1 are not the pinned ones: expected sha256 $expected_notices_sha256, found $actual"
}
payload="$(fermix maintenance directory)" ||
  fail "fermix maintenance directory did not name the unpacked payload"
[ -d "$payload" ] || fail "the unpacked payload directory does not exist: $payload"
count=0
helper=""
for candidate in "$payload"/lib/fermix_core-*/priv/"$dir"/bin/"$name"; do
  [ -e "$candidate" ] || continue
  count=$((count + 1))
  helper="$candidate"
done
[ "$count" -eq 1 ] ||
  fail "the unpacked payload must carry exactly one $name helper (lib/fermix_core-*/priv/$dir/bin/$name under $payload), found $count"
[ -f "$helper" ] && [ -x "$helper" ] ||
  fail "the bundled $name helper is not an executable file: $helper"
actual_sha256="$(sha256sum "$helper" | cut -d " " -f 1)"
[ "$actual_sha256" = "$expected_sha256" ] ||
  fail "the bundled $name helper is not the pinned build: expected sha256 $expected_sha256, found $actual_sha256"
actual_version="$("$helper" --version < /dev/null)" ||
  fail "the bundled $name helper --version failed: $helper"
[ "$actual_version" = "$expected_version" ] ||
  fail "the bundled $name helper --version must print exactly \"$expected_version\", got \"$actual_version\""
printf "%s helper: %s (%s)\n" "$name" "$helper" "$actual_version"
check_notices "${helper%/bin/"$name"}/THIRD-PARTY-NOTICES.txt"
check_notices "$doc_notices"
for line in "/usr/bin/fermix also contains the $name helper" \
  "Copyright (c) 2026 Tezra.io, MIT License." "/usr/share/doc/fermix/$name-THIRD-PARTY-NOTICES.txt" \
  "$license_line"; do
  grep -Fq -- "$line" "$copyright" || fail "$copyright does not name the $name helper and its notices: no line has \"$line\""
done
printf "%s notices: %s\n" "$name" "$doc_notices"
'

# The Landlock shim every command a turn runs goes through on Linux: without
# it, or with one that cannot run here, the installed engine refuses every
# command. Checked on the installed package as the helper is, POSIX sh with
# coreutils only: exactly one shim in the payload, an executable regular file,
# and `--abi` answering its contract, its ABI (exit 0) or why this kernel or
# container cannot hold commands (exit 69: no Landlock, or an ABI below the
# shim's floor). scripts/release/test_verify_linux_package.py
# runs this check against fake payloads.
# shellcheck disable=SC2016
landlock_shim_check='
set -eu
fail() { printf "error: %s\n" "$1" >&2; exit 1; }
payload="$(fermix maintenance directory)" ||
  fail "fermix maintenance directory did not name the unpacked payload"
[ -d "$payload" ] || fail "the unpacked payload directory does not exist: $payload"
count=0
shim=""
for candidate in "$payload"/lib/fermix_nif-*/priv/fermix_landlock; do
  [ -e "$candidate" ] || [ -L "$candidate" ] || continue
  count=$((count + 1))
  shim="$candidate"
done
[ "$count" -eq 1 ] ||
  fail "the unpacked payload must carry exactly one Landlock shim (lib/fermix_nif-*/priv/fermix_landlock under $payload), found $count"
[ ! -L "$shim" ] && [ -f "$shim" ] && [ -x "$shim" ] ||
  fail "the bundled Landlock shim is not an executable regular file: $shim"
status=0
answer="$("$shim" --abi < /dev/null 2>&1)" || status=$?
case "$status:$answer" in
  "0:fermix_landlock: abi "[0-9]*|"69:fermix_landlock: "*) ;;
  *) fail "the bundled Landlock shim --abi must print its ABI (exit 0) or why Landlock is unavailable (exit 69), got exit $status: $answer" ;;
esac
printf "Landlock shim: %s (%s)\n" "$shim" "$answer"
'

# The package asks its package manager for curl, whose program the script of
# Fermix's Claude Code plugin calls. The package itself is read, and before it is
# installed: a machine that has curl already hides one that asks for none. Its
# arguments are the kind and the package. The deb names the package, the rpm the
# file. scripts/release/test_verify_linux_package.py runs this check against
# stand-ins for dpkg-deb and rpm.
# shellcheck disable=SC2016
curl_dependency_check='
set -eu
fail() { printf "error: %s\n" "$1" >&2; exit 1; }
case "$1" in
  deb)
    needs="$(dpkg-deb -f "$2" Depends)" || fail "dpkg-deb could not say what the package needs: $2"
    printf "%s\n" "$needs" | tr "," "\n" | tr -d " " | grep -Fqx curl ||
      fail "the deb must depend on the package curl, and depends on: ${needs:-nothing}"
    ;;
  rpm)
    needs="$(rpm -qp --requires "$2")" || fail "rpm could not say what the package needs: $2"
    printf "%s\n" "$needs" | grep -Fqx /usr/bin/curl ||
      fail "the rpm must require /usr/bin/curl, and requires: $(printf "%s" "${needs:-nothing}" | tr "\n" " ")"
    ;;
  *) fail "unsupported package kind: $1" ;;
esac
printf "the %s asks for curl\n" "$1"
'

if [ "$kind" = rpm ]; then
  command -v docker >/dev/null 2>&1 || fail "docker is required to verify an rpm"

  # A plain container has no user service manager, so `service status` must be
  # the structured refusal. Its own words are the assertion. The helper check
  # and what it expects of each helper go in by environment; its report goes to
  # stderr so the last stdout line stays the status envelope.
  status_output="$(
    docker run --rm -v "$package":/pkg.rpm:ro \
      -e WORKER_CHECK="$(cat "$worker_check")" \
      -e PRODUCT_VERSION="$version" \
      -e PINNED_HELPER_CHECK="$pinned_helper_check" \
      -e IROH_EXPECTED="$iroh_expected" \
      -e SIP_EXPECTED="$sip_expected" \
      -e LANDLOCK_SHIM_CHECK="$landlock_shim_check" \
      -e CURL_DEPENDENCY_CHECK="$curl_dependency_check" \
      fedora:41 sh -c '
      set -eu
      sh -c "$CURL_DEPENDENCY_CHECK" curl-dependency-check rpm /pkg.rpm >&2
      dnf install -y /pkg.rpm >/dev/null 2>&1
      fermix --version
      sh -c "$PINNED_HELPER_CHECK" pinned-helper-check "$IROH_EXPECTED" >&2
      sh -c "$PINNED_HELPER_CHECK" pinned-helper-check "$SIP_EXPECTED" >&2
      sh -c "$LANDLOCK_SHIM_CHECK" landlock-shim-check >&2
      sh -c "$WORKER_CHECK" worker-check "$(fermix maintenance directory)" "$PRODUCT_VERSION" >&2
      # The rpm family gets its own refusal, on a host whose package database
      # really does own /usr/bin/fermix.
      fermix upgrade 2>&1 | grep -F "dnf upgrade fermix" >/dev/null ||
        { echo "the packaged upgrade refusal did not name dnf" >&2; exit 1; }
      # An HTTPS connection decodes the server certificate through the asn1
      # native library the build placed (see the deb path below).
      fermix upgrade --check >&2 ||
        { echo "fermix upgrade --check could not reach the release manifest over HTTPS" >&2; exit 1; }
      fermix service status --json || true
    '
  )" || fail "the rpm did not install and run inside fedora:41"

  printf '%s\n' "$status_output"

  case "$status_output" in
    *"$version"*) ;;
    *) fail "fermix --version inside the container did not contain $version" ;;
  esac

  envelope="$(printf '%s\n' "$status_output" | tail -n 1)"
  [ "$(json_field "$envelope" ok)" = "false" ] ||
    fail "service status in a container should refuse, and answered: $envelope"
  [ "$(json_field "$envelope" error.code)" = "user_manager_unreachable" ] ||
    fail "service status in a container must answer user_manager_unreachable: $envelope"

  exit 0
fi

: "${RUNNER_TEMP:?RUNNER_TEMP must name a writable directory}"

sh -c "$curl_dependency_check" curl-dependency-check deb "$package" ||
  fail "the deb does not ask for curl (the reason is above)"

sudo apt-get install -y "$package"

version_output="$(fermix --version)"
printf '%s\n' "$version_output"
case "$version_output" in
  *"$version"*) ;;
  *) fail "fermix --version does not contain $version" ;;
esac

# A working directory this account cannot open, entered and then closed
# (mode 000), as an owner's 0700 home is to the account an Always On server
# runs Fermix as: the wrapper refuses before the VM starts, in its one
# sentence (rel/burrito_plugin.zig), where an interactive-mode boot would
# stop with a crash dump. The runner's account is not root, which opens any
# directory.
closed_dir="$RUNNER_TEMP/fermix-closed-cwd"
mkdir -m 700 "$closed_dir"
closed_status=0
closed_output="$(cd "$closed_dir" && chmod 000 . && fermix --version 2>&1)" || closed_status=$?
chmod 700 "$closed_dir"
case "$closed_output" in
  *"Crash dump"* | *"Kernel pid terminated"*) closed_refused=0 ;;
  *"fermix: Fermix cannot start in "*"Run the command from one it can open, such as /."*) closed_refused=1 ;;
  *) closed_refused=0 ;;
esac
if [ "$closed_status" -ne 1 ] || [ "$closed_refused" -ne 1 ]; then
  printf '%s\n' "$closed_output" >&2
  fail "run from a directory this account cannot open, fermix must refuse in its one sentence and exit 1 (it exited $closed_status)"
fi
printf 'closed working directory: %s\n' "$closed_output"

# The run above unpacked the payload; each pinned helper must be in it, with
# its notices beside it and installed as the package's own document.
sh -c "$pinned_helper_check" pinned-helper-check "$iroh_expected" ||
  fail "the deb does not carry the pinned fermix-iroh helper and its notices for $target (the reason is above)"
sh -c "$pinned_helper_check" pinned-helper-check "$sip_expected" ||
  fail "the deb does not carry the pinned fermix-sip helper and its notices for $target (the reason is above)"
sh "$worker_check" "$(fermix maintenance directory)" "$version" ||
  fail "the Debian coding worker could not start and settle a probe"
sh -c "$landlock_shim_check" landlock-shim-check ||
  fail "the deb does not carry a Landlock shim that runs for $target (the reason is above)"

# The engine reads this file and reports it beside its own compiled identity;
# a mismatch is what `service status` calls an integrity failure.
[ -f /usr/share/fermix/engine.json ] || fail "the package installed no engine manifest"
uv run --no-project python -c '
import json, sys
manifest = json.load(open("/usr/share/fermix/engine.json"))
assert manifest["distribution_identity"] == "linux_package", manifest
assert manifest["product_version"] == sys.argv[1], manifest
' "$version"

# The trusted loader the package configuration step materialised. Without it
# nothing above would have run at all, so this only names the file.
ls -l /var/lib/fermix/runtimes/*/libc-musl.so

report() {
  printf '%s\n' "$1"
  journalctl --user -u fermix -n 50 --no-pager || true
  fail "$2"
}

status_before="$(fermix service status --json)"
printf '%s\n' "$status_before"
[ "$(json_field "$status_before" ok)" = "true" ] ||
  fail "service status refused before install: $status_before"
[ "$(json_field "$status_before" result.alignment)" = "not_running" ] ||
  fail "a service nobody enabled must report not_running: $status_before"

# A home whose path carries a space and a percent character: both are exactly
# what a systemd unit reads wrong when an assignment is not serialized, and
# both round-trip through the binding because it is JSON data.
home="$RUNNER_TEMP/fermix home 100%/state"
mkdir -p "$home"

sudo loginctl enable-linger "$USER"

install_output="$(fermix service install --json --home "$home")" ||
  report "$install_output" "service install refused"
printf '%s\n' "$install_output"
[ "$(json_field "$install_output" ok)" = "true" ] ||
  report "$install_output" "service install did not report success"

status_after="$(fermix service status --json)"
printf '%s\n' "$status_after"
[ "$(json_field "$status_after" result.active)" = "true" ] ||
  report "$status_after" "the unit is not active after install"
[ "$(json_field "$status_after" result.alignment)" = "aligned" ] ||
  report "$status_after" "the running engine is not the installed one"
[ "$(json_field "$status_after" result.unit.vendor)" = "true" ] ||
  report "$status_after" "the effective unit is not the package's own"
[ "$(json_field "$status_after" result.binding.home)" = "$home" ] ||
  report "$status_after" "the bound home is not the one that was asked for"

# A management client reaches the packaged daemon: a read-only `settings show`
# over the socket of the bound home, at a path with a space and a percent
# character. The client dials $FERMIX_HOME, not the service binding, so the home
# is named the way an owner with a non-default home names it.
settings_output="$(FERMIX_HOME="$home" fermix settings show secrets --json)" ||
  report "$settings_output" "fermix settings show refused against the packaged daemon"
printf '%s\n' "$settings_output"
[ "$(json_field "$settings_output" id)" = "secrets" ] ||
  report "$settings_output" "fermix settings show secrets did not answer with the secrets section"

uninstall_output="$(fermix service uninstall --json)" ||
  report "$uninstall_output" "service uninstall refused"
printf '%s\n' "$uninstall_output"
[ "$(json_field "$uninstall_output" ok)" = "true" ] ||
  report "$uninstall_output" "service uninstall did not report success"

# The packaged engine refuses to self-update before it looks at a path, and
# names the command for this family instead.
upgrade_output="$(fermix upgrade 2>&1)" && fail "fermix upgrade did not refuse a packaged install"
printf '%s\n' "$upgrade_output"
case "$upgrade_output" in
  *"apt upgrade fermix"*) ;;
  *) fail "the packaged upgrade refusal did not name the package manager: $upgrade_output" ;;
esac

# Every certificate Fermix checks is decoded through OTP's asn1 native
# library, which the package build puts where the release loads it
# (`FermixCore.Release.NativeLibraries`). A library built for the build
# machine there fails every HTTPS connection. The manifest check fetches from
# GitHub over HTTPS, checking the server's certificate, and changes nothing.
check_output="$(fermix upgrade --check 2>&1)" || {
  printf '%s\n' "$check_output" >&2
  fail "fermix upgrade --check could not reach the release manifest over HTTPS"
}
printf '%s\n' "$check_output"
case "$check_output" in
  *"fermix upgrade: "*) ;;
  *) fail "fermix upgrade --check did not report a version: $check_output" ;;
esac
