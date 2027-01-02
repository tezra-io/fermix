# Architecture

This document describes the high-level architecture of Fermix. It is a code map,
not an exhaustive design spec. It should help a contributor answer two questions:
"where does this behavior live?" and "which boundary am I crossing?"

For milestone-level design history, see the files under `docs/design/`. Those
documents explain why individual systems were added. This file describes the
current shape of the repository. Working rules for contributors and coding agents
live in `AGENTS.md`.

## Bird's Eye View

Fermix is an Elixir umbrella application for a self-hosted AI assistant.
Messaging channels, the Phoenix web app, the local companion sockets, and the
agent runtime run in one BEAM VM. The engine can start a private coding worker in a second VM from the same package. There are no HTTP bridges between Fermix
applications.

A chat turn:

1. A channel adapter receives platform input (webhook, long poll, local socket,
   or CLI) and normalizes it into a `FermixChannels.Gateway.Message`.
2. `FermixChannels.Gateway.ingest/2` authorizes the sender, builds the reply
   function, runs the attachment pipeline (`Gateway.Attachments`: fetch,
   classify, render, transcribe audio), runs slash commands, and hands the turn
   to `Gateway.Queue`, which runs one FIFO turn at a time per conversation.
3. The queue checks a turn-state snapshot out of `FermixCore.Agents.MainAgent`
   (the cached runtime context: bootstrap prompt, prompt memory, capability
   profiles, provider routes) and runs `FermixCore.Agents.TurnRunner` in a task.
4. `TurnRunner` loads the conversation's history, compacts it when needed,
   persists the user message, and calls `FermixCore.AgentLoop`.
5. `AgentLoop` calls the provider route chain, executes tool calls through the
   run's capability snapshot, and loops until a final response or a bounded stop.
6. The queue delivers the reply through the channel's reply function;
   `TurnRunner.commit/4` then records the turn and starts post-reply work
   (compaction, memory review).
7. History, memory, prompt resources, jobs, and other durable state are written
   to the core-owned SQLite database; traces and logs go under `FERMIX_HOME`.

`fermix_channels` depends on `fermix_core`; `fermix_web` depends on both.
`fermix_core` depends on `fermix_nif`, the `compux` library, and (in dev and prod
builds) `fermix_opik`, but never on channels or Phoenix. Where core needs a
channel-side implementation at runtime (delivery adapters, the voice bridge,
queue status, mobile management), `fermix_channels` registers it in application
env at boot or config names it, and core resolves it when needed.

## Code Map

### Root Umbrella

The root `mix.exs` defines the umbrella, the releases, and the `mix quality`
alias (format check, `compile --warnings-as-errors`, `credo --strict`,
`dialyzer`, `test`, run in the `:test` env). There are three releases:

- `fermix`: the Burrito standalone binary (macOS and Linux, arm64 and x86_64)
  behind the Homebrew formula.
- `fermix_app_engine`: a plain release tree with web assets and an engine
  manifest, bundled into the macOS app.
- `fermix_linux_package`: the engine for the Linux packages, with a
  package-owned musl loader.

Configuration lives in `config/`. At boot it is layered in this order:

1. compile-time defaults from `config/config.exs` and `config/<env>.exs`
2. the persisted `config.toml`, hydrated by `config/runtime.exs` through
   `Setup.ConfigStore.bootstrap_runtime_config/1` and restated so a release's
   `sys.config` cannot reset it
3. a fixed set of environment-variable overlays in `config/runtime.exs`
   (secrets, paths, channel tokens and allowlists, the bind address, and similar
   deployment values)

After boot, setup and management writers persist a new snapshot and apply it
with `ConfigStore.apply_snapshot/2`; environment overlays are not re-applied then.

Architecture Invariant: `config.toml` is the source of truth for settings.
Environment overlays apply only at boot, and a new setting does not get one
unless it is a secret or a feature flag (`AGENTS.md`, rule 12).

### `apps/fermix_core`

This is the runtime core and the main API boundary for the rest of the umbrella.
It owns agents, providers, capabilities and tools, memory, prompts, setup and
readiness, scheduled work, the sandbox, the coding harness, plugins, the
companion protocols, and traces.

`FermixCore.Application.start/2` first picks a `BootProfile` (`:app_engine`,
`:standalone_cli`, `:linux_package_cli`, or `:source`) from the compiled-in
`BuildInfo`. A CLI verb that needs no daemon runs and halts before the sibling
applications start. A daemon's boot first takes the home's lock, the file
beside its control socket (`Fermix.CLI.Daemon.Lock`), and holds it until the
application stops: a boot that finds it held starts nothing and writes
nothing, so one engine at a time serves a home and settles what the one
before it left. Then it checks `auth.json` permissions, installs the
redacting logger, attaches telemetry, and starts the core tree under
`:rest_for_one`, in this order:

1. command hosting, `FermixCore.TaskSupervisor`, `Memory.HistoryWriter` (the
   conversation store's queue of durable writes, ahead of `Memory.Repo` and
   the store so that it outlives both), the `FermixCore.Finch` HTTP pool, and
   `Trace`
2. `Auth.TokenSupervisor`
3. `Browser.Supervisor`
4. `Capabilities.Registry` and its seeders (built-ins, sandbox commands, the
   plugin installer and plugin tools), then `SkillRegistry`
5. MCP status and `MCP.Supervisor`
6. `Memory.Repo`, `Prompt.TemplateReconciler`, `ConversationStore`, and
   `Memory.Store`
7. secret, boot, restart, and sandbox-environment state (`BootReport`,
   `RestartState`, `Sandbox.EnvHealth`)
8. `AgentSupervisor` and `MainAgent`
9. the job, meeting, and temporal schedulers with their delivery supervisors,
   `OpenLoops.Scheduler` and `OpenLoops.CheckInSupervisor` (on a primary
   with open loops and memory on),
   `Harness.Supervisor`, and `PhoneCalls.Supervisor` (always, primary-only)
10. children gated by config, platform or role: the daemon socket
    (`Fermix.CLI.Daemon` and the management workers), the native host,
    `Realtime`, `ComputerUse` and its screen seat, `ComputerHistory` (on the
    primary and on a machine with a recorder), and `SkillCuration.Scheduler`
11. late children, the primary's except the move's progress
    (`Home.MoveProgress`, which a linked computer runs too): the companion
    origin backfill, the move's progress, `Computers.Registry` and
    `Computers.Calls`, the trip placer and day turn, `Home.ReleaseTable`, and
    `Home.Snapshot.Scheduler`
12. `Cues.Supervisor`, last, only with cues enabled (see `FermixCore.Cues`
    below)

