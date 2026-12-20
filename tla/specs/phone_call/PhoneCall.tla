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
(*    causes or the voice's finish; each hang-up counted, then sent, and   *)
(*    another after one that did not end the call, inside the window),     *)
(*    the drain for session.closed, the closure record, the one end        *)
(*    report (Call.EndReport.build/1);                                     *)
(*  - the Manager: every terminal write and its retries (each failed write *)
(*    its own timer), a call closed once, as the write that settled its    *)
(*    row, a lost worker settled by what its row proves (settle/3), its    *)
(*    cleanup hang-ups and their tries, boot reconciliation after a        *)
(*    restart, the owner's stop, the owner's release of an uncertain slot  *)
(*    (for a call whose                                                    *)
(*    placement is unknown, only once its create window passed), and the   *)
(*    closer with its hand-off;                                            *)
(*  - PhoneCalls.Supervisor's :rest_for_one order (a Manager crash ends    *)
(*    every worker first);                                                 *)
(*  - every write of the row (PhoneCallsSql): which are guarded on the     *)
(*    row's state and which are not;                                       *)
(*  - the far side: a create is sent once, and each hang-up request once,  *)
(*    through the transport the row's profile names (CallTransport,        *)
(*    OpenAILive.Transport, OpenAILive, Net.HttpClient.request_once/3); a  *)
(*    create can be placed after its answer was lost, until the create     *)
(*    window ends; the other side can hang up;                             *)
(*  - the report (PhoneCalls.Delivery.hand_off/2 and                       *)
(*    PhoneCalls.DeliveryWorker) for the calls in Reports: each hand-off's *)
(*    send and its mark, then the worker's ticks and the marks it holds    *)
(*    that the store refused.                                              *)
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
(* restart here), the worker's window as a span of time (it passes at any  *)
(* moment of the hang-up stage here), an admission the Repo did not        *)
(* answer, retention, the carrier's channel limit.                         *)
(*                                                                         *)
(* One step = one GenServer callback up to its next Repo call, one Repo    *)
(* call, one step of a task, one effect at OpenAI, the death of a process, *)
(* or a tick of the clock.                                                 *)
(***************************************************************************)

\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/call.ex#init,handle_continue,handle_cast,handle_info,noreply,dispatch,undispatched,claim_dispatch,start_create,created,session_created,carrier_call,after_session,session_not_recorded,attach,connection,connection_closed,lost_connection,event,session_closed,finish_ready,voice_finished,cancel_call,begin_end,stop_attaching,await_speech,close_call,request_hangup,hangups_spent,start_hangup,hangup_once,hangup_wait_ms,stop_wait_left,hangup_elapsed,hangup_answered,resend_in_window?,next_hangup,after_hangup,drain_or_finalize,finalize,close_connection,extract,report_reading,report_outcome,report,timer,fired,task_message,task_expired,task_done,task_result,advance,consume,record_closure,build_state,finish_request,finish_taken @ f323f0dd97d1
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/call/end_report.ex @ 962b15109705
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/call/tasks.ex @ bc1a9fc36bc6
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/call/ending.ex#new,waits_for_speech? @ a9795457849b
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/call_controls.ex#finish_reasons,@finish_reasons @ 5e88be6884d2
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/manager.ex#init,handle_continue,handle_call,handle_info,report_end,admit,admit_row,start_admitted,child_spec,track,ended,write_end_report,end_report_fields,settle_id,fail_undispatched,write_terminal,scheduled_write,retry_taken,run_terminal,terminal_answer,leased,after_terminal,already_terminal,landed_late,write_failed,note_failure,maybe_landed,row_open,write_spent,failure,put_failure,schedule_write,write_landed,clear_failure,refused_end_report,post_terminal,closed,down,worker_gone,lost_worker,settle_row,settle,closed_end,unknown_end,unconfirmed_end,request_cleanup,start_cleanup,cleanup_result,record_cleanup,cleanup_answered,note_cleanup,resend_cleanup,retry_cleanup,cleanup_down,cancel_call,cancel_row,stop_tracked,stop_unanswered,stop_untracked,notify_worker,reconcile,boot,release_on_owners_word,confirmable,release_opens,untrack,untracked,lease_end @ dc2b30200d49
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/supervisor.ex @ c927757b18b2
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/call_supervisor.ex @ 95bce9b3f7df
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/ledger.ex#admit,claim_dispatch,record_session,carrier_call_id,consume,record_closure,fail_undispatched,terminalize,terminal_fields,put_lease,check_outcome,release_slot,release_waits_until,mark_report,get,get_for_owner,unsettled,pending_reports,holds_slot?,terminal?,unexpired?,cap,call @ ee147952d80e
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/repo/phone_calls_sql.ex#handle,admit,admit_new,slot_free,attempts_left,insert,claim_dispatch,record_session,session_refusal,advance,consume,record_closure,closure_refusal,guarded_update,terminal_refusal,release_slot,mark_report,changed_or,update_returning,@holds_slot_sql,@non_terminal,@uncertain,@terminal,@table_body,@index_sql,@terminal_columns @ 2997544b4e0a
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/limits.ex#max_outstanding_calls,max_hangup_requests,hangup_resend_spacing_ms,cleanup_retry_ms,cleanup_window_ms,shutdown_hangup_wait_ms,shutdown_hangup_min_wait_ms,max_report_delivery_attempts,max_terminal_write_attempts,terminal_write_retry_ms,handoff_lease_ms,max_carrier_call_id_bytes,max_create_wait_ms,create_response_wait_ms,hangup_response_wait_ms,terminal_drain_ms,delivery_tick_ms,provider_lifetime_bound_ms,slot_hold_ms,hangup_wait_ms @ d270076cd6cb
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/call_transport.ex#cleanup_hangup,hangup_again?,hangup_answer,cleanup_answer,failed_answer,wired @ eb829f1466e0
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/openai_live.ex#create_session,hangup @ a14a197a9645
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/openai_live/transport.ex#create_session,hangup,cleanup_hangup,send_hangup,cleanup_key @ e422116cdeb8
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/carrier_profile.ex#@profiles,fetch,fetch!,default @ 825200103947
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/config.ex#profile,credentials @ 6717b9bf19b6
\* SOURCE: apps/fermix_core/lib/fermix_core/net/http_client.ex#request_once,classify_once @ da61bdfcc8b8
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/delivery.ex#hand_off,continue_or_send,send_inline,first_failure,mark,deliver,text @ db1ed5e4da2f
\* SOURCE: apps/fermix_core/lib/fermix_core/phone_calls/delivery_worker.ex#handle_info,run_tick,forget_settled,attempt,resume,due?,send_report,failure,write,recorded,hold,rearm @ d85970011200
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
    HangupCap,          \* the hang-up requests a session gets in all, and the
                        \* Manager's cleanup tries, Ledger.cap(:cleanup_attempts)
                        \* (the code's Limits.max_hangup_requests/0 is 3)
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
    TasksHang,          \* a task is still running when its watchdog fires:
                        \* its pool checkout (5 s) and receive (60 s for a
                        \* create, 15 s for a hang-up) end inside its watchdog
                        \* (90 s, 30 s), but the connect between them runs
                        \* under Mint's own timeout, so either can fire first
    SidebandsDrop,      \* the call's connection (GPT-Live's sideband) drops or
                        \* never attaches
    OwnerCancels,       \* the owner stops a call
    OwnerReleases,      \* the owner confirms an unresolved call ended
    ReportSendsFail,    \* a report's send fails or is not confirmed
    MarksFail,          \* the store refuses a report's mark
    \* Mechanism switches: TRUE is the code.
    OneRowPerRequest,        \* one row per request id and brief: admission's own
                             \* lookup (phone_calls_sql.ex:436-444) and the unique
                             \* index (@index_sql, phone_calls_sql.ex:180-182);
                             \* FALSE removes both
    ReplayAnswersExisting,   \* the lookup alone: the same request and brief answer
                             \* the call already made (phone_calls_sql.ex:437-440);
                             \* FALSE leaves the index to refuse the second row
    ClaimGuarded,            \* the dispatch claim moves only an admitted row
                             \* (phone_calls_sql.ex:507)
    UncertainHoldsSlot,      \* an uncertain row holds the slot until released or
                             \* expired (phone_calls_sql.ex:97)
    UnknownCreateUncertain,  \* a create whose answer was lost is reported
                             \* dispatch_unknown (end_report.ex:67)
    ClosureNeedsEvidence,    \* a known session with no session.closed is reported
                             \* closure_unconfirmed (end_report.ex:68)
    SettleNeedsSession,      \* a lost worker's claimed row with no session id is
                             \* settled dispatch_unknown (manager.ex:1138-1139)
    RestForOne,              \* a Manager crash ends every worker before its
                             \* successor reconciles (supervisor.ex:99-107)
    CountsBeforeHangup,      \* every hang-up request, the worker's and the
                             \* Manager's, is counted on the row before it is
                             \* sent (request_hangup/2, call.ex:1079-1093;
                             \* request_cleanup/3, manager.ex:1177-1188)
    CountCapped,             \* the count refuses at the cap: `cleanup_attempts <
                             \* ?` (phone_calls_sql.ex:568-571) with
                             \* Limits.max_hangup_requests/0 (ledger.ex:755)
    CleanupWaitsAnswer,      \* the Manager's next cleanup try is armed only once
                             \* the one before has answered (cleanup_answered/3,
                             \* manager.ex:1220-1226); FALSE arms it as the
                             \* request leaves
    DropsAlreadyTerminal,    \* a write that finds the row already terminal, with
                             \* no write of the call kept as its landing, is
                             \* dropped (already_terminal/3, manager.ex:892-893):
                             \* the settle of a worker lost after its call was
                             \* closed runs nothing
    OwnLandingCloses,        \* a call is closed once, as the write that settled
                             \* its row: the first of its writes to time out is
                             \* kept as its landing, an already-terminal answer
                             \* closes the call as that write's, and once closed
                             \* its retries are dropped and a call stopped while
                             \* tracked writes nothing more (CALL-4's fix,
                             \* manager.ex:816-826, 887-895, 936-938, 1038-1045)
    UnknownCounts,           \* a dispatch_unknown row counts toward the day's
                             \* attempts (phone_calls_sql.ex:479)
    UnconfirmedCounts,       \* a closure_unconfirmed row counts toward the day's
                             \* attempts: only a call that had a session ends so
                             \* (CALL-1's fix, phone_calls_sql.ex:479)
    LostWorkerSettled,       \* a worker's DOWN with no report settles its row
                             \* (manager.ex:1077-1109)
    ReconcilesAtBoot,        \* the restarted Manager settles every non-terminal
                             \* row (manager.ex:436-438, 1474-1479)
    CreateWatchdog,          \* the worker stops waiting for a create task at
                             \* Limits.max_create_wait_ms/0 (call.ex:431, 1326)
    DrainBounded,            \* the worker waits for session.closed only
                             \* Limits.terminal_drain_ms/0 (call.ex:1179, 1340)
    AttemptsCapped,          \* the delivery worker stops at the attempt cap
                             \* (delivery_worker.ex:217-235)
    MarksSentReport,         \* a sent report is marked written
                             \* (delivery.ex:186, delivery_worker.ex:212)
    MarkHeld,                \* the terminal write that leases a report counts the
                             \* hand-off's attempt, and the delivery worker holds a
                             \* mark the store refused, writes it again each tick
                             \* and reads the row as it left it (CALL-2's fix,
                             \* ledger.ex:821-824, delivery_worker.ex:188-203, 239-266)
    ReleaseWaitsCreate       \* the owner's release of a call whose placement is
                             \* unknown (dispatch_unknown) is refused until its
                             \* dispatch claim plus Limits.max_create_wait_ms/0;
                             \* a call that was placed never waits (CALL-3's
                             \* fix, manager.ex:1558-1567, ledger.ex:421-426)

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
                "resending", "draining", "finalizing"}
Phases      == Alive \cup {"none", "gone"}
Top         == HangupCap + 1   \* where a count or a send saturates once uncapped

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
    claimed,      \* dispatch_claimed_at is recorded: the claim landed
    \* each call's worker (PhoneCalls.Call)
    w,            \* its phase; "gone" once it reported or died
    wsb,          \* its connection (GPT-Live's sideband) is attached
    wevt,         \* a session.closed event waits in its mailbox
    wclosed,      \* it saw session.closed (state.closed)
    wcancel,      \* a stop reached it (state.cancel)
    wstale,       \* its Manager pid is dead: its report goes nowhere
    wwin,         \* its window for a further hang-up try has passed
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
    ms,           \* the Manager's cleanup tasks whose request left, its answer
                  \* not yet back
    \* the Manager
    mpc,          \* "idle", or "reconcile" (restarted, handle_continue to run)
    tracked,      \* the calls in its calls map, each monitored
    mbox,         \* its mailbox: end reports and DOWNs, in order
    pk,           \* per call and source: the try a pending retry timer will
                  \* make (0: none), schedule_write/5
    ps,           \* that retry's status
    ph,           \* that retry is a settle that wants a cleanup hang-up
    wf,           \* write_failures for the call: "none" (no record), "not_written"
                  \* (a record, nothing kept as landed), "maybe" (a write that
                  \* may have landed is kept: under OwnLandingCloses the first
                  \* to time out, else any timeout of the call's)
    wh,           \* the write kept as landed wants a cleanup hang-up
    mclosed,      \* the tracked calls this Manager closed (closed?: true)
    mtry,         \* the try the call's cleanup is on (its `attempt`); HangupCap
                  \* once no further try can follow (its Manager died); 0 once
                  \* the cleanup is idle, when it is read no more
    mretry,       \* the cleanup's next try is armed on its timer
    \* the report (report_status and the delivery columns)
    rep,          \* "none" (no terminal row yet), "pending", "written", "unconfirmed"
    ratt,         \* delivery_attempts
    handN,        \* hand-off tasks running
    leased,       \* next_delivery_at is still ahead (the lease or a backoff)
    tickWait,     \* the delivery worker attempted the row this tick; the next
                  \* tick is still to come
    hrep,         \* the mark the delivery worker holds for the row, which the
                  \* store refused: its report_status, or "none" when none is held
    hatt,         \* that mark's delivery_attempts
    hleased,      \* that mark's next_delivery_at is still ahead (its backoff)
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
    sends,        \* report sends for the call
    plain,        \* report sends for the call that do not say they are a repeat
    dropped,      \* a retry fired for a call already closed and was dropped unrun
    asLanding,    \* a call was closed as the write kept as its landing, whose
                  \* cleanup the write that found the row settled did not want
    heldLanded,   \* a mark the delivery worker held landed on a later tick
    cleanupAfterLost, \* a Manager cleanup left for OpenAI for a call whose
                  \* worker died with its counted hang-up not yet sent
    laterEnds     \* OpenAI ended a live call on a later hang-up, the earlier that
                  \* reached it taken without effect

rowVars  == <<st, req, sess, closedAt, counted, released, expired, claimed>>
wkrVars  == <<w, wsb, wevt, wclosed, wcancel, wstale>>
wireVars == <<cr, windowOver, car, hq, hpend, mq>>
mgrVars  == <<mpc, tracked, mbox, pk, ps, ph, wf, wh, mclosed>>
repVars  == <<rep, ratt, handN, leased, tickWait, hrep, hatt, hleased>>
envVars  == <<starts, wdeaths, mcrashes, cancels>>
histVars == <<created, placed, late, confirmedEnd, reached, sessOnSettled, replayed,
              repeatRefused, refusedHeld, claimRefused, mgrHung, lostHangup, gaveUp,
              closers, sends, plain, dropped, asLanding, heldLanded>>
hangVars == <<wwin, ms, mtry, mretry>>
hangHist == <<cleanupAfterLost, laterEnds>>
vars == <<rowVars, wkrVars, wireVars, mgrVars, repVars, envVars, histVars, hangVars, hangHist>>

Msgs == [kind : {"report", "down"}, call : Calls, st : Terminal \cup {"none"}]
Keys == Calls \X Srcs

TypeOK ==
    /\ st \in [Calls -> Statuses] /\ req \in [Calls -> 0..NumRequests]
    /\ sess \in [Calls -> BOOLEAN] /\ closedAt \in [Calls -> BOOLEAN]
    /\ counted \in [Calls -> 0..Top]
    /\ released \in [Calls -> BOOLEAN] /\ expired \in [Calls -> BOOLEAN]
    /\ claimed \in [Calls -> BOOLEAN]
    /\ w \in [Calls -> Phases] /\ wsb \in [Calls -> BOOLEAN] /\ wevt \in [Calls -> BOOLEAN]
    /\ wclosed \in [Calls -> BOOLEAN] /\ wcancel \in [Calls -> BOOLEAN]
    /\ wstale \in [Calls -> BOOLEAN]
    /\ cr \in [Calls -> {"none", "local", "transit", "placed", "refused"}]
    /\ windowOver \in [Calls -> BOOLEAN]
    /\ car \in [Calls -> {"none", "live", "closed"}]
    /\ hq \in [Calls -> {"none", "local", "sent"}]
    /\ hpend \in [Calls -> 0..Top] /\ mq \in [Calls -> 0..HangupCap]
    /\ mpc \in {"idle", "reconcile"} /\ tracked \subseteq Calls
    /\ mbox \in Seq(Msgs) /\ Len(mbox) <= 2 * MaxRows
    /\ pk \in [Keys -> 0..MaxWriteAttempts] /\ ps \in [Keys -> Terminal \cup {"none"}]
    /\ ph \in [Keys -> BOOLEAN] /\ wf \in [Calls -> {"none", "not_written", "maybe"}]
    /\ wh \in [Calls -> BOOLEAN] /\ mclosed \subseteq Calls
    /\ rep \in [Calls -> {"none", "pending", "written", "unconfirmed"}]
    /\ ratt \in [Calls -> 0..MaxReportAttempts]
    /\ handN \in [Calls -> 0..3] /\ leased \in [Calls -> BOOLEAN]
    /\ tickWait \in [Calls -> BOOLEAN]
    /\ hrep \in [Calls -> {"none", "pending", "written", "unconfirmed"}]
    /\ hatt \in [Calls -> 0..MaxReportAttempts] /\ hleased \in [Calls -> BOOLEAN]
    /\ starts \in 0..MaxStarts /\ wdeaths \in 0..MaxWorkerDeaths
    /\ mcrashes \in 0..MaxManagerCrashes /\ cancels \in 0..MaxCancels
    /\ created \in [Calls -> BOOLEAN] /\ placed \in [Calls -> BOOLEAN]
    /\ late \in BOOLEAN /\ confirmedEnd \in [Calls -> BOOLEAN]
    /\ reached \in [Calls -> 0..Top] /\ sessOnSettled \in BOOLEAN
    /\ replayed \in BOOLEAN /\ repeatRefused \in BOOLEAN /\ refusedHeld \in BOOLEAN
    /\ claimRefused \in BOOLEAN /\ mgrHung \in BOOLEAN
    /\ lostHangup \in [Calls -> BOOLEAN] /\ gaveUp \in BOOLEAN
    /\ closers \in [Calls -> 0..2] /\ sends \in [Calls -> 0..(MaxReportAttempts + 1)]
    /\ plain \in [Calls -> 0..2] /\ dropped \in BOOLEAN /\ asLanding \in BOOLEAN
    /\ heldLanded \in BOOLEAN
    /\ wwin \in [Calls -> BOOLEAN] /\ ms \in [Calls -> 0..HangupCap]
    /\ mtry \in [Calls -> 0..HangupCap] /\ mretry \in [Calls -> BOOLEAN]
    /\ cleanupAfterLost \in BOOLEAN /\ laterEnds \in BOOLEAN

Init ==
    /\ st = [c \in Calls |-> "none"] /\ req = [c \in Calls |-> 0]
    /\ sess = [c \in Calls |-> FALSE] /\ closedAt = [c \in Calls |-> FALSE]
    /\ counted = [c \in Calls |-> 0]
    /\ released = [c \in Calls |-> FALSE] /\ expired = [c \in Calls |-> FALSE]
    /\ claimed = [c \in Calls |-> FALSE]
    /\ w = [c \in Calls |-> "none"] /\ wsb = [c \in Calls |-> FALSE]
    /\ wevt = [c \in Calls |-> FALSE] /\ wclosed = [c \in Calls |-> FALSE]
    /\ wcancel = [c \in Calls |-> FALSE] /\ wstale = [c \in Calls |-> FALSE]
    /\ cr = [c \in Calls |-> "none"] /\ windowOver = [c \in Calls |-> FALSE]
    /\ car = [c \in Calls |-> "none"] /\ hq = [c \in Calls |-> "none"]
    /\ hpend = [c \in Calls |-> 0] /\ mq = [c \in Calls |-> 0]
    /\ mpc = "idle" /\ tracked = {} /\ mbox = <<>>
    /\ pk = [k \in Keys |-> 0] /\ ps = [k \in Keys |-> "none"] /\ ph = [k \in Keys |-> FALSE]
    /\ wf = [c \in Calls |-> "none"] /\ wh = [c \in Calls |-> FALSE] /\ mclosed = {}
    /\ rep = [c \in Calls |-> "none"] /\ ratt = [c \in Calls |-> 0]
    /\ handN = [c \in Calls |-> 0] /\ leased = [c \in Calls |-> FALSE]
    /\ tickWait = [c \in Calls |-> FALSE]
    /\ hrep = [c \in Calls |-> "none"] /\ hatt = [c \in Calls |-> 0]
    /\ hleased = [c \in Calls |-> FALSE]
    /\ starts = 0 /\ wdeaths = 0 /\ mcrashes = 0 /\ cancels = 0
    /\ created = [c \in Calls |-> FALSE] /\ placed = [c \in Calls |-> FALSE]
    /\ late = FALSE /\ confirmedEnd = [c \in Calls |-> FALSE]
    /\ reached = [c \in Calls |-> 0] /\ sessOnSettled = FALSE
    /\ replayed = FALSE /\ repeatRefused = FALSE /\ refusedHeld = FALSE
    /\ claimRefused = FALSE /\ mgrHung = FALSE
    /\ lostHangup = [c \in Calls |-> FALSE] /\ gaveUp = FALSE
    /\ closers = [c \in Calls |-> 0] /\ sends = [c \in Calls |-> 0]
    /\ plain = [c \in Calls |-> 0] /\ dropped = FALSE /\ asLanding = FALSE
    /\ heldLanded = FALSE
    /\ wwin = [c \in Calls |-> FALSE] /\ ms = [c \in Calls |-> 0]
    /\ mtry = [c \in Calls |-> 0] /\ mretry = [c \in Calls |-> FALSE]
    /\ cleanupAfterLost = FALSE /\ laterEnds = FALSE

-----------------------------------------------------------------------------
(* What the row says *)

\* @holds_slot_sql (phone_calls_sql.ex:95-98), Ledger.holds_slot?/2
\* (ledger.ex:525-533): not terminal, or uncertain, not released and before
\* slot_expires_at.
HoldsSlot(c) ==
    \/ st[c] \in NonTerminal
    \/ UncertainHoldsSlot /\ st[c] \in Uncertain /\ ~released[c] /\ ~expired[c]

\* attempts_left/3 (phone_calls_sql.ex:475-488): a row that may have dialed.
\* `live` needs a session id (the table's CHECK, phone_calls_sql.ex:173-174).
\* closure_unconfirmed is written only for a call that had a session, so it
\* counts whether or not the store kept the session's id (CALL-1).
Counts(c) ==
    \/ st[c] \in {"admitted", "dispatching"}
    \/ UnknownCounts /\ st[c] = "dispatch_unknown"
    \/ UnconfirmedCounts /\ st[c] = "closure_unconfirmed"
    \/ sess[c]

\* OpenAI has the call, or a create that left (or may still leave) can place it.
MayBeLive(c) == car[c] = "live" \/ cr[c] \in {"local", "transit"}

\* settle/3 (manager.ex:1127-1144), for a non-terminal row: never dispatched ->
\* failed with nothing dialed (fail_undispatched, guarded on `admitted`); a
\* recorded closure -> ended at it, no hang-up (closed_end/2); claimed with no
\* session id -> dispatch_unknown (unknown_end/3); a known session ->
\* closure_unconfirmed, and a cleanup hang-up wanted while the row counts
\* fewer than the cap, whoever counted them (unconfirmed_end/3,
\* manager.ex:1166-1169).
Decide(c) ==
    IF st[c] = "admitted" THEN [s |-> "failed", hang |-> FALSE]
    ELSE IF closedAt[c] THEN [s |-> "ended", hang |-> FALSE]
    ELSE IF ~sess[c] THEN [s |-> IF SettleNeedsSession THEN "dispatch_unknown" ELSE "failed",
                           hang |-> FALSE]
    ELSE [s |-> "closure_unconfirmed", hang |-> counted[c] < HangupCap]

NoRetry(c) == \A s \in Srcs : pk[<<c, s>>] = 0

\* The count has room under the cap (phone_calls_sql.ex:568-571); uncapped, it
\* always does.
Fits(c) == counted[c] < HangupCap \/ ~CountCapped
Bump(n) == Sat(n + 1, Top)

\* A request that reaches OpenAI waits for it to act, unless the session is
\* already closed: then it acts on nothing, and is not kept.
Arrives(c) == IF car[c] = "closed" THEN 0 ELSE Bump(hpend[c])

\* What Fermix awaits for a session: the worker's one hang-up task (Call.Tasks
\* holds one task per kind, tasks.ex:28-33) and the Manager's cleanup tasks,
\* before their request left and while their answer is awaited.
InFlight(c) == (IF hq[c] # "none" THEN 1 ELSE 0) + mq[c] + ms[c]

\* No cleanup of the Manager's is running or armed for the call.
CleanupIdle(c) == mq[c] = 0 /\ ms[c] = 0 /\ ~mretry[c]

-----------------------------------------------------------------------------
(* The caller and admission: Manager.handle_call({:start_call, _})          *)

\* admit/2 -> admit_row/2 -> Ledger.admit/3: ONE Repo call, BEGIN IMMEDIATE
\* (phone_calls_sql.ex:318-320, 436-466): the same request id and brief answers
\* the call it already made (436-444); else the slot (458-466); else the insert
\* (446-454, 490-499), which the unique index on (request_id, mandate_hash)
\* refuses for a second row of the same request and brief (@index_sql,
\* phone_calls_sql.ex:180-182), rolling the transaction back. Then
\* start_admitted/3 (manager.ex:664-673) starts the worker :temporary
\* (child_spec/3, manager.ex:677-697) and track/3 monitors it (695-704), in the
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
    /\ UNCHANGED <<sess, closedAt, counted, released, expired, claimed, wsb, wevt, wclosed, wcancel,
                   wstale, wireVars, mpc, mbox, pk, ps, ph, wf, wh, mclosed, repVars,
                   wdeaths, mcrashes, cancels, created, placed, late, confirmedEnd, reached,
                   sessOnSettled, claimRefused, mgrHung, lostHangup, gaveUp, closers, sends,
                   plain, dropped, asLanding, heldLanded>>
    /\ UNCHANGED <<hangVars, hangHist>>

-----------------------------------------------------------------------------
(* The worker: PhoneCalls.Call                                              *)

\* report/5 (call.ex:1292-1310): the one end report, sent to the Manager pid
\* its start args name (Manager.report_end/3, manager.ex:382-386), then the
\* worker stops :normal. A report to a dead Manager's pid reaches no one.
\* Its DOWN follows the report and is flushed with it (untrack/2,
\* untracked/3), so only a worker that dies sends a DOWN here.
GoneReporting(c, s) ==
    /\ w' = [w EXCEPT ![c] = "gone"]
    /\ mbox' = IF wstale[c] THEN mbox
               ELSE Append(mbox, [kind |-> "report", call |-> c, st |-> s])

\* drain_or_finalize/1 (call.ex:1177-1181): keep the connection for the drain
\* while it is attached and no session.closed came; else finalize/1.
AfterHangup(c) == IF wsb[c] /\ ~wclosed[c] THEN "draining" ELSE "finalizing"

\* handle_continue(:dispatch) -> dispatch/1 (call.ex:296, 363-386): readiness,
\* credentials and the prompt, then Ledger.claim_dispatch/4 with the row's profile, ONE Repo call:
\* `UPDATE ... SET status = 'dispatching' ... WHERE id = ? AND status =
\* 'admitted'` (phone_calls_sql.ex:503-518). On {:ok, row}, start_create/2
\* starts exactly one create in a task and arms its watchdog (call.ex:426-432),
\* in the same callback. Any refusal, a timeout included ("whether it wrote is
\* unknown, and nothing was sent", call.ex:396-398), reports failed with
\* dispatch :none (end_report.ex:66). handle_continue runs before any message,
\* so a stop the Manager cast meanwhile waits behind it.
WDispatch(c) ==
    LET claimable == st[c] = "admitted" \/ ~ClaimGuarded IN
    /\ w[c] = "init"
    /\ \E o \in Outcomes(WorkerWritesFail) :
          /\ claimed' = [claimed EXCEPT ![c] = @ \/ (Lands(o) /\ claimable)]
          /\ IF o = "ok" /\ claimable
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
                   ph, wf, wh, mclosed, repVars, envVars, placed, late, confirmedEnd,
                   reached, sessOnSettled, replayed, repeatRefused, refusedHeld, mgrHung,
                   lostHangup, gaveUp, closers, sends, plain, dropped, asLanding,
                   heldLanded>>
    /\ UNCHANGED <<hangVars, hangHist>>

\* The create task sends its one request through the transport the row's
\* profile names (build_state/1, call.ex:1458-1487: OpenAILive.Transport for
\* telnyx_credential_v1) -> OpenAILive.create_session/2 ->
\* Net.HttpClient.request_once/3 (transport.ex:46-49, openai_live.ex:162-173,
\* http_client.ex:138-145: retry: false). A task step.
CreateLeaves(c) ==
    /\ cr[c] = "local" /\ w[c] = "creating"
    /\ cr' = [cr EXCEPT ![c] = "transit"]
    /\ UNCHANGED <<rowVars, wkrVars, windowOver, car, hq, hpend, mq, mgrVars, repVars,
                   envVars, histVars>>
    /\ UNCHANGED <<hangVars, hangHist>>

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
                   refusedHeld, claimRefused, mgrHung, lostHangup, gaveUp, closers, sends,
                   plain, dropped, asLanding, heldLanded>>
    /\ UNCHANGED <<hangVars, hangHist>>

\* The task answers {:error, {:not_sent, _}}: the request provably never left,
\* a refused connection or the pool checkout's bound (http_client.ex:126-129;
\* openai_live.ex:39-44) -> created/2 reports failed (call.ex:440-441).
\* A task step.
WCreateNotSent(c) ==
    /\ w[c] = "creating" /\ cr[c] = "local"
    /\ cr' = [cr EXCEPT ![c] = "none"]
    /\ GoneReporting(c, "failed")
    /\ UNCHANGED <<rowVars, wsb, wevt, wclosed, wcancel, wstale, windowOver, car, hq, hpend,
                   mq, mpc, tracked, pk, ps, ph, wf, wh, mclosed, repVars, envVars, histVars>>
    /\ UNCHANGED <<hangVars, hangHist>>

\* The task's true answer arrives: task_done(:create) -> created/2
\* (call.ex:1377-1378, 434-447). A session id goes on to session_created/3,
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
                   mq, mpc, tracked, pk, ps, ph, wf, wh, mclosed, repVars, envVars, histVars>>
    /\ UNCHANGED <<hangVars, hangHist>>

\* The task answers {:error, {:unknown, _}} at its own bound: OpenAI did not
\* answer within the request's receive_timeout (Limits.create_response_wait_ms/0,
\* openai_live.ex:316), or an answer it sent was lost (a closed connection, a
\* 504). created/2 reports :unknown (call.ex:443-447), dispatch_unknown
\* (end_report.ex:67). A request still in flight may yet be placed. A task
\* step: it needs no watchdog.
WCreateTransportUnknown(c) ==
    /\ w[c] = "creating"
    /\ cr[c] = "transit" \/ (cr[c] \in {"placed", "refused"} /\ CreateAnswersLost)
    /\ cr' = [cr EXCEPT ![c] = IF @ = "transit" THEN "transit" ELSE "none"]
    /\ GoneReporting(c, IF UnknownCreateUncertain THEN "dispatch_unknown" ELSE "failed")
    /\ UNCHANGED <<rowVars, wsb, wevt, wclosed, wcancel, wstale, windowOver, car, hq, hpend,
                   mq, mpc, tracked, pk, ps, ph, wf, wh, mclosed, repVars, envVars, histVars>>
    /\ UNCHANGED <<hangVars, hangHist>>

\* The worker's create watchdog fires (fired(:create_watchdog) ->
\* task_expired/2 -> Tasks.expire/2, call.ex:1326, 1369-1375, tasks.ex:75-83):
\* a task that outlived its own bounds is killed, the dispatch is unknown
\* (call.ex:1395-1396), never sent again. It fires at the claim plus
\* Limits.max_create_wait_ms/0, the end of the create window. The create
\* request's checkout and receive bounds, Finch's 5 s pool checkout and the
\* 60 s receive_timeout (openai_live.ex:316, limits.ex:394), end at 65 s,
\* before it, but its connect runs under Mint's own timeout, so it can still
\* fire first with nothing hung.
WCreateWatchdog(c) ==
    /\ CreateWatchdog /\ TasksHang
    /\ w[c] = "creating"
    /\ cr' = [cr EXCEPT ![c] = "none"]
    /\ windowOver' = [windowOver EXCEPT ![c] = TRUE]
    /\ GoneReporting(c, IF UnknownCreateUncertain THEN "dispatch_unknown" ELSE "failed")
    /\ UNCHANGED <<rowVars, wsb, wevt, wclosed, wcancel, wstale, car, hq, hpend, mq, mpc,
                   tracked, pk, ps, ph, wf, wh, mclosed, repVars, envVars, histVars>>
    /\ UNCHANGED <<hangVars, hangHist>>

\* The clock passes the claim plus Limits.max_create_wait_ms/0 (limits.ex:500-505:
\* "the latest a provider session can start after the dispatch claim"): a
\* create still in flight can no longer be placed. For a worker still creating
\* this is its watchdog's moment (WCreateWatchdog). The owner's release of a
\* call whose placement is unknown waits for it (OwnerRelease,
\* Ledger.release_waits_until/2, which reads the row's status and the claim's
\* time). So the step is guarded on the claim, not on whether a create was
\* made: a claim that timed out and landed, then settled dispatch_unknown at
\* boot, made no create and passes the window all the same. It runs only
\* where it changes something (a create in flight) or where something reads
\* it (a dispatch_unknown row the owner can release): a call whose worker has
\* left creating with no create in flight can never get one again, and no
\* other row's release waits, so elsewhere the flag would only split states.
\* The window passing changes nothing else, so a behaviour in which it passed
\* earlier is one of these with the step moved later (a cut, not a guard of
\* the code; without it scenes 01, 25 and 32 still hold).
CreateWindowPasses(c) ==
    /\ claimed[c] /\ ~windowOver[c] /\ w[c] # "creating"
    /\ cr[c] = "transit" \/ (OwnerReleases /\ st[c] = "dispatch_unknown")
    /\ windowOver' = [windowOver EXCEPT ![c] = TRUE]
    /\ cr' = [cr EXCEPT ![c] = IF @ = "transit" THEN "none" ELSE @]
    /\ UNCHANGED <<rowVars, wkrVars, car, hq, hpend, mq, mgrVars, repVars, envVars, histVars>>
    /\ UNCHANGED <<hangVars, hangHist>>

\* session_created/3 -> Ledger.record_session/4, ONE Repo call (call.ex:449-464,
\* ledger.ex:212-233): `UPDATE ... SET provider_session_id = ?, carrier_call_id
\* = ?, status = CASE WHEN status =
\* 'dispatching' THEN 'connecting' ELSE status END ... WHERE id = ? AND
\* provider_session_id IS NULL AND status != 'admitted'`
\* (phone_calls_sql.ex:526-542, the guard at 532). The guard names no terminal
\* status: a terminal row with no session id takes the ids and keeps its
\* status. The ledger refuses a carrier call id it cannot keep before any
\* Repo call, an error like any other here; GPT-Live gives none. On
\* {:ok, _}: after_session/1 (call.ex:467-470) closes a session whose create
\* a stop reached (begin_end, never attached), else arm_deadlines/1 and
\* attach/1 start the call's connection (call.ex:477-496). On any error, a timeout
\* included, session_not_recorded/2: the session is hung up by the id in hand
\* and never attached (call.ex:472-475).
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
    /\ UNCHANGED <<req, closedAt, counted, released, expired, claimed, wevt, wclosed, wcancel,
                   wstale,
                   wireVars, mgrVars, repVars, envVars, created, placed, late, confirmedEnd,
                   reached, replayed, repeatRefused, refusedHeld, claimRefused, mgrHung,
                   lostHangup, gaveUp, closers, sends, plain, dropped, asLanding, heldLanded>>
    /\ UNCHANGED <<hangVars, hangHist>>

\* A live call ends by one of its own causes: the ringing, call or silence
\* timer, the backend turn's finish, the voice's own finish from the transport
\* (taken only while live and not ending, finish_ready/1; GPT-Live's transport
\* sends none), the transcript bound, the owner's stop
\* (fired/2, call.ex:1331-1334; finish_taken/1, 959; cancel_call/2, 963-981; the voice's finish,
\* event/2 -> voice_finished/2, 543-549, 943-953) ->
\* begin_end/3 (1003-1013) -> await_speech/1 -> close_call/1 (1066-1072), whose
\* advance to `closing` is a record, not a guard -> request_hangup/2.
WEnds(c) ==
    /\ w[c] = "live"
    /\ w' = [w EXCEPT ![c] = "counting"]
    /\ UNCHANGED <<rowVars, wsb, wevt, wclosed, wcancel, wstale, wireVars, mgrVars, repVars,
                   envVars, histVars>>
    /\ UNCHANGED <<hangVars, hangHist>>

\* A hang-up's answer, or the cap, ends the tries: after_hangup/2 or
\* hangups_spent/2 -> drain_or_finalize/1 (call.ex:1097-1103, 1175-1181).
Finish(c) ==
    /\ w' = [w EXCEPT ![c] = AfterHangup(c)]
    /\ wsb' = [wsb EXCEPT ![c] = IF AfterHangup(c) = "finalizing" THEN FALSE ELSE @]
    /\ wwin' = [wwin EXCEPT ![c] = FALSE]   \* read no more: kept canonical

\* hangup_answered/2 for an answer that neither ended the call nor proved it
\* over (CallTransport.hangup_again?/1, call_transport.ex:436-440: refused,
\* unknown, never left, a count the store did not take): the next try is armed
\* while the window lasts (resend_in_window?/1, call.ex:1144-1162); past it,
\* after_hangup/2.
TryAgain(c) ==
    IF ~wwin[c]
    THEN /\ w' = [w EXCEPT ![c] = "resending"]
         /\ UNCHANGED <<wsb, wwin>>
    ELSE Finish(c)

\* request_hangup/2 (call.ex:1079-1093): the try's request counted by
\* consume(:cleanup_attempts) -> Ledger.consume/3, ONE Repo call
\* (call.ex:1422-1427): `UPDATE ... SET cleanup_attempts = cleanup_attempts + 1
\* WHERE id = ? AND cleanup_attempts < ?`, no guard on the status
\* (phone_calls_sql.ex:568-571), the cap Limits.max_hangup_requests/0
\* (ledger.ex:755). On {:ok, _} start_hangup/2 sends the request in a task
\* (1105-1116). At the cap, hangups_spent/2 (1097-1103): nothing is sent, and
\* the call goes on to drain_or_finalize/1. Any other error, a timeout
\* included, which wrote the count all the same, sends nothing and is answered
\* as a request that never left: another try, while the window lasts.
WCount(c) ==
    /\ w[c] = "counting"
    /\ IF CountsBeforeHangup
       THEN \E o \in Outcomes(WorkerWritesFail) :
               /\ counted' = [counted EXCEPT ![c] = IF Lands(o) /\ Fits(c) THEN Bump(@) ELSE @]
               /\ IF o = "ok" /\ Fits(c)
                  THEN /\ w' = [w EXCEPT ![c] = "hanging"]
                       /\ hq' = [hq EXCEPT ![c] = "local"]
                       /\ UNCHANGED <<wsb, wwin>>
                  ELSE /\ IF o = "ok" THEN Finish(c) ELSE TryAgain(c)
                       /\ UNCHANGED hq
       ELSE /\ w' = [w EXCEPT ![c] = "hanging"]
            /\ hq' = [hq EXCEPT ![c] = "local"]
            /\ UNCHANGED <<counted, wsb, wwin>>
    /\ UNCHANGED <<st, req, sess, closedAt, released, expired, claimed, wevt, wclosed, wcancel,
                   wstale,
                   cr, windowOver, car, hpend, mq, mgrVars, repVars, envVars, histVars,
                   ms, mtry, mretry, hangHist>>

\* The hang-up task sends its request (hangup_once/4, call.ex:1118-1122 ->
\* the transport's hangup/3 with the credentials, transport.ex:130-132 ->
\* OpenAILive.hangup/2 -> request_once/3, openai_live.ex:262-272): it may now
\* reach OpenAI. A task step.
HangupSends(c) ==
    /\ hq[c] = "local"
    /\ hq' = [hq EXCEPT ![c] = "sent"]
    /\ hpend' = [hpend EXCEPT ![c] = Arrives(c)]
    /\ reached' = [reached EXCEPT ![c] = Bump(@)]
    /\ UNCHANGED <<rowVars, wkrVars, cr, windowOver, car, mq, mgrVars, repVars, envVars,
                   created, placed, late, confirmedEnd, sessOnSettled, replayed,
                   repeatRefused, refusedHeld, claimRefused, mgrHung, lostHangup, gaveUp,
                   closers, sends, plain, dropped, asLanding, heldLanded, hangVars, hangHist>>

\* The hang-up never leaves ({:not_sent, _}: a refused connection, no pooled
\* connection, a key or an argument no request could carry): hangup_answered/2
\* tries again while the window lasts. A task step.
WHangupUnsent(c) ==
    /\ HangupsFail /\ w[c] = "hanging" /\ hq[c] = "local"
    /\ hq' = [hq EXCEPT ![c] = "none"]
    /\ TryAgain(c)
    /\ UNCHANGED <<rowVars, wevt, wclosed, wcancel, wstale, cr, windowOver, car, hpend, mq,
                   mgrVars, repVars, envVars, histVars, ms, mtry, mretry, hangHist>>

\* The hang-up's answer arrives, OpenAI's own or {:unknown, _} at the
\* request's receive_timeout (Limits.hangup_response_wait_ms/0): task_done(:hangup)
\* -> hangup_answered/2 (call.ex:1380-1381, 1144-1150), the answer taken in
\* through the seam (task_result/2, 1361; CallTransport.hangup_answer/1,
\* call_transport.ex:452-458), so one no transport may give is {:unknown, _}
\* too, never the worker's crash. Accepted (or nothing
\* to end): after_hangup/2, never repeated. Refused, or its answer lost: the
\* next try while the window lasts. The answer is not tied here to what OpenAI
\* does with the request (CarrierTakesHangup), so every pairing is explored.
\* A task step.
WHangupAnswered(c) ==
    /\ w[c] = "hanging" /\ hq[c] = "sent"
    /\ hq' = [hq EXCEPT ![c] = "none"]
    /\ \E taken \in (IF HangupsFail THEN BOOLEAN ELSE {TRUE}) :
          IF taken THEN Finish(c) ELSE TryAgain(c)
    /\ UNCHANGED <<rowVars, wevt, wclosed, wcancel, wstale, cr, windowOver, car, hpend, mq,
                   mgrVars, repVars, envVars, histVars, ms, mtry, mretry, hangHist>>

\* The hang-up watchdog fires (fired(:hangup_watchdog), call.ex:1327, 1115)
\* at Limits.hangup_wait_ms/0, 30 s (limits.ex:170-176). The hang-up
\* request's checkout and receive bounds, Finch's 5 s pool checkout and the
\* 15 s receive_timeout (openai_live.ex:329, limits.ex:399), end at 20 s,
\* before it, but its connect runs under Mint's own timeout, so it can still
\* fire first with nothing hung. The task is stopped, its
\* result unknown (1398-1399); a request that had not left never leaves. Its
\* wait spends the window, which runs from the first try and is no longer
\* (Limits.cleanup_window_ms/0, 30 s; resend_in_window?/1, 1156-1162), so no
\* further try follows it. The engine's stop, where every request of the call
\* shares one shorter wait (hangup_wait_ms/2, next_hangup/1, 1129-1133,
\* 1167-1173), is not modelled.
WHangupWatchdog(c) ==
    /\ TasksHang /\ w[c] = "hanging" /\ hq[c] # "none"
    /\ hq' = [hq EXCEPT ![c] = "none"]
    /\ Finish(c)
    /\ UNCHANGED <<rowVars, wevt, wclosed, wcancel, wstale, cr, windowOver, car, hpend, mq,
                   mgrVars, repVars, envVars, histVars, ms, mtry, mretry, hangHist>>

\* The next try's timer fires (fired(:hangup_resend) -> next_hangup/1 ->
\* request_hangup/2, call.ex:1328, 1167-1173),
\* Limits.hangup_resend_spacing_ms/0 after the answer before it.
\* The window, Limits.cleanup_window_ms/0 from the first try, is read only at
\* a try's answer (resend_in_window?/1, call.ex:1156-1162); the model lets it
\* pass here, at the start of a further try (WWindowPasses), and never
\* before the first answer, which only leaves out tries the code would not
\* make. A request's own wait running out spends it too (WHangupWatchdog).
WResend(c) ==
    /\ w[c] = "resending"
    /\ w' = [w EXCEPT ![c] = "counting"]
    /\ UNCHANGED <<rowVars, wsb, wevt, wclosed, wcancel, wstale, wireVars, mgrVars, repVars,
                   envVars, histVars, hangVars, hangHist>>

\* The same timer, the window having passed meanwhile: this try is the last.
WWindowPasses(c) ==
    /\ w[c] = "resending" /\ ~wwin[c]
    /\ w' = [w EXCEPT ![c] = "counting"]
    /\ wwin' = [wwin EXCEPT ![c] = TRUE]
    /\ UNCHANGED <<rowVars, wsb, wevt, wclosed, wcancel, wstale, wireVars, mgrVars, repVars,
                   envVars, histVars, ms, mtry, mretry, hangHist>>

\* OpenAI acts on a hang-up request that reached it, the worker's or the
\* Manager's: accepted, it ends the session, a connection still attached
\* carries session.closed, and the requests still pending act on nothing;
\* refused, nothing changes. With one request still
\* pending of two or more that reached it, the earlier were taken without
\* ending the call, so this is a later one.
CarrierTakesHangup(c, ok) ==
    /\ hpend[c] > 0 /\ (ok \/ HangupsFail)
    /\ hpend' = [hpend EXCEPT ![c] = IF ok /\ car[c] = "live" THEN 0 ELSE @ - 1]
    /\ car' = [car EXCEPT ![c] = IF ok /\ @ = "live" THEN "closed" ELSE @]
    /\ wevt' = [wevt EXCEPT ![c] = @ \/ (ok /\ car[c] = "live" /\ wsb[c])]
    /\ laterEnds' = (laterEnds \/ (ok /\ car[c] = "live" /\ hpend[c] = 1 /\ reached[c] >= 2))
    /\ UNCHANGED <<rowVars, w, wsb, wclosed, wcancel, wstale, cr, windowOver, hq, mq, mgrVars,
                   repVars, envVars, histVars, hangVars, cleanupAfterLost>>

\* session.closed reaches the worker (connection/2 -> event/2 -> session_closed/2,
\* call.ex:334-336, 552, 606-614): record_closure/1 first, ONE Repo call,
\* `UPDATE ... SET closed_at = ? ... WHERE id = ? AND closed_at IS NULL AND
\* status IN ('connecting', 'ringing', 'active', 'closing')`
\* (phone_calls_sql.ex:590-598), a record whose failure is only logged
\* (call.ex:1438-1445); then a live call ends with no hang-up (close_call/1
\* finds state.closed) and a call in its hang-up, between two tries, or in its
\* drain finalizes (finalize/1 shuts the hang-up task down and disarms the
\* next try's timer, 1177-1182; a request that left stays left).
WSeesClosed(c) ==
    LET guard == ~closedAt[c] /\ st[c] = "live" IN
    /\ wevt[c] /\ w[c] \in {"live", "hanging", "resending", "draining"}
    /\ \E o \in Outcomes(WorkerWritesFail) :
          closedAt' = [closedAt EXCEPT ![c] = @ \/ (Lands(o) /\ guard)]
    /\ wevt' = [wevt EXCEPT ![c] = FALSE]
    /\ wclosed' = [wclosed EXCEPT ![c] = TRUE]
    /\ w' = [w EXCEPT ![c] = "finalizing"]
    /\ wsb' = [wsb EXCEPT ![c] = FALSE]
    /\ hq' = [hq EXCEPT ![c] = "none"]
    /\ UNCHANGED <<st, req, sess, counted, released, expired, claimed, wcancel, wstale, cr,
                   windowOver,
                   car, hpend, mq, mgrVars, repVars, envVars, histVars>>
    /\ wwin' = [wwin EXCEPT ![c] = FALSE]   \* read no more: kept canonical
    /\ UNCHANGED <<ms, mtry, mretry, hangHist>>

\* The connection drops, or never attaches (connection/2 {:attach_failed, _},
\* {:closed, _}, the :EXIT, fired(:attach); call.ex:352-353, 500-531,
\* 1330): a live call ends with no connection (lost_connection/2 -> begin_end/2),
\* a drain finalizes (523), the hang-up stage carries on (524).
SidebandLost(c) ==
    /\ SidebandsDrop /\ wsb[c] /\ w[c] \in Alive
    /\ wsb' = [wsb EXCEPT ![c] = FALSE]
    /\ w' = [w EXCEPT ![c] = CASE @ = "live" -> "counting"
                                [] @ = "draining" -> "finalizing"
                                [] OTHER -> @]
    /\ UNCHANGED <<rowVars, wevt, wclosed, wcancel, wstale, wireVars, mgrVars, repVars,
                   envVars, histVars>>
    /\ UNCHANGED <<hangVars, hangHist>>

\* The drain passes with no session.closed (fired(:drain) -> finalize/1,
\* call.ex:1179, 1340).
WDrainEnds(c) ==
    /\ DrainBounded /\ w[c] = "draining"
    /\ w' = [w EXCEPT ![c] = "finalizing"]
    /\ wsb' = [wsb EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<rowVars, wevt, wclosed, wcancel, wstale, wireVars, mgrVars, repVars,
                   envVars, histVars>>
    /\ UNCHANGED <<hangVars, hangHist>>

\* The outcome reading ends, by its own answer or its watchdog
\* (task_done(:extract), fired(:extract_watchdog) -> report_reading/2 ->
\* report_outcome/2 -> report/5, call.ex:1383-1384, 1329, 1249-1310): a session
\* that closed is ended, one that did not is closure_unconfirmed, whatever the
\* hang-up answered (end_report.ex:68-70).
WReport(c) ==
    /\ w[c] = "finalizing"
    /\ GoneReporting(c, IF wclosed[c] \/ ~ClosureNeedsEvidence THEN "ended"
                        ELSE "closure_unconfirmed")
    /\ UNCHANGED <<rowVars, wsb, wevt, wclosed, wcancel, wstale, wireVars, mpc, tracked, pk,
                   ps, ph, wf, wh, mclosed, repVars, envVars, histVars>>
    /\ UNCHANGED <<hangVars, hangHist>>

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
                   pk, ps, ph, wf, wh, mclosed, repVars, starts, mcrashes, cancels, created,
                   placed, late, confirmedEnd, reached, sessOnSettled, replayed, repeatRefused,
                   refusedHeld, claimRefused, mgrHung, gaveUp, closers, sends, plain, dropped,
                   asLanding, heldLanded>>
    /\ wwin' = [wwin EXCEPT ![c] = FALSE]   \* read no more: kept canonical
    /\ UNCHANGED <<ms, mtry, mretry, hangHist>>

-----------------------------------------------------------------------------
(* The far side on its own *)

\* The other side hangs up, the carrier ends the call, or OpenAI's own limit
\* ends it; an attached connection carries session.closed, and a hang-up
\* still pending acts on nothing.
CarrierCloses(c) ==
    /\ car[c] = "live"
    /\ car' = [car EXCEPT ![c] = "closed"]
    /\ wevt' = [wevt EXCEPT ![c] = @ \/ wsb[c]]
    /\ hpend' = [hpend EXCEPT ![c] = 0]
    /\ UNCHANGED <<rowVars, w, wsb, wclosed, wcancel, wstale, cr, windowOver, hq, mq,
                   mgrVars, repVars, envVars, histVars>>
    /\ UNCHANGED <<hangVars, hangHist>>

\* The clock passes an uncertain row's slot_expires_at (claim_dispatch/4 writes
\* it: Limits.slot_hold_ms/1 of the row's profile, ledger.ex:178-187,
\* limits.ex:507-520). The bound is the create window and the profile's own
\* limits on a session (carrier_profile.ex:105-106: 3 min ringing, 2 h
\* connected for telnyx_credential_v1), so by then
\* OpenAI has ended the call and holds no hang-up still to act on. A worker
\* and the Manager's cleanup, its tries included, end long before (declared
\* bound).
SlotExpires(c) ==
    /\ st[c] \in Uncertain /\ ~expired[c]
    /\ w[c] \in {"none", "gone"} /\ CleanupIdle(c)
    /\ expired' = [expired EXCEPT ![c] = TRUE]
    /\ car' = [car EXCEPT ![c] = IF @ = "live" THEN "closed" ELSE @]
    /\ cr' = [cr EXCEPT ![c] = IF @ = "transit" THEN "none" ELSE @]
    /\ windowOver' = [windowOver EXCEPT ![c] = TRUE]
    /\ hpend' = [hpend EXCEPT ![c] = 0]
    /\ UNCHANGED <<st, req, sess, closedAt, counted, released, claimed, wkrVars, hq, mq, mgrVars,
                   repVars, envVars, histVars>>
    /\ UNCHANGED <<hangVars, hangHist>>

