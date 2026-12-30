# conversation_store: history behind the store's cache

Models one conversation's history as `FermixCore.Memory.ConversationStore`
keeps it, and its durable half, `FermixCore.Memory.HistoryWriter`: the cache
the turns read, the version a compaction's replace must carry, the latest
checkpoint the store hands a compaction as its prior, the requests the store
parks behind a load on its way, and the writer's queue of durable steps (an
insert, a clear's delete, a replace with its checkpoint, or a cold load),
run one at a time, each in a task, against the rows `Memory.Repo` commits.
Beside them it models compactions, one after another, each reading a
snapshot (the history, its version and the prior), keeping the newest turns,
summarizing the rest and replacing the history with the version it read, the
checkpoint committing in the replace's own transaction (a request's passes,
when a backlog is more than one summary call takes, are such compactions one
after another); three deaths: the store's on its own, the Repo's, which
`:rest_for_one` takes the store down after, and the writer's, which takes
the Repo and the store with it; and a write that fails for good, which
makes the store forget the conversation. After the store's death or the
Repo's, the writer and its queue stay and the new store starts with nothing
in memory. The Repo's death, the store's stop and the Repo's return are
three steps: `:rest_for_one` stops every child after the Repo, the store
last, before it starts it again; until its stop the store answers what
reaches it and hands each write to the writer; and meanwhile a step waits
for the Repo, in its place in the queue, having spent no attempt. After the
writer's death its tasks end with it and the store starts empty again.

What it is about: the store answers every caller from memory and the writer
writes behind it. The cache is ahead of the database by design while a write
is on its way. The spec checks when the two agree again, what a cold load
then finds, what a compaction keeps and summarizes, and which mechanism each
rule rests on: the load before the first write and its place in the
conversation's queue, the per-conversation order of durable steps and the
writer that holds it past the store's death, the step that waits for a Repo
that is not running, the store that hands every write to the writer whether
its Repo runs or not, the tasks that end with the writer, the store that
asks the Repo nothing, the forgetting after a write that fails for good, the
version check and the version that names its store, the checkpoint that
commits in its replace, the prior that comes with the snapshot, the load
that reads every row, the stored checkpoint a load takes for a history its
summary leads and for no other, the replace that deletes only chat
messages, the compaction that keeps the newest turns, and the load that
puts the summary first.

The scene: turns stored before the store starts (`0..StoredRows-1`), with
the checkpoint an earlier compaction stored beside them, turns the callers
append, a clear, and up to `MaxCompactions` compactions, the i-th writing the
summary `Summary(i)`. A turn's stamp (`created_at`) follows its id, given
when the store takes the turn; a summary takes the stamp of the last turn it
summarizes; a cold read orders rows by stamp. What a summary covers is what
it summarized and what its prior covered, so a turn that left the history is
in a summary or lost. With `StoredLeftBehind`, the stored rows are what a
compaction made before STORE-9's fix left: a turn it kept, then its summary,
stamped after it, then the turns after. Without it the stored turns hold no
summary, so a load that reads them all hands the store no prior, whatever
checkpoint rows are stored (`load_checkpoint/3`). With `StoredCkptOrphaned`,
the stored checkpoint is one a compaction before STORE-7's fix wrote after a
clear: what it covers was cleared, and no stored row is its summary.

The Repo's order: the Repo is one process serving requests in the order they
reach it. A step's task sends its request as it starts, so a step, a write or
a load, comes after every request sent before it (`Served`). The one way
round that order is a task between attempts: its call was refused, its
storage-on question exited past its bound, or the Repo died under it, and it
sleeps (100 ms, then 200 ms) before its retry while later requests go ahead
of it (`waiting`). A step that finds no Repo running is not between
attempts: it waits where it is and runs when the Repo is back
(`WaitsForRepo`). A refused attempt (`WritesCanRetry`, `WritesCanFail`), a
Repo past its bound (`RepoCanStall`) and a Repo that dies under its callers
(`RepoCanCrash`) open that window. The store makes no Repo call; a Repo call
made outside the steps waits for every request sent before it except one
between attempts (`RepoFree`): only the store's own cold load with
`LoadBehindSteps` off, and the compactor's with `CheckpointInReplace` or
`PriorFromSnapshot` off, make one. The model leaves out the instant between a
task's start and its first request, so in the model nothing but a retry can
put two tasks' requests out of order (see "What holds").

The modules it describes:
- `Memory.ConversationStore`: `handle_call/3` (`conversation_store.ex:355-363`),
  which parks a request behind a load on its way (`park/3`, `:444-445`),
  asks the writer for the load of a conversation not in memory for a request
  that needs its history (`needs_load?/3`, `:422-425`; `request_load/3`,
  `:431-442`), and serves any other at once; `serve/2` for each request
  (`:495-554`); `handle_info/2` for a load's answer (`:371-381`), which puts
  the history in memory (`install_history/3`, `:474-479`) and serves the
  parked requests in the order they came (`answer_parked/4`, `:447-464`;
  `serve_parked/2`, `:466-470`), and for a write that failed for good
  (`:392-402`), which forgets the conversation (`forget/2`, `:409-416`); the
  cold load the writer's task runs (`read_stored_history/1`, `:758-769`),
  which reads every chat row of the conversation
  (`load_messages_from_repo/2`, `:999-1011`), puts the summaries first
  (`summaries_first/1`, `:1020-1023`) and, for a history that then begins
  with a summary, reads the newest checkpoint row (`load_checkpoint/3`,
  `read_checkpoint/2`, `:784-798`); the version, which names the start of
  the store that gave it out (`init/1`'s identity, `:297`;
  `history_version/2`, `:840`; `stale_history?/3`, `:831-837`;
  `bump_history_versions/2`); the latest checkpoint the store keeps, set to
  what an accepted replace carries, none included (`accept_checkpoint/3`,
  `:817-820`); the hand-off of each write to the writer
  (`enqueue_persist_message/6`, `enqueue_delete_history/2`,
  `enqueue_replace_history/4`, `enqueue_durable/3`, `:857-945`), which a
  store with a Repo makes, like the request for a load, whether its Repo
  runs at that moment or not, never asking; and what a clear and a replace
  delete (`history_selector/4`, `:967-970`).
