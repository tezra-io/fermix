# conversation_store: history behind the store's cache

Models one conversation's history as `FermixCore.Memory.ConversationStore`
keeps it: the cache the turns read, the version a compaction's replace must
carry, the latest checkpoint the store hands a compaction as its prior, and
the queue of durable writes that follow every change, one writer task at a
time, into the rows `Memory.Repo` commits. Beside them it models compactions,
one after another, each reading a snapshot (the history, its version and the
prior), keeping the newest turns, summarizing the rest and replacing the
history with the version it read, the checkpoint committing in the replace's
own transaction; and two ways the store dies: on its own, or with the Repo,
which `:rest_for_one` takes it down with. Either way its supervisor starts a
new store with nothing in memory, while a writer the dead store started runs
on.

What it is about: the store answers every caller from memory and writes
behind it. The cache is ahead of the database by design while a write is on
its way. The spec checks when the two agree again, what a restart's cold
read then finds, what a compaction keeps and summarizes, and which of the
store's mechanisms each rule rests on: the load before the first write, the
per-conversation order of durable steps, the clear that leaves the
conversation loaded and empty, the version check and the version that names
its store, the checkpoint that commits in its replace, the prior that comes
with the snapshot, the stored checkpoint a load takes for a history its
summary leads or one the read cut at its bound and for no other, the
replace that deletes only chat messages, the compaction that keeps the
newest turns, and the load that puts the summary first.

The scene: turns stored before the store starts (`0..StoredRows-1`), with
the checkpoint an earlier compaction stored beside them, turns the callers
append, a clear, and up to `MaxCompactions` compactions, the i-th writing the
summary `Summary(i)`. A turn's stamp (`created_at`) follows its id; a
summary takes the stamp of the last turn it summarizes; a cold read orders
rows by stamp. What a summary covers is what it summarized and what its
prior covered, so a turn that left the history is in a summary or lost.
With `StoredLeftBehind`, the stored rows are what a compaction made before
STORE-9's fix left: a turn it kept, then its summary, stamped after it.
Without it the stored turns hold no summary, so a load that reads them all
hands the store no prior, whatever checkpoint rows are stored
(`load_checkpoint/4`).
With `StoredCkptOrphaned`, the stored checkpoint is one a compaction before
STORE-7's fix wrote after a clear: what it covers was cleared, and no
stored row is its summary.

The Repo's order: the Repo is one process serving requests in the order they
reach it. A writer sends its request as its task starts, and every store
callback that writes, and every cold load, makes a Repo call of its own
(`configured_repo/1`, or the load). So such a step (and, with
`CheckpointInReplace` or `PriorFromSnapshot` off, the compactor's own Repo
call) comes after every writer request sent before it (`RepoFree`). The one
way round that order is a writer between attempts: its call was refused or
exited, and it sleeps (100 ms, then 200 ms) before its retry while later
requests go ahead of it (`waiting`). A refused attempt (`WritesCanRetry`)
and a Repo that dies under its callers (`RepoCanCrash`) open that window.
One consequence holds throughout: a step waits in the store's queue only
behind a step whose `:DOWN` the store has not yet handled, or behind one
between attempts. The model leaves out the instant between a writer task's
start and its first request, so in the model nothing but a retry can put two
tasks' requests out of order (see "What holds").