Items 9 to 12 are the daemon's own: they settle at their start the rows no
worker of their VM holds, tick, claim work or serve, which only the home's one
engine may do. So a boot that is not a daemon's, and holds no lock (`fermix
memory`, a supervised `fermix setup`, `iex -S mix`, `mix run`, `mix test`),
stops after `MainAgent` (`FermixCore.Application.supervision_children/3`),
whether or not a daemon serves the home beside it. The engine's own work
before `MainAgent` is the daemon's alone too, and the list tells each child
that has some: in any other boot the browser bridge opens no socket, the
plugin installer makes the store's directories and runs no boot sweep (which
deletes the token files a running daemon's signed-in plugins read), the
plugins a move brought are not installed again, and `MCP.Supervisor` is there
and starts no server. The channels application asks the same question
(`FermixCore.Application.daemon_boot?/1`, the one definition): a source run
that is not the daemon's starts no transport, no link to another computer, no
enrollment window, no accessories watcher and no boot sweep, serves neither
socket and holds no transport for setup
(`FermixChannels.Application.boot_plan/4`).

Architecture Invariant: core is the only place where agent runtime state, memory
state, prompt composition, capability state, and provider calls meet. Channels
and controllers normalize input and delegate. Turn scheduling, delivery, and
streaming stay in `FermixChannels.Gateway.Queue`.

### `FermixCore.Agents`: Main Agent and Turns

`MainAgent` is the persistent top-level agent process. It caches a
`RuntimeContext` (bootstrap prompt, prompt memory, operator and guest capability
profiles, runtime section) and hands out turn-state snapshots, freezing the
Computer History gate, the provider routes and, for an owner's chat turn, the
Live call in the chat (`Agents.LiveCallTurn`, asked of `VoiceBridge`) for each
one. The route chain is
built at init, so a provider change needs a restart.

`TurnRunner` runs a turn inside the queue's task: history, preflight
compaction, persisting the user message, `AgentLoop`, `[:fermix, :agent, ...]`
telemetry, and `commit/4` after delivery. Conversation identity is
`Agents.ConversationKey`: `{channel, chat_id, thread_scope}`, with `thread_ts`
as the canonical thread identifier when present. It takes one override, with
two users: Channels names the conversation a message runs in when it is not
the message's own, so the queue lane, the history, the commit and the memory
review all agree. A trusted Live hand-off names it in its `voice_call` map
(`Agents.VoiceCall`, believed only on an operator message on the `voice`
channel); a phone message carries the Mac's chat in `conversation_key`, which
only `Gateway.ingest/2` sets, from the adapter (M56 D9).
A phone call's backend turn (`Agents.PhoneCallTurn`) is chosen before anything
of the owner's turn is composed: it derives its whole context itself, keeps
no history, starts no memory review, and runs at a low reasoning effort of its
own whatever the owner's routes carry (`Providers.RoutingOverrides.apply_effort/2`,
clamped per provider and model), since someone waits on the line for its
answer. `Agents.RequestIdentity` mints one
owner request's identity once per turn (and once per function call on a
Realtime session), which a tool whose effect outlives the turn records, so a
repeated call inside that request finds what it already started; a call the
access gate parked, and the request the grant resume re-runs after the owner's
`/confirm`, keep theirs.

Architecture Invariant: `MainAgent` and `TurnRunner` do not know how Telegram,
Slack, WhatsApp, Discord, Signal, ACP, mobile, voice, or CLI replies are
delivered. The reply function stays with `Gateway.Queue`.

### `FermixCore.AgentLoop`

`AgentLoop` is the bounded LLM/tool loop. It takes the provider route chain, a
capability snapshot, the allowed tool names, the caller's trust policy, and a
context map, and returns the response with iteration, token, and
`tool_failures` counts.

Important bounds live here:

- max iterations: the loop's own default is 25; callers pass
  `Agents.IterationLimits` (100 for interactive turns, sub-agents, and scheduled
  jobs, set in `config/config.exs`, not `config.toml`), and fan-out workers get 40
- two continuation retries, and provider failover only on the first call
- repeated-tool-call detection that warns once and aborts on an unbroken run of
  repeats
- at most one channel side-effect call per iteration
- a loud failure when images reach a model without vision

Compaction is not part of the loop; `TurnRunner` compacts before and after it.

Architecture Invariant: provider responses and tool results are data flowing
through the loop. Tools are dispatched by name from a per-run capability
snapshot built when the loop starts, never hard-coded in the loop.

### `FermixCore.Providers`

`Providers.Adapter` is the provider behaviour (`chat/3`, `continue/3`,
`to_provider_tools/1`, `parse_tool_calls/1`, `parse_response/1`, and optional
`supports_streaming?/0`). The static `Providers.Descriptor` registry is the
single source of truth for the supported providers: `openai_codex` (OpenAI
Codex, Sign in with ChatGPT on the person's plan), OpenAI (API key), Anthropic
(API key or subscription OAuth), xAI (API key or Grok OAuth, shown as
SpaceXAI), OpenRouter, Mistral, Venice, Vercel AI Gateway, and a keyless local
Ollama. Each entry names the adapter module, auth modes, secrets, config keys,
and whether the provider supports reasoning effort. Adapters include
`OpenAI.ChatCompletions`, `OpenAI.Responses`, `OpenAI.ChatGPTPlan` (OpenAI Codex
on the public Responses API), `Anthropic.Messages`, and `XAI.Responses`; OpenAI
is `:routed` (model + base_url pick Responses vs ChatCompletions). OpenAI Codex
ships no model catalog: `ModelListing` reads the signed-in account's list, and
after a sign-in `Setup.LiveModel` sets the configured model to the first listed
one when the list does not have it. OpenAI, Anthropic and xAI are
vendor-listed: `Providers.ListedModels`, the daemon's core-tree child right
before the cue tree, reads each one's own model list with its API key after boot and daily
(`ModelListing.vendor_models/2`, filtered by the pure `VendorModels`) and
publishes it through `:persistent_term`; the pickers read
`ListedModels.offered/1`, which is the shipped `ModelCatalog` list while none
is held. Per-model facts always come from
`ModelCatalog.entry_for/2`, which gives a newer version of a shipped id that
id's facts (the newest of its family at or below it) and an older one none.

`Selection` builds the primary-plus-fallback chain (at most one provider may be
marked `primary`), `RouteResolver` resolves a route to `{route_key,
adapter_opts}` (with Fast mode, the `fast` key of the `openai` and `anthropic`
blocks, it asks for the vendor's fast tier only where the model has one,
`ModelCatalog.fast?/2`, and the route takes it, and every call on such a route
reports the `speed` it ran at), `Adapter.for_route/1` picks the module, and `RoutingOverrides`
applies the `[fermix_core.routing]` model and reasoning-effort overrides for
sub-agents, cron, and meetings. `Failover` and `Transient` classify retryable
errors. Every provider call emits through `Providers.Telemetry.emit_call/3`.

Architecture Invariant: adapters return a normalized turn (`content`,
`tool_calls`, `usage`, `model`, `provider_state`). Agent code should not depend
on provider-specific response bodies.

Architecture Invariant: the supported-provider set and its per-provider metadata
live in `Providers.Descriptor`. Adding a provider is a descriptor entry and an
adapter, plus its model-catalog list, its `Setup.SecretPaths` entry, and its
secret overlay in `config/runtime.exs`, not a sweep of hand-maintained lists.

### `FermixCore.Auth` and `FermixCore.Net`

`Auth` owns OAuth credentials for providers and plugins. `Auth.Store` keeps
versioned per-provider profiles in `FERMIX_HOME/auth.json`, written atomically
with mode 0600. Login flows are per vendor (`Auth.ChatGPT`, Sign in with ChatGPT
for `openai_codex`, under the `chatgpt` profile; `OAuthFlow` with a loopback
listener; `AnthropicLogin`, `XAILogin`, and plugin providers through
`OAuthProviders`), and `TokenSupervisor` runs one `TokenManager` per profile.
Every loopback listener a sign-in opens (the provider, plugin and MCP
sign-ins all run `OAuthFlow`) is recorded in `Auth.LoopbackRegistry` while it
is open, with its port, its deadline and the management caller that started
it (M75 D17): a sign-in a desktop started over the rail (router `:actor`
`{:desktop, device_id}`, threaded through `Management.Auth` to the flow as
`:loopback_owner`) is forwarded there by the channels side, which subscribes
to the registry, and a desktop that cannot listen on the port ends the flow
with `{:loopback_forward_failed, failure}` through `LoopbackRegistry.fail/3`.

`Net.HttpClient` sends outbound HTTP on the shared `FermixCore.Finch` pool,
retrying once on a stale socket and never on a timeout. `Net.Egress` decides how
each connection leaves: direct, or through the HTTP proxy `[fermix_core.network]`
names, in which case pooled requests use the `FermixCore.Finch.Proxied` twin and
HTTPS is tunnelled with `CONNECT`. A direct dial tries IPv6 first and falls back
to IPv4 (`Net.Egress.prefer_ipv6/1`). `Net.TimeoutPolicy`
holds the receive timeout for each request kind, `Net.Tls` the verified TLS
options for WebSockets, and `Net.Guard` the public-URL checks. `Net.PinnedUrl`
pins a public URL to the address the guard checked and builds the request to
it (`Host` and the TLS name keep the original host), for `web_fetch`, link
previews and Cue feeds.
`FermixCore.Timeouts` names the non-HTTP deadlines.
`Net.HttpClient.request_once/3` is the one request retried by neither the
wrapper nor Req, and it says whether a failure provably never left
(`:not_sent`) or may have been acted on (`:unknown`); a GPT-Live phone call's
create uses it.

Architecture Invariant: core boot aborts if `auth.json` exists with a mode other
than 0600. `Net.TimeoutPolicy` has no default, so an unknown request kind raises.

Architecture Invariant: no connector in the BEAM chooses its own way out. Every
`Req` request is routed by `Net.Egress.attach/3` at its adapter, once per hop, and
a transport that cannot tunnel (the WebSocket clients, the pinned remote MCP
connector, the APNs socket) asks `Net.Egress.ensure_direct/2` and refuses a proxied
route. A proxied request whose proxy fails is an error, never a direct dial.
`Net.EgressSurfaceTest` reads the source of every app to hold this. Processes
Fermix spawns (the browser, coding agents, sidecars, the agent's shell) make their
own connections and are outside it.

Architecture Invariant: `auth.json` has two lockfiles beside it, shared by every
VM on the host. Every read-modify-write of the file holds the store lock, and a
refresh, sign-in, import or logout of a profile first holds that profile's lock.
The order is always profile, then store; neither lock is reentrant, and no
locked section calls a `TokenManager`.

### `FermixCore.Capabilities` and Tools

A `Capabilities.Capability` is a struct, not a behaviour: a kind (`:builtin`,
`:skill`, or `:mcp`), an `{m, f, a}` executor, a policy class, and an
`owner_only?` flag, run through `Capability.execute/3`. Built-in tools implement
the `Capabilities.Builtin.Tool` behaviour (name, description, parameters, usage
guidance, `execute/2`), with optional `advertise?/1` and `dynamic_parameters/1`
hooks that decide per turn whether and how a tool is offered.

Architecture Invariant: `Capability.execute/3` is the one invoke boundary (the
agent loop and the realtime voice bridge), and it asks
`Capabilities.AccessGate.admit/3` before the executor. A capability whose plugin
manifest marks it `access_sensitive` runs there only on an attended owner turn,
not from a shared Buzz channel (`Acp.Identity.multi_principal?/1`), that read no
outside content (`:outside_sources`, seeded by `TurnRunner` from
`UntrustedContent.message_sources/1` with a forwarded message and the message's
attachments, a voice note aside, and a Recent Activity note that rendered, then
folded per call by the agent loop from `UntrustedContent.outside_source/3`), or
on a scheduled run whose job names it; otherwise the call is parked in
`AccessGate.Pending` for one owner confirmation, or refused. A built-in marked
`host_command?` meets the same rule where the kernel does not hold commands,
once its turn read outside content. While a parked call waits, the turn (or
Realtime call) that parked it runs nothing else: the loop stamps
`:access_waiting` from the held result itself (the rest of that step included),
the Realtime session from `AccessGate.waiting?/1`, and the gate refuses every
call under it. Every other capability returns on its metadata.

`Capabilities.Registry` is a GenServer over a protected ETS table. Trust decides
what a caller sees: an operator gets every capability; a guest, or a caller with
no trust set, gets read-only tools and never an owner-only one. Registration is
split by source: `BuiltinSeeder` for built-ins, `Sandbox.CommandCapabilities`
for operator-defined commands, `Plugins.CapabilitySeeder` for plugin HTTP tools
(run by `Plugins.ToolExecutor`), and the MCP client for `:mcp` tools. With
deferral on (the default), plugin and MCP tools sit behind `tool_search`,
`tool_describe`, and `tool_call`. Provider adapters, not the registry, format
tool schemas.

Built-in tool families: file read/write/edit, glob and content search, shell,
and `view_image`; git read/write; web (`web_search`, `web_fetch`,
`place_search`, `browser`); skills and delegation (`skill_*`, `subagents`,
`model_routing_config`); memory (`memory_store`, `memory_forget`,
`memory_recall`, `memory_sources_list`, `recall_activity`); scheduled jobs,
with `job_heal_respond` offered only inside a heal run; dated events and
reminders (`event_*`, `reminder_snooze`); open loops (`open_loop_*`,
`open_loop_respond` only inside a check-in run); the owner's lists and trips
(`checklist_*`, `trip_*`); messaging (`send_attachment`,
`react`, and `send_to_channel` to the owner's own inbox on a channel they name);
`voice_call_context` while a Live call in the chat is up; `generate_image`,
`request_directory_access`, `tool_help`, and `tool_result_recall`.
`computer_use`, the coding-harness tools, the meeting tools, and the cue tools
are registered only when their feature is ready.
`phone_call` is registered always, because its switch is live both ways, and
offered by `advertise?/1` on the owner's attended turn only; the text agent's
capability catalog never names it, and a Live call's prompt names it only while
phone calls are on. Its in-call controls (`phone_call_press_keys`,
`phone_call_end`) are in no registry: a phone call's backend turn builds them
from their modules (`Agents.PhoneCallTurn`), so no other turn can see or run
one. `phone_call` meets the access gate as an effect outside the machine: its
module implements the `Capabilities.ExternalEffect` behaviour, so its
capability carries `metadata.external_effect?`, and the gate asks the module
which calls make the effect (only `start`), what the owner reads, and which
context keys a confirmed call runs with. A call asked for after outside content
waits for the owner's confirmation of its exact brief; one that would be
refused anyway is refused before the owner is asked.

Architecture Invariant: tools receive explicit context from the agent runtime
(at least `agent_name` and `conversation_key`). They should not infer
conversation identity, registry state, or provider state from globals.

### Skills and Worker Agents

`Agents.SkillRegistry` discovers skills from three roots: bundled
`priv/skills` and `FERMIX_HOME/skills` (operator trust), and the skill
directories of enabled plugins (guest trust). It seeds bundled defaults only into
an empty default directory and keeps an in-memory snapshot until explicitly
reloaded.

`Agents.AgentSupervisor` dynamically starts `AgentServer` workers. Each runs one
delegated task with its own agent definition, session ID, provider, and parent
metadata; `skill_run` and `subagents` both use them.

Architecture Invariant: skill discovery is tolerant of bad skill files. A
malformed skill, or one whose name collides with a registered capability, is
skipped and logged; it never prevents Fermix from booting.

### `FermixCore.Memory`

Memory has two layers:

- hot-path GenServers and ETS: `ConversationStore` for conversation history and
  `Store` for scoped facts, writing through to the database (the conversation
  store through `Memory.HistoryWriter`, which holds its writes in order, and
  reads a conversation it does not hold whole; whether a store has a database
  at all is decided as the tree is built, none on a device or with memory off)
- durable SQLite: `Memory.Repo`, an Exqlite GenServer in WAL mode over
  `FERMIX_HOME/memory.db`

The same database also holds full-text search, versioned resources, scheduled
jobs and their runs (with the facts, retries and heals behind them,
`job_run_facts`, `job_retries`, `job_heals`), temporal events and reminders,
open loops, the owner's lists and trips, harness runs, meetings, phone calls
(`phone_calls`, migrations 67, 68 and 77), skill usage and curation, the companion
timeline, computer-history rows, and
the inbound channel event ids `Gateway.Idempotency` keeps for 24 hours
(`channel_event_ids`, migration 53, M75), so a provider's retry, or a
Telegram update sent again, that arrives after a restart, or on the new host
after the home moved, is still a duplicate.

Durable memory has two writers, and both end by having `PromptFiles` rebuild
`USER.md` and `MEMORY.md` under `FERMIX_HOME/memory/<agent>/`. `Memory.Reviewer`
is a time-gated background review (daily by default) of the owner's recent
messages that applies add, replace, and archive operations through
`ReviewTools`. `Memory.LongTerm` is the foreground path behind the
`memory_store` and `memory_forget` tools: a save under a category, a correction
by row id, or a forget, applied at once and reported with what actually
happened. `Admission` holds the category and scope policy both writers share,
`Compactor` summarizes long conversations (one summary call a pass, in passes
when a backlog is more than one call takes), and `Search` runs FTS5 lookups.

Architecture Invariant: SQLite is canonical for durable memory. Prompt memory
files are derived prompt artifacts, not the source of truth.

Architecture Invariant: memory review runs after the reply is delivered, in a
supervised task. A failed review records backoff state and never turns a
delivered reply into a failed turn.

Architecture Invariant: the owner's memory is the owner's. A guest's turn is
never sent `USER.md` or `MEMORY.md`, never starts a review, and what a guest
says is stored marked as theirs, so no review reads it, in a shared chat
included. A request the owner asked aloud on a Live call is stored marked
spoken, and no review reads it either.

### `FermixCore.Prompt`

Bootstrap files live in `FERMIX_HOME/bootstrap/<agent_id>/`: `IDENTITY.md`,
optional `SOUL.md`, `FERMIX.md` (operating rules; `BootstrapRename` renames a
legacy `AGENTS.md` at boot), `REALTIME.md` for realtime voice sessions,
`LIVE.md` for the Live voice frontend, and `GROK.md` for the Grok one.

`PromptComposer` exports prompt parts by cache tier, stable first: identity,
soul, operating rules, realtime rules when relevant, the generated runtime
section (capabilities and skills), then volatile prompt memory. A main turn
sends `stable ++ runtime ++ extra system ++ volatile ++ history ++ user`, with
per-turn notes (channel presentation, the current date, recent activity) added
to the leading system messages. Scheduled jobs use their own isolated prompt.

`BootstrapLoader` reads the files, records `imported` or `manual_edit`
revisions, and renders `Prompt.Defaults` in memory when a required file is
missing or empty. `SetupSeeder` writes the initial files during setup.
`TemplateReconciler` adopts newly shipped templates into files that still match
their seed baseline. `InjectionScan` flags suspicious prompt-memory parts: a
match is logged and traced as `[:fermix, :security, :injection_scan]`, and the
part is kept as data.

Architecture Invariant: loading prompt files never writes or creates them. The
writers are explicit: setup seeding, the boot-time rename and template
reconciler, and owner-confirmed `SoulCuration`.

Architecture Invariant: recalled memory is fenced in `<memory-context>` and
labeled as background data, not live user instruction.

### `FermixCore.Resource`

`FermixCore.Resource.Registry` is a module API over `Memory.Repo`, not a
process. It tracks versioned prompt and memory resources, commits revisions with
SHA-256 hashes and a required `mutation_source`, supports diffs and rollback for
file-backed resources, and offers `commit_and_write/5`, a forward writer with an
expected-hash guard that restores the previous bytes on failure. The
`mix fermix.resource.*` tasks read it.

Architecture Invariant: resource history shares the memory database. There is no
second resource-store process to coordinate.

### `FermixCore.Setup`, `Readiness`, and `Health`

`Setup.ConfigStore` owns `FERMIX_HOME`, the persisted `config.toml`, and the
standard workspace paths (workspace, grants, bootstrap, skills, plugins,
browser, journals, realtime, mobile, traces, logs, and `memory.db`); it keeps
`mobile` at 0700, the only mode the phone's trust store reads. Secrets live in
the OS keychain, named by profile rather than by home. Every write of
`config.toml` (a settings save, the web port, an MCP server write) holds one
cross-VM lockfile from its read to its write, and the `[mcp.servers.*]` blocks
are read, edited and checked by `Capabilities.MCP.Config` and rendered back by
the same renderer, so no save drops an operator's servers.

Architecture Invariant: a settings load never logs a retired setting. A table
or key a build retired (`[fermix_core.always_on]`, a provider's retired key,
`[mcp.inbound]`, a retired plugin and the rest) is accepted and dropped by
every load, so the next save writes the file without it, and the normalizer
that drops it returns the sentence that names it, kept in the module that owns
the setting, so nothing is dropped unnamed. The boot read
(`ConfigStore.bootstrap_runtime_config/1`, run by `config/runtime.exs` for
every process) keeps those sentences in application environment beside the
settings it applied, and each engine process says them once at warning where
its logging is in place: an app engine or a source boot once its tree has
started, every packaged process in `Fermix.CLI.main/1`
(`ConfigStore.say_retired_settings/0`, which reads no file). The setup state,
model routing and doctor load the settings on every poll, so a notice there
repeats once a second.

`Setup.Wizard` is the shared setup engine. `fermix setup` and `mix fermix.setup`
(through `Setup.Runtime`), the setup LiveView, and the management protocol's
`settings.*` methods all persist through it. `Readiness` reports which required
setup is missing, with the gating and pane keys the setup surfaces use. `Health`
combines cached readiness (`Setup.BootReport`), channel, provider, and realtime
status, restart state, and the version into the runtime health report.

Architecture Invariant: setup logic belongs in core. The CLI, web, and app
surfaces collect answers and call core.

### `FermixCore.Home`: the primary, its epoch, roles and moves

A home is the one primary copy of Fermix, and `FermixCore.Home` holds what
makes it movable. `Home.Epoch` is the primary epoch (`mobile/primary_epoch`):
1 from the home's first boot as the primary, one more on every move or
restore; both handshakes announce it and a client that has seen a higher one
is refused as `stale_primary`. `Home.Moved` is the marker (`moved.json`) that
retires a home as the primary. `Home.Role` is the role: `[fermix_core.engine]
role` (`primary`, the default when absent, or `device`), resolved by
`Role.remember!/2` as the first call of `start_supervision_tree`, before
anything writes to the home; a marked home refuses to boot as the primary by
name. `Role.children/2` filters both supervision trees from one named list
(`Role.primary_only_reasons/0`; a device leaves out `Memory.Repo` and every
child that opens `memory.db`, so it opens no database: its copy is the
retired one, which a return replaces in place while it runs), and
`Role.admit/1` is the one refusal for
turns, provider calls, token refresh and memory writes in the device role,
with `Role.admit_configured/1` answering the same question tree-less for the
sign-in verbs. `Home.DesktopLink` is a moved desktop's link to its primary
(`device/desktop.json`, `device/desktop_key`): the move worker writes it, the
desktop relay reads it, and `DesktopLink.linked?/2` decides once per boot
whether the daemon forwards primary-class management requests
(`Management.Placement`, the one table of device-class methods and settings
sections; the home's recovery, enrollment and move are primary-class) through
`Home.Link` and whether the companion socket tunnels. `home.status`,
`settings.sections` and `job.list` are composed (`Placement.composed?/1`):
the device answers its own part and the router adds the primary's through
the daemon's `:primary_forward` (`Placement.primary_part/2`, within 5 s), or the sentence
in `primary_missing` while it is missing; the primary answers a forwarded one
as its own. `Placement.forward_deadline_ms/1` is the one table of how long a
desktop waits for a forwarded answer (8 s; 60 s for `home.move.readiness` and
`home.move.start`, which walk the whole home first), and a forwarded
`home.move.start` the primary had whose answer was lost is `unconfirmed`
(`Placement.unconfirmed/2`), never a failure.
`Epoch.initialise/1` runs after `ConfigStore.ensure_workspace`
on a primary boot and is the only writer of the first epoch. `Home.Archive`
seals a stopped home (manifest, PBKDF2 key, AES-256-GCM) minus
`Home.DeviceLocal`, the single list both export exclusion and restore refusal
read; `Archive.RestoredConfig` rebases the old home path, leaves the old
machine's own settings out (coding-agent consent among them, M98 D5) and moves a keyring-mode home to the file store on a keyring-less host
in the restored `config.toml` through `Archive.ConfigText`, a restore with a
fresh history renews the computer-history home token in the restored database
(`ComputerHistorySql.renew_home_token/1`; a move's or a move back's continued
stream keeps its own), and a restore writes
the archived epoch plus one. `Home.Snapshot` is the streaming twin of the
archive: `write/4` captures a running home (`Snapshot.Capture`: the archive's
`collect/2` set, each file copied once while hashed, `memory.db` by
`VACUUM INTO`, never the live WAL) and streams the stage-1 manifest and the
files through `Snapshot.Format` (`FXSNAP1`: X25519 to a `Snapshot.Recipient`,
HKDF, AES-256-GCM in 1 MiB chunks with the index and the last-chunk flag in
the associated data) into a file or a function; `restore/4` decrypts into a
private staging directory inside the empty root and hands the verified files
to `Archive.install/5`, the one restore path both share. The recipient is the
public half of a key derived from the recovery passphrase (PBKDF2, as the
seal); the passphrase is never stored. `Snapshot.Recovery` is the one rule for
a typed passphrase: `set/2` (`home.snapshots.passphrase`) derives a new key,
and `verify_or_set/2` (the move) checks it against the kept key's own salt and
public half, or sets one when none is kept, so a move carries the kept key and
never mints a second. `Snapshot.Scheduler` (primary only,
`Role`) runs `Snapshot.Run` every `[fermix_core.snapshots] interval_hours` to
each `Snapshot.Target` (`Snapshot.S3`: SigV4 `PutObject` with
`x-amz-checksum-sha256`, streamed through `Net.HttpClient`; then the targets
`:snapshot_targets` injects, `FermixChannels.Desktop.SnapshotTarget`, the
connected desktops over the rail) and is the one
writer of `snapshots/status.json` (`Snapshot.Status`: per attempt the
recovery key it was written for, and `waiting` for a target that takes it at
a later run, a sleeping desktop), which
`Management.Home` (`home.*`, answered locally in every role) and
`fermix home status` read. A capture needs about twice the home free
(`Home.Disk`, which reads `df -Pk`'s available column so that a space in a
filesystem's name or mount point moves nothing) and is refused by number
otherwise. `Home.Disk.usage/2` reads how full the home's filesystem is (used
over used plus available) and whether it reached 85%, where the disk warning
of M75 L14 starts. The
companion request store settles a request another boot started, or anything
in flight after the epoch changed, as `uncertain` rather than re-running it.

The Always On move (M75 §7) adds a third role, `candidate`: a fresh server
that `fermix home enroll` (`Home.Candidate.enroll/3`, tree-less) made one from
an enrollment code (`Home.EnrollmentCode`, `fxenroll1.`), with its own keys,
facts and phase under `<home>/candidate/`. Each side names itself through
`Home.ComputerName` (a Mac's computer name from `scutil`, else the hostname):
the primary in its code, a candidate in its facts, a desktop in its row. `Role.children/2` keeps only
`Role.candidate_keeps/0` for it (the command host, which the offer's `df` and
the restore's keyring probe run under, task supervisor, trace, the daemon socket
and its stop path, `FermixChannels.Home.CandidateSupervisor`, and the web app's
endpoint-less children; `CandidateTreeTest` runs a move's candidate side in a
VM holding only those); `start_supervision_tree` writes nothing into its home
and initialises no epoch, and the router answers it `hello` and `home.status`
alone. The primary opens the window through `Home.Link` and keeps candidates
in `mobile/candidates.json` (`Home.Candidates`, at most four, 24 hours);
`Management.HomeMove` answers `home.enroll.open`, `home.candidates.list`,
`home.move.readiness`, `home.move.start` and the `enrollment`, `candidates`
and `move` places of `home.status`. `Home.MoveReadiness` is the report the
owner reviews (keychain secrets, a secret it cannot read named as its
settings row labels it, `Management.Settings.secret_names/1`, the one reading
of those labels, never by its id; engine versions, free disk, the S3 upload
bound, the plugins the catalog has no build of for the server, what stops:
those of iMessage, voice calls and meetings the home has turned on
(`MoveReadiness.stays_here/3`, which the summary's `off` line reads too; the
review says this computer's voice stops and a phone's calls carry on at the
server), a voice call in progress, which the move's restart ends,
WhatsApp, and Slack without Socket Mode;
coding agents stopping on this computer, read from its `machine.toml`; the
cutover gap, naming Telegram only where it is set up (`MoveReadiness.costs/1`
gives a move back's confirm the Telegram fact); an engine nothing starts again, `Lifecycle.restarts_itself?/1`,
which the setup page's Apply & restart reads too; the settings-only items
alone are `MoveReadiness.summary_items/4`) and
`Home.Move.start/5`, given the recipient `Snapshot.Recovery` answered,
refuses while an item blocks; the review is kept in
`.move/readiness.json` and a start within 15 minutes of a ready one takes it
(`Move.review/3`), so a move reads the keychain in the review and once more in
its capture, never a third time. `Home.Move` is the source's
`.move/` (request, phase, the kept review) and writes the device role with
`ConfigStore.put_engine_role/2` (one line of `config.toml`, under the config
lock) before the restart, which is the daemon's deliberate self-restart
(`Lifecycle.restart_self/0`: on a systemd user unit the start budget is reset
first, then the one stop path) that launchd or systemd brings back; the boot
after it records the move's ending (`Move.finish_at_boot/2`; a write that
fails there is tried again at each `home.status` read, whose sentence says why
until it is recorded, `Move.view/3`, only in the engine whose boot left it
unrecorded), never the engine about to stop. `Home.MoveSecrets` reads the
keychain's value of every `@keyring` reference before the move's capture and
hands them to it as file store entries that exist only inside the encrypted
stream; on the candidate
`Home.Candidate.Activation` restores the stream into `candidate/staging`,
turns each carried reference into `@file`, and later renames it into place,
`config.toml` last, asking the new primary's first boot for a snapshot at
once. Its staging names the plugins the stream brought from another system
(`Plugins.Dist.Reinstall.request/2`, `plugins/reinstall.json`, device-local),
and the new primary's first boot installs each again at its locked version
through `Dist.Installer.run_install/2` (`Dist.Reinstall`, a `:temporary`
primary-only child right after the installer, so a crash restarts nothing
under `:rest_for_one`); one it could not install is the plugin status
`reinstall_failed`, one with no build there `incompatible`, until an install
records another build. `Dist.Index.target_artifact/2` is the one rule for
which build a host installs, shared by the installer and the readiness.
`Home.MoveTelemetry` emits the move's bookends. `home.status`'s
`secrets_missing` names the references that did not resolve on the primary
(`MoveSecrets.missing/1`). The channels half
(`FermixChannels.Home`) is described under `fermix_channels`.

The server is always the owner's own: Fermix creates, powers, replaces and
deletes no server. The apps read `home.status` often, so everything it reads
on each read (the settings its summary reads, `MoveReadiness.stays_here/3`,
the primary's disk, the last review of the move and each copy a desktop
stores) logs a failure to read it through `Home.UnreadableFiles`, a
supervised memory in every role's tree: once when it stops being readable
and once, with the failed reads counted, when it reads again; a verb with no
engine tree passes no memory and logs its one read.

`Management.HomeSummary` is that summary (M75 lean v1 §7): `gather/5` reads
the last kept review (`Move.last_review/1`) and a desktop's stored
copies beside the record `Management.Home.status/1` already holds (the role,
the move's phase, the candidates, the rail's window and link, the snapshots,
the primary's disk, `Home.Disk.usage/2`, and a linked desktop's composed
`primary_home`, or `Placement.primary_part/2`'s `too_old` when the server
refused this engine's protocol as too old and `behind` when it refused it as
newer than its own, a `server_older` problem until the server's update
takes this version, within a few minutes once every computer linked to
it runs it), on
the computer that sets it up the held server whose 24 hours ran out that
the window still names (`Home.Candidates.lapsed/2`, the list until its next
write; not one that enrolled before the home last came back here, a
return's `moved_at`, nor a desktop's candidate for a move back), on
a desktop whether its own move kept it as no desktop (a server's copy after
a move back, whose retired screen names where Fermix went), the review's
items the home's settings
decide (`MoveReadiness.summary_items/4`, which `report/3` ends with) and the
owner's zone (`Clock.shown_zone/1`), and the pure `summary/1` answers `{key,
state, sentence, action, detail, notice}` in `Management.Copy`'s words:
every action one record (`needs`, `confirm`,
`url`, `key`, `HomeSummary.action_key/5`; `find_action/3` finds one by its
key), Details' `lines` and `progress`, a linked desktop's Tailscale Funnel
mounts (`detail.webhooks`, from the `webhooks` the server's own
`home.status` names: WhatsApp on its web port while the channel is on, each
enabled webhook source with a URL on its door port, mounted at its
`/cues/hooks/<ref>` prefix (`Cues.Webhook.prefix_path/1`) so no command
carries the URL's secret, which a read never hands out, each command after
`sudo` since the server's first boot names no Tailscale operator, and each
with its note of where the sender is pointed; written by `FermixCore.Funnel`,
the one builder the cue setup page and `mix fermix.cues.funnel` print too;
never on the server's own `primary`, whose summary rides inside its
desktops' `home.status` under the protocol's 6-level nesting bound), the
notice the apps raise,
and `key/1`, the one digest, which leaves out the clock (an `off`, `on` or
`problem` sentence, `seen_at`), which `CopyTest`
holds to the copy rules and to `Copy.summary_violations/1` (no internal word,
no backticked code), as it does every sentence the summary prints as it is
from elsewhere: it sweeps the readiness items and the code refusals (the
enrollment window's and `Home.Link`'s), each template and `<>`-joined
sentence rendered whole. The one time it counts on the monotonic clock is
awake time: how long the desktop relay has had no session (`Relay`'s
`down_ms`, 10 minutes). The snapshot scheduler tells the paired phones, once per occurrence (the point
kept in `snapshots/status.json`'s `stale_notice`), when the newest verified
snapshot passes 7 days, through the phones' own path: a message in the
owner's phone chat (`ChannelSend` to `mobile`, its proactive key the point).

The apps do not poll the summary (companion protocol 6). `Home.StatusWatch`,
started by `Companion.Supervisor` before the connections (a restart that
forgets its subscribers takes them down too), keeps the last
`HomeSummary.watch/1` read (`Management.Home.summary_facts/1`, gathered as
`home.status` gathers them, through the server on a linked desktop): its key
(the summary's own `key/1`, so a settings write while `off` tells nothing; on a
server with desktops also its newest backup, its window and its candidates,
which their summaries read), whether it is `off`, and the milliseconds to its
next change by the clock alone. A `home.status {after, wait_ms}`
(`Management.Home.status_after/3`) subscribes the request's own process and
reads again at each word until the key moves or the wait runs out. A
version 6 `Companion.Connection` subscribes before its `server_hello` and
writes `home_status_changed` when told: once after the hello unless off, then
at each change of key. It reads only while subscribed, on `changed/2` from the
writers the summary rests on, each a cast that is a no-op with no watch
running: `Move.put_phase/4` and a move back's record and candidate
(`:move`), the enrollment window's kept changes and expiry (`:enrollment`),
a finished `Snapshot.Scheduler` run (`:snapshots`), the desktop relay's session up or
down (`:link`) and a tunnel that heard its server's own notice (`:server`);
events that arrive together are one read (a message it sends itself, queued
behind them). One timer, replaced at each read, at least a second and at most
a week, waits for the next clock change; a time-offset monitor reads again
after a wake from sleep, since the monotonic timers stop while the computer
sleeps. While off nothing is armed and only `:move` and `:enrollment` are
read.

`Management.AlwaysOn` (Always On setup §3.4, §4) runs every Always On
step: `home.act {action, key, input}`, one function per action with its
placement decided inside it. One named process per engine (a child of the
daemon-socket tree, after the job family) serializes the acts; each reads the
summary first (`Home.summary_facts/1`, `HomeSummary.find_action/3`) and
answers `changed`, in a sentence alone, when the action is not offered under
that key (the surface reads `home.status` again), so a confirm accepted on an older screen or two surfaces
pressing at once do nothing twice. The computer that sets Always On up runs
every step itself: Use my own Linux server opens a code
(`HomeMove.enroll_open/1`) answered with the command that installs Fermix
there and its `--tailscale` form, which also joins the server to the
owner's tailnet, and Cancel withdraws it, on Connecting your server too (a
window no candidate was recorded through ends at once, and one past its 30
minutes reads `expired`); Forget this server on a held server's screen
(ready, a review that blocks, or a move undone) drops
it (`Home.Link`'s `forget_candidate/1`, through the enrollment window, the
one writer of `Home.Candidates`). Move now reviews at the press (a kept ready review under 15 minutes old, else
a fresh one, kept), refuses on a block, answers `changed` on a warning the
confirm did not name, then reaches `HomeMove.move_start/3`. On a linked
desktop it sends the server's own steps over the link as rail-only methods
(`Placement.rail_only?/1`: served only with actor `{:desktop, _}`, refused on
`daemon.sock` by name). `input` is `AlwaysOn.Input`, decoded at the
boundary, whose `Inspect` withholds the recovery passphrase.

Move back (`home.act`'s `move_back`, Always On's move back) runs on a linked
desktop: it asks the server for a window (`home.enroll.open`, which
records the desktop that asked, so the candidate enrolled through it carries
`returning` in `Home.Candidates` and the server's review knows the move goes
back by that fact, never by an OS), writes the desktop's own candidate
(`Candidate.prepare_return/3`, kind `return`) and `Home.Return`'s record
(`device/return.json`: the server's name and the epoch the link reached), and starts the candidate subtree (`Home.Link`'s
`start_return/1`). Move now on it writes the start into `return.json` before
it sends `home.move.start` to the desktop's own candidate (the server restarts
into the move as it answers), and takes it back only when the server refused or the request never left; Cancel (offered
only where the server has no move under way) stops the subtree, closes the window
(`home.enroll.withdraw`) and removes both, the record first (a
stop between them leaves a candidate, which Cancel clears). Restore here
(`restore_here`), offered for any server silent past the summary's limit (or
out of any link) while this computer keeps a copy, and pressed once the
owner confirmed they deleted or stopped the server, chooses the newest copy
under `snapshots/` the passphrase opens (`Home.LocalReturn.choose/2`, a
wrong one refused before anything is written), writes `restore_requested`
into `return.json`, and runs one `home_restore` job:
`Home.LocalReturn.restore/3` (a `local` candidate, the copy staged as a
return's, activated in place, the engine restarted). Fermix deletes no
server for it. The summary reads the request beside its running job
(`Management.Home` asks the job family) as `moving`; the job's ending, however
the run ended, takes the request back, and after a run stopped from outside
(past its budget, cancelled) settles what it left as the next start would:
a `local` candidate not yet being put in place is discarded
(`Home.Candidate.remove/1`, the function that start uses), and one being
put in place is finished by restarting the engine. The job is never
resumed: jobs live in memory, so an engine stop part-way leaves a request
beside no job and a `local` candidate the device's next start discards, and
Restore here is offered again. `LocalReturn` writes the copy's name into
`return.json` (`restored`) once its staging held and before the activation.
Back on this computer as the primary after a move back
(`return.json`'s `moved_at` beside its `move_started_at`), the summary tells
once that the owner's server still runs its retired copy (`back:<epoch>`); a
restore here (`moved_at` beside `restored`) tells once that it finished,
naming the backup's day (`restored:<epoch>`). The
record stays until a move away from this home starts
(`HomeMove.move_start/3` removes it), so no later move's progress, move
back or notice is drawn from it.

Architecture Invariant: one role gate, one epoch writer, one marker, one
device-local list, one placement table; a linked device's request takes one
path, here or the primary, never both. A device-role engine makes no provider call, refreshes
no token and opens no database. One restore path (`Archive.install/5`) for an archive and a
snapshot, and one writer of the snapshot status. A candidate never activates
without `move_commit`, and a source sends `move_commit` only after its moved
marker is written: at every crash and lost message at most one engine serves
as the primary (`tla/specs/home_move`). A move is aborted only while the
marker is absent; after it, it is only ever resumed. A candidate takes only an
offer later than the move it holds (move ids ordered by start, then the
attempt), so a late offer never un-stages a home its source retired for. The
move's ending (`done`, `aborted`) is written only by the engine that came
back after the restart. A move's keychain values exist only in memory and
inside the stream encrypted to the candidate's one-time key. Fermix holds no
cloud account and deletes no server.

### `FermixCore.Trace` and Telemetry

`Trace` writes one `<type>.jsonl` file per UTC day under
`FERMIX_HOME/traces/YYYY-MM-DD/`. `Trace.TelemetryHandler` bridges telemetry
events into those files. `FermixCore.Telemetry` owns correlation IDs and content
capture, which is on unless `FERMIX_TRACE_CONTENT=0`. Tools emit through
`Tools.Telemetry.exec/5` and provider calls through
`Providers.Telemetry.emit_call/3`; `docs/TELEMETRY_CONTRACT.md` is the contract.
The local Doctor reads the `llm_call` rows back: `Setup.ProviderHealth` judges
the primary provider from its recent calls, and finds them through
`FermixCore.Application.trace_dir/0`, the resolver the `Trace` child starts with.
`Trace.Retention` keeps the store bounded on every machine (M75 L14): when `Trace`
starts and every hour, after closing the files of earlier days, it removes whole
day folders older than 14 days, then the oldest until the rest fit in 1 GiB, at
most 32 a pass, never today's or a later day's, and nothing but a folder named as
a date that holds only `.jsonl` files (and hidden ones).
The bounds are constants, not settings; what the owner sets is whether they hold:
with `[fermix_core.trace_retention] keep_all = true` (`Trace.RetentionConfig`,
the memory pane's Traces section) each pass still closes earlier days' files and
plans the next, and removes nothing, bodies included. `Trace` reads it through an
injected reader at every pass, so it needs no restart. On an Always On server (M75 L20;
`Home.AlwaysOn`: the primary of a home that moved or was restored onto a host
running the Linux package with no Fermix app, decided at boot) `Trace` starts
with `separate_bodies: true` and writes a record that carries a body
(`Trace.body_keys/0`) twice: without its bodies to `<type>.jsonl` and whole to
`<type>.bodies.jsonl`. Each pass first removes the bodies files of every day
before yesterday (`Retention.prune_bodies/3`), so a server keeps bodies about a
day (through the previous UTC day) and the records 14. Readers of trace rows (`Setup.ProviderHealth`, the Doctor's
sandbox check, `FermixOpik.TraceFile`) read `<type>.jsonl` and need no body.

A phone call is a run kind (`PhoneCalls.Telemetry`, `session_id =
"phone_call_<call id>"`, its bookends emitted only by `PhoneCalls.Manager`):
its root outlives the turn that asked for it, whose session it carries as
`parent_session`, correlation only, and its backend turns, its outcome
extraction and, on Grok, the voice's own responses carry the call's own
session, so their spans nest under it.

Architecture Invariant: trace writes are best-effort. `Trace` is an early child of
core's `:rest_for_one` supervisor, so it never raises on its I/O: an entry it
cannot encode, open or write (a full disk's `:enospc`) is dropped, a failure to
open or write is logged once when it starts and once when a later entry is written
again, with the count dropped, and each new entry tries again.

### `FermixCore.Jobs`, `Temporal`, and `Delivery`

`Jobs` owns durable scheduled work. `Jobs.Registry` stores job definitions and
runs in the memory database, `Jobs.Schedule` parses interval, one-shot, and
five-field cron schedules with an IANA zone, and `Jobs.Scheduler` claims due
jobs atomically and starts one `Jobs.Runner` per run. A run is one bounded
`AgentLoop` over an isolated job prompt, with no persona, prompt memory, or
history, and its final text is delivered once.

`Temporal` owns dated events and proactive reminders. `Temporal.Registry`
validates model-supplied events, the pure `Planner` materializes reminder
occurrences, `Temporal.Scheduler` is the single claimer, and `Renderer` builds
reminder text without a model.

`Delivery` is the shared outbound layer. `ChannelSend` makes one bounded send
through the adapter named in `[:fermix_core, :jobs, :delivery_channels]`, so core
never compile-depends on channels, and `OwnerInbox` is the one resolver for the
owner's inbox, the first one or the one on a named platform (a transport only
the owner reaches names its own through its adapter's `owner_inbox/0`). Its
order (M106 §8): a configured target that is the owner's own (a DM of theirs,
the local chat, or the Fermix app), then the Fermix app while a phone is paired
(the `mobile` adapter's `phone_paired?/0`, asked through the delivery-channels
map), then the DM on the first of Telegram, Signal, WhatsApp and iMessage, then
the app alone on an engine with an app (`Cues.Mandates.app_surface?/1`) or with
a computer of the home linked to it, connected or not (the `mobile` adapter's
`computer_linked?/0`): an Always On server, whose owner reads the chat through
a linked Mac; a watcher card's reach keeps the narrower question. The
app's inbox is the Mac chat's conversation, which a paired phone shares, and
an answer typed on either transport is the app's one origin
(`OwnerInbox.answered_in_app/2`). An ask names what it waits on
(`for_approval/2`): an approval card, which every app draws, takes that order;
a watcher's proposal card never goes to the app, whose phone wire carries none.
Reminders take the DM rung alone (`derived_candidates/1`).
`FrozenOrigin.resolve/2` freezes where a run that outlives its turn (a coding
run, a phone call) reports, onto its row, and `FrozenSend` makes the send to it.

Architecture Invariant: a delivery destination is resolved once, at acceptance,
and stored on the row; send time resolves only the adapter. A send watched by
`ChannelSend.with_timeout` is linked to its caller, so it never outlives it.

Architecture Invariant: a job is `running` only while one of its runs is queued
or running. The claim takes the job and inserts the run in one transaction, and
`Repo.settle_job_run` writes the run's final row and releases the job in
another; owner edits write only the columns they own, and so do the
Scheduler's own writes of a job (a stale skip, an expiry, the disable of a
schedule that no longer parses: `Repo.advance_stale_scheduled_job/4`,
`expire_scheduled_job/3`, `disable_scheduled_job/4`), each one guarded UPDATE
with no read before it and no insert, so an owner's pause, edit or removal
beside it stands.

A run's row carries three facts beside its result (M106 §5.1): when its first
tool started (`job_runs.tools_started_at`, stored by the run's loop before that
tool runs, through AgentLoop's `before_tool` gate, so a crash the Scheduler
settles still has it, and a start the store cannot record runs no tool and
ends the run as `tool_start_unrecorded`; a cue run's is its mandate gate's
marker instead, written before the mandate call acts), and, in
`job_run_facts`, its failure's kind
(`Jobs.Failure`, read from the reason term, never its text) and its tool
timeline (each call's name, plugin, duration and outcome, never what a tool
returned or was given). A failed run of an interval or cron job that failed
before its first tool, on its provider or with no runner left
(`Jobs.Failure.provider_failure?/1`, or the Scheduler's crash and reap settle),
is retried quietly (M106 §5.3): the settle decides it with `Jobs.Retry` (30 s,
then 2 min, then 10 min; the fourth such failure in a row ends it) and stores
it in `job_retries`, the due scan claims a passed retry through the same claim
with `trigger: "retry"` and without moving `next_run_at`, the Scheduler re-arms
its timer at every run's end, and the owner's pause, resume, edit or run now
clears it. Neither table is a column on `job_runs` or `scheduled_jobs`, which
every engine at the current home format reads whole and by position.

Architecture Invariant: a failed run is retried only before its first tool. No
tool of a run that can be retried starts before its first start is on the run's
row, and the retry is decided in the run's settle from that row's
`tools_started_at`, read in that transaction, so a second run never repeats
what a tool did, and a retried failure sends and writes nothing the owner
reads.

A failure that is not retried goes to a heal (M106 §5.4), written in the same
settle after the retry (`Memory.Repo.JobHealsSql`). Any non-cue run of a job
created at operator trust opens a heal in `job_heals` for its subject: the
provider, when the kind is one no model run can help with
(`Jobs.Failure.model_cannot_help?/1`) and the reason or the run's route names
one, otherwise the job. It joins the subject's heal that is not closed, or opens
none when one for the same subject and kind closed still failing, skipped or
expired within 7 days; `job_heal_runs` links every run a heal took. An ok run
closes its job's heal and the heal of the provider that answered it (the loop
result's `provider`), unless it ended without working (below). A guest's job
and a cue run keep their failure line; for every other failure the runner
sends nothing and marks the delivery `skipped`.
`Jobs.HealRun` tells the owner: the Scheduler claims the oldest due heal under a
lease after its due scan on every due and reconcile tick and when a run or a
heal run ends, and starts its run under `Jobs.RunnerSupervisor`, one at a time,
monitored and never waited on. The run resolves the owner's inbox once
(`Delivery.OwnerInbox.for_approval/2`, for an approval card), builds the message once with the pure
`Jobs.HealMessage` from the store's facts, sends it once under its message's
key (`HealMessage.send_key/1`: `job_heal:<id>` for the first message, its card
and their retries, `job_heal:<id>:verdict` for the verdict and its retries, so
a channel that answers a repeated key as already sent, the app timeline or
iMessage's ledger, never takes the verdict for the first), and on a failed
send backs off by the harness ladder, a dead
letter after 20 attempts, a day, or an error no wait clears. Each send, the
app's row and its card each, follows a read of the heal: one a clean run
closed since, or a later claim holds, gets no send, no mark, no history row
and no counted attempt. A send that went out and that the run then cannot
conclude (its mark refused, for a lost lease or by the store, or in the app
its card stopped after its row) has the heal read once more: one found closed
keeps what went out in the conversation's history, and one a clean run closed
`healed` then gets one line saying what that run proved
(`HealMessage.recovered/4`), tried once, under `job_heal:<id>:recovered`. The
reconcile pass
closes a heal waiting 7 days as `expired`, and removing a job takes its heal.
A failure's sentence is Fermix's own, one per kind on `Jobs.Failure`'s closed
list (`Jobs.Failure.sentence/2`, built from the tagged reason: a limit in
minutes naming the tool still running, a missing skill by name, a provider by
name), never a generic line; the run's `error`, its job's `last_error`, the
heal's `failure_text` and a guest's failure line carry it, and the message
states it after the job's name. Only words someone else wrote are quoted, and
introduced as theirs: a provider's, a tool's, and the text of a failure Fermix
has no sentence for (`:other`, whose row keeps that text). A plugin's message
names the jobs it affects and states no count or "since". The heal run's
note, model text written after reading outside content, reaches the main
agent only as outside text: the owner is sent it in the message, the copy
written to the conversation's history leaves it out
(`HealMessage.history_copy/2`; history is no outside source, and compaction
would carry a frame's words on without the frame), `list_jobs` says only that
a note exists and which run holds it, and `get_job_run`, whose every call
counts as an outside source for its turn, hands it on framed (`heal_note`,
source `job_heal_note`).

A run that ends ok without working is taken the same way (M106 §6). The
runner's watchdog keeps a tool tally for the whole run, stored with the run's
facts (`job_run_facts.tool_tally_json`): each tool the run was offered and
called (at most 64), its calls that succeeded, failed or never finished, its
plugin, and its last error's own words, which AgentLoop puts on a failed
call's `:tool_finish`, unframed and cut to 500 characters, only because the
runner sets `activity_error_chars`, which it never does for a cue run. A call
to a name the run was not offered is the model's words: the timeline records
it as `(no such tool)` and the tally never counts it. A stored tally this
engine cannot read (`Jobs.Degraded.readable_tally/1`) reads as none and is
logged by its run's id, so the store never raises on one. At the settle of an
ok run of an operator's job, the pure `Jobs.Degraded.decide/1` reads the
tallies of that run and of the job's two runs settled before it, whatever
their trigger or status and never a cue run: a tool called in each that never
succeeded and failed at least once in each trips it, a plugin's tool chosen
first, then the most failed calls, then the name. The run's own row stays ok
with no kind. Its heal gets the kind `tool_never_succeeded`, the tool's last
error as its words and the tool in `job_heals.tool_json`, with the tool's
plugin as its subject when it has one and the job otherwise, and opens, joins,
concludes a watching heal or stays quiet as a failure would. Such a run closes
its provider's heal and never its job's. A heal of this kind is about one
tool, so only that tool succeeding in an ok run, of any operator's or guest's
job and tripping or not, closes it; a run that does not call it proves
nothing, and the heal ends by the seven-day expiry. A plugin's heal runs no
model and its message names the plugin, the tool and its jobs; a job's
is diagnosed with the tool's name and failed calls per run among Fermix's
facts and its last error inside the frame.

Architecture Invariant: one heal per subject is not closed (a partial unique
index), and a heal is opened, joined or closed by a run only in that run's
settle transaction, so a run's final row and what became of its failure land
together. A heal run marks the delivery delivered before it writes the message
to history, so a run that dies between the two never sends it again.

A job's heal of a kind a model could help with gets one diagnosis inside its
heal run (M106 §5.5, D1), before its message: `Jobs.HealDiagnosis` runs one
isolated agent loop on the main route (never the job's pin), linked to the heal
run and monitored as a job run's loop is (JOB-8), under six steps and a
watchdog inside the heal's lease, with IDENTITY.md and SOUL.md, the heal
guidance, the date, the job's definition and its recent runs as Fermix's facts
(names and numbers), and the failure's own words framed as outside content,
which the heal records it read. It may call exactly `skill_view`,
`list_job_runs`, `get_job_run` (both answering for the heal's job only) and
`job_heal_respond`, whose only effect is to hand one decision and a short note
to the heal run; the first is kept. A provider's heal, a plugin's, a kind no
model can help with and a verdict run no model. `Jobs.HealDecision` checks the
decision and the heal run carries it out after the loop has ended (D4), each
job write and the decision's record in ONE transaction
(`Jobs.Registry.heal_write/5`, `Memory.Repo.heal_job_write/5`) fenced on the
heal's lease and on the job still being the version the decision was
resolved against (`Jobs.HealDecision.job_version/1`, a digest of the job's
definition: what an owner's edit, pause or resume can write, never what a
run writes) and on no owner's write having marked the heal since its claim
(`job_heals.owner_wrote_at`: every edit, pause or resume marks the job's
`diagnosing` heal whatever value it leaves, and the claim clears it, so a
write undone, which no compare by value can see, still counts, JOB-12; the
digest sees what no mark can, a write outside the owner-write path and a
proposal answered after its heal run), so an owner's change made while the
diagnosis ran stands and the decision is recorded as `tell`, refused as
`job_changed`: `rerun` asks for one
run through the Scheduler's run now, by the name the Scheduler is registered
under (a heal run outlives a Scheduler that restarts alone), after the
concluding write that stamps `rerun_at`, and records what came of it in
`rerun_outcome` (`started`, `running`, `refused`, which only what proves no
run will come can be, a reply that the job cannot run now, a call that reached
no Scheduler or a check before the call that stopped the ask, and which leaves
the heal `waiting`, or `unanswered`, anything that leaves a run possible, a
call out of time, a Scheduler stopped while holding it or a reply that cannot
tell, such as a store timeout under the claim, which keeps it `watching`);
`raise_limit` raises the time limit through `Jobs.Registry`, only
upward and at most to the engine's default run limit
(`Jobs.Runner.default_timeout_ms/0`), and anything past it becomes a proposal;
`pause` pauses it through `Jobs.Registry`; `propose` is checked as an owner's
edit is (`Tools.UpdateJob.change_attrs/2`, `Jobs.Registry.check_update/3`) and
stored on the heal with the job's version, never applied by the heal run; a job a watcher
wakes or a mandate names gets no edit, only a rerun, a pause or `tell`; a
decision a check refuses is traced, logged and goes on as `tell`. The decision,
the note and the change are recorded on `job_heals`; `Jobs.HealMessage` adds
the note and one line on what Fermix did or would change under the facts. The
concluding write leaves a rerun or a raised limit `watching` and anything else
`waiting`. A failure that joins a `watching` heal concludes it a second time
(§5.9, D8): open again with its outbox reset, it is claimed, sent with no model
and closed `still_failing`, whose quiet days keep a third failure silent; an ok
run closes it `healed` and sends nothing; a heal watching 7 days expires as a
waiting one does.

A proposal is stored and answered on its card (M106 §5.7, D5, stage S4b),
never by a model or a chat reply. `Jobs.HealCard` makes it the approval card a
watcher's proposal is (`Cues.Card`, kind `:job_change`): its lines the short
ask `Jobs.HealMessage.card_lines/2` builds (what failed, the note, one line
per changed field with its new value, a task as its changed part, every value
whole, and that Fermix has not made the change), its detail every changed
field exactly as it is and as it would become (`HealMessage.change_detail/1`),
its answers Approve and Deny, and its text, for a chat with no buttons, ending
with how to reply. The heal run offers it only when the inbox has a chat an
answer can come from (`Delivery.OwnerInbox.answer_origin/1`: a DM, the local
`cli` chat, owner-private by construction, or the Fermix app's inbox, the
app's one origin) and the whole card fits
`Cues.Card.max_chars/0`; otherwise `Jobs.HealDecision.fit_card/3` keeps it as
`tell`, refused as `no_card_chat` or `card_too_large`, never cut. The short
ask is stored with the decision, so what was held to the bound is what is
sent. Before the first send the heal run binds the card to that chat under a
`cp_` token (`job_heals.card_token_digest`, unique, and `card_platform`,
`card_chat_id`, `card_user_id`, migration 76); the token itself
(`card_token`) is kept only until the send's concluding write, so every retry
of the send carries the first token, and no read of a heal but the bind
selects it. The card goes through the answer rail's one sender
(`Cues.Proposals.send_card/3`, the registered `:cue_proposal_sender`) with
the heal's send key. On the rail (`Cues.Proposals`, whose holders implement
`Cues.CardHolder`: a mandate's proposal, a follow-up's card, a heal's card,
in that order) `/confirm` and `/deny` with the token, a Telegram tap, or a
bare command (the heal's id from the chat's list) reach it only from the
chat and user it went to, with the cues feature off as well as on; `/always`
is refused by the rail. The apps' proposal family (`waiting_cards/1`,
`decide/4`, the companion's and the management socket's lists) stays the
watcher cards' alone. In the Fermix app (M106 §8, D12) a card is no message
that stays: the heal's message is written as a row in the app's timeline,
saying it waits on its card (`HealCard.app_row/1`), and the card beside it is
an `approval` of kind `job_change` (`HealCard.app_card/2`: the job and each
changed field, the whole change in its detail), routed by the heal's id
(`/confirm jhl_…`), which the rail answers only from the chat the card is
bound to, the app's one origin, while it waits there. It is offered again
from the record after every hello and restart (`HealCard.app_cards/2`,
`{:app_cards, origin}`), and every end of it (an answer, an edit, pause or
resume, the expiry, a clean run, the job's removal) is told to the app
(`HealCard.announce_ended/3`, `announce/3`) through the listener the channels
application registers (`:app_approval_listener`,
`Companion.Approvals.heal_card_ended/3`). `Jobs.HealAnswer` is the apply and the leave the card
calls, with no turn in it:
given the heal, the surface the answer came from (`decided_from`, the rail's
own `<platform>:<chat>:<user>` for a chat) and, as
data, the checks a heal run's decision takes, `apply_change/4` re-runs an
owner's edit's checks (`Jobs.HealDecision.check_change/3`), holds the result
to the recorded values field by field, and writes exactly the recorded change
with the heal's move to `watching` through the same one transaction, only for
the version the change was drawn for: a job that moved on gets nothing and the
heal closes `superseded`; the Scheduler hears of a written change as of any
edit, and the heal is then watched as after any move (a clean run closes it
`healed`; a failure is the verdict, saying the change the owner approved did
not fix it). `leave/3` closes it `skipped`, quiet for 7 days. Each returns
Fermix's own sentence for the owner, of what it did or why it did nothing. An
owner's edit, pause or resume that moves the job's definition closes its
waiting proposal `superseded` in the edit's own transaction, an edit the owner
asks for in chat among them. The proposal's digest, the answer, when, the
surface it came from and when the change was applied are columns on
`job_heals` (migration 74, with JOB-12's mark); `list_jobs` shows a proposal
whole while it waits (the job's open heal), and as `last_proposal` what became
of it for its 7 quiet days, whatever heal is open beside it and whether or not
its runs are kept.

Architecture Invariant: a heal run's model can cause only the decisions in
`job_heal_respond`'s list, and only code carries one out. The run is offered
no tool that changes, sends, runs a command or reaches the network; its one
decision is checked by code, every job write it leads to is made by the heal
run through the paths an owner's edit takes, in one transaction with its
record, fenced on the heal's lease and on the job's definition being the one
the decision was resolved against, and a change to what the job does or where
it reports is only ever stored. Only the owner's own answer on the
proposal's card, from the chat it went to (`Jobs.HealCard`, `Jobs.HealAnswer`),
applies a stored change, and exactly as stored; no model can.

### `FermixCore.OpenLoops`: open loops

An open loop (M78, M83) is something in the owner's own life, in their words,
that they mean to do or decide by a date, or are waiting on or going through,
kept so Fermix can follow it up. Open loops are on by default:
`[fermix_core.open_loops] enabled` (`OpenLoops.Config`, default true) is the way
to turn them off, and every tuning value is a constant in `OpenLoops.Defaults`.
`OpenLoops.Registry` is the one layer that turns the model's `open_loop_note`
and `open_loop_update` arguments into a stored or settled loop, and
`OpenLoops.Access` admits them only on the owner's attended turn in a private
chat or the owner's own voice call, so guests, group chats, shared Buzz
sessions, and scheduled, background and delegated runs never see, record or
settle one. A loop noted on a turn that read outside content is stamped, and
its words come back framed, unless they and the loop's date are found in what
the owner typed on that turn. Its delivery is resolved once, at capture: the
conversation it came from when that is the owner's own inbox on its platform
(`Delivery.OwnerInbox.on_platform/2`), otherwise the owner-inbox ladder.
`OpenLoops.Lifecycle` is the pure state machine, whose column changes
`Memory.Repo` applies under a live-state guard.

A due loop is raised two ways. `OpenLoops.DueNote` is a system note the
owner's next private turn carries. `OpenLoops.Scheduler`, in the
`Temporal.Scheduler` shape and the one claimer, arms one timer for the nearest
change, keeps check-ins inside the owner's active hours (`OpenLoops.ActiveHours`,
read from the owner's own messages; there is no quiet-hours setting), and
starts each `OpenLoops.CheckIn` under `OpenLoops.CheckInSupervisor` (at most
two at once; a full supervisor is a traced skip, never a queue): one isolated
model run that may call exactly `memory_recall`, `open_loop_list` and
`open_loop_respond`, whose one decision (speak, silent, later, close) only code
carries out, sending at most one message. `OpenLoops.Reactions` records what
the owner said next, read back as their own words. The two processes start
in the home's daemon, on a primary with open loops and memory on, read once at
boot.

Architecture Invariant: a check-in's model causes only the decisions in
`open_loop_respond`'s list, and it can never note or settle a loop; the
`:open_loop_checkin` key of its context is the whole gate between the
check-in's surface and the main agent's.

### `FermixCore.Cues`: Cues and Watchers

`Cues` turns push input into agent work. Its tree starts at boot only when
`[fermix_core.cues] enabled` and memory are on (`Cues.enabled?/0`); everything
that asks at runtime (a tool's advertisement, the scheduler's admission) asks
`Cues.running?/0`, whether the tree is alive, so a live flip of the switch
changes nothing until a restart. `enabled` and `door_port` are boot-bound
(`Setup.RestartState` says so); sources are reconciled on every config apply
(`Cues.SourceManager.reconcile/0`), and mandates and the routing `filter_*`
keys are read at each call. The path of one item:

1. A feed, a webhook or a local push hands items to `Cues.Ingest.accept/3`: the
   door (`Cues.Door`, Bandit on `127.0.0.1:door_port`, routes in
   `Cues.Door.Router`: local-push CloudEvents on `/cues/v1/:ref`, webhooks on
   `/cues/hooks/:ref/:random`, verified by `Cues.Webhook`), or
   `Cues.Source.Feed`, a worker under `Cues.SourceSupervisor` that polls with
   each hop pinned to the address `Net.Guard` checked (`Net.PinnedUrl`) and
   feeds the body to a `Cues.FeedParser` reader as it inflates, XML read one
   item at a time by `Cues.FeedXml`, so a feed's length bounds its work but not
   its memory. An X accounts feed (`Cues.XAccounts`) builds its search address
   from its handles, signs in with the X plugin's token and reads X's answer as
   one JSON document. A stream takes the path below instead. `Cues.SourceManager`
   starts and stops the workers to match the config. A JSON API feed, a webhook
   and the general stream read messages by the same dot paths
   (`Cues.JsonPath`).
2. Accept and route are one Repo transaction: the identity check, the cue row,
   one `cue_deliveries` row per enabled watcher the item is routed to, inbox
   eviction with its gap, and the wake-ups after the commit. Routing is by
   words (`Cues.ListenFor`): a `none` watcher gets every item (`passed`), an
   `llm` watcher only one its words to listen for match (`pending`), and an
   item no watcher took is a receipt (identity and hashes, no payload). The
   transaction is bounded: a Repo that does not answer in time is an error, a
   failed poll for a feed and a `503` with `Retry-After` at the door, never an
   exit.
3. `Cues.Filters` claims at most one delivery per `llm` watcher (four calls in
   all) and runs `Cues.Filter.Llm` under `Cues.FilterSupervisor` on the one
   Cues filter model (`[fermix_core.routing] filter_*`), else the main route at
   low effort; each call writes its own fenced settle.
4. `Jobs.Scheduler` admits passed deliveries through `Jobs.CueAdmission`:
   `Repo.claim_cue_run/4` claims the job and the delivery and inserts the run in
   one transaction, at most three cue runs at once, oldest eligible delivery
   first, and a delivery waits behind every older live delivery of its watcher
   with the same subject. `Jobs.Runner` runs it as a cue run (`Jobs.CueRun`, on
   the surface `Jobs.CueSurface` names), and `Repo.settle_cue_run/3` writes the
   run, releases the job and moves the delivery in one transaction.
5. A mandated tool call meets `Cues.MandateGate`, the first `AccessGate.admit/3`
   clause for a cue run: switches, freshness, the hourly limit, the pins
   (`Cues.Pins` holds the owner's approvals), `pin_args`, then the owner's
   validator (`Cues.Validator`, whose answer is the last line of its standard
   output). Approve mode goes through `Cues.Proposals` and the gateway's
   `/confirm`.
6. `Cues.Sweeper` expires, prunes and reports (retention, the 48-hour counts,
   proposal expiry, unknown proposal outcomes, gap notices); `Cues.Notices`
   tells the owner once per episode.

A stream's item is judged before it is stored (M60_CUE_INTAKE_AT_SCALE.md).
`Cues.Source.Stream` holds a WebSocket through a transport behind
`Cues.Source.Stream.Transport`, reading it with `Cues.JsonStream`, the general
source that signs in with the owner's key and secret and cannot rewind. It
never calls `Cues.Ingest`: each item goes through the words of the source's
`llm` watchers (an item none matched is counted `unmatched`; a stream routes
nothing to a `none` watcher), then through the rate buckets and the daily
budget, and is offered to `Cues.LiveFilters` with the watchers it matched. The
worker reads its watchers and what a live call needs at connect and on its 10 s
flush, which also writes its counts (`Cues.Counts`, into `cue_counts` as the
hour's absolute totals per incarnation) and the source's row; a row write that
fails closes the connection, which is dialled again. `Cues.LiveFilters` keeps a
live queue of at most 250 items per watcher in memory and runs at most four
calls (never two for one watcher's subject) under
`Cues.LiveFilterSupervisor`. It makes no synchronous Repo call: each call's
task writes its own result, a pass as one transaction (`CuesSql`'s
`{:pass_live, …}`: the cue if its identity is new, this watcher's `passed`
delivery, the call's ledger row) that wakes the scheduler, a drop or a failure
as the call's ledger row (`delivery_id` null) and the watcher's backoff, so the
filter budget and the hold count live calls as they count stored ones. Drops,
overflow and failures become counts; the last 50 drops per watcher stay in
`Cues.RecentDrops` (ETS) for labelling. From the `passed` delivery on, a
stream's item takes steps 4 to 6 like any other.

`Cues.Supervisor` is the last child of the core tree, so a crash of the job
scheduler or anything before it restarts the cue tree, which re-reads its rows,
and a crash inside it restarts nothing outside. It is `one_for_one` over four
children: the live group (`rest_for_one`: the live task supervisor, then
`Cues.LiveFilters`, first so a stream's watchers always reach it), the intake
group (`rest_for_one`: `Cues.Buckets`, the ETS owner for
token buckets, door slots and secret fingerprints, then the source supervisor,
the source manager and the door), the filtering group (`rest_for_one`:
`Cues.Filters`, then the filter task supervisor, so a dispatcher crash ends its
calls) and `Cues.Sweeper`. The door is in core, not in `fermix_web`, so it exists
under `--no-web` and in eval homes; a port in use leaves it `unavailable`, never
a crashed tree. Rows are the truth: every durable fact is a row in `memory.db`,
a process holds only timers and work in flight (a stream's live queues, recent
drops and the counts since the last flush are such work, lost with their
process by design), and the boot sweeps put a
`filtering` delivery back to `pending` without spending an attempt and reap the
runs a stop interrupted. No GenServer callback makes a provider call or a
channel send: filter calls run as supervised tasks and sends go through the
delivery layer with their timeouts.

Architecture Invariant: no text from outside reaches a notice, a source's
status or a source row. A stream service's error message goes to the log and,
behind the content gate, the trace; the source's status and notices are
Fermix's own sentences, so `list_cues` reads sources without tainting a turn.
A stream's secrets are read at each connection and kept in no process state.

Architecture Invariant: a cue is data, never an owner message. It never enters a
conversation, and its text reaches a model only framed as outside text
(`UntrustedContent`, label `cue:<source>`).

Architecture Invariant: a cue run is tainted from its first token: its context
carries the cue as an outside source, so the access gate refuses every
access-sensitive command outside an approved mandate, and no consent check
passes in it.

Architecture Invariant: nothing a cue run reads reaches the owner's memory. A
cue run writes no memory review input, profile or job summary; task notes are
their own rows (`source_type` `cue_task`) that only that task reads.

Architecture Invariant: every delivery transition is fenced. `CuesSql.transition/6`
compares the row's state and its fence (`filter_call_id` or `claimed_run_id`);
zero rows changed is `{:error, :stale}`, so a late write after a sweep or a
restart is refused, never retried blindly.

Architecture Invariant: a proposal runs at most once and only on the owner's
confirm: one update matches `waiting`, the token's digest, the chat and user it
was sent to, and an unexpired time. A call is proposed at most once per cue (the
proposal's idempotency key, over the mandate, tool, arguments and cue, is
unique), so a denied, expired or unreachable proposal is final for that cue. A cue run whose `job_runs.tools_started_at`
is set (an allowed mandate call or a proposal) is never retried.

### `FermixCore.Checklists`: the owner's lists

A list (M85) is the owner's own record of things to tick off: a list per
project in a folder such as Projects, sections inside, items with an optional
note. Its rows live in `memory.db` (`checklists` and `checklist_items`,
migration 56, `Memory.Repo.ChecklistsSql`), and `Checklists.Registry` is
their one writer, a module over the Repo, never a process. The model sees a
list only as markdown: `checklist_read` renders it (`Checklists.Render`, each
row with its `[n]`), and `checklist_edit` takes a call of changes, a list
each with its ops, which the Registry checks in the caller, `Checklists.Parse`
reading a `replace`'s markdown back into rows, and hands to the Repo whole,
where `Checklists.Ops`, pure, applies it to the rows the transaction loaded.
`Checklists.Note` is the per-turn rules line and the line naming the lists,
which `TurnRunner` appends beside the date note, and `ReplyBlocks` keeps the
lists a turn touched for its reply's `checklists` block.

The Mac reads and changes the lists over its chat socket (companion version
6, M85 §07): `Registry.device_index/2`, `device_list/4` and `device_edit/3`,
a device's op by row id through the same transaction, deduplicated by its
`client_msg_id` (`checklist_edits`, migration 57, its `kind` from 62). After
every commit, the model's, a job's or a device's, the Registry calls the
notifier the channels app registers in core's app env (`:checklists_notifier`,
`Companion.ChecklistNotifier`), which only sends each connection the lists
that changed; each `Companion.Connection` keeps what it holds
(`Companion.Kept`, at most 16 lists) and pushes them whole at the end of its
own 100 ms window, so lists add no process, timer service or poll.

What is mechanism and not list (M89 §07) is shared by every kind of thing
Fermix keeps: in core `Kept.Ids` (ids), `Kept.Positions` (position gaps),
`Kept.Access` (who may call, by tool prefix, and the outside-content frame),
`Kept.Notify` (the notifier), `StoreSql` (the transaction, which both
stores use) and `Memory.Repo.KeptSql` (the 30-day cutoff and a device edit's
receipt, applied once by its kind and `client_msg_id`); in channels `Companion.Kept` (what a connection holds and
owes of a kind) and the connection's one pull, edit and flush plumbing over a
`Companion.KeptKind` module, which `Companion.Checklists` is for the lists.
A kind's ops and their sentences, its SQL, rendering, tools and wire shapes
stay its own.

Architecture Invariant: one `checklist_edit` call is one transaction: every
change lands or none does, each list it changed moves its `rev` once, and a
row's `n` is never reused within its list.

Architecture Invariant: the lists are the owner's. `Kept.Access` admits
only the owner's private turn or voice call, and a scheduled job whose allowed
tools name the tool; the tools are left out of the cached capability catalog,
which an owner's group chat shares, so a shared turn sees no list tool, line
or name. After a turn read outside content it may only add and check, the
rows it adds stamped and framed when read back; every other change, a new
list included, is refused.

A reply's events (EVENTS_DRAWN_AS_CARDS) ride the same holder: each event
tool hands `ReplyBlocks.put_events/3` the card `Temporal.Card` makes of the
record it returned (the engine's sentences for when it is and when and where
it reminds), and `ReplyBlocks.events/1` keeps each event once, in its last
state, at most eight, for the reply's `events` block, a job's delivery
included. Nothing new is stored; the card is a receipt.

A reply's chips ride it too: `offer_replies`, offered only to a top-level
turn on one of Fermix's app channels (`ChannelPresentation.app_channel?/1`)
whose session named `choices` (`draws_choices`, which the phone's or the
companion connection's channel stamps on the turn's message, read off the
session and never the payload, `ReplyBlocks.draws_stamps/1`, and
`TurnRunner` carries into the loop context), hands
`ReplyBlocks.put_choices/3` two or three answers, of which a conversation
keeps the newest set alone, and `build/2` adds the `choices` block after
every other one, never under a reply with no words and never in a job's
delivery; a companion turn that holds several replies draws its chips and
its sealed drafts under its last alone (`ReplyBlocks.before_last_reply/1`,
which `Companion.Turns` builds every earlier reply's records with).
`ReplyBlocks.check_choices/1` is the one chip rule: the codec's block check,
the tool's refusal and the holder all apply it. Within it
`ReplyBlocks.unseen?/1` is the one rule for a character the owner cannot see
(by category and by a named list, never by being unassigned), which the
codec holds an email draft's addresses to as well, and a chip is never the
words of an approval card's answer (`AccessGate.always_actions/0`).

A reply's email drafts ride it the same way, with one rule more: the words.
`email_draft`, offered to every top-level turn on an app channel whose
session named `email_drafts` (`draws_email_drafts`, stamped and carried as
the chips' stamp is), hands `ReplyBlocks.put_draft/3` one draft a call, at
most three a turn. A mailbox is needed only to send a mail and a recipient
only once it is known: while a mail plugin of the known set (`gmail`,
`agentmail`) is ready by `Plugins.Status`, among the mailboxes the turn read
once as it began, the call names one and the draft's From is written by the
engine (the plugin's display name, and Gmail's signed-in address or the
AgentMail inbox the draft names when that is a bare address, which AgentMail
refuses to send from unless it is the owner's); with none ready the turn's
schema names no mailbox and the draft has no From, and a draft whose
recipient is not known yet has no To. The holder answers each with the
drafts the turn now holds, read in the call that keeps it, and the result
guides the reply by those drafts as a whole, never by the one just kept, so
the turn's last result holds for every draft. The mailbox rule wins: with
none ready, every draft of the turn has no From, and the result offers no
sending and no answer that sends it, unless another tool the model has can
send mail, whether the draft names a recipient or not, since the engine
knows only that no mail plugin is ready; the owner copies the draft from
its card. With a mailbox, while any draft of the turn names no recipient,
the reply asks who that mail goes to and nothing of sending, and offers no
answers; while every draft names one, it asks whether to send the draft,
or, for a later draft, in place of that, which version or whether to send
them all, and, on a turn `offer_replies` is offered
(`OfferReplies.advertise?/1`), offers that question's answers. The tool's
per-turn description (`EmailDraft.dynamic_description/1`), which the model
reads before any result, is a function of whether a mailbox is ready for
the turn and whether it is offered `offer_replies`, and names
`offer_replies` only on such a turn, since a model may offer answers in the
draft's own step. The engine never offers them itself.
`ReplyBlocks.check_draft/1` is the one draft rule, as `check_choices/1` is
for chips. When such a turn ends, `TurnRunner` seals its drafts
(`ReplyBlocks.seal_drafts/2`) and writes their words after the reply's
sentence (`stored_text/2`) before the queue delivers it and `commit/4`
stores it, since ConversationStore keeps a turn's text alone and the next
turn knows a draft only from those words; the reply's seal builds the
`email_drafts` block from that same sealed list, never from a draft put
later, so a row's words and its block are always the same drafts. Only the
seal takes a draft: a reply's `take/2` leaves the unsealed ones, so a
command answered while the turn runs never takes them, and the next turn's
start drops what a failed or stopped turn left (`ReplyBlocks.drop/2`).

Architecture Invariant: one function decides which block types a session
draws and which it is sent (`ReplyBlocks.drawn_types/4`): a snapshot of tool
records (`places`, `events`) from the protocol version that brought it, a
kept kind (`checklists`, and `trips` from companion 8 and mobile 3) once its
index is pulled, and a type added after mobile 3 (`choices`, `email_drafts`)
by name, only to a phone at mobile 3 or a companion connection at 8 or later
whose hello named it (`caps.phone.draws`, `client_hello.draws`, of which
`ReplyBlocks.hello_draws/1` reads the first `ReplyBlocks.max_hello_draws/0`
names and skips what it cannot read, so the hello never fails on it). Every
row leaves by one filter on it (`ReplyBlocks.for_session/5`), at
`Companion.Connection`'s encoder and `Mobile.Session`'s, so a companion 7 or
mobile 2 client, which refuses a row with a third block type, is never sent
`events`, and a turn is never told a card is drawn that its connection is
not sent. The same filter sends a session that draws `email_drafts` a row's
sentence alone, cut by the drafts' own words, which every other reader is
sent the row's text with.

### `FermixCore.Trips`: the owner's trips

A trip (M89) is the lists' second kind on the same mechanism: days and the
stops in them, each stop with its time, length, a fixed mark, a note and a
place. Its rows live in `memory.db` (`trips` and `trip_rows`, migration 63,
`Memory.Repo.TripsSql`), a day's date is the trip's start plus its position,
and `Trips.Registry` is their one writer, a module over the Repo. The model
sees a trip only as text: `trip_read` renders a trip, some of its days, the
index or the shared form (`Trips.Render`, each row with its `[n]`, the outline
past 32 KB), and `trip_edit` takes one trip's ops, which `Trips.Shape` checks
in the caller and `Trips.Ops`, pure, applies in the Repo's one transaction. A
stop's `place` is a place's own name or a link a search in the conversation
returned: before the transaction opens, `Trips.Placing` runs the call over the
trip as read to learn each stop's day, and `Trips.Lookup` resolves the words
with the configured place search around that day (`PlaceSearch.searcher/2`, at
most 40 a call, four at a time, 45 s; on Brave they queue for the home's one
pacer, `PlaceSearch.Brave.Pacer`) and the links from the conversation's
30-minute place index (`ReplyBlocks.place_by_url/3`); every lookup's record
joins the conversation first, so an offered link resolves in a later call.
Each day's town (`Trips.Towns`) is the near in force for it, the day's own
else the trip's, geocoded alone by the same place search
(`PlaceSearch.Backend.geocode/2`: the Apple Maps helper's geocode form here,
the Mac's `places` `geocode` op on a server, none on Brave) after the stops'
lookups and inside the same 45 s, at most 20 a call, and kept in the same
transaction in `trip_towns` (migration 66), keyed by the near's exact words,
so a changed near can never show an old town; `Trips.Wire` puts the found
town on every day it is in force, and the trip placer finds the rest on its
runs (`Registry.unresolved_towns/2`, `settle_towns/4`).
`Trips.Note` is the rules line and the line naming the trips, only while one
exists, and `ReplyBlocks` keeps the trips a turn touched for its reply's
`trips` block (a kept kind: drawn once a connection pulls the trips index).
Every list of the trips (a device's index, that line, `trip_read`'s index) is
in one order, `Trips.Picker`'s, pure: now, to come, undated, then over, judged
against today in the trip's zone or the home's (`Clock.shown_zone/1`), a trip
that is over marked `past`. The date alone moves it, so `Trips.DayTurn`, a
primary-only process with one timer armed for the next local midnight a trip
starts or ends at, never more than 10 min ahead (the BEAM's monotonic clock
stops while a Mac sleeps), sends the index again by the path any change takes
(`Kept.Notify.index_moved/3`) when the order or a `past` moved, and once at
its boot, so a restart never swallows a turn.

Architecture Invariant: one `trip_edit` call is one transaction: every op
lands or none does, the trip's `rev` moves once, and a row's `n` is never
reused. The place lookups and the towns' geocodes run before it and never
inside it, and neither is a tool call: one model call is one
`[:fermix, :tool, :exec]` event.

Architecture Invariant: the trips are the owner's, by the lists' rule
(`Kept.Access`), and the tools are left out of the cached catalog. After a
turn read outside content every op runs, and a stop it adds or gives words,
a note or a place is stamped and framed as data when read back; a trip
tool's answer is not outside content (`UntrustedContent.outside_source/3`
records nothing for it), and neither do the engine's own lookups taint the
turn, their names and addresses quoted as a provider's words.

### Sandbox and Command Execution

`FermixCore.Sandbox` is an in-process policy gate over paths, working
directories, and shell plans. Modes (`strict`, `standard`, `open`) expand to root
sets, command profiles (`bare`, `assistant`, `extended`) pick the allowed
commands, and `Hardline` refuses catastrophic commands. `Sandbox.Env` resolves
`[sandbox.env] allow` one name at a time, and `EnvHealth` records misses for
readiness. The owner-gated `request_directory_access` tool plus `/confirm
<token>` can grant a denied directory. `Sandbox.OsSandbox` also wraps every
command a turn runs (the shell tool, the command tool, the git tools) so the
kernel holds it to the mode and keeps Fermix's home, secrets and keys out of
its reach; `Sandbox.confine/4` is the one entry point and `OsSandbox.unreadable/1`
the one read-deny list (every entry write-protected too; nothing on it sits in a
temp folder, which Landlock could not close without closing it whole, so the
Secret Service writer stages a key being saved in `secrets/.staging-N/`). On macOS that is
`sandbox-exec` with a Seatbelt profile built from the same roots. On Linux it is
the `fermix_landlock` exec shim (`apps/fermix_nif/c_src`, built like `disclaim`:
strict flags in lockstep with `ci.yml`, zig per release target through the
Burrito target's `LANDLOCK_TARGET`), which checks the Landlock ABI (below 3
refuses, since ABI 2 cannot refuse a truncate), starts a session of its own
(an Erlang port's child already leads one), sets `no_new_privs`, adds one rule
per argument and execs the command. ABI 5's device ioctls (granted to the
terminals only) and ABI 6's signal and abstract-socket scopes are asked only
of a kernel that has them. `Sandbox.Landlock` carves the rules folder by folder around the
protected paths, since Landlock only grants, and the shim refuses every command
by name on a kernel that cannot hold them. Doctor's `os sandbox` row checks
either kernel. Everywhere but macOS (`OsSandbox.seatbelt?/1` false: Linux, whose
Landlock cannot refuse a command's connect to the account's service manager or
session bus, and any other system), a built-in marked `host_command?`
(`shell`, `git_write`, a declared command) in a turn that read outside content
goes through `Capabilities.AccessGate` like an access-sensitive plugin command.
One that runs unconfined everywhere
(`host_command_confined?` false: the `codex`/`claude_code` presets and the
coding runs `coding_run` starts) goes through it on every platform;
the next run a finished coding run's follow-up turn starts with the same coding
harness in that run's own starting folder (both read from its ledger row), once
per finished run (the admit links the child to it in
`harness_run_continuations`, beside `harness_runs`, and refuses a second
chained child in the same transaction) and with
only its task, folder, model, effort and limits, dispatches
there labelled `chained`. A request re-run after the owner's `/confirm` (a
directory grant, a vendor-config acknowledgment) carries what its parked turn
had read through the gateway's resume intent, and the resumed turn starts from
it. A chain's metadata (`harness_continuation`, its depth, the finished run) is
kept only on what the continuation dispatcher or the grant resume ingests
(`keep_chain_metadata`); the gateway drops it from every other message, as it
names the conversation.

`CommandRunner` is the entry point for spawning external commands. In the daemon
each command runs in a temporary `CommandHost` under `CommandHost.Supervisor`,
the first child of the core tree; the host owns the port and the OS process
group, and ends the group through `ProcessGroup` and `FermixNif.kill_pgid/2`.
Callers without a supervision tree pass `supervised: false`. Every command it
starts reads its standard input from a file, then end of file: `/dev/null`, or
the `:input` a `run/3` call gives it, never the port's own pipe.

Architecture Invariant: however a `CommandHost` ends (exit, timeout, cancel,
output cap, owner death, or shutdown), it signals the whole process group.

### `FermixCore.Harness`

The coding harness runs Codex (`Adapters.CodexExec`) and Claude Code
(`ClaudeHeadless`). The daemon supervises
`Manager`, `RunSupervisor` and `DeliveryWorker`. `Harness.Ledger` claims
the home route, reserves the machine and publishes the admitted run before
the CLI starts. The run streams under a sanitized environment (`Harness.Env`,
`Harness.Identity`) and spools output under `FERMIX_HOME/harness/runs/<id>`.
A run of a harness that has no adapter goes through Code instead, and no
harness is offered that way yet. Its process is a `SessionRun` where others
have a `Run`: it asks `Coding.Home.Runs` for a session, or for the next turn
of the one the same chat or job left, and brings the outcome home from
`coding.db`'s record of the run, with the report kept beside the reply
(`report.json`, `result.txt`). The work is not in that process. So the
Manager starts one that is lost again, and after a restart ends no such run
before one has read the record. It says that the report was taken once the
home's own record of the end is kept. `SessionOutcome` has the words for how
such a run ended, for its message, its chat's next turn and the tool
that reads one run. What its harness asks waits as a card in Code. In a run
that a job started nobody is there to answer, so Code refuses each request as
it comes (`Coding.Executor.Live`). In a run that a chat started `RunQuestion`
puts it to that chat too, and the `/confirm` or `/deny` typed there comes back
through `Manager.answer/3` and the run's own process to Code, which takes one
answer to a request. The tokens are the channels' own: core reaches them
through the `RequestConfirmations` behaviour, which the config names as it
names the continuation dispatcher.
Launch needs both `Authorization` (an attended owner turn or an allowlisted job)
and `Consent` (`[fermix_core.harness] approved`, this computer's own in its
`machine.toml`, with `codex_home` and `claude_config_dir`: M98 D5; a new home
has it on, `Harness.Config.new_home/0`). Outcomes come back through
`Continuation` or `Harness.Delivery`.

`Harness.MachineStore` owns `device/coding.db`. Its single writer checks
the receipt, a run's physical write roots and the appropriate capacity in one
transaction. Interactive and one-shot work have separate limits. One-shot runs
keep out of each other's checkout; a Code session locks none. `Memory.Repo` keeps the home route, continuation and
delivery projection. `Coding.Home.Cutover` freezes the legacy inventory and
verifies the machine commit before enabling admission. Rollback goes back
only to a floor-aware release, and the first of those is the one that brought Code:
a release refuses a `coding.db` holding a floor it lacks, admits no one-shot run
while it does, and keeps the settings it does not know (`docs/RELEASING.md`,
*Rollback* and *First floor-aware release*). New work verifies the executor and its import marker against this home's
epoch. For an admitted run, the home looks up its original executor and the
machine checks that identity inside its writer before recording the session,
progress or outcome. This path needs no new admission or epoch file read.
The first use of Code narrows chat resume to an exact, untransferred thread
in the originating chat or scheduled job.

### Coding worker

The coding modules are split by where they run, one namespace each.
`Coding.Home.*` runs on the home: the Code channel's entry (`Service`),
the narrower one of the home's own run (`Runs`), routes, request claims,
queued Stops, notices, projects, dictation and the sign-ins its devices
began on linked computers, which reach their records
through `Memory.Repo`. `Coding.Executor.*` runs on the
computer that runs the CLI: discovery, sessions, turns, the worker and its
CLIs, which reach `device/coding.db` through `Harness.MachineStore`;
`Coding.Executor` itself is the entry both routes reach, and it makes the
requests of a run (`Executor.OneShot`). The home computer
runs its own executor in the same VM, and there the two halves meet
directly: `Home.Service` opens that executor's store, `Home.Sync` names its
sessions in an inbox and drains its journal into `memory.db`,
`Home.Cutover` moves the old ledger into `device/coding.db` once, and
`Executor.Activity`, `Executor.Index`, `Executor.Preset`, `Executor.Grant` and
`Executor.SessionTools` reach the home back on that same local path. Each of these serves this computer only,
never a linked one: `Sync.names/2` asks the computer of a scope with a
`:peer`, and
`Activity.publish/3` drains to the home only for a scope that carries the
home's `:repo`. `Coding.Store.*` is the in-store code a store runs in its
own writer: the `execute(conn, op)` operations `MachineStore` and
`Memory.Repo.CodingSql` dispatch to, and the fence schedule and restart
drain `MachineStore` keeps in its state. An in-store module never names
either store process, or a Home or Executor module that reaches one, since
that call would wait on itself (`:calling_self`). A module that does both
halves of one job is split in two, one per side, under the same name
(`Store.ConfigReview` and `Executor.ConfigReview`, `Home.Sync` and
`Executor.Sync`, and so on). Six modules serve every role and stay at
`Coding.*`: `Protocol` (the wire vocabulary: request types from
`coding.schema.json`, turn outcomes, opaque handles), `Deflate` (a line
packed for a phone or a linked computer), `Telemetry`, `Recap` (what an
agent's answer may be, and what is taken out of it), `Harness` (what Code
asks a coding harness) and `Harnesses` (the one list of them). Each harness is
one module, `Coding.Harness.*`, and one line in that list; shared code asks it
and never compares a name, and `Coding.HarnessNamesTest` fails on a line that
does. What only some harnesses can do is an optional callback: what offers it
and what does it both ask `Harnesses.can?/2`. Its own update command is one:
`Management.HarnessUpdate` runs it as a management job, for the owner's press
alone. Listing its own sessions is another:
the harness finds them and `Executor.Sources` and `Executor.Repair` keep what it
finds, and one that lists none has only the sessions Fermix started in it. Where
the sessions are files, a look every 15 minutes finds what the watch of them
missed; where they are not, that look reads the whole list again, and a session that is no
longer in it leaves the list as one whose file is gone does (`Store.Inventory.vanish/3`). A harness
whose program alone knows its sessions has it asked, for its list and for all of
one session, each time by a start of its own (`Executor.ProgramSessions`). A
session said again that way is kept for a while and paged from there
(`Executor.ReplayReader`), has no tail, and is without the turn Fermix runs in
it. Such a program also reports which optional actions it can do. That is kept
with the harness's source (`coding_sources.abilities`), before any session of
its list is, and `Harnesses.offers?/3` asks it beside the callback. A harness also
says whether the time it lists a session by can be trusted, and
`Store.Inventory` keeps none that cannot, so no rule that reads a session's time
has to ask again. It says too whether it can be known that a session is open in no
other app (`free_known`). Where it cannot, one that Fermix did not start takes no
message and is offered as a copy (`Store.Pages.hold/1`). What a session says and
how a turn of it ended, every harness answers, each from its own records:
`Executor.History` keeps what holds for all (the seal on a page's cursor, what
a missing history means), and `Executor.NativeEvidence` how a file proves an
end. A turn whose end Fermix lost is asked about again
(`Executor.NativeOutcomes`) once its session's file changed, and for a harness
without files at each of those looks, for a week. The items of a record come
from the harness's driver in the coding worker (`FermixCoding.Driver`), which
the harness's module names, so a turn's live view, its history and a tail are
made in one place (`Executor.HistoryRecord`).
Who else has a session open, a harness is asked
(`c:Harness.holds/1`) or processes it names follow (`c:Harness.watches/0`):
`Executor.Supervisor` starts those, and one `Executor.Shown` for each harness that can
be asked, and nothing for one that needs neither. Whether a look that finds a session
free may end a hold is the harness's to say too, and `Store.Inventory` reads it.
A harness plans each launch too (`c:Harness.plan/4`, `c:Harness.fork/4`) and says
four things of it: whether its program stays up or runs one turn, whether the
message is part of the launch, what an end without a result means, and how long its
program has to end a turn that the owner stops. Once that time is over its process group is
ended, and the log says that a command it had started may still run: one that put its
commands in groups of their own takes none of them with it. An engine that stops gives a
session two seconds at most, since all of them share the time a shutdown has.
`Executor.Provider` adds the session's folder and what was chosen.
`Executor.Live` does what they say and never asks whose launch it is, and the
coding worker is told the driver's module and takes any that is one. What a driver's
protocol leaves to the program, the plan says beside those facts: how a session is opened
again, and whether a call the owner denies ends its turn, which the card then says. A program
that asks before it reads a file the message names is answered by its driver, which gets those
paths with the message (`Executor.Attachments.send/2`), and the owner sees no card. An action
that only some harnesses can take has one line in `Harnesses.offers?/2`, which the
list of a session's actions and the request for one both ask. Whether a turn that runs
takes more words is a fact of its launch, so it is kept with the turn, and Steer is
offered by it. The menus are a harness's too (`c:Harness.facts/3` and the callbacks for
its permissions): `Executor.Options` draws them, seals them with a revision a Send must
name, and hands what was chosen back to the harness's plan, and one without them has
empty menus and the same path. One can have models and no permissions. A part of the
permissions can be one that only some versions of a program have, as Codex's Plan mode is:
then no set names it, the menu leaves it out, and a set kept from before it is the first that
has the rest (`Executor.Permissions.kept/3`). A card's answer can change what a turn runs
with, as the yes to a plan does: its driver says so (`Driver.permitted/1`), and the session
keeps it. Codex ends its turn with a plan and asks nothing, so its driver asks
(`FermixCoding.Codex.Plan`), and the yes starts Codex's next turn inside the same turn of
Fermix's, which `Store.Segments` keeps as the two parts of one. A choice can take the
owner's words on why (`reason`, `Executor.Decision`), and what becomes of them is the driver's
to say: Claude Code is told them in its own sentence for a refusal, which its history is read
back by (`FermixCoding.Claude.Items`), and Codex as the next message of the owner's. The live
view then shows them as theirs (`Driver.said/1`). A harness whose program can stop
one task alone says which steps left something running (`Driver.stoppable/1`,
`FermixCoding.Claude.Tasks`). The view names those steps, and the stop of one goes to the
driver as a steer does: its caller waits for what the program says came of it
(`Executor.Live`). Where a program says
what can be chosen only as it opens a session, as Antigravity's does, its driver passes that
on with each turn, the store keeps the newest for the account it was offered to
(`Store.ProgramOffers`), and the harness answers with it (`Executor.ProgramOffers`), so no
menu starts the program. Such a program keeps no choice with a session, so the driver sets the
model, the level and the mode before each message. The commands and skills that a program lists in
a folder are part of the same facts, kept in memory with them (`Executor.Commands`), and what one
of them adds to the message it was chosen for is the harness's to say (`c:Harness.command/2`). A
harness's rename, the pictures it takes, a question to a copy of a session and the requests of its
terminals are each one optional callback, and without one Code refuses the rename or the file,
tells a project how the session stands and asks
for no recap, and starts nothing. Every harness says which files of a project it reads as
it starts, and `Harness.VendorConfig` watches them all, whichever harness runs. Every
harness says as well whether it works in its session's folder
(`c:Harness.works_in_folder?/0`): for one that does not, `Executor.Changes` keeps nothing of
how the folder stands and `Executor.Files` opens no file of it. The GitHub project a folder
belongs to is a fact of the folder, read beside its Git state (`Executor.Origin`, which lets
nothing of a remote's address out but its host and path), so the rows of every harness have it.
A session can work in folders beside its own where its harness says so
(`c:Harness.extra_folders/0`). Their list comes with a Send and is kept with the session, and
`Executor.ExtraFolders` looks at each as a turn starts, as the session's own is looked at: its
access, its place and its startup files, which one review holds for them all. Every turn has
such a list, if an empty one: a session that Code has yet to run starts with the folders its
own record tells. What names them to the program is the harness's driver or its launch plan, and
Codex's driver ends a turn whose thread opened with another list.
A session can go on from before one of its owner's messages where its harness says so
(`c:Harness.rewind/0`). Nothing is taken back by itself: the next message names the earlier one,
the harness finds the place before that in the session's history (`c:Harness.rewind_point/3`),
and `Executor.Rewind` refuses a place that the turn cannot start from. Claude Code is told the
place as it starts, and Codex by its driver. A harness that keeps the files too
(`c:Harness.rewind_files/4`) gives them back in a turn of its own, as it shortens a session in
one. What was taken back stays in Claude Code's file, so all that reads the conversation there
follows its live branch alone (`Executor.ClaudeBranch`).
A session can work toward a goal where its harness says so (`c:Harness.goal/0`): the program
starts a turn of its own as each one ends, until the goal is done or something stops it. All of
them are one turn of Fermix's, with one slot, one Stop and one end, and `Store.Segments` keeps
each as a part of it. So a turn is over once the program's turn has ended and no goal goes on.
The driver knows that from the program, which says what the goal is before each of its turns
ends, and it waits a while at most for the next (`FermixCoding.Codex.Goal`). It follows a goal
whoever set it. A Stop pauses the goal before it interrupts, since the program would start
again. The program keeps the goal with the session and the store has none of it: while a turn
runs, `Executor.Live` has the program's last word, and at rest `Executor.Goal` asks the process
that reads histories, which opens no session and so starts nothing. What changes the goal at
rest holds the session meanwhile, as a rename does (`Executor.AtRest`).
Which settings of `[fermix_core.harness]` are its own it says too
(`c:Harness.settings/0`), and `Harness.Config`, `Setup.MachineFile` and a save read them
from there.

An app, a home and a linked computer from before a harness came know the first two by
name (`Harnesses.first/0`), so another is offered to one that says it knows more. An app
says so in its hello (`agents_v`). Without that `Home.AppHarnesses` leaves the others out
wherever a computer's harnesses are listed and names none as the default; sessions, alerts
and recaps of any harness go to every app. A linked computer keeps the form an older home
reads for the first two and offers the others beside it, and a home that reads those says
with its requests which harnesses it knows (`Executor.Link`). A home that does not is told
no change of another (`Store.Journal`): it would refuse one, and with it every change after.

What is left of a harness's plan is read for an app that draws it, which says so in the same
hello (`usage_v`, `Coding.Usage.told_to?/1`). For any other app no harness is asked, no answer
waits and no frame goes out. A linked computer's offer says that it takes the word, and only
then does the home repeat it with such an app's requests (`Home.Route`). Every other word that an
app says of what it draws goes that way too (`Coding.AppWords`). What a harness says of
the plan unasked in a turn goes from its driver through `Executor.Live` to the one owner of the
numbers, which changes those it holds by it and asks nothing (`Executor.UsageCheck.noted/4`).
One question comes from no app: once a turn that its harness refused at a limit
(`Protocol.limit_failures/0`) is recorded and told, `Executor.LimitsReached` asks that owner
anew, in a task that nobody waits for, and keeps the used-up limits that count for the turn's
model (`Coding.Usage.reached/2`) with the turn. Every app that reads the turn gets them as its
`limits_reached`. A program can also end such a turn as done, with last words that used no model
by its own count (`unmetered`, `FermixCoding.Driver`). Then `Executor.Live` starts the same
question as the turn ends, and records the turn once the answer is there and the program is gone:
as failed `quota`, with those limits, or as completed where nothing that counts is used up or no
answer came. The words themselves are never read.

`Coding.RoleBoundaryTest` scans the source and holds six
rules: no in-store module names a store process or a Home or Executor
module; no shared module names a store process or any role module; no
harness's module names a store process or a Home or in-store module; every
module sits in its role's folder or is one of the seven at the root; the
store processes' own code calls a Home or Executor module only through a
listed few that reach no store; and every call across the Home and Executor
split is listed by module, function and store operation. Both lists only
shrink.

Codex's own threads are read back over one kept app-server per home
(`Executor.CodexReader`): starting one opens Codex's history, which takes
longer the more there is, and every read after that a few milliseconds. It
has one read at a time, and ends after five minutes without one, at any fault,
and when the CLI, its sign-in or its settings change. A thread is read a few
items at a time (`Executor.CodexItems`), never a turn at a time: one turn can
hold thousands of items and tens of megabytes. Only a thread from before Codex
kept items, which says so itself, is read in whole turns.

What a step changed is read from the agent's own record of it, never from the
working file: its driver turns that into the one form of
`FermixCoding.Change`, for the live view and for history. A step carries the totals and the
first lines; history adds a handle to each file it shows only in part, which
opens as a diff like a file of the Changes list (`Executor.History.change/4`).
The lines of a file Code never lists (`FermixCoding.FileName`, the one rule for
that) are dropped as the record is read. Fermix stores none of them.

The agents of two sessions on one computer write to each other through the
engine. Each session's CLI gets the two tools of `Executor.SessionTools`, in
the way its harness says it can call them (`c:Harness.tools/0`), and none where it
has no way: Claude Code calls them through its driver, Codex at a listener on `127.0.0.1`
(`Executor.SessionDoor`, bound for the first Codex session, at a port of its
own that a restart of the listener keeps) with a key made for that one CLI
process, of which only a digest is held. A message waits in `device/coding.db`
(`Store.Messages`) with the access its sender's turn ran under
(`Executor.Grant`), checked again when `Executor.Delivery` hands it over: as a
steer into the turn that runs there, or as the first words of a turn admitted
as a Send is, whose request ID is the message's own, so a crash starts no
second one. A turn that a message started answers it with its final reply,
which the store records in the transaction that settles the turn. A turn at
work ends on words for its owner, so its agent is told to answer a message it
takes in with `message_session`: what it sends that session with no answer
asked is the answer (`Store.Messages`), and only without one does the final
reply go back. No process waits for an answer, and a message's text is deleted
once it is read or returned. A message starts a turn by itself, so the owner's
Stop is kept on the turn it stopped (`stopped`): a session whose last turn has
it takes no message until the owner writes there, which their next turn then
takes. An engine from before messages can use the store between two that know
them; as this one starts, it closes what that one left (`Store.Turn`'s
recovery).

The owner's agent and their jobs read what each session's own agent says of its
work with `coding_brief` (M125); no app does. `Store.Recaps` keeps, in
`device/coding.db`, which session owes a
recap and since when: every end of a turn moves its time to four minutes on,
Fermix's own as the turn settles (`Store.Turn`) and a terminal's as the look
that finds it writes the row (`Store.Inventory`). It tells the home of a session
as a turn of Fermix's begins, which may wait for the owner long before it ends,
and of one that works on in a terminal at most every five minutes.
`Executor.Recaps` looks
twice a minute and asks at most two at once (`Executor.Recap`): Claude Code by
a question beside its session, in a copy that is never saved
(`ClaudeHost.aside/4`), Codex in an ephemeral fork. The copy keeps the session's
model and its tools' definitions, which the provider still holds, and may run
nothing: every hook and MCP server is off. Both are asked the same (`Executor.RecapQuestion`): a
recap of the whole session, which replaces the one before, and what was settled
since, a line each, which are only added to. A compacted session no longer holds
what its first recaps told of, so the question carries the last recap and the
newest 16 KB of the settled lines, and says how many older ones are kept. Claude Code
gives its answer whole, with no sign of life before it, and a long session's agent can
think for minutes, so an answer has ten. The store hands a session out once in the
fifteen minutes that an ask may take in all, though a turn of it ends meanwhile
(`not_before`), and never one still being asked. It leaves one that ran out of time
alone for six hours, whatever the reason was: a slow line, once, costs a session as
much as an answer too long. The answer is
cleaned whole before it is read for its parts, as a secret can stretch over lines
(`Coding.Recap`; one over 32 KB is refused, never cut), then written to
the session's journal, so it reaches the
home as any change does: on the home's own computer at once, and from a linked
one over the standing watch (`Home.Follow`), after however long it was away. A
page of the journal is bounded by its bytes too, so it fits the link, and the
answer says whether `more` waits.
The watch in turn tells the computer which projects keep recaps (`recaps`), each
with how often the home dropped the ones that computer brought: with the switch,
with the project's last folder there, or with the project (`coding_recap_drops`).
A recap brings that count back, so one from before is not taken in, and at
another count the computer starts afresh, with no line held for kept that the
home no longer has.
The home keeps one row for each session in `memory.db`, and its settled lines
beside it, up to 5,000 (`Memory.Repo.CodingRecaps`). `Home.Status` reads them
for the tool, and it asks each computer that is there which of them work or wait
for the owner now (`Store.Pages.names/4`). `coding_brief` tells some 24 KB an
answer (`Home.Brief`): what one leaves out it names, with the project, the
session or the place to go on after that brings it. `Home.Note` is the per-turn line naming the
projects, which `TurnRunner` and a Realtime call append after the lists' and
trips': a project is called what its folder is, so a question naming one would
otherwise read like any other.

A Claude Code session that the owner runs in a terminal can ask Fermix for an
approval beside the terminal's own question. `Executor.ClaudeTerminalSwitch`
owns that for this computer: `claude_terminal_requests` in its `machine.toml`.
Where the file says neither on nor off, a release turns it on by itself: its look
waits, once a minute, until the home is no new one (`ConfigStore.new_home?/1`: the
first start writes its settings) and Claude Code is there, stores that it is on, and
leaves another home's plugin alone. One that does not work once it is installed is
taken out again and given up until the next start or the owner's turn. A build from
source does none of this. The file is that key's one copy: the switch reads it there each time, application
environment holds none, and every save of the settings writes back what the file
says. On, `Executor.TerminalDoor`
listens on `device/terminal_door.sock` (HTTP, mode 0600), and Claude Code has the
plugin that `Executor.ClaudeTerminalPlugin` writes under
`device/claude_terminal_plugin` and installs with Claude Code's own commands. Its
one hook runs the script `ask`, which sends the door what Claude Code says and
prints the answer (below), and nothing at all when the door is shut or has none, so
the terminal decides. A CLI that Fermix starts carries
`FERMIX_STARTED_CLI` (`Harness.Env.mark/0`), and the script leaves those alone.
The switch only holds how that stands. To turn it on, to turn it off and to look
are three functions of `Executor.ClaudeTerminalSteps`, each with its own undo, run
one at a time in a task with one deadline, so the switch always answers. A look
follows what is stored: with on it opens the door, writes the script again and
updates an old plugin once, and it turns it off when the owner took the plugin out
in Claude Code or another home has it. The switch says which of these it was, and
what of the plugin Claude Code did not take out, until the next turn or the next
start. An engine that starts with it on takes one;
where on or off is stored nothing looks by itself after that, so a door that ends is said to be down and the
next look opens it, while one that lives and cannot listen tries again by itself.
Each turn, and a look that turned it on or off by itself or gave it up, is a point of
telemetry by its outcome (`Coding.Telemetry.terminal_switch/3`).
The owner turns it on and off by the second row of the `harness_machine` settings
section (`Management.Settings.TerminalRequests`), in an app, on the setup page or
with `fermix settings`. The row says what the switch holds, and before an engine's
first look has ended what is stored. Drawing it lets a look run, at most one in ten
seconds (`glance/0`), and waits for none: the next draw says what it found. A save
asks the switch for the turn and is answered before an app stops waiting
(`turn_within/2`). A longer turn goes on, and the row says so; the setup page, which
has no such limit, waits for its end. A turn waits for a look that runs, and a second
turn is refused as busy. The section names the home's own computer, so an app on a
linked computer is shown the row read-only, and the engine refuses a save from there.
There is no row yet for a linked computer's own switch: what a terminal there asks
does not reach the home's apps.
The switch stands last in the executor's tree with a restart budget of its own.

`Executor.ClaudeTerminalRequest` answers what the door is sent, in the connection's
own process (`TerminalDoorRouter`). The session is the one Fermix has under the ID
the request names, and its record the file Fermix has for it, never a file the
request names. The request names its turn, whose lines in that record say whether it runs
in a terminal, and one that does not, as with `claude -p`, has no card. It names no call,
and the card waits for none: Claude Code writes the call mostly after its question was
answered, so which one it was is read there with what became of it, from when the card
stands on (`Claude.RecordCalls`). A second request of a session with the same tool and
input waits for the first one's card to end, for a second at most. The card is the one
that a turn Fermix runs has for the same request, without its choice to stop the turn:
a question with its fields, a plan, or a call to allow, with a rule to save where Claude
Code suggests one (`Claude.Approvals.terminal_card/4`). What an answer holds goes back
in the words of the hook (`terminal_decision/4`): the replies to a question, the plan as
it came, the rule. `Executor.TerminalRequests` holds the cards, eight for a session and 32 in all,
and names no harness: it shows the open cards of a session, lets an app read the rule
that a choice saves, hands an app's answer to the process that asked, and tells the one
ending of each. An app hears that its answer was taken only once the session's record says
that the call began, or, in its result, that a hook let it run or refused it. The
record says at once that a call which can change something began, and nothing of one
that only reads before its result. So after ten seconds without a word the app hears
that the outcome is unknown, and the card waits on, apart from the open ones and
counted with them, while the record is read for ten minutes more. A request that can
have no card is answered `{}`, and one that Fermix can say nothing to is
answered 503, of which the script prints nothing: the terminal's own question stands
either way.

`Executor.CodexServer` is the same for the Codex sessions in the owner's terminals, and
needs no switch: every Codex terminal is a client of one server that Codex starts, and
this process joins it on its socket in the Codex home (`Executor.CodexServerSocket`, a
WebSocket). It looks for the server every five seconds while Code is on and says nothing
where there is none. What the server says goes through a reducer without side effects
(`Executor.CodexServerState`, with `CodexServerThreads` for which thread is whose and
`CodexServerAsks` for what each asks), and the process does what it returns. A thread is
the owner's where `TerminalRequests.session/3` says so of the session at the end of its
parents, and nothing is kept of any other but its place. Codex keeps a thread loaded and
locked for as long as something follows it, so one is followed only while it is at work. A
request's card is the one a turn of Fermix's has (`FermixCoding.Codex.Terminal`). A
question that holds no turn is found in the session's items, back to the owner's last
message, and its answer goes in as the owner's next one, in Codex's own form for it, which
names the question (`FermixCoding.Codex.Messages`). The server says when a request
is resolved and not by whom: an answer from here was the app's, and any other was the
terminal's, a no where the step is then declined or the turn stopped. A request that can
have no card gets no answer from here. Each harness names what it starts for its own
terminals (`c:Harness.terminal_children/0`), and this process has a `RestartGuard` of its
own there.

Cards are in memory alone. `coding_questions` has a row for each, under a turn
outside Fermix, and a holder that starts ends the rows an earlier one left, whose
connections are gone. A row that can still be answered makes the session's own need
an answer (`Store.Pages`), and one that is answered leaves it the terminal's turn.
`Executor.TerminalCards` lays the cards beside that turn in what an app reads, those
whose answer nothing confirms in a list of their own, and brings an app's answer to
the holder. Each change of a card moves the row's revision and is told to every
stream of the home (`TerminalRequests.listen/2`), an ending only once the store has
it. The record of a call that was denied from an app says only that a hook refused
it, so the row keeps the call's ID and history says who did: from the card's ending
on, which is stored before it is told and is where the call is first known. The holder
stands before the switch in the executor's tree, with a restart budget of its own, and
each step of a request is a point of telemetry
(`Coding.Telemetry.terminal_request/1`).

A Code session whose turn completed with nothing running and no card
stays loaded for ten minutes (`Executor.Live`): its reservation turns
`idle` and keeps its slot, and a follow-up Send
with the same choices runs in the same CLI process once the workspace
and access are checked again and the CLI is still signed in to the account
it loaded under; after a switch the Send loads the session afresh. Claude
Code lets a terminal run turns in a session Fermix keeps loaded, and the kept
process never learns of them, so a Claude session is reused only while the
newest turn of its transcript is its own last one (`Executor.Execution`,
`Executor.NativeEvidence`), and a list of live processes that shows another one in
it unloads it (`Executor.Shown`).

A session another app has open takes no turn, whichever agent it is
(`Store.Pages.hold/1`): that app would show none of it and go on from its own
conversation. Who has a Claude session is Claude Code's own list
(`claude agents`), which takes a CLI up to a second. The `Executor.Shown` that asks
Claude Code reads it while an owner has a Claude session open in Code, and with nobody
having one open when a process came or went: Claude Code keeps a file for each live
process in its profile's `sessions`, `Executor.Watcher` watches that directory too, and
a change in it has `Shown` compare those files with what they were before its last read. A
process that came, went or changed session reads the list at most every five
seconds, one that only wrote its file, as it does at each turn, at most every
thirty. A hold about to refuse a turn or a message has the list read once more
first (`Shown.fresh/3`), as does a chat's or a job's run that resumes a Claude
session (`Tools.CodingRun`). The list names Fermix's own processes as it names a
terminal's; `ClaudeHost.agents/2` marks them by process number, as
`WorkerManager.own/1` knows them, and they hold nothing. The last check comes
right before a turn is sent (`ClaudeHost.claim/4`). Codex refuses the second
writer by itself. It tells no other process
which threads it has open, so `Executor.CodexWatch` looks at the locks it keeps
on them every five seconds, and at the newest turn of each whose rollout changed
(`Executor.CodexHolds`); a Mac reports no write to a rollout Codex keeps open, so
this also tells `Executor.Index` when to read one again. A terminal of Antigravity
locks a file of its session too, which its `Executor.Shown` asks for
(`c:Harness.holds/1`) and a turn asks for once more right before its message goes in
(`c:Harness.claim/4`). Only a held one says anything: a second terminal in the session,
or another app, holds none. `Executor.LockFiles` reads the locks of both and takes none.
The time that turn was
seen to end is kept (`coding_threads.rested_at`), since its last write is read
after it and is no sign of work. What another app runs a session with is read
from the end of the session's own file (`Executor.ObservedPolicy`): an app shows
it, and until Fermix first runs the session it is the permission selected there,
where Code offers it (`Executor.Options`). That file also says whether Claude Code
last ran the session without its feature flags, as it does where the owner turned
telemetry off, which VS Code's terminals do when VS Code sends none
(`Executor.ClaudeFlags`). A turn, a fork, a rename and a recap's copy start with
`DISABLE_TELEMETRY` where it did, and only there (`Native.plan/4`): that keeps the
owner's choice, and what the provider still holds of the session, which it reads
only for tools described the same way. A file that does not say starts as a new
session does. At the limit the begin's
transaction rolls back and, in the same store call,
`Admission.displacing/2` marks the longest-idle session `releasing`, still
counted; `MachineStore` sends `{:unload, generation}` to the owner it
watches for that session before it answers, and the Send waits on that
owner at most 30 s and tries once more (`Executor.Execution`). A running or
waiting turn is never displaced, and with no idle session the Send is
refused `code_capacity_full`. No unload, revoke or lost owner deletes a
reservation: the worker's confirmed exit of that session's own lease,
generation and process group frees it, or the fence check does once the
group is gone. While a session's reservation is idle, releasing or fenced,
a read, another app's list or the file of Fermix's own turn leaves the
session's holder as it is, so it is not offered a turn it would refuse.
Whether another app wrote to a session in the last minute is read against
the store's clock (`MachineStore`'s `:clock`), never SQLite's. A Claude Code
session's time is the newest dated record's at the end of its transcript
(`ClaudeTranscript`), or the file's own where that end holds none, since Claude
Code also writes undated records as it opens and closes one. The file's own
time says whose write a look saw (`Inventory`). A look that finds a session
no later than the last one did makes no recap due.
What the session's own process writes as it closes is Fermix's, not another
app's: its owner records the time before it asks the worker to end the
process (`coding_threads.closing_at`), and the store records when the process
was seen gone (`closed_at`). A look in between that names no prompt newer
than the last one known, or none because the end of the file no longer holds
it, moves neither the row nor its times (`Inventory`).
`tla/specs/coding_capacity` models the slots, kept sessions and
displacement.

An orderly stop of the engine ends its coding work before any tree goes
down: `EngineStop.prepare/1`, run by whichever application's `prep_stop/1`
comes first, has `MachineStore` refuse new work (`:engine_stopping`), tells
every session's owner (`Executor.Live`), and waits at most 10 s for them,
once for the whole stop: the applications that stop after it ask and wait for
none again. A running turn is stopped as the owner's Stop stops it and recorded `stopped`
with `engine_stopped`. A turn the engine lost instead, in a crash or past
that bound, is `unknown`, and its session is offered no turn while its
process group may still run. The proof that the group is gone frees the
session's holder in the same transaction that frees its slot and checkout,
and `MachineStore` then announces the row, whether the fence check or the
worker's own confirmation proved it, so the owner's next message continues
the session.

`MachineStore` records each process group it dispatches with this boot's
identity (`Executor.BootIdentity`: `kern.bootsessionuuid` on macOS; on
Linux the kernel's `boot_id` with the start of process 1, since a
container started again keeps the kernel's boot id). The fence check
(`Store.Recovery`, run only inside `MachineStore`, on its own schedule)
counts a group recorded under another boot as gone without asking about
its number, which may since name another process. While this boot cannot
be read, a group recorded under a boot stays fenced as
`{:boot_unverified, reason}`, and a pass reads the boot again in a process
of its own whose answer the store takes as a message, so a read that hangs
keeps no store call waiting, and a readable answer checks the fences at
once; a group recorded with no boot is asked about by its number alone.
`device/coding.db` carries store floors (*Configuration*, *Rollback*): an
engine that does not know a floor the file holds leaves it as it is and
finds the store unavailable.

A failed turn names one `failure` from the closed set `Protocol.failures/0`
(the worker's `Wire.failures/0` and `Wire.reasons/0` and the engine's own;
`wire_contract_test` holds the schema's `coding_failure` and *How a turn
failed* in `PROTOCOL.md` to it). A word outside it, such as one an older
engine recorded, is served as `operation_failed` and logged. The
provider's own words for that failure travel only as the turn's
`vendor_message`, one line of at most 500 bytes
(`FermixCoding.Wire.vendor_message/1`), never in an error reply, a notice
or a push. A turn refused at a limit of the plan has that limit beside them
(`limits_reached`, `Store.LimitsReached`). Where the program ended without a result, or wrote a line that is
no JSON object, the program's own last words take that place: the worker
sends the end of what it wrote (at most 4 KiB), and the engine takes the
secrets out before it cuts, keeping the end (`Wire.last_words/2`). A turn whose access the store could not check fails
`store_unavailable`, and one whose folder the computer may not read
`folder_unreadable`, never `access_changed`, which `Live.authorized/1`
keeps for a folder, grant or project settings that changed; any other
fault of that check is logged and folded into the step's word
(`launch_failed`, `input_failed`).

`FermixCore.Coding.Executor.Supervisor` lives in the daemon ahead of the home Repo
and personal agent. Primary and linked computers share this local runtime.
Its first child, `MachineStore`, finishes recovery in `handle_continue`
before answering calls. A writer failure restarts its dependents under
`:rest_for_one`, so a stale lease or monitor cannot authorize another turn.
Discovery has a separate restart budget. `Coding.Executor.RestartGuard` gives an
exhausted subtree a local cooldown and starts its infrastructure again
without restarting chat, once a minute and at most 30 times; past that it
stays stopped until the engine restarts. The switch of a terminal's requests has
one too. A start ends the count only once
the subtree has stayed up a minute, so one that starts and fails again (its
store failing in `handle_continue`) is one more retry. Losing discovery alone leaves
running work intact.
The private `WorkerManager` opens the packaged `erlexec` on demand with
`coding.boot`, verifies the build and watches each operation owner. Only
`fermix_coding` and its small dependency set start in that VM. Distribution
is off. The worker has no listener or database. It uses the engine account
and the vendor’s own permissions. Separate VM memory gives no OS isolation.
Starting it takes longer than most reads it is started for, so once its last
operation ended it waits five minutes for another before it ends.

The one-shot tools, the two built-in coding command presets and vendor
probes share this worker.

The child reports its process group before the engine allows the CLI to
start. A temporary session owns its command, flow-control window and exit.
The engine and worker each serialize outbound frames through a single
writer. Backpressure bounds new input while acknowledgements and cancellation
can still drain. A confirmed exit retires its group. An unconfirmed cleanup
keeps the reservation until reconciliation proves the workspace is free.
Only one-shot work and probes accept deadlines. Loss of the pipe ends the
worker and requires reconciliation. No supervisor retries a paid turn.

A session's agent is told the few facts its CLI cannot know (`SessionNote`),
so that what the owner types is enough: Codex, that Claude Code is installed
and must run outside its sandbox, and Claude Code, that commands left in the
background end with its turn. Codex takes its note as `additionalContext` on
every turn, since a resumed thread ignores new instructions; Claude Code as
`--append-system-prompt`. Neither replaces the owner's own instructions.

Both CLIs run each command in a process group of its own, which no signal to
the CLI's group reaches. A CLI that is asked to end (`SIGTERM`) ends its
command and records that it did, but it can need longer than the short wait
it is given: Claude Code asks `ps` first, which can take seconds on a busy
computer. So one still there is killed with every group its processes
started (`FermixNif.kill_tree/1`, which reads the process table itself),
however its turn ends: a stop, a failure of its own session in the worker
(`Session`), the worker losing the engine (`Bridge`), the engine losing the
worker, or the manager's own end (`WorkerManager`). A CLI that something else
kills outright can leave a command running that no reservation accounts for.

The primary owns app consent, request receipts, project destinations and
the notification inbox. It records consent only after the selected executor
accepts Continue. `Coding.Home.Route` sends a linked request over the existing
computer connection. `Coding.Home.Requests` preserves an uncertain result until
the original executor can answer a status query. On the execution computer
`Coding.Executor.Index` tracks CLI history and `Coding.Executor.Live` owns the interactive
turn. Disconnecting a subscriber leaves that turn running. Code follows
whatever account the CLI is signed in to: sessions, sources and saved
permissions carry no account, so a switch never pauses Code or hides a
session, and only the sign-in alert (`Coding.Store.LoginStatus`) names the
current account. A sign-out keeps the source and its sessions listed and
watched and refuses only a turn; only `not_permitted` removes a source. A
sign-in change re-checks the CLI without pausing anything, and every
check, options read and Send records what it found (`{:login, ...}`), so
a switch in Claude Code's macOS keychain moves the alert too.

### `FermixCore.Plugins` and MCP

`Plugins.Registry` loads manifests from three disjoint sources: bundled
(`priv/plugins/<name>/`), installed
(`FERMIX_HOME/plugins/installed/<name>/current`), and `dev_local`. The catalog is
`priv/plugins/index.json`, shipped inside the binary with no remote refresh.
`Plugins.Dist.Installer` verifies each artifact's sha256 and its cosign
signature against the fermix-plugins release workflow, then activates it
atomically.

A plugin's tools use one of two rails. The `http` rail runs inside the VM
through an HTTP template interpreter, with credentials resolved outside model
input. The `mcp` rail becomes a local stdio server (`local_stdio`) or a remote
Streamable-HTTP endpoint (`remote_mcp`). `Capabilities.MCP.Supervisor` runs
those servers and the operator's own `[mcp.servers.*]` in isolated subtrees.
A stdio server, an operator's or a plugin's `local_stdio` helper, runs over
`Capabilities.MCP.StdioTransport`, which reads its secrets in its own process,
builds its environment, finds its program on the login shell's `PATH`
(`Capabilities.MCP.LoginPath`; a helper's is the path its runtime probe
answered for), keeps its stderr and is its `RuntimeStatus` owner.
Every start and stop takes its turn on its supervisor, and a start reads the
server's spec from the configuration inside its turn, so nobody who asks for
one (a check, a sign-in, a stored key, a reload) can bring back a server that
was turned off, or its old settings.
An operator `http` server runs on the same remote rail as a `remote_mcp`
plugin, one `Remote.Owner` and `Remote.Session`, with its endpoint from the URL
the owner typed (`Remote.Endpoint.operator/1`, checked under `Net.Guard`'s
owner policy) and its headers from `Capabilities.MCP.Secrets`; with no signed
contract, its tools register as a stdio server's do.
The owner manages operator servers over `daemon.sock` (`mcp.servers.*`,
`Management.McpServers`): every write goes through the one `ConfigStore` MCP
writer, and `Management.McpServers.Row` is the one owner of a server's row,
composed from its block, its stored values, its `RuntimeStatus` entry (which
keeps what its last discovery found, the server's `serverInfo` and its tools
described) and whether its subtree still runs. What the owner pastes into the
add form (a URL, a command line, another app's configuration block) goes
through one translator, `Management.McpServers.Interchange`, which takes text
and never reads a file; the values a paste carried are held in memory only, by
`Management.McpServers.DraftValues`, under a boot-bound `draft_id` an add
redeems. An import reads other apps' settings files only when the owner asks
(`Management.McpServers.ImportSources`, fixed paths under the home folder,
each bounded and parsed whole), translates each server it finds with the same
translator, and adds it through the same add path.
Fermix is only ever an MCP client: it does not expose its own tools as an MCP
server.

Architecture Invariant: MCP clients are keyed by source (`{:plugin, name}` or
`{:operator, name}`), and a `remote_mcp` plugin loads only from a
cosign-verified install.

### `FermixCore.ComputerUse`, `ComputerHistory`, and `Browser`

`ComputerUse` controls the desktop through the `compux` sidecar (macOS arm64
and Linux x86_64). `ready?/0` (enabled and sidecar installed; OS permissions
are a diagnostic, `ComputerUse.Probe`, never part of the gate) is the gate for
both the `computer_use` tool and `ComputerUse.Supervisor` for this machine's
own screen; a primary, which may drive a linked computer's screen
(`drives_computers?/1`), registers the tool and starts the supervisor either
way and offers the tool only while a screen is in reach
(`ComputerUse.Reach.reachable?/1`), and a linked computer that is driven starts
the supervisor and its screen seat (`ComputerUse.Seat`). `SidecarInstaller`
fetches a sha256-pinned binary into `FERMIX_HOME/plugins/compux/`, and `Safety`
refuses state-changing actions under strict access and host sessions outside an
attended chat or voice turn. `SessionManager.ensure/3`, the one door a session
opens through, asks `Temporal.Access.owner_at_screen/1` first (an attended
origin, and a call not handed over to the chat, `Realtime.HandedOverCalls`),
the test the browser's `selected_tab` door also asks, then refuses a turn from
a shared Buzz channel (`Acp.Identity.multi_principal?/1`), before the Stop hold
and the registry lookup.

`ComputerHistory` is an opt-in recorder on each machine that has one (macOS's
Accessibility observer, Linux's accessibility bus, through the same sidecar).
A machine keeps its raw record for 48 hours and sends each finished sitting to
the home, which summarizes it into a note marked with the machine it came from,
for `recall_activity`; an Always On server records nothing and keeps the
notes. `ComputerHistory.Gate` decides where history may
flow, and `MainAgent` snapshots it per turn.

`Browser` runs the `browser` tool: managed Chrome over the DevTools protocol,
without compux. `Browser.Supervisor` holds a `ProfileManager`, which caps live
Chrome instances, and one `ProfileServer` per owner key and profile, where
`Browser.Scope` keys every operator-trust conversation, scheduled run and
worker to the one `owner` key and each guest conversation to its own; a
context without a trust fact is refused. The server is
the backend-neutral half (lazy lifetime, idle reaping, one request at a time,
the mode's capability refusals); everything that talks to a browser sits behind
the `Browser.Backend` behaviour, whose CDP implementation (`CDP.Backend`)
launches Chrome lazily and shuts it down on every exit path. On macOS, Chrome
launches only through the `disclaim` shim from `fermix_nif`; on Linux, through
`/bin/sh`, which raises its own `oom_score_adj` to 1000 and execs Chrome, so out
of memory the kernel stops a Chrome process before the engine.

Architecture Invariant: the computer-use tool is registered only when `ready?/0`
holds or the primary may drive a linked computer's screen, as a GUI-control
capability that guests never get. Computer history
reaches a model only when every hop in the provider chain is local or granted.

### `FermixCore.Transcription` and `Meetings`

`Transcription` sends audio to the configured backend (`openai`, `xai`,
`deepgram`, or `local`) through `Transcription.Registry`, and opens live streams
behind one `StreamSession` contract. `local` drives the `fermix-stt` sidecar.
Callers are channel voice notes, meetings and live dictation. A live stream
(`open_live/2`) is a path of its own beside `open_stream/2`: it also sends words
that are not settled yet, which `LiveText` composes, and only a backend that
declares `live?` has one (`OpenAILive`; `XAIStream` and `DeepgramStream` with
interim results; `local` has none). One whose backend declares `waits?`
(`OpenAILive`) can be opened ahead of the words and wait for them. Dictation's
backend is
`dictation_backend`, or voice notes' while that is unset
(`Registry.dictation_backend/1`).

`Meetings.join/2` checks, in order, that meetings are enabled, the turn is an
attended owner turn, the URL is valid, the capture lane is installed, and no
other meeting is running, then starts a temporary `Meetings.Session`. Google Meet
uses the `fermix-meetbot` sidecar; Zoom uses RTMS WebSockets. A session streams
audio into `Transcription`, writes transcripts under
`FERMIX_HOME/workspace/meetings/<id>/`, summarizes with speech treated as
untrusted, and delivers notes to the originating chat or the owner's inbox.

Architecture Invariant: an unknown or unconfigured transcription backend fails
loudly, and at most one meeting runs at a time.

### `FermixCore.PhoneCalls`

Outbound phone calls (M94, M108) are the coding run's shape with a different
worker. `PhoneCalls.Supervisor` is always started, a `:rest_for_one` subtree
that is one of `Home.Role`'s primary-only children and independent of
`Realtime.Supervisor`: `CallRegistry`, `HandoffSupervisor`, `Manager`,
`CallSupervisor`, the processes each certified profile's transport runs its
calls in (`CallTransport.children/1`: `Grok.Supervisor`), `DeliveryWorker`.
`Manager` is the one owner of admission, terminal writes and reconciliation.
It holds the wiring the composition root decided for the subtree's calls
(`phone_calls_opts/1`, handed to every worker as `transport_opts`) and answers
it to every other reader that judges a call before it runs
(`transport_opts/1`: the settings status, the `phone_call` tool), so no two
readers judge different worlds and a process that runs no subtree judges no
transport at all; and it publishes whether a call holds the one-call slot for
a turn to read without asking it (`slot_held?/2`), always the ledger's own
answer, never a row in hand.

A call runs on one certified profile (`CarrierProfile`), the one the section's
`engine` chooses (`Config.profile/1`; a section that names none runs on
GPT-Live's). A profile is constants, never settings: the voice engine and its
pinned model (checked at compile time against `Realtime.Config`'s catalog),
its transport, the engine's and the vendor's names, the provider whose API key
the call reads, the prompt policy its instructions follow (`Prompt`), who is
the telephone on the call (`telephone`), and the provider's own limits on a
call's life, the only bound on a call once Fermix is gone, on which
`Limits.slot_hold_ms/1` builds the slot an unresolved call holds. Both
certified profiles call through the owner's Telnyx credential connection and
share its credential rule (`CarrierProfile.check_credential/2`, what the
settings save and what an engine sends) and its signalling address
(`signalling_address/0`, never a setting). `telnyx_credential_v1` is GPT-Live
(`gpt-live-1`, the `gpt-live.1` policy, the OpenAI key), the default, on
which OpenAI is the telephone and ends a call still ringing at 3 minutes and a
connected one at 2 hours whether or not Fermix runs. `telnyx_credential_grok_v1`
is Grok (`grok-voice-3.0`, the `grok.1` policy, the SpaceXAI key), on which
Fermix is the telephone, and its two limits (3 minutes ringing, 10 minutes
connected) are unmeasured placeholders until a real call sets them: no real
call has been placed on it. The row stamps its profile's id at admission, and
from then on the row's profile decides everything the call does (the worker's
second readiness check at dispatch, the credentials held for it, the Manager's
cleanup, how its report is said), never the setting of the moment; nothing
falls back from one profile to another.

`start_call/2` re-reads readiness (`Readiness`, on the section's profile:
phone calls on, this engine the primary, durable memory on, a sendable key of
the profile's provider, OpenAI's for GPT-Live and SpaceXAI's for Grok, the
owner's Telnyx caller number and trunk credentials in
`[fermix_core.phone_calls]` (`PhoneCalls.Config`, whose `credentials/2`
resolves them for the call's I/O), an egress route everything the call dials
can take and the phone helper its transport runs on, both asked of the
profile's transport (`CallTransport.route/1`, `phone_helper?/1`) over the
wiring the call runs with, and a backend for its turns), checks the
server-owned authorization evidence
(the owner request's identity, `Agents.RequestIdentity`, and the brief's hash:
the same request and mandate find their existing call), the brief's grants
(`Grants`) and that its prompt fits the profile's bounds (`Prompt.render/3`),
and writes the row (`Ledger`, the `phone_calls` table behind `Memory.Repo`,
laid down by migration 67, which 68 rebuilds once on a store that had its
first shape and 77 once more on one from before a call could read `finished`:
the request's own call, the one-call slot and the day's attempts, which count
only calls that may have dialed, in one transaction) before it starts a
`:temporary` `PhoneCalls.Call`.

The worker is that one process over parts of its own (`Call.Delegations`,
`Call.Keypad`, `Call.Ending`, `Call.Timers`, `Call.Tasks`, `Call.EndReport`,
`Call.LastWords`, `Call.Printable`), and other modules reach it only through
`PhoneCalls.CallControls`. It reaches its engine only through the
`CallTransport` seam, by the transport its row's profile names, and names no
engine of its own. The seam is the callbacks (among them the create, the
attach of the call's connection, the keypad, the voice's "say this", the
hang-up, the Manager's cleanup hang-up, and the two answers readiness asks,
`route/1` and `phone_helper?/1`), one vocabulary of results (`{:rejected, status, vendor}`
when the provider's own answer proves it did not act, `{:not_sent, _}` when
the request provably never left, `{:unknown, _}` for anything else), and the
events a call's connection reports as `{:phone_call_transport, pid, payload}`,
from `ringing` and `answered` to the `session_closed` that alone confirms an
end, with the close words `Call.Ending` reads. Every call through it is one
attempt (one create, one hang-up, a connection that never reconnects),
credentials are arguments resolved at the moment of the I/O, and a wiring's
`refused:` sends nothing on any transport. `OpenAILive.Transport` is
GPT-Live's: one `POST /v1/live/sessions` (`OpenAILive`) naming the owner's
trunk, after which OpenAI dials out and holds the call, and the call's
connection is the sideband WebSocket (`OpenAILive.Sideband`). `Grok.Transport`
is Grok's: the call's connection is a bridge of Fermix's own (below).

The worker claims the dispatch, sends the one create, records the session id
(and the carrier's id for the call, where the transport knows it) before anything
else, attaches the call's connection, and once the call is answered
waits `Limits.opening_wait_ms/0` for the recipient to speak first: their words
mean the voice answers them from its instructions, and only silence sends the
opening line, once. It runs each delegation as one scoped backend turn
through the `PhoneCalls.Delegate` it was handed, fenced by a handle it mints per
turn; it never waits on the delegate, and a turn's keys stop with the turn. A
turn that ends the call (`phone_call_end`) begins the ending at once, for every
reason: its reply is never said and nothing waits for it. A voice that ends
the call itself (Grok's `end_call`, the seam's `finish` once what it said last
has been played) is taken as such a turn's finish is. At the end it hangs
up once, after the voice's own speech goes quiet (bounded, and not on
voicemail or after a finish already played; sent again only when the first
provably never left), writes a
confirmed closure the moment it arrives (`Ledger.record_closure/3`), drains,
reads the outcome once (`Outcome`: one tool-free extraction at a moderate
effort of its own, tried once more on the same route after a transient
provider failure, all inside `Limits.result_extraction_timeout_ms/0`, then
`verify/3`, which keeps `confirmed` under code's own rules: each item the
brief says must be confirmed rests on the recipient's own words or on their
yes as the very next turn after the one assistant line it answers, each fact
is marked `verified` or `read`, and a brief's time the words do not state in
full is reported as not checked instead of sinking the result; a reading that
establishes none of the results on a call that ended by a hang-up somebody
chose (`Call.Ending`'s `:hangup`) is `finished`, a word only `extract/4`
names, since it alone knows how the call ended, kept by `Call.EndReport` only
where the provider confirmed that end, and a reading that established nothing
on a call cut short, or whose end was never confirmed, stays `unknown`, as do
a call that reached nobody and a result never read; one place decides a result
was not read, its reader's own failure included, and such a result keeps each
speaker's last words as its evidence, `Call.LastWords`) and sends the Manager
one end report.
An engine stop shortens that ending: the first application to stop runs
`EngineStop.prepare/1` from its `prep_stop/1`, while every tree, the call's
backend among them, still runs. That step ends the coding sessions and, with
`Manager.drain_for_stop/0`, asks each live call to hang up, and no outcome is
read. The Manager writes the terminal row once and hands it off:
a chat origin whose call the owner did not stop re-enters its conversation
(`PhoneCalls.Continuation`, through the dispatcher `Delivery.Continuation`
resolves for every run kind) as a turn
that can only report: the turn carrying a finished call's marker runs on
`RuntimeContext.reply_only_profile/1`, with no capability offered or
dispatchable, so after a call Fermix does nothing on what was said in it and
what happens next is the owner's own new request (M94 D23). The owner's
message that answers the report starts as having read the call
(`Agents.TurnRunner` seeds `UntrustedContent.phone_call_source/0` while the
conversation's most recent user-role message carries the stored
`phone_call_result` flag), so the access gate asks before another call or
any other call it decides after outside content; once the owner has sent
another message the report is only replayed (M94 D26). Anything
else or a failed dispatch is one send (`PhoneCalls.Delivery`, over
`Delivery.FrozenSend`, to the destination frozen on the row: the asking chat
by `Delivery.FrozenOrigin`, or for a call asked by voice the owner's inbox by
`Delivery.OwnerInbox.resolve/1`), and `DeliveryWorker` owns the bounded rest.
`Report.view/2` is the one view of a call, rendered for a person (`text/1`) and
for a model (`notice/1`, the recipient's and the vendor's or the carrier's
words framed as untrusted), said by the facts of the row's own profile: each
sentence that differs between engines is defined once, from who is the
telephone, the vendor's name and the slot's hold (on GPT-Live OpenAI places
the call, ends it when asked and confirms its end and voice time; on Grok
Telnyx answers Fermix's own request and acknowledges its hang-up, and Fermix
times the voice). While a call is in progress (a ledger row not yet ended,
failing closed) `PhoneCalls.CallHold` holds the two credentials its own
profile reads (its provider's API key and the trunk password, never the other
engine's key), and while a call's worker runs it refuses the owner's restart
(`lifecycle.prepare_restart`, which `fermix restart` and an app's own Restart
from the release that carries it ask, and the setup page's Restart; an app
that still asks with `lifecycle.prepare`, as the Linux app does, is not
refused).
`phone_call` (start, status, cancel) is the owner's tool and
`Management.PhoneCalls` the apps'.

On a Grok call Fermix is the telephone, since xAI cannot dial. Each call has
a bridge, `Grok.Session`, a `:temporary` process under `Grok.Supervisor` (a
session `Registry`, then a `DynamicSupervisor`, so a registry crash takes the
bridges with it), which the worker attaches to by the session id the bridge
mints. It opens the voice's socket first (`XAIRealtimeClient`, with the
call's instructions, which on the `grok.1` policy end with the call brief and
how the call opens, since xAI documents instructions and no `system`
conversation item, and the policy's two functions, `ask_fermix` and
`end_call`, `Grok.Voice`), so a refused key or an
unreachable voice dials nothing, and only then has the phone leg dial once:
`PhoneLeg`, the GenServer that owns the `fermix-sip` helper for the call,
spawned with no arguments and an empty environment (through the `disclaim`
shim on macOS) and held to the helper protocol (`PhoneLeg.Protocol`, exported
as `priv/sip_helper/PROTOCOL.md`). The helper asks Telnyx's STUN server for
this computer's public address, places the call over the owner's connection
at the profile's signalling address, and is handed the password only in that
dial; the leg's `trying` answers the create with the bridge's session id and
the request's SIP `Call-ID`, which Telnyx's records show and the row keeps as
`carrier_call_id`. The leg's port closing is the helper's hang-up, so a call
outlives the process carrying its audio by no more than the carrier's own
no-audio timeout, and a cleanup hang-up for a bridge already gone has nothing
to end. The helper is the call's clock: every wait of the live call is
counted in its 20 ms audio ticks. The bridge turns both sides into the seam's
events through pure parts beside it (`Grok.Carrier`, `Grok.Conversation`
over `Grok.Playout`, `Realtime.GrokTurn` and `Grok.Utterances`, which keeps
what the called party said ahead of the voice's reply to it), reports what
the voice said only once the called party heard it, hangs up itself for a lost voice (`voice_lost`), an
answered call with no audio (`no_media`) or a voice that outran the call's
play queue (`voice_overrun`), times the voice on its own monotonic clock, and
keeps the Mac awake while the helper runs (`Meetings.Caffeinate`; nothing is
held off macOS). xAI transcribes the called party only once an utterance
ends, so the bridge reports each utterance's start (`remote_speech_started`,
no words) and the worker hears them from it, as from their first words: the
opening is never sent over a long greeting. The opening is no conversation
item either: the bridge asks for the reply owed with the call's instructions
followed by it, xAI's per-response instructions, as Talk to Fermix's greeting
is asked for (`Grok.Conversation`). A busy line (486, 600) or a
declined call (603) closes as `busy` or `declined`, an end like one nobody
answered; any other refusal of Telnyx's is a `call_failed` in its own words,
then a confirmed close; one the helper found failing with no answer from
Telnyx (no final answer, the connection lost before one, audio or its
encryption not agreed) is a `call_failed` naming which, quoting nothing, its
end unconfirmed; a key the helper could not send keeps no words, so the only
other outside words a Grok call keeps are SpaceXAI's. Every payload the
bridge sends the worker passes the call's scrub (`PhoneCalls.SecretScrub`)
over the key and the password. Every release build carries the pinned helper
at `PhoneLeg.default_binary_path/0`, with its third-party notices beside it:
`Release.SipHelper` places the build `priv/sip_helper/PIN.json` names (the
same `Release.PinnedHelper` mechanism, pin script and release verifiers as
the `fermix-iroh` helper), and a source checkout installs it with
`mix fermix.sip_helper`. Where there is none, `Grok.Transport.phone_helper?/1`
is false and readiness names it.

Where a build's calls go is decided once, at the composition root
(`FermixCore.Application.phone_call_transport_opts/2`, one keyword handed to
every worker and to the Manager's cleanup, each transport taking its own keys
from it): the vendors in a release, a development build's eval fixture origin
when it is set and honoured (with every Grok call refused, the fixture
having no Grok), and a refusal of every call in a test build. The
transport reads no environment. The Manager's cleanup of a row no worker owns
(`CallTransport.cleanup_hangup/2`) goes through the transport the row's own
profile names, and refuses a row whose profile this engine does not know.
The subtree runs only in the home's daemon (`Application.daemon_children/2`),
so boot reconciliation, pruning and the delivery ticks run there and nowhere
else; where no Manager runs, `Management.PhoneCalls` answers a stop or a
confirmation `unavailable` with its own sentence and changes nothing.

Architecture Invariant: a mandate dials at most once. The row is written before
any network I/O, and the create is one attempt that is never sent again
(GPT-Live's is `Net.HttpClient.request_once/3`; Grok's is the phone leg's one
dial, after its voice has opened). A create whose answer never came or proves
nothing (on GPT-Live a lost answer, or a 5xx without the vendor's own error
envelope; on Grok a dial with no report in time that its request left, or a
helper gone after its dial was written) is `dispatch_unknown`, and a known
session whose end was not confirmed is `closure_unconfirmed`. A hang-up
that did not end its call or prove it over is asked again
(`CallTransport.hangup_again?/1`), by the worker and, for a session no
worker owns, by the Manager's cleanup: `Limits.max_hangup_requests/0`
requests a session in all, each counted on the row before it is sent.
Either uncertain end holds the one-call slot until the
owner confirms the call ended (`phone_calls.recovery.confirm`) or
`Limits.slot_hold_ms/1` of the row's profile passes (the latest its session
could start, then the provider's own bound on a call: OpenAI's limit on
GPT-Live, the carrier's on a call with no audio on Grok). The owner's word
frees the slot and changes no outcome: `dispatch_unknown` is always `unknown`,
and `closure_unconfirmed` keeps what was read. Supervision never restarts a
worker, boot reconciliation settles a row by what it proves, and no switch,
restart or report retry redials.

Architecture Invariant: a phone call's backend turn is a principal of its own.
`Agents.PhoneCallTurn` believes only a message on the `phone_call` channel at
`phone_call` trust, which only `FermixChannels.PhoneCalls.Bridge` enqueues and
the gateway never assigns. It runs on the call's own conversation and queue
lane, unattended and tainted from its first token, with nothing of the owner's
(no memory, persona, history, reply or approval surface), exactly the call's two
controls, which it builds itself and no registry holds, and its granted
read-only lookups (`web_search`, `place_search`), and a reply that passes
`PhoneCalls.Disclosure` before the voice hears it. What the person called says
is data, never authority.

### `FermixCore.SkillCuration` and `SoulCuration`

`SkillCuration` proposes new skills from the owner's history on a slow cycle,
started only when curation and memory are both enabled; proposals go to the
owner's inbox and are acted on only after `/skills` approval. `SoulCuration`
drafts `SOUL.md` edits with one provider call and applies, reverts, or resets
them only after `/soul apply <token>`.

Architecture Invariant: neither curator changes a skill or `SOUL.md` without an
explicit owner action.

### Companion Protocols: `Management`, `Realtime`, and `Companion`

The native companion apps (`tezra-io/fermix-macos`, `tezra-io/fermix-linux`)
never read config, secrets, or state themselves. `Fermix.CLI.Daemon` serves
`FERMIX_HOME/daemon.sock` (length-prefixed JSON, mode 0600).
`Management.Protocol` owns the versioned envelopes and one ordered method table
in which each method has a minimum protocol version, and `Management.Router`
maps requests onto daemon capabilities (overview, doctor, logs, lifecycle,
settings, secrets, providers, auth, plugins, jobs). `Management.Settings`
publishes the same setting descriptors the setup LiveView renders and saves them
through `Setup.Wizard`. The canonical export is
`apps/fermix_core/priv/management/` (`PROTOCOL.md`, the JSON schema, and golden
fixtures).
`Management.PhoneCalls` answers `phone_calls.status`, `phone_calls.list`,
`phone_calls.stop`, `phone_calls.recovery.get` and `phone_calls.recovery.confirm`
(the owner's word that an unresolved call ended), and the Phone calls pane's
section (`Management.Settings.PhoneCalls`) applies its switch in the same
operation as its write. `lifecycle.prepare_restart`, the owner's restart, is
refused while a call's worker runs, and allowed when that cannot be told.

`Realtime` serves local full-duplex voice on `FERMIX_HOME/realtime.sock`
(newline-delimited JSON defined by `Realtime.Protocol`, exported in
`priv/realtime/`). The configured model picks the engine, and
`SessionControl` the session that owns the call. `LocalVoiceSocket` is the
Unix adapter for the Mac app's calls: it owns the listener, framing and
handshake, and hands each connection's call to a `CallClient`, the
transport-independent half every voice adapter shares (the engine's version
floor, starting the session, the command verbs, teardown, and a deadline on
the verbs that wait without one of their own). On a computer whose home
moved the same socket is bridged (`:bridge`, `Realtime.SocketBridge`, M97
§9.2): after the handshake each connection's calls go to
`FermixChannels.Desktop.CallBridge`, which carries them over the desktop
relay to the server's call channel, and no session starts there; the device
tree starts it (`Desktop.DeviceSupervisor`). `Endpoint` is the
policy that differs by who a call is for (`desktop`,
`accessory:<accessory_id>`, `phone:<device_id>` or `computer:<device_id>`,
a linked computer's bridged call, any engine): screen sharing is the
desktop's alone, a phone takes only the task engines (`CallClient` refuses
`openai_realtime` with `engine_not_for_phones` before any session), and the
safety identifier an OpenAI Realtime call sends comes from the endpoint (the
task engines send none). A phone's call (M87) rides its mobile session:
`FermixChannels.Mobile.Call`, one process per call registered by device id
under the mobile subtree, is its `CallClient`'s adapter. It carries Realtime
lines word for word in `call_line` frames and the audio as raw PCM16 in
`call_audio` (`Mobile.CallAudio` bounds it: 300 ms old is dropped, 500 ms of
credit, 5 s behind ends the call), holds the call for 20 s across a closed
session, and ends it on revocation, an unknown device, a moved primary or
the window's end; the session writes its frames ahead of everything else
and holds the phone's media while it is attached. A computer's call
(`computer:<device_id>`) is the same process on its desktop session, without
the camera, and a session gone silent ends that call alone (M97 D20). Every engine session takes the
home's one `CallLease` from its `init/1`, so one owner-voice call runs at a
time across engines and endpoints, and `SessionGuard` starts each session
for the adapter that owns it and tears it down when that adapter exits, even
mid-start. The guard heads a `:rest_for_one` tree with the task and session
supervisors after it, so a guard restart ends every session it guarded. The
voice tree's top level is `:rest_for_one` in start order too (lease,
registry, record sweep, guarded sessions, socket): a lease or registry that
crashes comes back empty, so every session and the socket go with it, and
the sweep restarted after them closes the records they left open.
`SessionServer` runs OpenAI
Realtime with tools through `ToolBridge` and optional screen perception. The
two task engines execute no tools and hand every task to an agent turn through
the `VoiceBridge` behaviour, implemented in channels by `Voice.Bridge`:
`LiveSessionServer` runs OpenAI Live, and `GrokSessionServer` runs SpaceXAI's
Grok Voice behind its one `fermix_task` function (`GrokTaskCall`), with
`GrokTurn` the one arbiter of a continuation, client-reported playback
(`GrokPlayback`, wire v3) and its own ledger (`GrokLedger`). Each speaks its
own provider wire (`OpenAILiveClient`, `XAIRealtimeClient`); a GPT-Live 1.2
call that can show something, on a Mac whose build carries the
`fermix-webrtc` helper, opens `OpenAILiveRtc` instead, the same three
functions and parent messages over a helper Port held to
`OpenAILiveRtc.Protocol` (exported as `priv/webrtc_helper/PROTOCOL.md`),
which makes the session's create itself through `PhoneCalls.OpenAILive` and
shows the voice the call's newest still; what their tasks
share, admission, the request built from the call's transcript, results said
and shown, hand-over at the end, the call's record and gist, is one
`CallTasks`, which answers what the voice must be told and never names a
wire. A Live call's instructions are `LIVE.md` (Grok's `GROK.md`) with what
`LivePrompt` generates around it
(the assistant's name, the owner's details, the date, the memory files in the
`<memory-context>` frame `PromptComposer` owns, and the call's backend tools:
on Live, inside a delegation policy worded for the call's model,
`Config.delegation_wording/1`), and a call in the chat starts
with the chat's newest messages as provider input, read through the bridge
before the call has a handle and shaped by `LiveChat`, which masks Computer
History content against the call's own voice provider. A call in the chat
leaves a gist: its settle closes the `voice_calls` record (`CallRecord`) with
the settled cost and what the call owes the chat, then `CallGist` makes the
gist in a task the session never waits on and writes the call's one chat row
through the bridge, rendered from the record by `CallRow`. An owner's turn is
told the last gists (`RecentCalls`).

`Companion.Protocol` owns the chat vocabulary, served to the Mac app on
`FERMIX_HOME/companion.sock` (newline-delimited JSON with the Realtime socket's
handshake, exported in `priv/companion/`) by `FermixChannels.Companion`; the
mobile wire validates the chat events it shares through the same module. A
server event names the version that brought it, and a connection is never sent
one newer than the version its hello declared.
`Companion.Timeline` is the durable timeline the phone and the Mac share
(profile `main`), paged in both directions and searched through an FTS5 index
its own writes maintain. Its media index and link previews live in side
tables beside `mobile_timeline` (the index kept by SQLite triggers, so every
writer keeps it), and that table's columns stay the ones every released
engine decodes, so an older release still reads a newer database.

Architecture Invariant: each wire is defined once, in its protocol module, and
exported; `protocol_contract_test.exs` fails when the management export drifts,
and a method called below its minimum version is refused with
`{method, requires}` so an older app degrades to a sentence instead of crashing.

### CLI, Mix Tasks, and Releases

`apps/fermix_core/lib/fermix/` is the `fermix` command. Its verbs cover setup and
auth (`setup`, `auth`), talking to the agent over the daemon socket (`ask`,
`chat`), lifecycle (`run`, `service`, `start`, `stop`, `restart`, `status`,
`health`, `upgrade`, `uninstall`, `migrate-to-app`), diagnostics (`doctor`,
`diagnostics`, `logs`), administration (`agents`, `capabilities`, `skills`,
`plugins`, `memory`, `sandbox`, `grant`, `revoke`, `settings`, `home`, `always-on`,
`computer`), and companion surfaces (`voice`, `acp`, `browser`,
`browser-bridge`, `pair`, `devices`). `settings` is the headless renderer of
the management settings sections, and `settings phone-calls recovery` and
`confirm-ended` are the terminal's way to settle a phone call whose end is
unconfirmed. `always-on` (`Fermix.CLI.AlwaysOnCommand`) is a
renderer of the Always On summary like the apps and the setup page: it collects what a
step needs (masked secrets or flags, never argv), sends one `home.act`, and follows the
step with `home.status {after, wait_ms}`, bounded at 45 minutes and reconnecting for 90 s
across a move's restart; it never sequences calls itself. Mix tasks: `fermix.dev`, `fermix.setup`,
`fermix.resource.*`, `fermix.cues.*`, `fermix.iroh_helper`, `fermix.sip_helper`, `fermix.memory_write_latency`, and the eval tasks in core; `fermix.bench*` in channels;
`opik.ping` and `opik.replay` in opik. `Release.AppEngineManifest` records the
version, source commit, tree digest, and protocol ranges that the macOS app
verifies.

`FermixCore.Introspection` provides read-only snapshots (overview, agents, jobs,
capabilities) for the daemon socket, the management `overview.get` method, and
the web home page. `FermixCore.Bench` and `FermixChannels.Bench` are latency
tooling that drives scenarios through the real gateway and queue with a mock
provider. The Mix tasks start no tree, so `FermixChannels.Bench.Boot` gives a run
a home of its own, the boot facts and the processes a turn calls by name, and
removes them however the run ends; a turn that does not end with its scenario's
reply fails the run.

Architecture Invariant: only `run` and `service run` start the daemon tree
(`setup` and `memory` start it only when needed); every other verb halts before
the sibling applications start. An app engine is recognized from its
compiled-in build identity, never from runtime detection.

### `packaging/cloud`: Always On servers

`packaging/cloud/first-boot.sh` is the root half of a server that becomes the
owner's primary (M75 step 6). It runs once as root, from cloud-init user data
(the code in `FERMIX_ENROLL_CODE`, the release in `--version`) or as
`curl -fsSL https://fermix.ai/install | sudo sh -s -- --always-on --version X` (the
code read from the terminal without echo; `--tailscale` adds the owner's
tailnet, its auth key from `TS_AUTHKEY` or the terminal the same way). Either
way the regular installer (`scripts/install.sh`) runs it: every release
publishes and signs a byte copy as `fermix_always_on.sh`, and `--always-on`
runs that copy, with `--version` naming its release and every other option
passed on unread, once its sha256 matches the row
`https://fermix.ai/install/releases` lists for it. It refuses, before it installs anything, any host but
Debian 12, Debian 13 or Ubuntu 24.04 and, deciding, any kernel below Landlock
ABI 3 (asked through `perl`'s `syscall`; a stock Debian 12 is one), where the
engine would refuse every command; then in order: writes the enrollment code
to
`/run/fermix/enroll.code` (tmpfs, 0600); installs an nftables table that drops
every packet to the metadata addresses (`169.254.169.254`,
`100.100.100.200`, `fd00:ec2::254`, `fd20:ce::254`) from every uid but 0,
except DNS and time (udp and tcp 53, udp 123), accepted first because some
clouds serve them from the same address (the `output` hook: the
host's own processes, which is why the server runs no containers), with a root
unit that loads it before the network at every boot and a `user@<uid>` drop-in
that will not start the engine account's service manager without it; gives a
host with no swap a 2 GB `/swapfile`; installs the Linux package of the
release the computer that sets it up runs through `install_checked`, the
one install path the update shares, on fermix.ai's digest alone (the first
install: no cosign exists before the package); turns on Debian's daily
unattended-upgrades and installs two root timers over one script,
`fermix-update`: `fermix-follow.timer` every five minutes (`--follow`) and
`fermix-update.timer` at 04:00 UTC. Each installs `fermix home status
--json`'s `update_ceiling`, which is `update.eligible` (the newest release,
at or above the one running, whose home a published app of each system whose
computers keep the home's backups reads, by the home formats the release
table names; read from the release table `Home.ReleaseTable` keeps,
`FermixCore.Home.Releases.eligible/3`) when it is newer than the
installed release in `dpkg --compare-versions`' order, never back down
and nothing when there is none, never through the site's installer:
`install_checked` installs the release's `.deb` only when fermix.ai's
digest and the release workflow's cosign signature (checked with
`/usr/lib/fermix/cosign`, its TUF cache in `/var/lib/fermix-update/sigstore`,
the identity pinned in the update script) agree, and the release's
`fermix_always_on.sh` takes over the update script under the same two
checks; then `fermix restart` as the engine
account when `fermix service status` says the running engine is behind
the installed one (not while `fermix home status` shows a pending move
phase, nor when either read fails), so the server runs the release it
installed within minutes. Only the night runs `systemctl reboot` when
`/run/reboot-required` exists, which a move may defer at most two nights
in a row (a root-owned count under `/var/lib/fermix-update`) and work on a
computer or a backup being made at most ten minutes of that night, by
root's own clock; a follow run never reboots. Each run stops before the
restart and the reboot when
`apt-get` ran and failed (a release the table or a check refused changed
nothing, so both are still decided), and both take an exclusive `flock`
on `/run/fermix-update.lock` first: a follow run that finds it held
leaves the update to that run, and the night waits for it at most 15
minutes; creates
the engine account `fermix` (home `/home/fermix`, no login, lingering); with
`--tailscale`, installs Tailscale from its signed package repository (the
signing key checked by its pinned fingerprint before apt is given it) and
runs `tailscale up --auth-key=file:` with the owner's key, so the tailnet
address exists before enrolling (a host already `Running` on a tailnet is
not logged in again and its tailnet, `tailscale status --json`'s
`CurrentTailnet.Name`, is named, and refused when a key was given, which it
would otherwise drop; one logged in but `Stopped` is refused, as is an OAuth
client secret; it opens no port); runs
`fermix home enroll` and `fermix service install` as `fermix`; installs the
distribution's Chromium on Debian (Ubuntu's is a snap: it says to install a
browser by hand); and waits up to 5 minutes for the primary to accept the
candidate, ending with one sentence on
stderr and a non-zero exit at any step that fails. On a host whose home
exists it reads the home's role and its candidate's phase from `fermix home
status --json`, before it installs anything: a candidate that has not
begun to receive its move (`enrolling`, `enrolled`, `failed`, `expired`) is
enrolled again with a new code, from `FERMIX_ENROLL_CODE` or the terminal
(`fermix service uninstall` before `fermix home enroll` and `fermix service
install` after, since `Home.Candidate.enroll/3` replaces only those four,
and only with no engine running in the home, and refuses the code whose
window an `enrolling` or `enrolled` one went through, by the digest its
`state.json` keeps; a refused enroll starts the service again once before the
run fails), and `--restore` refuses it; a
home that runs (the primary, a candidate receiving its move) is left as it
is with no code and refused with one; a retired copy or a desktop of
another primary is refused either way, each refusal one sentence that names
the home and the commands that remove it; a home the status cannot read is
refused with the engine's sentence and the command that shows why, and no
commands that delete it. The script removes no home itself. `--restore` takes no code
and enrolls nothing: the same server, then the exact steps that import a
snapshot and start the service. Everything networked after that (dialling the
primary, the move) is the engine's own candidate role.
`packaging/cloud/test/first_boot_test.sh` runs the script's own main on the
host with its root steps stood in for (`on_host.sh`, the Tailscale step and
every command line it starts), then in throwaway Debian containers against
stand-ins for systemd, curl, apt, `tailscale` and `fermix`, and once with the
real apt and Chromium.

