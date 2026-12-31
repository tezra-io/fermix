#!/usr/bin/env bash
# Verify one standalone release artifact and its packaged macOS spawn shim.

set -euo pipefail

fail() {
  printf 'error: %s\n' "$1" >&2
  exit 1
}

usage() {
  printf 'usage: %s <artifact> <target> <version> [<iroh-helper-pin> [<sip-helper-pin>]]\n' "$0" >&2
  exit 2
}

[ "$#" -ge 3 ] && [ "$#" -le 5 ] || usage

artifact="$1"
target="$2"
version="$3"
# The helpers the artifact must carry are the ones this checkout pins; a test
# passes pins that match its fake tree.
checkout_priv="$(cd "$(dirname "$0")/../.." && pwd -P)/apps/fermix_core/priv"
iroh_pin="${4:-$checkout_priv/iroh_helper/PIN.json}"
sip_pin="${5:-$checkout_priv/sip_helper/PIN.json}"

case "$target" in
  linux_x86_64|linux_aarch64|macos_aarch64|macos_x86_64) ;;
  *) fail "unsupported standalone target: $target" ;;
esac

[ -n "$version" ] || fail "expected version must not be empty"
[ ! -L "$artifact" ] && [ -f "$artifact" ] || fail "standalone artifact must be a regular file, not a symlink: $artifact"
# The staged-asset stage hands over the bare downloaded file name. Executed as
# is, a name with no slash is looked up on PATH rather than in the working
# directory, so the artifact is anchored to its directory before it is run.
artifact="$(cd "$(dirname "$artifact")" && pwd)/$(basename "$artifact")"

# One reader for a helper's pin: the digest pinned for this target, the exact
# `--version` line, the macOS Team ID and the notices' digest, one per line. A
# pin missing any of them is refused here, before the artifact runs. Its
# arguments are the pin, the target, the short name its refusals call the
# helper by, and the helper's `--version` line with the pin fields it names in
# braces (`fermix-sip {version}`).
helper_pin_fields() {
  uv run --no-project python -c '
import json, re, string, sys
path, target, label, version_line = sys.argv[1:5]
try:
    with open(path, encoding="utf-8") as stream:
        pin = json.load(stream)
except (OSError, ValueError) as error:
    sys.exit(f"cannot read the {label} helper pin {path}: {error}")
if not isinstance(pin, dict) or pin.get("schema_version") != 2:
    sys.exit(f"the {label} helper pin {path} is not schema_version 2")
def digest(entry):
    sha256 = entry.get("sha256") if isinstance(entry, dict) else None
    return sha256 if isinstance(sha256, str) and re.fullmatch(r"[0-9a-f]{64}", sha256) else None
targets = pin.get("targets")
sha256 = digest(targets.get(target) if isinstance(targets, dict) else None)
if sha256 is None:
    sys.exit(f"the {label} helper pin {path} has no sha256 for {target}")
notices_sha256 = digest(pin.get("notices"))
if notices_sha256 is None:
    sys.exit(f"the {label} helper pin {path} has no sha256 for the notices")
keys = [field for _, field, _, _ in string.Formatter().parse(version_line) if field] + ["macos_team_id"]
fields = {key: pin.get(key) for key in keys}
if not all(isinstance(value, str) and value for value in fields.values()):
    named = ", ".join(keys[:-1]) + " and " + keys[-1]
    sys.exit(f"the {label} helper pin {path} must name {named}")
print(sha256)
print(version_line.format(**fields))
print(fields["macos_team_id"])
print(notices_sha256)
' "$1" "$2" "$3" "$4"
}

sha256_of() {
  uv run --no-project python -c '
import hashlib, sys
with open(sys.argv[1], "rb") as stream:
    print(hashlib.sha256(stream.read()).hexdigest())
' "$1"
}

mode_of() {
  uv run --no-project python -c '
import os, stat, sys
print(f"{stat.S_IMODE(os.stat(sys.argv[1]).st_mode):04o}")
' "$1"
}

[ -f "$iroh_pin" ] || fail "iroh helper pin not found: $iroh_pin"
iroh_fields="$(helper_pin_fields "$iroh_pin" "$target" iroh 'fermix-iroh {version} (iroh {iroh_version})')" ||
  fail "the iroh helper pin cannot be used (the reason is above)"
[ -f "$sip_pin" ] || fail "sip helper pin not found: $sip_pin"
sip_fields="$(helper_pin_fields "$sip_pin" "$target" sip 'fermix-sip {version}')" ||
  fail "the sip helper pin cannot be used (the reason is above)"

runtime_parent="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
[ -d "$runtime_parent" ] || fail "standalone verification temporary directory does not exist"
runtime_root="$(mktemp -d "$runtime_parent/fermix-standalone-verify.XXXXXX")"
home="$runtime_root/home"
fermix_home="$runtime_root/fermix-home"
mkdir -m 700 "$home" "$fermix_home"

cleanup() {
  rm -rf -- "$runtime_root"
}
trap cleanup EXIT

# Every boot of a release writes `secret_key_base` into its FERMIX_HOME before
# any verb runs (`config/runtime.exs`, `SecretKeyBase.read_or_create!/1`), so a
# verb that writes nothing leaves a home that does not exist, or one that
# holds that file and nothing else.
holds_only_boot_key() {
  [ ! -e "$1" ] && return 0
  [ -d "$1" ] && [ ! -L "$1" ] && [ "$(ls -A "$1")" = "secret_key_base" ]
}

chmod +x "$artifact"
if ! version_output="$(HOME="$home" FERMIX_HOME="$fermix_home" "$artifact" --version 2>&1)"; then
  printf '%s\n' "$version_output" >&2
  fail "standalone --version command failed"
fi
printf '%s\n' "$version_output"
case "$version_output" in
  *"$version"*) ;;
  *) fail "--version output does not contain $version" ;;
esac

# ── a working directory this account cannot open ────────────────────────────
# Burrito's launcher boots the VM in interactive mode (it passes "-mode
# embedded" as one argument), whose code path starts with the working
# directory, and a directory the account cannot search stops that VM with a
# crash dump before any Fermix code runs. The wrapper's plugin
# (rel/burrito_plugin.zig) refuses first, in one sentence. The directory is
# entered and then closed (mode 000), so no second account is needed; an
# account that is root opens it all the same, so this runs as an ordinary one.
closed_dir="$runtime_root/closed"
mkdir -m 700 "$closed_dir"
closed_status=0
closed_output="$(cd "$closed_dir" && chmod 000 . && HOME="$home" FERMIX_HOME="$fermix_home" "$artifact" --version 2>&1)" ||
  closed_status=$?
chmod 700 "$closed_dir"
case "$closed_output" in
  *"Crash dump"* | *"Kernel pid terminated"*) closed_refused=0 ;;
  *"fermix: Fermix cannot start in "*"Run the command from one it can open, such as /."*) closed_refused=1 ;;
  *) closed_refused=0 ;;
esac
if [ "$closed_status" -ne 1 ] || [ "$closed_refused" -ne 1 ]; then
  printf '%s\n' "$closed_output" >&2
  fail "run from a directory this account cannot open, the artifact must refuse in its one sentence and exit 1 (it exited $closed_status)"
fi
printf 'closed working directory: %s\n' "$closed_output"

# ── output nobody reads any more ────────────────────────────────────────────
# `fermix devices | head -1` closes the pipe while the verb still prints. The
# process that writes to stdout ends then, and a verb that went on printing
# through the release's application master was never answered and never ended
# (`FermixCore.Application.run_verb/2`). Only a packaged binary runs a verb
# under that master. Here the reader is gone before the verb starts, so its
# first print finds the pipe closed: it must end by itself, with the status a
# shell gives a program a closed pipe ended, and say nothing on stderr. It is
# ended after 20 seconds at most.
unread_err="$runtime_root/unread.err"
unread="$(HOME="$home" FERMIX_HOME="$fermix_home" uv run --no-project python -c '
import os, subprocess, sys
reader, writer = os.pipe()
os.close(reader)
with open(sys.argv[1], "wb") as err:
    child = subprocess.Popen(sys.argv[2:], stdin=subprocess.DEVNULL, stdout=writer, stderr=err)
os.close(writer)
try:
    print(f"exit {child.wait(timeout=20)}")
except subprocess.TimeoutExpired:
    child.kill()
    child.wait()
    print("still running")
