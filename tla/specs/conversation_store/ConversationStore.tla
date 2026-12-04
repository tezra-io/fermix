------------------------ MODULE ConversationStore ------------------------
(***************************************************************************)
(* One conversation's history: the cache in FermixCore.Memory.             *)
(* ConversationStore, with the per-conversation version and latest         *)
(* checkpoint it keeps, the requests it parks behind a load on its way,    *)
(* and its mailbox; the history writer (Memory.HistoryWriter), a process   *)
(* of its own that holds the conversation's queue of durable steps (an     *)
(* insert, a clear's delete, a replace with its checkpoint, or a load) and *)
(* runs them one at a time, each in a task; the rows the Repo has          *)
(* committed; and compactions, one after another, each reading a snapshot  *)
(* (the history, its version and the latest checkpoint, its prior),        *)
(* keeping the newest turns, summarizing the rest and replacing the        *)
(* history with the version it read, the checkpoint committing in the      *)
(* replace's own transaction. The store can die, on its own, with the      *)
(* Repo, or with the writer, and its supervisor starts a new one with      *)
(* nothing in memory; the writer starts before the Repo and the store and  *)
(* outlives both, so its queue does too: while the Repo is away, dead and  *)
(* not yet started again, a step waits for it and spends no attempt; the   *)
(* writer can die, and its tasks end with it.                              *)
(*                                                                         *)
(* The scene: turns stored before the store starts (0..StoredRows-1), with *)
(* the checkpoint an earlier compaction stored beside them (and, with      *)
(* StoredLeftBehind, that compaction's summary row, stamped after a turn   *)
(* it kept; without it the stored turns hold no summary, so a load that    *)
(* reads them all hands over no prior; with StoredCkptOrphaned that        *)
(* checkpoint is one a compaction before STORE-7's fix wrote after a       *)
(* clear, so what it covers was cleared), turns the callers append, a      *)
(* clear (`/new`), and up to MaxCompactions compactions, the i-th writing  *)
(* the summary Summary(i). A turn's stamp (created_at) follows its id,     *)
(* given when the store takes the turn; a summary takes the stamp of the   *)
(* last turn it summarizes; a cold read orders rows by stamp. What a       *)
(* summary covers is what it summarized and what its prior covered, so a   *)
(* turn that left the history is either in a summary or lost.              *)
(*                                                                         *)
(* The Repo is one process serving requests in the order they reach it.    *)
(* A step's task sends its request as it starts, so a step (a write or a   *)
(* load) comes after every request sent before it (Served). The exception  *)
(* is a task between attempts: its call failed or exited (a refused        *)
(* attempt, the storage-on question past its bound, or the Repo dying      *)
(* under it) and it sleeps before its retry, while later requests go ahead *)
(* of it (`waiting`). A step that finds no Repo running is not between     *)
(* attempts: it waits for the Repo, in its place, and spends none          *)
(* (WaitsForRepo). The store makes no Repo call (NoRepoCallInStore);       *)
(* with LoadBehindSteps off its cold load, and with CheckpointInReplace or *)
(* PriorFromSnapshot off the compactor's own Repo call, do, and come after *)
(* every request sent before them (RepoFree).                              *)
(*                                                                         *)
(* What it describes:                                                      *)
(*  - ConversationStore (conversation_store.ex): handle_call/3, which      *)
(*    parks a request behind a load on its way, asks the writer for a load *)
(*    for one that needs the history of a conversation not in memory, or   *)
(*    serves it (serve/2: add_message, append_stopped_marker, clear,       *)
(*    replace_history, get_history, get_history_snapshot); handle_info/2   *)
(*    for a load's answer (the history installed and the parked requests   *)
(*    served in the order they came) and for a write that failed for good  *)
(*    (the conversation forgotten, its version moved on); the cold load    *)
(*    the writer's task runs (read_stored_history/1: the newest 1,000 chat *)
(*    rows, the summaries first, and the newest checkpoint row for a       *)
(*    history that begins with a summary or that the read cut at its      *)
(*    bound); the version, which names the start of the store that gave it *)
(*    out; the latest checkpoint the store keeps, set to what an accepted  *)
(*    replace carries; what a clear and a replace delete                   *)
(*    (history_selector/4).                                                *)
(*  - Memory.HistoryWriter (history_writer.ex): the per-conversation queue *)
(*    (handle_cast/2 for :enqueue, start_next_step/3), a step's task and   *)
(*    its answer (handle_info/2), the answers it sends the store           *)
(*    (answer/3), a step's Repo call, the storage-on question asked in it, *)
(*    and its bounded retry (do_persist_message/2,                         *)
(*    do_persist_history_operation/2, configured_repo/1), the wait for a   *)
(*    Repo that is not running (with_configured_repo/2, wait_for_repo/2),  *)
(*    bounded by the limit the application gives its store                 *)
(*    (Timeouts.repo_return/0), and the supervisor that ends the writer    *)
(*    and its task supervisor together (start_link/1).                     *)
(*  - Memory.Repo (repo.ex): enabled?/1,                                   *)
(*    insert_message/2, get_messages/2, delete_messages/2 (every row of    *)
(*    the conversation), replace_messages/4 (one BEGIN IMMEDIATE over the  *)
(*    chat rows, with the compaction's checkpoint row and revision).       *)
(*  - Memory.Compactor (compactor.ex): split_for_compaction/2 (the newest  *)
(*    turns that fit are kept, everything older is summarized),            *)
(*    create_summary/3 on the prior its caller hands it, and               *)
(*    checkpoint_for/6, which makes the checkpoint as data.                *)
(*  - The callers: TurnRunner (persist_user_message/4, commit/4 and        *)
(*    commit_turn/4, which the Queue's deliver_response calls after the    *)
(*    reply is delivered; the auto-compactions and                         *)
(*    commit_compacted_history/5), the `/compact` and `/new` commands,     *)
(*    which the gateway dispatches at ingress, beside the conversation's   *)
(*    running turn.                                                        *)
(*  - FermixCore.Application: start_tree/0 (`:rest_for_one`) and           *)
(*    every_boot_children/2, where the writer comes right after            *)
(*    FermixCore.TaskSupervisor and before Repo, and Repo before           *)
(*    ConversationStore, which conversation_store_child/0 starts with the  *)
(*    time its steps wait for the Repo, or with no Repo when memory is     *)
(*    turned off.                                                          *)
(*                                                                         *)
(* Not modelled:                                                           *)
(*  - other conversations: the store keys the cache, the version, the      *)
(*    checkpoint and the parked requests by conversation, the writer its   *)
(*    queues, and a store's or a writer's death drops every                *)
(*    conversation's alike;                                                *)
(*  - a store with no Repo (`repo: nil`: Voice.Bridge's private store, and *)
(*    the application's with memory turned off), or one whose Repo is not  *)
(*    running when a request reaches it (repo_running?/1,                  *)
(*    conversation_store.ex:1140-1142: a device engine starts none): it    *)
(*    hands the writer no step and no load, and the change is in memory    *)
(*    alone;                                                               *)
(*  - the store's last moments after its Repo died: `:rest_for_one` stops  *)
(*    the children after the store before the store, so until then it      *)
(*    still answers, from memory alone, and what it takes there is lost    *)
(*    with it (its telemetry says `durable?: false`). In the model the     *)
(*    store ends with the Repo, in one step;                               *)
(*  - a load that waits for the Repo past its bound: it fails like any     *)
(*    other load, and its store, which ended with the Repo, is not there   *)
(*    to be told;                                                          *)
(*  - a load that fails (the Repo answers an error, or a read exits past   *)
(*    its 5 s bound): the requests that waited for it fail in their        *)
(*    callers and the conversation stays not loaded, so nothing changes in *)
(*    memory or in the rows; and a caller whose own call gives up while    *)
(*    its request waits, which the store still serves;                     *)
(*  - a read of a conversation nothing is stored for: its load finds       *)
(*    nothing and changes nothing, so a read is taken only while rows are  *)
(*    stored, which keeps the loads bounded;                               *)
(*  - an integer max_messages window (only application config sets one):  *)
(*    its replace still deletes the rows outside the window;               *)
(*  - the content of a summary, the provider call that makes it, a summary *)
(*    the provider refuses, and a compaction that ends before its replace, *)
(*    which writes nothing; two compactions at once;                       *)
(*  - a replace that carries no checkpoint (a compaction with checkpoint   *)
(*    persistence off, or one on a cached summary): every compaction here  *)
(*    carries its own, so its replace sets the store's checkpoint to it;   *)
(*  - token sizes: which turns fit is chosen freely, a suffix with         *)
(*    KeepsSuffix and any set holding the newest turn without it;          *)
(*  - two rows with one created_at: a summary's stamp is that of a turn it *)
(*    summarized, whose row its replace deletes;                           *)
(*  - a checkpoint row's own stamp, the time its replace lands: the newest *)
(*    is taken to be the latest compaction's, which holds while replaces   *)
(*    land in the order they were accepted;                                *)
(*  - the markers a message carries (taint, guest, spoken, ...): a replace *)
(*    and a reload carry them alike, a prior's taint included;             *)
(*  - clock steps: created_at is taken to grow with the order the store    *)
(*    takes its turns;                                                     *)
(*  - how long a task sleeps between attempts (100 ms, then 200 ms): a     *)
(*    waiting task may wait here across any number of steps; and the       *)
(*    instant between a task's start and its first request;                *)
(*  - the hop from a step's task through the writer to the store: the      *)
(*    writer sends a step's answer to the store in the callback that       *)
(*    starts the conversation's next step, and the spec puts it in the     *)
(*    store's mailbox as the task ends, which keeps the order the steps    *)
(*    ran in; and the store's cast to the writer, which the spec takes as  *)
(*    the store sends it: one store's casts reach the writer in order, and *)
(*    a later store's after an earlier one's.                              *)
(*                                                                         *)
(* One step = one store callback (a request taken, a load's answer, a     *)
(* write's failure, or one parked request served), one writer callback (a *)
(* step's answer, which starts the next), a task's failed attempt, its     *)
(* last attempt (it commits or reads, or fails for good), the              *)
(* compaction's summary (and, with CheckpointInReplace or                  *)
(* PriorFromSnapshot off, the compactor's Repo call), a death and the      *)
(* restarts it brings, or, for the Repo's death, its return as a step of   *)
(* its own. The store serves its parked requests in one callback, taken    *)
(* here one request at a time with nothing else of the store's in between  *)
(* (Serving), while the writer and its tasks go on.                        *)
(***************************************************************************)

\* SOURCE: apps/fermix_core/lib/fermix_core/memory/conversation_store.ex @ 98f3d527d04d
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/history_writer.ex @ 2687df2fcb76
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/compactor.ex @ e800772edd64
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/repo.ex#enabled?,insert_message,get_messages,delete_messages,replace_messages,call,with_connection,insert_message_row,fetch_messages,delete_message_rows,replace_message_rows_tx,execute_message_insert,message_fetch_where_clause,normalize_message_fetch_selector,required_message_selector,optional_message_fetch_filters,replace_message_rows_in_tx,normalize_message_checkpoint,insert_message_checkpoint,insert_message_rows,delete_message_rows_of_kind,finish_message_replace,rollback_message_replace,commit_resource_revision_in_tx,normalize_message_attrs,timestamp_string @ b156c5f9ad84
\* SOURCE: apps/fermix_core/lib/fermix_core/timeouts.ex#@repo_call_ms,repo_call,@repo_return_ms,repo_return @ 75c498dd54de
\* SOURCE: apps/fermix_core/lib/fermix_core/providers/failover.ex#run_chain @ affc47d871d6
\* SOURCE: apps/fermix_core/lib/fermix_core/agents/turn_runner.ex#commit,commit_turn,run_message_loop,persist_user_message,maybe_preflight_auto_compact,preflight_auto_compact_now,preflight_compact_if_over_threshold,compact_preflight_history,maybe_auto_compact,maybe_auto_compact_now,compact_when_over_threshold,conversation_history,run_auto_compaction,compaction_attempt,compaction_context,commit_compacted_history @ 86683f112fb6
\* SOURCE: apps/fermix_core/lib/fermix_core/application.ex#start_tree,every_boot_children @ d882838a3845
\* SOURCE: apps/fermix_channels/lib/fermix_channels/gateway.ex#run_commands_or_deliver,run_commands @ f1c1639cf348
\* SOURCE: apps/fermix_channels/lib/fermix_channels/gateway/commands.ex#dispatch,do_dispatch,run_command @ c645009dca95
\* SOURCE: apps/fermix_channels/lib/fermix_channels/gateway/queue.ex#deliver_response @ cc24f971f854
\* SOURCE: apps/fermix_channels/lib/fermix_channels/gateway/commands/compact.ex#execute,run_compaction,handle_result,compaction_context @ 2d26bccaf9cc
\* SOURCE: apps/fermix_channels/lib/fermix_channels/gateway/commands/new.ex @ 5c024380ad69

EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    StoredRows,       \* turns stored before the store starts (a bound)
    MaxAppends,       \* turns the callers append (a bound)
    MaxClears,        \* clears (`/new`) in all (a bound)
    MaxRestarts,      \* store restarts in all, whatever caused them (a bound)
    MaxCompactions,   \* compactions in all, one after another (a bound)
    LoadLimit,        \* the newest rows a cold load reads, the 1,000 of the
                      \* code; 0 reads them all
    \* Environment switches: what may happen.
    StoreCanDie,      \* the store dies at any step (a raise in one of its
                      \* callbacks, or the crash of Prompt.TemplateReconciler,
                      \* the one live child between Repo and the store) and
                      \* its supervisor starts a new one
    RepoCanCrash,     \* Repo dies, or a sibling between the writer and it
                      \* crashes, and `:rest_for_one` stops the store and
                      \* every later child, and only then starts Repo again,
                      \* and the store after it: every task's call in the
                      \* dead Repo exits, and no Repo runs until it is back
    WriterCanDie,     \* the writer dies, and `:rest_for_one` restarts it, the
                      \* Repo and the store
    WritesCanRetry,   \* a write's attempt is refused once, and its task sleeps
                      \* before the next
    WritesCanFail,    \* a write's attempt is refused, or exits, on every one
                      \* of its attempts
    RepoCanStall,     \* the Repo is busy past the 5 s bound: a write's
                      \* storage-on question exits, and is retried or fails
                      \* for good; with NoRepoCallInStore off, the store's own
                      \* question exits it
    RepoStaysAway,    \* a Repo that died may still be away when the wait a
                      \* step is given for it is spent
                      \* (Timeouts.repo_return/0, 60 s, which the
                      \* application gives its store), and the step then
                      \* fails for good
    CompactorRuns,    \* compactions run beside the appends and the clear
    StoredLeftBehind, \* the stored rows are what a compaction made before
                      \* STORE-9's fix left: a turn it kept (0), then its
                      \* summary, stamped after it, then the turns after
    StoredCkptOrphaned,
                      \* the stored checkpoint is one a compaction before
                      \* STORE-7's fix wrote after a clear: what it covers
                      \* was cleared, and no stored row is its summary
    \* Mechanism switches: TRUE is the code.
    OneAtATime,       \* a conversation's steps run one at a time, in the
                      \* order they came (history_writer.ex handle_cast/2,
                      \* :123-132, and handle_info/2, :141-166, through
                      \* start_next_step/3, :192-201); FALSE starts each step
                      \* in a task of its own as it is taken
    LoadFirst,        \* a write to a conversation not in memory has it loaded
                      \* first (needs_load?/3, conversation_store.ex:420-424,
                      \* from handle_call/3, :358); FALSE writes to an empty
                      \* entry
    QueueInWriter,    \* the queue of steps lives in the writer, which starts
                      \* before the store and outlives it
                      \* (Memory.HistoryWriter; enqueue_durable/3,
                      \* conversation_store.ex:954-961); FALSE keeps it in the
                      \* store, whose death loses it, the code before
                      \* STORE-1's fix
    LoadBehindSteps,  \* a cold load is a step in the conversation's queue,
                      \* behind every step queued before it, an earlier
                      \* store's included, and the request that needs it
                      \* waits for it (request_load/3, :430-442; park/3,
                      \* :448-449); FALSE loads in the store's own callback,
                      \* the code before STORE-2's fix
    TasksEndWithWriter,
                      \* a step's task runs under the writer's own task
                      \* supervisor, which ends with it (HistoryWriter
                      \* start_link/1, history_writer.ex:84-94, :one_for_all
                      \* with no restarts); FALSE runs it under
                      \* FermixCore.TaskSupervisor, which outlives the
                      \* writer, as the code before STORE-2's fix did
    NoRepoCallInStore,
                      \* the store makes no Repo call in its callbacks: the
                      \* storage-on question is the step's, asked in its task
                      \* (configured_repo/1, history_writer.ex:341-345);
                      \* FALSE asks it in the store's callback, with a 5 s
                      \* bound that exits the store, the code before
                      \* STORE-4's fix
    WaitsForRepo,     \* a step that finds no Repo running waits for it and
                      \* runs once it is back, having spent no attempt
                      \* (with_configured_repo/2, history_writer.ex:332-339,
                      \* and wait_for_repo/2, :247-263); FALSE takes it for a
                      \* failed attempt, so a write fails for good once its
                      \* three are spent, about 0.3 s after the Repo died
    ForgetsFailed,    \* a write that fails for good drops its conversation
                      \* from the store's memory and moves its version on
                      \* (handle_info/2 for :history_write_failed,
                      \* conversation_store.ex:390-400; forget/2, :407-414);
                      \* FALSE keeps the cache ahead of the rows, the code
                      \* before STORE-3's and STORE-5's fix
    VersionCheck,     \* a replace carrying a version other than the
                      \* conversation's is refused (stale_history?/3,
                      \* :845-851, at :532); FALSE accepts every replace
    ReplaceKeepsCheckpoint,
                      \* a replace deletes only the conversation's chat
                      \* messages (history_selector(:replace, ...), :985-986,
                      \* into Repo.replace_messages/4); FALSE deletes every
                      \* row of the conversation, the code before c75ee1097
    VersionNamesStore,
                      \* a version names the start of the store that gave it
                      \* out (init/1, :295; history_version/2, :854), and the
                      \* check compares the whole value (:849-851); FALSE
                      \* compares the count alone, the code before STORE-6's
                      \* fix
    CheckpointInReplace,
                      \* a compaction's checkpoint commits in the replace's
                      \* one transaction (Compactor.checkpoint_for/6 makes it
                      \* as data; history_operation_context/5, :934-946,
                      \* carries it into Repo.replace_messages/4); FALSE has
                      \* the compactor insert it into the Repo before the
                      \* replace, the code before STORE-7's fix
    PriorFromSnapshot,
                      \* a compaction's prior is the latest checkpoint the
                      \* store keeps (accept_checkpoint/3, :831-834; the cold
                      \* load's load_checkpoint/3, :795-801), handed over in
                      \* the snapshot (:560-566); FALSE has the compactor read
                      \* the newest checkpoint row from the Repo itself, as
                      \* the code before STORE-7's fix did
    KeepsSuffix,      \* a compaction keeps the newest turns that fit and
                      \* summarizes the first that does not with everything
                      \* older (split_for_compaction/2, compactor.ex:230-244);
                      \* FALSE keeps any older turn that fits after one that
                      \* did not, the code before STORE-9's fix
    LoadOrdersSummaries,
                      \* a cold load puts the summaries ahead of the turns,
                      \* everything else in its order (summaries_first/1,
                      \* conversation_store.ex:1051-1054); FALSE returns the
                      \* rows in stamp order, the code before STORE-9's fix
    CheckpointNeedsSummary,
                      \* a cold load that read every row takes the newest
                      \* checkpoint row as the conversation's only for a
                      \* history that begins with a summary
                      \* (stored_checkpoint_is_latest?/1, :803-804, from
                      \* load_checkpoint/3, :795-801); FALSE takes it
                      \* whatever the history holds, as the compactor's own
                      \* read did before STORE-7's fix
    ShortLoadTakesCheckpoint
                      \* a cold load cut at its bound (the Repo returned as
                      \* many rows as the read asked for,
                      \* load_messages_from_repo/3, :1040) takes the newest
                      \* checkpoint row though its rows hold no summary,
                      \* which may be among the older rows it left
                      \* (:803-804); FALSE takes it only for a history that
                      \* begins with a summary

ASSUME StoredRows \in Nat \ {0} /\ MaxAppends \in Nat /\ MaxClears \in Nat
ASSUME MaxRestarts \in Nat /\ MaxCompactions \in Nat /\ LoadLimit \in Nat
ASSUME StoredLeftBehind => StoredRows >= 2

Stored == 0..(StoredRows - 1)
Msg(k) == StoredRows + k - 1                       \* the k-th turn the store takes
Turns == 0..(StoredRows + MaxAppends - 1)
Summary(i) == StoredRows + MaxAppends + i - 1      \* the i-th compaction's summary
LeftSummary == StoredRows + MaxAppends + MaxCompactions
Summaries == {Summary(i) : i \in 1..MaxCompactions} \cup {LeftSummary}
Tokens == Turns \cup Summaries
\* A turn from before the scene, which the earlier checkpoint (and the
\* summary StoredLeftBehind stores) covers.
Ancient == LeftSummary + 1
Coverable == Turns \cup {Ancient}
\* Checkpoint rows: the earlier compaction's (0) and the i-th's (i).
Earlier == 0
CkptIds == 0..MaxCompactions
NoCkpt == MaxCompactions + 1
MaxStamp == 2 * (StoredRows + MaxAppends)
\* Writes: an insert per turn taken, a delete per clear, a replace per
\* compaction accepted. Loads: one per request that finds the conversation
\* not in memory (an append, a snapshot), and a read's, which needs rows
\* stored and the conversation not in memory again: after a restart, a
\* forgetting (one per failed write) or a load that a delete emptied (then
\* rows must be stored again). A bound for the ids, which TypeOK checks.
MaxWrites == MaxAppends + MaxClears + MaxCompactions
MaxLoads == 1 + MaxRestarts + MaxAppends + MaxCompactions + 2 * MaxWrites
MaxOps == MaxWrites + MaxLoads
Gens == 1..(MaxRestarts + 1)
\* Each write bumps the version once, and each failed write's forgetting once.
MaxVersion == 2 * MaxWrites
Kinds == {"insert", "delete", "replace", "load"}
\* A step. A replace carries its checkpoint (`ckpt`, or NoCkpt) and what
\* its compaction read: the snapshot and the turns taken by then. `gen` is
\* the store that queued it, `wgen` the writer that holds it.
Ops == [id : 1..MaxOps, kind : Kinds, toks : SUBSET Tokens, gen : Gens, wgen : Gens,
        ckpt : CkptIds \cup {NoCkpt}, read : SUBSET Tokens, readN : 0..MaxAppends]
\* What a caller asks the store.
Requests == {"add", "read", "clear", "snapshot", "replace"}
\* What reaches the store's mailbox from the writer: a load's answer (the
\* history it read, the checkpoint the load takes, and whether it put a turn
\* ahead of the summary), or a write that failed for good.
Messages == [kind : {"loaded", "failed"}, hist : SUBSET Tokens,
             ckpt : CkptIds \cup {NoCkpt}, mis : BOOLEAN]
\* A compaction: idle, its snapshot asked for and parked, snapped (read),
\* summarized, its replace parked.
Phases == {"idle", "asked", "snapped", "summarized", "replacing"}

Max(s) == CHOOSE x \in s : \A y \in s : y <= x

VARIABLES
    \* the store, one start at a time
    gen,              \* which start of the store this is
    cached,           \* the conversation has an entry in `conversations`
    cache,            \* that entry's messages
    version,          \* `history_versions` for the conversation (0 if none)
    storeCkpt,        \* `checkpoints` for the conversation (NoCkpt if none)
    misordered,       \* the cache came from a load that put a turn ahead of
                      \* the summary
    loading,          \* a load of the conversation is on its way (`loading`
                      \* holds the conversation)
    parked,           \* the requests waiting for it, in the order they came
    inbox,            \* the writer's answers in the store's mailbox, in order
    \* the writer, one start at a time
    wgen,             \* which start of the writer this is
    running,          \* the step whose task runs for the conversation, 0 if none
    queue,            \* the steps behind it, in order
    down,             \* the running step's answer waits in its owner's mailbox
    \* the steps' tasks
    inflight,         \* the steps whose Repo call has not returned for good
    waiting,          \* the ids of those between attempts
    \* the Repo
    rows,             \* the conversation's chat_message rows
    ckpts,            \* its checkpoint_summary rows, by checkpoint id
    repoUp,           \* the Repo runs; FALSE from its death until it is back
    \* the callers
    asked,            \* appends asked for
    appended,         \* turns the store took
    clears,           \* clears asked for
    nextOp,           \* the next step's id
    \* the compactions
    cphase,           \* see Phases
    compactions,      \* compactions started
    snap,             \* the history the current one's snapshot read
    snapV,            \* the version it read
    snapN,            \* `appended` when it read
    snapGen,          \* the store it read from
    snapPrior,        \* the checkpoint it handed over
    compacted,        \* the history the current one writes back
    sumStamp,         \* each summary's stamp
    covers,           \* what each summary covers
    \* history: what the calls describe, and what happened
    logical,          \* the history the calls the store took describe
    preClear,         \* what was made before the latest clear
    erased,           \* a replace dropped a turn appended after its snapshot
    unreadErased,     \* a replace deleted a row older than its snapshot that
                      \* the snapshot did not hold
    acrossAccepted,   \* a store accepted a replace read from another store
    oldReplaceErased, \* an earlier store's replace deleted a turn the
                      \* current store took
    replaceLanded,    \* a compaction's replace committed
    ckptErased,       \* a replace deleted a checkpoint row
    coldWrite,        \* an append reached the conversation unloaded, rows stored
    staleRefused,     \* a compaction's replace was refused as stale
    stallEnded,       \* a Repo past its bound ended the store
    forgot            \* the store forgot the conversation it held

store_vars == <<gen, cached, cache, version, storeCkpt, misordered, loading, parked, inbox>>
writer_vars == <<wgen, running, queue, down>>
task_vars == <<inflight, waiting>>
repo_vars == <<rows, ckpts, repoUp>>
caller_vars == <<asked, appended, clears, nextOp>>
comp_vars == <<cphase, compactions, snap, snapV, snapN, snapGen, snapPrior, compacted,
               sumStamp, covers>>
hist_vars == <<logical, preClear, erased, unreadErased, acrossAccepted, oldReplaceErased,
               replaceLanded, ckptErased, coldWrite, staleRefused, stallEnded, forgot>>
vars == <<store_vars, writer_vars, task_vars, repo_vars, caller_vars, comp_vars, hist_vars>>

\* What serving a request changes; a request's step leaves the rest as it is.
serve_vars == <<cached, cache, version, storeCkpt, misordered, inflight, running, queue,
                appended, nextOp, cphase, snap, snapV, snapN, snapGen, snapPrior, logical,
                preClear, erased, acrossAccepted, staleRefused>>

InitialRows == Stored \cup (IF StoredLeftBehind THEN {LeftSummary} ELSE {})

TypeOK ==
    /\ gen \in Gens /\ wgen \in Gens
    /\ cached \in BOOLEAN /\ cache \subseteq Tokens
    /\ version \in 0..MaxVersion
    /\ storeCkpt \in CkptIds \cup {NoCkpt} /\ misordered \in BOOLEAN
    /\ loading \in BOOLEAN
    /\ parked \in Seq(Requests) /\ Len(parked) <= MaxAppends + MaxClears + 2
    /\ inbox \in Seq(Messages) /\ Len(inbox) <= MaxOps
    /\ running \in 0..MaxOps
    /\ queue \in Seq(Ops) /\ Len(queue) <= MaxOps
    /\ down \in BOOLEAN
    /\ inflight \subseteq Ops /\ waiting \subseteq {o.id : o \in inflight}
    /\ rows \subseteq Tokens /\ ckpts \subseteq CkptIds /\ repoUp \in BOOLEAN
    /\ asked \in 0..MaxAppends /\ appended \in 0..asked /\ clears \in 0..MaxClears
    /\ nextOp \in 1..(MaxOps + 1)
    /\ cphase \in Phases /\ compactions \in 0..MaxCompactions /\ snap \subseteq Tokens
    /\ snapV \in 0..MaxVersion /\ snapN \in 0..MaxAppends /\ snapGen \in Gens
    /\ snapPrior \in CkptIds \cup {NoCkpt} /\ compacted \subseteq Tokens
    /\ sumStamp \in [Summaries -> 0..MaxStamp] /\ covers \in [Summaries -> SUBSET Coverable]
    /\ logical \subseteq Tokens /\ preClear \subseteq Coverable
    /\ erased \in BOOLEAN /\ unreadErased \in BOOLEAN
    /\ acrossAccepted \in BOOLEAN /\ oldReplaceErased \in BOOLEAN
    /\ replaceLanded \in BOOLEAN /\ ckptErased \in BOOLEAN
    /\ coldWrite \in BOOLEAN /\ staleRefused \in BOOLEAN
    /\ stallEnded \in BOOLEAN /\ forgot \in BOOLEAN

Init ==
    /\ gen = 1 /\ cached = FALSE /\ cache = {} /\ version = 0
    /\ storeCkpt = NoCkpt /\ misordered = FALSE
    /\ loading = FALSE /\ parked = <<>> /\ inbox = <<>>
    /\ wgen = 1 /\ running = 0 /\ queue = <<>> /\ down = FALSE
    /\ inflight = {} /\ waiting = {}
    /\ rows = InitialRows /\ ckpts = {Earlier} /\ repoUp = TRUE
    /\ asked = 0 /\ appended = 0 /\ clears = 0 /\ nextOp = 1
    /\ cphase = "idle" /\ compactions = 0 /\ snap = {} /\ snapV = 0 /\ snapN = 0
    /\ snapGen = 1 /\ snapPrior = NoCkpt /\ compacted = {}
    /\ sumStamp = [s \in Summaries |-> IF s = LeftSummary THEN 1 ELSE 0]
    /\ covers = [s \in Summaries |-> IF s = LeftSummary THEN {Ancient} ELSE {}]
    /\ logical = InitialRows /\ preClear = (IF StoredCkptOrphaned THEN {Ancient} ELSE {})
    /\ erased = FALSE /\ unreadErased = FALSE
    /\ acrossAccepted = FALSE /\ oldReplaceErased = FALSE /\ replaceLanded = FALSE
    /\ ckptErased = FALSE /\ coldWrite = FALSE /\ staleRefused = FALSE
    /\ stallEnded = FALSE /\ forgot = FALSE

\* A turn's stamp follows its id; a summary's is the stamp it took.
StampOf(t) == IF t \in Turns THEN 2 * t ELSE sumStamp[t]

\* What a set of messages holds: its turns, and what its summaries cover.
Content(s) == (s \cap Turns) \cup UNION {covers[x] : x \in s \cap Summaries}

\* What a checkpoint covers: the earlier one, the turns before the scene.
CkptCovers(c) ==
    CASE c = Earlier -> {Ancient}
      [] c = NoCkpt -> {}
      [] OTHER -> covers[Summary(c)]

\* The newest checkpoint row by created_at (Repo.get_messages/2 with
\* `limit: 1`; ids grow with the stamp), as a cold load finds it
\* (read_checkpoint/2, conversation_store.ex:806-812) or, with
\* PriorFromSnapshot off, the compactor's own read did.
LatestCkpt == IF ckpts = {} THEN NoCkpt ELSE Max(ckpts)

\* The turns the store has taken so far.
MadeTurns == 0..(StoredRows + appended - 1)

\* The turns taken after the snapshot of `n` turns, and every turn taken
\* before it.
LaterThan(n) == {Msg(k) : k \in (n + 1)..appended}
BeforeOf(n) == 0..(StoredRows + n - 1)
Later == LaterThan(snapN)

\* What a cold load reads of the rows: the newest LoadLimit by stamp
\* (fetch_messages/3, ORDER BY created_at DESC, id DESC LIMIT ?), or every
\* one with LoadLimit 0.
Loaded(r) ==
    IF LoadLimit = 0 THEN r
    ELSE {t \in r : Cardinality({u \in r : StampOf(u) > StampOf(t)}) < LoadLimit}

\* The history a load gives begins with a summary: whenever it holds one
\* with LoadOrdersSummaries, and when one is its oldest by stamp without it.
BeginsWithSummary(h) ==
    \E s \in h \cap Summaries :
        LoadOrdersSummaries \/ \A t \in h \cap Turns : StampOf(s) < StampOf(t)

\* A cold load's read was cut at its bound: the Repo returned as many rows
\* as the read asked for, so older rows may be stored that it did not read
\* (load_messages_from_repo/3, conversation_store.ex:1040). A read of every
\* row (LoadLimit 0) never is.
CutAtBound == LoadLimit # 0 /\ Cardinality(rows) >= LoadLimit

\* The checkpoint a cold load of the rows hands the store with the history
\* `h` it loaded (load_checkpoint/3, :795-801, and
\* stored_checkpoint_is_latest?/1, :803-804): the newest checkpoint row
\* when `h` begins with a summary; that row too when `h` holds none and
\* the read was cut at its bound, where the summary may be among the rows
\* it left (without ShortLoadTakesCheckpoint, none); and none when `h`
\* holds no summary and is every row stored, whatever checkpoint rows are
\* (without CheckpointNeedsSummary, the newest).
LoadedCkpt(h) ==
    IF BeginsWithSummary(h) THEN LatestCkpt
    ELSE IF CutAtBound
            THEN (IF ShortLoadTakesCheckpoint THEN LatestCkpt ELSE NoCkpt)
            ELSE (IF CheckpointNeedsSummary THEN NoCkpt ELSE LatestCkpt)

\* A load that leaves a turn ahead of the summary it read.
Misordered(h) ==
    /\ ~LoadOrdersSummaries
    /\ \E s \in h \cap Summaries, t \in h \cap Turns : StampOf(t) < StampOf(s)

\* What a load of the rows as they are now answers: the history it read
\* (read_stored_history/1, :763-770, and read_stored_history_from/3,
\* :772-779), which is nothing when no row is stored (:774).
LoadedMsg ==
    LET h == Loaded(rows) IN
    [kind |-> "loaded", hist |-> h, ckpt |-> IF h # {} THEN LoadedCkpt(h) ELSE NoCkpt,
     mis |-> IF h # {} THEN Misordered(h) ELSE FALSE]

FailedMsg == [kind |-> "failed", hist |-> {}, ckpt |-> NoCkpt, mis |-> FALSE]

\* What a compaction of the turns `ts` may keep: the newest k of them, the
\* newest always and at least one summarized; or, without KeepsSuffix, any
\* set that holds the newest and not every one.
Keeps(ts) ==
    IF KeepsSuffix
       THEN {{t \in ts : Cardinality({u \in ts : u > t}) < k} : k \in 1..(Cardinality(ts) - 1)}
       ELSE {k \in SUBSET ts : Max(ts) \in k /\ k # ts}

\* No task's request sent earlier is still ahead in the Repo's queue: every
\* step in flight is between attempts. Only a Repo call made outside the
\* steps waits for it: the store's own load with LoadBehindSteps off, and
\* the compactor's with CheckpointInReplace or PriorFromSnapshot off.
RepoFree == \A o \in inflight : o.id \in waiting

NewOp(kind, toks) ==
    [id |-> nextOp, kind |-> kind, toks |-> toks, gen |-> gen, wgen |-> wgen,
     ckpt |-> NoCkpt, read |-> {}, readN |-> 0]

\* A step enters the conversation's order (enqueue_durable/3,
\* conversation_store.ex:954-961, or request_load/3, :430-442, into the
\* writer's handle_cast/2, history_writer.ex:123-132): started now, in a
\* task of its own (start_next_step/3, :192-201), when no step runs for the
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
(* The store: what serving a request does                                  *)

\* serve/2 for add_message (conversation_store.ex:499-501), and for
\* append_stopped_marker when it marks (:506-514), on the history `c`:
\* append_and_persist/5 (:568-582) puts the turn in the cache and hands its
\* insert to the writer (enqueue_persist_message/6, :874-886), and the
\* version is bumped (:856-857). The caller has its :ok before the Repo
\* sees the row. Callers: TurnRunner's persist_user_message/4
\* (turn_runner.ex:1554-1569) and commit_turn/4 (:231), an open loop's
\* check-in, a heal run's notice, the Queue's stopped marker.
ServeAdd(c, k, mis) ==
    LET m == Msg(appended + 1) IN
    /\ cached' = TRUE /\ cache' = c \cup {m}
    /\ storeCkpt' = k /\ misordered' = mis
    /\ version' = version + 1
    /\ logical' = logical \cup {m}
    /\ appended' = appended + 1
    /\ nextOp' = nextOp + 1
    /\ Enqueue(NewOp("insert", {m}))
    /\ UNCHANGED <<cphase, snap, snapV, snapN, snapGen, snapPrior, preClear, erased,
                   acrossAccepted, staleRefused>>

\* serve/2 for clear (conversation_store.ex:516-529), from `/new`
\* (Commands.New.execute/3, new.ex:23-30), which the gateway runs at ingress
\* (Gateway.run_commands/5 -> Commands.dispatch/3), beside the
\* conversation's running turn: the conversation is loaded and empty, not
\* absent (:511), the version is bumped, the store's checkpoint is dropped
\* (:513), and the delete goes to the writer (enqueue_delete_history/2,
\* :878-880). Everything made so far is now from before the clear.
ServeClear ==
    /\ cached' = TRUE /\ cache' = {}
    /\ version' = version + 1
    /\ storeCkpt' = NoCkpt /\ misordered' = FALSE
    /\ logical' = {}
    /\ preClear' = MadeTurns \cup {Ancient}
    /\ nextOp' = nextOp + 1
    /\ Enqueue(NewOp("delete", {}))
    /\ UNCHANGED <<appended, cphase, snap, snapV, snapN, snapGen, snapPrior, erased,
                   acrossAccepted, staleRefused>>

\* serve/2 for get_history_snapshot (conversation_store.ex:554-558;
\* snapshot/3, :560-566): the history, its version (history_version/2,
\* :854) and the latest checkpoint the store keeps, its prior. The readers:
\* TurnRunner's preflight (run_message_loop, turn_runner.ex:566-571;
\* maybe_preflight_auto_compact/3) and post-delivery compaction (commit/4
\* -> commit_turn/4 -> maybe_auto_compact/4 -> compact_when_over_threshold/4
\* -> conversation_history/2, :1858-1880), which the Queue runs in the
\* turn's task after delivering the reply (deliver_response/3), and
\* `/compact` (compact.ex:35-36). The compactor drops a summary from the
\* history it is given (compact_over_budget/3, compactor.ex:69-93); with
\* fewer than two turns there is nothing older than the newest to
\* summarize (:75-76), and the compaction ends.
ServeSnapshot(isC, c, k, mis) ==
    /\ cached' = isC /\ cache' = c /\ storeCkpt' = k /\ misordered' = mis
    /\ snap' = c /\ snapPrior' = k /\ snapV' = version /\ snapN' = appended /\ snapGen' = gen
    /\ cphase' = IF Cardinality(c \cap Turns) >= 2 THEN "snapped" ELSE "idle"
    /\ UNCHANGED <<version, inflight, running, queue, appended, nextOp, logical, preClear,
                   erased, acrossAccepted, staleRefused>>

\* serve/2 for replace_history (conversation_store.ex:531-548), with the
\* snapshot's version and the compaction's checkpoint
\* (commit_compacted_history/5, turn_runner.ex:1983-2008;
\* Commands.Compact.handle_result/2, compact.ex:98-129): refused as stale
\* when the version differs (stale_history?/3, :834-840), with nothing
\* written; otherwise the cache becomes the compacted history, the version
\* is bumped, the store's checkpoint becomes the one the replace carries,
\* none included (accept_checkpoint/3, :820-823), and the replace goes to
\* the writer (enqueue_replace_history/4, :884-898). It reads no history.
ServeReplace(isC, c, k, mis) ==
    /\ cphase' = "idle"
    /\ IF VersionCheck /\ (version # snapV \/ (VersionNamesStore /\ gen # snapGen))
          THEN /\ staleRefused' = TRUE
               /\ cached' = isC /\ cache' = c /\ storeCkpt' = k /\ misordered' = mis
               /\ UNCHANGED <<version, inflight, running, queue, logical, erased,
                              acrossAccepted, nextOp>>
          ELSE /\ erased' = (erased \/ c \cap Later # {})
               /\ acrossAccepted' = (acrossAccepted \/ snapGen # gen)
               /\ cached' = TRUE /\ cache' = compacted /\ misordered' = FALSE
               /\ version' = version + 1
               /\ storeCkpt' = IF CheckpointInReplace THEN compactions ELSE NoCkpt
               /\ logical' = compacted
               /\ nextOp' = nextOp + 1
               /\ Enqueue([NewOp("replace", compacted) EXCEPT
                             !.ckpt = IF CheckpointInReplace THEN compactions ELSE NoCkpt,
                             !.read = snap, !.readN = snapN])
               /\ UNCHANGED staleRefused
    /\ UNCHANGED <<appended, snap, snapV, snapN, snapGen, snapPrior, preClear>>

\* serve/2 for get_history (conversation_store.ex:550-552): it reads the
\* history and changes nothing.
ServeRead(isC, c, k, mis) ==
    /\ cached' = isC /\ cache' = c /\ storeCkpt' = k /\ misordered' = mis
    /\ UNCHANGED <<version, inflight, running, queue, appended, nextOp, cphase, snap, snapV,
                   snapN, snapGen, snapPrior, logical, preClear, erased, acrossAccepted,
                   staleRefused>>

\* Serving `kind` on the history `c` (in memory or not, `isC`), checkpoint
\* `k` and order flag `mis`.
ServeAs(kind, isC, c, k, mis) ==
    CASE kind = "add" -> ServeAdd(c, k, mis)
      [] kind = "clear" -> ServeClear
      [] kind = "snapshot" -> ServeSnapshot(isC, c, k, mis)
      [] kind = "replace" -> ServeReplace(isC, c, k, mis)
      [] kind = "read" -> ServeRead(isC, c, k, mis)

\* A request that reads the history needs the conversation in memory: a
\* clear empties it and a replace sets it whole (needs_load?/3,
\* conversation_store.ex:420-424), and without LoadFirst a write takes the
\* empty entry.
NeedsLoad(kind) ==
    CASE kind = "add" -> LoadFirst
      [] kind \in {"snapshot", "read"} -> TRUE
      [] OTHER -> FALSE

\* A compaction whose snapshot or replace waits for a load.
WaitingPhase(kind) ==
    CASE kind = "snapshot" -> "asked"
      [] kind = "replace" -> "replacing"
      [] OTHER -> cphase

\* The store serves its parked requests in one callback, with nothing else
\* of its own in between.
Serving == ~loading /\ parked # <<>>

\* handle_call/3 (conversation_store.ex:353-361) takes the request `kind`:
\* behind a load on its way it waits (park/3, :448-449, at :357); one that
\* needs the history of a conversation not in memory asks the writer for
\* its load, behind every step queued for the conversation, and waits for
\* it (request_load/3, :430-442, at :358); any other is served now (:359).
\* The store never calls the Repo or waits here. Without LoadBehindSteps,
\* the code before STORE-2's fix: the store reads the rows in its own
\* callback (ensure_loaded/2 and load_conversation/3 then), after every
\* request sent to the Repo before it, and serves on what it read; a read
\* that finds no rows puts nothing in memory.
Take(kind) ==
    \/ /\ loading
       /\ parked' = Append(parked, kind)
       /\ cphase' = WaitingPhase(kind)
       /\ UNCHANGED <<loading, cached, cache, version, storeCkpt, misordered, inflight, running,
                      queue, appended, nextOp, snap, snapV, snapN, snapGen, snapPrior, logical,
                      preClear, erased, acrossAccepted, staleRefused>>
    \/ /\ ~loading /\ ~cached /\ NeedsLoad(kind) /\ LoadBehindSteps
       /\ parked' = <<kind>> /\ loading' = TRUE
       /\ cphase' = WaitingPhase(kind)
       /\ nextOp' = nextOp + 1
       /\ Enqueue(NewOp("load", {}))
       /\ UNCHANGED <<cached, cache, version, storeCkpt, misordered, appended, snap, snapV,
                      snapN, snapGen, snapPrior, logical, preClear, erased, acrossAccepted,
                      staleRefused>>
    \/ /\ ~loading /\ ~cached /\ NeedsLoad(kind) /\ ~LoadBehindSteps /\ RepoFree
       /\ LET h == Loaded(rows)
              stored == rows # {}
          IN ServeAs(kind, stored, IF stored THEN h ELSE cache,
                     IF stored THEN LoadedCkpt(h) ELSE storeCkpt,
                     IF stored THEN Misordered(h) ELSE misordered)
       /\ UNCHANGED <<loading, parked>>
    \/ /\ ~loading /\ (cached \/ ~NeedsLoad(kind))
       /\ ServeAs(kind, cached, cache, storeCkpt, misordered)
       /\ UNCHANGED <<loading, parked>>

-----------------------------------------------------------------------------
(* The callers' requests. None reaches a store while the Repo is away: the *)
(* store ended with it and the next starts after it (a call exits          *)
(* `:noproc`).                                                             *)

\* add_message/4, or append_stopped_marker/3 when it marks.
AddMessage ==
    /\ repoUp /\ asked < MaxAppends /\ ~Serving
    /\ asked' = asked + 1
    /\ coldWrite' = (coldWrite \/ (~cached /\ rows # {}))
    /\ Take("add")
    /\ UNCHANGED <<gen, inbox, wgen, down, waiting, repo_vars, clears, compactions, compacted,
                   sumStamp, covers, unreadErased, oldReplaceErased, replaceLanded, ckptErased,
                   stallEnded, forgot>>

\* clear/2.
Clear ==
    /\ repoUp /\ clears < MaxClears /\ ~Serving
    /\ clears' = clears + 1
    /\ Take("clear")
    /\ UNCHANGED <<gen, inbox, wgen, down, waiting, repo_vars, asked, compactions, compacted,
                   sumStamp, covers, unreadErased, oldReplaceErased, replaceLanded, ckptErased,
                   coldWrite, stallEnded, forgot>>

\* get_history/2 of a conversation not in memory, with rows stored (the
\* readers that miss: TurnRunner, Delivery.FrozenOrigin, Voice.Bridge).
Read ==
    /\ repoUp /\ ~cached /\ ~loading /\ ~Serving /\ rows # {}
    /\ Take("read")
    /\ UNCHANGED <<gen, inbox, wgen, down, waiting, repo_vars, asked, clears, compactions,
                   compacted, sumStamp, covers, unreadErased, oldReplaceErased, replaceLanded,
                   ckptErased, coldWrite, stallEnded, forgot>>

\* A compaction reads: get_history_snapshot/2.
Snapshot ==
    /\ repoUp /\ CompactorRuns /\ cphase = "idle" /\ compactions < MaxCompactions /\ ~Serving
    /\ compactions' = compactions + 1
    /\ Take("snapshot")
    /\ UNCHANGED <<gen, inbox, wgen, down, waiting, repo_vars, asked, clears, compacted,
                   sumStamp, covers, unreadErased, oldReplaceErased, replaceLanded, ckptErased,
                   coldWrite, stallEnded, forgot>>

\* The compaction's summary: compaction_attempt/5 -> Compactor.compact/2 ->
\* split_for_compaction/2 (compactor.ex:230-244) keeps the newest turns
\* that fit; create_summary/3 (:121-130) calls the provider on the prior
\* the snapshot handed over (prior_for_route/2, :313-329), and
\* checkpoint_for/6 (:343-355) makes the checkpoint as data. The summary
\* takes the stamp of the last turn it summarizes (put_checkpoint_timestamp/2,
\* :292-295) and covers what it summarized and what its prior covered.
\* Without PriorFromSnapshot, as before STORE-7's fix, the compactor reads
\* its prior itself, the newest checkpoint row (latest_checkpoint/1, one
\* Repo.get_messages/2). Without CheckpointInReplace, as before that fix
\* too, persist_checkpoint/5 inserts the checkpoint row, one
\* Repo.insert_message/2 made by the compaction's own process, outside the
\* store and the writer. No check turns both off.
Summarize ==
    /\ cphase = "snapped"
    /\ (~PriorFromSnapshot \/ ~CheckpointInReplace) => (RepoFree /\ repoUp)
    /\ \E kept \in Keeps(snap \cap Turns) :
          LET i == compactions
              summarized == (snap \cap Turns) \ kept
              prior == IF PriorFromSnapshot THEN snapPrior ELSE LatestCkpt
          IN /\ compacted' = {Summary(i)} \cup kept
             /\ sumStamp' = [sumStamp EXCEPT ![Summary(i)] = 2 * Max(summarized)]
             /\ covers' = [covers EXCEPT ![Summary(i)] = summarized \cup CkptCovers(prior)]
             /\ ckpts' = IF CheckpointInReplace THEN ckpts ELSE ckpts \cup {i}
    /\ cphase' = "summarized"
    /\ UNCHANGED <<store_vars, writer_vars, task_vars, rows, repoUp, caller_vars, compactions,
                   snap,
                   snapV, snapN, snapGen, snapPrior, hist_vars>>

\* replace_history/3 with the snapshot's version and the compaction's
\* checkpoint.
Replace ==
    /\ repoUp /\ cphase = "summarized" /\ ~Serving
    /\ Take("replace")
    /\ UNCHANGED <<gen, inbox, wgen, down, waiting, repo_vars, asked, clears, compactions,
                   compacted, sumStamp, covers, unreadErased, oldReplaceErased, replaceLanded,
                   ckptErased, coldWrite, stallEnded, forgot>>

-----------------------------------------------------------------------------
(* The store's mailbox                                                     *)

\* answer_parked/4 (conversation_store.ex:451-455) serves the requests that
\* waited for the load, in the order they came (serve_parked/2, :470-474),
\* each as one for a conversation in memory, or for one the load found
\* nothing stored for. The read that asked for the load is answered with
\* what it read (serve_loaded/3, :489-495), which differs only for a read
\* asking more rows than the store keeps (not modelled).
ServeParked ==
    /\ Serving
    /\ parked' = Tail(parked)
    /\ ServeAs(Head(parked), cached, cache, storeCkpt, misordered)
    /\ UNCHANGED <<gen, loading, inbox, wgen, down, waiting, repo_vars, asked, clears,
                   compactions, compacted, sumStamp, covers, unreadErased, oldReplaceErased,
                   replaceLanded, ckptErased, coldWrite, stallEnded, forgot>>

\* The store takes the writer's next answer, once it has served what was
\* parked. A load's (handle_info/2 for :history_loaded,
\* conversation_store.ex:369-379): the history it read is put in memory,
\* with its checkpoint when it has one (install_history/3, :478-483), and
\* nothing when it read none; the parked requests are served next. A write
\* that failed for good (handle_info/2 for :history_write_failed, :390-400):
\* the store forgets the conversation, its history and its checkpoint, and
\* moves its version on (forget/2, :407-414), so its next request loads what
\* the rows hold and no snapshot from before passes a later version check.
\* A load already on its way is queued behind the failed step, and its
\* answer comes after this one, so what it reads is what the failure left.
\* Without ForgetsFailed, the code before the fix, the failure reaches no
\* one but the log.
HandleInbox ==
    /\ inbox # <<>> /\ ~Serving
    /\ inbox' = Tail(inbox)
    /\ LET msg == Head(inbox) IN
       IF msg.kind = "loaded"
          THEN /\ loading' = FALSE
               /\ IF msg.hist # {}
                     THEN /\ cached' = TRUE /\ cache' = msg.hist /\ misordered' = msg.mis
                          /\ storeCkpt' = IF msg.ckpt # NoCkpt THEN msg.ckpt ELSE storeCkpt
                     ELSE UNCHANGED <<cached, cache, storeCkpt, misordered>>
               /\ UNCHANGED <<version, forgot>>
          ELSE /\ UNCHANGED loading
               /\ IF ForgetsFailed
                     THEN /\ cached' = FALSE /\ cache' = {} /\ storeCkpt' = NoCkpt
                          /\ misordered' = FALSE /\ version' = version + 1
                          /\ forgot' = (forgot \/ cached)
                     ELSE UNCHANGED <<cached, cache, storeCkpt, misordered, version, forgot>>
    /\ UNCHANGED <<gen, parked, writer_vars, task_vars, repo_vars, caller_vars, comp_vars,
                   logical, preClear, erased, unreadErased, acrossAccepted, oldReplaceErased,
                   replaceLanded, ckptErased, coldWrite, staleRefused, stallEnded>>

-----------------------------------------------------------------------------
(* The writer and its tasks                                                *)

\* The writer takes its running step's answer (handle_info/2,
\* history_writer.ex:141-166) and starts the next queued step
\* (start_next_step/3, :192-201), whatever the one before it did.
\* With the queue in the store (QueueInWriter off), the store's handle_info
\* for the step's :DOWN did the same.
HandleDown ==
    /\ down
    /\ down' = FALSE
    /\ IF queue = <<>>
          THEN /\ running' = 0
               /\ UNCHANGED <<queue, inflight>>
          ELSE /\ inflight' = inflight \cup {Head(queue)}
               /\ running' = Head(queue).id
               /\ queue' = Tail(queue)
    /\ UNCHANGED <<store_vars, wgen, waiting, repo_vars, caller_vars, comp_vars, hist_vars>>

\* A step's answer reaches the process that holds the queue: the writer
\* that started it, or, with the queue in the store, the store that queued
\* it. A dead one's is lost.
Mine(op) == IF QueueInWriter THEN op.wgen = wgen ELSE op.gen = gen

\* The task's Repo call returned for good and the task ends.
Settle(op) ==
    /\ inflight' = inflight \ {op}
    /\ waiting' = waiting \ {op.id}
    /\ down' = (down \/ (OneAtATime /\ Mine(op)))

\* What the writer sends the store that queued `op` (answer/3,
\* history_writer.ex:179-185), in the order the steps ran; a store that
\* has died since takes nothing (its loads and its steps' failures were
\* its own: the next store's load of the conversation is queued behind
\* them).
Report(op, msg) == inbox' = IF op.gen = gen THEN Append(inbox, msg) ELSE inbox

\* Step ids are unique, so a step in flight is found by its id.
InFlight(i) == \E o \in inflight : o.id = i
StepOf(i) == CHOOSE o \in inflight : o.id = i

\* The Repo reaches step i's request: one between attempts sends its retry
\* when it wakes; any other is served after every request sent before it.
Served(i) ==
    \/ i \in waiting
    \/ \A o \in inflight : o.id < i => o.id \in waiting

\* One attempt of a write is refused by a Repo that runs, or its storage-on
\* question exits past its bound (with_configured_repo/2 and
\* configured_repo/1, history_writer.ex:332-345, inside
\* safe_insert_message/2 and its twins, :307-326); an exit of the Repo
\* itself is RepoDies. do_persist_message/2 (:277-305) or
\* do_persist_history_operation/2 (:347-369) hand it to
\* retry_or_log_persist_failure/3 or retry_or_log_history_failure/3
\* (:376-418), which log it and sleep before the next attempt. Later
\* requests reach the Repo before the retry. A load makes one attempt.
\* A step that finds no Repo running spends no attempt: it waits
\* (wait_for_repo/2, :247-263), which is no step here, and lands once the
\* Repo is back. Without WaitsForRepo, the code before the wait, that is
\* a failed attempt like a refused one.
Retry(i) ==
    /\ \/ repoUp /\ (WritesCanRetry \/ WritesCanFail \/ RepoCanStall)
       \/ ~repoUp /\ ~WaitsForRepo
    /\ InFlight(i) /\ i \notin waiting /\ Served(i) /\ StepOf(i).kind # "load"
    /\ waiting' = waiting \cup {i}
    /\ UNCHANGED <<store_vars, writer_vars, inflight, repo_vars, caller_vars, comp_vars,
                   hist_vars>>

\* The write's Repo call commits (run/1, history_writer.ex:229-230): an
\* insert (do_persist_message/2, safe_insert_message/2; Repo
\* insert_message_row/2); a delete of every row of the conversation, its
\* checkpoints too (safe_delete_messages/2; delete_message_rows/2); or a
\* replace, one BEGIN IMMEDIATE that deletes the conversation's chat rows
\* (with ReplaceKeepsCheckpoint, rows of other kinds stay), inserts the new
\* ones, then the checkpoint row and revision it carries
\* (safe_replace_messages/4; replace_message_rows_tx/4,
\* replace_message_rows_in_tx/4, insert_message_checkpoint/2). The call
\* waits with no deadline (timeout: :infinity), so a retry never follows a
\* call that could still commit. A write that lands tells the store
\* nothing (answer/3, :185).
LandWrite(i) ==
    /\ repoUp /\ InFlight(i) /\ Served(i) /\ StepOf(i).kind # "load"
    /\ LET op == StepOf(i)
           gone == IF op.kind = "replace" THEN rows ELSE {}
       IN
       /\ rows' = CASE op.kind = "insert" -> rows \cup op.toks
                    [] op.kind = "delete" -> {}
                    [] op.kind = "replace" -> op.toks
       /\ ckpts' = CASE op.kind = "delete" -> {}
                     [] op.kind = "replace" ->
                          (IF ReplaceKeepsCheckpoint THEN ckpts ELSE {})
                            \cup (IF op.ckpt # NoCkpt THEN {op.ckpt} ELSE {})
                     [] OTHER -> ckpts
       /\ ckptErased' = (ckptErased \/
                         (op.kind = "replace" /\ ~ReplaceKeepsCheckpoint /\ ckpts # {}))
       /\ replaceLanded' = (replaceLanded \/ op.kind = "replace")
       /\ erased' = (erased \/ gone \cap LaterThan(op.readN) # {})
       /\ unreadErased' = (unreadErased \/ (gone \cap BeforeOf(op.readN)) \ op.read # {})
       /\ oldReplaceErased' = (oldReplaceErased \/
                               (op.gen # gen /\ gone \cap LaterThan(op.readN) # {}))
       /\ Settle(op)
    /\ UNCHANGED <<store_vars, wgen, running, queue, repoUp, caller_vars, comp_vars, logical,
                   preClear, acrossAccepted, coldWrite, staleRefused, stallEnded, forgot>>

\* A load's task reads the rows (run/1 for :load, history_writer.ex:
\* 221-236, which asks the storage-on question and waits for a Repo that
\* is not running, as a write does -> ConversationStore
\* read_stored_history/1, conversation_store.ex:763-779: the newest
\* 1,000 chat rows by repo_read_limit/2, :1019-1022, through
\* load_messages_from_repo/3, :1028-1042, the summaries put first,
\* summaries_first/1, :1051-1054, and for a history that then begins with a
\* summary or that the read cut at its bound the newest checkpoint row,
\* load_checkpoint/3, :795-801), and its answer goes to the store that
\* asked.
LandLoad(i) ==
    /\ repoUp /\ InFlight(i) /\ Served(i) /\ StepOf(i).kind = "load"
    /\ Report(StepOf(i), LoadedMsg)
    /\ Settle(StepOf(i))
    /\ UNCHANGED <<gen, cached, cache, version, storeCkpt, misordered, loading, parked, wgen,
                   running, queue, repo_vars, caller_vars, comp_vars, hist_vars>>

\* A write fails for good. Every attempt is refused by a Repo that runs, or
\* exits: the last is logged, and the task answers the failure
\* (retry_or_log_persist_failure/3 and retry_or_log_history_failure/3,
\* history_writer.ex:376-418). Or the Repo is still away when the wait the
\* step was given for it is spent (RepoStaysAway; wait_for_repo/2,
\* :252-263, which says so through Timeouts.expired/3) or, without
\* WaitsForRepo, when its attempts are. The writer reports it to the store
\* that queued the step (answer/3, :182-183). The steps queued behind it
\* still run. A replace rolls back whole, its checkpoint included
\* (finish_message_replace/2).
Fail(i) ==
    /\ \/ repoUp /\ (WritesCanFail \/ RepoCanStall)
       \/ ~repoUp /\ (RepoStaysAway \/ ~WaitsForRepo)
    /\ InFlight(i) /\ Served(i) /\ StepOf(i).kind # "load"
    /\ Report(StepOf(i), FailedMsg)
    /\ Settle(StepOf(i))
    /\ UNCHANGED <<gen, cached, cache, version, storeCkpt, misordered, loading, parked, wgen,
                   running, queue, repo_vars, caller_vars, comp_vars, hist_vars>>

-----------------------------------------------------------------------------
(* Deaths                                                                  *)

\* The store's supervisor starts it again (application.ex start_tree/0,
\* `:rest_for_one`; every_boot_children/2): init/1
\* (conversation_store.ex:280-288) starts with no conversation, no version,
\* no checkpoint, no parked request, and an identity of its own (:295),
\* which `gen` stands for. Its mailbox is gone; the callers whose requests
\* it parked have their calls exit, a compaction's among them, which ends
\* writing nothing.
Restart ==
    /\ gen' = gen + 1
    /\ cached' = FALSE /\ cache' = {} /\ version' = 0
    /\ storeCkpt' = NoCkpt /\ misordered' = FALSE
    /\ loading' = FALSE /\ parked' = <<>> /\ inbox' = <<>>
    /\ cphase' = IF cphase \in {"asked", "replacing"} THEN "idle" ELSE cphase

\* What a store's death leaves of the conversation's queue: the writer's
\* queue is not the store's (QueueInWriter). Without it, the code before
\* STORE-1's fix, the queued steps were in the store's state and are lost,
\* while the running step's task runs on.
QueueOnStoreDeath ==
    IF QueueInWriter THEN UNCHANGED <<running, queue, down>>
    ELSE /\ running' = 0 /\ queue' = <<>> /\ down' = FALSE

\* The store dies at any step: a raise in one of its callbacks, or the
\* crash of Prompt.TemplateReconciler, the one live child between Repo and
\* the store (HomeSeeder's start_link answers :ignore), which
\* `:rest_for_one` carries to it. The tasks' requests stay in the Repo's
\* queue.
StoreDies ==
    /\ StoreCanDie /\ repoUp /\ gen <= MaxRestarts
    /\ Restart /\ QueueOnStoreDeath
    /\ UNCHANGED <<wgen, task_vars, repo_vars, caller_vars, compactions, snap, snapV, snapN,
                   snapGen, snapPrior, compacted, sumStamp, covers, hist_vars>>

\* Repo dies (a raise inside it, such as Exqlite's on a bind it refuses), or
\* a sibling between the writer and it crashes. `:rest_for_one` stops
\* every child after it, the store among them, and only then starts Repo
\* again (RepoReturns); the writer, an earlier child, stays. Every task's
\* call in the dead Repo exits: a write's is caught (safe_insert_message/2
\* and its twins, history_writer.ex:307-326), which spends that attempt,
\* and the task sleeps before its retry (:376-418); a load's ends the
\* load, whose store has died. What the dead Repo had committed stays in
\* the database. From here no Repo runs: a retry, and a queued step's
\* first attempt, find none and wait for it (WaitsForRepo). The store ends
\* here too, in the same step (its last moments are not modelled), and the
\* next one, which `gen` already names, takes its first call only once
\* the Repo is back.
RepoDies ==
    /\ RepoCanCrash /\ repoUp /\ gen <= MaxRestarts
    /\ repoUp' = FALSE
    /\ Restart
    /\ LET loads == {o \in inflight : o.kind = "load"}
           writes == inflight \ loads
       IN /\ inflight' = writes
          /\ waiting' = {o.id : o \in writes}
          /\ IF QueueInWriter
                THEN /\ down' = (down \/ (OneAtATime /\ \E o \in loads : Mine(o)))
                     /\ UNCHANGED <<running, queue>>
                ELSE /\ running' = 0 /\ queue' = <<>> /\ down' = FALSE
    /\ UNCHANGED <<wgen, rows, ckpts, caller_vars, compactions, snap, snapV, snapN, snapGen,
                   snapPrior, compacted, sumStamp, covers, hist_vars>>

\* The tree has stopped the children after the Repo and starts it again
\* (application.ex start_tree/0, `:rest_for_one`), and the store after it.
\* A step that waited for it finds it at its next look (wait_for_repo/2,
\* history_writer.ex:247-250) and runs.
RepoReturns ==
    /\ ~repoUp
    /\ repoUp' = TRUE
    /\ UNCHANGED <<store_vars, writer_vars, task_vars, rows, ckpts, caller_vars, comp_vars,
                   hist_vars>>

\* Without NoRepoCallInStore, the code before STORE-4's fix: a caller's
\* add_message reaches the store while the Repo is busy past its bound, and
\* the store asks it whether storage is on in its own callback
\* (configured_repo/1 then, through Repo.enabled_server/1) -> enabled?/1, a
\* GenServer.call with the 5 s default whose timeout exit nothing there
\* caught. The store's callback exits, the store
\* with it and every child after it, and the caller's call is not
\* answered. With it the store asks the Repo nothing, and a Repo past its
\* bound reaches only the steps' tasks (Retry, Fail) and their callers.
StallExit ==
    /\ RepoCanStall /\ ~NoRepoCallInStore /\ repoUp /\ gen <= MaxRestarts /\ asked < MaxAppends
    /\ Restart /\ QueueOnStoreDeath
    /\ stallEnded' = TRUE
    /\ UNCHANGED <<wgen, task_vars, repo_vars, caller_vars, compactions, snap, snapV, snapN,
                   snapGen, snapPrior, compacted, sumStamp, covers, logical, preClear, erased,
                   unreadErased, acrossAccepted, oldReplaceErased, replaceLanded, ckptErased,
                   coldWrite, staleRefused, forgot>>

\* The writer dies (its supervisor, start_link/1, history_writer.ex:84-94,
\* ends the writer and its task supervisor together and passes it up), and
\* `:rest_for_one` restarts it, the Repo and the store after it. Its queue
\* is lost, with the store's cache that held what it described. With
\* TasksEndWithWriter its tasks end with it, and a request the dead Repo
\* held dies with the Repo, so none lands after the restart. Without it, as
\* when the tasks ran under FermixCore.TaskSupervisor, a write's task runs
\* on: its call exits with the Repo and it retries later; a load's ends.
\* The restart is one step here: nothing of the dead writer's waits for
\* the Repo across it.
WriterDies ==
    /\ WriterCanDie /\ gen <= MaxRestarts
    /\ repoUp' = TRUE
    /\ Restart
    /\ wgen' = wgen + 1 /\ running' = 0 /\ queue' = <<>> /\ down' = FALSE
    /\ IF TasksEndWithWriter
          THEN /\ inflight' = {} /\ waiting' = {}
          ELSE LET writes == {o \in inflight : o.kind # "load"}
               IN /\ inflight' = writes /\ waiting' = {o.id : o \in writes}
    /\ UNCHANGED <<rows, ckpts, caller_vars, compactions, snap, snapV, snapN, snapGen,
                   snapPrior, compacted, sumStamp, covers, hist_vars>>

-----------------------------------------------------------------------------

\* Every caller made its calls, every compaction ended, no step is running
\* or queued, and nothing waits in the store's mailbox or behind a load.
Done ==
    /\ asked = MaxAppends /\ clears = MaxClears
    /\ CompactorRuns => (cphase = "idle" /\ compactions = MaxCompactions)
    /\ inflight = {} /\ queue = <<>> /\ ~down
    /\ inbox = <<>> /\ ~loading /\ parked = <<>>

Terminated == Done /\ UNCHANGED vars

Next ==
    \/ AddMessage \/ Clear \/ Read
    \/ Snapshot \/ Summarize \/ Replace
    \/ ServeParked \/ HandleInbox \/ HandleDown
    \/ \E i \in 1..MaxOps : Retry(i) \/ LandWrite(i) \/ LandLoad(i) \/ Fail(i)
    \/ StoreDies \/ RepoDies \/ RepoReturns \/ StallExit \/ WriterDies
    \/ Terminated

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* PROPERTIES *)

\* Nothing is on its way: no step running or queued in any writer, a dead
\* one's task included, nothing in the store's mailbox, no request waiting.
Quiet == inflight = {} /\ queue = <<>> /\ inbox = <<>> /\ ~loading /\ parked = <<>>

\* With every write drained, a reload gives what the cache held: the rows a
\* cold load would read are the store's cache ("its next request loads what the
\* database holds", the store's forgetting, conversation_store.ex:381-389).
DrainedReloadIsCache == (Quiet /\ cached) => rows = cache

\* "the database ends as the calls describe" (enqueue_durable/3's comment,
\* conversation_store.ex:948-953): once every write has drained, the rows
\* are the history the calls the store took describe.
DatabaseEndsAsCallsDescribe == Quiet => rows = logical

\* A cleared conversation stays cleared, across a restart too: no store
\* holds, as itself or in a summary, a turn from before the clear (cleared
\* conversations are "loaded and empty, not absent", :517-519; a
\* checkpoint row beside a history that "holds no summary and was read
\* whole" is "no prior", :790-792), and once the writes have drained no row
\* holds one for a restart's cold read.
ClearedStaysCleared ==
    /\ Content(cache) \cap preClear = {}
    /\ Quiet => Content(rows) \cap preClear = {}

\* A clear shows only what landed: once the writes have drained, the store
\* holds a turn from before the clear exactly where the rows do, so a clear
\* whose delete failed for good is visibly undone ("memory is ahead of the
\* database", the forgetting, conversation_store.ex:381-389).
ClearShowsWhatLanded ==
    (Quiet /\ cached) => Content(cache) \cap preClear = Content(rows) \cap preClear

\* A replace that carries an old version erases no later append: no
\* compaction drops, from the cache or from the rows, a turn appended
\* after it read (commit_compacted_history/5: "a stale compaction is never
\* committed", turn_runner.ex:1978-1982).
ReplaceErasesNoLaterAppend == ~erased

\* A replace an earlier store queued erases no turn a later store took:
\* "a store's first read of a conversation comes after every write an
\* earlier store queued for it" (Memory.HistoryWriter's moduledoc), and the
\* later store's own steps come after that read.
OldReplaceErasesNoNewAppend == ~oldReplaceErased

\* "A compaction replaces exactly the history it read"
\* (commit_compacted_history/5's comment, turn_runner.ex:1978): its write
\* deletes no row older than its snapshot that the snapshot did not hold.
ReplaceDeletesOnlyWhatItRead == ~unreadErased

\* "so no other start of the store accepts it" (the version's type,
\* conversation_store.ex:37-40): a replace is accepted only by the store
\* whose version it read, since no other store can tell whether the history
\* changed since.
ReplaceAcceptedByItsStore == ~acrossAccepted

\* "a replace rewrites only its chat messages, so an earlier compaction's
\* checkpoint survives it beside the one the replace commits"
\* (conversation_store.ex:979-982): no replace deletes a checkpoint row.
CheckpointsSurviveReplace == ~ckptErased

\* "A cleared conversation keeps no checkpoint for the next one to inherit"
\* (Repo.delete_messages/2's doc): once the writes have drained, no
\* checkpoint row covers what was made before the clear.
ClearLeavesNoCheckpoint == Quiet => \A c \in ckpts : CkptCovers(c) \cap preClear = {}

\* "the kept turns are a suffix of the history, each newer than every turn
\* the summary covers" (split_for_compaction/2's comment, compactor.ex:
\* 226-229): once the writes have drained, the rows in created_at order
\* begin with the summary, so a reload by stamp puts it first.
SummaryLeadsRows ==
    Quiet => \A s \in rows \cap Summaries, t \in rows \cap Turns : StampOf(s) < StampOf(t)

\* "The load puts them back as the cache had them: the summaries first"
\* (summaries_first/1's comment, conversation_store.ex:1044-1050): the
\* history a cold load gives the store leads with its summary.
SummaryLeadsReload == ~misordered

\* "One that holds no summary and was cut at the read's bound may have its
\* summary among the older rows the read left, so the row is its prior"
\* (load_checkpoint/3's comment, conversation_store.ex:793-794): what the
\* conversation's stored checkpoint covers stays within the store's reach,
\* in its history's summary or in the checkpoint it hands the next
\* compaction, until a clear. Claimed where the stored checkpoint is the
\* stored history's own (StoredLeftBehind: its summary row is stored).
PriorSurvivesLoad ==
    (cached /\ Ancient \notin preClear) =>
        Ancient \in Content(cache) \cup CkptCovers(storeCkpt)

\* "Its reads all come from one snapshot" (the compactor's
\* moduledoc): every turn made since the last clear is in the store's
\* history, as itself or in its summary; none is dropped from both.
HistoryCovered == cached => (MadeTurns \ preClear) \subseteq Content(cache)

\* "The store never calls the Repo" (ConversationStore's moduledoc): a Repo
\* busy past its bound ends the call that waits on it, never the store and
\* every child after it.
StoreSurvivesSlowRepo == ~stallEnded

\* Witnesses: each defined as "the scenario never happens".
Witness_ColdWrite == ~coldWrite
Witness_ClearBehindWrite ==
    ~((\E w \in inflight : w.kind = "insert") /\ (\E i \in DOMAIN queue : queue[i].kind = "delete"))
Witness_StaleReplaceRefused == ~staleRefused
Witness_AppendBehindReplace ==
    ~((\E w \in inflight : w.kind = "replace") /\ (\E i \in DOMAIN queue : queue[i].kind = "insert"))
Witness_CheckpointBesideReplace == ~(replaceLanded /\ ckpts \cap (1..MaxCompactions) # {})
Witness_RequestsWaitForLoad == ~(loading /\ Len(parked) >= 2)
Witness_LoadBehindEarlierStore ==
    ~(\E j \in DOMAIN queue :
         queue[j].kind = "load" /\ \E o \in inflight : o.kind # "load" /\ o.gen < queue[j].gen)
Witness_ForgottenAndLoaded == ~(forgot /\ cached /\ cache # {})
Witness_StepWaitsForRepo == ~(~repoUp /\ inflight # {} /\ queue # <<>>)

=============================================================================