-----------------------------------------------------------------------------
(* The Manager's terminal write                                             *)

\* post_terminal/2 (manager.ex:1014-1032) for a report in Reports: the
\* terminal write itself leases the report (next_delivery_at, leased/2,
\* manager.ex:876, 1697-1698) and, under MarkHeld, counts the hand-off's
\* attempt with it (put_lease/2, ledger.ex:821-824: delivery_attempts = 1);
\* each run of post_terminal/2 starts a hand-off task.
ReportStarts(c, landed, after) ==
    IF c \in Reports
    THEN /\ rep' = [rep EXCEPT ![c] = IF landed THEN "pending" ELSE @]
         /\ leased' = [leased EXCEPT ![c] = IF landed THEN TRUE ELSE @]
         /\ ratt' = [ratt EXCEPT ![c] = IF landed /\ MarkHeld THEN 1 ELSE @]
         /\ handN' = [handN EXCEPT ![c] = IF after THEN Sat(@ + 1, 3) ELSE @]
    ELSE UNCHANGED <<rep, leased, ratt, handN>>

\* write_terminal/4 (manager.ex:799-809), source `src`, try `k`, for a
\* decided status `s`: ONE Repo call, Ledger.terminalize/4 -> `UPDATE ... WHERE
\* id = ? AND status IN (non-terminal)` (phone_calls_sql.ex:354-356, 617-624), or
\* fail_undispatched for a never-dispatched row (guarded on `admitted`,
\* 351-352). `o` is the store's answer, `co` the cleanup count's.
\*  - {:ok, row}: write_landed/3 drops what is kept of the call's failed writes
\*    (969-975), and after_terminal/3 (880-883) runs post_terminal/2,
\*    which closes the call (closed/2, 1038-1045), and, for a settle that wants one,
\*    the cleanup's first try, request_cleanup/3 (1175-1188): Ledger.consume of
\*    cleanup_attempts (`< ?` the cap, no other test), then the hang-up in a
\*    HandoffSupervisor task (start_cleanup/3, 1190-1195); at the cap the tries
\*    end; a count refused or unanswered sends nothing and arms the next try
\*    (resend_cleanup/3, 1239-1243). Nothing else writes the row of a worker
\*    that is gone, so it is this step;
\*  - :already_terminal: already_terminal/3 (887-895) closes the call when a
\*    write of it may have landed unseen (`wf` "maybe"), from the row as it is
\*    (landed_late/3, 897-902): under OwnLandingCloses as the write kept as its
\*    landing, with that write's own cleanup or none (`wh`); without it, as the
\*    write whose try asked. With none kept it drops what is kept of the call
\*    and runs nothing (DropsAlreadyTerminal; FALSE closes the call from the
\*    row all the same);
\*  - an error or a timeout: write_failed/5 (904-916): under the try bound,
\*    note_failure/4 keeps the call's record (922-932) and schedule_write/5
\*    (964-967) arms a timer whose ref it drops, so no other write cancels
\*    it. Under OwnLandingCloses the first write of the call to time out is kept
\*    as its landing (maybe_landed/2, 936-938: none answered as landed before
\*    it, and the Repo runs the call's writes in order, so it is the one that
\*    settled the row if any did), and a write spent at the bound keeps the
\*    record while another write's retry waits (write_spent/2, 951-956); without
\*    it any timeout marks the call, and the bound drops the record. A timeout
\*    is written all the same.
\* A read that finds the row open drops the write kept as landed (row_open/2,
\* 942-947): here a write that timed out on an open row always lands, so no read
\* meets one; only the owner's stop of an admitted row can lose to its
\* worker's claim, and that stop is answered here (OwnerCancel).
MgrWrite(c, src, s, hang, k, o, co) ==
    LET nonterm == st[c] \in NonTerminal
        landed  == Lands(o) /\ nonterm
        late2   == o = "ok" /\ ~nonterm /\ (wf[c] = "maybe" \/ ~DropsAlreadyTerminal)
        after   == (o = "ok" /\ nonterm) \/ late2
        keep    == o # "ok" /\ k < MaxWriteAttempts
        key     == <<c, src>>
        hangs   == IF late2 /\ OwnLandingCloses THEN wh[c] ELSE hang
        start   == after /\ hangs
        counts  == start /\ CountsBeforeHangup /\ Lands(co) /\ Fits(c)
        runs    == start /\ (~CountsBeforeHangup \/ (co = "ok" /\ Fits(c)))
        retries == start /\ CountsBeforeHangup /\ co # "ok" /\ 1 < HangupCap
        waits   == OwnLandingCloses /\ o # "ok" /\ \E t \in Srcs \ {src} : pk[<<c, t>>] > 0
        first   == OwnLandingCloses /\ keep /\ wf[c] # "maybe" /\ o = "timeout"
    IN
    /\ st' = [st EXCEPT ![c] = IF landed THEN s ELSE @]
    /\ confirmedEnd' = [confirmedEnd EXCEPT ![c] = @ \/ (landed /\ s \in Confirmed)]
    /\ counted' = [counted EXCEPT ![c] = IF counts THEN Bump(@) ELSE @]
    /\ mq' = [mq EXCEPT ![c] = IF runs THEN Sat(@ + 1, HangupCap) ELSE @]
    /\ mtry' = [mtry EXCEPT ![c] = IF runs \/ retries THEN 1 ELSE @]
    /\ mretry' = [mretry EXCEPT ![c] = @ \/ retries]
    /\ pk' = [pk EXCEPT ![key] = IF keep THEN k ELSE 0]
    /\ ps' = [ps EXCEPT ![key] = IF keep THEN s ELSE "none"]
    /\ ph' = [ph EXCEPT ![key] = keep /\ hang]
    /\ wf' = [wf EXCEPT ![c] = IF keep
                               THEN (IF @ = "maybe" \/ o = "timeout" THEN "maybe"
                                     ELSE "not_written")
                               ELSE IF waits THEN @ ELSE "none"]
    /\ wh' = [wh EXCEPT ![c] = IF first THEN hang ELSE IF keep \/ waits THEN @ ELSE FALSE]
    /\ gaveUp' = (gaveUp \/ (o = "refused" /\ ~keep))
    /\ closers' = [closers EXCEPT ![c] = IF after THEN Sat(@ + 1, 2) ELSE @]
    /\ asLanding' = (asLanding \/ (late2 /\ OwnLandingCloses /\ wh[c] # hang))
    /\ ReportStarts(c, landed, after)