' "$unread_err" "$artifact" --version)"
if [ "$unread" != "exit 141" ] || [ -s "$unread_err" ]; then
  cat "$unread_err" >&2
  fail "with nobody reading its output, --version must end quietly with exit 141 (it was: $unread)"
fi
printf 'unread output: %s\n' "$unread"

# ── the bundled pinned helpers ──────────────────────────────────────────────
# Reach from anywhere runs fermix-iroh and a Grok phone call runs fermix-sip,
# and a release without one reports its feature as unavailable on every
# install. The Burrito steps put each pinned helper into each target's tree
# before packing, so this stage reads the payload the run above unpacked, once
# per helper: exactly one helper, executable, the bytes its pin names for this
# target, and the pinned `--version`; on macOS also a strict signature by the
# pinned team. Where that payload lies is the wrapper's to say, not a layout
# under $home (on Linux Burrito honours `XDG_DATA_HOME`), so the wrapper is
# asked with the same environment the run above had. With
# `FERMIX_INSTALL_DIR` set the wrapper prints its own notices on stdout ahead
# of the directory, and that answer is refused below rather than parsed. The
# digest is checked before a helper runs, so no unpinned bytes are executed.
# It runs before the migrate-to-app stage because that stage ends the script on
# a Linux target.
payload="$(HOME="$home" FERMIX_HOME="$fermix_home" "$artifact" maintenance directory)" ||
  fail "$artifact maintenance directory did not name the unpacked payload"
[ -d "$payload" ] || fail "the unpacked payload directory does not exist: $payload"

# One pinned helper in the payload, and its notices beside it. Its arguments
# are the helper's name, its priv directory, its pin, the four lines
# helper_pin_fields read from that pin, and the file it is placed as.
verify_pinned_helper() {
  local name="$1" dir="$2" pin="$3" fields="$4" file="$5"
  local pinned_sha256 version_line team_id notices_sha256
  pinned_sha256="$(printf '%s\n' "$fields" | sed -n 1p)"
  version_line="$(printf '%s\n' "$fields" | sed -n 2p)"
  team_id="$(printf '%s\n' "$fields" | sed -n 3p)"
  notices_sha256="$(printf '%s\n' "$fields" | sed -n 4p)"

  local helper="" helper_count=0 helper_paths="" candidate
  for candidate in "$payload"/lib/fermix_core-*/priv/"$dir"/bin/"$file"; do
    [ -e "$candidate" ] || continue
    helper="$candidate"
    helper_count=$((helper_count + 1))
    helper_paths="$helper_paths $candidate"
  done

  [ "$helper_count" -eq 1 ] ||
    fail "the unpacked release must carry exactly one $name helper (lib/fermix_core-*/priv/$dir/bin/$file under $payload), found $helper_count:${helper_paths:- none}"
  [ -x "$helper" ] || fail "the bundled $name helper is not executable: $helper"

  local helper_sha256 helper_version signature signed_team
  helper_sha256="$(sha256_of "$helper")" || fail "cannot hash the bundled $name helper: $helper"
  [ "$helper_sha256" = "$pinned_sha256" ] ||
    fail "the bundled $name helper is not the pinned $target build: expected sha256 $pinned_sha256 (from $pin), found $helper_sha256"

  helper_version="$("$helper" --version < /dev/null)" ||
    fail "the bundled $name helper --version failed: $helper"
  [ "$helper_version" = "$version_line" ] ||
    fail "the bundled $name helper --version must print exactly '$version_line', got '$helper_version'"

  case "$target" in
    macos_aarch64|macos_x86_64)
      signature="$(codesign --verify --strict "$helper" 2>&1)" ||
        fail "the bundled $name helper does not pass codesign --verify --strict: $signature"
      signature="$(codesign -dv "$helper" 2>&1)" ||
        fail "codesign cannot display the bundled $name helper's signature: $signature"
      signed_team="$(printf '%s\n' "$signature" | sed -n 's/^TeamIdentifier=//p')"
      [ "$signed_team" = "$team_id" ] ||
        fail "the bundled $name helper must be signed by team $team_id, found ${signed_team:-no TeamIdentifier}"
      ;;
  esac
  printf '%s helper: %s (%s)\n' "$name" "$helper" "$helper_version"

  # The licences of what is compiled into the helper ask for their notices to
  # travel with it, so the payload carries them beside it: one regular file,
  # mode 0644, the bytes the pin names.
  local notices="${helper%/bin/"$file"}/THIRD-PARTY-NOTICES.txt" notices_mode notices_actual
  [ ! -L "$notices" ] && [ -f "$notices" ] ||
    fail "the unpacked release must carry the $name third-party notices as a regular file beside the helper: $notices"
  notices_mode="$(mode_of "$notices")" || fail "cannot read the mode of the $name notices: $notices"
  [ "$notices_mode" = 0644 ] ||
    fail "the $name notices must be mode 0644, found $notices_mode: $notices"
  notices_actual="$(sha256_of "$notices")" || fail "cannot hash the $name notices: $notices"
  [ "$notices_actual" = "$notices_sha256" ] ||
    fail "the $name notices are not the pinned ones: expected sha256 $notices_sha256 (from $pin), found $notices_actual"
  printf '%s notices: %s\n' "$name" "$notices"
}

# macOS shows its owner the iroh helper's file name (`Release.IrohHelper`).
case "$target" in
  macos_aarch64|macos_x86_64) iroh_file="Fermix Network" ;;
  *) iroh_file=fermix-iroh ;;
esac
verify_pinned_helper fermix-iroh iroh_helper "$iroh_pin" "$iroh_fields" "$iroh_file"
verify_pinned_helper fermix-sip sip_helper "$sip_pin" "$sip_fields" fermix-sip

# ── the bundled Landlock shim (Linux) ───────────────────────────────────────
sh "$(dirname "$0")/verify_coding_worker.sh" "$payload" "$version" ||
  fail "the standalone coding worker could not start and settle a probe"

# On Linux every command a turn runs goes through `fermix_landlock`, and a
# release without it, or with one that cannot run, refuses every command on
# every install ("Fermix's Landlock shim is missing"). The NIF build makes it
# per target with zig, static, so the packaged-interpreter rewrite leaves it
# alone: exactly one shim in the payload, a regular executable file, an ELF
# that names no program interpreter (checked before it runs), and `--abi`
# answering its contract: its ABI (exit 0) or why this runner's kernel cannot
# hold commands (exit 69: no Landlock, or an ABI below the shim's floor). A
# macOS release carries none. It runs before the
# migrate-to-app stage because that stage ends the script on a Linux target.
elf_interpreter() {
  uv run --no-project python -c '
import struct, sys
with open(sys.argv[1], "rb") as stream:
    head = stream.read(64)
    if head[:4] != b"\x7fELF" or len(head) < 64:
        print("none")
        sys.exit(0)
    order = "<" if head[5] == 1 else ">"
    if head[4] == 2:
        (offset,) = struct.unpack(order + "Q", head[32:40])
        size, count = struct.unpack(order + "HH", head[54:58])
    else:
        (offset,) = struct.unpack(order + "I", head[28:32])
        size, count = struct.unpack(order + "HH", head[42:46])
    for index in range(count):
        stream.seek(offset + index * size)
        if struct.unpack(order + "I", stream.read(4))[0] == 3:
            print("PT_INTERP")
            sys.exit(0)
print("none")
' "$1"
}

case "$target" in
  linux_x86_64|linux_aarch64)
    landlock_shim=""
    landlock_shim_count=0
    for candidate in "$payload"/lib/fermix_nif-*/priv/fermix_landlock; do
      [ -e "$candidate" ] || [ -L "$candidate" ] || continue
      landlock_shim="$candidate"
      landlock_shim_count=$((landlock_shim_count + 1))
    done
    [ "$landlock_shim_count" -eq 1 ] ||
      fail "the unpacked Linux release must carry exactly one Landlock shim (lib/fermix_nif-*/priv/fermix_landlock under $payload), found $landlock_shim_count"
    [ ! -L "$landlock_shim" ] && [ -f "$landlock_shim" ] && [ -x "$landlock_shim" ] ||
      fail "the bundled Landlock shim is not an executable regular file: $landlock_shim"
    landlock_interpreter="$(elf_interpreter "$landlock_shim")" ||
      fail "cannot read the bundled Landlock shim's program headers: $landlock_shim"
    [ "$landlock_interpreter" = none ] ||
      fail "the bundled Landlock shim is dynamically linked (it names a program interpreter); the release builds it static with zig: $landlock_shim"
    landlock_status=0
    landlock_answer="$("$landlock_shim" --abi < /dev/null 2>&1)" || landlock_status=$?
    case "$landlock_status:$landlock_answer" in
      "0:fermix_landlock: abi "[0-9]*|"69:fermix_landlock: "*) ;;
      *)
        fail "the bundled Landlock shim --abi must print its ABI (exit 0) or why Landlock is unavailable (exit 69), got exit $landlock_status: $landlock_answer"
        ;;
    esac
    printf 'Landlock shim: %s (%s)\n' "$landlock_shim" "$landlock_answer"
    ;;