The modules it describes:
- `Memory.ConversationStore`: `handle_call` for `add_message`,
  `append_stopped_marker`, `clear`, `replace_history`, `get_history` and
  `get_history_snapshot`; `ensure_loaded/2` and `load_conversation/3`, the
  cold load, which reads the newest 1,000 chat rows (`repo_read_limit/2`),
  puts the summaries first (`summaries_first/1`) and, for a history that
  then begins with a summary or that the read cut at its bound, reads the
  newest checkpoint row (`load_checkpoint/4`,
  `stored_checkpoint_is_latest?/1`, `read_checkpoint/3`); the version,
  which names the start of the store that gave it out (`init/1`'s identity,
  `history_version/2`, `stale_history?/3`, `bump_history_versions/2`); the
  latest checkpoint the store keeps, set to what an accepted replace
  carries, none included
  (`accept_checkpoint/3`); the order of
  durable steps (`enqueue_durable/3`, `start_next_step/3`, `handle_info` for
  the step's `:DOWN`); a step's Repo call and its bounded retry
  (`do_persist_message/2`, `do_persist_history_operation/2`); what a clear
  and a replace delete (`history_selector/4`); and `configured_repo/1`,
  which asks the Repo whether storage is on inside the store's own callback.
- `Memory.Repo`: `enabled?/1` and `enabled_server/1` (a call with the 5 s
  bound that exits its caller), `insert_message/2`, `get_messages/2` (the
  newest `limit` of the selector's kind), `delete_messages/2`
  (every row of the conversation, whatever its kind) and
  `replace_messages/4` (one `BEGIN IMMEDIATE` over the conversation's chat
  rows, with the compaction's checkpoint row and its resource revision).
- `Memory.Compactor`: `split_for_compaction/2`, which keeps the newest turns
  that fit and summarizes everything older; `create_summary/3`, on the prior
  its caller hands it; and `checkpoint_for/6`, which makes the checkpoint as
  data and writes nothing.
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
  `execute_message_insert`, `message_fetch_where_clause`,
  `normalize_message_fetch_selector`, `required_message_selector`,
  `optional_message_fetch_filters`, `replace_message_rows_in_tx`,
  `normalize_message_checkpoint`, `insert_message_checkpoint`,
  `insert_message_rows`, `delete_message_rows_of_kind`,
  `finish_message_replace`, `rollback_message_replace`,
  `commit_resource_revision_in_tx`, `normalize_message_attrs`,
  `timestamp_string`;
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

The gateway, command and queue pins hold the scene STORE-7 ran in, which
the spec still models: `/new` runs at ingress beside the running turn, and
the post-delivery compaction runs inside that turn's commit. A change that
queues `/new` behind the turn marks this spec STALE.

## Switches

| Switch | Kind | `TRUE` means |
|---|---|---|
| `StoreCanDie` | environment | the store dies at any step (a raise in one of its callbacks, a cold load the Repo answers with an error among them; an exit from a Repo call inside one, STORE-4's; or the crash of `Prompt.TemplateReconciler`, the one live child between `Repo` and the store, since `HomeSeeder` answers `:ignore`) and its supervisor starts a new one with no conversation, no version, no checkpoint and no queue; the writers' requests stay in the Repo's queue |
| `RepoCanCrash` | environment | `Repo` dies, or a sibling before it crashes and `:rest_for_one` restarts `Repo` too: the store goes down with it, and every writer's call in the dead Repo exits and is retried after the writer's sleep |
| `WritesCanRetry` | environment | a durable step's Repo call is refused once, and the writer sleeps before its next attempt (with the registered Repo, an exit means the Repo died, which is `RepoCanCrash`) |
| `WritesCanFail` | environment | a durable step's Repo call is refused, or exits, on every one of its attempts |
| `RepoCanStall` | environment | the Repo is busy past the 5 s bound while a caller's `add_message` is in the store's callback |
| `CompactorRuns` | environment | compactions run beside the appends and the clear, up to `MaxCompactions`, one after another |
| `StoredLeftBehind` | environment | the stored rows are what a compaction made before ae40ad04e left: a turn it kept, then its summary, stamped after it, then the turns after |
| `StoredCkptOrphaned` | environment | the stored checkpoint is one a compaction before ae40ad04e wrote after a clear (STORE-7's trace): what it covers was cleared, and no stored row is its summary |
| `OneAtATime` | mechanism | a conversation's durable steps run one at a time, in call order: `enqueue_durable/3` (`conversation_store.ex:816-826`) starts a step only when none is running for the conversation, and `handle_info` for its `:DOWN` (`:374-379`) starts the next; `FALSE` starts each step in a task of its own as the call is taken |
| `LoadFirst` | mechanism | a write to a conversation the store has not loaded loads it first: `ensure_loaded/2` (`:587-594`), called at `:286` and `:294`; `FALSE` writes to an empty entry |
| `ClearLeavesEmpty` | mechanism | a clear leaves the conversation loaded and empty, not absent (`:306-314`); `FALSE` drops the entry, so the next read or write loads the rows |
| `VersionCheck` | mechanism | a replace that carries a version other than the conversation's is refused: `stale_history?/3` (`:687-693`), at `:321`; `FALSE` accepts every replace |
| `ReplaceKeepsCheckpoint` | mechanism | a replace deletes the conversation's chat messages only: `history_selector(:replace, ...)` (`:1040-1041`) puts `kind: "chat_message"` in the selector `Repo.replace_messages/4` deletes by; `FALSE` deletes every row of the conversation, as the replace did before c75ee1097 |
| `VersionNamesStore` | mechanism | a version names the start of the store that gave it out: `init/1` draws an identity no earlier start had (`:263`), a version is that identity with the conversation's count and an absent entry reads as this start's zero (`history_version/2`, `:696`), and `stale_history?/3` compares the whole value (`:691-693`); `FALSE` compares the count alone, the code before ae40ad04e |
| `CheckpointInReplace` | mechanism | a compaction's checkpoint commits in the replace's one transaction: `Compactor.checkpoint_for/6` (`compactor.ex:343-355`) makes it as data, the replace carries it (`history_operation_context/6`, `conversation_store.ex:787-797`), and `Repo.replace_messages/4` writes it after the rows (`insert_message_checkpoint/2`); `FALSE` has the compactor insert it into the Repo before the replace, the code before ae40ad04e |
| `PriorFromSnapshot` | mechanism | a compaction's prior is the latest checkpoint the store keeps: set to what an accepted replace carries, none included (`accept_checkpoint/3`, `:673-676`), dropped by a clear (`:313`), read by the cold load for a history that begins with a summary or that the read cut at its bound (`load_checkpoint/4`, `:635-655`), and handed out in the snapshot (`:353-364`); the compactor takes it as `prior:` (`prior_for_route/2`, `compactor.ex:307-336`); `FALSE` has the compactor read the newest checkpoint row from the Repo itself, as the code before ae40ad04e did |
| `KeepsSuffix` | mechanism | a compaction keeps the newest turns that fit and summarizes the first that does not with everything older (`split_for_compaction/2`, `compactor.ex:226-244`); `FALSE` keeps an older turn that fits after one that did not, the code before ae40ad04e |
| `LoadOrdersSummaries` | mechanism | a cold load puts the summaries ahead of the turns, everything else in its order (`summaries_first/1`, `conversation_store.ex:1103-1113`); `FALSE` returns the rows in stamp order, the code before ae40ad04e |
| `CheckpointNeedsSummary` | mechanism | a cold load that read every row takes the newest checkpoint row as the conversation's only for a history that begins with a summary (`stored_checkpoint_is_latest?/1`, `:643-644`, from `load_checkpoint/4`, `:635-641`): one that holds none is not a compacted history, and no row is read for it; `FALSE` takes the newest row whatever the history holds, as the compactor's own read did before ae40ad04e |
| `ShortLoadTakesCheckpoint` | mechanism | a cold load cut at its bound, the Repo having returned as many rows as the read asked for (`load_messages_from_repo/4`, `:1099`, counted before a content-less row is dropped), takes the newest checkpoint row though the rows it read hold no summary, which may be among the older rows it left (`:643-644`); `FALSE` takes it only for a history that begins with a summary |

The constants that shape the scene: `StoredRows`, the turns stored before
the store starts; `MaxAppends`, `MaxClears`, `MaxRestarts` and
`MaxCompactions`; and `LoadLimit`, how many of the newest rows a cold load
reads (`0` reads them all). Every check but STORE-8's three (27, 27b and
27c) reads them all: the code does wherever a conversation holds no more
than 1,000 chat rows.

A store's death and its restart are one step: between them no caller's call
reaches a store (it exits `:noproc`), and a writer that lands in that gap
lands as it would just after the restart, before any call.

## What holds

Seven `holds` checks. `01_history_follows_calls` is the conversation with
appends, a clear and two compactions in any order, writes retried after a
refused attempt, nothing failing for good and the store never dying.
`08_checkpoint_survives_faults` turns every fault on, a load after a replace
among them, and keeps one rule. `25_version_names_its_store` and
`25b_version_zero_names_its_store` let the store die beside a compaction,
with no write ever retried, so every step keeps the Repo's order (one stored
turn, and two: the version-0 form). `26c_orphaned_checkpoint_stays_out`
starts from a checkpoint a compaction before STORE-7's fix wrote after a
clear, with a store that dies and loads again beside two compactions and no
clear of its own. `27b_prior_survives_short_load` starts from a stored
history whose summary a load does not reach (it reads the newest two of
four rows), with a store that dies and loads again beside an append, a
clear and two compactions. `28b_summary_leads_reload` starts from the rows
a compaction before STORE-9's fix left.

| Rule | Claim it checks | Needs |
|---|---|---|
| `DrainedReloadIsCache` | with every write drained, a reload gives what the cache held: the rows a cold read loads are the store's cache | `LoadFirst` (02, 3 states: an append to a conversation nobody read since the store started caches that message alone) |
| `DatabaseEndsAsCallsDescribe` | "the database ends as the calls describe" (`enqueue_durable/3`'s comment): once every write has drained, the rows are the history the acknowledged calls describe | `OneAtATime` (03, 6 states: a clear's delete lands while the insert of the turn added ahead of it waits to retry, and the insert lands after it) |
| `ClearedStaysCleared` | a cleared conversation stays cleared, across a restart too: no store holds, as itself or in a summary, a turn from before the clear, and once the writes drain no row holds one. In 01, and in 26c for a clear from before the scene whose checkpoint row an earlier build left | `OneAtATime` (04, the same 6 states), `VersionCheck` (06, 7 states: a compaction that read before the clear writes that history back), `ClearLeavesEmpty` (06b, 4 states: with the entry dropped, the next write loads the rows while the delete waits to retry), `CheckpointNeedsSummary` (26d, 4 states: the first load takes the orphaned row, and the next compaction's summary is made on it) |
| `ReplaceErasesNoLaterAppend` | a replace that carries an old version erases no later append: no compaction drops, from the cache or the rows, a turn appended after it read. In 01, and in 25b across a restart | `VersionCheck` (05, 7 states), `VersionNamesStore` (25d, 8 states: STORE-6's version-0 form) |
| `ReplaceDeletesOnlyWhatItRead` | "a compaction replaces exactly the history it read" (`commit_compacted_history/5`'s comment): its write deletes no row older than its snapshot that the snapshot did not hold. In 01, where a cold load reads every row; with a load of the newest rows alone it is STORE-8's (27) | `LoadFirst` (02b, 11 states: the compaction reads the appended turns alone and its replace deletes the stored history) |
| `ReplaceAcceptedByItsStore` | "no other start of the store accepts it" (the version's type): a replace is accepted only by the store whose version it read. In 25 | `VersionNamesStore` (25c, 9 states: STORE-6's coincidence of numbers) |
| `CheckpointsSurviveReplace` | "an earlier compaction's checkpoint survives it beside the one the replace commits" (`history_selector/4`'s comment): no replace deletes a checkpoint row. In 01 and, with every fault on, in 08 | `ReplaceKeepsCheckpoint` (07 and 09, 8 states: the replace takes the earlier compaction's checkpoint with the chat rows, the code before c75ee1097) |
| `ClearLeavesNoCheckpoint` | "a cleared conversation keeps no checkpoint for the next one to inherit" (`Repo.delete_messages/2`'s doc): once the writes have drained, no checkpoint row covers what was made before the clear. In 01 | `CheckpointInReplace` (26, 8 states: STORE-7's trace) |
| `HistoryCovered` | "Its reads all come from one snapshot" (the compactor's moduledoc): every turn made since the last clear is in the store's history, as itself or in its summary. In 01 | `PriorFromSnapshot` (26b, 10 states: the second compaction reads its prior from the Repo before the first's replace has landed) |
| `PriorSurvivesLoad` | "One that holds no summary and was cut at the read's bound may have its summary among the older rows the read left, so the row is its prior" (`load_checkpoint/4`'s comment): until a clear, what the conversation's stored checkpoint covers stays in the history's summary or in the checkpoint the store hands the next compaction. In 27b, where the stored checkpoint is the stored history's own | `ShortLoadTakesCheckpoint` (27c, 2 states: the first load reads two turns and no summary, and hands the store no checkpoint) |
| `SummaryLeadsRows` | "the kept turns are a suffix of the history, each newer than every turn the summary covers" (`split_for_compaction/2`'s comment): once the writes have drained, the rows in `created_at` order begin with the summary. In 01 | `KeepsSuffix` (28, 11 states: STORE-9's trace) |
| `SummaryLeadsReload` | "the load puts them back as the cache had them: the summaries first" (`summaries_first/1`'s comment): the history a cold load gives the store leads with its summary. In 28b | `LoadOrdersSummaries` (28c, 2 states: the first load of those rows) |

`DrainedReloadIsCache` and `DatabaseEndsAsCallsDescribe` say different
things. The first is about the cache: it breaks when the cache misses a row
or holds one the rows lack. The second is about the rows: it breaks when an
acknowledged write never lands, even where the cache that held it is gone
too.

Where the fixes left a rule on two mechanisms at once, so no single switch
breaks it there, the rule is checked where one of them is the only one:
`SummaryLeadsReload` rests, in 01, on `KeepsSuffix` (the rows a compaction
writes load in order) and on `LoadOrdersSummaries` (a load puts the summary
first) together. It is checked in 28b, on the rows a compaction before the
latch left, where the load's ordering is the one repair; the latch's own
rule is `SummaryLeadsRows`, the rows' order.

The store's checkpoint follows two rules. The first is the load's
(`LoadedCkpt`, `load_checkpoint/4`), in three cases. A history that begins
with a summary takes the newest checkpoint row. A history that holds no
summary and is every row stored takes none: `ClearedStaysCleared` rests on
that in 26c, where the stored row is one an earlier build left behind a
clear. A history that holds no summary and was cut at the read's bound
takes the row: `PriorSurvivesLoad` rests on that in 27b, where the summary
is among the rows the load left. Each switch is felt in its own pair alone:
with either off, each of the other 35 checks gives the verdict it gives
now, over the same number of states. In those checks the stored row is an
earlier compaction's, which a load takes where the stored rows hold its
summary (28b) or the read is cut short (27) and leaves where they do not,
and no rule there turns on which. The second rule: an accepted replace sets
the store's checkpoint to the one it carries, none included
(`accept_checkpoint/3`). The "none" has no check, since every replace here
carries its compaction's checkpoint (see "Not modelled").

`SummaryLeadsRows` is not one of 08's: with the Repo crashing under its
writers, STORE-2's late insert of a turn from before the restart can land
after the new store's compaction, a row stamped before its summary (14
states, at one more of each than 08's bounds). That is STORE-2's, not the
latch's, and a cold load still puts the summary first.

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
- The version that names its store (25c, 25d) needs a store that dies
  between the snapshot and the replace, and no retried write.
- The prior from the snapshot (26b) needs two compactions and the first's
  replace not yet landed when the second reads: queued behind an insert
  between attempts in the shipped trace; queued behind a step whose `:DOWN`
  the store has not handled does it too. A first replace that fails for good
  is a longer trace of the same rule.
- The stored checkpoint a whole load takes only with its summary (26d)
  needs the orphaned row in the scene, and 26c has no clear of its own:
  with a store that dies, a clear whose delete is queued is STORE-1's (5
  states).
- The stored checkpoint a load cut at its bound takes (27c) needs the
  stored summary out of the load's reach: `StoredLeftBehind`'s rows, a
  turn, the summary and two turns after, of which the load reads the
  newest two. A clear ends the claim for what it cleared.

Witnesses, each reachable in 01's world with one compaction:
`Witness_ColdWrite` (10, an append reaches a conversation the store has not
loaded while its rows are stored), `Witness_ClearBehindWrite` (11, a clear's
delete waits behind the insert of a turn from before the clear, which waits
to retry), `Witness_StaleReplaceRefused` (12, a compaction's replace is
refused because the conversation changed after its snapshot),
`Witness_AppendBehindReplace` (13, a turn appended after an accepted
replace waits behind the replace's write) and
`Witness_CheckpointBesideReplace` (14, the replace commits with the
checkpoint its transaction wrote).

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
- the prior from the snapshot: `compactor_test.exs`, "a compaction after a
  replace that never landed summarizes on the first summary", "a clear
  between two compactions leaves the second without a prior", "after a
  restart, the next compaction's prior is the stored checkpoint" and "with
  several checkpoints stored, a snapshot's prior is the newest one";
  `compactor_history_taint_test.exs`, a tainted prior read back from its row;
  `conversation_store_test.exs`, "a replace that carries no checkpoint
  leaves the conversation none"; and through the callers,
  `agents/turn_runner_stale_compaction_test.exs`, "a second post-delivery
  compaction summarizes on the first one's summary", and
  `commands_test.exs`, "a second /compact summarizes on the first one's
  summary";
- the stored checkpoint a load takes, in its three cases:
  `conversation_store_load_test.exs`, "what a cold load reads": "a history
  with no summary: its rows, and no checkpoint row" (a checkpoint row
  stored beside turns alone, as an orphaned one is), "a history that
  begins with a summary: its rows, then its checkpoint row", "a history cut
  at the read's bound, with no summary: its rows, then the checkpoint row"
  and "a read is cut at its bound though one of its rows is dropped";
  `compactor_test.exs`, "a conversation grown past the load's bound since
  its compaction keeps its prior", "a whole history with no summary has no
  prior, whatever checkpoint row is stored" and "a checkpoint row with no
  chat rows beside it is no prior, in a store or the next";
- the replace that keeps the checkpoint:
  `conversation_store_durable_order_test.exs`, "a compaction's checkpoint
  row outlives the replace, and a clear removes it" (an earlier compaction's
  row);
- the compaction that keeps the newest turns: `compactor_test.exs`, "the
  turns a compaction keeps are the newest, after every turn it summarizes"
  and "after a compaction and a restart, the summary leads the history the
  store reloads";
- the load that puts the summary first: `conversation_store_load_test.exs`,
  "rows a compaction left with a kept turn older than its summary": "load
  with the summary first and the turns in their order after it" and "reload
  into a transcript the Anthropic adapter takes".

## Findings

Every finding below was walked through the code at 2a8525917. STORE-1 to
STORE-5 and STORE-8 are open, and none of them has been reproduced on a
running daemon. STORE-6, STORE-7 and STORE-9 are fixed: each was reproduced
as a failing ExUnit test before its fix, and each one's walk below is the
record of the code before it, with that commit's line numbers. To see a
counterexample, run `make -C tla check SPECS=conversation_store` and open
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
- **Counterexample:** a turn is added and its insert commits; a second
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
- **Counterexample:** a turn is added and its insert commits; a clear is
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
- **Test:** in `conversation_store_test.exs`: a Repo stand-in registered under
  a name (a pid skips the question, `configured_repo/1`'s pid clause) that
  never answers `:enabled?`; `add_message` from a caller the test does not
  link; assert the store's `:DOWN` with a `{:timeout, {GenServer, :call, [_,
  :enabled?, 5000]}}` reason within a named bound of 10 s.

### STORE-5: a write that fails after its retries leaves the cache ahead of the database
- **Severity:** low to medium, depending on the write: a lost insert is a
  turn gone at the next restart.
- **Status:** open; this is the open question itself.
- **Check:** `24_failed_write_cache_ahead` (3 states).
- **Counterexample:** a turn is added and its insert fails on every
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
- **Test:** `conversation_store_test.exs`, "keeps in-memory history and
  returns when durable write fails", pins today's behaviour; whichever
  reading is chosen, the same test with a read from a new store afterwards
  pins it.

### STORE-6: versions restart at 0 with the store, so a compaction from before the restart passes the version check (fixed)
- **Severity:** medium. An acknowledged message is erased from the cache and
  the database.
- **Status:** fixed (ae40ad04e).
- **Checks:** both run with a store that dies on its own and no write ever
  retried, so every step keeps the Repo's order and neither trace needs a
  retry window.
  - `25_version_names_its_store` holds `ReplaceAcceptedByItsStore` with one
    stored turn; without `VersionNamesStore`, `25c_needs_version_names_store`
    is the coincidence of numbers below, the old check's 9 states, with the
    summary and the reply's insert landing in the other order (the two steps
    commute: the summary no longer waits on the Repo).
  - `25b_version_zero_names_its_store` holds `ReplaceErasesNoLaterAppend`
    with two stored turns; without `VersionNamesStore`,
    `25d_needs_version_names_store_at_zero` is the version-0 form below, the
    old check's 8 states, with the same two steps commuted.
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
  conversation's context tokens from an earlier turn (`last_context_tokens`,
  `main_agent.ex:400`), which it keeps in memory and loses with every
  restart of the store, a later child. That earlier turn then ran under the
  same store and changed the conversation.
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
  `26_needs_checkpoint_in_replace` is the old counterexample, step for step,
  in the same 8 states. Without `PriorFromSnapshot`,
  `26b_needs_prior_from_snapshot` (10 states) is the second part's: the
  second compaction reads its prior from the Repo while the first's replace
  is still queued, behind an insert waiting to retry, so its prior is the
  earlier checkpoint and its summary drops the turns the first covered. A
  first replace that fails for good is a longer trace of the same rule.
  `26c_orphaned_checkpoint_stays_out` holds `ClearedStaysCleared` for a
  checkpoint row the code before the fix left behind a clear; without
  `CheckpointNeedsSummary`, `26d_needs_checkpoint_needs_summary` (4 states)
  is the first load taking that row and the next compaction's summary made
  on it. A load cut at its bound still takes the stored row
  (`27b_prior_survives_short_load`, with STORE-8's checks).
- **Counterexample (before the fix):** a reply is added and its insert
  commits; the post-delivery compaction reads the history; the owner sends
  `/new`; the clear's delete commits; then the compaction's checkpoint
  insert commits. Its replace is refused as stale, and the checkpoint stays.
- **Code (before the fix, lines as at 2a8525917):**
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
  `turn_runner.ex:1983-2008`; `Commands.Compact.handle_result/2`,
  `compact.ex:98-129`). A replace refused as stale writes nothing at all. An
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
  (27b, 27c). For a history it read whole that holds no summary it takes
  none: that keeps out a row the code before the fix left behind a clear,
  as in the counterexample above, since the cleared conversation's rows are
  gone and no history holds that row's summary (26c, 26d). What stays
  unprotected is under "Not modelled". The compactor takes its prior from
  `prior:`, the snapshot its caller read, and makes no Repo call of its
  own; the route's rule on a tainted prior stays in it
  (`prior_for_route/2`, `compactor.ex:307-336`), on the taint the store
  reads from the row's metadata (`tainted_metadata?/1`,
  `conversation_store.ex:683-685`).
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
  cut at its bound, the snapshot's checkpoint was `nil`), "a whole history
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

### STORE-8: a compaction after a cold load deletes the older rows the load never read
- **Severity:** medium. Durable history that no summary covers is deleted,
  silently.
- **Status:** open; a plain defect. The direct fix, reading the whole
  conversation, was built and withdrawn, because a backlog larger than the
  summarizing model's context window cannot be compacted in one call; the
  fix waits on that decision.
- **Check:** `27_cold_read_window_erases_rows` (8 states), with two stored
  messages and a cold load that reads the newest one (`StoredRows = 2`,
  `LoadLimit = 1`), and nothing failing. What such a load does keep is the
  conversation's prior: `27b_prior_survives_short_load` holds
  `PriorSurvivesLoad` where the load reads the newest two of four stored
  rows and the summary is not one of them, and without
  `ShortLoadTakesCheckpoint`, `27c_needs_short_load_takes_checkpoint` (2
  states) is that load handing the store no checkpoint.
- **Counterexample:** the first `add_message` after the store starts loads
  only the newest stored row and appends; a compaction reads the cache and
  makes its summary; the insert commits; the compaction replaces. The
  replace's write deletes the older stored row, which the snapshot never
  held and the summary does not cover.
- **Code:**
  1. `ensure_loaded/2` (`:587-594`) → `load_conversation/3` (`:601-624`)
     with `state.max_messages`, `:infinity` by default
     (`configured_max_messages/0`). `repo_read_limit/2` (`:1074-1077`) turns
     that into the backfill bound, 1,000 (`@repo_backfill_limit`), and
     `Repo.get_messages/2` (`fetch_messages/3`: `ORDER BY created_at DESC,
     id DESC LIMIT ?`) returns the newest 1,000 chat rows. They are cached as
     the conversation's whole history (`cache_window/2`). A cold read by
     `get_history/2` or `get_history_snapshot/2` with no limit takes the
     same path (`:339-364`).
  2. The compaction's snapshot is that cache. `Compactor.compact/2`
     summarizes the older part of the snapshot, with the newest prior
     checkpoint as its prior: a load cut at its bound takes the stored row
     whether or not the rows it read hold its summary (`load_checkpoint/4`,
     `:635-655`; 27b).
  3. `replace_history/3` is accepted, and its write is
     `Repo.replace_messages/4` with `kind: "chat_message"`
     (`history_selector/4`, `:1040-1041`). `delete_message_rows_of_kind/2`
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
  (`append_message/3` trims it, `:561-566`), and every compaction of a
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

### STORE-9: a compaction can keep a turn older than one it summarized, and the summary then reloads behind it (fixed)
- **Severity:** high for the conversation it reaches: every later turn fails
  on the Anthropic adapter until `/new` or another compaction.
- **Status:** fixed (ae40ad04e).
- **Checks:** `01_history_follows_calls` holds `SummaryLeadsRows`; without
  `KeepsSuffix`, `28_needs_keeps_suffix` (11 states) is the counterexample
  below. `28b_summary_leads_reload` holds `SummaryLeadsReload` on the rows
  such a compaction left; without `LoadOrdersSummaries`,
  `28c_needs_load_orders_summaries` (2 states) is their first load.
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
compaction has ended, and no durable step is running or queued, with no
`:DOWN` waiting.

## Bounds

One stored turn, two appended, one clear, two compactions, one store death,
and a cold load that reads every row; 08, 25 and the witnesses run one
compaction, 25b and 27 two stored turns, 26c two stored turns, one append
and no clear, 27b three stored turns with the summary a compaction before
STORE-9's fix left among them, one append and a load of the newest two
rows, 28b two stored turns as that compaction left them and one append.
`01_history_follows_calls` holds over 2,084 distinct states,
`08_checkpoint_survives_faults` over 18,370, `25_version_names_its_store`
over 2,756, `25b_version_zero_names_its_store` over 4,689,
`26c_orphaned_checkpoint_stays_out` over 646,
`27b_prior_survives_short_load` over 2,576 and
`28b_summary_leads_reload` over 921. With one more of each
(stored turns, appends, clears, store deaths and compactions; 26c still
with no clear, 27b still loading two rows), 01 holds over 134,322 distinct
states, 08 over 35,153,432 (seven to eleven minutes on four workers), 25
over 892,578, 25b over 1,587,839, 26c over 104,490, 27b over 410,719 and 28b
over 322,926. At that bound 08 is also where `SummaryLeadsRows` first
breaks, through STORE-2 (see "What holds").

## Entry points

Every writer of the state the spec models, and where it is:

- The store's cache, versions, checkpoint and queue, all in its own
  process: `handle_call` for `add_message` (`AddMessage`),
  `append_stopped_marker` when it marks (`AddMessage`), `clear` (`Clear`),
  `replace_history` (`Replace`), `get_history` and `get_history_snapshot`
  on a miss (`Read`, `Snapshot`), `handle_info` for a step's `:DOWN`
  (`HandleDown`), `init/1`, which also draws the store's identity
  (`StoreDies`, `RepoDies`, `StallExit`).
- Their callers: `TurnRunner.persist_user_message/4` and `commit_turn/4`'s
  reply, an open loop's check-in (`OpenLoops.CheckIn`), a heal run's notice
  (`Jobs.HealRun`) and the Queue's stopped marker (`Gateway.Queue`) append;
  `Commands.New` clears; `TurnRunner.commit_compacted_history/5` and
  `Commands.Compact.handle_result/2` replace, with the compaction's
  checkpoint; every reader that misses loads (`TurnRunner`,
  `Delivery.FrozenOrigin`, `Voice.Bridge`). The benchmark runners
  (`Bench.Runner`, `Memory.ConversationWriteBenchmark`) write to stores of
  their own; `Voice.Bridge`'s private store has no Repo.
- The compactions: `Compactor.compact/2` keeps the newest turns, makes the
  summary and the checkpoint on the snapshot's prior, and writes nothing
  (`Summarize`; with `CheckpointInReplace` or `PriorFromSnapshot` off, the
  compactor's own Repo call).
- The conversation's rows in `messages`: `Repo.insert_message/2` (a writer
  task's insert, `Land`), `Repo.delete_messages/2` (a writer task's delete,
  `Land`), `Repo.replace_messages/4` (a writer task's replace, with the
  compaction's checkpoint row and revision, `Land`). The one other
  statement that writes `messages` is a migration that renames a channel at
  boot, before any store runs.

## Not modelled

- Other conversations: the store keys the cache, the version, the checkpoint
  and the queue by conversation, and a store's death drops every
  conversation's alike.
- How long a writer sleeps between attempts (100 ms, then 200 ms): a waiting
  writer may wait here across any number of steps, where the code bounds it
  to about 300 ms. Every pinned counterexample that needs a writer between
  attempts needs it only across steps that fit that window (a restart and a
  caller's call); checks 25 to 25d run with none. Also the instant between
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
- An integer `max_messages` window: its cache is the newest `max_messages`
  messages, and its replace still deletes the rows outside it.
- A caller's own call into the store: `add_message/4` and its twins call with
  the 5 s default, so a store that is slow to answer (its callback waiting
  on the Repo, or a long mailbox) exits the caller, while the store still
  takes the call when it reaches it. The write is then applied and never
  acknowledged.
- A Repo killed between committing a row and answering: the writer's call
  exits and its retry writes the row a second time. Rows here are a set, so
  a duplicate does not show.
- The content of a summary and the provider call that makes it; a summary
  the provider refuses, which ends the compaction before it makes anything;
  token sizes, so which turns fit is chosen freely (a suffix with
  `KeepsSuffix`, any set that holds the newest turn without it). A
  checkpoint the database refuses fails the replace's transaction, which is
  `Fail`.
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
- A checkpoint row the code before ae40ad04e orphaned, in a
  conversation that has since grown to the read's bound: a load cut at its
  bound cannot tell that row from a real prior whose summary is among the
  rows it left, and still reads it as the conversation's prior. No check
  runs 26c's scene with such a load (`LoadLimit` above 0 and as many rows
  stored), where `ClearedStaysCleared` would break. A conversation that
  holds fewer rows than the read asks for, 1,000 by default, is protected.
- Two rows with one `created_at`: a summary's stamp is that of a turn it
  summarized, whose row its replace deletes.
- A checkpoint row's own stamp, the time its replace lands: the newest row
  is taken to be the latest compaction's, which holds while replaces land
  in the order the store accepted them, as one store's do. An earlier
  store's replace that lands late (STORE-2) is checked with one compaction.
- The markers a message carries (taint, guest, spoken and the rest): a
  replace and a reload carry them alike, a prior's taint included.
- Clock steps: `created_at` is taken to grow in the order the store takes
  its calls.
- The root supervisor's restart intensity (three restarts in five seconds by
  default): a child that dies faster than that ends the core application. A
  stalling Repo cannot drive the store there, since each exit first waits
  out its 5 s bound.
- History search, and the checkpoint's resource revision, which commits in
  the replace's transaction (`commit_resource_revision_in_tx/2`): they read
  or record and write no conversation row.