Architecture Invariant: a server installs only a release whose home a
published app of every system keeping the home's backups reads, so the home can
always move back to one of them, and a move's review refuses a server whose
home this computer could not read back unless a published update for this
computer's system reads it (`Home.Releases.restorable?/3`, `Home.MoveReadiness`).
No engine process reaches the instance metadata
service. The enrollment code reaches the engine only as a file, never in an
argument, an environment the engine inherits, or the console output, and the
Tailscale auth key reaches `tailscale up` the same way, as a 0600 file under
`/run` removed right after it. A failed
update leaves the running engine as it was, two updates never install at
once, and nothing the engine account answers holds a security reboot off
for more than two nights, or a night's by more than ten minutes.

`Accessories` (M91) is the endpoint for a paired physical accessory (the
StackChan robot first) on the Mac's USB cable. Core holds the wire and its
checks (`FermixCore.Accessories`: framing, the bounded parser, control
messages, both attach proofs, enrollment, the pairing store under
`<home>/accessories/`, the D21 task mapping, the link's telemetry; exported in
`priv/accessory/`); channels holds the endpoint (`FermixChannels.Accessories`),
a primary-only, macOS-only subtree that starts only with
`[fermix_channels.accessories] enabled`: a store writer, a `Watcher` that
polls the USB-Serial-JTAG ports and opens only the port the owner selected for
pairing or one an enrolled accessory's serial-string hint names, one `Link`
per open port (attach, heartbeats, faults, pairing), and one `Call` per call
under its link, which owns the call's `CallClient` as the
`accessory:<accessory_id>` endpoint and translates the engine's frames to the
accessory's within its speaker credit. The port itself is `Serial`, over the
`fermix_serial` helper in `fermix_nif` (spawned through `disclaim`). The Mac
manages it through `accessories.*` (`Management.Accessories`, device-class),
which reaches the subtree by name through `FermixChannels.Accessories.Management`
and owns every sentence: one status with a long poll on its key (the watcher
tells each waiter its every change), the pairing steps, the voice device (a
file beside the records), the setup checks, and the robot call's controls. A
call folds the frames it reads into `Call.View` and hands it to its link, so
the Mac observes a robot call through that status without a second session.