- `Memory.HistoryWriter`: the per-conversation queue (`handle_cast/2`,
  `history_writer.ex:123-132`; `start_next_step/3`, `:192-201`), a step's
  answer and the next step (`handle_info/2`, `:141-166`), what it sends the
  store that queued a step (`answer/3`, `:179-185`), a step's Repo call with
  the storage-on question asked in it and its bounded retry
  (`do_persist_message/2`, `do_persist_history_operation/2` and their retry
  helpers; `with_configured_repo/2` and `configured_repo/1`, `:277-418`), a
  load's run (`run/1`, `safe_load/1`, `:221-236`), the wait for a Repo that
  is not running, one rule for a write and a load (`wait_for_repo/2`,
  `:247-263`, a look every 25 ms for as long as the step's store gave it),
  the answer to a call it does not take (`handle_call/3`, `:117-120`), and
  the supervisor that ends the writer and its task supervisor together and
  passes that up (`start_link/1`, `:84-94`).
- `Memory.Repo`: `enabled?/1`, which each attempt of a step asks (a call
  with the 5 s bound that exits its caller, as does one to a Repo that is
  not running, which the step takes for the Repo away), `insert_message/2`,
  `get_messages/2` (the newest `limit` of the selector's kind, or every row
  with `limit: :infinity`, `fetch_limit/1`), `delete_messages/2` (every row
  of the conversation, whatever its kind) and `replace_messages/4` (one
  `BEGIN IMMEDIATE` over the conversation's chat rows, with the
  compaction's checkpoint row and its resource revision).
- `Memory.Compactor`: `split_for_compaction/2`, which keeps the newest whole
  exchanges that fit a small tail (`keep_tokens/0`) and leaves everything
  older to be summarized; `split_for_summary_call/3`, which gives the one
  summary call the oldest exchanges of those that fit and keeps the rest, so
  what a compaction keeps is a suffix, and while its call left turns its
  result says more remains (`more?`); `create_summary/3`, on the prior its
  caller hands
  it; and `checkpoint_for/6`, which makes the checkpoint as data and writes
  nothing.
- The callers: `Agents.TurnRunner` (`persist_user_message/4`; `commit/4` and
  `commit_turn/4`, which `Gateway.Queue`'s `deliver_response/3` calls in the
  turn's task after the reply is delivered; the preflight and post-delivery
  auto-compactions, `compaction_attempt/4` and
  `commit_compacted_history/5`, run in passes by `compaction_passes/4`,
  `next_compaction_pass/3` and `compact_new_snapshot/3`), and
  `Commands.Compact` (its passes in `compaction_passes/3` and `next_pass/3`)
  and `Commands.New`, which `Gateway.run_commands/5` dispatches at ingress
  (`Commands.dispatch/3`), beside the conversation's running turn. A pass
  is one compaction of a new snapshot, made on the checkpoint the pass
  before committed, while a committed pass says more remains, up to
  `Compactor.max_passes/0`; a stale or failed pass ends the request.
- `FermixCore.Application`: `start_tree/0` (`:rest_for_one`) and
  `every_boot_children/3`, where the writer comes right after
  `FermixCore.TaskSupervisor`, `Repo` later, and `ConversationStore` after
  it, started by `conversation_store_child/1` with the time its steps wait
  for a Repo that is not running, or with no Repo when memory is turned off
  or the tree starts none (`starts_repo?/1`, a device's).
- `FermixCore.Timeouts`: `repo_return/0`, that time: 60 s, twice the
  longest shutdown a child after the Repo is given.

## Pins

The `.tla` header pins these sources by hash, so `make -C tla check` reports
the spec STALE when one of them changes. Comments in the spec cite
`path:line` in the files pinned whole and the function in the others:

- `apps/fermix_core/lib/fermix_core/memory/conversation_store.ex`, whole;
- `apps/fermix_core/lib/fermix_core/memory/history_writer.ex`, whole;
- `apps/fermix_core/lib/fermix_core/memory/compactor.ex`, whole;
- `apps/fermix_core/lib/fermix_core/memory/repo.ex`, by function:
  `enabled?`, `insert_message`,
  `get_messages`, `delete_messages`, `replace_messages`, `call`,
  `with_connection`, `insert_message_row`, `fetch_messages`, `fetch_limit`,
  `delete_message_rows`, `replace_message_rows_tx`,
  `execute_message_insert`, `message_fetch_where_clause`,
  `normalize_message_fetch_selector`, `required_message_selector`,
  `optional_message_fetch_filters`, `replace_message_rows_in_tx`,
  `normalize_message_checkpoint`, `insert_message_checkpoint`,
  `insert_message_rows`, `delete_message_rows_of_kind`,
  `finish_message_replace`, `rollback_message_replace`,
  `commit_resource_revision_in_tx`, `normalize_message_attrs`,
  `timestamp_string`;
- `apps/fermix_core/lib/fermix_core/timeouts.ex`, by name: `@repo_call_ms`,
  `@repo_call_here_ms`, `repo_call`, `@repo_return_ms`, `repo_return`;
- `apps/fermix_core/lib/fermix_core/providers/failover.ex`, by function:
  `run_chain`;
- `apps/fermix_core/lib/fermix_core/agents/turn_runner.ex`, by function:
  `commit`, `commit_turn`, `run_message_loop`, `persist_user_message`,
  `maybe_preflight_auto_compact`, `preflight_auto_compact_now`,
  `preflight_compact_if_over_threshold`, `compact_preflight_history`,
  `maybe_auto_compact`, `maybe_auto_compact_now`,
  `compact_when_over_threshold`, `conversation_history`,
  `run_auto_compaction`, `compaction_passes`, `next_compaction_pass`,
  `compact_new_snapshot`, `compaction_pass`, `compaction_attempt`,
  `compaction_context`, `commit_compacted_history`,
  `compacted_history_committed`;
- `apps/fermix_core/lib/fermix_core/application.ex`, by function:
  `start_tree`, `every_boot_children`, `conversation_store_child`,
  `starts_repo?`;
- `apps/fermix_channels/lib/fermix_channels/gateway.ex`, by function:
  `run_commands_or_deliver`, `run_commands`;
- `apps/fermix_channels/lib/fermix_channels/gateway/commands.ex`, by
  function: `dispatch`, `do_dispatch`, `run_command`;
- `apps/fermix_channels/lib/fermix_channels/gateway/queue.ex`, by function:
  `deliver_response`;
- `apps/fermix_channels/lib/fermix_channels/gateway/commands/compact.ex`, by
  function: `execute`, `snapshot`, `compaction_passes`, `next_pass`,
  `compaction_pass`, `run_compaction`, `handle_result`,
  `compaction_context`;
- `apps/fermix_channels/lib/fermix_channels/gateway/commands/new.ex`, whole.

The gateway, command and queue pins hold the scene STORE-7 ran in, which
the spec still models: `/new` runs at ingress beside the running turn, and
the post-delivery compaction runs inside that turn's commit. A change that
queues `/new` behind the turn marks this spec STALE.

## Switches

| Switch | Kind | `TRUE` means |
|---|---|---|
| `StoreCanDie` | environment | the store dies at any step (a raise in one of its callbacks, or the crash of `Prompt.TemplateReconciler`, the one live child between `Repo` and the store, since `HomeSeeder` answers `:ignore`) and its supervisor starts a new one with no conversation, no version, no checkpoint and no parked request; the writer and its tasks run on |
| `RepoCanCrash` | environment | `Repo` dies, or a sibling between the writer and it crashes and `:rest_for_one` restarts `Repo` too: every write's call in the dead Repo exits, which spends that attempt, and a load's ends. No Repo runs from then until `:rest_for_one` has stopped every child after it, the store last (`StoreStops`), and starts it again, a step of its own (`RepoReturns`): until its stop the store answers what reaches it, and a step waits for the Repo |
| `WriterCanDie` | environment | the writer dies, and `:rest_for_one` restarts it, the Repo and the store: its queue is lost, and what it described with the store's cache |
| `WritesCanRetry` | environment | a write's attempt is refused once, and its task sleeps before the next (with the registered Repo, an exit means the Repo died, which is `RepoCanCrash`) |
| `WritesCanFail` | environment | a write's attempt is refused, or exits, on every one of its attempts |
| `RepoCanStall` | environment | the Repo is busy past the 5 s bound: a write's storage-on question, asked in its task, exits, and the write is retried or fails for good; with `NoRepoCallInStore` off, the store's own question exits the store |
| `RepoStaysAway` | environment | a Repo that died may still be away when the wait a step is given for it is spent (`Timeouts.repo_return/0`, 60 s, which the application gives its store): the step then fails for good, as any failed write does |
| `CompactorRuns` | environment | compactions run beside the appends and the clear, up to `MaxCompactions`, one after another |
| `StoredLeftBehind` | environment | the stored rows are what a compaction made before ae40ad04e left: a turn it kept, then its summary, stamped after it, then the turns after |
| `StoredCkptOrphaned` | environment | the stored checkpoint is one a compaction before ae40ad04e wrote after a clear (STORE-7's trace): what it covers was cleared, and no stored row is its summary |
| `OneAtATime` | mechanism | a conversation's steps run one at a time, in the order they came: the writer starts a step only when none runs for the conversation (`handle_cast/2`, `history_writer.ex:123-132`), and the next when the running one answers (`handle_info/2`, `:141-166`, through `start_next_step/3`, `:192-201`); `FALSE` starts each step in a task of its own as it is taken |
| `LoadFirst` | mechanism | a write to a conversation not in memory has it loaded first: `needs_load?/3` (`conversation_store.ex:422-425`), from `handle_call/3` (`:360`); `FALSE` writes to an empty entry |
| `QueueInWriter` | mechanism | the queue of steps lives in the writer, which starts before the store and outlives it (`enqueue_durable/3`, `:942-945`; `Memory.HistoryWriter`; its place in `every_boot_children/3`); `FALSE` keeps it in the store's state, whose death loses it, the code before STORE-1's fix |
| `HandsEveryWrite` | mechanism | a store with a Repo hands every write, and the load a request needs, to the writer whether the Repo runs at that moment or not (`enqueue_durable/3`, `:942-945`; `needs_load?/3`, `:422-425`), so what it takes between the Repo's death and its own stop waits for the Repo with the rest; whether it has a Repo at all the application decides as it builds the tree (`conversation_store_child/1`, `starts_repo?/1`); `FALSE` hands the writer nothing while its Repo is not running and serves from memory alone, as the code did while the store asked the process registry (`repo_running?/1`) |
| `LoadBehindSteps` | mechanism | a cold load is a step in the conversation's queue, behind every step queued before it, an earlier store's included, and the request that needs it waits for it (`request_load/3`, `:431-442`; `park/3`, `:444-445`); `FALSE` loads in the store's own callback, the code before STORE-2's fix |
| `TasksEndWithWriter` | mechanism | a step's task runs under the writer's own task supervisor, which ends with the writer (`start_link/1`, `history_writer.ex:84-94`: `:one_for_all`, no restarts); `FALSE` runs it under `FermixCore.TaskSupervisor`, which outlives the writer, as before STORE-2's fix |
| `NoRepoCallInStore` | mechanism | the store makes no Repo call in its callbacks: the storage-on question is the step's, asked in its task on each attempt (`with_configured_repo/2`, `configured_repo/1`, `history_writer.ex:332-345`), and the cold load runs in the writer's task (`read_stored_history/1`, `conversation_store.ex:758-769`); `FALSE` asks it in the store's callback, with the 5 s bound that exits the store, the code before STORE-4's fix |
| `WaitsForRepo` | mechanism | a step that finds no Repo running waits for it and runs once it is back, having spent no attempt (`with_configured_repo/2`, `history_writer.ex:332-339`; `wait_for_repo/2`, `:247-263`); `FALSE` takes it for a failed attempt, so a write the store took fails for good about 0.3 s after the Repo died, while the tree is still stopping the children after it |
| `ForgetsFailed` | mechanism | a write that fails for good is reported to the store that queued it (`answer/3`, `history_writer.ex:182-183`), which drops the conversation, its history and its checkpoint, from memory and moves its version on (`handle_info/2`, `conversation_store.ex:392-402`; `forget/2`, `:409-416`); `FALSE` reports it to the log alone, the code before STORE-3's and STORE-5's fix |
| `VersionCheck` | mechanism | a replace that carries a version other than the conversation's is refused: `stale_history?/3` (`:831-837`), at `:528`; `FALSE` accepts every replace |
| `ReplaceKeepsCheckpoint` | mechanism | a replace deletes the conversation's chat messages only: `history_selector(:replace, ...)` (`:969-970`) puts `kind: "chat_message"` in the selector `Repo.replace_messages/4` deletes by; `FALSE` deletes every row of the conversation, as the replace did before c75ee1097 |
| `VersionNamesStore` | mechanism | a version names the start of the store that gave it out: `init/1` draws an identity no earlier start had (`:297`), a version is that identity with the conversation's count and an absent entry reads as this start's zero (`history_version/2`, `:840`), and `stale_history?/3` compares the whole value (`:835-837`); `FALSE` compares the count alone, the code before ae40ad04e |
| `CheckpointInReplace` | mechanism | a compaction's checkpoint commits in the replace's one transaction: `Compactor.checkpoint_for/6` (`compactor.ex:411-423`) makes it as data, the replace carries it (`history_operation_context/5`, `conversation_store.ex:920-932`), and `Repo.replace_messages/4` writes it after the rows (`insert_message_checkpoint/2`); `FALSE` has the compactor insert it into the Repo before the replace, the code before ae40ad04e |
| `PriorFromSnapshot` | mechanism | a compaction's prior is the latest checkpoint the store keeps: set to what an accepted replace carries, none included (`accept_checkpoint/3`, `:817-820`), dropped by a clear (`:520`), read by the cold load for a history that begins with a summary (`load_checkpoint/3`, `:784-790`), and handed out in the snapshot (`snapshot/3`, `:556-562`); the compactor takes it as `prior:` (`prior_for_route/2`, `compactor.ex:381-397`); `FALSE` has the compactor read the newest checkpoint row from the Repo itself, as the code before ae40ad04e did |
| `KeepsSuffix` | mechanism | a compaction keeps the newest exchanges that fit its tail and summarizes everything older (`split_for_compaction/2`, `compactor.ex:356-375`), and of those its one summary call takes the oldest and the rest are kept (`split_for_summary_call/3`, `:216-226`), so what it keeps is a suffix, a pass that leaves more included; `FALSE` keeps an older turn that fits after one that did not, the code before ae40ad04e |
| `LoadOrdersSummaries` | mechanism | a cold load puts the summaries ahead of the turns, everything else in its order (`summaries_first/1`, `conversation_store.ex:1020-1023`); `FALSE` returns the rows in stamp order, the code before ae40ad04e |
| `CheckpointNeedsSummary` | mechanism | a cold load takes the newest checkpoint row as the conversation's only for a history that begins with a summary (`load_checkpoint/3`, `:784-790`): one that holds none is not a compacted history, and no row is read for it; `FALSE` takes the newest row whatever the history holds, as the compactor's own read did before ae40ad04e |
| `ReadsWhole` | mechanism | a cold load reads every chat row of the conversation (`load_messages_from_repo/2`, `:999-1011`, with `limit: :infinity`; `Repo` `fetch_messages/3` and `fetch_limit/1`); `FALSE` reads only the newest, as the read of the newest 1,000 did before STORE-8's fix: here the newest row alone, fewer than a conversation of two holds |

The constants that shape the scene: `StoredRows`, the turns stored before
the store starts; `MaxAppends`, `MaxClears`, `MaxRestarts` (the store's
restarts, whatever caused them) and `MaxCompactions`. The constant
`LoadLimit`, how many of the newest rows a cold load read, went with
STORE-8's fix: every load reads them all (`ReadsWhole`).

The store's death and the writer's are one step each with the restarts they
bring: between them no caller's call reaches a store (it exits `:noproc`).
The Repo's death is three steps. With it the Repo stops (`RepoDies`), while
the store still answers what reaches it and hands each write to the writer;
the tree then stops the store (`StoreStops`), and no caller reaches a store
until the Repo is back (`RepoReturns`), which comes only once the tree has
stopped every child after the Repo, the store last. A step that runs in
between finds no Repo, which is neither storage turned off nor a refused
write: it waits and runs when the Repo is back (check 21). The wait has a
bound, and a Repo still away when it is spent fails the step for good
(`RepoStaysAway`, check 21g).

The switch `ClearLeavesEmpty` (a clear leaves the conversation loaded and
empty, not absent) is gone. The code still does it (`serve/2` for clear,
`:518`), and the spec models it, but no rule rests on it any more: its check
(06b) broke `ClearedStaysCleared` only through a write that loaded the rows
while the clear's delete waited to retry, and the load now waits behind the
delete (`LoadBehindSteps`), so with the switch off that check held.

## What holds

Fourteen `holds` checks. `01_history_follows_calls` is the conversation with
appends, a clear and two compactions in any order, writes retried after a
refused attempt, nothing failing for good and nothing dying.
`08_checkpoint_survives_faults` turns every fault on, the writer's death
among them, and keeps two rules. STORE-1 to STORE-5 each have their own:
`20_store_death_keeps_queued` lets the store die at any step;
`21_store_death_reads_behind_writes` lets the Repo die under its writes,
which wait for it and land once it is back, with the store taking writes
until the tree stops it, and `21g_repo_away_past_wait`
lets it stay away past the wait a write is given, so that the write fails
for good;
`21e_writer_death_takes_its_tasks` lets the writer die;
`22_failed_delete_visibly_undone` and `24_failed_write_reloads` let writes
fail for good (24 with no clear, so its break is a failed insert); and
`23_slow_repo_ends_no_store` lets the Repo stall past its bound.
`25_version_names_its_store` and `25b_version_zero_names_its_store` let the
store die beside a compaction, with no write ever retried, so every step
keeps the Repo's order (one stored turn, and two: the version-0 form).
`26c_orphaned_checkpoint_stays_out` starts from a checkpoint a compaction
before STORE-7's fix wrote after a clear, with a store that dies and loads
again beside two compactions and no clear of its own.
`27_cold_load_reads_every_row` (STORE-8) loads two stored turns, beside
appends, a clear and a compaction of what it loaded.
`27b_prior_survives_load` starts from three stored turns with their
compaction's summary and its checkpoint row, with a store that dies and
loads again beside an append, a clear and two compactions.
`28b_summary_leads_reload` starts from the rows a compaction before STORE-9's
fix left.

| Rule | Claim it checks | Needs |
|---|---|---|
| `DrainedReloadIsCache` | with every write drained, a reload gives what the cache held: the rows a cold load reads are the store's cache. In 01; in 21 across the Repo's death, in 21g with the Repo away past a write's wait, in 21e across the writer's, and in 24 after a write that failed for good (STORE-2, STORE-5) | `LoadFirst` (02, 3 states: an append to a conversation nobody read since the store started caches that message alone), `LoadBehindSteps` (21b, 7 states: STORE-2's insert; 21h, 7 states, the same where the Repo may stay away), `TasksEndWithWriter` (21f, 8 states: the dead writer's delete lands after the new store's load), `ForgetsFailed` (24b, 8 states: STORE-5's insert) |
| `DatabaseEndsAsCallsDescribe` | "the database ends as the calls describe" (`enqueue_durable/3`'s comment): once every write has drained, the rows are the history the calls the store took describe. In 01, in 20 across the store's death, and in 21 across the Repo's (STORE-1) | `OneAtATime` (03, 6 states: a clear's delete waits to retry while the insert of the turn taken after it lands, and the retry deletes it), `QueueInWriter` (20b, 5 states: STORE-1's trace), `WaitsForRepo` (21k, 5 states: a clear's delete is running when the Repo dies, and fails for good before the Repo is back), `HandsEveryWrite` (21l, 3 states: with its Repo dead and before the tree stops it, the store takes a turn, on an entry it did not load, and hands the writer nothing, so the turn is in memory alone) |
| `ClearedStaysCleared` | a cleared conversation stays cleared, across a restart too: no store holds, as itself or in a summary, a turn from before the clear, and once the writes drain no row holds one. In 01, in 21 across the Repo's death (where the Repo stays away past the delete's wait the delete has failed, and the clear is visibly undone: `ClearShowsWhatLanded` in 21g), and in 26c for a clear from before the scene whose checkpoint row an earlier build left | `OneAtATime` (04, 9 states: the insert of a turn from before the clear waits to retry, and lands after the clear's delete), `VersionCheck` (06, 9 states: a compaction that read before the clear writes that history back), `LoadBehindSteps` (21c, 6 states: STORE-2's delete), `CheckpointNeedsSummary` (26d, 7 states: the first load takes the orphaned row, and the next compaction's summary is made on it) |
| `ClearShowsWhatLanded` | once the writes have drained, the store holds a turn from before the clear exactly where the rows do: a clear whose delete failed for good is visibly undone. In 22 (STORE-3), and in 21g, where the delete failed with the Repo away past its wait | `ForgetsFailed` (22b, 4 states: STORE-3's trace), `LoadBehindSteps` (21i, 7 states: in 21g the store that queued the delete died with the Repo, so the rule rests on the next store's load waiting behind that delete) |
| `ReplaceErasesNoLaterAppend` | a replace that carries an old version erases no later append: no compaction drops, from the cache or the rows, a turn appended after it read. In 01, and in 25b across a restart | `VersionCheck` (05, 9 states), `VersionNamesStore` (25d, 13 states: STORE-6's version-0 form) |
| `OldReplaceErasesNoNewAppend` | a replace an earlier store queued erases no turn a later store took: the later store's first read of the conversation comes after it, and its own steps after that read. In 21 (STORE-2's third form) and in 21g | `QueueInWriter` (21d, 20 states: with the queue in the store, the new store's insert lands while the old replace waits to retry, and the retry deletes it; 21j, 20 states, the same where the Repo may stay away) |
| `ReplaceDeletesOnlyWhatItRead` | "a compaction replaces exactly the history it read" (`commit_compacted_history/5`'s comment): its write deletes no row older than its snapshot that the snapshot did not hold. In 01, and in 27 after a cold load of two stored turns (STORE-8, fixed) | `LoadFirst` (02b, 11 states: the compaction reads the appended turns alone and its replace deletes the stored history), `ReadsWhole` (27a, 12 states: STORE-8's trace, the load reading the newest row alone) |
| `ReplaceAcceptedByItsStore` | "no other start of the store accepts it" (the version's type): a replace is accepted only by the store whose version it read. In 25 | `VersionNamesStore` (25c, 10 states: STORE-6's coincidence of numbers) |
| `CheckpointsSurviveReplace` | "an earlier compaction's checkpoint survives it beside the one the replace commits" (`history_selector/4`'s comment): no replace deletes a checkpoint row. In 01 and, with every fault on, in 08 | `ReplaceKeepsCheckpoint` (07 and 09, 12 states: the replace takes the earlier compaction's checkpoint with the chat rows, the code before c75ee1097) |
| `ClearLeavesNoCheckpoint` | "a cleared conversation keeps no checkpoint for the next one to inherit" (`Repo.delete_messages/2`'s doc): once the writes have drained, no checkpoint row covers what was made before the clear. In 01 | `CheckpointInReplace` (26, 12 states: STORE-7's trace) |
| `HistoryCovered` | "Its reads all come from one snapshot" (the compactor's moduledoc): every turn made since the last clear is in the store's history, as itself or in its summary. In 01 | `PriorFromSnapshot` (26b, 12 states: the second compaction reads its prior from the Repo before the first's replace has landed) |
| `SummaryLeadsRows` | "the kept turns are a suffix of the history, each newer than every turn the summary covers" (`split_for_compaction/2`'s comment): once the writes have drained, the rows in `created_at` order begin with the summary. In 01 and, with every fault on, in 08 | `KeepsSuffix` (28, 15 states: STORE-9's trace; 09b, 15 states, the same in 08's world) |
| `SummaryLeadsReload` | "the load puts them back as the cache had them: the summaries first" (`summaries_first/1`'s comment): the history a cold load gives the store leads with its summary. In 28b | `LoadOrdersSummaries` (28c, 4 states: the first load of those rows) |
| `PriorSurvivesLoad` | "One that begins with a checkpoint summary is that row's" (`load_checkpoint/3`'s comment): across a load, a restart's included, what the stored checkpoint covers stays in the history's summary or in the prior the store hands the next compaction, until a clear. In 27b | `ReadsWhole` (27c, 4 states: the first load reads the newest row alone, which is no summary, and takes no checkpoint) |
| `StoreSurvivesSlowRepo` | "The store never calls the Repo" (the store's moduledoc): a Repo busy past its bound ends the call that waits on it, never the store and every child after it. In 23 (STORE-4) | `NoRepoCallInStore` (23b, 2 states: STORE-4's exit) |

"Drained" (`Quiet`) now means more than no step running or queued: nothing
waits in the store's mailbox and no request waits behind a load. A failure
the store has not yet heard of is not drained, and the rules that read the
rows at rest wait for it.

`DrainedReloadIsCache` and `DatabaseEndsAsCallsDescribe` say different
things. The first is about the cache: it breaks when the cache misses a row
or holds one the rows lack. The second is about the rows: it breaks when a
write the store took never lands, even where the cache that held it is gone
too.

What no longer holds, by the owner's decision, and is claimed nowhere:
- With writes that fail for good, `DatabaseEndsAsCallsDescribe`,
  `ClearedStaysCleared` and `HistoryCovered`: the turn whose insert failed,
  or the history a failed clear was to delete, is what the rows hold, and the
  store, forgetting the conversation, reads them back. `DrainedReloadIsCache`
  and `ClearShowsWhatLanded` are what hold there: memory and the rows agree,
  and a clear that did not take shows as not taken.
- With the writer's death, `DatabaseEndsAsCallsDescribe` and
  `ClearedStaysCleared`: what its queue held is lost, with the store's cache
  that held it (the writer's moduledoc). `DrainedReloadIsCache` holds there
  (21e).

Where the fixes left a rule on two mechanisms at once, so no single switch
breaks it there, the rule is checked where one of them is the only one:
`SummaryLeadsReload` rests, in 01, on `KeepsSuffix` (the rows a compaction
writes load in order) and on `LoadOrdersSummaries` (a load puts the summary
first) together. It is checked in 28b, on the rows a compaction before the
latch left, where the load's ordering is the one repair; the latch's own
rule is `SummaryLeadsRows`, the rows' order. STORE-2's rules rest on the
load's place in the queue across the store's or the Repo's death (21) and
on the tasks ending with the writer across the writer's (21e). STORE-1's
rule rests on the queue in the writer across the store's death (20) and,
across the Repo's, on the step that waits for it and on the store handing
every write to the writer as well (21).

The store's checkpoint follows two rules. The first is the load's
(`LoadedCkpt`, `load_checkpoint/3`), in two cases, since every load reads
every row. A history that begins with a summary takes the newest checkpoint
row. A history that holds no summary takes none: `ClearedStaysCleared`
rests on that in 26c, where the stored row is one an earlier build left
behind a clear. The switch is felt in its own pair and in 27c: with it off,
each of the other 53 checks explores the same number of states and gives
the verdict it gives with it on (the first 52 as measured when the pair
came in; 27b over its 29,188), and 27c's load of the newest row alone takes
the row whatever it read, so the prior it shows lost is kept. In those
checks the stored row is an earlier compaction's, which a load takes where
the stored rows hold its summary (27b, 28b) and leaves where they do not,
and only 27b's rule turns on which.

A third case went with STORE-8's fix: a history that held no summary and was
cut at the read's bound took the row, whose summary might be among the older
rows the read left (`ShortLoadTakesCheckpoint`). Its two checks went with
it: `27b_prior_survives_short_load` held `PriorSurvivesLoad` (until a clear,
what the stored checkpoint covers stays in the history's summary or in the
prior the store hands the next compaction) where a load read the newest two
of four rows and the summary was not one of them, and
`27c_needs_short_load_takes_checkpoint` was that load handing the store no
checkpoint. The rule they held stays, on the case that remains:
`27b_prior_survives_load` holds `PriorSurvivesLoad` in the same scene with
the whole read, where a stored history's summary row is in what every load
reads and `summaries_first/1` puts it first, so the load takes the
checkpoint that row stands for; and `27c_needs_reads_whole_prior` is the
load of the newest row alone, which holds no summary and so takes none (the
second half of STORE-8: the prior lost with the rows). Without the pair no
check turned on whether a load takes the stored checkpoint at all: with a
load that takes none, every other check gives the verdict it gives now. A
history that holds no summary has had no compaction commit since its last
clear, so it has no prior to lose. The comment the cut case quoted went
from the code with the case. The second rule: an accepted
replace sets the store's checkpoint to the one it carries, none included
(`accept_checkpoint/3`); a write that fails for good drops it with the
conversation (`forget/2`). The "none" has no check, since every replace here
carries its compaction's checkpoint (see "Not modelled").

`SummaryLeadsRows` is one of 08's since STORE-2's fix. Before it, with the
Repo crashing under its writers, an insert from before the restart could
land after the new store's compaction, a row stamped before its summary (14
states, at one more of each than 08's bounds), so it was left out; the load
now waits for that insert. A cold load puts the summary first either way.

What each mechanism check needs beyond the switch it turns off:
- The per-conversation order (03, 04) breaks its rules in the model only
  through a write that waits to retry: with no retries, the Repo's order and
  a task that sends as it starts keep them. That is a fact of the model, not
  of the code. The model leaves out the instant between a task's start and
  its first request, and in the code nothing orders two tasks' first sends,
  so the queue also closes that race.
- The version check against a clear (06) needs no retried write: a
  compaction that read before the clear is accepted whatever the Repo's
  order.
- The queue in the writer (20b) needs a step queued behind a running one
  when the store dies: behind one whose answer the writer has not taken, in
  the shipped trace, a clear's delete; behind one between attempts does it
  too. With the queue in the store, the old replace's retry (21d) needs the
  new store's insert to start at once, which only a queue the store's death
  emptied lets it do.
- The load behind earlier steps (21b, 21c) needs a write the dead store
  started and the Repo's death left waiting to retry, while the new store
  reads in its own callback.
- The tasks ending with the writer (21f) needs a write the dead writer
  started still between attempts, under a supervisor the writer's death does
  not end, and a new store's load that runs before its retry.
- The forgetting (22b, 24b) needs a write that fails on every attempt.
- The wait for the Repo (21k) needs a write the store took still running or
  queued when the Repo dies: taken for a failed attempt, the Repo's absence
  spends its attempts before the tree has started the Repo again.
- Where the Repo may stay away past a write's wait (21h, 21i, 21j), the
  load behind earlier steps and the queue in the writer break as they do in
  21b, 21c and 21d: the store that queued a write that failed there died
  with the Repo, so the forgetting has nobody to tell and the next store's
  load, behind that write, is what reads the rows as they ended.
- The store asking the Repo nothing (23b) needs a Repo past its bound while
  a caller's write is in the store's callback.
- The version that names its store (25c, 25d) needs a store that dies
  between the snapshot and the replace, and no retried write.
- The prior from the snapshot (26b) needs two compactions and the first's
  replace not yet landed when the second reads: queued behind an insert whose
  answer the writer has not taken, in the shipped trace; queued behind one
  between attempts does it too. A first replace that fails for good is
  forgotten with its checkpoint, and the next compaction reads the turns its
  summary covered again (STORE-5's fix).
- The stored checkpoint a whole load takes only with its summary (26d)
  needs the orphaned row in the scene, and 26c has no clear of its own:
  with a store that dies, a clear of its own adds nothing the rule turns on.
- The whole read (27a) needs more rows stored than the bounded read takes:
  two stored turns, of which it reads the newest, then a compaction of what
  it read, accepted, whose replace lands. For the prior (27c) it needs a
  stored summary that the newest row is not: the first load is enough.
- The store handing every write over (21l) needs a request the store takes
  after the Repo died and before the tree stops it; the shortest is the
  first request after the death, an append to a conversation the store never
  loaded, which the old code took without a load as well.

Witnesses: `Witness_ColdWrite` (10, an append reaches a conversation the
store has not loaded while its rows are stored), `Witness_ClearBehindWrite`
(11, a clear's delete waits behind the insert of a turn from before the
clear), `Witness_StaleReplaceRefused` (12, a compaction's replace is refused
because the conversation changed after its snapshot),
`Witness_AppendBehindReplace` (13, a turn appended after an accepted replace
waits behind the replace's write) and `Witness_CheckpointBesideReplace` (14,
the replace commits with the checkpoint its transaction wrote), each
reachable in 01's world with one compaction; `Witness_RequestsWaitForLoad`
(15, two requests wait behind one load: a store's first request for the
conversation asks for it and the next waits behind the first), in that world
too; `Witness_LoadBehindEarlierStore` (16, a new store's load waits in the
writer's queue behind a step the store that died queued), in 20's world;
`Witness_ForgottenAndLoaded` (17, a write fails for good, the store forgets
the conversation it held, and a later request loads it again from the rows),
in 22's; `Witness_StepWaitsForRepo` (18, a step runs while the Repo is away,
another queued behind it), in 21's; and `Witness_NextPassOnLast` (19, a
second pass: a compaction reads the history the one before it committed, its
summary and the turns it kept, with that one's checkpoint as its prior), in
01's world with two compactions. The model does not tell a request's passes
from two requests: each pass is a compaction like any other, and what a pass
may keep, the older turns its one summary call could not take with the
newest that fit, is a suffix like any other, so the rules that hold of
compactions one after another hold of passes. The witness shows the step
they rest on. The old witness `Witness_OldReplaceErasesNewAppend` (an
earlier store's replace landing after the new store's append) is now the
rule `OldReplaceErasesNoNewAppend`.

The existing tests that pin these mechanisms:
- the load before the first write: `conversation_store_load_test.exs`, "a
  message added out of turn lands after the stored history", and "a later
  replace_history keeps the rows the add never loaded";
- the per-conversation order: `conversation_store_durable_order_test.exs`,
  "an add the store takes before the replace's durable write starts keeps the
  replace", "an add the store takes before the clear's durable delete starts
  keeps the clear" and "is never written again after a later replace
  rewrote the history";
- the queue in the writer: `conversation_store_durable_order_test.exs`, "a
  store that stops with a write queued": "leaves the queued write to land
  after the running one"; `home/role_children_test.exs`, "the history writer
  starts before the Repo and the store, wherever the store runs";
- the load behind earlier steps: `conversation_store_durable_order_test.exs`,
  "a write the store that stopped had running": "an insert is in the next
  store's first read of the conversation", "a clear's delete is behind the
  next store's first write to the conversation" and "a replace is behind the
  next store's first write to the conversation";
  `conversation_store_load_test.exs`, "requests that arrive while a
  conversation loads": "are served once it has loaded, in the order they
  came" and "fail each caller when the load fails, and the store stays up";
- the store handing every write over:
  `conversation_store_durable_order_test.exs`, "a store whose Repo died and
  which the tree has not stopped yet": "takes a message whose write waits
  for the Repo and lands once it is back"; `conversation_store_test.exs`, "a
  store over a Repo that is not running hands it every step, which fails
  loudly"; `home/role_children_test.exs`, "with memory turned off, or in a
  device's tree, the conversation store has no Repo" and "a store with no
  Repo hands its writer nothing and says its changes are not durable";
- the tasks ending with the writer: `history_writer_test.exs`, "a writer
  that ends takes the tasks it started, and their supervisor, with it";
- the store asking the Repo nothing: `conversation_store_test.exs`, "a repo
  that never answers whether storage is on": "ends the caller's own call, and
  the store answers the rest meanwhile"; `history_writer_test.exs`, "a repo
  that refuses everything, and whatever else it is sent, restarts nothing";
- the forgetting: `conversation_store_test.exs`, "a write that fails for good
  drops its conversation from memory" and "a snapshot taken before a failed
  write's forgetting is refused as stale after it";
  `conversation_store_durable_order_test.exs`, "a clear the database refuses
  for good": "is visibly undone at once, in this store as in the next";
  `compactor_test.exs`, "a compaction after a replace that never landed
  summarizes its turns again";
- the clear that leaves the conversation loaded:
  `conversation_store_load_test.exs`, "stays cleared while its durable delete
  has not landed" (the delete is held, not refused);
- the version check: `agents/turn_runner_stale_compaction_test.exs`, "a
  message written while the post-delivery compaction runs is still there
  after it" and its preflight twin; `compactor_test.exs`, "a compaction that
  read the history before a clear leaves no checkpoint behind", drives a
  clear into that window;
- the version that names its store: `conversation_store_test.exs`, "a
  snapshot taken before the store restarted": "is refused after the restart,
  though the new store reached the same number" and "is refused after the
  restart when taken of a loaded conversation nothing changed";
- the checkpoint that commits in its replace: `compactor_test.exs`, "a
  compaction that read the history before a clear leaves no checkpoint
  behind" and "the replace that commits a compaction writes its checkpoint
  with it, or nothing"; `agents/turn_runner_stale_compaction_test.exs`, "a
  post-delivery compaction leaves its checkpoint and its revision";
  `dispatcher_test.exs`, "threads memory context into manual compact
  commands";
- the prior from the snapshot: `compactor_test.exs`, "a clear between two
  compactions leaves the second without a prior", "after a restart, the next
  compaction's prior is the stored checkpoint" and "with several checkpoints
  stored, a snapshot's prior is the newest one";
  `compactor_history_taint_test.exs`, a tainted prior read back from its row;
  `conversation_store_test.exs`, "a replace that carries no checkpoint
  leaves the conversation none"; and through the callers,
  `agents/turn_runner_stale_compaction_test.exs`, "a second post-delivery
  compaction summarizes on the first one's summary", and
  `commands_test.exs`, "a second /compact summarizes on the first one's
  summary";
- the load that reads every row: `compactor_test.exs`, "after a restart, a
  compaction of over a thousand turns since the last one loses none";
  `conversation_store_load_test.exs`, "what a cold load reads", each of
  whose reads asks for every row, and "a store that keeps fewer messages
  than are stored reads every row"; `repo_test.exs`, "reads a
  conversation's newest messages, or every one with no limit";
- the stored checkpoint a load takes, in its two cases:
  `conversation_store_load_test.exs`, "what a cold load reads": "a history
  with no summary: its rows, and no checkpoint row" (a checkpoint row
  stored beside turns alone, as an orphaned one is) and "a history that
  begins with a summary: its rows, then its checkpoint row";
  `compactor_test.exs`, "a conversation grown past the store's message
  bound since its compaction keeps its prior", "a whole history with no
  summary has no prior, whatever checkpoint row is stored" and "a
  checkpoint row with no chat rows beside it is no prior, in a store or the
  next";
- the replace that keeps the checkpoint:
  `conversation_store_durable_order_test.exs`, "a compaction's checkpoint
  row outlives the replace, and a clear removes it" (an earlier compaction's
  row);
- the compaction that keeps the newest turns: `compactor_test.exs`, "the
  turns a compaction keeps are the newest, after every turn it summarizes"
  and "after a compaction and a restart, the summary leads the history the
  store reloads"; and a pass that keeps more than fits:
  `compactor_test.exs`, "a compaction whose older part one call cannot take
  summarizes the oldest that fit" and "a compaction keeps every turn it does
  not summarize, however long its summary";
- the passes, each a compaction on the one before:
  `agents/turn_runner_compaction_passes_test.exs` (four passes, the bound
  and the next request, a `/new` between two passes, a summary call that
  fails on the third, and a conversation moved to a smaller window) and
  `commands_test.exs`, "a /compact of a backlog larger than one summary
  call takes";
- the load that puts the summary first: `conversation_store_load_test.exs`,
  "rows a compaction left with a kept turn older than its summary": "load
  with the summary first and the turns in their order after it" and "reload
  into a transcript the Anthropic adapter takes".

## Findings

Every finding below was walked through the code at 2a8525917. All nine are
fixed: each was reproduced as a failing ExUnit test before its fix, and each
one's walk below is the record of the code before it, with that commit's
line numbers. STORE-8 was never reproduced on a running daemon. To see a
counterexample, run `make -C tla check SPECS=conversation_store` and open
`tla/out/conversation_store/<check>.txt`. Every pinned counterexample keeps
the Repo's order; where it needs a writer between attempts, its walk says
which failure opened that window.

Five of them touched an open question: what a history write that fails, or
never runs, should mean. There were three readings. (a) As the code was: the
failure is logged and the cache stays ahead of the database. (b) A writer
that owns the queue and starts before the store, so a store's restart loses
nothing and a writer's restart reloads the cache. (c) A failed write drops
its conversation from the cache, so the next read is the database's. Each
finding says what each reading would change about it. The owner took (b)
and (c) together, as one change to the store's durable half: the history
writer owns the queue and the store asks it, never the Repo, and a write
that fails for good drops its conversation from the store's memory. A
writer's restart restarts the store after it, which then starts empty: what
was queued is lost with the cache that held it.

### STORE-1: a store that dies with writes queued loses them (fixed)
- **Severity:** medium. Rare, silent, and the caller was told `:ok`.
- **Status:** fixed (e3224e481), reading (b): the queue lives in the
  history writer.
- **Checks:** `20_store_death_keeps_queued` holds
  `DatabaseEndsAsCallsDescribe` with a store that dies at any step. Without
  `QueueInWriter`, `20b_needs_queue_in_writer` (5 states) is the old trace
  with a clear in front: a clear's delete starts, a turn is taken behind it
  (the clear left the conversation in memory, so the turn needs no load) and
  its insert queues, the delete lands, and the store dies with the insert in
  its state, never to be written.
- **Counterexample (before the fix):** a turn is added and its insert commits; a second
  turn is added before the store has handled the first step's `:DOWN`,
  so its insert queues; the store dies. The new store has no queue, and the
  second turn's row is never written.
- **Code:**
  1. `handle_call({:add_message, ...})` (`conversation_store.ex:285-288`):
     `ensure_loaded/2` loads the stored rows, `append_and_persist/5`
     (`:391-406`) caches the message, and `enqueue_durable/3` (`:816-826`)
     starts the insert through `start_next_step/3` and `start_step/2`
     (`:830-852`), a task under `FermixCore.TaskSupervisor` the store
     monitors. The caller has `:ok`.
  2. The writer's `Repo.insert_message/2` commits and the task exits; its
     `:DOWN` joins the store's mailbox behind any call already there.
  3. The second `add_message` is ahead of that `:DOWN`: the conversation's
     entry in `durable` is still there, so its step goes into `pending`
     (`:818-820`). The caller has `:ok`. The same happens, for longer,
     behind a running step that is between attempts.
  4. The store dies before it reaches the `:DOWN`: a raise in any callback
     (a cold load the Repo answers with an error raises, `:621-622`), an exit
     from a Repo call inside a callback (STORE-4), or the crash of an earlier
     sibling, which `:rest_for_one` (`application.ex`, `start_tree/0`)
     carries to every later child. The pending steps live only in the
     store's state (`durable`, `init/1`, `:269-271`); the store traps no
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
- **Fix:** the queue of durable steps moved into `Memory.HistoryWriter`, a
  process of its own placed right after `FermixCore.TaskSupervisor` in
  `every_boot_children/3`, before `Repo` and the store, so neither the
  store's death nor the Repo's restarts it, nor that of any sibling between
  them. After the store's death its steps land. After the Repo's they wait:
  `:rest_for_one` stops every child after the Repo before it starts it
  again, and a step that finds no Repo running (the call made to it exits
  `:noproc`, `with_configured_repo/2`, `history_writer.ex:332-339`) is
  neither storage turned off nor a failed attempt. It looks again every
  25 ms and runs once the Repo is back, having spent no attempt
  (`wait_for_repo/2`, `:247-250`), a load as a write. The wait is bounded by
  what the step's store gave it: the application gives its store
  `Timeouts.repo_return/0`, 60 s, twice the longest shutdown a child after
  the Repo is given (`conversation_store_child/0`), and a store started
  anywhere else, with no tree to bring its Repo back, gives none. A Repo
  still away when it is spent fails the step for good (`:252-263`), which
  is logged and reported like any other failed write. The store hands the
  writer each step (`enqueue_durable/3`,
  `conversation_store.ex:954-961`), and the writer runs a conversation's
  steps one at a time in the order they came (`handle_cast/2`,
  `history_writer.ex:123-132`; `handle_info/2`, `:141-166`;
  `start_next_step/3`, `:192-201`). The step functions
  (`do_persist_message/2`, `do_persist_history_operation/2` and their retry
  helpers) moved with it.
- **Tests:** `conversation_store_durable_order_test.exs`, "a store that
  stops with a write queued": "leaves the queued write to land after the
  running one". With `RecordingRepo` holding the first insert, the second
  message is added, the store stopped, a new store started over the same
  Repo and the insert released. Before the fix the second message's insert
  was never applied: `assert_receive {:applied, :insert, ^content}`, with
  `content = "And the return ferry on Sunday evening?"`, found no message in
  10,000 ms. `home/role_children_test.exs`, "the history writer starts
  before the Repo and the store, wherever the store runs" (seen failing with
  the writer moved after the Repo).
  For the Repo's death: `conversation_store_durable_order_test.exs`, "a Repo
  that dies with a clear and a message waiting to be written": "is waited
  for: both land once it is back, as the next store reads", in the
  application's order under `:rest_for_one` (a writer, the Repo, a store and
  a child after it that the test holds in its stop, so the Repo stays away
  until the test lets go). While a step that found no Repo had failed its
  attempt, the next store read the three turns from before the clear:
  `assert contents(ConversationStore.get_history(@key, server: store)) ==
  [@check_in]`. "kept away past the wait its writes are given, fails each
  of them, and says so" is the bound, with a store that gives its steps no
  wait. `history_writer_test.exs`, "a write whose Repo is not running waits
  for it, and lands once it is back" (then: `{:history_write_failed, ...}`
  where the load's rows belonged) and "a step whose Repo stays away past its
  wait fails for good and is reported", a load as well as a write.
  `conversation_store_test.exs`, "falls back to memory when configured repo
  name is no longer registered": a store whose Repo is not running hands the
  writer nothing and its telemetry says the message is not durable (since
  replaced: a store with a Repo now hands every step over, whether its Repo
  runs or not, so a reply it takes between the Repo's death and its own
  stop is saved; see `HandsEveryWrite`). `home/role_children_test.exs`, "the
  conversation store is told how long the tree may take to bring the Repo
  back" and "with memory turned off the conversation store is started with
  no Repo" (since "with memory turned off, or in a device's tree, the
  conversation store has no Repo").

### STORE-2: a write the dead store had running lands after the new store has read or written (fixed)
- **Severity:** medium. The new store serves a history the database does not
  hold, and an insert, a delete or a replace from before the restart lands
  over what the new store did.
- **Status:** fixed (e3224e481), reading (b) with the order it named:
  a cold load is a step in the writer's queue, and the writer's tasks end
  with it.
- **Checks:** `21_store_death_reads_behind_writes` holds
  `DrainedReloadIsCache`, `ClearedStaysCleared` and
  `OldReplaceErasesNoNewAppend` with a Repo that dies under its writes.
  Without `LoadBehindSteps`, `21b_needs_load_behind_steps` (5 states) is the
  insert's old trace and `21c_needs_load_behind_steps_clear` (4 states) the
  delete's. Without `QueueInWriter`, `21d_needs_queue_in_writer_replace` (18
  states) is the replace's: the new store, its queue emptied by the death,
  takes a clear and a turn, whose delete and insert land while the old
  replace waits to retry, and the retry deletes the turn. With the queue in
  the writer (STORE-1's fix) the old replace and the new store's insert are
  in one queue, so the rows end right without the load's order; the new
  store's cache, loaded past the waiting replace, does not.
  `21e_writer_death_takes_its_tasks` holds `DrainedReloadIsCache` across the
  writer's own death; without `TasksEndWithWriter`,
  `21f_needs_tasks_end_with_writer` (8 states): a clear's delete the dead
  writer started waits to retry under a supervisor that outlived it, the
  new store's read loads the rows it was to delete, and the retry lands
  after.
- **The window:** each needs the old writer's request to reach the Repo after
  the new store's. The Repo serves in arrival order and a writer sends at
  once, so that happens when the writer is between attempts. `RepoDies`
  opens that window: the Repo's crash takes the store down
  (`:rest_for_one`), and it also exits every writer's call in it. The call
  is caught (`safe_insert_message/2` and its twins, `:915-931`), and the
  writer sleeps 100 ms, then 200 ms, before its retry
  (`retry_or_log_persist_failure/3`, `retry_or_log_history_failure/3`,
  `:956-994`). Inside that sleep the supervisor restarts the Repo and every
  later child, and a caller's call reaches the new store. The writer task
  survives all of this. It was started with `Task.Supervisor.start_child/2`
  under `FermixCore.TaskSupervisor`, the second child of the root supervisor
  (`every_boot_children/2`), linked to that supervisor and only monitored by
  the store. `:rest_for_one` restarts the children after `Repo`, not those
  before it.
- **The insert (21):** a turn is added; the Repo dies before it serves the
  insert, and the writer sleeps. The new store's first read
  (`handle_call({:get_history, ...})`, `:343-347` → `load_conversation/3`,
  `:601-624`) loads rows without the turn. The retry then commits it, and
  nobody tells the new store: its predecessor's monitor died with it. Until
  the next restart every turn replays a history without that turn. A
  compaction the new store accepts rewrites every chat row from its cache,
  and the turn is then gone for good.
- **The delete (21b):** the conversation is cleared; the Repo dies before it
  serves the delete, and the writer sleeps. The new store's first write
  (`add_message` → `ensure_loaded/2`) loads the rows the clear was deleting,
  so the cleared conversation is back in its cache. If that write's insert
  lands before the delete's retry, the retry then deletes the new turn
  too: the cache holds the old conversation, and the database holds neither
  it nor the new turn.
- **The replace (21c):** a compaction's replace is accepted and its write
  starts; the Repo dies before serving it, and the writer sleeps. The new
  store takes a turn (its cold load reads the rows from before the
  replace), and that insert lands. Then the old replace's retry deletes every
  chat row of the conversation and writes the compacted history, so the
  turn the new store acknowledged and still caches is gone from the
  database.
- **Likelihood:** needs a Repo crash with a write in flight, and a call
  reaching the new store within the writer's sleep. Rare.
- **Against the open question:** (a) no change. (b) fixes it when the new
  store's first read or write of a conversation is ordered behind the writes
  the writer still holds for it; a writer that outlives the store without
  that order still races it. (c) no change: no write failed for good.
- **Root change:** a store's first read or write of a conversation must come
  after every write of an earlier store for it.
- **Fix:** a cold load is a step in the conversation's queue
  (`request_load/3`, `conversation_store.ex:430-442`): the writer runs it
  behind every step queued before it, an earlier store's included, in a task
  of its own (`run/1`, `history_writer.ex:221-236`, which runs
  `read_stored_history/1`, `conversation_store.ex:763-779`), and sends its
  rows to the store that asked (`answer/3`, `history_writer.ex:179-180`). The
  store parks every request for a conversation whose load is on its way, in
  the order it came (`handle_call/3`, `conversation_store.ex:353-361`;
  `park/3`, `:448-449`), puts the rows in memory when they come and serves
  the parked requests in that order (`handle_info/2`, `:369-379`;
  `answer_parked/4`, `:451-468`). A request that needs no load (a clear, a
  replace) still needs none, and waits its turn behind a load already on its
  way. The writer's tasks run under a task supervisor of its own, beside the
  writer under one supervisor that ends both and passes it up
  (`start_link/1`, `history_writer.ex:84-94`), so after the writer's death no
  request of its tasks can reach the Repo after the new store's load; what
  it had queued is lost with the store's cache, which `:rest_for_one`
  restarts with it.
- **Tests:** in `conversation_store_durable_order_test.exs`, "a write the
  store that stopped had running", each with `RecordingRepo` holding the
  write and the next store's request taken while it is held: "an insert is
  in the next store's first read of the conversation" (before the fix the
  read answered the three stored turns without the held one), "a clear's
  delete is behind the next store's first write to the conversation"
  (before: the three cleared turns and the new one, where the new one alone
  belonged) and "a replace is behind the next store's first write to the
  conversation" (before: the three stored turns and the new one, where the
  summary, the kept turn and the new one belonged). `history_writer_test.exs`,
  "a writer that ends takes the tasks it started, and their supervisor,
  with it" (seen failing with the tasks under the application's task
  supervisor: no `:DOWN` for the task in 10,000 ms).

### STORE-3: a delete that fails is followed by the steps queued behind it, and the cleared conversation comes back (fixed)
- **Severity:** medium. `/new` is undone at the next restart, silently.
- **Status:** fixed (e3224e481), reading (c), the owner's decision:
  the clear visibly does not take, at once.
- **Checks:** `22_failed_delete_visibly_undone` holds `ClearShowsWhatLanded`
  with writes that fail on every attempt. Without `ForgetsFailed`,
  `22b_needs_forgets_failed` (4 states): the clear's delete fails on every
  attempt, and the store, told nothing, shows the conversation cleared
  while the rows hold all of it. `ClearedStaysCleared` does not hold where a
  delete can fail for good, by this decision, and is claimed nowhere there.
- **Counterexample (before the fix):** the conversation is cleared and its delete fails on
  every attempt. With every write drained, the rows from before the clear
  are still there for the next cold read.
- **Code:**
  1. `handle_call({:clear, key})` (`:305-318`): the cache holds an explicit
     empty history ("loaded and empty, not absent", `:306-308`), the version
     is bumped, and `enqueue_delete_history/2` (`:731-740`) starts the
     delete.
  2. `Repo.delete_messages/2` answers `{:error, reason}` or exits on each of
     its three attempts (`do_persist_history_operation/2`, `:933-946`;
     `retry_or_log_history_failure/3`, `:976-994`): logged as "conversation
     durable delete failed after 3 attempts", and the task returns normally.
  3. `handle_info` for the `:DOWN` (`:373-384`) starts the next queued step
     whatever the one before it did (`start_next_step/3`), so every turn
     added after the clear is inserted beside the rows the clear should
     have removed.
  4. The cache keeps saying cleared, so nothing shows it until the store
     next starts: then the cold read loads the whole earlier conversation
     with the new session's turns after it, and the earlier conversation's
     checkpoints are still there for the next compaction.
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
- **Fix:** the writer reports the delete that failed for good to the store
  that queued it (`answer/3`, `history_writer.ex:182-183`), and the store
  forgets the conversation, its history and its checkpoint, and moves its
  version on (`handle_info/2`, `conversation_store.ex:390-400`; `forget/2`,
  `:407-414`). The steps queued behind the delete still run, so the next
  request loads the earlier conversation with the turns taken after the
  clear: `/new` visibly did not take, at once instead of at the next
  restart, and memory and the rows agree. The failure's error is logged as
  before, and one warning beside it for the forgetting.
- **Tests:** `conversation_store_durable_order_test.exs`, "a clear the
  database refuses for good": "is visibly undone at once, in this store as
  in the next", with a trigger that aborts every delete from `messages`:
  before the fix the same store answered the turn taken after the clear
  alone (`["A check-in: did the Port Alder ferry work out on Saturday?"]`),
  where the rows held the three earlier turns and it.
  `conversation_store_load_test.exs`, "stays cleared while its durable delete
  has not landed", now holds the delete instead of refusing it: a refused
  delete is this finding's, and a delete still on its way is what that test
  pins.

### STORE-4: a Repo busy past 5 s exits the store from inside its own callback (fixed)
- **Severity:** medium. A slow Repo becomes a restart of the store and of
  every child after it.
- **Status:** fixed (e3224e481): the store makes no Repo call.
- **Checks:** `23_slow_repo_ends_no_store` holds `StoreSurvivesSlowRepo`
  with a Repo past its bound, which the writes' storage-on questions meet in
  their tasks, retried or failing for good. Without `NoRepoCallInStore`,
  `23b_needs_no_repo_call_in_store` (2 states): the store's own storage-on
  question exits it. With the queue in the writer (STORE-1's fix) that exit
  loses no queued step, so what was left of this finding is the restart
  itself, of the store and every child after it, which the rule rules out.
- **Counterexample (before the fix):** a turn is added and its insert commits; a clear is
  taken before the store has handled the insert's `:DOWN`, so its delete
  queues; the next `add_message` finds the Repo busy past its bound and the
  store exits. The queued delete is lost.
- **Code:**
  1. As STORE-1, steps 1 to 3, with the clear as the queued step.
  2. `add_message`: `append_and_persist/5` → `enqueue_persist_message/6`
     (`:713-729`) → `configured_repo/1` (`:799-807`). The store's `repo` is
     the registered name `Repo` (`init/1`'s default, `:273`; the child is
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
     (STORE-1), the store starts with a new identity (STORE-6's fix), and
     the caller's own call exits.
- **Scope:** every store callback that writes asks the same question:
  `add_message` and a marking `append_stopped_marker` through
  `enqueue_persist_message/6` (`:714`), `clear` through
  `enqueue_delete_history/2` (`:732`), and an accepted `replace_history`
  through `enqueue_replace_history/4` (`:743`). The cold load has the same
  exposure: `load_conversation/3` (`:601-606`) makes the same
  `enabled_server/1` call, then `load_messages_from_repo/4` (`:1083-1101`)
  and, for a history that begins with a summary or that the read cut at
  its bound, `read_checkpoint/3` (`:646-655`) make a `Repo.get_messages/2`
  each with the same default
  bound, and both raise on any error the Repo answers (`:621-622`,
  `:654`).
- **The compaction's own process:** since STORE-7's fix, a
  compaction makes no Repo call: its reads come from the snapshot and its
  writes go with the replace. What can still end its turn's task is its
  calls into the store, as any caller's (see "Not modelled").
- **Impact:** beyond this conversation: every conversation's cache and
  queue, and a cascade through every later child.
- **Likelihood:** the exit happens whenever the Repo falls 5 s behind while a
  history call is in the store; `Repo.periodic_opts/2` exists because
  periodic workers met that bound. Losing an acknowledged queued step in it
  is narrower: one must be queued behind a step whose `:DOWN` the store has
  not handled, or one between attempts.
- **Against the open question:** (a) no change. (b) removes the loss of
  queued steps, but the store still exits and every later child restarts.
  (c) no change.
- **Root change:** no Repo call with an exit-on-timeout bound inside the
  store's callbacks, for the storage-on question and for the cold load.
- **Fix:** the storage-on question is the step's, asked in its task on each
  attempt (`with_configured_repo/2`, `configured_repo/1`,
  `history_writer.ex:332-345`), where an exit is the attempt's and is
  retried like any other failure; the one exit that is not a failed attempt
  is that of a call to a Repo that is not running, which the step waits for
  (STORE-1). Whether there is a Repo at all the store reads from the process
  registry, with no call (`repo_running?/1`,
  `conversation_store.ex:1140-1142`): with none running it hands the writer
  nothing and answers from memory alone, as it did before the writer. With
  memory turned off the application starts it with no Repo at all
  (`conversation_store_child/0`). (Since then the store asks nothing, not
  even the registry: whether it has a Repo is the application's to decide as
  it builds the tree, none with memory turned off or on a device,
  `conversation_store_child/1` and `starts_repo?/1`, and a store with one
  hands every write to its writer, `HandsEveryWrite`.) The cold load runs in
  the writer's task (`read_stored_history/1`,
  `conversation_store.ex:763-779`) with the bounds it had, and its failure,
  an error or an exit, is its answer: the store fails each request that
  waited for it in its caller (`answer_parked/4`, `:457-468`; `call/2`,
  `:188-193`), whose public function exits there with
  `{:conversation_load_failed, reason}`, leaves the conversation not loaded,
  and stays up. A caller whose request waits on a Repo past its bound has
  its own call end after its 5 s; the store answers every other caller
  meanwhile.
- **Tests:** `conversation_store_test.exs`, "a repo that never answers
  whether storage is on": "ends the caller's own call, and the store
  answers the rest meanwhile", with a stand-in registered under a name that
  never answers `:enabled?`: before the fix the next caller's call to the
  store timed out (`exited in: GenServer.call(..., {:replace_history, ...},
  5000) ** (EXIT) time out`), the store being in its own call to the Repo.
  `conversation_store_load_test.exs`, "requests that arrive while a
  conversation loads": "are served once it has loaded, in the order they
  came" and "fail each caller when the load fails, and the store stays up"
  (before the fix each found the store blocked in its own load, and a call
  to it timed out). `history_writer_test.exs`, "a repo that refuses
  everything, and whatever else it is sent, restarts nothing" (the writer
  under a `:rest_for_one` parent with a child after it).

### STORE-5: a write that fails after its retries leaves the cache ahead of the database (fixed)
- **Severity:** low to medium, depending on the write: a lost insert is a
  turn gone at the next restart.
- **Status:** fixed (e3224e481), reading (c), the owner's decision.
- **Checks:** `24_failed_write_reloads` holds `DrainedReloadIsCache` with
  writes that fail on every attempt and no clear, so a break is a failed
  write's own. Without `ForgetsFailed`, `24b_needs_forgets_failed` (8
  states): a turn's insert fails on every attempt, and the cache keeps the
  turn the rows lack.
- **Counterexample (before the fix):** a turn is added and its insert fails on every
  attempt. With every write drained, the cache holds the turn and the rows
  do not.
- **Code:** `do_persist_message/2` (`:893-908`) gets `{:error, reason}` or
  an exit; `retry_or_log_persist_failure/3` (`:956-974`) tries twice more,
  logs "conversation durable write failed after 3 attempts", and the task
  returns normally. Nothing reaches the caller, who had `:ok`, or the cache.
  The next step starts (`handle_info`, `:373-384`). The turn lives in the
  cache until the store next starts. A failed replace rolls back whole
  (`finish_message_replace/2`), its checkpoint included, leaving the
  compacted cache over the rows it meant to replace; the store keeps the
  checkpoint it accepted, so the next compaction's prior is its summary
  (STORE-7's fix). A failed delete is STORE-3.
- **Against the open question:** (a) the rule is false by design until a
  restart shows the difference. (b) a store's restart loses nothing and a
  writer's restart reloads the cache; a write that fails and is logged
  without the writer restarting is unchanged unless (b) also says what a
  failure does. (c) the rule holds: the next read is the database's. The
  turn in progress then loses its own message from what the next turn
  replays.
- **Fix:** as STORE-3's: the writer reports the write whose attempts are
  spent, or whose task ended without answering, to the store that queued it,
  and the store forgets the conversation (`forget/2`,
  `conversation_store.ex:407-414`). Its version moves on, so a snapshot taken
  before the forgetting is refused as stale (STORE-6's rule, within one
  store). A replace whose write failed is forgotten with the checkpoint it
  carried, and the next compaction reads again the turns that summary
  covered. The turn in progress loses its own message from what the next
  turn replays, as reading (c) said.
- **Tests:** `conversation_store_test.exs`, "a write that fails for good
  drops its conversation from memory", which replaces "keeps in-memory
  history and returns when durable write fails": before the fix the same
  store still answered the failed turn
  (`[%{role: "user", content: "do not block reply", ...}]` where `[]`
  belonged), and a new store reads `[]` either way; "a snapshot taken before
  a failed write's forgetting is refused as stale after it" (before: the
  replace answered `:ok`). `compactor_test.exs`, "a compaction after a
  replace that never landed summarizes its turns again", which replaces "...
  summarizes on the first summary": that test pinned the store keeping a
  failed replace's checkpoint as the next prior, which this decision
  changes.

### STORE-6: versions restart at 0 with the store, so a compaction from before the restart passes the version check (fixed)
- **Severity:** medium. An acknowledged message is erased from the cache and
  the database.
- **Status:** fixed (ae40ad04e).
- **Checks:** both run with a store that dies on its own and no write ever
  retried, so every step keeps the Repo's order and neither trace needs a
  retry window.
  - `25_version_names_its_store` holds `ReplaceAcceptedByItsStore` with one
    stored turn; without `VersionNamesStore`, `25c_needs_version_names_store`
    is the coincidence of numbers below, in 10 states: the new store's own
    change is a clear, which needs no load, where the old check's 9 states
    had it take a message.
  - `25b_version_zero_names_its_store` holds `ReplaceErasesNoLaterAppend`
    with two stored turns; without `VersionNamesStore`,
    `25d_needs_version_names_store_at_zero` is the version-0 form below, in
    13 states where the old check's were 8: the load now takes steps of its
    own.
- **Counterexample (25, before the fix):** a reply is added and its insert
  commits; the compaction reads the history at version 1 and writes its
  checkpoint; the store dies; the new store takes a message (its own version
  1) and its insert commits; the compaction's replace with expected version
  1 is accepted, and drops the message the new store took.
- **Counterexample (25b, before the fix):** the compaction reads the two
  stored messages from a store that has not changed the conversation, so at
  version 0; the old store takes a message and its insert commits; the
  checkpoint commits; the store dies; the new store reads the conversation,
  which bumps no version, so it is still at 0, and accepts the replace. The
  replace drops the message the old store took from the cache and, when it
  lands, from the rows. No number has to coincide: an absent entry reads 0
  in every store, and reads do not move it.
- **Code (before the fix, lines as at 2a8525917):**
  1. `add_message`: the version becomes 1 (`bump_history_version/2`,
     `:500-507`), and the insert commits.
  2. The compaction's snapshot, `get_history_snapshot/2` (`:234-240`), gives
     the history and version 1. It comes from the post-delivery compaction
     (`commit_turn/4` → `maybe_auto_compact/4` →
     `compact_when_over_threshold/4` → `conversation_history/2`), from the
     preflight one in `run_message_loop`, or from `/compact`
     (`Commands.Compact.execute/3`, `compact.ex:36-37`). The summary call to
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
- **Likelihood (before the fix):** a store death during a compaction's
  summary call. The coincidence of numbers (25) is rare. The version-0 form
  (25b) needs none. A `/compact` of a conversation the store has loaded and
  not changed reads version 0: the first one after a restart, or on a
  conversation only read since. Then any store death during the summary
  makes the new store accept the replace, if the new store has not changed
  the conversation before the replace arrives (reads do not count). What the
  replace erases is whatever was added after the snapshot. A turn's own
  compaction does not read 0. The post-delivery snapshot follows the reply's
  append. The preflight one runs only when `MainAgent` holds the
  conversation's context tokens from the turn before (`last_context_tokens`,
  `main_agent.ex:409`), which it keeps in memory and loses with every
  restart of the store, a later child. That turn, committed or refused for
  context length, then ran under the same store and changed the
  conversation: either one stored its user message before its run.
- **Against the open question:** none of the three readings touches it.
- **Root change:** a version that cannot repeat across starts of the store,
  so a snapshot taken from an earlier store is always stale; and an absent
  entry must not read the same in two stores, or the version-0 form stays.
- **Fix:** a version names the start of the store that gave it out. `init/1`
  draws an identity no earlier start in this VM had (`store_id:
  make_ref()`, `conversation_store.ex:263`); `history_version/2` (`:696`)
  is that identity with the conversation's count, so an absent entry reads
  as this start's zero; `get_history_snapshot/2` hands it out (`:353-364`),
  and `stale_history?/3` compares the whole value (`:691-693`). The type is
  one named opaque type, `history_version()` (`:25-28`), which the snapshot
  carries; its callers (`TurnRunner.run_auto_compaction/5` and
  `commit_compacted_history/5`, `Commands.Compact.execute/3` and
  `handle_result/2`) only pass it back, and `replace_history/3` refuses any
  other shape of `expected_version:` in the caller's process (`:211-220`).
- **Tests:** `conversation_store_test.exs`, "a snapshot taken before the
  store restarted": "is refused after the restart, though the new store
  reached the same number" (25's form) and "is refused after the restart
  when taken of a loaded conversation nothing changed" (25b's). Both
  answered `:ok` before the fix.

### STORE-7: a compaction that read the history before a clear writes its checkpoint after it (fixed)
- **Severity:** medium. The cleared conversation comes back into the new
  session's summaries.
- **Status:** fixed (ae40ad04e), in two parts: the checkpoint travels
  with the replace, and the prior with the snapshot.
- **Checks:** `01_history_follows_calls` holds `ClearLeavesNoCheckpoint`,
  which the old `26_checkpoint_after_clear` broke in 01's world, and
  `HistoryCovered`. Without `CheckpointInReplace`,
  `26_needs_checkpoint_in_replace` is the old counterexample in 12 states
  where it was 8: the load now takes steps of its own. Without `PriorFromSnapshot`,
  `26b_needs_prior_from_snapshot` (12 states) is the second part's: the
  second compaction reads its prior from the Repo while the first's replace
  is still queued, behind an insert whose answer the writer has not taken,
  so its prior is the earlier checkpoint and its summary drops the turns the
  first covered. A first replace that fails for good is now forgotten with
  its checkpoint (STORE-5's fix), and the next compaction reads the turns
  again.
  `26c_orphaned_checkpoint_stays_out` holds `ClearedStaysCleared` for a
  checkpoint row the code before the fix left behind a clear; without
  `CheckpointNeedsSummary`, `26d_needs_checkpoint_needs_summary` (7 states)
  is the first load taking that row and the next compaction's summary made
  on it. Until STORE-8's fix a load cut at its bound still took the stored
  row (27b and 27c, which went with that fix).
- **Counterexample (before the fix):** a reply is added and its insert
  commits; the post-delivery compaction reads the history; the owner sends
  `/new`; the clear's delete commits; then the compaction's checkpoint
  insert commits. Its replace is refused as stale, and the checkpoint stays.
- **Code (before the fix, lines as at 2a8525917):**
  1. The Queue's `deliver_response/3` delivers the reply and calls
     `commit/4` in the turn's task. `commit_turn/4` adds the reply
     (`turn_runner.ex:260`), then runs `maybe_auto_compact/4` →
     `compact_when_over_threshold/4` → `conversation_history/2` for the
     snapshot. `run_auto_compaction/5` → `compaction_attempt/4` →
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
- **Likelihood (before the fix):** the window is the summary call of a
  post-delivery compaction, which starts as the reply is delivered, while
  the owner reads it; compaction runs on long conversations, the ones an
  owner resets.
- **Against the open question:** none of the three readings touches it.
- **Root change:** the checkpoint is written with the replace that commits
  it, under the same version check and order, not beside it; or `/new` waits
  for the running turn, which the gateway pins would show.
- **Fix, the checkpoint with the replace:** the compactor writes nothing.
  `create_summary/3` (`compactor.ex:121-130`) gets the checkpoint as data
  from `checkpoint_for/6` (`:343-355`), its `checkpoint_summary` row
  (`checkpoint_attrs/3`, `:390-410`) and its resource revision
  (`Resource.Registry.revision_attrs/5`, which `Registry.commit/5` builds
  its revision with too), and `Compactor.compact/2` returns it as the
  result's `checkpoint`. Both callers hand it to `replace_history/3` with
  the snapshot's version (`commit_compacted_history/5`,
  `turn_runner.ex:2147-2166`; `Commands.Compact.handle_result/2`,
  `compact.ex:99-130`). A replace refused as stale writes nothing at all. An
  accepted one queues one durable step that carries it
  (`history_operation_context/6`, `conversation_store.ex:787-797`;
  `safe_replace_messages/4`, `:927-931`), and `Repo.replace_messages/4`
  writes it in the same `BEGIN IMMEDIATE` after the replaced rows: the row,
  then the revision (`insert_message_checkpoint/2`,
  `commit_resource_revision_in_tx/2`). A transaction that fails rolls back
  whole, checkpoint and revision included. `replace_history/3` checks the
  checkpoint in the caller's process as the Repo writes it
  (`Repo.check_message_checkpoint!/1`, from `:225-245`), so no checkpoint a
  caller can pass raises in the store or the Repo, and beside it each
  message as the store's normalizer takes it and each row as the Repo
  writes it: the conversation's thread scope, the options its rows read,
  and its metadata, the markers its message carries or else the caller's
  (`check_rows!/3`, `check_row!/2` and `check_row_string!/2`, `:180-208`;
  `Repo.check_message_metadata!/1`); and the compactor reads its
  persistence setting before the summary call (`persist_checkpoints!/1`,
  `compactor.ex:132-143`).
- **Fix, the prior with the snapshot:** with the checkpoint written only by
  the replace, the compactor's own read of its prior (`latest_checkpoint/1`)
  found none after a replace that failed, and the turns the lost summary
  covered went into no summary; it also raced a replace not yet landed. The
  store now keeps the conversation's latest checkpoint beside its history
  and version (`checkpoints`, `init/1`, `:265-268`): set to what an accepted
  replace carries, none included (`accept_checkpoint/3`, `:673-676`),
  dropped by a clear (`:313`), read by the cold load (`load_checkpoint/4`,
  `:635-655`), and handed out in the snapshot (`:353-364`). The load takes
  the newest stored row for a history that begins with a summary, the one
  that row stands for, and for one the read cut at its bound, whose summary
  may be among the older rows it left, as the compactor's own read took it
  (27b, 27c; since STORE-8's fix no load is cut, and the case is gone). For
  a history it read whole that holds no summary it takes none: that keeps
  out a row the code before the fix left behind a clear, as in the
  counterexample above, since the cleared conversation's rows are gone and
  no history holds that row's summary (26c, 26d). What stays unprotected is
  under "Not modelled". The compactor takes its prior from `prior:`, the
  snapshot its caller read, and makes no Repo call of its own; the route's
  rule on a tainted prior stays in it (`prior_for_route/2`,
  `compactor.ex:307-336`), on the taint the store reads from the row's
  metadata (`tainted_metadata?/1`, `conversation_store.ex:683-685`).
  `latest_checkpoint/1` and the compaction context's `memory_repo`, which
  fed only that read, are gone.
- **Tests:** `compactor_test.exs`, "a compaction that read the history
  before a clear leaves no checkpoint behind" (before the fix, the
  conversation's `checkpoint_summary` rows held the summary right after the
  compaction), "the replace that commits a compaction writes its checkpoint
  with it, or nothing", and "a compaction after a replace that never landed
  summarizes on the first summary" (with the prior read from the Repo, the
  second prompt had none); "a clear between two compactions leaves the second
  without a prior" and "after a restart, the next compaction's prior is the
  stored checkpoint" pin what the store must keep, each seen to fail with
  the store's clear or load of the checkpoint taken out.
  `turn_runner_stale_compaction_test.exs`, "a post-delivery compaction
  leaves its checkpoint and its revision", and `dispatcher_test.exs`,
  "threads memory context into manual compact commands", each seen to fail
  with its caller's `checkpoint:` dropped;
  `turn_runner_stale_compaction_test.exs`, "a second post-delivery
  compaction summarizes on the first one's summary", and
  `commands_test.exs`, "a second /compact summarizes on the first one's
  summary", each seen to fail with its caller's `prior:` taken out.
  `compactor_test.exs`, "a conversation grown past the load's bound since
  its compaction keeps its prior" (before the load took the row for a read
  cut at its bound, the snapshot's checkpoint was `nil`; since STORE-8's fix
  "a conversation grown past the store's message bound since its compaction
  keeps its prior", whose load reads the summary row itself), "a whole history
  with no summary has no prior, whatever checkpoint row is stored" and "a
  checkpoint row with no chat rows beside it is no prior, in a store or the
  next"; `conversation_store_load_test.exs`, "what a cold load reads"; and
  `conversation_store_test.exs`, "a replace that carries no checkpoint
  leaves the conversation none" (each fails with its rule taken out of the
  store). `conversation_store_test.exs`, "a checkpoint the Repo
  could not write raises in the caller, and nothing is taken", "a message
  the store could not take raises in the caller, and the store lives", "a
  row the Repo could not write raises in the caller, and the Repo lives"
  and "a marker or a thread scope the Repo could not write raises in the
  caller, and the Repo lives" (before its check, the replace answered `:ok`
  and the Repo raised on the row); `compactor_test.exs`, "a checkpoint
  setting that is not true or false fails before the summary is paid for".

### STORE-8: a compaction after a cold load deletes the older rows the load never read (fixed)
- **Severity:** medium. Durable history that no summary covers is deleted,
  silently.
- **Status:** fixed (86c66e40b), the owner's decision: read the
  whole conversation, and compact a backlog larger than one summary call
  takes in passes. Both halves were needed: the read alone, built once and
  withdrawn, left a conversation larger than the summarizing model's window
  that no compaction could take in one call, so every turn was refused
  until `/new`; the passes alone left this finding.
- **Checks:** `27_cold_load_reads_every_row` holds
  `ReplaceDeletesOnlyWhatItRead` with two stored turns, a load of them, and
  appends, a clear and a compaction of what it loaded beside it, nothing
  failing (`StoredRows = 2`). Without `ReadsWhole`,
  `27a_needs_reads_whole` (12 states) is the old trace below, the load
  reading the newest row alone. Before the fix it was
  `27_cold_read_window_erases_rows`, `violated STORE-8` with `LoadLimit = 1`;
  `27b_prior_survives_short_load` and
  `27c_needs_short_load_takes_checkpoint`, which held the prior across a
  load cut short of its summary, went with the cut case (see "What holds").
  `27b_prior_survives_load` holds that rule, `PriorSurvivesLoad`, with the
  whole read, and `27c_needs_reads_whole_prior` (4 states) is the load of
  the newest row alone handing the store no checkpoint.
- **Counterexample (before the fix):** the first `add_message` after the store starts finds
  the conversation not in memory, waits, and asks the writer for its load;
  the load reads only the newest stored row, and the store puts it in memory
  and appends the turn; a compaction reads the cache and makes its summary,
  and its replace is accepted; the insert commits, then the replace. The
  replace's write deletes the older stored row, which the snapshot never
  held and the summary does not cover. Since STORE-2's fix the load is four
  steps where it was part of the first one (the request parked, the load's
  read, its answer installed, the parked request served), so the trace is 12
  states where it was 8; the finding is the same.
- **Code:**
  1. `handle_call/3` (`:344-352`) → `request_load/3` (`:420-431`), whose
     step reads with `repo_read_limit/2` (`:1002-1005`) of
     `state.max_messages`, `:infinity` by default
     (`configured_max_messages/0`): the backfill bound, 1,000
     (`@repo_backfill_limit`). The writer's task runs
     `read_stored_history/1` (`:749-768`): `Repo.get_messages/2`
     (`fetch_messages/3`: `ORDER BY created_at DESC, id DESC LIMIT ?`)
     returns the newest 1,000 chat rows, and the store caches them as the
     conversation's whole history (`install_history/3`, `:467-472`,
     `cache_window/2`). A cold read by `get_history/2` or
     `get_history_snapshot/2` with no limit takes the same path.
  2. The compaction's snapshot is that cache. `Compactor.compact/2`
     summarizes the older part of the snapshot, with the newest prior
     checkpoint as its prior: a load cut at its bound takes the stored row
     whether or not the rows it read hold its summary (`load_checkpoint/3`,
     `:784-790`; 27b).
  3. `replace_history/3` is accepted, and its write is
     `Repo.replace_messages/4` with `kind: "chat_message"`
     (`history_selector/4`, `:968-969`). `delete_message_rows_of_kind/2`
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
  (`append_message/3` trims it, `:726-731`), and every compaction of a
  conversation longer than the window does the same, restart or not.
