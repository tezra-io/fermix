# conversation_store: history behind the store's cache

Models one conversation's history as `FermixCore.Memory.ConversationStore`
keeps it: the cache the turns read, the version a compaction's replace must
carry, and the queue of durable writes that follow every change, one writer
task at a time, into the rows `Memory.Repo` commits. Beside them it models a
compaction, which reads a snapshot, writes its checkpoint straight to the
Repo and then replaces the history with the version it read, and two ways
the store dies: on its own, or with the Repo, which `:rest_for_one` takes it
down with. Either way its supervisor starts a new store with nothing in
memory, while a writer the dead store started runs on.

What it is about: the store answers every caller from memory and writes
behind it. The cache is ahead of the database by design while a write is on
its way. The spec checks when the two agree again, what a restart's cold
read then finds, and which of the store's mechanisms each rule rests on: the
load before the first write, the per-conversation order of durable steps,
the clear that leaves the conversation loaded and empty, the version check,
and the replace that deletes only chat messages.

The scene: messages stored before the store starts (`0..StoredRows-1`),
messages the callers append, a clear, and one compaction whose summary is
the message `Summary`. A message's identity stands for its `created_at`: the
store stamps each message as it takes the call, a replace keeps the stamps of
what it keeps and gives the summary the stamp of the last message it
summarizes, and a cold read orders rows by `created_at`. So the set of a
conversation's chat rows is what a reload reads, in order.

The Repo's order: the Repo is one process serving requests in the order they
reach it. A writer sends its request as its task starts, and every store
callback that writes, and every cold load, makes a Repo call of its own
(`configured_repo/1`, or the load). So such a step, and the compactor's
checkpoint insert, comes after every writer request sent before it
(`RepoFree`). The one way round that order is a writer between attempts: its
call was refused or exited, and it sleeps (100 ms, then 200 ms) before its
retry while later requests go ahead of it (`waiting`). A refused attempt
(`WritesCanRetry`) and a Repo that dies under its callers (`RepoCanCrash`)
open that window. One consequence holds throughout: a step waits in the
store's queue only behind a step whose `:DOWN` the store has not yet handled,
or behind one between attempts. The model leaves out the instant between a
writer task's start and its first request, so in the model nothing but a
retry can put two tasks' requests out of order (see "What holds").

The modules it describes:
- `Memory.ConversationStore`: `handle_call` for `add_message`,
  `append_stopped_marker`, `clear`, `replace_history`, `get_history` and
  `get_history_snapshot`; `ensure_loaded/2` and `load_conversation/3`, the
  cold load, which reads the newest 1,000 rows when `max_messages` is
  `:infinity` (`repo_read_limit/2`); the version (`stale_history?/3`,
  `bump_history_versions/2`); the order of durable steps
  (`enqueue_durable/3`, `start_next_step/3`, `handle_info` for the step's
  `:DOWN`); a step's Repo call and its bounded retry
  (`do_persist_message/2`, `do_persist_history_operation/2`); what a clear
  and a replace delete (`history_selector/4`); and `configured_repo/1`, which
  asks the Repo whether storage is on inside the store's own callback.
- `Memory.Repo`: `enabled?/1` and `enabled_server/1` (a call with the 5 s
  bound that exits its caller), `insert_message/2`, `get_messages/2`,
  `delete_messages/2` (every row of the conversation, whatever its kind) and
  `replace_messages/3` (one `BEGIN IMMEDIATE` over the rows of one kind).
- `Memory.Compactor`: `create_summary/3` and `persist_checkpoint/5`, which
  inserts the `checkpoint_summary` row itself, from the compaction's process.
- The callers: `Agents.TurnRunner` (`persist_user_message/4`; `commit/4` and
  `commit_turn/4`, which `Gateway.Queue`'s `deliver_response/3` calls in the
  turn's task after the reply is delivered; the preflight and post-delivery
  auto-compactions, `compaction_attempt/5` and
  `commit_compacted_history/5`), and `Commands.Compact` and
  `Commands.New`, which `Gateway.run_commands/5` dispatches at ingress
  (`Commands.dispatch/3`), beside the conversation's running turn.
- `FermixCore.Application`: `start_tree/0` (`:rest_for_one`) and
  `every_boot_children/2`, where `FermixCore.TaskSupervisor`, under which
  every writer task runs, is the second child, `Repo` comes later, and
  `ConversationStore` after it.

## Pins

The `.tla` header pins these sources by hash, so `make -C tla check` reports
the spec STALE when one of them changes. Comments in the spec cite
`path:line` in the files pinned whole and the function in the others:

- `apps/fermix_core/lib/fermix_core/memory/conversation_store.ex`, whole;
- `apps/fermix_core/lib/fermix_core/memory/compactor.ex`, whole;
- `apps/fermix_core/lib/fermix_core/memory/repo.ex`, by function:
  `enabled?`, `enabled_server`, `safely_enabled?`, `insert_message`,
  `get_messages`, `delete_messages`, `replace_messages`, `call`,
  `with_connection`, `insert_message_row`, `fetch_messages`,
  `delete_message_rows`, `replace_message_rows_tx`,
  `replace_message_rows_in_tx`, `insert_message_rows`,
  `delete_message_rows_of_kind`, `finish_message_replace`,
  `rollback_message_replace`, `normalize_message_attrs`;
- `apps/fermix_core/lib/fermix_core/timeouts.ex`, by name: `@repo_call_ms`,
  `repo_call`;
- `apps/fermix_core/lib/fermix_core/providers/failover.ex`, by function:
  `run_chain`;
- `apps/fermix_core/lib/fermix_core/agents/turn_runner.ex`, by function:
  `commit`, `commit_turn`, `run_message_loop`, `persist_user_message`,
  `maybe_preflight_auto_compact`, `preflight_auto_compact_now`,
  `preflight_compact_if_over_threshold`, `compact_preflight_history`,
  `maybe_auto_compact`, `maybe_auto_compact_now`,
  `compact_when_over_threshold`, `conversation_history`,
  `run_auto_compaction`, `compaction_attempt`, `compaction_context`,
  `commit_compacted_history`;