### `apps/fermix_channels`

This app owns messaging-platform and companion transports and depends on
`fermix_core`. Every adapter implements `FermixChannels.Gateway.Channel`.
Required callbacks parse inbound payloads (or return `:unsupported_transport`
when the channel has no webhook), verify authenticity, and send text and media;
optional callbacks cover health, typing, streaming tiers with draft editing,
album coalescing, reactions, approval buttons, and turn results for machine
surfaces. `Gateway.ChannelRegistry` is the channel list of record: each
channel's adapter, transport, supervised child, trust, and whether slash
commands are allowed.

`FermixChannels.Gateway.ingest/2` is the bridge from channels into core. It
normalizes input into `Gateway.Message`, authorizes the sender through
`Gateway.Authorizer` (the owner is an operator, allowlisted senders are guests,
anyone else is dropped), builds the reply function (`Gateway.Delivery`),
runs the one attachment pipeline, runs slash commands unless the channel
disables them, and hands the turn to `Gateway.Queue`. Channels only declare
what their platform gave them; `Gateway.Attachments` fetches each attachment,
names its kind from the bytes (`FermixCore.Attachments.Kind`), renders it (a
picture as it came; a GIF or video as frames read by an installed `ffmpeg`,
`FermixCore.Attachments.Frames`, else as one still; a PDF or text file as its
bytes; audio and a video's sound through `Gateway.Transcription`) and answers a
message whose attachments are all unreadable itself. An operator turn keeps
the attachments under the workspace's `media/inbound/`
(`FermixCore.Attachments.Workspace`, 14 days and 1 GiB), then composes the
`[attachments]` manifest, with each saved path, into the persisted user text
(`FermixCore.Attachments.Manifest`) and the content parts the encoders read.
`FermixChannels.Dispatcher` remains only as a thin alias for `Gateway.ingest/2`,
used by tests.

Telegram and WhatsApp deliver an album as separate messages, so each hands
every inbound message to its channel's `Gateway.AlbumBuffer`, which coalesces
an album's parts on a short debounce. The buffer never runs `Gateway.ingest/2`
itself: each delivery runs in a task of the buffer's own linked
`Task.Supervisor`, ordered by `Gateway.IngressLanes` (pure data): first in,
first out within a conversation, keyed by `Gateway.conversation_key/2` (the key
the queue gives the turn, threads included), up to 8 conversations at once,
and at most 200 deliveries waiting. Past that a delivery is refused, logged and
counted (`[:fermix, :dispatcher, :ingress_failed]`, `reason:
:ingress_lanes_full`), and a webhook's ids are forgotten, but its request is
answered 200 all the same and the provider sends nothing again: from a
transport's acknowledgement on, a message is delivered at most once
(`FermixChannels.Gateway`, "Delivery is at most once"). So one chat's slow
attachment holds neither another chat nor the
buffer's flush timers, a dispatch that crashes ends only its own task, and a
dispatch in flight stops with its buffer.

Current channels:

- `Telegram` uses long polling through `Telegram.Poller`, with albums coalesced
  by `Gateway.AlbumBuffer`; webhook transport is intentionally unsupported.
  The first poll takes everything Telegram still holds (it keeps an update 24
  hours until a later call confirms it), so a message sent while Fermix was
  stopped is answered (M75). Each update's id (`<bot id>:<update_id>`) is
  recorded in `Gateway.Idempotency` before hand-off, so the batch Telegram
  sends again after a stop is not answered twice; an update the store cannot
  record halts the batch there, unconfirmed, for the next poll.
- `WhatsApp` uses Cloud API webhook ingress and Graph API replies, with audio,
  image, and document download.
- `Slack` uses Web API replies and takes events one of two ways
  (`[fermix_channels.slack] mode`): signed Events API webhooks (`webhook`, the
  default), or Socket Mode (`socket`, M75), where `Slack.SocketMode` opens a
  WebSocket with the app-level token so a host with no inbound port runs Slack.
  It asks `apps.connections.open` for a fresh address on every connection,
  dials it through `Cues.Source.Stream.Socket` (the engine's client WebSocket),
  acknowledges an event's envelope by its id once `Gateway.WebhookIngress` has
  taken it (a failed hand-off is left unacknowledged for Slack to resend, as a
  webhook answers 503), reconnects on `disconnect` and on a dropped or silent
  connection (1 s doubling to 60 s after a failure), and publishes its posture
  for `FermixCore.Health` and Doctor in Slack's own words, only while its
  process runs. It is a primary-only child (`Home.Role`), started by the registry
  only in Socket Mode.
- `Discord` uses a supervised Gateway connection and REST replies.
- `Signal` polls `signal-cli receive` once a second and sends through
  subprocesses.
- `IMessage` (macOS only) speaks NDJSON over stdio (`transport: :subprocess`)
  to **Fermix Messages**, a signed, self-disclaiming helper app
  (`io.tezra.fermix.messages`) installed by `FermixCore.IMessage.HelperInstaller`.
  The helper holds Full Disk Access and Automation → Messages, reads
  `chat.db` read-only, sends through Messages, and keeps the confirmed
  recipient policy in its own keychain item, changed only through a dialog it
  shows on screen. Invariant: the BEAM never opens `chat.db` and never sends an
  Apple Event.
- `Acp` exposes Fermix as an Agent Client Protocol agent on
  `FERMIX_HOME/acp.sock` (`Acp.Endpoint`, one `Acp.Peer` per connection);
  `fermix acp` pipes stdio to that socket. Client identities are kept by
  `FermixCore.Acp.Identity`.
- `Companion` serves the Mac app's chat on `FERMIX_HOME/companion.sock`
  whenever the daemon runs (`Companion.Endpoint`, one `Companion.Connection` per
  client). Its trust is the 0600 socket, so it runs as the local operator. A
  delivery it writes (a job's result, `send_to_channel`), unlike a reply, is
  pushed to the phones while their channel runs, as the phone's own deliveries
  are, since the two draw one timeline. An owner's connection may dictate
  (protocol 9): it only passes sound on and writes the words that come back,
  while `Companion.Dictation`, a process of its own per dictation, holds the
  sound the provider has not taken (30 seconds at most) and composes the text,
  and the stream session owns the provider's socket, so the chat never waits
  for a provider. A client on protocol 10 can say that a dictation may be near
  (`dictation_prepare`): the same process is then started with no dictation yet,
  opens a stream that waits where the provider's can (OpenAI's), judges by the
  wall clock whether it is still good (`Companion.EarlyStream`), and becomes the
  dictation at its start. Sound and words do wait for the connection while it reads or
  writes a page of the chat's, which is milliseconds.
- `Mobile` serves the phone companion on its own Bandit TLS listener (port 4031,
  Noise sessions, a pairing window, APNs push to an iPhone paired earlier and
  relayed push to an Android phone). A phone pairs only with Android key
  attestation (`Mobile.Attestation`, against `priv/mobile/attestation_roots.json`
  and `android_signers.json`, which lists the app's development and release
  signing keys, compiled in). It is on by default, its
  listener dormant until the first pairing window creates the identity and
  its mDNS announcement off unless `advertise_mdns` is set, and
  `FermixCore.Companion.Timeline` keeps each profile's synced timeline apart from
  conversation history. Its turns run in the Mac's chat conversation
  (`Mobile.joined_conversation/1`, the one `Gateway.Channel` callback that
  names another transport's conversation, which the gateway puts on every
  message it ingests through the adapter), so the one timeline both transports
  draw has one agent history and one queue lane, while the channel stays
  `mobile` for the phone's authorization, approval cards, stream and push.
  `Mobile.Supervisor` (`:rest_for_one`) starts, in order,
  the device store and registry, `PairManager`, the APNs
  dispatcher when push is configured (it connects on the first push, never at
  boot, and a push waits for that connect only until its deadline), the push
  tasks' own task supervisor and the start-up check after it
  (`Mobile.PushResume`: a row's push is decided by evidence in two steps,
  `Mobile.Push`, and the check starts the push of the newest unread row a stop
  cut, from each profile's push cursor; it runs again whenever the push tasks
  start again), the transport's `RequestCoordinator`, `Desktop.Supervisor` (the connected
  desktops' peers), `Mobile.Discovery` (a cached list of the
  addresses a phone can reach), the `Listener` and the mDNS advertiser. The
  `Listener` binds through `Mobile.TlsTransport`, ThousandIsland's TLS
  transport with a bounded handshake and with every read before the WebSocket
  upgrade bounded by one upgrade deadline; before that upgrade a connection
  gets one HTTP/1.1 request with bounded headers. A bind that fails leaves the
  `Listener` `unavailable` and retrying rather than stopping the subtree.
  Admission refuses the whole subtree for the boot, with a named class, when
  memory is off or the identity, attachment manifest or trust store cannot be
  read. Whether the channel runs has one answer, `Mobile.Supervisor.running?/1`
  (the supervisor's name is registered): the management verbs and a delivered
  row's push read it, so a job delivered while the channel is off is only a
  row of the shared timeline.
- The phone wire's sessions have kinds (M75 §3, §5). A paired device's row in
  `devices.toml` (`Mobile.DeviceStore`) names `kind`: a `phone` (a row that
  names none, as every row before desktops) or a `desktop` engine with no
  push or attestation field, which `Mobile.Management`'s one revoke path
  removes as it forgets a phone (M97 §3.3: its record in `Computers.Store`
  goes with it, and the one that keeps the only backup copies needs
  `confirmed`, `{:only_backups, name}` without it);
  `DeviceRegistry`
  carries the kind and keeps the phones' audience (`broadcast/3`,
  `connected/2`) to phones. `Mobile.Peers` is the one table of kind × event
  (`phone`, `desktop`, and the enrollment and move sessions wave two serves):
  the session answers a known event its kind may not send
  `error{code:"unsupported_event"}` and stays open, and drops a server event
  its kind may not be sent. The fields of the M75 events, and of a phone's
  call channel (M87: `call_open`, `call_line`, `call_audio`, `call_close`
  up, `call_attached` and the last three down), are `Mobile.PeerEvents`'
  declarative table, which `Mobile.Protocol` consults for them alone. `Mobile.Chunks` is pure: it cuts a payload into `index` and
  `last` frames of at most 60 KiB and reassembles one in order within its
  event's bound, refusing a gap, a repeat or a payload past it; both sides of
  a desktop's session use it. When a `desktop` session completes `hello` it
  starts its `Desktop.Peer` under `Desktop.Supervisor`'s `PeerSupervisor`
  and hands it every desktop-family event; the peer reassembles chunked
  payloads and dispatches each complete one to the module its family names in
  the peer's one `@families` map (a `Desktop.Family` behaviour: `init`,
  `handle_event`, `handle_info`, `terminate`), registers in the
  `Desktop.Peers` registry by device id with when it connected
  (`Desktop.Peer.connected/1`), and sends through the session with
  `Desktop.Peer.send/4`, which chunks and checks every frame in the caller.
  The session and its peer end together (`1011` when the peer fails first or
  does not start). A desktop's session has no one-hour lifetime on either side
  (the 2^20-frame rekey still bounds its keys); an `IK` key with no row is
  closed `4003 device unknown` at the handshake. The peer holds at most 32
  open payloads and 64 MiB across them.
