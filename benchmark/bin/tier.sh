#!/usr/bin/env bash
#
# The live eval tiers — one definition of what each one runs.
#
# Why a script and not a Makefile recipe: the runners answer with distinct exit
# codes and every caller classifies on them. run_capability.py: 0 valid+green ·
# 1 its own record or its invocation's could not be written (no verdict) ·
# 2 refused selection · 3 preconditions · 4 measurement invalid or no route ·
# 5 valid and recorded, release gate RED. run_eval.py: 0 green · 1 gates red ·
# 4 measurement invalid. GNU make reports ANY recipe failure as exit 2, so a
# tier invoked through make can never tell a red release gate from a missing
# measurement — the exact distinction those codes exist to carry. This script
# `exec`s the runner, so the runner's exit code IS the caller's.
#
# `make <tier>` is a thin alias for this script; .github/workflows/eval-box.yml
# and scripts/vultr-box.sh call it directly, because they publish or classify
# the code.
#
#   bin/tier.sh <tier>            run the tier (execs the runner)
#   bin/tier.sh --print <tier>    print the argv it would exec, one per line,
#                                 and exit 0 — the test seam (bin/test_tier.py),
#                                 never a second execution path. Judged tiers
#                                 first print where the judge's ANTHROPIC_API_KEY
#                                 comes from, never its value.
#   bin/tier.sh <capability tier> --invocation-id ID --component NAME --run-id RUN
#                                 the run as one component of an invocation its
#                                 wrapper owns (`capability-daemon.sh run`), at the
#                                 run id the wrapper reserved: passed through to the
#                                 runner, which refuses (exit 2) a place that is not
#                                 whole, well formed, reserved and started. Without
#                                 them a capability run is a direct run, the one
#                                 component of an invocation of its own, which the
#                                 runner closes with its own exit code and exits
#                                 with unchanged; exit 1 leaves it open.
#   bin/tier.sh [--print] --check <capability tier>
#                                 that tier's own command in its preconditions-only
#                                 mode (the runner's --check), after the same judge
#                                 key resolution and stderr line as its run, so the
#                                 check sees what the run would: what the release
#                                 wrapper's preflight runs for each component it will
#                                 sweep. A planning command, it takes no place.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

TIERS="regression|behavioral-isolated|capability|capability-judged|capability-readonly|capability-private"

usage() {
  printf 'usage: %s [--print] [--check] <%s> [--invocation-id ID --component NAME --run-id RUN]\n' \
    "$(basename "${BASH_SOURCE[0]}")" "$TIERS" >&2
}