- `apps/fermix_core/lib/fermix_core/application.ex`, by function:
  `start_tree`, `every_boot_children`;
- `apps/fermix_channels/lib/fermix_channels/gateway.ex`, by function:
  `run_commands_or_deliver`, `run_commands`;
- `apps/fermix_channels/lib/fermix_channels/gateway/commands.ex`, by
  function: `dispatch`, `do_dispatch`, `run_command`;
- `apps/fermix_channels/lib/fermix_channels/gateway/queue.ex`, by function:
  `deliver_response`;
- `apps/fermix_channels/lib/fermix_channels/gateway/commands/compact.ex`, by
  function: `execute`, `run_compaction`, `handle_result`,
  `compaction_context`;
- `apps/fermix_channels/lib/fermix_channels/gateway/commands/new.ex`, whole.

The gateway, command and queue pins hold STORE-7's premise: `/new` runs at
ingress beside the running turn, and the post-delivery compaction runs
inside that turn's commit. A change that queues `/new` behind the turn marks
this spec STALE.

## Switches

| Switch | Kind | `TRUE` means |
|---|---|---|
| `StoreCanDie` | environment | the store dies at any step (a raise in one of its callbacks, a cold load the Repo answers with an error among them; an exit from a Repo call inside one, STORE-4's; or the crash of `Prompt.TemplateReconciler`, the one live child between `Repo` and the store, since `HomeSeeder` answers `:ignore`) and its supervisor starts a new one with no conversation, no version and no queue; the writers' requests stay in the Repo's queue |
| `RepoCanCrash` | environment | `Repo` dies, or a sibling before it crashes and `:rest_for_one` restarts `Repo` too: the store goes down with it, and every writer's call in the dead Repo exits and is retried after the writer's sleep |
| `WritesCanRetry` | environment | a durable step's Repo call is refused once, and the writer sleeps before its next attempt (with the registered Repo, an exit means the Repo died, which is `RepoCanCrash`) |
| `WritesCanFail` | environment | a durable step's Repo call is refused, or exits, on every one of its attempts |
| `RepoCanStall` | environment | the Repo is busy past the 5 s bound while a caller's `add_message` is in the store's callback |
| `CompactorRuns` | environment | one compaction runs beside the appends and the clear |
| `OneAtATime` | mechanism | a conversation's durable steps run one at a time, in call order: `enqueue_durable/3` (`conversation_store.ex:617-627`) starts a step only when none is running for the conversation, and `handle_info` for its `:DOWN` (`:250-254`) starts the next; `FALSE` starts each step in a task of its own as the call is taken |
| `LoadFirst` | mechanism | a write to a conversation the store has not loaded loads it first: `ensure_loaded/2` (`:463-470`), called at `:169` and `:177`; `FALSE` appends to an empty entry |
| `ClearLeavesEmpty` | mechanism | a clear leaves the conversation loaded and empty, not absent (`:189-196`); `FALSE` drops the entry, so the next read or write loads the rows |
| `VersionCheck` | mechanism | a replace that carries a version other than the conversation's is refused: `stale_history?/3` (`:494-498`), at `:203`; `FALSE` accepts every replace |
| `ReplaceKeepsCheckpoint` | mechanism | a replace deletes the conversation's chat messages only: `history_selector(:replace, ...)` (`:840-841`) puts `kind: "chat_message"` in the selector `Repo.replace_messages/3` deletes by; `FALSE` deletes every row of the conversation, as the replace did before c75ee1097 |

Two constants shape the scene: `StoredRows`, the messages stored before the
store starts, and `LoadLimit`, how many of the newest rows a cold load reads
(`0` reads them all). Every check but STORE-8's reads them all: the code
does wherever a conversation holds no more than 1,000 chat rows.

A store's death and its restart are one step: between them no caller's call
reaches a store (it exits `:noproc`), and a writer that lands in that gap
lands as it would just after the restart, before any call.

## What holds

Two `holds` checks. `01_history_follows_calls` is the conversation with
appends, a clear and a compaction in any order, writes retried after a
refused attempt, nothing failing for good and the store never dying.
`08_checkpoint_survives_faults` turns every fault on and keeps one rule.

| Rule | Claim it checks | Needs |
|---|---|---|
| `DrainedReloadIsCache` | with every write drained, a reload gives what the cache held: the rows a cold read loads are the store's cache | `LoadFirst` (02, 3 states: an append to a conversation nobody read since the store started caches that message alone) |
| `DatabaseEndsAsCallsDescribe` | "the database ends as the calls describe" (`enqueue_durable/3`'s comment): once every write has drained, the rows are the history the acknowledged calls describe | `OneAtATime` (03, 6 states: a clear's delete lands while the insert of the message added ahead of it waits to retry, and the insert lands after it) |
| `ClearedStaysCleared` | a cleared conversation stays cleared, across a restart too: no store holds a message from before the clear, and once the writes drain no row of one is left for a restart's cold read | `OneAtATime` (04, the same 6 states), `VersionCheck` (06, 7 states: a compaction that read before the clear writes that history back), `ClearLeavesEmpty` (06b, 4 states: with the entry dropped, the next write loads the rows while the delete waits to retry) |
| `ReplaceErasesNoLaterAppend` | a replace that carries an old version erases no later append: no compaction drops, from the cache or the rows, a message appended after it read | `VersionCheck` (05, 7 states) |
| `ReplaceDeletesOnlyWhatItRead` | "a compaction replaces exactly the history it read" (`commit_compacted_history/5`'s comment): its write deletes no row older than its snapshot that the snapshot did not hold | `LoadFirst` (02b, 11 states: the compaction reads the appended messages alone and its replace deletes the stored history) |
| `CheckpointSurvivesItsReplace` | a compaction's checkpoint survives its own replace: once the replace has committed, the checkpoint is there unless a clear deleted it after. In 01 and, with every fault on, in 08 | `ReplaceKeepsCheckpoint` (07 and 09, 8 states: the replace takes the checkpoint the compaction has just written, the code before c75ee1097) |

`DrainedReloadIsCache` and `DatabaseEndsAsCallsDescribe` say different
things. The first is about the cache: it breaks when the cache misses a row
or holds one the rows lack. The second is about the rows: it breaks when an
acknowledged write never lands, even where the cache that held it is gone
too.

What each mechanism check needs beyond the switch it turns off:
- The per-conversation order (03, 04) breaks its rules in the model only
  through a write that waits to retry: with no retries, the Repo's order and
  a writer that sends as it starts keep them. That is a fact of the model,
  not of the code. The model leaves out the instant between a task's start
  and its first request, and in the code nothing orders two tasks' first
  sends, so the queue also closes that race.
- The version check against a clear (06) needs no retried write: a
  compaction that read before the clear is accepted whatever the Repo's
  order.
- The clear that leaves the conversation loaded (06b) needs the delete
  unsent when the next write loads the rows: queued behind a step whose
  `:DOWN` the store has not handled, or between attempts. The shipped trace
  takes the second.

Witnesses, each reachable in 01's world: `Witness_ColdWrite` (10, an append
reaches a conversation the store has not loaded while its rows are stored),
`Witness_ClearBehindWrite` (11, a clear's delete waits behind the insert of a
message from before the clear, which waits to retry),
`Witness_StaleReplaceRefused` (12, a compaction's replace is refused because
the conversation changed after its snapshot), `Witness_AppendBehindReplace`
(13, a message appended after an accepted replace waits behind the replace's
write) and `Witness_CheckpointBesideReplace` (14, the replace commits with
the checkpoint stored beside it).

The existing tests that pin these mechanisms:
- the load before the first write: `conversation_store_load_test.exs`, "a
  message added out of turn lands after the stored history", and "a later
  replace_history keeps the rows the add never loaded";
- the per-conversation order: `conversation_store_durable_order_test.exs`,
  "an add the store takes before the replace's durable write starts keeps the
  replace", "an add the store takes before the clear's durable delete starts
  keeps the clear" and "is never written again after a later replace
  rewrote the history";
- the clear that leaves the conversation loaded:
  `conversation_store_load_test.exs`, "stays cleared while its durable delete
  has not landed";
- the version check: `agents/turn_runner_stale_compaction_test.exs`, "a
  message written while the post-delivery compaction runs is still there
  after it" and its preflight twin; no test drives a clear into that window;
- the replace that keeps the checkpoint:
  `conversation_store_durable_order_test.exs`, "a compaction's checkpoint
  row outlives the replace, and a clear removes it", and
  `compactor_test.exs`, "the checkpoint keeps its place when the compacted
  history reloads from sqlite".

## Findings

Every finding below was walked through the code at this commit. None has been
reproduced on a running daemon. To see a counterexample, run
`make -C tla check SPECS=conversation_store` and open
`tla/out/conversation_store/<check>.txt`. Every pinned counterexample keeps
the Repo's order; where it needs a writer between attempts, its walk says
which failure opened that window.

Five of them touch an open question: what a history write that fails, or
never runs, should mean. There are three readings. (a) As now: the failure
is logged and the cache stays ahead of the database. (b) A writer that owns
the queue and starts before the store, so a store's restart loses nothing
and a writer's restart reloads the cache. (c) A failed write drops its
conversation from the cache, so the next read is the database's. Each
finding says what each reading would change about it. The spec models the
code, which is (a).

### STORE-1: a store that dies with writes queued loses them
- **Severity:** medium. Rare, silent, and the caller was told `:ok`.
- **Status:** open; a product decision (reading (b)).
- **Check:** `20_store_death_loses_queued` (5 states).
- **Counterexample:** a message is added and its insert commits; a second
  message is added before the store has handled the first step's `:DOWN`,
  so its insert queues; the store dies. The new store has no queue, and the
  second message's row is never written.
- **Code:**
  1. `handle_call({:add_message, ...})` (`conversation_store.ex:168-171`):
     `ensure_loaded/2` loads the stored rows, `append_and_persist/5`
     (`:267-282`) caches the message, and `enqueue_durable/3` (`:617-627`)
     starts the insert through `start_next_step/3` and `start_step/2`
     (`:631-653`), a task under `FermixCore.TaskSupervisor` the store
     monitors. The caller has `:ok`.
  2. The writer's `Repo.insert_message/2` commits and the task exits; its
     `:DOWN` joins the store's mailbox behind any call already there.
  3. The second `add_message` is ahead of that `:DOWN`: the conversation's
     entry in `durable` is still there, so its step goes into `pending`
     (`:619-621`). The caller has `:ok`. The same happens, for longer,
     behind a running step that is between attempts.
  4. The store dies before it reaches the `:DOWN`: a raise in any callback
     (a cold load the Repo answers with an error raises, `:489-490`), an exit
     from a Repo call inside a callback (STORE-4), or the crash of an earlier
     sibling, which `:rest_for_one` (`application.ex`, `start_tree/0`)
     carries to every later child. The pending steps live only in the
     store's state (`durable`, `init/1`, `:152-154`); the store traps no
     exits and has no `terminate/2`, and nothing else holds them. Its
     supervisor starts it with an empty `durable`.
- **Impact:** every acknowledged write queued behind a running one is lost,
  in every conversation the store holds, and so is the cache that held
  them: the next turn replays the database without them, and the memory
  review, which reads the Repo, never sees them. A queued clear that is lost
  brings the cleared conversation back.
- **Likelihood:** a step queues behind a step whose `:DOWN` is still in the
  store's mailbox (a busy store's backlog), or behind one between attempts
  (100 ms to 300 ms). The loss needs the store to die in that window.
