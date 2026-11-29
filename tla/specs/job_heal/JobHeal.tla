------------------------------ MODULE JobHeal ------------------------------
(***************************************************************************)
(* One scheduled job's heal (M106 Auto Heal), from the failed run that     *)
(* opens it to its close: the Scheduler's one heal slot and its claim      *)
(* under a lease, the heal run that records the decision and the message, *)
(* the send, the mark of delivery that concludes the heal, a rerun asked   *)
(* for through "run now" and what came of it, waiting and watching, a      *)
(* later run's verdict, the owner's answer on the card, and expiry.        *)
(*                                                                         *)
(* The scene: one job, one heal row, a heal run per claim and at most one *)
(* alive while the code's mechanisms hold, the Scheduler (one slot,        *)
(* adoption of a surviving heal run after its own restart), the job's      *)
(* settled runs as input, one owner edit, the Scheduler's own write of    *)
(* the job, the owner's answers, two delivery attempts, and one crash of   *)
(* each kind.                                                              *)
(*                                                                         *)
(* Owners and what each sees:                                              *)
(*  - the heal row (`job_heals`, behind Memory.Repo: every write is one    *)
(*    Repo call, so one step): heal;                                       *)
(*  - the job row's definition, by the value of its digest: jobDef (a     *)
(*    proposal's own digest is a column of the heal row);                  *)
(*  - each heal run (Jobs.HealRun, under Jobs.RunnerSupervisor), named by *)
(*    its lease token: run[t], whose fields are the row its claim read     *)
(*    (state.heal) and its own place;                                      *)
(*  - the Scheduler (Jobs.Scheduler): sSlot, its heal_runs monitors;       *)
(*  - the owner: the answers on the card (aPc, aKind, and aDef, the job's *)
(*    version each answer read) and what reached them (got);               *)
(*  - what the Scheduler is asked for: asks, the rerun requests.           *)
(*                                                                         *)
(* What it takes from job_runs: the settle's disposition (a failed run     *)
(* opens, joins or concludes the heal; an ok run closes it), which arrives *)
(* at any time as input, and the answers a "run now" can give, which it    *)
(* hands a rerun to and takes back as started, running, refused or         *)
(* unanswered. job_runs keeps the heal run's guarded write of the job and  *)
(* the owner's-write mark (its checks 73 to 76) and the Scheduler's own    *)
(* writes of a job (77 to 80). What it gives job_runs: at most one rerun   *)
(* request per heal (RerunAskedAtMostOnce).                                *)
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
(*  - the history row (record_history/3, after the delivered mark, its     *)
(*    exit caught), traces, the app's card announcements: no heal write;   *)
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
(*    proven for a heal alone in the engine.                               *)
(*                                                                         *)
(* One step = one Repo call (a statement or a BEGIN IMMEDIATE), one send   *)
(* at the channel, one Scheduler callback's work on its own state, the     *)
(* start of a heal run, a death, or the clock passing a deadline. Folded:  *)
(* a heal run's guarded writes before its send are one step (Prepare),     *)
(* since a refused one ends the run wherever it falls; the answer's reads  *)
(* before its write are one step, since the write checks again.            *)
(***************************************************************************)

\* SOURCE: apps/fermix_core/lib/fermix_core/jobs/heal_run.ex @ 00d796041b7b
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/repo/job_heals_sql.ex#@answerable,@schema_sql,settle,settle_ok,close_proven,close_ids,close_rows,take_failure,not_closed,verdict,join,open_or_quiet,open,subject,open_for,query_open_for,proves?,handle,claim,take_lease,bind_card,write_card,held_write,held_release,conclude,next,rerun_outcome,decided_assignments,card_message,write_if_held,expire_waiting,expire_rows,claimant,claim_written,moved_on,answer_applied,answer_superseded,answered,supersede_proposals,close_superseded @ 5ac0ef9a42be
\* SOURCE: apps/fermix_core/lib/fermix_core/jobs/scheduler.ex#@max_heal_runs,@heal_lease_s,start_link,run_now,init,handle_call,handle_info,start_heal_run,adopt_heal_runs,adopt_heal_run,claim_heal_run,start_claimed_heal,expire_waiting_heals,claim_opts,expire_job,disable_job @ 15d15d241adf
\* SOURCE: apps/fermix_core/lib/fermix_core/jobs/heal_answer.ex#apply_change,leave,waiting,answerable,write @ bf4282c66847
\* SOURCE: apps/fermix_core/lib/fermix_core/jobs/heal_card.ex#answer_card,answer @ 605da680b958
\* SOURCE: apps/fermix_core/lib/fermix_core/jobs/registry.ex#heal_write,check_run_now @ e443512babd3
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/repo.ex#call,job_heals_call,heal_job_write,heal_job_write_tx,heal_job_write_fenced,heal_job_write_in_tx,update_scheduled_job_fields_row,supersede_moved,settle_job_run_in_tx,periodic_opts,expire_scheduled_job_row,disable_scheduled_job_row,release_settled_job @ 0dc1b57077da
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/repo/cues_sql.ex#with_immediate_transaction,run_in_transaction,settle_transaction,rollback @ 00cfe9f0fbf1
\* SOURCE: apps/fermix_core/lib/fermix_core/jobs/runner_supervisor.ex @ 6a21dfe6cfad
\* SOURCE: apps/fermix_core/lib/fermix_core/application.ex#daemon_children @ 6f9bea89153f
\* SOURCE: apps/fermix_core/lib/fermix_core/delivery/channel_send.ex#with_timeout,monitored_call @ 9b4373bc42be
\* SOURCE: apps/fermix_core/lib/fermix_core/jobs/heal_diagnosis.ex#@watchdog_ms,watchdog_ms,supervise_loop,await_loop,kill_loop @ a8f4e8d57d6e
\* SOURCE: apps/fermix_core/lib/fermix_core/jobs/heal_decision.ex#job_version,@version_fields @ 4db0aedf00f0
\* SOURCE: apps/fermix_core/lib/fermix_core/timeouts.ex#repo_call,@repo_call_ms @ df2e159232de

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
    UnsentEndsRecur,  \* a heal run ends before its send, nothing written,
                      \* any number of times (a read's {:error, _} or a raise
                      \* that recurs)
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
                      \* send (handle_continue/2's `with`, deliver/3's);
                      \* FALSE: the run goes on to send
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
    ExpiresWaiting    \* a heal waiting or watching seven days closes
                      \* expired (expire_waiting/2)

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
\* waits in the Scheduler's mailbox; "none": no process, no DOWN.
Pcs == {"none", "claimed", "prep", "bind", "send", "concl", "failed_retry",
        "failed_final", "ask", "await", "record", "ended"}
Alive == {"prep", "bind", "send", "concl", "failed_retry", "failed_final",
          "ask", "await", "record"}
SendOutcomes == IF SendsCanFail THEN {"ok", "refused", "lost", "final"} ELSE {"ok"}

VARIABLES
    \* the heal row (job_heals)
    heal,
    \* the job's definition, by the value of its digest (two values, so a
    \* second move puts back the first one's value)
    jobDef,
    \* each heal run, by its lease token
    run,
    \* the Scheduler's heal_runs: the heal runs it monitors
    sSlot,
    \* the owner's answers on the card, and the job's version each read
    aPc, aKind, aDef,
    \* what the owner received of this round's message (saturating at 2),
    \* the rerun requests the Scheduler got, the answers that landed
    got, asks, answers,
    \* bounds
    failedRuns, okRuns, edits, deaths, crashes, timeouts, jobMoves,
    \* history, for the rules and the witnesses
    sentClosed,           \* a message landed while its heal was closed
    staleSent,            \* a heal run sent after one of its writes found
                          \* its lease lost
    uncheckedSentClosed,  \* ... closed, by a run that made no guarded step
                          \* after its claim (a retried text)
    appliedOffVersion,    \* an apply wrote its change onto a job whose
                          \* digest was not the proposal's
    adopted,              \* a pass adopted a heal run it had not started
    reclaimed             \* a claim took a diagnosing heal (its lease out)

rowVars == <<heal, jobDef>>
schedVars == <<sSlot>>
ansVars == <<aPc, aKind, aDef>>
seenVars == <<got, asks, answers>>
budgetVars == <<failedRuns, okRuns, edits, deaths, crashes, timeouts, jobMoves>>
histVars == <<sentClosed, staleSent, uncheckedSentClosed, appliedOffVersion, adopted, reclaimed>>
vars == <<rowVars, run, schedVars, ansVars, seenVars, budgetVars, histVars>>

HealRec == [state : States, concl : {"first", "verdict"}, decision : DecisionValues,
            token : 0..MaxTokens, leaseOut : BOOLEAN, message : BOOLEAN,
            delivery : {"pending", "delivered", "dead_letter"},
            attempts : 0..MaxAttempts, rerunAt : BOOLEAN,
            rerunOut : {"null"} \cup RerunAnswers,
            answer : {"null", "apply", "leave"}, outcome : Outcomes,
            digest : {0, 1}]
RunRec == [pc : Pcs, concl : {"first", "verdict"}, decision : DecisionValues,
           msg : BOOLEAN, rerunAt : BOOLEAN, attempts : 0..MaxAttempts,
           answer : {"null"} \cup RerunAnswers, stale : BOOLEAN, checked : BOOLEAN]

TypeOK ==
    /\ heal \in HealRec /\ jobDef \in {0, 1}
    /\ run \in [Tokens -> RunRec] /\ sSlot \subseteq Tokens
    /\ aPc \in [Answers -> {"idle", "write", "done"}]
    /\ aKind \in [Answers -> {"apply", "leave"}] /\ aDef \in [Answers -> {0, 1}]
    /\ got \in 0..2 /\ asks \in 0..2 /\ answers \in 0..2
    /\ failedRuns \in 0..MaxFailedRuns /\ okRuns \in 0..MaxOkRuns
    /\ edits \in 0..OwnerEdits /\ deaths \in 0..Crashes /\ crashes \in 0..Crashes
    /\ timeouts \in 0..Crashes /\ jobMoves \in 0..1
    /\ sentClosed \in BOOLEAN /\ staleSent \in BOOLEAN
    /\ uncheckedSentClosed \in BOOLEAN /\ appliedOffVersion \in BOOLEAN
    /\ adopted \in BOOLEAN /\ reclaimed \in BOOLEAN

Min2(n) == IF n > 2 THEN 2 ELSE n

\* The row a failed run's settle inserts (open/5): state open, its first
\* conclusion, its outbox new.
Opened == [state |-> "open", concl |-> "first", decision |-> "undecided",
           token |-> 0, leaseOut |-> FALSE, message |-> FALSE,
           delivery |-> "pending", attempts |-> 0, rerunAt |-> FALSE,
           rerunOut |-> "null", answer |-> "null", outcome |-> "null",
           digest |-> 0]

Gone == [pc |-> "none", concl |-> "first", decision |-> "undecided",
         msg |-> FALSE, rerunAt |-> FALSE, attempts |-> 0, answer |-> "null",
         stale |-> FALSE, checked |-> FALSE]

Init ==
    /\ heal = [Opened EXCEPT !.state = "none"]
    /\ jobDef = 0
    /\ run = [t \in Tokens |-> Gone]
    /\ sSlot = {}
    /\ aPc = [i \in Answers |-> "idle"] /\ aKind = [i \in Answers |-> "apply"]
    /\ aDef = [i \in Answers |-> 0]
    /\ got = 0 /\ asks = 0 /\ answers = 0
    /\ failedRuns = 0 /\ okRuns = 0 /\ edits = 0
    /\ deaths = 0 /\ crashes = 0 /\ timeouts = 0 /\ jobMoves = 0
    /\ sentClosed = FALSE /\ staleSent = FALSE /\ uncheckedSentClosed = FALSE
    /\ appliedOffVersion = FALSE /\ adopted = FALSE /\ reclaimed = FALSE

-----------------------------------------------------------------------------
(* Shared definitions                                                      *)

\* The heal run holding token t holds the lease: what write_if_held/4's
\* WHERE reads (lease_token and state = 'diagnosing'; lease_until is not
\* read, so a lease that ran out still holds until another claim).
LeaseHeld(t) == heal.token = t /\ heal.state = "diagnosing"
\* A heal run's write lands (write_if_held/4, job_heals_sql.ex:1263-1274;
\* bind_card/5, :1142-1156; claimant/4, :674-682).
Held(t) == ~TokenGuard \/ LeaseHeld(t)
\* job_heals' CHECK ((state = 'closed') = (outcome IS NOT NULL))
\* (@schema_sql, job_heals_sql.ex:247): an UPDATE that would set a closed
\* heal's state to anything else, outcome left, fails and is rolled back.
RefusedByCheck(s) == heal.state = "closed" /\ s # "closed"
\* @answerable (job_heals_sql.ex:169-170): a waiting proposal on its first
\* conclusion, not answered.
Answerable ==
    /\ heal.state = "waiting" /\ heal.decision = "propose"
    /\ heal.concl = "first" /\ heal.answer = "null"
\* claim/3 (job_heals_sql.ex:1105-1121): an open heal, or a diagnosing one
\* whose lease_until has passed.
Claimable ==
    \/ heal.state = "open"
    \/ ReclaimsExpiredLease /\ heal.state = "diagnosing" /\ heal.leaseOut
Live == {t \in Tokens : run[t].pc \in Alive}
\* The Scheduler is inside the callback that claimed and has not started
\* the run yet.
Pending == \E t \in Tokens : run[t].pc = "claimed"
\* take_lease/4 (job_heals_sql.ex:1123-1137) writes a fresh random token.
Fresh == CHOOSE t \in Tokens : run[t].pc = "none" /\ t # heal.token
\* outgoing/3 (heal_run.ex:442-454): a proposal on its first conclusion goes
\* as its card; everything else as text.
Card(r) == r.concl = "first" /\ r.decision = "propose"
\* handle_continue/2 (heal_run.ex:193-203): a heal whose message is stored
\* (a retry) settles nothing and goes to its send.
FirstPc(r) == IF ~r.msg THEN "prep" ELSE IF Card(r) THEN "bind" ELSE "send"
\* The run's process ends: the Scheduler that monitors it gets its DOWN; one
\* no Scheduler monitors (a restart dropped the monitor and no pass adopted
\* it yet) is gone, with nobody told.
EndRun(t) == IF t \in sSlot THEN [run[t] EXCEPT !.pc = "ended"] ELSE Gone
\* next/2 (job_heals_sql.ex:1197-1213), from the row read in conclude/5's
\* transaction: a verdict closes still failing; a rerun watches; a proposal
\* waits.
NextState ==
    IF heal.concl = "verdict" THEN "closed"
    ELSE IF heal.decision = "rerun" THEN "watching" ELSE "waiting"
\* The concluding write's assignments (delivered or dead letter) with next/2's
\* and held_release/5's: the lease let go, the rerun stamped on a first
\* conclusion that decided one (`heal.rerun_at || now`, :1202-1208).
Concluded(kind) ==
    [heal EXCEPT !.state = NextState,
                 !.outcome = IF heal.concl = "verdict" THEN "still_failing" ELSE @,
                 !.token = 0, !.leaseOut = FALSE, !.delivery = kind,
                 !.rerunAt = @ \/ (StampWithWatching /\ heal.concl = "first"
                                   /\ heal.decision = "rerun")]
Closed(h, o) == [h EXCEPT !.state = "closed", !.outcome = o, !.token = 0, !.leaseOut = FALSE]
\* rerun_once/1's head (heal_run.ex:603), on the run's own copy of the row:
\* its first conclusion, a rerun decided, and no stamp when it was claimed.
RerunOnce(r) ==
    IF RerunOnceHead
       THEN r.concl = "first" /\ r.decision = "rerun" /\ ~r.rerunAt
       ELSE r.decision = "rerun"
\* After a concluding write that landed: the ask, or the run's end.
AfterConclusion(t) == IF RerunOnce(run[t]) THEN [run[t] EXCEPT !.pc = "ask"] ELSE EndRun(t)

-----------------------------------------------------------------------------
(* The settle's disposition: input from job_runs                           *)

\* A failed run of the job that no retry takes settles
\* (Repo.settle_job_run/3 -> settle_job_run_in_tx/3, repo.ex:9003-9015 ->
\* JobHealsSql.settle/5, job_heals_sql.ex:420-433 -> take_failure/5,
\* :918-925, in the settle's one transaction): with no heal not closed one
\* opens (open/5, :1011-1042); a watching heal concludes a second time
\* (verdict/5, :943-971: open again, conclusion 'verdict', its message and
\* outbox new; its decision, stamp and rerun outcome kept); any other joins
\* (join/4, :973-986), which changes nothing modelled of the heal. The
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
    /\ UNCHANGED <<jobDef, run, schedVars, ansVars, asks, answers, okRuns,
                   edits, deaths, crashes, timeouts, jobMoves, histVars>>

\* An ok run of the job settles (JobHealsSql.settle/5 -> settle_ok/6,
\* :830-834 -> close_proven/4, :850-857 -> close_ids/3 -> close_rows/6,
\* :1092-1101, WHERE state <> 'closed'): the heal closes healed whatever
\* state it is in, a diagnosing one included, and its lease is let go. For
\* a one-off with no next run, the same settle's release of the job clears
\* `enabled` (release_settled_job/2, repo.ex:9098), a move of the job's
\* version that SchedulerWritesJob stands for.
OkRunSettles ==
    /\ okRuns < MaxOkRuns /\ heal.state \notin {"none", "closed"}
    /\ okRuns' = okRuns + 1
    /\ heal' = Closed(heal, "healed")
    /\ UNCHANGED <<jobDef, run, schedVars, ansVars, seenVars, failedRuns,
                   edits, deaths, crashes, timeouts, jobMoves, histVars>>

-----------------------------------------------------------------------------
(* The Scheduler: Jobs.Scheduler                                           *)

\* start_heal_run/2 (scheduler.ex:1236-1244), from a due tick, a reconcile
\* tick, a tick call or a run's DOWN (:276-278, :295-298, :302-315,
\* :343-367): adopt_heal_runs/1 (:1246-1267) monitors every live heal run
\* under the RunnerSupervisor it does not monitor (HealRun.heal_id/1, a
\* Process.info read); then, while the slot holds none (@max_heal_runs 1,
\* :96), claim_heal_run/2 (:1269-1283): {:claim, now, lease_until}, one
\* BEGIN IMMEDIATE (claim/3, take_lease/4, job_heals_sql.ex:1105-1137) that
\* takes an open heal, or a diagnosing one whose lease ran out, under a new
\* token and a lease of @heal_lease_s (300 s). The reply is the row the run
\* starts with (StartRun). A call past its bound (Repo.periodic_opts/2: the
\* Scheduler gets {:error, :repo_timeout}, logs, starts nothing) still runs
\* when the Repo reaches it (Repo.call/2, repo.ex:5394), ahead of anything
\* this Scheduler sends later: folded into this step, as a claim no run
\* holds. Nothing to adopt and nothing claimable leaves every variable as
\* it was: the reconcile timer is always armed, so this step always is.
SchedClaim ==
    /\ ~Pending
    /\ LET slot == IF Adopts THEN sSlot \cup Live ELSE sSlot
           free == ~OneSlot \/ slot = {}
       IN /\ sSlot' = slot
          /\ adopted' = (adopted \/ slot # sSlot)
          /\ IF free /\ Claimable
                THEN LET t == Fresh
                         copy == [pc |-> "claimed", concl |-> heal.concl,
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
    /\ UNCHANGED <<jobDef, ansVars, seenVars, failedRuns, okRuns, edits,
                   deaths, crashes, jobMoves, sentClosed, staleSent, uncheckedSentClosed,
                   appliedOffVersion>>

\* start_claimed_heal/2 (scheduler.ex:1292-1324), in the callback that
\* claimed: RunnerSupervisor.start_run/2, whose child's init/1
\* (heal_run.ex:166-190) publishes its heal id and does no work, then
\* Process.monitor/1. A start that fails leaves the heal claimed, as a run
\* that dies at once does (HealRunDies).
StartRun(t) ==
    /\ run[t].pc = "claimed"
    /\ run' = [run EXCEPT ![t].pc = FirstPc(run[t])]
    /\ sSlot' = sSlot \cup {t}
    /\ UNCHANGED <<rowVars, ansVars, seenVars, budgetVars, histVars>>

\* The heal run's DOWN (Scheduler.handle_info/2, the clause for a ref in
\* heal_runs, scheduler.ex:327-337): the slot is freed; its call of
\* start_heal_run/2 is the next SchedClaim.
SchedDown(t) ==
    /\ ~Pending /\ t \in sSlot /\ run[t].pc = "ended"
    /\ sSlot' = sSlot \ {t}
    /\ run' = [run EXCEPT ![t] = Gone]
    /\ UNCHANGED <<rowVars, ansVars, seenVars, budgetVars, histVars>>

\* The Scheduler alone dies, in any callback, and restarts. Its monitors go
\* with it, and DOWNs in its mailbox. The RunnerSupervisor, before it under
\* :rest_for_one (Application.daemon_children/2, application.ex:535-544),
\* keeps its heal runs. A claim it held and had not started is never
\* started. init/1 (scheduler.ex:190-273) claims nothing; the first
\* start_heal_run/2 after it adopts first.
SchedulerCrash ==
    /\ SchedulerCanCrash /\ crashes < Crashes
    /\ crashes' = crashes + 1
    /\ sSlot' = {}
    /\ run' = [t \in Tokens |-> IF run[t].pc \in {"claimed", "ended"} THEN Gone ELSE run[t]]
    /\ UNCHANGED <<rowVars, ansVars, seenVars, failedRuns, okRuns, edits,
                   deaths, timeouts, jobMoves, histVars>>

\* The clock passes a claim's lease_until, whoever holds it.
LeaseRunsOut ==
    /\ heal.state = "diagnosing" /\ ~heal.leaseOut
    /\ heal' = [heal EXCEPT !.leaseOut = TRUE]
    /\ UNCHANGED <<jobDef, run, schedVars, ansVars, seenVars, budgetVars, histVars>>

\* expire_waiting_heals/1 (scheduler.ex:1327-1340) in init/1 and every
\* reconcile tick: {:expire_waiting, now}, one BEGIN IMMEDIATE
\* (expire_waiting/2, expire_rows/3, close_rows/6, job_heals_sql.ex:
\* 1278-1301): a heal waiting or watching seven days closes expired.
Expire ==
    /\ ExpiresWaiting /\ heal.state \in {"waiting", "watching"}
    /\ heal' = Closed(heal, "expired")
    /\ UNCHANGED <<jobDef, run, schedVars, ansVars, seenVars, budgetVars, histVars>>

-----------------------------------------------------------------------------
(* A heal run: Jobs.HealRun.handle_continue(:run, _)                       *)

\* For a heal whose message is not stored (a first attempt, or a verdict):
\* the guarded writes before the send, each one Repo call (held_write/5 ->
\* write_if_held/4, job_heals_sql.ex:1172-1173, :1263-1274): the inbox
\* ({:put_inbox, ...}, inbox/1, heal_run.ex:216-226), the diagnosis's record
\* for a heal diagnosable?/1 (its first conclusion, no decision yet,
\* :249-252; {:decided, ...} after HealDiagnosis.run/1, diagnose/2 and
\* record/3, :254-263, :384-389), and the message ({:put_message, ...},
\* message/1, :230-237). Folded into one step: a write refused :lease_lost
\* ends the run with nothing sent wherever it falls among them, and a run
\* that dies between two leaves what the next claim's run redoes from the
\* row. The decision is drawn from the job read before the diagnosis
\* (diagnose/2, Repo.get_scheduled_job/2), whose digest a proposal keeps
\* (change_job_digest, decided_assignments/1, job_heals_sql.ex:1237-1246).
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
                    /\ UNCHANGED jobDef
                    /\ run' = [run EXCEPT ![t].decision = d, ![t].msg = TRUE,
                                          ![t].stale = @ \/ ~LeaseHeld(t),
                                          ![t].checked = TRUE,
                                          ![t].pc = IF Card([r EXCEPT !.decision = d])
                                                       THEN "bind" ELSE "send"]
             ELSE /\ run' = [run EXCEPT ![t] = EndRun(t)]
                  /\ UNCHANGED rowVars
    /\ UNCHANGED <<schedVars, ansVars, seenVars, budgetVars, histVars>>

\* outgoing/3 for a proposal on its first conclusion: card_out/5 ->
\* write_card/2 -> {:bind_card, ...}, one BEGIN IMMEDIATE under the lease
\* (bind_card/5, job_heals_sql.ex:1142-1156): the token a retry carries, or a
\* new one bound the first time; :lease_lost otherwise, which ends the run
\* (deliver/3's `with`, heal_run.ex:427-436).
Bind(t) ==
    /\ run[t].pc = "bind"
    /\ IF Held(t) \/ ~StopsOnLostLease
          THEN run' = [run EXCEPT ![t].pc = "send", ![t].stale = @ \/ ~LeaseHeld(t),
                                  ![t].checked = TRUE]
          ELSE run' = [run EXCEPT ![t] = EndRun(t)]
    /\ UNCHANGED <<rowVars, schedVars, ansVars, seenVars, budgetVars, histVars>>

\* send_once/3 (heal_run.ex:498-527): the message at the channel, through
\* ChannelSend.send/5 (text) or Cues.Proposals.send_card/3 (the card), each
\* bounded at 60 s (ChannelSend.with_timeout/2), with its send key and no
\* write before it. It lands, is refused retryably, is refused for good, or
\* lands with its answer lost (the bound ran out after the channel took
\* it). In the app the row and then the card are two sends, folded here.
Send(t) ==
    /\ run[t].pc = "send"
    /\ \E o \in SendOutcomes :
         LET landed == o \in {"ok", "lost"} IN
         /\ got' = IF landed THEN Min2(got + 1) ELSE got
         /\ sentClosed' = (sentClosed \/ (landed /\ heal.state = "closed"))
         /\ staleSent' = (staleSent \/ (landed /\ run[t].stale))
         /\ uncheckedSentClosed' =
              (uncheckedSentClosed \/ (landed /\ heal.state = "closed" /\ ~run[t].checked))
         /\ run' = [run EXCEPT ![t].pc = CASE o = "ok" -> "concl"
                                           [] o = "final" -> "failed_final"
                                           [] OTHER -> "failed_retry"]
    /\ UNCHANGED <<rowVars, schedVars, ansVars, asks, answers, budgetVars,
                   appliedOffVersion, adopted, reclaimed>>

\* delivered/3 (heal_run.ex:548-562): {:delivered, ...}, conclude/5
\* (job_heals_sql.ex:1183-1192), one BEGIN IMMEDIATE that reads the heal and
\* writes next/2's move with the lease let go (held_release/5 ->
\* write_if_held/4). Landed: the history row (its exit caught), then
\* rerun_once/1. Refused (:lease_lost, or the CHECK): logged, and the run
\* ends.
Conclude(t) ==
    /\ run[t].pc = "concl"
    /\ IF Held(t) /\ ~RefusedByCheck(NextState)
          THEN /\ heal' = Concluded("delivered")
               /\ run' = [run EXCEPT ![t] = AfterConclusion(t)]
          ELSE /\ run' = [run EXCEPT ![t] = EndRun(t)]
               /\ UNCHANGED heal
    /\ UNCHANGED <<jobDef, schedVars, ansVars, seenVars, budgetVars, histVars>>

\* send_failed/3 (heal_run.ex:777-793): the attempt counted from the row the
\* claim read; dead?/4 (:797-800): an error no wait clears, the attempt cap,
\* or a day-old message makes a dead letter (dead_letter/4, :820-843:
\* {:dead_letter, ...}, conclude/5 as a delivered send, then rerun_once/1);
\* otherwise {:delivery_failed, ...} (held_release/5, :518-529): the heal
\* open again, its lease let go. The day's bound is folded into "final".
SendFailed(t) ==
    /\ run[t].pc \in {"failed_retry", "failed_final"}
    /\ LET n == run[t].attempts + 1
           dead == run[t].pc = "failed_final" \/ n >= MaxAttempts
       IN IF dead
             THEN IF Held(t) /\ ~RefusedByCheck(NextState)
                     THEN /\ heal' = [Concluded("dead_letter") EXCEPT !.attempts = n]
                          /\ run' = [run EXCEPT ![t] = AfterConclusion(t)]
                     ELSE /\ run' = [run EXCEPT ![t] = EndRun(t)]
                          /\ UNCHANGED heal
             ELSE /\ heal' = IF Held(t) /\ ~RefusedByCheck("open")
                                THEN [heal EXCEPT !.state = "open", !.attempts = n,
                                                  !.token = 0, !.leaseOut = FALSE]
                                ELSE heal
                  /\ run' = [run EXCEPT ![t] = EndRun(t)]
    /\ UNCHANGED <<jobDef, schedVars, ansVars, seenVars, budgetVars, histVars>>

\* rerun_once/1 -> start_rerun/1 (heal_run.ex:603-623): Registry.check_run_now/2
\* (a read), then Scheduler.run_now/3 to the Scheduler registered under its
\* name now, waited 5 s (ask_rerun/1, :631-635). What the Scheduler is asked.
\* A check that stops the ask is folded into the answer "refused".
AskRerun(t) ==
    /\ run[t].pc = "ask"
    /\ asks' = Min2(asks + 1)
    /\ run' = [run EXCEPT ![t].pc = "await"]
    /\ UNCHANGED <<rowVars, schedVars, ansVars, got, answers, budgetVars, histVars>>

\* What came back, read by rerun_outcome/2 (heal_run.ex:661-711): started,
\* running, refused (only what proves no run comes) or unanswered. Which one
\* is job_runs' (manual_run/3, scheduler.ex:842-878).
RerunAnswered(t) ==
    /\ run[t].pc = "await"
    /\ \E o \in RerunAnswers : run' = [run EXCEPT ![t].pc = "record", ![t].answer = o]
    /\ UNCHANGED <<rowVars, schedVars, ansVars, seenVars, budgetVars, histVars>>

\* record_rerun/2 (heal_run.ex:732-743): {:rerun_outcome, ...}
\* (rerun_outcome/4, job_heals_sql.ex:1215-1235), one UPDATE not under the
\* lease, WHERE decision = 'rerun' AND rerun_outcome IS NULL; a refusal
\* moves the heal to waiting only while it is watching on its first
\* conclusion (the CASE). The run then ends.
RecordRerun(t) ==
    /\ run[t].pc = "record"
    /\ LET o == run[t].answer
           moves == o = "refused" /\ (~RefusalOnlyFromWatching
                                      \/ (heal.state = "watching" /\ heal.concl = "first"))
           s == IF moves THEN "waiting" ELSE heal.state
       IN heal' = IF heal.decision = "rerun" /\ heal.rerunOut = "null" /\ ~RefusedByCheck(s)
                     THEN [heal EXCEPT !.rerunOut = o, !.state = s]
                     ELSE heal
    /\ run' = [run EXCEPT ![t] = EndRun(t)]
    /\ UNCHANGED <<jobDef, schedVars, ansVars, seenVars, budgetVars, histVars>>

\* The heal run ends before its send with nothing written: a read before
\* it returns {:error, _} (message_facts, the job, its runs, the card's
\* bind), and handle_continue/2's `with` goes to log_unsent/2
\* (heal_run.ex:193-203, :857-866), "a later pass tries again once its
\* lease runs out"; or a raise. Nothing counts it: delivery_attempts, the
\* attempt cap and the day bound are read and written only after a failed
\* send (send_failed/3, dead?/4, :777-800), and the claim counts nothing.
\* With UnsentEndsRecur this happens any number of times, as a failure
\* that recurs does.
EndsUnsent(t) ==
    /\ UnsentEndsRecur /\ run[t].pc \in {"prep", "bind"}
    /\ run' = [run EXCEPT ![t] = EndRun(t)]
    /\ UNCHANGED <<rowVars, schedVars, ansVars, seenVars, budgetVars, histVars>>

\* The heal run dies between two of its steps: a raise; a Repo call past its
\* 5 s bound (job_heals_call/2 passes no on_timeout, so the call exits the
\* run, while the write it sent still lands, ahead of anything the
\* Scheduler sends after the DOWN: folded into the write landing first); a
\* restart of the RunnerSupervisor or of a child before it under
\* :rest_for_one, or the daemon's end.
HealRunDies(t) ==
    /\ HealRunsCanDie /\ deaths < Crashes /\ run[t].pc \in Alive
    /\ deaths' = deaths + 1
    /\ run' = [run EXCEPT ![t] = EndRun(t)]
    /\ UNCHANGED <<rowVars, schedVars, ansVars, seenVars, failedRuns, okRuns,
                   edits, crashes, timeouts, jobMoves, histVars>>

\* A write of the job outside the owner's path that clears `enabled`, a
\* field of the digest (HealDecision.job_version/1): the Scheduler's own
\* expiry or disable (expire_job/3, disable_job/4, scheduler.ex:890-922 ->
\* Repo.expire_scheduled_job_row/3, disable_scheduled_job_row/4, one guarded
\* UPDATE each), or the settle of a one-off with no next run
\* (release_settled_job/2, repo.ex:9098, in every settle's transaction). It
\* supersedes no proposal and marks no heal: only the apply's digest
\* compare sees it, at any moment, between an answer's read and its write
\* included.
SchedulerWritesJob ==
    /\ SchedulerMovesJob /\ jobMoves < 1
    /\ jobMoves' = jobMoves + 1 /\ jobDef' = 1 - jobDef
    /\ UNCHANGED <<heal, run, schedVars, ansVars, seenVars, failedRuns, okRuns,
                   edits, deaths, crashes, timeouts, histVars>>

-----------------------------------------------------------------------------
(* The owner                                                               *)

\* An owner's edit, pause or resume that moves the job's definition
\* (Repo.update_scheduled_job_fields_row/3, repo.ex:9274-9287, one BEGIN
\* IMMEDIATE): the job's waiting proposal closes superseded in the same
\* transaction (supersede_moved/3, :9305-9309 -> supersede_proposals/3,
\* job_heals_sql.ex:743-751, WHERE @answerable). The mark it leaves on a
\* diagnosing heal is job_runs'. The edit moves the digest's value.
OwnerEdit ==
    /\ edits < OwnerEdits
    /\ edits' = edits + 1 /\ jobDef' = 1 - jobDef
    /\ heal' = IF Answerable THEN Closed(heal, "superseded") ELSE heal
    /\ UNCHANGED <<run, schedVars, ansVars, seenVars, failedRuns, okRuns,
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
\* job_heals_sql.ex:777-795, WHERE @answerable): closed skipped.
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
    /\ UNCHANGED <<run, schedVars, aKind, aDef, got, asks, budgetVars, sentClosed,
                   staleSent, uncheckedSentClosed, adopted, reclaimed>>

-----------------------------------------------------------------------------

\* Nothing runs and the heal is closed or never opened. The reconcile timer
\* is always armed, so SchedClaim is always a next step and no state is a
\* deadlock: a wedge shows as a broken liveness rule.
Done ==
    /\ \A t \in Tokens : run[t].pc = "none"
    /\ \A i \in Answers : aPc[i] # "write"
    /\ heal.state \in {"none", "closed"}

Terminated == Done /\ UNCHANGED vars

RunStep(t) ==
    \/ Prepare(t) \/ Bind(t) \/ Send(t) \/ Conclude(t) \/ SendFailed(t)
    \/ AskRerun(t) \/ RerunAnswered(t) \/ RecordRerun(t)

SchedStep == SchedClaim \/ \E t \in Tokens : StartRun(t) \/ SchedDown(t)

Next ==
    \/ FailedRunSettles \/ OkRunSettles \/ OwnerEdit
    \/ \E i \in Answers, k \in {"apply", "leave"} : AnswerRead(i, k)
    \/ \E i \in Answers : AnswerWrite(i)
    \/ SchedStep \/ SchedulerCrash \/ LeaseRunsOut \/ Expire \/ SchedulerWritesJob
    \/ \E t \in Tokens : RunStep(t) \/ HealRunDies(t) \/ EndsUnsent(t)
    \/ Terminated

\* Fairness only on what Fermix drives: a heal run's next step, the
\* Scheduler's callbacks and its own timers (the reconcile tick that claims
\* and expires), and the clock reaching a deadline it set. A run's steps
\* end within their own bounds: the diagnosis within its 120 s watchdog
\* (HealDiagnosis), a send returning within its 60 s
\* (ChannelSend.with_timeout/2, whatever it did at the channel), "run now"
\* within its 5 s, each Repo call within its 5 s or with the run's exit.
\* None on the job's runs, the owner, a send's landing, or a crash.
Fairness ==
    /\ \A t \in Tokens : WF_vars(RunStep(t))
    /\ WF_vars(SchedStep)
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

\* The same claim's other half: the run whose write was refused for a lost
\* lease stops, and sends nothing after it.
LostLeaseSendsNothing == ~staleSent

\* "a rerun's one run ... once per heal" (HealRun): the Scheduler is asked
\* for a heal's rerun at most once.
RerunAskedAtMostOnce == asks <= 1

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

\* Proposed rule: a closed heal sends no message.
ClosedHealSendsNothing == ~sentClosed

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

\* Proposed rule: a rerun whose concluding write landed (the heal watching
\* on its first conclusion, decided rerun; the message said "Fermix has
\* asked for it to run again now") is asked for, or what came of it is
\* recorded. Stated on the conclusion, not on the stamp.
ConcludedRerunIsAsked ==
    (heal.state = "watching" /\ heal.concl = "first" /\ heal.decision = "rerun")
        ~> (asks > 0 \/ heal.rerunOut # "null")

\* Proposed rule: every heal is told. Each of its messages is delivered or
\* dead-lettered (a dead letter concludes the heal as a delivered send
\* does, HealRun), unless a clean run healed it first.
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
\* An answer read the proposal on its own version, and the job moved before
\* the answer's write while the proposal still waits: the claimant passes,
\* and only the digest compare can refuse.
Witness_VersionMovesUnderAnswer ==
    ~(\E i \in Answers : /\ aPc[i] = "write" /\ Answerable
                         /\ aDef[i] = heal.digest /\ jobDef # heal.digest)

=============================================================================
