------------------------ MODULE ConversationStore ------------------------
(***************************************************************************)
(* One conversation's history: the cache in FermixCore.Memory.             *)
(* ConversationStore, the per-conversation version, latest checkpoint and  *)
(* queue of durable writes it keeps, the writer task that runs one write,  *)
(* the rows the Repo has committed, and compactions, one after another,    *)
(* each reading a snapshot (the history, its version and the latest        *)
(* checkpoint, its prior), keeping the newest turns, summarizing the rest  *)
(* and replacing the history with the version it read, the checkpoint      *)
(* committing in the replace's own transaction. The store can die and its  *)
(* supervisor starts a new one with nothing in memory, while a writer the  *)
(* dead store started keeps running: writer tasks live under               *)
(* FermixCore.TaskSupervisor, the second child of the root `:rest_for_one` *)
(* supervisor, which a store restart does not touch.                       *)
(*                                                                         *)
(* The scene: turns stored before the store starts (0..StoredRows-1), with *)
(* the checkpoint an earlier compaction stored beside them (and, with      *)
(* StoredLeftBehind, that compaction's summary row, stamped after a turn   *)
(* it kept; without it the stored turns hold no summary, so a load that    *)
(* reads them all hands over no prior; with StoredCkptOrphaned that        *)
(* checkpoint is one a compaction before STORE-7's fix wrote after a       *)
(* clear, so what it covers was cleared), turns the callers append, a      *)
(* clear (`/new`), and up to MaxCompactions compactions, the i-th writing  *)
(* the summary Summary(i). A turn's stamp (created_at) follows its id; a   *)
(* summary takes the stamp of the last turn it summarizes; a cold read     *)
(* orders rows by stamp. What a summary covers is what it summarized and   *)
(* what its prior covered, so a turn that left the history is either in a  *)
(* summary or lost.                                                        *)
(*                                                                         *)
(* The Repo is one process serving requests in the order they reach it.    *)
(* A writer sends its request as its task starts, and every store callback *)
(* that writes, and every cold load, makes a Repo call of its own; so such *)
(* a step (and, with CheckpointInReplace or PriorFromSnapshot off, the     *)
(* compactor's own Repo call) comes after every writer request sent       *)
(* before it (RepoFree). The exception is a writer between attempts: its   *)
(* call failed or exited (a refused attempt, or the Repo dying under it)   *)
(* and it sleeps before its retry, while later requests go ahead of it     *)
(* (`waiting`).                                                            *)
(*                                                                         *)
(* What it describes:                                                      *)
(*  - ConversationStore (conversation_store.ex): handle_call for           *)
(*    add_message, append_stopped_marker, clear, replace_history,          *)
(*    get_history and get_history_snapshot; ensure_loaded/2 and            *)
(*    load_conversation/3 (the cold load: the newest 1,000 chat rows, the  *)
(*    summaries first, and the newest checkpoint row for a history that    *)
(*    begins with a summary or that the read cut at its bound); the        *)
(*    version, which names the start of the store that gave it out; the    *)
(*    latest checkpoint the store keeps, set to what an accepted replace   *)
(*    carries; the per-conversation order of durable steps; a step's Repo  *)
(*    call and its bounded retry; what a clear and a replace delete        *)
(*    (history_selector/4); configured_repo/1.                             *)
(*  - Memory.Repo (repo.ex): enabled?/1 and enabled_server/1,              *)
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
(*    every_boot_children/2, where FermixCore.TaskSupervisor comes before  *)
(*    Repo, and Repo before ConversationStore.                             *)
(*                                                                         *)
(* Not modelled:                                                           *)
(*  - other conversations: the store keys the cache, the version, the      *)
(*    checkpoint and the queue by conversation, and a store death drops    *)
(*    every conversation's alike;                                          *)
(*  - a durable step whose task cannot be started (start_step/2 logs and   *)
(*    drops it): only while FermixCore.TaskSupervisor is down, which under *)
(*    `:rest_for_one` takes the store down with it;                        *)
(*  - a store with no Repo (`repo: nil`, Voice.Bridge's private store), or *)
(*    a Repo that is disabled or not registered: nothing durable;          *)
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
(*    land in the order they were accepted (one store's do); an earlier    *)
(*    store's replace that lands late (STORE-2) is checked with one        *)
(*    compaction;                                                          *)
(*  - the markers a message carries (taint, guest, spoken, ...): a replace *)
(*    and a reload carry them alike, a prior's taint included;             *)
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
(* commits, or fails for good), the compaction's summary (and, with        *)
(* CheckpointInReplace or PriorFromSnapshot off, the compactor's Repo      *)
(* call), or the store's death and restart.                                *)
(***************************************************************************)

\* SOURCE: apps/fermix_core/lib/fermix_core/memory/conversation_store.ex @ 2d4162d6aa96
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/compactor.ex @ e800772edd64
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/repo.ex#enabled?,enabled_server,safely_enabled?,insert_message,get_messages,delete_messages,replace_messages,call,with_connection,insert_message_row,fetch_messages,delete_message_rows,replace_message_rows_tx,execute_message_insert,message_fetch_where_clause,normalize_message_fetch_selector,required_message_selector,optional_message_fetch_filters,replace_message_rows_in_tx,normalize_message_checkpoint,insert_message_checkpoint,insert_message_rows,delete_message_rows_of_kind,finish_message_replace,rollback_message_replace,commit_resource_revision_in_tx,normalize_message_attrs,timestamp_string @ aacdbcfefb8f
\* SOURCE: apps/fermix_core/lib/fermix_core/timeouts.ex#@repo_call_ms,repo_call @ 2fde1890b5d9
\* SOURCE: apps/fermix_core/lib/fermix_core/providers/failover.ex#run_chain @ affc47d871d6
\* SOURCE: apps/fermix_core/lib/fermix_core/agents/turn_runner.ex#commit,commit_turn,run_message_loop,persist_user_message,maybe_preflight_auto_compact,preflight_auto_compact_now,preflight_compact_if_over_threshold,compact_preflight_history,maybe_auto_compact,maybe_auto_compact_now,compact_when_over_threshold,conversation_history,run_auto_compaction,compaction_attempt,compaction_context,commit_compacted_history @ 86683f112fb6
\* SOURCE: apps/fermix_core/lib/fermix_core/application.ex#start_tree,every_boot_children @ 5214873792c5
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
    MaxRestarts,      \* store deaths in all (a bound)
    MaxCompactions,   \* compactions in all, one after another (a bound)
    LoadLimit,        \* the newest rows a cold load reads, the 1,000 of the
                      \* code; 0 reads them all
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
    CompactorRuns,    \* compactions run beside the appends and the clear
    StoredLeftBehind, \* the stored rows are what a compaction made before
                      \* STORE-9's fix left: a turn it kept (0), then its
                      \* summary, stamped after it, then the turns after
    StoredCkptOrphaned,
                      \* the stored checkpoint is one a compaction before
                      \* STORE-7's fix wrote after a clear: what it covers
                      \* was cleared, and no stored row is its summary
    \* Mechanism switches: TRUE is the code.
    OneAtATime,       \* a conversation's durable steps run one at a time, in
                      \* call order (enqueue_durable/3,
                      \* conversation_store.ex:816-826; handle_info :DOWN,
                      \* :374-379); FALSE starts each step in a task of its
                      \* own as the call is taken
    LoadFirst,        \* a write to a conversation the store has not loaded
                      \* loads it first (ensure_loaded/2, :587-594, from
                      \* :286 and :294); FALSE writes to an empty entry
    ClearLeavesEmpty, \* a clear leaves the conversation loaded and empty, not
                      \* absent (conversation_store.ex:306-314); FALSE drops
                      \* the entry, so the next read or write loads the rows
    VersionCheck,     \* a replace carrying a version other than the
                      \* conversation's is refused (stale_history?/3,
                      \* :687-693, at :321); FALSE accepts every replace
    ReplaceKeepsCheckpoint,
                      \* a replace deletes only the conversation's chat
                      \* messages (history_selector(:replace, ...), :1040-1041,
                      \* into Repo.replace_messages/4); FALSE deletes every
                      \* row of the conversation, the code before c75ee1097
    VersionNamesStore,
                      \* a version names the start of the store that gave it
                      \* out (init/1, :263; history_version/2, :696), and the
                      \* check compares the whole value (:691-693); FALSE
                      \* compares the count alone, the code before STORE-6's
                      \* fix
    CheckpointInReplace,
                      \* a compaction's checkpoint commits in the replace's
                      \* one transaction (Compactor.checkpoint_for/6 makes it
                      \* as data; history_operation_context/6, :787-797,
                      \* carries it into Repo.replace_messages/4); FALSE has
                      \* the compactor insert it into the Repo before the
                      \* replace, the code before STORE-7's fix
    PriorFromSnapshot,
                      \* a compaction's prior is the latest checkpoint the
                      \* store keeps (accept_checkpoint/3, :673-676; the cold
                      \* load's load_checkpoint/4, :635-655), handed over in
                      \* the snapshot (:353-364); FALSE has the compactor read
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
                      \* conversation_store.ex:1110-1113); FALSE returns the
                      \* rows in stamp order, the code before STORE-9's fix
    CheckpointNeedsSummary,
                      \* a cold load that read every row takes the newest
                      \* checkpoint row as the conversation's only for a
                      \* history that begins with a summary
                      \* (stored_checkpoint_is_latest?/1, :643-644, from
                      \* load_checkpoint/4, :635-641); FALSE takes it
                      \* whatever the history holds, as the compactor's own
                      \* read did before STORE-7's fix
    ShortLoadTakesCheckpoint
                      \* a cold load cut at its bound (the Repo returned as
                      \* many rows as the read asked for,
                      \* load_messages_from_repo/4, :1099) takes the newest
                      \* checkpoint row though its rows hold no summary,
                      \* which may be among the older rows it left
                      \* (:643-644); FALSE takes it only for a history that
                      \* begins with a summary

ASSUME StoredRows \in Nat \ {0} /\ MaxAppends \in Nat /\ MaxClears \in Nat
ASSUME MaxRestarts \in Nat /\ MaxCompactions \in Nat /\ LoadLimit \in Nat
ASSUME StoredLeftBehind => StoredRows >= 2

Stored == 0..(StoredRows - 1)
Msg(k) == StoredRows + k - 1                       \* the k-th turn appended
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
MaxOps == MaxAppends + MaxClears + MaxCompactions
Gens == 1..(MaxRestarts + 1)
MaxVersion == MaxAppends + MaxClears + MaxCompactions
Kinds == {"insert", "delete", "replace"}
\* A durable step. A replace carries its checkpoint (`ckpt`, or NoCkpt) and
\* what its compaction read: the snapshot and the appends made by then.
Ops == [id : 1..MaxOps, kind : Kinds, toks : SUBSET Tokens, gen : Gens,
        ckpt : CkptIds \cup {NoCkpt}, read : SUBSET Tokens, readN : 0..MaxAppends]
Phases == {"idle", "snapped", "summarized"}

Max(s) == CHOOSE x \in s : \A y \in s : y <= x

VARIABLES
    \* the store, one incarnation at a time
    gen,              \* which start of the store this is
    cached,           \* the conversation has an entry in `conversations`
    cache,            \* that entry's messages
    version,          \* `history_versions` for the conversation (0 if none)
    storeCkpt,        \* `checkpoints` for the conversation (NoCkpt if none)
    misordered,       \* the cache came from a load that put a turn ahead of
                      \* the summary
    running,          \* `durable[key].ref`: the step this store monitors, 0 if none
    queue,            \* `durable[key].pending`: the steps behind it, in order
    down,             \* the running step's :DOWN waits in the store's mailbox
    \* the writer tasks, under FermixCore.TaskSupervisor
    inflight,         \* the steps whose Repo call has not returned for good
    waiting,          \* the ids of those between attempts
    \* the Repo
    rows,             \* the conversation's chat_message rows
    ckpts,            \* its checkpoint_summary rows, by checkpoint id
    \* the callers
    appended,         \* turns appended so far
    clears,           \* clears made
    nextOp,           \* the next durable step's id
    \* the compactions
    cphase,           \* idle, snapped (read), summarized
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
    logical,          \* the history the acknowledged calls describe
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
    staleRefused      \* a compaction's replace was refused as stale

store_vars == <<gen, cached, cache, version, storeCkpt, misordered, running, queue, down>>
writer_vars == <<inflight, waiting>>
repo_vars == <<rows, ckpts>>
caller_vars == <<appended, clears, nextOp>>
comp_vars == <<cphase, compactions, snap, snapV, snapN, snapGen, snapPrior, compacted,
               sumStamp, covers>>
hist_vars == <<logical, preClear, erased, unreadErased, acrossAccepted, oldReplaceErased,
               replaceLanded, ckptErased, coldWrite, staleRefused>>
vars == <<store_vars, writer_vars, repo_vars, caller_vars, comp_vars, hist_vars>>

InitialRows == Stored \cup (IF StoredLeftBehind THEN {LeftSummary} ELSE {})

TypeOK ==
    /\ gen \in Gens
    /\ cached \in BOOLEAN /\ cache \subseteq Tokens
    /\ version \in 0..MaxVersion
    /\ storeCkpt \in CkptIds \cup {NoCkpt} /\ misordered \in BOOLEAN
    /\ running \in 0..MaxOps
    /\ queue \in Seq(Ops) /\ Len(queue) <= MaxOps
    /\ down \in BOOLEAN
    /\ inflight \subseteq Ops /\ waiting \subseteq {o.id : o \in inflight}
    /\ rows \subseteq Tokens /\ ckpts \subseteq CkptIds
    /\ appended \in 0..MaxAppends /\ clears \in 0..MaxClears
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

Init ==
    /\ gen = 1 /\ cached = FALSE /\ cache = {} /\ version = 0
    /\ storeCkpt = NoCkpt /\ misordered = FALSE
    /\ running = 0 /\ queue = <<>> /\ down = FALSE
    /\ inflight = {} /\ waiting = {}
    /\ rows = InitialRows /\ ckpts = {Earlier}
    /\ appended = 0 /\ clears = 0 /\ nextOp = 1
    /\ cphase = "idle" /\ compactions = 0 /\ snap = {} /\ snapV = 0 /\ snapN = 0
    /\ snapGen = 1 /\ snapPrior = NoCkpt /\ compacted = {}
    /\ sumStamp = [s \in Summaries |-> IF s = LeftSummary THEN 1 ELSE 0]
    /\ covers = [s \in Summaries |-> IF s = LeftSummary THEN {Ancient} ELSE {}]
    /\ logical = InitialRows /\ preClear = (IF StoredCkptOrphaned THEN {Ancient} ELSE {})
    /\ erased = FALSE /\ unreadErased = FALSE
    /\ acrossAccepted = FALSE /\ oldReplaceErased = FALSE /\ replaceLanded = FALSE
    /\ ckptErased = FALSE /\ coldWrite = FALSE /\ staleRefused = FALSE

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
\* (read_checkpoint/3, conversation_store.ex:646-655) or, with
\* PriorFromSnapshot off, the compactor's own read did.
LatestCkpt == IF ckpts = {} THEN NoCkpt ELSE Max(ckpts)

\* The turns made so far.
MadeTurns == 0..(StoredRows + appended - 1)

\* The appends made after the snapshot of `n` appends, and every turn made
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
\* (load_messages_from_repo/4, conversation_store.ex:1099). A read of every
\* row (LoadLimit 0) never is.
CutAtBound == LoadLimit # 0 /\ Cardinality(rows) >= LoadLimit

\* The checkpoint a cold load of the rows hands the store with the history
\* `h` it loaded (load_checkpoint/4, :635-641, and
\* stored_checkpoint_is_latest?/1, :643-644): the newest checkpoint row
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

\* What a compaction of the turns `ts` may keep: the newest k of them, the
\* newest always and at least one summarized; or, without KeepsSuffix, any
\* set that holds the newest and not every one.
Keeps(ts) ==
    IF KeepsSuffix
       THEN {{t \in ts : Cardinality({u \in ts : u > t}) < k} : k \in 1..(Cardinality(ts) - 1)}
       ELSE {k \in SUBSET ts : Max(ts) \in k /\ k # ts}

\* No writer request sent earlier is still ahead in the Repo's queue: every
\* step in flight is between attempts.
RepoFree == \A o \in inflight : o.id \in waiting

NewOp(kind, toks) ==
    [id |-> nextOp, kind |-> kind, toks |-> toks, gen |-> gen, ckpt |-> NoCkpt,
     read |-> {}, readN |-> 0]

\* A durable step enters the conversation's order (enqueue_durable/3,
\* conversation_store.ex:816-826): started now, in a task under
\* FermixCore.TaskSupervisor that the store monitors (start_next_step/3,
\* :830-841; start_step/2, :843-852), when no step is running for the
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
\* (conversation_store.ex:343-347) -> history_from_state/3 (:568-576) ->
\* load_conversation/3 (:601-606), which resolves the Repo once, ->
\* load_conversation_from/4 (:608-624): one Repo.get_messages/2 of the chat
\* rows (load_messages_from_repo/4, :1083-1101, the newest 1,000 by
\* repo_read_limit/2, :1074-1077), the summaries put first
\* (summaries_first/1, :1110-1113), and, for a history that then begins
\* with a summary or that the read cut at its bound, one of the newest
\* checkpoint row (load_checkpoint/4, :635-641; read_checkpoint/3,
\* :646-655). A load that finds no rows caches nothing (:610-611), which is
\* no step. A read of a loaded conversation changes nothing.
Read ==
    /\ ~cached /\ rows # {} /\ RepoFree
    /\ cached' = TRUE /\ cache' = Loaded(rows)
    /\ storeCkpt' = LoadedCkpt(Loaded(rows)) /\ misordered' = Misordered(Loaded(rows))
    /\ UNCHANGED <<gen, version, running, queue, down, writer_vars, repo_vars, caller_vars,
                   comp_vars, hist_vars>>

\* handle_call({:add_message, ...}) (conversation_store.ex:285-288), and
\* append_stopped_marker's when it marks (:293-303): ensure_loaded/2
\* (:587-594) loads a conversation the store does not hold, then
\* append_and_persist/5 (:391-406) puts the turn in the cache,
\* enqueue_persist_message/6 (:713-729) asks configured_repo/1 (:799-807)
\* and enqueues the insert, and the version is bumped (:698-705). The
\* caller has its :ok before the Repo sees the row. Callers: TurnRunner's
\* persist_user_message/4 (turn_runner.ex:1554-1569) and commit_turn/4
\* (:231), an open loop's check-in, a heal run's notice, the Queue's
\* stopped marker.
AddMessage ==
    /\ appended < MaxAppends /\ RepoFree
    /\ LET m == Msg(appended + 1)
           load == ~cached /\ LoadFirst /\ rows # {}
           base == IF cached THEN cache ELSE IF LoadFirst THEN Loaded(rows) ELSE {}
       IN /\ cache' = base \cup {m}
          /\ storeCkpt' = IF load THEN LoadedCkpt(base) ELSE storeCkpt
          /\ misordered' = IF load THEN Misordered(base) ELSE misordered
          /\ logical' = logical \cup {m}
          /\ Enqueue(NewOp("insert", {m}))
    /\ appended' = appended + 1
    /\ cached' = TRUE
    /\ version' = version + 1
    /\ nextOp' = nextOp + 1
    /\ coldWrite' = (coldWrite \/ (~cached /\ rows # {}))
    /\ UNCHANGED <<gen, down, waiting, repo_vars, clears, comp_vars, preClear, erased,
                   unreadErased, acrossAccepted, oldReplaceErased, replaceLanded, ckptErased,
                   staleRefused>>

\* handle_call({:clear, key}) (conversation_store.ex:305-318), from `/new`
\* (Commands.New.execute/3, new.ex:23-30), which the gateway runs at ingress
\* (Gateway.run_commands/5 -> Commands.dispatch/3), beside the conversation's
\* running turn: the cache holds an explicit empty history, the version is
\* bumped, the store's checkpoint is dropped (:313), and the delete is
\* enqueued (enqueue_delete_history/2, :731-740). Everything made so far is
\* now from before the clear.
Clear ==
    /\ clears < MaxClears /\ RepoFree
    /\ cached' = ClearLeavesEmpty /\ cache' = {}
    /\ version' = version + 1
    /\ storeCkpt' = NoCkpt /\ misordered' = FALSE
    /\ logical' = {}
    /\ preClear' = MadeTurns \cup {Ancient}
    /\ clears' = clears + 1
    /\ nextOp' = nextOp + 1
    /\ Enqueue(NewOp("delete", {}))
    /\ UNCHANGED <<gen, down, waiting, repo_vars, appended, comp_vars, erased, unreadErased,
                   acrossAccepted, oldReplaceErased, replaceLanded, ckptErased, coldWrite,
                   staleRefused>>

\* A compaction reads: get_history_snapshot/2 -> handle_call
\* (conversation_store.ex:353-364), the history (loaded on a miss), its
\* version (history_version/2, :696) and the latest checkpoint the store
\* keeps, its prior. The readers: TurnRunner's preflight (run_message_loop,
\* turn_runner.ex:566-571; maybe_preflight_auto_compact/3) and post-delivery
\* compaction (commit/4 -> commit_turn/4 -> maybe_auto_compact/4 ->
\* compact_when_over_threshold/4 -> conversation_history/2, :1858-1880),
\* which the Queue runs in the turn's task after delivering the reply
\* (deliver_response/3), and `/compact` (compact.ex:35-36). The compactor
\* drops a summary from the history it is given (compact_over_budget/3,
\* compactor.ex:69-93); with fewer than two turns there is nothing older
\* than the newest to summarize (:75-76), and the compaction ends.
Snapshot ==
    /\ CompactorRuns /\ cphase = "idle" /\ compactions < MaxCompactions
    /\ ~cached => RepoFree
    /\ LET load == ~cached /\ rows # {}
           hist == IF cached THEN cache ELSE Loaded(rows)
           prior == IF load THEN LoadedCkpt(hist) ELSE storeCkpt
       IN /\ cached' = (cached \/ rows # {})
          /\ cache' = hist
          /\ storeCkpt' = prior
          /\ misordered' = IF load THEN Misordered(hist) ELSE misordered
          /\ snap' = hist
          /\ snapPrior' = prior
          /\ cphase' = IF Cardinality(hist \cap Turns) >= 2 THEN "snapped" ELSE "idle"
    /\ compactions' = compactions + 1
    /\ snapV' = version
    /\ snapN' = appended
    /\ snapGen' = gen
    /\ UNCHANGED <<gen, version, running, queue, down, writer_vars, repo_vars, caller_vars,
                   compacted, sumStamp, covers, hist_vars>>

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
\* store and its queue. No check turns both off.
Summarize ==
    /\ cphase = "snapped"
    /\ (~PriorFromSnapshot \/ ~CheckpointInReplace) => RepoFree
    /\ \E kept \in Keeps(snap \cap Turns) :
          LET i == compactions
              summarized == (snap \cap Turns) \ kept
              prior == IF PriorFromSnapshot THEN snapPrior ELSE LatestCkpt
          IN /\ compacted' = {Summary(i)} \cup kept
             /\ sumStamp' = [sumStamp EXCEPT ![Summary(i)] = 2 * Max(summarized)]
             /\ covers' = [covers EXCEPT ![Summary(i)] = summarized \cup CkptCovers(prior)]
             /\ ckpts' = IF CheckpointInReplace THEN ckpts ELSE ckpts \cup {i}
    /\ cphase' = "summarized"
    /\ UNCHANGED <<store_vars, writer_vars, rows, caller_vars, compactions, snap, snapV, snapN,
                   snapGen, snapPrior, hist_vars>>

\* replace_history/3 with expected_version and the compaction's checkpoint
\* (commit_compacted_history/5, turn_runner.ex:1983-2008;
\* Commands.Compact.handle_result/2, compact.ex:98-129) -> handle_call
\* ({:replace_history, ...}) (conversation_store.ex:320-337): refused as
\* stale when the version differs (stale_history?/3, :687-693), with no
\* Repo call and nothing written; otherwise the cache becomes the compacted
\* history, the version is bumped, the store's checkpoint becomes the one
\* the replace carries, none included (accept_checkpoint/3, :673-676), and
\* the replace is enqueued (enqueue_replace_history/4, :742-763). Neither
\* branch loads.
Replace ==
    /\ cphase = "summarized"
    /\ cphase' = "idle"
    /\ IF VersionCheck /\ (version # snapV \/ (VersionNamesStore /\ gen # snapGen))
          THEN /\ staleRefused' = TRUE
               /\ UNCHANGED <<cached, cache, version, storeCkpt, misordered, running, queue,
                              inflight, logical, erased, acrossAccepted, nextOp>>
          ELSE /\ RepoFree
               /\ erased' = (erased \/ cache \cap Later # {})
               /\ acrossAccepted' = (acrossAccepted \/ snapGen # gen)
               /\ cached' = TRUE
               /\ cache' = compacted
               /\ misordered' = FALSE
               /\ version' = version + 1
               /\ storeCkpt' = IF CheckpointInReplace THEN compactions ELSE NoCkpt
               /\ logical' = compacted
               /\ nextOp' = nextOp + 1
               /\ Enqueue([NewOp("replace", compacted) EXCEPT
                             !.ckpt = IF CheckpointInReplace THEN compactions ELSE NoCkpt,
                             !.read = snap, !.readN = snapN])
               /\ UNCHANGED staleRefused
    /\ UNCHANGED <<gen, down, waiting, repo_vars, appended, clears, compactions, snap, snapV,
                   snapN, snapGen, snapPrior, compacted, sumStamp, covers, preClear,
                   unreadErased, oldReplaceErased, replaceLanded, ckptErased, coldWrite>>

\* handle_info({:DOWN, ...}) (conversation_store.ex:374-384): the running
\* step exited, normally or not (log_step_exit/2, :872-878), and the next
\* queued step starts (start_next_step/3, :830-841), whatever the one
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
    /\ UNCHANGED <<gen, cached, cache, version, storeCkpt, misordered, waiting, repo_vars,
                   caller_vars, comp_vars, hist_vars>>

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
\* do_persist_message/2 (:893-908) or do_persist_history_operation/2
\* (:933-946) hand it to retry_or_log_persist_failure/3 or
\* retry_or_log_history_failure/3 (conversation_store.ex:956-994), which
\* log it and sleep before the next attempt. Later requests reach the Repo
\* before the retry.
Retry(i) ==
    /\ WritesCanRetry \/ WritesCanFail
    /\ InFlight(i) /\ i \notin waiting /\ Served(i)
    /\ waiting' = waiting \cup {i}
    /\ UNCHANGED <<store_vars, inflight, repo_vars, caller_vars, comp_vars, hist_vars>>

\* The step's Repo call commits (run_step/1, conversation_store.ex:854-855):
\* an insert (do_persist_message/2, safe_insert_message/2, :915-919; Repo
\* insert_message_row/2); a delete of every row of the conversation, its
\* checkpoints too (safe_delete_messages/2, :921-925; delete_message_rows/2);
\* or a replace, one BEGIN IMMEDIATE that deletes the conversation's chat
\* rows (with ReplaceKeepsCheckpoint, rows of other kinds stay), inserts the
\* new ones, then the checkpoint row and revision it carries
\* (safe_replace_messages/4, :927-931; replace_message_rows_tx/4,
\* replace_message_rows_in_tx/4, insert_message_checkpoint/2). The call
\* waits with no deadline (timeout: :infinity), so a retry never follows a
\* call that could still commit.
Land(i) ==
    /\ InFlight(i) /\ Served(i)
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
    /\ UNCHANGED <<gen, cached, cache, version, storeCkpt, misordered, running, queue,
                   caller_vars, comp_vars, logical, preClear, acrossAccepted, coldWrite,
                   staleRefused>>

\* Every attempt is refused or exits: the last is logged and the task
\* returns normally (retry_or_log_persist_failure/3 and
\* retry_or_log_history_failure/3, conversation_store.ex:956-994). Nothing
\* reaches the caller or the cache. A replace rolls back whole, its
\* checkpoint included (finish_message_replace/2).
Fail(i) ==
    /\ WritesCanFail /\ InFlight(i) /\ Served(i)
    /\ Settle(StepOf(i))
    /\ UNCHANGED <<gen, cached, cache, version, storeCkpt, misordered, running, queue,
                   repo_vars, caller_vars, comp_vars, hist_vars>>

-----------------------------------------------------------------------------
(* The store's death                                                       *)

\* The store's supervisor starts it again (application.ex start_tree/0,
\* `:rest_for_one`; every_boot_children/2): init/1
\* (conversation_store.ex:256-282) starts with no conversation, no version,
\* no checkpoint, no queue, and an identity of its own (:263), which `gen`
\* stands for. The steps it had queued are gone. A writer it started runs
\* on: its task is a child of FermixCore.TaskSupervisor, which comes before
\* the store and is not restarted with it.
Restart ==
    /\ gen' = gen + 1
    /\ cached' = FALSE /\ cache' = {} /\ version' = 0
    /\ storeCkpt' = NoCkpt /\ misordered' = FALSE
    /\ running' = 0 /\ queue' = <<>> /\ down' = FALSE
    /\ UNCHANGED <<inflight, repo_vars, caller_vars, comp_vars, hist_vars>>

\* The store dies at any step: a raise in one of its callbacks (a cold load
\* the Repo answers with an error raises, conversation_store.ex:621-622), an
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
\* (safe_insert_message/2 and its twins, conversation_store.ex:915-931), and
\* the writer sleeps before its retry (:956-994), while the new Repo and the
\* new store start. What the dead Repo had committed stays in the database.
RepoDies ==
    /\ RepoCanCrash /\ gen <= MaxRestarts
    /\ waiting' = {o.id : o \in inflight}
    /\ Restart

\* A caller's add_message reaches the store while the Repo is busy past its
\* bound: configured_repo/1 (conversation_store.ex:799-807) ->
\* Repo.enabled_server/1 -> enabled?/1, a GenServer.call with the 5 s
\* default whose timeout exit safely_enabled?/1 does not catch. The store's
\* callback exits, the store with it, and the caller's call is not
\* answered. The writers' requests stay in the Repo's queue.
StallExit ==
    /\ RepoCanStall /\ gen <= MaxRestarts /\ appended < MaxAppends
    /\ UNCHANGED waiting
    /\ Restart

-----------------------------------------------------------------------------

\* Every caller made its calls, every compaction ended, and no durable step
\* is running or queued.
Done ==
    /\ appended = MaxAppends /\ clears = MaxClears
    /\ CompactorRuns => (cphase = "idle" /\ compactions = MaxCompactions)
    /\ inflight = {} /\ queue = <<>> /\ ~down

Terminated == Done /\ UNCHANGED vars

Next ==
    \/ AddMessage \/ Clear \/ Read
    \/ Snapshot \/ Summarize \/ Replace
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
\* conversation_store.ex:809-815): once every write has drained, the rows
\* are the history the acknowledged calls describe.
DatabaseEndsAsCallsDescribe == Quiet => rows = logical

\* A cleared conversation stays cleared, across a restart too: no store
\* holds, as itself or in a summary, a turn from before the clear (cleared
\* conversations are "loaded and empty, not absent", :306-308; a
\* checkpoint row beside a history that "holds no summary and was read
\* whole" is "no prior", :630-632), and once the writes have drained no row
\* holds one for a restart's cold read.
ClearedStaysCleared ==
    /\ Content(cache) \cap preClear = {}
    /\ Quiet => Content(rows) \cap preClear = {}

\* A replace that carries an old version erases no later append: no
\* compaction drops, from the cache or from the rows, a turn appended
\* after it read (commit_compacted_history/5: "a stale compaction is never
\* committed", turn_runner.ex:1978-1982).
ReplaceErasesNoLaterAppend == ~erased

\* "A compaction replaces exactly the history it read"
\* (commit_compacted_history/5's comment, turn_runner.ex:1978): its write
\* deletes no row older than its snapshot that the snapshot did not hold.
ReplaceDeletesOnlyWhatItRead == ~unreadErased

\* "so no other start of the store accepts it" (the version's type,
\* conversation_store.ex:25-28): a replace is accepted only by the store
\* whose version it read, since no other store can tell whether the history
\* changed since.
ReplaceAcceptedByItsStore == ~acrossAccepted

\* "a replace rewrites only its chat messages, so an earlier compaction's
\* checkpoint survives it beside the one the replace commits"
\* (conversation_store.ex:1034-1037): no replace deletes a checkpoint row.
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
\* (summaries_first/1's comment, conversation_store.ex:1103-1109): the
\* history a cold load gives the store leads with its summary.
SummaryLeadsReload == ~misordered

\* "One that holds no summary and was cut at the read's bound may have its
\* summary among the older rows the read left, so the row is its prior"
\* (load_checkpoint/4's comment, conversation_store.ex:633-634): what the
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

\* Witnesses: each defined as "the scenario never happens".
Witness_ColdWrite == ~coldWrite
Witness_ClearBehindWrite ==
    ~((\E w \in inflight : w.kind = "insert") /\ (\E i \in DOMAIN queue : queue[i].kind = "delete"))
Witness_StaleReplaceRefused == ~staleRefused
Witness_AppendBehindReplace ==
    ~((\E w \in inflight : w.kind = "replace") /\ (\E i \in DOMAIN queue : queue[i].kind = "insert"))
Witness_CheckpointBesideReplace == ~(replaceLanded /\ ckpts \cap (1..MaxCompactions) # {})
Witness_OldReplaceErasesNewAppend == ~oldReplaceErased

=============================================================================
