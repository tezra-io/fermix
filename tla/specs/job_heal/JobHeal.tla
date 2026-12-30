------------------------------ MODULE JobHeal ------------------------------
(***************************************************************************)
(* One scheduled job's heal (M106 Auto Heal), from the failed run that     *)
(* opens it to its close: the Scheduler's one heal slot and its claim      *)
(* under a lease, the heal run that records the decision and the message, *)
(* the read of the heal before the send, the send, the mark of delivery    *)
(* that concludes the heal, the one line that follows a message a clean    *)
(* run of the job overtook, an attempt that                                *)
(* did not deliver (a failed send, or an end before it) counted to the cap *)
(* that dead-letters it, a rerun asked for through "run now" and what came *)
(* of it, the Scheduler's recovery of a concluded rerun whose outcome was  *)
(* never recorded, waiting and watching, a later run's verdict, the        *)
(* owner's answer on the card, and expiry.                                 *)
(*                                                                         *)
(* The scene: one job, one heal row, a heal run per claim and at most one *)
(* alive while the code's mechanisms hold, the Scheduler (one slot,        *)
(* adoption of a surviving heal run after its own restart, the recovery),  *)
(* the job's settled runs as input, one owner edit, the Scheduler's own    *)
(* write of the job, the owner's answers, two delivery attempts, and one   *)
(* crash of each kind.                                                     *)
(*                                                                         *)
(* Owners and what each sees:                                              *)
(*  - the heal row (`job_heals`, behind Memory.Repo: every write is one    *)
(*    Repo call, so one step): heal;                                       *)
(*  - the job row's definition, by the value of its digest: jobDef (a     *)
(*    proposal's own digest is a column of the heal row);                  *)
(*  - the job's runs (`job_runs`): runSince, whether a run of the job was  *)
(*    created at or after the heal's stamp (rerun_at);                     *)
(*  - each heal run (Jobs.HealRun, under Jobs.RunnerSupervisor), named by *)
(*    its lease token: run[t], whose fields are the row its claim read     *)
(*    (state.heal) and its own place;                                      *)
(*  - the Scheduler (Jobs.Scheduler): sSlot, its heal_runs monitors, and   *)
(*    rec and recAnswer, where its recovery of a concluded rerun stands    *)
(*    inside the one callback it runs in;                                  *)
(*  - the owner: the answers on the card (aPc, aKind, and aDef, the job's *)
(*    version each answer read) and what reached them (got);               *)
(*  - what the Scheduler is asked for: asks, the rerun requests, and       *)
(*    rerunRuns, the runs those requests started.                          *)
(*                                                                         *)
(* What it takes from job_runs: the settle's disposition (a failed run     *)
(* opens, joins or concludes the heal; an ok run closes it), which arrives *)
(* at any time as input, and the answers a "run now" can give, which it    *)
(* hands a rerun to and takes back as started, running, refused or         *)
(* unanswered. job_runs keeps the heal run's guarded write of the job and  *)
(* the owner's-write mark (its checks 73 to 76) and the Scheduler's own    *)
(* writes of a job (77 to 80). What it gives job_runs: the rerun requests  *)
(* of one heal start at most one run (RerunStartedAtMostOnce), each a "run *)
(* now" to job_runs.                                                       *)
(*                                                                         *)
(* Not modelled:                                                           *)
(*  - a raised limit or a pause (the heal run's move on the job, job_runs  *)
(*    73 to 76), "tell" and "none": the diagnosis decides a rerun          *)
(*    (watching, with an ask) or a proposal (waiting, with a card);        *)
(*  - an owner with no inbox (inbox/1's dead letter before any diagnosis), *)
(*    and an inbox with no chat a card's answer can come from (a           *)
(*    proposal sent as text);                                              *)
(*  - the digest's values beyond two: a second move of the job puts back  *)
(*    the first one's value, so the fence lets more applies land than in   *)
(*    the code, never fewer;                                               *)
(*  - the delivery backoff (next_delivery_at): a released heal may be      *)
(*    claimed at any later step, as time may pass at any rate;             *)
(*  - the history rows (record_history/3 after the delivered mark, or      *)
(*    after a confirmed send the run could not conclude on a heal found    *)
(*    closed, whatever its outcome; keep_history/3 for the line after its  *)
(*    confirmed send; each exit caught), traces, the app's card            *)
(*    announcements (card_ended/3 beside the line included): no heal       *)
(*    write;                                                               *)
(*  - the app's row and card as two sends, each after its own read: one    *)
(*    read and one send here. Once the row went out, whatever stops the    *)
(*    card takes the run where a concluding write that finds the lease     *)
(*    lost does (overtaken/4, from card_stopped/4): the read before the    *)
(*    card finding it lost, which the fold keeps, or the count of an       *)
(*    attempt finding it lost after that read could not be answered or     *)
(*    the card's send failed, which the fold cannot show and tests hold;   *)
(*  - a mark the store itself refused, the lease not lost: the run reads   *)
(*    the heal as after a lost lease (overtaken/4), keeps the row and      *)
(*    sends the line for one found closed, and leaves one still open to    *)
(*    its lease running out and a later claim; held by tests;              *)
(*  - a store error on the reads after a send the run could not conclude   *)
(*    (overtaken/4, recovered_line/3): logged, and no line follows;        *)
(*  - the quiet days and a second heal: a failure after this heal closed   *)
(*    opens another heal or is quiet, outside the scene;                   *)
(*  - removal of the job (ON DELETE CASCADE takes the heal row), and the   *)
(*    migrations;                                                          *)
(*  - a provider's or a plugin's heal, and a run that ended ok without     *)
(*    working (`tool_never_succeeded`, proven only by its tool): this is   *)
(*    a job's heal of a kind a model can help with;                        *)
(*  - the daemon's crash as one event: it is a heal run's death and a      *)
(*    Scheduler crash, each of which the spec has, the row surviving;      *)
(*  - other heals: the slot (@max_heal_runs 1) and the claim (the oldest   *)
(*    of all claimable heals) are the engine's, so the liveness rules are  *)
(*    proven for a heal alone in the engine;                               *)
(*  - a run of the job created since the stamp by anything but a rerun's   *)
(*    ask (the job's own scheduled run): the recovery's read then finds a  *)
(*    run and records it with no ask, which only takes an ask away;        *)
(*  - a store error on the recovery's reads or on its record, a check the  *)
(*    store could not answer, or a pass with no free run slot: the heal is *)
(*    left for the next pass, a stutter here;                              *)
(*  - an adopted heal run whose lease the Scheduler could not read: its    *)
(*    abnormal end is not counted, and its lease runs out, as a death no   *)
(*    Scheduler saw does here.                                             *)
(*                                                                         *)
(* One step = one Repo call (a statement or a BEGIN IMMEDIATE), one send   *)
(* at the channel, one Scheduler callback's work on its own state, the     *)
(* start of a heal run, a death, or the clock passing a deadline. Folded:  *)
(* the heal run's two reads after a lost lease ({:get, id} and the         *)
(* message's facts, overtaken/4 and recovered_line/3) are one step         *)
(* (ReadAfterLost), since a closed heal's row never changes again;         *)
(* a heal run's guarded writes before its send are one step (Prepare),     *)
(* since a refused one ends the run wherever it falls; the answer's reads  *)
(* before its write are one step, since the write checks again; a heal    *)
(* run's "run now" and the Scheduler serving it are one step (AskRerun),   *)
(* since its call is served before the heal run's DOWN whether or not the *)
(* run lives to read the reply, or lost with a Scheduler that crashed,     *)
(* which the answer unanswered with no run stands for; the recovery's     *)
(* read of the heals awaiting an ask and its read of the job's latest run *)
(* are one step (RecoverRead), since nothing between the two can create a *)
(* run: every claim is the Scheduler's, busy in this callback.            *)
(***************************************************************************)

\* SOURCE: apps/fermix_core/lib/fermix_core/jobs/heal_run.ex @ 4c22f570b686
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/repo/job_heals_sql.ex#@answerable,@schema_sql,settle,settle_ok,close_proven,close_ids,close_rows,take_failure,not_closed,verdict,join,open_or_quiet,open,subject,open_for,query_open_for,proves?,handle,claim,take_lease,bind_card,write_card,held_write,held_release,conclude,next,rerun_outcome,decided_assignments,card_message,write_if_held,expire_waiting,expire_rows,claimant,claim_written,moved_on,answer_applied,answer_superseded,answered,supersede_proposals,close_superseded,unasked_reruns,@unasked_limit,get @ 9f41261fa90b
\* SOURCE: apps/fermix_core/lib/fermix_core/jobs/scheduler.ex#@max_heal_runs,@heal_lease_s,start_link,run_now,init,handle_call,handle_info,start_heal_run,adopt_heal_runs,adopt_heal_run,claim_heal_run,start_claimed_heal,expire_waiting_heals,claim_opts,expire_job,disable_job,recover_rerun_asks,recover_rerun_ask,run_since_stamp,ask_rerun,settle_recovered_rerun,manual_run,manual_run_job,claim_manual_run,adopted_heal,heal_run_ids,count_heal_run_end,ask_unless_late,leave_rerun,too_late?,note_pass,at_capacity?,active_run_count @ 8a34c76b819e
\* SOURCE: apps/fermix_core/lib/fermix_core/jobs/heal_answer.ex#apply_change,leave,waiting,answerable,write @ bf4282c66847
\* SOURCE: apps/fermix_core/lib/fermix_core/jobs/heal_card.ex#answer_card,answer @ 605da680b958
\* SOURCE: apps/fermix_core/lib/fermix_core/jobs/registry.ex#heal_write,check_run_now,run_now_refused? @ d1f2706df3c8
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/repo.ex#call,job_heals_call,heal_job_write,heal_job_write_tx,heal_job_write_fenced,heal_job_write_in_tx,update_scheduled_job_fields_row,supersede_moved,settle_job_run_in_tx,periodic_opts,expire_scheduled_job_row,disable_scheduled_job_row,release_settled_job,list_job_runs,fetch_job_runs @ 23dab0702caf
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/repo/cues_sql.ex#with_immediate_transaction,run_in_transaction,settle_transaction,rollback @ 00cfe9f0fbf1
\* SOURCE: apps/fermix_core/lib/fermix_core/jobs/runner_supervisor.ex @ 6a21dfe6cfad
\* SOURCE: apps/fermix_core/lib/fermix_core/application.ex#daemon_children @ 4031dbfa9b3d
\* SOURCE: apps/fermix_core/lib/fermix_core/delivery/channel_send.ex#with_timeout,monitored_call @ 9b4373bc42be
\* SOURCE: apps/fermix_core/lib/fermix_core/jobs/heal_diagnosis.ex#@watchdog_ms,watchdog_ms,supervise_loop,await_loop,kill_loop @ a8f4e8d57d6e
\* SOURCE: apps/fermix_core/lib/fermix_core/jobs/heal_decision.ex#job_version,@version_fields @ 4db0aedf00f0
\* SOURCE: apps/fermix_core/lib/fermix_core/timeouts.ex#repo_call,@repo_call_ms,@repo_call_here_ms @ a3ca5dcbd713

EXTENDS Naturals, FiniteSets, TLC

CONSTANTS
    MaxTokens,        \* lease tokens a claim can write (a claim takes the
                      \* lowest no process holds and the row does not carry)
    MaxAnswers,       \* the owner's answers on the card, in all
    Decisions,        \* what a diagnosis can decide: a subset of
                      \* {"rerun", "propose"}
    MaxFailedRuns,    \* failed runs of the job a settle hands the heals
    MaxOkRuns,        \* ok runs of the job
    OwnerEdits,       \* owner writes that move the job's definition (0 or 1)
    MaxAttempts,      \* the send's attempt cap (the code's @max_attempts, 20)
    Crashes,          \* how many times each kind of crash below may happen
    \* Environment switches: what may happen.
    HealRunsCanDie,   \* a heal run dies between two of its steps
    SchedulerCanCrash,\* the Scheduler alone dies and restarts
    ClaimsCanTimeOut, \* a Scheduler's claim runs past its bound and lands
                      \* with no heal run started
    SendsCanFail,     \* a send is refused (retryably or not) or lands with
                      \* its answer lost
    UnsentEndsRecur,  \* a heal run ends before its send, any number of
                      \* times: a step that returns {:error, _}, or one that
                      \* raises or exits (the run dies), that recurs
    RecoveryCanBeLate,\* the Scheduler's recovery of a concluded rerun runs
                      \* past the run freshness window from its stamp (the
                      \* engine was away; a wait for a run slot is not
                      \* late, however long)
    SchedulerMovesJob,\* once, a write outside the owner's path clears
                      \* `enabled`, a field of the digest, with no supersede:
                      \* the Scheduler's own expiry or disable of the job, or
                      \* the settle of a one-off with no next run
    \* Mechanism switches: TRUE is the code.
    TokenGuard,       \* every write a heal run makes under its lease is
                      \* WHERE id, lease_token and state = 'diagnosing'
                      \* (write_if_held/4, bind_card/5, claimant/4); FALSE:
                      \* by id alone. Both conjuncts at once: see the README
    StopsOnLostLease, \* a write refused :lease_lost ends the run before its
                      \* send (prepare/1's and prepare_send/2's `with`);
                      \* FALSE: the run goes on, to its read before the send
    Adopts,           \* start_heal_run/2 adopts the live heal runs under the
                      \* RunnerSupervisor before it looks at its slot
                      \* (adopt_heal_runs/1)
    OneSlot,          \* the claim is made only while the slot holds no heal
                      \* run (@max_heal_runs 1); FALSE: whatever it holds
    ReclaimsExpiredLease, \* the claim takes a diagnosing heal whose lease
                      \* ran out (claim/3's second disjunct)
    RerunOnceHead,    \* rerun_once/1 asks only for a heal on its first
                      \* conclusion whose rerun the claim read unstamped;
                      \* FALSE: for any heal that decided a rerun (both of
                      \* the head's tests at once)
    StampWithWatching,\* the concluding write stamps rerun_at in the UPDATE
                      \* that moves the heal to watching (next/2); FALSE:
                      \* never stamped
    RefusalOnlyFromWatching, \* a refused rerun moves the heal to waiting
                      \* only while it is watching on its first conclusion
                      \* (rerun_outcome/4's CASE); FALSE: whatever its state
    AnswerGuarded,    \* the answer's write needs the heal still
                      \* @answerable (claimant/4, answered/5)
    ApplyFencedOnDigest, \* an apply writes the job only while its digest
                      \* is the proposal's, compared by value
                      \* (heal_job_write_fenced/5)
    ExpiresWaiting,   \* a heal waiting or watching seven days closes
                      \* expired (expire_waiting/2)
    CountsUnsentEnds, \* an end before the send is an attempt that did not
                      \* deliver, counted and dead at the cap or a day on as
                      \* a failed send is (unsent/2, attempt_failed/3);
                      \* FALSE: it writes nothing (HEAL-3)
    RecoversRerunAsk, \* on a heal run's DOWN and every reconcile pass the
                      \* Scheduler asks for a concluded rerun whose outcome
                      \* was never recorded (recover_rerun_asks/2); FALSE:
                      \* nothing does (HEAL-1)
    LeavesLiveHealAlone, \* the recovery leaves alone the heal of a heal
                      \* run it tracks, once it has adopted the live ones;
                      \* FALSE: it acts whatever its slot holds
    ReadsRunSinceStamp,\* before it asks, the recovery reads the job's
                      \* latest run and records one created at or after
                      \* rerun_at as started, with no ask
                      \* (run_since_stamp/2); FALSE: it asks regardless
    CountsAbnormalEnds,\* the Scheduler counts a heal run's abnormal end at
                      \* its DOWN as the attempt it was making, under the
                      \* lease it held (count_heal_run_end/4 ->
                      \* HealRun.count_ended_run/3); FALSE: nothing does
    BoundsRecoveredAsk,\* the recovery asks only within the run freshness
                      \* window from the stamp, and past it records
                      \* unanswered (too_late?/3); FALSE: it asks whenever
    ReadsBeforeSend,  \* the heal run reads its heal just before each send
                      \* and sends nothing when the heal is not its own
                      \* (held/1 in send_each/4); FALSE: the send follows
                      \* whatever the read found, as before HEAL-2's fix
    FollowsUp         \* a concluding write that finds the lease lost after
                      \* a confirmed send reads the heal, and one a clean
                      \* run closed healed gets one line (overtaken/4,
                      \* follow_up/4); FALSE: the run ends there, as before
                      \* HEAL-2's fix

ASSUME Decisions \subseteq {"rerun", "propose"} /\ Decisions # {}
ASSUME MaxAttempts >= 1 /\ Crashes >= 1

Tokens == 1..MaxTokens
Answers == 1..MaxAnswers
States == {"none", "open", "diagnosing", "waiting", "watching", "closed"}
Outcomes == {"null", "healed", "still_failing", "skipped", "expired", "superseded"}
RerunAnswers == {"started", "running", "refused", "unanswered"}
DecisionValues == {"undecided", "rerun", "propose"}
\* A heal run's place. "claimed": the Scheduler holds the claim's reply and
\* has not started the process; "ended": the process is gone and its DOWN
\* waits in the Scheduler's mailbox; "none": no process, no DOWN. "read":
\* its read of the heal before the send; "lost": its concluding write found
\* the lease lost, and it reads the heal; "follow": the line that follows a
\* message a clean run overtook is its next send.
Pcs == {"none", "claimed", "prep", "bind", "read", "send", "concl", "lost", "follow",
        "failed_retry", "failed_final", "ask", "record", "ended"}
Alive == {"prep", "bind", "read", "send", "concl", "lost", "follow", "failed_retry",
          "failed_final", "ask", "record"}
SendOutcomes == IF SendsCanFail THEN {"ok", "refused", "lost", "final"} ELSE {"ok"}

VARIABLES
    \* the heal row (job_heals)
    heal,
    \* the job's definition, by the value of its digest (two values, so a
    \* second move puts back the first one's value)
    jobDef,
    \* a run of the job created at or after the heal's stamp (job_runs)
    runSince,
    \* each heal run, by its lease token
    run,
    \* the Scheduler's heal_runs: the heal runs it monitors; where its
    \* recovery of a concluded rerun stands ("idle", "ask", "record"), the
    \* answer it records, and whether that pass came past the run
    \* freshness window from the stamp
    sSlot, rec, recAnswer, recLate,
    \* the owner's answers on the card, and the job's version each read
    aPc, aKind, aDef,
    \* what the owner received of this round's message (saturating at 2),
    \* the rerun requests the Scheduler got and the runs they started, the
    \* answers that landed
    got, asks, rerunRuns, answers,
    \* bounds
    failedRuns, okRuns, edits, deaths, crashes, timeouts, jobMoves,
    \* history, for the rules and the witnesses
    sentClosed,           \* a message landed while its heal was closed
    staleSent,            \* a heal run sent after one of its writes, or its
                          \* read before the send, found its lease lost
    uncheckedSentClosed,  \* ... closed, by a run that made no guarded step
                          \* after its claim (a retried text)
    appliedOffVersion,    \* an apply wrote its change onto a job whose
                          \* digest was not the proposal's
    adopted,              \* a pass adopted a heal run it had not started
    reclaimed,            \* a claim took a diagnosing heal (its lease out)
    recovered,            \* the Scheduler's recovery asked for a rerun
    lateRun,              \* a recovered ask past the window started a run
    overtaken,            \* a confirmed send landed while a clean run had
                          \* closed its heal healed
    corrections,          \* the lines that follow an overtaken message,
                          \* sent or tried (saturating at 2)
    corrected,            \* such a line landed
    uncorrected           \* such a line's one send failed, or the run that
                          \* would send it died first

rowVars == <<heal, jobDef, runSince>>
schedVars == <<sSlot, rec, recAnswer, recLate>>
ansVars == <<aPc, aKind, aDef>>
seenVars == <<got, asks, rerunRuns, answers>>
budgetVars == <<failedRuns, okRuns, edits, deaths, crashes, timeouts, jobMoves>>
lineVars == <<overtaken, corrections, corrected, uncorrected>>
histVars == <<sentClosed, staleSent, uncheckedSentClosed, appliedOffVersion, adopted, reclaimed,
              recovered, lateRun, lineVars>>
vars == <<rowVars, run, schedVars, ansVars, seenVars, budgetVars, histVars>>

HealRec == [state : States, concl : {"first", "verdict"}, decision : DecisionValues,
            token : 0..MaxTokens, leaseOut : BOOLEAN, message : BOOLEAN,
            delivery : {"pending", "delivered", "dead_letter"},
            attempts : 0..MaxAttempts, rerunAt : BOOLEAN,
            rerunOut : {"null"} \cup RerunAnswers,
            answer : {"null", "apply", "leave"}, outcome : Outcomes,
            digest : {0, 1}]
RunRec == [pc : Pcs, abnormal : BOOLEAN, concl : {"first", "verdict"},
           decision : DecisionValues,
           msg : BOOLEAN, rerunAt : BOOLEAN, attempts : 0..MaxAttempts,
           answer : {"null"} \cup RerunAnswers, stale : BOOLEAN, checked : BOOLEAN]

TypeOK ==
    /\ heal \in HealRec /\ jobDef \in {0, 1} /\ runSince \in BOOLEAN
    /\ run \in [Tokens -> RunRec] /\ sSlot \subseteq Tokens
    /\ rec \in {"idle", "ask", "record"} /\ recAnswer \in {"null"} \cup RerunAnswers
    /\ recLate \in BOOLEAN
    /\ aPc \in [Answers -> {"idle", "write", "done"}]
    /\ aKind \in [Answers -> {"apply", "leave"}] /\ aDef \in [Answers -> {0, 1}]
    /\ got \in 0..2 /\ asks \in 0..2 /\ rerunRuns \in 0..2 /\ answers \in 0..2
    /\ failedRuns \in 0..MaxFailedRuns /\ okRuns \in 0..MaxOkRuns
    /\ edits \in 0..OwnerEdits /\ deaths \in 0..Crashes /\ crashes \in 0..Crashes
    /\ timeouts \in 0..Crashes /\ jobMoves \in 0..1
    /\ sentClosed \in BOOLEAN /\ staleSent \in BOOLEAN
    /\ uncheckedSentClosed \in BOOLEAN /\ appliedOffVersion \in BOOLEAN
    /\ adopted \in BOOLEAN /\ reclaimed \in BOOLEAN /\ recovered \in BOOLEAN
    /\ lateRun \in BOOLEAN
    /\ overtaken \in BOOLEAN /\ corrections \in 0..2 /\ corrected \in BOOLEAN
    /\ uncorrected \in BOOLEAN

Min2(n) == IF n > 2 THEN 2 ELSE n

\* The row a failed run's settle inserts (open/5): state open, its first
\* conclusion, its outbox new.
Opened == [state |-> "open", concl |-> "first", decision |-> "undecided",
           token |-> 0, leaseOut |-> FALSE, message |-> FALSE,
           delivery |-> "pending", attempts |-> 0, rerunAt |-> FALSE,
           rerunOut |-> "null", answer |-> "null", outcome |-> "null",
           digest |-> 0]

Gone == [pc |-> "none", abnormal |-> FALSE, concl |-> "first", decision |-> "undecided",
         msg |-> FALSE, rerunAt |-> FALSE, attempts |-> 0, answer |-> "null",
         stale |-> FALSE, checked |-> FALSE]

Init ==
    /\ heal = [Opened EXCEPT !.state = "none"]
    /\ jobDef = 0 /\ runSince = FALSE
    /\ run = [t \in Tokens |-> Gone]
    /\ sSlot = {} /\ rec = "idle" /\ recAnswer = "null" /\ recLate = FALSE
    /\ aPc = [i \in Answers |-> "idle"] /\ aKind = [i \in Answers |-> "apply"]
    /\ aDef = [i \in Answers |-> 0]
    /\ got = 0 /\ asks = 0 /\ rerunRuns = 0 /\ answers = 0
    /\ failedRuns = 0 /\ okRuns = 0 /\ edits = 0
    /\ deaths = 0 /\ crashes = 0 /\ timeouts = 0 /\ jobMoves = 0
    /\ sentClosed = FALSE /\ staleSent = FALSE /\ uncheckedSentClosed = FALSE
    /\ appliedOffVersion = FALSE /\ adopted = FALSE /\ reclaimed = FALSE
    /\ recovered = FALSE /\ lateRun = FALSE
    /\ overtaken = FALSE /\ corrections = 0 /\ corrected = FALSE /\ uncorrected = FALSE

-----------------------------------------------------------------------------
(* Shared definitions                                                      *)

\* The heal run holding token t holds the lease: what write_if_held/4's
\* WHERE reads (lease_token and state = 'diagnosing'; lease_until is not
\* read, so a lease that ran out still holds until another claim).
LeaseHeld(t) == heal.token = t /\ heal.state = "diagnosing"
\* A heal run's write lands (write_if_held/4, job_heals_sql.ex:1271-1282;
\* bind_card/5, :1150-1164; claimant/4, :682-690).
Held(t) == ~TokenGuard \/ LeaseHeld(t)
\* job_heals' CHECK ((state = 'closed') = (outcome IS NOT NULL))
\* (@schema_sql, job_heals_sql.ex:250): an UPDATE that would set a closed
\* heal's state to anything else, outcome left, fails and is rolled back.
RefusedByCheck(s) == heal.state = "closed" /\ s # "closed"
\* @answerable (job_heals_sql.ex:172-173): a waiting proposal on its first
\* conclusion, not answered.
Answerable ==
    /\ heal.state = "waiting" /\ heal.decision = "propose"
    /\ heal.concl = "first" /\ heal.answer = "null"
\* claim/3 (job_heals_sql.ex:1113-1129): an open heal, or a diagnosing one
\* whose lease_until has passed.
Claimable ==
    \/ heal.state = "open"
    \/ ReclaimsExpiredLease /\ heal.state = "diagnosing" /\ heal.leaseOut
Live == {t \in Tokens : run[t].pc \in Alive}
\* The Scheduler is inside the callback that claimed and has not started
\* the run yet.
Pending == \E t \in Tokens : run[t].pc = "claimed"
\* The Scheduler is in no callback: not mid-claim, not mid-recovery. Only
\* then does it serve a call or take a message.
SchedIdle == ~Pending /\ rec = "idle"
\* take_lease/4 (job_heals_sql.ex:1131-1145) writes a fresh random token.
Fresh == CHOOSE t \in Tokens : run[t].pc = "none" /\ t # heal.token
\* outgoing/3 (heal_run.ex:592-604): a proposal on its first conclusion goes
\* as its card; everything else as text.
Card(r) == r.concl = "first" /\ r.decision = "propose"
\* prepare/1 and prepare_send/2 (heal_run.ex:252-268), from
\* handle_continue/2 (:238-245): a heal whose message is stored (a retry)
\* settles nothing and goes to its card's bind, or to the read before its
\* send.
FirstPc(r) == IF ~r.msg THEN "prep" ELSE IF Card(r) THEN "bind" ELSE "read"
\* The run's process ends, normally or (`abnormal`) by a raise, an exit or a
\* kill: the Scheduler that monitors it gets its DOWN; one no Scheduler
\* monitors (a restart dropped the monitor and no pass adopted it yet) is
\* gone, with nobody told.
EndRunAs(t, abnormal) ==
    IF t \in sSlot THEN [run[t] EXCEPT !.pc = "ended", !.abnormal = abnormal] ELSE Gone
EndRun(t) == EndRunAs(t, FALSE)
\* next/2 (job_heals_sql.ex:1205-1221), from the row read in conclude/5's
\* transaction: a verdict closes still failing; a rerun watches; a proposal
\* waits.
NextState ==
    IF heal.concl = "verdict" THEN "closed"
    ELSE IF heal.decision = "rerun" THEN "watching" ELSE "waiting"
\* The concluding write's assignments (delivered or dead letter) with next/2's
\* and held_release/5's: the lease let go, the rerun stamped on a first
\* conclusion that decided one (`heal.rerun_at || now`, :1210-1216).
Concluded(kind) ==
    [heal EXCEPT !.state = NextState,
                 !.outcome = IF heal.concl = "verdict" THEN "still_failing" ELSE @,
                 !.token = 0, !.leaseOut = FALSE, !.delivery = kind,
                 !.rerunAt = @ \/ (StampWithWatching /\ heal.concl = "first"
                                   /\ heal.decision = "rerun")]
Closed(h, o) == [h EXCEPT !.state = "closed", !.outcome = o, !.token = 0, !.leaseOut = FALSE]
\* rerun_once/1's head (heal_run.ex:926), on the run's own copy of the row:
\* its first conclusion, a rerun decided, and no stamp when it was claimed.
RerunOnce(r) ==
    IF RerunOnceHead
       THEN r.concl = "first" /\ r.decision = "rerun" /\ ~r.rerunAt
       ELSE r.decision = "rerun"
\* After a concluding write that landed: the ask, or the run's end.
AfterConclusion(t) == IF RerunOnce(run[t]) THEN [run[t] EXCEPT !.pc = "ask"] ELSE EndRun(t)

\* The heal row after attempt/3's one write for run t's attempt, made by the
\* run itself or by the Scheduler at its abnormal end: unchanged when the
\* lease is gone (or the CHECK refuses).
Counted(t, final) ==
    LET n == run[t].attempts + 1
    IN IF final \/ n >= MaxAttempts
          THEN IF Held(t) /\ ~RefusedByCheck(NextState)
                  THEN [Concluded("dead_letter") EXCEPT !.attempts = n]
                  ELSE heal
          ELSE IF Held(t) /\ ~RefusedByCheck("open")
                  THEN [heal EXCEPT !.state = "open", !.attempts = n,
                                    !.token = 0, !.leaseOut = FALSE]
                  ELSE heal
DeadLetterLands(t, final) ==
    /\ final \/ run[t].attempts + 1 >= MaxAttempts
    /\ Held(t) /\ ~RefusedByCheck(NextState)

\* An attempt that did not deliver (attempt_failed/3, heal_run.ex:1173-1184,
\* -> attempt/3 and retry_later/4, :1264-1283): counted from the row the
\* claim read; dead?/4 with terminal?/1 (:1288-1295) at the cap, at a day
\* old, or for a send's error no wait clears (`final`; an end before the
\* send is never terminal), and then a dead letter (dead_letter/4,
\* :1315-1333: {:dead_letter, ...}, conclude/5 as a delivered send, then
\* rerun_once/1); otherwise {:delivery_failed, ...} (held_release/5,
\* job_heals_sql.ex:521-532): the heal open again, its lease let go.
AttemptFailed(t, final) ==
    /\ heal' = Counted(t, final)
    /\ run' = [run EXCEPT ![t] = IF DeadLetterLands(t, final) THEN AfterConclusion(t)
                                                          ELSE EndRun(t)]

\* What a rerun's "run now" can come back with, beside whether it started a
\* run: started always did; running and refused never do; unanswered may
\* have (a claim that landed after its caller gave up, or a Scheduler that
\* stopped holding it after its claim).
AskAnswer(o, started) ==
    /\ o = "started" => started
    /\ started => o \in {"started", "unanswered"}
\* The Scheduler served a rerun's "run now" (manual_run/3, scheduler.ex:
\* 870-906, job_runs' ManualRun): one more request, and the run it started
\* is created with a created_at at or after the heal's stamp.
ServedAsk(started) ==
    /\ asks' = Min2(asks + 1)
    /\ runSince' = (runSince \/ started)
    /\ rerunRuns' = IF started THEN Min2(rerunRuns + 1) ELSE rerunRuns
\* The one write of a rerun's outcome ({:rerun_outcome, ...},
\* rerun_outcome/4, job_heals_sql.ex:1223-1243): one UPDATE not under the
\* lease, WHERE decision = 'rerun' AND rerun_outcome IS NULL, so it lands
\* once; a refusal moves the heal to waiting only while it is watching on
\* its first conclusion (the CASE).
RecordOutcome(o) ==
    LET moves == o = "refused" /\ (~RefusalOnlyFromWatching
                                   \/ (heal.state = "watching" /\ heal.concl = "first"))
        s == IF moves THEN "waiting" ELSE heal.state
    IN heal' = IF heal.decision = "rerun" /\ heal.rerunOut = "null" /\ ~RefusedByCheck(s)
                  THEN [heal EXCEPT !.rerunOut = o, !.state = s]
                  ELSE heal
\* The record the recovery looks for (:unasked_reruns, unasked_reruns/1,
\* job_heals_sql.ex:1303-1313): watching on its first conclusion, decided
\* rerun, stamped, with no outcome.
Unasked ==
    /\ heal.state = "watching" /\ heal.concl = "first" /\ heal.decision = "rerun"
    /\ heal.rerunAt /\ heal.rerunOut = "null"

-----------------------------------------------------------------------------
(* The settle's disposition: input from job_runs                           *)

\* A failed run of the job that no retry takes settles
\* (Repo.settle_job_run/3 -> settle_job_run_in_tx/3, repo.ex:9003-9015 ->
\* JobHealsSql.settle/5, job_heals_sql.ex:423-436 -> take_failure/5,
\* :926-933, in the settle's one transaction): with no heal not closed one
\* opens (open/5, :1019-1050); a watching heal concludes a second time
\* (verdict/5, :951-979: open again, conclusion 'verdict', its message and
\* outbox new; its decision, stamp and rerun outcome kept); any other joins
\* (join/4, :981-994), which changes nothing modelled of the heal. The
\* settle also releases the job (release_settled_job/2, repo.ex:9088-9113),
\* which for a one-off with no next run clears `enabled`, a move of the
\* job's version that SchedulerWritesJob stands for. Once the heal is
\* closed, a failure opens another heal or is quiet: outside this scene.
FailedRunSettles ==
    /\ failedRuns < MaxFailedRuns /\ heal.state # "closed"
    /\ failedRuns' = failedRuns + 1
    /\ CASE heal.state = "none" ->
              heal' = Opened /\ got' = got
         [] heal.state = "watching" ->
              /\ heal' = [heal EXCEPT !.state = "open", !.concl = "verdict",
                                      !.message = FALSE, !.delivery = "pending",
                                      !.attempts = 0]
              /\ got' = 0
         [] OTHER -> heal' = heal /\ got' = got
    /\ UNCHANGED <<jobDef, runSince, run, schedVars, ansVars, asks, rerunRuns, answers,
                   okRuns, edits, deaths, crashes, timeouts, jobMoves, histVars>>

\* An ok run of the job settles (JobHealsSql.settle/5 -> settle_ok/6,
\* job_heals_sql.ex:838-842 -> close_proven/4, :858-865 -> close_ids/3 ->
\* close_rows/6, :1100-1109, WHERE state <> 'closed'): the heal closes
\* healed whatever state it is in, a diagnosing one included, and its lease
\* is let go. For
\* a one-off with no next run, the same settle's release of the job clears
\* `enabled` (release_settled_job/2, repo.ex:9098), a move of the job's
\* version that SchedulerWritesJob stands for.
OkRunSettles ==
    /\ okRuns < MaxOkRuns /\ heal.state \notin {"none", "closed"}
    /\ okRuns' = okRuns + 1
    /\ heal' = Closed(heal, "healed")
    /\ UNCHANGED <<jobDef, runSince, run, schedVars, ansVars, seenVars, failedRuns,
                   edits, deaths, crashes, timeouts, jobMoves, histVars>>

-----------------------------------------------------------------------------
(* The Scheduler: Jobs.Scheduler                                           *)

\* start_heal_run/2 (scheduler.ex:1286-1294), from a due tick, a reconcile
\* tick, a tick call or a run's DOWN (:307-309, :326-329, :333-347,
\* :375-399): adopt_heal_runs/1 (:1296-1317) monitors every live heal run
\* under the RunnerSupervisor it does not monitor (HealRun.heal_id/1, a
\* Process.info read); then, while the slot holds none (@max_heal_runs 1,
\* :120), claim_heal_run/2 (:1353-1367): {:claim, now, lease_until}, one
\* BEGIN IMMEDIATE (claim/3, take_lease/4, job_heals_sql.ex:1113-1145) that
\* takes an open heal, or a diagnosing one whose lease ran out, under a new
\* token and a lease of @heal_lease_s (300 s). The reply is the row the run
\* starts with (StartRun). A call past its bound (Repo.periodic_opts/2: the
\* Scheduler gets {:error, :repo_timeout}, logs, starts nothing) still runs
\* when the Repo reaches it (Repo.call/2, repo.ex:5394), ahead of anything
\* this Scheduler sends later: folded into this step, as a claim no run
\* holds. Nothing to adopt and nothing claimable leaves every variable as
\* it was: the reconcile timer is always armed, so this step always is.
SchedClaim ==
    /\ SchedIdle
    /\ LET slot == IF Adopts THEN sSlot \cup Live ELSE sSlot
           free == ~OneSlot \/ slot = {}
       IN /\ sSlot' = slot
          /\ adopted' = (adopted \/ slot # sSlot)
          /\ IF free /\ Claimable
                THEN LET t == Fresh
                         copy == [pc |-> "claimed", abnormal |-> FALSE, concl |-> heal.concl,
                                  decision |-> heal.decision, msg |-> heal.message,
                                  rerunAt |-> heal.rerunAt, attempts |-> heal.attempts,
                                  answer |-> "null", stale |-> FALSE, checked |-> FALSE]
                     IN /\ heal' = [heal EXCEPT !.state = "diagnosing", !.token = t,
                                                !.leaseOut = FALSE]
                        /\ reclaimed' = (reclaimed \/ heal.state = "diagnosing")
                        /\ \/ run' = [run EXCEPT ![t] = copy] /\ UNCHANGED timeouts
                           \/ /\ ClaimsCanTimeOut /\ timeouts < Crashes
                              /\ timeouts' = timeouts + 1 /\ UNCHANGED run
                ELSE UNCHANGED <<heal, run, reclaimed, timeouts>>
    /\ UNCHANGED <<jobDef, runSince, rec, recAnswer, recLate, ansVars, seenVars, failedRuns,
                   okRuns, edits, deaths, crashes, jobMoves, sentClosed, staleSent,
                   uncheckedSentClosed, appliedOffVersion, recovered, lateRun, lineVars>>

\* start_claimed_heal/2 (scheduler.ex:1376-1409), in the callback that
\* claimed: RunnerSupervisor.start_run/2, whose child's init/1
\* (heal_run.ex:210-235) publishes its heal id and does no work, then
\* Process.monitor/1. A start that fails leaves the heal claimed, as a run
\* that dies at once does (HealRunDies).
StartRun(t) ==
    /\ run[t].pc = "claimed"
    /\ run' = [run EXCEPT ![t].pc = FirstPc(run[t])]
    /\ sSlot' = sSlot \cup {t}
    /\ UNCHANGED <<rowVars, rec, recAnswer, recLate, ansVars, seenVars, budgetVars, histVars>>

\* The heal run's DOWN (Scheduler.handle_info/2, the clause for a ref in
\* heal_runs, scheduler.ex:362-369): the slot is freed, and first, for an
\* abnormal end, the attempt that run was making is counted
\* (count_heal_run_end/4, :1344-1351, -> HealRun.count_ended_run/3,
\* heal_run.ex:1201-1218): attempt/3's one write, under the lease that run
\* held, from the heal as the Scheduler tracked it (the claimed row, or for
\* an adopted run the row read at adoption, adopted_heal/2, scheduler.ex:
\* 1301-1314), so refused when the run had let go of its lease; a dead letter
\* it writes asks for nothing, and the recovery after it does (Counted).
\* The day's bound is a choice. Its calls of start_heal_run/2 and of
\* recover_rerun_asks/2 after the count are the next SchedClaim and
\* RecoverRead.
SchedDown(t) ==
    /\ SchedIdle /\ t \in sSlot /\ run[t].pc = "ended"
    /\ sSlot' = sSlot \ {t}
    /\ run' = [run EXCEPT ![t] = Gone]
    /\ IF CountsAbnormalEnds /\ run[t].abnormal
          THEN \E dayOld \in BOOLEAN : heal' = Counted(t, dayOld)
          ELSE UNCHANGED heal
    /\ UNCHANGED <<jobDef, runSince, rec, recAnswer, recLate, ansVars, seenVars, budgetVars,
                   histVars>>

\* The Scheduler alone dies, in any callback, and restarts. Its monitors go
\* with it, and DOWNs in its mailbox. The RunnerSupervisor, before it under
\* :rest_for_one (Application.daemon_children/2, application.ex:539-550),
\* keeps its heal runs. A claim it held and had not started is never
\* started, and a recovery it was in stops where it was: an ask it had
\* served stays served. init/1 (scheduler.ex:216-304) claims nothing and
\* recovers nothing; the first start_heal_run/2 after it adopts first, and
\* a recovery runs only just after one.
SchedulerCrash ==
    /\ SchedulerCanCrash /\ crashes < Crashes
    /\ crashes' = crashes + 1
    /\ sSlot' = {} /\ rec' = "idle" /\ recAnswer' = "null" /\ recLate' = FALSE
    /\ run' = [t \in Tokens |-> IF run[t].pc \in {"claimed", "ended"} THEN Gone ELSE run[t]]
    /\ UNCHANGED <<rowVars, ansVars, seenVars, failedRuns, okRuns, edits,
                   deaths, timeouts, jobMoves, histVars>>

\* The clock passes a claim's lease_until, whoever holds it.
LeaseRunsOut ==
    /\ heal.state = "diagnosing" /\ ~heal.leaseOut
    /\ heal' = [heal EXCEPT !.leaseOut = TRUE]
    /\ UNCHANGED <<jobDef, runSince, run, schedVars, ansVars, seenVars, budgetVars, histVars>>

\* expire_waiting_heals/1 (scheduler.ex:1540-1553) in init/1 and every
\* reconcile tick: {:expire_waiting, now}, one BEGIN IMMEDIATE
\* (expire_waiting/2, job_heals_sql.ex:1286-1301, expire_rows/3, :1315-1321,
\* close_rows/6): a heal waiting or watching seven days closes expired.
Expire ==
    /\ ExpiresWaiting /\ heal.state \in {"waiting", "watching"}
    /\ heal' = Closed(heal, "expired")
    /\ UNCHANGED <<jobDef, runSince, run, schedVars, ansVars, seenVars, budgetVars, histVars>>

\* recover_rerun_asks/2 (scheduler.ex:1420-1436), from a heal run's DOWN
\* (:362-369) and every reconcile tick (:333-347), each time just after
\* start_heal_run/2, which has adopted the live heal runs (the adoption
\* here); then {:unasked_reruns} (unasked_reruns/1, job_heals_sql.ex:
\* 1303-1313), and a heal a heal run it tracks holds is left alone (the
\* reject, scheduler.ex:1429). For the heal it acts on, run_since_stamp/2
\* (:1484-1495) reads the job's latest run (Repo.list_job_runs/2,
\* repo.ex:2879-2881, fetch_job_runs/3, :9549-9565): one created at or
\* after rerun_at is recorded as the run that started, with no ask
\* (recover_rerun_ask/3, scheduler.ex:1441-1461); one past the run
\* freshness window from its stamp is recorded unanswered
\* (ask_unless_late/3, :1469-1481, too_late?/3, :782-786, measured to when
\* the Scheduler began the watch it is on, note_pass/2: `late`, a pass
\* after the engine was away); otherwise the ask follows. Folded: the two
\* reads, between which nothing can create a run.
RecoverRead ==
    /\ RecoversRerunAsk /\ SchedIdle /\ Unasked
    /\ LET slot == IF Adopts THEN sSlot \cup Live ELSE sSlot
       IN /\ LeavesLiveHealAlone => slot = {}
          /\ sSlot' = slot
          /\ adopted' = (adopted \/ slot # sSlot)
    /\ \E late \in (IF RecoveryCanBeLate THEN BOOLEAN ELSE {FALSE}) :
         /\ recLate' = late
         /\ CASE ReadsRunSinceStamp /\ runSince -> rec' = "record" /\ recAnswer' = "started"
              [] BoundsRecoveredAsk /\ late -> rec' = "record" /\ recAnswer' = "unanswered"
              [] OTHER -> rec' = "ask" /\ UNCHANGED recAnswer
    /\ UNCHANGED <<rowVars, run, ansVars, seenVars, budgetVars, sentClosed, staleSent,
                   uncheckedSentClosed, appliedOffVersion, reclaimed, recovered, lateRun,
                   lineVars>>

\* ask_rerun/3 (scheduler.ex:1501-1517): the cue rule
\* (Registry.check_run_now/2), then the Scheduler's own manual_run/3, in the
\* same callback. A check that refuses (Registry.run_now_refused?/1,
\* registry.ex:124-126) is folded into the answer "refused", as for the heal
\* run's ask; a check the store could not answer, and a pass with no free
\* run slot (at_capacity?/1, scheduler.ex:1475), leave the heal for the
\* next pass (leave_rerun/3, :1519-1526), as a stutter here.
RecoverAsk ==
    /\ rec = "ask"
    /\ \E o \in RerunAnswers, started \in BOOLEAN :
         /\ AskAnswer(o, started) /\ ServedAsk(started)
         /\ rec' = "record" /\ recAnswer' = o
         /\ lateRun' = (lateRun \/ (started /\ recLate))
    /\ recovered' = TRUE
    /\ UNCHANGED <<heal, jobDef, run, sSlot, recLate, ansVars, got, answers, budgetVars,
                   sentClosed, staleSent, uncheckedSentClosed, appliedOffVersion, adopted,
                   reclaimed, lineVars>>

\* settle_recovered_rerun/4 (scheduler.ex:1528-1537) ->
\* HealRun.settle_rerun/3 (heal_run.ex:955-960): the heal run's own record
\* of what came of a rerun (RecordOutcome), with its trace and log.
RecoverRecord ==
    /\ rec = "record"
    /\ RecordOutcome(recAnswer)
    /\ rec' = "idle" /\ recAnswer' = "null" /\ recLate' = FALSE
    /\ UNCHANGED <<jobDef, runSince, run, sSlot, ansVars, seenVars, budgetVars, histVars>>

-----------------------------------------------------------------------------
(* A heal run: Jobs.HealRun.handle_continue(:run, _)                       *)

\* For a heal whose message is not stored (a first attempt, or a verdict):
\* the guarded writes before the send, each one Repo call (held_write/5 ->
\* write_if_held/4, job_heals_sql.ex:1180-1181, :1271-1282): the inbox
\* ({:put_inbox, ...}, inbox/1, heal_run.ex:281-294), the diagnosis's record
\* for a heal diagnosable?/1 (its first conclusion, no decision yet,
\* :317-320; {:decided, ...} after HealDiagnosis.run/1, diagnose/2 and
\* record/3, :322-331, :453-458), and the message ({:put_message, ...},
\* message/1, :298-305), in prepare/1's `with` (:252-259). Folded into one
\* step: a write refused :lease_lost ends the run with nothing sent and
\* nothing counted wherever it falls among them (unsent/2, :1156-1168), and a
\* run that dies or ends unsent between two leaves what the next claim's
\* run redoes from the row. The decision is drawn from the job read before the diagnosis
\* (diagnose/2, Repo.get_scheduled_job/2), whose digest a proposal keeps
\* (change_job_digest, decided_assignments/1, job_heals_sql.ex:1245-1254).
\* The run waits on the diagnosis, bounded by its 120 s watchdog
\* (HealDiagnosis.watchdog_ms/0, await_loop/2, kill_loop/1).
Prepare(t) ==
    /\ run[t].pc = "prep"
    /\ LET r == run[t]
           diag == r.concl = "first" /\ r.decision = "undecided"
       IN IF Held(t) \/ ~StopsOnLostLease
             THEN \E d \in (IF diag THEN Decisions ELSE {r.decision}) :
                    /\ heal' = IF Held(t)
                                  THEN [heal EXCEPT !.decision = IF diag THEN d ELSE @,
                                                    !.digest = IF diag THEN jobDef ELSE @,
                                                    !.message = TRUE]
                                  ELSE heal
                    /\ UNCHANGED <<jobDef, runSince>>
                    /\ run' = [run EXCEPT ![t].decision = d, ![t].msg = TRUE,
                                          ![t].stale = @ \/ ~LeaseHeld(t),
                                          ![t].checked = TRUE,
                                          ![t].pc = IF Card([r EXCEPT !.decision = d])
                                                       THEN "bind" ELSE "read"]
             ELSE /\ run' = [run EXCEPT ![t] = EndRun(t)]
                  /\ UNCHANGED rowVars
    /\ UNCHANGED <<schedVars, ansVars, seenVars, budgetVars, histVars>>

\* outgoing/3 for a proposal on its first conclusion: card_out/5 ->
\* write_card/2 -> {:bind_card, ...}, one BEGIN IMMEDIATE under the lease
\* (bind_card/5, job_heals_sql.ex:1150-1164): the token a retry carries, or a
\* new one bound the first time; :lease_lost otherwise, which ends the run
\* (prepare_send/2's `with`, heal_run.ex:261-268) with nothing counted.
Bind(t) ==
    /\ run[t].pc = "bind"
    /\ IF Held(t) \/ ~StopsOnLostLease
          THEN run' = [run EXCEPT ![t].pc = "read", ![t].stale = @ \/ ~LeaseHeld(t),
                                  ![t].checked = TRUE]
          ELSE run' = [run EXCEPT ![t] = EndRun(t)]
    /\ UNCHANGED <<rowVars, schedVars, ansVars, seenVars, budgetVars, histVars>>

\* deliver/3 (heal_run.ex:501-508) -> send_each/4 (:561-571): before each
\* send, held/1 (:580-586) reads the heal ({:get, id}, one Repo call) and
\* compares its lease token and state, as write_if_held/4's WHERE does. A
\* heal not this run's (closed by a clean run, or held by a later claim)
\* ends the attempt unsent, with nothing sent, marked, kept or asked for,
\* and nothing counted (unsent/2, :1156-1168, as for a write refused
\* :lease_lost). A retried text makes no write after its claim, so this
\* read is the one guarded step between its claim and its send; it is not
\* a write, so `checked` stays as the run's writes left it. Without
\* ReadsBeforeSend the send follows whatever the read found, as before
\* HEAL-2's fix (`stale` then records what it found). A read the store
\* could not answer is an end before the send (EndsUnsent).
ReadHeal(t) ==
    /\ run[t].pc = "read"
    /\ IF LeaseHeld(t) \/ ~ReadsBeforeSend
          THEN run' = [run EXCEPT ![t].pc = "send", ![t].stale = @ \/ ~LeaseHeld(t)]
          ELSE run' = [run EXCEPT ![t] = EndRun(t)]
    /\ UNCHANGED <<rowVars, schedVars, ansVars, seenVars, budgetVars, histVars>>

\* send_once/3 (heal_run.ex:647-663), from send_each/4 (:561-571): the
\* message at the channel, through ChannelSend.send/5 (text) or
\* Cues.Proposals.send_card/3 (the card), each bounded at 60 s
\* (ChannelSend.with_timeout/2), with its send key and its read just before
\* it. It lands, is refused retryably, is refused for good, or lands with
\* its answer lost (the bound ran out after the channel took it). In the
\* app the row and then the card are two sends, each after its own read,
\* folded here. A send the channel confirmed onto a heal a clean run had
\* closed healed (a close between the read and the channel taking the
\* message, the window the read cannot close) is `overtaken`; one whose
\* answer was lost the run takes for a failed send (SendFailed), and no
\* line can follow it.
Send(t) ==
    /\ run[t].pc = "send"
    /\ \E o \in SendOutcomes :
         LET landed == o \in {"ok", "lost"} IN
         /\ got' = IF landed THEN Min2(got + 1) ELSE got
         /\ sentClosed' = (sentClosed \/ (landed /\ heal.state = "closed"))
         /\ staleSent' = (staleSent \/ (landed /\ run[t].stale))
         /\ uncheckedSentClosed' =
              (uncheckedSentClosed \/ (landed /\ heal.state = "closed" /\ ~run[t].checked))
         /\ overtaken' = (overtaken \/ (o = "ok" /\ heal.outcome = "healed"))
         /\ run' = [run EXCEPT ![t].pc = CASE o = "ok" -> "concl"
                                           [] o = "final" -> "failed_final"
                                           [] OTHER -> "failed_retry"]
    /\ UNCHANGED <<rowVars, schedVars, ansVars, asks, rerunRuns, answers, budgetVars,
                   appliedOffVersion, adopted, reclaimed, recovered, lateRun, corrections,
                   corrected, uncorrected>>

\* delivered/3 (heal_run.ex:695-709): {:delivered, ...}, conclude/5
\* (job_heals_sql.ex:1191-1200), one BEGIN IMMEDIATE that reads the heal and
\* writes next/2's move with the lease let go (held_release/5 ->
\* write_if_held/4). Landed: the history row (its exit caught), then
\* rerun_once/1. Refused :lease_lost: with FollowsUp, the heal is read once
\* more (overtaken/4, heal_run.ex:737-750, ReadAfterLost) and what the read
\* found is logged (log_unmarked/3, :758-789); without it the run ends
\* there, as before HEAL-2's fix. Refused by the CHECK (only with TokenGuard
\* off, by id alone): the run ends here. In the code a mark refused any
\* other way than a lost lease is followed by the same read, which is not
\* modelled (the header); with the guard on no step reaches that refusal.
Conclude(t) ==
    /\ run[t].pc = "concl"
    /\ CASE Held(t) /\ ~RefusedByCheck(NextState) ->
              /\ heal' = Concluded("delivered")
              /\ run' = [run EXCEPT ![t] = AfterConclusion(t)]
         [] ~Held(t) /\ FollowsUp ->
              /\ run' = [run EXCEPT ![t].pc = "lost"]
              /\ UNCHANGED heal
         [] OTHER ->
              /\ run' = [run EXCEPT ![t] = EndRun(t)]
              /\ UNCHANGED heal
    /\ UNCHANGED <<jobDef, runSince, schedVars, ansVars, seenVars, budgetVars, histVars>>

\* overtaken/4 (heal_run.ex:737-750), the one place that decides what
\* follows a confirmed send the run could not conclude: here the concluding
\* write found the lease lost (in the app also card_stopped/4, :518-529,
\* once the row went out, folded), so the heal is read ({:get, id}). One
\* found closed, whatever its outcome, keeps the message's history row
\* first (sent_text/2, record_history/3: no heal write, not modelled); one
\* a clean run closed healed then goes on to its line; one a later claim
\* holds gets nothing from this run, whose own mark writes the row. With it,
\* recovered_line/3 (:847-852) reads the message's facts ({:message_facts,
\* id}): folded, since the closed row never changes again
\* (ClosedRowStays). A closed heal is never claimed again (claim/3), so no
\* later run follows this one for it.
ReadAfterLost(t) ==
    /\ run[t].pc = "lost"
    /\ run' = [run EXCEPT ![t] = IF heal.state = "closed" /\ heal.outcome = "healed"
                                    THEN [run[t] EXCEPT !.pc = "follow"]
                                    ELSE EndRun(t)]
    /\ UNCHANGED <<rowVars, schedVars, ansVars, seenVars, budgetVars, histVars>>

\* follow_up/4 -> send_follow_up/4 (heal_run.ex:834-845, :861-877): the
\* line (HealMessage.recovered/4) through the same send_once/3, to the
\* inbox the heal holds, under its own key (job_heal:<id>:recovered), one
\* attempt and no ladder: the ladder's counters are the closed heal's, so
\* nothing is written to the heal, and a line that could not be sent is
\* logged and traced, nothing more. In the app a card that went out is
\* told it ended first (card_ended/3, :819-827): no heal write.
FollowUp(t) ==
    /\ run[t].pc = "follow"
    /\ \E landed \in (IF SendsCanFail THEN BOOLEAN ELSE {TRUE}) :
         /\ corrections' = Min2(corrections + 1)
         /\ corrected' = (corrected \/ landed)
         /\ uncorrected' = (uncorrected \/ ~landed)
    /\ run' = [run EXCEPT ![t] = EndRun(t)]
    /\ UNCHANGED <<rowVars, schedVars, ansVars, seenVars, budgetVars, sentClosed, staleSent,
                   uncheckedSentClosed, appliedOffVersion, adopted, reclaimed, recovered,
                   lateRun, overtaken>>

\* A failed send (deliver/3, heal_run.ex:501-508 -> attempt_failed/3): an
\* error no wait clears and a day-old message are folded into "final".
SendFailed(t) ==
    /\ run[t].pc \in {"failed_retry", "failed_final"}
    /\ AttemptFailed(t, run[t].pc = "failed_final")
    /\ UNCHANGED <<jobDef, runSince, schedVars, ansVars, seenVars, budgetVars, histVars>>

\* rerun_once/1 -> start_rerun/1 (heal_run.ex:926-934, :968-973):
\* Registry.check_run_now/2 (a read), then Scheduler.run_now/3 to the
\* Scheduler registered under its name now, waited 5 s (ask_rerun/1,
\* :981-985), and the Scheduler serving it (manual_run/3, scheduler.ex:
\* 870-906) in a callback of its own. What came back is read by
\* rerun_outcome/2 (heal_run.ex:1017-1075); which one is job_runs'. A check
\* that stops the ask is folded into the answer "refused".
AskRerun(t) ==
    /\ run[t].pc = "ask" /\ SchedIdle
    /\ \E o \in RerunAnswers, started \in BOOLEAN :
         /\ AskAnswer(o, started) /\ ServedAsk(started)
         /\ run' = [run EXCEPT ![t].pc = "record", ![t].answer = o]
    /\ UNCHANGED <<heal, jobDef, schedVars, ansVars, got, answers, budgetVars, histVars>>

\* settle_rerun/3 (heal_run.ex:955-960) -> record_rerun/4 (:1096-1107): the
\* one write of the outcome (RecordOutcome). The run then ends.
RecordRerun(t) ==
    /\ run[t].pc = "record"
    /\ RecordOutcome(run[t].answer)
    /\ run' = [run EXCEPT ![t] = EndRun(t)]
    /\ UNCHANGED <<jobDef, runSince, schedVars, ansVars, seenVars, budgetVars, histVars>>

\* The heal run ends before its send on an error a step returns (a store
\* read in message_facts, the job, its runs, the card's bind, the read of
\* the heal before the send), which prepare/1 or prepare_send/2
\* (heal_run.ex:252-268), or deliver/3 (:501-508), hands to unsent/2
\* (:1156-1168). With CountsUnsentEnds it is an attempt that did not deliver
\* (attempt_failed/3, AttemptFailed), under the lease, its day's bound
\* either way; the lost lease, the concluded card and the removed job,
\* which count nothing, are refusals Prepare and Bind already end on (a
\* removed job is not modelled). Without it, nothing is written, as before
\* HEAL-3's fix. With UnsentEndsRecur this happens any number of times, as
\* a failure that recurs does.
EndsUnsent(t) ==
    /\ UnsentEndsRecur /\ run[t].pc \in {"prep", "bind", "read"}
    /\ IF CountsUnsentEnds
          THEN \E dayOld \in BOOLEAN : AttemptFailed(t, dayOld)
          ELSE /\ run' = [run EXCEPT ![t] = EndRun(t)]
               /\ UNCHANGED heal
    /\ UNCHANGED <<jobDef, runSince, schedVars, ansVars, seenVars, budgetVars, histVars>>

\* The heal run ends before its send abnormally, and again at every claim:
\* a step that raises, or exits (a call past its bound, a call to a process
\* that is gone). The Scheduler that monitors it counts that end at its DOWN
\* (SchedDown, with CountsAbnormalEnds). Unbounded, as a cause that recurs.
DiesUnsent(t) ==
    /\ UnsentEndsRecur /\ run[t].pc \in {"prep", "bind", "read"}
    /\ run' = [run EXCEPT ![t] = EndRunAs(t, TRUE)]
    /\ UNCHANGED <<rowVars, schedVars, ansVars, seenVars, budgetVars, histVars>>

\* The heal run dies between two of its steps, once, an abnormal end the
\* Scheduler that monitors it counts at its DOWN (SchedDown): a raise; a
\* Repo call past its 5 s bound (job_heals_call/2 passes no on_timeout, so
\* the call exits the run, while the write it sent still lands, ahead of
\* anything the Scheduler sends after the DOWN: folded into the write
\* landing first); a restart of the RunnerSupervisor or of a child before
\* it under :rest_for_one, or the daemon's end. A restart or the daemon's
\* end stops the Scheduler too, before its heal runs, so no Scheduler counts
\* those: that is this step with SchedulerCrash, which drops the DOWN. The
\* :shutdown such a stop ends a heal run with would count nothing either
\* (count_heal_run_end/4, scheduler.ex:1344-1351). A run that dies after
\* its message was overtaken and before its line leaves that message
\* uncorrected: nothing sends the line for it.
HealRunDies(t) ==
    /\ HealRunsCanDie /\ deaths < Crashes /\ run[t].pc \in Alive
    /\ deaths' = deaths + 1
    /\ run' = [run EXCEPT ![t] = EndRunAs(t, TRUE)]
    /\ uncorrected' = (uncorrected \/ (overtaken /\ run[t].pc \in {"concl", "lost", "follow"}))
    /\ UNCHANGED <<rowVars, schedVars, ansVars, seenVars, failedRuns, okRuns,
                   edits, crashes, timeouts, jobMoves, sentClosed, staleSent,
                   uncheckedSentClosed, appliedOffVersion, adopted, reclaimed, recovered,
                   lateRun, overtaken, corrections, corrected>>

\* A write of the job outside the owner's path that clears `enabled`, a
\* field of the digest (HealDecision.job_version/1): the Scheduler's own
\* expiry or disable (expire_job/3, disable_job/4, scheduler.ex:940-972 ->
\* Repo.expire_scheduled_job_row/3, disable_scheduled_job_row/4, one guarded
\* UPDATE each), or the settle of a one-off with no next run
\* (release_settled_job/2, repo.ex:9098, in every settle's transaction). It
\* supersedes no proposal and marks no heal: only the apply's digest
\* compare sees it, at any moment, between an answer's read and its write
\* included.
SchedulerWritesJob ==
    /\ SchedulerMovesJob /\ jobMoves < 1
    /\ jobMoves' = jobMoves + 1 /\ jobDef' = 1 - jobDef
    /\ UNCHANGED <<heal, runSince, run, schedVars, ansVars, seenVars, failedRuns, okRuns,
                   edits, deaths, crashes, timeouts, histVars>>

-----------------------------------------------------------------------------
(* The owner                                                               *)

\* An owner's edit, pause or resume that moves the job's definition
\* (Repo.update_scheduled_job_fields_row/3, repo.ex:9274-9287, one BEGIN
\* IMMEDIATE): the job's waiting proposal closes superseded in the same
\* transaction (supersede_moved/3, :9305-9309 -> supersede_proposals/3,
\* job_heals_sql.ex:751-759, WHERE @answerable). The mark it leaves on a
\* diagnosing heal is job_runs'. The edit moves the digest's value.
OwnerEdit ==
    /\ edits < OwnerEdits
    /\ edits' = edits + 1 /\ jobDef' = 1 - jobDef
    /\ heal' = IF Answerable THEN Closed(heal, "superseded") ELSE heal
    /\ UNCHANGED <<runSince, run, schedVars, ansVars, seenVars, failedRuns, okRuns,
                   deaths, crashes, timeouts, jobMoves, histVars>>

\* The owner answers the card they received (HealCard.answer_card/4 ->
\* answer/4, heal_card.ex:324-361, in a task the gateway starts):
\* HealAnswer.apply_change/4 or leave/3 (heal_answer.ex:74-113) first read
\* (waiting/2 and answerable/2, :117-187: the heal waiting on its first
\* conclusion with no answer, its job, and for an apply the change's
\* checks), and stop there with the owner told why.
AnswerRead(i, k) ==
    /\ aPc[i] = "idle" /\ got > 0
    /\ aPc' = [aPc EXCEPT ![i] = IF Answerable THEN "write" ELSE "done"]
    /\ aKind' = [aKind EXCEPT ![i] = k]
    /\ aDef' = [aDef EXCEPT ![i] = jobDef]
    /\ UNCHANGED <<rowVars, run, schedVars, seenVars, budgetVars, histVars>>

\* Then its one write. An apply: write/6 (heal_answer.ex:268-291) ->
\* Registry.heal_write/5 -> Repo.heal_job_write/5 under {:answer, _}, one
\* BEGIN IMMEDIATE (heal_job_write_tx/5, repo.ex:9315-9322): claimant/4
\* needs the heal still @answerable; heal_job_write_fenced/5 (:9332-9336)
\* compares the job's digest with the proposal's; then the job written with
\* the heal moved to watching (heal_job_write_in_tx/5 -> answer_applied/3),
\* or nothing written to the job and the heal closed superseded
\* (moved_on/3 -> answer_superseded/3). A leave: {:leave, ...} (answered/5,
\* job_heals_sql.ex:785-803, WHERE @answerable): closed skipped.
AnswerWrite(i) ==
    /\ aPc[i] = "write"
    /\ aPc' = [aPc EXCEPT ![i] = "done"]
    /\ LET may == ~AnswerGuarded \/ Answerable
           apply == aKind[i] = "apply"
           superseded == apply /\ ApplyFencedOnDigest /\ jobDef # heal.digest
           s == IF apply /\ ~superseded THEN "watching" ELSE "closed"
       IN IF may /\ ~RefusedByCheck(s)
             THEN /\ heal' = IF s = "watching"
                                THEN [heal EXCEPT !.state = "watching", !.answer = "apply"]
                                ELSE [Closed(heal, IF apply THEN "superseded" ELSE "skipped")
                                         EXCEPT !.answer = aKind[i]]
                  /\ answers' = Min2(answers + 1)
                  /\ appliedOffVersion' =
                       (appliedOffVersion \/ (s = "watching" /\ jobDef # heal.digest))
                  /\ jobDef' = IF s = "watching" THEN 1 - jobDef ELSE jobDef
             ELSE UNCHANGED <<heal, answers, appliedOffVersion, jobDef>>
    /\ UNCHANGED <<runSince, run, schedVars, aKind, aDef, got, asks, rerunRuns, budgetVars,
                   sentClosed, staleSent, uncheckedSentClosed, adopted, reclaimed, recovered,
                   lateRun, lineVars>>

-----------------------------------------------------------------------------

\* Nothing runs, the Scheduler is in no recovery, and the heal is closed or
\* never opened. The reconcile timer is always armed, so SchedClaim is
\* always a next step and no state is a deadlock: a wedge shows as a broken
\* liveness rule.
Done ==
    /\ \A t \in Tokens : run[t].pc = "none"
    /\ \A i \in Answers : aPc[i] # "write"
    /\ rec = "idle"
    /\ heal.state \in {"none", "closed"}

Terminated == Done /\ UNCHANGED vars

RunStep(t) ==
    \/ Prepare(t) \/ Bind(t) \/ ReadHeal(t) \/ Send(t) \/ Conclude(t) \/ SendFailed(t)
    \/ ReadAfterLost(t) \/ FollowUp(t) \/ AskRerun(t) \/ RecordRerun(t)

SchedStep == SchedClaim \/ \E t \in Tokens : StartRun(t) \/ SchedDown(t)

RecoverStep == RecoverRead \/ RecoverAsk \/ RecoverRecord

Next ==
    \/ FailedRunSettles \/ OkRunSettles \/ OwnerEdit
    \/ \E i \in Answers, k \in {"apply", "leave"} : AnswerRead(i, k)
    \/ \E i \in Answers : AnswerWrite(i)
    \/ SchedStep \/ RecoverStep \/ SchedulerCrash \/ LeaseRunsOut \/ Expire
    \/ SchedulerWritesJob
    \/ \E t \in Tokens : RunStep(t) \/ HealRunDies(t) \/ EndsUnsent(t) \/ DiesUnsent(t)
    \/ Terminated

\* Fairness only on what Fermix drives: a heal run's next step, the
\* Scheduler's callbacks and its own timers (the reconcile tick that claims,
\* recovers and expires), and the clock reaching a deadline it set. A run's steps
\* end within their own bounds: the diagnosis within its 120 s watchdog
\* (HealDiagnosis), a send, the line's included, returning within its 60 s
\* (ChannelSend.with_timeout/2, whatever it did at the channel), "run now"
\* within its 5 s, each Repo call within its 5 s or with the run's exit.
\* None on the job's runs, the owner, a send's landing, or a crash.
Fairness ==
    /\ \A t \in Tokens : WF_vars(RunStep(t))
    /\ WF_vars(SchedStep)
    /\ WF_vars(RecoverStep)
    /\ WF_vars(LeaseRunsOut)
    /\ WF_vars(Expire)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* PROPERTIES *)

\* "every write the heal run makes after it holds that lease
\* ({:error, :lease_lost} otherwise)" (JobHealsSql): a write under a lost
\* lease changes nothing. In the engine the lease is lost to a close, so:
\* a closed heal's row never changes again, but for its rerun outcome
\* (rerun_outcome/4, not under the lease, by design).
ClosedRowStays ==
    [][heal.state = "closed" => [heal' EXCEPT !.rerunOut = heal.rerunOut] = heal]_vars

\* "one at a time in the engine" (HealRun); "A heal run that survived a
\* Scheduler restart is adopted, not doubled" (Scheduler): no two heal runs
\* of the heal are alive at once.
OneLiveHealRun == Cardinality(Live) <= 1

\* The same claim's other half, and HEAL-2's first: the run that found its
\* lease lost, by a write refused or by its read of the heal before a send
\* ("Each send ... follows a read of the heal: ... a heal found closed, or
\* held by a later claim, gets no send", HealRun), stops, and sends nothing
\* after it. No send follows a read that found the heal closed.
LostLeaseSendsNothing == ~staleSent

\* "a rerun's one run ... once per heal" (HealRun): the rerun requests of a
\* heal start at most one run. The requests themselves are not bounded at
\* one: an ask whose outcome was never recorded and that started no run
\* leaves exactly the record of one never made, so the recovery asks again
\* (Witness_AskedTwice); the run each ask could start is what is bounded.
RerunStartedAtMostOnce == rerunRuns <= 1

\* "A heal the job's own run moved meanwhile stays where it is"
\* (JobHealsSql, the rerun outcome): a heal concluding a second time is
\* never left waiting on the owner, so its verdict is told.
VerdictNeverWaits == heal.concl = "verdict" => heal.state # "waiting"

\* "A waiting proposal on its first conclusion is answered once"
\* (JobHealsSql).
AnsweredOnce == answers <= 1

\* "an apply writes the job ... while the job is still that version, and
\* otherwise closes it superseded and writes nothing to the job"
\* (JobHealsSql): an apply never lands onto a version other than the
\* proposal's, by the digest's value.
ApplyOnProposalVersion == ~appliedOffVersion

\* "unless the stamp is further back than the run freshness window, the
\* bound its due runs and retries have: that one is recorded unanswered"
\* (Scheduler): no rerun the recovery asks for past that window starts a run.
RecoveredRerunInWindow == ~lateRun

\* HEAL-2's second rule: "A send that went out and that the run then cannot
\* conclude ... The heal is read once more ... and one a clean run closed
\* healed then gets one line after it" (HealRun). A failure message
\* the run saw go out (its send confirmed) after a clean run closed its heal
\* is followed by the correction, unless that line's one send fails or the
\* run dies before it, after which nothing sends it. The scene has a job's
\* heal only; the rule is the same for a provider's, a plugin's and a job's
\* about a tool that never worked, whose lines differ only in their words
\* (HealMessage.recovered/4; README).
OvertakenIsCorrected == overtaken ~> (corrected \/ uncorrected)

\* "exactly one follow-up per heal": one line per heal, however its runs
\* end and are claimed again.
CorrectedOnce == corrections <= 1

\* "A heal run that dies leaves its lease to run out, and a later pass
\* claims the heal again" (HealRun): a heal left diagnosing under a token no
\* live run holds is claimed again, or closed.
Stranded(t) ==
    /\ heal.state = "diagnosing" /\ heal.token = t
    /\ run[t].pc \notin Alive \cup {"claimed"}
StrandedIsClaimedAgain ==
    \A t \in Tokens : Stranded(t) ~> ~(heal.state = "diagnosing" /\ heal.token = t)

\* "A heal waiting on the owner, or watching a job that never runs again
\* ..., closes after the same seven days" (JobHealsSql): every heal that
\* opens closes.
HealEventuallyCloses == (heal.state # "none") ~> (heal.state = "closed")

\* "The Scheduler finds those heals ... otherwise it asks for the rerun as
\* the heal run does" (Scheduler): a rerun whose concluding write landed
\* (the heal watching on its first conclusion, decided rerun; the message
\* said "Fermix has asked for it to run again now") is asked for, or what
\* came of it is recorded, unless the job's own run settled the heal first
\* (closed it healed, or concluded it a second time), after which no rerun
\* is wanted. Stated on the conclusion, not on the stamp. Checked with the
\* expiry off: the model has no clock to put the recovery's pass, a minute
\* after the run's end, before seven days, and an expiry would satisfy the
\* rule with no ask at all.
ConcludedRerunIsAsked ==
    (heal.state = "watching" /\ heal.concl = "first" /\ heal.decision = "rerun")
        ~> (\/ asks > 0 \/ heal.rerunOut # "null"
            \/ heal.outcome = "healed" \/ heal.concl = "verdict")

\* "A run that ends before its send ... is an attempt that did not deliver,
\* counted and decided the same way, so one that recurs ends at the 20th
\* attempt or a day on as a dead letter" (HealRun): every heal is told.
\* Each of its messages is delivered or dead-lettered (a dead letter
\* concludes the heal as a delivered send does), unless a clean run healed
\* it first.
HealIsTold ==
    (heal.state # "none") ~> (heal.delivery # "pending" \/ heal.outcome = "healed")

\* Every run ends, every answer lands or is refused, and the heal ends
\* closed (or never opened), for good.
EventuallyDone == <>[]Done

\* Witnesses: each defined as "the scenario never happens".
Witness_AdoptedSurvivor == ~adopted
Witness_CloseUnderLiveRun == ~(heal.state = "closed" /\ Live # {})
Witness_LeaseOutUnderLiveRun == ~(heal.leaseOut /\ \E t \in Live : heal.token = t)
Witness_VerdictConcluded == heal.outcome # "still_failing"
Witness_AnswerMeetsMovedHeal == ~(\E i \in Answers : aPc[i] = "write" /\ ~Answerable)
Witness_StrandedReclaimed == ~reclaimed
Witness_SentTwice == got < 2
Witness_RetrySendsClosed == ~uncheckedSentClosed
\* The window no read can close (HEAL-2): a clean run closes the heal after
\* the run's read found it its own, and the message lands on the closed heal.
Witness_SendLandsOnClosedHeal == ~sentClosed
\* The line that follows an overtaken message lands.
Witness_Corrected == ~corrected
\* The Scheduler's recovery asked for a rerun no heal run asked for.
Witness_RecoveredAsk == ~recovered
\* A heal's rerun was asked for twice: the second ask after one that
\* started no run and whose outcome was never recorded.
Witness_AskedTwice == asks < 2
\* An answer read the proposal on its own version, and the job moved before
\* the answer's write while the proposal still waits: the claimant passes,
\* and only the digest compare can refuse.
Witness_VersionMovesUnderAnswer ==
    ~(\E i \in Answers : /\ aPc[i] = "write" /\ Answerable
                         /\ aDef[i] = heal.digest /\ jobDef # heal.digest)

=============================================================================