- **Against the open question:** none of the three readings touches it.
- **Root change:** a replace deletes only the rows its snapshot read (for
  example, the chat rows from the oldest one the snapshot held onward), or
  a cache filled by a bounded read is known to be partial and its replace
  keeps what the read left.
- **Fix:** the load reads every chat row of the conversation
  (`load_messages_from_repo/2`, `conversation_store.ex:999-1011`, with
  `limit: :infinity`, which `Repo.get_messages/2` reads as no `LIMIT`,
  `fetch_limit/1`), in the writer's task as before, so the history a
  compaction snapshots, and its replace rewrites, is the whole
  conversation. `@repo_backfill_limit`, `repo_read_limit/2` and the
  read's `cut_at_bound?` went, and with them the case of the stored
  checkpoint's rule for a load cut at its bound
  (`stored_checkpoint_is_latest?/1`): a stored checkpoint is the prior when
  the history begins with a summary (`load_checkpoint/3`, `:784-790`). The
  other half is in `Memory.Compactor`: one summary call's prompt is held to
  one and a half budgets (`split_for_summary_call/3`,
  `compactor.ex:216-226`), and a compaction whose older part is more than
  that summarizes the oldest exchanges that fit, keeps the rest and says
  more remains; its callers run it again on a new snapshot, forced, since
  what was left may be within the budget, up to `Compactor.max_passes/0`.
  Since 13 December 2026 a compaction keeps only the newest exchanges within
  `Compactor.keep_tokens/0` (about 8,000 tokens on every model, where it kept
  half its budget), so the summary carries everything older. The store's message bound (`max_messages`, an
  operator setting) keeps its meaning: an integer one caches the newest of
  what the load read, as it cached the newest of what it read before, and
  its replace still deletes the rows outside it (see "Not modelled").