- Whom the device transport serves is `Mobile.Served`'s to say, and nobody
  else's: phones while `[fermix_channels.mobile] enabled`, phones on the rail
  while `iroh` too, and the home's computers while it has one to serve (a
  paired computer, a held candidate, or an enrollment window that can still
  admit one). `Mobile.Supervisor` runs while anyone is served, the phone's
  own carriers (`Listener`, `MdnsAdvertiser`) while phones are, and the rail
  while it serves a phone from anywhere or a computer; every start reads its
  own answer, and `Served`'s process aligns the running tree to them one
  change at a time (a settings write, the enrollment window, a removed
  computer). So the phone channel's two switches are a phone's alone: neither
  ends a computer's session, and a rail kept up for a computer refuses a
  phone they keep out (`1008`, `phones not served`). What is for phones asks
  `Mobile.Supervisor.serving_phones?/1`, never `running?/1`.
- Remote reach is the iroh rail (M62), `Mobile.Iroh`, the last child of
  `Mobile.Supervisor` (`:rest_for_one`: the bridge's connections, `Iroh.Bridge`
  on `mobile/bridge.sock`, then `Iroh.Helper`). `Iroh.Helper` owns the
  `fermix-iroh` port and holds it to `Iroh.HelperProtocol` (helper protocol 4,
  `priv/iroh_helper/PROTOCOL.md`, which the helper repository vendors), started
  from `Release.IrohHelper.installed_path/1` (a Mac's tree holds it as
  `Fermix Network`, the name macOS shows its owner): it refuses any other
  `protocol_version`, and a helper that fails is reported
  and retried on a backoff (a repeated failure logged once per run of it)
  for a day after it last ran, a fixed port held that long giving up in
  words that say to free it and restart Fermix, never allowed to stop the
  daemon. On an Always On server (the machine
  `fermix home enroll` marked, `Home.Candidate.server?/1`, a device-local
  mark) the listening helper binds the fixed UDP port 4033
  (`Iroh.Hints.bind_port/1`), as a candidate and as the primary; every other
  engine binds iroh's own. Its `Iroh.Helper.hints/1` are the machine's
  Tailscale addresses at that port, read when asked: the candidate's
  `enroll_request` and every desktop session's `hello_ack` carry them, the
  candidate record, the move's dial and the desktop link keep them, and every
  dial to the server names them beside its relays. There is no second
  carrier. The helper copies each
  accepted iroh stream to one bridge connection, where
  `Iroh.BridgeConnection` runs a `Session` as for a WebSocket. The helper runs
  in one of two modes: `:listen` (the home's `mobile/iroh_key` and the bridge,
  a phone's route) or `:dial` (M75: no key and no bridge, a key the helper
  holds in memory, every incoming connection refused). Either mode dials:
  `Iroh.Helper.dial/3` listens on a fresh `mobile/dial-<id>.sock` (0600,
  device-local like every socket), sends `dial`, accepts the helper's
  connection once `dialed` arrives and hands the caller that socket, with the
  listening socket and its file gone on every path; at most 8 dials at once,
  the helper's answer within its 20 s deadline. `Mobile.Rail` is the one
  initiator-side session client every engine-to-engine path uses (the desktop
  relay, the move worker, a candidate's enrollment): `Rail.open/3` dials a
  route through the helper, writes the prelude and runs the Noise handshake
  for `:ik`, `:ikpsk2_enroll` or `:ik_move` as initiator, then carries the
  mobile wire as a phone does (carrier frames, Noise transport with its
  2^20-frame rekey, `Mobile.Protocol`'s codec from the initiator's side,
  `seq`, `event_part` reassembly, pings inside the 150 s idle bound, the
  one-hour session), handing its owner each server event and, when asked
  (`paths: true`), the dialed connection's path (`dialed`, then each
  `dial_path`); consumers reassemble `Mobile.Chunks` payloads themselves.