# The Claude judge's credential (judge.backend in config.yaml and
# behavioral_config.yaml): ANTHROPIC_API_KEY if exported (the CI eval box feeds it
# from the ANTHROPIC_API_KEY repository secret, the candidate daemon's own key),
# else the daemon's configured Anthropic key from the macOS keychain (the entry
# `@keyring` resolves to), so judged targets need no separate setup. When neither
# answers nothing is exported and the SDK resolves a profile on its own (an `ant
# auth login` profile); the runner's judge precondition refuses the run with a
# sentence when nothing resolves.
#
# That entry is named by the dev home's profile, as the engine names it
# (`SecretWriter.scoped_prefix/1`): `fermix:<profile>:ANTHROPIC_API_KEY` for a
# named profile, `fermix:ANTHROPIC_API_KEY` for the default one (no profile, or
# "general"). The eval daemon keeps that profile (seed_capability_home.py), so the
# judge signs in with the key of the daemon it judges.
dev_profile() {
  local config="$HOME/.fermix-dev/config.toml"
  [ -f "$config" ] || return 0
  awk '
    /^\[/ { core = ($0 ~ /^\[fermix_core\][[:space:]]*(#.*)?$/); next }
    core && /^[[:space:]]*profile[[:space:]]*=/ {
      sub(/^[^=]*=[[:space:]]*"/, ""); sub(/".*$/, ""); print; exit
    }' "$config"
}
judge_keychain_item() {
  local profile
  profile="$(dev_profile)"
  case "$profile" in
    "" | general) printf 'fermix:ANTHROPIC_API_KEY' ;;
    *) printf 'fermix:%s:ANTHROPIC_API_KEY' "$profile" ;;
  esac
}
JUDGE_KEYCHAIN_ITEM="$(judge_keychain_item)"
judge_keychain_key() {
  security find-generic-password -s "$JUDGE_KEYCHAIN_ITEM" -a fermix -w 2>/dev/null || true
}

# An attestation is a human claim about the environment, so only an explicit
# grant word counts; anything else (including empty and unset) withholds it.
attest() {
  case "${1:-}" in
    1|true|yes) printf '%s' "$2" ;;
  esac
}

print_only=0
if [ "${1:-}" = "--print" ]; then
  print_only=1
  shift
fi
check_only=0
if [ "${1:-}" = "--check" ]; then
  check_only=1
  shift
fi
[ $# -ge 1 ] || { usage; exit 2; }
tier="$1"
shift
# A capability run's place in its invocation, and nothing else, may follow the tier.
place=()
while [ $# -gt 0 ]; do
  case "$1" in
    --invocation-id | --component | --run-id)
      [ $# -ge 2 ] || { usage; exit 2; }
      place+=("$1" "$2")
      shift 2 ;;
    *)
      usage; exit 2 ;;
  esac
done
case "$tier" in
  capability*) ;;
  *) if [ ${#place[@]} -ne 0 ] || [ "$check_only" -eq 1 ]; then usage; exit 2; fi ;;
esac
if [ "$check_only" -eq 1 ] && [ ${#place[@]} -ne 0 ]; then
  printf 'tier.sh: --check is a planning command and belongs to no invocation: %s\n' \
    'it takes no --invocation-id, --component or --run-id' >&2
  exit 2
fi

judged=0
case "$tier" in
  regression)
    judged=1
    cmd=(uv run bin/run_eval.py --tag host-safe-core --judge --fail-retries 2) ;;
  behavioral-isolated)
    judged=1
    # --reset-home: a `state:` case (job_auto_heal) or a phone case runs only with it,
    # each attempt from the snapshot of the home `capability-daemon.sh up` started.
    cmd=(uv run bin/run_eval.py --profile isolated_mutation --all --judge --fail-retries 2
         --confirm-daemon-isolated --confirm-isolated-env --reset-home) ;;
  capability)
    cmd=(uv run bin/run_capability.py --trials 5)
    for flag in \
      "$(attest "${CONFIRM_DAEMON_ISOLATED:-}" --confirm-daemon-isolated)" \
      "$(attest "${CONFIRM_ISOLATED_ENV:-}" --confirm-isolated-env)" \
      "$(attest "${CONFIRM_COST:-}" --confirm-cost)"; do
      if [ -n "$flag" ]; then cmd+=("$flag"); fi
    done ;;
  capability-judged)
    # --threshold 0.5 is the bar response_quality.yaml documents for this axis: a
    # fractional taste score binarized at 1.0 makes pass^k meaningless, not strict.
    judged=1
    cmd=(uv run bin/run_capability.py --suite cap_response_quality --trials 5 --judge --threshold 0.5) ;;
  capability-readonly)
    cmd=(uv run bin/run_capability.py --trials 5 --suite cap_web_research --suite cap_web_app) ;;
  capability-private)
    # The private holdout (config private_suites.dir): the scored real-use tier. Its
    # editing and drafting tasks are judge-graded, so the judge key is resolved too.
    judged=1
    cmd=(uv run bin/run_capability.py --private --trials 5 --judge)
    for flag in \
      "$(attest "${CONFIRM_DAEMON_ISOLATED:-}" --confirm-daemon-isolated)" \
      "$(attest "${CONFIRM_ISOLATED_ENV:-}" --confirm-isolated-env)" \
      "$(attest "${CONFIRM_COST:-}" --confirm-cost)"; do
      if [ -n "$flag" ]; then cmd+=("$flag"); fi
    done ;;
  *)
    usage; exit 2 ;;
esac
cmd+=(${place[@]+"${place[@]}"})
if [ "$check_only" -eq 1 ]; then cmd+=(--check); fi

judge_source=""
if [ "$judged" -eq 1 ]; then
  if [ -n "${ANTHROPIC_API_KEY:-}" ]; then
    judge_source="<environment>"
  else
    keychain_key="$(judge_keychain_key)"
    if [ -n "$keychain_key" ]; then
      ANTHROPIC_API_KEY="$keychain_key"
      export ANTHROPIC_API_KEY
      judge_source="<keychain $JUDGE_KEYCHAIN_ITEM>"
    else
      judge_source="<unset>"
    fi
    unset keychain_key
  fi
fi

if [ "$print_only" -eq 1 ]; then
  if [ -n "$judge_source" ]; then
    printf 'ANTHROPIC_API_KEY=%s\n' "$judge_source"
  fi
  printf '%s\n' "${cmd[@]}"
  exit 0
fi

case "$judge_source" in
  "") ;;
  "<unset>")
    printf 'tier.sh: no ANTHROPIC_API_KEY in the environment or the keychain item %s; the judge signs in with an `ant auth login` profile, or the runner refuses the judged run\n' \
      "$JUDGE_KEYCHAIN_ITEM" >&2 ;;
  *)
    printf 'tier.sh: the judge signs in with ANTHROPIC_API_KEY from %s\n' "$judge_source" >&2 ;;
esac

exec "${cmd[@]}"