esac

# ── plugins auth clear, run tree-less from this artifact ────────────────────
# Every `fermix plugins` verb runs without the supervision tree, so no command
# host exists to own a keychain helper and each helper has to run inline. Unit
# tests can only model that world, and `auth clear` shipped dying on every
# install with "command host supervisor ... is not running", so this stage runs
# it from the artifact the release is about to publish. It runs before the
# migrate-to-app stage because that stage ends the script on a Linux target.
#
# No keychain is touched. A stand-in `security` first on PATH answers the one
# delete the verb makes with "item not found" (exit 44, which the writer reads
# as already forgotten) and records it. The keychain writer takes the first
# helper it finds on PATH, so the stand-in is the one used on every target, and
# an argv it does not recognize exits non-zero so a keychain call added later
# cannot pass this gate unanswered. The home is a fresh one whose profile names
# no stored item, and it holds a dev_local api_key plugin for the verb to find,
# because `auth clear` resolves the plugin before it asks the keychain. The dev
# plugin folder is this computer's own setting, which the release reads from
# machine.toml beside config.toml and never from config.toml.
plugins_home="$runtime_root/plugins-home"
keychain_bin="$runtime_root/keychain-bin"
keychain_log="$runtime_root/keychain.log"
plugin_checkout="$runtime_root/dev-plugins"
profile="fermix-verify-standalone-$$"
mkdir -m 700 "$plugins_home"
mkdir -p "$keychain_bin" "$plugin_checkout/discord"

cat > "$keychain_bin/security" <<SECURITY
#!/bin/sh
printf '%s\n' "\$*" >> "$keychain_log"
case "\$1" in
  delete-generic-password)
    printf 'security: The specified item could not be found in the keychain.\n'
    exit 44
    ;;
  *) printf 'stand-in security: unexpected invocation: security %s\n' "\$*" >&2 ; exit 64 ;;
esac
SECURITY
chmod +x "$keychain_bin/security"

cat > "$plugin_checkout/discord/plugin.json" <<'MANIFEST'
{
  "schema_version": 2,
  "name": "discord",
  "display_name": "Discord",
  "description": "An api_key plugin for the standalone verification",
  "category": "communication",
  "version": "1.0.0",
  "min_core_version": "0.1.0",
  "plugin_api": 2,
  "auth": {"type": "api_key", "header": "authorization", "scheme": "Bot", "scopes": []},
  "tools": [],
  "skills": []
}
MANIFEST

cat > "$plugins_home/config.toml" <<CONFIG
[fermix_core]
profile = "$profile"
CONFIG

cat > "$plugins_home/machine.toml" <<MACHINE
[fermix_core.plugins]
dev_local = "$plugin_checkout"
MACHINE
chmod 600 "$plugins_home/machine.toml"

clear_status=0
clear_output="$(
  env -u FERMIX_OPIK_ENABLED -u FERMIX_ARIZE_PHOENIX_ENABLED \
    HOME="$home" \
    FERMIX_HOME="$plugins_home" \
    PATH="$keychain_bin:/usr/bin:/bin:/usr/sbin:/sbin" \
    "$artifact" plugins auth clear discord 2>&1
)" || clear_status=$?
printf '%s\n' "$clear_output"

# Named before any other verdict so the message is precise when this class
# comes back: a keychain helper asked for a host the tree-less verb lacks.
case "$clear_output" in
  *"command host supervisor"*)
    fail "plugins auth clear ran its keychain helper under a command host this tree-less verb does not have"
    ;;
esac
[ "$clear_status" -eq 0 ] || fail "plugins auth clear must exit 0 in the throwaway world, got $clear_status"
case "$clear_output" in
  *"deleted the stored api key for discord"*) ;;
  *) fail "plugins auth clear did not report the forgotten key" ;;
esac
# Without the recorded delete the verb never reached the keychain helper, and
# this stage would pass vacuously.
grep -Fq "delete-generic-password -a fermix -s fermix:$profile:FERMIX_PLUGIN_DISCORD" "$keychain_log" 2>/dev/null ||
  fail "plugins auth clear never ran the stand-in keychain helper, so this stage proved nothing"

# ── computer join, run tree-less from this artifact ─────────────────────────
# `fermix computer join` joins this computer to a Fermix that already runs,
# as the apps join: through the running Fermix's `computer.join.start`, the
# one join path (M102 J2). It says `hello` to this home's control socket
# first and reads its code only once Fermix answered. This artifact runs no
# Fermix, so the verb must refuse because Fermix is not running here, exit 1,
# before it asks the keychain anything, and leave the home as it was: a verb
# that joins anyway joins tree-less, where no Fermix carries the join on, as
# the verb once did. Every keychain helper the engine runs for a join runs
# inside the engine, so this verb must never ask for a command host either.
# It runs before the migrate-to-app stage because that stage ends the script
# on a Linux target.
#
# The code comes on stdin, never in argv: here from a file holding it, the
# first line of a stdin that is not a terminal (a file rather than a pipe, so
# a verb that exits before it reads cannot fail the writer). It is one this
# script builds, for a server that does not exist. No keychain is touched: a
# stand-in `security` helper first on PATH records any request and refuses
# it, and none may come.
join_bin="$runtime_root/join-keychain-bin"
join_log="$runtime_root/join-keychain.log"
join_profile="fermix-verify-join-$$"
join_out="$runtime_root/join.out"
mkdir -p "$join_bin"

cat > "$join_bin/security" <<SECURITY
#!/bin/sh
printf '%s %s %s %s %s\n' "\$1" "\$2" "\$3" "\$4" "\$5" >> "$join_log"
printf 'stand-in security: computer join asked the keychain: security %s\n' "\$1" >&2
exit 64
SECURITY
chmod +x "$join_bin/security"

join_json='{"v":2,"purpose":"computer","secret":"WlpaWlpaWlpaWlpaWlpaWlpaWlpaWlpaWlpaWlpaWlo=","gateway_pk":"PDw8PDw8PDw8PDw8PDw8PDw8PDw8PDw8PDw8PDw8PDw=","node_id":"4f4f4f4f4f4f4f4f4f4f4f4f4f4f4f4f4f4f4f4f4f4f4f4f4f4f4f4f4f4f4f4f","relays":[{"url":"https://eu1.relay.invalid/","quic_port":7842}],"relays_rev":"0123456789abcdef","name":"verify-server","expires_at":"2099-01-01T00:00:00Z"}'
join_code="fxenroll1.$(printf '%s' "$join_json" | base64 | tr -d '\n=' | tr '+/' '-_')"
join_code_file="$runtime_root/join-code"
(umask 077; printf '%s\n' "$join_code" > "$join_code_file")

join_home="$runtime_root/join-home"
mkdir -m 700 "$join_home"
printf '[fermix_core]\nprofile = "%s"\n' "$join_profile" > "$join_home/config.toml"
chmod 600 "$join_home/config.toml"
join_settings="$(cat "$join_home/config.toml")"

join_status=0
env -u FERMIX_OPIK_ENABLED -u FERMIX_ARIZE_PHOENIX_ENABLED \
  HOME="$home" \
  FERMIX_HOME="$join_home" \
  PATH="$join_bin:/usr/bin:/bin:/usr/sbin:/sbin" \
  "$artifact" computer join < "$join_code_file" > "$join_out" 2>&1 || join_status=$?
cat "$join_out"

# Named before any other verdict, so the message is precise when this class
# comes back.
! grep -Fq "command host supervisor" "$join_out" ||
  fail "computer join ran its keychain helper under a command host this tree-less verb does not have"
[ "$join_status" -eq 1 ] ||
  fail "computer join with no Fermix running must exit 1, got $join_status"
grep -Fq "fermix computer join: Fermix is not running here. Start it, then run this again." "$join_out" ||
  fail "computer join with no Fermix running did not say that Fermix is not running"