MgrWriteKeeps == UNCHANGED <<st, confirmedEnd, counted, mq, mtry, mretry, pk, ps, ph, wf, wh,
                             gaveUp, closers, asLanding, rep, leased, ratt, handN>>

\* What a Manager write leaves alone, beside mpc, tracked, mbox, mclosed,
\* cancels and dropped.
MgrRest == <<req, sess, closedAt, released, expired, claimed, wkrVars, cr, windowOver, car, hq,
             hpend, tickWait, hrep, hatt, hleased, starts, wdeaths, mcrashes, created, placed,
             late, reached, sessOnSettled, replayed, repeatRefused, refusedHeld, claimRefused,
             mgrHung, lostHangup, sends, plain, heldLanded, wwin, ms, hangHist>>

MOutcomes == Outcomes(ManagerWritesFail)

\* handle_info({:phone_call_ended, _, report}) -> ended/3 (manager.ex:465-467,
\* 764-770): a tracked call is untracked (its DOWN flushed) and its report written
\* (write_end_report/3, 777-782), unless this process closed it while it
\* still tracked it (closed?: true, under OwnLandingCloses: a stop before its
\* dispatch), when it is only untracked; an untracked call's report is only
\* logged.
MReport ==
    /\ mpc = "idle" /\ mbox # <<>> /\ Head(mbox).kind = "report"
    /\ LET m == Head(mbox) IN
       /\ mbox' = Tail(mbox)
       /\ tracked' = tracked \ {m.call}
       /\ mclosed' = mclosed \ {m.call}
       /\ IF m.call \in tracked /\ m.call \notin mclosed
          THEN \E o \in MOutcomes : MgrWrite(m.call, "end", m.st, FALSE, 1, o, "ok")
          ELSE MgrWriteKeeps
    /\ UNCHANGED <<mpc, cancels, dropped>>
    /\ UNCHANGED MgrRest