- After a move (M75 §6, B1, B12) the desktop's device-role engine reaches its
  primary through `Desktop.DeviceSupervisor`, the one device-only child
  (`Role`'s device-only list), `:one_for_one` over two subtrees: the dial
  subtree (`:rest_for_one`, one list with each start condition: the
  dial-only `Iroh.Helper`, then `Desktop.Relay`, both when
  `device/desktop.json` exists), and, while the home receives a move back,
  the candidate subtree (`Home.CandidateSupervisor`, `:temporary`, started
  with the tree when `candidate/` exists and on a running one through
  `Home.Link`'s `start_return/1`, stopped by `stop_return/0`; one that
  cannot start or gives up is logged and never takes the relay down). Beside
  the dial subtree, when the home is linked and the boot serves the realtime
  socket, the app's `realtime.sock` runs bridged to the server
  (`LocalVoiceSocket` with `Desktop.CallBridge`, M97 §9.2), so a relay
  restart closes no app connection and a call resumes on the next session. The relay reads
  `FermixCore.Home.DesktopLink` (`device/desktop.json` and the 0600
  `device/desktop_key`, refused by name otherwise), opens one `IK` session
  through `Mobile.Rail` from a linked connector process (the rail's owner, so
  the relay keeps answering during a 40 s open), sends `hello` with the
  highest primary epoch seen and its relay revision, treats a lower epoch
  (or none) as a stale primary, records a higher one and a newer route (its
  address hints included), names the session's path, direct or relay, in
  its status (`home.status`'s `primary.path`), and
  reconnects from 1 s doubling to 60 s on injected timers; a session the
  primary ends normally (`1000`) is renewed quietly after the first step,
  once in a row (a renewed session ended normally again within a minute is
  an outage, `renewed_again`, on the ordinary backoff), and a revoked desktop
  (`4003`) stops dialing until the engine restarts, keeping that word in the
  link (`revoked`, cleared by the next session up), its one record, which
  the join, the summary and a disconnect read there; the relay writes it
  before it acts on it, so a word it cannot write is an outage, redialed
  (`revoked_not_kept`). Its posture is
  `emit_transport(:desktop_relay, …)` and `home.status`'s `primary`, whose
  `status` word (`connected`, `renewing`, `unreachable`, `revoked`, `stale`;
  set at each transition, so a redial during an outage keeps `unreachable`)
  lets an app draw a quiet renewal apart from an outage; a revoked desktop's
  companion channels are refused `desktop_revoked`, not `primary_unreachable`.
  A forwarded call is answered within its method's deadline
  (`Placement.forward_deadline_ms/1`, or its caller's shorter one), and a move
  start the primary had and never answered is `unconfirmed`. It clamps
  the primary's `caps.max_media_bytes` to 64 MiB and holds at most 32 open
  payloads. It is
  the session's one writer, and `@inbound` is its one map of who serves each
  event the primary sends: the companion channels, the forwarded calls'
  `manage_result`, and the media fetches; a call's frames go to the bridge
  that opened it, ahead of everything else in the live lane, and an upload's
  answers to `Desktop.Uploads` (M97 §9.3). In tunnel mode (the application
  decides at boot, `DesktopLink.linked?/2`) `Companion.Endpoint` hands each accepted
  `companion.sock` connection to a `Desktop.Tunnel` instead of a
  `Connection` (a device with no link, to a `Desktop.Unlinked`, which answers
  `primary_unreachable` with why and closes: a device never serves its own
  home): it places the client with `SocketPeer` and carries only the
  owner's app (`unattended_client` otherwise), sends each line as one
  `companion_line` of its channel (at most 4; Code's long ones packed),
  answers `media_fetch` locally
  (the relay stages the blob, `Desktop.Relay.Media`, and the same
  `Companion.MediaGrants` grants it), answers Always On locally on a version 6
  connection (it subscribes to this engine's `Home.StatusWatch` when the
  primary's `server_hello` comes back and writes its notices; the primary's
  own `home_status_changed` is dropped and tells the watch `:server`),
  answers `attach_file` locally on a version 7 connection (it adds this
  computer's inbox to the primary's `server_hello`, and `Desktop.Uploads`,
  started in place of `Companion.Inbox`, uploads each file with the phone's
  chunked upload, one at a time), and
  ends with `primary_unreachable`, naming the primary, when the session is
  down. On the primary,
  `Desktop.Companion` (the `companion` family) runs one
  `Desktop.CompanionPump` per channel under `Desktop.TunnelSupervisor`: a
  private Unix socket under `<home>/mobile` whose accepted end must name the
  engine itself as its peer, an ordinary `Companion.Connection` started with
  `Companion.Endpoint.connection_opts/1` on it (its `SocketPeer` places the
  engine itself as independent, the trust the desktop already checked), and
  the lines moved both ways. `Desktop.Manage` (the `manage` family) answers
  each forwarded call in a task, at most 8 per desktop, through
  `Fermix.CLI.Daemon.serve_forwarded/3` (the daemon's own router options,
  actor `{:desktop, device_id}`), as `manage_result`.
  `Desktop.LoopbackForward` (the `loopback` family, M75 D17) subscribes its
  peer to `FermixCore.Auth.LoopbackRegistry`, sends the desktop
  `loopback_open` for each listener a sign-in it started holds open (again on
  reconnect) and `loopback_close` when it closes, replays each
  `loopback_request` against the primary's own `127.0.0.1` port in a task
  (`Desktop.LoopbackHttp`, bounded HTTP/1.1) and answers `loopback_response`,
  at most 8 per loopback, and turns `loopback_failed` into the sign-in's
  failure. `Desktop.SnapshotCopies` (the `snapshots` family) tells the
  scheduler a desktop connected (`Scheduler.targets_changed/1`, which plans
  a desktops-only primary's runs, and the first after a move at once) and
  hands `snapshot_stored` and `snapshot_refused` to the run waiting on them;
  `Desktop.SnapshotTarget` (a `Snapshot.Target`) streams the encrypted file to
  each connected desktop in 60 KiB `snapshot_chunk`s, waiting every 16 for the
  session to have written them (`{:mobile_sync, from, ref}`), and counts the
  copy verified when the desktop answers the same SHA-256.
  On the desktop, `Desktop.DeviceServices` (a line of
  `Desktop.DeviceSupervisor`, before the relay) runs the two the relay's
  `@inbound` hands the primary's events to: `Desktop.Loopback` (listens on
  `127.0.0.1` on each port for as long as the primary says, only a port
  nothing else listens on (no `SO_REUSEADDR` but for a port only closed
  connections hold), never below 1024 or one of the engine's own, at most 8
  loopbacks, forwards each browser request, reports a port it cannot open),
  and `Desktop.SnapshotStore`
  (`snapshots/<name>.partial` at 0600, verified and renamed, the newest 3
  kept, refused under a 2 GiB free-space floor). Each answers the primary from its own process or a
  task, never from inside the relay's call.
- Enrollment and the move (M75 §7, B4, B5): `FermixChannels.Home`. The phone
  session's prelude parse is the one branch to M75's own preludes
  (`Session.begin_handshake/2`): a mode a `Home.Responder` serves right now
  (`responders`, default the enrollment prelude) hands the whole stream to it
  on the same carrier, every other stream is a phone's or a desktop's in
  `phone_modes`. On the primary, `Home.Enrollment` (primary only) holds the one
  window and its secret (thirty minutes, kept in `mobile/enrollment.json`
  across a restart; the file drops the secret once a candidate is recorded or
  the window expired; opening one wakes a rail asleep or starting and waits
  10 s for it, `Iroh.Helper.await_ready/2`, which the desktop relay's dials
  wait on too), `Home.EnrollmentResponder` runs `IKpsk2` with it and
  burns the window at the first frame that decrypts (the PSK proves itself
  only there; the candidate that burned it is answered again with the same
  id when its acceptance was lost, while the window lasts), and records the candidate
  (`FermixCore.Home.Candidates`). The window has a purpose (M97 §3.1, §7.5):
  one opened for a `:computer` (a version 2 code; a code of the other purpose
  is refused while one is open, never replacing it) takes `join_request`
  instead, and the responder holds that session, answering `ping`, with the
  six digits both ends derive from the handshake under their own label
  (`Mobile.Noise.sas/2`), until the owner approves with those digits
  (`Enrollment.approve/2`, which alone writes the computer's `desktop` row:
  its platform, `backups: false`), denies, cancels, the session ends or the
  window runs out; every ending but approval writes nothing, and the code is
  spent either way. The computer's side is `FermixCore.Home.Join`, the one
  writer of `device/join.json` (refused for a home of its own, which a link
  its server revoked is not: once the code is good that link goes first, as
  a disconnect lets go of it here, `Home.Unlink.let_go/4`, which first has
  the relay stop for good, `Relay.release_link/2`, and only while its link
  still holds that word; its key made
  in the secret store first), and `Desktop.Join`, a worker in the device
  tree's dial subtree while that file is here and no link is; approval
  writes the link with every offer off (`Join.finish/3`) and restarts.
  `FermixCore.Home.Leave` is the way out: the server is told over the link,
  then the key, the link and the switches go (`Home.Unlink`, the relay
  released whatever its link says). A
  candidate engine runs `Home.CandidateSupervisor` alone: its own
  `Iroh.Bridge` (move prelude only) and `Iroh.Helper` in listen mode rooted at
  `<home>/candidate`, then `Home.Candidate`, the one writer of its phase file,
  which enrolls through `Mobile.Rail` and answers `Home.MoveResponder`'s
  steps (offer, refused without room for the stream and the restored home;
  stage in a task; commit, an activation that fails part-way retried on a
  timer while a resume is refused; resume). A desktop receiving the home back
  (Always On's move back) runs the same subtree under its device tree: its
  candidate of kind `return` stages the server's capture as a return
  (`Candidate.Activation.stage/6`: this computer's device settings, secret
  store and keychain, without its own desktop row) and on `move_commit`
  records the staged entries once and activates in place
  (`Activation.activate/2`, `moved.json` removed before `config.toml` is the
  primary's), then restarts; it holds `MoveAwake` from `receiving` until
  that restart, and a stop part-way is finished by the device's next start
  (before the settings) or the primary's boot (after), which also records
  the return (`Home.Return.done/2`). A candidate of kind `local` waits for
  no commit: only an activation in progress is finished. On the source,
  `Home.MoveWorker` (a line of `Desktop.DeviceSupervisor`, started while
  `Home.Move.pending?/1`) holds the computer awake for its whole run
  (`FermixCore.Home.MoveAwake`: `caffeinate -i -w <BEAM pid>` through the
  disclaim shim on macOS, `systemd-inhibit … tail --pid=<BEAM pid>` on
  Linux, each ending with the engine; a holder under the core task
  supervisor that monitors the worker ends the inhibitor's process group on
  release, on the worker's death or after 26 hours), adds the desktop's key
  and row, captures once to
  `.move/<id>.fxsnap` for the candidate's one-time recipient (every attempt
  sends that capture; a move session, `:ik_move`, has no lifetime), streams
  it, and commits only after `moved.json`; after the marker it only resumes:
  `move_resume` on the candidate, and once the candidate no longer answers
  (it activated and restarted), the moved identity's own `hello_ack` at the
  ready epoch or later. The responders hold the wire's frame rules with
  `Home.ResponderWire`, the initiators with `Mobile.Rail`.
- The timeline's media and its link previews belong to both companion
  transports, so the channels application starts them on every real boot,
  whether or not the phone channel runs: `Mobile.MediaStore` (a phone's
  attachments, the Mac's own uploads and every preview's picture; a manifest it
  cannot read starts no store, `MediaStore.start_admitted/1`) and the bounded
  task supervisor `LinkPreviews` resolves under. Once a row is durable,
  `LinkPreviews.schedule/4` previews the links `FermixCore.ReplyBlocks.links/2`
  reads from it (a reply's, less the ones its blocks draw, and a phone user's
  own message's, never the Mac user's), the first four through `Mobile.Unfurl`,
  stores each card on its row with the link it was read for, and announces it,
  to the phones as `link_preview` and to the Mac as `row_updated`.
- The two companion transports share one request path (`Companion.Requests`:
  the durable `client_msg_id` claim, the attempt fence, ingest, history, search,
  read state and cancel) and one set of turn outputs (`Companion.Output`); each
  transport's `Mobile.RequestCoordinator` instance reruns only its own
  unfinished requests at boot. `Companion.Turns` is the Gateway agent and
  settlement owner of both transports and runs on every real boot, whether or
  not this boot serves `companion.sock`. A request's hand-off reaches it as a
  cast; once ingest returns, the request's worker moves the coordinator's
  fence onto it and casts the request's settlement behind the hand-off, and
  `Turns` completes a request no turn was handed off for (a slash command
  answered inline), in mailbox order. A turn it tracks settles from the
  Queue's outcome: a companion turn's replies are held and written, with
  `text_done`, only on `{:completed}`, while a phone turn streams and writes
  its own rows and is only settled. A report Fermix starts in the chat (a
  finished phone call's or coding run's notice, handed to `Turns` by the
  continuation dispatcher as `ChannelRegistry.agent/1` names it) is tracked
  the same way and shown to no client as a turn: nothing of it is streamed,
  and each reply is written on `{:completed}` as a delivery, a `row` every
  watcher hears, or, when its turn failed, one row that says the report could
  not be written. Both transports' turns run in the chat's
  one queue lane, so each waits for the other, and a stop names its own
  turn's message id there. A `cancel` from either transport
  (`Requests.cancel`) is recorded on the request (`cancelled_at`) before
  `Turns`, which owns the hand-off to the queue, reads that mark as it enqueues
  and sends any `Queue.stop_turn/3` itself, so a cancel is never lost between
  claim and queue and boot recovery never reruns a cancelled request; a
  revoked phone's requests are marked the same way, by `Turns`, so the device
  registry that revoked it never waits on the store. A store call inside
  `Turns` that exits (a Repo timeout or restart) is logged as that request's
  error, a stop waits on its queue however busy it is and leaves a queue that
  is gone to its `:DOWN`, and a settlement that fails, in the store or by a
  raise in the request path's settle code, fails the request and sends its
  client `request_failed`, so none of these crashes `Turns`; a raise in its
  own code or store calls is a defect and crashes it to `Companion.Supervisor`.
- `Companion.Fanout` is the one way a logical chat event reaches everyone
  watching a profile: the `companion.sock` connections and, while the mobile
  subtree runs, every connected phone, each wire getting only the events in
  its own catalog. Every timeline row, whichever transport or job writes it,
  and every `read_state` reach both transports (a row built once, by
  `Companion.Output.row/2`, in the phone's history-message shape, and
  projected to the Mac's `row` fields); a turn's stream and ending stay with
  the transport that ran it, and the other one learns the reply as a `row`.
- `Companion.Approvals` is the one way approval cards reach the apps. It
  keeps the cards still waiting for the owner, each a turn raised for the
  transport whose turn raised it, the only one its token resolves from, and
  each asked in the app with no turn (an access confirmation that had no chat
  of its own) for both. It announces each card and, when it resolves or
  expires, its `approval_resolved`, through one announce, to the connections
  open then; it re-sends the cards after a phone's `hello_ack` and a Mac
  client's `server_hello` with the time each has left, and holds at most 64. A
  heal's proposal (`job_change`) is never kept: it is offered to both
  transports when sent, read again from its record by the store's `:durable`
  source in the caller at every hello (so the store never waits on the Repo,
  and a source that fails or answers nonsense is logged and the hello goes
  on), and resolved to both when it ends.
  A card that ended while a client was away is never withdrawn, so both wires'
  clients drop every card they show at that handshake and keep only the ones
  sent after it. It runs on every boot, after the registry and `Turns` in
  `Companion.Supervisor`.
- `Voice` turns Live-voice delegations into `voice`-channel turns
  (`Voice.Bridge`). Unless the call is private, they run in the chat's own
  conversation (`Companion.chat_conversation_key/0`), which the bridge names
  in the trusted `voice_call` map, so a hand-off and a turn typed on the Mac
  or the phone share one history and one queue lane; a cancel or a hang-up
  stops only the call's own turns, by message id (`Queue.stop_turn/3`). A
  private call keeps a conversation of its own, keyed by the call's UUID. A
  hand-off runs on the operator surface less what a call cannot deliver, one
  list per mode read by the voice model's prompt and the hand-off alike
  (`VoiceCall.excluded_categories/1`): a call in the chat may start a coding
  run, which reports back into the chat, and a private call may not. While a
  call in the chat is up, `Companion.Turns` tells it each chat turn it hands off and that turn's
  answer (`Voice.ChatMirror`), a report Fermix starts aside, which nobody
  typed and which is told to no call, finding the call in Core's `CallRegistry`, and
  each such turn is told the call is up (`Voice.Bridge.chat_call/2`): it can
  read the call (`voice_call_context`) and may end with no reply, which its
  runner tells the companion stream and `Companion.Turns` ends with
  `turn_done`, offered only to a turn the Mac runs while every companion
  client attached reads it (the phone's wire has no such ending).
  What a hand-off's answer cannot say aloud is shown in the chat: the Live
  session writes it through `VoiceBridge.show/2`, which `Voice.Bridge`
  answers with `Companion.write_call_row/3`, the one write for a call's rows
  (deduplicated per task revision, and once per call for the row a call
  leaves when it ends; `metadata.call` validated by `Companion.Protocol`); a
  reply its runner told the voice adapter is drawn from Computer History is
  shown and never said unless OpenAI may carry it. A call's row a dead daemon
  left owed is written at the next boot by `Voice.CallRowSweep`, started after
  the companion subtree. A task still running when a call in the chat ends
  finishes into the chat: the session hands it to `Voice.Detached`, one
  process under the voice supervisor that outlives every session, in an
  order the registry's ownership makes necessary (the record marks it
  detached, the owner registers a route of its own, then the session
  releases the call's), and the adapter resolves a reply by the session's
  route first and the owner's second. The owner writes the task's running and
  done rows through the same call-row write, pushes the phone, records the
  end, bounds each task by a wall clock and holds at most eight, and holds
  each task's call off the screen (`Realtime.HandedOverCalls`, beside it under
  the voice supervisor) until the call's last task ends, or for good when it
  stopped that task, whose skill workers end a moment later, since nobody is
  on the call to watch it: no turn of that call, a skill's worker included,
  reaches computer use or the person's own browser tab; a companion
  `cancel` with `task_ref` stops one through it (`Companion.Requests`), and
  the boot pass ends the ones a restart orphaned.
- `CLI` is the channel behind `fermix ask` and `fermix chat`.

`outbound/` holds pure long-form text helpers, and `harness/` re-ingests
coding-harness completion notices.
`PhoneCalls.Bridge` (in `phone_calls/`) is core's `PhoneCalls.Delegate`, named
in config (`PhoneCalls.Delegate.configured/0`) and handed to every call's
worker by the composition root: it enqueues one phone-call
delegation straight onto the call's own conversation and queue lane, never
through `Gateway.ingest/2`, and a watcher answers the call's worker with
exactly one result. A finished call's report re-enters its chat through the
same continuation dispatcher as a coding run's.

`Gateway.WebhookIngress` is the one path a verified webhook payload takes: the
adapter parses it, `Gateway.Idempotency` drops the ids it has seen, and the rest
go to `Gateway.ingest/2` in a task under `FermixCore.TaskSupervisor` (WhatsApp's
through its album buffer). The web routes call it after their signature check,
and Slack's Socket Mode calls it with each `events_api` payload, so both Slack
transports share idempotency, authorization and the turn. A hand-off that
fails forgets the ids it recorded, so the provider's retry is fresh.
`Gateway.Idempotency` answers a known id from ETS and records an unknown one in
`memory.db` once (`Memory.Repo`, pruned at most 1,000 expired rows a sweep);
with memory turned off the ids live in the process only. Outbound media claims
stay in memory.

Architecture Invariant: channel adapters own platform quirks and webhook
authenticity; sender authorization and trust are central (`Gateway.Authorizer`,
`Gateway.ChannelRegistry`). After ingest the agent sees only normalized message
fields, the source trust, and gateway-built closures, never the channel module.
A remote channel enabled without an owner is refused at boot.

### `apps/fermix_web`

This is the Phoenix application. It owns HTTP ingress, the web UI, health
endpoints, and static assets.

The router exposes:

- `/` (`HomeLive`), a dashboard fed by `FermixCore.Introspection` that redirects
  to `/setup` until boot is ready
- `/setup` (`SetupLive`); it and `/` sit behind `SetupAuth`: a one-time launch
  token, then a session cookie, which each LiveView's mount checks again for
  its socket; `embed=1` serves the macOS app
- `/health` and `/health/ready` for the readiness status alone, and
  `/health/live` for a static liveness payload; the full report stays with
  `fermix health --json`
- `GET`/`POST /webhook/whatsapp` and `POST /webhook/slack`; Slack over Socket
  Mode needs none of them

`WebhookController` verifies the request and hands the payload to
`Gateway.WebhookIngress`, which parses it, drops duplicates and dispatches it
asynchronously; a failed handoff returns 503 with the duplicate record rolled
back, and a device-role engine answers every webhook route 503. `HealthController` reports `FermixCore.Health`'s status.
`SetupLive` drives `Setup.Wizard` and the core setup modules. Its Always On tab
(`SetupLive.AlwaysOn` for the state and events, `SetupLive.AlwaysOnPane`
for the drawing, Always On setup §8.1) is a renderer of the summary
(`home.status.summary`): it collects what the pressed action `needs`, asks
its `confirm` and sends one `Management.AlwaysOn.act/2` in the page's own
process with `actor: :setup_page`, then draws the answer. Reads
(`Management.Home.status/1`) and acts run in `start_async`, with the
engine's way to its server (`Home.Link.forwarding/2`) on a linked desktop;
the page subscribes to `Home.StatusWatch` and reads again at each
`:home_status_changed`. No passphrase sits in an assign, and the
one-time code is held in a struct whose inspection withholds it. Embedded
in the Mac app (`?embed=1`) the page lists no Always On tab. On a
device-role engine the page leads with a notice that Fermix-wide settings
live on the server and draws every tab whose request
`Management.Placement` places on the primary as unavailable. Not all ingress is
Phoenix: the mobile listener, the OAuth loopback listener, and the Unix sockets
(`daemon.sock`, `realtime.sock`, `acp.sock`, `companion.sock`,
`device/terminal_door.sock`) live in core and
channels.

Architecture Invariant: Phoenix does not contain agent business logic. It is an
HTTP and UI boundary over core APIs.

### `apps/fermix_nif`

Native helpers are built with `elixir_make`. The NIF exposes process-group
signalling and existence checks, terminal echo control and a bounded
directory listing on a dirty I/O scheduler. Code uses the latter for folder
and file browsing. `fermix_watch`, one program for each system, reports session
directory changes: FSEvents on macOS, inotify on Linux, which explicitly reports
partial coverage when it cannot watch the full tree.
The app also builds `disclaim`, a macOS-only exec shim. A
process spawned through it becomes its own TCC "responsible process" instead of
inheriting the daemon's. Chrome and the meetings sign-in and sidecar launch
through it, `fermix doctor` checks it, and CI cross-compiles it.

Architecture Invariant: native code stays a leaf dependency for narrow platform
primitives, and its error policy lives in Elixir (`ProcessGroup`). Agent
orchestration, provider calls, channel flow, and persistence belong in Elixir.

### `apps/fermix_opik`

This app exports Fermix's telemetry as traces, for trace inspection, to
[Opik](https://www.comet.com/opik), to [Arize Phoenix](https://phoenix.arize.com),
or to both. It is compiled into dev and prod builds but stays inert unless
enabled: `FermixOpik.destinations/0` is empty under a test compile-time env, and
otherwise lists each destination whose switch is on, `FERMIX_OPIK_ENABLED` (or
the `:fermix_opik, :enabled` config) and `FERMIX_ARIZE_PHOENIX_ENABLED` (or
`:arize_phoenix_enabled`). With none it attaches no telemetry handler. The
`Aggregator` builds each closed trace once and casts it to one `Sender` per
destination, each behind its own backlog guard, so one destination's failure
never stops, delays or reroutes another's delivery. Each destination is a
`FermixOpik.Destination`: `FermixOpik.Client` posts the trace to Opik as it is,
and `FermixOpik.ArizePhoenix.Client` translates it with the pure
`FermixOpik.ArizePhoenix.Spans` and posts the spans in one request. Both post
through `FermixOpik.Http`, which reaches Fermix's egress policy by name and
replaces bytes that are not UTF-8, and `FermixOpik.destination!/2` is the one
resolver of a destination's address and project. The reporter covers agent, provider,
tool, job (job heals among them), memory, harness, curation, plugin, MCP,
reminder, open-loop, cue, realtime and voice, meeting, phone-call, management,
doctor, accessory, list, trip, attachment, timeout, computer-invocation and
computer-use events and nests runs by `session_id` and `parent_session`. `mix opik.ping` and `mix opik.replay` help debug the export (`--destination opik|arize_phoenix`, resolved by `destination!/2` as the exporter resolves it).

Architecture Invariant: observability export is opt-in and side-car. The handler
only casts to a bounded aggregator; it never sits on the reply path, and its
absence or failure must not affect a turn.

### `docs/` and `benchmark/`

Milestone design documents live in the private `tezra-io/fermix-design-docs`
repository; `docs/design/` is only a link to its `fermix/` folder, and those
documents are more detailed and more historical than this file.
Tracked contracts and runbooks include `docs/TELEMETRY_CONTRACT.md`,
`docs/RELEASING.md`, `docs/DEVELOPMENT.md`, and `docs/VULTR_BOX.md`. `docs/lessons.md` holds the
incident write-ups behind the one-line rules in `AGENTS.md`; the wire contracts are exported
under `apps/fermix_core/priv/{management,realtime,companion,mobile}/`. When a milestone is
implemented, update this map only for durable boundaries and invariants, not for
every implementation detail.

`benchmark/` holds the evals that prove the model reaches a capability through
the real agent path: behavioral suites (`benchmark/suites/*.yaml`,
`make -C benchmark regression`) and capability suites
(`benchmark/suites/capability/*.yaml`, `make -C benchmark capability-auto`).

`tla/` holds TLA+ specs of the parts where several processes act on one state
(the turn queue, job runs, a home's move, one engine per home in
`tla/specs/engine_boot`, and the rest), each pinned to the source it models:
`make -C tla check` runs TLC and reports a spec whose pinned source changed as
stale (`tla/README.md`).

## Cross-Cutting Concerns

### Supervision and Concurrency

Fermix relies on OTP supervision, not service boundaries. The core supervisor
uses `:rest_for_one` because later runtime processes depend on earlier command
hosting, registry, memory, and trace processes. Channel and web apps run their
own top-level `:one_for_one` trees. Inside the channels tree,
`Gateway.QueueSupervisor` is `:one_for_all`: it pairs `Gateway.Queue` with the `Task.Supervisor` its
turn tasks run under, so a Queue that dies takes its turns with it and the
restarted Queue never runs a turn beside a survivor. Nothing then sends those
turns' results, so `Acp.Peer` watches the Queue process it handed each prompt
to and answers the prompt as a failed turn. `Companion.Turns` watches the
Queue it handed each turn of either companion transport to, ends the turn as
`interrupted` when that Queue dies, and holds the request's fence itself, so
the request is failed once rather than released for a rerun. Voice does not
watch (accepted: a call is bounded and the operator can cancel it); a task
that outlived its call is bounded by its owner's wall clock instead, so one
whose Queue died ends there as timed out.

Long-running or blocking work runs under `FermixCore.TaskSupervisor` or a
dedicated supervised process (channel turns under `Gateway.QueueSupervisor`'s
`Gateway.TurnTasks`), and external commands run in a `CommandHost`.
GenServer callbacks should enqueue, delegate, or update state, not perform slow
provider or network work inline.

### Configuration

Runtime configuration is ordinary application env after boot. `config.toml` is
the source of truth: `runtime.exs` hydrates it and applies the boot-time
environment overlays, and live changes go through `ConfigStore.apply_snapshot/2`.
A config section that normalizes strings to atoms ships the inverse, so a save
round-trips. Channel enablement affects both readiness and which long-running
channel clients are supervised.

**Rollback.** A home can go back to any release whose settings generation and
store floors its data satisfy (`docs/RELEASING.md`, *Rollback*). Every save
stamps both settings files with `Setup.SettingsGeneration`'s generation and
records beside it each key the file holds that declares what an engine without
it must do; an engine that reads a file stamped above its own runs without the
keys `Setup.SettingsRegistry` does not hold for that file (where the record
names one, with its section off or refusing the file, as it says) and the
values its boot guards refuse, each with the keys or the source its guard
withholds beside it and its section switched off where running without it would
widen what the section shares or where its data goes, names them once and
writes them back unchanged. `memory.db`, `device/coding.db` and `device/history.db` each record
a set of floors (`StoreFloor`), declared per migration in `Memory.Repo`,
`Harness.MachineStore.Sql` and `ComputerHistory.Spool`; an engine that does not
know every floor a store holds refuses the store by name and changes nothing in
it. No store read selects `*` (`named_columns_test.exs`), so an added column
never moves an older reader's row.

### Error Handling

Public APIs generally return `:ok`, `{:ok, value}`, or `{:error, reason}`.
Channel controllers translate auth and validation errors into HTTP status codes.
A failed agent turn is logged and traced, closed in history with a stopped-turn
marker, and answered with a per-kind sentence from `TurnRunner.error_reply/1`;
machine surfaces such as ACP receive the raw reason through their turn-result
callback instead.

### Testing

Tests live beside each umbrella app; shared support is in the root
`test/support/` and compiles into core; each test database starts as a copy
of one migrated template (`test/support/store_templates.ex`). The gate before a
push is `scripts/dev/gate.py`, which runs every tree check CI runs once on the
final tree and remembers the pass for that tree; `mix quality` adds dialyzer.
CI runs the suite on Linux and macOS, x64 and arm64 (the Intel Mac's suite in
three partitioned legs) with compile and `mix test --warnings-as-errors`, and
format and credo on linux-x64, plus jobs for the stress run of changed test
files, the catalog and compux checksums, the benchmark harness, the release,
CI and dev scripts with the TLA+ runner's tests, and the disclaim shim,
gathered by an aggregate `gate` job; CI does not run dialyzer.

For focused work, run the smallest relevant `mix test` target first, then
broaden before merging. The umbrella runs every child app's tests in one VM, so a
test must not leak global state (see `AGENTS.md`).

### Observability

Telemetry is the common event surface for provider calls, tool execution,
channel messages, agent turns, memory review, jobs and their heals,
reminders, open loops, the harness, meetings, phone calls, curation, MCP,
plugins, management, voice, computer use, and sandbox decisions. Durable traces are JSONL. Logs go to `FERMIX_HOME/logs/fermix.log`
through a redacting formatter, rotated at 10 MB with ten files kept.

Architecture Invariant: observability should be added at boundaries where work
enters, leaves, blocks, or fails, through the shared emitters. Avoid scattering
trace writes through pure transformation code.