[ ! -e "$join_log" ] ||
  fail "computer join with no Fermix running asked the keychain: $(cat "$join_log")"
[ ! -e "$join_home/device" ] ||
  fail "computer join with no Fermix running wrote a join"
[ "$(cat "$join_home/config.toml")" = "$join_settings" ] ||
  fail "computer join with no Fermix running changed the home's settings: $(cat "$join_home/config.toml")"

# ── auth logout, run tree-less from this artifact ───────────────────────────
# `fermix auth logout` runs without the supervision tree. It takes the two
# cross-VM lockfiles beside auth.json (the profile lock, then the store lock),
# whose owner processes this VM has to start and stop on its own, and then dials
# $FERMIX_HOME/daemon.sock to tell a running daemon to let go of the account.
# ExUnit boots the tree, so only this stage proves the packaged binary takes and
# releases those locks and reads a missing socket as "no daemon". It runs before
# the migrate-to-app stage because that stage ends the script on a Linux target.
#
# The home is a fresh one with one seeded ChatGPT sign-in, the `chatgpt`
# registration `openai_codex` signs in with, and no daemon. An entry an older
# build stored under `openai_codex` is no longer read, so seeding one proves
# nothing. The sign-in holds an access token and no refresh token: there is no
# renewable session to revoke, so the verb makes no network call. ChatGPT has
# no auth-mode route to revert, so it touches no config and no keychain: it
# must exit 0, remove the sign-in with its registration and leave no lockfile.
logout_home="$runtime_root/logout-home"
mkdir -m 700 "$logout_home"
cat > "$logout_home/auth.json" <<'AUTH'
{"version": 2, "providers": {"chatgpt": {"auth_mode": "oauth_siwc", "provider": "chatgpt", "client_id": "verify-client", "subject": "verify-subject", "account": {"email": "verify@example.com"}, "granted_scopes": ["openid", "email", "offline_access", "chatgpt.tokens.use.direct"], "tokens": {"access_token": "verify-at", "refresh_token": null}, "expires_at": null, "last_refresh": null, "status": "ready"}}}
AUTH
chmod 600 "$logout_home/auth.json"

logout_status=0
logout_output="$(
  env -u FERMIX_OPIK_ENABLED -u FERMIX_ARIZE_PHOENIX_ENABLED \
    HOME="$home" \
    FERMIX_HOME="$logout_home" \
    "$artifact" auth logout 2>&1
)" || logout_status=$?
printf '%s\n' "$logout_output"

[ "$logout_status" -eq 0 ] || fail "auth logout must exit 0 in the throwaway world, got $logout_status"
case "$logout_output" in
  *"Logged out of ChatGPT. Removed its sign-in from"*) ;;
  *) fail "auth logout did not report the removed entry" ;;
esac
if grep -Fq 'verify-at' "$logout_home/auth.json"; then
  fail "auth logout left the ChatGPT tokens in auth.json"
fi
if grep -Fq 'verify-client' "$logout_home/auth.json"; then
  fail "auth logout left the ChatGPT registration in auth.json"
fi
logout_locks="$(find "$logout_home" -name '*.lock' -print)"
[ -z "$logout_locks" ] || fail "auth logout left a lockfile behind: $logout_locks"

# ── the browser-bridge pump, run from this artifact ─────────────────────────
# `fermix browser-bridge` is the class of verb that works from source and breaks
# packaged: it is started by Chrome with no shell environment, its stdout IS the
# native-messaging wire, and a release installs its own stdout log handler after
# the config provider has already logged. So this stage installs the host
# manifest into a throwaway HOME, then starts the pump from the staged artifact
# twice — once admitted and once with an origin the manifest does not list — and
# requires stdout to be EMPTY both times. Nothing is connected: with no daemon
# the pump refuses, which is the point. It runs before the migrate-to-app stage
# because that stage ends the script on a Linux target.
bridge_home="$runtime_root/bridge-home"
browser_home="$runtime_root/browser-home"
mkdir -m 700 "$bridge_home" "$browser_home"
bridge_extension="abcdefghijklmnopabcdefghijklmnop"
bridge_origin="chrome-extension://$bridge_extension/"

install_output="$(
  env -u FERMIX_OPIK_ENABLED -u FERMIX_ARIZE_PHOENIX_ENABLED \
    HOME="$browser_home" \
    FERMIX_HOME="$bridge_home" \
    "$artifact" browser bridge install --browser chrome --extension-id "$bridge_extension" 2>&1
)" || fail "browser bridge install failed from the packaged artifact: $install_output"
printf '%s\n' "$install_output"

case "$target" in
  macos_aarch64|macos_x86_64)
    bridge_manifest="$browser_home/Library/Application Support/Google/Chrome/NativeMessagingHosts/ai.fermix.bridge.json"
    ;;
  *)
    bridge_manifest="$browser_home/.config/google-chrome/NativeMessagingHosts/ai.fermix.bridge.json"
    ;;
esac
[ -f "$bridge_manifest" ] || fail "browser bridge install wrote no manifest at $bridge_manifest"

bridge_wrapper="$bridge_home/bin/fermix-browser-bridge-chrome"
[ -x "$bridge_wrapper" ] || fail "browser bridge install wrote no executable wrapper at $bridge_wrapper"
# The launcher the wrapper execs has to be the packaged wrapper binary, not the
# extracted release launcher inside the Burrito cache (which rejects our verbs).
bridge_launcher="$(sed -n "s/^exec '\(.*\)' browser-bridge .*/\1/p" "$bridge_wrapper" | head -1)"
[ -n "$bridge_launcher" ] || fail "the browser bridge wrapper names no launcher"
[ -x "$bridge_launcher" ] || fail "the browser bridge wrapper names a launcher that does not exist: $bridge_launcher"

status_output="$(
  env -u FERMIX_OPIK_ENABLED -u FERMIX_ARIZE_PHOENIX_ENABLED HOME="$browser_home" FERMIX_HOME="$bridge_home" \
    "$artifact" browser bridge status --browser chrome 2>&1
)" || fail "browser bridge status failed from the packaged artifact: $status_output"
printf '%s\n' "$status_output"
case "$status_output" in
  *"chrome: installed"*) ;;
  *) fail "browser bridge status did not report the install it just made" ;;
esac
case "$status_output" in
  *MISSING*) fail "browser bridge status reports a missing launcher right after installing one" ;;
esac

# Admitted origin, no daemon: exit 1, the reason on stderr, and NOTHING on stdout.
bridge_out="$runtime_root/bridge.out"
bridge_err="$runtime_root/bridge.err"
bridge_status=0
env -u FERMIX_OPIK_ENABLED -u FERMIX_ARIZE_PHOENIX_ENABLED HOME="$browser_home" FERMIX_HOME="$bridge_home" \
  "$artifact" browser-bridge --manifest "$bridge_manifest" "$bridge_origin" \
  < /dev/null > "$bridge_out" 2> "$bridge_err" || bridge_status=$?
printf '%s\n' "$(cat "$bridge_err")"
[ "$bridge_status" -eq 1 ] || fail "the browser-bridge pump must exit 1 with no daemon, got $bridge_status"
[ ! -s "$bridge_out" ] || fail "the browser-bridge pump wrote to stdout, which is the native-messaging wire: $(cat "$bridge_out")"
grep -Fq "the Fermix daemon is not running" "$bridge_err" ||
  fail "the browser-bridge pump did not say why it could not start: $(cat "$bridge_err")"

# An origin the installed manifest does not list is refused, and still silent.
bridge_status=0
env -u FERMIX_OPIK_ENABLED -u FERMIX_ARIZE_PHOENIX_ENABLED HOME="$browser_home" FERMIX_HOME="$bridge_home" \
  "$artifact" browser-bridge --manifest "$bridge_manifest" "chrome-extension://ponmlkjihgfedcbaponmlkjihgfedcba/" \
  < /dev/null > "$bridge_out" 2> "$bridge_err" || bridge_status=$?
[ "$bridge_status" -eq 1 ] || fail "the browser-bridge pump admitted an unlisted origin (exit $bridge_status)"
[ ! -s "$bridge_out" ] || fail "the browser-bridge pump wrote to stdout while refusing an origin"
grep -Fq "is not listed in" "$bridge_err" ||
  fail "the browser-bridge pump admitted an unlisted origin: $(cat "$bridge_err")"