\* handle_info({:DOWN, ...}) -> down/3 -> lost_worker/3 -> settle_id/3
\* (manager.ex:469-471, 1077-1109, 791): Ledger.get, then settle/3 and the
\* terminal write. The worker is gone and every Repo request it sent ran
\* before this read, so the read and the write are one step. A row the read
\* finds terminal (the owner's stop closed the call while its worker was
\* tracked, and the worker died before its report) answers :already_terminal
\* (run_terminal/3, settle/3, manager.ex:849-854, 1127-1130), the answer a
\* write that met it would get: already_terminal/3 drops it, nothing of the
\* call being kept as a landing. down/3 does not read closed?.
MDown ==
    /\ mpc = "idle" /\ mbox # <<>> /\ Head(mbox).kind = "down"
    /\ LET c == Head(mbox).call IN
       /\ mbox' = Tail(mbox)
       /\ tracked' = tracked \ {c}
       /\ mclosed' = mclosed \ {c}
       /\ IF c \in tracked /\ LostWorkerSettled
          THEN IF st[c] \in NonTerminal
               THEN \E o, co \in MOutcomes :
                       MgrWrite(c, "down", Decide(c).s, Decide(c).hang, 1, o, co)
               ELSE MgrWrite(c, "down", st[c], FALSE, 1, "ok", "ok")
          ELSE MgrWriteKeeps
    /\ UNCHANGED <<mpc, cancels, dropped>>
    /\ UNCHANGED MgrRest

