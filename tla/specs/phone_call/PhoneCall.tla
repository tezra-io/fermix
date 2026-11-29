----------------------------- MODULE PhoneCall -----------------------------
(***************************************************************************)
(* One outbound phone call (M94), from its admission to its settled row,   *)
(* and the report that tells the owner how it went. Four owners each see   *)
(* their own phase of the call: the ledger row (the phone_calls table,     *)
(* behind the single Memory.Repo writer), the call's temporary worker      *)
(* (PhoneCalls.Call), the Manager (PhoneCalls.Manager, the one terminal    *)
(* writer) and the far side (OpenAI's session and the carrier's call       *)
(* behind it). The scene: one call slot, two requests, a request id sent   *)
(* again, the create and the hang-ups that reach the far side, and a       *)
(* create the far side places after its worker stopped waiting.            *)
(*                                                                         *)
(* What it describes:                                                      *)
(*  - admission (Manager.admit/2 -> Ledger.admit/3 -> PhoneCallsSql        *)
(*    admit/3): the request's own call, the slot and the insert in one     *)
(*    transaction, the unique index on the request and its brief, then a   *)
(*    :temporary worker, monitored;                                        *)
(*  - the worker (PhoneCalls.Call): the dispatch claim, the one create in  *)
(*    a task bounded by its own request timeouts and by the worker's       *)
(*    watchdog, recording the session id (with the carrier's call id when  *)
(*    the transport gives one), the call's connection, the end (by its own *)
(*    causes or the voice's finish; counting the hang-up, then sending     *)
(*    it), the drain for session.closed, the closure record, the one end   *)
(*    report (Call.EndReport.build/1);                                     *)
(*  - the Manager: every terminal write and its retries (each failed write *)
(*    its own timer, the failure kind kept per call), a lost worker        *)
(*    settled by what its row proves (settle/3), its cleanup hang-up, boot *)
(*    reconciliation after a restart, the owner's stop, the owner's        *)
(*    release of an uncertain slot, and the closer with its hand-off;      *)
(*  - PhoneCalls.Supervisor's :rest_for_one order (a Manager crash ends    *)
(*    every worker first);                                                 *)
(*  - every write of the row (PhoneCallsSql): which are guarded on the     *)
(*    row's state and which are not;                                       *)
(*  - the far side: a create and a hang-up are each sent once              *)
(*    through the transport the row's profile names (CallTransport,        *)
(*    OpenAILive.Transport, OpenAILive, Net.HttpClient.request_once/3); a  *)
(*    create can be placed after its answer was lost, until the create     *)
(*    window ends; the other side can hang up;                             *)
(*  - the report (PhoneCalls.Delivery.hand_off/2 and                       *)
(*    PhoneCalls.DeliveryWorker) for the calls in Reports: each hand-off's *)
(*    send and its mark, then the worker's ticks.                          *)
(*                                                                         *)
(* What it assumes (proved elsewhere or declared bounds):                  *)
(*  - one engine per home (engine_boot): only a row whose worker is gone   *)
(*    is reconciled, and no second Manager exists;                         *)
(*  - a Repo request runs in arrival order, and one whose caller timed out *)
(*    still runs before anything that caller sends next (repo.ex call/2;   *)
(*    only the admission is skip_when_late); so a write that timed out is  *)
(*    written in the step that timed out, and each Repo call is atomic     *)
(*    with respect to its caller's death;                                  *)
(*  - no session starts after the create window, the dispatch claim plus   *)
(*    Limits.max_create_wait_ms/0, the worker's own watchdog; this is      *)
(*    Fermix's wait, and OpenAI documents no bound of its own;             *)
(*  - an uncertain slot expires only once its worker and the Manager's     *)
(*    cleanup tasks are gone, and by then OpenAI's own limits have ended   *)
(*    the call (Limits.slot_hold_ms/1 of the row's profile, over two       *)
(*    hours for GPT-Live's);                                               *)
(*  - one carrier profile, telnyx_credential_v1 (GPT-Live dialing out      *)
(*    through the owner's Telnyx connection), the one Config.profile/1     *)
(*    returns for a section that chose no other engine; the second         *)
(*    certified profile (Grok), which a section's engine setting can       *)
(*    select, is not modelled (the README says what differs on its rows);  *)
(*  - the owner confirms an end only when the Telnyx portal shows no call  *)
(*    in progress for it;                                                  *)
(*  - the report's hand-off ends inside its lease                          *)
(*    (Limits.handoff_lease_ms/0).                                         *)
(*                                                                         *)
(* Not modelled: see the README. In short: the keypad, backend turns,      *)
(* usage and progress records, the outcome reading's content, the off     *)
(* switch and the orderly stop's drain (each per row the owner's stop or a *)
(* restart here), a hang-up that provably never left and its resends, an   *)
(* admission the Repo did not answer, retention, the carrier's channel     *)
(* limit.                                                                  *)
(*                                                                         *)
(* One step = one GenServer callback up to its next Repo call, one Repo    *)
(* call, one step of a task, one effect at OpenAI, the death of a process, *)
(* or a tick of the clock.                                                 *)
(***************************************************************************)

\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/call.ex#init,handle_continue,handle_cast,handle_info,noreply,dispatch,undispatched,claim_dispatch,start_create,created,session_created,carrier_call,after_session,session_not_recorded,attach,connection,connection_closed,lost_connection,event,session_closed,finish_ready,voice_finished,cancel_call,begin_end,stop_attaching,await_speech,close_call,request_hangup,start_hangup,hangup_once,hangup_answered,resend_in_window?,after_hangup,drain_or_finalize,finalize,close_connection,extract,report_reading,report_outcome,report,timer,fired,task_message,task_expired,task_done,task_result,advance,consume,record_closure,build_state,finish_request,finish_taken @ 16bb1cba5f0f
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/call/end_report.ex @ 962b15109705
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/call/tasks.ex @ bc1a9fc36bc6
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/call/ending.ex#new,waits_for_speech? @ a9795457849b
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/call_controls.ex#finish_reasons,@finish_reasons @ 5e88be6884d2
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/manager.ex#init,handle_continue,handle_call,handle_info,report_end,admit,admit_row,start_admitted,child_spec,track,ended,write_end_report,end_report_fields,settle_id,fail_undispatched,write_terminal,run_terminal,terminal_answer,leased,after_terminal,already_terminal,landed_late,write_failed,note_failure,failure_kind,kept_kind,schedule_write,write_landed,clear_failure,refused_end_report,post_terminal,down,worker_gone,lost_worker,settle_row,settle,closed_end,unknown_end,unconfirmed_end,request_cleanup,record_cleanup,resend_cleanup,retry_cleanup,cancel_call,cancel_row,stop_tracked,stop_unanswered,stop_untracked,notify_worker,reconcile,boot,release_on_owners_word,confirmable,untrack,untracked,lease_end @ f5548769d8eb
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/supervisor.ex @ c927757b18b2
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/call_supervisor.ex @ 95bce9b3f7df
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/ledger.ex#admit,claim_dispatch,record_session,carrier_call_id,consume,record_closure,fail_undispatched,terminalize,terminal_fields,check_outcome,release_slot,mark_report,get,get_for_owner,unsettled,pending_reports,holds_slot?,terminal?,unexpired?,cap,call @ 543571cefcf7
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/repo/phone_calls_sql.ex#handle,admit,admit_new,slot_free,attempts_left,insert,claim_dispatch,record_session,session_refusal,advance,consume,record_closure,closure_refusal,guarded_update,terminal_refusal,release_slot,mark_report,changed_or,update_returning,@holds_slot_sql,@non_terminal,@uncertain,@terminal,@table_body,@index_sql,@terminal_columns @ ad8ecbe217d4
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/limits.ex#max_outstanding_calls,max_immediate_termination_requests,max_cleanup_retries,max_report_delivery_attempts,max_terminal_write_attempts,terminal_write_retry_ms,handoff_lease_ms,max_carrier_call_id_bytes,max_create_wait_ms,create_response_wait_ms,hangup_response_wait_ms,terminal_drain_ms,delivery_tick_ms,provider_lifetime_bound_ms,slot_hold_ms,hangup_wait_ms @ 072394cce7bd
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/call_transport.ex#cleanup_hangup,wired @ 001f8fb1121a
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/openai_live.ex#create_session,hangup @ a7635e7a2cdf
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/openai_live/transport.ex#create_session,hangup,cleanup_hangup,send_hangup,cleanup_key @ e422116cdeb8
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/carrier_profile.ex#@profiles,fetch,fetch!,default @ 825200103947
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/config.ex#profile,credentials @ 6717b9bf19b6
\* SOURCE: apps/fermix_core/lib/fermix_core/net/http_client.ex#request_once,classify_once,@pool_checkout_timeout_ms @ 75afb67a7b91
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/delivery.ex#hand_off,continue_or_send,send_inline,first_failure,mark,text @ b378b56e80a3
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/delivery_worker.ex#handle_info,run_tick,attempt,failed,write,rearm @ ac2f6d7c7559
\* SOURCE: apps/fermix_core/lib/fermix_core/management/phone_calls.ex#confirm_ended @ c4d33a0f2781
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/repo.ex#call,request_message,deadline_after,deadline_passed?,call_or_timeout_error @ eeae134f6c54

EXTENDS Naturals, FiniteSets, Sequences, TLC

CONSTANTS
    NumRequests,        \* distinct requests (request id and brief), e.g. 2
    MaxStarts,          \* start_call requests in all, a repeated id included (a bound)
    MaxRows,            \* call ids the ledger hands out (a bound)
    MaxWorkerDeaths,    \* worker crashes in one behaviour (a bound)
    MaxManagerCrashes,  \* Manager crashes in one behaviour (a bound)
    MaxCancels,         \* the owner's stops in one behaviour (a bound)
    MaxWriteAttempts,   \* tries of one terminal write (the code's
                        \* Limits.max_terminal_write_attempts/0 is 5)
    Reports,            \* the calls whose report is modelled, a subset of 1..MaxRows
    MaxReportAttempts,  \* Limits.max_report_delivery_attempts/0, 3
    \* Environment switches: what may happen.
    WorkersCanDie,      \* a worker raises or is killed at any step
    ManagerCanCrash,    \* the Manager (or the whole subtree) dies and restarts
    WorkerWritesFail,   \* the store refuses (an error) or does not answer (a
                        \* timeout) the worker's claim, session record, count
                        \* or closure record
    ManagerWritesFail,  \* the store refuses or does not answer the Manager's
                        \* terminal writes or its cleanup counts, or fails its
                        \* boot scan
    CreateAnswersLost,  \* an answer OpenAI sent to a create is lost on the way
    HangupsFail,        \* OpenAI refuses a hang-up, or a hang-up never leaves
    TasksHang,          \* a task is still running when its watchdog fires: a
                        \* create past its own bounds (the 15 s pool checkout
                        \* and the 60 s receive, under the 90 s watchdog), or a
                        \* hang-up at its 30 s watchdog, which equals its own
                        \* bounds (15 s and 15 s)
    SidebandsDrop,      \* the call's connection (GPT-Live's sideband) drops or
                        \* never attaches
    OwnerCancels,       \* the owner stops a call
    OwnerReleases,      \* the owner confirms an unresolved call ended
    ReportSendsFail,    \* a report's send fails or is not confirmed
    MarksFail,          \* the store refuses a report's mark
    \* Mechanism switches: TRUE is the code.
    OneRowPerRequest,        \* one row per request id and brief: admission's own
                             \* lookup (phone_calls_sql.ex:434-442) and the unique
                             \* index (@index_sql, phone_calls_sql.ex:179-180);
                             \* FALSE removes both
    ReplayAnswersExisting,   \* the lookup alone: the same request and brief answer
                             \* the call already made (phone_calls_sql.ex:437-438);
                             \* FALSE leaves the index to refuse the second row
    ClaimGuarded,            \* the dispatch claim moves only an admitted row
                             \* (phone_calls_sql.ex:503)
    UncertainHoldsSlot,      \* an uncertain row holds the slot until released or
                             \* expired (phone_calls_sql.ex:95)
    UnknownCreateUncertain,  \* a create whose answer was lost is reported
                             \* dispatch_unknown (end_report.ex:67)
    ClosureNeedsEvidence,    \* a known session with no session.closed is reported
                             \* closure_unconfirmed (end_report.ex:68)
    SettleNeedsSession,      \* a lost worker's claimed row with no session id is
                             \* settled dispatch_unknown (manager.ex:1006-1007)
    RestForOne,              \* a Manager crash ends every worker before its
                             \* successor reconciles (supervisor.ex:99-107)
    CountsBeforeHangup,      \* the worker counts its hang-up on the row before
                             \* sending it (call.ex:1046)
    CleanupOnlyIfNoneCounted,\* the Manager's settle wants a cleanup hang-up only
                             \* for a row that counts none (manager.ex:1036)
    DropsAlreadyTerminal,    \* a write that finds the row already terminal is
                             \* dropped unless a try of this call's writes timed
                             \* out (already_terminal/4, manager.ex:802)
    UnknownCounts,           \* a dispatch_unknown row counts toward the day's
                             \* attempts (phone_calls_sql.ex:475)
    LostWorkerSettled,       \* a worker's DOWN with no report settles its row
                             \* (manager.ex:945-977)
    ReconcilesAtBoot,        \* the restarted Manager settles every non-terminal
                             \* row (manager.ex:398-400, 1311-1316)
    CreateWatchdog,          \* the worker stops waiting for a create task at
                             \* Limits.max_create_wait_ms/0 (call.ex:411, 1250)
    DrainBounded,            \* the worker waits for session.closed only
                             \* Limits.terminal_drain_ms/0 (call.ex:1105, 1264)
    AttemptsCapped,          \* the delivery worker stops at the attempt cap
                             \* (delivery_worker.ex:163-170)
    MarksSentReport          \* a sent report is marked written
                             \* (delivery.ex:184, delivery_worker.ex:154)

Calls       == 1..MaxRows
Requests    == 1..NumRequests
Srcs        == {"end", "down", "stop"}   \* who asked for a terminal write that
                                         \* can be kept for a retry. One pending
                                         \* retry per call and source: exact while
                                         \* MaxCancels = 1 (each source writes once
                                         \* per call); with two stops the second
                                         \* stop's failed write overwrites the
                                         \* first's retry, where the code keeps both
                                         \* timers
NonTerminal == {"admitted", "dispatching", "live"}  \* "live": connecting to closing
Uncertain   == {"dispatch_unknown", "closure_unconfirmed"}
Confirmed   == {"ended", "failed"}
Terminal    == Confirmed \cup Uncertain
Statuses    == {"none"} \cup NonTerminal \cup Terminal
Alive       == {"init", "creating", "recording", "live", "counting", "hanging",
                "draining", "finalizing"}
Phases      == Alive \cup {"none", "gone"}
CleanupCap  == 3   \* Ledger.cap(:cleanup_attempts): 1 + Limits.max_cleanup_retries/0

\* A store request's answer: written and answered; refused (an error, nothing
\* written); or not answered in time (a timeout: the Repo still runs it, in
\* order, so it is written, and the caller hears an error).
Outcomes(faults) == IF faults THEN {"ok", "refused", "timeout"} ELSE {"ok"}
Lands(o) == o \in {"ok", "timeout"}

Min(S) == CHOOSE x \in S : \A y \in S : x <= y
Sat(n, m) == IF n > m THEN m ELSE n
SatR(n) == Sat(n, MaxReportAttempts + 1)

VARIABLES
    \* the ledger row of each call id (the phone_calls table)
    st,           \* status; "none" before admission
    req,          \* the request (request id and brief) it was admitted for; 0 none
    sess,         \* provider_session_id is recorded
    closedAt,     \* closed_at (OpenAI's session.closed) is recorded
    counted,      \* cleanup_attempts: hang-up requests counted
    released,     \* slot_released_at: the owner's word
    expired,      \* the clock is past slot_expires_at
    \* each call's worker (PhoneCalls.Call)
    w,            \* its phase; "gone" once it reported or died
    wsb,          \* its connection (GPT-Live's sideband) is attached
    wevt,         \* a session.closed event waits in its mailbox
    wclosed,      \* it saw session.closed (state.closed)
    wcancel,      \* a stop reached it (state.cancel)
    wstale,       \* its Manager pid is dead: its report goes nowhere
    \* the wire and the far side
    cr,           \* the create: "none", "local" (its task runs, the request has
                  \* not left), "transit" (left, not yet placed or refused),
                  \* "placed" or "refused" (the answer is on its way to the task)
    windowOver,   \* the create window has passed: no session can start now
    car,          \* OpenAI's session for the call: "none", "live", "closed"
    hq,           \* the worker's hang-up task: "none", "local" (the request has
                  \* not left), "sent" (left; the task awaits its answer)
    hpend,        \* hang-up requests that reached OpenAI and that it has not
                  \* yet acted on
    mq,           \* the Manager's cleanup tasks whose request has not left
    \* the Manager
    mpc,          \* "idle", or "reconcile" (restarted, handle_continue to run)
    tracked,      \* the calls in its calls map, each monitored
    mbox,         \* its mailbox: end reports and DOWNs, in order
    pk,           \* per call and source: the try a pending retry timer will
                  \* make (0: none), schedule_write/5
    ps,           \* that retry's status
    ph,           \* that retry is a settle that wants a cleanup hang-up
    wf,           \* write_failures for the call: "none", "not_written", "maybe"
    \* the report (report_status and the delivery columns)
    rep,          \* "none" (no terminal row yet), "pending", "written", "unconfirmed"
    ratt,         \* delivery_attempts
    handN,        \* hand-off tasks running
    leased,       \* next_delivery_at is still ahead (the lease or a backoff)
    tickWait,     \* the delivery worker attempted the row this tick; the next
                  \* tick is still to come
    \* bounds
    starts, wdeaths, mcrashes, cancels,
    \* history: read by no process
    created,      \* a create task started for the call
    placed,       \* OpenAI placed a session for the call
    late,         \* it placed one after the call's worker stopped waiting
    confirmedEnd, \* an ended or failed row was written for the call
    reached,      \* hang-up requests that left for OpenAI for the call
    sessOnSettled,\* a session id was written onto a terminal row
    replayed,     \* a repeated request was answered with its existing call
    repeatRefused,\* a repeated request was refused while its call existed
    refusedHeld,  \* a start was refused while an uncertain row held the slot
    claimRefused, \* a worker's claim found its row already ended
    mgrHung,      \* a Manager cleanup hang-up left for OpenAI
    lostHangup,   \* the call's worker died with its counted hang-up not yet sent
    gaveUp,       \* a terminal write was refused at every try
    closers,      \* post_terminal/2 runs for the call: the closer and a hand-off
    sends         \* report sends for the call

rowVars  == <<st, req, sess, closedAt, counted, released, expired>>
wkrVars  == <<w, wsb, wevt, wclosed, wcancel, wstale>>
wireVars == <<cr, windowOver, car, hq, hpend, mq>>
mgrVars  == <<mpc, tracked, mbox, pk, ps, ph, wf>>
repVars  == <<rep, ratt, handN, leased, tickWait>>
envVars  == <<starts, wdeaths, mcrashes, cancels>>
histVars == <<created, placed, late, confirmedEnd, reached, sessOnSettled, replayed,
              repeatRefused, refusedHeld, claimRefused, mgrHung, lostHangup, gaveUp,
              closers, sends>>
vars == <<rowVars, wkrVars, wireVars, mgrVars, repVars, envVars, histVars>>

Msgs == [kind : {"report", "down"}, call : Calls, st : Terminal \cup {"none"}]
Keys == Calls \X Srcs

TypeOK ==
    /\ st \in [Calls -> Statuses] /\ req \in [Calls -> 0..NumRequests]
    /\ sess \in [Calls -> BOOLEAN] /\ closedAt \in [Calls -> BOOLEAN]
    /\ counted \in [Calls -> 0..CleanupCap]
    /\ released \in [Calls -> BOOLEAN] /\ expired \in [Calls -> BOOLEAN]
    /\ w \in [Calls -> Phases] /\ wsb \in [Calls -> BOOLEAN] /\ wevt \in [Calls -> BOOLEAN]
    /\ wclosed \in [Calls -> BOOLEAN] /\ wcancel \in [Calls -> BOOLEAN]
    /\ wstale \in [Calls -> BOOLEAN]
    /\ cr \in [Calls -> {"none", "local", "transit", "placed", "refused"}]
    /\ windowOver \in [Calls -> BOOLEAN]
    /\ car \in [Calls -> {"none", "live", "closed"}]
    /\ hq \in [Calls -> {"none", "local", "sent"}]
    /\ hpend \in [Calls -> 0..CleanupCap] /\ mq \in [Calls -> 0..CleanupCap]
    /\ mpc \in {"idle", "reconcile"} /\ tracked \subseteq Calls
    /\ mbox \in Seq(Msgs) /\ Len(mbox) <= 2 * MaxRows
    /\ pk \in [Keys -> 0..MaxWriteAttempts] /\ ps \in [Keys -> Terminal \cup {"none"}]
    /\ ph \in [Keys -> BOOLEAN] /\ wf \in [Calls -> {"none", "not_written", "maybe"}]
    /\ rep \in [Calls -> {"none", "pending", "written", "unconfirmed"}]
    /\ ratt \in [Calls -> 0..MaxReportAttempts]
    /\ handN \in [Calls -> 0..3] /\ leased \in [Calls -> BOOLEAN]
    /\ tickWait \in [Calls -> BOOLEAN]
    /\ starts \in 0..MaxStarts /\ wdeaths \in 0..MaxWorkerDeaths
    /\ mcrashes \in 0..MaxManagerCrashes /\ cancels \in 0..MaxCancels
    /\ created \in [Calls -> BOOLEAN] /\ placed \in [Calls -> BOOLEAN]
    /\ late \in BOOLEAN /\ confirmedEnd \in [Calls -> BOOLEAN]
    /\ reached \in [Calls -> 0..CleanupCap] /\ sessOnSettled \in BOOLEAN
    /\ replayed \in BOOLEAN /\ repeatRefused \in BOOLEAN /\ refusedHeld \in BOOLEAN
    /\ claimRefused \in BOOLEAN /\ mgrHung \in BOOLEAN
    /\ lostHangup \in [Calls -> BOOLEAN] /\ gaveUp \in BOOLEAN
    /\ closers \in [Calls -> 0..2] /\ sends \in [Calls -> 0..(MaxReportAttempts + 1)]

Init ==
    /\ st = [c \in Calls |-> "none"] /\ req = [c \in Calls |-> 0]
    /\ sess = [c \in Calls |-> FALSE] /\ closedAt = [c \in Calls |-> FALSE]
    /\ counted = [c \in Calls |-> 0]
    /\ released = [c \in Calls |-> FALSE] /\ expired = [c \in Calls |-> FALSE]
    /\ w = [c \in Calls |-> "none"] /\ wsb = [c \in Calls |-> FALSE]
    /\ wevt = [c \in Calls |-> FALSE] /\ wclosed = [c \in Calls |-> FALSE]
    /\ wcancel = [c \in Calls |-> FALSE] /\ wstale = [c \in Calls |-> FALSE]
    /\ cr = [c \in Calls |-> "none"] /\ windowOver = [c \in Calls |-> FALSE]
    /\ car = [c \in Calls |-> "none"] /\ hq = [c \in Calls |-> "none"]
    /\ hpend = [c \in Calls |-> 0] /\ mq = [c \in Calls |-> 0]
    /\ mpc = "idle" /\ tracked = {} /\ mbox = <<>>
    /\ pk = [k \in Keys |-> 0] /\ ps = [k \in Keys |-> "none"] /\ ph = [k \in Keys |-> FALSE]
    /\ wf = [c \in Calls |-> "none"]
    /\ rep = [c \in Calls |-> "none"] /\ ratt = [c \in Calls |-> 0]
    /\ handN = [c \in Calls |-> 0] /\ leased = [c \in Calls |-> FALSE]
    /\ tickWait = [c \in Calls |-> FALSE]
    /\ starts = 0 /\ wdeaths = 0 /\ mcrashes = 0 /\ cancels = 0
    /\ created = [c \in Calls |-> FALSE] /\ placed = [c \in Calls |-> FALSE]
    /\ late = FALSE /\ confirmedEnd = [c \in Calls |-> FALSE]
    /\ reached = [c \in Calls |-> 0] /\ sessOnSettled = FALSE
    /\ replayed = FALSE /\ repeatRefused = FALSE /\ refusedHeld = FALSE
    /\ claimRefused = FALSE /\ mgrHung = FALSE
    /\ lostHangup = [c \in Calls |-> FALSE] /\ gaveUp = FALSE
    /\ closers = [c \in Calls |-> 0] /\ sends = [c \in Calls |-> 0]

-----------------------------------------------------------------------------
(* What the row says *)

\* @holds_slot_sql (phone_calls_sql.ex:93-96), Ledger.holds_slot?/2
\* (ledger.ex:505-512): not terminal, or uncertain, not released and before
\* slot_expires_at.
HoldsSlot(c) ==
    \/ st[c] \in NonTerminal
    \/ UncertainHoldsSlot /\ st[c] \in Uncertain /\ ~released[c] /\ ~expired[c]

\* attempts_left/3 (phone_calls_sql.ex:471-484): a row that may have dialed.
\* `live` needs a session id (the table's CHECK, phone_calls_sql.ex:171-172).
Counts(c) ==
    \/ st[c] \in {"admitted", "dispatching"}
    \/ UnknownCounts /\ st[c] = "dispatch_unknown"
    \/ sess[c]

\* OpenAI has the call, or a create that left (or may still leave) can place it.
MayBeLive(c) == car[c] = "live" \/ cr[c] \in {"local", "transit"}

\* settle/3 (manager.ex:995-1012), for a non-terminal row: never dispatched ->
\* failed with nothing dialed (fail_undispatched, guarded on `admitted`); a
\* recorded closure -> ended at it, no hang-up (closed_end/2); claimed with no
\* session id -> dispatch_unknown (unknown_end/3); a known session ->
\* closure_unconfirmed, and a cleanup hang-up wanted only when the row counts
\* none (unconfirmed_end/3, manager.ex:1034-1037).
Decide(c) ==
    IF st[c] = "admitted" THEN [s |-> "failed", hang |-> FALSE]
    ELSE IF closedAt[c] THEN [s |-> "ended", hang |-> FALSE]
    ELSE IF ~sess[c] THEN [s |-> IF SettleNeedsSession THEN "dispatch_unknown" ELSE "failed",
                           hang |-> FALSE]
    ELSE [s |-> "closure_unconfirmed",
          hang |-> counted[c] = 0 \/ ~CleanupOnlyIfNoneCounted]

NoRetry(c) == \A s \in Srcs : pk[<<c, s>>] = 0

-----------------------------------------------------------------------------
(* The caller and admission: Manager.handle_call({:start_call, _})          *)

\* admit/2 -> admit_row/2 -> Ledger.admit/3: ONE Repo call, BEGIN IMMEDIATE
\* (phone_calls_sql.ex:316-318, 434-464): the same request id and brief answers
\* the call it already made (434-442); else the slot (456-464); else the insert
\* (444-452, 486-495), which the unique index on (request_id, mandate_hash)
\* refuses for a second row of the same request and brief (@index_sql,
\* phone_calls_sql.ex:179-180), rolling the transaction back. Then
\* start_admitted/3 (manager.ex:625-634) starts the worker :temporary
\* (child_spec/3, manager.ex:638-658) and track/3 monitors it (660-669), in the
\* same callback. A call is served only between callbacks, and never before
\* handle_continue(:reconcile) ran. The day's attempts (attempts_left/3) are
\* not a bound here; Counts says what they count.
Submit(r) ==
    LET mine   == {c \in Calls : st[c] # "none" /\ req[c] = r}
        held   == {c \in Calls : HoldsSlot(c)}
        free   == {c \in Calls : st[c] = "none"}
        lookup == OneRowPerRequest /\ ReplayAnswersExisting
        replay == lookup /\ mine # {}
        refuse == ~replay /\ held # {}
        dup    == ~replay /\ ~refuse /\ OneRowPerRequest /\ mine # {}
        admit  == ~replay /\ ~refuse /\ ~dup
        c      == IF free = {} THEN 0 ELSE Min(free)
    IN
    /\ starts < MaxStarts /\ mpc = "idle"
    /\ admit => free # {}
    /\ starts' = starts + 1
    /\ replayed' = (replayed \/ replay)
    /\ repeatRefused' = (repeatRefused \/ (mine # {} /\ ~replay))
    /\ refusedHeld' = (refusedHeld \/ (refuse /\ \E d \in held : st[d] \in Uncertain))
    /\ st' = IF admit THEN [st EXCEPT ![c] = "admitted"] ELSE st
    /\ req' = IF admit THEN [req EXCEPT ![c] = r] ELSE req
    /\ w' = IF admit THEN [w EXCEPT ![c] = "init"] ELSE w
    /\ tracked' = IF admit THEN tracked \cup {c} ELSE tracked
    /\ UNCHANGED <<sess, closedAt, counted, released, expired, wsb, wevt, wclosed, wcancel,
                   wstale, wireVars, mpc, mbox, pk, ps, ph, wf, repVars,
                   wdeaths, mcrashes, cancels, created, placed, late, confirmedEnd, reached,
                   sessOnSettled, claimRefused, mgrHung, lostHangup, gaveUp, closers, sends>>

-----------------------------------------------------------------------------
(* The worker: PhoneCalls.Call                                              *)

\* report/5 (call.ex:1216-1234): the one end report, sent to the Manager pid
\* its start args name (Manager.report_end/3, manager.ex:365-369), then the
\* worker stops :normal. A report to a dead Manager's pid reaches no one.
\* Its DOWN follows the report and is flushed with it (untrack/2,
\* untracked/3), so only a worker that dies sends a DOWN here.
GoneReporting(c, s) ==
    /\ w' = [w EXCEPT ![c] = "gone"]
    /\ mbox' = IF wstale[c] THEN mbox
               ELSE Append(mbox, [kind |-> "report", call |-> c, st |-> s])

\* drain_or_finalize/1 (call.ex:1103-1107): keep the connection for the drain
\* while it is attached and no session.closed came; else finalize/1.
AfterHangup(c) == IF wsb[c] /\ ~wclosed[c] THEN "draining" ELSE "finalizing"

\* handle_continue(:dispatch) -> dispatch/1 (call.ex:285, 352-367): readiness,
\* credentials and the prompt, then Ledger.claim_dispatch/4 with the row's profile, ONE Repo call:
\* `UPDATE ... SET status = 'dispatching' ... WHERE id = ? AND status =
\* 'admitted'` (phone_calls_sql.ex:499-514). On {:ok, row}, start_create/2
\* starts exactly one create in a task and arms its watchdog (call.ex:406-412),
\* in the same callback. Any refusal, a timeout included ("whether it wrote is
\* unknown, and nothing was sent", call.ex:376-378), reports failed with
\* dispatch :none (end_report.ex:66). handle_continue runs before any message,
\* so a stop the Manager cast meanwhile waits behind it.
WDispatch(c) ==
    LET claimable == st[c] = "admitted" \/ ~ClaimGuarded IN
    /\ w[c] = "init"
    /\ \E o \in Outcomes(WorkerWritesFail) :
          IF o = "ok" /\ claimable
          THEN /\ st' = [st EXCEPT ![c] = "dispatching"]
               /\ w' = [w EXCEPT ![c] = "creating"]
               /\ cr' = [cr EXCEPT ![c] = "local"]
               /\ created' = [created EXCEPT ![c] = TRUE]
               /\ UNCHANGED <<mbox, claimRefused>>
          ELSE /\ st' = IF o = "timeout" /\ claimable
                        THEN [st EXCEPT ![c] = "dispatching"] ELSE st
               /\ GoneReporting(c, "failed")
               /\ claimRefused' = (claimRefused \/ (o = "ok" /\ st[c] \in Terminal))
               /\ UNCHANGED <<cr, created>>
    /\ UNCHANGED <<req, sess, closedAt, counted, released, expired, wsb, wevt, wclosed,
                   wcancel, wstale, windowOver, car, hq, hpend, mq, mpc, tracked, pk, ps,
                   ph, wf, repVars, envVars, placed, late, confirmedEnd, reached,
                   sessOnSettled, replayed, repeatRefused, refusedHeld, mgrHung,
                   lostHangup, gaveUp, closers, sends>>

\* The create task sends its one request through the transport the row's
\* profile names (build_state/1, call.ex:1381-1395: OpenAILive.Transport for
\* telnyx_credential_v1) -> OpenAILive.create_session/2 ->
\* Net.HttpClient.request_once/3 (transport.ex:46-49, openai_live.ex:162-173,
\* http_client.ex:129-136: retry: false). A task step.
CreateLeaves(c) ==
    /\ cr[c] = "local" /\ w[c] = "creating"
    /\ cr' = [cr EXCEPT ![c] = "transit"]
    /\ UNCHANGED <<rowVars, wkrVars, windowOver, car, hq, hpend, mq, mgrVars, repVars,
                   envVars, histVars>>

\* OpenAI places the call, or refuses it. Its answer goes to the create task
\* if the task still waits (a dead process receives nothing); a create
\* placed after the worker stopped waiting is the late answer. Not after the
\* create window (a request still in flight then is dropped).
CarrierTakesCreate(c, ok) ==
    /\ cr[c] = "transit"
    /\ car' = [car EXCEPT ![c] = IF ok THEN "live" ELSE @]
    /\ cr' = [cr EXCEPT ![c] = IF w[c] = "creating" THEN (IF ok THEN "placed" ELSE "refused")
                               ELSE "none"]
    /\ placed' = [placed EXCEPT ![c] = @ \/ ok]
    /\ late' = (late \/ (ok /\ w[c] # "creating"))
    /\ UNCHANGED <<rowVars, wkrVars, windowOver, hq, hpend, mq, mgrVars, repVars, envVars,
                   created, confirmedEnd, reached, sessOnSettled, replayed, repeatRefused,
                   refusedHeld, claimRefused, mgrHung, lostHangup, gaveUp, closers, sends>>

\* The task answers {:error, {:not_sent, _}}: the request provably never left,
\* a refused connection or the pool checkout's bound (http_client.ex:86,
\* 117-120; openai_live.ex:39-44) -> created/2 reports failed (call.ex:420-421).
\* A task step.
WCreateNotSent(c) ==
    /\ w[c] = "creating" /\ cr[c] = "local"
    /\ cr' = [cr EXCEPT ![c] = "none"]
    /\ GoneReporting(c, "failed")
    /\ UNCHANGED <<rowVars, wsb, wevt, wclosed, wcancel, wstale, windowOver, car, hq, hpend,
                   mq, mpc, tracked, pk, ps, ph, wf, repVars, envVars, histVars>>

\* The task's true answer arrives: task_done(:create) -> created/2
\* (call.ex:1301-1302, 414-419). A session id goes on to session_created/3,
\* with the carrier's call id when the transport gave one (GPT-Live's create
\* gives none); a refusal reports failed. A task step.
WCreateAnswered(c) ==
    /\ w[c] = "creating" /\ cr[c] \in {"placed", "refused"}
    /\ cr' = [cr EXCEPT ![c] = "none"]
    /\ IF cr[c] = "placed"
       THEN /\ w' = [w EXCEPT ![c] = "recording"]
            /\ UNCHANGED mbox
       ELSE GoneReporting(c, "failed")
    /\ UNCHANGED <<rowVars, wsb, wevt, wclosed, wcancel, wstale, windowOver, car, hq, hpend,
                   mq, mpc, tracked, pk, ps, ph, wf, repVars, envVars, histVars>>

\* The task answers {:error, {:unknown, _}} at its own bound: OpenAI did not
\* answer within the request's receive_timeout (Limits.create_response_wait_ms/0,
\* openai_live.ex:316), or an answer it sent was lost (a closed connection, a
\* 504). created/2 reports :unknown (call.ex:423-424), dispatch_unknown
\* (end_report.ex:67). A request still in flight may yet be placed. A task
\* step: it needs no watchdog.
WCreateTransportUnknown(c) ==
    /\ w[c] = "creating"
    /\ cr[c] = "transit" \/ (cr[c] \in {"placed", "refused"} /\ CreateAnswersLost)
    /\ cr' = [cr EXCEPT ![c] = IF @ = "transit" THEN "transit" ELSE "none"]
    /\ GoneReporting(c, IF UnknownCreateUncertain THEN "dispatch_unknown" ELSE "failed")
    /\ UNCHANGED <<rowVars, wsb, wevt, wclosed, wcancel, wstale, windowOver, car, hq, hpend,
                   mq, mpc, tracked, pk, ps, ph, wf, repVars, envVars, histVars>>

\* The worker's create watchdog fires (fired(:create_watchdog) ->
\* task_expired/2 -> Tasks.expire/2, call.ex:1250, 1293-1299, tasks.ex:75-83):
\* a task that outlived its own bounds is killed, the dispatch is unknown
\* (call.ex:1316-1317), never sent again. It fires at the claim plus
\* Limits.max_create_wait_ms/0, the end of the create window. The create
\* request's own bounds, the pool checkout's 15 s (http_client.ex:86, 132)
\* and the 60 s receive_timeout (openai_live.ex:316, limits.ex:376), end at
\* 75 s, before it, so it fires only for a task still running past them.
WCreateWatchdog(c) ==
    /\ CreateWatchdog /\ TasksHang
    /\ w[c] = "creating"
    /\ cr' = [cr EXCEPT ![c] = "none"]
    /\ windowOver' = [windowOver EXCEPT ![c] = TRUE]
    /\ GoneReporting(c, IF UnknownCreateUncertain THEN "dispatch_unknown" ELSE "failed")
    /\ UNCHANGED <<rowVars, wsb, wevt, wclosed, wcancel, wstale, car, hq, hpend, mq, mpc,
                   tracked, pk, ps, ph, wf, repVars, envVars, histVars>>

\* The clock passes the claim plus Limits.max_create_wait_ms/0 (limits.ex:482-487:
\* "the latest a provider session can start after the dispatch claim"): a
\* create still in flight can no longer be placed. For a worker still creating
\* this is its watchdog's moment (WCreateWatchdog). windowOver is read only by
\* this step's own one-shot guard; it exists for the CALL-3 fix, whose
\* release would wait for it. The step runs only where it changes something
\* (a create in flight) or where the owner can release: a call whose worker
\* has left creating with no create in flight can never get one again, so
\* elsewhere the flag would only split states (a cut, not a guard of the
\* code; without it scenes 01, 25 and 32 still hold). Under the fix, guard on
\* the claim rather than created[c]: a claim that timed out and landed, then
\* settled dispatch_unknown at boot, made no create and would never pass the
\* window.
CreateWindowPasses(c) ==
    /\ created[c] /\ ~windowOver[c] /\ w[c] # "creating"
    /\ cr[c] = "transit" \/ OwnerReleases
    /\ windowOver' = [windowOver EXCEPT ![c] = TRUE]
    /\ cr' = [cr EXCEPT ![c] = IF @ = "transit" THEN "none" ELSE @]
    /\ UNCHANGED <<rowVars, wkrVars, car, hq, hpend, mq, mgrVars, repVars, envVars, histVars>>

\* session_created/3 -> Ledger.record_session/4, ONE Repo call (call.ex:429-444,
\* ledger.ex:209-229): `UPDATE ... SET provider_session_id = ?, carrier_call_id
\* = ?, status = CASE WHEN status =
\* 'dispatching' THEN 'connecting' ELSE status END ... WHERE id = ? AND
\* provider_session_id IS NULL AND status != 'admitted'`
\* (phone_calls_sql.ex:522-538, the guard at 528). The guard names no terminal
\* status: a terminal row with no session id takes the ids and keeps its
\* status. The ledger refuses a carrier call id it cannot keep before any
\* Repo call, an error like any other here; GPT-Live gives none. On
\* {:ok, _}: after_session/1 (call.ex:447-450) closes a session whose create
\* a stop reached (begin_end, never attached), else arm_deadlines/1 and
\* attach/1 start the call's connection (call.ex:457-470). On any error, a timeout
\* included, session_not_recorded/2: the session is hung up by the id in hand
\* and never attached (call.ex:452-455).
WRecord(c) ==
    LET guard == ~sess[c] /\ st[c] # "admitted"
        newSt == IF guard /\ st[c] = "dispatching" THEN "live" ELSE st[c]
    IN
    /\ w[c] = "recording"
    /\ \E o \in Outcomes(WorkerWritesFail) :
          /\ sess' = [sess EXCEPT ![c] = @ \/ (Lands(o) /\ guard)]
          /\ st' = [st EXCEPT ![c] = IF Lands(o) THEN newSt ELSE @]
          /\ sessOnSettled' = (sessOnSettled \/ (Lands(o) /\ guard /\ st[c] \in Terminal))
          /\ IF o = "ok" /\ guard /\ ~wcancel[c]
             THEN /\ w' = [w EXCEPT ![c] = "live"]
                  /\ wsb' = [wsb EXCEPT ![c] = TRUE]
             ELSE /\ w' = [w EXCEPT ![c] = "counting"]
                  /\ UNCHANGED wsb
    /\ UNCHANGED <<req, closedAt, counted, released, expired, wevt, wclosed, wcancel, wstale,
                   wireVars, mgrVars, repVars, envVars, created, placed, late, confirmedEnd,
                   reached, replayed, repeatRefused, refusedHeld, claimRefused, mgrHung,
                   lostHangup, gaveUp, closers, sends>>

\* A live call ends by one of its own causes: the ringing, call or silence
\* timer, the backend turn's finish, the voice's own finish from the transport
\* (taken only while live and not ending, finish_ready/1; GPT-Live's transport
\* sends none), the transcript bound, the owner's stop
\* (fired/2, call.ex:1254-1258; finish_taken/1; cancel_call/2, 946-947; the voice's finish,
\* event/2 -> voice_finished/2, 522-528, 917-927) ->
\* begin_end/3 (977-987) -> await_speech/1 -> close_call/1 (1040-1043), whose
\* advance to `closing` is a record, not a guard -> request_hangup/1.
WEnds(c) ==
    /\ w[c] = "live"
    /\ w' = [w EXCEPT ![c] = "counting"]
    /\ UNCHANGED <<rowVars, wsb, wevt, wclosed, wcancel, wstale, wireVars, mgrVars, repVars,
                   envVars, histVars>>

\* request_hangup/1 -> consume(:cleanup_attempts) -> Ledger.consume/3, ONE Repo
\* call (call.ex:1045-1054, 1343-1348): `UPDATE ... SET cleanup_attempts =
\* cleanup_attempts + 1 WHERE id = ? AND cleanup_attempts < ?`, no guard on the
\* status (phone_calls_sql.ex:564-567). On {:ok, _} start_hangup/1 sends the one
\* hang-up in a task (1056-1067). On any error, a timeout or the cap included,
\* nothing is sent and the call goes on to drain_or_finalize/1 (1052, 1101).
WCount(c) ==
    /\ w[c] = "counting"
    /\ IF CountsBeforeHangup
       THEN \E o \in Outcomes(WorkerWritesFail) :
               LET fits == counted[c] < CleanupCap IN
               /\ counted' = [counted EXCEPT ![c] = IF Lands(o) /\ fits THEN @ + 1 ELSE @]
               /\ IF o = "ok" /\ fits
                  THEN /\ w' = [w EXCEPT ![c] = "hanging"]
                       /\ hq' = [hq EXCEPT ![c] = "local"]
                       /\ UNCHANGED wsb
                  ELSE /\ w' = [w EXCEPT ![c] = AfterHangup(c)]
                       /\ wsb' = [wsb EXCEPT ![c] = IF AfterHangup(c) = "finalizing"
                                                    THEN FALSE ELSE @]
                       /\ UNCHANGED hq
       ELSE /\ w' = [w EXCEPT ![c] = "hanging"]
            /\ hq' = [hq EXCEPT ![c] = "local"]
            /\ UNCHANGED <<counted, wsb>>
    /\ UNCHANGED <<st, req, sess, closedAt, released, expired, wevt, wclosed, wcancel, wstale,
                   cr, windowOver, car, hpend, mq, mgrVars, repVars, envVars, histVars>>

\* The hang-up task sends its one request (hangup_once/4, call.ex:1069-1073 ->
\* the transport's hangup/3 with the credentials, transport.ex:130-132 ->
\* OpenAILive.hangup/2 -> request_once/3, openai_live.ex:262-272): it may now
\* reach OpenAI. A task step.
HangupSends(c) ==
    /\ hq[c] = "local"
    /\ hq' = [hq EXCEPT ![c] = "sent"]
    /\ hpend' = [hpend EXCEPT ![c] = Sat(@ + 1, CleanupCap)]
    /\ reached' = [reached EXCEPT ![c] = Sat(@ + 1, CleanupCap)]
    /\ UNCHANGED <<rowVars, wkrVars, cr, windowOver, car, mq, mgrVars, repVars, envVars,
                   created, placed, late, confirmedEnd, sessOnSettled, replayed,
                   repeatRefused, refusedHeld, claimRefused, mgrHung, lostHangup, gaveUp,
                   closers, sends>>

\* The hang-up never leaves ({:not_sent, _}, after the resends inside the
\* cleanup window, call.ex:1085-1099): after_hangup/2. A task step.
WHangupUnsent(c) ==
    /\ HangupsFail /\ w[c] = "hanging" /\ hq[c] = "local"
    /\ hq' = [hq EXCEPT ![c] = "none"]
    /\ w' = [w EXCEPT ![c] = AfterHangup(c)]
    /\ wsb' = [wsb EXCEPT ![c] = IF AfterHangup(c) = "finalizing" THEN FALSE ELSE @]
    /\ UNCHANGED <<rowVars, wevt, wclosed, wcancel, wstale, cr, windowOver, car, hpend, mq,
                   mgrVars, repVars, envVars, histVars>>

\* The hang-up's answer arrives, OpenAI's own or {:unknown, _} at the
\* request's receive_timeout (Limits.hangup_response_wait_ms/0): task_done(:hangup)
\* -> hangup_answered/2 -> after_hangup/2 (call.ex:1304-1305, 1088-1101).
\* Accepted, refused or unknown, it is never sent again. A task step.
WHangupAnswered(c) ==
    /\ w[c] = "hanging" /\ hq[c] = "sent"
    /\ hq' = [hq EXCEPT ![c] = "none"]
    /\ w' = [w EXCEPT ![c] = AfterHangup(c)]
    /\ wsb' = [wsb EXCEPT ![c] = IF AfterHangup(c) = "finalizing" THEN FALSE ELSE @]
    /\ UNCHANGED <<rowVars, wevt, wclosed, wcancel, wstale, cr, windowOver, car, hpend, mq,
                   mgrVars, repVars, envVars, histVars>>

\* The hang-up watchdog fires (fired(:hangup_watchdog), call.ex:1251, 1066)
\* at Limits.hangup_wait_ms/0, 30 s (limits.ex:169-172), which equals the
\* hang-up request's own bounds, the 15 s pool checkout (http_client.ex:86,
\* 132) and the 15 s receive_timeout (openai_live.ex:329, limits.ex:381): it
\* can fire first with nothing hung. The task is stopped, its
\* result unknown (1319-1320); a request that had not left never leaves.
WHangupWatchdog(c) ==
    /\ TasksHang /\ w[c] = "hanging" /\ hq[c] # "none"
    /\ hq' = [hq EXCEPT ![c] = "none"]
    /\ w' = [w EXCEPT ![c] = AfterHangup(c)]
    /\ wsb' = [wsb EXCEPT ![c] = IF AfterHangup(c) = "finalizing" THEN FALSE ELSE @]
    /\ UNCHANGED <<rowVars, wevt, wclosed, wcancel, wstale, cr, windowOver, car, hpend, mq,
                   mgrVars, repVars, envVars, histVars>>

\* OpenAI acts on a hang-up request that reached it, the worker's or the
\* Manager's: accepted, it ends the session, and a connection still attached
\* carries session.closed; refused, nothing changes.
CarrierTakesHangup(c, ok) ==
    /\ hpend[c] > 0 /\ (ok \/ HangupsFail)
    /\ hpend' = [hpend EXCEPT ![c] = @ - 1]
    /\ car' = [car EXCEPT ![c] = IF ok /\ @ = "live" THEN "closed" ELSE @]
    /\ wevt' = [wevt EXCEPT ![c] = @ \/ (ok /\ car[c] = "live" /\ wsb[c])]
    /\ UNCHANGED <<rowVars, w, wsb, wclosed, wcancel, wstale, cr, windowOver, hq, mq, mgrVars,
                   repVars, envVars, histVars>>

\* session.closed reaches the worker (connection/2 -> event/2 -> session_closed/2,
\* call.ex:323-325, 531, 581-589): record_closure/1 first, ONE Repo call,
\* `UPDATE ... SET closed_at = ? ... WHERE id = ? AND closed_at IS NULL AND
\* status IN ('connecting', 'ringing', 'active', 'closing')`
\* (phone_calls_sql.ex:586-594), a record whose failure is only logged
\* (call.ex:1359-1366); then a live call ends with no hang-up (close_call/1
\* finds state.closed) and a call in its hang-up or drain finalizes (finalize/1
\* shuts the hang-up task down, 1129-1134; a request that left stays left).
WSeesClosed(c) ==
    LET guard == ~closedAt[c] /\ st[c] = "live" IN
    /\ wevt[c] /\ w[c] \in {"live", "hanging", "draining"}
    /\ \E o \in Outcomes(WorkerWritesFail) :
          closedAt' = [closedAt EXCEPT ![c] = @ \/ (Lands(o) /\ guard)]
    /\ wevt' = [wevt EXCEPT ![c] = FALSE]
    /\ wclosed' = [wclosed EXCEPT ![c] = TRUE]
    /\ w' = [w EXCEPT ![c] = "finalizing"]
    /\ wsb' = [wsb EXCEPT ![c] = FALSE]
    /\ hq' = [hq EXCEPT ![c] = "none"]
    /\ UNCHANGED <<st, req, sess, counted, released, expired, wcancel, wstale, cr, windowOver,
                   car, hpend, mq, mgrVars, repVars, envVars, histVars>>

\* The connection drops, or never attaches (connection/2 {:attach_failed, _},
\* {:closed, _}, the :EXIT, fired(:attach); call.ex:483-486, 497-511,
\* 1254): a live call ends with no connection (lost_connection/2 -> begin_end/2),
\* a drain finalizes (503), the hang-up stage carries on (504).
SidebandLost(c) ==
    /\ SidebandsDrop /\ wsb[c] /\ w[c] \in Alive
    /\ wsb' = [wsb EXCEPT ![c] = FALSE]
    /\ w' = [w EXCEPT ![c] = CASE @ = "live" -> "counting"
                                [] @ = "draining" -> "finalizing"
                                [] OTHER -> @]
    /\ UNCHANGED <<rowVars, wevt, wclosed, wcancel, wstale, wireVars, mgrVars, repVars,
                   envVars, histVars>>

\* The drain passes with no session.closed (fired(:drain) -> finalize/1,
\* call.ex:1105, 1264).
WDrainEnds(c) ==
    /\ DrainBounded /\ w[c] = "draining"
    /\ w' = [w EXCEPT ![c] = "finalizing"]
    /\ wsb' = [wsb EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<rowVars, wevt, wclosed, wcancel, wstale, wireVars, mgrVars, repVars,
                   envVars, histVars>>

\* The outcome reading ends, by its own answer or its watchdog
\* (task_done(:extract), fired(:extract_watchdog) -> report_reading/2 ->
\* report_outcome/2 -> report/5, call.ex:1307-1308, 1253, 1173-1234): a session
\* that closed is ended, one that did not is closure_unconfirmed, whatever the
\* hang-up answered (end_report.ex:68-70).
WReport(c) ==
    /\ w[c] = "finalizing"
    /\ GoneReporting(c, IF wclosed[c] \/ ~ClosureNeedsEvidence THEN "ended"
                        ELSE "closure_unconfirmed")
    /\ UNCHANGED <<rowVars, wsb, wevt, wclosed, wcancel, wstale, wireVars, mpc, tracked, pk,
                   ps, ph, wf, repVars, envVars, histVars>>

\* The worker raises or is killed. Its linked tasks die with it: a create or
\* hang-up that had not left never leaves, an answer on its way reaches no
\* one, a create in flight can still be placed. The Manager that monitors it
\* gets its DOWN; one restarted since monitors nothing of it.
WDies(c) ==
    /\ WorkersCanDie /\ wdeaths < MaxWorkerDeaths /\ w[c] \in Alive
    /\ wdeaths' = wdeaths + 1
    /\ w' = [w EXCEPT ![c] = "gone"]
    /\ wsb' = [wsb EXCEPT ![c] = FALSE]
    /\ wevt' = [wevt EXCEPT ![c] = FALSE]
    /\ cr' = [cr EXCEPT ![c] = IF @ = "transit" THEN "transit" ELSE "none"]
    /\ hq' = [hq EXCEPT ![c] = "none"]
    /\ mbox' = IF c \in tracked /\ ~wstale[c]
               THEN Append(mbox, [kind |-> "down", call |-> c, st |-> "none"])
               ELSE mbox
    /\ lostHangup' = [lostHangup EXCEPT ![c] = @ \/ (w[c] = "hanging" /\ hq[c] = "local")]
    /\ UNCHANGED <<rowVars, wclosed, wcancel, wstale, windowOver, car, hpend, mq, mpc, tracked,
                   pk, ps, ph, wf, repVars, starts, mcrashes, cancels, created, placed, late,
                   confirmedEnd, reached, sessOnSettled, replayed, repeatRefused, refusedHeld,
                   claimRefused, mgrHung, gaveUp, closers, sends>>

-----------------------------------------------------------------------------
(* The far side on its own *)

\* The other side hangs up, the carrier ends the call, or OpenAI's own limit
\* ends it; an attached connection carries session.closed.
CarrierCloses(c) ==
    /\ car[c] = "live"
    /\ car' = [car EXCEPT ![c] = "closed"]
    /\ wevt' = [wevt EXCEPT ![c] = @ \/ wsb[c]]
    /\ UNCHANGED <<rowVars, w, wsb, wclosed, wcancel, wstale, cr, windowOver, hq, hpend, mq,
                   mgrVars, repVars, envVars, histVars>>

\* The clock passes an uncertain row's slot_expires_at (claim_dispatch/4 writes
\* it: Limits.slot_hold_ms/1 of the row's profile, ledger.ex:175-184,
\* limits.ex:493-502). The bound is the create window and the profile's own
\* limits on a session (carrier_profile.ex:93-94: 3 min ringing, 2 h
\* connected for telnyx_credential_v1), so by then
\* OpenAI has ended the call and holds no hang-up still to act on. A worker
\* and a cleanup task end long before (declared bound).
SlotExpires(c) ==
    /\ st[c] \in Uncertain /\ ~expired[c]
    /\ w[c] \in {"none", "gone"} /\ mq[c] = 0
    /\ expired' = [expired EXCEPT ![c] = TRUE]
    /\ car' = [car EXCEPT ![c] = IF @ = "live" THEN "closed" ELSE @]
    /\ cr' = [cr EXCEPT ![c] = IF @ = "transit" THEN "none" ELSE @]
    /\ windowOver' = [windowOver EXCEPT ![c] = TRUE]
    /\ hpend' = [hpend EXCEPT ![c] = 0]
    /\ UNCHANGED <<st, req, sess, closedAt, counted, released, wkrVars, hq, mq, mgrVars,
                   repVars, envVars, histVars>>

-----------------------------------------------------------------------------
(* The Manager's terminal write                                             *)

\* post_terminal/2 (manager.ex:897-914) for a report in Reports: the terminal
\* write itself leases the report (next_delivery_at, leased/2, manager.ex:790,
\* 1518-1519); each run of post_terminal/2 starts a hand-off task, with no test
\* of whether one already ran.
ReportStarts(c, landed, after) ==
    IF c \in Reports
    THEN /\ rep' = [rep EXCEPT ![c] = IF landed THEN "pending" ELSE @]
         /\ leased' = [leased EXCEPT ![c] = IF landed THEN TRUE ELSE @]
         /\ handN' = [handN EXCEPT ![c] = IF after THEN Sat(@ + 1, 3) ELSE @]
    ELSE UNCHANGED <<rep, leased, handN>>

\* write_terminal/4 (manager.ex:741-751), source `src`, try `k`, for a decided
\* status `s`: ONE Repo call, Ledger.terminalize/4 -> `UPDATE ... WHERE id = ?
\* AND status IN (non-terminal)` (phone_calls_sql.ex:352-354, 613-620), or
\* fail_undispatched for a never-dispatched row (guarded on `admitted`,
\* 349-350). `o` is the store's answer, `co` the cleanup count's.
\*  - {:ok, row}: write_landed/3 clears the call's failure kind (853-862), and
\*    after_terminal/3 (794-797) runs post_terminal/2 and, for a settle that
\*    wants one, request_cleanup/3 (1042-1052): Ledger.consume of
\*    cleanup_attempts (`< ?` the cap, no other test), then the hang-up in a
\*    HandoffSupervisor task; a count refused or unanswered sends nothing.
\*    Nothing else writes the row of a worker that is gone, so it is this step;
\*  - :already_terminal: already_terminal/4 (799-804) drops it, unless the
\*    call's failure kind is :maybe_landed, when landed_late/3 (806-811) runs
\*    after_terminal/3 on the row as it is, whoever settled it;
\*  - an error or a timeout: write_failed/5 (813-825): under the try bound,
\*    note_failure/4 keeps the kind per call, :maybe_landed for any timeout and
\*    kept once set (827-846), and schedule_write/5 (848-851) arms a timer whose
\*    ref it drops, so no other write cancels it; at the bound, clear_failure/2
\*    and the row is left for the next boot. A timeout is written all the same.
MgrWrite(c, src, s, hang, k, o, co) ==
    LET nonterm == st[c] \in NonTerminal
        landed  == Lands(o) /\ nonterm
        late2   == o = "ok" /\ ~nonterm /\ (wf[c] = "maybe" \/ ~DropsAlreadyTerminal)
        after   == (o = "ok" /\ nonterm) \/ late2
        keep    == o # "ok" /\ k < MaxWriteAttempts
        key     == <<c, src>>
        fits    == counted[c] < CleanupCap
        counts  == after /\ hang /\ Lands(co) /\ fits
    IN
    /\ st' = [st EXCEPT ![c] = IF landed THEN s ELSE @]
    /\ confirmedEnd' = [confirmedEnd EXCEPT ![c] = @ \/ (landed /\ s \in Confirmed)]
    /\ counted' = [counted EXCEPT ![c] = IF counts THEN @ + 1 ELSE @]
    /\ mq' = [mq EXCEPT ![c] = IF counts /\ co = "ok" THEN Sat(@ + 1, CleanupCap) ELSE @]
    /\ pk' = [pk EXCEPT ![key] = IF keep THEN k ELSE 0]
    /\ ps' = [ps EXCEPT ![key] = IF keep THEN s ELSE "none"]
    /\ ph' = [ph EXCEPT ![key] = keep /\ hang]
    /\ wf' = [wf EXCEPT ![c] = IF ~keep THEN "none"
                               ELSE IF @ = "maybe" \/ o = "timeout" THEN "maybe"
                               ELSE "not_written"]
    /\ gaveUp' = (gaveUp \/ (o = "refused" /\ ~keep))
    /\ closers' = [closers EXCEPT ![c] = IF after THEN Sat(@ + 1, 2) ELSE @]
    /\ ReportStarts(c, landed, after)

MgrWriteKeeps == UNCHANGED <<st, confirmedEnd, counted, mq, pk, ps, ph, wf, gaveUp, closers,
                             rep, leased, handN>>

\* What a Manager write leaves alone, beside mpc, tracked, mbox and cancels.
MgrRest == <<req, sess, closedAt, released, expired, wkrVars, cr, windowOver, car, hq, hpend,
             ratt, tickWait, starts, wdeaths, mcrashes, created, placed, late, reached,
             sessOnSettled, replayed, repeatRefused, refusedHeld, claimRefused, mgrHung,
             lostHangup, sends>>

MOutcomes == Outcomes(ManagerWritesFail)

\* handle_info({:phone_call_ended, _, report}) -> ended/3 (manager.ex:426-428,
\* 707-717): a tracked call is untracked (its DOWN flushed) and its report
\* written (write_end_report/3, 719-724); an untracked call's report is only
\* logged.
MReport ==
    /\ mpc = "idle" /\ mbox # <<>> /\ Head(mbox).kind = "report"
    /\ LET m == Head(mbox) IN
       /\ mbox' = Tail(mbox)
       /\ IF m.call \in tracked
          THEN /\ tracked' = tracked \ {m.call}
               /\ \E o \in MOutcomes : MgrWrite(m.call, "end", m.st, FALSE, 1, o, "ok")
          ELSE /\ UNCHANGED tracked
               /\ MgrWriteKeeps
    /\ UNCHANGED <<mpc, cancels>>
    /\ UNCHANGED MgrRest

\* handle_info({:DOWN, ...}) -> down/3 -> lost_worker/3 -> settle_id/3
\* (manager.ex:430-432, 945-977, 733): Ledger.get, then settle/3 and the
\* terminal write. The worker is gone and every Repo request it sent ran
\* before this read, so the read and the write are one step.
MDown ==
    /\ mpc = "idle" /\ mbox # <<>> /\ Head(mbox).kind = "down"
    /\ LET c == Head(mbox).call IN
       /\ mbox' = Tail(mbox)
       /\ tracked' = tracked \ {c}
       /\ IF c \in tracked /\ LostWorkerSettled /\ st[c] \in NonTerminal
          THEN \E o, co \in MOutcomes : MgrWrite(c, "down", Decide(c).s, Decide(c).hang, 1, o, co)
          ELSE MgrWriteKeeps
    /\ UNCHANGED <<mpc, cancels>>
    /\ UNCHANGED MgrRest

\* handle_info({:phone_call_retry_write, ...}) -> write_terminal/4
\* (manager.ex:455-458): one kept write's timer fires, whatever wrote the row
\* since.
MRetry(c, src) ==
    /\ mpc = "idle" /\ pk[<<c, src>>] > 0
    /\ \E o, co \in MOutcomes :
          MgrWrite(c, src, ps[<<c, src>>], ph[<<c, src>>], pk[<<c, src>>] + 1, o, co)
    /\ UNCHANGED <<mpc, tracked, mbox, cancels>>
    /\ UNCHANGED MgrRest

\* The Manager's cleanup task sends its one hang-up
\* (Task.Supervisor.async_nolink under the HandoffSupervisor, handed the row,
\* manager.ex:1046-1048) through the transport the row's profile names
\* (CallTransport.cleanup_hangup/2, call_transport.ex:375-382 ->
\* OpenAILive.Transport.cleanup_hangup/2, transport.ex:141-150). Its answer
\* is only recorded (record_cleanup/4). A task step.
MCleanupSends(c) ==
    /\ mq[c] > 0
    /\ mq' = [mq EXCEPT ![c] = @ - 1]
    /\ hpend' = [hpend EXCEPT ![c] = Sat(@ + 1, CleanupCap)]
    /\ reached' = [reached EXCEPT ![c] = Sat(@ + 1, CleanupCap)]
    /\ mgrHung' = TRUE
    /\ UNCHANGED <<rowVars, wkrVars, cr, windowOver, car, hq, mgrVars, repVars, envVars,
                   created, placed, late, confirmedEnd, sessOnSettled, replayed,
                   repeatRefused, refusedHeld, claimRefused, lostHangup, gaveUp, closers,
                   sends>>

\* The cleanup's request never leaves (no key resolves, a refused connection;
\* the resends that record_cleanup/4 makes are left out). A task step.
MCleanupUnsent(c) ==
    /\ HangupsFail /\ mq[c] > 0
    /\ mq' = [mq EXCEPT ![c] = @ - 1]
    /\ UNCHANGED <<rowVars, wkrVars, cr, windowOver, car, hq, hpend, mgrVars, repVars, envVars,
                   histVars>>

\* The Manager dies (a raise, or any restart of the subtree). Its mailbox, its
\* write_failures and its retry timers die with it. PhoneCalls.Supervisor is
\* :rest_for_one over CallRegistry, HandoffSupervisor, Manager,
\* CallSupervisor, the transports' own processes (CallTransport.children/1),
\* DeliveryWorker (supervisor.ex:99-107): the CallSupervisor after it is
\* terminated first, ending every worker (the worker traps exits,
\* call.ex:275, and has no terminate/2: it sends nothing more), and the
\* HandoffSupervisor before it keeps the hand-offs and cleanup tasks running.
\* The new Manager's init returns {:continue, :reconcile} (manager.ex:390-392).
\* Without the order the workers run on with a dead Manager's pid.
MCrash ==
    /\ ManagerCanCrash /\ mcrashes < MaxManagerCrashes
    /\ mcrashes' = mcrashes + 1
    /\ mpc' = "reconcile" /\ tracked' = {} /\ mbox' = <<>>
    /\ pk' = [k \in Keys |-> 0] /\ ps' = [k \in Keys |-> "none"] /\ ph' = [k \in Keys |-> FALSE]
    /\ wf' = [c \in Calls |-> "none"]
    /\ IF RestForOne
       THEN /\ w' = [c \in Calls |-> IF w[c] \in Alive THEN "gone" ELSE w[c]]
            /\ wsb' = [c \in Calls |-> FALSE] /\ wevt' = [c \in Calls |-> FALSE]
            /\ cr' = [c \in Calls |-> IF cr[c] = "transit" THEN "transit" ELSE "none"]
            /\ hq' = [c \in Calls |-> "none"]
            /\ lostHangup' = [c \in Calls |->
                                lostHangup[c] \/ (w[c] = "hanging" /\ hq[c] = "local")]
            /\ UNCHANGED wstale
       ELSE /\ wstale' = [c \in Calls |-> wstale[c] \/ w[c] \in Alive]
            /\ UNCHANGED <<w, wsb, wevt, cr, hq, lostHangup>>
    /\ UNCHANGED <<rowVars, wclosed, wcancel, windowOver, car, hpend, mq, repVars, starts,
                   wdeaths, cancels, created, placed, late, confirmedEnd, reached,
                   sessOnSettled, replayed, repeatRefused, refusedHeld, claimRefused, mgrHung,
                   gaveUp, closers, sends>>

\* handle_continue(:reconcile) -> boot/1 -> reconcile/1 (manager.ex:398-400,
\* 1349, 1311-1316): Ledger.unsettled, then settle_row/3 for every row (979-984)
\* with the terminal write, the closer and any cleanup count. No worker of
\* this VM is left, and the dead workers' requests ran before the scan, so it
\* is one step. A scan that fails is logged and settles nothing (1314,
\* 1318-1321).
MReconcile ==
    LET todo == {c \in Calls : ReconcilesAtBoot /\ st[c] \in NonTerminal}
        hangs(c) == c \in todo /\ Decide(c).hang /\ counted[c] < CleanupCap
    IN
    /\ mpc = "reconcile"
    /\ mpc' = "idle"
    /\ \/ /\ st' = [c \in Calls |-> IF c \in todo THEN Decide(c).s ELSE st[c]]
          /\ confirmedEnd' = [c \in Calls |->
                                confirmedEnd[c] \/ (c \in todo /\ Decide(c).s \in Confirmed)]
          /\ counted' = [c \in Calls |-> IF hangs(c) THEN counted[c] + 1 ELSE counted[c]]
          /\ mq' = [c \in Calls |-> IF hangs(c) THEN Sat(mq[c] + 1, CleanupCap) ELSE mq[c]]
          /\ closers' = [c \in Calls |-> IF c \in todo THEN Sat(closers[c] + 1, 2) ELSE closers[c]]
          /\ rep' = [c \in Calls |-> IF c \in todo /\ c \in Reports THEN "pending" ELSE rep[c]]
          /\ leased' = [c \in Calls |-> IF c \in todo /\ c \in Reports THEN TRUE ELSE leased[c]]
          /\ handN' = [c \in Calls |->
                         IF c \in todo /\ c \in Reports THEN Sat(handN[c] + 1, 3) ELSE handN[c]]
       \/ /\ ManagerWritesFail
          /\ UNCHANGED <<st, confirmedEnd, counted, mq, closers, rep, leased, handN>>
    /\ UNCHANGED <<req, sess, closedAt, released, expired, wkrVars, cr, windowOver, car, hq,
                   hpend, tracked, mbox, pk, ps, ph, wf, ratt, tickWait, envVars, created,
                   placed, late, reached, sessOnSettled, replayed, repeatRefused, refusedHeld,
                   claimRefused, mgrHung, lostHangup, gaveUp, sends>>

-----------------------------------------------------------------------------
(* The owner                                                                *)

\* handle_call({:cancel, ...}) -> cancel_call/3 -> cancel_row/3
\* (manager.ex:408-411, 1140-1153): Ledger.get_for_owner, then for a tracked
\* call notify_worker/3 (a cast, 1198-1205) and, for an admitted row,
\* fail_undispatched guarded on `admitted` and then post_terminal/2
\* (stop_tracked/3, 1158-1169): a worker that claimed first wins, and the call
\* is asked to stop instead; the store answers here. An untracked row has no
\* worker and is settled by what it proves (stop_untracked/3 -> settle_row/3,
\* 1193-1196), a write like any other.
OwnerCancel(c) ==
    /\ OwnerCancels /\ cancels < MaxCancels /\ mpc = "idle" /\ st[c] \in NonTerminal
    /\ cancels' = cancels + 1
    /\ IF c \in tracked
       THEN /\ wcancel' = [wcancel EXCEPT ![c] = @ \/ w[c] \in Alive]
            /\ IF st[c] = "admitted"
               THEN MgrWrite(c, "stop", "failed", FALSE, 1, "ok", "ok")
               ELSE MgrWriteKeeps
       ELSE /\ UNCHANGED wcancel
            /\ \E o, co \in MOutcomes :
                  MgrWrite(c, "stop", Decide(c).s, Decide(c).hang, 1, o, co)
    /\ UNCHANGED <<mpc, tracked, mbox>>
    /\ UNCHANGED <<req, sess, closedAt, released, expired, w, wsb, wevt, wclosed, wstale, cr,
                   windowOver, car, hq, hpend, ratt, tickWait, starts, wdeaths, mcrashes,
                   created, placed, late, reached, sessOnSettled, replayed, repeatRefused,
                   refusedHeld, claimRefused, mgrHung, lostHangup, sends>>

\* handle_call({:confirm_ended, ...}) -> release_on_owners_word/4
\* (manager.ex:420-423, 1385-1398): an uncertain row that still holds the slot
\* (confirmable/2) -> Ledger.release_slot/4, `UPDATE ... WHERE id = ? AND status
\* IN (uncertain) AND slot_released_at IS NULL` (phone_calls_sql.ex:627-636).
\* Nothing in the code waits out the create window. The owner confirms only
\* when the portal shows no call in progress.
OwnerRelease(c) ==
    /\ OwnerReleases /\ mpc = "idle"
    /\ st[c] \in Uncertain /\ ~released[c] /\ ~expired[c]
    /\ car[c] # "live"
    /\ released' = [released EXCEPT ![c] = TRUE]
    /\ UNCHANGED <<st, req, sess, closedAt, counted, expired, wkrVars, wireVars, mgrVars,
                   repVars, envVars, histVars>>

-----------------------------------------------------------------------------
(* The report: PhoneCalls.Delivery and PhoneCalls.DeliveryWorker            *)

Sent   == IF ReportSendsFail THEN {TRUE, FALSE} ELSE {TRUE}
Marked == IF MarksFail THEN {TRUE, FALSE} ELSE {TRUE}

RepRest == <<rowVars, wkrVars, wireVars, mgrVars, envVars, created, placed, late,
             confirmedEnd, reached, sessOnSettled, replayed, repeatRefused, refusedHeld,
             claimRefused, mgrHung, lostHangup, gaveUp, closers>>

\* Delivery.hand_off/2 in its task (delivery.ex:150-187): the continuation or
\* one inline send, then mark/3, ONE Repo call (197-205): `UPDATE ... WHERE id
\* = ? AND status IN (terminal)`, no guard on the report's own state
\* (phone_calls_sql.ex:638-648), and nothing before the send reads it. Sent ->
\* written; failed -> the first of the attempts, with its backoff
\* (first_failure/2, 189-195). A mark the store refuses is only logged (203).
HandOff(c) ==
    /\ handN[c] > 0
    /\ handN' = [handN EXCEPT ![c] = @ - 1]
    /\ sends' = [sends EXCEPT ![c] = SatR(@ + 1)]
    /\ \E sent \in Sent, marked \in Marked :
          IF ~marked THEN UNCHANGED <<rep, ratt, leased>>
          ELSE IF sent
          THEN /\ rep' = [rep EXCEPT ![c] = IF MarksSentReport THEN "written" ELSE @]
               /\ UNCHANGED <<ratt, leased>>
          ELSE /\ ratt' = [ratt EXCEPT ![c] = 1]
               /\ leased' = [leased EXCEPT ![c] = TRUE]
               /\ UNCHANGED rep
    /\ UNCHANGED tickWait
    /\ UNCHANGED RepRest

\* The clock passes next_delivery_at: the lease (which outlasts the hand-off,
\* Limits.handoff_lease_ms/0, limits.ex:265-272: a declared bound) or a backoff.
LeaseEnds(c) ==
    /\ leased[c] /\ handN[c] = 0
    /\ leased' = [leased EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<rep, ratt, handN, tickWait, sends>>
    /\ UNCHANGED RepRest

\* handle_info(:tick) -> run_tick/1 (delivery_worker.ex:66-68, 125-136):
\* Ledger.pending_reports, `report_status = 'pending' AND status IN (terminal)
\* AND (next_delivery_at IS NULL OR next_delivery_at <= now)`, with no age
\* limit (phone_calls_sql.ex:409-419); then attempt/3 (152-157): one send and
\* its mark, write/3 (180-188): sent -> written; failed -> attempts + 1 and a
\* backoff, or at the cap delivery_unconfirmed (failed/4, 159-178). A mark the
\* store refuses is only logged: the row keeps its attempts and its due time.
\* No other process touches the report between the send and the mark. The
\* row is next attempted on the next tick (tickWait).
DwAttempt(c) ==
    /\ rep[c] = "pending" /\ st[c] \in Terminal /\ ~leased[c] /\ ~tickWait[c]
    /\ sends' = [sends EXCEPT ![c] = SatR(@ + 1)]
    /\ tickWait' = [tickWait EXCEPT ![c] = TRUE]
    /\ \E sent \in Sent, marked \in Marked :
          IF ~marked THEN UNCHANGED <<rep, ratt, leased>>
          ELSE IF sent
          THEN /\ rep' = [rep EXCEPT ![c] = IF MarksSentReport THEN "written" ELSE @]
               /\ UNCHANGED <<ratt, leased>>
          ELSE LET tried == ratt[c] + 1 IN
               IF AttemptsCapped /\ tried >= MaxReportAttempts
               THEN /\ rep' = [rep EXCEPT ![c] = "unconfirmed"]
                    /\ ratt' = [ratt EXCEPT ![c] = tried]
                    /\ UNCHANGED leased
               ELSE /\ ratt' = [ratt EXCEPT ![c] = Sat(tried, MaxReportAttempts)]
                    /\ leased' = [leased EXCEPT ![c] = TRUE]
                    /\ UNCHANGED rep
    /\ UNCHANGED handN
    /\ UNCHANGED RepRest

\* The delivery worker's next tick (rearm/1, delivery_worker.ex:110-119,
\* Limits.delivery_tick_ms/0).
TickPasses(c) ==
    /\ tickWait[c]
    /\ tickWait' = [tickWait EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<rep, ratt, handN, leased, sends>>
    /\ UNCHANGED RepRest

-----------------------------------------------------------------------------

\* Fermix has nothing left to do: no worker runs, the Manager's mailbox is
\* empty and no retry timer is armed, no cleanup task waits to send, and every
\* modelled report is settled. OpenAI may still hold a call nothing can end,
\* or a request it has not acted on: that is for the properties to judge.
Done ==
    /\ \A c \in Calls : w[c] \in {"none", "gone"} /\ mq[c] = 0 /\ NoRetry(c)
    /\ mpc = "idle" /\ mbox = <<>>
    /\ \A c \in Reports : rep[c] # "pending" /\ handN[c] = 0

Terminated == Done /\ UNCHANGED vars

\* The worker's steps Fermix drives: its continue, its timers, its own
\* messages (a connection's event already in its mailbox).
WorkerFair(c) ==
    \/ WDispatch(c) \/ WCreateWatchdog(c) \/ WRecord(c) \/ WEnds(c) \/ WCount(c)
    \/ WHangupWatchdog(c) \/ WSeesClosed(c) \/ WDrainEnds(c) \/ WReport(c)

\* A task's steps: each request it makes and its answer come within the
\* request's own bounds (request_once/3's pool checkout, the receive_timeout),
\* unless tasks can hang.
TaskStep(c) ==
    \/ CreateLeaves(c) \/ WCreateNotSent(c) \/ WCreateAnswered(c) \/ WCreateTransportUnknown(c)
    \/ HangupSends(c) \/ WHangupUnsent(c) \/ WHangupAnswered(c)
    \/ MCleanupSends(c) \/ MCleanupUnsent(c)

MgrFair == MReport \/ MDown \/ MReconcile \/ \E c \in Calls, s \in Srcs : MRetry(c, s)

ReportFair(c) == HandOff(c) \/ LeaseEnds(c) \/ DwAttempt(c) \/ TickPasses(c)

Next ==
    \/ \E r \in Requests : Submit(r)
    \/ \E c \in Calls :
          \/ WDispatch(c) \/ WRecord(c) \/ WEnds(c) \/ WCount(c) \/ WSeesClosed(c)
          \/ WDrainEnds(c) \/ WReport(c) \/ WCreateWatchdog(c) \/ WHangupWatchdog(c)
          \/ TaskStep(c) \/ WDies(c) \/ SidebandLost(c) \/ CreateWindowPasses(c)
          \/ \E ok \in BOOLEAN : CarrierTakesCreate(c, ok) \/ CarrierTakesHangup(c, ok)
          \/ CarrierCloses(c) \/ SlotExpires(c)
          \/ \E s \in Srcs : MRetry(c, s)
          \/ OwnerCancel(c) \/ OwnerRelease(c)
          \/ HandOff(c) \/ LeaseEnds(c) \/ DwAttempt(c) \/ TickPasses(c)
    \/ MReport \/ MDown \/ MCrash \/ MReconcile
    \/ Terminated

\* Fairness only on what Fermix drives: each worker's own steps, its tasks'
\* and the Manager's cleanup tasks' steps (bounded by their own request
\* timeouts, unless tasks can hang), the Manager's messages and retry timers,
\* the hand-off, the clock past a lease and the delivery ticks. OpenAI, the
\* carrier, the network's answers, the owner and crashes get none.
Fairness ==
    /\ \A c \in Calls : WF_vars(WorkerFair(c)) /\ WF_vars(TaskStep(c) /\ ~TasksHang)
    /\ WF_vars(MgrFair)
    /\ \A c \in Reports : WF_vars(ReportFair(c))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* PROPERTIES *)

\* "A mandate is dialed at most once" (limits.ex:56-58); "the same request
\* with the same mandate answers the call it already made, whatever holds the
\* slot" (phone_calls_sql.ex:429-431): one create per request and brief.
OneCreatePerRequest ==
    \A r \in Requests : Cardinality({c \in Calls : req[c] = r /\ created[c]}) <= 1

\* "The same request again answers its existing call with `reused: true`"
\* (Manager.start_call/2, manager.ex:208-209): never refused while its call
\* exists.
RepeatAnswered == ~repeatRefused

\* Limits.max_outstanding_calls/0 is 1, and the uncertain hold means "the slot
\* never frees while the provider could still hold the call" (limits.ex:497-499):
\* no two calls are, or may become, live at OpenAI at once.
NoTwoLive == Cardinality({c \in Calls : MayBeLive(c)} ) <= 1

\* An uncertain call keeps the slot "until the owner's release or the bound":
\* a call OpenAI has, or may still place, holds the slot by its row, unless the
\* owner released it.
LiveCallHoldsSlot == \A c \in Calls : MayBeLive(c) => HoldsSlot(c) \/ released[c]

\* "The status says what is known about the remote call, never more"
\* (end_report.ex:6): an ended or failed row is never written for a call that
\* OpenAI has or may still place.
ConfirmedEndIsTrue == \A c \in Calls : confirmedEnd[c] => ~MayBeLive(c)

\* Proposed rule: a session id is written only onto a row that is not settled.
SessionNotOnSettledRow == ~sessOnSettled

\* "One hangup request that may reach the provider, per session"
\* (limits.ex:179-184): never two, by anyone.
OneHangupReachesCarrier == \A c \in Calls : reached[c] <= 1

\* "this process writes the terminal row once, leasing the report to the
\* hand-off ..., emits the closer, and runs the hand-off" (manager.ex:18-22):
\* the closer and the hand-off run once per call.
OneCloser == \A c \in Calls : closers[c] <= 1

\* "An attempt is a row that may have dialed" (phone_calls_sql.ex:466-470): a
\* call OpenAI placed counts toward the day's attempts.
DialedCounts == \A c \in Calls : placed[c] => Counts(c)

\* "the failure that reaches Limits.max_report_delivery_attempts/0 ... nothing
\* sends it again" (delivery_worker.ex:16-18): a report is sent at most that
\* many times, the hand-off's own send counting as the first.
ReportSendsBounded == \A c \in Reports : sends[c] <= MaxReportAttempts

\* Proposed rule: every admitted call's row ends terminal, while the store
\* answers (a lost worker and a restart are "settled by what the row proves",
\* manager.ex:23-25).
EveryCallSettles == \A c \in Calls : (st[c] \in NonTerminal) ~> (st[c] \in Terminal)

\* A pending report ends `written` or in "delivery_unconfirmed, the row's
\* visible end state" (delivery_worker.ex:16-18).
OutboxDrains == \A c \in Reports : (rep[c] = "pending") ~> (rep[c] \in {"written", "unconfirmed"})

-----------------------------------------------------------------------------
(* WITNESSES: each is violated when its scenario is reachable. *)

\* OpenAI places a create after its worker stopped waiting for it.
Witness_LateCreate == ~late

\* A worker counted its hang-up and died before the request left: the row is
\* settled closure_unconfirmed while OpenAI still has the call, and nothing is
\* left that would send one.
Witness_CountedNeverSent ==
    ~\E c \in Calls : /\ lostHangup[c] /\ st[c] = "closure_unconfirmed" /\ reached[c] = 0
                      /\ car[c] = "live" /\ mq[c] = 0 /\ NoRetry(c)

\* The same, for a session whose id the store refused: the row has no session
\* id, so it is settled dispatch_unknown.
Witness_CountedNeverSentUnstored ==
    ~\E c \in Calls : /\ lostHangup[c] /\ st[c] = "dispatch_unknown" /\ reached[c] = 0
                      /\ car[c] = "live" /\ mq[c] = 0 /\ NoRetry(c)

\* With nothing crashing, the worker reported a session with its id on the
\* row and no hang-up ever left for OpenAI (its count refused, or its request
\* never left): the call is up and nothing will send one.
Witness_NoHangupEverSent ==
    ~\E c \in Calls : /\ wdeaths = 0 /\ mcrashes = 0 /\ st[c] = "closure_unconfirmed" /\ sess[c]
                      /\ reached[c] = 0 /\ car[c] = "live" /\ w[c] = "gone"

\* With nothing crashing, the worker's one hang-up reached OpenAI and the
\* call stayed up (refused, or not yet acted on), and no session.closed came:
\* the row is closure_unconfirmed and nothing sends another.
Witness_HangupFailedCallUp ==
    ~\E c \in Calls : /\ wdeaths = 0 /\ mcrashes = 0 /\ st[c] = "closure_unconfirmed"
                      /\ reached[c] = 1 /\ car[c] = "live" /\ w[c] = "gone"

\* The repeated request is answered with the call it already made.
Witness_ReplayAnswered == ~replayed

\* A second request is refused while an uncertain row holds the slot.
Witness_SlotHeldByUncertain == ~refusedHeld

\* Two calls dial in one behaviour, the first ending uncertain.
Witness_SecondCallAfterUncertain ==
    ~\E c, d \in Calls : c # d /\ created[c] /\ created[d] /\ st[c] \in Uncertain

\* The owner's stop ends an admitted call before its worker's claim, and the
\* claim then finds the row ended.
Witness_ClaimAfterCancel == ~claimRefused

\* The Manager's cleanup hang-up for a lost worker leaves for OpenAI.
Witness_ManagerCleanup == ~mgrHung

\* A terminal write the store refused at every try leaves the row unsettled
\* with no worker, holding the slot until the next boot.
Witness_StrandedByStore ==
    ~\E c \in Calls : gaveUp /\ st[c] \in NonTerminal /\ w[c] = "gone" /\ c \notin tracked
                      /\ NoRetry(c) /\ mpc = "idle" /\ mbox = <<>>

\* A report sent again after a failed attempt, every mark landing.
Witness_ReportResent == ~\E c \in Reports : sends[c] >= 2

=============================================================================