# ── settings with no daemon, run from this artifact ─────────────────────────
# `fermix settings` changes settings only through the running daemon and never
# writes config.toml itself, so with no daemon it must refuse: exit 3, nothing
# changed. Under `--json` its stdout is a machine contract, exactly one JSON
# object, and the packaged runtime is where a boot log line on stdout comes
# from, so this stage runs it from the artifact the release is about to
# publish. The home is a fresh, empty one, so no socket can answer. It runs
# before the migrate-to-app stage because that stage ends the script on a
# Linux target.
settings_home="$runtime_root/settings-home"
mkdir -m 700 "$settings_home"
settings_out="$runtime_root/settings.out"
settings_err="$runtime_root/settings.err"
settings_status=0
env -u FERMIX_OPIK_ENABLED -u FERMIX_ARIZE_PHOENIX_ENABLED HOME="$home" FERMIX_HOME="$settings_home" \
  "$artifact" settings --json < /dev/null > "$settings_out" 2> "$settings_err" || settings_status=$?
printf '%s\n' "$(cat "$settings_err")"
[ "$settings_status" -eq 3 ] || fail "fermix settings with no daemon must exit 3, got $settings_status"
settings_json="$(cat "$settings_out")"
[ "$settings_json" = '{"error":{"code":"not_running"}}' ] ||
  fail "fermix settings --json with no daemon must print exactly {\"error\":{\"code\":\"not_running\"}} on stdout, got: $settings_json"
grep -Fq "daemon is not running" "$settings_err" ||
  fail "fermix settings did not say on stderr why it changed nothing: $(cat "$settings_err")"

# ── an HTTPS connection, run from this artifact ─────────────────────────────
# Every certificate Fermix checks is decoded through OTP's asn1 native
# library, which the Burrito build puts where the release loads it
# (`FermixCore.Release.NativeLibraries`). A library built for the build
# machine there loads on that machine alone, and on every other one each HTTPS
# connection fails. `fermix upgrade --check` fetches the release manifest from
# GitHub over HTTPS, checking the server's certificate, and changes nothing,
# so it must exit 0 and name a version. It runs before the migrate-to-app
# stage because that stage ends the script on a Linux target.
tls_home="$runtime_root/tls-home"
mkdir -m 700 "$tls_home"
if ! tls_output="$(env -u FERMIX_OPIK_ENABLED -u FERMIX_ARIZE_PHOENIX_ENABLED HOME="$home" FERMIX_HOME="$tls_home" \
  "$artifact" upgrade --check 2>&1)"; then
  printf '%s\n' "$tls_output" >&2
  fail "fermix upgrade --check could not reach the release manifest over HTTPS"
fi
printf '%s\n' "$tls_output"
case "$tls_output" in
  *"fermix upgrade: "*) ;;
  *) fail "fermix upgrade --check did not report a version: $tls_output" ;;
esac

# ── fermix always-on in a release, run from this artifact ──────────────────
# Every release build serves Always On, and the verb needs the engine: in a
# home that does not exist yet, with no daemon, a step must reach for it and
# refuse `engine_stopped`: exit 1, exactly one JSON envelope on stdout, the
# sentence on stderr, and nothing written but the `secret_key_base` every
# release boot writes (`holds_only_boot_key`): no settings, no role, no
# Always On state. This stage runs the artifact the release is about to
# publish. It runs before the migrate-to-app stage because that stage ends
# the script on a Linux target.
always_on_home="$runtime_root/always-on-home"
always_on_out="$runtime_root/always-on.out"
always_on_err="$runtime_root/always-on.err"
always_on_status=0
env -u FERMIX_OPIK_ENABLED -u FERMIX_ARIZE_PHOENIX_ENABLED HOME="$home" FERMIX_HOME="$always_on_home" \
  "$artifact" always-on own-server --json < /dev/null > "$always_on_out" 2> "$always_on_err" ||
  always_on_status=$?
printf '%s\n' "$(cat "$always_on_err")"
[ "$always_on_status" -eq 1 ] ||
  fail "fermix always-on own-server with no daemon must exit 1, got $always_on_status"
always_on_json="$(cat "$always_on_out")"
always_on_expected='{"error":{"code":"engine_stopped","sentence":"Fermix is not running from this home, and this needs it. Start it, then try again."},"ok":false,"schema_version":1}'
[ "$always_on_json" = "$always_on_expected" ] ||
  fail "fermix always-on --json with no daemon must print exactly the engine_stopped envelope on stdout, got: $always_on_json"
grep -Fq "Fermix is not running from this home" "$always_on_err" ||
  fail "fermix always-on did not say on stderr why it took no step: $(cat "$always_on_err")"
holds_only_boot_key "$always_on_home" ||
  fail "fermix always-on wrote more than the boot's secret_key_base into $always_on_home with no daemon: $(ls -A "$always_on_home")"

# ── fermix home export, import and mark-moved, run from this artifact ──────
# `fermix home` runs without the supervision tree and carries a whole home: it
# probes the control socket, seals and opens the archive with the packaged
# crypto, writes the restored tree and its epoch, and writes the moved marker.
# ExUnit boots the tree, so only this stage proves the packaged binary does all
# of that on its own. It runs before the migrate-to-app stage because that
# stage ends the script on a Linux target.
#
# The source home is a fresh one holding a primary epoch and one setting that
# names its own path, and no daemon. The passphrase comes from a file, so no
# terminal is needed. The archive is restored into a second fresh root, which
# must come back one epoch higher with the setting moved to the new path. The
# source is then marked moved twice: the first must succeed and the second
# refuse, because the first move is the one that counts. The setting is the
# Signal command's path, one that travels with the home: this computer's own
# settings stay behind in its machine.toml, which no archive carries.
home_src="$runtime_root/home-src"
home_dst="$runtime_root/home-dst"
home_archive="$runtime_root/home.fxhome"
home_passphrase="$runtime_root/home-passphrase"
mkdir -m 700 "$home_src" "$home_src/mobile"
printf '5\n' > "$home_src/mobile/primary_epoch"
chmod 600 "$home_src/mobile/primary_epoch"
printf '[fermix_channels.signal]\ncli_path = "%s/bin/signal-cli"\n' "$home_src" > "$home_src/config.toml"
printf 'invented-verify-passphrase\n' > "$home_passphrase"
chmod 600 "$home_passphrase"

home_status=0
home_output="$(
  env -u FERMIX_OPIK_ENABLED -u FERMIX_ARIZE_PHOENIX_ENABLED HOME="$home" FERMIX_HOME="$home_src" \
    "$artifact" home export "$home_archive" --passphrase-file "$home_passphrase" < /dev/null 2>&1
)" || home_status=$?
printf '%s\n' "$home_output"
[ "$home_status" -eq 0 ] || fail "fermix home export must exit 0 in the throwaway world, got $home_status"
[ -f "$home_archive" ] || fail "fermix home export wrote no archive at $home_archive"
case "$home_output" in
  *"primary epoch: 5"*) ;;
  *) fail "fermix home export did not report the home's primary epoch" ;;
esac

home_status=0
home_output="$(
  env -u FERMIX_OPIK_ENABLED -u FERMIX_ARIZE_PHOENIX_ENABLED HOME="$home" FERMIX_HOME="$home_src" \
    "$artifact" home import "$home_archive" --into "$home_dst" \
    --passphrase-file "$home_passphrase" < /dev/null 2>&1
)" || home_status=$?
printf '%s\n' "$home_output"
[ "$home_status" -eq 0 ] || fail "fermix home import must exit 0 into an empty root, got $home_status"
[ "$(cat "$home_dst/mobile/primary_epoch" 2>/dev/null)" = 6 ] ||
  fail "fermix home import must make the restored home the next primary, epoch 6"
grep -Fq "\"$home_dst/bin/signal-cli\"" "$home_dst/config.toml" 2>/dev/null ||
  fail "fermix home import did not move the setting that named the old home to the new one"
[ ! -e "$home_dst/moved.json" ] || fail "fermix home import marked the restored home moved"

# `fermix home status` is Always On's screen, which every release build
# serves: with no daemon it answers from the home's own files, as an Always On
# server's first boot and its updates read it: exit 0, the role and the
# update ceiling.
status_out="$runtime_root/home-status.out"
status_err="$runtime_root/home-status.err"
home_status=0
env -u FERMIX_OPIK_ENABLED -u FERMIX_ARIZE_PHOENIX_ENABLED HOME="$home" FERMIX_HOME="$home_src" \
  "$artifact" home status --json < /dev/null > "$status_out" 2> "$status_err" || home_status=$?
