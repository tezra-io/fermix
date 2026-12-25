#!/usr/bin/env bash
#
# Disposable capability-eval daemon lifecycle.
#
# Automates the manual setup in benchmark/README.md §3: seeds a throwaway
# FERMIX_HOME, starts a daemon that scores the ~/.fermix-dev primary model in a
# strict sandbox, waits for readiness, and tears it down. It never touches the
# operator's live ~/.fermix or ~/.fermix-dev daemon (different home => different
# control socket; --no-web => no shared port).
#
#   capability-daemon.sh up        seed (config; with --cues the cue watchers too) + snapshot
#                                  the seeded state + start the keeper, which starts the
#                                  daemon + wait ready; a fresh up starts a new daemon.log.
#                                  Up is a keeper that answers and a daemon that does: with
#                                  both, up says "already up" (exit 0); with anything else
#                                  of an earlier up running (a keeper whose daemon exited,
#                                  a daemon without its keeper, one started by hand) it
#                                  refuses (exit 3) with what clears it
#   capability-daemon.sh down      stop the keeper (it stops its daemon) + clean the sockets
#   capability-daemon.sh reset     ask the keeper to stop its daemon, restore the snapshot
#                                  `up` took and start the daemon again with `up`'s
#                                  environment, so the next attempt starts from the seeded
#                                  world (run_eval.py --reset-home calls it before each one,
#                                  and run_capability.py once before a run on the disposable
#                                  home reads what it is planned on, then before every trial
#                                  of it, the first included)
#   capability-daemon.sh check     ask whether a reset would be carried out; changes nothing
#   capability-daemon.sh run       the release command: sync the private suites, up, the
#                                  preflight, the public sweep, the private sweep, then down
#                                  for what it started, as one recorded invocation (below)
#
# `run`'s preflight checks each component it will sweep, in sweep order (public, then
# private), as that sweep will run: `tier.sh --check` on its tier, with the sweep's own
# environment, so the runner's own --check sees what the sweep would (the eval home's
# isolation settings, the trace store and the daemon reachable, and the judge's credential
# for the judged private tier, resolved where tier.sh resolves it). The first check that fails
# ends the run before either sweep spends anything, with that check's code. A run with
# the private component left out (CAPABILITY_PRIVATE=0) checks no judge.
#
# `up`, `down` and `run` each own the home while they act: a lock on <home>/owner.lock,
# held on this shell's descriptor 9 and released when the shell exits on any path
# (eval_home_state.py). A second one for the same home is refused (exit 3) before it
# reads or changes anything there, so two never seed, snapshot, start or stop one home
# at once. The keeper `up` leaves running never holds it; `reset` and `check` (the
# runners call `reset` mid-sweep) only ask that keeper and take no lock.
#
# `run` owns an invocation (evallib/run_record.py), recorded through
# bin/invocation_record.py at <reports>/capability/invocations/<id>/invocation.json.
# Before any setup it reserves the invocation, a run id for each requested component
# (public, then private; both required) and CAPABILITY_PRIVATE=0 as the private
# component's opt-out, which labels the verdict public-only. It records each
# component's start and end, with the runner's original exit code beside what that
# run's own record says, and hands each runner its place through tier.sh. Its EXIT
# trap stops only what this invocation started (a daemon found already up, or a home
# `up` refused, is another owner's and keeps running), then closes the record on every
# path the shell still runs: what never started is refused at the stage the
# invocation stopped in (home_owner, private_sync, daemon_up, preflight), with that
# stage's status; the teardown result is kept beside the results. `run` exits with
# the code the record concludes, so the two always say the same thing. Each required
# component gives its own code, the exit its run recorded and its runner exited with,
# where the runner documents that code for the way it ended: 0 or 5 finished, 4
# invalid, 3 or 4 interrupted, 2 or 3 refused (a stage before any sweep that failed gives 3,
# or 2 when it refused). A component without one gives 4: a runner that died or could
# not write its record, a run that does not verify or recorded no exit, a runner exit
# that disagrees with its run, one still running when the invocation ended. The parent
# takes the first of 4, 3, 2, 5 among them, else 0:
#   4 a required component invalid (no route served its sweep among them),
#     interrupted on an abort (a trial's seeded state it could not restore once a trial
#     had finished among them), or without a code of its own
#   3 preconditions: a stage before any sweep failed (sync, up, preflight, another
#     owner), a runner's own exit 3 (unmet preconditions, a judge it could not use, a
#     trial's seeded state it could not restore before any trial had finished), or a
#     teardown that failed after a green run
#   2 a runner refused its selection or arguments
#   5 every required component measured, a release gate red
#   0 every required component measured, every gate green (a soft axis has none),
#     the teardown clean
# A teardown that fails keeps any other code, and the invocation is then never
# complete. The release verdict (pass | red) is what was measured, given only when
# every required component finished on 0 or 5 with a gate, a failed teardown beside
# it. A run whose record could not be written exits 1.
# An interrupt, hangup or TERM ends `run` through the same close, once the command it
# was waiting on has ended. A SIGKILL runs no trap: the invocation stays open and
# reads as unfinished.
#
# Only the keeper `up` started (bin/eval_daemon_keeper.py) ever starts, stops or restores
# the daemon after `up`: it holds the daemon's environment, as this script built it, in
# its own memory (handed over a pipe, never a file), and the id of `up`'s snapshot.
# `reset` and `check` exit 3, with the reason and what to do from there, and replace
# nothing when no such keeper runs for the home (a daemon started by hand, say), when a
# daemon it did not start answers the home, when the snapshot was taken again since its
# `up`, or (FERMIX_CAP_PROJECT set) when the daemon does not export to the store and
# project the run reads.
#
# The trace store is the one the capability runners read, resolved by their own rule
# (bin/trace_backend.py): EVAL_TRACE_BACKEND when set, else config.yaml `traces.backend`,
# else opik; an empty or unknown value is refused (exit 2) before anything is touched. `up`
# starts the daemon with that store's switch and FERMIX_CAP_PROJECT as its project
# (FERMIX_OPIK_ENABLED=1 FERMIX_OPIK_PROJECT, or FERMIX_ARIZE_PHOENIX_ENABLED=1
# FERMIX_ARIZE_PHOENIX_PROJECT), never with a switch the caller's environment carries;
# `run` hands its runners the same store and project (OPIK_PROJECT or
# ARIZE_PHOENIX_PROJECT).
#
# Override the home with FERMIX_CAP_HOME (leaf must contain 'eval' or 'e2e'; reset
# refuses any other home before it stops or touches anything: eval_home_state.py).
# CI knobs: FERMIX_CAP_PROJECT overrides the trace project; FERMIX_CAP_SEED_ARGS
# passes extra flags to seed_capability_home.py (e.g. the explicit --provider/
# --model CI mode, or --cues for the cue suites); FERMIX_CAP_TRACES=0 starts the daemon
# with no trace export (macOS smoke boxes have no trace store).
#
# The seed records the runners' fixture-server port in
# eval-fixtures/fixture_server.json, and the daemon starts with
# FERMIX_EVAL_FIXTURE_ORIGIN=http://127.0.0.1:<that port>, the one origin a dev
# build's web_fetch reads past its private-address guard, and where a dev build's
# phone calls go (the runners' simulated endpoint of the home's phone engine,
# GPT-Live or Grok, the latter's phone helper the simulated one). A home without that
# manifest starts the daemon with the variable removed, inherited or not, so its
# web_fetch refuses loopback as every other Fermix does.
set -euo pipefail