\* handle_info({:phone_call_retry_write, ...}) -> scheduled_write/4
\* (manager.ex:494-497, 816-826): one kept write's timer fires. Under
\* OwnLandingCloses it runs only while its call keeps a record of failed
\* writes (retry_taken/3, 828-829), and is dropped unrun once the call was
\* closed or its record dropped; without it, it runs whatever wrote the row
\* since.
MRetry(c, src) ==
    /\ mpc = "idle" /\ pk[<<c, src>>] > 0
    /\ IF OwnLandingCloses /\ wf[c] = "none"
       THEN /\ pk' = [pk EXCEPT ![<<c, src>>] = 0]
            /\ ps' = [ps EXCEPT ![<<c, src>>] = "none"]
            /\ ph' = [ph EXCEPT ![<<c, src>>] = FALSE]
            /\ dropped' = TRUE
            /\ UNCHANGED <<st, confirmedEnd, counted, mq, mtry, mretry, wf, wh, gaveUp, closers,
                           asLanding, rep, leased, ratt, handN>>
       ELSE /\ \E o, co \in MOutcomes :
                 MgrWrite(c, src, ps[<<c, src>>], ph[<<c, src>>], pk[<<c, src>>] + 1, o, co)
            /\ UNCHANGED dropped
    /\ UNCHANGED <<mpc, tracked, mbox, mclosed, cancels>>
    /\ UNCHANGED MgrRest