printf '%s\n' "$(cat "$status_err")"
[ "$home_status" -eq 0 ] ||
  fail "fermix home status with no daemon must exit 0, got $home_status: $(cat "$status_out")"
for field in '"ok":true' '"role":"primary"' '"update_ceiling":'; do
  grep -Fq "$field" "$status_out" ||
    fail "fermix home status --json must answer the home's role and update ceiling ($field), got: $(cat "$status_out")"
done

# Under `--json` stdout is one JSON document and nothing else, and nothing the
# verb logs lands there. `config/runtime.exs` moves the default logger handler
# off stdout, but a release starts the `logger` application after it, which
# installs its own handler on stdout, so `Fermix.CLI.main/1` moves it again
# before the verb runs; only the packaged binary boots in that order. The home
# never started and its settings are empty, with no daemon: home status reads
# it from its files and logs that the home's computers could not be listed (no
# engine runs to list them), on stderr. The whole of stdout is parsed, as a
# caller reads it.
one_ok_json_document() {
  uv run --no-project python -c '
import json, sys
with open(sys.argv[1], encoding="utf-8") as stream:
    text = stream.read()
try:
    document = json.loads(text)
except ValueError as error:
    sys.exit(f"stdout is not one JSON document: {error}")
if not isinstance(document, dict) or document.get("ok") is not True:
    sys.exit("stdout is not an envelope that is ok")
' "$1"
}

status_fresh_home="$runtime_root/home-status-fresh"
mkdir -m 700 "$status_fresh_home"
: > "$status_fresh_home/config.toml"
chmod 600 "$status_fresh_home/config.toml"
home_status=0
env -u FERMIX_OPIK_ENABLED -u FERMIX_ARIZE_PHOENIX_ENABLED HOME="$home" FERMIX_HOME="$status_fresh_home" \
  "$artifact" home status --json < /dev/null > "$status_out" 2> "$status_err" || home_status=$?
printf '%s\n' "$(cat "$status_err")"
[ "$home_status" -eq 0 ] ||
  fail "fermix home status --json in a home that never started must exit 0, got $home_status: $(cat "$status_out")"
one_ok_json_document "$status_out" ||
  fail "fermix home status --json in a home that never started must print exactly one JSON document on stdout, got: $(cat "$status_out")"

# A settings file an earlier release wrote can carry a table this one retired,
# Always On's test switch `[fermix_core.always_on]` above all, which every
# home that tried Always On before it shipped still has. It must boot: the
# table is accepted and ignored, the boot's read keeps the sentence that names
# it, and the process says it once at warning
# (`FermixCore.Setup.ConfigStore.say_retired_settings/0`), never once per
# settings load, which the boot, the verb and every poll of a daemon repeat.
# Under `--json` the notice is on stderr, and the file is left as it was: only
# a settings save drops the table.
retired_home="$runtime_root/home-status-retired"
retired_settings='[fermix_core.always_on]
enabled = true'
mkdir -m 700 "$retired_home"
printf '%s\n' "$retired_settings" > "$retired_home/config.toml"
chmod 600 "$retired_home/config.toml"
home_status=0
env -u FERMIX_OPIK_ENABLED -u FERMIX_ARIZE_PHOENIX_ENABLED HOME="$home" FERMIX_HOME="$retired_home" \
  "$artifact" home status --json < /dev/null > "$status_out" 2> "$status_err" || home_status=$?
printf '%s\n' "$(cat "$status_err")"
[ "$home_status" -eq 0 ] ||
  fail "fermix home status --json in a home whose settings carry a retired table must exit 0, got $home_status: $(cat "$status_out")"
one_ok_json_document "$status_out" ||
  fail "fermix home status --json in a home whose settings carry a retired table must print exactly one JSON document on stdout, got: $(cat "$status_out")"
retired_named="$(grep -Fc "config.toml [fermix_core.always_on] is retired" "$status_err" || :)"
[ "$retired_named" -eq 1 ] ||
  fail "fermix home status must name the retired [fermix_core.always_on] table exactly once on stderr, named it $retired_named times: $(cat "$status_err")"
[ "$(cat "$retired_home/config.toml")" = "$retired_settings" ] ||
  fail "fermix home status changed the settings of $retired_home: $(cat "$retired_home/config.toml")"

moved_out="$runtime_root/home-moved.out"
moved_err="$runtime_root/home-moved.err"
home_status=0
env -u FERMIX_OPIK_ENABLED -u FERMIX_ARIZE_PHOENIX_ENABLED HOME="$home" FERMIX_HOME="$home_src" \
  "$artifact" home mark-moved --to verify-host --json < /dev/null > "$moved_out" 2> "$moved_err" || home_status=$?
printf '%s\n' "$(cat "$moved_err")"
[ "$home_status" -eq 0 ] || fail "fermix home mark-moved must exit 0 the first time, got $home_status: $(cat "$moved_out")"
grep -Fq '"ok":true' "$moved_out" || fail "fermix home mark-moved --json did not print its result: $(cat "$moved_out")"
[ -f "$home_src/moved.json" ] || fail "fermix home mark-moved wrote no marker"

home_status=0
env -u FERMIX_OPIK_ENABLED -u FERMIX_ARIZE_PHOENIX_ENABLED HOME="$home" FERMIX_HOME="$home_src" \
  "$artifact" home mark-moved --to verify-host --json < /dev/null > "$moved_out" 2> "$moved_err" || home_status=$?
[ "$home_status" -eq 1 ] || fail "a second fermix home mark-moved must exit 1, got $home_status"
grep -Fq '"code":"already_moved"' "$moved_out" ||
  fail "a second fermix home mark-moved must refuse with already_moved, got: $(cat "$moved_out")"

# `fermix home enroll` makes a fresh home a candidate with no engine running:
# it reads the code file and decodes the code through the packaged binary's
# tree-less path, and a refusal must leave the home and the code file as it
# found them. The home does not exist yet and the code file holds text that is
# no enrollment code, so the verb must exit 1, say why on stderr, and leave
# nothing in the home but the `secret_key_base` every release boot writes
# (`holds_only_boot_key`): no candidate, no settings, no role, nothing else.
# The code file stays.
enroll_home="$runtime_root/enroll-home"
enroll_code="$runtime_root/enroll-code"
enroll_err="$runtime_root/enroll.err"
printf 'fxenroll1.not-a-code\n' > "$enroll_code"
home_status=0
env -u FERMIX_OPIK_ENABLED -u FERMIX_ARIZE_PHOENIX_ENABLED HOME="$home" FERMIX_HOME="$enroll_home" \
  "$artifact" home enroll --code-file "$enroll_code" < /dev/null > /dev/null 2> "$enroll_err" || home_status=$?
printf '%s\n' "$(cat "$enroll_err")"
[ "$home_status" -eq 1 ] ||
  fail "fermix home enroll with an invalid code must exit 1, got $home_status: $(cat "$enroll_err")"
grep -Fq "not an enrollment code" "$enroll_err" ||
  fail "fermix home enroll did not say on stderr why it refused: $(cat "$enroll_err")"
[ ! -e "$enroll_home/candidate" ] || fail "fermix home enroll wrote a candidate from an invalid code"
holds_only_boot_key "$enroll_home" ||
  fail "fermix home enroll left more than the boot's secret_key_base at $enroll_home: $(ls -A "$enroll_home")"
[ -f "$enroll_code" ] || fail "fermix home enroll removed the code file it refused"

