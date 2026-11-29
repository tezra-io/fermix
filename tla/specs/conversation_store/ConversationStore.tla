------------------------ MODULE ConversationStore ------------------------
(***************************************************************************)
(* One conversation's history: the cache in FermixCore.Memory.             *)
(* ConversationStore, the per-conversation version and queue of durable    *)
(* writes it keeps, the writer task that runs one write, the rows the Repo *)
(* has committed, and a compaction that reads a snapshot, writes its       *)
(* checkpoint straight to the Repo and then replaces the history with the  *)
(* version it read. The store can die and its supervisor starts a new one *)
(* with nothing in memory, while a writer the dead store started keeps     *)
(* running: writer tasks live under FermixCore.TaskSupervisor, the second  *)
(* child of the root `:rest_for_one` supervisor, which a store restart     *)
(* does not touch.                                                         *)
(*                                                                         *)
(* The scene: messages stored before the store starts (0..StoredRows-1),   *)
(* messages the callers append, a clear (`/new`), and one compaction whose *)
(* summary is the message Summary. A message's identity stands for its     *)
(* created_at: the store stamps each one as it takes it, a replace keeps   *)
(* the stamps of what it keeps, and a reload orders rows by created_at, so *)
(* a set of messages is what a reload reads, in order.                     *)
(*                                                                         *)
(* The Repo is one process serving requests in the order they reach it.    *)
(* A writer sends its request as its task starts, and every store callback *)
(* that writes, and every cold load, makes a Repo call of its own; so such *)
(* a step, and the compactor's checkpoint insert, comes after every writer *)
(* request sent before it (RepoFree). The exception is a writer between    *)
(* attempts: its call failed or exited (a refused attempt, or the Repo     *)
(* dying under it) and it sleeps before its retry, while later requests go *)
(* ahead of it (`waiting`).                                                *)
(*                                                                         *)
(* What it describes:                                                      *)
(*  - ConversationStore (conversation_store.ex): handle_call for           *)
(*    add_message, append_stopped_marker, clear, replace_history,          *)
(*    get_history and get_history_snapshot; ensure_loaded/2 and            *)
(*    load_conversation/3 (the cold load, the newest 1,000 rows when       *)
(*    max_messages is :infinity); the version (stale_history?/3,           *)
(*    bump_history_versions/2); the per-conversation order of durable      *)
(*    steps (enqueue_durable/3, start_next_step/3, handle_info :DOWN); a   *)
(*    step's Repo call and its bounded retry (do_persist_message/2,        *)
(*    do_persist_history_operation/2); what a clear and a replace delete   *)
(*    (history_selector/4); configured_repo/1, which asks the Repo whether *)
(*    storage is on inside the store's own callback.                       *)
(*  - Memory.Repo (repo.ex): enabled?/1 and enabled_server/1 (a call with  *)
(*    the 5 s bound that exits its caller), insert_message/2,              *)
(*    get_messages/2, delete_messages/2 (every row of the conversation),   *)
(*    replace_messages/3 (one BEGIN IMMEDIATE over the rows of one kind).  *)
(*  - Memory.Compactor (compactor.ex): create_summary/3 and                *)
(*    persist_checkpoint/5, which inserts the checkpoint row itself.       *)
(*  - The callers: TurnRunner (persist_user_message/4, commit/4 and        *)
(*    commit_turn/4, which the Queue's deliver_response calls after the    *)
(*    reply is delivered; the auto-compactions and                         *)
(*    commit_compacted_history/5), the `/compact` and `/new` commands,     *)
(*    which the gateway dispatches at ingress, beside the conversation's   *)
(*    running turn.                                                        *)
(*  - FermixCore.Application: start_tree/0 (`:rest_for_one`) and           *)
(*    every_boot_children/2, where FermixCore.TaskSupervisor comes before  *)
(*    Repo, and Repo before ConversationStore.                             *)
(*                                                                         *)
(* Not modelled:                                                           *)
(*  - other conversations: the store keys the cache, the version and the   *)
(*    queue by conversation, and a store death drops every conversation's  *)
(*    alike;                                                               *)
(*  - a durable step whose task cannot be started (start_step/2 logs and   *)
(*    drops it): only while FermixCore.TaskSupervisor is down, which under *)
(*    `:rest_for_one` takes the store down with it;                        *)
(*  - a store with no Repo (`repo: nil`, Voice.Bridge's private store), or *)
(*    a Repo that is disabled or not registered: nothing durable;          *)
(*  - the content of a summary, the provider call that makes it, a summary *)
(*    the provider refuses, a checkpoint insert the Repo refuses, and a    *)
(*    compaction that ends between its checkpoint and its replace (see the *)
(*    README);                                                             *)
(*  - more than one compaction, and what the next one reads as its prior;  *)
(*  - the markers a message carries (taint, guest, spoken, ...): a replace *)
(*    and a reload carry them alike;                                       *)
(*  - clock steps: created_at is taken to grow with the order the store    *)
(*    takes its calls;                                                     *)
(*  - how long a writer sleeps between attempts (100 ms, then 200 ms): a   *)
(*    waiting writer may wait here across any number of steps; and the     *)
(*    instant between a writer task's start and its first request, a race  *)
(*    between two tasks' first sends that the per-conversation order also  *)
(*    closes.                                                              *)
(*                                                                         *)
(* One step = one store callback (which includes the Repo calls it makes   *)
(* synchronously), one writer's failed attempt, its last attempt (it       *)
(* commits, or fails for good), the compactor's checkpoint insert, or the  *)
(* store's death and restart.                                              *)
(***************************************************************************)

\* SOURCE: apps/fermix_core/lib/fermix_core/memory/conversation_store.ex @ f79d64a2dd23
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/compactor.ex @ 3ded859fffef
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/repo.ex#enabled?,enabled_server,safely_enabled?,insert_message,get_messages,delete_messages,replace_messages,call,with_connection,insert_message_row,fetch_messages,delete_message_rows,replace_message_rows_tx,replace_message_rows_in_tx,insert_message_rows,delete_message_rows_of_kind,finish_message_replace,rollback_message_replace,normalize_message_attrs @ 535fe316af27
\* SOURCE: apps/fermix_core/lib/fermix_core/timeouts.ex#@repo_call_ms,repo_call @ 2fde1890b5d9
\* SOURCE: apps/fermix_core/lib/fermix_core/providers/failover.ex#run_chain @ affc47d871d6
\* SOURCE: apps/fermix_core/lib/fermix_core/agents/turn_runner.ex#commit,commit_turn,run_message_loop,persist_user_message,maybe_preflight_auto_compact,preflight_auto_compact_now,preflight_compact_if_over_threshold,compact_preflight_history,maybe_auto_compact,maybe_auto_compact_now,compact_when_over_threshold,conversation_history,run_auto_compaction,compaction_attempt,compaction_context,commit_compacted_history @ 9ae8322a75ff
\* SOURCE: apps/fermix_core/lib/fermix_core/application.ex#start_tree,every_boot_children @ 5214873792c5
\* SOURCE: apps/fermix_channels/lib/fermix_channels/gateway.ex#run_commands_or_deliver,run_commands @ f1c1639cf348
\* SOURCE: apps/fermix_channels/lib/fermix_channels/gateway/commands.ex#dispatch,do_dispatch,run_command @ c645009dca95
\* SOURCE: apps/fermix_channels/lib/fermix_channels/gateway/queue.ex#deliver_response @ cc24f971f854
\* SOURCE: apps/fermix_channels/lib/fermix_channels/gateway/commands/compact.ex#execute,run_compaction,handle_result,compaction_context @ 418cd8a14d20
\* SOURCE: apps/fermix_channels/lib/fermix_channels/gateway/commands/new.ex @ 5c024380ad69

EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    StoredRows,       \* messages stored before the store starts (a bound)
    MaxAppends,       \* messages the callers append (a bound)
    MaxClears,        \* clears (`/new`) in all (a bound)
    MaxRestarts,      \* store deaths in all (a bound)
    LoadLimit,        \* how many of the newest rows a cold load reads: the
                      \* 1,000 of repo_read_limit/2
                      \* (conversation_store.ex:874-877) when max_messages is
                      \* :infinity; 0 reads them
                      \* all, which is the code wherever the conversation has
                      \* no more rows than that
    \* Environment switches: what may happen.
    StoreCanDie,      \* the store dies at any step (a raise in one of its
                      \* callbacks, an exit from a Repo call inside one, or
                      \* the crash of Prompt.TemplateReconciler, the one
                      \* live child between Repo and the store) and its
                      \* supervisor starts a new one
    RepoCanCrash,     \* Repo dies, or a sibling before it crashes and
                      \* `:rest_for_one` restarts Repo too: the store goes
                      \* down with it, and every writer's call in the Repo
                      \* exits and retries
    WritesCanRetry,   \* a durable step's Repo call is refused once, and the
                      \* writer sleeps before its next attempt
    WritesCanFail,    \* a durable step's Repo call is refused, or exits, on
                      \* every one of its attempts
    RepoCanStall,     \* the Repo is busy past the 5 s bound while a caller's
                      \* add_message is in the store's callback
    CompactorRuns,    \* one compaction runs beside the appends and the clear
    \* Mechanism switches: TRUE is the code.
    OneAtATime,       \* a conversation's durable steps run one at a time, in
                      \* call order (enqueue_durable/3,
                      \* conversation_store.ex:617-627; handle_info :DOWN,
                      \* :250-254); FALSE starts each step in a task of its
                      \* own as the call is taken
    LoadFirst,        \* a write to a conversation the store has not loaded
                      \* loads it first (ensure_loaded/2, :463-470, from
                      \* :169 and :177); FALSE appends to an empty entry
    ClearLeavesEmpty, \* a clear leaves the conversation loaded and empty, not
                      \* absent (conversation_store.ex:189-196); FALSE drops
                      \* the entry, so the next read or write loads the rows
    VersionCheck,     \* a replace carrying a version other than the
                      \* conversation's is refused (stale_history?/3,
                      \* :494-498, at :203); FALSE accepts every replace
    ReplaceKeepsCheckpoint
                      \* a replace deletes only the conversation's chat
                      \* messages (history_selector(:replace, ...), :840-841,
                      \* into Repo.replace_messages/3); FALSE deletes every
                      \* row of the conversation, the code before c75ee1097

ASSUME StoredRows \in Nat \ {0} /\ MaxAppends \in Nat /\ MaxClears \in Nat
ASSUME MaxRestarts \in Nat /\ LoadLimit \in Nat

Stored == 0..(StoredRows - 1)
Msg(k) == StoredRows + k - 1               \* the k-th message appended
Summary == StoredRows + MaxAppends
Tokens == 0..Summary
MaxOps == MaxAppends + MaxClears + 1
Gens == 1..(MaxRestarts + 1)
MaxVersion == MaxAppends + MaxClears + 1
Kinds == {"insert", "delete", "replace"}
Ops == [id : 1..MaxOps, kind : Kinds, toks : SUBSET Tokens, gen : Gens]
Phases == {"idle", "snapped", "written", "done"}

Max(s) == CHOOSE x \in s : \A y \in s : y <= x

VARIABLES
    \* the store, one incarnation at a time
    gen,              \* which start of the store this is
    cached,           \* the conversation has an entry in `conversations`
    cache,            \* that entry's messages
    version,          \* `history_versions` for the conversation (0 if none)
    running,          \* `durable[key].ref`: the step this store monitors, 0 if none
    queue,            \* `durable[key].pending`: the steps behind it, in order
    down,             \* the running step's :DOWN waits in the store's mailbox
    \* the writer tasks, under FermixCore.TaskSupervisor
    inflight,         \* the steps whose Repo call has not returned for good
    waiting,          \* the ids of those between attempts
    \* the Repo
    rows,             \* the conversation's chat_message rows
    ckpt,             \* the compaction's checkpoint_summary row is stored
    \* the callers
    appended,         \* messages appended so far
    clears,           \* clears made
    nextOp,           \* the next durable step's id
    \* the compactor
    cphase,           \* idle, snapped (read), written (checkpoint inserted), done
    snap,             \* the history the snapshot read
    snapV,            \* the version the snapshot read
    snapN,            \* `appended` when it read
    snapGen,          \* the store it read from
    \* history: what the calls describe, and what happened
    logical,          \* the history the acknowledged calls describe
    preClear,         \* the messages made before the latest clear
    ckptPre,          \* the compaction's checkpoint summarizes history from
                      \* before a clear
    erased,           \* a replace dropped a message appended after its snapshot
    unreadErased,     \* a replace deleted a row older than its snapshot that
                      \* the snapshot did not hold
    acrossAccepted,   \* a store accepted a replace read from another store
    oldReplaceErased, \* an earlier store's replace deleted a message the
                      \* current store took
    replaceLanded,    \* the compaction's replace committed
    deletedAfterCkpt, \* a clear's delete committed after the checkpoint insert
    coldWrite,        \* an append reached the conversation unloaded, rows stored
    staleRefused      \* the compaction's replace was refused as stale

store_vars == <<gen, cached, cache, version, running, queue, down>>
writer_vars == <<inflight, waiting>>
repo_vars == <<rows, ckpt>>
caller_vars == <<appended, clears, nextOp>>
comp_vars == <<cphase, snap, snapV, snapN, snapGen>>
hist_vars == <<logical, preClear, ckptPre, erased, unreadErased, acrossAccepted,
               oldReplaceErased, replaceLanded, deletedAfterCkpt, coldWrite, staleRefused>>
vars == <<store_vars, writer_vars, repo_vars, caller_vars, comp_vars, hist_vars>>

TypeOK ==
    /\ gen \in Gens
    /\ cached \in BOOLEAN /\ cache \subseteq Tokens
    /\ version \in 0..MaxVersion
    /\ running \in 0..MaxOps
    /\ queue \in Seq(Ops) /\ Len(queue) <= MaxOps
    /\ down \in BOOLEAN
    /\ inflight \subseteq Ops /\ waiting \subseteq {o.id : o \in inflight}
    /\ rows \subseteq Tokens /\ ckpt \in BOOLEAN
    /\ appended \in 0..MaxAppends /\ clears \in 0..MaxClears
    /\ nextOp \in 1..(MaxOps + 1)
    /\ cphase \in Phases /\ snap \subseteq Tokens
    /\ snapV \in 0..MaxVersion /\ snapN \in 0..MaxAppends /\ snapGen \in Gens
    /\ logical \subseteq Tokens /\ preClear \subseteq Tokens
    /\ ckptPre \in BOOLEAN /\ erased \in BOOLEAN /\ unreadErased \in BOOLEAN
    /\ acrossAccepted \in BOOLEAN /\ oldReplaceErased \in BOOLEAN
    /\ replaceLanded \in BOOLEAN /\ deletedAfterCkpt \in BOOLEAN
    /\ coldWrite \in BOOLEAN /\ staleRefused \in BOOLEAN

Init ==
    /\ gen = 1 /\ cached = FALSE /\ cache = {} /\ version = 0
    /\ running = 0 /\ queue = <<>> /\ down = FALSE
    /\ inflight = {} /\ waiting = {}
    /\ rows = Stored /\ ckpt = FALSE
    /\ appended = 0 /\ clears = 0 /\ nextOp = 1
    /\ cphase = "idle" /\ snap = {} /\ snapV = 0 /\ snapN = 0 /\ snapGen = 1
    /\ logical = Stored /\ preClear = {} /\ ckptPre = FALSE /\ erased = FALSE
    /\ unreadErased = FALSE /\ acrossAccepted = FALSE /\ oldReplaceErased = FALSE
    /\ replaceLanded = FALSE /\ deletedAfterCkpt = FALSE
    /\ coldWrite = FALSE /\ staleRefused = FALSE

\* The appends made after the compaction's snapshot, and every message made
\* before it.
Later == {Msg(k) : k \in (snapN + 1)..appended}
Before == 0..(StoredRows + snapN - 1)

\* What a compaction of `s` writes back: its summary and the newest message
\* it keeps verbatim (split_for_compaction/2 keeps at least the newest,
\* compactor.ex:202-222; trim_recent_to_budget/4, :224-240).
Compacted(s) == {Summary, Max(s)}

\* What a cold load reads of the rows: the newest LoadLimit, by created_at
\* (fetch_messages/3, ORDER BY created_at DESC ... LIMIT ?). No check loads
\* with the limit on after a replace landed, where Summary's place would
\* differ from its id's.
Loaded(r) ==
    IF LoadLimit = 0 THEN r
    ELSE {t \in r : Cardinality({u \in r : u > t}) < LoadLimit}

\* No writer request sent earlier is still ahead in the Repo's queue: every
\* step in flight is between attempts.
RepoFree == \A o \in inflight : o.id \in waiting

NewOp(kind, toks) == [id |-> nextOp, kind |-> kind, toks |-> toks, gen |-> gen]

\* A durable step enters the conversation's order (enqueue_durable/3,
\* conversation_store.ex:617-627): started now, in a task under
\* FermixCore.TaskSupervisor that the store monitors (start_next_step/3,
\* :631-642; start_step/2, :644-653), when no step is running for the
\* conversation, and queued behind the running one otherwise. Without
\* OneAtATime each step starts in a task of its own at once.
Enqueue(op) ==
    IF ~OneAtATime
       THEN /\ inflight' = inflight \cup {op}
            /\ UNCHANGED <<running, queue>>
       ELSE IF running = 0
               THEN /\ inflight' = inflight \cup {op}
                    /\ running' = op.id
                    /\ UNCHANGED queue
               ELSE /\ queue' = Append(queue, op)
                    /\ UNCHANGED <<inflight, running>>

-----------------------------------------------------------------------------
(* The store's callbacks                                                   *)

\* A read on a miss: handle_call({:get_history, ...})
\* (conversation_store.ex:224-228) -> history_from_state/3 (:444-452) ->
\* load_conversation/3 (:477-492), one Repo.get_messages/2 of the newest
\* chat_message rows (load_messages_from_repo/3, :879-908; repo_read_limit/2,
\* :874-877). A load that finds no rows caches nothing (:479-480), which is
\* no step. A read of a loaded conversation changes nothing.
Read ==
    /\ ~cached /\ rows # {} /\ RepoFree
    /\ cached' = TRUE /\ cache' = Loaded(rows)
    /\ UNCHANGED <<gen, version, running, queue, down, writer_vars, repo_vars, caller_vars,
                   comp_vars, hist_vars>>

\* handle_call({:add_message, ...}) (conversation_store.ex:168-171), and
\* append_stopped_marker's when it marks (:176-186): ensure_loaded/2
\* (:463-470) loads a conversation the store does not hold, then
\* append_and_persist/5 (:267-282) puts the message in the cache,
\* enqueue_persist_message/6 (:515-531) asks configured_repo/1 (:600-608)
\* and enqueues the insert, and the version is bumped (:500-507). The
\* caller has its :ok before the Repo sees the row. Callers: TurnRunner's
\* persist_user_message/4 (turn_runner.ex:1554-1569) and commit_turn/4
\* (:231), an open loop's check-in, a heal run's notice, the Queue's
\* stopped marker.
AddMessage ==
    /\ appended < MaxAppends /\ RepoFree
    /\ LET m == Msg(appended + 1)
           base == IF cached THEN cache ELSE IF LoadFirst THEN Loaded(rows) ELSE {}
       IN /\ cache' = base \cup {m}
          /\ logical' = logical \cup {m}
          /\ Enqueue(NewOp("insert", {m}))
    /\ appended' = appended + 1
    /\ cached' = TRUE
    /\ version' = version + 1
    /\ nextOp' = nextOp + 1
    /\ coldWrite' = (coldWrite \/ (~cached /\ rows # {}))
    /\ UNCHANGED <<gen, down, waiting, repo_vars, clears, comp_vars, preClear, ckptPre,
                   erased, unreadErased, acrossAccepted, oldReplaceErased, replaceLanded,
                   deletedAfterCkpt, staleRefused>>

\* handle_call({:clear, key}) (conversation_store.ex:188-200), from `/new`
\* (Commands.New.execute/3, new.ex:23-30), which the gateway runs at ingress
\* (Gateway.run_commands/5 -> Commands.dispatch/3), beside the conversation's
\* running turn: the cache holds an explicit empty history, the version is
\* bumped, and the delete is enqueued (enqueue_delete_history/2, :533-542).
\* The messages made so far are now from before the clear; so is the
\* compaction's summary when the compaction has already read.
Clear ==
    /\ clears < MaxClears /\ RepoFree
    /\ cached' = ClearLeavesEmpty /\ cache' = {}
    /\ version' = version + 1
    /\ logical' = {}
    /\ preClear' = (0..(StoredRows + appended - 1)) \cup
                   (IF cphase # "idle" THEN {Summary} ELSE {})
    /\ ckptPre' = (ckptPre \/ cphase # "idle")
    /\ clears' = clears + 1
    /\ nextOp' = nextOp + 1
    /\ Enqueue(NewOp("delete", {}))
    /\ UNCHANGED <<gen, down, waiting, repo_vars, appended, comp_vars, erased, unreadErased,
                   acrossAccepted, oldReplaceErased, replaceLanded, deletedAfterCkpt,
                   coldWrite, staleRefused>>

\* The compaction reads: get_history_snapshot/2 -> handle_call
\* (conversation_store.ex:234-240), the history (loaded on a miss) and its
\* version. The readers: TurnRunner's preflight (run_message_loop,
\* turn_runner.ex:566-571; maybe_preflight_auto_compact/3) and post-delivery
\* compaction (commit/4 -> commit_turn/4 -> maybe_auto_compact/4 ->
\* compact_when_over_threshold/4 -> conversation_history/2, :1858-1880),
\* which the Queue runs in the turn's task after delivering the reply
\* (deliver_response/3), and `/compact` (compact.ex:35-36). A history with
\* fewer than two messages has nothing older than the newest to summarize
\* (compact_over_budget/3, compactor.ex:66-67): the compaction ends.
Snapshot ==
    /\ CompactorRuns /\ cphase = "idle"
    /\ ~cached => RepoFree
    /\ LET hist == IF cached THEN cache ELSE Loaded(rows)
       IN /\ cached' = (cached \/ rows # {})
          /\ cache' = hist
          /\ snap' = hist
          /\ cphase' = IF Cardinality(hist) >= 2 THEN "snapped" ELSE "done"
    /\ snapV' = version
    /\ snapN' = appended
    /\ snapGen' = gen
    /\ UNCHANGED <<gen, version, running, queue, down, writer_vars, repo_vars, caller_vars,
                   hist_vars>>

\* The compactor's checkpoint: compaction_attempt/5 -> Compactor.compact/2
\* -> create_summary/3 (compactor.ex:110-119) -> persist_checkpoint/5
\* (:322-342), one Repo.insert_message/2 of a checkpoint_summary row stamped
\* now (checkpoint_attrs/3, :375-395; normalize_message_attrs/1), made by
\* the compaction's own process, outside the store and its queue, before
\* the caller replaces (run_auto_compaction/5).
WriteCheckpoint ==
    /\ cphase = "snapped" /\ RepoFree
    /\ cphase' = "written"
    /\ ckpt' = TRUE
    /\ deletedAfterCkpt' = FALSE
    /\ UNCHANGED <<store_vars, writer_vars, rows, caller_vars, snap, snapV, snapN, snapGen,
                   logical, preClear, ckptPre, erased, unreadErased, acrossAccepted,
                   oldReplaceErased, replaceLanded, coldWrite, staleRefused>>

\* replace_history/3 with expected_version (commit_compacted_history/5,
\* turn_runner.ex:1972-1996; Commands.Compact.handle_result/2,
\* compact.ex:95-122) -> handle_call({:replace_history, ...})
\* (conversation_store.ex:202-218): refused as stale when the version
\* differs (stale_history?/3, :494-498), with no Repo call; otherwise the
\* cache becomes the compacted history, the version is bumped, and the
\* replace is enqueued (enqueue_replace_history/4, :544-565). Neither branch
\* loads.
Replace ==
    /\ cphase = "written"
    /\ cphase' = "done"
    /\ IF VersionCheck /\ version # snapV
          THEN /\ staleRefused' = TRUE
               /\ UNCHANGED <<cached, cache, version, running, queue, inflight, logical,
                              erased, acrossAccepted, nextOp>>
          ELSE /\ RepoFree
               /\ erased' = (erased \/ cache \cap Later # {})
               /\ acrossAccepted' = (acrossAccepted \/ snapGen # gen)
               /\ cached' = TRUE
               /\ cache' = Compacted(snap)
               /\ version' = version + 1
               /\ logical' = Compacted(snap)
               /\ nextOp' = nextOp + 1
               /\ Enqueue(NewOp("replace", Compacted(snap)))
               /\ UNCHANGED staleRefused
    /\ UNCHANGED <<gen, down, waiting, repo_vars, appended, clears, snap, snapV, snapN,
                   snapGen, preClear, ckptPre, unreadErased, oldReplaceErased, replaceLanded,
                   deletedAfterCkpt, coldWrite>>

\* handle_info({:DOWN, ...}) (conversation_store.ex:249-260): the running
\* step exited, normally or not (log_step_exit/2, :673-679), and the next
\* queued step starts (start_next_step/3, :631-642), whatever the one
\* before it did.
HandleDown ==
    /\ down
    /\ down' = FALSE
    /\ IF queue = <<>>
          THEN /\ running' = 0
               /\ UNCHANGED <<queue, inflight>>
          ELSE /\ inflight' = inflight \cup {Head(queue)}
               /\ running' = Head(queue).id
               /\ queue' = Tail(queue)
    /\ UNCHANGED <<gen, cached, cache, version, waiting, repo_vars, caller_vars, comp_vars,
                   hist_vars>>

-----------------------------------------------------------------------------
(* The writer tasks                                                        *)

\* The writer's Repo call returned for good and the task exits: only the
\* store that monitors it hears the :DOWN; a store that died took its
\* monitor along.
Settle(op) ==
    /\ inflight' = inflight \ {op}
    /\ waiting' = waiting \ {op.id}
    /\ down' = (down \/ (OneAtATime /\ op.gen = gen))

\* Step ids are unique, so a step in flight is found by its id.
InFlight(i) == \E o \in inflight : o.id = i
StepOf(i) == CHOOSE o \in inflight : o.id = i

\* The Repo reaches step i's request: one between attempts sends its retry
\* when it wakes; any other is served after every request sent before it.
Served(i) ==
    \/ i \in waiting
    \/ \A o \in inflight : o.id < i => o.id \in waiting

\* One attempt is refused (a locked or full database, a row the database
\* refuses); an exit means the Repo died, which is RepoDies:
\* do_persist_message/2 (:694-709) or
\* do_persist_history_operation/2 (:734-747) hand it to
\* retry_or_log_persist_failure/3 or retry_or_log_history_failure/3
\* (conversation_store.ex:757-795), which log it and sleep before the next
\* attempt. Later requests reach the Repo before the retry.
Retry(i) ==
    /\ WritesCanRetry \/ WritesCanFail
    /\ InFlight(i) /\ i \notin waiting /\ Served(i)
    /\ waiting' = waiting \cup {i}
    /\ UNCHANGED <<store_vars, inflight, repo_vars, caller_vars, comp_vars, hist_vars>>

\* The step's Repo call commits (run_step/1, conversation_store.ex:655-656):
\* an insert (do_persist_message/2, :694-709, safe_insert_message/2,
\* :716-720; Repo insert_message_row/2); a delete of every row of the
\* conversation, its checkpoints too (safe_delete_messages/2, :722-726;
\* delete_message_rows/2); or a replace, one BEGIN IMMEDIATE that deletes
\* the rows of the selector's kind and inserts the new ones
\* (safe_replace_messages/3, :728-732; replace_message_rows_tx/3,
\* delete_message_rows_of_kind/2). The call waits with no deadline
\* (timeout: :infinity), so a retry never follows a call that could still
\* commit.
Land(i) ==
    /\ InFlight(i) /\ Served(i)
    /\ LET op == StepOf(i) IN
       /\ rows' = CASE op.kind = "insert" -> rows \cup op.toks
                    [] op.kind = "delete" -> {}
                    [] op.kind = "replace" -> op.toks
       /\ ckpt' = CASE op.kind = "delete" -> FALSE
                    [] op.kind = "replace" -> ckpt /\ ReplaceKeepsCheckpoint
                    [] OTHER -> ckpt
       /\ replaceLanded' = (replaceLanded \/ op.kind = "replace")
       /\ erased' = (erased \/ (op.kind = "replace" /\ rows \cap Later # {}))
       /\ unreadErased' = (unreadErased \/
                           (op.kind = "replace" /\ (rows \cap Before) \ snap # {}))
       /\ oldReplaceErased' = (oldReplaceErased \/
                               (op.kind = "replace" /\ op.gen # gen /\ rows \cap Later # {}))
       /\ deletedAfterCkpt' = (deletedAfterCkpt \/ op.kind = "delete")
       /\ Settle(op)
    /\ UNCHANGED <<gen, cached, cache, version, running, queue, caller_vars, comp_vars,
                   logical, preClear, ckptPre, acrossAccepted, coldWrite, staleRefused>>

\* Every attempt is refused or exits: the last is logged and the task
\* returns normally (retry_or_log_persist_failure/3 and
\* retry_or_log_history_failure/3, conversation_store.ex:757-795). Nothing
\* reaches the caller or the cache. A replace rolls back whole
\* (finish_message_replace/2).
Fail(i) ==
    /\ WritesCanFail /\ InFlight(i) /\ Served(i)
    /\ Settle(StepOf(i))
    /\ UNCHANGED <<gen, cached, cache, version, running, queue, repo_vars, caller_vars,
                   comp_vars, hist_vars>>

-----------------------------------------------------------------------------
(* The store's death                                                       *)

\* The store's supervisor starts it again (application.ex start_tree/0,
\* `:rest_for_one`; every_boot_children/2): init/1
\* (conversation_store.ex:145-165) starts with no conversation, no version
\* and no queue. The steps it had queued are gone. A writer it started runs
\* on: its task is a child of FermixCore.TaskSupervisor, which comes before
\* the store and is not restarted with it.
Restart ==
    /\ gen' = gen + 1
    /\ cached' = FALSE /\ cache' = {} /\ version' = 0
    /\ running' = 0 /\ queue' = <<>> /\ down' = FALSE
    /\ UNCHANGED <<inflight, repo_vars, caller_vars, comp_vars, hist_vars>>

\* The store dies at any step: a raise in one of its callbacks (a cold load
\* the Repo answers with an error raises, conversation_store.ex:489-490), an
\* exit from a Repo call inside one (STORE-4), or the crash of
\* Prompt.TemplateReconciler, the one live child between Repo and the store
\* (HomeSeeder's start_link answers :ignore), which `:rest_for_one` carries
\* to it. The writers' requests stay in the Repo's queue.
StoreDies ==
    /\ StoreCanDie /\ gen <= MaxRestarts
    /\ UNCHANGED waiting
    /\ Restart

\* Repo dies (a raise inside it, such as Exqlite's on a bind it refuses), or
\* a sibling before it crashes, and `:rest_for_one` restarts Repo and every
\* later child, the store among them.
\* Every writer's call in the dead Repo exits, is caught
\* (safe_insert_message/2 and its twins, conversation_store.ex:716-732), and
\* the writer sleeps before its retry (:757-795), while the new Repo and the
\* new store start. What the dead Repo had committed stays in the database.
RepoDies ==
    /\ RepoCanCrash /\ gen <= MaxRestarts
    /\ waiting' = {o.id : o \in inflight}
    /\ Restart

\* A caller's add_message reaches the store while the Repo is busy past its
\* bound: configured_repo/1 (conversation_store.ex:600-608) ->
\* Repo.enabled_server/1 -> enabled?/1, a GenServer.call with the 5 s
\* default whose timeout exit safely_enabled?/1 does not catch. The store's
\* callback exits, the store with it, and the caller's call is not
\* answered. The writers' requests stay in the Repo's queue.
StallExit ==
    /\ RepoCanStall /\ gen <= MaxRestarts /\ appended < MaxAppends
    /\ UNCHANGED waiting
    /\ Restart

-----------------------------------------------------------------------------

\* Every caller made its calls, the compaction ended, and no durable step is
\* running or queued.
Done ==
    /\ appended = MaxAppends /\ clears = MaxClears
    /\ CompactorRuns => cphase = "done"
    /\ inflight = {} /\ queue = <<>> /\ ~down

Terminated == Done /\ UNCHANGED vars

Next ==
    \/ AddMessage \/ Clear \/ Read
    \/ Snapshot \/ WriteCheckpoint \/ Replace
    \/ HandleDown
    \/ \E i \in 1..MaxOps : Retry(i) \/ Land(i) \/ Fail(i)
    \/ StoreDies \/ RepoDies \/ StallExit
    \/ Terminated

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* PROPERTIES *)

\* No durable step is running or queued in any store, a dead one's included.
Quiet == inflight = {} /\ queue = <<>>

\* With every write drained, a reload gives what the cache held: the rows a
\* cold read would load (load_conversation/3) are the store's cache.
DrainedReloadIsCache == (Quiet /\ cached) => rows = cache

\* "the database ends as the calls describe" (enqueue_durable/3's comment,
\* conversation_store.ex:610-616): once every write has drained, the rows
\* are the history the acknowledged calls describe.
DatabaseEndsAsCallsDescribe == Quiet => rows = logical

\* A cleared conversation stays cleared, across a restart too: no store
\* holds a message from before the clear (cleared conversations are
\* "loaded and empty, not absent", :189-191), and once the writes have
\* drained no row of one is left for a restart's cold read.
ClearedStaysCleared ==
    /\ cache \cap preClear = {}
    /\ Quiet => rows \cap preClear = {}

\* A replace that carries an old version erases no later append: no
\* compaction drops, from the cache or from the rows, a message appended
\* after it read (commit_compacted_history/5: "a stale compaction is never
\* committed", turn_runner.ex:1967-1971).
ReplaceErasesNoLaterAppend == ~erased

\* "A compaction replaces exactly the history it read"
\* (commit_compacted_history/5's comment, turn_runner.ex:1967): its write
\* deletes no row older than its snapshot that the snapshot did not hold.
ReplaceDeletesOnlyWhatItRead == ~unreadErased

\* Proposed rule, the version check read across restarts: a replace is
\* accepted only by the store whose version it read, since no other store
\* can tell whether the history changed since.
ReplaceAcceptedByItsStore == ~acrossAccepted

\* A compaction's checkpoint survives its own replace ("a replace rewrites
\* only its chat messages, so the checkpoint a compaction wrote beside them
\* survives", conversation_store.ex:835-837): once the replace has
\* committed, the checkpoint is there unless a clear deleted it after.
CheckpointSurvivesItsReplace == (replaceLanded /\ ~deletedAfterCkpt) => ckpt

\* "A cleared conversation keeps no checkpoint for the next one to inherit"
\* (Repo.delete_messages/2's doc): once the writes have drained, no
\* checkpoint summarizes history from before the clear.
ClearLeavesNoCheckpoint == Quiet => ~(ckpt /\ ckptPre)

\* Witnesses: each defined as "the scenario never happens".
Witness_ColdWrite == ~coldWrite
Witness_ClearBehindWrite ==
    ~((\E w \in inflight : w.kind = "insert") /\ (\E i \in DOMAIN queue : queue[i].kind = "delete"))
Witness_StaleReplaceRefused == ~staleRefused
Witness_AppendBehindReplace ==
    ~((\E w \in inflight : w.kind = "replace") /\ (\E i \in DOMAIN queue : queue[i].kind = "insert"))
Witness_CheckpointBesideReplace == ~(replaceLanded /\ ckpt)
Witness_OldReplaceErasesNewAppend == ~oldReplaceErased

=============================================================================