- **Against the open question:** (a) no change. (b) fixes it: the queue
  outlives the store. (c) no change: a store that dies is not a write that
  failed.
- **Root change:** the queue of acknowledged writes must outlive the store,
  which is reading (b).
- **Test:** in `conversation_store_durable_order_test.exs`, with
  `RecordingRepo` holding the first insert: add the first message (held), add
  the second, stop the store, start a new store over the same Repo, release
  the held insert and wait for it, then read the conversation from a third
  store: the second message is missing although its `add_message` returned
  `:ok`.

### STORE-2: a write the dead store had running lands after the new store has read or written
- **Severity:** medium. The new store serves a history the database does not
  hold, and an insert, a delete or a replace from before the restart lands
  over what the new store did.
- **Status:** open; a product decision (reading (b)).
- **Checks:** `21_store_death_write_beside_read` (5 states, an insert),
  `21b_store_death_delete_beside_read` (4 states, a delete), and the witness
  `21c_witness_old_replace_erases_new_append` (11 states, a replace).
- **The window:** each needs the old writer's request to reach the Repo after
  the new store's. The Repo serves in arrival order and a writer sends at
  once, so that happens when the writer is between attempts. `RepoDies`
  opens that window: the Repo's crash takes the store down
  (`:rest_for_one`), and it also exits every writer's call in it. The call
  is caught (`safe_insert_message/2` and its twins, `:716-732`), and the
  writer sleeps 100 ms, then 200 ms, before its retry
  (`retry_or_log_persist_failure/3`, `retry_or_log_history_failure/3`,
  `:757-795`). Inside that sleep the supervisor restarts the Repo and every
  later child, and a caller's call reaches the new store. The writer task
  survives all of this. It was started with `Task.Supervisor.start_child/2`
  under `FermixCore.TaskSupervisor`, the second child of the root supervisor
  (`every_boot_children/2`), linked to that supervisor and only monitored by
  the store. `:rest_for_one` restarts the children after `Repo`, not those
  before it.