# ── fermix status, fermix run and the daemon's lock, run from this artifact ─
# Whether Fermix runs is read from its control socket and, when the socket
# turns the connection away, from the lock a running daemon holds beside it
# for its whole life (`daemon.sock.lock`, a SQLite file it keeps locked in
# exclusive mode): on macOS a daemon too busy to accept is turned away
# exactly as a stopped one is. That read opens SQLite through the Exqlite
# NIF in the tree-less command line, which no other stage here does, and
# only where a lock file exists, which no other throwaway home holds. It runs
# before the migrate-to-app stage because that stage ends the script on a
# Linux target.
#
# Two homes hold what a daemon that crashed leaves: its socket, bound and
# closed with no one listening, and its lock, written and let go of. In the
# first nothing holds the lock, so `fermix status` must say not running and
# exit 3. In the second a stand-in daemon holds it, a SQLite connection in
# exclusive locking mode as the daemon's is, so the socket turning the
# connection away is a Fermix too busy to answer: it must say it could not
# tell and exit 1. Once the stand-in is stopped by its PID, which drops its
# lock as a crash would, that home must read not running again. The stand-in
# also ends by itself once this run's directory is gone, so a failed stage
# leaves no process behind. The homes sit directly under the run's directory
# so the socket's address stays within macOS's 104 bytes, and the CLI's
# connect is refused as a stale socket's is; the socket is bound by its name
# inside the home, so a longer temporary directory still lays it out.
lock_free_home="$runtime_root/st-free"
lock_held_home="$runtime_root/st-held"
lock_holder_ready="$runtime_root/lock-holder.pid"
lock_out="$runtime_root/lock-status.out"
lock_err="$runtime_root/lock-status.err"
mkdir -m 700 "$lock_free_home" "$lock_held_home"

# The two files a daemon that crashed leaves in the home $1.
stale_daemon_files() {
  uv run --no-project python -c '
import os, socket, sqlite3, sys
os.chdir(sys.argv[1])
listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
listener.bind("daemon.sock")
listener.close()
lock = sqlite3.connect("daemon.sock.lock")
lock.execute("CREATE TABLE holder (os_pid INTEGER)")
lock.commit()
lock.close()
' "$1"
}

# Holds the lock $1 as a running daemon does and, once it holds it, writes
# its PID to $2; it lets go when stopped or when the run's directory is gone,
# and after two minutes at most.
hold_daemon_lock() {
  uv run --no-project python -c '
import os, sqlite3, sys, time
lock_path, ready = sys.argv[1], sys.argv[2]
lock = sqlite3.connect(lock_path, timeout=0, isolation_level=None)
lock.execute("PRAGMA locking_mode=EXCLUSIVE")
lock.execute("BEGIN EXCLUSIVE")
lock.execute("INSERT INTO holder (os_pid) VALUES (?)", (os.getpid(),))
lock.execute("COMMIT")
with open(ready + ".partial", "w") as stream:
    stream.write(str(os.getpid()))
os.rename(ready + ".partial", ready)
for _ in range(1200):
    if not os.path.isdir(os.path.dirname(ready)):
        break
    time.sleep(0.1)
lock.close()
' "$1" "$2"
}

# Runs `fermix status` in the home $1; its stderr lands in $lock_err and its
# exit status in $lock_status.
run_lock_status() {
  lock_status=0
  env -u FERMIX_OPIK_ENABLED -u FERMIX_ARIZE_PHOENIX_ENABLED HOME="$home" FERMIX_HOME="$1" \
    "$artifact" status < /dev/null > "$lock_out" 2> "$lock_err" || lock_status=$?
  printf '%s\n' "$(cat "$lock_err")"
}

stale_daemon_files "$lock_free_home" || fail "cannot lay out a crashed daemon's socket and lock (the reason is above)"
stale_daemon_files "$lock_held_home" || fail "cannot lay out a crashed daemon's socket and lock (the reason is above)"

run_lock_status "$lock_free_home"
[ "$lock_status" -eq 3 ] ||
  fail "fermix status beside a stale socket and a lock nothing holds must exit 3, got $lock_status"
grep -Fxq "fermix: not running" "$lock_err" ||
  fail "fermix status beside a stale socket and a lock nothing holds did not say Fermix is not running"

hold_daemon_lock "$lock_held_home/daemon.sock.lock" "$lock_holder_ready" &
lock_holder_job=$!
for _ in $(seq 1 100); do
  [ -s "$lock_holder_ready" ] && break
  sleep 0.1
done
[ -s "$lock_holder_ready" ] ||
  fail "the stand-in daemon never took its lock, so this stage would prove nothing"
lock_holder_pid="$(cat "$lock_holder_ready")"
kill -0 "$lock_holder_pid" 2>/dev/null ||
  fail "the stand-in daemon is not running, so this stage would prove nothing"

run_lock_status "$lock_held_home"
[ "$lock_status" -eq 1 ] ||
  fail "fermix status beside a stale socket whose lock another process holds must exit 1, got $lock_status"
grep -Fq "fermix status: Fermix could not tell whether it is running: its control socket turned the connection away while Fermix holds its lock" "$lock_err" ||
  fail "fermix status beside a stale socket whose lock another process holds did not say it could not tell"

# A second engine on a home another engine serves is refused before it
# touches the home: the home's lock is the first thing a daemon's boot takes
# (`FermixCore.Application.start_holding_home_lock/3`). The held home stands
# for a running one, so it also holds what a running packaged engine made at
# its boot, its `secret_key_base`, which a boot reads before the lock (the web
# listener signs its cookies with it). `fermix run` there must exit non-zero,
# name the engine that holds the home as its reason, and leave every file in
# the home as it found it. It runs from a directory of its own, where a
# refused boot's crash dump lands, in a session of its own that is ended
# after 60 seconds at most (a binary from before the lock moved boots there
# instead of being refused) and must hold no process once it exits.
second_engine_cwd="$runtime_root/second-engine"
second_engine_out="$runtime_root/second-engine.out"
mkdir "$second_engine_cwd"
head -c 48 /dev/urandom | base64 | tr -d '\n' > "$lock_held_home/secret_key_base"
chmod 600 "$lock_held_home/secret_key_base"

# Runs the command after $1 (directory) and $2 (its output, stdout and stderr
# both) in a session of its own and prints how it ended: `exit <status>`,
# `timeout` once it ran 60 seconds, or `lingered <status>` when it exited and
# left a process in its session. Its session is ended on every path but a
# clean exit.
run_in_own_session() {
  uv run --no-project python -c '
import os, signal, subprocess, sys
cwd, err_path, argv = sys.argv[1], sys.argv[2], sys.argv[3:]
with open(err_path, "wb") as err:
    child = subprocess.Popen(argv, cwd=cwd, stdin=subprocess.DEVNULL,
                             stdout=err, stderr=subprocess.STDOUT, start_new_session=True)
    try:
        status = child.wait(timeout=60)
    except subprocess.TimeoutExpired:
        os.killpg(child.pid, signal.SIGKILL)
        child.wait()
        print("timeout")
        sys.exit(0)
try:
    os.killpg(child.pid, signal.SIGKILL)
except ProcessLookupError:
    print(f"exit {status}")
else:
    print(f"lingered {status}")
' "$@"
}

# Every entry under the home $1, one line each, sorted: its path, kind, mode,
# size, modification time and, for a file, its SHA-256.
home_state() {
  uv run --no-project python -c '
import hashlib, os, stat, sys
root = sys.argv[1]
for base, dirs, files in sorted(os.walk(root)):
    dirs.sort()
    for name in sorted(dirs + files):
        path = os.path.join(base, name)
        info = os.lstat(path)
        digest = "-"
        if stat.S_ISREG(info.st_mode):
            with open(path, "rb") as stream:
                digest = hashlib.sha256(stream.read()).hexdigest()
        print(os.path.relpath(path, root), stat.filemode(info.st_mode), info.st_size, info.st_mtime_ns, digest)
' "$1"
}

home_before="$(home_state "$lock_held_home")" || fail "cannot read the held home before the second engine (the reason is above)"
second_engine="$(
  run_in_own_session "$second_engine_cwd" "$second_engine_out" \
    env -u FERMIX_OPIK_ENABLED -u FERMIX_ARIZE_PHOENIX_ENABLED HOME="$home" FERMIX_HOME="$lock_held_home" "$artifact" run
)" || fail "cannot run fermix run in a session of its own (the reason is above)"
printf '%s\n' "$(cat "$second_engine_out")"
case "$second_engine" in
  "exit 0") fail "fermix run on a home another engine holds must exit non-zero, got 0" ;;
  "exit "*) ;;
  timeout) fail "fermix run on a home another engine holds was still running after 60 seconds: it booted instead of being refused" ;;
  "lingered "*) fail "fermix run on a home another engine holds exited (${second_engine#lingered }) and left a process running" ;;
  *) fail "cannot tell how fermix run on a home another engine holds ended: $second_engine" ;;
esac
grep -Fq "another_daemon_running" "$second_engine_out" ||
  fail "fermix run on a home another engine holds did not name the running engine as its reason ($second_engine)"
kill -0 "$lock_holder_pid" 2>/dev/null ||
  fail "the stand-in daemon stopped before the second engine was refused, so this stage would prove nothing"
