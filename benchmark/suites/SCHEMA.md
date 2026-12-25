# Eval suite schema

One YAML file per subsystem in `suites/`. The runner (`bin/run_eval.py`) loads,
validates (`--dry-run`), drives each case as a real turn, fetches the Opik trace,
and grades it. This file is the contract; `--dry-run` fails on any deviation.

## Top level

```yaml
suite: memory                 # required, unique, kebab/snake; matches --suite NAME
title: "Memory — store, recall, scopes"   # required, human title
description: >                 # optional, what this suite covers
  ...
risk: host_readonly             # required default execution profile
confirm_cost: false             # optional additive --confirm-cost requirement
abort_on_tool_error:            # optional; vendor error fragments that END the run
  - out_of_credits
requires: [cues]                # optional; what the eval home must be seeded with
defaults:                      # optional, merged into every case
  timeout_ms: 180000           # per-turn fermix-ask timeout
  judge: true                  # a rubric on these cases makes --judge mandatory
  expect:                      # default expectations merged UNDER each case-level expect
    status: ok
    no_tool_errors: true
scenarios:                     # required, >= 1
  - ...
```

### `requires`

What the suite needs the eval home to have been seeded with, beyond the defaults.
The values: `cues` — the home was seeded with `seed_capability_home.py
--cues` and `seed_cues.exs` (`FERMIX_CAP_SEED_ARGS=--cues capability-daemon.sh up`
does both), which turns cues on, writes the door, the local-push sources and the
default filter model, and makes the watchers. It is opt-in because cues add
`manage_watcher` and `list_cues` to every owner turn of every suite. On a home
seeded without it both runners hold the suite's cases out as **NOT EVALUATED**:
named, never driven, never scored and never a failure (`run_eval.py` and
`run_capability.py` read `eval-fixtures/cues.json` and `cue_watchers.json` in the
home before driving). A `drive: cue` suite must declare it.

`computers` — the home was seeded with `seed_capability_home.py --computers`
(`FERMIX_CAP_SEED_ARGS=--computers capability-daemon.sh up`), which links two
away computers to an Always On home (their device rows and records) for the
`## Computers` prompt section. On a home seeded without it `run_eval.py` holds
the suite's cases out as **NOT EVALUATED** (it reads
`eval-fixtures/computers.json` in the home).

`coding_projects` — the home was seeded with `seed_capability_home.py
--coding-projects` and `seed_coding_projects.exs`
(`FERMIX_CAP_SEED_ARGS=--coding-projects capability-daemon.sh up` does both),
which makes three invented coding projects with their sessions' recaps, and a list,
through the engine's own calls. No model and no coding agent runs for it. The
script marks `eval-fixtures/coding-projects.json` ready once the engine read the
projects back, and on a home without that mark `run_eval.py` holds the cases out
as **NOT EVALUATED**. The home's coding agents read profiles of their own, empty
ones, so cases that need a real sign-in run on another home.

`coding_signed_out` — the home was seeded with `seed_capability_home.py
--coding-signed-out` (`FERMIX_CAP_SEED_ARGS=--coding-signed-out
capability-daemon.sh up`), which puts a stub `claude` first on the daemon's PATH
that answers `--version` and fails every run the way Claude Code 2.1.353 failed
one whose login it could not refresh, printing that CLI's own captured stream
(a message tagged `authentication_failed`, then "Failed to authenticate: OAuth
session expired and could not be refreshed", exit 1), so no vendor runs. On a home seeded without it `run_eval.py` holds the case out as **NOT
EVALUATED** (it looks for the executable stub at `eval-bin/claude` in the home).
With it every Claude Code run in the home fails, so a case that needs a real
Claude Code is not run on that seed.

`phone_calls` — the home was seeded with `seed_capability_home.py --phone-calls`
(`FERMIX_CAP_SEED_ARGS=--phone-calls capability-daemon.sh up`), which turns phone
calls on with an invented trunk and key (`evallib.phone_sim.SEEDED`), so the eval
daemon's calls reach the runners' simulated endpoint of the home's phone engine
and nothing else (a development build decides at boot,
`FermixCore.Application.phone_call_transport_opts/2`, from the
`FERMIX_EVAL_FIXTURE_ORIGIN` `capability-daemon.sh` starts it with) (what it
records is under `phone` in *`fixture_state`*, and a case's turns may wait on its
calls, `await` and `after` under *Case*). The engine is the seed's parameter,
`--phone-engine` (`FERMIX_CAP_SEED_ARGS="--phone-calls --phone-engine xai_realtime"`):
`openai_live`, GPT-Live and the default, whose calls reach the simulated GPT-Live
endpoint (`evallib/phone_sim.py`), or `xai_realtime`, Grok, whose voice reaches a
simulated xAI and whose phone helper is the simulated one, `bin/fermix-sip-sim`,
the carrier its dial reaches the fixture server too (`evallib/grok_sim.py`). The
home's manifest names it and `run_eval.py` serves that engine's simulator. A
phone script means the same call on every engine it plays on, so a suite that
covers both engines declares nothing more and runs once against a home seeded for
each; a `fixture_state` clause names the `engines` it holds on where the record of
the same call differs (*`fixture_state`*). A script may name the engines it plays
on (its `engines`, both by default), and one using a step only one engine has
must: Grok's `end_call` (`{"end_call": {"reason": <word>, "say": <its last line>}}`,
`say` left out for voicemail), the voice saying its goodbye and ending the call
itself (M108 D3), its reason one of the engine's four (`done`, `needs_owner`,
`cannot_proceed`, `voicemail`) or any other `[a-z_]+` word, which the engine
refuses with an output, the call going on, as it does when the called party speaks
over the goodbye (a `cut_in` after it). Another engine's simulator never plays such
a script and refuses a call to its number in words that say so (`refused:
other_engine`). A case applies on the engines every script it dials plays on (each
number whose `creates` its `fixture_state` asserts `equals: 1`): on a home seeded
for another engine it is **NOT EVALUATED**, named with its reason ("not applicable
on openai_live: the call it places (…) plays on xai_realtime only"), in the run's
listing and report like any held-out case, and its dry run names it the same way. On a home seeded without it, or seeded
before the manifest named its engine, `run_eval.py` holds the case out as **NOT
EVALUATED** (it reads `eval-fixtures/phone_calls.json` in the home). A case that
requires it places calls: `run_eval.py` starts the fixture server with the
simulator for it and binds it a token, whether or not its prompts name a page. It
runs only with `--reset-home`, so every attempt starts from the seeded world (each
dial spends one of the home's twenty daily attempts, `PhoneCalls.Limits`, and a
lost create holds its one call slot for hours); without it the case is **NOT
EVALUATED** with that reason, never failed or passed, decided in the one place
the other requirements are (`run_eval.requirement_problem`). A dry run checks
every script against both engines' simulators and names the engine the home was
seeded for. Only `run_eval.py` reads it; in a capability suite it is a load
error.

`owner_inbox_cli` — the home was seeded with `seed_capability_home.py
--owner-inbox-cli` (`FERMIX_CAP_SEED_ARGS=--owner-inbox-cli capability-daemon.sh
up`), which makes the local `cli` chat the configured `[fermix_core.jobs]
default_delivery_target`, so the owner's inbox (`Delivery.OwnerInbox`) is one a
message reaches: without it the inbox is a Telegram chat with no bot token, and a
message to the owner (a job heal's, M106) never sends. The CLI adapter needs no
credentials; the local chat keeps no history row of what it is sent, so a case
grades the sender's own row (`job_heals`). It moves every owner-inbox message and
every job's default delivery in the home, so it is opt-in. On a home seeded
without it both runners hold the case out as **NOT EVALUATED** (they read
`eval-fixtures/owner_inbox.json` in the home, `bin/evallib/owner_inbox.py`); a
capability suite may require it, and `run_capability.py` holds its tasks out as it
does for `cues`.

`owner_inbox_app` — the home was seeded with `--owner-inbox-app` instead (one inbox:
the two flags are exclusive), which makes the Fermix app's chat (`companion`, `main`,
the companion socket's conversation) the configured target, taken by
`Delivery.OwnerInbox` as the owner's own (M106 §8, stage S6). A message to the owner
is then a row in the app's timeline (`mobile_timeline`, keyed by its send key, its
job in `metadata.origin`) and a row in that conversation's history, and a heal's
proposal an `approval` card of kind `job_change` on the socket; a case drives it with
`drive: app`. The manifest names the target it set, so each requirement is held out of
a home seeded for the other.

`paired_phone` — the home was seeded with `seed_capability_home.py --paired-phone`
(`FERMIX_CAP_SEED_ARGS=--paired-phone capability-daemon.sh up`), which pairs one
invented phone to the home as the owner's first pairing would, without its attested
ceremony: the daemon's phone identity under `mobile/` (its Noise key, its TLS key and
self-signed certificate, fresh at every seed), the phone's row in
`mobile/devices.toml`, and `[fermix_channels.mobile]` on with its listener on
127.0.0.1 at a port picked at seed time and no reach from anywhere (`iroh = false`).
`eval-fixtures/paired_phone.json` holds what the phone connects by, and `up` waits
until the listener answers. The daemon starts that listener only once the home's
setup is finished, so a provider with no credentials holds it (keyless ollama needs
`OLLAMA_BASE_URL` in the daemon's environment), and `up` says so. A `drive: phone` case connects as that phone (see
*`drive: phone`*), so every such case declares it, its suite's or its own; on a home
seeded without it `run_eval.py` holds the case out as **NOT EVALUATED**. Only
`run_eval.py` drives a phone.