\* cleanup_answered/3 (manager.ex:1220-1226) for an answer that did not end the
\* call (CallTransport.hangup_again?/1: refused, unknown, never left, a crash):
\* kept on the row (record_cleanup_error/3, not modelled), then the next try
\* armed while the tries, Limits.max_hangup_requests/0 in all, allow
\* (resend_cleanup/3, 1239-1243). A Manager that died since hears no answer
\* (its mtry is at the cap).
CleanupAgain(c) == mretry' = [mretry EXCEPT ![c] = @ \/ mtry[c] < HangupCap]

\* The try number once a cleanup step is done, `left` of its tasks still
\* running: kept while a task runs or a try is armed, else 0.
IdleTry(c, left) == IF left = 0 /\ ~mretry'[c] THEN 0 ELSE mtry[c]

\* The Manager's cleanup task sends its request (Task.Supervisor.async_nolink
\* under the HandoffSupervisor, handed the row, start_cleanup/3,
\* manager.ex:1190-1195) through the transport the row's profile names
\* (CallTransport.cleanup_hangup/2, call_transport.ex:507-513 ->
\* OpenAILive.Transport.cleanup_hangup/2, transport.ex:141-150). Under
\* CleanupWaitsAnswer its next try waits for the answer (MCleanupAnswered);
\* without it, it is armed now. A task step.
MCleanupSends(c) ==
    /\ mq[c] > 0
    /\ mq' = [mq EXCEPT ![c] = @ - 1]
    /\ ms' = [ms EXCEPT ![c] = Sat(@ + 1, HangupCap)]
    /\ hpend' = [hpend EXCEPT ![c] = Arrives(c)]
    /\ reached' = [reached EXCEPT ![c] = Bump(@)]
    /\ mgrHung' = TRUE
    /\ cleanupAfterLost' = (cleanupAfterLost \/ lostHangup[c])
    /\ IF CleanupWaitsAnswer THEN UNCHANGED mretry ELSE CleanupAgain(c)
    /\ UNCHANGED <<rowVars, wkrVars, cr, windowOver, car, hq, mgrVars, repVars, envVars,
                   created, placed, late, confirmedEnd, sessOnSettled, replayed,
                   repeatRefused, refusedHeld, claimRefused, lostHangup, gaveUp, closers,
                   sends, plain, dropped, asLanding, heldLanded, wwin, mtry, laterEnds>>

\* The cleanup's request never leaves ({:not_sent, _}: no key resolves, a
\* refused connection): its answer, cleanup_answered/3, arms the next try
\* while the tries allow. A task step.
MCleanupUnsent(c) ==
    /\ HangupsFail /\ mq[c] > 0
    /\ mq' = [mq EXCEPT ![c] = @ - 1]
    /\ CleanupAgain(c)
    /\ mtry' = [mtry EXCEPT ![c] = IdleTry(c, mq'[c] + ms[c])]
    /\ UNCHANGED <<rowVars, wkrVars, cr, windowOver, car, hq, hpend, mgrVars, repVars, envVars,
                   histVars, wwin, ms, hangHist>>

\* The cleanup's answer reaches the Manager (handle_info({ref, result}) ->
\* cleanup_result/3 -> record_cleanup/4, manager.ex:482-484, 1202-1214; a crash
\* of the task is its DOWN, cleanup_down/3, 1270-1279, an answer lost),
\* taken in through the seam (CallTransport.cleanup_answer/1,
\* call_transport.ex:466-467: one no transport may give is {:unknown, _}):
\* `:ok`, accepted or nothing to end, ends the tries; any error arms the next
\* (CleanupAgain). As for the worker's, the answer is not tied here to what
\* OpenAI does with the request. A task step.
MCleanupAnswered(c) ==
    /\ ms[c] > 0
    /\ ms' = [ms EXCEPT ![c] = @ - 1]
    /\ \E taken \in (IF HangupsFail THEN BOOLEAN ELSE {TRUE}) :
          IF taken \/ ~CleanupWaitsAnswer THEN UNCHANGED mretry ELSE CleanupAgain(c)
    /\ mtry' = [mtry EXCEPT ![c] = IdleTry(c, mq[c] + ms'[c])]
    /\ UNCHANGED <<rowVars, wkrVars, cr, windowOver, car, hq, hpend, mq, mgrVars, repVars,
                   envVars, histVars, wwin, hangHist>>

\* The cleanup's timer fires (handle_info({:phone_call_retry_cleanup, ...}) ->
\* retry_cleanup/3 -> request_cleanup/3, manager.ex:489-492, 1254-1268,
\* 1177-1188), Limits.cleanup_retry_ms/0 doubling after the try before: the
\* row is read again (it still names the session), and the next try counted,
\* a read and a count that one step holds, since nothing else writes the row
\* of a worker that is gone. On {:ok, _} its task starts; at the cap the tries
\* end; any other error arms the next while the tries allow. A read the store
\* refused or did not answer does the same (retry_cleanup/3): nothing counted
\* or sent and the next try armed, which is the refused count here.
MRetryCleanup(c) ==
    /\ mpc = "idle" /\ mretry[c]
    /\ \E co \in MOutcomes :
          LET next == mtry[c] + 1 IN
          /\ counted' = [counted EXCEPT ![c] =
                           IF CountsBeforeHangup /\ Lands(co) /\ Fits(c) THEN Bump(@) ELSE @]
          /\ mq' = [mq EXCEPT ![c] =
                      IF ~CountsBeforeHangup \/ (co = "ok" /\ Fits(c))
                      THEN Sat(@ + 1, HangupCap) ELSE @]
          /\ mretry' = [mretry EXCEPT ![c] =
                          CountsBeforeHangup /\ co # "ok" /\ next < HangupCap]
          /\ mtry' = [mtry EXCEPT ![c] = IF mq'[c] + ms[c] = 0 /\ ~mretry'[c] THEN 0 ELSE next]
    /\ UNCHANGED <<st, req, sess, closedAt, released, expired, claimed, wkrVars, cr, windowOver,
                   car, hq, hpend, mgrVars, repVars, envVars, histVars, wwin, ms, hangHist>>

\* The Manager dies (a raise, or any restart of the subtree). Its mailbox, its
\* write_failures, its calls map and its retry timers die with it.
\* PhoneCalls.Supervisor is :rest_for_one over CallRegistry,
\* HandoffSupervisor, Manager, CallSupervisor, the transports' own processes
\* (CallTransport.children/1), DeliveryWorker (supervisor.ex:99-107): the
\* CallSupervisor after it is terminated first, ending every worker (the
\* worker traps exits, call.ex:286, and has no terminate/2: it sends nothing
\* more), the DeliveryWorker restarts holding no mark, and the
\* HandoffSupervisor before it keeps the hand-offs and cleanup tasks running,
\* whose answers then reach no one, so no further cleanup try follows them.
\* The new Manager's init returns {:continue, :reconcile} (manager.ex:428-430).
\* Without the order the workers and the DeliveryWorker run on with a dead
\* Manager's pid.
MCrash ==
    /\ ManagerCanCrash /\ mcrashes < MaxManagerCrashes
    /\ mcrashes' = mcrashes + 1
    /\ mpc' = "reconcile" /\ tracked' = {} /\ mbox' = <<>> /\ mclosed' = {}
    /\ pk' = [k \in Keys |-> 0] /\ ps' = [k \in Keys |-> "none"] /\ ph' = [k \in Keys |-> FALSE]
    /\ wf' = [c \in Calls |-> "none"] /\ wh' = [c \in Calls |-> FALSE]
    /\ mtry' = [c \in Calls |-> IF mq[c] + ms[c] > 0 THEN HangupCap ELSE 0]
    /\ mretry' = [c \in Calls |-> FALSE]
    /\ IF RestForOne
       THEN /\ w' = [c \in Calls |-> IF w[c] \in Alive THEN "gone" ELSE w[c]]
            /\ wwin' = [c \in Calls |-> FALSE]
            /\ wsb' = [c \in Calls |-> FALSE] /\ wevt' = [c \in Calls |-> FALSE]
            /\ cr' = [c \in Calls |-> IF cr[c] = "transit" THEN "transit" ELSE "none"]
            /\ hq' = [c \in Calls |-> "none"]
            /\ lostHangup' = [c \in Calls |->
                                lostHangup[c] \/ (w[c] = "hanging" /\ hq[c] = "local")]
            /\ hrep' = [c \in Calls |-> "none"] /\ hatt' = [c \in Calls |-> 0]
            /\ hleased' = [c \in Calls |-> FALSE]
            /\ UNCHANGED wstale
       ELSE /\ wstale' = [c \in Calls |-> wstale[c] \/ w[c] \in Alive]
            /\ UNCHANGED <<w, wsb, wevt, cr, hq, lostHangup, hrep, hatt, hleased, wwin>>
    /\ UNCHANGED <<rowVars, wclosed, wcancel, windowOver, car, hpend, mq, rep, ratt, handN,
                   leased, tickWait, starts, wdeaths, cancels, created, placed, late,
                   confirmedEnd, reached, sessOnSettled, replayed, repeatRefused, refusedHeld,
                   claimRefused, mgrHung, gaveUp, closers, sends, plain, dropped, asLanding,
                   heldLanded, ms, hangHist>>

