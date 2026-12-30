# Local development & testing

Internal reference for running Fermix from source on a dev machine. User-facing install
lives in README.md; contribution basics in CONTRIBUTING.md; design docs in `docs/design/`.

## The dev daemon (daily loop)

Run the full daemon from source — the dev equivalent of `fermix run`:

```bash
FERMIX_HOME=~/.fermix-dev FERMIX_OPIK_ENABLED=1 FERMIX_BROWSER_HEADLESS=0 \
COMPUX_DISCLAIMED=1 PORT=4130 mix fermix.dev
```

Foreground, one BEAM node (`fermix_core` + `fermix_channels` + `fermix_web`), one Ctrl-C
tears it down. Flags: `--no-channels`, `--no-web`, `--no-realtime` skip those subsystems.
Channels and Realtime are config-gated anyway — no Telegram token means no poller, and
neither absence aborts boot (the readiness banner reports both).

What each env var does (all optional):

| Variable | Effect |
|---|---|
| `FERMIX_HOME=~/.fermix-dev` | Dev home. Keeps the dev daemon fully separate from the live daemon's `~/.fermix` (config, memory.db, traces, sockets). |
| `PORT=4130` | Phoenix/webhook port (default 4030 — which the live daemon usually owns). Off the 403x range, so it never meets the live daemon's phone listener on 4031. |
| `FERMIX_OPIK_ENABLED=1` | Turns on trace export to Opik (`fermix_opik`). Dev turns land in the local Opik instance, correlated by session id. |
| `FERMIX_ARIZE_PHOENIX_ENABLED=1` | Turns on trace export to Arize Phoenix, beside or instead of Opik; with both set, every trace goes to both. See *Trace export* below. |
| `FERMIX_BROWSER_HEADLESS=0` | Forces the browser tool headful. `1` forces headless; unset auto-detects (headless only on Linux without a display). |
| `COMPUX_DISCLAIMED=1` | Tells the compux computer-use sidecar it is already disclaimed, so it skips its self-disclaim re-exec — a dev-machine convenience for unsigned local sidecars. |

Two-daemon reality on this machine: the **live** daemon (launchd service, `~/.fermix`,
port 4030, real Telegram, phone listener on 4031) and the **dev** daemon above
(`~/.fermix-dev`, port 4130, phone listener on 4131). The dev home sets its own phone
port in `~/.fermix-dev/config.toml`, so the two phone listeners never collide:

```toml
[fermix_channels.mobile]
port = 4131
```

Always confirm which home a trace or socket belongs to before reading it.

Setup UI: `http://127.0.0.1:4130/setup` is token-gated by design — the dev task prints
the tokenized URL at boot.

### Trace export

Each destination has its own switch in the daemon's environment, and both may
be on at once; each gets every trace on its own queue.

| Destination | Switch | Target (defaults) |
|---|---|---|
| Opik | `FERMIX_OPIK_ENABLED=1` | `FERMIX_OPIK_BASE_URL` (`http://localhost:5173/api`), `FERMIX_OPIK_PROJECT` |
| Arize Phoenix | `FERMIX_ARIZE_PHOENIX_ENABLED=1` | `FERMIX_ARIZE_PHOENIX_BASE_URL` (`http://localhost:6006`), `FERMIX_ARIZE_PHOENIX_PROJECT` |

Both projects default to the exporter's project name, `fermix-dev` for the dev
daemon (`config/dev.exs`); `FERMIX_OPIK_PROJECT` applies to Opik only. A local
Phoenix is one container answering at `http://localhost:6006`. Check a
destination before starting the daemon, and backfill old trace files into it:

```bash
mix opik.ping --destination arize_phoenix
mix opik.replay --dir ~/.fermix-dev/traces --destination arize_phoenix
```

`fermix doctor`'s `trace export` row shows each enabled destination with its
address and project.

## Tests and gates

Run everything from the umbrella **root** (per-app runs break on `runtime.exs`); scope
with paths:

```bash
scripts/dev/gate.py                                   # the gate before a push: the tree checks CI runs that one machine can, once, on the final tree
scripts/dev/gate.py --force                           # the same, even if this tree already passed
mix test                                              # full umbrella (hermetic — config/test.exs pins FERMIX_HOME)
mix test apps/fermix_core/test/fermix_core/management # one area
mix compile --warnings-as-errors && mix credo --strict && mix format --check-formatted
for t in scripts/release/test_*.py; do uv run "$t" || break; done  # release-script suite
for t in scripts/ci/test_*.py; do uv run "$t" || break; done  # CI-script suite
for t in scripts/dev/test_*.py; do uv run "$t" || break; done  # dev-script suite
make -C tla check                                     # TLA+ specs (Java 11+), reusing saved passes
uv run scripts/ci/stress_changed_tests.py --base origin/dev --log-dir /tmp/stress  # CI's stress step
uv run scripts/ci/flaky_report.py                    # tests CI flagged flaky, most often first
```

