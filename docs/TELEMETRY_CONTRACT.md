# Telemetry Contract — keeping new code observable (and Opik-traceable)

Fermix's telemetry is a **standardized, correlatable contract**, not ad-hoc
logging. Every LLM/tool call is stamped with the `session_id` of the run that
issued it, runs are bracketed by lifecycle events, and the JSONL trace stream is
structured. That contract is what lets a turn — including the subagents it
delegates to and the tools they call — be reassembled into one trace (greppable
on its own, or rendered by the optional in-umbrella `fermix_opik` exporter,
`apps/fermix_opik`).

**The rule:** new code must *join* this contract, not invent a parallel one.
Concretely — never hand-roll `:telemetry.execute([:fermix, :tool|provider, ...])`;
route through the shared emitters below, which add correlation + content gating
in one place ("single owner of shape"). Get this right and **new tools/providers
appear in Opik automatically, with zero plugin changes.**

---

## Adding a built-in tool

Emit via the single tool emitter — do **not** write your own `:telemetry.execute`:

```elixir
alias FermixCore.Tools.Telemetry, as: ToolTelemetry

ToolTelemetry.exec(tool_name, context, success, duration_ms,
  metadata: %{plugin: ..., action: ...},   # optional tool-specific fields
  input: args,                              # gated content (the call's input)
  result: result                            # gated content (output/error derived from it)
)
```

It pulls `agent` + `session_id`/`parent_session` from `context` and gates
`input`/`output` behind content capture. Simpler tools can wrap their work in
`FermixCore.Tools.Support.run/3`, which routes through the same emitter.
Plugin/MCP tools already flow through `Plugins.ToolExecutor`, which uses it too —
just make sure the call `context` is threaded.

### Proving a policy denial