\* handle_continue(:reconcile) -> boot/1 -> reconcile/1 (manager.ex:433-438,
\* 1498-1512, 1474-1479): Ledger.unsettled, then settle_row/3 for every row (1111-1116)
\* with the terminal write, the closer and any cleanup's first try. No worker of
\* this VM is left, and the dead workers' requests ran before the scan, so it
\* is one step. A scan that fails is logged and settles nothing (1477, 1481-1484).
MReconcile ==
    LET todo == {c \in Calls : ReconcilesAtBoot /\ st[c] \in NonTerminal}
        hangs(c) == c \in todo /\ Decide(c).hang /\ (Fits(c) \/ ~CountsBeforeHangup)
    IN
    /\ mpc = "reconcile"
    /\ mpc' = "idle"
    /\ \/ /\ st' = [c \in Calls |-> IF c \in todo THEN Decide(c).s ELSE st[c]]
          /\ confirmedEnd' = [c \in Calls |->
                                confirmedEnd[c] \/ (c \in todo /\ Decide(c).s \in Confirmed)]
          /\ counted' = [c \in Calls |->
                           IF hangs(c) /\ CountsBeforeHangup THEN Bump(counted[c]) ELSE counted[c]]
          /\ mq' = [c \in Calls |-> IF hangs(c) THEN Sat(mq[c] + 1, HangupCap) ELSE mq[c]]
          /\ mtry' = [c \in Calls |-> IF hangs(c) THEN 1 ELSE mtry[c]]
          /\ closers' = [c \in Calls |-> IF c \in todo THEN Sat(closers[c] + 1, 2) ELSE closers[c]]
          /\ rep' = [c \in Calls |-> IF c \in todo /\ c \in Reports THEN "pending" ELSE rep[c]]
          /\ leased' = [c \in Calls |-> IF c \in todo /\ c \in Reports THEN TRUE ELSE leased[c]]
          /\ ratt' = [c \in Calls |->
                        IF c \in todo /\ c \in Reports /\ MarkHeld THEN 1 ELSE ratt[c]]
          /\ handN' = [c \in Calls |->
                         IF c \in todo /\ c \in Reports THEN Sat(handN[c] + 1, 3) ELSE handN[c]]
       \/ /\ ManagerWritesFail
          /\ UNCHANGED <<st, confirmedEnd, counted, mq, mtry, closers, rep, leased, ratt, handN>>
    /\ UNCHANGED <<req, sess, closedAt, released, expired, claimed, wkrVars, cr, windowOver, car,
                   hq, hpend, tracked, mbox, pk, ps, ph, wf, wh, mclosed, tickWait, hrep,
                   hatt, hleased, envVars, created, placed, late, reached, sessOnSettled,
                   replayed, repeatRefused, refusedHeld, claimRefused, mgrHung, lostHangup,
                   gaveUp, sends, plain, dropped, asLanding, heldLanded, wwin, ms, mretry,
                   hangHist>>

-----------------------------------------------------------------------------
(* The owner                                                                *)

\* handle_call({:cancel, ...}) -> cancel_call/3 -> cancel_row/3
\* (manager.ex:446-449, 1300-1313): Ledger.get_for_owner, then for a tracked
\* call notify_worker/3 (a cast, 1361-1368) and, for an admitted row,
\* fail_undispatched guarded on `admitted` and then post_terminal/2, which
\* closes the call and, under OwnLandingCloses, marks it closed while its
\* worker is tracked (stop_tracked/3, 1318-1334; closed/2): a worker that claimed
\* first wins, and the call is asked to stop instead; the store answers here
\* (stop_unanswered/3 is not modelled). An untracked row has no worker and is
\* settled by what it proves (stop_untracked/3 -> settle_row/3, 1356-1359), a
\* write like any other.
OwnerCancel(c) ==
    /\ OwnerCancels /\ cancels < MaxCancels /\ mpc = "idle" /\ st[c] \in NonTerminal
    /\ cancels' = cancels + 1
    /\ IF c \in tracked
       THEN /\ wcancel' = [wcancel EXCEPT ![c] = @ \/ w[c] \in Alive]
            /\ IF st[c] = "admitted"
               THEN /\ MgrWrite(c, "stop", "failed", FALSE, 1, "ok", "ok")
                    /\ mclosed' = IF OwnLandingCloses THEN mclosed \cup {c} ELSE mclosed
               ELSE /\ MgrWriteKeeps
                    /\ UNCHANGED mclosed
       ELSE /\ UNCHANGED <<wcancel, mclosed>>
            /\ \E o, co \in MOutcomes :
                  MgrWrite(c, "stop", Decide(c).s, Decide(c).hang, 1, o, co)
    /\ UNCHANGED <<mpc, tracked, mbox, dropped>>
    /\ UNCHANGED <<req, sess, closedAt, released, expired, claimed, w, wsb, wevt, wclosed, wstale,
                   cr, windowOver, car, hq, hpend, tickWait, hrep, hatt, hleased, starts,
                   wdeaths, mcrashes, created, placed, late, reached, sessOnSettled, replayed,
                   repeatRefused, refusedHeld, claimRefused, mgrHung, lostHangup, sends, plain,
                   heldLanded, wwin, ms, hangHist>>

\* handle_call({:confirm_ended, ...}) -> release_on_owners_word/4
\* (manager.ex:459-462, 1548-1567): an uncertain row that still holds the slot
\* (confirmable/2). Only a call whose placement is unknown can still be placed,
\* so only a dispatch_unknown row waits, until the create window from its claim
\* has passed (Ledger.release_waits_until/2, ledger.ex:421-426, the one rule
\* the guard and the call's words read; before it the release is refused
\* {:not_yet, at}). A closure_unconfirmed row had a session: its create was
\* answered, nothing of it can still be placed, and it is released at once.
\* Then Ledger.release_slot/4, `UPDATE ... WHERE id = ? AND status IN
\* (uncertain) AND slot_released_at IS NULL` (phone_calls_sql.ex:631-640). The
\* owner confirms only when the portal shows no call in progress.
OwnerRelease(c) ==
    /\ OwnerReleases /\ mpc = "idle"
    /\ st[c] \in Uncertain /\ ~released[c] /\ ~expired[c]
    /\ st[c] = "dispatch_unknown" => (windowOver[c] \/ ~ReleaseWaitsCreate)
    /\ car[c] # "live"
    /\ released' = [released EXCEPT ![c] = TRUE]
    /\ UNCHANGED <<st, req, sess, closedAt, counted, expired, claimed, wkrVars, wireVars,
                   mgrVars, repVars, envVars, histVars>>
    /\ UNCHANGED <<hangVars, hangHist>>

-----------------------------------------------------------------------------
(* The report: PhoneCalls.Delivery and PhoneCalls.DeliveryWorker            *)

Sent   == IF ReportSendsFail THEN {TRUE, FALSE} ELSE {TRUE}
Marked == IF MarksFail THEN {TRUE, FALSE} ELSE {TRUE}

RepRest == <<rowVars, wkrVars, wireVars, mgrVars, envVars, created, placed, late,
             confirmedEnd, reached, sessOnSettled, replayed, repeatRefused, refusedHeld,
             claimRefused, mgrHung, lostHangup, gaveUp, closers, dropped, asLanding, hangVars,
             hangHist>>

\* Delivery.hand_off/2 in its task (delivery.ex:153-189): the continuation or
\* one inline send, the report's attempt 1, which says nothing of a repeat
\* (deliver/3 and text/2, 133-151), then mark/3, ONE Repo call (199-207): `UPDATE
\* ... WHERE id = ? AND status IN (terminal)`, no guard on the report's own
\* state (phone_calls_sql.ex:642-652), and nothing before the send reads it.
\* Sent -> written; failed -> the first of the attempts, with its backoff
\* (first_failure/2, 191-197). A mark the store refuses is only logged
\* (205): the row keeps what the terminal write left.
HandOff(c) ==
    /\ handN[c] > 0
    /\ handN' = [handN EXCEPT ![c] = @ - 1]
    /\ sends' = [sends EXCEPT ![c] = SatR(@ + 1)]
    /\ plain' = [plain EXCEPT ![c] = Sat(@ + 1, 2)]
    /\ \E sent \in Sent, marked \in Marked :
          IF ~marked THEN UNCHANGED <<rep, ratt, leased>>
          ELSE IF sent
          THEN /\ rep' = [rep EXCEPT ![c] = IF MarksSentReport THEN "written" ELSE @]
               /\ UNCHANGED <<ratt, leased>>
          ELSE /\ ratt' = [ratt EXCEPT ![c] = 1]
               /\ leased' = [leased EXCEPT ![c] = TRUE]
               /\ UNCHANGED rep
    /\ UNCHANGED <<tickWait, hrep, hatt, hleased, heldLanded>>
    /\ UNCHANGED RepRest

\* The clock passes next_delivery_at: the lease (which outlasts the hand-off,
\* Limits.handoff_lease_ms/0, limits.ex:283-290: a declared bound) or a backoff;
\* or the backoff of a mark the delivery worker holds (due?/2, 205-206).
LeaseEnds(c) ==
    /\ \/ /\ leased[c] /\ handN[c] = 0
          /\ leased' = [leased EXCEPT ![c] = FALSE]
          /\ UNCHANGED hleased
       \/ /\ hleased[c]
          /\ hleased' = [hleased EXCEPT ![c] = FALSE]
          /\ UNCHANGED leased
    /\ UNCHANGED <<rep, ratt, handN, tickWait, hrep, hatt, sends, plain, heldLanded>>
    /\ UNCHANGED RepRest

\* handle_info(:tick) -> run_tick/1 (delivery_worker.ex:83-85, 153-160):
\* Ledger.pending_reports, `report_status = 'pending' AND status IN (terminal)
\* AND (next_delivery_at IS NULL OR next_delivery_at <= now)`, with no age
\* limit (phone_calls_sql.ex:411-421); then attempt/3 (188-193). Under
\* MarkHeld the row is read as the mark the worker holds for it left it
\* (resume/3, 199-203): one sent, out of attempts or in its backoff has its mark
\* written again and nothing sent. Otherwise, and with no mark held,
\* send_report/3 (208-215) makes one send as attempt delivery_attempts + 1,
\* which says it is a repeat after the first, and write/3 (239-246) asks for its
\* mark over any held one: sent -> written; failed -> attempts + 1 and a
\* backoff, or at the cap delivery_unconfirmed (failure/5, 217-235). A mark the
\* store refuses is held (hold/4, 256-266) and dropped once it lands (recorded/2,
\* 248-254); without MarkHeld it is only logged, and the row keeps its attempts
\* and its due time. No other process touches the report between the send and
\* the mark. The row is next attempted on the next tick (tickWait).
DwAttempt(c) ==
    LET held   == hrep[c] # "none"
        vrep   == IF held THEN hrep[c] ELSE rep[c]
        vatt   == IF held THEN hatt[c] ELSE ratt[c]
        sendIt == vrep = "pending" /\ ~hleased[c]
        tried  == vatt + 1
    IN
    /\ rep[c] = "pending" /\ st[c] \in Terminal /\ ~leased[c] /\ ~tickWait[c]
    /\ tickWait' = [tickWait EXCEPT ![c] = TRUE]
    /\ sends' = [sends EXCEPT ![c] = IF sendIt THEN SatR(@ + 1) ELSE @]
    /\ plain' = [plain EXCEPT ![c] = IF sendIt /\ tried = 1 THEN Sat(@ + 1, 2) ELSE @]
    /\ \E sent \in Sent, marked \in Marked :
          LET mark ==
                IF ~sendIt THEN [r |-> hrep[c], a |-> hatt[c], l |-> hleased[c]]
                ELSE IF sent
                THEN [r |-> IF MarksSentReport THEN "written" ELSE vrep, a |-> vatt, l |-> FALSE]
                ELSE IF AttemptsCapped /\ tried >= MaxReportAttempts
                THEN [r |-> "unconfirmed", a |-> tried, l |-> FALSE]
                ELSE [r |-> "pending", a |-> Sat(tried, MaxReportAttempts), l |-> TRUE]
          IN
          IF marked
          THEN /\ rep' = [rep EXCEPT ![c] = mark.r]
               /\ ratt' = [ratt EXCEPT ![c] = mark.a]
               /\ leased' = [leased EXCEPT ![c] = mark.l]
               /\ hrep' = [hrep EXCEPT ![c] = "none"]
               /\ hatt' = [hatt EXCEPT ![c] = 0]
               /\ hleased' = [hleased EXCEPT ![c] = FALSE]
               /\ heldLanded' = (heldLanded \/ held)
          ELSE /\ UNCHANGED <<rep, ratt, leased, heldLanded>>
               /\ IF MarkHeld
                  THEN /\ hrep' = [hrep EXCEPT ![c] = mark.r]
                       /\ hatt' = [hatt EXCEPT ![c] = mark.a]
                       /\ hleased' = [hleased EXCEPT ![c] = mark.l]
                  ELSE UNCHANGED <<hrep, hatt, hleased>>
    /\ UNCHANGED handN
    /\ UNCHANGED RepRest