- **Test:** `compactor_test.exs`, "after a restart, a compaction of over a
  thousand turns since the last one loses none": 1,005 turns stored after
  a compaction's summary and checkpoint, a new store, a compaction of its
  snapshot and its replace. Before the fix the summary's input began at the
  sixth turn (`assert prompt =~ hd(turns).content`, the left side starting
  "... Older messages:\n\n[2026-03-02 09:00 assistant] Ferry log entry
  0006: ..."), and the replace deleted the first five.

### STORE-9: a compaction can keep a turn older than one it summarized, and the summary then reloads behind it (fixed)
- **Severity:** high for the conversation it reaches: every later turn fails
  on the Anthropic adapter until `/new` or another compaction.
- **Status:** fixed (ae40ad04e).
- **Checks:** `01_history_follows_calls` holds `SummaryLeadsRows`; without
  `KeepsSuffix`, `28_needs_keeps_suffix` (15 states) is the counterexample
  below, and since STORE-2's fix `08_checkpoint_survives_faults` holds it
  with every fault on (`09b_needs_keeps_suffix_faults`, 15 states, without
  `KeepsSuffix`). `28b_summary_leads_reload` holds `SummaryLeadsReload` on
  the rows such a compaction left; without `LoadOrdersSummaries`,
  `28c_needs_load_orders_summaries` (4 states) is their first load.
- **Counterexample (before the fix):** three turns, a short one, a long one
  and a short one; a compaction keeps the newest and the first, since the
  first still fits after the long one did not, and summarizes the long one.
  The summary takes the long turn's stamp. Once its replace lands, the rows
  in `created_at` order are the first turn, the summary, the newest: a
  system message that does not lead.
- **Code (before the fix, lines as at 2a8525917):**
  1. `split_for_compaction/2` (`compactor.ex:202-222`) walks the history
     from the newest: the newest is kept, then each message that fits the
     half budget left, and one that does not goes to `older`. Nothing stops
     the walk there, so an older, smaller message after it is kept.
  2. `checkpoint_message/2` stamps the summary with `List.last(older)`'s
     time (`put_checkpoint_timestamp/2`, `:263-272`), on the ground that it
     then "reloads ahead of the kept turns", which holds only when every kept
     turn is newer than every summarized one.
  3. The replace writes the summary and the kept turns with their stamps,
     and a cold read orders by them (`fetch_messages/3`, `ORDER BY created_at
     DESC, id DESC`); `load_messages_from_repo/3`
     (`conversation_store.ex:879-908`) drops content-less turns and
     returns the rest in that order. The kept older turn loads ahead of the
     summary.
  4. `Providers.Anthropic.Messages.split_system/1` (`messages.ex:380-397`)
     makes the leading run of system messages the `system` field; a system
     message after a turn reaches `to_block_message/1` (`:403-405`), which
     raises "requires system messages to lead the transcript".
- **Impact:** after a restart, every turn of that conversation raises on
  the Anthropic adapter, until `/new` or a compaction that drops the kept
  turn. A second compaction in the same store keeps the cache's order and
  never meets it; any restart of the store does.
- **Likelihood (before the fix):** a short turn kept from before a long one
  that does not fit: a short question before a long answer, the common
  shape of a chat. There the walk reaches a long turn that does not fit
  with room still left for the short one before it.
- **Against the open question:** none of the three readings touches it.
- **Root change:** a compaction keeps a suffix of the history, so the
  summary's stamp is older than every kept turn; and a load puts a summary
  back first, for rows already written the old way.
- **Fix:** both. `split_for_compaction/2` latches (`compactor.ex:226-244`):
  once a message does not fit, it and everything older are summarized, so
  the kept turns are a suffix, all newer than the summary's stamp, and the
  cache's order is the stamp order. The cold load puts summary messages
  ahead of the turns and keeps the order of everything else
  (`summaries_first/1`, `conversation_store.ex:1103-1113`), beside the
  repair it already made for content-less turns: rows written since the
  latch load unchanged, and rows an earlier compaction left load in the
  order the cache had before the restart, which un-wedges a conversation
  that raised on every turn. `Compactor.checkpoint_summary_message?/1` is
  the one test of a summary message, the compactor's and the load's.
- **Tests:** `compactor_test.exs`, "the turns a compaction keeps are the
  newest, after every turn it summarizes" (before the fix, the kept turns
  began with the older short one) and "after a compaction and a restart, the
  summary leads the history the store reloads" (before, the reload began
  with that turn); `conversation_store_load_test.exs`, "rows a compaction
  left with a kept turn older than its summary": "load with the summary
  first and the turns in their order after it" and "reload into a
  transcript the Anthropic adapter takes" (before, `Messages.chat/3` raised).

