--------------------------- MODULE CodingCapacity ---------------------------
(***************************************************************************)
(* Code slots on one execution computer (M61 "Capacity" and "When a       *)
(* session counts"): the coding_reservations ledger in the machine store, *)
(* each task's live owner (Coding.Executor.Live), the Send that admits a  *)
(* session (Coding.Executor.Execution), and the worker that holds each    *)
(* session's CLI process group (Coding.Executor.WorkerManager).           *)
(*                                                                         *)
(* A session whose turn completed with nothing running stays loaded and    *)
(* idle, holding its slot, until a follow-up reuses it,                    *)
(* its idle time runs out, access is revoked, or a Send at the limit       *)
(* displaces it. Displacement marks it releasing in the ledger, its owner  *)
(* unloads it outside the transaction, and the slot frees only on the      *)
(* worker's confirmation for the same lease and worker generation, or on   *)
(* the fence check's proof that its process group is gone.                 *)
(*                                                                         *)
(* A turn whose worker dies while it runs or waits is settled unknown and  *)
(* its row fenced. Its group may outlive the worker, so the fenced row     *)
(* keeps its slot until the fence check proves the group gone.             *)
(*                                                                         *)
(* Not modelled:                                                           *)
(*  - write roots and the workspace lock: only chat and job runs take one, *)
(*    against each other, and a Code session shares its folder and those   *)
(*    its owner added (admission.ex unlocked/2); admission_test covers it; *)
(*  - one-shot (chat and job) reservations: their own count. A run whose   *)
(*    work is a turn in Code hands its place to that session's thread as   *)
(*    the turn begins (admission.ex hand_over/3). The place changes its    *)
(*    holder and stays a one-shot one: their count does not move, no Code  *)
(*    row is counted or displaced for it, and it is never kept idle: its   *)
(*    CLI is asked to end as the turn completes (live.ex rested/1, turn.ex *)
(*    kept/2). It needs no folder's approval, so a folder's revoke does not*)
(*    reach its owner, and Code turned off does (live.ex folders/2). Its   *)
(*    turn has a time limit, which a question that waits does not hold,    *)
(*    and which ends it as the owner's Stop does (live.ex time_over/1).    *)
(*    What a run that a job started is asked never waits, so its owner     *)
(*    takes no Ask: it is refused in the step that it comes in, or ends    *)
(*    the turn as the time limit does (live.ex turned_down/2).             *)
(*    Until the place is free the session takes no Send;                   *)
(*  - the launch's own steps (begin, launch, handshake, bind) are folded   *)
(*    into Admit: the row counts from the begin's commit on, before any    *)
(*    process exists;                                                      *)
(*  - a follow-up's begin racing its process's exit: FollowUp needs a live *)
(*    process (a dead one's exit stops the owner first, or the replayed    *)
(*    send fails and the turn settles released);                           *)
(*  - process-group id reuse: the fence check then holds a row longer,     *)
(*    which is safe;                                                       *)
(*  - the commands a CLI runs, each in a process group of its own that no  *)
(*    row records: a CLI is asked to end, which ends them, and one still   *)
(*    there is killed with every group it started (FermixNif.kill_tree/1:  *)
(*    session.ex terminate/2, worker_manager.ex lost/2);                   *)
(*  - setup CLIs (worker_manager.ex @setup_modes: the account check, the   *)
(*    settings probe, history and listing reads, a look at the files that  *)
(*    going back would give back (claude_host.ex rewind_files/4), and the  *)
(*    owner's rename of a session at its CLI, rename.ex): each is one      *)
(*    exchange bounded by its own limit that runs no turn and records no   *)
(*    process group (record_group/3), so none holds a slot. Nor does the   *)
(*    question what is left of the owner's plan that follows a turn        *)
(*    refused at a limit: a task of its own asks it once the row is        *)
(*    released (live.ex find_limits/3), and no step here waits for it. Nor *)
(*    does a look at the goal of a Codex session at rest, or a change of it*)
(*    (goal.ex). A Claude Code rename and such a change hold the task's    *)
(*    owner while they run (at_rest.ex), so no turn of that task starts    *)
(*    beside one, and a session kept loaded unloads first;                 *)
(*  - a turn over a goal, which goes on over all the turns that Codex      *)
(*    starts for it, with at most 30 s between two (codex/goal.ex): one    *)
(*    turn here, whose row is busy and whose owner runs from its first to  *)
(*    its last. A session whose goal is active is not quiet, so its        *)
(*    process is never kept, and the owner's Stop waits for Codex's word on*)
(*    the goal within the bound that every Stop has;                       *)
(*  - the same question asked before a turn is recorded (live.ex           *)
(*    plan_asked/1, its state in plan_check and worker_gone): a harness    *)
(*    can end a turn as done when the owner's plan stopped it, and only    *)
(*    what is left of the plan says so. The CLI is asked to end as in      *)
(*    EndTurn and the worker confirms it, but the settle waits for the     *)
(*    answer, within the question's own bound, so the row stays busy that  *)
(*    long with no process left. That is EndTurn taken later: the row      *)
(*    counts and is never displaced, and the owner takes no message,       *)
(*    answer or Stop. A worker that dies after it confirmed the end        *)
(*    changes nothing, since the settle frees the row by that              *)
(*    confirmation; an end it did not confirm drops the question and       *)
(*    fences the row as TurnLost does;                                     *)
(*  - a title Claude Code still makes for a new session as its turn ends:  *)
(*    it holds up no Send, so the session rests as with nothing running    *)
(*    (claude.ex quiet?/1), its answer wakes nothing (live.ex kept/2),     *)
(*    and any unload ends it with the process. Nor does the word that the  *)
(*    CLI lost the tools to message other sessions wake it, or what it     *)
(*    says of the owner's plan or of its commands: its idle time runs on.  *)
(*    A list of commands may come in parts, and the part that is there is  *)
(*    kept until the rest is in (live.ex aside/1) or goes along with the   *)
(*    session into its next turn;                                          *)
(*  - the engine's own stop (live.ex engine_stopping/1): it ends a turn as *)
(*    the owner's Stop does and unloads a kept session as a revoke does,   *)
(*    after which the store admits nothing until the next start;           *)
(*  - what a fence's end does besides freeing its row: the session's       *)
(*    holder goes back to idle (admission.ex unfenced/2) and its row is    *)
(*    announced (machine_store.ex tell_freed/2), which no slot, lease or   *)
(*    owner reads;                                                         *)
(*  - a message another session sent (delivery.ex): to a session at rest   *)
(*    it is a Send the engine makes (execution.ex message/2), an Admit or  *)
(*    a FollowUp like the owner's, and one refused waits and is tried      *)
(*    again; to a turn that runs it is a steer (live.ex deliver/2), which  *)
(*    takes no slot. A session that waits for an answer rests as any       *)
(*    other does, so it can be displaced, and the answer starts it anew;   *)
(*  - the last exchange of a Claude Code turn (claude.ex refuse/2): its    *)
(*    result is in, and the CLI is asked to take no more messages of       *)
(*    other Claude Code sessions before the session rests. The row stays   *)
(*    busy until the CLI has answered, and a message that was already in   *)
(*    runs on as part of the same turn (claude.ex run_on/2). What the CLI  *)
(*    still holds of the words sent to it as a turn ends otherwise is      *)
(*    taken back (claude.ex withdrawn/1), so that it starts no turn of     *)
(*    its own with them before it is gone;                                 *)
(*  - why a kept session is not reused: other choices, other folders, an   *)
(*    earlier place to go on from that its CLI is told only as it starts,  *)
(*    another account or a turn another app ran in it (execution.ex        *)
(*    current/3). The Send unloads it as a revoke does and is then an      *)
(*    Admit like any other. A revoke of any folder the session works in    *)
(*    reaches its owner (live.ex uses?/2), and is the one step here.       *)
(*                                                                         *)
(* One step = one indivisible thing in the code: one store transaction,   *)
(* one GenServer callback, or one effect at the platform.                  *)
(***************************************************************************)
\* SOURCE: apps/fermix_core/lib/fermix_core/coding/store/admission.ex @ f451b05aa5b1
\* SOURCE: apps/fermix_core/lib/fermix_core/coding/executor/live.ex @ fbecaea03ff8
\* SOURCE: apps/fermix_core/lib/fermix_core/coding/executor/execution.ex @ 2c8bc772d220
\* SOURCE: apps/fermix_core/lib/fermix_core/harness/machine_store.ex @ 02bdb3093698
\* SOURCE: apps/fermix_core/lib/fermix_core/coding/store/recovery.ex @ 2f94a32ed144
\* SOURCE: apps/fermix_core/lib/fermix_core/coding/executor/worker_manager.ex @ eed4e65c1266
\* SOURCE: apps/fermix_coding/lib/fermix_coding/bridge.ex#shutdown @ e93d45639064
\* SOURCE: apps/fermix_coding/lib/fermix_coding/session.ex#terminate,end_group @ 8bd1b00262b9
\* SOURCE: apps/fermix_coding/lib/fermix_coding/codex.ex @ b53dab7d003e
\* SOURCE: apps/fermix_coding/lib/fermix_coding/claude.ex @ f17ee56a8445
EXTENDS Naturals, FiniteSets

CONSTANTS
  Sessions,           \* tasks whose Sends compete for the slots
  Limit,              \* code_session_limit of this computer
  MaxLease,           \* cold starts per session (each takes a new lease)
  MaxGen,             \* worker generations (each restart is a new one)
  None,
  \* Environment switches.
  OwnersCanStop,      \* the owner's Stop while a decision waits
  WorkerCanDie,       \* the worker BEAM dies while sessions are kept or unloading
  ProcessesCanExit,   \* a kept CLI exits on its own
  AccessCanBeRevoked, \* revoke, coding off, a sign-out or another app that has it
                      \* open too (Live.revoke, Live.release, Live.yield)
  \* Mechanism switches: TRUE is the code.
  CountUnderLock,       \* admission counts and inserts in one store transaction (admission.ex capacity/2, count/2)
  IdleOnly,             \* only an idle Code row is displaced (admission.ex displace/2)
  RetainOnlyQuiet,      \* only a completed turn with nothing running and no card is kept (live.ex keeps?/1; quiet?/1 in codex.ex and claude.ex)
  AckMatchesGeneration, \* the worker's exit releases a row only for its lease, worker generation and group (admission.ex reaped/5)
  ReleaseByProof,       \* an unload or a lost owner never deletes a row: confirmation or the fence check frees it (live.ex unload/1; machine_store.ex notice/2 on a kept owner's :DOWN)
  ExpiryTimer,          \* a kept session's idle timer (live.ex @retain_ms, kept/2)
  FenceCheck,           \* the fence check releases a releasing or fenced row whose group is gone (recovery.ex pass/1)
  FencedCounts          \* a fenced row counts against the limit until the fence check frees it (admission.ex count/2)

VARIABLES
  ledger,    \* coding_reservations row per session: "none" | "busy" (starting, running, waiting, stopping) | "idle" | "releasing" | "fenced"
  lease,     \* the row's generation column: the lease of the latest cold start, 0 before any
  rowgen,    \* worker generation recorded with the row's process group
  owner,     \* the task's Live: "none" | "running" | "waiting" | "idle" | "unloading"
  asking,    \* a decision card is pending in the session
  alive,     \* the session's CLI process group exists
  pgen,      \* worker generation the process was launched in
  plea,      \* lease the process was launched on
  send,      \* a Send of the task: "none" | "read" (counted, not inserted) | "wait" (for a displaced owner) | "retry"
  seen,      \* the count a non-atomic admission read
  victim,    \* the session a waiting Send displaced
  unloadReq, \* a displacement asked this owner to unload ({:unload, generation})
  acks,      \* the worker's confirmed exits on their way to the store: <<session, lease, worker generation>>
  wgen,      \* the running worker's generation
  wup,       \* a worker runs
  reused     \* a follow-up has run in a kept process (for the witness)

vars == <<ledger, lease, rowgen, owner, asking, alive, pgen, plea, send, seen, victim,
          unloadReq, acks, wgen, wup, reused>>

CountedStates == {"busy", "idle", "releasing"} \cup (IF FencedCounts THEN {"fenced"} ELSE {})
Counted == {s \in Sessions : ledger[s] \in CountedStates}

(* The session's CLI answers through the running worker.                  *)
Serving(s) == wup /\ pgen[s] = wgen
Room == Cardinality(Counted) < Limit
Displaceable(s) ==
  {t \in Sessions \ {s} :
     IF IdleOnly THEN ledger[t] = "idle" ELSE ledger[t] \in {"busy", "idle"}}

TypeOK ==
  /\ ledger \in [Sessions -> {"none", "busy", "idle", "releasing", "fenced"}]
  /\ lease \in [Sessions -> 0..MaxLease]
  /\ rowgen \in [Sessions -> 0..MaxGen]
  /\ owner \in [Sessions -> {"none", "running", "waiting", "idle", "unloading"}]
  /\ asking \in [Sessions -> BOOLEAN]
  /\ alive \in [Sessions -> BOOLEAN]
  /\ pgen \in [Sessions -> 0..MaxGen]
  /\ plea \in [Sessions -> 0..MaxLease]
  /\ send \in [Sessions -> {"none", "read", "wait", "retry"}]
  /\ seen \in [Sessions -> 0..Cardinality(Sessions)]
  /\ victim \in [Sessions -> Sessions \cup {None}]
  /\ unloadReq \in [Sessions -> BOOLEAN]
  /\ acks \subseteq (Sessions \X (0..MaxLease) \X (0..MaxGen))
  /\ wgen \in 1..MaxGen
  /\ wup \in BOOLEAN
  /\ reused \in BOOLEAN

Init ==
  /\ ledger = [s \in Sessions |-> "none"]
  /\ lease = [s \in Sessions |-> 0]
  /\ rowgen = [s \in Sessions |-> 0]
  /\ owner = [s \in Sessions |-> "none"]
  /\ asking = [s \in Sessions |-> FALSE]
  /\ alive = [s \in Sessions |-> FALSE]
  /\ pgen = [s \in Sessions |-> 0]
  /\ plea = [s \in Sessions |-> 0]
  /\ send = [s \in Sessions |-> "none"]
  /\ seen = [s \in Sessions |-> 0]
  /\ victim = [s \in Sessions |-> None]
  /\ unloadReq = [s \in Sessions |-> FALSE]
  /\ acks = {}
  /\ wgen = 1
  /\ wup = TRUE
  /\ reused = FALSE

(* A Send of task s may begin a cold start: nothing of it is loaded.      *)
CanStart(s) ==
  /\ send[s] \in {"none", "retry"}
  /\ owner[s] = "none" /\ ledger[s] = "none" /\ lease[s] < MaxLease
  /\ wup

(* The begin's commit and the launch: a new lease, a process in the       *)
(* running worker's generation, its group recorded (Execution.launch,      *)
(* Live.begin, WorkerManager.authorize).                                   *)
Grant(s) ==
  /\ ledger' = [ledger EXCEPT ![s] = "busy"]
  /\ lease' = [lease EXCEPT ![s] = @ + 1]
  /\ rowgen' = [rowgen EXCEPT ![s] = wgen]
  /\ owner' = [owner EXCEPT ![s] = "running"]
  /\ alive' = [alive EXCEPT ![s] = TRUE]
  /\ pgen' = [pgen EXCEPT ![s] = wgen]
  /\ plea' = [plea EXCEPT ![s] = lease[s] + 1]
  /\ send' = [send EXCEPT ![s] = "none"]
  /\ unloadReq' = [unloadReq EXCEPT ![s] = FALSE]
  /\ UNCHANGED <<asking, seen, victim, acks, wgen, wup, reused>>

(* At the limit, once per Send: the transaction rolls back and, in the    *)
(* same store call, one idle session is marked releasing, still counted,  *)
(* and the owner the store watches for it is asked to unload it; the Send *)
(* waits for that owner to end (Admission.displacing/2, machine_store.ex  *)
(* displaced/2; Execution.retry/4).                                        *)
Displace(s) ==
  /\ send[s] # "retry"
  /\ \E t \in Displaceable(s) :
       /\ ledger' = [ledger EXCEPT ![t] = "releasing"]
       /\ unloadReq' = [unloadReq EXCEPT ![t] = TRUE]
       /\ victim' = [victim EXCEPT ![s] = t]
       /\ send' = [send EXCEPT ![s] = "wait"]
  /\ UNCHANGED <<lease, rowgen, owner, asking, alive, pgen, plea, seen, acks, wgen, wup, reused>>

(* No slot and nothing to displace, or the Send's second admission:       *)
(* code_capacity_full.                                                     *)
Refuse(s) ==
  /\ send[s] = "retry" \/ Displaceable(s) = {}
  /\ send' = [send EXCEPT ![s] = "none"]
  /\ UNCHANGED <<ledger, lease, rowgen, owner, asking, alive, pgen, plea, seen, victim,
                 unloadReq, acks, wgen, wup, reused>>

Full(s) == Displace(s) \/ Refuse(s)

(* Admission.execute({:reserve, claim}): count and insert in one          *)
(* transaction of the store's one writer.                                  *)
Admit(s) ==
  /\ CountUnderLock
  /\ CanStart(s)
  /\ IF Room THEN Grant(s) ELSE Full(s)

(* With CountUnderLock off: a fresh Send's count and insert are two steps. *)
ReadCount(s) ==
  /\ ~CountUnderLock
  /\ CanStart(s) /\ send[s] = "none"
  /\ send' = [send EXCEPT ![s] = "read"]
  /\ seen' = [seen EXCEPT ![s] = Cardinality(Counted)]
  /\ UNCHANGED <<ledger, lease, rowgen, owner, asking, alive, pgen, plea, victim, unloadReq,
                 acks, wgen, wup, reused>>

Insert(s) ==
  /\ send[s] = "read"
  /\ owner[s] = "none" /\ ledger[s] = "none" /\ wup
  /\ IF seen[s] < Limit THEN Grant(s) ELSE Full(s)

(* The displaced owner ended: the Send is admitted once more, displacing  *)
(* nothing (Execution.retry/4).                                           *)
WaitDone(s) ==
  /\ send[s] = "wait" /\ owner[victim[s]] = "none"
  /\ send' = [send EXCEPT ![s] = "retry"]
  /\ victim' = [victim EXCEPT ![s] = None]
  /\ UNCHANGED <<ledger, lease, rowgen, owner, asking, alive, pgen, plea, seen, unloadReq,
                 acks, wgen, wup, reused>>

(* The Send's 30 s bound on that wait (execution.ex @unload_ms): code_capacity_full. *)
GiveUp(s) ==
  /\ send[s] = "wait"
  /\ send' = [send EXCEPT ![s] = "none"]
  /\ victim' = [victim EXCEPT ![s] = None]
  /\ UNCHANGED <<ledger, lease, rowgen, owner, asking, alive, pgen, plea, seen, unloadReq,
                 acks, wgen, wup, reused>>

(* A follow-up with the choices the session was loaded with: the same     *)
(* lease and process (Execution.reuse, Live.follow and :resume,            *)
(* live.ex follow/5 and :resume). A releasing row refuses it (holder_busy).           *)
FollowUp(s) ==
  /\ send[s] = "none"
  /\ owner[s] = "idle" /\ ledger[s] = "idle" /\ alive[s] /\ ~unloadReq[s]
  /\ owner' = [owner EXCEPT ![s] = "running"]
  /\ ledger' = [ledger EXCEPT ![s] = "busy"]
  /\ reused' = TRUE
  /\ UNCHANGED <<lease, rowgen, asking, alive, pgen, plea, send, seen, victim, unloadReq,
                 acks, wgen, wup>>

Ask(s) ==
  /\ owner[s] = "running" /\ Serving(s)
  /\ owner' = [owner EXCEPT ![s] = "waiting"]
  /\ asking' = [asking EXCEPT ![s] = TRUE]
  /\ UNCHANGED <<ledger, lease, rowgen, alive, pgen, plea, send, seen, victim, unloadReq,
                 acks, wgen, wup, reused>>

Answer(s) ==
  /\ owner[s] = "waiting"
  /\ owner' = [owner EXCEPT ![s] = "running"]
  /\ asking' = [asking EXCEPT ![s] = FALSE]
  /\ UNCHANGED <<ledger, lease, rowgen, alive, pgen, plea, send, seen, victim, unloadReq,
                 acks, wgen, wup, reused>>

(* The turn completed with nothing running: the outcome is recorded with  *)
(* the row kept idle (Live.retain, live.ex retain/1; Admission.retire(:idle)). *)
EndIdle(s) ==
  /\ alive[s] /\ Serving(s)
  /\ IF RetainOnlyQuiet THEN owner[s] = "running" ELSE owner[s] \in {"running", "waiting"}
  /\ owner' = [owner EXCEPT ![s] = "idle"]
  /\ ledger' = [ledger EXCEPT ![s] = IF @ = "busy" THEN "idle" ELSE @]
  /\ UNCHANGED <<lease, rowgen, asking, alive, pgen, plea, send, seen, victim, unloadReq,
                 acks, wgen, wup, reused>>

(* Any other end of a turn (failed, stopped, completed with work still    *)
(* running, or unknown where the CLI ended without a result and its       *)
(* launch says that is not a failure): the CLI exits, the worker          *)
(* confirms it, and the settle releases the row. The owner's Stop of a    *)
(* waiting turn is one.                                                   *)
EndTurn(s) ==
  /\ \/ owner[s] = "running"
     \/ OwnersCanStop /\ owner[s] = "waiting"
  /\ Serving(s)
  /\ owner' = [owner EXCEPT ![s] = "none"]
  /\ asking' = [asking EXCEPT ![s] = FALSE]
  /\ alive' = [alive EXCEPT ![s] = FALSE]
  /\ ledger' = [ledger EXCEPT ![s] = "none"]
  /\ UNCHANGED <<lease, rowgen, pgen, plea, send, seen, victim, unloadReq, acks, wgen, wup, reused>>

(* Live.unload/1: the owner asks the worker to end the group. It first    *)
(* records the time of the close, which changes no row of the ledger.     *)
Unload(s) ==
  /\ owner' = [owner EXCEPT ![s] = "unloading"]
  /\ unloadReq' = [unloadReq EXCEPT ![s] = FALSE]
  /\ ledger' = IF ReleaseByProof THEN ledger ELSE [ledger EXCEPT ![s] = "none"]
  /\ UNCHANGED <<lease, rowgen, asking, alive, pgen, plea, send, seen, victim, acks, wgen, wup,
                 reused>>

Expire(s) == ExpiryTimer /\ owner[s] = "idle" /\ Unload(s)
Displaced(s) == owner[s] = "idle" /\ unloadReq[s] /\ Unload(s)
Revoked(s) == AccessCanBeRevoked /\ owner[s] = "idle" /\ Unload(s)

(* The worker kills the group and casts its confirmed exit, with the      *)
(* operation's lease and its own generation (record_exit,                  *)
(* worker_manager.ex record_exit/4).                                                 *)
Kill(s) ==
  /\ owner[s] = "unloading" /\ alive[s] /\ wup /\ pgen[s] = wgen
  /\ alive' = [alive EXCEPT ![s] = FALSE]
  /\ acks' = acks \cup {<<s, plea[s], pgen[s]>>}
  /\ UNCHANGED <<ledger, lease, rowgen, owner, asking, pgen, plea, send, seen, victim, unloadReq,
                 wgen, wup, reused>>

(* A kept CLI ends on its own; the worker confirms it the same way.       *)
ProcExit(s) ==
  /\ ProcessesCanExit
  /\ owner[s] = "idle" /\ alive[s] /\ wup /\ pgen[s] = wgen
  /\ alive' = [alive EXCEPT ![s] = FALSE]
  /\ acks' = acks \cup {<<s, plea[s], pgen[s]>>}
  /\ UNCHANGED <<ledger, lease, rowgen, owner, asking, pgen, plea, send, seen, victim, unloadReq,
                 wgen, wup, reused>>

(* Admission.execute({:reaped, ...}) (admission.ex reaped/5): it may arrive    *)
(* late, after a worker restart and a new lease on the same holder.        *)
StoreReap(a) ==
  /\ a \in acks
  /\ LET s == a[1]
         matches == IF AckMatchesGeneration THEN lease[s] = a[2] /\ rowgen[s] = a[3] ELSE TRUE
     IN ledger' = IF matches /\ ledger[s] \in {"idle", "releasing"}
                    THEN [ledger EXCEPT ![s] = "none"] ELSE ledger
  /\ acks' = acks \ {a}
  /\ UNCHANGED <<lease, rowgen, owner, asking, alive, pgen, plea, send, seen, victim, unloadReq,
                 wgen, wup, reused>>

(* The manager answers the owner only after the store took its exit; the  *)
(* owner then ends (Live.kept, live.ex kept/2).                               *)
OwnerExit(s) ==
  /\ owner[s] \in {"idle", "unloading"} /\ ~alive[s] /\ wup /\ pgen[s] = wgen
  /\ \A a \in acks : a[1] # s
  /\ owner' = [owner EXCEPT ![s] = "none"]
  /\ UNCHANGED <<ledger, lease, rowgen, asking, alive, pgen, plea, send, seen, victim, unloadReq,
                 acks, wgen, wup, reused>>

(* The owner's worker died: it ends unconfirmed, and the store's watch on *)
(* a kept session's owner marks its row releasing, still counted           *)
(* (machine_store.ex notice/2).                                                 *)
OwnerLost(s) ==
  /\ owner[s] \in {"idle", "unloading"} /\ (~wup \/ pgen[s] # wgen)
  /\ owner' = [owner EXCEPT ![s] = "none"]
  /\ ledger' = IF ledger[s] \in {"idle", "releasing"}
                 THEN [ledger EXCEPT ![s] = IF ReleaseByProof THEN "releasing" ELSE "none"]
                 ELSE ledger
  /\ UNCHANGED <<lease, rowgen, asking, alive, pgen, plea, send, seen, victim, unloadReq, acks,
                 wgen, wup, reused>>

(* A running or waiting turn whose worker died: Live settles it unknown   *)
(* and the ledger fences its row (Admission.retire(:fence)); its group is  *)
(* asked to end and killed after a short wait, so it may outlive the row's *)
(* fencing.                                                                *)
TurnLost(s) ==
  /\ owner[s] \in {"running", "waiting"} /\ ~Serving(s)
  /\ owner' = [owner EXCEPT ![s] = "none"]
  /\ asking' = [asking EXCEPT ![s] = FALSE]
  /\ ledger' = [ledger EXCEPT ![s] = "fenced"]
  /\ UNCHANGED <<lease, rowgen, alive, pgen, plea, send, seen, victim, unloadReq, acks, wgen,
                 wup, reused>>

(* The worker BEAM dies, with turns running, waiting, kept or unloading;  *)
(* each of its groups may outlive it. Casts it sent before dying still     *)
(* reach the store.                                                        *)
WorkerDies ==
  /\ WorkerCanDie /\ wup /\ wgen < MaxGen
  /\ wup' = FALSE
  /\ \E dead \in SUBSET {s \in Sessions : alive[s] /\ pgen[s] = wgen} :
       alive' = [s \in Sessions |-> IF s \in dead THEN FALSE ELSE alive[s]]
  /\ UNCHANGED <<ledger, lease, rowgen, owner, asking, pgen, plea, send, seen, victim, unloadReq,
                 acks, wgen, reused>>

WorkerRestart ==
  /\ ~wup
  /\ wup' = TRUE
  /\ wgen' = wgen + 1
  /\ UNCHANGED <<ledger, lease, rowgen, owner, asking, alive, pgen, plea, send, seen, victim,
                 unloadReq, acks, reused>>

(* A group that outlived its worker ends later, unseen by any worker.     *)
OrphanEnds(s) ==
  /\ WorkerCanDie
  /\ alive[s] /\ (~wup \/ pgen[s] # wgen)
  /\ alive' = [alive EXCEPT ![s] = FALSE]
  /\ UNCHANGED <<ledger, lease, rowgen, owner, asking, pgen, plea, send, seen, victim, unloadReq,
                 acks, wgen, wup, reused>>

(* Recovery.pass (recovery.ex pass/1): a releasing or fenced row whose group  *)
(* is gone (the group check's esrch) is released; a present group stays    *)
(* held.                                                                   *)
Fence(s) ==
  /\ FenceCheck
  /\ ledger[s] \in {"releasing", "fenced"} /\ ~alive[s]
  /\ ledger' = [ledger EXCEPT ![s] = "none"]
  /\ UNCHANGED <<lease, rowgen, owner, asking, alive, pgen, plea, send, seen, victim, unloadReq,
                 acks, wgen, wup, reused>>

(* Every Send has been answered, every owner has ended, every exit has   *)
(* reached the store, and each session has used its cold starts or holds  *)
(* a releasing or fenced row, which stays counted until it is proven gone. *)
Done ==
  /\ \A s \in Sessions :
       /\ owner[s] = "none" /\ send[s] = "none"
       /\ ledger[s] \in {"releasing", "fenced"} \/ (lease[s] = MaxLease /\ ledger[s] = "none")
  /\ acks = {} /\ wup

Next ==
  \/ \E s \in Sessions :
       \/ Admit(s) \/ ReadCount(s) \/ Insert(s) \/ WaitDone(s) \/ GiveUp(s)
       \/ FollowUp(s) \/ Ask(s) \/ Answer(s) \/ EndIdle(s) \/ EndTurn(s)
       \/ Expire(s) \/ Displaced(s) \/ Revoked(s) \/ Kill(s) \/ ProcExit(s)
       \/ OwnerExit(s) \/ OwnerLost(s) \/ TurnLost(s) \/ OrphanEnds(s) \/ Fence(s)
  \/ \E a \in acks : StoreReap(a)
  \/ WorkerDies \/ WorkerRestart
  \/ Done /\ UNCHANGED vars

(* Fairness only on what Fermix itself drives: the owner's timer and its  *)
(* callbacks, the worker, the store and its fence check.                   *)
Fairness ==
  /\ \A s \in Sessions :
       /\ WF_vars(Expire(s)) /\ WF_vars(Displaced(s)) /\ WF_vars(Kill(s))
       /\ WF_vars(OwnerExit(s)) /\ WF_vars(OwnerLost(s)) /\ WF_vars(TurnLost(s))
       /\ WF_vars(Fence(s))
  /\ \A a \in Sessions \X (0..MaxLease) \X (0..MaxGen) : WF_vars(StoreReap(a))
  /\ WF_vars(WorkerRestart)

Spec == Init /\ [][Next]_vars /\ Fairness

---------------------------------------------------------------------------
(* "Each execution computer gets one Code session per full 2 GB of total *)
(* memory" and "starting, running, waiting, stopping, idle and releasing  *)
(* each count once" (design, Capacity; coding_reservations).               *)
CountedWithinLimit == Cardinality(Counted) <= Limit

(* "Never ... kill a running agent"; "a waiting decision is never idle"   *)
(* (design, At the limit; When a session counts): a session whose turn    *)
(* runs or waits for an answer is never idle or releasing.                 *)
ActiveNeverDisplaced ==
  \A s \in Sessions : (owner[s] \in {"running", "waiting"} \/ asking[s]) => ledger[s] = "busy"

(* "Confirm release against the same worker generation before reassigning *)
(* its slot. An uncertain release stays counted until reconciled": every  *)
(* CLI group that exists holds a counted row, so a stale or uncertain     *)
(* release never frees a slot another session then takes.                  *)
LiveProcessesCounted == \A s \in Sessions : alive[s] => s \in Counted

(* "Count a retained agent as idle until unloaded ... The retention timer *)
(* never limits active work": every idle session is eventually reused or  *)
(* unloads.                                                                *)
IdleEventuallyLeaves == \A s \in Sessions : (ledger[s] = "idle") ~> (ledger[s] # "idle")

(* "An uncertain release stays counted until reconciled": a releasing or *)
(* fenced row whose group is gone is eventually released.                  *)
ReleasingEventuallyFreed ==
  \A s \in Sessions : (ledger[s] \in {"releasing", "fenced"} /\ ~alive[s]) ~> (ledger[s] = "none")

---------------------------------------------------------------------------
(* Witnesses: each is "the scenario never happens"; TLC breaking it shows *)
(* the scenario is reachable.                                              *)
Witness_Displacement == \A s \in Sessions : send[s] # "wait"
Witness_Reuse == ~reused
Witness_LateAck == ~\E a \in acks : lease[a[1]] > a[2]
Witness_WorkerDiesMidRelease == ~\E s \in Sessions : owner[s] = "unloading" /\ ~wup
Witness_FencedTurnOutlives == ~\E s \in Sessions : ledger[s] = "fenced" /\ alive[s]
=============================================================================