\* The delivery worker's next tick (rearm/1, delivery_worker.ex:138-147,
\* Limits.delivery_tick_ms/0).
TickPasses(c) ==
    /\ tickWait[c]
    /\ tickWait' = [tickWait EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<rep, ratt, handN, leased, sends, hrep, hatt, hleased, plain, heldLanded>>
    /\ UNCHANGED RepRest

-----------------------------------------------------------------------------

\* Fermix has nothing left to do: no worker runs, the Manager's mailbox is
\* empty and no retry timer is armed, no cleanup task runs and no cleanup try
\* is armed, and every modelled report is settled. OpenAI may still hold a
\* call nothing can end, or a request it has not acted on: that is for the
\* properties to judge.
Done ==
    /\ \A c \in Calls : w[c] \in {"none", "gone"} /\ CleanupIdle(c) /\ NoRetry(c)
    /\ mpc = "idle" /\ mbox = <<>>
    /\ \A c \in Reports : rep[c] # "pending" /\ handN[c] = 0

Terminated == Done /\ UNCHANGED vars

\* The worker's steps Fermix drives: its continue, its timers, its own
\* messages (a connection's event already in its mailbox).
WorkerFair(c) ==
    \/ WDispatch(c) \/ WCreateWatchdog(c) \/ WRecord(c) \/ WEnds(c) \/ WCount(c)
    \/ WHangupWatchdog(c) \/ WResend(c) \/ WSeesClosed(c) \/ WDrainEnds(c) \/ WReport(c)

\* A task's steps: each request it makes and its answer come within the
\* request's own bounds (request_once/3's pool checkout, the receive_timeout),
\* unless tasks can hang.
TaskStep(c) ==
    \/ CreateLeaves(c) \/ WCreateNotSent(c) \/ WCreateAnswered(c) \/ WCreateTransportUnknown(c)
    \/ HangupSends(c) \/ WHangupUnsent(c) \/ WHangupAnswered(c)
    \/ MCleanupSends(c) \/ MCleanupUnsent(c) \/ MCleanupAnswered(c)

MgrFair == \/ MReport \/ MDown \/ MReconcile
           \/ \E c \in Calls, s \in Srcs : MRetry(c, s)
           \/ \E c \in Calls : MRetryCleanup(c)

ReportFair(c) == HandOff(c) \/ LeaseEnds(c) \/ DwAttempt(c) \/ TickPasses(c)

Next ==
    \/ \E r \in Requests : Submit(r)
    \/ \E c \in Calls :
          \/ WDispatch(c) \/ WRecord(c) \/ WEnds(c) \/ WCount(c) \/ WSeesClosed(c)
          \/ WDrainEnds(c) \/ WReport(c) \/ WCreateWatchdog(c) \/ WHangupWatchdog(c)
          \/ WResend(c) \/ WWindowPasses(c) \/ MRetryCleanup(c)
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
\* carrier, the network's answers, the owner and crashes get none. The clock
\* has fairness of its own: a held mark in its backoff is written again on
\* every tick, so the ticks alone would satisfy the report's; and the
\* worker's window passes, or a store that refused every count would have it
\* try for ever. The window passes at a further try's start, enabled once
\* each time round, so its fairness is strong.
Fairness ==
    /\ \A c \in Calls : WF_vars(WorkerFair(c)) /\ WF_vars(TaskStep(c) /\ ~TasksHang)
                        /\ SF_vars(WWindowPasses(c))
    /\ WF_vars(MgrFair)
    /\ \A c \in Reports : WF_vars(ReportFair(c)) /\ WF_vars(LeaseEnds(c))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* PROPERTIES *)

\* "A mandate is dialed at most once" (limits.ex:57-59); "the same request
\* with the same mandate answers the call it already made, whatever holds the
\* slot" (phone_calls_sql.ex:431-433): one create per request and brief.
OneCreatePerRequest ==
    \A r \in Requests : Cardinality({c \in Calls : req[c] = r /\ created[c]}) <= 1

\* "The same request again answers its existing call with `reused: true`"
\* (Manager.start_call/2, manager.ex:218-219): never refused while its call
\* exists.
RepeatAnswered == ~repeatRefused

\* Limits.max_outstanding_calls/0 is 1, and the uncertain hold means "the slot
\* never frees while the provider could still hold the call" (limits.ex:516-518):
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

\* "The hangup requests a session gets in all, whoever sends them ... Each is
\* counted on the row before it is sent" and "A request follows the one before
\* only once that one answered, or its own wait ran out" (limits.ex:185-197):
\* at most the cap's requests reach OpenAI per session, none it never
\* counted, and Fermix awaits at most one of them at a time.
HangupsWithinCap ==
    \A c \in Calls : /\ reached[c] <= HangupCap
                     /\ reached[c] <= counted[c]
                     /\ InFlight(c) <= 1

\* "this process writes the terminal row once, leasing the report to the
\* hand-off ..., emits the closer, and runs the hand-off" (manager.ex:19-23):
\* the closer and the hand-off run once per call, whether the Manager's
\* writes are answered (a write that finds the row settled is dropped) or
\* not (the call is closed as the write that settled it).
OneCloser == \A c \in Calls : closers[c] <= 1

\* "An attempt is a row that may have dialed" (phone_calls_sql.ex:468-474): a
\* call OpenAI placed counts toward the day's attempts.
DialedCounts == \A c \in Calls : placed[c] => Counts(c)

\* "the failure that reaches Limits.max_report_delivery_attempts/0 ... nothing
\* sends it again" and "the attempts end at the limit whatever the store
\* answers" (delivery_worker.ex:16-19, 26-27): a report is sent at most that many
\* times, the hand-off's own send counting as the first, whatever the store
\* answers its marks.
ReportSendsBounded == \A c \in Reports : sends[c] <= MaxReportAttempts

\* "Every attempt after the first says the earlier one may have arrived"
\* (delivery.ex:26-29): at most one send of a report says nothing of a repeat.
RepeatsSaySo == \A c \in Reports : plain[c] <= 1

\* Proposed rule: every admitted call's row ends terminal, while the store
\* answers (a lost worker and a restart are "settled by what the row proves",
\* manager.ex:24-26).
EveryCallSettles == \A c \in Calls : (st[c] \in NonTerminal) ~> (st[c] \in Terminal)

\* A pending report ends `written` or in "delivery_unconfirmed, the row's
\* visible end state" (delivery_worker.ex:16-19): on its row, or, while the
\* store refuses the mark, in the mark the delivery worker holds for it and
\* writes again on every tick (delivery_worker.ex:21-23).
Ended(c) == rep[c] \in {"written", "unconfirmed"} \/ hrep[c] \in {"written", "unconfirmed"}

OutboxDrains == \A c \in Reports : (rep[c] = "pending") ~> Ended(c)

-----------------------------------------------------------------------------
(* WITNESSES: each is violated when its scenario is reachable. *)

\* OpenAI places a create after its worker stopped waiting for it.
Witness_LateCreate == ~late

\* A worker counted its hang-up and died before the request left: the row is
\* settled closure_unconfirmed while OpenAI still has the call, no hang-up
\* ever reached it, and nothing is left that would send one: the Manager's
\* own tries, which follow, each never left, up to the cap.
Witness_CountedNeverSent ==
    ~\E c \in Calls : /\ lostHangup[c] /\ st[c] = "closure_unconfirmed" /\ reached[c] = 0
                      /\ car[c] = "live" /\ CleanupIdle(c) /\ NoRetry(c)

\* The same, for a session whose id the store refused: the row has no session
\* id, so it is settled dispatch_unknown, and there is no id to hang up by.
Witness_CountedNeverSentUnstored ==
    ~\E c \in Calls : /\ lostHangup[c] /\ st[c] = "dispatch_unknown" /\ reached[c] = 0
                      /\ car[c] = "live" /\ CleanupIdle(c) /\ NoRetry(c)

\* With nothing crashing, the worker reported a session with its id on the
\* row and no hang-up ever left for OpenAI (every try's count refused, or
\* every request never left, until the window passed): the call is up and
\* nothing will send one.
Witness_NoHangupEverSent ==
    ~\E c \in Calls : /\ wdeaths = 0 /\ mcrashes = 0 /\ st[c] = "closure_unconfirmed" /\ sess[c]
                      /\ reached[c] = 0 /\ car[c] = "live" /\ w[c] = "gone"

\* With nothing crashing, one hang-up reached OpenAI and the call stayed up,
\* and no session.closed came: the row is closure_unconfirmed and nothing
\* sends another. Its answer said it was taken, so it is not repeated, or it
\* failed once the window had passed.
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

\* A call's first hang-up reached OpenAI and did nothing (its answer failed,
\* and OpenAI took it without effect), a later request followed it, and
\* OpenAI ended the call on that one.
Witness_LaterHangupEnds == ~laterEnds

\* The Manager's cleanup hang-up leaves for OpenAI for a call whose worker
\* counted its own and died before it was sent.
Witness_CleanupAfterCountedWorker == ~cleanupAfterLost

\* Every request the session gets reached OpenAI and was taken without ending
\* the call, and nothing sends another: the cap is spent with the call up.
Witness_CapSpentCallUp ==
    ~\E c \in Calls : /\ st[c] = "closure_unconfirmed" /\ reached[c] = HangupCap
                      /\ hpend[c] = 0 /\ car[c] = "live" /\ w[c] = "gone"
                      /\ CleanupIdle(c) /\ NoRetry(c)

\* A terminal write the store refused at every try leaves the row unsettled
\* with no worker, holding the slot until the next boot.
Witness_StrandedByStore ==
    ~\E c \in Calls : gaveUp /\ st[c] \in NonTerminal /\ w[c] = "gone" /\ c \notin tracked
                      /\ NoRetry(c) /\ mpc = "idle" /\ mbox = <<>>

\* A report sent again after a failed attempt, every mark landing.
Witness_ReportResent == ~\E c \in Reports : sends[c] >= 2

\* A mark the store refused, held by the delivery worker, lands on a later tick.
Witness_HeldMarkLands == ~heldLanded

\* A retry fires for a call already closed and is dropped unrun.
Witness_RetryDropped == ~dropped

\* A call is closed as the write kept as its landing, when the write whose
\* try found the row settled wanted another cleanup than that write's.
Witness_ClosedAsLanding == ~asLanding

\* The owner's release frees the slot of a claim no create was made for,
\* once the create window from that claim passed.
Witness_ReleasedWithNoCreate == ~\E c \in Calls : released[c] /\ ~created[c]

\* The owner's release frees the slot of a call that was placed, its end
\* unconfirmed, before the create window from its claim has passed.
Witness_PlacedReleasedAtOnce ==
    ~\E c \in Calls : released[c] /\ st[c] = "closure_unconfirmed" /\ ~windowOver[c]

=============================================================================