## Done

Every caller has made its calls (all its appends and clears), every
compaction has ended, no step is running or queued, no answer waits in the
writer's or the store's mailbox, and no request waits behind a load.

## Bounds

One stored turn, two appended, one clear, two compactions, one store
restart, and a cold load that reads every row; 08, 20 to 24, 25 and the
witnesses but 19 run one compaction, 24 no clear, 25b and 27 two stored
turns, 26c two stored turns, one append and no clear, 27b three stored turns
with their compaction's summary and one append, 28b two stored turns
as a compaction before STORE-9's fix left them and one append.
`01_history_follows_calls` holds over 4,035 distinct states,
`08_checkpoint_survives_faults` over 590,355,
`20_store_death_keeps_queued` over 21,064,
`21_store_death_reads_behind_writes` over 24,748,
`21g_repo_away_past_wait` over 97,429,
`21e_writer_death_takes_its_tasks` over 22,066,
`22_failed_delete_visibly_undone` and `23_slow_repo_ends_no_store` over
44,557 each, `24_failed_write_reloads` over 3,582,
`25_version_names_its_store` over 17,331,
`25b_version_zero_names_its_store` over 27,783,
`26c_orphaned_checkpoint_stays_out` over 2,850,
`27_cold_load_reads_every_row` over 2,832, `27b_prior_survives_load` over
29,188 and `28b_summary_leads_reload` over 6,676; each check runs in under
30 s on one worker. Only the checks
where the Repo dies (08, 21, 21g) explore more than they did before the
store's last moments came into the model; every other check explores the
states it did, the same number at one more of each too (01's 194,212
below, run again).