HOME_DIR="${FERMIX_CAP_HOME:-$HOME/.fermix-capability-eval}"
PROJECT="${FERMIX_CAP_PROJECT:-fermix-capability-eval}"
BIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"      # benchmark/bin
BENCH="$(cd "$BIN_DIR/.." && pwd)"                            # benchmark
REPO_ROOT="$(cd "$BENCH/.." && pwd)"                          # umbrella root
# The store the capability runners read, by their own rule; refused (exit 2, the reason
# on stderr) as they refuse it.
BACKEND="$("$BIN_DIR/trace_backend.py" "$BENCH/config.yaml")" || exit 2
PIDFILE="$HOME_DIR/daemon.pid"
KEEPER_PIDFILE="$HOME_DIR/keeper.pid"
KEEPER="$BIN_DIR/eval_daemon_keeper.py"
LOGFILE="$HOME_DIR/daemon.log"
READY_TIMEOUT="${READY_TIMEOUT:-90}"
REFUSED=3
# `run`'s own: its invocation's id once reserved, the stage it is in until its sweeps
# start, and whether this invocation started the daemon (only then does it stop it).
# Lowercase, as no name above is: an assignment to a name the caller exported changes
# what the daemon is started with, and systemd exports INVOCATION_ID to every process
# of a service it starts (the Linux eval box's runner is one).
invocation_id=""
stage=""
acquired=0