While working, run the tests you touched. Before a push, run `scripts/dev/gate.py` once on
the final tree: format, compile, credo, the release, CI and dev script suites and the TLA+
runner's tests, the benchmark harness tests and dry run, the whole suite, then the TLA+
specs. CI still owns the rest: the other platforms, the stress run, the suite's time
budget, the macOS Apple Maps helper check and the Linux Landlock proof, published-artifact
checksums and the release cross-compiles. A pass is remembered by the tree's content and
the toolchain, so a second run on the
same tree (after committing it, say) skips straight to the specs; never rerun the whole
suite to reconfirm it. Each test database starts as a copy of one migrated template
(`test/support/store_templates.ex`), so a broken migration fails before any test. The suite
runs through `scripts/ci/mix_test_retry.py`, as in CI: up to five failed tests rerun once by
exact name, and any that then pass are flagged ("Flaky test"). A flag is a bug to fix, never
a bound to raise. Write tests for a loaded runner from the start: AGENTS.md, *Tests under
load*.

## The packaged app engine (occasional — not the dev loop)

`fermix_app_engine` is the same daemon assembled as the plain release tree that ships
inside `Fermix.app`, stamped with the immutable `macos_app` identity. Build it only to
test the packaged form (release shape, management protocol against a prod tree,
app-managed behavior):

```bash
# Build (all-zero commit = local, non-publishable marker)
# BuildInfo recompiles itself when FERMIX_BUILD_* changes (__mix_recompile__?).
FERMIX_BUILD_ID=local-test \
FERMIX_BUILD_SOURCE_COMMIT=0000000000000000000000000000000000000000 \
FERMIX_BUILD_DISTRIBUTION=macos_app \
FERMIX_BUILD_TARGET=macos_aarch64 \
MIX_ENV=prod mix release fermix_app_engine --overwrite

# Run against a disposable home on a spare port
export FERMIX_HOME=$HOME/.fermix-apptest PORT=4530
_build/prod/rel/fermix_app_engine/bin/fermix_app_engine daemon
curl http://127.0.0.1:4530/health/live      # ok when up
curl http://127.0.0.1:4530/health/ready     # 503 until configured — correct
FERMIX_HOME=$HOME/.fermix-apptest uv run scripts/dev/engine_stop.py   # bin stop needs distribution, which is off
```

The identity lives in compile-time literals inside `_build/prod` only — dev and test
builds always carry `standalone`, so nothing needs reverting. The management wire
contract (frames, methods, fixtures) is `apps/fermix_core/priv/management/`.

To exercise the management plane without the macOS app, `scripts/dev/management_request.py`
negotiates the protocol version as the apps do, each request on its own connection: a
`hello` at version 1 learns the daemon's window (from `result.protocol`, or from a
`client_too_old` refusal's `details`), and the request goes at the window's
`maximum_version`, so a method whose minimum version is 2 is served. It prints only the
reply to that request:

```bash
FERMIX_HOME=$HOME/.fermix-apptest uv run scripts/dev/management_request.py hello
FERMIX_HOME=$HOME/.fermix-apptest uv run scripts/dev/management_request.py setup.session.create
FERMIX_HOME=$HOME/.fermix-apptest uv run scripts/dev/management_request.py doctor.start '{"scope":"local"}'
FERMIX_HOME=$HOME/.fermix-apptest uv run scripts/dev/management_request.py logs.query '{"limit":20}'
```

`setup.session.create` mints the one-use tokenized `/setup` URL (open it in a browser to
configure the engine — after that, `/health/ready` reports ready). `doctor.get` takes the
session id from `doctor.start`'s result. `lifecycle.commit` stops the daemon — that is
its job.

Release-grade build + smoke (requires a clean tree at a real commit):

```bash
FERMIX_BUILD_ID=<id> FERMIX_BUILD_SOURCE_COMMIT=$(git rev-parse HEAD) \
  scripts/release/build_app_engine.sh macos_aarch64 <out-dir> <version>
uv run scripts/release/verify_app_engine.py <archive> macos_aarch64 <version> $(git rev-parse HEAD) native
```

## Evals

Behavioral suites live in `benchmark/suites/` (vocabulary: `benchmark/suites/SCHEMA.md`;
`risk:` is mandatory on every scenario). Always finish authoring with a dry run — it
validates and plans without spending anything:

```bash
uv run benchmark/bin/run_eval.py --suite <name> --dry-run --judge <judge>
```

`make regression` runs the behavioral tier; `make capability-auto` the capability tier
(refuses non-sandboxable risks). The end-to-end tier (live Opik traces against the dev
daemon) runs through the `fermix-e2e-eval` skill.

## Where things live

- Dev traces: `~/.fermix-dev/traces/<date>/*.jsonl` — every run of the day shares the
  file; bucket by run window before counting anything.
- Daemon logs: `$FERMIX_HOME/logs/`; control socket: `$FERMIX_HOME/daemon.sock`;
  Realtime voice socket (when enabled): `$FERMIX_HOME/realtime.sock`.
- Telemetry rules: `docs/TELEMETRY_CONTRACT.md`. Realtime wire contract:
  `apps/fermix_core/priv/realtime/`. Management wire contract:
  `apps/fermix_core/priv/management/`.