With one more of each (stored turns, appends, clears, store restarts and
compactions; 24 and 26c still with no clear), on four workers: 01 holds over
194,212 distinct states, 20 over 9,399,279, 21 over 11,803,175 (under four
minutes), 21e over 13,310,640, 24 over 367,680, 25 over 7,329,843, 25b over
12,578,103, 26c over 456,894, 27 over 122,628, 27b over 17,638,960 (about
three minutes) and 28b over 3,104,004. 22
and 23 do not finish within ten minutes there; with one more stored turn,
append and clear and their one compaction (they have no death, so the
restarts do not count), each holds over 2,972,481. 08 at one more of
everything is out of reach; with one more append and one more restart, its
two rules hold over 24,630,371 (about nine minutes). 21g, where a write can
fail with the Repo away, does not finish within ten minutes at one more of
each; with one more stored turn, append, clear and restart and its one
compaction it holds over 23,249,560 (about six minutes).
26c holds with a clear of its own too (15,674 states): it was kept without
one because a store that died with the clear's delete queued lost it, which
was STORE-1's.

## Entry points

Every writer of the state the spec models, and where it is:

- The store's cache, versions, checkpoint and parked requests, all in its
  own process: `handle_call/3` for every request (`AddMessage` for
  `add_message` and a marking `append_stopped_marker`, `Clear`, `Read` for
  `get_history` on a miss, `Snapshot` for `get_history_snapshot`, `Replace`),
  which parks it, asks for a load or serves it (`serve/2`; `ServeAdd`,
  `ServeClear`, `ServeRead`, `ServeSnapshot`, `ServeReplace`); `handle_info/2`
  for a load's answer and for a write that failed for good (`HandleInbox`),
  and the parked requests served after a load (`ServeParked`); `init/1`,
  which also draws the store's identity (`StoreDies`, `StoreStops` after
  `RepoDies`, `StallExit`, `WriterDies`).