FIXTURE_MANIFEST="$HOME_DIR/eval-fixtures/fixture_server.json"
PHONE_MANIFEST="$HOME_DIR/eval-fixtures/paired_phone.json"

log() { printf '\033[36m[cap-daemon]\033[0m %s\n' "$*" >&2; }

# Every step of `run`'s invocation record, through its one writer: no JSON here.
record() { "$BIN_DIR/invocation_record.py" "$@"; }

# Take the home's owner lock on descriptor 9 for the rest of this shell (above).
own_home() {
  local lock
  lock="$("$BIN_DIR/eval_home_state.py" lockfile "$HOME_DIR")" || return "$REFUSED"
  exec 9>>"$lock"
  "$BIN_DIR/eval_home_state.py" own "$HOME_DIR" 9 || return "$REFUSED"
}

seed() {
  log "seeding disposable home $HOME_DIR"
  local -a seed_args=()
  if [ -n "${FERMIX_CAP_SEED_ARGS:-}" ]; then
    read -r -a seed_args <<<"$FERMIX_CAP_SEED_ARGS"
  fi
  "$BIN_DIR/seed_capability_home.py" "$HOME_DIR" ${seed_args[@]+"${seed_args[@]}"}
}

up() {
  # Up means a keeper answers AND its daemon does. Anything else of an earlier up (a
  # keeper whose daemon exited, a daemon whose keeper is gone, one started by hand) is
  # refused with what clears it; only a home where nothing runs is seeded and started.
  local found=0
  "$KEEPER" ask check "$HOME_DIR" --for-up \
    ${FERMIX_CAP_PROJECT:+--backend "$BACKEND" --project "$FERMIX_CAP_PROJECT"} || found=$?
  case "$found" in
    0) log "daemon already up (keeper pid $(cat "$KEEPER_PIDFILE"))"; return 0 ;;
    4) acquired=1 ;;
    *) log "nothing was seeded or started (the reason and what to do are above)"
       return "$REFUSED" ;;
  esac
  seed
  rm -f "$HOME_DIR/daemon.sock"                    # nothing answers on it: stale
  log "compiling once so the readiness window stays tight"
  ( cd "$REPO_ROOT" && mix compile >/dev/null )
  # With --cues (FERMIX_CAP_SEED_ARGS) the cue suites' watchers and tasks are
  # memory.db rows, made through the product's own calls while the daemon is
  # still down (the only writer). Without it the seeder left no cue manifest and
  # the cue suites are held out as not evaluated.
  if [ -f "$HOME_DIR/eval-fixtures/cues.json" ]; then
    log "seeding the cue watchers and tasks (--cues)"
    ( cd "$REPO_ROOT" && FERMIX_HOME="$HOME_DIR" \
        mix run --no-start --no-compile benchmark/bin/seed_cues.exs )
  fi
  # With --computers, the computers suite's history notes are memory.db rows,
  # written the same way (M97 §8.4).
  if [ -f "$HOME_DIR/eval-fixtures/computers.json" ]; then
    log "seeding the computers' history notes (--computers)"
    ( cd "$REPO_ROOT" && FERMIX_HOME="$HOME_DIR" \
        mix run --no-start --no-compile benchmark/bin/seed_history.exs )
  fi
  if [ -f "$HOME_DIR/eval-fixtures/coding-projects.json" ]; then
    log "seeding the coding projects (--coding-projects)"
    ( cd "$REPO_ROOT" && FERMIX_HOME="$HOME_DIR" \
        mix run --no-start --no-compile benchmark/bin/seed_coding_projects.exs )
  fi
  # The world every `reset` puts back, taken while the daemon is still down.
  log "snapshotting the seeded state"
  "$BIN_DIR/eval_home_state.py" snapshot "$HOME_DIR"
  start_keeper
  # With --paired-phone the daemon's phone listener comes up after its control
  # socket answers; up is done once the seeded phone could connect to it.
  if [ -f "$PHONE_MANIFEST" ]; then
    log "waiting for the phone listener (--paired-phone)"
    if ! phone_listener_ready; then
      log "the daemon starts its phone listener only once the home's setup is finished: a"
      log "provider with no credentials (keyless ollama with no base_url among them) holds"
      log "it; its mobile_status names a hold or a refusal"
      return 1
    fi
  fi
}