- **The insert (21):** a message is added; the Repo dies before it serves the
  insert, and the writer sleeps. The new store's first read
  (`handle_call({:get_history, ...})`, `:224-228` → `load_conversation/3`,
  `:477-492`) loads rows without the message. The retry then commits it, and
  nobody tells the new store: its predecessor's monitor died with it. Until
  the next restart every turn replays a history without that message. A
  compaction the new store accepts rewrites every chat row from its cache,
  and the message is then gone for good.
- **The delete (21b):** the conversation is cleared; the Repo dies before it
  serves the delete, and the writer sleeps. The new store's first write
  (`add_message` → `ensure_loaded/2`) loads the rows the clear was deleting,
  so the cleared conversation is back in its cache. If that write's insert
  lands before the delete's retry, the retry then deletes the new message
  too: the cache holds the old conversation, and the database holds neither
  it nor the new message.
- **The replace (21c):** a compaction's replace is accepted and its write
  starts; the Repo dies before serving it, and the writer sleeps. The new
  store takes a message (its cold load reads the rows from before the
  replace), and that insert lands. Then the old replace's retry deletes every
  chat row of the conversation and writes the compacted history, so the
  message the new store acknowledged and still caches is gone from the
  database.
- **Likelihood:** needs a Repo crash with a write in flight, and a call
  reaching the new store within the writer's sleep. Rare.
- **Against the open question:** (a) no change. (b) fixes it when the new
  store's first read or write of a conversation is ordered behind the writes
  the writer still holds for it; a writer that outlives the store without
  that order still races it. (c) no change: no write failed for good.
- **Root change:** a store's first read or write of a conversation must come
  after every write of an earlier store for it.
- **Test:** in `conversation_store_durable_order_test.exs`, with
  `RecordingRepo` holding the insert: add a message (held), stop the store,
  start a new store over the same Repo and read the conversation (cold load,
  without the message), release the insert and wait for it; the new store's
  read still lacks the message while the database has it. The delete's twin
  holds a `delete_messages` the same way and adds a message on the new store;
  the replace's holds a `replace_messages`.

### STORE-3: a delete that fails is followed by the steps queued behind it, and the cleared conversation comes back
- **Severity:** medium. `/new` is undone at the next restart, silently.
- **Status:** open; a product decision.
- **Check:** `22_failed_delete_returns_rows` (3 states).
- **Counterexample:** the conversation is cleared and its delete fails on
  every attempt. With every write drained, the rows from before the clear
  are still there for the next cold read.
- **Code:**
  1. `handle_call({:clear, key})` (`:188-200`): the cache holds an explicit
     empty history ("loaded and empty, not absent", `:189-191`), the version
     is bumped, and `enqueue_delete_history/2` (`:533-542`) starts the
     delete.
  2. `Repo.delete_messages/2` answers `{:error, reason}` or exits on each of
     its three attempts (`do_persist_history_operation/2`, `:734-747`;
     `retry_or_log_history_failure/3`, `:777-795`): logged as "conversation
     durable delete failed after 3 attempts", and the task returns normally.
  3. `handle_info` for the `:DOWN` (`:249-260`) starts the next queued step
     whatever the one before it did (`start_next_step/3`), so every message
     added after the clear is inserted beside the rows the clear should
     have removed.
  4. The cache keeps saying cleared, so nothing shows it until the store
     next starts: then the cold read loads the whole earlier conversation
     with the new session's messages after it, and the earlier
     conversation's checkpoints are still there for the next compaction.
- **Likelihood:** needs a delete refused three times: a locked or full
  database, or a Repo that is down for all three attempts.
- **Against the open question:** (a) as now: the cache says cleared, the
  rows say otherwise, and a restart shows the earlier conversation. (b) as
  stated, changes nothing for a delete that fails; whether the writer
  retries a delete, or holds the steps behind one that failed, is part of
  what (b) would have to say. It does keep a store's restart from losing a
  queued delete (STORE-1). (c) the next read loads the earlier rows at once:
  `/new` visibly fails right away instead of at the next restart, and the
  cache and the rows agree on a conversation that is not cleared.