- The writer's queue, in its own process: `handle_cast/2` for `:enqueue`
  (inside each step that queues one, `Enqueue`), and `handle_info/2` for a
  step's answer or `:DOWN` (`HandleDown`); its start (`WriterDies`). A call
  to it is answered with an error and changes nothing.
- Whether a Repo and a store run: `Application`'s tree, which stops the
  children after a Repo that died, the store last, and starts the Repo
  again, then the store (`RepoDies`, `StoreStops`, `RepoReturns`); and,
  once, whether the store has a Repo at all (`conversation_store_child/1`:
  none with memory turned off or on a device, not modelled).
- Their callers: `TurnRunner.persist_user_message/4` and `commit_turn/4`'s
  reply, an open loop's check-in (`OpenLoops.CheckIn`), a heal run's notice
  (`Jobs.HealRun`) and the Queue's stopped marker (`Gateway.Queue`) append;
  `Commands.New` clears; `TurnRunner.commit_compacted_history/5` and
  `Commands.Compact.handle_result/2` replace, with the compaction's
  checkpoint, once for each pass of a request; every reader that misses
  loads (`TurnRunner`, `Delivery.FrozenOrigin`, `Voice.Bridge`). The
  benchmark runners (`Bench.Runner`, `Memory.ConversationWriteBenchmark`)
  write to stores of their own, the latter with a writer of its own;
  `Voice.Bridge`'s private store has no Repo.