# Whether the phone listener the paired-phone manifest names answers /healthz with
# the seeded certificate, asked by the drive's own check (evallib.phone_drive).
phone_listener_ready() {
  ( cd "$BIN_DIR" && uv run --no-project python -c '
import sys
from evallib.phone_drive import PhoneDriveError, await_listener, load_manifest
try:
    manifest = load_manifest(sys.argv[1])
except PhoneDriveError as exc:
    sys.exit(f"capability-daemon: {exc}")
problem = await_listener(manifest, float(sys.argv[2]))
if problem:
    sys.exit(f"capability-daemon: {problem}")
host, port = manifest["host"], manifest["port"]
print(f"phone listener ready on {host}:{port}")
' "$HOME_DIR" "$READY_TIMEOUT" ) >&2
}

# The origin the manifest names, read by the runners' own reader of it
# (evallib.fixture_server.home_port), so the daemon and the runners never
# disagree on the port; a manifest it refuses stops the start.
fixture_origin() {
  ( cd "$BIN_DIR" && uv run --no-project python -c '
import sys
from evallib.fixture_server import ServerError, home_port
try:
    print(f"http://127.0.0.1:{home_port(sys.argv[1])}")
except ServerError as exc:
    sys.exit(f"capability-daemon: {exc}")
' "$HOME_DIR" )
}

# The environment variable the phone seed's key is, read from its manifest
# (`api_key_env`), so the seed's one engine-to-key table is the only one.
phone_key_env() {
  ( cd "$BIN_DIR" && uv run --no-project python -c '
import json, re, sys
try:
    with open(sys.argv[1], encoding="utf-8") as fh:
        name = json.load(fh).get("api_key_env")
except (OSError, ValueError) as exc:
    sys.exit(f"capability-daemon: cannot read the phone manifest {sys.argv[1]}: {exc}")
if not isinstance(name, str) or not re.fullmatch(r"[A-Z][A-Z0-9_]*_API_KEY", name):
    sys.exit(f"capability-daemon: the phone manifest {sys.argv[1]} names no api_key_env; "
             "reseed the home with --phone-calls")
print(name)
' "$HOME_DIR/eval-fixtures/phone_calls.json" )
}

start_keeper() {
  # Keep channels running (--no-web/--no-realtime only): the CLI-ask turn queue
  # is FermixChannels.Gateway.Queue, so --no-channels would break every turn. No
  # channel is configured in the seeded home, so no bot adapters actually poll.
  # The environment built here is the daemon's for its whole life: the keeper gets it,
  # starts the daemon with it, and starts it with it again on every reset. A fresh up
  # starts a new log; the keeper marks each start in it and appends.
  log "starting disposable daemon (no web/realtime); log: $LOGFILE"
  # The daemon exports to the store the runners read, under the run's project, or
  # nowhere with FERMIX_CAP_TRACES=0; a switch in the caller's environment never reaches
  # it (`env -u` below drops each first).
  local -a trace_env=()
  if [ "${FERMIX_CAP_TRACES:-1}" != "0" ]; then
    case "$BACKEND" in
      opik) trace_env=(FERMIX_OPIK_ENABLED=1 FERMIX_OPIK_PROJECT="$PROJECT") ;;
      arize_phoenix) trace_env=(FERMIX_ARIZE_PHOENIX_ENABLED=1
                                FERMIX_ARIZE_PHOENIX_PROJECT="$PROJECT") ;;
    esac
  fi
  # The fixture origin only from this home's manifest; never one the caller's
  # environment carries (`env -u` below drops it first).
  local -a fixture_env=()
  if [ -f "$FIXTURE_MANIFEST" ]; then
    local origin
    origin="$(fixture_origin)" || return 1
    fixture_env=(FERMIX_EVAL_FIXTURE_ORIGIN="$origin")
    log "web_fetch may read the fixture origin $origin"
  fi
  # With --cues the seeder leaves a stub `codex` in eval-bin for the follow-up
  # cases, and with --coding-signed-out a stub `claude` that fails every run as
  # signed out; first on the daemon's PATH, each is the CLI the daemon finds at boot.
  local daemon_path="$PATH"
  if [ -x "$HOME_DIR/eval-bin/codex" ] || [ -x "$HOME_DIR/eval-bin/claude" ]; then
    daemon_path="$HOME_DIR/eval-bin:$PATH"
  fi
  # With --phone-calls the phone engine's key (OpenAI's for GPT-Live, SpaceXAI's
  # for Grok) is the invented one the seed stored; that variable in the caller's
  # environment would overlay it at boot (config/runtime.exs), so that home's
  # daemon starts without it.
  local -a drop_env=(-u FERMIX_EVAL_FIXTURE_ORIGIN -u EVAL_KEEPER_ENV_END
    -u FERMIX_OPIK_ENABLED -u FERMIX_OPIK_PROJECT
    -u FERMIX_ARIZE_PHOENIX_ENABLED -u FERMIX_ARIZE_PHOENIX_PROJECT)
  if [ -f "$HOME_DIR/eval-fixtures/phone_calls.json" ]; then
    if [ ! -f "$FIXTURE_MANIFEST" ]; then
      log "refusing to start: phone calls are on but $FIXTURE_MANIFEST is missing, so the"
      log "daemon's calls would not reach the simulated endpoint; reseed the home"
      return 1
    fi
    local key_env
    key_env="$(phone_key_env)" || return 1
    drop_env+=(-u "$key_env")
    log "phone calls on: the daemon's $key_env is the seed's invented one, and its calls reach the fixture origin only"
  fi
  local -a daemon_env=("${drop_env[@]}"
    PATH="$daemon_path"
    FERMIX_HOME="$HOME_DIR"
    ${trace_env[@]+"${trace_env[@]}"}
    FERMIX_BROWSER_HEADLESS=1
    ${fixture_env[@]+"${fixture_env[@]}"})
  : >"$LOGFILE"
  # The keeper gets the daemon's environment on stdin, exactly as `env` builds it here
  # (`env -0`, through a pipe, then the EVAL_KEEPER_ENV_END entry it refuses a hand-over
  # without), and starts the daemon with that alone: never with its own, to which its
  # interpreter adds (uv run's venv, CPython's locale coercion). It outlives this shell,
  # so it never inherits the home's owner lock (descriptor 9).
  ( cd "$REPO_ROOT" && { env "${daemon_env[@]}" env -0; printf 'EVAL_KEEPER_ENV_END=1\0'; } \
      | exec "$KEEPER" serve "$HOME_DIR" --cwd "$REPO_ROOT" --ready-timeout "$READY_TIMEOUT" \
          -- mix fermix.dev --no-web --no-realtime ) >>"$LOGFILE" 2>&1 9>&- &
  local launcher=$!
  disown %% 2>/dev/null || true   # survive this shell exiting (up leaves it running)
  log "waiting for the daemon to answer its control socket (up to ${READY_TIMEOUT}s)"
  if ! "$KEEPER" ask check "$HOME_DIR" --wait-for "$launcher"; then
    log "daemon did not come up — last log lines:"
    tail -n 20 "$LOGFILE" >&2 || true
    return 1
  fi
  log "daemon ready (pid $(cat "$PIDFILE"))"
}

# Stop the process a pidfile names: SIGTERM, then SIGKILL after $2 seconds.
stop_pidfile() {
  local pidfile="$1" grace="$2" pid i
  [ -f "$pidfile" ] || return 0
  pid="$(cat "$pidfile")"
  if kill -0 "$pid" 2>/dev/null; then
    kill -TERM "$pid" 2>/dev/null || true
    for ((i = 0; i < grace * 5; i++)); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.2
    done
    if kill -0 "$pid" 2>/dev/null; then
      log "pid $pid still alive after SIGTERM — SIGKILL"
      kill -KILL "$pid" 2>/dev/null || true
    fi
  fi
  rm -f "$pidfile"
}

down() {
  # The keeper first (it lists what its daemon runs, stops it, waiting 15 s for it and 5 s
  # after a SIGKILL, then ends what that left running: 44 s at most), then a daemon a
  # keeper killed outright left behind. The control socket goes only once nothing answers
  # on it: a daemon this script did not start keeps its socket, and with it the probe
  # every snapshot, restore and seed asks before it replaces anything.
  log "stopping the keeper and its daemon"
  stop_pidfile "$KEEPER_PIDFILE" 50
  stop_pidfile "$PIDFILE" 15
  rm -f "$HOME_DIR/keeper.sock"
  # Whatever answers the control socket now, whoever started it (the keeper asks it).
  local pid found=0
  pid="$("$KEEPER" answering "$HOME_DIR")" || found=$?
  case "$found" in
    0) log "a daemon this script did not start still answers for $HOME_DIR (pid $pid):"
       log "left it and its socket alone; stop it (kill $pid), then run down again"
       return "$REFUSED" ;;
    4) ;;
    *) log "a daemon this script did not start still answers for $HOME_DIR (above): left"
       log "it and its socket alone; find it (lsof $HOME_DIR/daemon.sock), stop it, then run down again"
       return "$REFUSED" ;;
  esac
  rm -f "$HOME_DIR/daemon.sock"
  log "stopped"
}