A tool that refuses a call because the sandbox or net guard denied it attaches
`policy_enforcement: %{source:, decision:, phase:}` to its `:metadata` — the only
machine-checkable claim that the operation never began. Error text is **not**
proof: a command that genuinely ran and exited non-zero produces error text too,
so consumers (the eval harness's `tools_none_succeeded` gate) key off this marker
and nothing else.

Derive it, never hand-write it: `Sandbox.pre_execution_denial/1` maps a denial
reason to the map and returns `nil` for anything that is not a policy denial (a
missing working directory, an env-build failure). Only stamp
`phase: "pre_execution"` where the code path proves nothing has executed yet —
`Tools.Shell` attaches it solely in the `Sandbox.shell_plan/3` else-branch, which
is strictly before the command runs. The emitter treats only `[:tool, :agent,
:success]` as authoritative, so a tool *can* set this field decoratively; doing so
is a false safety claim.

The fields are three fixed strings with no user content, so `Mapper.tool_span/3`
exports them outside the content-capture gate — a blocked-before-execution claim
must stay provable in a content-free export.

A second source stamps the marker: `Capabilities.AccessGate`, the one gate in
`Capability.execute/3`. It decides plugin tools whose manifest marks them
`access_sensitive`; a built-in host command (`shell`, `git_write`, a declared
command, the local coding runs `codex_run` and `claude_code_run`) after the turn
read outside content, where Fermix cannot sandbox that call (no kernel
enforcement, or a preset or coding run that runs unconfined; the next run a
finished coding run's follow-up turn starts in that run's folder dispatches as
`chained`); a built-in whose call makes an effect outside the machine (a
`Capabilities.ExternalEffect`: `phone_call`'s `start`) in a turn that read
outside content or came from a shared Buzz channel; a `browser` call of `act`
kind `sign_in`, which it only refuses; any call made
while another call of the same turn is parked,
and, through its first clause (`Cues.MandateGate`), **every** call a run woken
by a cue makes, flagged or not (see "Access-gate labels"). It derives the map
from `AccessGate.pre_execution_marker/1`
(`source: "access_gate"`, `decision: "confirm"` when it held the call for the
owner's confirmation, `"deny"` when it refused it, `phase: "pre_execution"`),
and only on the held and refused branches, where the executor was never called.
Because the executor never ran, the gate itself emits that model call's single
`[:fermix, :tool, :exec]` event through `Tools.Telemetry.exec/5`, under the
capability's name and with `success: false`. That event also carries a bounded
`error_code` (the access-gate label) and a fixed `error_summary` ("held by the
access gate for the owner's confirmation" or "refused by the access gate", no
user content), both from `AccessGate.held_metadata/2`, so its Opik span carries
`error_info` and is errored: a held or refused call never exports as a span that
succeeded. A confirmed call (`access_gate: "confirmed"`) runs its executor,
whose own event reports its own outcome.

A third source stamps it in the same function, ahead of the access gate:
`Computers.Choice`, which decides where a tool one of the home's computers can
run runs (M97 §6.5). A call it refuses before anything is sent (the named
computer is away, no computer of that name, several offer it and none was named,
none offers it, or one is past the version window) never reaches the gate, the
executor or the link, so `Choice.refuse/5` emits the call's single exec event
with `success: false`, `policy_enforcement` from `Choice.refusal_metadata/1`
(`source: "computers"`, `decision: "deny"`, `phase: "pre_execution"`),
`error_code: "computer_<refusal>"`, a fixed `error_summary` ("refused before
anything was sent to a computer") and `computer_refusal` (see "Computer
invocations").

### Access-gate labels

Every call the gate decides (every access-sensitive call, every host command and
effect outside the machine it decides, every sign-in, and every call of a run a
cue woke) also carries
`access_gate`, a closed enum of how the gate
settled it: `direct` (the owner's clean, attended request), `scheduled` (a
job whose `allowed_tools` names it), `confirmed`, `chained` (the next run of a
coding-run chain: a finished run's follow-up turn starting the same coding
agent in that run's own starting folder, both read from its ledger row, once
per finished run (no run yet names it as the run it continued), having read
nothing but the run's report, with only its task,
folder, model, effort and limits), or one of `held_this_chat`,
`held_owner_inbox`, `held_voice`, `already_confirmed`, `refused_worker`,
`refused_cue_run`, `refused_unattended`, `refused_scheduled` (an effect outside
the machine from a scheduled run, which no job's `allowed_tools` admits),
`refused_not_allowlisted`,
`refused_no_surface`, `refused_full`, `refused_confirm_mismatch`,
`refused_voice_surface` (a host command or an effect outside the machine on a
voice call, which cannot show the owner what they would confirm),
`refused_command_too_long` (a host command too long to
show the owner whole), `refused_unshown_file` (a coding run naming
`append_system_prompt_file`, whose contents the owner could not review),
`refused_confirmation_too_long` (an effect whose confirmation is too long to
show the owner whole), `refused_unconfirmable` (an effect its own module
refuses before the owner is asked, in that module's sentence),
`refused_sign_in_not_allowed` (a sign-in outside the owner's attended turn and
outside a scheduled run whose job row names `browser`, or from a shared Buzz
channel) and `refused_sign_in_not_on_voice` (a sign-in on a
voice turn). The refused
labels are one function's output (`refused_<reason>`), so a new refusal reason
is a new label here. `refused_cue_run` is an access-sensitive call made by a job
run a cue woke (`trigger: "cue"` on the context) outside its mandate: it read
content an outsider wrote and no owner is in its loop, so the gate refuses it
right after the worker check and before the job-row allowlist, whatever the
job's `allowed_tools` say. A held call also carries
`access_intent`, the opaque id of the parked record. `refused_waiting` lands on
a call to any tool, flagged or not: the turn (or Realtime call)
that made it has a parked call still waiting on the owner, so the gate refused
it (`:access_waiting` on the context) with the same `deny` marker. The gate stamps a
dispatched call's label on the context it hands the executor, and `exec/5`
copies `access_gate`, `access_intent`, `validator` and `mandate_call_id` from
the context into the executor's own event, so no executor knows the gate exists
and the context wins over a caller's `:metadata`.

In a run a cue woke, `Cues.MandateGate` decides every call first, flagged or
not, and adds its own labels to the enum. A call to a tool the run's mandate
names (`tools`) is a **mandate call**: it is recorded as a `cue_mandate_calls`
row before any check, then decided `mandate_allowed` (the executor ran it; its
own event carries the label through the context, with no marker),
`mandate_proposed` (held for the owner's `/confirm`, marker `confirm`), or
refused with marker `deny` as `mandate_refused` (its arguments, `pin_args`, the
hourly limit of ten allowed or proposed calls per task, or the validator said
no), `mandate_disabled` (the mandate or `mandates_enabled` is switched off, it
fails its load checks, or it is not approved, or was approved only after the
run began or while the call's pins were checked), `mandate_stale` (the cue is older
than `max_cue_age`, or its time is unknown) or `mandate_unpinned` (what the
mandate pins changed since the owner approved it; the mandate is disabled until
approved again). A mandate with `read_tools` is also checked at the start of
each cue run, since a reader call never reaches the pin check otherwise: a
change found there disables it the same way, with one notice and no tool event;
a mandate with no readers is disabled at its next call. A call to one of the mandate's `read_tools` is not a mandate
call and writes no row: it runs only while its capability is still marked
read-only and the mandate passes a mandate call's first steps, and is otherwise
refused as `refused_reader_writes` (no longer read-only), `mandate_disabled`
(the load checks, the switches, or an approval missing, disabled or given after
the run began), `mandate_unpinned` (what the mandate pins changed; the mandate
is disabled until approved again) or `mandate_refused` (the pins could not be
verified). A refused read tool carries `validator: "none"` and
`mandate_reason`, and no `mandate_call_id`. A call to a tool outside the run's tool set is refused
as `refused_cue_surface`, or, when the tool is access-sensitive, falls through
to `refused_cue_run`. In a mandated run a file tool reads only inside the job's
skill folder; when the job names no skill, or the folder cannot be read, the
call is refused as `refused_mandate_files`. Every mandate call also carries
`mandate_call_id` (its row) and `validator: "program" | "none"` (whether the
owner's validator program decided), and an event the gate emitted itself adds
`mandate_reason`, Fermix's own sentence for the decision (a validator's own
words stay in the row as "validator refused"; no argument the model sent is in
it, and neither is a value the mandate pins, an operator path from its
configuration or a Repo error: a pinned argument the call got wrong is named
alone, as "the argument <key> differs from what the mandate pins", a mandate
that fails its load checks is "the mandate is inactive", and an approval that
cannot be read is "the mandate's approval could not be read", while the full
sentence reaches only the model's result, the call's row and the owner). A
proposal the owner confirms runs later, from `/confirm` or an answer
from one of the owner's devices (the Mac app, the management socket), under the
proposing run's `session_id`, and its executor's event carries
`access_gate: "confirmed"` and the call's `mandate_call_id`. `Mapper.tool_span/3`
exports `validator`, `mandate_call_id` and `mandate_reason` outside the
content-capture gate beside the label.

The run the owner confirmed is not a model call. The daemon runs it later (a
tap, `/confirm`, a spoken yes), with the parking turn's `session_id` and
`parent_session` from the recorded snapshot, and its exec event carries
`access_gate: "confirmed"` and the same `access_intent` as the held one: that id
pairs "held" with "ran". Both keys are exported outside the content-capture
gate (a closed enum and an opaque id). When the parking turn's trace has
already shipped, `Aggregation` ships the confirmed exec as its own
self-closing `access_gate:confirmed` trace instead of dropping it at the
closed-session tombstone, or, once that tombstone is pruned, opening a phantom
root for the turn. Park, confirm, decline, expiry, a changed plugin and
an unreachable owner inbox are one `Logger` line each (tool, intent id,
reason; never argument values or transcript text).

### An allowed variable the sandbox could not pass

The opposite claim, kept distinct on purpose. When an allow-listed environment
variable cannot be read where the daemon runs, the shell command still executes
without it, and the tool's `:metadata` carries `env_unresolved: [names]` (names
only, no values, no reasons). It is **not** a policy denial and never carries
`policy_enforcement`: the command ran. `Mapper.tool_span/3` exports the names
outside the content-capture gate because they are operator configuration, not
user content. The reason and the remedy sentence go to the model in the tool
result and to the daemon log once per transition (`Sandbox.EnvHealth`), and
readiness publishes the name in the sandbox pane until it resolves.

## Adding a provider / adapter

Emit the LLM call via the single provider emitter, and pass the correlation ids
(which the agent loop's `bind_route/2` already merges into every route's
`adapter_opts`):

```elixir
alias FermixCore.Providers.Telemetry, as: ProviderTelemetry

ProviderTelemetry.emit_call(
  %{provider: :openai, model: model, status: status, tokens: %{prompt: p, completion: c}, agent: agent},
  duration_ms,
  session_id: Keyword.get(opts, :session_id),
  parent_session: Keyword.get(opts, :parent_session),
  output: response_content,                 # gated content
  tool_calls: response_tool_calls           # gated content
)
```

For **Opik auto-cost** to work the span must carry `type: llm` (the Mapper sets
this), a recognized short `provider` token, a bare `model` id, and integer
`usage`. If you add a **new provider**, add its atom → short-token mapping in the
plugin's `FermixOpik.Mapper.provider_string/1` (e.g. `:openai_codex → "openai"`),
or Opik can't price it.

### The `:tokens` map

```elixir
%{prompt: p, completion: c, cached: cache_reads, cache_write: cache_writes}
```

`:total` is **derived, not emitted.** `FermixOpik.Mapper.usage/1` computes
`total = given || prompt + completion`, and every provider adapter sends only
`:prompt`/`:completion` plus whichever cache keys the vendor reported. Do not add
`:total` to a new adapter — it changes nothing downstream and makes the fleet
inconsistent. (`Realtime.SessionServer` is the one emitter that still sends it.)

Every key except `:prompt` and `:completion` is **omitted when the vendor did not
report it**, never defaulted to `0`. A fabricated `0` is indistinguishable from a
measured one, and the benchmark rate card decides cache-aware versus ceiling
pricing on whether the count is *present* — so a defaulted zero makes a cold call
claim a discount nobody measured.

`:prompt` **keeps whatever meaning that provider already gave it** — on
Anthropic it is the blended `input + cache_creation + cache_read` figure. Do not
un-fold it: `total_tokens` is what every historical leaderboard row was measured
with, and changing the sum breaks comparability with all of them. The cache
counts ride **alongside** as new keys; a consumer subtracts to recover the
uncached remainder.

`:cached` is the cache-**read** subset of the input, `:cache_write` the
cache-**creation** count. A vendor that does not report one gets **no key at
all** — never a `0`. A reported zero ("nothing was cached") and an unreported
count ("this surface publishes no cache detail") price differently, and once the
two collapse the difference is unrecoverable from the trace. A present count
that is not a non-negative integer raises rather than rounding to zero.

Where the counts come from (verify a field name against the surface, never
guess): Responses `usage.input_tokens_details.cached_tokens`; Chat Completions
`usage.prompt_tokens_details.cached_tokens`; Anthropic Messages
`usage.cache_read_input_tokens` + `usage.cache_creation_input_tokens`; Realtime
`usage.input_token_details.cached_tokens` (singular `token`).

`:cache_write` is **Anthropic-only today, and that is a gap rather than a vendor
limit.** OpenAI bills cache writes at 1.25x uncached input on GPT-5.6 and later
(GPT-5.5 and earlier publish no write rate) and reports the count as
`usage.input_tokens_details.cache_write_tokens` — no adapter reads it. Until one
does, a GPT-5.6+ turn prices its written tokens at 1.0x, understating that leg by
20%, and the benchmark's rate card can never label such a turn `cache_aware`.
Closing it is one field read in the four OpenAI adapters plus a second key name
in the harness's span reader.

`Mapper.usage/1` exports the pair as `cached_input_tokens` /
`cache_creation_input_tokens`, dropping nils exactly as it drops the others.
**Opik's own auto-cost ignores cache entirely** — its `total_estimated_cost` is
the naive `prompt × full_input_rate + completion × output_rate` — so this split
is the only record in the trace from which a cache-aware price can be computed
at all. The allowlist in `Mapper.usage/1` is the whole contract: a token key not
named there never reaches a span.

### `:speed` (Fast mode)

A call on a route with Fast mode on carries `speed: "fast" | "standard"`: the
speed it **ran** at, never the one asked for. The route asks for the vendor's
fast tier only where the model has one and the route takes it
(`RouteResolver`, `ModelCatalog.fast?/2`); anywhere else it runs at `standard`
and the call says so. On a fast request the adapter reads what the vendor
reports: OpenAI Responses `service_tier` (`fast`, or `priority` from GPT-5.6
and older, is `fast`; `default` means OpenAI ran it at standard speed and
price), Anthropic Messages `usage.speed` (absent is `standard`). A route with
Fast mode off, and a call that did not complete, carry no `:speed` key at all.
`FermixOpik.Mapper.llm_span/3` exports it in the span metadata, and the
benchmark rate card reads it there: a `fast` call is priced from the fast table
(`evallib.pricing.FAST_CARD`), every other call from the standard one, and a
`fast` call on a route the fast table lacks is reported unpriced rather than
priced at the standard rate.

## Interactive Code turns

The existing harness lifecycle brackets every accepted Code turn with
`rail = "code"` and a unique `harness_code_<turn_id>` session. Its
`origin_kind` is `interactive`. A terminal owner failure closes the root
with a safe failure class. A pending decision can span days. Opik closes
these roots on a terminal bookend or shutdown, independently of the
ordinary idle sweep.

Never attach prompts, replies, paths, decisions, sign-in challenges,
credentials or native stream content, including when capture is on.
The external CLI stream does not emit tool or provider calls, but for the
two tools Fermix itself answers (below).

The `[:fermix, :code, :recap]` event is a point for each time a session was
asked for its recap (`Coding.Executor.Recaps`), recorded once the store has
kept what came of it. `state` is the store's word for that: `told` (the recap
is kept and goes home), `retry` and `given_up` (it failed, and is asked again
in five minutes, or not before the session works again), `waiting` (nothing was
asked, for a reason that says nothing of the session, so the try is given back:
its agent is still at work in its own terminal, a change to a startup file of
its folder waits for the owner's review, or the CLI on this computer is too old
to give a recap, which is found out once for each CLI), `moved` (the
session worked again meanwhile), `gone` (the session or its project's switch
went meanwhile) and `unsaved`. With the reason `recap_timeout`, an agent that took
the question and had not answered in ten minutes, whether its answer is too long
or the line was slow, the session is not asked for six hours, unless that was
`unsaved`. The event carries the opaque task ID,
the agent, the model that gave the recap, which attempt it was and Fermix's own
word for a failure, and as measurements `duration_ms` and what the copy spent
(`input_tokens`, `cached_tokens`, `output_tokens`). No provider call of
Fermix's is made: the agent answers in a copy of its own session. An ask the
engine did not live to hear back from has no point. It counts as a try, and the
second is the last. The recap
itself, its settled lines, the project and the title belong in no trace, even
with content capture enabled. `coding_brief`, which reads them back to the owner, is an
ordinary built-in on `[:fermix, :tool, :exec]`.

The `[:fermix, :code, :terminal_switch]` event is a point for each time a
terminal's approval requests were turned on or off on this computer
(`Coding.Executor.ClaudeTerminalSwitch`). `asked` is `turn_on`, `turn_off` or
`look`. `outcome` is how they stand then (`on`, `off`, `not_working`), or that the
turn changed nothing (`refused`) or passed its limit or broke (`cut_off`).
`reason` is the kind of what went wrong, one word of Fermix's own (`busy`,
`not_saved`, `door`, `command_failed`, or `left` for a plugin that Claude Code did
not take out), and null where nothing did. A look is a point only when it turned
them on or off by itself, or gave them up. On, its reason is `by_default`: nobody
had turned them on or off here. `not_working` is one that came so, did not work and
was taken out again, and its reason is why. Off, its reason is what it found of the plugin in Claude Code:
`disabled`, `absent` or `elsewhere` (another Fermix home's). No path, no
command's output and no word of Claude Code's is in it. No run stands around it,
so Opik closes each as it comes.

The `[:fermix, :code, :terminal_request]` event is a point for each step of a
request for approval that a session makes in the owner's terminal. All points of one
request have its `request_id`, and with it the story reads from start to end: `state`
is `asked` as it comes, `held` once a card is open for the owner's apps, and `ended`
once, last. `waited_ms` is measured from its coming. An `ended` has its `outcome`:
`allowed` or `denied`, with `by` (`app`, or `terminal` where no Fermix app gave the
answer that counted); `unanswered`; or `no_card`, where Claude Code goes on as if Fermix
were not there. `reason` is one word of Fermix's own for each of the last two, and it is
the only place that says why a request had no card:

- the request: `malformed`, `too_large` (its body is), `no_length`, `cut_short`,
  `subagent`, `invalid_question` (the parts of a question are not as Claude Code writes
  them), `too_long_to_show` (its card is), `nothing_to_show`, `unsupported_card`;
- its session: `coding_off`, `unknown_session`, `agent_unavailable`, `not_approved`,
  `archived`, `fermix_turn` (Fermix runs a turn in it);
- the session's record: `other_record` (the request names another file than the
  session's), `record_unavailable`, `record_unreadable`, `turn_unnamed` (the request has no
  `prompt_id`), `turn_not_found` (the record has no line of the turn that it names),
  `no_terminal` (the lines of that turn do not say that it runs in a terminal, as with
  `claude -p`), `several_calls` (two open calls ask what the request does), `no_turn`;
- what holds it: `already_asked` (another request of the session with the same tool and
  input had a card, and still had it a second later), `session_full`, `full`,
  `holder_unavailable`, `door_closed`, `hung_up`, and of the store `store_unavailable`,
  `store_failed` and `no_coding_agent` (there is none on this computer);
- `operation_failed` for a reason that is no word of Fermix's own, which the log has.

An `unanswered` card's are `limit`, `hung_up`, `unconfirmed` (an app's answer was given,
and the record did not say that the CLI took it), `answer_unusable` (the answer has no
form that the CLI takes, so it was not given: a fault of Fermix's, told in the log),
`call_over`, `several_calls`, `record_unreadable`, `door_closed`, `asker_lost`, and `lost`
for a card that the engine or its holder went away with, which the next start ends. An
app's answer that is not taken is a point of the request too, `answer_refused`, with why
(`wrong_turn`, `changed_action`, `invalid_choice`, `answer_required`, `invalid_answer`,
`confirmation_required`, `already_resolved`, `access_required`, one of the store's, or
`operation_failed` as above). `preview_refused` is the same for a rule that an app asked
to read before it saves it and was not shown, with one of the first three of these reasons
or `already_resolved`. An answer that was given is `answer_unconfirmed`, once, where the
record does not say within ten seconds that the CLI took it. The app hears that nobody
knows, and the record is read for ten minutes more, since it says nothing of a call that
only reads before that is over: what it says then is in the request's `ended`, whose reason
is `unconfirmed` where it said nothing.

An answer to a card nobody holds, or a look at its rule, has no request to name: its
`request_id` and `vendor` are null, and its reason is `already_resolved`, `inactive`, one of
the store's, `outcome_unknown` where the holder went away with the answer or gave no word on
it, or `holder_unavailable` where it did so with a look at a rule. All the other points
carry opaque IDs and the vendor. None has what is asked, a path, a command, a title or a
word of the CLI's. No run stands around them, so Opik closes each as it comes.

The `[:fermix, :code, :notice]` event is a delivery point recorded after
the corresponding database commit. Its phase, opaque notice and executor
IDs, revision and attempt count correlate an outcome, an alert, local
presentation, an owner read, with one point for each result it marked, and an
unseen result that aged out. Each is a self-closing Opik point. A
late read cannot reopen the run. No device, pairing, address, payload or
project information belongs in telemetry.

The `[:fermix, :code, :message]` event is a point for each step of a message
one Code session sends another, recorded after the database commit that made
the step: `waiting`, `read`, `answered` or `returned`. It carries the opaque
message ID, the two sessions' IDs, the kind (`message`, `answer` or `notice`),
how many messages were sent up to it without a word from the owner (`depth`)
and, as its measurement, `waited_ms`, the time since it was written. Each is a
self-closing Opik point, since a message can wait longer than the turn that
sent it runs. Its words, the titles and the projects never leave the database.

A Code session's agent can call two tools of Fermix's, `list_sessions` and
`message_session`. Each call is one `[:fermix, :tool, :exec]` event under the
tool's own name on the session of the turn that made it
(`harness_code_<turn_id>`), with neither its arguments nor its answer, even
with content capture enabled.

Code dictation sends one recorded file to dictation's provider
(`FermixCore.Transcription.transcribe_dictation/2`), with agent `code_dictation`
and its own session ID, `dictation_<id>`. Keep provider, status and timing,
withhold all content and replace a raw error with a safe category before
logging. No transcript becomes a chat row or coding prompt automatically.

Live dictation, words into a message box as they are spoken, is one provider
call for the whole stream (`FermixCore.Transcription.open_live/2`), with agent
`live_dictation` and its own session ID, `live_dictation_<id>`. The same rule
holds: provider, status and timing are kept, all content is withheld, and a
failure is a safe category. A dictation somebody cancelled is the error
`:consumer_down`, and no line is logged for it. The log names the provider, why
it ended and the provider's code for an error when it gave one, never a word. A
stream opened ahead of a dictation (`wait?: true`) is no provider call until the
dictation begins: its timing counts from there, and one that ended unused has no
event at all. The first one that fails is one log line and no call, and the next
failures on that app connection are none, until a stream works again, which is a
line too, or a dictation has started.

Both are headless single provider calls with no bookends, like the
computer-history summarizer: the provider span creates the session and the
exporter keys the kind off the id prefix (`infer_kind("dictation_" <> _) →
:code_dictation`, `infer_kind("live_dictation_" <> _) → :live_dictation`), so
keep each prefix and its exporter clause in lockstep.

## Adding a new "run kind" (something that drives the agent loop)

A subagent or scheduled job is a *run*. New run kinds (anything that calls
`AgentLoop.run/1` in its own context) must:

1. give the loop `context` a **unique `session_id`** (e.g. `"main-<n>"`,
   `"cron_<job>_<YYYYMMDD_HHMMSS>_<6 hex>"`), and a **`parent_session`** if it
   was spawned by another run (that's what nests it under its parent in the
   trace). A job run's id ends in a random suffix so two runs of one job started
   in the same second never share a trace (see "Cue runs" below);
2. emit **lifecycle bookend events** — start / complete / error — carrying that
   `session_id`. Model them on `FermixCore.Jobs.Telemetry` (jobs) or
   `FermixCore.Agents.LifecycleTelemetry` (subagents/skills). Without an opener
   the trace can't be stamped with the run's metadata; without a closer it only
   ships via the exporter's TTL sweep.
3. route those events into the JSONL trace stream via
   `FermixCore.Trace.TelemetryHandler` (`event_definitions/0`).

## In-loop context compaction

When a turn's tool results near or exceed the model's context window, the agent
loop compresses older results into digests and retries the provider call. Each
reduction applied emits `[:fermix, :agent_loop, :context_compaction]`
(measurements `%{count: 1, results, bytes_before, bytes_after}`; metadata
`session_id`, optional `parent_session`, `agent`, `iteration`, `level`,
`trigger` in `:budget | :recovery | :superseded_look`). `:superseded_look` is
the batch that swaps the page text of browser results a later look at the same
page superseded for a one-line marker: it calls no model, and fires once those
looks reach 32,000 bytes, whatever the window. Each recovery round after a
provider refused a request as too large emits `[:fermix, :agent_loop, :context_recovery]`
(measurements `%{count: 1}`; metadata `session_id`, optional `parent_session`,
`agent`, `iteration`, `round` 1..3, `outcome` in `:recovered | :refused_again |
:nothing_left | :digest_failed`). Both are point events. `FermixOpik` renders
them via `Mapper.context_compaction_span` / `Mapper.context_recovery_span` as
`general` spans named `context_compaction` / `context_recovery`, nested under
the compacting run by `session_id`; the span metadata is `agent`, `iteration`
and the event's own keys (`level`, `trigger`, `results`, `bytes_before`,
`bytes_after`, or `round`, `outcome`), with atoms as strings. A digest call is
an ordinary provider call carrying `agent: "tool_result_digest"` and needs nothing
here.

## Conversation compaction

A turn's compaction of its conversation (before the main call and after the
reply, `TurnRunner`) and `/compact` (`Commands.Compact`) each run in passes
(`Memory.Compactor`): one summary call a pass, repeated while a committed pass
says more remains, up to `Compactor.max_passes/0`.
`FermixCore.Memory.CompactionTelemetry` owns the three events they emit; never
hand-roll them.

Each committed pass emits one point event, `[:fermix, :compaction, :auto]` for
a turn's and `[:fermix, :compaction, :forced]` for `/compact`'s (measurements
`%{before_tokens, after_tokens, duration_us}`: that pass's history by the byte
estimate before and after it, and its summary call's time with retries and
failover; metadata `agent` (`"main"`), `trigger` (`:auto` or `:forced`), `pass`
(1 for a request's first), `max_passes`, `more?` (whether it left older turns
its summary call could not take for a next pass), and for `:auto` the
summarizing route's `provider` and `model`). A turn's compaction that does not
run, or a pass of it that commits nothing, emits
`[:fermix, :compaction, :auto_skipped]` (measurements `%{count: 1}`; metadata
`agent` and `reason`: below the threshold `:under_threshold`, in backoff
`:failure_backoff`, no earlier measure `:no_prior_measurement`, nothing to
compact `:nothing_to_compact`, a stale read `:stale_history`, a snapshot that
could not be read, or the summary call's failure as the provider gave it), and
that ends the request: passes committed before it stay.

Every event names its conversation: `conversation_key`, and the key's
`channel` and `chat_id`, under the names the memory reviewer's events give
them. A turn's `:auto` and `:auto_skipped` carry that turn's `session_id`, and
its `parent_session` when it has one (a Live hand-off's call), so they
correlate with the turn's provider calls. Before the main call the turn has its
session in hand; for the compaction after the reply, `TurnRunner.run/5`
returns it with the run's peak `context_tokens` (`t:TurnRunner.ran/0`) and the
queue hands both to `commit/4`, so the commit neither mints a session nor reads
one back. They also carry `phase`, which tells which of the turn's two
compactions they belong to: `:preflight` for the one `run/5` makes before the
main call, `:post_delivery` for the one `commit/4` makes after the reply was
delivered; each of the two sites names its own to
`CompactionTelemetry.subject/3`.
`/compact` runs outside any turn, and its summary calls carry no session (their
routes come from `Providers.Selection`), so `:forced` carries neither a session
nor a phase, like a plugin distribution op.

`Trace.TelemetryHandler` writes each as an `agent_event` row whose agent is
`main`: `event: "conversation_compaction"` for a committed pass of either
trigger, which `trigger` tells apart, and `"conversation_compaction_skipped"`
for a skip. The row keeps `conversation_key`, as a string, beside `channel` and
`chat_id`, and a turn's row its `phase`.

`FermixOpik` renders a committed pass via `Mapper.conversation_compaction_span`
as a `general` span named `conversation_compaction` spanning its summary call;
the span metadata is `phase` (a turn's pass only), `trigger`, `pass`,
`max_passes`, `more`, `before_tokens`, `after_tokens`, `duration_us`,
`provider` and `model`, with atoms as strings. A skip whose pass was attempted
and committed nothing or failed is a `general` span named
`conversation_compaction_skipped` carrying its `phase` and `reason`
(`Mapper.conversation_compaction_skipped_span`), so either span tells which of
the turn's compactions it belongs to. **A compaction that was never due is
nothing in Opik:** `:under_threshold`, `:failure_backoff` and
`:no_prior_measurement` (`@compaction_never_due_reasons` in
`FermixOpik.Aggregation`) come from nearly every ordinary turn, before its main
call and after its reply, so they stay JSONL rows.

**Every compaction is a trace of its own, beside its turn and never in it.**
Every event but a never-due skip is its own self-closing trace holding its one
span: `compaction:auto`, `compaction:auto_skipped` or `compaction:forced`.
None nests under, opens or touches a turn's trace, whichever of the turn's
compactions it belongs to; `phase` in the span and trace metadata tells a
reader which. A compaction is a run beside its turn, as the memory review is:
a pass reports only when its summary call ends, so nesting one would let a
slow summary call open the turn's trace early (a main turn's trace opens at
its first event) or leave it idle past the exporter's sweep, which then ships
a stub and drops the rest of the turn.

Each of these traces carries the tag `compaction`, trace metadata of its
span's metadata plus the turn's `session_id` and `parent_session` when the
event has them, and the thread `channel:chat_id` from the event: the
conversation's Opik thread, where the memory reviewer's traces are too. For a
turn in its own channel's conversation that is the thread of the turn's
`agent:main` trace; the phone's turns (in the Mac's chat) and a Live
hand-off's (in its chat's) run in another channel's conversation, and their
compaction's thread is that conversation's. A compaction event opens no
session, never reaches the closed-session tombstone and never counts toward
`dropped_after_close`, however long after its turn it arrives. No span or
trace carries `conversation_key` or any conversation content, and the thread
id is the conversation's `channel:chat_id`, which its own turns' traces
already carry, so it discloses nothing new.

## Plugin distribution ops

Plugin `install`/`uninstall`/`gc` emit `[:fermix, :plugin, :dist]`
through `FermixCore.Plugins.Dist.Telemetry.emit/5` (op, plugin, version,
result/reason + `duration_ms`) — never hand-roll the event. These ops run in
the installer or a CLI VM with no agent session, so they carry no `session_id`:
`Trace.TelemetryHandler` maps each to a `plugin_dist` row in `agent_event`,
and the Opik exporter renders each op as its own self-closing `dist:<op>`
trace.

## Plugin auth ops

Plugin `login`/`refresh`/`logout`/`set`/`clear` emit `[:fermix, :plugin, :auth]`
through `FermixCore.Plugins.Auth.Telemetry.emit/4` (op, plugin, outcome +
`duration_ms`) — never hand-roll the event. In the daemon they run in a setup
flow or a management job with no agent session, so they carry no `session_id`:
`Trace.TelemetryHandler` maps each to a `plugin_auth` row in `agent_event`
keyed on `plugin`, and the Opik exporter renders each op as its own
self-closing `auth:<op>` trace (tag `auth`). A `fermix plugins auth` CLI verb
emits the same event from a tree-less VM where no handler is attached, so a
CLI-run op reaches neither the JSONL trace nor Opik; the operator reads its
sentence on stderr. A token manager's own background refresh is not one of
these ops: its refusal reaches the daemon log (the `TokenManager` line, with
the vendor's words) rather than this event.

The metadata is a fixed allowlist: `op`, `plugin`, `result` (`ready` or
`logged_out`, else `error`), a **derived** `error_class` (the reason's atom, or
a tagged tuple's atom head, else `unclassified`), and — only when the provider
refused the saved sign-in client (`Auth.ClientRejection`) — the vendor's own
`vendor_error` code and `vendor_description` (redacted and bounded by the
classifier). The raw reason never rides: a sign-in reason can carry the
authorize URL, which must reach no log and no trace, and a vendor body can carry
anything. `Plugins.Auth` logs each failed op once with the same class (plus the
vendor's words for a refused client), so a failed sign-in the daemon ran is
diagnosable from the trace, the daemon log and the operator's surface alike.

## Background memory writes

The background memory **reviewer** persists facts outside the turn that
triggered them (a detached, gated, LLM-judged run). Each durable write emits
`[:fermix, :memory, :write]` (measurements `%{count: 1}`; metadata `tool:
"memory_write"`, `action`, `category`, `key`, `scope_type`, `memory_id`, plus
attribution `session_id` + the conversation `channel`/`chat_id` and optional
`parent_session`). This makes a reviewer-driven persist an **observable span**
so "no `memory_store` tool span" is no longer indistinguishable from a no-op.
`Trace.TelemetryHandler` records it as a `tool_exec` row (`tool: memory_write`);
`FermixOpik` renders it via `Mapper.memory_write_span` as a `tool` span nested
under the reviewer's run. The reviewer fires **after** the turn's trace closes,
so it cannot nest into that trace — it correlates to the conversation by
`thread_id` (`channel:chat_id`), which `Aggregation.place_under` backfills onto
the reviewer's root trace from this event. The synchronous `memory_store` tool
keeps its own `[:fermix, :tool, :exec]` span — this event is only the reviewer's
otherwise-invisible write path.

The review run also emits a **lifecycle closer**, `[:fermix, :memory, :review]`
(measurements `%{duration_us, ops_added, ops_replaced, ops_archived,
ops_skipped, input_messages, input_tokens}`; metadata `agent`, `owner`,
`session_id` — the same per-run id its provider.call/memory.write spans carry —
plus `parent_session`, `conversation_key`, `channel`/`chat_id`, `status`,
`fired`). It is the reviewer's **closer** (§"Adding a new run kind"): the root
trace opens lazily on the run's first span and would otherwise ship only via the
exporter's TTL sweep with no status/output. `Trace.TelemetryHandler` records it
as a `memory_review` `agent_event` row; `FermixOpik` consumes it
(`Aggregation.close_root`) to close the run with an op-count output, and
`infer_kind` tags the run `:memory_review` (not `:subagent`). When a review skips
before any provider call (`session_id: nil`), `close_root` no-ops — nothing was
opened.

## Skill curation

The skill-curation pass (MILESTONE_26_SKILL_CURATION) is a run kind with two
session shapes: a cycle mints `skill_curation:<rand>` (scheduled runs are
roots; a manual `/skills review` passes
`parent_session: "command:skills:<channel>:<chat>"` through, the soul-curation
convention), and an approved creation/update task mints
`skill_curation:create:<token>` with the approving command as parent. Bookends
via `FermixCore.SkillCuration.Telemetry` — never hand-rolled:
`[:fermix, :skill_curation, :run_start]` (`stage: :cycle | :create`,
`trigger`), `run_complete` (counts only: `messages_scanned`,
`checkpoints_included`, `messages_dropped_caps`, `candidates`, `dropped_*`,
`deferred`, `proposals_new|update|archive`, `delivery_status`, …), and
`run_error` (`reason_kind`). The miner/drafter provider calls ride
`Providers.Telemetry.emit_call/3` with the run's session id.
`Trace.TelemetryHandler` records all four events as `agent_event` rows;
`FermixOpik.Aggregation` opens/closes the root (`infer_kind` tags
`skill_curation:` prefixes `:skill_curation`) and its `run_complete` clause is
the count-field allowlist. The fourth event,
`[:fermix, :skill_curation, :proposal_actioned]` (`action:
approve|deny|unpark|expire`, `kind`, `age_ms`), fires when the owner acts —
typically days after the cycle trace shipped — so the exporter renders it as
its own self-closing `skillcur:<action>` trace (the plugin-dist shape), never
a child span.

## Outbound MCP client lifecycle

A remote MCP **client** starts, discovers tools, drifts, reconnects, refuses a
call, loses its owner, and tears down — all before or outside any tool
invocation, so none of it can ride `[:fermix, :tool, :exec]`. Every one of those
phases emits `[:fermix, :mcp_client, :lifecycle]` through
`FermixCore.Capabilities.MCP.Telemetry.emit_lifecycle/5` (phase, source-qualified
server identity, optional plugin, result/`error_class`, attempt +
`duration_ms`) — never hand-roll the event. The `mcp_client` root names the side
Fermix is on: the client of a server it connects to. One stable name carries all
eight phases; a `[:fermix, :mcp_client, <phase>]` tail would never be delivered.

The emitter **accepts no free-form metadata map**. Its metadata is an explicit
allowlist of constructed keys (`source_id`, `plugin`, `phase`, `result`,
`error_class`, `attempt`, plus correlation), because a remote client holds
exactly what must never reach a trace: the bearer credential and authorization
headers, the MCP session ID, the workspace ID, the endpoint URL, discovered
schemas, tool arguments, and response bodies. `error_class` is *derived* from the
`{:error, reason}` — an atom, or a tagged tuple's atom head; anything else
(a message body, where a URL or token would hide) flattens to `"unclassified"`.
`source_id` is serialized to a stable string (`"plugin:acme"`, `"operator:fs"`):
a tuple raises on the daemon wire path and only `inspect`s into JSONL.

Routing splits on **whether a turn exists**, not on a retry:
`initialize`/`discover`/`ready`/`owner_down`/`teardown` happen at boot/teardown
with no session, so `Trace.TelemetryHandler` records them as
`mcp_client_lifecycle` `agent_event` rows and the Opik exporter renders each as
its own self-closing `mcp_client:<phase>` trace (the `[:fermix, :plugin, :dist]`
shape). `security_block`/`drift`/`reconnect` can fire mid-turn, so they nest as
child spans via `Mapper.mcp_client_span/3` when the caller passed its turn
`session_id`, and self-close when it did not. Nesting a boot phase would either
drop it (nil session) or mint a phantom root that `infer_kind/1` mislabels
`:subagent` — the orphan span this split exists to prevent.

The same module owns `[:fermix, :capability, :mcp_name_collision]`
(`emit_collision/4`), fired when two `{server, tool}` pairs sanitize to one
agent-facing name. It records as an `agent_event` row; it is not exported to
Opik.

## Reminder lifecycle (temporal events)

A reminder **delivery** is deterministic — no `AgentLoop`, no provider call, no
session — so its lifecycle cannot ride any agent-run family. Every transition
emits the single stable name `[:fermix, :reminder, :lifecycle]` through
`FermixCore.Temporal.Telemetry` — never hand-rolled, and never a
`[:fermix, :reminder, <phase>]` tail of its own (exact-name binding would drop
it). Nothing trails a delivered reminder, so the reminder family has no run
kind. The lifecycle emitter enforces a fixed metadata allowlist: `phase`
(`materialized | claimed | delivered | retry_scheduled | failed | expired |
superseded | cancelled | event_completed | scheduler_error`),
`component: "temporal_scheduler"` (the
`agent_field`, so JSONL rows name their emitter instead of `"unknown"`),
correlation ids (`event_id`, `reminder_id`, `occurrence_key`, `rule_id`),
`platform`, `attempt`, `result`, and a **derived** `error_class` (atom, tagged
tuple's head, else `"unclassified"` — raw reasons/bodies never pass through).
Measurements: `duration_ms` only where work occurred (the channel attempt),
`count: 1` otherwise. Reminder text is attached only behind the shared content
gate. `Trace.TelemetryHandler` records it as a `reminder_lifecycle`
`agent_event` row; `FermixOpik.Aggregation` renders each event as its own
self-closing `reminder:<phase>` trace correlated by `event_id`/`reminder_id`
(the plugin-dist shape — no session, so nesting would mint a phantom root).
`TraceFile.normalize_agent_event/2` is deliberately not extended (the
harness/plugin-dist/MCP-client precedent): `mix opik.replay` skips reminder
rows. The event tools themselves (`event_store`, `event_list`, `event_update`,
`event_remove`) are ordinary built-ins riding `[:fermix, :tool, :exec]` with
`input:` passed explicitly.

A reminder for "this computer" that comes due on an Always On server (M99
§10.1) keeps this one family on the server: its attempt is one
`[:fermix, :reminder, :lifecycle]` row with `platform: "computer"`, whatever
`Native.Notifications.Computers` did to show it, and no new event name. The
fan-out asks each connected computer with one invocation of the
`notifications` capability (`post`), each a `Computers.call/6` from the rail's
own send process: no model call, so no `[:fermix, :tool, :exec]` row on the
server, and the computer's own trace holds each as a computer-invocation run
(below), its `parent_session` the reminder's (`reminder-<reminder id>`). A
retry carries the reminder's `proactive_key`, so a computer that already
showed it answers `before` and its run closes `:complete`.

## Open loop check-ins

An open loop (M78, M83) is something in the owner's own life they would want
followed up: something to do by a date, or something they are waiting on or
going through, asked about afterwards. The scheduler decides when one is due,
and a **check-in** is the one
isolated run that may speak about it. A check-in calls `AgentLoop.run/1`, so it
is a **run kind**, and it is always a **root**:
`FermixCore.OpenLoops.Telemetry.correlation/2` mints
`session_id = "open_loop_<id>_<touch>"` (`touch` is the touch the run would
make, the row's `touches + 1`) and `agent: "open_loop:<id>"`, and the run's loop
context takes both from it, so its provider and tool spans correlate with the
bookends by construction. There is no `parent_session`: the scheduler spawned
the run, not another run, and the turn that captured the loop closed days
before. A retry after a timeout or an error keeps its touch, and so its session
id.

Every emission goes through `FermixCore.OpenLoops.Telemetry` — never
hand-rolled. The bookends are `[:fermix, :open_loop, :checkin, :start |
:complete | :error]`, with shared metadata `agent`, `session_id`,
`open_loop_id`, `touch` and `component: "open_loop_checkin"`. `start`
(`count: 1`) adds `rung` (`1 | 2`), `horizon_class` (`long | medium | short |
imminent | after`; `after` is something waited on or gone through), `active_hours` (the `HH:MM-HH:MM` hours the run was admitted under,
snapshotted) and `max_duration_ms`, the run's watchdog and the exporter's sweep
floor. `complete` (`duration_ms`) adds `outcome`: `spoke | silent | later |
closed | empty | delivery_failed`, each a run that finished. `error` (`duration_ms`)
adds `status` (`timeout | error`) and `error`, a string (a binary as it is, any
other term inspected). The message a `spoke` run sent rides as `output`, shaped
by `Telemetry.preview/1`, only when `capture_content?/0` is on. The delivery
destination reaches no field: no function in the emitter accepts one.

Two point events have no run behind them, so they are sessionless, as the
reminder rail's pre-run skips are. `[:fermix, :open_loop, :skipped]`
(`count: 1`) is the scheduler declining to start a check-in: `open_loop_id`
(absent when the skip concerns no single loop), `reason` (`disabled | budget |
active_hours | no_target | max_children | closed_meanwhile`) and
`component: "open_loop_scheduler"`, and never a `session_id`.
`[:fermix, :open_loop, :settled]` (`count: 1`) is a loop's state moving:
`open_loop_id`, `from` (the live state the write left: `open | due | asked`),
`to`, `answer` (`done | plan | not_yet | stop | drop | asked | moved | reach`,
absent when no answer caused the move; `moved` is a dated loop's date moving
and `reach` the owner changing how it may be raised, each re-arming the loop), `by` (`main_agent | checkin | scheduler`; every expiry
is `scheduler`) and `component: "open_loops"`, plus the settling turn's
`session_id` only when the caller has one. That is the whole allowlist. The
emitter checks every word against its closed set and raises on anything else
rather than emit a word no consumer knows, and drops nils rather than emit
them.

`Trace.TelemetryHandler` registers all five as `agent_event` rows:
`open_loop_checkin_start`, `_complete` and `_error` keyed on `agent`,
`open_loop_skipped` and `open_loop_settled` keyed on `component`. `FermixOpik`
binds all five. The bookends open and close a root of kind `:open_loop_checkin`
(`infer_kind("open_loop_" <> _)`, so a closer arriving without its opener does
not read as a `:subagent` phantom root), named by the agent with the session id
as its fallback, unthreaded, and swept by `max_duration_ms`. `complete` closes
it with status `ok` and the outcome in its metadata; `error` closes it with its
`status` word and the error as its output. The root's metadata is the allowlist
`component`, `open_loop_id`, `touch`, `rung`, `horizon_class`, `active_hours`,
`outcome`. Because a retry reuses its session id inside the closed-session
tombstone window, the opener lifts that session's tombstone: an opener is a new
run, never a late span of the one that shipped. `skipped` and `settled` render
as self-closing `open_loop:<reason>` and `open_loop:settled` traces tagged
`open_loop`, correlated by `open_loop_id`; a settlement's `session_id` is
metadata there, never a parent, because the settling turn may already have
shipped. `TraceFile.normalize_agent_event/2` is deliberately not extended (the
reminder precedent): `mix opik.replay` skips open-loop rows. The main agent's
loop tools and the check-in's `open_loop_respond` are ordinary built-ins riding
`[:fermix, :tool, :exec]` through `Tools.Telemetry.exec/5`. A refused
`open_loop_note`, `open_loop_update`, `open_loop_list` or `open_loop_respond`
call's event carries `error_code`, the refusal's tag
(`OpenLoops.Registry.error_tag/1`: a failure-mode tag, or the gate's `disabled`,
`not_attended`, `not_readable` or `not_checkin`), and `error_summary`, the
sentence the model received, which holds no owner words, so it exports as an
errored span.

`[:fermix, :open_loop, :fault]` (`count: 1`) is the third sessionless point
event, the open-loop counterpart of the reminder rail's `scheduler_error`
phase: `OpenLoops.Scheduler` logs and traces every failed step through
`OpenLoops.Telemetry.fault/3`. Its metadata is `stage` (`scan | claim | release
| timer | start_checkin | sweep`; a read needed to weigh a due loop is `scan`,
and a dead run's claim that could not be recovered is `release`),
`open_loop_id` (absent when the fault concerns no single loop),
`component: "open_loop_scheduler"` and `error_class`, derived exactly as the
reminder emitter derives it (an atom, a tagged tuple's atom head, else
`unclassified`); the reason itself stays in the log line. A full supervisor
stays the `max_children` skip. It is the trace row `open_loop_fault`, keyed on
`component`, and in `FermixOpik` a self-closing `open_loop:fault` trace tagged
`open_loop` carrying `stage`, `open_loop_id` and `error_class`; both consumers
bind it beside the five above.

`[:fermix, :open_loop, :reaction]` is the fourth sessionless point event: a
follow-up's outcome recorded (M83 §07). Code keeps one record per follow-up
Fermix made (rung 1, a due loop raised in conversation and recorded as asked,
never on a voice call, whose spoken reply cannot be captured; rung 2, a check-in
message confirmed sent) and takes the owner's next message
in that conversation within a day as the reply; a follow-up still unanswered a
day on is marked when the record is next read. `OpenLoops.Reactions` emits
each outcome once through `OpenLoops.Telemetry.reaction/5`. Its metadata is
`open_loop_id`, `rung` (`1 | 2`), `outcome` (`replied | no_reply`),
`component: "open_loops"`, and the observing turn's `session_id` only when the
caller has one (the owner's turn that replied; the turn or check-in run whose
read found the silence). Measurements are `count: 1`, plus `reply_after_ms`,
the delay from the follow-up to the reply, on `replied` only. Neither what
Fermix said nor what the owner replied reaches any field. It is the trace row
`open_loop_reaction`, keyed on `component`, and in `FermixOpik` a self-closing
`open_loop:reaction` trace tagged `open_loop` carrying `open_loop_id`, `rung`,
`outcome`, `component`, `reply_after_ms` (from the measurements) and the
`session_id` as metadata, never a parent; both consumers bind it beside the
six above.

## Cues: lifecycle, sources, filter calls and cue runs

A cue is an item an outside source sent (a feed entry, a stream event, a local
push). A watcher with no filter that listens to the source gets a delivery of
it, and a filtering watcher one only when its words to listen for match; a
filter call may pass or drop the delivery, and a cue run (a job run with
`trigger: "cue"`) settles it. A stream's item is judged before it is stored,
and only a pass becomes a cue (M60_CUE_INTAKE_AT_SCALE.md): what it does not
store, it counts. Items and deliveries move through two stable
event names, both emitted only through `FermixCore.Cues.Telemetry` — never
hand-rolled, and never a `[:fermix, :cue, <phase>]` tail of their own
(exact-name binding would drop it, the reminder lifecycle's rule):

- `[:fermix, :cue, :lifecycle]`, `Cues.Telemetry.lifecycle(phase,
  measurements, metadata)`: one event per item or delivery transition.
- `[:fermix, :cue, :source]`, `Cues.Telemetry.source(phase, metadata)`: one
  event per source worker transition.

**Ids and counts only.** A cue carries an outside party's text, so both
emitters build their metadata from a fixed allowlist and raise on any other key;
there is no pass-through map a caller could put text into. Lifecycle metadata
may hold the ids `source_ref`, `cue_id`, `delivery_id`, `watcher_id`, `gap_id`,
`job_id`, `run_id`, `filter_call_id`, `mandate_call_id`, `proposal_id`,
`session_id`, `parent_session`; the labels `reason`, `outcome`, `state`,
`decision`, `validator`, `mandate`, `tool`, `provider`, `model`, `kind`,
`status` (an atom, or a string of at most 128 bytes); the counts `attempt` and
`count`; `result` (`:ok | {:ok, _} | :error | {:error, _}`), which reaches the
event only as its tag plus a **derived** `error_class` (the reason's atom, a
tagged tuple's atom head, else `"unclassified"`); and one content key,
`content`, dropped unless `FermixCore.Telemetry.capture_content?/0` is on (today
only a filter decision's reason, on `passed` and `dropped`). The emitter adds
`phase` and `component: "cues"`. Measurements are non-negative integers among
`count`, `accept_ms` (receipt to commit, on `accepted`), `queue_ms` (receipt to
the task's claim, on `claimed`) and `duration_ms`; none given means
`%{count: 1}`. An event names one delivery (`delivery_id`); there is no
`cue_count`. The counted phases are the exception: one event names a source or
a watcher and carries how many items its `count` stands for.

**A phase's class is its session**, and the emitter enforces it:

| Class | Phases | `session_id` |
|---|---|---|
| sessionless | `accepted`, `duplicate`, `conflict`, `stale`, `rejected`, `rate_limited`, `over_budget`, `routed`, `gap`, `expired`, `unmatched`, `overflow`, `write_failed`, `ingest_error`, `sweep_error` | refused (raises) |
| filter-scoped | `passed`, `dropped`, `filter_retry`, `filter_held`, `filter_failed` | the filter call's; optional |
| run-scoped | `claimed`, `settled`, `retry`, `exhausted` | the cue run's; required |
| proposal-scoped | `proposed`, `confirmed`, `denied`, `proposal_expired`, `proposal_refused` | the proposing run's; required |

Who emits what:

- **Accept and route** (`Cues.Ingest`, for feeds, webhooks and local push;
  one event per item after the transaction commits): `accepted` (`cue_id`,
  `accept_ms`), or what happened
  instead: `duplicate` (seen before), `conflict` (same identity, different content),
  `stale` (older than the 7-day horizon), `rejected` (it failed validation),
  `rate_limited`, `over_budget`. Then `routed` per delivery created
  (`delivery_id`, `watcher_id`, `state` `pending` or `passed`; a filtering
  watcher gets one only when its words matched), and for a
  watcher with no filter `passed` at once, with no session and
  `reason: "no filter"` (no filter call exists for it). A delivery evicted from
  a full inbox is `expired` with `reason: "inbox_full"`. A refusal at the HTTP
  door (401, 413, 429, …) emits nothing: it is counted in
  `cue_sources.reject_counts`. A watcher switched to no filter passes what
  waited for its filter in the switch's transaction, and `Cues.Watchers` then
  emits the same sessionless `passed` (`reason: "no filter"`, `cue_id`,
  `source_ref`) for each.
- **Counted phases** (a stream's items, which are not stored): what is not
  stored is counted in memory (`Cues.Counts`) and written to `cue_counts`
  every 10 s as the hour's totals, and each such flush emits one event per
  phase that grew, with no session and no item id, its measurement `count`
  the items since the last flush. Per source, from `Cues.Source.Stream`
  (`source_ref`): `unmatched` (no watcher's words matched), `rate_limited`,
  `over_budget` (the daily budget), `rejected` (it failed validation) and
  `stale`. Per watcher, from `Cues.LiveFilters` (`watcher_id`): `overflow` (its
  live queue was full), `over_budget` (its filter budget was spent),
  `dropped`, `filter_failed` (three content failures) and `write_failed` (a
  pass whose write kept failing). The `received`, `offered` and `passed` counts
  are rows only; a pass keeps its own events (below). A withheld live pass
  (below) is counted as `offered` and nothing else, so a watcher's `offered`
  can exceed the sum of its other counts.
- **Gaps and expiry**: `gap` (`gap_id`, `reason`, measurement `count`) when
  ingest, the sweeper or a watcher's removal opens or extends a gap; `expired`
  with `reason: "lifetime"` from `Cues.Sweeper`, `"watcher_removed"` from
  `Cues.Watchers` when a watcher is removed, and `"source_removed"` from
  `Cues.Watchers` when a change takes a source off a watcher: one per `pending`
  or `filtering` delivery from that source (`cue_id`, `source_ref`), with no
  `gap`, since the owner chose it.
- **Errors**: `ingest_error` (an ingest transaction, a source worker's Repo
  call, or `Cues.SourceManager`'s write of a crashed-out source's `stopped`
  status, failed or did not answer in time; `result`) and `sweep_error`, whose
  `reason` names the step that failed: a retention step of `Cues.Sweeper`
  (`expire_lifetime`, `drop_payloads`, …, `prune_counts`), the filter
  dispatcher's `filter_reset`, `filter_claim` or `filter_reclaim` (its sweep's
  reclaim of `filtering` rows no task holds), the live dispatcher's
  `live_counts` (its count flush),
  or cue admission's `cue_claim` (the candidate scan, or one
  job's claim with its `job_id`) or `cue_settle` (a cue run's settle, with its
  `job_id` and `run_id`). Every
  `{:error, reason}` from ingest, a sweep, the dispatcher or admission is traced
  before it is returned or logged (the reminders' `scheduler_error` precedent).
  A stored row that cannot be read back (`{:error, {:corrupt, table, detail}}`,
  for instance a `cue_sources` row) reads `error_class: "corrupt"`.
- **Filter calls** (`Cues.Filters`, after the call's result is written and
  before its closer, each with the call's `session_id`, `filter_call_id`,
  `watcher_id`, `delivery_id`, `cue_id`, `source_ref`, `job_id`, `attempt`):
  `passed` or `dropped` (`decision`, the reason in `content`); `filter_retry`
  (a provider failure before the hold, a content failure with retries left, or
  a call stopped with its supervisor, `reason: "aborted"`); `filter_held` (the
  third provider failure in a row, and each after it); `filter_failed` (the
  third content failure: the delivery is exhausted). A failure adds `reason`
  (`provider_failure | content_failure | aborted`), `kind` (the failure's typed
  kind) and `result: {:error, kind}`. A pass whose watcher was paused while
  the call ran is withheld: the delivery goes back to `pending` and no phase
  is emitted, though the closer still reads the pass. A call whose delivery a
  source change expired (`source_removed`, above) is refused at its settle as
  stale: no phase, and its closer is `run_error` with `status: "stale"`. A
  live call (`Cues.LiveFilters`, a stream's item) emits only a pass per item:
  `passed` once its cue and delivery are written, with the call's
  `session_id`, `filter_call_id`, `watcher_id`, `delivery_id` (absent when the
  watcher already had this item), `cue_id`, `source_ref`, `decision` and the
  reason in `content`, then `expired` and `gap` for a delivery its write
  evicted from a full inbox. A pass onto a stored item of other content writes
  no delivery and emits, as accept does, `conflict` (`cue_id`, `source_ref`,
  `watcher_id`, no session) and its `identity_conflict` `gap` instead. A live
  pass whose watcher was paused, or no longer listens to the item's source,
  when its write runs is withheld: no cue, no delivery, only the call's ledger
  row, and no phase (the closer still reads the pass). Its drops and failures
  are counted (above).
- **Cue runs** (`Jobs.CueAdmission`, each with the run's `session_id`,
  `job_id`, `run_id`, `delivery_id`, `watcher_id`, `source_ref`, `state`,
  `attempt`): `claimed` when the scheduler's claim commits (`queue_ms`), then
  one of `settled` (the delivery is acked), `retry` (back to `passed` for
  another attempt) or `exhausted`, from the runner's settle or, for a reaped or
  crashed run, the scheduler's; these add `outcome` and `reason`
  (`ignored | acted | provider_failure | run_failure | reaped`). A settle that
  finds its delivery no longer held by the run emits nothing (it is logged).
- **Proposals** (`Cues.Proposals`, each with the proposing run's `session_id`,
  `proposal_id`, `mandate_call_id`, `job_id`, `run_id`, `delivery_id`,
  `watcher_id`, `mandate`, `tool` and `state`): `proposed` once an approve-mode
  mandate call's proposal is stored and waits for the owner (sent to the
  owner's chat when there is one, and offered to every app surface),
  `confirmed` or `denied` on the owner's answer, with `kind` naming the surface
  it came from (`telegram`, `signal`, `whatsapp` or `imessage` for `/confirm`
  and `/deny` in the owner's chat; `companion`, `mobile` or `management` for an
  answer from one of the owner's devices, `Cues.Proposals.decide/4`),
  `proposal_expired` from the sweeper, and `proposal_refused` with
  `reason: "unreachable"` (the chat's message could not be sent and no app can
  show the proposal) or `"recheck"` (at the owner's yes the mandate's switches,
  pins or validator no longer allowed the call). Every phase keeps the
  proposing run's `session_id`, whichever surface answered; no surface adds an
  event name. The confirmed call itself is its executor's own
  `[:fermix, :tool, :exec]` (see "Access-gate labels").

`[:fermix, :cue, :source]` metadata needs `source_ref` and may hold `kind`
(`feed | stream`), `status`, `reason`, `attempt`, `result` (tag plus derived
`error_class`) and `content` (a stream service's own error message, at most 512
bytes with control characters removed, kept only when content capture is on);
`count` and `skipped` become its measurements. Phases:
`connect` and `reconnect` (a feed's first good poll, and its first after a
failure, with `skipped`, the items it skipped as older than the receipt
horizon; a stream's handshake), `disconnect` (`attempt`, `reason`, `result`;
`reason: :service_error` when a stream with no preset closed on its service's
error, with that error as `content`), `auth_failure` (a stream's refused
handshake), `budget` (the daily budget is spent), `gap` (`reason` is the gap's,
`count`) and `stopped` (a worker that gave up: `reason: :refused` after a
stream's eighth connection in a row ended on its service's error, with the last
as `content`; `reason: :read_limit` for a feed larger than Fermix reads; or
`reason: "crashed"` from `Cues.SourceManager` after a worker's
fifth crash in an hour). Emitted by the feed and stream workers (`Cues.Source.Feed`,
`Cues.Source.Stream`, through `Cues.Source.Worker.trace/3`) and by
`Cues.SourceManager`.

`Trace.TelemetryHandler` records the two events as `cue_lifecycle` and
`cue_source` `agent_event` rows (agent field `component`, so every row reads
`cues`).

**Opik.** `FermixOpik.Reporter` binds `[:fermix, :cue, :lifecycle]`, and
`Aggregation` places each phase by its session id alone:
- no session (every sessionless phase, and a filterless watcher's `passed`): its
  own self-closing `cue:<phase>` trace (tag `cue`), built like a reminder's and
  never tracked in state;
- the session of a filter call or a cue run that is still open: a `cue:<phase>`
  child span of that run, so a filter decision sits in the `cue_filter_` trace
  beside its model call, and a claim, settle or proposal in the run's trace;
- `claimed` is traced by the scheduler before the runner exists, so it opens
  the run's root itself; the job's `run_start` then adopts that root (its name,
  metadata, thread and sweep floor) as if it had created it;
- any other session, shipped or never seen (a proposal confirmed hours after
  its run's trace shipped, a crashed run reaped later): its own self-closing
  `cue:<phase>` trace that keeps the `session_id` in its metadata, so it is
  found beside the run's trace instead of being dropped at the closed-session
  tombstone or opening a phantom root.

The span and trace metadata is the emitter's allowlist, labels as strings, plus
the measurements. The exporter does not bind `[:fermix, :cue, :source]`: no
source transition has a session to nest under (the channel transport
precedent), so source traces are read from the JSONL stream.
`TraceFile.normalize_agent_event/2` is not extended for either event (the
reminder precedent): `mix opik.replay` skips cue rows.

### Filter calls (a run kind with one model call)

A filter call is one bounded model call deciding one delivery for one watcher,
in the shape of a Live call's gist. `Cues.Filters` mints its session id (and
`Cues.LiveFilters` a live call's, for a stream's item),
`cue_filter_<watcher_id>_<YYYYMMDD_HHMMSS>_<6 hex>` (UTC claim time; the
watcher id keeps its `cwt_` prefix), with **no** `parent_session`: no turn asked
for it, so it is always a root. Its bookends go through
`FermixCore.Cues.Filter.Telemetry` — never hand-rolled:
`[:fermix, :cue_filter, :run_start]` (`%{count: 1}`) as the call goes out, and
one closer after the result is written, `[:fermix, :cue_filter, :run_complete]`
or `[:fermix, :cue_filter, :run_error]` (`%{count: 1, duration_ms}`). Shared
metadata: `agent: "cue_filter"`, `session_id`, `filter_call_id`, `watcher_id`,
`delivery_id`, `cue_id`, `source_ref`, `attempt`, and `provider`/`model` only
when the Cues filter model is set (the main model otherwise). A live call's
bookends add `live: true` and carry no `delivery_id` or `cue_id` until a pass
wrote them: only the closer after a pass has them. `run_complete` adds `status: "ok"` and
`decision: "pass" | "drop"`; `run_error` adds `status` (`provider_failure`,
`content_failure`, `aborted`, `stale` when the delivery had moved on before the
write, `settle_failed` when the write itself failed) and `error_kind`, the
failure's typed kind, never a message. The cue's text, the decision's reason and
the hint never reach a bookend. The model call is the adapter's own
`[:fermix, :provider, :call]` through `Providers.Telemetry.emit_call/3`, with
`agent: "cue_filter"` and the call's `session_id`; failover events carry
`agent: "cue_filter"`, `surface: :cue_filter` and the same `session_id`, so a
failover nests in the call's trace beside its model call. `Trace.TelemetryHandler`
records the bookends as `cue_filter_run_start`, `cue_filter_run_complete` and
`cue_filter_run_error` `agent_event` rows. `FermixOpik` binds them
(`kind: :cue_filter`, `infer_kind("cue_filter_" <> _)`, the trace named by the
session id); the closer's metadata adds `decision`, `status`, `error_kind` and
`duration_ms`, and a `run_error` carries `error_info` `CueFilterError` with the
kind. A watcher with no filter makes no filter call and has no filter session.

### Cue runs

A cue run is a scheduled-job run (`FermixCore.Jobs.Telemetry`, the
`[:fermix, :job, :run_start | :run_complete | :run_error]` bookends). Every job
run's session id is `cron_<job_id>_<YYYYMMDD_HHMMSS>_<6 lowercase hex>` (UTC
claim time), scheduled, manual and cue runs alike: the random suffix keeps two
runs started in one second apart, and the `cron_` prefix is kept, so
`fermix_opik`'s `infer_kind`, `Meetings.Session`'s origin and every other prefix
check read a cue run as a scheduled one. The bookends carry `trigger`
(`"schedule"`, `"manual"`, `"retry"`, `"cue"` or `"watcher"`) on every run, and on a cue run also
`watcher_id` (which the runner puts on the run map it passes, since the run row
does not hold it) and `delivery_id` (the row's `cue_delivery_id`, the
`cue_deliveries.id` the run held). A watcher's follow-up run (`trigger:
"watcher"`) carries `watcher_id` too, with `cue_id` (the cue that set it off)
and `trigger_id` (its trigger); none of the four is on any other run. The
runner puts `watcher_id`, `cue_id` and `trigger_id` on the run map, so they are
on the bookends it emits only: a `run_error` the Scheduler emits for a dead
runner reads the run row, so for a follow-up run it carries `trigger` alone.
The Scheduler emits no `run_error` for a dead cue run: it settles that run
through `CueAdmission.settle/3`, whose `retry` or `exhausted` lifecycle event
(reason `reaped`) carries `delivery_id` and `watcher_id`. The Opik
run trace's metadata carries `trigger`, `watcher_id`, `delivery_id`, `cue_id`
and `trigger_id`, and `mix opik.replay` keeps them. A cue run's tools are
ordinary `[:fermix, :tool, :exec]` events under the run's session, one per model call:
the gate labels each call it decides, a mandate call with a `mandate_*` label,
a refused read tool `refused_reader_writes` or a `mandate_*` label, a call
outside the run's tools `refused_cue_surface`, an access-sensitive one outside
its mandate `refused_cue_run` (see "Access-gate labels").

### Scheduled job retries

A scheduled run's `run_error` `error` is Fermix's sentence for its failure's
kind (`Jobs.Failure.sentence/2`, one per kind on the closed list, a limit in
minutes), or for a failure Fermix has no sentence for (`:other`) its own text;
the term itself is the run's artifact's detail, never a field here.

A failed scheduled run is run again quietly when it failed before its first
tool on a failure waiting can clear (M106 §5.3), and its
`[:fermix, :job, :run_error]` bookend says what became of it:
`retry_disposition` (`"none"`, `"retry"` or `"exhausted"`), `retry_attempts`
(its place in the job's run of retried failures, 0 for `"none"`) and, for a
retry with a time, `retry_at` (ISO 8601). A cue run's `run_error` carries none
of the three. A run the Scheduler settles because its runner died or was never
found (a monitored crash, a reap) has a `run_error` of its own, emitted by
`Jobs.Scheduler` through `Jobs.Telemetry` with the same three fields. A retry's
run is an ordinary job run whose bookends carry `trigger: "retry"`. The Opik
run trace's metadata and `mix opik.replay` keep all three retry fields.

What became of a scheduled run's failure is also one line in the engine log,
written beside the event by `Jobs.Telemetry.run_error/5` from its settlement
(`run_line/3`): `Scheduled job <job_id> run <run_id> failed (<failure_kind>);`
then a quiet retry set (`quiet retry <n> runs at <time>`, to the second in
UTC, or `is the job's next run`), its quiet retries used up (`after <n>
failed runs in a row`, a `warning`), the owner not told because a heal for the
same failure closed lately (`heal: "quiet"`), or no heal opened because the
job was not set up by the owner (`heal: "out_of_scope"`), two of them in the
same line when both hold; `info` otherwise. A failure a heal opened, joined
or concluded is said by the heal's own line, so it adds none here, but for
quiet retries used up: that is said here, and the heal's `opened`, `joined`
or `verdict` line follows, the two saying different things. An ok run whose
tool never worked (M106 §6) has no `run_error`; when it is kept quiet,
`heal_settled/3` writes its one line, `Scheduled job <job_id> run <run_id>
ended ok without working (tool_never_succeeded); the owner is not told: ...`.
The words "quiet retry" keep it apart from the Runner's in-run transient
retries, which log `retry <n>/<max>`. Never the run's `error`.

### Scheduled job heals

A failure that is not retried goes to a heal (M106 §5.4), and the run's
`run_error` says what became of it: `heal` (`"none"` for a retried failure,
`"opened"`, `"joined"`, `"verdict"` for a failure that concludes a watching
heal a second time (§5.9), `"quiet"` or `"out_of_scope"`, a guest's job) and,
for one opened, joined or concluded, `heal_id`. A cue run's carries neither.

The heal itself has one point event, `[:fermix, :job, :heal]` (`count: 1`),
emitted only through `Jobs.Telemetry.heal/2` and `heal_settled/3`, with a
`phase`:

| phase | emitted by | when |
|---|---|---|
| `opened`, `joined` | the runner or the Scheduler's crash settle (`heal_settled/3`) | the settle took the failure, or an ok run whose tool never succeeded in it nor in the job's two runs before it (M106 §6, `failure_kind: "tool_never_succeeded"`) |
| `verdict` | the same | a failure, or such an ok run, joined a `watching` heal, which is open again for its second message |
| `closed` | the same, `outcome: "healed"` | an ok run closed the heal |
| `closed` | `Jobs.Scheduler`'s reconcile pass, `outcome: "expired"` | the heal waited, or watched, 7 days |
| `closed` | `Jobs.Registry`, `outcome: "superseded"` | an owner's edit, pause or resume moved the job's definition while a proposal waited, and its own write closed the proposal |
| `answered` | `Jobs.HealAnswer`, `decision: "propose"`, `answer` (`apply` or `leave`), `applied`, `platform` | the owner's answer to a waiting proposal, on its card (`Jobs.HealCard`, from the chat the card went to, by token, tap or bare command), was recorded: `applied` true when the change was written with the heal's move to watching, false for a leave or for an apply to a job no longer the version the change was drawn for; `platform` is the kind of surface it came from (the first part of the heal's `decided_from`, such as `telegram` or `cli`, or `companion` for an answer typed in the Fermix app, on the Mac chat or a paired phone alike, M106 §8), never a chat or a user |
| `closed` | `Jobs.HealAnswer`, `outcome: "skipped"` or `"superseded"` | the answer just recorded closed the heal: a leave, or an apply to a job that moved on |
| `decided` | `Jobs.HealRun` | its diagnosis's decision, as code carries it out, was recorded |
| `delivered` | `Jobs.HealRun` | the one message was sent and marked; its `platform` is the inbox's, `companion` for the Fermix app, where a proposal's message is a row and its card an approval card beside it (M106 §8). With `outcome: "healed"`, the line that follows a message a clean run overtook (HEAL-2): the message (in the app, its row at least) went out, the run then could not conclude it (its mark was refused, for a lost lease or by the store, or in the app its card was stopped after its row and the lease then found lost), and the heal was found closed `healed` by a clean run, so one line saying what that run proved was sent, once, to the inbox the heal holds, under `job_heal:<id>:recovered`: for a job's heal that the job has since run without an error, or with its tool working; for a provider's that the provider has since answered; for a plugin's that it has since worked, its tool having worked in a job's run. Its `conclusion` is that of the message it follows, and its log line names it as the line after a clean run |
| `delivery_failed` | `Jobs.HealRun`, or `Jobs.Scheduler` through `HealRun.count_ended_run/3` at a heal run's abnormal end (a raise, an exit, a kill), `dead_letter` true or false | a send failed, the run ended before its send (a step that returned an error, counted by the run; or an abnormal end, counted by the Scheduler under the lease that run held: each with `attempts`, a dead letter at the cap or a day on), or no inbox; an end before the send whose lease was lost (refused by a write, or found by the read before a send: a heal a clean run closed, which then sends nothing), whose card's send was concluded or whose job was removed counts nothing and carries no `attempts`. With `outcome: "healed"` (`dead_letter` false, no `attempts`), the line a `delivered` with that outcome would be could not be sent: it has one attempt, and nothing sends it again |
| `closed` | `Jobs.HealRun`, `outcome: "still_failing"` | the verdict's message was sent or dead-lettered |
| `rerun` | `Jobs.HealRun`, or `Jobs.Scheduler` through `HealRun.settle_rerun/3` for a concluded rerun whose heal run ended before recording what came of it (the Scheduler asks, or records the run of the job created since the heal's `rerun_at` as `started`), `rerun_outcome`, with `run_id` the run started or `error` | the rerun's one run was asked for: `started`, `running` (a run already held the job), `refused` (no run will come: the Scheduler answered that the job cannot run now, no Scheduler was there to ask, or the check before the ask stopped it, its `error` then `{:not_asked, _}`; the heal waits on the owner) or `unanswered` (a run may still come: the call ran out of time, the Scheduler stopped while it held it, or its reply could not tell, such as a store timeout under the claim; the heal keeps watching) |

Every event carries `heal_id` and `agent` (`"scheduled:<job_id>"`, or
`"job_heal"` for a provider's or a plugin's heal with no run behind the event), and whichever
of `job_id`, `run_id`, `subject_kind`, `subject_id`, `failure_kind`, `outcome`,
`attempts`, `dead_letter`, `platform`, `error` (bounded to 500 characters),
`conclusion` (`first` or `verdict`), `decision` (what code carried out:
`rerun`, `raise_limit`, `pause`, `propose`, `tell` or `none`), `requested`
(what the heal run asked), `refusal` (why a check did not carry the request
out as asked: `not_upward`, `past_ceiling`, `not_runnable`, `not_running`,
`consent_required`, `watcher_unreadable`, `invalid_change`, `move_failed`,
`job_changed` when the owner wrote the job while the diagnosis ran, whatever
value the write left, or anything else moved its definition, so its raised
limit or pause was not written, `card_too_large` when a proposal's card would
pass its bound, with its length in `error`, or `no_card_chat` when the owner's
inbox has no chat a card's answer can come from; each of the last two keeps
the proposal as `tell`), `read_outside`,
`rerun_outcome`, and on `answered` the owner's `answer` and whether the change
was `applied` the phase knows. A settle's `opened`, `joined` and
`verdict` always carry `failure_kind`, `subject_kind` (`job`, `provider` or
`plugin`) and `subject_id`. A heal's events are points, not a run:
they have no `session_id`, and its diagnosis is the run kind below. The trace
stream writes it as the `job_heal` agent event; Opik
makes each phase its own self-closing trace named `job_heal:<phase>`, tagged
`job_heal`, correlated by `heal_id` and never nested under the run, and
`mix opik.replay` reads the row back as the same event. The Opik run trace's
metadata and the replay keep `heal` and `heal_id` on a run's error.

Each phase is also one line in the engine log, written beside the event by
`Jobs.Telemetry.heal/2` from the same facts (`heal_line/2`): `Job heal
<heal_id>: ...` with only ids and Fermix's own vocabulary (`job_id`, `run_id`,
`failure_kind`, the subject, `decision`, `outcome`, `platform`, `answer` and
`applied`, a failed send's attempt), never `error`, the heal run's note or a
change's values, which can hold outside content. A job's heal is placed by
its job once; a provider's or a plugin's names its subject on every line whose
facts carry it. A `closed` with `outcome: "healed"` carries only the ok run
that closed it and that run's job, which for a provider's or a plugin's heal
is whichever job's run proved it, so the line names them as that run
(`closed as healed: job <job_id> run <run_id> ended ok`), never as the heal's
own job. The line is a `warning` for a `verdict`, a `delivery_failed` whose
attempt was not its last, and a `closed` with `outcome: "still_failing"`, and
`info` for the rest. A step its caller already logs adds no line, so no step
is two lines: a `decided` with a `refusal` (`Jobs.HealRun` warns what was
asked and what Fermix carries out), a `rerun` other than `started`
(`Jobs.HealRun` logs `running` at info, `refused` and `unanswered` as
warnings), and a `delivery_failed` that is a dead letter or counted no
attempt (a warning each in `Jobs.HealRun`). A failure has two lines in one
case only, which say different things: quiet retries used up, the run's line,
then the heal's `opened`, `joined` or `verdict`. The lines the callers keep
are theirs, not these: a refused or redirected decision's carries its
`refusal_detail`, and a dead letter's, a message never sent's, a line after
a clean run never sent's and a rerun refused or unanswered's quote the
error, each of which can hold a provider's
or a chat app's words; only the lines `Jobs.Telemetry` writes hold ids and
Fermix's vocabulary alone. Every value is said as one token, checked where it
is said: letters, digits and `_ . : @ + / -`, any other byte as `?`, at most
512 bytes, so every id Fermix makes is whole (a look's session is its job id
and 28 bytes, whole for any job whose name is under about 470 characters); a
value past that keeps its first and last 254 bytes around `...`, so a session
keeps its time and suffix. A value that is not a string, an atom or an
integer is not said. The builder is total: a phase whose fact is missing
still gets a plain line with the ids it has.

### Job heal runs

A job's heal of a kind a model could help with is diagnosed by one isolated
loop inside its heal run (M106 §5.5): a run kind of its own, always a root.
`Jobs.HealDiagnosis.session_id/2` mints `session_id =
"heal_<job_id>_<YYYYMMDD_HHMMSS>_<6 hex>"` (UTC) and the loop context takes it
with `agent: "job_heal:<job_id>"`, so its provider and tool spans correlate
with the bookends by construction; the failed run's session is its
`parent_session`, which the loop hands every span. Every emission goes
through `Jobs.Telemetry`: `[:fermix, :job, :heal_run_start]` (`count: 1`,
before the loop), then `[:fermix, :job, :heal_run_complete]` (`duration_ms`,
the loop finished) or `[:fermix, :job, :heal_run_error]` (`count: 1`,
`duration_ms`; the watchdog stopped it or it failed). All three carry `agent`,
`session_id`, `parent_session`, `heal_id`, `job_id`, `run_id` (the failed
run) and `failure_kind`; `start` adds `max_duration_ms` (the watchdog, the
exporter's sweep floor), `complete` adds `decision` (what the run asked, or
`none`), `error` adds `status` (`timeout | error`) and `error` (bounded to
500 characters). What code then made of the decision is the heal's `decided`
phase above. Each bookend is also one engine log line (`look_line/2`), with
the same token rule: `start` an `info` line naming the job, the failed run
and the `session_id`, the key to the look's trace; `complete` an `info` line
with its `duration_ms`; an `error` with `status: "timeout"` a `warning` with
how long it ran. An `error` with `status: "error"` adds none, since
`Jobs.HealDiagnosis` warns of it with its reason. The run's tools are
ordinary `[:fermix, :tool, :exec]` events through `Tools.Telemetry.exec/5`
and its model calls go through `Providers.Telemetry.emit_call/3`; a refused `job_heal_respond` call carries
`error_code` (its failure-mode tag, or `not_heal_run`) and `error_summary`.

`Trace.TelemetryHandler` registers the three as `agent_event` rows
`job_heal_run_start`, `_complete` and `_error`, keyed on `agent`. `FermixOpik`
binds all three: the opener opens a root of kind `:job_heal_run`
(`infer_kind("heal_" <> _)`, so a closer whose opener was missed is never a
`:subagent` phantom), named by its agent, threaded by its job and swept by
`max_duration_ms`; its `parent_session` is correlation metadata and never a
parent, because the failed run's trace has shipped. `complete` closes it
`ok`, `error` with its `status` word and the error as its output. The root's
metadata is `heal_id`, `job_id`, `run_id`, `parent_session`, `failure_kind`
and `decision`. `mix opik.replay` reads the three rows back as the same
events.

## Meeting notetaker runs

A meeting is a **run kind**: `FermixCore.Meetings.Session` mints
`session_id = "meeting_<id>_<ts>"` with `parent_session` = the requesting
turn's session (nil for CLI-origin), and every emission goes through
`FermixCore.Meetings.Telemetry` — never hand-rolled. Bookends are
`[:fermix, :meeting, :run_start | :run_complete | :run_error]`; every state
transition additionally emits `[:fermix, :meeting, :phase]`
(`count: 1`, `from`/`to`/`reason` as atoms-as-strings, never free text).
Shared metadata: `agent: "meeting:<id>"`, `meeting_id`, `platform`, `origin`
(`channel | cli | job`, derived at mint). `url`/`title` attach **only** behind
the content gate (a meeting URL can embed a passcode). `run_start` carries
`max_duration_ms` — the Opik exporter's sweep floor for the root; omit it and a
quiet meeting gets force-closed at the idle TTL. `Trace.TelemetryHandler`
registers all four; `FermixOpik` binds them (`kind: :meeting`,
`infer_kind("meeting_" <> _)`, phase spans via the mapper). STT rides the
provider emitter with the meeting `session_id`: chunked batch calls span
per-segment, native streams (deepgram/xai/local) emit **one** provider call per
stream lifetime at terminal (`Transcription.Support.emit_stream_call/5`) — a
stream session is *not* a run kind. Summarizer calls are ordinary llm spans
inside the meeting session. Ingress voice-note transcription stays sessionless
(pre-turn), unchanged.

## Phone call runs

A phone call (M94) is a **run kind**: `FermixCore.PhoneCalls.Telemetry` mints
`session_id = "phone_call_<call id>"` (`session_id/1`) with `parent_session` =
the requesting turn's session, which the row keeps as its `parent_session`
beside the owner request's own identity (`request_id`, `Agents.RequestIdentity`,
which is no session), and the call's own backend turns and provider calls carry
that `session_id` as theirs.
`PhoneCalls.Manager` is the single emitter of the bookends
`[:fermix, :phone_call, :run_start | :run_complete | :run_error]`, never
hand-rolled: `run_start` once, when a call is admitted and its worker started
(carrying `max_duration_ms`, the Opik sweep floor); one closer when its
terminal row is written. `run_complete` closes an `ended` call, whatever its
outcome; `run_error` closes a `failed`, `dispatch_unknown` or
`closure_unconfirmed` one, with `error` = the failure word (else the status).
Shared metadata: `agent: "phone_call:<id>"`, `call_id`, `origin_kind`
(`chat | voice`), `model`, `carrier_profile` (which names the engine:
`telnyx_credential_v1` GPT-Live, `telnyx_credential_grok_v1` Grok),
`authorization` (`direct | confirmed`) and the row's `status`; the closers add
`outcome`, `usage_state`, `failure_reason` and the vendor's own words, or on
Grok the carrier's when it refused the call (`vendor_message`, cut to
`PhoneCalls.Limits.max_record_text_bytes/0`, 500 bytes, every digit run that
reads as a phone number replaced by `[number]`), and measure `duration_ms`,
`voice_seconds`, `core_turns`, `dtmf_keys`, `cleanup_attempts` (`run_error`
adds `count: 1`). Every free text these events carry passes that one scrub
(`PhoneCalls.Telemetry`'s `scrub/1`): `vendor_message`, and `failure_reason`
and the `error` read from it, which can follow the engine's failure word with
the vendor's own (a create whose answer is unknown, a refused hang-up); the
ledger row and the owner's report keep those words whole. The
destination, the mandate and transcripts never reach these events, and no
vendor or carrier word carries either credential: everything a call's
transport hands the worker passes one scrub over the call's API key and trunk
password before any of it becomes a call's words (`PhoneCalls.SecretScrub`:
each as stored, trimmed, as printed, as JSON escapes it, percent-encoded and in
base64, in a charlist as in a string). On GPT-Live the sideband holds it as
`OpenAILive.scrubber/1`, which adds the key as OpenAI quotes it back masked,
over the create's and the hang-up's answers and every message the sideband
hands the worker during the call (an error event, a carrier failure, a
`session.closed` reason, a close frame, an event of an unknown type, raw or
not); a vendor message that refuses the key is withheld whole for the engine's
own sentence (`OpenAILive.key_refusal/2`). On Grok the bridge holds it
(`Grok.Session`), over the create's answer and every payload it sends the
worker, the carrier's words among them. `Trace.TelemetryHandler`
registers all three; `FermixOpik` binds them (`kind: :phone_call`,
`infer_kind("phone_call_" <> _)`) as a root of its own, the meeting shape:
`parent_session` is correlation metadata, never a parent, because the
requesting turn ships long before the call ends. `mix opik.replay` skips the
three rows, as it skips a meeting's.

The call's backend turns (`Agents.PhoneCallTurn`) are children of the call's
session: each carries the call's `session_id` as its own, with no
`parent_session`, and `agent: "phone_call"`, so its provider spans and tool
spans nest under the call's root as its turns, never as a root of their own;
a turn emits no `[:fermix, :agent, :message]`, which would close the trace as
a turn's end. The outcome extraction's provider call, and its one retry
after a transient provider failure, each
(`Providers.Telemetry.emit_call/3`, through the adapter) carry the same
session with `agent: "phone_call_outcome"`. On a Grok call, each response
the voice finishes is one provider call of its own (`Grok.Session`,
`XAIRealtimeClient.provider_call/4` through `Providers.Telemetry.emit_call/3`),
`provider: :xai`, `agent: "phone_call_voice"`, on the call's `session_id`
with the requesting turn's `parent_session` as correlation: the call's
root is open from `run_start`, so the span nests under it, and it carries
the vendor's own token counts and no content. The feature's three tools,
`phone_call`, `phone_call_press_keys` and `phone_call_end`, each emit exactly
one `[:fermix, :tool, :exec]` per model call under the tool's own name, held
and refused calls included (`Tools.Telemetry.exec/5`): `phone_call` on the
requesting turn's session, the two in-call controls on the call's. Their own
metadata is a word or a count, beside the access gate's label on a gated call
(`access_gate`, and `policy_enforcement` on a start the gate held or refused as
an external effect): `action` (`start | status | cancel |
invalid`), `key_count` (how many keys were asked for, never the keys),
`reason` (`done | needs_owner | cannot_proceed | voicemail | invalid`, never
the note), and on a refusal the refusal's sentence as `error`, which names no
number. No phone number, keypad key, finish note or transcript reaches any of
these events' metadata; a captured content preview follows the content policy
above.

## Live voice runs

A call on a **task engine**, one that hands every task to Fermix through the
voice bridge, is a **run kind**, and it is always a **root**. There are two
task engines, GPT Live (`openai_live`) and Grok (`xai_realtime`, M70), and they
share this run kind, its eight events and its id prefixes: `engine` and
`provider` on every event are what tell them apart. The local voice socket
mints `session_id = "voice_live:<n>"` for the call on either engine; the call's
session mints a *separate* `"voice_delegation_<n>"` for every backend turn it
delegates to, with `parent_session` = the call id. That parent link is the **only**
correlation between a call and its turns — a delegation shares no other field
with the call it came from — so it is what nests the turn's `llm`/`tool` spans
under the call's trace. The turn's own close, `[:fermix, :agent, :message]` or
`:message_error`, ends only that run inside the call's trace (its input, output
and failure land on the delegation's wrapper span) and never ships the trace:
the call's `call_stop` does, so a call is one trace however many turns it
hands off. A call opened from a turn may carry its own
`parent_session` as correlation metadata, but it never nests: the call outlives
the turn that asked for it (the meeting precedent).

A delegation keeps that `session_id` and `parent_session` whichever
conversation it runs in. Unless the call is private
(`[fermix_core.realtime] conversation = "private"`), its hand-offs run in the
chat's own conversation (M56 §4.1), so the events that name a conversation
key (the history read, the loop runtime, the queue's request events) name the
chat's, `{"companion","main",:root}`, while the message's `channel` stays
`voice`. The trace still nests under the call, because nesting follows
`parent_session` and never the conversation key. The request a hand-off
persists in the chat is marked spoken in the conversation store and reaches no
telemetry field, like every other piece of spoken content.

The phone's turns run in that same conversation (M56 D9): a phone message
carries the chat's key, so for a phone turn the events that name a
conversation key name the chat's too. The history read and the loop runtime
carry `conversation_key` `{"companion","main",:root}` beside the message's
`channel` `mobile`, and compaction's events carry that key; the queue's
request events, the conversation store's `[:fermix, :memory,
:message_persist]`, compaction's events (their `channel`/`chat_id` and the
Opik `thread_id` of a compaction's own trace) and the memory review (its
`session_id`, its `channel`/`chat_id` and the Opik `thread_id` they fill) take
their `channel` from it and read `companion`. The turn's own events keep the
message's channel (`[:fermix, :agent, :message]` and its Opik thread
`mobile:main`, the queue's enqueue, the channel's message points), so a phone
turn is still told apart there. Nothing new is emitted.

A message typed in the chat while a call in the chat is up is an ordinary
chat turn (`main-*` session, M56 §4.4): it is told the call is up and may end
with no reply. Its `[:fermix, :agent, :message]` event carries `silent`, a
boolean, `true` only when the turn ended that way (its snapshot allowed it and
its reply was exactly `[SILENT]`); the Opik root carries it in its metadata.
`voice_call_context`, the tool such a turn reads the call with, emits through
`Tools.Telemetry.exec/5` like every tool, with `tasks` and `speech_bytes` and
no output preview: what was said reaches no field.

`send_to_channel` (M56 §4.7) sends a text to the owner's own inbox on a
channel they name, from any owner turn and from a call's task alike. Its one
exec event carries `channel` (the name asked for, at most 64 bytes),
`text_bytes` and `outcome`, one of `sent`, `invalid_args`, `text_too_long`,
`unsupported_delivery_platform`, `invalid_delivery_adapter`, `no_owner_inbox`
and `delivery_failed`, and no input preview: the text, which may have been
said aloud, reaches no field. The output preview is the result's sentence,
which names channels and never the text. The send itself is a channel delivery
and counts as the channel's own outbound message point.

A coding run a task of a call in the chat launches (M56 §4.7) is a harness run
like any other, and so a **root** of its own (`harness_<id>`, never nested:
it outlives the turn that launched it, and the call's run closed at
`call_stop` long before the run ends). Its `origin_session_id` is the task's
`voice_delegation_<n>`, whose own `parent_session` is the call: that is how a
run is tied to the call that asked for it, through the turn, as correlation.
Its completion re-enters the chat as an ordinary companion turn (`main-*`),
also a root of its own.

Every emission goes through `FermixCore.Realtime.LiveTelemetry` (the
detached task's owner included) — never hand-rolled. The eight events are `[:fermix, :voice_live, :call_start |
:session_started | :delegation_start | :delegation_stop | :provider_error |
:call_stop | :phone_detached | :phone_resumed]`. Shared metadata: `agent: "voice_live"`, `session_id` (the call
id), `call_uuid`, `engine`, `provider`, `device_id`, `model`, `voice`,
`connection` on a GPT Live call (`websocket`, or `webrtc` for a GPT-Live 1.2
call whose voice sees what it shows, M117 Stage 3; absent on Grok), and
`provider_session_id` once the vendor has named its session — that last one is
the only handle a vendor-side investigation has, and it exists nowhere else in
the trace. A WebRTC connection's end is a `provider_error` whose `reason` is
that connection's own sentence (the helper's failure, its error, its crash or
OpenAI's refusal of the session's create), sent before the call stops. `engine` and `provider` are **required on every event**, passed by
the caller and never defaulted: `openai_live` with `openai` on a GPT Live call,
`xai_realtime` with `xai` and Grok's one pinned model on a Grok call. A caller
that leaves either out raises at the emitter rather than being filed under
GPT Live, and the detached task's owner passes the engine and provider
of the call the task came from. On Grok, `session_started` marks the session
configured and ready (its configuration applied and its starting context
acknowledged), not the vendor's first event.
`call_uuid` is the call's durable identity, minted with the session and the key
of its `voice_calls` record; the `voice_live:<n>` counter restarts with the VM,
so the UUID is what ties a trace to that record. The counter stays the trace's
session id. Nils are dropped rather than emitted. `call_start` carries `max_duration_ms` —
the Opik exporter's sweep floor for the root; omit it and a call that sits quiet
between delegations is force-closed at the idle TTL, and its ledger-bearing
`call_stop` then mints a second, empty root. It also sizes what the call started
with (M56 §4.3), never quoting it: `instructions_bytes` (the composed
instructions, the owner's details and memory files included) and `input_items`
and `input_bytes` (the starting `session.input`: the chat's newest messages and
earlier calls' gists; both `0` for a private call or an empty chat). A Grok
call quotes that context at the end of its instructions instead (M96), and
`instructions_bytes` counts them without it. It
names `endpoint`, who the call runs for: `desktop` (the Mac app's socket) or
`<kind>:<device_id>` (`accessory:<id>`, `phone:<id>`, a device that calls
Fermix itself; `computer:<id>`, a linked computer's app whose engine bridges
its socket to its server, M97 §9.2, the phone call's run type); the Realtime
engine's `[:fermix, :realtime, :call_start]`
carries it too, and the exporter puts it on both kinds of call root. That
engine's `[:fermix, :realtime, :session_updated]` adds `kept_lines` (`left_out`,
or `previous` on a refresh) and `kept_lines_reason` when the owner's lists,
trips and coding projects, or the projects alone, could not be read for that
`session.update`: the reason names which they were, so a trace shows the call
ran without their lines; the exporter keeps both on its span. A phone's
call (M87), and a linked computer's (M97 §9.2), outlives a closed session for
its 20 s window: `phone_detached`
marks the device's session closing mid-call, and `phone_resumed` its return,
with the gap as its `duration_ms` measurement, so the exporter's span for it
is as long as the device was away. Both name `endpoint` (`phone:<id>` or
`computer:<id>`), and both come from
`FermixChannels.Mobile.Call` once the call's voice session has named its call
id (`call_ready`); a gap before that is a log line only. A computer's session
gone silent mid-call ends the call instead of detaching it (M97 D20). A call the window
ran out on ends with `call_stop`, as any other. The delegation events carry
`delegation_id`, `revision` and `turn_session_id`, and `delegation_stop` adds
the terminal word `status` (`completed | failed | cancelled`, and `timed_out`
on a detached stop; never a bare "ok")
with a `duration_ms` measurement. When a call in the chat showed the
delegation's result there (M56 §4.5: what the voice cannot say is written to
the chat's timeline while it says a short line), `delegation_stop` also
carries `server_seq`, the row it was written to, and `shown_bytes`, its size:
sizes only, so the shown text reaches no field, and neither does the line
said. `provider_error` carries the vendor's bounded
sentence and is **not** terminal: a Live moderation refusal cuts the audio and
the session keeps running.

A delegation can end **after** `call_stop` (M56 §4.6). A task still running
when a call in the chat ends is handed to `FermixChannels.Voice.Detached`,
which owns it until it ends into the chat, so its `delegation_stop` comes from
that owner, after the call's `call_stop`, through
`LiveTelemetry.detached_delegation_stop/5`: the same event, with the call's
`session_id` and `call_uuid` and the task's own `delegation_id`, `revision` and
`turn_session_id`, plus `detached: true` and its terminal `status`, which may
be `timed_out` (a detached task has a 30 minute wall clock), `duration_ms`
from its creation on the call to its end, and `server_seq`/`shown_bytes` of
its done row in the chat. Sizes only, as on the call. Its turn keeps its
`session_id` and `parent_session` (the call's id). The call's Opik root ships
at `call_stop`, so the aggregator attaches a detached stop only while that run
is open (it never opens a run for one, which would be an empty phantom root)
and its turn's later spans follow the tombstone rule of a run that outlived its
trace; the JSONL stream keeps every one. A task that ends from the boot pass
after a restart (`daemon_restarted`) emits nothing: it is a companion write,
logged.

`call_stop` is the run's whole cost record, and every value is a number:
`voice_seconds`, `voice_cost_millicents`, `backend_turns`, and
`accounting_complete` as `0`/`1`. A Grok call adds `voice_text_items`, the
billable text items it sent (the starting context and messages mirrored from
the chat, counted at send; a function output is not one), because Grok bills
the session clock and each text item; its `voice_seconds` is the connected
time, silence and mute included, and its `voice_cost_millicents` the local
estimate from those two. A GPT Live call sends no `voice_text_items`: the key
is absent, never `0`. A Grok call's `accounting_complete` is **always `0`**:
there is no vendor terminal usage to settle against, so it settles on the
local estimate and says so. A Grok call also says how long its owner waited
(`GrokLatency`): `user_turns` always, and, once there is a sample,
`generation_latency_ms_median`/`_max` (from the end of the owner's speech to
the first audio Grok generated for it) and `audible_latency_ms_median`/`_max`
(to the first of it the client reported playing), integer milliseconds. Only
the first reply after each turn counts, a latency with no sample is absent
rather than `0`, and a task's own time stays on its `delegation_stop`, so a
slow provider, a slow client and a slow backend remain three findings.
Metadata carries `reason` — `call_stop`, `goodbye` (the owner said goodbye and the
call ended itself, M96), `max_session_duration`,
`provider_disconnected`, `session_expired`, and on Grok also `playback_stalled`, `playback_overflow`
and `call_ids_exhausted` — because a call Fermix ended that read as a hang-up
is exactly what makes a torn-down call undiagnosable. A trace from an engine
before the money limit went may also say `cost_limit`. A non-numeric measurement
raises at the emitter rather than reaching a trace as an unpriceable field.

**Voice is duration-priced and is never expressed as tokens.** A Live minute is
billed by the clock, so the ledger is seconds plus **integer millicents**
(1 cent = 1000) and there is no token count that could stand in for it;
inventing one would fabricate a unit the invoice does not have. The nested
delegation turns keep their own token usage on their own `llm` spans, so voice
cost and backend cost stay separately attributed rather than double-counted, and
an incomplete finalization stays visible as `accounting_complete: 0` rather than
reading as a measured zero-cost call. Spoken content — captions, transcript
fragments, the composed instructions, the starting input — reaches no field on
any of these events.

Backend work inside a delegation rides the shared emitters as usual
(`Providers.Telemetry.emit_call/3`, `Tools.Telemetry.exec/5`) with the
delegation's own `session_id`, so a Live turn is priced and rendered exactly like
any other turn.

A Grok call's own work rides the same shared emitters on the **call's**
`session_id`, with `agent: "voice_live"`, so it nests under the call's root
beside the phase spans. Every function call the Grok model makes (one per
call id) is one `[:fermix, :tool, :exec]` through `Tools.Telemetry.exec/5`
under the one name the session advertises, `fermix_task`, **rejected and
cancelled calls included**: metadata `action` (`submit`, `cancel`, or
`invalid` for arguments that did not parse), `status` (the terminal word of
its one output: `completed`, `failed`, `cancelled`, `superseded`, `busy`,
`rejected`) and `task_id` when it names a Fermix task; `success` is true for
`completed`, `cancelled` and `superseded`, and `duration_ms` runs from the call
to its output. It passes no input or output: the request the model sent and
the line it was answered with reach no field. Every Grok response that ends
is one `Providers.Telemetry.emit_call/3` with `provider: :xai`, the pinned
model, `status` `ok` for a completed response and `error` otherwise, a
`duration_ms` from `response.created` to `response.done`, and the vendor's own
token counts as `:tokens` (empty when the vendor sent none, never a
fabricated count). It passes no `:input`/`:output` whatever the capture
switch. That span is the vendor's account of one response, not the voice
bill, which is the `call_stop` ledger. A vendor failure reaches
`provider_error`, with the vendor's bounded sentence, before the session acts
on it. No field of any Grok event carries raw audio, a transcript, a caption,
memory text, an API key or an unsanitized provider payload.

`Trace.TelemetryHandler` registers all eight events as `agent_event` rows,
flattening every metadata key and measurement, `engine`, `provider`,
`voice_text_items` and the latency summary included; `FermixOpik` binds them
(`infer_kind("voice_live:" <> _)` → `:voice_live`,
`infer_kind("voice_delegation_" <> _)` → `:voice_delegation`, root open and
close in `Aggregation`, which carries `engine`, `provider`, `model`, the
ledger (`voice_text_items` included) and the latency summary into the root's
metadata; phase spans via `Mapper.voice_live_span/3`, each naming `engine` and
`provider`; replay in `TraceFile`). `Mapper.tool_span/3` and the `tool_exec` replay keep a
`fermix_task` span's `status` and `task_id`, so a refused call stays told apart
from one that ran. Both id prefixes are minted outside `fermix_opik`; keep
them in lockstep with the exporter's clauses, or a `call_stop` arriving without
its opener reads as a `:subagent` phantom root.

A call in the chat leaves a **gist** (M56 §4.2), and the gist is a run kind of
its own: one bounded summarising call made after the call has settled and its
`call_stop` closed the call's run, so it is always a **root**, minted
`session_id = "voice_gist:<call_uuid>"` with no `parent_session` and tied to the
call by `call_uuid` alone. Every emission goes through
`FermixCore.Realtime.GistTelemetry`: `[:fermix, :voice_gist, :run_start |
:run_complete | :run_error]`, with `agent: "voice_gist"`, `session_id` and
`call_uuid`. `run_start` carries what it summarises by size (`tasks`,
`speech_bytes`, `input_bytes`) and `tainted`, whether anything drawn from
Computer History reached the call; `run_complete` has `status: "written"` and
the measurements `duration_ms` and `gist_bytes`; `run_error` has `status:
"failed"`, the bounded reason as `error`, and `count`/`duration_ms`. What was
said, the task results and the gist reach no field of these events. The
summarising call itself goes through the adapters'
`Providers.Telemetry.emit_call/3` with the same `session_id` and `agent:
"voice_gist"`, an ordinary `llm` span whose input and output follow the
content switch like every provider call's (the meeting summariser's
precedent). `Trace.TelemetryHandler` registers the three as `agent_event`
rows; `FermixOpik` binds them (`infer_kind("voice_gist:" <> _)` →
`:voice_gist`, the root opened by `run_start` and closed by either closer in
`Aggregation`); `mix opik.replay` skips them, as it skips the soul-curation
bookends. The call's row written after the gist, and the boot pass that
writes a row a dead daemon left owed (failing its pending gist), emit nothing
of their own: the row is a companion write, logged on failure.

## Home snapshots (a sessionless point per target)

A snapshot run (M75 §8) is not a run kind: it calls no model and starts no
agent session. Its outcome is one point event per target,
`[:fermix, :home, :snapshot]`, through
`FermixCore.Home.Snapshot.Telemetry.emit/4` — never hand-rolled.
Measurements: `duration_ms` (the whole run, capture included) and `bytes`
(the encrypted snapshot, 0 when the capture failed). Metadata, a fixed
allowlist: `target` (`s3`, `desktop`), `result` (`verified`, `failed`, or
`waiting` for a target that takes it at a later run, such as a sleeping
desktop), `epoch` (nil when the capture failed) and a derived `error_class`
(the reason's atom, or a tagged tuple's atom head, else `unclassified`; nil
when verified). The reason
never rides: a storage service's answer can carry anything, and the
snapshot status file (`snapshots/status.json`) holds the sentence, with the
service's own words, that the owner reads. `Trace.TelemetryHandler` records
it as a `home_snapshot` `agent_event` row keyed on the target; the Opik
exporter does not subscribe (no session to nest under), as for the channel
points below.

## Home moves (sessionless lifecycle bookends per side)

A move of a home to a candidate primary (M75 §7.2) is not a run kind either:
the owner starts it, no model is called and no agent session exists. Each
side brackets its own part with `[:fermix, :home, :move]`, through
`FermixCore.Home.MoveTelemetry.started/3` and `finished/5` — never
hand-rolled. The source (`FermixChannels.Home.MoveWorker`) emits `:started`
when its worker first runs a move (phase `requested`) and `:finished` when
the move is `done` or aborted; the candidate (`FermixChannels.Home.Candidate`)
emits `:started` at the move's offer and `:finished` when it activates, or
when the stream it received could not be restored. Measurements:
`duration_ms` (0 on `:started`; on `:finished`, since that side's own start in
this boot). Metadata, a fixed allowlist: `phase` (`:started`, `:finished`),
`side` (`:source`, `:candidate`), `move_id` (the id both sides share, which
correlates them), `epoch` (the epoch the source left on `:started`, the epoch
the move reached on a `:done` finish, else nil), `result` (`:done`,
`:aborted`, `:failed` on `:finished`, nil on `:started`) and a derived
`error_class` (the reason's atom or a tagged tuple's atom head, else
`:unclassified`; nil unless aborted or failed). The reason never rides: the
phase files (`.move/phase.json`, `candidate/state.json`) hold the sentence
`home.status` shows. `Trace.TelemetryHandler` records each as a `home_move`
`agent_event` row keyed on the side; the Opik exporter does not subscribe
(no session to nest under), as for snapshots and the channel points below.
A move back to the computer the home left is the same move, side
`:candidate` on that computer with the server's move id. Restore here, which
restores that computer's own copy with no server sending it
(`FermixCore.Home.LocalReturn`), brackets the restore as side `:candidate`
too, its move id `local-<unix time>`; the job it runs in keeps the
`home_restore` job's own bookends.

The sign-in loopback forward (M75 D17) adds no event: the sign-in it serves is
the `auth` management job it always was, and a port the desktop could not open
is that job's failure sentence.

## Sessionless channel points (pairing, push, render, transport posture)

Pairing decisions and push deliveries are **point events with no agent
session** (like plugin dist): a pairing resolves in `PairManager` and a push
fires after the turn already closed. Both go through `FermixChannels.Telemetry`
— `emit_pair(channel, status, duration_us, facts)` with
`status ∈ approved | denied | expired | cancelled | device_disconnected |
attestation | attestation_unavailable | platform_unsupported`
(`cancelled`: the window closed before a decision, by an owner's cancel, a
dropped `fermix pair` connection or a failed setup; `device_disconnected`: the
phone was gone when the owner approved; the last three: the phone's key
attestation was refused, Google's status list could not be used, or the phone
is not Android, each ending the window before the owner was asked), and
`emit_push(channel, status, duration_us)` with `status ∈ sent | failed` —
emitting `[:fermix, :channel, :pair]` / `[:fermix, :channel, :push]`
(`count: 1` + `duration_us`; `channel`/`status` metadata, atoms only). The
pair event's `facts` add `platform` (`android | ios`), `attestation`
(`verified | refused | unavailable`) and `signer_role` (`development |
release`, set only when verified), each `nil` when no phone got that far;
never a chain, a key or a name. A refusal's internal check and detail go to
the daemon log (`mobile pairing refused: …`), not the event.
`expired` is the window's own end, which the phone and the management wire
both call `timeout`. Failed handshakes refuse only the address they came from
and never end a window, so they have no pair status. Never hand-roll the
event, and never attach device names, tokens, or preview bodies — the payloads
are ciphertext by design and the trace must not be the plaintext side channel.
`Trace.TelemetryHandler` maps both to `agent_event` rows; the Opik exporter
deliberately does **not** subscribe (no session to nest under), so a missing
pair/push trace in Opik is expected, not a bug.

A channel **render** is a point of the same family:
`emit_render(channel, result, duration_us)` emits `[:fermix, :channel,
:render]` (`duration_us`; `channel`/`status` metadata, atoms only, `:ok` or the
error's class). Telegram emits it per rendered reply (`:ok`, or
`:plain_fallback` when a chunk is resent as raw Markdown). The mobile socket
emits it only when it drops a fan-out event it cannot encode for one phone
(`FermixChannels.Mobile.Session`, `drop_event/4`): `status` is the
reason's leading atom (`event_too_large`, `null_field`, `invalid_payload`,
…, or `encode_failed`), never the event, and the session stays open, because
an outbound encode failure is the daemon's fault, not the phone's. A waiting
approval card it cannot encode when a phone says hello is dropped the same way.
The daemon log carries the event type and a bounded reason. No handler turns a
render into a trace row, and Opik does not subscribe; the benchmark runner
reads it as `channel_render`.

A channel **transport** crossing into or out of a degraded posture is another
event of this family: `emit_transport(channel, status, consecutive_failures,
error_class)` with `status ∈ degraded | recovered`, emitting
`[:fermix, :channel, :transport]` (`count: 1` + `consecutive_failures`;
`channel`/`status`/`error_class` metadata, atoms only). It carries **no
`duration_us`** — a state transition times nothing, and a fabricated zero would
read as a real measurement. It fires on **transitions only**: a poller that
emitted per failure would rebuild in telemetry the very flood that its log
de-duplication exists to prevent (prod logged 27,394 consecutive Telegram poll
timeouts across two days with no signal anywhere). `error_class` is classified
by the caller and guarded to an atom by the emitter, so no response body, URL,
or credential can reach a trace field. `Trace.TelemetryHandler` maps it to an
`agent_event` row keyed on `channel`; Opik does **not** subscribe, for the same
reason as pair/push.
iMessage is one of its emitters: `emit_transport(:imessage, :degraded |
:recovered, …)` fires on transitions of its helper (an exit loop, the Messages
database becoming unavailable, a missing grant or unconfirmed recipients at
boot, a suspected reply loop) and never per failure, and a message body the
helper could not decode is the `emit_parse(:imessage, :decode_error, …)` parse
status, not a new event name.
The phone channel's remote reach (M62) is another: `emit_transport(:mobile_iroh,
:degraded | :recovered, …)` fires when the `fermix-iroh` helper first fails
(it exited, did not answer in time, reported an `error`, spoke another
protocol or iroh version, or the bridge socket was not listening) and when it
is ready again, never per retry. `error_class` is the failure's kind
(`exited`, `timeout`, `helper_error`, `protocol_version`, `iroh_version`,
`endpoint_id`, `bridge_unavailable`, …). A build with no helper is a state,
not a transition, and emits nothing; `mobile.status` and `fermix doctor` say
it. A phone's session over the iroh carrier emits exactly the events a
WebSocket session does.
Android push through Fermix's push relay (M99) is another:
`emit_transport(:mobile_push_relay, :degraded | :recovered, …)` fires from
the phone channel's `DeviceRegistry` when a push leg first ends with no push
accepted and the relay not reached after its tries, and at the first accepted
push after that, never per push or per try. `degraded` carries
`consecutive_failures: 1` and the last failure's class (`busy`,
`unavailable`, `permission`, `gateway` for the relay's gateway answering on
its own, or the transport's reason such as `timeout`); `recovered` carries how
many legs in a row could not reach the relay and `error_class: :none`. Each
phone of a leg still gets its own `[:fermix, :channel, :push]` point; no
address, key or answer body reaches either event.
Slack over Socket Mode (M75) is another: `emit_transport(:slack, :degraded |
:recovered, …)` fires when its connection first fails (Slack refused
`apps.connections.open`, the WebSocket could not open, dropped or went silent,
or Slack turned Socket Mode off) and when `hello` arrives after that, never
per retry and never for Slack's routine refresh of a healthy connection.
`error_class` is `auth` (Slack's own code, such as `invalid_auth`, is in the
posture `/health` and Doctor show, never in the event), `http_status`,
`network`, `socket`, `remote_closed`, `timeout` or `not_configured`.
A moved desktop's link to its primary (M75 §6) is another:
`emit_transport(:desktop_relay, :degraded | :recovered, …)` fires when the
relay's session first fails (the dial, the handshake, a stale primary, or the
session ending) and when a `hello_ack` arrives after that, never per retry;
`consecutive_failures` counts the attempts since the last session. A session
the primary ends normally (`1000`) is renewed without either event: it is no
outage. Only once in a row: a renewed session the primary ends normally again
within a minute of opening is `degraded` with `renewed_again`, redialed with
the backoff, and `recovered` at the next `hello_ack`. A revocation (`4003`)
is `degraded` with `revoked`, and no
`recovered` follows until the engine restarts, since the relay stops dialing.
One whose word the link cannot keep, or a session whose link cannot stop
saying it, is `degraded` with `revoked_not_kept` instead, redialed with the
backoff.
`error_class` is `timeout`, `unreachable`, `refused`, `busy`, `helper`,
`revoked`, `revoked_not_kept`, `remote_closed`, `remote_ended`, `idle`,
`lifetime`, `stale_primary`, `renewed_again`, `handshake`, `protocol` or
`socket`. The calls and lines it
carries emit nothing of their own on the desktop: the primary's management
and companion paths emit as for a local request.

## Accessory link (M91)

The accessory link (`FermixChannels.Accessories`, the USB serial link to a
paired accessory such as StackChan) emits three events, all through
`FermixCore.Accessories.Telemetry`; never hand-roll them.

- `[:fermix, :accessory, :attach]`: one attach's outcome, a **sessionless
  point** like a pairing decision. `count: 1` and `duration_us` (from the
  host's `hello` to the verdict). Metadata, closed words only: `status`
  (`attached`, `unenrolled`, a host refusal by its `refuse.code`, or
  `accessory_refused` with the accessory's own code in `accessory_refusal`),
  `mode` (`attach` for a port an enrolled accessory's hint named, `pairing`
  for the port the owner selected until its accessory enrolls; the attach
  after `enroll.done` is `attach`), `phase` (the link's phase the verdict
  came in: `hello`, `proving`, `attached`, `unenrolled` or `refused`; an
  `auth_timeout` in `hello` had no `hello_ack` in time, or one past the
  bound, and one in `proving` sent the host's proof and heard no
  `attached`), `kind` (only a kind the host knows, else
  `nil`) and `endpoint` (`accessory:<accessory_id>`, only once the proof
  verified).
- `[:fermix, :accessory, :fault]`: a link fault, sessionless. `count`, the
  `reason` (a receive or reassembly fault of `priv/accessory/PROTOCOL.md`,
  a control refusal such as `unknown_message`, `link_lost`,
  `accessory_fault` for the accessory's own `diag.fault`, or `mic_before_live`,
  once per call, for microphone audio before the robot said it is live) and the `stage`
  that found it (`receive`, `reassembly`, `control`, `peer`, `liveness`,
  `call`). A receive fault is reported once per loss of sync, so bytes after
  a fault are not a flood.
- `[:fermix, :accessory, :call_link]`: once per accessory call, as it ends
  and before its session is torn down, under the **call's own `session_id`**
  (the engine session's scope, `session:<n>` or `voice_live:<n>`, which the
  adapter mints and hands the session, so the two always agree). The
  measurements are the link's counters for the call and nothing else (the
  emitter refuses any other): `duration_ms`, `mic_frames`, `mic_chunks`,
  `pcm_seq_gaps`, `speaker_frames`, `speaker_bytes`, `segments`, `flushes`,
  `credit_waits`, `backlog_peak_bytes`, `speaker_bytes_dropped` (an odd byte
  of the engine's audio that no later audio of its playback id completed),
  `task_events`, `task_faults`; `mic_frames_before_live` (microphone frames
  that came before the robot said `mic.state live`: a contract fault, never
  forwarded, so it stays 0, HW-08's host-side proof); `interrupts`,
  `interrupt_played_ms_total` and, after the first, `interrupt_played_ms_last`
  (each interrupt's played position, as the robot's `spk.flushed` gave it);
  the level of the microphone audio forwarded to the engine, each 4,800-byte
  chunk's RMS over its int16 samples: `mic_chunks_silent` (chunks with an RMS
  under 50) and, once a chunk was forwarded, `mic_rms_max` and `mic_rms_mean`
  (the mean of the chunks' RMS), so a call that heard nothing says whether
  the robot sent silence;
  and, once the robot reported its `diag.counters` on this attach, its own
  counters since its boot, as last reported: `robot_uptime_s`,
  `robot_frames_rx`, `robot_frames_tx`, `robot_crc_errors`,
  `robot_resync_bytes`, `robot_pcm_seq_gaps`, `robot_mic_overflows`,
  `robot_spk_underflows`; and, when the robot's latest `diag.counters` in
  the call carried them, its own levels of its latest microphone opening
  (int 0–32767, all six or none): `robot_mic_rms`, `robot_mic_peak`,
  `robot_ref_rms`, `robot_ref_peak`, `robot_out_rms`, `robot_out_peak`, the
  RMS over the opening and that of its loudest 200 ms, for the AFE's input
  microphone, its reference (the speaker's loopback) and its output, so a
  call the engine heard nothing of says whether the robot heard anything. The
  metadata: `endpoint`, `engine`, `source` (`screen_tap`, `head_swipe`,
  `mac`) and `reason` (why it ended: `end_request`, `mac_end`,
  `session_error`, `credit_overgrant`, `link_gone`, …).

No audio, transcript, key, signature, nonce or tool name reaches any field.
All three are `agent_event` rows in the JSONL trace (`accessory_attach`,
`accessory_fault`, `accessory_call_link`). The Opik exporter nests
`call_link` as an `accessory:call_link` span under the call's trace on
either voice run kind, attached only while the call's run is open (never a
root of its own), and replays it from the JSONL; it does **not** subscribe
to the two sessionless points, for the pairing events' reason.

## Inbound attachments (a pre-turn point per attachment)

The gateway's attachment pipeline (`FermixChannels.Gateway.Attachments`, M67)
emits **one point event per inbound attachment**, once what reached the model is
settled, through its one emitter `FermixCore.Attachments.Telemetry.emit_ingest/3`:
`[:fermix, :attachment, :ingest]` with measurements `duration_us` (download,
classification and rendering, ffmpeg included), `bytes` (its size),
`rendered_bytes` (what rides the turn inline: the picture, the frames or the
still, the PDF or the text) and `parts` (content parts it adds: one per frame),
and metadata `channel`, `kind`
(`still | animation | video | audio | document | text | unknown`), `mime`,
`outcome` (`image | frames | poster | document | text | transcript | unusable`:
`frames` when an installed ffmpeg read a GIF's or a video's frames, `poster`
when the one still the sender made or a GIF's first frame went instead),
`reason` (the unusable reason's leading atom, such as `too_large`,
`needs_ffmpeg` (no ffmpeg here), `render_failed` (ffmpeg ran and failed) or
`download_failed`, else nil), `detail` (the whole reason, inspected and bounded
to 200 characters, so an HTTP status or ffmpeg's exit and last words reach the
trace and not only the log; a `render_failed` detail is `{:ffmpeg_exit, code,
words}`, `{:timeout, ms}`, `{:output_overflow, bytes}` or `:no_frames`; else
nil), `sound` (a video's sound, transcribed beside its pictures: `transcript`,
`no_speech`, `no_sound` (ffmpeg found no sound track, so no transcription ran)
or `failed`; nil for anything else, an animation included) and `sound_detail`
(the transcription failure, bounded the same way, else nil). A video's transcription also emits the usual
`[:fermix, :transcription, :message]`. The file name rides as `name` only under
`capture_content?`; bytes and transcripts never ride. It runs before any turn,
like ingress transcription, so it has no session: `Trace.TelemetryHandler`
records it as an `attachment_ingest` `agent_event` row keyed on `kind`, and
Opik does **not** subscribe. A message whose attachments are all unreadable is
answered at the gateway and counted as `[:fermix, :dispatcher, :ingress_failed]`
with `reason: :attachments_unusable`. Never hand-roll the event.

The album buffer of Telegram and WhatsApp (`Gateway.AlbumBuffer`) counts a
delivery it refuses because its ingress lanes are full (`Gateway.IngressLanes`:
the most deliveries that may wait already do) as the same
`[:fermix, :dispatcher, :ingress_failed]` (`count: 1`) with
`reason: :ingress_lanes_full` and `channel` (the message's channel name). No
turn ran, so it has no session; the error log beside it names the channel and
both bounds, and a webhook's message ids are forgotten so the provider's retry
runs.

An operator turn that keeps its attachments in the workspace
(`FermixCore.Attachments.Workspace`, `media/inbound/<date>/`) emits **one point
event per turn** through `FermixCore.Attachments.Telemetry.emit_save/4`:
`[:fermix, :attachment, :save]` with measurements `duration_us` (the prune and
the writes), `saved` and `failed` (attachments), `files` and `bytes` (written,
the stills and frames beside each attachment included), `pruned_files` and
`pruned_bytes` (what the 14-day, 1 GiB prune deleted first), and metadata
`channel`, `session_id` (the turn's), `outcome` (`saved`, or `failed` when any
attachment was not saved) and `detail` (the first failure's sentence, bounded
to 200 characters, else nil; a sentence names folders, never a sender's file
name). A guest's turn and a Live hand-off save nothing and emit nothing.
`Trace.TelemetryHandler` records it as an `attachment_save` `agent_event` row
keyed on `channel`, and the Opik exporter places it under the turn's trace as an
`attachment_save` span (`FermixOpik.Mapper.attachment_save_span/3`: the counts,
`channel` and `outcome`, flagged errored with `detail` when the outcome is
`failed`). A failed save never fails the turn: the manifest names it as well.

## The owner's lists (M85)

`checklist_read` and `checklist_edit` are ordinary built-ins riding
`[:fermix, :tool, :exec]` through `Tools.Telemetry.exec/5`; a refused call's
event carries `error_code` (`Checklists.Registry.error_tag/1`) and
`error_summary`, the sentence the model received. Beside them,
`Checklists.Registry` emits **one point event per read and per edit**
through `FermixCore.Checklists.Telemetry`, the event an edit the Mac sends
over its chat socket emits too (`made_via: "mac"`, one op, no session; the
phone's wire carries no list yet): `[:fermix, :checklist, :read]` with
measurements `duration_us` (the store's read) and `lists` (how many it
returned), and `[:fermix, :checklist, :edit]` with `duration_us` (the call's
one transaction), `lists` (the lists it touched) and `ops`. Metadata on both:
`component: "checklists"`, `made_via` (`chat | job | mac`), `outcome` (`ok |
refused | failed`), `error_code` (the refusal's tag, else nil), `scope` on a
read (`list | folder | index`), and the caller's `session_id` when it has one.
Neither event ever carries an item's words or a list's title.
`Trace.TelemetryHandler` records them as `checklist_read` and
`checklist_edit` `agent_event` rows keyed on `component`, and the Opik
exporter places each under its turn's or job run's trace as a point span
(`FermixOpik.Mapper.checklist_span/4`: the counts, `scope`, `made_via` and
`outcome`, flagged errored with the tag when the outcome is `refused` or
`failed`). The edit's `duration_us` is the budget's measure (M85 §12: under
5 ms at p95 for a call that changes three lists).

## The owner's trips (M89)

`trip_read` and `trip_edit` are ordinary built-ins riding
`[:fermix, :tool, :exec]` through `Tools.Telemetry.exec/5`: one event per model
call, under the name the model used, and a refused call's event carries
`error_code` (`Trips.Registry.error_tag/1`) and `error_summary`, the sentence
the model received. The place lookups inside a `trip_edit` call are the
engine's, not the model's: they go through `PlaceSearch.searcher/2`, which emits
no `place_search` row, and are counted on the call's `[:fermix, :trip, :edit]`
event below.

A trip is the lists' second kind on the same mechanism, and its events are the
lists' again. `Trips.Registry` emits **one point event per read and per edit**
through `FermixCore.Trips.Telemetry`, an edit a device sends included
(`made_via: "mac" | "phone"`, one op, no session): `[:fermix, :trip, :read]`
with measurements `duration_us` (the store's read) and `trips` (how many it
returned), and `[:fermix, :trip, :edit]` with `duration_us` (the call's one
transaction), `trips` (the trips it touched), `ops`, and what the call's place
lookups did: `lookups` (the lookups that reached the place search, so not one
the Brave pacer refused or a stopped call left unsent), `placed`, `offered`,
`not_found`, `not_looked_up` (all 0 for a device's edit, which carries a whole
place), `places_left` (the stops whose place the call gave, in any form, that
its transaction left as they were because the stop's place or the words it
waits for had changed since the call read the trip: a place the lookups
placed, words that would have waited for the trip placer, words that placed
nothing and would have ended the stop's wait, and a place given empty to
clear it, each counted once; a device, the trip placer or another turn wrote
in between, and what it wrote stands; `placed` and the other lookup counts
still count what the lookups came to; 0 for a device's edit and the
placer's write), and what the call's towns did (`Trips.Towns`: the town each near in
force names, geocoded after the lookups): `towns` (the geocodes that reached
the place search), `towns_found` and `towns_not_found` (a near the search
found no town by). Metadata on both:
`component: "trips"`, `made_via` (`chat | job | mac | phone`, and `trip_place`
for the trip placer's write below), `outcome` (`ok |
refused | failed`), `error_code` (the refusal's tag,
`Trips.Registry.error_tag/1`, else nil), and the caller's `session_id` when it
has one; `scope` on a read (`index | trip | days | outline | share`); `backend`
(the place search the lookups used: `brave`, `apple_maps` or `computer`, Apple
Maps on a Mac of the home; else nil), `rate_limited`, and why the lookups
stopped on an edit: `stop_reason` (`rate_limited | plan_excludes_place_search
| computer_away | computer_off | computer_refused | computer_timed_out |
deadline`, else nil; a busy Mac stops nothing) and `stop_code`, the place
search's own code for it (Brave's `OPTION_NOT_IN_PLAN` or `RATE_LIMITED`; for a
Mac of the home how its invocation ended, `timed_out` or its refusal such as
`off`, `unavailable` or `stale_epoch`, nil when no Mac was online to ask; else
nil), so a key without place search, or a Mac that is away, never traces like
a deadline; and `towns_stop_reason`, in the same words, what stopped the
call's towns after it (an older Mac refusing the `geocode` op is
`computer_refused`), which is never the call's `stop_reason`. One call's
lookups use the place search resolved once for the
call, so `backend` is the one each of them ran, its geocodes too. A geocode
is neither a tool call nor a provider call: it emits no
`[:fermix, :tool, :exec]` and no `[:fermix, :provider, :call]` row, and on a
Mac of the home it is one invocation of the `places` capability's
`geocode` op, which emits nothing on the server. A lookup on
a Mac of the home is one invocation of that computer's `places` capability
(`Computers.call/6`), which emits nothing on the server: the trip's event
under the turn's `session_id` is its trace, and the invocation's own run is
on the computer's trace. The `place_search` tool's one exec event on such a
home carries `backend: "computer"` and the invocation's `computer`,
`invocation`, `invoke_status` and `refusal` (`Outcome.exec_metadata/1`),
never the computer's name.
Neither event ever carries a title, a stop's words, a place or a coordinate. A
lookup inside an edit is no tool call and emits no `[:fermix, :tool, :exec]`
row of its own. `Trace.TelemetryHandler` records them as `trip_read` and
`trip_edit` `agent_event` rows keyed on `component`, and the Opik exporter
places each under its turn's or job run's trace as a point span
(`FermixOpik.Mapper.trip_span/4`: the counts, the towns' among them,
`scope`, `made_via`, `outcome`, `backend`, `rate_limited`, `stop_reason`,
`stop_code` and `towns_stop_reason`, flagged errored with the tag when the
outcome is `refused` or `failed`).

### The trip placer (a run kind with no model call)

A stop a `trip_edit` call could not look up for a reason that heals by
waiting (no Mac that looks places up online, that Mac timed out or busy, the
place search rate limited, the call's deadline) keeps its words in memory.db,
and the trip placer (`Trips.Placer`) looks it up again later: when a Mac that
offers places connects, at the reset Brave's pacer last read, and at boot.
Each of its runs (`Trips.Placer.Run`) is a run kind of its own, with no model
call and no agent loop: `Trips.Placer` mints its `session_id =
"trip_place:<16 hex>"` (`Trips.Telemetry.place_session_id/0`) before it starts
the run's task, with **no** `parent_session` (no turn asked for it: always a
root), and the bookends go through `FermixCore.Trips.Telemetry`, never
hand-rolled:

- `[:fermix, :trip_place, :run_start]`: measurements `waiting` (the stops
  waiting when it began), `expired` (those the 7-day cap ended then) and
  `unresolved_towns` (the nears in force with no town it asks, at most 20,
  read only when the place search names towns and can run now);
  metadata `trigger` (`boot | computer | timer`).
- `[:fermix, :trip_place, :run_complete]`: measurements `duration_us`,
  `placed`, `waiting` (still waiting when it ended), `stopped_waiting` (ended
  unplaced, for any reason: a result by another name, none found, a refusal
  that cannot heal, the 3-try cap, the 7-day cap), `expired` (of those, the
  two caps'), `superseded` (a newer change ended them first, so the run wrote
  nothing for them), `lookups`, `trips` (whose rev moved), `failed` (a trip
  it could not read or write, and the nears with no town when it could not
  read them, in which case `run_start` still carries what the take ended)
  and `towns`, `towns_found` and `towns_not_found` as an edit's; metadata `trigger`, `backend`, `skipped`
  (`no_mac | brave_spent | no_backend | computers_unread` when the place
  search could not run, so it looked nothing up and spent no try; else nil),
  `stop_reason`, `stop_code` and `towns_stop_reason` as an edit's.
- `[:fermix, :trip_place, :run_error]`: measurements `duration_us` (the run's
  own, from when it began); metadata `trigger`, `error_code` and `reason`.
  The run emits it when it could not read the waits at all (`error_code`,
  `Trips.Registry.error_tag/1` of the store's refusal; `reason` nil). The
  placer emits it, under the session it named for the run, when the run's
  task ends without answering: `error_code: "crashed"` with `reason`, the
  kind of what ended it (an exception's module such as `RuntimeError`, an
  exit's word), never its words; or `error_code: "overran"` (`reason:
  "killed"`) when the placer killed it at its 120 s bound. So every run that
  emitted `run_start` is closed by exactly one closer: `run_complete`, or
  `run_error` from the run or from the placer.

A run with nothing due, nothing the age cap ended and no near to find a
town for emits nothing. All three carry `component:
"trips"` and no stop's words, place or coordinate. Each trip the run writes is
one ordinary `[:fermix, :trip, :edit]` under the run's `session_id`, with
`made_via: "trip_place"` and the lookups' counts and stop for that trip, and
each trip whose towns it writes one more, `ops: 0`, with that trip's
`towns` (its geocodes that reached the place search, answered or not),
`towns_found` and `towns_not_found`. Its
lookups go through `PlaceSearch.searcher/2` as a call's do (no `place_search`
row), and on a Mac of the home each is one `places` invocation whose turn is
the run (`origin: background`, the run's `session_id`).
`Trace.TelemetryHandler` records the bookends as `trip_place_run_start`,
`trip_place_run_complete` and `trip_place_run_error` `agent_event` rows keyed
on `component`. The Opik exporter subscribes to all three: `run_start` opens
the root with its trigger, the stops waiting and `unresolved_towns` (kind
`:trip_place`, also inferred from the id prefix, so a closer
that arrives without its opener still roots as one), each trip edit nests
under it as its `trip_edit` span, and the closer ends it with the counts above
as the trace's metadata allowlist (`reason` among them), errored with
`error_code` on `run_error`.

## Computer-history summarizer (a headless run with no bookends)

The summarizer is **one bounded provider call per sitting**, not an agent loop,
made on the home for a sitting a computer sent (`ComputerHistory.Submission`)
or on a computer whose summarizer is `local` (`ComputerHistory.Sittings`): it
mints `session_id = "computer_history_summarize:<unix_ms>"` with **no**
`parent_session` and emits **no** lifecycle bookends — its provider span (via
the standard provider emitter, `agent: "computer_history_summarizer"`) is the
whole run. The Opik exporter keys the run kind off the id prefix
(`infer_kind("computer_history_summarize:" <> _) → :computer_history_summary`)
and the root closes by TTL sweep; keep the prefix and the exporter clause in
lockstep if either changes. The route is checked by
`Gate.summarizer_permitted?/2` before the call.

**Its content is never captured (M97 D10).** The call's input is the owner's raw
activity, and a trace file or an Opik export holding it would be a second raw
store, on a server most of all. `Providers.Telemetry.emit_call/3` therefore
drops `:input`, `:output` and `:tool_calls` for every agent in
`Providers.Telemetry.content_withheld/0` (this one), whatever
`capture_content` says, and sets `content_withheld: true` instead; the call
keeps its provider, model, tokens, status and timing. A failed call's `error`
text names only its `error_kind` (`"<kind> (body withheld)"`,
`Providers.Telemetry.log_body/3`), since a vendor's error can echo the
request. The rule keys on the agent the adapter puts in the call's metadata,
so it holds for every adapter;
`providers/telemetry_test.exs` and the two-engines history test pin it. The
daily roll-up (`agent: "computer_history_rollup"`) reads notes, never raw
activity, and keeps the content switch.

**A sitting sent from a computer is an invocation of a home service.** On the
home, `history.submit` runs as `Desktop.InvokeFamily` runs any home service:
an `inv_<id>` run with `[:fermix, :computer_invocation, :start | :complete |
:error]` bookends (capability `history`, op `submit`), never its arguments. A
computer's report of its recorder (`history.report`, a state word and counts)
is the same kind of run with op `report`.
The home telling a computer of a purge or pause from chat
(`ComputerHistory.Delivery`) is an ordinary server invocation of
`history.apply`, and of `history.off` when the owner switches that computer's
history off from chat, its turn named `computer_history_delivery:<unix_ms>`; that id
emits nothing on the home and rides on the computer only as its `inv_` run's
`parent_session` correlation, so it is not a run kind and the exporter needs no
clause for it.

## Window planner (one provider call inside a delegation)

M119's planner model (`ComputerTask.Planner.plan/5`) makes **one** provider
call for a window-control request, when an owner has chosen a planner model
and the matcher refused the command for a reason a model may read
(`ComputerTask.Planning`, decision 14 A): no tools, no history, no retry. A
command the matcher reads, a task with None chosen, a command
`Planning.withheld/3` keeps (a stop, no offered control named, no state
word a named control takes) and a task whose chosen entry fails the
admission check before the call make none. It is **not a run kind**: it mints no session
id and emits no lifecycle bookends. Its one `[:fermix, :provider, :call]`
event is the entry's adapter's, through the standard provider emitter, with
`agent: "window_planner"` (`Planner.agent/0`) and the `session_id` and
`parent_session` the caller passes, the voice delegation's
(`voice_delegation_<n>`, parented to the call), so the span nests under that
delegation and the exporter needs no change. `plan/5` raises without a
session id. An entry of the model list (`ComputerTask.PlannerModels`) is one
provider and one model, so the event's `provider` and `model` name the entry;
it carries the tokens and duration the adapter measured, and `stop_reason`
where the adapter reports one (Anthropic's `refusal`).

**Its content is never captured.** The call's input is the owner's instruction
and a window's control names, and its output is a plan over them, so
`window_planner` is in `Providers.Telemetry.content_withheld/0`: no `input`,
`output` or `tool_calls`, whatever `capture_content` says, and
`content_withheld: true` instead; a failed call's `error` text names only its
kind.

**Failures.** A provider error is the adapter's `status: :error` event, as for
any call; for a withheld agent the adapter's log line names the status and the
error kind, never the vendor's body, which can echo the request, and the
event's `error` text the kind alone. The call runs
in a task under one 5-second wall bound, connect included; a call still open
then is killed, or one whose adapter exits or raises before it answers, and the
adapter emits nothing, so the planner emits that call's one `status: :error` event
itself through the same emitter, with the entry's provider and model, empty
`tokens` and `error_kind: :timeout` or `:provider`; of a raise only the
exception's module is logged. (A call killed in the instant after the adapter
emitted, before its reply arrived, can leave two events; the benchmark screen
counts that trial as one failed trial.) A failure the planner finds in an answer the adapter accepted (a
malformed answer, a refusal, a tool call, an answer that spent the whole
output budget) is logged as a warning naming the entry and the code alone, and
comes back to the caller as `{:stop, :planner_failed, code, []}` for the
task's outcome to carry. No instruction, label, choice id or plan reaches a
trace or a log. The benchmark screen
(`benchmark/bin/run_planner_screen.py`) calls the same function in a bare
`mix run --no-start`, where no trace handler is attached and the screen starts
the task supervisor the bound runs under.

## Management socket runs (Doctor sessions and management jobs)

The management wire has two **run kinds** and no others. A Doctor session mints
`session_id = "doctor:<rand>"`; a management job mints `"job:<rand>"`, and on a
computer linked to its server, whose own jobs' ids name it, `"computer.job:<rand>"`
(the exporter reads both prefixes as a management job). Both go
through `FermixCore.Management.Telemetry` — never hand-rolled. Bookends are
`[:fermix, :doctor, :session_start | :session_complete | :session_error]` and
`[:fermix, :management_job, :start | :complete]`, with `agent: "doctor"` /
`agent: "management_job"` and the whole-run `budget_ms` (the exporter's sweep
floor for the root). A Doctor session also carries `scope` and the
`parent_session` that asked for it; a job carries its `kind`. Terminal metadata
is the run's own diagnosis word (`completed | cancelled | timed_out`, plus
`failed` for a job), never a bare "ok". A stopped job's `:complete` fires once
its run is gone (it answered the stop, or was killed at the grace's end), so
a provider call the run makes while stopping still nests under an open root;
a job with an ending (an Always On step's) fires it once that ending is done
too, which emits nothing of its own.

What rides and what does not: check **counts** per status ride the Doctor
bookend, a check `summary` and its `evidence` never do (both can carry operator
paths). A job's `failure_code` and its refusal `sentence` do ride, deliberately
— they are the daemon's own bounded copy and they are the whole diagnosis — but
no operation `result` ever does.

A provider call made inside a job carries the **job's** id as its `session_id`
through `Providers.Telemetry.emit_call/3`, so a metered probe nests under the run
that issued it rather than floating as a root. `Trace.TelemetryHandler` registers
all five events and `FermixOpik` binds them (`infer_kind("job:" <> _)`, root open
and close in `Aggregation`, replay in `TraceFile`).

Everything else on this socket is **deliberately sessionless**: `hello`,
`overview.get`, `settings.*`, `secret.*`, `plugins.*`'s request verbs, `logs.query`,
`lifecycle.*` and `diagnostics.build` are single bounded request/response calls
with no run identity, no cancellation and no budget of their own, so they mint no
`session_id` and emit nothing. Adding an event for one of them would create a
root span per settings read with nothing nested under it. If a new management
method has to *wait* on a network, a download or a person, it is a job — start
one and inherit the bookends rather than minting a sixth event.

Always On's two methods are sessionless the same way. `home.status` (its
held wait included) reads and answers; `home.act` (Always On setup §9) emits
nothing of its own: Restore here, the one step that starts a job, inherits
that `home_restore` job's bookends, and the synchronous ones (a code, a
review, a backup's start, a move's start, a move back) stay sessionless as
their functions are. An act logs its action id and who asked, and its
`input` (a recovery passphrase) never enters any log line or any event's
metadata.

## Computer-use sessions

A computer-use session is a **run kind**: `ComputerUse.Session` mints
`session_id = "cua_<rand>"` for the one session per conversation, and every
lifecycle emission goes through `FermixCore.ComputerUse.Telemetry` — never
hand-rolled. The five verbs are `[:fermix, :computer_use, :session_start |
:session_complete | :session_error | :session_pause | :session_resume]`. Shared
metadata: `agent` (the turn's own agent name), `session_id`, `mode`, and the
optional `parent_session` and `origin`. Pause and resume are lifecycle rather
than actions — the operator took the seat back, or gave it up again — and a trace
showing only start and complete cannot say why nothing was dispatched in between.

**Which bookend closes the run is the diagnosis.** `session_complete` (measuring
`actions` and `duration_ms`) is only for a session that ended on its own terms: a
clean stop, or a sidecar exit with status 75. Every **fault** stop — a sidecar
timeout and the poison reset it triggers, any other sidecar exit status, a failed
probe, a lost check — closes with `session_error` and a bounded `reason`
(previewed at the emitter, never a raw term). A session that died is therefore
never reported as one that finished. A window-control task's own budget
running out at the helper is not a sidecar timeout: it fires
`timeout:cu_task_budget`, the session asks for the barrier and lives, and no
bookend is written for it.

The run is **always a root, and `parent_session` rides as correlation metadata,
never as a parent**. The session is keyed by conversation and reused across
turns, so it outlives the turn that opened it (the meeting/harness/voice-call
reason): nesting it would let a mid-turn `session_error` — a sidecar exit, a
poison reset — close and ship the *turn's* trace and tombstone everything the
turn did afterwards, and a session ending after its turn would mint a phantom
second root. `Trace.TelemetryHandler` registers all five as `agent_event` rows;
`FermixOpik` binds them (`infer_kind("cua_" <> _)` → `:computer_use`, the root
opening on `session_start` and closing through `close_root` on complete and
error, pause and resume as phase spans via `Mapper.computer_use_span/3`, replay
in `TraceFile`). The id prefix is minted outside `fermix_opik`; keep it in
lockstep with the exporter's clause, or a `session_complete` arriving without its
opener reads as a `:subagent` phantom root.

**In Opik one session is normally more than one root, by design.** Between its
opener and its bookend the run receives nothing — the actions ride the turn — and
a session lives as long as the conversation wants it, so almost every real
session sits idle past the exporter's idle TTL and its root ships then, with no
counts and no status. A pause or resume arriving while that shipped root's
tombstone stands is dropped from Opik (it is still in the JSONL stream). The
closing bookend then opens a **continuation root** under the same `cua_…` id,
and that continuation root is where `actions`, `duration_ms`, the status and any
`error_info` live. This is not the meeting/voice-call situation: those runs pass
a `max_duration_ms` sweep floor because they have a cap, and a computer-use
session has none, so there is no honest number to pass and none is invented.
**The JSONL stream is the complete record** — every verb, in order, under one
`session_id`; read it, not Opik, when a session's whole life is the question.

**The actions themselves stay under the turn.** One `computer_use` call is one
ordinary `[:fermix, :tool, :exec]` under the *turn's* session, which is where the
eval harness and every trace reader look for a turn's tool calls, so correlation
runs the other way: each exec carries `cu_session` (the `cua_…` id) and
`outcome` — one of `refused | performed | performed_unverified | unknown | read`
— in its always-on metadata. An opaque id and a closed enum, with no page or
screen text in either, so both ride outside the content gate. A metadata key no
exporter names is silently dropped, so the pair is listed in both allowlists a
tool key must pass: `Mapper.tool_span/3`'s `Map.take` and
`TraceFile.normalize("tool_exec", …)`. The JSONL handler needs nothing — it
writes a tool exec's metadata whole.

Their **types differ by seam**, and both are pinned by tests. `cu_session` is
always a string. `outcome` is an **atom** on the live path (the emitter's enum,
carried through `Map.take` untouched and rendered by Jason as the bare word) and
a **string** after replay, because the JSONL row it is read back from is JSON.
Everything downstream treats the two alike; a consumer that compares `outcome`
must accept both spellings rather than assume the live one.

### What a `computer_use` exec row may carry

The whole of it, derived from `Tools.ComputerUse`'s `@receipt_facts` and the two
putters beside it. Every field below is a closed word, a boolean, a bounded
count or an opaque id, and every one of them is named in **both** allowlists
(`Mapper.tool_span/3` and `TraceFile.normalize("tool_exec", …)`) — a key that is
in neither is written to the JSONL stream and then dropped by replay and by
Opik, which is a field nobody can count. A field is **absent** rather than
defaulted whenever its fact was not established.

| Field | Values | Present when | Means |
|---|---|---|---|
| `action` | the model's action name | every call | which verb was asked for |
| `cu_session` | `cua_…` string | the session was registry-registered | which session drove it |
| `outcome` | `refused \| performed \| performed_unverified \| unknown \| read \| already` | every call | what happened to the INPUT; `already` is a verb on a control that sent nothing because the control already held the asked state (M86 P2) |
| `courtesy` | `off \| na \| unavailable \| proceeded \| deferred \| yielded \| paused` | every call | what the coexistence arbiter did about a person at the machine: nothing to do, not applicable, no idle signal, went ahead, waited for them, stepped aside, or the seat was already handed back |
| `observation_age_ms` | non-negative integer | the action named an image | how stale that image was when it was sent |
| `geometry_refusal` | `observation_required \| addressing_conflict \| unknown_observation \| expired_observation \| stale_observation \| point_outside_observation \| capture_geometry_mismatch` | an addressing or geometry gate refused | which one, countable without parsing a sentence |
| `input_method` | `ax \| foreground_hid` | the helper reported a receipt | by which mechanism the input went out |
| `effect` | `verified \| changed \| not_observed \| unknown` | the helper observed the result | what it observed, never inferred; `changed` is a protocol-12 verb's read-back showing what was asked |
| `check_kind` | `image \| semantic \| none` | the action came back with a check | which evidence it carried |
| `check_changed` | boolean | an image check could compare two hashes | whether that view differs from the one acted on |
| `cu_input_ms` / `cu_settle_ms` / `cu_capture_ms` / `cu_encode_ms` | non-negative integers, dropped above the outer call deadline | the helper timed that phase | what each phase of the action cost |
| `target_kind` | `window \| desktop` | a target is bound, which needs `[fermix_core.computer_use] background` on; absent on every row otherwise | what the action was pointed at |
| `cu_mode` | `background \| foreground` | the action produced a result rather than a refusal; reads `foreground` until a window is bound, so `background` is the value that needs the flag | how the input reached the screen: inside a bound window through accessibility, or in front of the person |
| `cu_verb` | `press \| set_value \| focus \| select \| toggle \| expand \| collapse \| scroll_to \| type` | the call named a verb on a control (`type` only with an `element_ref` or a mark, on a helper whose `input_methods` include `ax`), refused ones included | which semantic verb was sent (M86 P2) |
| `cu_surfaces_count` | non-negative integer | the helper looked for open surfaces after input it dispatched | how many dialogs, alerts, menus and popups the action left open; never their names |
| `cu_truncated` | `nodes \| depth \| time` | an `elements` or `wait_for` listing stopped before the tree did | why the walk was cut short |
| `cu_ax_messages` | non-negative integer | the helper counted the walk's accessibility messages | what the walk cost |
| `computer` | a computer's device id | the call drove the screen of one of the home's computers (M97 §6.4) | whose screen it was; each step of it is also an invocation run on that computer (*Computer invocations*), so one call can be several `inv_` runs there and is still exactly one exec row here |

`control_origin` is the one addition to the **lifecycle** rows: on
`session_pause` and `session_resume` it is `:command` when a chat `/pause` or
`/resume` did it and `:indicator` when the person pressed the button on the
helper's own on-screen panel. It is beside `origin`, never instead of it —
`origin` is the session's attended origin (`:interactive`, `:voice`) on every row
of the family, and overwriting it would make the row lie about where the session
came from.

**Nothing read off the screen is ever in any of these.** No window title, no
application name, no control label, no typed text, no value a `set_value`
carried, no image data — whatever the content-capture posture. Those are content:
they ride the model's side of the wire and the capture gate, never always-on
metadata.

### What a `computer_task` exec row may carry

Window control on a voice call (M119) is one capability, `computer_task`,
which Fermix carries out itself on the call's scope: `ComputerTask.Executor`
reads the window, sends each change and checks it; a model is called only
when the planner model the owner chose reads a command the matcher refused
(M119 S6b), at most once. Its
scope has a computer-use session of its own, a `cua_…` run like any other
(the lifecycle above, `agent: "computer_task"`, a Stop recorded as its
`session_pause`). One invocation is exactly **one** `[:fermix, :tool, :exec]`
under the name `computer_task`, emitted by `Tools.ComputerTask.execute/2`
through `Tools.Telemetry.exec/5` under the turn that invoked it, refusals
and crashes included. The executor's own requests to the helper are not exec rows and
not model calls: they are the counts below. The only
`[:fermix, :provider, :call]` on its path is the planner model's one call,
when it is made (*Window planner*, above): `agent: "window_planner"`, under
the turn's own `voice_delegation_<n>` session and the call's
`parent_session`, so it nests under the delegation. The turn ends as every
hand-off does: one `[:fermix, :agent, :message]` on its
`voice_delegation_<n>` session, which closes the delegation's root under the
call, with `iterations` 0 and `total_tokens` 0 (the turn's own loop called no
model; a planner call's tokens are on its own provider event), its own
`duration_ms`, `silent` false, and its input and reply content-gated as every
turn's.

The row carries no `:input` or `:output` preview, whatever the capture
posture: the instruction is the owner's words and the result sentence names
the window's controls, and may carry a planner model's refusal or its
provider's error in the vendor's own words, which can echo both. Every field below is a closed word, a boolean, a
count or an opaque id, and every one is named in both allowlists
(`Mapper.tool_span/3` and `TraceFile.normalize("tool_exec", …)`). The words
are atoms on the live path and strings after replay, as `outcome` is above.

| Field | Values | Present when | Means |
|---|---|---|---|
| `dispatched_by` | `engine` | every invocation | the engine carried it out, not a model's tool loop |
| `error_code` | `crashed` | the task raised or exited before it had an outcome; the call then raises on | no outcome was reached, so no `ct_*` field is present |
| `ct_status` | `verified \| needs_owner \| partial \| blocked \| stopped \| failed` | every invocation that reached an outcome | the outcome's status (`ComputerTask.Outcome`) |
| `ct_reason` | an `Outcome.reasons/0` code, or `nil` when verified | every invocation that reached an outcome | why it is not verified |
| `ct_helper_code` | a compux refusal code (`Compux.Protocol.refusals/0`), e.g. `control_surface_unavailable` | `ct_reason` is `helper_failed` and a helper's refusal ended the task; absent on every other reason, which says why itself | which refusal the vague bucket holds; a fixed protocol word, never the refusal's detail, which names the window |
| `ct_goals` / `ct_done` | non-negative integers | every invocation that reached an outcome | goals in the plan (0 before there was one), and goals carried out |
| `ct_reads` / `ct_writes` | non-negative integers | every invocation that reached an outcome | requests the executor handed to the scope's session, by kind |
| `ct_refusals` | non-negative integer | every invocation that reached an outcome | of those, how many the session or the helper refused |
| `ct_verifications` | non-negative integer | every invocation that reached an outcome | goals a positive read-back confirmed |
| `ct_stops` | non-negative integer | every invocation that reached an outcome | requests a Stop, a new revision, the scope's end or its owner's ended |
| `ct_read_ms` / `ct_write_ms` | non-negative integers | every invocation that reached an outcome | time spent reading and writing, on one monotonic clock |
| `ct_any_input` | boolean | every invocation that reached an outcome | whether any input may have gone out |
| `ct_last_dispatch` | `not_sent \| sent \| partial \| unknown` | every invocation that reached an outcome | what the helper said of the last input that matters (`Outcome`) |
| `ct_planner` | `matcher`, or a planner model's entry ID (`PlannerModels`, e.g. `openrouter_qwen_4_35b`) | an invocation whose command was read; absent when the request ended before anything read it (refused at the executor's admission, a scope that stopped, an instruction that is not text) | who read the command: the matcher, its refusal included whatever is saved, or the entry the owner chose once the command went to it, whether it was refused at the planner's admission check, sent nothing for lack of time, or asked (`ComputerTask.Planning`) |
| `ct_planner_ms` | non-negative integer | a planner model was asked | the planner call's latency, on the planner's clock |
| `cu_session` | `cua_…` string | the request reached the scope's session while it was registered | which session drove it |

## Computer invocations

A server engine asks a linked computer engine to run a capability over the link
(`invoke_open` … `invoke_result`, M97 §6), and on the **computer** that
invocation is a **run kind**: `session_id = "inv_<invocation id>"`, minted by
`FermixCore.Computers.Telemetry.session_id/1`. The id is itself `inv-` and 26
base32 characters, so a session reads `inv_inv-…`. Every emission goes through
`FermixCore.Computers.Telemetry` — never hand-rolled — and the bookends are
`[:fermix, :computer_invocation, :start | :complete | :error]`.

**Which bookend closes the run is the diagnosis.** Every invocation the computer
answers opens with `:start` and closes with exactly one bookend: `:complete` for
`ok`, `cancelled` and `refused`, `:error` for `failed`, `timed_out` and
`unknown`. A refusal is the computer answering, not the run failing, so it
closes with `:complete` and its `refusal` word; its bookend is emitted **before**
the answer goes, so the computer's record of a refusal never depends on the
answer reaching the server. Measurements: `duration_ms` (a placeholder `0` on the
opener, which the exporter never exports) and, on a bookend, `result_bytes`.
Metadata is a fixed allowlist: `session_id`, `parent_session`, `capability`,
`op`, `origin`, `epoch`, and on a bookend `status` and `refusal` (absent unless
refused). Never the arguments, the result or the target: those are content, and
the computer's journal holds the target.

The run is **always a root on the computer's own trace, and `parent_session`
rides as correlation metadata, never as a parent**. The turn that asked is on
another machine's trace — the server's — so there is nothing on this one to nest
under; and a turn's id is minted per engine, so the same id can name an unrelated
turn of the computer's own, and nesting under it would file the invocation in
that turn's trace and let the bookend ship that turn early.
`Trace.TelemetryHandler` registers the three as `agent_event` rows
(`computer_invocation_start | _complete | _error`, each row's `agent` the
capability); `FermixOpik` binds them (`infer_kind("inv_" <> _)` →
`:computer_invocation`, the root opening on `:start` and closing through
`close_root` on `:complete` and `:error` with the fields
`Mapper.computer_invocation_root/3` builds, `error_info` on `:error` alone,
replay in `TraceFile`). The id prefix is minted outside `fermix_opik`; keep it in
lockstep with the exporter's clause, or a bookend arriving without its opener
reads as a `:subagent` phantom root. An invocation that outlives the exporter's
idle TTL ships its root then, and its bookend opens a continuation root under the
same id, as a computer-use session's does; the JSONL stream is the complete
record.

**On the server an invocation is one tool exec.** The model's one call that
invokes a computer is one ordinary `[:fermix, :tool, :exec]` under the *turn's*
session, and its metadata gains four keys from
`Computers.Outcome.exec_metadata/1`: `computer` (the computer's device id),
`invocation` (the invocation's id), `invoke_status` (how it ended) and `refusal`
(absent unless refused). Two ids and two closed words, never the target or the
arguments, so all four ride outside the content gate; the bare `invocation` id is
how a reader finds the computer's `inv_<id>` root. A metadata key no exporter
names is silently dropped, so the four are listed in both allowlists a tool key
must pass: `Mapper.tool_span/3`'s `Map.take` and
`TraceFile.normalize("tool_exec", …)`. As with `outcome`, their **types differ by
seam**: `invoke_status` and `refusal` are atoms on the live path and strings
after replay, both pinned by tests, so a consumer that compares them must accept
both spellings. A tool that ran on the computer and failed (a command that exited
non-zero, a path its sandbox refused in the tool's own words) is `invoke_status:
failed`, never `ok`, on this row and in the computer's journal; its `success` is
false and its `error_summary` the first 500 characters of the tool's error, while
the model still reads the whole error.

A `browser` call on a computer (M97 §6.4) may make more than one invocation: a
sign-in's lookup and its fill, a fill and the submit that follows it. It is
still the model's one call and one exec row, under `browser`, whose
`invocation`, `invoke_status` and `refusal` are the **last** invocation's (the
one whose answer the model reads), and whose `backend` is the computer's own
browser (`cdp` or `fermix_app`). A row whose call was refused before any
invocation carries `computer` alone. When a turn whose browser ran on a computer
ends, the server's `Browser.ComputerTurn` tells that computer with one more
invocation, `browser.end`, which no model call made and so has no exec row; it
is a root on the computer like any other.

A call the home refused **before** anything was sent (`Computers.Choice`, M97
§6.5) has no invocation, so it carries none of the four: its exec row carries
`computer_refusal` instead, one closed word, a string on both seams: `away`,
`ambiguous`, `no_such_computer`, `not_offered` or `settings_only`
(`Choice.refusals/0`), beside the `computers` pre-execution marker (see "Proving
a policy denial"). Never the computer's name the call carried, which is the
model's argument and content. It is in both allowlists with the four.

Two invocations come from no model call (M99 §10.1). A notification the
server's reminder rail shows on a computer is the `notifications` capability,
op `post`: on the computer an ordinary `inv_<id>` run with
`capability: "notifications"`, origin `background` and `parent_session`
`reminder-<reminder id>` (or `notification-<key>` for one with no reminder),
its target never the text. Its op `ready`, asked when a reminder for the
computer is stored, carries the storing turn's origin and session; it is no
thing Fermix did there, so the journal holds no row for it, while its bookends
still run. A Snooze pressed on such a notification goes the other
way, a computer's request of the home's `reminders` service, op `snooze`,
origin `computer`, under an id `snz-<24 hex>`: the server's
`Desktop.InvokeFamily` opens and closes its run with the same three bookends,
`parent_session` absent, as it does for `history.submit`. Neither adds an event
name, a metadata key or an exporter clause.

## Content (prompts / responses / tool IO)

Attach bodies **only** behind `FermixCore.Telemetry.capture_content?/0`, and
shape them with `FermixCore.Telemetry.preview/1`. With capture **on** (the
default) `preview/1` passes content through whole; with capture **off** it
bounds everything (2k chars, default inspect limits). Capture-on also enriches
some emitters: a failed browser action attaches the profile's recent
console/JS-exception buffer to its error details.

`config/runtime.exs` is the **one place** the default is decided — on unless
`FERMIX_TRACE_CONTENT=0`. Bodies never leave the machine: the JSONL lives under
a `0700` `FERMIX_HOME` and the Opik instance is local, so the privacy argument
for a lean default does not apply, and a trace missing the request and the
response cannot answer the questions traces exist for. The cost is disk — a
busy day's `tool_exec.jsonl` runs to tens of MB with content on, and
`FermixCore.Trace.Retention` keeps 14 days and at most 1 GiB, unless the owner
turns on Keep every trace (`[fermix_core.trace_retention] keep_all`), which
removes nothing, bodies included. The test env pins
it off (`config/test.exs`) so every content assertion in the suite establishes
its own precondition.

**Name a body one of `FermixCore.Trace.body_keys/0`** (`input`, `output`,
`task_summary`, `query`, `content`, `context`, and the shell tool's
always-on `command`). An Always On server's disk is
one its hosting provider can read, so there `Trace` writes those fields to the
day's `<type>.bodies.jsonl`, kept about a day (through the previous UTC day),
and the rest of the row to
`<type>.jsonl`, kept 14 (M75 L20); Keep every trace keeps both. A body under any other name stays with its
row for 14 days on the server: add the name to `body_keys/0` (and the
`observability` self-knowledge reference) rather than inventing one.

A field carrying user content obeys this switch even when it is not shaped by
`preview/1` — `agent_task_start` / `skill_invoke` `task_summary` is the one that
did not, and now does.

---

## When does the `fermix_opik` exporter also need a change?

The exporter lives **in-umbrella** (`apps/fermix_opik`, dev-only opt-in via
`FERMIX_OPIK_ENABLED` for Opik and `FERMIX_ARIZE_PHOENIX_ENABLED` for Arize
Phoenix), so its mapper/test changes land in the same diff and the same
`mix test` gate as the provider work.

**One update, not one per destination.** Both destinations receive the one
closed trace `FermixOpik.Aggregation` builds; Opik takes it as it is, and
`FermixOpik.ArizePhoenix.Spans` translates it field by field into Phoenix spans
(golden: `apps/fermix_opik/test/fixtures/arize_phoenix_contract.json`). So a
new event or run kind is wired once, in the aggregation, and reaches both. The
Phoenix translation changes only when the closed trace's own shape gains a
field. The dividing line:

| You added… | Plugin change needed? |
|---|---|
| A tool that uses `Tools.Telemetry.exec` | **No** — it reuses `[:fermix, :tool, :exec]`, already handled |
| A provider that uses `Providers.Telemetry.emit_call` | **No** (but add a new provider's `provider_string/1` mapping for cost) |
| A genuinely **new event name** you want in Opik | **Yes** — three edits: add it to `FermixOpik.Reporter`'s `@events`, handle it in `FermixOpik.Aggregation.apply_event/5`, **and** give it a span/trace builder. Reporter+Aggregation alone is not enough: there is **no global metadata allowlist** — every builder in `FermixOpik.Mapper` hard-codes its own `Map.take`/`drop_nil` key set, so a key no builder names is silently dropped |
| A new **run kind** (new lifecycle events) | **Yes** — same as above, plus decide root-vs-nested via `parent_session` |

Independently of Opik, **any** new event name that should appear in the JSONL
trace stream must be registered in `FermixCore.Trace.TelemetryHandler`
(`event_definitions/0`) — this is not exclusive to new run kinds. Follow the
per-family shape: the owning emitter exposes a private `@trace_event_definitions`
list plus `trace_event_definitions/0`, and the handler appends it. `Trace.record/4`
guards `type in [:llm_call, :tool_exec, :agent_event, :channel_msg, :error,
:sandbox_event]`, so a non-tool, non-LLM event uses `trace_type: :agent_event`
with a `trace_event` string, and its `agent_field` must name a metadata key the
emitter actually sets (`:op` for plugin dist, `:name` for timeouts, `:source_id`
for the MCP client) — otherwise every row reads `"unknown"`.

If the plugin doesn't subscribe to an event, that event is simply invisible to
Opik — the live JSONL is unaffected.

## Verify (same discipline as everywhere)

- Write the telemetry assertion **red first, then green** — prove the event
  actually carries `session_id`/the fields you expect before trusting it.
- New exporter handling: extend `aggregation_test.exs` (one trace, correct
  nesting) under `apps/fermix_opik`.