- The compactions: `Compactor.compact/2` keeps the newest turns, and the
  older ones its one summary call cannot take, makes the summary and the
  checkpoint on the snapshot's prior, and writes nothing (`Summarize`; with
  `CheckpointInReplace` or `PriorFromSnapshot` off, the compactor's own
  Repo call). Its callers run it once for each pass, a `Snapshot`, a
  `Summarize` and a `Replace` each.
- The conversation's rows in `messages`: `Repo.insert_message/2` (a task's
  insert, `LandWrite`), `Repo.delete_messages/2` (a task's delete,
  `LandWrite`), `Repo.replace_messages/4` (a task's replace, with the
  compaction's checkpoint row and revision, `LandWrite`); a load reads them
  (`LandLoad`). The one other statement that writes `messages` is a
  migration that renames a channel at boot, before any store runs.

## Not modelled

- Other conversations: the store keys the cache, the version, the checkpoint
  and the parked requests by conversation, the writer its queues, and a
  store's or a writer's death drops every conversation's alike.
- How long a task sleeps between attempts (100 ms, then 200 ms): a waiting
  task may wait here across any number of steps, where the code bounds it
  to about 300 ms. Also the instant between a task's start and its first
  request, when a later request can still go first: in the code nothing
  orders two tasks' first sends, a race the per-conversation order also
  closes; and arrival order across senders, taken to be send order.
- The hop from a step's task through the writer to the store: the writer
  sends a step's answer, or its failure, in the callback that starts the
  conversation's next step, and the spec puts it in the store's mailbox as
  the task ends, which keeps the order the steps ran in. Likewise the
  store's cast to the writer is taken as it is sent.
- A load that fails (the Repo answers an error, or a read exits past its 5 s
  bound): the requests that waited for it fail in their callers, with
  `{:conversation_load_failed, reason}`, and the conversation stays not
  loaded, so nothing changes in memory or the rows; the ExUnit tests carry
  it. A load that the Repo's death ends while its store still runs: its
  requests fail in their callers; here the load stays on its way and its
  requests wait until the tree stops the store, which serves none of them
  either way.
- A caller's own call into the store: `add_message/4` and its twins call with
  the 5 s default, so a caller whose request waits behind a slow load exits,
  while the store still serves the request when the load comes. The write is
  then applied and never acknowledged; in the model every request the store
  takes is served or dropped with the store.
- A read of a conversation with nothing stored: its load finds nothing and
  changes nothing, so the model takes a read only while rows are stored,
  which keeps the loads bounded.
- A store with no Repo (`repo: nil`: `Voice.Bridge`'s private store, and
  the application's own with memory turned off or in a tree that starts no
  Repo, a device's, which `conversation_store_child/1` decides once as the
  tree is built): it hands the writer no write and no load
  (`needs_load?/3`, `enqueue_persist_message/6` and its twins) and the
  change is in memory alone, as its telemetry says (`durable?`). A store
  with a Repo does not start without its writer running, and never asks
  whether its Repo runs; one started by hand over a Repo name nothing
  registers (tests) has its steps wait as long as it was told and then
  fail, and forgets the conversation, as for any Repo that stays away.
- A load that waits for the Repo past its bound: it fails like any other
  load. The store that asked was stopped by the tree meanwhile, so nobody
  is told.
- How often a waiting step looks for the Repo (every 25 ms): it runs at its
  first look after the Repo is back, taken here as when it is back.
- A writer whose task supervisor cannot start a task: only while that
  supervisor is down, which ends the writer with it.
- An integer `max_messages` window: its cache is the newest `max_messages`
  messages, and its replace still deletes the rows outside it. The read that
  asked for a load answers with what the load read, which differs from the
  cache only for a read asking more rows than the store keeps.
- A Repo killed between committing a row and answering: the task's call
  exits and its retry writes the row a second time. Rows here are a set, so
  a duplicate does not show.
- The content of a summary and the provider call that makes it; a summary
  the provider refuses, which ends the compaction before it makes anything,
  and a request's passes with it, those before it committed; token sizes,
  so which turns a compaction keeps is chosen freely (a suffix with
  `KeepsSuffix`, any set that holds the newest turn without it), a pass
  that keeps more than fits, the older turns its one summary call could not
  take, among those choices; and a request's bound on its passes, since each
  pass is a compaction and `MaxCompactions` bounds them all. A checkpoint
  the database refuses fails the replace's transaction, which is `Fail`.
- A compaction that ends before its replace: a `/stop` during the
  post-delivery compaction, or any other end of its process. It writes
  nothing, since its checkpoint is data until the replace commits it.
- Two compactions at once (a turn's and a `/compact`): the model runs them
  one after another; their versions make the later replace of two that read
  the same version stale.
- A replace that carries no checkpoint: a compaction with checkpoint
  persistence off (application config; no release sets it), or one on a
  cached summary (`cache:`, which no caller passes). Every compaction here
  carries its own checkpoint, so its replace sets the store's checkpoint to
  it; in the code a replace that carries none leaves the conversation none,
  and the next compaction has no prior. A load after it still takes the
  newest stored row, an earlier compaction's, since the history it wrote
  begins with a summary.
- A checkpoint row the code before ae40ad04e orphaned is no longer a
  limit: since STORE-8's fix no load is cut at a bound, so a history that
  holds no summary never takes it, however long the conversation has grown
  (26c holds that for any history the load reads).
- Two rows with one `created_at`: a summary's stamp is that of a turn it
  summarized, whose row its replace deletes.
- A checkpoint row's own stamp, the time its replace lands: the newest row
  is taken to be the latest compaction's, which holds while replaces land
  in the order the store accepted them, as one writer's do.
- The markers a message carries (taint, guest, spoken and the rest): a
  replace and a reload carry them alike, a prior's taint included.
- Clock steps: `created_at` is taken to grow in the order the store takes
  its turns.
- The root supervisor's restart intensity (three restarts in five seconds by
  default): a child that dies faster than that ends the core application.
- History search, and the checkpoint's resource revision, which commits in
  the replace's transaction (`commit_resource_revision_in_tx/2`): they read
  or record and write no conversation row.

## Re-read for the types an app names in its hello (2026-12-07)

`2ad181c7d` staled the `turn_runner.ex` pin, in comments only: the ones in
`run_message_loop/5`'s options to the loop, and above `with_drafts/3`,
`sealed_drafts/2`, `draws_choices?/1`, `draws_email_drafts?/1` and
`choices_note/1` (not pinned), now say the app session that carried the
turn where they said the phone. No code changed, so no step, variable or
check did. The
`turn_runner.ex` citations past `draws_email_drafts?/1`, whose comment grew
a line, moved down one with the code.

## Re-read for the session a compaction is told under (2026-12-15)

`1ce9c27e8` staled three pins.
- `turn_runner.ex`: the compaction functions, from
  `maybe_preflight_auto_compact/3` and `maybe_auto_compact/4` down to
  `compacted_history_committed/5`, take the compaction's subject where they
  took the conversation key: the key, the turn's session and which of the
  turn's two compactions it is (`Memory.CompactionTelemetry.subject/3`).
  Every call into the store reads the key from it and is the call it was.
  Each skip and each committed pass is told through `CompactionTelemetry`,
  where these functions emitted the events themselves, at the same points
  and with the same reasons. `commit/4` and `commit_turn/4` take what the
  run answered (`t:TurnRunner.ran/0`) where they took its context tokens.
- `queue.ex#deliver_response` hands that on to `commit/4`.
- `commands/compact.ex#handle_result` tells a committed pass through
  `CompactionTelemetry.forced/2`, after the same replace.

No step, variable or check changed: a snapshot is read, summarized and
replaced, with its version and its checkpoint, as before, and the spec
models no telemetry. The `turn_runner.ex` and `compact.ex` citations moved
with the code.

## Re-read for a test suite that waits longer for the Repo (2026-12-25)

`Timeouts.repo_call/0` answers `@repo_call_here_ms`: the 5 s of
`@repo_call_ms` unless `config/test.exs` says otherwise, which gives the test
suite 30 s, so a runner that stands still fails no test. It is set at compile
time, and `timeouts_test.exs` holds that no shipped configuration sets it.
No step, variable or check changed: what ships waits 5 s, as before.

## Re-read for window control coming out (2026-12-29)

`a52119b29` staled the `turn_runner.ex` pin: a voice call's window task, which
stored its request and its spoken reply with one append each and ran no
compaction, is gone, and with it `run_owner_turn`, `run_window_control`,
`commit_owner_turn` and `commit_window_control` left the pin and the note on
it left *Not modelled*. No step, variable or check changed: every turn left
appends and compacts as before.