# The disposable-home guard and the snapshot's presence first, then the keeper `up`
# started answers: it refuses (exit 3, the reason on stderr) before it stops anything.
ask_keeper() {
  "$BIN_DIR/eval_home_state.py" check "$HOME_DIR" >/dev/null || return "$REFUSED"
  "$KEEPER" ask "$1" "$HOME_DIR" \
    ${FERMIX_CAP_PROJECT:+--backend "$BACKEND" --project "$FERMIX_CAP_PROJECT"}
}

reset() {
  log "asking the keeper to restore the seeded state and restart the daemon"
  ask_keeper reset
}

check() { ask_keeper check; }

# The EXIT trap of `run`, on every path its shell still runs: stop only what this
# invocation started, then close its record with the stage it stopped in, the shell's
# status there and the teardown's result, and exit with the code the record concludes.
teardown() {
  local status=$? down_exit="" code
  trap - EXIT
  trap '' HUP INT TERM       # the close is bounded and runs to its end
  if [ "$acquired" = 1 ]; then
    down_exit=0
    down || down_exit=$?
    if [ "$down_exit" != 0 ]; then
      log "down exited $down_exit (its reason above): the teardown failed, so this run is not a complete success"
    fi
  else
    log "this invocation started no daemon, so it stops none"
  fi
  if [ -z "$invocation_id" ]; then
    log "no invocation was reserved (its record could not be written, above): nothing was started"
    exit 1
  fi
  code="$(record close "$invocation_id" ${stage:+--stopped-at "$stage"} --status "$status" \
    ${down_exit:+--down-exit "$down_exit"})" || exit 1
  exit "$code"
}

