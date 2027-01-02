-------------------------- MODULE HarnessDelivery --------------------------
(***************************************************************************)
(* How ONE local coding-harness run's outcome reaches the owner: the Run   *)
(* reporting its end (or crashing), the Harness.Manager writing the one    *)
(* terminal ledger row (which also leases the row to the Manager's inline  *)
(* first attempt), running the memory write-back and handing the outcome   *)
(* off (a continuation turn, an inline text, or a dead letter), the        *)
(* DeliveryWorker's 30 s outbox tick, a Manager crash with its             *)
(* :rest_for_one restart and boot reconciliation, the owner's cancel of an *)
(* active row the Manager no longer tracks, and sends that fail or time    *)
(* out after they landed. The Manager can crash at every step, including  *)
(* between the terminal write and the write-back, and during the           *)
(* write-back itself (a second Repo call). A terminal write that fails is  *)
(* written again on the Manager's bounded repair schedule.                 *)
(*                                                                         *)
(* Not modelled:                                                           *)
(* - admission and its refusals (the row starts admitted, the Run started) *)
(* - the vendor-config tripwire (Harness.VendorConfig): its fingerprint    *)
(*   and its gate belong to admission. Before each terminal write the      *)
(*   Manager asks the machine store what the run's checks hold by now and  *)
(*   re-fingerprints its directories in the same callback (bounded store   *)
(*   calls, file reads, and a git status with a 5 s timeout where the      *)
(*   config changed); the result is one more ledger field of that write,   *)
(*   and the lease clock starts after it (with_vendor_config_changes/4)    *)
(*   The executor records an outstanding project setting in the same      *)
(*   transaction as machine settlement. The owner's separate Code         *)
(*   acknowledgement cannot clear a delivery lease or admit a chat turn.   *)
(* - the owner's cancel of a TRACKED run, and /stop: for a framework       *)
(*   origin they only choose the "text" hand-off; for a client-owned       *)
(*   origin a depth-capped row, or one with no dispatcher, is              *)
(*   dead-lettered with no send at all (manager.ex:694-699, :705-709,      *)
(*   :756-762). The cancel of an UNTRACKED row is modelled                 *)
(*   (OwnerCancelUntracked), including its owner-halt dead letter.         *)
(* - the continuation depth cap itself (a pure per-row rule; ExUnit)       *)
(* - delivery_mode "none" and "local", which succeed without a channel     *)
(*   send (delivery.ex:70-72)                                              *)
(* - the files a run left, which the Manager and the worker read before a  *)
(*   send (the reply; of a run that went through Code its report too:      *)
(*   deliver_to_channel/2, Continuation.dispatch/4): local reads that      *)
(*   write no row, and one that fails leaves only its words out            *)
(* - advisory notices, those of a run that goes through Code among them,   *)
(*   and telemetry                                                         *)
(* - what the harness of a run that goes through Code asks its chat: each  *)
(*   question is a send of its own, by that run's process (delivery.ex     *)
(*   question/3), which writes no row and is not tried by the worker, and  *)
(*   the owner's answer only passes through the Manager, which hands it on *)
(*   and waits for nothing (manager.ex answer/3)                           *)
(* - admission in the machine ledger, including the interval before the    *)
(*   home accepts a run. Pending routes cannot dispatch. The status here   *)
(*   is the home delivery projection. A machine commit alone enables no    *)
(*   delivery. Reconciliation projects the recorded outcome if the first  *)
(*   home transaction did not commit. Sign-in marks confer no lease.       *)
(*   The manager pages pending claims for its own executor separately.    *)
(*   A pending scan failure does not suppress the published-run scan.     *)
(*   Rechecking fenced groups after reconciliation changes no delivery.   *)
(* - a run that goes through Code (its row's rail is "code"), whose work   *)
(*   is a turn of a session there (one_shot.ex may_begin/2). No harness is *)
(*   offered that way yet. The machine ledger ends it with its turn, and   *)
(*   refuses the Manager's terminal write until then. Its process          *)
(*   (session_run.ex) only follows that record. As it hears of the turn it *)
(*   writes first_event_at to the row (Ledger.began/4), as a local run     *)
(*   does at its first event, and no step here reads that. So where the    *)
(*   process of a local run decides its end, another one is started, a     *)
(*   bounded number of times: at a DOWN of any reason, at a terminal write *)
(*   that failed, at boot, and at a cancel with no process there           *)
(*   (manager.ex follow_later/4, reconcile_row/2, request_cancel/3). Its   *)
(*   report then goes through the one terminal write modelled here. After  *)
(*   that write the machine ledger drops its copy of what the turn left    *)
(*   (report_taken/3), or the next boot has it dropped (follow_untaken/1), *)
(*   which changes no row and sends nothing                                *)
(* - the worker's backoff clock and max-age rule (a rescheduled row is     *)
(*   simply due again at a later tick)                                     *)
(* - the hand-off lease's length: the lease is a flag here, and its end    *)
(*   waits for the Manager's hand-off (see LeaseEnds). That the length     *)
(*   covers the hand-off is checked by ExUnit ("the lease outlasts the     *)
(*   longest inline hand-off", manager_test.exs), not by TLC               *)
(* - a failed delivery mark (an error other than a Repo timeout: logged;   *)
(*   the row stays pending, the same at-least-once resend an accepted      *)
(*   send's timeout gives)                                                 *)
(* - the DeliveryWorker's Repo timeouts, each a step modelled here. The    *)
(*   worker passes on_timeout: :error (Repo.periodic_opts/2,               *)
(*   delivery_worker.ex:85-86), so a call past its 5 s budget returns      *)
(*   {:error, :repo_timeout} (repo.ex:5608-5616) and it does not exit. A   *)
(*   timed-out tick read (delivery_worker.ex:116-118) ends the tick with a *)
(*   log line: a stutter, and the fairness on WkrStep assumes a later      *)
(*   tick's read is answered in time. A timed-out mark (:216-225) is not a *)
(*   failed mark: the Repo serves requests in arrival order and still runs *)
(*   one whose caller gave up (repo.ex call/2; the worker marks none of    *)
(*   its requests skip_when_late, which would let the Repo skip a late     *)
(*   one), so the UPDATE lands where the wait would have put it, before    *)
(*   the worker's next request.                                            *)
(*   The worker reads the answer only to log it, so the mark is WkrResolve *)
(*   or WkrDeadLetter, the worker's return to idle ordered after the write *)
(* - the DeliveryWorker crashing on its own                                *)
(* - other runs (the Manager and the worker each handle one run at a       *)
(*   time, so one run covers the interleavings that matter)                *)
(*                                                                         *)
(* One step = one indivisible thing in the code: one GenServer callback    *)
(* up to its next call into another process, one Memory.Repo call for      *)
(* the home projection, or one effect at a platform.                       *)
(***************************************************************************)
\* SOURCE: apps/fermix_core/lib/fermix_core/harness/manager.ex @ 529d93ca670e
\* SOURCE: apps/fermix_core/lib/fermix_core/harness/delivery_worker.ex @ b6da6ecba368
\* SOURCE: apps/fermix_core/lib/fermix_core/harness/continuation.ex @ 56c7cf1d1e01
\* SOURCE: apps/fermix_core/lib/fermix_core/harness/continuation_dispatcher.ex @ 9f8f4fdff5b4
\* SOURCE: apps/fermix_core/lib/fermix_core/harness/delivery.ex @ 648eb506e9a2
\* SOURCE: apps/fermix_core/lib/fermix_core/delivery/frozen_send.ex @ de266c7fa558
\* SOURCE: apps/fermix_core/lib/fermix_core/delivery/continuation.ex @ c047f32f2360
\* SOURCE: apps/fermix_core/lib/fermix_core/coding/store/one_shot.ex @ 3b1f5999de86
\* SOURCE: apps/fermix_core/lib/fermix_core/harness/ledger.ex @ fe922cb550c3
\* SOURCE: apps/fermix_core/lib/fermix_core/coding/home/cutover.ex#for_run,published @ 6ff15aa3ab3a
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/repo/coding_sql.ex#run_route,published_run @ a18af8f9c25e
\* SOURCE: apps/fermix_core/lib/fermix_core/harness/memory_writeback.ex @ d85eb40385ad
\* SOURCE: apps/fermix_core/lib/fermix_core/harness/supervisor.ex @ 3d9ec8eecbf0
\* SOURCE: apps/fermix_core/lib/fermix_core/harness/run_supervisor.ex @ 433302eb5530
\* SOURCE: apps/fermix_core/lib/fermix_core/harness/run.ex @ 30ddd3579cee
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/repo.ex#call,request_message,deadline_after,deadline_passed?,periodic_opts,call_or_timeout_error,request_name,admit_harness_run,admit_harness_run_tx,admit_harness_run_in_tx,project_terminal_run,insert_harness_run_row,terminalize_harness_run,terminalize_harness_run_row,update_harness_run,update_harness_run_row,pending_harness_deliveries,fetch_pending_harness_deliveries,active_harness_runs,fetch_active_harness_runs,normalize_harness_run_attrs,upsert_memory,@harness_runs_schema_sql,@harness_active_status_sql @ 1a3f70d4793d
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/repo.ex#interpret_harness_terminalize,harness_terminalize_rejection,harness_run_set_clause,harness_run_set_entry,@harness_run_timestamp_cols @ 4b5ebe58876d
\* SOURCE: apps/fermix_core/lib/fermix_core/delivery/channel_send.ex @ 9b06289e25ae
\* SOURCE: apps/fermix_channels/lib/fermix_channels/harness/continuation_dispatcher.ex @ 897f25273ee2
\* SOURCE: apps/fermix_channels/lib/fermix_channels/gateway.ex#ingest,do_deliver_to_agent @ a988106fa5ca
EXTENDS Naturals, Sequences

CONSTANTS
    Origins,        \* hand-off kinds to explore, a subset of {"chat", "text", "client"}:
                    \*   "chat"   chat origin inside the chain cap: continuation dispatch
                    \*   "text"   scheduled origin, capped chain, owner halt or no
                    \*            dispatcher on a framework channel: inline text
                    \*   "client" client-owned (ACP) origin inside the chain cap:
                    \*            continuation, else dead letter
    MaxAttempts,       \* the worker's dead-letter cap (delivery_max_attempts, default 20)
    MaxManagerCrashes, \* how many times the Manager may die in one behaviour
    MaxRepairs,        \* the repair's passes after a failed terminal write
                       \* (@repair_waits, eight in the code)
    MaxWriteFailures,  \* how many terminal writes may fail in one behaviour
    \* Environment switches: what may happen.
    RunsCanCrash,            \* the Run raises before it reports (abnormal DOWN)
    ManagerCanCrash,         \* the Manager dies and its supervisor restarts it
    SendsCanFail,            \* a text send or a dispatch is refused, or the watchdog
                             \* fires before the platform or gateway accepted it
    AcceptedSendsCanTimeOut, \* the watchdog fires AFTER the platform or gateway
                             \* accepted: with_timeout cannot tell (channel_send.ex:219-240)
    TerminalWriteCanFail,    \* the terminal UPDATE returns an error (SQLite busy, I/O, full)
    ReconcileScanCanFail,    \* the scan of published runs (Ledger.active_runs) fails.
                             \* Its error leaves the row active (manager.ex:1024-1045,
                             \* :1054-1057)
    LeaseCanLapse,           \* the hand-off lease ends while the Manager is still inside
                             \* its hand-off: a laptop sleep or a wall-clock jump moves the
                             \* wall clock past next_delivery_at while BEAM timers pause
    OwnerCancels,            \* the owner cancels (cancel_coding_run) a run the Manager
                             \* no longer tracks
    \* Mechanism switches: what the code does about it. TRUE is the real code;
    \* a check switches one off to show a property rests on it.
    CleanDownDropsOnly,    \* a :normal/:shutdown DOWN only drops the monitor (manager.ex:588)
    IgnoresUntrackedRun,   \* every terminalization outcome ends in drop_run (manager.ex:644,
                           \* :622, :659, :811-821), and a report or DOWN for a run no
                           \* longer tracked is ignored (:565-567, :586-587, :594-596)
    GuardedTerminalUpdate, \* the terminal UPDATE only matches an active row (repo.ex:10043-10049);
                           \* :already_terminal is dropped (manager.ex:622, :655-660)
    RestForOne,            \* a Manager crash also restarts RunSupervisor and DeliveryWorker
                           \* (supervisor.ex:45-52), killing every live Run first
    ReconcilesAtBoot,      \* the restarted Manager finalizes active rows interrupted
                           \* (manager.ex:211-215, :1024-1052)
    CrashDownTerminalizes, \* an abnormal Run DOWN terminalizes failed/run_crashed
                           \* (manager.ex:585-602)
    MarksDelivered,        \* a successful hand-off marks the row delivered
                           \* (manager.ex:713, :718-725, :789, :794-804)
    ClientDeadLetters,     \* a failed client-owned dispatch dead-letters the row with its
                           \* named cause (manager.ex:732-738, :766-781)
    WorkerDrainsOutbox,    \* the worker selects terminal rows still pending
                           \* (delivery_worker.ex:113-156, repo.ex:10166-10182)
    DeadLetterCap,         \* the worker dead-letters at MaxAttempts (delivery_worker.ex:162-174)
    LeasesFirstAttempt,    \* the terminal write leases the row to the Manager's inline first
                           \* attempt: next_delivery_at = now + @handoff_lease_ms in the same
                           \* guarded UPDATE (terminalize_and_notify/4, manager.ex:610-629,
                           \* :93-105), and the worker selects only due rows (repo.ex:10175)
    SendsDieWithCaller,    \* a with_timeout sender is spawned linked to its caller
                           \* (Process.spawn [:link, :monitor], channel_send.ex:219-224), so a
                           \* caller that dies takes a sender still in flight with it
    CancelsStrandedRow,    \* an owner cancel of an active row the Manager does not
                           \* track terminalizes it cancelled (cancel_untracked/3,
                           \* manager.ex:547-560)
    RepairsWrite,          \* a failed terminal write is written again on the Manager's
                           \* bounded repair schedule (after_terminalize_error/5,
                           \* repair/2, repair_pass/1); off, the code before: a local
                           \* run's row stayed active until the owner or the next start
    WorkerDeadLettersClient \* the worker dead-letters a client-owned row it selects as
                           \* :handoff_unrecorded and sends nothing (process_row/3,
                           \* delivery_worker.ex:134-149; Delivery.client_owned?/1,
                           \* delivery.ex:61). Off, it is the code before the fix: a
                           \* send ChannelSend refuses, rescheduled up to the cap

VARIABLES
    origin,      \* SQLite row: origin_kind / client_origin, frozen at admission
    rpc,         \* the Harness.Run process: "running" or "gone"
    runStale,    \* Run state: its :manager pid belongs to a dead Manager
    reported,    \* history: the Run sent its terminal report (run.ex:672)
    mbox,        \* Manager mailbox: the Run's report and DOWN messages, in order
    mpc,         \* Manager: which callback it is in (see MgrStates)
    mgrCrashes,  \* environment bound: Manager crashes so far
    tracked,     \* Manager state: the run is in its runs / run_monitors maps (manager.ex:408-419)
    wpc,         \* DeliveryWorker: "idle" between ticks, "sending" inside send_row,
                 \* "dead_lettering" with a client-owned row selected, its dead
                 \* letter not yet written
    wsnap,       \* DeliveryWorker: delivery_attempts in the row it selected
    snd,         \* snd[c]: the with_timeout sender process caller c is waiting on
    orphans,     \* orphans[k]: senders of kind k still in flight whose caller died
    status,      \* SQLite row: "active" or the terminal status written
    delivery,    \* SQLite row: delivery_status
    attempts,    \* SQLite row: delivery_attempts
    lastError,   \* SQLite row: last_delivery_error: "none", "named" (Manager), "worker"
                 \* (a failed worker send) or "unrecorded" (:handoff_unrecorded)
    leased,      \* SQLite row + clock: next_delivery_at is the hand-off lease, still ahead
    texts,       \* visible to the owner: text messages received for this run (capped at 2)
    turns,       \* visible to the owner: continuation turns ingested for this run (capped at 2)
    writes,      \* history: successful terminal writes (capped at 2)
    clientCause, \* history: the Manager named a client-owned row's cause (a failed
                 \* dispatch it saw, or an owner halt)
    confirmedTurn, \* history: the Manager saw its continuation dispatch answer :ok
    lied,        \* history: an owner cancel of an active row was answered :already_terminal
    owed,        \* Manager state: the outcome its repair still owes the row ("none": no
                 \* repair armed)
    tries,       \* Manager state: the repair passes armed so far
    fails        \* environment bound: terminal writes that failed so far

\* History variables (reported, writes, clientCause, confirmedTurn, lied) are
\* read by no process: they record what already happened so the properties
\* can refer to the past.
runVars   == <<rpc, runStale, reported>>
repVars   == <<owed, tries, fails>>
mgrVars   == <<mbox, mpc, mgrCrashes, tracked, repVars>>
wkrVars   == <<wpc, wsnap>>
sndVars   == <<snd, orphans>>
rowVars   == <<status, delivery, attempts, lastError, leased>>
seenVars  == <<texts, turns>>
ghostVars == <<writes, clientCause, confirmedTurn, lied>>
vars == <<origin, runVars, mgrVars, wkrVars, sndVars, rowVars, seenVars, ghostVars>>

Callers   == {"mgr", "wkr"}
Kinds     == {"text", "turn"}
MgrStates == {"idle",        \* waiting for a message
              "reconcile",   \* restarted: handle_continue(:reconcile) still to run
              "reconciling", \* active_runs returned this row; terminalize it next
              "writeback",   \* terminal row written; memory write-back still to run
              "handoff"}     \* inside hand_off_outcome, waiting on its sender
Messages  == {"report", "down_normal", "down_crash"}

TypeOK ==
    /\ origin \in Origins
    /\ rpc \in {"running", "gone"}
    /\ runStale \in BOOLEAN /\ reported \in BOOLEAN
    /\ mbox \in Seq(Messages) /\ Len(mbox) <= 2
    /\ mpc \in MgrStates
    /\ mgrCrashes \in 0..MaxManagerCrashes
    /\ tracked \in BOOLEAN
    /\ wpc \in {"idle", "sending", "dead_lettering"} /\ wsnap \in 0..MaxAttempts
    /\ snd \in [Callers -> {"none", "flying", "landed"}]
    /\ orphans \in [Kinds -> 0..(1 + MaxManagerCrashes)]
    /\ status \in {"active", "result", "crashed", "interrupted", "cancelled"}
    /\ delivery \in {"pending", "delivered", "dead_letter"}
    /\ attempts \in 0..MaxAttempts
    /\ lastError \in {"none", "named", "worker", "unrecorded"}
    /\ leased \in BOOLEAN
    /\ texts \in 0..2 /\ turns \in 0..2 /\ writes \in 0..2
    /\ clientCause \in BOOLEAN /\ confirmedTurn \in BOOLEAN /\ lied \in BOOLEAN
    /\ owed \in {"none", "result", "crashed", "interrupted", "cancelled"}
    /\ tries \in 0..MaxRepairs /\ fails \in 0..MaxWriteFailures

-----------------------------------------------------------------------------
Min(a, b) == IF a < b THEN a ELSE b
Sat(n)    == Min(n, 2)

\* What the Manager's hand-off sends (hand_off_outcome/3, manager.ex:679-684):
\* a chat or client-owned origin dispatches a continuation turn, the rest a
\* text. A cancelled row is an owner halt and never continues
\* (not_continuable_reason/1, :705): a framework origin gets the inline text.
MgrKind == IF origin = "text" \/ status = "cancelled" THEN "text" ELSE "turn"
SenderKind(c) == IF c = "mgr" THEN MgrKind ELSE "text"

\* A client-owned origin's owner halt has no text path: no_continuation/3
\* dead-letters it as :owner_halt with no send (manager.ex:756-762).
OwnerHaltDeadLetters == origin = "client" /\ status = "cancelled"

\* With WorkerDeadLettersClient off, the worker sends a client-owned origin a
\* text, and it is refused inside its sender before anything is dispatched:
\* ChannelSend has no adapter for "acp"
\* (config.exs:117-125), so resolve_adapter answers
\* {:error, {:unsupported_delivery_platform, "acp"}} (channel_send.ex:312-321).
\* The Manager's continuation dispatch to that origin can land.
CanLand(c) == c = "mgr" \/ origin /= "client"

Notify(kind) ==
    IF kind = "text"
    THEN texts' = Sat(texts + 1) /\ UNCHANGED turns
    ELSE turns' = Sat(turns + 1) /\ UNCHANGED texts

-----------------------------------------------------------------------------
(* The Harness.Run process. It receives the same terminal message from    *)
(* the private coding worker. A crash can leave a workspace fenced until  *)
(* that worker confirms the original group was reaped. Lock ownership is  *)
(* separate from the delivery projection in this model.                    *)

\* handle_info({:command_host_exit, ...}) -> report_and_stop/3 (run.ex:125-131,
\* :644-649): send {:harness_report_terminal, ...} to the :manager pid, then
\* stop :normal, which queues a :normal DOWN behind it (Process.monitor,
\* manager.ex:409). A report to a dead Manager's pid is dropped.
RunReports ==
    /\ rpc = "running"
    /\ rpc' = "gone"
    /\ reported' = TRUE
    /\ mbox' = IF runStale THEN mbox ELSE mbox \o <<"report", "down_normal">>
    /\ UNCHANGED <<origin, runStale, mpc, mgrCrashes, tracked, repVars, wkrVars,
                   sndVars, rowVars, seenVars, ghostVars>>

\* The Run raises before its report: only an abnormal DOWN reaches the
\* Manager (manager.ex:244-246). After report_and_stop it cannot crash:
\* terminate/2 only closes an already-nil spool (run.ex:169, :720).
RunCrashes ==
    /\ RunsCanCrash
    /\ rpc = "running"
    /\ rpc' = "gone"
    /\ mbox' = IF runStale THEN mbox ELSE Append(mbox, "down_crash")
    /\ UNCHANGED <<origin, runStale, reported, mpc, mgrCrashes, tracked, repVars,
                   wkrVars, sndVars, rowVars, seenVars, ghostVars>>

-----------------------------------------------------------------------------
(* The Harness.Manager process                                             *)
(*                                                                         *)
(*   idle --report/DOWN/cancel--> [terminal write] --ok--> writeback -->   *)
(*     ^                        | error, :already_terminal       handoff   *)
(*     +------------------------+----------------------------------+       *)
(*   crash --> reconcile --> reconciling --> [terminal write] ...          *)
(*   idle with an outcome owed --repair--> [terminal write] ...            *)

\* The Manager acts on a report or DOWN only for a run it still tracks,
\* unless that layer is switched off.
Knows == tracked \/ ~IgnoresUntrackedRun

\* terminalize_and_notify/4 (manager.ex:610-635) calls Ledger.terminalize
\* (ledger.ex:188-203). A published run resolves the original executor
\* (cutover.ex:31, coding_sql.ex:350). Only a confirmed machine outcome
\* reaches project_terminal_run/4 in the home writer (repo.ex:10016).
\* terminalize_harness_run_row/4 updates status, outcome fields, completed_at
\* and the first delivery lease together, guarded by active status. A worker
\* cannot select the pending row until that lease ends. The three branches
\* model failure before home commit, success and a prior terminal commit.
\* What a failed write leaves owed (after_terminalize_error/5, repair/2): the
\* outcome, which the repair writes again (MgrRepair). The first failure arms
\* the repair's first pass; a failure while one is armed joins it with its
\* outcome. A failed pass arms the next, and after its last pass the repair
\* gives up and leaves the row to the next start (repaired/2).
OweAfterFailure(st, repairing) ==
    IF ~RepairsWrite THEN UNCHANGED <<owed, tries>>
    ELSE IF ~repairing
         THEN owed' = st /\ tries' = IF owed = "none" THEN 1 ELSE tries
         ELSE IF tries < MaxRepairs
              THEN tries' = tries + 1 /\ UNCHANGED owed
              ELSE owed' = "none" /\ tries' = 0

\* A pass that wrote the row, or found it terminal, ends the repair; any
\* other write leaves an armed repair to find the row terminal on its pass.
OweAfterWrite(repairing) ==
    IF repairing THEN owed' = "none" /\ tries' = 0 ELSE UNCHANGED <<owed, tries>>

TerminalWrite(st, repairing) ==
    \/ /\ TerminalWriteCanFail /\ fails < MaxWriteFailures
       \* after_terminalize_error/5: log, drop_run and
       \* repair/2 (manager.ex). The row stays active.
       /\ fails' = fails + 1
       /\ mpc' = "idle"
       /\ tracked' = FALSE
       /\ OweAfterFailure(st, repairing)
       /\ UNCHANGED <<status, writes, leased>>
    \/ /\ status = "active" \/ ~GuardedTerminalUpdate
       \* {:ok, row} -> post_terminal/5 (manager.ex:621, :639-645).
       /\ status' = st
       /\ writes' = Sat(writes + 1)
       /\ leased' = LeasesFirstAttempt
       /\ mpc' = "writeback"
       /\ OweAfterWrite(repairing)
       /\ UNCHANGED <<tracked, fails>>
    \/ /\ status /= "active" /\ GuardedTerminalUpdate
       \* {:error, :already_terminal} -> resolve_after_race: drop, never
       \* re-deliver or re-continue (manager.ex:622, :655-660).
       /\ mpc' = "idle"
       /\ tracked' = FALSE
       /\ OweAfterWrite(repairing)
       /\ UNCHANGED <<status, writes, leased, fails>>

TerminalWriteKeeps == UNCHANGED <<mpc, status, writes, tracked, leased, repVars>>

MgrKeeps == UNCHANGED <<origin, runVars, mgrCrashes, wkrVars, sndVars, delivery,
                        attempts, lastError, seenVars, clientCause, confirmedTurn, lied>>

\* handle_info({:harness_report_terminal, ...}) -> finalize_reported/4
\* (manager.ex:240-242, :564-575); an untracked run's report is only logged
\* (log_unknown_report, :557-563). "result" stands for every outcome a Run
\* reports, an unconfirmed worker end included: Run.classify_host_result/3
\* records that one interrupted with the worker's reason, and the write and
\* hand-off are the same.
MgrReport ==
    /\ mpc = "idle" /\ mbox /= <<>> /\ Head(mbox) = "report"
    /\ mbox' = Tail(mbox)
    /\ IF Knows THEN TerminalWrite("result", FALSE) ELSE TerminalWriteKeeps
    /\ MgrKeeps

\* handle_info({:DOWN, ...}) -> handle_down/3 (manager.ex:244-246, :585-591):
\* a DOWN for an untracked run finds no monitor (:586-587); a :normal or
\* :shutdown DOWN only drops the monitor (:588).
MgrCleanDown ==
    /\ mpc = "idle" /\ mbox /= <<>> /\ Head(mbox) = "down_normal"
    /\ mbox' = Tail(mbox)
    /\ IF Knows /\ ~CleanDownDropsOnly
       THEN TerminalWrite("crashed", FALSE)
       ELSE TerminalWriteKeeps
    /\ MgrKeeps

\* An abnormal DOWN -> mark_run_crashed/2 -> terminalize failed/run_crashed
\* (manager.ex:589, :593-602, :850-857).
MgrCrashDown ==
    /\ mpc = "idle" /\ mbox /= <<>> /\ Head(mbox) = "down_crash"
    /\ mbox' = Tail(mbox)
    /\ IF Knows /\ CrashDownTerminalizes
       THEN TerminalWrite("crashed", FALSE)
       ELSE TerminalWriteKeeps
    /\ MgrKeeps

\* handle_continue(:reconcile) calls reconcile/1 (manager.ex:214,1588).
\* Ledger.active_runs/1 reads the home projection (ledger.ex:254,
\* repo.ex:10143) even if pending claim recovery failed. An active scan
\* failure is logged by log_reconcile_scan_error/2 (manager.ex:1054).
MgrReconcileScan ==
    /\ mpc = "reconcile"
    /\ \/ mpc' = IF ReconcilesAtBoot /\ status = "active" THEN "reconciling" ELSE "idle"
       \/ ReconcileScanCanFail /\ mpc' = "idle"
    /\ UNCHANGED <<origin, runVars, mbox, mgrCrashes, tracked, repVars, wkrVars,
                   sndVars, rowVars, seenVars, ghostVars>>

\* reconcile_row/2 for a local starting/running row: terminalize it
\* interrupted, then the same post_terminal (manager.ex:1049-1052,1283).
MgrReconcileRow ==
    /\ mpc = "reconciling"
    /\ TerminalWrite("interrupted", FALSE)
    /\ UNCHANGED mbox
    /\ MgrKeeps

\* handle_info({:harness_repair, token}) -> repair_pass/1 (manager.ex): the
\* Manager's own timer, served between callbacks like a message. It writes
\* the owed outcome again with no run info (write_again/2), and a written
\* row goes on to the same write-back and hand-off. The pass first runs
\* Ledger.recover_pending, which settles the claims of runs the home never
\* published: admission, not modelled.
MgrRepair ==
    /\ mpc = "idle" /\ owed /= "none"
    /\ TerminalWrite(owed, TRUE)
    /\ UNCHANGED mbox
    /\ MgrKeeps

\* The rest of post_terminal/5 (manager.ex:639-646): run_complete/run_error
\* telemetry, then MemoryWriteback.write, which for a completed run is a
\* second Repo call, Repo.upsert_memory (memory_writeback.ex:46-52, :159);
\* then hand_off_outcome spawns the text send or the continuation dispatch
\* under ChannelSend.with_timeout (deliver_to_channel, delivery.ex:111-117 ->
\* FrozenSend.send_text/3, frozen_send.ex:22-46; continuation.ex:142-154)
\* and waits. The Manager can crash before this step (no sender exists yet).
\* An owner halt of a client-owned row instead dead-letters it as :owner_halt
\* with no send: dead_letter/3, one Repo call (manager.ex:756-762,
\* :766-781); the write-back skips a row that did not complete
\* (memory_writeback.ex:46-52), so that is this step's only Repo call.
MgrWriteback ==
    /\ mpc = "writeback"
    /\ IF OwnerHaltDeadLetters
       THEN /\ mpc' = "idle"
            /\ tracked' = FALSE
            /\ delivery' = "dead_letter" /\ lastError' = "named" /\ clientCause' = TRUE
            /\ UNCHANGED snd
       ELSE /\ mpc' = "handoff"
            /\ snd' = [snd EXCEPT !["mgr"] = "flying"]
            /\ UNCHANGED <<tracked, delivery, lastError, clientCause>>
    /\ UNCHANGED <<origin, runVars, mbox, mgrCrashes, repVars, wkrVars, orphans,
                   status, attempts, leased, seenVars, writes, confirmedTurn, lied>>

\* The sender answered :ok. mark_continued/2 or deliver_and_mark/2 then
\* mark_delivered/2: one Repo call, an unguarded UPDATE by id
\* (manager.ex:713, :718-725, :789, :794-804; repo.ex:10077-10084).
\* A dispatch that answered :ok is the one the code calls confirmed
\* (manager.ex:662-674).
MgrHandOffOk ==
    /\ IF MarksDelivered THEN delivery' = "delivered" ELSE UNCHANGED delivery
    /\ confirmedTurn' = (confirmedTurn \/ MgrKind = "turn")
    /\ UNCHANGED <<lastError, clientCause>>

\* The sender answered {:error, _}. A client-owned origin dead-letters with
\* the named cause (continuation_failed/3 -> dead_letter/3, manager.ex:732-738,
\* :766-781, one Repo call); every other origin leaves the row pending for
\* the worker (manager.ex:740-749, :790, :806-809).
MgrHandOffError ==
    /\ IF origin = "client"
       THEN /\ clientCause' = TRUE
            /\ IF ClientDeadLetters
               THEN delivery' = "dead_letter" /\ lastError' = "named"
               ELSE UNCHANGED <<delivery, lastError>>
       ELSE UNCHANGED <<delivery, lastError, clientCause>>
    /\ UNCHANGED confirmedTurn

\* with_timeout returns, the Manager records the result, then drop_run
\* (manager.ex:644, :811-821). The watchdog kills a sender that has not
\* answered within 60 s (text) or 15 s (dispatch); if the platform had
\* already accepted, the Manager still sees {:error, :delivery_timeout}.
MgrResolve ==
    /\ mpc = "handoff"
    /\ \/ snd["mgr"] = "landed" /\ MgrHandOffOk
       \/ /\ \/ snd["mgr"] = "landed" /\ AcceptedSendsCanTimeOut
             \/ snd["mgr"] = "flying" /\ SendsCanFail
          /\ MgrHandOffError
    /\ snd' = [snd EXCEPT !["mgr"] = "none"]
    /\ mpc' = "idle"
    /\ tracked' = FALSE
    /\ UNCHANGED <<origin, runVars, mbox, mgrCrashes, repVars, wkrVars, orphans,
                   status, attempts, leased, seenVars, writes, lied>>

\* handle_call({:cancel, run_id, :owner}) for a run absent from the runs map
\* -> cancel_untracked/3 (manager.ex:223-226, :547-560): Ledger.get, then for
\* an active row GenServer.reply(:ok) and terminalize_and_notify/4 with
\* stranded_cancel_outcome/0 (cancelled, :896-898). The read and the write
\* are two Repo calls in one callback; nothing between them can change an
\* active row's status, since only this process writes status and the worker
\* never selects an active row, so they are one step here. A call is served
\* only between callbacks, and handle_continue runs before any message, so
\* the guard reads only what the Manager can see: it is idle, the run is not
\* in its maps, and the row reads active. Nothing here assumes the Run is
\* gone: CancelFinalizesDeadRuns checks it.
\* Before the fix, terminal_cancel_reply/2 answered any row it found
\* :already_terminal and changed nothing.
OwnerCancelUntracked ==
    /\ OwnerCancels
    /\ mpc = "idle" /\ ~tracked /\ status = "active"
    /\ \/ /\ CancelsStrandedRow
          /\ TerminalWrite("cancelled", FALSE)
          /\ UNCHANGED lied
       \/ /\ ~CancelsStrandedRow
          /\ lied' = TRUE
          /\ TerminalWriteKeeps
    /\ UNCHANGED <<origin, runVars, mbox, mgrCrashes, wkrVars, sndVars, delivery,
                   attempts, lastError, seenVars, clientCause, confirmedTurn>>

\* Senders of kind k a Manager crash orphans: the Manager's own, plus the
\* worker's when :rest_for_one kills the worker too. A sender linked to its
\* caller dies with it; one that already landed has already been seen.
NewOrphans(k) ==
    IF SendsDieWithCaller THEN 0
    ELSE (IF snd["mgr"] = "flying" /\ MgrKind = k THEN 1 ELSE 0)
         + (IF RestForOne /\ snd["wkr"] = "flying" /\ CanLand("wkr") /\ k = "text" THEN 1 ELSE 0)

\* The Manager dies (a raise, or an exit from a Repo call past its 5 s
\* timeout: unlike the DeliveryWorker it passes no on_timeout: :error,
\* repo.ex:5582-5591). Harness.Supervisor is
\* :rest_for_one Manager -> RunSupervisor -> DeliveryWorker (supervisor.ex:45-52):
\* it terminates the DeliveryWorker and the RunSupervisor (whose :temporary
\* Runs die with it, run.ex:77-85, run_supervisor.ex:12, :32-34; nothing in the
\* harness traps exits), then restarts all three. The new Manager starts with
\* empty runs and run_monitors maps (manager.ex:1122-1123), and its init
\* returns {:continue, :reconcile} (manager.ex:205-208), so the supervisor
\* starts the new worker while reconciliation is still to run. The mailbox
\* is lost. A with_timeout sender is linked to its caller
\* (channel_send.ex:219-224), so a sender still in flight dies with the
\* Manager, or with the worker under :rest_for_one, before its platform call
\* or gateway cast lands; one that already landed was already seen.
MgrCrash ==
    /\ ManagerCanCrash /\ mgrCrashes < MaxManagerCrashes
    /\ mgrCrashes' = mgrCrashes + 1
    /\ mbox' = <<>>
    /\ mpc' = "reconcile"
    /\ tracked' = FALSE
    /\ orphans' = [k \in Kinds |-> orphans[k] + NewOrphans(k)]
    /\ snd' = [c \in Callers |-> IF c = "mgr" \/ RestForOne THEN "none" ELSE snd[c]]
    /\ wpc' = IF RestForOne THEN "idle" ELSE wpc
    /\ wsnap' = IF RestForOne THEN 0 ELSE wsnap
    /\ rpc' = IF RestForOne THEN "gone" ELSE rpc
    /\ runStale' = (~RestForOne /\ rpc = "running")
    /\ owed' = "none" /\ tries' = 0
    /\ UNCHANGED <<origin, reported, fails, rowVars, seenVars, ghostVars>>

-----------------------------------------------------------------------------
(* The hand-off lease and the clock *)

\* The wall clock passes next_delivery_at. @handoff_lease_ms (manager.ex:93-105)
\* outlasts the longest hand-off. Its clock starts before the terminal write
\* is served (manager.ex:618), so the budget is the terminal write (one Repo
\* call), the write-back (at most two), the inline watchdog
\* (Delivery.deliver_timeout_ms/0, 60 s, or Continuation.dispatch_timeout_ms/0,
\* 15 s) and the mark (one), each Repo call bounded by GenServer.call's 5 s:
\* at most 80 s against the 120 s lease. So, with the clock running
\* normally, the lease does not end while the Manager is still in its
\* write-back or hand-off. This guard reads the Manager's mpc, which no
\* process in the code reads: it stands for that timing budget, which ExUnit
\* locks ("the lease outlasts the longest inline hand-off"), not TLC. After a
\* Manager crash nothing holds the lease.
LeaseEnds ==
    /\ leased
    /\ mpc \notin {"writeback", "handoff"}
    /\ leased' = FALSE
    /\ UNCHANGED <<origin, runVars, mgrVars, wkrVars, sndVars, status, delivery,
                   attempts, lastError, seenVars, ghostVars>>

\* The lease ends while the Manager is still inside its hand-off: a laptop
\* sleep or a wall-clock jump mid-send (the BEAM's timers pause, the wall
\* clock does not). A tick can then race the resumed send: the designed
\* at-least-once duplicate.
LeaseLapses ==
    /\ LeaseCanLapse
    /\ leased
    /\ mpc \in {"writeback", "handoff"}
    /\ leased' = FALSE
    /\ UNCHANGED <<origin, runVars, mgrVars, wkrVars, sndVars, status, delivery,
                   attempts, lastError, seenVars, ghostVars>>

-----------------------------------------------------------------------------
(* The Harness.DeliveryWorker process *)

WorkerCanSelect == WorkerDrainsOutbox /\ status /= "active" /\ delivery = "pending"

\* handle_info(:tick) -> run_tick/1 -> Ledger.pending_deliveries, one Repo
\* call: `delivery_status = 'pending' AND status NOT IN (active) AND
\* (next_delivery_at IS NULL OR next_delivery_at <= now)` (delivery_worker.ex:67-70,
\* :113-120; repo.ex:10166-10182). A leased row is not due yet. Then
\* process_row/3 (delivery_worker.ex:134-140): a client-owned row goes to its
\* dead letter with no send (WkrDeadLetter); any other row goes to send_row/3,
\* which spawns Delivery.deliver under with_timeout (:151-152,
\* delivery.ex:111-117 -> frozen_send.ex:22-46) and waits. Nothing claims
\* the row between the select and the send or the dead letter.
WorkerDeadLetters == WorkerDeadLettersClient /\ origin = "client"

WkrTick ==
    /\ wpc = "idle"
    /\ WorkerCanSelect
    /\ ~leased
    /\ IF WorkerDeadLetters
       THEN /\ wpc' = "dead_lettering"
            /\ UNCHANGED <<wsnap, snd>>
       ELSE /\ wpc' = "sending"
            /\ wsnap' = attempts
            /\ snd' = [snd EXCEPT !["wkr"] = "flying"]
    /\ UNCHANGED <<origin, runVars, mgrVars, orphans, rowVars, seenVars, ghostVars>>

\* handle_failure/4 (delivery_worker.ex:162-174) from the selected row's
\* attempts: dead_letter/3 (:186-191) at the cap, else reschedule/5 (:193-201),
\* which writes attempts, next_delivery_at and last_delivery_error but not
\* delivery_status. Either is one unguarded UPDATE (repo.ex:10077-10084).
WkrFailure ==
    LET tried == wsnap + 1 IN
    IF DeadLetterCap /\ tried >= MaxAttempts
    THEN /\ delivery' = "dead_letter" /\ lastError' = "worker"
         /\ UNCHANGED attempts
    ELSE /\ attempts' = Min(tried, MaxAttempts) /\ lastError' = "worker"
         /\ UNCHANGED delivery

\* send_row/3 once with_timeout returns: mark_delivered/3 on :ok
\* (delivery_worker.ex:153, :158-160), handle_failure/4 on {:error, _}.
WkrKeeps == UNCHANGED <<origin, runVars, mgrVars, orphans, status, leased, seenVars,
                        ghostVars>>

WkrResolve ==
    /\ wpc = "sending"
    /\ \/ /\ snd["wkr"] = "landed"
          /\ delivery' = "delivered"
          /\ UNCHANGED <<attempts, lastError>>
       \/ /\ \/ snd["wkr"] = "landed" /\ AcceptedSendsCanTimeOut
             \/ snd["wkr"] = "flying" /\ (SendsCanFail \/ ~CanLand("wkr"))
          /\ WkrFailure
    /\ snd' = [snd EXCEPT !["wkr"] = "none"]
    /\ wpc' = "idle"
    /\ wsnap' = 0
    /\ WkrKeeps

\* dead_letter_unrecorded/2 -> dead_letter/3 (delivery_worker.ex:142-149,
\* :186-191): one unguarded UPDATE by id (repo.ex:10077-10084) that writes
\* delivery_status and last_delivery_error (:handoff_unrecorded), not
\* delivery_attempts.
WkrDeadLetter ==
    /\ wpc = "dead_lettering"
    /\ wpc' = "idle"
    /\ delivery' = "dead_letter" /\ lastError' = "unrecorded"
    /\ UNCHANGED <<wsnap, snd, attempts>>
    /\ WkrKeeps

-----------------------------------------------------------------------------
(* Sender processes (ChannelSend.with_timeout, channel_send.ex:219-300)     *)
(*                                                                         *)
(* A caller spawns its sender "flying", linked and monitored. It becomes   *)
(* "landed" when the platform or gateway accepts. The caller then resolves *)
(* it: :ok if it landed, or {:error, _} if it was refused, killed by the   *)
(* watchdog before landing, or killed after landing                        *)
(* (AcceptedSendsCanTimeOut). If the caller dies first, the link kills a   *)
(* flying sender; with SendsDieWithCaller off it becomes an orphan that    *)
(* may still land or fail on its own.                                      *)

\* The platform accepts the text, or Gateway.ingest casts the continuation to
\* the agent queue (gateway.ex:465-468; continuation_dispatcher.ex in
\* fermix_channels, :15-20, :243-257). From here the owner has it, whatever
\* the caller hears next.
Land(c) ==
    /\ snd[c] = "flying"
    /\ CanLand(c)
    /\ snd' = [snd EXCEPT ![c] = "landed"]
    /\ Notify(SenderKind(c))
    /\ UNCHANGED <<origin, runVars, mgrVars, wkrVars, orphans, rowVars, ghostVars>>

\* A sender whose caller died still runs to the end: its send may land.
OrphanLands(k) ==
    /\ orphans[k] > 0
    /\ Notify(k)
    /\ orphans' = [orphans EXCEPT ![k] = @ - 1]
    /\ UNCHANGED <<origin, runVars, mgrVars, wkrVars, snd, rowVars, ghostVars>>

OrphanFails(k) ==
    /\ SendsCanFail
    /\ orphans[k] > 0
    /\ orphans' = [orphans EXCEPT ![k] = @ - 1]
    /\ UNCHANGED <<origin, runVars, mgrVars, wkrVars, snd, rowVars, seenVars, ghostVars>>

-----------------------------------------------------------------------------
Init ==
    /\ origin \in Origins
    /\ rpc = "running" /\ runStale = FALSE /\ reported = FALSE
    /\ mbox = <<>> /\ mpc = "idle" /\ mgrCrashes = 0 /\ tracked = TRUE
    /\ wpc = "idle" /\ wsnap = 0
    /\ snd = [c \in Callers |-> "none"]
    /\ orphans = [k \in Kinds |-> 0]
    /\ status = "active" /\ delivery = "pending" /\ attempts = 0 /\ lastError = "none"
    /\ leased = FALSE
    /\ texts = 0 /\ turns = 0
    /\ writes = 0 /\ clientCause = FALSE /\ confirmedTurn = FALSE /\ lied = FALSE
    /\ owed = "none" /\ tries = 0 /\ fails = 0

\* The legitimate end: every process has finished its work. The Run is gone,
\* the Manager is idle with an empty mailbox, the worker has nothing due and
\* no sender is still in flight. Whether the outcome reached the owner is for
\* the properties to judge, so a row left behind is reported by them rather
\* than as a deadlock. A leased pending row is not Done: its lease still ends.
Done ==
    /\ rpc = "gone"
    /\ mbox = <<>>
    /\ mpc = "idle"
    /\ owed = "none"
    /\ wpc = "idle"
    /\ ~WorkerCanSelect
    /\ orphans = [k \in Kinds |-> 0]

Terminated == Done /\ UNCHANGED vars

MgrStep ==
    \/ MgrReport \/ MgrCleanDown \/ MgrCrashDown
    \/ MgrReconcileScan \/ MgrReconcileRow \/ MgrRepair \/ MgrWriteback \/ MgrResolve

WkrStep == WkrTick \/ WkrResolve \/ WkrDeadLetter

Next ==
    \/ RunReports \/ RunCrashes
    \/ MgrStep \/ MgrCrash \/ OwnerCancelUntracked
    \/ LeaseEnds \/ LeaseLapses
    \/ WkrStep
    \/ \E c \in Callers : Land(c)
    \/ \E k \in Kinds : OrphanLands(k) \/ OrphanFails(k)
    \/ Terminated

\* Fermix drives these itself: a run ends on its host's wall clock, the
\* Manager works through its mailbox and its own watchdog, the clock moves
\* past a lease, the worker ticks on its own timer. Platforms, crashes,
\* timeouts, a lapsing lease and the owner get no fairness.
Fairness ==
    /\ WF_vars(RunReports) /\ WF_vars(MgrStep) /\ WF_vars(LeaseEnds) /\ WF_vars(WkrStep)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* PROPERTIES *)

\* ARCHITECTURE.md FermixCore.Harness: "Manager is the only writer of terminal
\* status"; manager.ex:24-27: the single terminal writer, with "the P0
\* :already_terminal guard" as "the idempotence backstop"; manager.ex:655-657:
\* the loser of a terminal race is dropped, "never re-deliver and never
\* re-continue". Each terminal write starts one hand-off, so this also counts
\* hand-offs.
TerminalizedOnce == writes <= 1

\* supervisor.ex:13-16: the :rest_for_one order sweeps every live Run first, "so
\* the restarted Manager's boot reconciliation only ever finds genuinely dead
\* rows". Only reconciliation writes interrupted here: a Run's own report of
\* an unconfirmed end is modelled as "result" (see MgrReport).
ReconcileFindsDeadRuns == status = "interrupted" => rpc = "gone"

\* manager.ex:537-543 (cancel_untracked/3): an active row missing from the
\* runs map "has no live Run, and the owner's cancel terminalizes it". Only
\* that cancel writes cancelled here, so a cancelled row's Run must be gone.
CancelFinalizesDeadRuns == status = "cancelled" => rpc = "gone"

\* manager.ex:155-162 (cancel/3): an owner cancel of an active run is :ok,
\* and :already_terminal means the run is terminal; cancel_untracked/3:
\* "Never a false 'already finished'".
CancelAnswersTruly == ~lied

\* channel_send.ex:98-105 (with_timeout/2): "The send never outlives its
\* caller, except in the few instructions between the watchdog's unlink and
\* its kill: if the caller dies mid-send, the link takes the send process
\* down with it." That exception is below this spec's step granularity (see
\* the README's assumptions).
NoOrphanedSends == \A k \in Kinds : orphans[k] = 0

\* Proposed rule: a run that has ended gets its terminal row (and with it its
\* delivery, independently of machine-side writer cleanup).
EveryRunEndsTerminal == (rpc = "gone") ~> (status /= "active")

\* delivery_worker.ex:32-35: "the at-least-once / dead-letter guarantee";
\* manager.ex:740-741: "the durable outbox is the at-least-once path".
OutboxDrains == (status /= "active") ~> (delivery \in {"delivered", "dead_letter"})

\* Proposed rule: the owner hears each outcome once, counting a continuation
\* turn and a text alike. (A text resent after a failure is by design:
\* delivery.ex:21 prefixes every message "[run <id>]" for at-least-once dedup.)
AtMostOneNotification == texts + turns <= 1

\* manager.ex:662-674: on a CONFIRMED dispatch (the dispatcher answered :ok)
\* the row is marked delivered, "the agent's turn IS the notification - no
\* text push, and no double-notify while the lease holds". An unconfirmed
\* dispatch the gateway accepted is followed by the text by design (see
\* Witness_TextAfterUnconfirmedTurn), and so is a confirmed one whose lease
\* lapsed mid-hand-off (the designed lapse duplicate; a hand run in the
\* README), so the checks that assert this rule run with LeaseCanLapse = FALSE.
NoTextAfterConfirmedContinuation == ~(confirmedTurn /\ texts >= 1)

\* manager.ex:727-731: leaving a client-owned row pending "would lose the
\* real reason: the worker ... can only dead-letter the row as
\* :handoff_unrecorded"; manager.ex:764-765: "the name goes on the row
\* (last_delivery_error)".
NamedCauseKept == (clientCause /\ delivery = "dead_letter") => lastError = "named"

\* Proposed rule: the worker never attempts a send to a client-owned origin,
\* which has no wire ("a send would only be refused", delivery_worker.ex:130),
\* so a refused send's word never lands on the row: a client-owned row the
\* worker finds is dead-lettered on that tick by its own name.
WorkerNeverSendsToClient ==
    origin = "client" => (snd["wkr"] = "none" /\ lastError /= "worker")

-----------------------------------------------------------------------------
(* WITNESSES: each is violated when its scenario is reachable. *)

\* The designed at-least-once resend: an inline text times out after the
\* platform accepted it, so the worker sends it again.
Witness_TextResent == texts < 2

\* The designed at-least-once notification after a dispatch the Manager
\* could not confirm (manager.ex:662-674, continuation.ex:135-139, design
\* §23.2): the gateway accepted the continuation, but the Manager saw a
\* watchdog expiry or died before it read the answer, so the row stayed
\* pending and the worker's text follows the agent's turn.
Witness_TextAfterUnconfirmedTurn == ~(turns >= 1 /\ texts >= 1)

\* The documented limitation (manager.ex:58-62): the Run reported its end,
\* but a restart took the report with the Manager's mailbox, so boot
\* reconciliation records the finished run as interrupted.
Witness_ReportLostOnRestart == ~(reported /\ status = "interrupted")

\* The designed duplicate after a lapsed lease: the wall clock passed the
\* lease while the Manager was still inside its hand-off, so a tick sent the
\* outcome beside the Manager's own attempt.
Witness_LapsedLeaseDuplicate == texts + turns <= 1

=============================================================================