home_after="$(home_state "$lock_held_home")" || fail "cannot read the held home after the second engine (the reason is above)"
[ "$home_after" = "$home_before" ] ||
  fail "fermix run on a home another engine holds changed the home: $(diff <(printf '%s\n' "$home_before") <(printf '%s\n' "$home_after") || true)"

kill "$lock_holder_pid"
lock_holder_status=0
wait "$lock_holder_job" || lock_holder_status=$?
! kill -0 "$lock_holder_pid" 2>/dev/null ||
  fail "the stand-in daemon did not stop (exit $lock_holder_status), so its lock would still be held"

run_lock_status "$lock_held_home"
[ "$lock_status" -eq 3 ] ||
  fail "fermix status once the process holding its lock is gone must exit 3, got $lock_status"
grep -Fxq "fermix: not running" "$lock_err" ||
  fail "fermix status once the process holding its lock is gone did not say Fermix is not running"

# ── migrate-to-app preflight, run from this artifact ────────────────────────
# `fermix migrate-to-app` with no `--yes` is a plan: it inspects the account
# and mutates nothing. It is also the one verb that reads PATH, the process
# environment and the account's files, and the packaged standalone is a world
# of its own — the Burrito wrapper boots ERTS out of an unpacked copy under
# HOME and `erlexec` prepends `$ROOTDIR/bin` to the PATH every process it
# spawns inherits, so `which -a fermix` answers with this release's own
# launcher. Three engine releases shipped a verb that refused that launcher as
# a foreign `fermix`, green in every injected-world unit test, so this stage
# runs it from the artifact the release is about to publish.
#
# HOME and FERMIX_HOME are the throwaway directories, so the only Fermix facts
# the preflight can read outside them are these two absolute paths. Neither
# exists on a runner. They are surveyed rather than asserted absent — an
# installed application switches the plan to its already-installed
# configuration, which this stage asserts nothing about — and named in every
# failure message so a host fact is never a silent cause of a different verdict.
host_facts=""
for host_fact in /Applications/Fermix.app /Library/LaunchDaemons/io.tezra.fermix.plist; do
  [ ! -e "$host_fact" ] || host_facts="$host_facts $host_fact"
done
host_hint="no host Fermix facts outside the throwaway world"
[ -z "$host_facts" ] || host_hint="host facts present outside the throwaway world:$host_facts"

brew_prefix="$runtime_root/brew-prefix"
mkdir -p "$brew_prefix/bin"

# Exactly the `brew` invocations the preflight makes up to and including the
# PATH probe, and nothing else: an argv this fake does not recognize exits
# non-zero, so a brew call added later cannot silently pass this gate.
cat > "$brew_prefix/bin/brew" <<BREW
#!/bin/sh
set -eu
case "\$*" in
  "--prefix") printf '%s\n' "$brew_prefix" ;;
  "list --formula --versions fermix") printf 'fermix %s\n' "$version" ;;
  "services list") printf 'Name Status User File\nfermix none - -\n' ;;
  *) printf 'fake brew: unexpected invocation: brew %s\n' "\$*" >&2 ; exit 64 ;;
esac
BREW
chmod +x "$brew_prefix/bin/brew"

# The launcher the retired launch agent would name. Nothing runs it; it only
# has to exist on PATH under the brew prefix the preflight just read.
printf '#!/bin/sh\nexit 0\n' > "$brew_prefix/bin/fermix"
chmod +x "$brew_prefix/bin/fermix"

# A minimal PATH on purpose. The only `fermix` this probe may find is the stub
# under the fake prefix plus whatever the packaged wrapper puts there itself;
# a real formula install on the host would otherwise read as a foreign target
# and refuse a perfectly good artifact.
migrate_status=0
migrate_output="$(
  env -u FERMIX_OPIK_ENABLED -u FERMIX_ARIZE_PHOENIX_ENABLED \
    HOME="$home" \
    FERMIX_HOME="$fermix_home" \
    PATH="$brew_prefix/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
    "$artifact" migrate-to-app 2>&1
)" || migrate_status=$?
printf '%s\n' "$migrate_output"

refusal="$(printf '%s\n' "$migrate_output" | sed -n 's/.*refused (\([a-z_]*\)).*/\1/p' | head -1 || true)"

# Named before any other verdict so the message is precise when this class
# comes back: the release's own launcher, read as somebody else's binary.
case "$refusal" in
  foreign_cli_target)
    fail "migrate-to-app refused this release's own launcher as a foreign fermix on PATH (foreign_cli_target)"
    ;;
esac

case "$target" in
  linux_x86_64|linux_aarch64)
    # macos_only is the first preflight stage, so a Linux artifact proves the
    # verb runs from the packaged binary at all and nothing else.
    [ "$refusal" = "not_macos" ] || fail "migrate-to-app on a Linux target must refuse not_macos, got: ${refusal:-no refusal}"
    [ "$migrate_status" -eq 1 ] || fail "a migrate-to-app preflight refusal must exit 1, got $migrate_status"
    exit 0
    ;;
  macos_aarch64|macos_x86_64)
    # The throwaway world satisfies every stage — no system LaunchDaemon, at
    # most one Fermix.app, a formula install with no brew service, a
    # recognized PATH, no user launch agent and so no daemon to drain — so the
    # plan is the outcome, and any refusal is a stage this binary should have
    # walked through.
    [ -z "$refusal" ] || fail "migrate-to-app refused the throwaway world ($refusal); the preflight output is above, $host_hint"
    case "$migrate_output" in
      *"could not inspect this account"*)
        fail "migrate-to-app could not read the throwaway world; the preflight output is above, $host_hint"
        ;;
    esac
    [ "$migrate_status" -eq 2 ] || fail "the migrate-to-app plan must exit 2, got $migrate_status"
    case "$migrate_output" in
      *"would perform this transaction:"*) ;;
      *) fail "migrate-to-app printed no plan" ;;
    esac
    # The Burrito prepend is what makes this stage mean anything: the plan has
    # to name the unpacked release's own launcher among the `fermix` binaries
    # on PATH. Without it the probe would pass vacuously.
    path_line="$(printf '%s\n' "$migrate_output" | grep -F 'on PATH:' || true)"
    case "$path_line" in
      *"/.burrito/"*) ;;
      *) fail "the migrate-to-app plan did not name the unpacked release's own launcher on PATH: ${path_line:-no PATH line}" ;;
    esac
    ;;
  *)
    fail "unhandled standalone target in the migrate-to-app gate: $target"
    ;;
esac

# ── the packaged macOS spawn shim ───────────────────────────────────────────
disclaim=""
while IFS= read -r -d '' candidate; do
  disclaim="$candidate"
  break
# The unpacked release names each application directory with its version
# (lib/fermix_nif-<version>/priv), which is not the source tree's
# apps/fermix_nif/priv; a pattern written to the source layout matched no
# release at all.
done < <(find "$home" -type f -path '*/fermix_nif-*/priv/disclaim' -print0)

[ -n "$disclaim" ] || fail "packaged disclaim shim not found in the isolated smoke home"
[ -x "$disclaim" ] || fail "packaged disclaim shim is not executable"

if ! check_output="$("$disclaim" --check 2>&1)"; then
  printf '%s\n' "$check_output" >&2
  fail "packaged disclaim shim self-check failed"
fi
printf '%s\n' "$check_output"

# ── the packaged accessory serial helper (M91) ──────────────────────────────
# It ships beside the shim in every macOS payload. Its self-check is its own
# usage refusal (exit 64): run with no command it opens no device and lists
# no port, so the gate touches no serial hardware on the build machine.
serial_helper=""
while IFS= read -r -d '' candidate; do
  serial_helper="$candidate"
  break
done < <(find "$home" -type f -path '*/fermix_nif-*/priv/fermix_serial' -print0)

[ -n "$serial_helper" ] || fail "packaged accessory serial helper not found in the isolated smoke home"
[ -x "$serial_helper" ] || fail "packaged accessory serial helper is not executable"

set +e
serial_output="$("$serial_helper" --help 2>&1)"
serial_status=$?
set -e
case "$serial_status:$serial_output" in
  "64:fermix_serial: usage:"*) printf '%s\n' "$serial_output" ;;
  *)
    printf '%s\n' "$serial_output" >&2
    fail "packaged accessory serial helper self-check failed (exit $serial_status; expected its usage and exit 64)"
    ;;
esac