# The tier a component's sweep runs: the one mapping, for its check and its sweep.
component_tier() {
  case "$1" in
    public) printf 'capability' ;;
    private) printf 'capability-private' ;;
    *) log "no tier runs the component $1"; return 2 ;;
  esac
}

# tier.sh as a sweep runs it: from benchmark/, against the disposable home, the trace
# store its daemon exports to and its project, every attestation granted. A component's
# check runs through it too, so it sees the environment its sweep will, the judge's key
# resolved the same way.
tier_as_swept() {
  local project_env
  case "$BACKEND" in
    opik) project_env=OPIK_PROJECT ;;
    arize_phoenix) project_env=ARIZE_PHOENIX_PROJECT ;;
  esac
  ( cd "$BENCH" && env FERMIX_EVAL_HOME="$HOME_DIR" EVAL_TRACE_BACKEND="$BACKEND" \
      "$project_env=$PROJECT" CONFIRM_DAEMON_ISOLATED=1 CONFIRM_ISOLATED_ENV=1 CONFIRM_COST=1 \
      "$BIN_DIR/tier.sh" "$@" )
}

# Each component to be swept, in sweep order, checked as its sweep will run it
# (tier.sh --check, the runner's own --check) before either sweep spends anything. The
# first check that fails ends the preflight with its code.
preflight() {
  local component tier result
  for component in "$@"; do
    tier="$(component_tier "$component")"
    log "checking the $component sweep's preconditions as it will run (tier.sh --check $tier)"
    result=0
    tier_as_swept --check "$tier" || result=$?
    if [ "$result" -ne 0 ]; then
      log "the $component sweep's preflight exited with code $result"
      return "$result"
    fi
  done
}

