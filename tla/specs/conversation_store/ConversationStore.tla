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
(* writer can die, and its tasks end with it. After the Repo's death the   *)
(* store still runs until the tree stops it, and takes what reaches it,    *)
(* handing each write to the writer, which waits for the Repo.             *)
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
(*    the writer's task runs (read_stored_history/1: every chat row of the *)
(*    conversation, the summaries first, and the newest checkpoint row for *)
(*    a history that begins with a summary); the version, which names the  *)
(*    start of the store that gave it out; the latest checkpoint the store *)
(*    keeps, set to what an accepted replace carries; the hand-off of every *)
(*    write and load to the writer, whether the Repo runs or not           *)
(*    (enqueue_durable/3, needs_load?/3); what a clear and a replace       *)
(*    delete (history_selector/4).                                         *)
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
(*    insert_message/2, get_messages/2 (the newest `limit`, or every row   *)
(*    with `:infinity`), delete_messages/2 (every row of the               *)
(*    conversation), replace_messages/4 (one BEGIN IMMEDIATE over the chat *)
(*    rows, with the compaction's checkpoint row and revision).            *)
(*  - Memory.Compactor (compactor.ex): split_for_compaction/2 (the newest  *)
(*    whole exchanges that fit a small tail are kept, everything older is  *)
(*    to be summarized), split_for_summary_call/3 (one summary call takes  *)
(*    the oldest exchanges of that which fit, and the rest is kept, so what*)
(*    a compaction keeps is a suffix, and while its call left turns its    *)
(*    result says more remains, `more?`), create_summary/3 on the prior its*)
(*    caller hands it, and checkpoint_for/6, which makes the checkpoint as *)
(*    data.                                                                *)
(*  - For a private Code answer the assistant row is a privacy marker.    *)
(*    Its position and revision follow the ordinary append rule. The     *)
(*    answer itself never enters the store or a checkpoint.             *)
(*  - The callers: TurnRunner (persist_user_message/4, commit/4 and        *)
(*    commit_turn/4, which the Queue's deliver_response calls after the    *)
(*    reply is delivered; the auto-compactions and                         *)
(*    commit_compacted_history/5), the `/compact` and `/new` commands,     *)
(*    which the gateway dispatches at ingress, beside the conversation's   *)
(*    running turn. A compaction that says more remains is run again, a   *)
(*    pass on a new snapshot, forced since what was left for it may be     *)
(*    within the budget, up to Compactor.max_passes/0 for one request:     *)
(*    here each pass is one compaction, one after another.                 *)
(*  - FermixCore.Application: start_tree/0 (`:rest_for_one`) and           *)
(*    every_boot_children/3, where the writer comes right after            *)
(*    FermixCore.TaskSupervisor and before Repo, and Repo before           *)
(*    ConversationStore, which conversation_store_child/1 starts with the  *)
(*    time its steps wait for the Repo, or with no Repo when memory is     *)
(*    turned off or the tree starts none (starts_repo?/1).                 *)
(*                                                                         *)
(* Not modelled:                                                           *)
(*  - a voice call's window task (M119): TurnRunner stores its request     *)
(*    through persist_user_message/4 and its reply through                 *)
(*    commit_window_control/3, one add_message each                        *)
(*    (turn_runner.ex:147-161, :290-297), and runs no compaction, so it is *)
(*    two of the appends here;                                             *)
(*  - other conversations: the store keys the cache, the version, the      *)
(*    checkpoint and the parked requests by conversation, the writer its   *)
(*    queues, and a store's or a writer's death drops every                *)
(*    conversation's alike;                                                *)
(*  - a store with no Repo (`repo: nil`: Voice.Bridge's private store, and *)
(*    the application's with memory turned off or in a tree that starts no *)
(*    Repo, a device's, which conversation_store_child/1 decides once): it *)
(*    hands the writer no step and no load (needs_load?/3,                 *)
(*    conversation_store.ex:422-425; enqueue_persist_message/6 and its     *)
(*    twins, :857-896), and the change is in memory alone;                 *)
(*  - a load the Repo's death ends while its store still runs: its         *)
(*    requests fail in their callers; here the load stays on its way and   *)
(*    its requests wait until the tree stops the store, which serves none  *)
(*    of them either way;                                                  *)
(*  - a load that waits for the Repo past its bound: it fails like any     *)
(*    other load, and its store, which the tree stopped meanwhile, is not  *)
(*    there to be told;                                                    *)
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
(*  - token sizes and where an exchange ends (a compaction keeps and      *)
(*    summarizes whole exchanges): which turns it keeps is chosen freely, a*)
(*    suffix with KeepsSuffix and any set holding the newest turn without  *)
(*    it, so a pass that keeps more than fits, the older turns its one     *)
(*    summary call could not take, is one of those choices; and the       *)
(*    caller's loop of passes, which is two compactions one after          *)
(*    another, each on what the one before committed;                      *)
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
(* restarts it brings, or, for the Repo's death, the store's stop that     *)
(* follows it and the Repo's return, steps of their own. The store serves  *)
(* its parked requests in one callback, taken                              *)
(* here one request at a time with nothing else of the store's in between  *)
(* (Serving), while the writer and its tasks go on.                        *)
(***************************************************************************)

\* SOURCE: apps/fermix_core/lib/fermix_core/memory/conversation_store.ex @ edab344519da
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/history_writer.ex @ 2687df2fcb76
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/compactor.ex @ b0d375656fe2
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/repo.ex#enabled?,insert_message,get_messages,delete_messages,replace_messages,call,with_connection,insert_message_row,fetch_messages,fetch_limit,delete_message_rows,replace_message_rows_tx,execute_message_insert,message_fetch_where_clause,normalize_message_fetch_selector,required_message_selector,optional_message_fetch_filters,replace_message_rows_in_tx,normalize_message_checkpoint,insert_message_checkpoint,insert_message_rows,delete_message_rows_of_kind,finish_message_replace,rollback_message_replace,commit_resource_revision_in_tx,normalize_message_attrs,timestamp_string @ 1375f256a415
\* SOURCE: apps/fermix_core/lib/fermix_core/timeouts.ex#@repo_call_ms,repo_call,@repo_return_ms,repo_return @ 75c498dd54de
\* SOURCE: apps/fermix_core/lib/fermix_core/providers/failover.ex#run_chain @ affc47d871d6
\* SOURCE: apps/fermix_core/lib/fermix_core/agents/turn_runner.ex#commit,commit_owner_turn,commit_window_control,commit_turn,run_owner_turn,run_window_control,run_message_loop,persist_user_message,maybe_preflight_auto_compact,preflight_auto_compact_now,preflight_compact_if_over_threshold,compact_preflight_history,maybe_auto_compact,maybe_auto_compact_now,compact_when_over_threshold,conversation_history,run_auto_compaction,compaction_passes,next_compaction_pass,compact_new_snapshot,compaction_pass,compaction_attempt,compaction_context,commit_compacted_history,compacted_history_committed @ 213d9c2d54e2
\* SOURCE: apps/fermix_core/lib/fermix_core/application.ex#start_tree,every_boot_children,conversation_store_child,starts_repo? @ e0d292719e65
\* SOURCE: apps/fermix_channels/lib/fermix_channels/gateway.ex#run_commands_or_deliver,run_commands @ f1c1639cf348
\* SOURCE: apps/fermix_channels/lib/fermix_channels/gateway/commands.ex#dispatch,do_dispatch,run_command @ c645009dca95
\* SOURCE: apps/fermix_channels/lib/fermix_channels/gateway/queue.ex#deliver_response @ 8a32daa1b295
\* SOURCE: apps/fermix_channels/lib/fermix_channels/gateway/commands/compact.ex#execute,snapshot,compaction_passes,next_pass,compaction_pass,run_compaction,handle_result,compaction_context @ fe64619afec6
\* SOURCE: apps/fermix_channels/lib/fermix_channels/gateway/commands/new.ex @ 5c024380ad69

EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    StoredRows,       \* turns stored before the store starts (a bound)
    MaxAppends,       \* turns the callers append (a bound)
    MaxClears,        \* clears (`/new`) in all (a bound)
    MaxRestarts,      \* store restarts in all, whatever caused them (a bound)
    MaxCompactions,   \* compactions in all, one after another (a bound)
    \* Environment switches: what may happen.
    StoreCanDie,      \* the store dies at any step (a raise in one of its
                      \* callbacks, or the crash of Prompt.TemplateReconciler,
                      \* the one live child between Repo and the store) and
                      \* its supervisor starts a new one
    RepoCanCrash,     \* Repo dies, or a sibling between the writer and it
                      \* crashes, and `:rest_for_one` stops every later child,
                      \* the store last, and only then starts Repo again, and
                      \* the store after it: every task's call in the dead
                      \* Repo exits, no Repo runs until it is back, and the
                      \* store answers until the tree stops it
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
                      \* first (needs_load?/3, conversation_store.ex:422-425,
                      \* from handle_call/3, :360); FALSE writes to an empty
                      \* entry
    QueueInWriter,    \* the queue of steps lives in the writer, which starts
                      \* before the store and outlives it
                      \* (Memory.HistoryWriter; enqueue_durable/3,
                      \* conversation_store.ex:942-945); FALSE keeps it in the
                      \* store, whose death loses it, the code before
                      \* STORE-1's fix
    HandsEveryWrite,  \* a store with a Repo hands every write, and the load
                      \* its request needs, to the writer whether the Repo
                      \* runs at that moment or not (enqueue_durable/3,
                      \* :942-945; needs_load?/3, :422-425), so what it takes
                      \* after the Repo's death and before its own stop waits
                      \* for the Repo with the rest; FALSE hands it nothing
                      \* while its Repo is not running and serves from memory
                      \* alone, as the code did while the store asked the
                      \* process registry for its Repo (repo_running?/1)
    LoadBehindSteps,  \* a cold load is a step in the conversation's queue,
                      \* behind every step queued before it, an earlier
                      \* store's included, and the request that needs it
                      \* waits for it (request_load/3, :431-442; park/3,
                      \* :444-445); FALSE loads in the store's own callback,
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
                      \* conversation_store.ex:392-402; forget/2, :409-416);
                      \* FALSE keeps the cache ahead of the rows, the code
                      \* before STORE-3's and STORE-5's fix
    VersionCheck,     \* a replace carrying a version other than the
                      \* conversation's is refused (stale_history?/3,
                      \* :831-837, at :528); FALSE accepts every replace
    ReplaceKeepsCheckpoint,
                      \* a replace deletes only the conversation's chat
                      \* messages (history_selector(:replace, ...), :969-970,
                      \* into Repo.replace_messages/4); FALSE deletes every
                      \* row of the conversation, the code before c75ee1097
    VersionNamesStore,
                      \* a version names the start of the store that gave it
                      \* out (init/1, :297; history_version/2, :840), and the
                      \* check compares the whole value (:835-837); FALSE
                      \* compares the count alone, the code before STORE-6's
                      \* fix
    CheckpointInReplace,
                      \* a compaction's checkpoint commits in the replace's
                      \* one transaction (Compactor.checkpoint_for/6 makes it
                      \* as data; history_operation_context/5, :920-932,
                      \* carries it into Repo.replace_messages/4); FALSE has
                      \* the compactor insert it into the Repo before the
                      \* replace, the code before STORE-7's fix
    PriorFromSnapshot,
                      \* a compaction's prior is the latest checkpoint the
                      \* store keeps (accept_checkpoint/3, :817-820; the cold
                      \* load's load_checkpoint/3, :784-790), handed over in
                      \* the snapshot (:556-562); FALSE has the compactor read
                      \* the newest checkpoint row from the Repo itself, as
                      \* the code before STORE-7's fix did
    KeepsSuffix,      \* a compaction keeps the newest exchanges that fit
                      \* its tail and summarizes everything older
                      \* (split_for_compaction/2, compactor.ex:356-375),
                      \* and of those its one summary call takes the oldest
                      \* (split_for_summary_call/3, :216-226), so what it
                      \* keeps is a suffix; FALSE keeps any older turn that
                      \* fits after one that did not, the code before
                      \* STORE-9's fix
    LoadOrdersSummaries,
                      \* a cold load puts the summaries ahead of the turns,
                      \* everything else in its order (summaries_first/1,
                      \* conversation_store.ex:1020-1023); FALSE returns the
                      \* rows in stamp order, the code before STORE-9's fix
    CheckpointNeedsSummary,
                      \* a cold load takes the newest checkpoint row as the
                      \* conversation's only for a history that begins with
                      \* a summary (load_checkpoint/3, :784-790); FALSE takes
                      \* it whatever the history holds, as the compactor's
                      \* own read did before STORE-7's fix
    ReadsWhole        \* a cold load reads every chat row of the conversation
                      \* (load_messages_from_repo/2, :999-1011, with `limit:
                      \* :infinity`; Repo fetch_messages/3 and fetch_limit/1);
                      \* FALSE reads the newest alone, as the read of the
                      \* newest 1,000 did before STORE-8's fix

ASSUME StoredRows \in Nat \ {0} /\ MaxAppends \in Nat /\ MaxClears \in Nat
ASSUME MaxRestarts \in Nat /\ MaxCompactions \in Nat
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
    \* the Repo, and the tree
    rows,             \* the conversation's chat_message rows
    ckpts,            \* its checkpoint_summary rows, by checkpoint id
    repoUp,           \* the Repo runs; FALSE from its death until it is back
    storeUp,          \* a store runs: FALSE from the tree's stop of the store
                      \* after the Repo's death until the Repo is back, which
                      \* the store follows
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
repo_vars == <<rows, ckpts, repoUp, storeUp>>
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
    /\ rows \subseteq Tokens /\ ckpts \subseteq CkptIds /\ repoUp \in BOOLEAN /\ storeUp \in BOOLEAN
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
    /\ rows = InitialRows /\ ckpts = {Earlier} /\ repoUp = TRUE /\ storeUp = TRUE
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
\* (read_checkpoint/2, conversation_store.ex:792-798) or, with
\* PriorFromSnapshot off, the compactor's own read did.
LatestCkpt == IF ckpts = {} THEN NoCkpt ELSE Max(ckpts)

\* The turns the store has taken so far.
MadeTurns == 0..(StoredRows + appended - 1)

\* The turns taken after the snapshot of `n` turns, and every turn taken
\* before it.
LaterThan(n) == {Msg(k) : k \in (n + 1)..appended}
BeforeOf(n) == 0..(StoredRows + n - 1)
Later == LaterThan(snapN)

\* What a cold load reads of the rows: every one (fetch_messages/3 with no
\* LIMIT, ORDER BY created_at DESC, id DESC). Without ReadsWhole, the
\* newest alone by stamp: the code's newest 1,000 at this scale, fewer than
\* a conversation of two rows holds.
Loaded(r) ==
    IF ReadsWhole THEN r
    ELSE {t \in r : \A u \in r : StampOf(u) <= StampOf(t)}

\* The history a load gives begins with a summary: whenever it holds one
\* with LoadOrdersSummaries, and when one is its oldest by stamp without it.
BeginsWithSummary(h) ==
    \E s \in h \cap Summaries :
        LoadOrdersSummaries \/ \A t \in h \cap Turns : StampOf(s) < StampOf(t)

\* The checkpoint a cold load of the rows hands the store with the history
\* `h` it loaded (load_checkpoint/3, :784-790): the newest checkpoint row
\* when `h` begins with a summary, and none when it holds no summary,
\* whatever checkpoint rows are (without CheckpointNeedsSummary, the
\* newest).
LoadedCkpt(h) ==
    IF BeginsWithSummary(h) THEN LatestCkpt
    ELSE IF CheckpointNeedsSummary THEN NoCkpt ELSE LatestCkpt

\* A load that leaves a turn ahead of the summary it read.
Misordered(h) ==
    /\ ~LoadOrdersSummaries
    /\ \E s \in h \cap Summaries, t \in h \cap Turns : StampOf(t) < StampOf(s)

\* What a load of the rows as they are now answers: the history it read
\* (read_stored_history/1, :758-760, and read_stored_history_from/2,
\* :762-769), which is nothing when no row is stored (:764).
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
\* conversation_store.ex:942-945, or request_load/3, :431-442, into the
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

\* The store hands a write to the writer whether its Repo runs or not
\* (enqueue_durable/3, :942-945): after the Repo's death and before the
\* tree stops the store, the write waits for the Repo with the rest.
\* Without HandsEveryWrite it hands nothing while its Repo is not running,
\* and the write is in memory alone, lost with the store.
Hand(op) ==
    IF HandsEveryWrite \/ repoUp THEN Enqueue(op) ELSE UNCHANGED <<inflight, running, queue>>

-----------------------------------------------------------------------------
(* The store: what serving a request does                                  *)

\* serve/2 for add_message (conversation_store.ex:495-497), and for
\* append_stopped_marker when it marks (:502-510), on the history `c`:
\* append_and_persist/5 (:564-578) puts the turn in the cache and hands its
\* insert to the writer (enqueue_persist_message/6, :860-872), and the
\* version is bumped (:842-843). The caller has its :ok before the Repo
\* sees the row. Callers: TurnRunner's persist_user_message/4
\* (turn_runner.ex:1663-1678) and commit_turn/4 (:233), an open loop's
\* check-in, a heal run's notice, the Queue's stopped marker.
ServeAdd(c, k, mis) ==
    LET m == Msg(appended + 1) IN
    /\ cached' = TRUE /\ cache' = c \cup {m}
    /\ storeCkpt' = k /\ misordered' = mis
    /\ version' = version + 1
    /\ logical' = logical \cup {m}
    /\ appended' = appended + 1
    /\ nextOp' = nextOp + 1
    /\ Hand(NewOp("insert", {m}))
    /\ UNCHANGED <<cphase, snap, snapV, snapN, snapGen, snapPrior, preClear, erased,
                   acrossAccepted, staleRefused>>

\* serve/2 for clear (conversation_store.ex:512-525), from `/new`
\* (Commands.New.execute/3, new.ex:23-30), which the gateway runs at ingress
\* (Gateway.run_commands/5 -> Commands.dispatch/3), beside the
\* conversation's running turn: the conversation is loaded and empty, not
\* absent (:518), the version is bumped, the store's checkpoint is dropped
\* (:520), and the delete goes to the writer (enqueue_delete_history/2,
\* :876-878). Everything made so far is now from before the clear.
ServeClear ==
    /\ cached' = TRUE /\ cache' = {}
    /\ version' = version + 1
    /\ storeCkpt' = NoCkpt /\ misordered' = FALSE
    /\ logical' = {}
    /\ preClear' = MadeTurns \cup {Ancient}
    /\ nextOp' = nextOp + 1
    /\ Hand(NewOp("delete", {}))
    /\ UNCHANGED <<appended, cphase, snap, snapV, snapN, snapGen, snapPrior, erased,
                   acrossAccepted, staleRefused>>

\* serve/2 for get_history_snapshot (conversation_store.ex:550-554;
\* snapshot/3, :556-562): the history, its version (history_version/2,
\* :840) and the latest checkpoint the store keeps, its prior. The readers:
\* TurnRunner's preflight (run_message_loop, turn_runner.ex:592-597;
\* maybe_preflight_auto_compact/3) and post-delivery compaction (commit/4
\* -> commit_turn/4 -> maybe_auto_compact/4 -> compact_when_over_threshold/4
\* -> conversation_history/2, :1931-1953), which the Queue runs in the
\* turn's task after delivering the reply (deliver_response/3), and
\* `/compact` (snapshot/1, compact.ex:62-66); and each pass after a
\* request's first (TurnRunner compact_new_snapshot/3, :2002-2007;
\* Commands.Compact next_pass/3, compact.ex:84-92). The compactor drops a
\* summary from the history it is given (compact_older/3,
\* compactor.ex:129-159); with fewer than two turns there is nothing older
\* than the newest to summarize (:135-136), and the compaction ends. The
\* code keeps whole exchanges, so the suffixes it can keep are among the
\* ones the model chooses from.
ServeSnapshot(isC, c, k, mis) ==
    /\ cached' = isC /\ cache' = c /\ storeCkpt' = k /\ misordered' = mis
    /\ snap' = c /\ snapPrior' = k /\ snapV' = version /\ snapN' = appended /\ snapGen' = gen
    /\ cphase' = IF Cardinality(c \cap Turns) >= 2 THEN "snapped" ELSE "idle"
    /\ UNCHANGED <<version, inflight, running, queue, appended, nextOp, logical, preClear,
                   erased, acrossAccepted, staleRefused>>

\* serve/2 for replace_history (conversation_store.ex:527-544), with the
\* snapshot's version and the compaction's checkpoint
\* (commit_compacted_history/5, turn_runner.ex:2147-2166;
\* Commands.Compact.handle_result/2, compact.ex:140-159): refused as stale
\* when the version differs (stale_history?/3, :831-837), with nothing
\* written, which ends a request's passes; otherwise the cache becomes the
\* compacted history, the version is bumped, the store's checkpoint becomes
\* the one the replace carries, none included (accept_checkpoint/3,
\* :817-820), and the replace goes to the writer (enqueue_replace_history/4,
\* :882-896). It reads no history.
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
               /\ Hand([NewOp("replace", compacted) EXCEPT
                             !.ckpt = IF CheckpointInReplace THEN compactions ELSE NoCkpt,
                             !.read = snap, !.readN = snapN])
               /\ UNCHANGED staleRefused
    /\ UNCHANGED <<appended, snap, snapV, snapN, snapGen, snapPrior, preClear>>

\* serve/2 for get_history (conversation_store.ex:546-548): it reads the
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
\* conversation_store.ex:422-425), and without LoadFirst a write takes the
\* empty entry.
NeedsLoad(kind) ==
    CASE kind = "add" -> LoadFirst
      [] kind \in {"snapshot", "read"} -> TRUE
      [] OTHER -> FALSE

\* The store asks for that load whether its Repo runs or not; without
\* HandsEveryWrite, it asks for none while its Repo is not running.
NeedsLoadNow(kind) == NeedsLoad(kind) /\ (HandsEveryWrite \/ repoUp)

\* A compaction whose snapshot or replace waits for a load.
WaitingPhase(kind) ==
    CASE kind = "snapshot" -> "asked"
      [] kind = "replace" -> "replacing"
      [] OTHER -> cphase

\* The store serves its parked requests in one callback, with nothing else
\* of its own in between.
Serving == ~loading /\ parked # <<>>

\* handle_call/3 (conversation_store.ex:355-363) takes the request `kind`:
\* behind a load on its way it waits (park/3, :444-445, at :359); one that
\* needs the history of a conversation not in memory asks the writer for
\* its load, behind every step queued for the conversation, and waits for
\* it (request_load/3, :431-442, at :360); any other is served now (:361).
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
    \/ /\ ~loading /\ ~cached /\ NeedsLoadNow(kind) /\ LoadBehindSteps
       /\ parked' = <<kind>> /\ loading' = TRUE
       /\ cphase' = WaitingPhase(kind)
       /\ nextOp' = nextOp + 1
       /\ Enqueue(NewOp("load", {}))
       /\ UNCHANGED <<cached, cache, version, storeCkpt, misordered, appended, snap, snapV,
                      snapN, snapGen, snapPrior, logical, preClear, erased, acrossAccepted,
                      staleRefused>>
    \/ /\ ~loading /\ ~cached /\ NeedsLoadNow(kind) /\ ~LoadBehindSteps /\ RepoFree /\ repoUp
       /\ LET h == Loaded(rows)
              stored == rows # {}
          IN ServeAs(kind, stored, IF stored THEN h ELSE cache,
                     IF stored THEN LoadedCkpt(h) ELSE storeCkpt,
                     IF stored THEN Misordered(h) ELSE misordered)
       /\ UNCHANGED <<loading, parked>>
    \/ /\ ~loading /\ (cached \/ ~NeedsLoadNow(kind))
       /\ ServeAs(kind, cached, cache, storeCkpt, misordered)
       /\ UNCHANGED <<loading, parked>>

-----------------------------------------------------------------------------
(* The callers' requests. They reach the store while it runs, the moments *)
(* after its Repo died included; none reaches one between the tree's stop *)
(* of the store and the Repo's return, which the next store follows (a    *)
(* call exits `:noproc`).                                                  *)

\* add_message/4, or append_stopped_marker/3 when it marks.
AddMessage ==
    /\ storeUp /\ asked < MaxAppends /\ ~Serving
    /\ asked' = asked + 1
    /\ coldWrite' = (coldWrite \/ (~cached /\ rows # {}))
    /\ Take("add")
    /\ UNCHANGED <<gen, inbox, wgen, down, waiting, repo_vars, clears, compactions, compacted,
                   sumStamp, covers, unreadErased, oldReplaceErased, replaceLanded, ckptErased,
                   stallEnded, forgot>>

\* clear/2.
Clear ==
    /\ storeUp /\ clears < MaxClears /\ ~Serving
    /\ clears' = clears + 1
    /\ Take("clear")
    /\ UNCHANGED <<gen, inbox, wgen, down, waiting, repo_vars, asked, compactions, compacted,
                   sumStamp, covers, unreadErased, oldReplaceErased, replaceLanded, ckptErased,
                   coldWrite, stallEnded, forgot>>

\* get_history/2 of a conversation not in memory, with rows stored (the
\* readers that miss: TurnRunner, Delivery.FrozenOrigin, Voice.Bridge).
Read ==
    /\ storeUp /\ ~cached /\ ~loading /\ ~Serving /\ rows # {}
    /\ Take("read")
    /\ UNCHANGED <<gen, inbox, wgen, down, waiting, repo_vars, asked, clears, compactions,
                   compacted, sumStamp, covers, unreadErased, oldReplaceErased, replaceLanded,
                   ckptErased, coldWrite, stallEnded, forgot>>

\* A compaction reads: get_history_snapshot/2.
Snapshot ==
    /\ storeUp /\ CompactorRuns /\ cphase = "idle" /\ compactions < MaxCompactions /\ ~Serving
    /\ compactions' = compactions + 1
    /\ Take("snapshot")
    /\ UNCHANGED <<gen, inbox, wgen, down, waiting, repo_vars, asked, clears, compacted,
                   sumStamp, covers, unreadErased, oldReplaceErased, replaceLanded, ckptErased,
                   coldWrite, stallEnded, forgot>>

\* The compaction's summary, one pass of a request: compaction_attempt/4
\* -> Compactor.compact/2 -> split_for_compaction/2 (compactor.ex:356-375)
\* keeps the newest exchanges that fit its tail; create_summary/3
\* (:190-208) takes the oldest of the rest one summary call can take and
\* keeps the others (split_for_summary_call/3, :216-226), so what it keeps
\* is still a suffix, calls the provider on the prior the snapshot handed
\* over (prior_for_route/2, :453-469), and checkpoint_for/6 (:483-497) makes
\* the checkpoint as data. The summary takes the stamp of the last turn it
\* summarizes (put_checkpoint_timestamp/2, :432-435) and covers what it
\* summarized and what its prior covered.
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
    /\ UNCHANGED <<store_vars, writer_vars, task_vars, rows, repoUp, storeUp, caller_vars, compactions,
                   snap,
                   snapV, snapN, snapGen, snapPrior, hist_vars>>

\* replace_history/3 with the snapshot's version and the compaction's
\* checkpoint.
Replace ==
    /\ storeUp /\ cphase = "summarized" /\ ~Serving
    /\ Take("replace")
    /\ UNCHANGED <<gen, inbox, wgen, down, waiting, repo_vars, asked, clears, compactions,
                   compacted, sumStamp, covers, unreadErased, oldReplaceErased, replaceLanded,
                   ckptErased, coldWrite, stallEnded, forgot>>

-----------------------------------------------------------------------------
(* The store's mailbox                                                     *)

\* answer_parked/4 (conversation_store.ex:447-451) serves the requests that
\* waited for the load, in the order they came (serve_parked/2, :466-470),
\* each as one for a conversation in memory, or for one the load found
\* nothing stored for. The read that asked for the load is answered with
\* what it read (serve_loaded/3, :485-491), which differs only for a read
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
\* conversation_store.ex:371-381): the history it read is put in memory,
\* with its checkpoint when it has one (install_history/3, :474-479), and
\* nothing when it read none; the parked requests are served next. A write
\* that failed for good (handle_info/2 for :history_write_failed, :392-402):
\* the store forgets the conversation, its history and its checkpoint, and
\* moves its version on (forget/2, :409-416), so its next request loads what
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
    /\ UNCHANGED <<store_vars, wgen, running, queue, repoUp, storeUp, caller_vars, comp_vars,
                   logical, preClear, acrossAccepted, coldWrite, staleRefused, stallEnded, forgot>>

\* A load's task reads the rows (run/1 for :load, history_writer.ex:
\* 221-236, which asks the storage-on question and waits for a Repo that
\* is not running, as a write does -> ConversationStore
\* read_stored_history/1, conversation_store.ex:758-769: every chat row,
\* through load_messages_from_repo/2, :999-1011, the summaries put first,
\* summaries_first/1, :1020-1023, and for a history that then begins with
\* a summary the newest checkpoint row, load_checkpoint/3, :784-790), and
\* its answer goes to the store that asked.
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
\* `:rest_for_one`; every_boot_children/3): init/1
\* (conversation_store.ex:282-290) starts with no conversation, no version,
\* no checkpoint, no parked request, and an identity of its own (:297),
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
\* every child after it, the store last among them (StoreStops), and only
\* then starts Repo again (RepoReturns); the writer, an earlier child,
\* stays. Every task's call in the dead Repo exits: a write's is caught
\* (safe_insert_message/2 and its twins, history_writer.ex:307-326), which
\* spends that attempt, and the task sleeps before its retry (:376-418); a
\* load's ends the load. What the dead Repo had committed stays in the
\* database. From here no Repo runs: a retry, and a queued step's first
\* attempt, find none and wait for it (WaitsForRepo). The store still runs
\* until the tree stops it, and answers what reaches it, handing each
\* write to the writer (HandsEveryWrite).
RepoDies ==
    /\ RepoCanCrash /\ repoUp /\ gen <= MaxRestarts
    /\ repoUp' = FALSE
    /\ LET loads == {o \in inflight : o.kind = "load"}
           writes == inflight \ loads
       IN /\ inflight' = writes
          /\ waiting' = {o.id : o \in writes}
          /\ down' = (down \/ (OneAtATime /\ \E o \in loads : Mine(o)))
    /\ UNCHANGED <<store_vars, wgen, running, queue, rows, ckpts, storeUp, caller_vars,
                   comp_vars, hist_vars>>

\* The tree stops the store, the last child it stops after the Repo's death
\* before it starts the Repo again (application.ex start_tree/0,
\* `:rest_for_one`). Its supervisor starts the next store after the Repo,
\* which `gen` already names, and that store takes its first call once
\* the Repo is back.
StoreStops ==
    /\ ~repoUp /\ storeUp
    /\ storeUp' = FALSE
    /\ Restart /\ QueueOnStoreDeath
    /\ UNCHANGED <<wgen, task_vars, rows, ckpts, repoUp, caller_vars, compactions, snap, snapV,
                   snapN, snapGen, snapPrior, compacted, sumStamp, covers, hist_vars>>

\* The tree has stopped the children after the Repo and starts it again
\* (application.ex start_tree/0, `:rest_for_one`), and the store after it.
\* A step that waited for it finds it at its next look (wait_for_repo/2,
\* history_writer.ex:247-250) and runs.
RepoReturns ==
    /\ ~repoUp /\ ~storeUp
    /\ repoUp' = TRUE /\ storeUp' = TRUE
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
    /\ repoUp' = TRUE /\ storeUp' = TRUE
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
    \/ StoreDies \/ RepoDies \/ StoreStops \/ RepoReturns \/ StallExit \/ WriterDies
    \/ Terminated

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* PROPERTIES *)

\* Nothing is on its way: no step running or queued in any writer, a dead
\* one's task included, nothing in the store's mailbox, no request waiting.
Quiet == inflight = {} /\ queue = <<>> /\ inbox = <<>> /\ ~loading /\ parked = <<>>

\* With every write drained, a reload gives what the cache held: the rows a
\* cold load would read are the store's cache ("its next request loads what the
\* database holds", the store's forgetting, conversation_store.ex:383-391).
DrainedReloadIsCache == (Quiet /\ cached) => rows = cache

\* "the database ends as the calls describe" (enqueue_durable/3's comment,
\* conversation_store.ex:934-941): once every write has drained, the rows
\* are the history the calls the store took describe.
DatabaseEndsAsCallsDescribe == Quiet => rows = logical

\* A cleared conversation stays cleared, across a restart too: no store
\* holds, as itself or in a summary, a turn from before the clear (cleared
\* conversations are "loaded and empty, not absent", :513-515; a
\* checkpoint row beside a history that "holds no summary" is "no prior",
\* :781-783), and once the writes have drained no row holds one for a
\* restart's cold read.
ClearedStaysCleared ==
    /\ Content(cache) \cap preClear = {}
    /\ Quiet => Content(rows) \cap preClear = {}

\* A clear shows only what landed: once the writes have drained, the store
\* holds a turn from before the clear exactly where the rows do, so a clear
\* whose delete failed for good is visibly undone ("memory is ahead of the
\* database", the forgetting, conversation_store.ex:383-391).
ClearShowsWhatLanded ==
    (Quiet /\ cached) => Content(cache) \cap preClear = Content(rows) \cap preClear

\* A replace that carries an old version erases no later append: no
\* compaction drops, from the cache or from the rows, a turn appended
\* after it read (commit_compacted_history/5: "a stale compaction is never
\* committed", turn_runner.ex:2141-2146).
ReplaceErasesNoLaterAppend == ~erased

\* A replace an earlier store queued erases no turn a later store took:
\* "a store's first read of a conversation comes after every write an
\* earlier store queued for it" (Memory.HistoryWriter's moduledoc), and the
\* later store's own steps come after that read.
OldReplaceErasesNoNewAppend == ~oldReplaceErased

\* "A compaction replaces exactly the history it read"
\* (commit_compacted_history/5's comment, turn_runner.ex:2141): its write
\* deletes no row older than its snapshot that the snapshot did not hold.
ReplaceDeletesOnlyWhatItRead == ~unreadErased

\* "so no other start of the store accepts it" (the version's type,
\* conversation_store.ex:40-43): a replace is accepted only by the store
\* whose version it read, since no other store can tell whether the history
\* changed since.
ReplaceAcceptedByItsStore == ~acrossAccepted

\* "a replace rewrites only its chat messages, so an earlier compaction's
\* checkpoint survives it beside the one the replace commits"
\* (conversation_store.ex:963-966): no replace deletes a checkpoint row.
CheckpointsSurviveReplace == ~ckptErased

\* "A cleared conversation keeps no checkpoint for the next one to inherit"
\* (Repo.delete_messages/2's doc): once the writes have drained, no
\* checkpoint row covers what was made before the clear.
ClearLeavesNoCheckpoint == Quiet => \A c \in ckpts : CkptCovers(c) \cap preClear = {}

\* "the kept turns are a suffix of the history, each newer than every turn
\* the summary covers" (split_for_compaction/2's comment, compactor.ex:
\* 349-355): once the writes have drained, the rows in created_at order
\* begin with the summary, so a reload by stamp puts it first.
SummaryLeadsRows ==
    Quiet => \A s \in rows \cap Summaries, t \in rows \cap Turns : StampOf(s) < StampOf(t)

\* "The load puts them back as the cache had them: the summaries first"
\* (summaries_first/1's comment, conversation_store.ex:1013-1019): the
\* history a cold load gives the store leads with its summary.
SummaryLeadsReload == ~misordered

\* "Its reads all come from one snapshot" (the compactor's
\* moduledoc): every turn made since the last clear is in the store's
\* history, as itself or in its summary; none is dropped from both.
HistoryCovered == cached => (MadeTurns \ preClear) \subseteq Content(cache)

\* "One that begins with a checkpoint summary is that row's"
\* (load_checkpoint/3's comment, conversation_store.ex:776-783): across a
\* load, a restart's included, what the conversation's stored checkpoint
\* covers stays within the store's reach, in its history's summary or in
\* the checkpoint it hands the next compaction, until a clear. Claimed
\* where the stored checkpoint is the stored history's own
\* (StoredLeftBehind: its summary row is stored).
PriorSurvivesLoad ==
    (cached /\ Ancient \notin preClear) =>
        Ancient \in Content(cache) \cup CkptCovers(storeCkpt)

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
\* The second pass of a request: a compaction reads the history the one
\* before it committed, its summary and the turns it kept, with that one's
\* checkpoint as its prior, and turns of it to summarize.
Witness_NextPassOnLast ==
    ~(compactions = 2 /\ cphase = "snapped" /\ snapPrior = 1 /\ Summary(1) \in snap)

=============================================================================