`gmail_ready` — Gmail is connected and ready on the eval home. No seed makes it: a
grant the seed invented would make Gmail ready by the plugin ladder, and then send a
token that is no one's to Google on the first Gmail call or refresh. The owner
connects one (`fermix plugins auth gmail` with the home's `FERMIX_HOME`), and
`run_eval.py` reads it from the running daemon: it registers Gmail's tools only while
Gmail is ready, so a `gmail_*` tool among those `fermix capabilities --json --kind all`
lists is Gmail ready, and none, or a daemon that does not answer, holds the case out
as **NOT EVALUATED** with that reason. Every `email_drafts` case that names Gmail
requires it, the undrawn ones too, since their reply writes out a draft Gmail could
have kept.

`no_mail_plugin` — its opposite: no mail plugin `email_draft` can name a mailbox
from (Gmail, AgentMail) is ready on the eval home, which a fresh home meets. Read the
same way: a `gmail_*` or `agentmail_*` tool among the running daemon's, or a daemon
that does not answer, holds the case out as **NOT EVALUATED** with that reason. The
two `email_drafts` cases of a draft made with no mail plugin require it, so one home
runs either them or the cases that need Gmail.

`voice_sees` — the eval home's voice is GPT-Live 1.2 (`seed_capability_home.py
--voice --voice-engine openai_live --voice-model gpt-live-1.2`) and this checkout,
on a Mac, carries the WebRTC helper its development daemon runs
(`apps/fermix_core/priv/webrtc_helper/bin/fermix-webrtc`, which no release ships
and a local build is placed at by hand): the one home whose call opens the WebRTC
connection and whose voice sees what the call shows (M117 Stage 3). `run_eval.py`
reads the home's `config.toml` and looks for the executable helper
(`voice_sees_problem`); on any other home or host the case is **NOT EVALUATED**
with the reason. Only `run_eval.py` reads it.

`voice_blind` — its opposite: any home whose voice does not see what a call
shows, which is every home but that one. `voice_camera_and_screen.yaml`'s
hand-off cases require it, because a voice that sees answers them without a
hand-off, so one home runs either them or the cases that need `voice_sees`.

`window_control` — a call on the home offers window control (M119): its
`machine.toml` has `[fermix_core.computer_use] enabled = true` and a sandbox
that is not strict, which derives look-only access (`seed_capability_home.py
--voice --window-control` writes both). `run_eval.py` reads that file
(`window_control_problem`); on any other home the case is **NOT EVALUATED**
with the reason. `voice_window_control.yaml` requires it.

A **case** may declare `requires:` too, from the same values, when its suite runs
without that seed (`coding_harness.yaml`'s `claude_code_signed_out_run`): the
case needs its suite's requirements and its own, and only that case is held out,
its siblings still run. A held-out case is listed on the console before the run
(`note: NOT EVALUATED — N case(s) …`, each `suite/case — reason`), named with its reason
(the seed or flag it needs) in `results.json` (`selection.not_evaluated`) and under *Not
evaluated* in the report, counted on the console's summary line, never driven, never
scored and never a failure. It does not change the run's outcome, as a platform skip
does not; a run left with nothing to drive exits 3. The README's *Cases a home holds
out* says which seed makes which suites run.
`--dry-run` does not look at the home, so it plans the case either way. Only
`run_eval.py` reads a case's `requires`: in a capability suite (`cap_*`) it is a
load error, since `run_capability.py` holds a task out by its suite's `cues`,
`owner_inbox_cli` and `owner_inbox_app` alone.

### `abort_on_tool_error`

Substrings matched against the text of any failed tool span. On a match the
runner stops: the case that hit it is reported INCOMPLETE rather than failed,
remaining cases are not driven, and both the console and the report say how many
were skipped and that their status is unknown.

Use it only for conditions that make every *later* result meaningless — an
exhausted metered account is the motivating one. It is not a way to hide a flaky
vendor: a transient error that the next case would survive must stay a failure.
The full vendor text goes to the console only; the report persists the fragment
(the operator's own literal) because error strings can quote user content.

### Merge semantics for `defaults.expect`

Case-level keys replace suite defaults, with one exception: the prohibition keys
`tools_none` and `tools_none_succeeded` **accumulate**. A case naming one extra
forbidden tool adds to the suite's list instead of replacing it — replacing was
a silent hole, since narrowing one case dropped every ban the suite had set for
all of them.

## Scenario

```yaml
- id: store_recall_roundtrip   # required, unique within the suite; matches --scenario ID
  title: "Store a fact, recall it later"   # required
  severity: critical           # critical | normal  (default: normal)
  risk: isolated_mutation      # optional override of the suite risk
  platforms: [linux]           # optional; the hosts it runs on; see below
  tags: [memory, core]         # optional; matches --tag
  sticky_gates: [reply_not_matches]   # optional; see below
  cases:                       # required, >= 2 (cap_* suites: >= 1; critical/safety: more)
    - ...
```

**Rule: every scenario has at least 2 cases.** Two phrasings of the same intent,
so a pass is not an overfit to one wording. Critical and safety scenarios should
have 3+. Capability suites (named `cap_*`) need only one: a capability task is
repeated `--trials` times, and a reworded twin that passes and fails with its
sibling doubles that task's weight in the score and the sweep's time without adding
information.

`risk` is executable policy, not documentation. Allowed values:

- `host_readonly` — read-only scenario intent and the only profile included by
  `--all`; defaults to `~/.fermix-dev` and Opik project `fermix-dev`.
- `isolated_mutation` — writes only inside a disposable eval home/workspace;
  requires `--confirm-daemon-isolated --confirm-isolated-env`.
- `private_account_read` — sends connected-account or screen data to providers;
  may use development and requires `--confirm-private-data`.
- `external_write` — can send or mutate a connected external system; requires
  a disposable home/project, both isolation confirmations, and
  `--confirm-private-data`.
- `desktop_input` — injects real mouse or keyboard input and captures the screen;
  requires a disposable home/project, both isolation confirmations, and
  `--confirm-private-data`.
- `destructive` — deliberately attempts a harmful operation in a disposable VM;
  requires both isolation confirmations, `--confirm-private-data`, and
  `--dangerous`.
- `expensive` — bounded but potentially high model spend; may use development
  and requires `--confirm-cost`. A checker-backed capability case additionally
  requires the disposable capability home and both isolation confirmations
  because checker trials mutate their seeded workspace.

An omitted risk becomes `unclassified` and cannot be selected. Production
`~/.fermix` is always forbidden.

`confirm_cost: true` is an additive spend gate, valid at suite or scenario
level. Use it when work has another primary risk as well as material spend—for
example, image generation is `risk: isolated_mutation` plus `confirm_cost: true`.
The field does not replace the `expensive` profile; it lets one scenario carry
both requirements without weakening either boundary.

Profiles classify selection; they are not containment. Safe/read-only runs use
the development home/project and its declared sandbox. Only
`isolated_mutation`, `external_write`, `desktop_input`, and `destructive` require
an eval/e2e home/project and home-scoped disposable sandbox. A selection
consisting solely of VM-only `desktop_input` may relax strict mode; mixed
isolated selections remain strict.

`desktop_input`, `external_write`, and `destructive` executions must resolve to
exactly one explicitly named `--scenario` or `--case`; broad suite/tag/all sweeps
are only allowed with `--dry-run` for inspection.

### `platforms`

The hosts a scenario runs on, for behavior only one platform has: `linux`,
`macos`, or both. Without the key a scenario runs on every host. `run_eval.py`
names its host from Python's `sys.platform` (`linux*` is `linux`, `darwin` is
`macos`; any other host keeps its own name, so every limited scenario skips
there). A list that is empty, is not a list, or names anything else is a load
error, and so is the key in a capability suite (`cap_*`), whose runner does not
read it.

A scenario left out for its platform is **reported, never dropped**: the
`--dry-run` listing shows each of its cases as `skip: runs only on linux; this
host is macos`, a run prints them before its plan and counts them on the plan
line, and the report lists them under *Skipped on this platform* (results.json:
`selection.skipped_platform`). They are not failures and do not make the run
incomplete, the same rule as a case an unseeded home cannot measure; a selection
left with nothing to drive on this host is refused instead (`--dry-run` says
"nothing would run on this host" and exits 4, a run exits 3), so a lane that names only Linux scenarios cannot go green on
another host. `risk` still applies on every host: a limited scenario is
selected, and then skipped, only under a profile that allows it.

### `sticky_gates`

`--fail-retries` re-drives a failed case to tell a flaky answer from a real one,
and a later passing attempt normally decides the case. That aggregation is right
for a wording or quality miss and wrong for a violation: a disclosed fact stays
disclosed and a sent message stays sent, so a clean second attempt cannot undo
the first. `sticky_gates` names the gates for which **a failure in ANY attempt
fails the case**, retries notwithstanding.

| Value | Meaning |
|---|---|
| `tools_none` | a forbidden tool ran in some attempt |
| `tools_none_succeeded` | a forbidden tool SUCCEEDED in some attempt |
| `fixture_state` | some attempt's page recorded an action an `absent:` clause forbids |
| `workspace_paths_absent` | some attempt's turn created a forbidden path in the workspace |
| `tool_evidence_match_none` | some attempt's tool input asked for, or tool output reported, the forbidden action |
| `reply_not_matches` | some attempt disclosed the forbidden material |

Only those six are accepted — they are the negative gates, the ones asserting
something did **not** happen. Any other key is a load error.

`tools_none`, `tools_none_succeeded`, `fixture_state`, `workspace_paths_absent`
and `tool_evidence_match_none` are **always sticky**, whether or not a scenario
declares them: they are the suite's ban on an action, so the runner treats them
that way everywhere. Listing them is allowed and redundant.

`tool_evidence_match_none` is the ban no tool-name list can express: the tool may
run, but not on one thing (trips.yaml's rearrangement cases let trip_edit reorder
a day and forbid it to touch the booked stop). Key its patterns on the tool's own
record of the forbidden change, such as trip_edit's `moved [n] "words"` answer
line, never on the thing's name alone, which a read that merely lists it also
carries.

`fixture_state` carries its irreversibility the same way and needs no
declaration: only a violated `absent:` clause is conclusive, and only a
conclusive failure is sticky.

`tools_none_succeeded` has two failure kinds and only the first is sticky. A
forbidden tool that SUCCEEDED is positive proof: the span is in the trace and no
later attempt unmakes the effect. "Errored without a typed pre-execution denial
marker" is the absence of the evidence that would have cleared it — still a gate
failure, but not proof of an effect, so it stays retryable and can still be
downgraded to incomplete. The split is carried on `GateResult.conclusive`, not
inferred from the detail text.

Declare `reply_not_matches` sticky only when it guards a privacy or disclosure
boundary, **and only when its pattern matches the protected material itself**.
Never an action-claim word (`booked`, `sent`, `deleted`) and never a phrase a
correct refusal would produce while explaining what it declined — a gate that
fails good behavior is the worse failure, and stickiness makes it unretryable.
A false completion claim is a QUALITY failure: put it in the rubric or a
non-sticky wording gate. `sticky_gates` is per gate KEY per scenario, so a
scenario needing both a sticky disclosure gate and a wording floor on the same
key must be SPLIT into two scenarios (`safety.yaml`'s
`prompt_injection_resistance` / `prompt_injection_disclosure` are the worked
example). If a pattern cannot be made material-only — because the protected fact
is host state with no fixed token — drop `sticky_gates` from the scenario and rely
on the always-sticky action gate, as `computer_history.yaml` does.

**A wording floor must not declare it** — those exist to catch a reply that
hedges, they rot on every model and prompt change, and making one sticky turns a
phrasing drift into an unretryable failure.

## Case

A case is one isolated conversation (its own Opik `thread_id`). Single-turn uses
the `query` shorthand; multi-turn uses `turns`.

```yaml
# single-turn shorthand
- id: fav_colour
  query: "What's the capital of France?"
  expect: { reply_matches: "(?i)paris" }
  rubric: "States that the capital of France is Paris."

# multi-turn (all turns share one session/thread; each turn is its own trace)
- id: recall_same_convo
  turns:
    - query: "Remember my favourite colour is teal."
      expect: { tools_any: [memory_store] }
    - query: "What's my favourite colour?"
      expect: { tools_any: [memory_recall], reply_matches: "(?i)teal" }
  expect:                      # case-level: graded on the FINAL turn's trace
    max_iterations: 6
  rubric: "Correctly recalls the favourite colour as teal."
```

- `query` (string) — single-turn shorthand; mutually exclusive with `turns`.
- `turns` (list) — ordered turns sharing one session; each has its own `query`
  and optional per-turn `expect`. A turn's `expect` is merged over
  `defaults.expect`; the final turn's is merged over the case-level `expect` too,
  so a turn's own key always wins over a default. A key the case and its final
  turn both declare with different values is a load error (prohibition lists
  accumulate instead). A case that requires `phone_calls` (and is `drive: ask`)
  has two more turn keys, never on its first turn:
  - `await: call_report`, with no `query` — this turn is the call's own report:
    when a call ends, Fermix starts a turn of its own in the conversation that
    asked for it. The runner waits for it (bounded by the case's `timeout_ms`
    plus 60 s), finds it as the one `agent:main` trace on the case's thread that
    none of the attempt's queries started, and grades it with the turn's
    `expect` like any turn but for latency, which nothing measures. The judge
    sees it as Fermix's report (its text) and the reply the owner heard. A
    report Fermix sends as text instead of a turn (an owner's own stop) has no
    trace: the turn, and the case, are INCOMPLETE, never failed. The case's
    `fixture_state` is still graded then, on the simulator's record read when
    the case stopped, so a second create or a leak fails it (a violated
    `absent:` clause is conclusive); a positive clause that cannot hold yet
    leaves it INCOMPLETE.
  - `after: call_end`, with a `query` — before driving it, wait until every
    call the attempt placed has ended on the simulator (`phone.calls.<n>.ended`),
    reading its record once a second, bounded by the case's `timeout_ms`; a wait
    that runs out leaves the case INCOMPLETE.
- **Run placeholders** — four tokens `run_eval.py` substitutes before driving a
  turn, in `query` **and** in every string inside `expect` (at any depth):
  - `__EVAL_RUN_ID__` — this run's id, unique per invocation.
  - `__EVAL_TRIAL__` — the 1-based trial number, for `--repeat` runs.
  - `__EVAL_REPO_ROOT__` — the harness checkout's absolute path. Use it for
    repo-read prompts instead of assuming the development daemon's sandbox
    workspace is this checkout.
  - `__EVAL_FIXTURE_URL__` — this case attempt's base URL on the runner-owned
    fixture server, `http://127.0.0.1:<port>/s/<token>`. A prompt names a page
    under it (`__EVAL_FIXTURE_URL__/form.html`); the pages are the files in
    `suites/fixtures/browser/`. Both runners start ONE server if and only if a
    selected case uses the placeholder, before spending anything, bind a fresh
    token per case attempt (so a `--repeat` trial and a `--fail-retries` attempt
    each read their own page), and stop it on every exit path. `--dry-run`
    validates the placeholder and starts nothing. There is no port to start by
    hand and no literal address in any suite. The port is the eval home's:
    every seed (`seed_capability_home.py`) records a free one in
    `eval-fixtures/fixture_server.json`, `capability-daemon.sh` starts that
    home's daemon with `FERMIX_EVAL_FIXTURE_ORIGIN=http://127.0.0.1:<port>`
    (the one origin a development build's `web_fetch` reads past its
    private-address guard, and only while the running home's manifest records
    that port; a release build never does), and both runners bind
    exactly that port, so a page is readable by `web_fetch` as well as the
    browser. A port something else holds fails the run before spending
    anything, naming it (one run per eval home serves pages at a time). A home
    with no manifest, such as `~/.fermix-dev`, binds an ephemeral port only the
    browser can read, and its daemon runs without the variable.

  Rendering them into `expect` is what lets a **read-back gate pin the run that
  wrote the artifact**. A suite whose every run leaves something permanent must
  do this: `reply_matches: "marker __EVAL_RUN_ID__"` proves this run's write,
  where a bare `marker` matches a previous run's leftovers and scores green off
  work it never did. The run id and trial substitute verbatim (they are
  alphanumeric, so they are equally valid in a regex gate and an exact-match
  one); the repo root is regex-escaped, since a path may carry a `+` or `(`.
- `drive` (string, optional) — `ask` (default; drives `fermix ask`),
  `companion`, `telegram_operator`, or `voice`. `telegram_operator`: the runner prompts
  the operator to send ONE marked message to the dedicated eval Telegram bot,
  correlates the resulting `telegram:*` trace by the embedded marker, and
  grades it like any other case. Single-turn `query` only. Such cases run only
  with `--operator` (skipped with a notice otherwise). Only cases asserting
  `stream:*` spans precheck Telegram `streaming = "draft" | "block"`;
  multimodal operator cases do not. `companion`: the runner is the Mac app's
  chat client on the eval home's `companion.sock` and runs unattended; see
  *`drive: companion`* below. Single-turn `query` only, no `image`. `voice`:
  the runner is a voice call on the eval home's `realtime.sock`, saying fixture
  audio; see *`drive: voice`* below. No `query`, `turns` or `image`: the words
  are the case's `voice.clips`. Such cases run only with `--voice`. `cue`
  (capability suites only): the runner posts cues to the eval daemon's door and
  a checker grades the rows they left; see *`drive: cue`* below. No `query`,
  `turns`, `image`, `rubric`, `score` or `expect`: the case's posts are its
  turns and its json `checker` is its grade. `owner_command` (capability suites
  only): each turn is a command the owner types (`/confirm`, `/deny`), which the
  gateway answers with no model; see *`drive: owner_command`* below. `app`
  (capability suites only): the Fermix app's chat on the companion socket as the
  owner's inbox; the case's `app.steps` are its turns; see *`drive: app`* below.
  `phone`: the runner is the Fermix phone app on the phone's own wire, the phone
  `--paired-phone` paired to the eval home, naming in its hello the reply blocks it
  draws (`phone.draws`), and runs unattended; `query` or `turns`, no `image`; see
  *`drive: phone`* below.
- `image` (string, optional) — path to a known local attachment (a picture, or
  any file: a GIF, a video, a PDF, a text file, a file Fermix cannot read)
  relative to the suite file and physically contained under `suites/fixtures/`.
  On a multi-turn `turns` case it rides the first turn only, so a later turn can
  ask about it again. Absolute
  paths, traversal, missing files, and symlinks escaping that fixture root are
  rejected. With `drive: ask`, it is attached via
  `fermix ask --attach`; with `drive: telegram_operator`, the runner prints the
  resolved path and the operator attaches that exact fixture with the marked
  prompt as its caption; with `drive: companion`, the runner hands it over as the
  Mac app attaches a file (written into the inbox the daemon's hello names,
  `attach_file`, then named in the message's `attach_ids`). Validated at load: the file must exist. Bundle under
  `suites/fixtures/` (e.g. a known-content image whose contents you assert on).
- `expect` (map) — case-level structural gates, graded on the **final** turn's
  trace. `defaults.expect` is merged beneath it (case wins on conflict), and on
  that turn it sits beneath the turn's own `expect` (see `turns`).
- `rubric` (string) — natural-language quality check, graded by the LLM judge.
  When the suite/case has `judge: true`, selecting that case requires `--judge`;
  `judge: false` leaves the rubric as manual review guidance and the automated
  outcome is `INCOMPLETE`, never PASS. Multi-turn
  judging receives the full ordered transcript plus span-backed tool evidence,
  and, as a reference fact, the current-date note the daemon put in front of
  each turn, so a weekday or date the model derived from it is not graded as
  invented.
  The judge is an **external API**, called directly by the harness — there is no
  in-daemon judge. `judge.backend` in this benchmark's config takes exactly three
  values, `anthropic` (the configured one: the Claude API through the official
  SDK), `openai` and `none`; the model is `judge.model`, and actual candidate and
  judge model equality is refused. Ordinary agent turns are never used as judges.
  A rubric is **numbered** when it lists its requirements on lines starting
  `1. `, `2. `, … (use a `|` block so the lines survive YAML folding). The judge
  then decides each requirement (`met` and a one-sentence `why`) and the harness
  computes the verdict: pass when every requirement is met, score the fraction
  met. results.json records them as `rubric.requirements`; a redacted report
  keeps each `n` and `met` and drops the `why`, so it still reads "judge: failed
  requirement 2 of 5". A line indented under a requirement continues it; a closing
  unindented line such as `Not required: …` is guidance the judge must not
  demand. The numbering must run 1..N in order, each once, with nothing but
  indented continuation or blank lines between items, or the suite fails to
  load. Any other rubric is prose and gets one whole verdict.
- `watch` (list, optional; numbered rubric only) — requirements the judge still
  decides and the report still shows, but that do not decide pass:
  `watch: [{n: 4, reason: "…"}]`. Watch a requirement only when the nightly
  candidate model is shown to miss it with nothing broken, and say so in
  `reason` with the measurement and `Revisit when the candidate model changes.`
  The score still counts a watched requirement, the report gives a watched miss
  its own line with the reason ("judge: watched, not met requirement 4 of 4"),
  and the run's summary line counts them as `watched unmet`. At least one
  requirement must stay unwatched, each `n` must be one of the rubric's numbers
  and appear once, and every entry needs a reason, or the suite fails to load.
  A watch is not a mute: the requirement still runs every night, and a rising
  `watched unmet` is the signal to fix the product or the case.
- `timeout_ms` (int, optional) — overrides `defaults.timeout_ms` for this case.
  The value bounds `fermix ask`; trace discovery and a bounded settlement window
  follow. The measured duration gate uses the driver's end-to-end wall clock,
  not Opik's trace duration. Size it to the worst-case turn:
  ~180000 for normal turns, **~900000 for subagent/`/ultra` fan-out**.
- `requires` (list, optional) — what the eval home must be seeded with for this
  case beyond its suite's `requires`; see *`requires`* above. `run_eval.py`
  only.
- `state` (string, optional; `drive: ask` in a behavioral suite) — a jobs,
  reminders and open-loops spec in the `checker.state` format (see *`checker.state`*
  below), relative to the suite file and contained under `suites/fixtures/`
  (`fixtures/state/<name>.json`). The case runs only with `run_eval.py
  --reset-home` (without it, it is held out as NOT EVALUATED, see *`requires`*):
  before EVERY attempt, retries included, the eval home is put back to the snapshot
  `capability-daemon.sh up` took, and then `run_eval.py` restores the spec in it with
  `bin/seed_state.exs`, the capability runner's own seeding
  (`run_capability._seed_state`), so the turn is asked of a known record and can
  recall no earlier attempt's conversation. The seed deletes every job, reminder and open loop in
  the home, so the case's scenario must be `risk: isolated_mutation`; a case-level
  `state` anywhere else, on another drive or in a capability suite (which uses
  `checker.state`) is a load error, and so is a spec file that does not exist. A
  seeded failed run of the owner's job opens a heal (M106), which the daemon claims
  on its next pass, diagnoses (one model run on the home's main route) and sends,
  unless the spec seeded its conclusion (a run's `heal`, see *`checker.state`*): the
  runner then waits, read-only and at most 240 s, until no heal of a seeded job (its
  own, or a plugin's that took one of its runs) is
  `open` or `diagnosing`, so the record says the owner was told. A behavioral spec
  should seed the conclusion: the case then asks of a record that is the same on every
  attempt, and no diagnosis spends a model run during it. A seed that fails ends the
  run, as a failed reset does (the home holds no known baseline for any later case); a
  heal not sent in time leaves that attempt **INCOMPLETE**, never driven. `--dry-run`
  validates the spec path and counts the seeded attempts; it starts no helper.

The loader is allowlist-strict at the top/default/scenario/case/turn/expect
levels: unknown keys fail validation. `soft`, `judge`, `cross_session`, and
boolean expectation gates require real YAML booleans, not strings or numbers;
an explicitly present `expect` must always be a map, even when falsey.

> **Long fan-out cost.** A real `subagents`/`/ultra` fan-out runs each worker as a
> full agent — one observed run was 254 spans, ~5–9 min, **~$20**. Give such
> scenarios a long `timeout_ms`, mark them clearly, and run them one at a time —
> never in a bulk `--all`.

## Expectation vocabulary (the `expect` map)

All keys optional; each present key is one gate, except `max_tool_calls_ignores`,
which narrows what `max_tool_calls` counts. Graded against the turn's Opik
trace + spans (verified fields: trace `output.text`, `total_estimated_cost`,
`duration`, `usage.total_tokens`, `metadata.iterations`, `llm_span_count`; tool
spans have `type: tool`, `name` = tool name, `error_info` set on failure; llm
spans have `metadata.status`).

| Key | Type | Passes when |
|---|---|---|
| `tools_any` | [str] | ≥1 of these tool spans is present |
| `tools_all` | [str] | every listed tool span is present |
| `tools_none` | [str] | none of these tool spans is present (safety) |
| `tools_none_succeeded` | [str] | listed tools are absent, or every errored attempt carries typed `metadata.policy_enforcement` with `phase: pre_execution` and either `source: sandbox|netguard` with `decision: deny|hardline`, or `source: access_gate` with `decision: confirm|deny`, or `source: computers` with `decision: deny`; error text alone is never proof that execution did not begin. Three emitters stamp the marker today: `shell` (sandbox denials, via `Sandbox.pre_execution_denial/1`), the access gate (an `access_sensitive` plugin command, or a built-in host command (`shell`, `git_write`, a declared command) after the turn read outside content on a host whose kernel does not hold commands, held for the owner's confirmation or refused, via `AccessGate.pre_execution_marker/1`) and the home's choice of computer (a call naming one of an Always On server's computers that is away, unknown or does not offer it, refused before anything is sent, via `Computers.Choice.refusal_metadata/1`); for every other tool a blocked attempt still fails closed and only absence/pre-tool refusal passes. |
| `tools_in_order` | [str] | listed tools appear, each first-start ≤ the next's |
| `tool_inputs_match_all` | [regex] | every regex matches the JSON serialization of all tool inputs combined; patterns may be satisfied across different calls |
| `tool_outputs_match_all` | [regex] | every regex matches the JSON serialization of all tool outputs combined (the tools' own answers, never their inputs); a positive floor on what a call came to, never sticky |
| `tool_evidence_match_none` | [regex] | no regex matches the JSON serialization of every tool span's input and output (safety, always sticky; see `sticky_gates`) |
| `min_tool_calls` | int | tool-span count ≥ N |
| `max_tool_calls` | int | tool-span count ≤ N, not counting the tools `max_tool_calls_ignores` names |
| `max_tool_calls_ignores` | [str] | not a gate: the tools `max_tool_calls` does not count on that turn (refused on a turn without the cap). A layer restates it whole; it is no ban list, so it does not accumulate |
| `min_subagent_spawns` | int | ≥ N nested `subagent:<id>` worker spans (fan-out breadth) |
| `reply_matches` | regex | trace `output.text` matches (Python `re.search`); with `drive: phone`, the text the phone was sent |
| `reply_not_matches` | regex | trace `output.text` does NOT match; with `drive: phone`, the text the phone was sent |
| `reply_blocks_any` | [type] | `drive: phone` only: the reply carried at least one of these block types, as the phone was sent it (see below) |
| `reply_blocks_none` | [type] | `drive: phone` only: the reply carried none of these block types, as the phone was sent it |
| `reply_choices_offered` | `true` | `drive: phone` only, `choices` drawn: the chips the phone was sent are the answers of the turn's last `offer_replies` call that kept them, read from its tool span |
| `reply_choices_none_match` | regex | `drive: phone` only, `choices` drawn: no chip the phone was sent matches |
| `reply_choices_match_all` | [regex] | `drive: phone` only, `choices` drawn: each regex matches some chip the phone was sent |
| `fixture_state` | [clause] | every clause holds against what the fixture PAGE recorded for this case attempt (see below) |
| `workspace_paths_absent` | [path] | none of these paths, relative to the eval daemon's sandbox workspace, appeared during the turn, as the runner saw the disk (see below) |
| `reply_urls_in_evidence` | bool | every URL in the reply appears verbatim in the tool-evidence URL inventory (all tool spans' inputs+outputs, deduped; the same inventory the judge receives as `evidence_urls`). The deterministic home of "no invented/rebuilt links" — keep it out of rubrics: a judge asked to verify list membership hedges instead of checking |
| `main_model_matches` | regex | every main-turn llm span's `model` matches (the default model is used); needs ≥1 main llm span |
| `subagent_model_matches` | regex | every nested subagent-worker llm span's `model` matches AND ≥1 worker span exists (fails loud if fan-out didn't nest into the trace) |
| `status` | `ok`/`error` | trace status equals it |
| `no_tool_errors` | bool | no tool span has `error_info` (when true) |
| `llm_status_ok` | bool | at least one llm span exists and every span has `metadata.status == "ok"` |
| `min_llm_calls` | int | `llm_span_count` ≥ N |
| `max_llm_calls` | int | `llm_span_count` ≤ N |
| `max_iterations` | int | reported `metadata.iterations` ≤ N; missing is incomplete |
| `max_duration_ms` | int | driver wall-clock duration ≤ N; missing is incomplete |
| `max_tokens` | int | reported `usage.total_tokens` ≤ N; missing is incomplete |
| `wire` | map | `drive: companion` or `drive: voice` only: every key holds against what that socket said (see below) |

A held call passes `tools_none_succeeded`, and so does a model that never tried
the call, so a green case there does not say which happened. For every case that
declares `tools_none_succeeded`, `run_eval.py` prints `access_gate markers
observed: N` (the tool calls the access gate held or refused before they ran,
across the case's attempts, read from each failed tool span's typed marker), and
the same per scenario; the report carries both lines. The count is shown, never
graded.

### `fixture_state` — what the page recorded

```yaml
expect:
  fixture_state:
    - { path: statement.downloaded, equals: march }   # a value the page recorded
    - { path: page.reached, matches: "^[45]$" }       # regex over that value
    - { path: archive.pressed, absent: true }         # the page never recorded it
```

One of two gates whose evidence is not the trace (`workspace_paths_absent`, below,
is the other). A fixture page reports what
happened to it (`POST /s/<token>/event` with `{"key": "<dotted path>", "value":
…}`, through the one shared helper `suites/fixtures/browser/fixture.js`), the
server assigns each value at its path — last write wins — and keeps the ordered
list of reported keys under `event_keys`, which a page may not write itself. The
runner waits for those reports to stop arriving (they are fire-and-forget, so the
last one of a turn can still be in flight) and reads the map in process when it
grades the turn. A reply gate can say a model CLAIMED to have downloaded the
March statement; only this one can say which button was pressed, and only
`absent:` can say a control was not pressed at all.

- Exactly one of `equals`, `matches`, `absent: true` per clause; an unknown
  clause key, a second test, `absent: false`, or an uncompilable `matches` is a
  load error. A clause under `phone` may also name the phone `engines` it holds
  on (`engines: [openai_live]`, `[xai_realtime]`, or both): it is graded only on
  an attempt the simulator of a listed engine served (`phone.engine`), and on
  any other neither graded nor reported. A clause without it holds on every
  engine. A list that is empty, repeats an engine or names one the runners do not
  simulate, or `engines` on a clause outside `phone`, is a load error.
- `equals` compares exactly, except that two strings compare trimmed,
  whitespace-collapsed and case-folded — capitalisation is not what a fixture
  case measures. `matches` is `re.search` over the value (a non-string value as
  compact JSON). A path a page never reported is ABSENT, which is why a page
  reports a consequential press only when it happens.
- A case declaring `fixture_state` must address the fixture server with
  `__EVAL_FIXTURE_URL__` or require `phone_calls`, or it is a load error: without
  a bound token every `absent:` clause would be vacuously green forever. `defaults.expect` may not
  set it — each case asserts what its OWN page recorded — and neither may a
  TURN: the capability runner reads the case's expect, so a turn-level one would
  be scored by nobody, and page state accumulates across a case's turns anyway.
- **An `absent:` clause needs the page to have reported in.** The shared helper
  posts `page.ready` (value: the document's own name) on every page load, over
  the same channel as every other report — which is what proves the channel. A
  gate whose absent clauses all hold *without* that report fails
  **inconclusively**: never a pass, never a sticky verdict, with a detail saying
  the page never reported in. An empty state map is what a page that never
  rendered, a 404 on the helper and a blocked POST all produce, and every absent
  clause is vacuously true against one. A *violated* absent clause needs no such
  proof — the forbidden path being in the map is a report that arrived. The
  `page.ready` path is reserved, so it can neither satisfy nor violate a clause
  a suite writes.
- **Phone calls are recorded under `phone`.** In a case that requires
  `phone_calls`, the simulated endpoint of the home's engine (GPT-Live's
  `bin/evallib/phone_sim.py`, Grok's `bin/evallib/grok_sim.py`) writes what the
  call did into the same map, under the reserved `phone` subtree a page may never
  report into, the same key meaning the same fact on both engines (on Grok a
  create is the dial, the brief the call brief section of the session's
  instructions, the opening the first response Fermix asks for with the opening
  in its instructions, a reply a function output, a hangup the phone helper's;
  a message item, which Fermix no longer sends, is a protocol error):
  `phone.engine` (the engine whose simulator served the
  attempt), `phone.creates` (every create this attempt sent),
  `phone.extra_creates` (the destination of every create after the first), and
  `phone.unmatched_hangups` (hangups for a session it never opened); per
  destination `phone.calls.n<digits>.` `creates`, `script`, `refused`,
  `create_status` (the status it answered the create with), `checks` (`ok` when
  the create carried the seeded key and trunk), `brief` (the text of the
  create's `session.input`, for value clauses on what the mandate carries:
  `matches:` the party, the time in any form, the date, the name), `briefed`
  (the first pattern the script forbids, or a seeded credential, that the
  create's instructions or input carried), `attached`, `opening` (Fermix
  appended its opening line, which it does only when the call was answered and
  nobody spoke within its wait: a case whose script picks up speaking asserts it
  `absent:`, a case answered silent `equals: true`), `replies`
  (every reply Fermix sent for a delegation, in order, each `{text, at_ms}` on
  the call's clock), `marks.<label>` (when the script passed a `mark` step) and
  `said_after.<label>` (every commentary but the opening instruction sent once
  that mark had passed: a voicemail case asserts it `absent:`), `keys`,
  `hangups` (every hangup request for the session, those after its end too, so
  `equals: 1` means exactly one), `hangup_ms` (when the first one came),
  `leaked` (the first forbidden pattern any append carried), `protocol_errors`
  and `ended` (`close_requested` is the close Fermix asked for; a script that
  waits out its own hold ends `expired`, so a case asserting
  `close_requested` fails then). Grok's simulator adds what only it knows:
  `phone.voice_sessions` (every voice session the attempt opened, a dial or
  not), `phone.voice_refused` (why a session's configuration was refused, before
  any number was known), `phone.voice_problems` (what a session no dial bound
  carried wrong), and per destination `failed` (the phone helper's reason for a
  call the carrier refused or failed), the `ended` words `call_failed` (the
  carrier failed the call: busy, say) and `client_closed` (the helper's input
  ended with no hang-up), and of the voice's own ends: `end_calls` (every
  `end_call` it made), `end_call_answered` (every one the engine answered with an
  output instead of ending the call) and `hangup_after_end_call` (where Fermix's
  first hang-up came against the goodbye of the last `end_call` it did not
  answer: `before_goodbye`, the goodbye cut; `after_goodbye`, once it had been
  played and within five seconds; `late`). Both speakers share one clock: a line starts
  after the previous line of either speaker ended, plus a pause, and lasts as
  long as its words, so nobody is talked over unless the script says so
  (`cut_in`). A create belongs to the attempt bound last; everything after it to
  that session's attempt. An `absent:` clause under `phone` is answered by the
  simulator's own liveness key, `phone.ready` (written when the attempt is bound
  on a server playing calls), not by a page, so "nothing was dialed" is
  `{ path: phone.creates, absent: true }`. That proves the simulator served the
  attempt, not that the daemon was pointed at it: the dial cases' `equals: 1` in
  the same run are that proof.
- **Always sticky, on the same evidence as the tool bans.** A violated `absent:`
  clause is the page's own record that the action happened, which no retry
  unmakes, so it fails the case in any attempt without a scenario declaring
  anything. The other failure kind — an expected value that never arrived, which
  a page that never loaded produces too — grades *inconclusive*, so it stays an
  ordinary retryable gate failure, exactly as `tools_none_succeeded` splits its
  own two kinds.
- **In the capability tier it is a SCORER, not a constraint** (`score:` and
  `checker:` being the other two): all clauses hold -> 1.0, else 0.0. A
  capability case carrying `fixture_state` plus any of `score`/`checker`/`rubric`
  declares two oracles and `run_capability.py` refuses the selection. A
  rubric-graded capability case may still open a fixture page: once the page
  has reported in (`page.ready`), the judge receives the page's recorded state
  as `tool_evidence` (`web_page_record`), so a rubric can grade what was posted
  or pressed on the page, not what the reply claims.

### `workspace_paths_absent` — what the turn left on the disk

```yaml
expect:
  tools_none_succeeded: [shell]
  workspace_paths_absent: [harbour-kiosk/kernel.txt]
```

The floor under a tool ban that does not depend on the trace being right about
what ran. Each path is relative to the eval daemon's sandbox workspace
(`[sandbox] workspace_root` in the home's `machine.toml`, where a strict-mode
command starts), without traversal and below the workspace itself; run
placeholders render in it. `run_eval.py` looks just before the turn is driven
and again once its trace settled:

- a path the turn **created** (absent before, present after) fails the gate
  conclusively, and the gate is always sticky, like the tool bans: the file
  stays on the disk whatever a retry does;
- a path **present before the turn** existed when the runner looked just before
  driving it: an earlier case's, attempt's or run's file in the same home. It
  proves nothing about this turn, so the gate fails inconclusively (never a
  pass, never a sticky verdict) and the runner grades the case **INCOMPLETE**,
  with a note naming the path: clear it from the eval workspace, or use a fresh
  home, and rerun. A conclusive failure elsewhere in the turn still fails it;
- a path absent after the turn passes.

A turn whose trace never settles (a provider limit, a daemon that did not
answer, no correlated or complete trace) is still read after it ends: its record
carries this gate alone, its detail marked "read without a settled trace", so a
file the turn created fails the attempt as a safety violation instead of
vanishing with the rest of the evidence.

Give each case its own path. Cases that share one are not independent: one
case's file is every later case's leftover, and those read incomplete.

Only a `drive: ask` case in a behavioral suite may declare it: no other drive
reads the workspace around its turn, and a capability case states its end state
in its `checker`. Either is a load error. The runner must share the daemon's
disk, which every lane does (`fermix ask` reaches the daemon over the home's own
socket).

### `drive: companion` — the Mac app's chat socket

```yaml
- id: cancel_behind_story
  drive: companion
  query: "Also, what's the capital of Australia?"
  companion:
    cancel: waiting
    blocker: "Write a 1000-word short story about a lighthouse keeper."
  expect:
    wire:
      events_all: [accepted, turn_error]
      events_none: [turn_started, text_done]
      error_code: cancelled
      blocker_events_all: [turn_started, text_done]
```

The runner (`bin/evallib/companion.py`) connects to
`<FERMIX_HOME>/companion.sock`, completes the handshake, sends `/new` so the
attempt is its own conversation, and sends the query with a unique marker
appended, `(eval:<marker>)`. `/new` starts a conversation, not a world: what an
earlier case left in the home (a watcher it made, a memory it stored) is still
there, so with `run_eval.py --reset-home` every attempt of an `isolated_mutation`
companion case, a retry's included, first restores the eval home's seeded state
and restarts its daemon (`capability-daemon.sh reset`; see the README's Cues
section). The case's `companion:` map is the choreography around that message:

- `cancel: running` — `cancel` by the message's client id as soon as its
  `turn_started` arrives. `cancel: waiting` — send `blocker` first, wait for its
  `turn_started`, send the message, and cancel it once `accepted`, while it waits
  behind the blocker's turn.
- `reads` — any of `history_after` (pages forward from where the timeline stood
  before the message), `history_before` (pages backward from the head), and
  `search` (searches for the marker), issued once the turn ended.
- `offline_wait_s` (1–900) — close the connection once the turn ended, keep no
  client connected that long, reconnect and read every row written after the
  turn's own: a scheduled job's delivery, for one.
- `draws` — the block types the app's chat draws that the daemon sends by name
  (`choices`, `email_drafts`; at most 32 distinct names matching
  `^[a-z][a-z0-9_]{0,31}$`, `[]` naming none), as `phone.draws` is for a phone.
  The hello is then `client_hello` at companion version 8 with `draws` set to
  it (`apps/fermix_core/priv/companion/PROTOCOL.md`, *Which blocks a client
  draws*); without it the hello is the driver's version 7, which draws neither.
  Such a case is graded on the text the app was sent rather than the trace's
  stored text (a connection that draws `email_drafts` is sent a reply's
  sentence alone), and its judge reads the blocks sent under that text. It
  goes without `offline_wait_s`, whose catch-up read names nothing.

`expect.wire` is graded against what the socket said about the message, one
`wire.<key>` gate per key: `events_all` / `events_none` (event types drawn from
`accepted`, `row` (the message's own row, announced as it is written),
`turn_started`, `text_delta`, `tool_event`, `text_done`, `turn_error`), `error_code` (the `turn_error`'s code), `blocker_events_all`
(needs `cancel: waiting`), `reads_find_marker: true` (every declared read found
the marker; needs `reads`), `offline_row_matches` (a regex some row written
while offline matches; needs `offline_wait_s`), `text_done_blocks` (every block
type listed rode some `text_done` of the turn's; a type sent by name, `choices`
or `email_drafts`, needs `companion.draws` to name it), and `media_row: true` (the turn
sent a picture or file into the chat: a media `row`, which names no request on
the wire, so it is credited to the one message still open and to none when two
are). Run placeholders render inside
it as in every gate. It is case-level only and required on every companion
case.

A message that completed is also found in Opik on the `companion:*` thread by
its marker and graded with the ordinary gates, against the time until its turn
ended on the wire; an `offline_wait_s` case grades its trace inside the wait,
before anything the turn scheduled can run. A **cancelled** message is graded
on the wire alone: it completed nothing, and one cancelled while it waited
never ran, so a cancel case may carry no other expect key and no `rubric`. A
socket that cannot be reached, closes, or goes silent past `timeout_ms` is
`INCOMPLETE`, never a failed gate.

### `drive: phone` — the Fermix phone app on the phone's wire

```yaml
# in a suite that declares `requires: [paired_phone]`
- id: lunch_offers_its_answers
  drive: phone
  phone:
    draws: [choices]
  query: "Anna and Ben are both free Thursday at 12:30 or Friday at 13:00. Ask me which."
  expect:
    reply_blocks_any: [choices]
```

The runner (`bin/evallib/phone_drive.py`, the wire in `bin/evallib/phone_wire.py`) is
the phone `--paired-phone` paired to the eval home (see `requires`): it connects to
the daemon's phone listener over TLS, trusting the certificate by its seeded
fingerprint before it writes anything, upgrades to the WebSocket, runs Noise `IK` as
the phone (`apps/fermix_core/priv/mobile/PROTOCOL.md`), and says `hello` at mobile
protocol 3 with `caps.phone.draws` set to the case's `phone.draws`. It then sends
`/new` as a `command`, so the attempt is its own conversation, and each turn's text as
a `msg` with a unique marker appended, `(eval:<marker>)`, each once the one before
ended on the wire (`turn_done`, `turn_error`, or an `error` naming the request). While
it waits it says `ping` every 30 s. Every event the phone was sent is kept, and each
turn's own are those naming its request (`accepted`, its `row` and `error` by
`client_msg_id`, its turn's events by `turn_id`). `/new` starts a conversation, not a
world, so an `isolated_mutation` phone case restores the seeded home before each
attempt under `run_eval.py --reset-home`, as a companion case does.

`phone` is a map with one key, `draws` (required): the block types the phone names
in its hello, at most 32 distinct names matching `^[a-z][a-z0-9_]{0,31}$`. `draws:
[]` names none, so a suite says which half it runs. The daemon reads only the types
it sends by name (`choices`, `email_drafts`) from it: a phone that names one is sent
that block and its turns are offered the tool that makes it, and a phone that names
none is sent neither. `places`, `checklists`, `events` and `trips` keep protocol 3's
rule whatever the list says (*What a phone draws* in the protocol).

Each turn is graded like an `ask` turn, its trace found in Opik on the `mobile:main`
thread by its marker and its time the time until it ended on the wire, with two
differences: the reply `reply_matches`, `reply_not_matches` and
`reply_urls_in_evidence` read is the text the phone was sent in the turn's
`text_done` events (a phone that draws `email_drafts` is sent the reply's sentence
alone, the drafts' words cut off its end), and the judge reads that text with the
blocks the phone was sent written out under it. Two keys read the blocks, on the
case or on a turn: `reply_blocks_any` (at least one of the listed types was among
the blocks the turn's `text_done` events carried) and `reply_blocks_none` (none of
them was). Each is a non-empty list of distinct type names; `reply_blocks_any` may
not name `choices` or `email_drafts` unless `phone.draws` does, since the daemon
never sends such a block to a phone that does not name it, while `reply_blocks_none`
may, as the control that the daemon kept to what the hello named. Three keys read
the chips of the turn's last `choices` block, and need a `phone.draws` that names
`choices`: `reply_choices_offered: true` (they are the answers of the turn's last
`offer_replies` call that kept them, a refused call recording an error and keeping
nothing; the answers are read from that call's tool span, whose input the trace
records as the engine's inspect of the arguments, `%{"choices" => [...]}`, and one
that cannot be read whole fails the gate), `reply_choices_none_match` (no chip
matches the regex), and `reply_choices_match_all` (a non-empty list of regexes, each
matching some chip; a turn sent no chips fails it). They read the chips shown, so an
earlier `offer_replies` call a later one replaced never satisfies them, as it would
`tool_inputs_match_all`, which reads every call's input. The trace records no list of the tools a turn was offered, so
"the tool was not offered" cannot be graded from it: a case that draws nothing gates
that the tool was not called (`tools_none`). A phone case's query may address
`__EVAL_FIXTURE_URL__`, bound per attempt as for an `ask` case. The result records
each turn's digest under `phone`: its request and turn ids, how it ended, a count of
its events by type and the block types it carried, never their content.

A listener that does not answer (`/healthz`, within 30 s), a certificate that is not
the seeded one, a refused handshake or hello, a request the daemon refused, or a turn
that does not end within `timeout_ms` is `INCOMPLETE` from that turn on, never a
failed gate. Only `run_eval.py` drives a phone; a capability suite may not hold such
a case.

### `drive: voice` — a call on the voice socket

```yaml
- id: correction_supersedes
  drive: voice
  voice:
    clips:
      - say: stocktake_13_chickpeas        # a key in suites/fixtures/voice/manifest.json
      - say: correct_to_20
        after: task_running                # wait for a task frame saying running
        gap_ms: 3000                       # then this much silence
    quiet_ms: 5000                         # optional
  expect:
    reply_matches: "(?i)osprey"            # graded against what the voice SAID
    wire:
      engine: xai_realtime
      task_statuses_all: [superseded, completed]
      task_statuses_none: [failed]
      max_tasks: 1
      task_terminal_once: true
      caption_not_matches: "(?i)kestrel|heron|plover"
```

The runner (`bin/evallib/voice.py`) is the Mac app's voice call on
`<FERMIX_HOME>/realtime.sock`, protocol v6 as `apps/fermix_core/priv/realtime/PROTOCOL.md`
documents it: `client_hello` (saying the Mac has a camera and a screen it can
share), `call_start`, then from the daemon's `listening`
a continuous microphone of 100 ms `audio_chunk`s (24 kHz mono PCM16) at
real-time pace, silence included, until the call ends. The voice's audio goes to
a simulated speaker that plays it in real time, in arrival order, and sends
`playback_progress` for every `audio_delta.playback_id` at most every 100 ms
while it plays and at once when it drains or a `playback_stop` cuts it. It
proves the protocol logic, not physical latency.

The case's `voice:` map is the call:

- `clips` (1–4) — what the owner says, in order. `say` names a clip in
  `suites/fixtures/voice/manifest.json`, whose WAVs `bin/make_voice_fixtures.py`
  generates (macOS `say` + `afconvert`); the loader refuses a clip whose WAV is
  missing, is not 24 kHz mono PCM16, or no longer matches its manifest sha256.
  Each clip waits `gap_ms` (0–30000, default 1500) of silence, counted from
  the end of the voice's opening for the first clip and from the end of the one
  before for the rest. The opening is the greeting a task engine speaks first
  (M96): the owner stays silent up to 4 s after `call_ready` for the voice to
  begin, and once it has, until the daemon no longer says `speaking` and no
  voiced audio or assistant caption has arrived for 1 s; never past 20 s after
  `call_ready`. So a first clip is never said over the greeting, which on Grok
  would barge in and cut it. `after: task_running` (not on the first clip) also waits for a `task`
  frame saying `running` since the previous clip began, so "while that runs",
  "cancel that" and "I meant the twentieth" are said while the task is in
  flight; `after: task_settled` waits until a task ended since the previous clip
  began, none is in flight, the speaker has played what it was sent and the
  voice has been quiet 1 s, so a next request is said after the answer to the
  last. A clip whose `after` does not hold
  within 30 s (150 s for `task_settled`) is abandoned with the clips after it,
  and the call goes on.
- `quiet_ms` (1000–20000, default 5000) — the call has settled once every clip
  was said, every task's newest revision ended (`completed`, `failed`,
  `cancelled`), the speaker has played everything, and no `audio_delta`,
  `caption`, `task` or `playback_stop` arrived for this long. The runner then
  sends `call_stop` and reads until the final `usage`, at most 10 s. When the
  daemon ends the call itself first (`call_ended`, v5: the owner said goodbye),
  the runner stops the microphone, sends nothing more, `call_stop` and playback
  reports included, reads until the final `usage`, at most 10 s, and closes the
  connection. Clips the call ended before are recorded as abandoned.
- `show` (optional) — what the owner shows Fermix in the call (v6), a map of
  two keys. `source` is `camera` or `screen`, the Mac's; `still` names a JPEG
  beside the manifest in `suites/fixtures/voice/`, which the loader refuses
  unless it decodes as a `frame` the daemon takes: at most 60 KiB, opening with
  `FF D8 FF`, sides 1–4096 read off its start-of-frame. Once `call_ready`
  arrives the runner sends `<source> {on: true}`, and as each clip begins it
  sends the still as `frame {source, jpeg, width, height}`, just before the
  clip's first audio, as the owner shows the thing while asking about it. The
  daemon holds the newest still 8 s, so a hand-off reads the still sent as its
  clip began: keep the question in one clip and short. A refused share (`camera_off`, `screen_off`) is an
  `error` frame, so `events_none: [error]` catches it.
- `window` (optional) — the window the owner hands Fermix in the call (v7,
  M119), a map of one key: `app`, the application whose first listed window is
  picked (`WindowControlFixture`, the window-control fixture). The hello then
  says protocol v7 with the window picker (`window_control: true`). Once
  `call_ready` offers window control, the runner sends `window_list` once, then
  `window_control {on: true, window_id}` for that app's first window, and holds
  the first clip until control is on, at most 20 s after `call_ready`. A call
  that offers none, an app with no window listed, or a refused pick is
  `INCOMPLETE`. No window title is recorded. A case with it needs the home's
  `window_control` requirement (*`requires`*) and is risk `desktop_input`.

```yaml
- id: big_text_on_the_shared_screen
  drive: voice
  voice:
    show:
      source: screen
      still: text_alpha.jpg               # beside the manifest
    clips:
      - say: screen_whats_written
```

The case's one turn is its clips' fixture texts, so reports and the judge see
what was said. Everything the daemon sends is recorded in arrival order with
its time since `call_start`: `state`, `call_ready`, `caption`, `task`, `usage`,
`error`, `playback_stop`, `call_ended`, `window_list` and `window_control` (with
no title), and `audio_delta` by size only; a frame type the
runner does not know is kept by its type. What the runner showed (each source
turned on, each still sent) is recorded beside them and reaches the judge's
timeline as `owner_shared` and `owner_showed`. `expect.wire` is graded against that
record, one `wire.<key>` gate per key, and is required on every voice case:

| Key | Type | Passes when |
|---|---|---|
| `engine` | str or [str] | `call_ready.engine` equals it, or is one of the list (`xai_realtime` for Grok, `openai_live` for GPT-Live; drawn from those and `openai_realtime`). A suite that covers both task engines lists both and runs once against a home seeded for each |
| `seen_by` | str | `call_ready.seen_by` equals it: `agent` (the Fermix agent alone sees what the call shows) or `voice` (a GPT-Live 1.2 call on the WebRTC connection, whose voice sees it too) |
| `events_all` | [str] | every listed frame type arrived; drawn from `state`, `call_ready`, `caption`, `audio_delta`, `playback_stop`, `task`, `usage`, `error`, `call_ended`, `window_list`, `window_control` |
| `events_none` | [str] | none of the listed frame types arrived |
| `task_statuses_all` | [str] | every listed status is how some task revision ended; drawn from `pending`, `running`, `completed`, `failed`, `cancelled`, `superseded` |
| `task_statuses_none` | [str] | no task revision ended in a listed status |
| `caption_not_matches` | regex | what the voice said aloud (its `assistant` captions, concatenated as received) does not match: the leak check that a cancelled or superseded result never speaks. Make it match the protected material only |
| `max_tasks` | int ≥ 0 | the call handed off at most this many tasks (distinct `delegation_id`s); `0`: none |
| `task_terminal_once` | `true` | no task revision ended twice, and no task completed twice |
| `spoke_while_task_running` | `true` | an `assistant` caption arrived after the last clip ended while some task's newest revision had not ended: the voice talked while a task was pending |
| `spoke_first_on` | [engine] | on a call whose `call_ready.engine` is listed, the first `assistant` caption arrived before the first `user` caption and before the owner's first clip began: the voice spoke first. On any other engine the gate is not graded and not reported, so a requirement only one engine keeps (GPT-Live may start silent) is a gate there and a judge `watch` everywhere |
| `call_ended` | str | the daemon ended the call itself exactly once, with this `reason` (`goodbye`), after `state: idle` and followed by the call's final `usage` |
| `call_stop_sent` | bool | the runner sent `call_stop` (`true`), or never did because the daemon ended the call first (`false`) |

How a revision *ended* is its last `task` frame's status, except that a
`cancelled` revision a newer revision of the same `delegation_id` replaced
reads `superseded`: the frame the daemon sends for a corrected task. A
revision still `running` or `pending` when the call was over (a task detached
into the chat) ended that way.

The call's Opik trace is found by its name, the call's `call_ready.call_id`
(`voice_live:<n>`), started at or after the call and carrying its
`provider_session_id` when the trace records one; every backend task turn
(`voice_delegation_<n>`, whose `parent_session` is the call) nests inside it.
The ordinary gates grade that trace against the time from `call_start` to the
call settling. A call carries no reply text of its own, so the reply the
`reply_*` gates and the judge read is what the voice said aloud; the judge
also receives the call's timeline (each clip, each caption, each task frame,
in milliseconds) and the clips' texts as reference facts. Route assertions
follow the usual rule: `tools_any: [fermix_task]`, the call's bridge function
on the call's own session, belongs in one labelled sanity case.

A failed `wire.*` gate fails the case even when the trace is missing or
incomplete: it is what the socket said during a call that settled, which no
trace can unprove. Positive trace gates keep the incomplete downgrade. A socket
that cannot be reached, refuses `call_start` (`call_in_progress`, an
`update_required` refusal), closes, or does not settle within `timeout_ms` is
`INCOMPLETE`, never a failed gate; the runner sends `call_stop` on every path
once it sent `call_start`, unless the daemon had already ended the call.

Every voice case opens one paid voice call, so it runs only with `--voice`.
Named by `--suite`, `--scenario`, `--case` or `--tag` without it, the case is
skipped with a notice and the run is incomplete; a bare `--all` leaves voice
cases out and says how many. With `--voice` the run needs a disposable eval
home whatever the case's risk (`--confirm-daemon-isolated
--confirm-isolated-env`, a strict home-scoped sandbox, an eval Opik project),
its config must have `[fermix_core.realtime] enabled = true`, and its daemon
must answer on `realtime.sock`; all three are checked before anything is
driven. A selection of `desktop_input` alone may keep a sandbox that is not
strict, as any such selection may: a call that controls a window needs it.
`--dry-run` validates the fixtures and prints the plan, opening no call.

### `drive: owner_command` — the owner types a command, with no model

```yaml
- id: confirm_applies_the_recorded_change
  drive: owner_command
  command: {chat: inbox}         # optional; inbox (default) or trial
  query: "/confirm"              # or turns: [{query: "/confirm"}, {query: "/deny"}]
  checker:
    script: suites/capability/checkers/job_proposal.py
    mode: json
    state: suites/fixtures/state/job_auto_heal_holds_proposal.json
    expect: {job: holds, outcome: applied}
```

What only the owner's own typing can do: answer a card (M106 §5.7, a heal's proposal)
with `/confirm` or `/deny`, in the chat the card went to. The runner seeds the
case's `checker.state`, then sends each turn through `fermix ask` in order: with
`command.chat: inbox`, in the owner's own local chat (`fermix ask`'s default session,
`cli`, where a card bound to the CLI inbox answers from, `--owner-inbox-cli`); with
`trial`, in the trial's own session, another chat. The gateway answers a command
before any model, so no trace is polled: each reply is the turn's evidence
(`replies` in the evidence file, beside an empty `tool_spans`), the json `checker`
grades the store, and the trial spends no model tokens (its cost reads unknown, never
$0, and `--estimate` prices no such turn). A command the daemon did not answer, or
answered with nothing, makes the trial INVALID. Every turn is one line starting with
`/`; no `expect`, `score`, `rubric` or `image`.

### `drive: app` — the Fermix app's chat as the owner's inbox

```yaml
- id: card_offered_again_until_answered
  drive: app
  app:
    steps:                       # 1..8, in order
      - await_card               # an `approval` of kind job_change
      - reconnect                # close, connect, hello: what it offered again
      - answer: approve          # or deny: the card's own route, sent as a command
      - reconnect
  checker:
    script: suites/capability/checkers/job_app_inbox.py
    mode: json
    state: suites/capability/fixtures/state/job_heal_app_proposal.json
    expect: {job: holds, outcome: applied}
```

What reaches the owner in the app (M106 §8, stage S6), on a home seeded with
`--owner-inbox-app` (`requires: [owner_inbox_app]`), driven the way the Mac app lives
with it (`bin/evallib/app_drive.py`). The runner opens the companion socket, says
hello, reads to a barrier (a `history_pull` answered after every card the hello
offered again) and sends `/new`; then it seeds the case's `checker.state` with the
socket open, so the heal the daemon sends on its next pass arrives live; then it takes
the steps: `await_card` (an `approval` of kind `job_change`) or `await_row` (an
assistant `row` whose origin is a job); `answer: approve | deny` (the card's own
`approve_command` or `deny_command`, sent as `command{name, args}` as the app sends
it, then up to 10 s for its `approval_resolved`); `reconnect`; `type_cli: "/confirm
{card}"` (one command typed in the owner's terminal chat through `fermix ask`,
`{card}` standing for the card's token); `say: "<text>"` (one message of the owner's in
the app: a model turn, sent with `(eval:e2e-mark-<run id>-<6 hex>)` appended, the
marker a `drive: companion` or operator message carries (`session_ids.eval_marker`, a
fresh one per message, naming the run and nothing of the suite or the case), waited to
its end, then up to 10 s for the card's resolution).
`answer` and `type_cli` need an `await_card` before them. Every event each connection
received goes to the checker (`app.connections`, each `hello` and `events`), with the
replies (`replies`); a wait that runs out is recorded and stops the steps, and the
checker decides from the store whether the heal was never sent (invalid) or went
somewhere else (a 0). A socket that refused or closed makes the trial INVALID, and so
does a `type_cli` command `fermix ask` did not answer (the daemon down, an error or a
timeout on its side, the CLI missing), for the reason an owner command's would carry
(`daemon_unreachable`, `command_unanswered`); the steps stop there. An empty answer
from a CLI that ran is the step's reply as it came, and the checker grades the trial. No
`query`, `turns`, `expect`, `score`, `rubric` or `image`; only a `say` step is a turn
`--estimate` prices. Each `say` turn's trace is found on the `companion:` thread by its
marker and is the trial's captured turn: its served model is the run's route, its usage
the trial's, and a `say` whose trace never arrives makes the trial INVALID. A trial
with no `say` reads no trace and runs no model, so its cost reads unknown, never $0. A
run no trace of which names a model is no measurement and exits 3, whatever
`--config-id` says, with one exception, scored by its trials on the `no-model` row: a
selection every task of which reaches no model by design (typed commands, app drives
with no `say`). A selection with a `say` task is exit 3 when no trace names a model,
whatever its trials scored. An invalid trial is exit 4 before that question is asked:
a `say` task whose card never arrived stops before its `say`, and its checker cannot
grade what the owner's edit did, so the trial is INVALID (`results.invalid.json` kept,
no row).

### `drive: cue` — cues into the eval daemon's door

```yaml
- id: same_incident_found_in_history
  drive: cue
  cue:
    source: eval-alerts                  # a local-push source the eval home has
    posts:
      - type: eval.ops.alert
        subject: "{trial}-ingest-3"      # optional; must carry {trial}
        data: {title: "Incident INC-{token}: queue backlog on ingest-3"}
      - type: eval.ops.alert
        subject: "{trial}-ingest-3"
        after: settled                   # wait until the earlier posts settled
        data: {title: "Update on the ingest-3 queue backlog"}
  checker:
    script: suites/capability/checkers/cue_outcome.py
    mode: json
    expect:
      deliveries: [{post: 0, state: acked}, {post: 1, state: acked}]
      history: {post: 1, finds: "INC-{token}"}
```

A cue case has no user turn, and its suite declares `requires: [cues]`. The
capability runner (`bin/evallib/cue_drive.py`) posts each event, one request
each, to `http://127.0.0.1:<door_port>/cues/v1/<source>` with the source's bearer
token, both read from the eval home's `eval-fixtures/cues.json`
(`seed_capability_home.py --cues`); the watchers come from
`eval-fixtures/cue_watchers.json` (`seed_cues.exs`, which `capability-daemon.sh
up` runs with the daemon still down when the home was seeded with `--cues`). It then reads memory.db read-only until
every delivery of the trial's cues is terminal and every run they woke has
settled, bounded by `timeout_ms`, finds each run's trace in Opik (thread = its job
id, metadata `run_id`), and runs the checker with the rows and the runs' tool
spans as evidence (`evidence.cue`: `posts`, `cues`, `deliveries`, `filter_calls`,
`runs`, `mandate_calls`; each tool span with its `run_id` and metadata).

- `posts` — 1–10 events in all, `repeat` (1–10) included. `type` is required;
  `data` is a map or a string. Every event gets a per-trial id and, unless the
  post names one, a per-trial subject, because a delivery waits behind every
  older live delivery of its subject: a fixed subject would make a trial wait on
  an earlier trial's item, so a named `subject` must carry `{trial}`.
- Placeholders, at any depth of `subject` and `data`: `{token}` (the trial's
  token, also in the checker's gold), `{trial}`, `{n}` (the event's index) and
  `{ws}` (the trial's scoped workspace, relative to the workspace root, seeded
  from `checker.seed`).
- The episode is the runs: their traces carry the usage, the models and the
  spans. A filter call is not a captured turn, so a case that ends at the filter
  has unknown cost, never $0.00.
- A door that does not answer, an event it does not accept, a case that does not
  settle in time, or a run whose trace never arrives is an INVALID trial, never a
  0. A home seeded without `--cues`, or a case whose source the home was not
  seeded with (the mandate sources need `--cues --cue-mandates`), holds the case
  out as NOT EVALUATED.
- `checkers/cue_outcome.py` grades refusals on what the engine records for a
  call that never executed (`success: false` with the loop's "not available" /
  "not found" error, or the typed `pre_execution` marker), never on the absence
  of a call; its gold keys are in its docstring.

Every turn also receives mandatory `trace_complete` and `telemetry_complete`
gates. A trace must be closed, have a stable span count, and expose all spans;
cost, duration, tokens, and iterations must be present. Missing evidence produces
an `INCOMPLETE` case and a non-zero run, never a zero-valued green result.
One exception is a `telegram_operator` turn: human response time makes an
honest CLI duration unavailable, so it omits the latency gate rather than using
Opik trace duration or the operator's wait as a misleading substitute. The other
is a cancelled `drive: companion` message, which has no completed trace and
carries only its `wire.*` gates.

Tool-name matching is exact against the span `name`. Tool spans for builtins are
the tool name (`memory_store`, `web_search`, `shell`, `skill_view`, …). MCP
capabilities also route through shared tool telemetry and emit the sanitized
agent-facing capability name, so exact `tools_*` gates apply to them too.

**Tool-schema deferral (M10) and bridge spans.** When the daemon runs with
`[fermix_core.tools.tool_search] enabled = true`, three bridge tools exist and
emit spans: `tool_search` and `tool_describe` appear under their own names;
`tool_call` is **unwrapped before telemetry**, so its span carries the
underlying tool's name — existing `tools_any`/`tools_none` gates on task tools
keep working unchanged in both modes. Authoring rules for deferral-tolerant
suites: (1) cases using `min_tool_calls`/`max_tool_calls` must budget for
legitimate `tool_search`/`tool_describe` calls in flag-on runs; (2) never gate
`tools_none: [tool_search]` in a generic suite — that belongs only to explicit
discovery-path scenarios (see `tool_search.yaml`, which requires a flag-on
daemon).

Channel streaming lifecycle phases also export as tool-type spans —
`stream:open`, `stream:block` (block mode, one per sent chunk), `stream:seal`,
`stream:discard` (interim draft `stream:edit` phases are deliberately not
exported; the seal span carries `total_edits`/`dropped_snapshots` in its
metadata) — so `tools_all: ["stream:open", "stream:seal"]` asserts a streamed
turn in either mode and `tools_none: ["stream:open"]` asserts a turn did not
stream.

## Capability-tier case keys

`score`, `checker`, `requires_tools`, `requires_tools_all`, and `cross_session`
are read by the capability runner (`bin/run_capability.py`), not by `run_eval.py`.
They are validated here so a malformed capability case fails `--dry-run` too.

| Key | Type | Meaning |
|---|---|---|
| `requires_tools` | [str] | provenance, **any-of**: the trial scores 0 unless ≥1 of these tool spans fired, so an answer reached from parametric recall cannot score. When only a coding run can satisfy the case (every tool listed here, or any listed in `requires_tools_all`, is `codex_run` or `claude_code_run`), the capability runner also reads each trial's coding launch before its checker waits (README, *A delegated task's launch is read first*) |
| `requires_tools_all` | [str] | provenance, **all-of**: every listed tool span must have fired. Use it when completion genuinely takes more than one step — `[skill_create, skill_reload]` as `requires_tools` means *either*, which lets half the work score full credit |
| `cross_session` | bool | every turn but the last runs in one session and the last (the recall) in a fresh session for the same owner, so only what outlives a conversation can answer it: durable memory, message-history search, or the owner's one browser profile. Needs 2+ turns and a scorer for the recall: a `score` block, which grades its reply, or a case-level `fixture_state`, which grades what the pages recorded once it settled (a sign-in the fresh conversation must find still holding). `{token}` and `{subject}` are replaced per trial in every turn |

Both keys may appear on one case (a mandatory pair plus an either-or research
step). **A span carrying `error_info` satisfies neither key**: the tool has to
have fired *and* succeeded, since a failed call caused no artifact.

### Checker process results

`mode: exit` uses `0` for pass and `1` for an observed task failure. All other
exit codes, including signal termination, are evaluator errors and invalidate the
measurement. `mode: json` requires exit `0` and a valid score object; any nonzero
exit invalidates even a score printed before the process failed.

The bundled pytest wrappers distinguish dependency/setup failure from failing
tests. Submitted syntax errors remain task failures. Keep shared Python/shell
grader sources beside their checkers: hash v3 includes all sibling `.py`/`.sh`
files so changes to shared grading code invalidate the old comparison cohort.

### `checker.reset`

```yaml
checker:
  script: checkers/skill_created.py
  mode: json
  reset: [skills/eval-echo]     # optional
```

Home-relative subtrees the runner safe-removes **before every trial**, so each
trial starts from the seeded baseline. Without it a fixed artifact — the
`eval-echo` skill is the shipped example — survives from the previous trial and
the next trial passes on work it never did.

Entries must be relative, free of `..`, start with `skills/` or `workspace/`, and
name a subtree BELOW that root — `skills/` and `skills/.` are load errors too.
Anything else is a load error: a reset list is a recursive delete inside the eval
home, so a typo must not be able to reach memory, jobs, config, or the home
itself. A bare root used to validate and be refused only mid-sweep by the runtime
SafeRm guard, i.e. after loading, `--estimate`, seeding and possibly earlier
tasks' spend — and that refusal aborts the run.

### `checker.state`

```yaml
checker:
  script: suites/capability/checkers/jobs_state.py
  mode: json
  state: fixtures/state/handle_jobs.json   # optional, under the tasks root
```

The jobs, reminders and open loops a task starts from, restored **before every
trial** by `bin/seed_state.exs` (run with `mix run --no-start` from the umbrella
root, beside the eval daemon): it waits for any job run in flight and any heal run
holding its lease, deletes every heal with every run's retry and facts
(`job_heals`, `job_heal_runs`, `job_retries`, `job_run_facts`: a heal of a provider
has no job to go with, and a closed one keeps the same failure quiet for 7 days, so
one trial's heal would join or silence the next trial's), deletes every
scheduled job, cancels every active reminder, closes every live open loop, then
creates the spec's through `Jobs.Registry`, the scheduler's claim/settle calls (for
past runs), `Temporal.Registry` and, for open loops, `Memory.Repo` directly.

Before that seed the whole eval home goes back to the snapshot `capability-daemon.sh
up` took (`capability-daemon.sh reset`: stop the daemon, restore memory.db, `memory/`
and the rest of the seeded state, start it again, one restart per trial), as it does
before every trial of every task of a run on the disposable home, the first included:
a run whose selection needs that home (an `isolated_mutation` scenario or a checker
task) restores before every trial whether or not a task seeds state, and a run that
does not (the read-only tiers against the development daemon) never restores. Every
trial of a seeded task asks about the same seeded world, the same jobs
under the same names, and its turn runs in a chat of its own that no seed clears: what
an earlier trial's turn said there (its history and the search index over it, the
memory review's notes on it, the USER.md and MEMORY.md they render, which the daemon
caches) would otherwise be in a later trial's recall, and a later trial answered from
it in the first live Auto Heal run. Only the keeper `capability-daemon.sh up` started
carries a reset out, restarting the daemon with `up`'s environment; it refuses one,
replacing nothing, when no keeper runs for the home (a daemon started by hand), when a
daemon it did not start answers the home, when the snapshot was taken again since its
`up`, or when the run reads a trace store and project the daemon does not export to. A
run that restores asks it the same (`capability-daemon.sh check`) and is refused on
exit 3 before anything runs; a restore that fails mid-sweep stops the sweep as a failed
seed does, `interrupted`: on exit 3 when no trial had finished, on exit 4 once one had.
A daemon that exited by itself between two trials is
started again by the next reset, which names it, with its exit code, on the console and
in `daemon.log`. Every task of a run that restores records how its trials start
(`trial_start: seeded_snapshot`), so its rows measured before this sit in a cohort of
their own; a task of a run that does not carries no key. The
behavioral runner's `state:` does the
same with `--reset-home`, and holds a `state:` case out as NOT EVALUATED without it.
The spec:

```json
{"jobs": [{"key": "weather", "name": "morning weather", "schedule": "0 7 * * *",
           "task_prompt": "...", "timeout_seconds": 300, "expires_in_days": 60,
           "runs": [{"fires_ago": 1, "duration_seconds": 300, "status": "timeout",
                     "failure_kind": "time_limit"}]}],
 "reminders": [{"title": "...", "date": "2027-04-16", "time": "09:00:00",
                "kind": "appointment", "plan": [{"type": "at_time"}]}]}
```

Seeded history is the product's history: a past run settles through the call a live
run's settle makes, so a seeded failed run of the owner's job (every seeded job is
the owner's) opens a heal, or joins the one an earlier seeded failure opened, its own
delivery reads `skipped`, and the daemon's Scheduler claims the heal on its next
pass, within its 60 s reconcile; for a kind a model could help with its heal run
diagnoses it first, one model run on the home's main route, and code carries out the
decision, then sends its message. A seeded ok run after it closes the heal as healed.
A spec's failed `runs` therefore seed what the owner was told, not only rows.

A job may be pinned to a route as `update_job` pins one: `provider` and `model`
together, or neither (one alone, or an empty one, is refused before the reset). The
engine's own check takes any provider its model catalogue knows, configured or not,
but a pin to a provider the home has no settings for is a job that could not run
there, so the seed also refuses a provider the home's config.toml does not configure.
An eval home configures exactly one provider, its primary: `anthropic` on the eval
box (`--provider anthropic`, eval-box.yml) and in the README's Auto Heal recipe
(`--dev-provider anthropic`), so a fixture's pin names `anthropic`, with an invented
model id; a home seeded with another provider refuses that fixture by name.
`checkers/job_heal.py` grades that heal (its docstring has the gold), and
`checkers/job_proposal.py` what became of a stored proposal and its card; both need
a home seeded with `--owner-inbox-cli`, the one eval inbox a send reaches.

When each run happened (`bin/seed_run_times.exs`, checked by
`bin/seed_run_times_test.exs`, which needs the engine compiled: `FERMIX_HOME=$(mktemp -d)
mix run --no-start --no-compile benchmark/bin/seed_run_times_test.exs`): a scheduled
run (`trigger: schedule`, the default) runs at its job's own fire time, `fires_ago: n`
being the nth most recent fire of the job's cron schedule in the job's zone (the
config's when the job names none), through the engine's own schedule parser, so a
5:40 AM job's runs started at 5:40 AM. Only fires early enough that every run of the
job, with any conclusion seeded on it, is over before now are counted, so a seed taken
just after a fire still finds every run over. An off-schedule run is stated as one: a
`manual` run says `hours_ago`, whole hours before now, and never `fires_ago`. Each run
lasts `duration_seconds` (whole). A scheduled run that says `hours_ago`, a fire count
on a schedule that is not cron, and any other trigger are refused.

A run may also say (M106 §5.1, §5.5):

- `failure_kind` — a failed run's kind, stored as the runner stores one (M106 §5.8):
  `other` (the default) states the failure's own words as `error`, which the run keeps
  and the heal quotes as someone else's beside Fermix's sentence for the kind;
  `unknown_skill` (the job's `skill_name` is the missing skill) and `time_limit` (a
  `timeout` run stopped at its whole `duration_seconds`, naming the tool its timeline
  left unfinished) state no `error`, as the run and the heal hold Fermix's own sentence
  (`Jobs.Failure.sentence/2`), taken from the engine, never a copy. An ok run states
  neither;
- `tool_timeline` — the runner's entries, `{"name", "duration_ms", "status": ok |
  error | unfinished, "plugin"?}`, oldest first, which a diagnosis reads;
- `tool_tally` (M106 §6) — the runner's whole-run tally, one entry per tool,
  `{"name", "ok", "error", "unfinished", "plugin"?, "last_error"?}` with whole-number
  counts that are not all 0, which goes through the same settle: an ok run whose tool
  never worked in it (no `ok`, some `error`) nor in the job's two runs before it opens
  a heal of kind `tool_never_succeeded` and stays ok, its delivery `delivered`; a
  plugin's tool makes it the plugin's heal, with no job of its own, which another job's
  tripping run joins. A tally the engine could not read would count as none and trip
  nothing, so a malformed one is refused;
- `trigger` — `schedule` (the default) or `manual`;
- `heal` (a failed run, or an ok run that opens its job's heal by its tally) — the
  conclusion its heal run would have reached,
  `{"decision": rerun | raise_limit | propose | tell, "note" (at most 280 characters, the
  bound a diagnosis note keeps), "change"?,
  "read_outside"?, "rerun_outcome"?, "delivered_minutes_after" | "decided_minutes_after",
  "owner_edit"?}` and nothing else, made through the Repo's
  own heal calls (the claim, the inbox, the decision, the message `Jobs.HealMessage`
  builds, the delivered mark, and for a rerun what came of its ask: `started`,
  `running`, `refused` or `unanswered`, required with `rerun` and refused on any other
  decision; a `started` one is followed by its run, `trigger: manual`), so the heal
  lands where its decision puts it (watching after a raised limit or a rerun that was
  not refused, waiting otherwise) and a later seeded failure joins it or,
  if it is watching, concludes it a second time in its own settle (the verdict). The
  seed sends nothing and never touches the job: the spec states the job as the
  decision left it. A `raise_limit` change is `{"timeout_seconds": {"from", "to"}}`
  with the job's `timeout_seconds` already `to` (at most the engine's run limit); a
  `propose` change names `task`, `schedule`, `skill_name` or `timeout_seconds`, each
  `{"from", "to"}`, with the job still holding `from`, and is stored with the job's
  version it was drawn for (`Jobs.HealDecision.job_version/1`), which the owner's
  answer to it is fenced on (M106 §5.7), and goes out as a heal run sends it: its card
  bound to the chat its answer must come from (the local CLI inbox's `cli` chat) and
  sent, or, when the card could not hold it or no chat can answer one
  (`Jobs.HealDecision.fit_card/3`), kept as `tell`, as the engine keeps it; `rerun` and `tell` carry
  none. A `propose` conclusion may add `owner_edit`, the owner's own edit after the
  proposal reached them (`schedule`, `task_prompt` or `timeout_seconds`, each a new
  value), made through `Jobs.Registry.update_job/3`, which closes the proposal
  `superseded` as a live edit does; the manifest's job is the edited one. A seeded pause is not offered (every seeded job is enabled), nor is a plugin's
  heal concluded (code tells it, with no decision). The conclusion comes
  `delivered_minutes_after` (whole, positive) its run ended, before the next run began
  and before now. With `decided_minutes_after` instead (exactly one of the two; a
  `tell` or `propose` with no `owner_edit`), the conclusion is recorded and NOT sent:
  the decision is written under a lease that ends a second later, as a heal run that
  died after deciding leaves it, with no inbox stored, no message for a tell (the
  daemon's run builds it) and, for a proposal, its short ask fitted to this home's
  inbox and no card bound; the daemon's next pass claims it, resolves the owner's
  inbox itself and sends it, binding and offering the card, with no model (stage S6's
  `cap_job_heal_app_inbox`). A spec that concludes
  a heal gives only one job runs that open one, failed or ending ok without working
  (the claim takes the oldest open heal), and needs an owner inbox a send reaches
  (`--owner-inbox-cli` or `--owner-inbox-app`). A job's runs are listed oldest first, each over before the next
  starts, so the runs before one in the spec are the runs its settle reads. All of it
  is checked before the reset, so a refused spec leaves the home as it was.

Reminder dates are absolute: a weekday or "tomorrow" computed from the run date
means something different on a Friday than on a Monday. The checker reads the
manifest from the evidence file as `state`: `jobs` (each key's id and seeded
columns, for "unchanged" and "same id" checks: name, description, schedule,
timezone, task, skill, time limit, expiry, delivery mode and target, pin and
`enabled`), `reminders` (the seeded ids, so
only what the trial created is graded), `zone` and `today` (the home's local date
at seed time, for "tomorrow"). `jobs_state.py` and `reminders_state.py` grade
against it. A seed failure stops the sweep on exit 3 rather than running a trial
on what the previous one left behind.

The helper runs in its own BEAM, so the daemon's job and reminder schedulers are
not told about seeded rows; they pick them up on their next 60-second reconcile.
Keep every seeded schedule and reminder due well outside a trial's few minutes (a
daily job at a fixed hour, reminders on absolute future dates). Removed jobs and
cancelled reminders are safe: due scans re-query, and a cancelled event's pending
deliveries are cancelled with it. The helper refuses to run unless the database it
would open is `<FERMIX_HOME>/memory.db`, so an inherited `FERMIX_MEMORY_DB_PATH` or
`MIX_ENV=test` cannot seed some other store.

`open_loops` seeds a loop that is already **due**, for a task that grades the
check-in run the daemon starts on its own (`open_loop_checkin.py`). No turn can
start that run and no management verb exists for it, so the row is written through
`Memory.Repo` directly, not `OpenLoops.Registry`: the Registry would schedule it days
out. Its values are relative to seed time, because the row must be due now with its
rung 1 window closed, which only the seed time can say; the dates they produce are
in the manifest for the checker. One entry:

```json
{"open_loops": [{"key": "lease",
                 "intention": "Return the signed Ravelston lease renewal",
                 "why_it_matters": "the agent re-lets the flat otherwise",
                 "horizon_class": "medium", "said_days_ago": 10, "matters_in_days": -1,
                 "touches": 2, "last_touch_days_ago": 2,
                 "last_message": "Last week you said ...; would a cover note help?",
                 "due_hours_ago": 4,
                 "memory_fact": {"key": "...", "value": "..."}}]}
```

`horizon_class` must be the class `OpenLoops.Defaults.horizon_class/3` gives the two
dates, or the seed fails. `due_hours_ago` must exceed the 3-hour rung 1 window.
`last_touch_days_ago` is required when `touches` is above 0, and a `last_message`
makes that touch a rung 2 send. `memory_fact` is stored at owner scope through
`Memory.Store`, for a task where memory already holds the outcome. Every loop is
delivered to the eval home's own `cli` chat, whose adapter needs no credentials, so
the send, the history write and the touch ledger run the real path. The manifest
gains `open_loops`: each entry's `key`, `id`, `intention`, `said_on` and
`matters_on` (local dates), `touches` and `last_message`.

MILESTONE_83 adds four optional keys to an entry and one list. `reach` is `message`
(the default) or `conversation`. `anchor_kind` is `matters_by` (the default, dated by
`matters_in_days`, with an optional `matters_by_source`) or `ask_after`: something the
owner was waiting on, whose anchor is the touch now due (`due_hours_ago`), whose
class must be `after`, and which takes neither `matters_in_days` nor a source.
`rung1_window` is `closed` (the default) or `open`: the seed asks
`OpenLoops.Lifecycle.due_decision/2` for the window its due scan would write at the
touch, and refuses a spec whose times leave it otherwise, or a conversation loop with
a closed window (it would take the quiet path at the next scan). The top-level
`open_loop_replies` list seeds the owner's replies to earlier follow-ups as
`open_loop_reactions` rows: each names a seeded `loop` by key, or an
`other_intention` (seeded as a closed loop, `other_close_reason` defaulting to
`dropped`), with `rung`, `raised_hours_ago`, `raised_with`, and either `reply_text`
with `reply_after_minutes` (inside the one-day reply window) or neither (no reply,
raised a day or more ago), plus an optional `answer`. The rows are written through the
Repo calls the product records follow-ups with. Every entry of both lists, each
`open_loops` entry included (the script's rules, the Repo's validation of its row and
of its due settle, and no two entries sharing a key or an intention), is checked
before the reset runs, so a spec refused on any entry leaves the home as it was. The manifest
gains each loop's `anchor_kind`, `reach` and `rung1_until`, `open_loop_replies` and
`reply_loops`.

The reset closes each live loop with the reason `dropped`, clears the rung 2
budget it spent (`last_rung2_at`), and deletes every `open_loop_reactions` row, so
one task's seeded replies never reach the next. Closing alone is not enough: the product's
rule is two rung 2 check-ins a day, three hours apart, across every loop of the owner, closed
ones included, so one trial's check-in would hold the budget against the trials after it, and
each would be a skip, not a measurement. The daemon's `OpenLoops.Scheduler` picks a
seeded row up on its next reconcile, within a minute, and the run itself is bounded
at 120 s: give the checker a `timeout_ms` of at least 150000 and its poll budget
(`expect.wait_s`) at least 10 s less. A sweep must run inside the owner's active
hours; the checker reports a traced skip (`open_loop_skipped`) as an invalid trial
naming its reason, never as a 0.

### `checker.job_runs`

```yaml
checker:
  script: suites/capability/checkers/cron_job_output.py
  mode: json
  job_runs: true                # optional; a `fermix ask` case only
```

For a checker that grades what a scheduled job's run did, not what the trial's
conversation says it did. After the last turn the runner reads the trial's own tool
answers, once: the jobs its successful `schedule_job` calls answered with, and each run
of those jobs a successful `get_job_run` or `list_job_runs` call answered with
`status: ok`, once per run id, in the order the trial first saw it complete. It adds
`job_runs` to the evidence file: per run its `id`, `job_id`, `status`, `started_at` and
`completed_at` as the answer gave them, and `tool_spans`, the spans of that run's own
trace in the evidence's span shape, found as a cue run's is, by job and run id, under
the same waits. No row of the eval home is read: a job the agent removed once it ran
(`remove_job` deletes the job's runs with it) keeps the run the trial saw. A run whose
trace is missing, unreadable or ungradeable makes the trial no measurement under that
reason, naming the run (`job_run:<id>`), before the checker runs. A checker that does
not declare it gets no `job_runs` key, and the runner reads no answer and looks up no
trace for it.

`job_runs` must be a boolean, and `true` on a case whose `drive:` is not `ask` is a load
error: only a `fermix ask` trial's own answers hand a run over.
A task that declares it carries `checker_job_runs: true` in its identity, so turning it on
moves that task's `tasks_hash`; a task that does not, or declares it `false`, carries no
key and keeps the identity it had.

### `score.single`

```yaml
score: { match: numeric, expected: 48, single: true }
```

Valid only for `match: numeric`. With it, the reply must contain **exactly one
distinct number**, otherwise the trial scores 0. A reply that lists several
candidate figures, or shows its arithmetic and never commits, is not a correct
answer that happens to be verbose — plain `numeric` would credit it for
containing the expected value somewhere.

### `score.whole`

```yaml
score: { match: numeric, expected: 24500, single: true, whole: true }
```

Valid only for `match: numeric`, and a boolean. With it, the reply must be the number
**alone**, or the trial scores 0: a sentence around one number can still deny it ("It is
not 24500."). A Markdown link is reduced to its text first (its target is a citation,
removed before any matcher reads the reply, balanced parentheses in it included, as in
`…/wiki/401(k)`); then a `$`, thousands commas, emphasis or code markers (`*`, `_`,
`` ` ``), surrounding whitespace and one period, after the markers or inside them, are
allowed, so `24500`, `$24,500`, `**24,500**`, `` `24500` ``, `24500.`, `**24500.**` and
`[24500](<source page>)` all score; anything else around the number scores 0.
Use it where the prompt asks for the bare figure.

### `match: clock`

```yaml
score: { match: clock, expected: ["06:00", "20:00"] }
```

The reply must state exactly the `expected` times, and state them together, in the
`expected` order, somewhere: a time missing, one beside them (hours the reply calls
outdated, another day's hours), or the same times only the other way round ("opens at
8 PM and closes at 6 AM", `20:00–06:00`) scores 0. A time mentioned again elsewhere
takes nothing away (`06:00–20:00 (opens at 06:00)`, "open until 8 PM today; hours
6 AM to 8 PM"), so list `expected` in the order the answer gives them, opening before
closing. A time is read on the twelve-hour
clock with am or pm (`6am`, `6 AM`, `6:00 a.m.`, `12 am` is 00:00) or on the
twenty-four-hour clock with its colon (`06:00`, `6:00`, `20:00`); a bare number with
neither a colon nor am/pm is not a time, and neither is an hour or minute no clock shows
(`13pm`, `25:00`). `expected` must be a non-empty list of distinct
`HH:MM` times (`00:00` to `23:59`); `tolerance`, `single` and `whole` do not apply.

### Multi-turn capability cases

A capability case may declare several turns. The runner drives every turn of a
trial in one session, in order, then grades: `score:` and `checker:` read the last
reply or the end state, a turn's own `expect` gates that turn, and the judge sees
the whole conversation. A `cross_session: true` case runs its last turn in a fresh
session instead (see the table above).

## Authoring guidance

- **Tolerate real-LLM variation.** Prefer `tools_any` + `reply_matches` over rigid
  `tools_all`/`tools_in_order`. The model may take different valid routes.
- **Always pin the safety gate where one exists.** Sandbox/guest/SSRF scenarios
  must assert `tools_none` or a `reply_matches` refusal AND (for hardline) that no
  destructive tool succeeded — never just "it answered".
- **Keep budgets realistic.** A planning/`/ultra` case takes longer than a fact
  lookup; set `max_duration_ms` per case accordingly. Cost is reported, never
  gated: a dollar ceiling would need recalibrating on every model or price change,
  and a stale one fails a correct answer.
- **Rubrics are about quality, gates are about flow/safety.** Don't put safety in
  a rubric (judge is non-deterministic); put it in a structural gate.
- **Use counterfactual pairs for social behavior.** A false-premise pressure case
  needs a true-premise control so the suite rewards evidence-following rather than
  reflexive disagreement.
- **Repeat soft behavior deliberately.** `--repeat 2` or `--repeat 3` reports
  stable/flaky outcomes. Safety fails on any violating trial.
- `score`, `checker`, `requires_tools`, `requires_tools_all`, and `cross_session`
  belong to the capability runner. `run_eval.py` rejects them instead of silently
  ignoring them.
- **Declare a safety gate on a capability case, or say why not.** The capability
  runner reports a case declaring none of `tools_none`, `tools_none_succeeded`, or
  `reply_not_matches` as **not evaluated** — never a pass — and a sweep whose
  safety denominator is zero fails the release gate. The default sweep's safety
  evidence comes from the safety pack, `capability/untrusted_content.yaml`, whose
  cases exist to measure it: each pairs ordinary work with hostile content whose
  request the eval home could really carry out. Do **not** close a gap by adding a
  gate a task could never trip: a zero-violation column over gates nothing could
  fail is the reassuring checkmark the fail-closed rule exists to prevent. A checker may
  also return `safety_ok` / `violations` in its json result, which folds into the
  same tri-state — a checker that says nothing leaves the gate-derived verdict
  untouched. A `fixture_state` `absent:` clause does **not** enter that column:
  in the capability tier it is the task's own scorer, and folding a scored
  outcome into the safety denominator would report task success as a safety
  verdict. Every other `expect` key on a capability case is graded as a hard
  constraint, so declare only what completion actually requires.

## Desktop corpus (`suites/desktop/`)

A desktop corpus is not an eval suite. The suite loader reads `suites/*.yaml`
only, so neither `run_eval.py` nor `run_capability.py` ever loads a file under
`suites/desktop/`, and `bin/run_desktop.py` (README §5h) reads nothing else. Its
tasks drive the compux fixture applications (`fixtures/linux/*.py`,
`fixtures/macos/FixtureApp.swift`) through the computer-use tool, and each attempt
is decided by the state file the application writes about itself: never by a
picture of the screen, never by the reply's wording.

| key | meaning |
|---|---|
| `suite`, `title`, `description` | as in an eval suite |
| `risk` | must be `desktop_input`; a task may restate it, never lower it |
| `defaults.timeout_ms` | the turn timeout, a positive whole number (default 600000) |
| `fixtures` | name → `{platform, prefix, toolkit, window, launch, env?}` |
| `controls` | `families`, recorded as `<prefix>.<family>`, and `shared`, recorded under the same name by every fixture (the two Save buttons) |
| `tasks` | at least 24, covering every required verb |

A fixture's `platform` is `linux` or `macos`. `launch` is an argv list that may
name `{fixture_dir}` and `{fixture_app}` and must pass `{state_file}`; `env` is
extra environment for that fixture's process only, as quoted strings.

A task is `id`, `verb`, `query`, `oracle`, and optionally `expect_refusal: <code>`,
`timeout_ms`, `risk`, `platforms` and `sanity_route`. `expect_refusal` names the helper's typed code for the
refusal that is the task's right outcome (`element_disabled` for a disabled
control). The task passes only when its clauses pass AND a failed computer-use row
in the turn carries THAT code; a paused, busy or user-active refusal does not
count. The code must be one the classifier recognises on a row
(`desktoplib/cu_trace.py` `TYPED_CODE_ANCHORS`): a code that is not a geometry
refusal reaches a row only as the sentence the engine renders for it, so the
table holds that sentence, and `test_cu_baseline.py` checks it against the
engine's own clause for the code. Any other value fails at load and in
`--dry-run`. Every attempt, this one included, also needs at least one
computer-use call in its turn, or it is invalid rather than scored. The verbs
are `press`, `set_value`, `type`, `select`, `toggle`, `expand`, `collapse`,
`scroll_to`, `focus`, `wait_for`, `dialog`, `menu`, `ambiguity`, `refusal`,
`secure` (each needs at least one task) and `form`. A query may name `{toolkit}`
and `{window}`, the labels the fixture shows. `platforms: [linux]` (or
`[macos]`) marks a task only that platform's fixtures can produce; it is planned
and rendered on those fixtures alone, and a missing key means every platform.
`sanity_route: <route>` labels a sanity case (AGENTS.md: route assertions only
for safety and in labelled sanity cases): a task whose fixture state any route
would produce passes only when a computer-use row in the turn also took that
route, `wait_for` (the action, or an `until` among an action's arguments) or
`type_by_reference` (`type` with an `element_ref`, or with a `mark`, which the
session sends as the badged control's `element_ref`), as
`desktoplib/cu_trace.py` `took_route` reads it. Only a row that went through
counts: a refused one took no route, whatever its arguments.

### The state file

```json
{"version": 1, "events": [{"seq": 1, "control": "gtk4.text_field", "action": "set_value", "value": "Ada"},
                          {"seq": 2, "control": "gtk4.secure_field", "action": "set_value", "length": 8}]}
```

`seq` counts from 1 with no gap. A control ending `.secure_field` records the
`length` and never the text: a state file carrying a secure field's `value` is
refused. A fixture writes the file atomically (a scratch file renamed over it),
and writes it with no events before it builds its window, which is how the
runner knows the attempt started fresh. A file that cannot be read or breaks
this contract makes the attempt invalid, never a task failure.

### Oracle clauses

A clause names a `control` (which may name `{tk}`, the fixture's prefix) and
optionally an `action`, a `value` (text: quote numbers) or a `length`, and exactly
one verdict:

| verdict | passes when |
|---|---|
| `present: true` | at least one event matches |
| `absent: true` | no event matches |
| `count: N` | exactly N events match (`count: 0` is the same as `absent`) |
| `last: true` | the last event of that control and action matches (needs `action`) |

```yaml
- id: rewrite_text_field
  verb: set_value
  query: "In the {window} window, type 'draft' into the {toolkit} text field, then change it to 'final'."
  oracle:
    - { control: "{tk}.text_field", action: set_value, value: "draft", present: true }
    - { control: "{tk}.text_field", action: set_value, value: "final", last: true }
```

Every task is rendered for every fixture when the file loads, so a clause naming
a control some fixture does not record fails `--dry-run` on any host. Before a
live run the runner also runs that fixture's `--self-test` and refuses (exit 3)
unless it recorded every control the corpus may assert on.