# One component's sweep: started in the record, run through tier.sh at the run id
# reserved for it, and ended with the runner's original exit code.
sweep() {
  local component="$1" tier run_id code=0
  tier="$(component_tier "$component")"
  run_id="$(record start "$invocation_id" "$component")"
  log "running the $component sweep against the disposable daemon (run $run_id)"
  tier_as_swept "$tier" --invocation-id "$invocation_id" --component "$component" \
    --run-id "$run_id" || code=$?
  log "$component runner exited with code $code (0=green, 1=its record failed, 2=selection, 3=preconditions, 4=invalid, 5=release gate red; any other: it died)"
  record end "$invocation_id" "$component" "$code"
}

run() {
  trap teardown EXIT
  # A signal ends the shell through `exit`, so the trap above closes the record and the
  # shell exits with its code, never as killed by the signal.
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  # The private holdout (config private_suites.dir) joins every local run: synced
  # before seeding so its skills are in the home, scored after the public sweep as its
  # own :private row. CAPABILITY_PRIVATE=0 leaves it out (e.g. no access to its repo),
  # recorded as the private component's opt-out.
  local -a components=(--component public --component private)
  if [ "${CAPABILITY_PRIVATE:-1}" = "0" ]; then
    components=(--component public --opt-out "private=CAPABILITY_PRIVATE=0")
  fi
  invocation_id="$(record reserve --purpose release --command "capability-daemon.sh run" \
    "${components[@]}")"
  stage=home_owner
  own_home
  local private_dir=""
  if [ "${CAPABILITY_PRIVATE:-1}" != "0" ]; then
    stage=private_sync
    log "syncing the private suites (CAPABILITY_PRIVATE=0 leaves them out)"
    if ! private_dir="$(cd "$BENCH" && uv run bin/private_suites.py sync)"; then
      log "private suite sync failed (reason above); nothing was started"
      return 3
    fi
    private_dir="${private_dir##*$'\n'}"     # the dir is the last line
    FERMIX_CAP_SEED_ARGS="${FERMIX_CAP_SEED_ARGS:-} --private-dir $private_dir"
  fi
  stage=daemon_up
  up
  local -a swept=(public)
  if [ -n "$private_dir" ]; then
    log "the private suites run from $private_dir"
    swept+=(private)
  fi
  stage=preflight
  preflight "${swept[@]}"
  stage=""
  local component
  for component in "${swept[@]}"; do
    sweep "$component"
  done
}

case "${1:-run}" in
  up)       own_home; up ;;
  down)     trap - EXIT; own_home; down ;;
  reset)    reset ;;
  check)    check ;;
  run)      run ;;
  *)        echo "usage: $(basename "$0") [up|down|reset|check|run]" >&2; exit 2 ;;
esac