- **Root change:** a clear's delete that cannot commit must not be followed,
  silently, by writes that assume it did.
- **Test:** in `conversation_store_durable_order_test.exs`, beside "a clear
  with nothing after it stays cleared after a restart": a trigger that aborts
  every `DELETE` on `messages`, as `refuse_inserts_of/2` does for inserts;
  clear, add a message, wait for the durable writes, then read from a new
  store: today the stored history comes back with the message after it; the
  rule wants the message alone. `conversation_store_load_test.exs`, "stays
  cleared while its durable delete has not landed", pins the cache's side of
  today's behaviour.

### STORE-4: a Repo busy past 5 s exits the store from inside its own callback
- **Severity:** medium. A slow Repo becomes a restart of the store and of
  every child after it.
- **Status:** open; a plain defect.
- **Check:** `23_slow_repo_exits_store` (5 states), with no crash of the
  store's own (`StoreCanDie = FALSE`).
- **Counterexample:** a message is added and its insert commits; a clear is
  taken before the store has handled the insert's `:DOWN`, so its delete
  queues; the next `add_message` finds the Repo busy past its bound and the
  store exits. The queued delete is lost.
- **Code:**
  1. As STORE-1, steps 1 to 3, with the clear as the queued step.
  2. `add_message`: `append_and_persist/5` → `enqueue_persist_message/6`
     (`:515-531`) → `configured_repo/1` (`:600-608`). The store's `repo` is
     the registered name `Repo` (`init/1`'s default, `:156`; the child is
     started with no options), so this is `Repo.enabled_server/1` →
     `safely_enabled?/1` → `enabled?(server: Repo)` → `GenServer.call(Repo,
     :enabled?)` with the 5 s default (`repo.ex`, `enabled?`,
     `enabled_server`, `safely_enabled?`; `Timeouts.repo_call/0`). The Repo
     serves every request in order, so a call waits behind every request
     ahead of it; past 5 s it exits with `{:timeout, ...}`, which
     `safely_enabled?/1` does not catch (it catches `:noproc`, `:normal`,
     `:shutdown`). The exit leaves `handle_call` and ends the store. While it
     waits, the store handles nothing else, so the queued delete is still
     queued when it goes.
  3. `FermixCore.Supervisor` (`:rest_for_one`) restarts the store and every
     child after it in `every_boot_children/2` (`Store`, `SecretWriteLog`,
     ..., `AgentSupervisor`, `MainAgent`) and, in a daemon, every daemon
     child, the control socket among them. The queued steps are gone
     (STORE-1), the versions start again (STORE-6), and the caller's own
     call exits.
- **Scope:** every store callback that writes asks the same question:
  `add_message` and a marking `append_stopped_marker` through
  `enqueue_persist_message/6` (`:516`), `clear` through
  `enqueue_delete_history/2` (`:534`), and an accepted `replace_history`
  through `enqueue_replace_history/4` (`:545`). The cold load has the same
  exposure: `load_messages_from_repo/3` (`:879-908`) makes the same
  `enabled_server/1` call and a `Repo.get_messages/2` with the same default
  bound, and `load_conversation/3` raises on any error the Repo answers
  (`:489-490`).
- **The same in the compaction's own process:** `Compactor` makes its Repo
  calls with the same exit-on-timeout default. `latest_checkpoint/1`
  (`compactor.ex:284-292`) calls `Repo.enabled_server/1` and
  `Repo.get_messages/2`. `persist_checkpoint/5` (`:322-342`) calls
  `enabled_server/1`, then `Repo.insert_message/2`, then the resource
  registry's commit. Their `with ... else` clauses match returned errors, not
  exits, and nothing above them catches one: `compaction_attempt/5`,
  `Failover.run_chain/3`, `run_auto_compaction/5` and the turn's commit or
  preflight all let it through. A Repo busy past 5 s therefore exits the
  turn's task. In the preflight compaction (`run_message_loop`) that happens
  before the turn's main call and before its user message is persisted. In
  the post-delivery compaction it happens after the reply. In `/compact`, the
  ingress process exits. A timed-out insert still commits when the Repo
  reaches it (`call/2`'s comment: a request "still runs when the Repo
  reaches it, however late"), so it leaves a checkpoint with no replace
  behind it. A `/stop` during the post-delivery compaction ends the task at
  the same points, since the commit comes before the turn claims its
  outcome. What such a checkpoint leaves is under "Not modelled".
- **Impact:** beyond this conversation: every conversation's cache and
  queue, a cascade through every later child, and, in the compaction's
  process, a turn that fails because the Repo was slow.
- **Likelihood:** the exit happens whenever the Repo falls 5 s behind while a
  history call is in the store or a compaction is reading or writing its
  checkpoint; `Repo.periodic_opts/2` exists because periodic workers met
  that bound. Losing an acknowledged queued step in it is narrower: one must
  be queued behind a step whose `:DOWN` the store has not handled, or one
  between attempts.
- **Against the open question:** (a) no change. (b) removes the loss of
  queued steps, but the store still exits and every later child restarts.
  (c) no change.
- **Root change:** no Repo call with an exit-on-timeout bound inside the
  store's callbacks, for the storage-on question and for the cold load; and
  none in a compaction whose exit would end the turn.
- **Test:** in `conversation_store_test.exs`: a Repo stand-in registered under
  a name (a pid skips the question, `configured_repo/1`'s pid clause) that
  never answers `:enabled?`; `add_message` from a caller the test does not
  link; assert the store's `:DOWN` with a `{:timeout, {GenServer, :call, [_,
  :enabled?, 5000]}}` reason within a named bound of 10 s.

### STORE-5: a write that fails after its retries leaves the cache ahead of the database
- **Severity:** low to medium, depending on the write: a lost insert is a
  message gone at the next restart.
- **Status:** open; this is the open question itself.
- **Check:** `24_failed_write_cache_ahead` (3 states).
- **Counterexample:** a message is added and its insert fails on every
  attempt. With every write drained, the cache holds the message and the
  rows do not.
- **Code:** `do_persist_message/2` (`:694-709`) gets `{:error, reason}` or
  an exit; `retry_or_log_persist_failure/3` (`:757-775`) tries twice more,
  logs "conversation durable write failed after 3 attempts", and the task
  returns normally. Nothing reaches the caller, who had `:ok`, or the cache.
  The next step starts (`handle_info`, `:249-260`). The message lives in the
  cache until the store next starts. A failed replace rolls back whole
  (`finish_message_replace/2`), leaving the compacted cache over the rows it
  meant to replace and the checkpoint beside them; a failed delete is
  STORE-3.
- **Against the open question:** (a) the rule is false by design until a
  restart shows the difference. (b) a store's restart loses nothing and a
  writer's restart reloads the cache; a write that fails and is logged
  without the writer restarting is unchanged unless (b) also says what a
  failure does. (c) the rule holds: the next read is the database's. The
  turn in progress then loses its own message from what the next turn
  replays.
- **Test:** `conversation_store_test.exs`, "keeps in-memory history and
  returns when durable write fails", pins today's behaviour; whichever
  reading is chosen, the same test with a read from a new store afterwards
  pins it.

### STORE-6: versions restart at 0 with the store, so a compaction from before the restart passes the version check
- **Severity:** medium. An acknowledged message is erased from the cache and
  the database.
- **Status:** open; a plain defect.
- **Checks:** both run with a store that dies on its own and no write ever
  retried, so every step keeps the Repo's order and neither trace needs a
  retry window.
  - `25_restart_resets_version` (9 states), one stored message, on a
    proposed rule, `ReplaceAcceptedByItsStore`: the version check read across
    restarts, under which a replace is accepted only by the store whose
    version it read, since no other store can tell whether the history
    changed. Its trace is the coincidence of numbers below. With one stored
    message no snapshot of two messages is taken at version 0, so this check
    cannot see the version-0 form.
  - `25b_restart_resets_version_at_zero` (8 states), two stored messages, on
    `ReplaceErasesNoLaterAppend`: the version-0 form, with the message it
    erases.
  Both hold, and no other check changes, when a new store's version, an
  absent entry's included, is one no earlier store gave out. A fix that only
  keeps each store's bumps in a range of its own, while an absent entry
  still reads 0, makes 25 hold and leaves 25b violated.
- **Counterexample (25):** a reply is added and its insert commits; the
  compaction reads the history at version 1 and writes its checkpoint; the
  store dies; the new store takes a message (its own version 1) and its
  insert commits; the compaction's replace with expected version 1 is
  accepted, and drops the message the new store took.
- **Counterexample (25b):** the compaction reads the two stored messages
  from a store that has not changed the conversation, so at version 0; the
  old store takes a message and its insert commits; the checkpoint commits;
  the store dies; the new store reads the conversation, which bumps no
  version, so it is still at 0, and accepts the replace. The replace drops
  the message the old store took from the cache and, when it lands, from
  the rows. No number has to coincide: an absent entry reads 0 in every
  store, and reads do not move it.
- **Code:**
  1. `add_message`: the version becomes 1 (`bump_history_version/2`,
     `:500-507`), and the insert commits.
  2. The compaction's snapshot, `get_history_snapshot/2` (`:234-240`), gives
     the history and version 1. It comes from the post-delivery compaction
     (`commit_turn/4` → `maybe_auto_compact/4` →
     `compact_when_over_threshold/4` → `conversation_history/2`), from the
     preflight one in `run_message_loop`, or from `/compact`
     (`Commands.Compact.execute/3`, `compact.ex:35-36`). The summary call to
     the provider follows, taking seconds, then `persist_checkpoint/5`.
  3. The store dies. `init/1` starts `history_versions` empty (`:151`), and
     a conversation with no entry reads as version 0 (`:238`, `:497`). The
     compaction runs in its caller's process: a turn task under the channels
     application's turn supervisor, or the command's ingress process. The
     store's restart does not end either.
  4. The new store takes an `add_message` for the conversation (a check-in, a
     heal run's notice, another client's message): `ensure_loaded/2` reads
     the rows, the message is appended, and the version becomes 1. Its
     insert commits.
  5. `replace_history/3` with `expected_version: 1`
     (`commit_compacted_history/5` or `Commands.Compact.handle_result/2`):
     `stale_history?/3` compares 1 with 1 and accepts. The cache becomes the
     compacted history of the old snapshot, without the new message, and the
     replace deletes its row with every other chat row.
  The same holds when the new store's one change is a clear: the replace
  then writes the history from before the clear back. In the version-0 form
  (25b) steps 1 and 4 fall away: the snapshot reads version 0 because the
  store loaded the conversation and has not changed it, and the new store
  reads 0 because it has no entry for it (`:238`, `:497`).
- **Likelihood:** a store death during a compaction's summary call. The
  coincidence of numbers (25) is rare. The version-0 form (25b) needs none.
  A `/compact` of a conversation the store has loaded and not changed reads
  version 0: the first one after a restart, or on a conversation only read
  since. Then any store death during the summary makes the new store accept
  the replace, if the new store has not changed the conversation before the
  replace arrives (reads do not count). What the replace erases is whatever was added after the
  snapshot. A turn's own compaction does not read 0. The post-delivery
  snapshot follows the reply's append. The preflight one runs only when
  `MainAgent` holds the conversation's context tokens from an earlier turn
  (`last_context_tokens`, `main_agent.ex:400`), which it keeps in memory and
  loses with every restart of the store, a later child. That earlier turn
  then ran under the same store and changed the conversation.
- **Against the open question:** none of the three readings touches it.
- **Root change:** a version that cannot repeat across starts of the store,
  so a snapshot taken from an earlier store is always stale; and an absent
  entry must not read the same in two stores, or the version-0 form stays.
- **Test:** in `conversation_store_test.exs`'s "durable persistence": add a
  message, take a snapshot (version 1), stop the store, start a new one over
  the same Repo, add a second message, then `replace_history/3` with the
  compacted snapshot and `expected_version: 1`: today `:ok` and the second
  message is gone; the rule wants `{:error, :stale_history}`. The version-0
  twin: seed two rows, take a snapshot on a store that changed nothing
  (version 0), add a message and wait for its row, stop the store, start a
  new one, and replace with `expected_version: 0`.

### STORE-7: a compaction that read the history before a clear writes its checkpoint after it
- **Severity:** medium. The cleared conversation comes back into the new
  session's summaries.
- **Status:** open; a plain defect.
- **Check:** `26_checkpoint_after_clear` (8 states), in 01's world.
- **Counterexample:** a reply is added and its insert commits; the
  post-delivery compaction reads the history; the owner sends `/new`; the
  clear's delete commits; then the compaction's checkpoint insert commits.
  Its replace is refused as stale, and the checkpoint stays.
- **Code:**
  1. The Queue's `deliver_response/3` delivers the reply and calls
     `commit/4` in the turn's task. `commit_turn/4` adds the reply
     (`turn_runner.ex:231`), then runs `maybe_auto_compact/4` →
     `compact_when_over_threshold/4` → `conversation_history/2` for the
     snapshot. `run_auto_compaction/5` → `compaction_attempt/5` →
     `Compactor.compact/2` → `create_summary/3` (`compactor.ex:110-119`) then
     calls the provider.
  2. `/new` runs at ingress, not through the conversation's turn queue:
     `Gateway.run_commands_or_deliver/5` → `run_commands/5` →
     `Commands.dispatch/3` → `run_command/6` → `Commands.New.execute/3`
     (`new.ex:23-30`) → `ConversationStore.clear/2`. The version is bumped
     and the delete starts.
  3. The delete commits: `Repo.delete_messages/2` removes every row of the
     conversation, checkpoints included.
  4. The summary returns and `persist_checkpoint/5` (`:322-342`) inserts a
     `checkpoint_summary` row stamped now (`checkpoint_attrs/3`,
     `:375-395`). The insert goes straight to the Repo, outside the store's
     order and its version check.
  5. `commit_compacted_history/5` → `replace_history/3` is refused as stale
     and logged; nothing removes the checkpoint.
- **Impact:** `Repo.delete_messages/2`'s doc says "a cleared conversation
  keeps no checkpoint for the next one to inherit". The new session's first
  compaction reads the newest `checkpoint_summary` row as its prior
  (`latest_checkpoint/1`, `:284-292`) and folds it into the new session's
  summary (`summary_user_content/3`), so the conversation the owner cleared
  returns to the context.
- **Likelihood:** the window is the summary call of a post-delivery
  compaction, which starts as the reply is delivered, while the owner reads
  it; compaction runs on long conversations, the ones an owner resets.
- **Against the open question:** none of the three readings touches it.
- **Root change:** the checkpoint is written with the replace that commits
  it, under the same version check and order, not beside it; or `/new` waits
  for the running turn, which the gateway pins would show.
- **Test:** in `compactor_test.exs`: take a snapshot, clear the conversation
  and wait for the delete, run `Compactor.compact/2` on the snapshot with a
  stub adapter and a context naming the conversation and the Repo, then
  `replace_history/3` with the snapshot's version: the replace is stale, and
  today the conversation's `checkpoint_summary` rows hold the summary; the
  rule wants none.

### STORE-8: a compaction after a cold load deletes the older rows the load never read
- **Severity:** medium. Durable history that no summary covers is deleted,
  silently.
- **Status:** open; a plain defect.
- **Check:** `27_cold_read_window_erases_rows` (8 states), with two stored
  messages and a cold load that reads the newest one (`StoredRows = 2`,
  `LoadLimit = 1`), and nothing failing.
- **Counterexample:** the first `add_message` after the store starts loads
  only the newest stored row and appends; its insert commits; a compaction
  reads the cache, writes its checkpoint and replaces. The replace's write
  deletes the older stored row, which the snapshot never held and the
  summary does not cover.
- **Code:**
  1. `ensure_loaded/2` (`:463-470`) → `load_conversation/3` (`:477-492`)
     with `state.max_messages`, `:infinity` by default
     (`configured_max_messages/0`). `repo_read_limit/2` (`:874-877`) turns
     that into the backfill bound, 1,000 (`@repo_backfill_limit`), and
     `Repo.get_messages/2` (`fetch_messages/3`: `ORDER BY created_at DESC,
     id DESC LIMIT ?`) returns the newest 1,000 chat rows. They are cached as
     the conversation's whole history (`cache_window/2`). A cold read by
     `get_history/2` or `get_history_snapshot/2` with no limit takes the
     same path (`:220-240`).
  2. The compaction's snapshot is that cache. `Compactor.compact/2`
     summarizes the older part of the snapshot, with the newest prior
     checkpoint as its prior.
  3. `replace_history/3` is accepted, and its write is
     `Repo.replace_messages/3` with `kind: "chat_message"`
     (`history_selector/4`, `:840-841`). `delete_message_rows_of_kind/2`
     deletes every chat row of the conversation, those older than the 1,000
     included, before inserting the compacted history.
- **Impact:** the rows older than the newest 1,000 that came after the last
  compaction are in no summary: the last checkpoint ends before them and
  this compaction never read them. They leave the database, and with it
  history search and the memory review. Before the replace they were already
  out of the replayed history, since the cache held the newest 1,000.
- **Likelihood:** needs a restart (any daemon restart or upgrade) of a
  conversation with more than 1,000 chat rows since its last compaction, and
  then a compaction. Compaction triggers on context tokens, so a
  conversation of short messages crosses 1,000 rows first. With
  `max_messages` set to an integer, the cache itself is that window
  (`append_message/3` trims it, `:437-442`), and every compaction of a
  conversation longer than the window does the same, restart or not.
- **Against the open question:** none of the three readings touches it.
- **Root change:** a replace deletes only the rows its snapshot read (for
  example, the chat rows from the oldest one the snapshot held onward), or
  a cache filled by a bounded read is known to be partial and its replace
  keeps what the read left.
- **Test:** in `conversation_store_load_test.exs`: seed three rows, start a
  store with `max_messages: 2` (its cold read then takes the newest two, as
  it takes the newest 1,000 by default), take a snapshot, `replace_history/3`
  with a summary and the newest message and the snapshot's version, wait for
  the durable writes, and read the stored chat rows: today the oldest seeded
  row is gone; the rule keeps it.

## Done

Every caller has made its calls (all its appends and clears), the compaction
has ended, and no durable step is running or queued, with no `:DOWN` waiting.

## Bounds

One stored message, two appended, one clear, one compaction, one store
death, and a cold load that reads every row (STORE-8's check: two stored and
a load of one). `01_history_follows_calls` holds over 746 distinct states and
`08_checkpoint_survives_faults` over 18,412. With two stored, three
appended, two clears and two store deaths, 01 holds over 8,454 distinct
states and 08 over 3,322,317 (under two minutes).

## Entry points

Every writer of the state the spec models, and where it is:

- The store's cache, versions and queue, all in its own process:
  `handle_call` for `add_message` (`AddMessage`), `append_stopped_marker`
  when it marks (`AddMessage`), `clear` (`Clear`), `replace_history`
  (`Replace`), `get_history` and `get_history_snapshot` on a miss (`Read`,
  `Snapshot`), `handle_info` for a step's `:DOWN` (`HandleDown`), `init/1`
  (`StoreDies`, `RepoDies`, `StallExit`).
- Their callers: `TurnRunner.persist_user_message/4` and `commit_turn/4`'s
  reply, an open loop's check-in (`OpenLoops.CheckIn`), a heal run's notice
  (`Jobs.HealRun`) and the Queue's stopped marker (`Gateway.Queue`) append;
  `Commands.New` clears; `TurnRunner.commit_compacted_history/5` and
  `Commands.Compact.handle_result/2` replace; every reader that misses loads
  (`TurnRunner`, `Delivery.FrozenOrigin`, `Voice.Bridge`). The benchmark
  runners (`Bench.Runner`, `Memory.ConversationWriteBenchmark`) write to
  stores of their own; `Voice.Bridge`'s private store has no Repo.
- The conversation's rows in `messages`: `Repo.insert_message/2` (a writer
  task's insert, `Land`; the compactor's checkpoint, `WriteCheckpoint`),
  `Repo.delete_messages/2` (a writer task's delete, `Land`),
  `Repo.replace_messages/3` (a writer task's replace, `Land`). The one other
  statement that writes `messages` is a migration that renames a channel at
  boot, before any store runs.

## Not modelled

- Other conversations: the store keys the cache, the version and the queue
  by conversation, and a store's death drops every conversation's alike.
- How long a writer sleeps between attempts (100 ms, then 200 ms): a waiting
  writer may wait here across any number of steps, where the code bounds it
  to about 300 ms. Every pinned counterexample that needs a writer between
  attempts needs it only across steps that fit that window (a restart and a
  caller's call); checks 25 and 25b run with none. Also the instant between
  a writer task's start and its first request, when a later request can
  still go first: in the code nothing orders two tasks' first sends, a race
  the per-conversation order also closes; and arrival order across senders,
  taken to be send order.
- A durable step whose task cannot be started (`start_step/2` logs it and
  starts the next): only while `FermixCore.TaskSupervisor` is down, which
  under `:rest_for_one` takes the store down with it. A writer that
  supervisor's death kills has, if it made its Repo call, a request the Repo
  still runs.
- A store with no Repo (`repo: nil`, `Voice.Bridge`'s private store), or a
  Repo that is disabled: nothing durable. A write the store takes while the
  Repo is not registered (after the Repo died and before the supervisor ends
  the store) is cached and never written, since `configured_repo/1` answers
  `nil` on `:noproc`; the store is ended right after.
- A caller's own call into the store: `add_message/4` and its twins call with
  the 5 s default, so a store that is slow to answer (its callback waiting
  on the Repo, or a long mailbox) exits the caller, while the store still
  takes the call when it reaches it. The write is then applied and never
  acknowledged.
- A Repo killed between committing a row and answering: the writer's call
  exits and its retry writes the row a second time. Rows here are a set, so
  a duplicate does not show.
- The content of a summary and the provider call that makes it; a summary
  the provider refuses, which ends the compaction before it writes anything;
  a checkpoint insert the Repo refuses, which is logged while the replace
  goes on.
- A compaction that ends between its checkpoint and its replace: a Repo
  call in the compaction that times out (STORE-4), a `/stop` during the
  post-delivery compaction, or any other end of its process. It leaves a
  `checkpoint_summary` row with no replace behind it and the history
  uncompacted. The next compaction reads that row as its prior and
  summarizes, a second time, the messages it covers. Across a `/new`, it is
  STORE-7's leftover.
- More than one compaction, and the prior a compaction reads beyond STORE-7's
  and the one above.
- The markers a message carries (taint, guest, spoken and the rest): a
  replace and a reload carry them alike.
- Clock steps: `created_at` is taken to grow in the order the store takes
  its calls.
- The root supervisor's restart intensity (three restarts in five seconds by
  default): a child that dies faster than that ends the core application. A
  stalling Repo cannot drive the store there, since each exit first waits
  out its 5 s bound.
- History search and the checkpoint's resource revision
  (`Resource.Registry.commit/5`), which read or record and write no
  conversation row.
