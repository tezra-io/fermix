----------------------------- MODULE MobilePush -----------------------------
(***************************************************************************)
(* DESIGN SPEC, written before the code: how a reply reaches the owner's   *)
(* phones as a notification, for ONE profile. The design is M51's push     *)
(* contract (docs/design/MILESTONE_51_ANDROID_COMPANION_APP.md, decisions  *)
(* D20 to D22 and section 10). The processes:                              *)
(*  - the writer of a pushable row (the reply that ends a turn, or a       *)
(*    proactive row), which announces the row to the live sockets and      *)
(*    starts that row's push task;                                         *)
(*  - one push task per row: its decision in two steps (at once for a      *)
(*    phone with no socket, 5 s later for one held because it had a        *)
(*    socket), its attempts at the dispatcher, and the write of the        *)
(*    profile's push cursor;                                               *)
(*  - the DeviceRegistry and each device's socket, which carries the       *)
(*    phone's ack;                                                         *)
(*  - the push platform, the service a phone is pushed through, which      *)
(*    holds what it accepted;                                              *)
(*  - each phone's app: it takes rows off its socket, announces them, and  *)
(*    handles a push;                                                      *)
(*  - the owner, who opens, leaves and navigates the app and may read the  *)
(*    reply on the Mac;                                                    *)
(*  - the faults: an app frozen with its socket open, a dispatcher call    *)
(*    that fails or whose answer is lost, and a daemon crash.              *)
(*                                                                         *)
(* MobileCodePush covers Code alerts on these same phone transports.     *)
(* Each Code revision has its own receipt and a persistent attempt count.*)
(* Neither its presentation nor its owner read advances the chat cursor. *)
(* A private project answer contributes a marker to this chat model.      *)
(* Other phones receive that marker, with the same sequence.              *)
(* The SOURCE pins name the code that implements the design, since the two *)
(* steps landed. Every mechanism switch is TRUE for the design; where the  *)
(* code before them (a451ecb8a) was that mechanism switched off, the       *)
(* switch says so, and its `needs` check is then also the statement of     *)
(* what that code got wrong. RetriesTransient off is still today's code    *)
(* for an iPhone. The phone app lives in another repository and has no     *)
(* pin.                                                                    *)
(*                                                                         *)
(* Rows are numbered in server_seq order. Time is abstract: the task's     *)
(* start is "the first step has not run yet", its one wait of 5 s for the  *)
(* held phones is "the second step has not run yet", and the 2 s, 10 s     *)
(* and 30 s between attempts are "the next attempt has not run yet".       *)
(*                                                                         *)
(* Not modelled:                                                           *)
(*  - DeviceRegistry.revoke_requests/1 (device_registry.ex:205) queues    *)
(*    grant and notice withdrawal at the Code home writer. That dispatch *)
(*    reaches its own revision ledger even while discovery is down. It    *)
(*    neither advances a chat cursor nor changes a chat acknowledgement.  *)
(*  - approvals and failed turns. They carry no server_seq and a phone     *)
(*    cannot ack them. An approval takes the same two steps: a phone with  *)
(*    no socket is pushed at once, and one with a socket is held and       *)
(*    pushed 5 s later if the approval still waits, whether or not that    *)
(*    phone is still connected. The phone deduplicates them by id in the   *)
(*    same notified set. What is theirs alone (no retry past expires_at,   *)
(*    a late approval shown as expired) is a single-call rule;             *)
(*  - registration: push_register, push_subscribe and push_unregister,     *)
(*    each a phone's whole registration; UNREGISTERED / NOT_FOUND, the     *)
(*    relay's gone and its answers that name a fault, terminal before any  *)
(*    retry, gone alone clearing the phone's registration until it next    *)
(*    connects; and a device with no token: a device is registered         *)
(*    throughout;                                                          *)
(*  - a phone's route (the push relay for a phone holding a subscription,  *)
(*    APNs for an iPhone holding a token, a refusal by name for any        *)
(*    other): the push platform is whichever service the route reaches.    *)
(*    Push turned off, the APNs config, which stops the APNs route alone,  *)
(*    and what the relay said of itself, which the DeviceRegistry holds    *)
(*    for the status and Doctor, are outside;                              *)
(*  - the push TTL (24 h) and the boot check's "younger than the TTL";     *)
(*  - the plaintext, its padding and the encryption (single-call rules,    *)
(*    pinned by push_vectors.json);                                        *)
(*  - rows that are not pushable (the owner's own messages, the sealed     *)
(*    bubbles before the last one, and a reply that only repeats how an    *)
(*    approval card ended, echoes_approval, the owner's own answer, whose  *)
(*    task reads the row and ends);                                        *)
(*  - the phone channel's switch: phones are served throughout. A row      *)
(*    written while the channel is switched off has its push decided as it *)
(*    is written (Channels.Mobile.push_row/3): nobody, and the cursor      *)
(*    passes over it, so the boot check never takes it up;                 *)
(*  - history paging: a connecting phone receives every row at once;       *)
(*  - what a turn is, and the Queue (turn_queue, companion_session).       *)
(*                                                                         *)
(* One step = one callback of one process, one Memory.Repo call, one call  *)
(* at the push platform, or one thing the app, the owner or the            *)
(* environment does. Four steps fold calls together; each says why.        *)
(***************************************************************************)
\* SOURCE: apps/fermix_channels/lib/fermix_channels/mobile/push.ex @ 643e70531b30
\* SOURCE: apps/fermix_channels/lib/fermix_channels/mobile/push_relay_leg.ex#deliver,send_all @ 3d54acd4a290
\* SOURCE: apps/fermix_channels/lib/fermix_channels/mobile/push_relay.ex#send,deliver,classify,classify_answer,settle,next_step,@max_attempts,@budget_ms,@retried_words @ dc7ab6d9d630
\* SOURCE: apps/fermix_channels/lib/fermix_channels/channels/mobile.ex#schedule_push,push_row,phones_served,pass_over_push,launch_push,default_push_launcher,notify_timeline_row,after_push,advance_push_cursor,push_notify,maybe_push_delivered,deliver_persisted_text,delivered_text,deliver_persisted_media,delivered_effects,build_turn_result,push_request_reply,broadcast,emit,emit_after_commit @ 9ab7f38f788b
\* SOURCE: apps/fermix_channels/lib/fermix_channels/mobile/event_router.ex#after_settle,end_phone_turn,schedule_settled_push @ 90059bc4f79c
\* SOURCE: apps/fermix_channels/lib/fermix_channels/mobile/device_registry.ex @ 77e411687d98
\* SOURCE: apps/fermix_channels/lib/fermix_channels/mobile/session.ex#dispatch_event,terminate,idle_timeout_ms,@idle_grace_ms @ e3adedbed724
\* SOURCE: apps/fermix_channels/lib/fermix_channels/mobile/router.ex#socket_options @ c961dba4f2d3
\* SOURCE: apps/fermix_channels/lib/fermix_channels/mobile/iroh/bridge_connection.ex#handle_info,arm_idle,stop_session,finish,terminate @ a04ac00c19ea
\* SOURCE: apps/fermix_channels/lib/fermix_channels/mobile/push_resume.ex @ 7be537a4da9e
\* SOURCE: apps/fermix_channels/lib/fermix_channels/mobile/supervisor.ex#init @ fea60c076c41
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/repo/mobile_sql.ex#advance_push_cursor,max_merge_push_cursor,history_head,push_resume_row @ b497eef1eccc
EXTENDS Naturals, FiniteSets

CONSTANTS
    Devices,        \* the paired, registered phones, e.g. {a, b}
    Idle,           \* the phones whose owner never opens the app in this
                    \* behaviour: they only receive pushes
    MaxRows,        \* pushable rows the conversation produces (1 or 2)
    MaxFaults,      \* bound: freezes and daemon crashes in one behaviour
    MaxFailures,    \* bound: dispatcher calls that fail or lose their answer
    \* Environment switches: what may happen.
    SocketsCanFreeze,     \* the OS freezes an app without closing its socket
    DispatchCanFail,      \* a dispatcher call returns a transient error
    AnswerCanBeLost,      \* the platform accepted a push and the daemon saw a
                          \* timeout instead
    DaemonCanCrash,       \* the daemon dies and boots again
    OwnerReadsElsewhere,  \* the owner reads the reply on the Mac
    \* Mechanism switches: what the design does about it. TRUE is the design
    \* (M51 section 10); each is switched off by at least one check.
    DecidesOnEvidence,    \* D20: the decision reads the read frontier and each
                          \* device's acked cursor, in two steps: a phone with
                          \* no socket is pushed at once, one with a socket is
                          \* held and decided 5 s later (decide/3,
                          \* push.ex:934-937; two_steps, :252-279). FALSE is
                          \* the code before the two steps (a451ecb8a): one
                          \* decision, and a phone whose socket is registered
                          \* is not pushed, and the phones beside it are
                          \* (away_decision, connected_devices)
    AcksAfterAnnounce,    \* the app acks a row once it has announced it (shown
                          \* it on screen or posted its notification), never
                          \* on persisting it alone
    LocalNotify,          \* the app posts the notification itself for a row
                          \* that arrives while its chat is off screen
    NotifiedSet,          \* D22: the app announces an id once, whichever path
                          \* brought it
    RetriesTransient,     \* D21: a transient dispatcher error is retried.
                          \* FALSE is today's code for an iPhone: one APNs
                          \* attempt, its failure logged (after_push,
                          \* channels/mobile.ex:730-739). A phone sent through
                          \* the relay retries inside its one send (AfterFailure)
    AttemptCap,           \* D21: at most three attempts per device
    BootCheck,            \* D21: the boot step that reads push_attempted_seq
                          \* (Mobile.PushResume). FALSE is the code before
                          \* the two steps (a451ecb8a): nothing ran at boot
    \* Design option: FALSE is the design as written.
    WatermarkCursor       \* the cursor is the highest row below which every
                          \* row concluded, and the boot step decides every
                          \* row above it

Rows == 1..MaxRows
Cap == 3

VARIABLES
    head,       \* SQLite: the newest pushable row written (0 = none yet)
    readUpTo,   \* SQLite: the profile's read frontier
    cursor,     \* SQLite: push_attempted_seq
    daemon,     \* "up" or "down" (crashed, not booted yet)
    reg,        \* DeviceRegistry, per device: "open" (a socket is registered)
                \* or "none"
    acked,      \* DeviceRegistry entry, per device: the socket's acked cursor
    wire,       \* per device: row events sent to its socket and not yet taken
                \* by the app; lost when the socket goes
    task,       \* push task, per row: "none" (never started, or lost in a
                \* crash), "wait" (started, its first step not run), "run"
                \* (its first step decided) or "done" (concluded)
    ob,         \* push task, per row and device: "none", "pending" (to be
                \* pushed), "held" (it had a socket at the first step, and
                \* waits for the second), or how it ended: "sent", "read",
                \* "acked", "presence" (the old suppression) or "failed"
    tries,      \* push task, per row and device: dispatcher calls made
    atPlatform, \* platform, per device: pushes accepted and not yet handed
                \* to the phone
    accepted,   \* observer, per row and device: the platform accepted a push
    app,        \* phone, per device: "away" (not in the foreground, no
                \* socket), "on" (foreground, the chat on screen), "off"
                \* (foreground elsewhere, or inside the background grace) or
                \* "frozen" (suspended, its socket still open)
    have,       \* phone, per device: the newest row it has persisted
    unannounced,\* phone, per device: rows persisted and not announced yet
    noted,      \* phone, per device: the notified set, which holds every id
                \* the owner was told of on this phone
    twice,      \* observer: a phone alerted for an id it had already told
    alertedAfterRead,
                \* observer: a phone alerted for a row the owner had read
    faults,     \* freezes and crashes still allowed
    failures    \* failing dispatcher calls still allowed

vars == <<head, readUpTo, cursor, daemon, reg, acked, wire, task, ob, tries,
          atPlatform, accepted, app, have, unannounced, noted, twice,
          alertedAfterRead, faults, failures>>

durable == <<head, readUpTo, cursor>>
sockets == <<reg, acked, wire>>
pushTask == <<task, ob, tries>>
platform == <<atPlatform, accepted>>
observers == <<twice, alertedAfterRead>>
budgets == <<faults, failures>>

Ended == {"sent", "read", "acked", "presence", "failed"}

Max(x, y) == IF x >= y THEN x ELSE y
Lowest(S) == CHOOSE x \in S : \A y \in S : x <= y

-----------------------------------------------------------------------------
(* What the phone does with an id *)

\* The app is running in the foreground, or inside its background grace.
Running(d) == app[d] \in {"on", "off"}

\* Its socket is the registered one and the daemon is there to answer.
Linked(d) == Running(d) /\ reg[d] = "open" /\ daemon = "up"

\* The phone puts row r in front of the owner as a notification.
Alert(d, r) ==
    /\ noted' = [noted EXCEPT ![d] = @ \cup {r}]
    /\ twice' = (twice \/ r \in noted[d])
    /\ alertedAfterRead' = (alertedAfterRead \/ readUpTo >= r)

\* The phone records the id without alerting: the row is on screen, or the
\* phone knows it was read.
Quiet(d, r) ==
    /\ noted' = [noted EXCEPT ![d] = @ \cup {r}]
    /\ UNCHANGED <<twice, alertedAfterRead>>

\* M51 section 10, Lifecycle on the phone: "A push or a socket row whose
\* server_seq is already in the set, already read, or on screen adds nothing
\* and alerts nobody." A phone knows the read frontier only while linked.
Announce(d, r) ==
    IF NotifiedSet /\ r \in noted[d]
    THEN UNCHANGED <<noted, twice, alertedAfterRead>>
    ELSE IF app[d] = "on" \/ (Linked(d) /\ readUpTo >= r)
    THEN Quiet(d, r)
    ELSE Alert(d, r)

\* The highest row the app may ack. M51 section 7, `ack`: once the row is
\* announced. With the mechanism off it is the design's first draft: "as soon
\* as the row is persisted locally".
AckTarget(d) ==
    IF AcksAfterAnnounce /\ unannounced[d] /= {}
    THEN Lowest(unannounced[d]) - 1
    ELSE have[d]

-----------------------------------------------------------------------------
(* The writer and the push task (Channels.Mobile, Mobile.Push) *)

\* deliver_persisted_text / deliver_persisted_media for a row nobody asked
\* for (channels/mobile.ex:589-628), and for a request's reply its
\* settlement: build_turn_result when it became a turn (:191-197,
\* :1011-1021), Mobile.EventRouter.after_settle -> schedule_settled_push when
\* it did not (event_router.ex:191-218), after the turn_done that ends the
\* request's turn on the phones (end_phone_turn, :197-202; not a row). The
\* row's Repo write, then emit_after_commit -> DeviceRegistry.broadcast
\* (:665-670, :895-908), then push_row, which with the phones served
\* schedules the push (:426-450) -> Task.Supervisor.start_child under
\* Mobile.PushTasks (:397-402, :686-708). A row nobody asked for
\* reaches the sockets as a `row`, a reply as its turn's `text_done`
\* (delivered_text, :601-606): either
\* way the phone takes the row.
\* Three calls folded into one step: a crash between them leaves what a crash
\* right after them leaves, a durable row with no task, because the registry
\* and the task die with the daemon.
WriteRow ==
    /\ daemon = "up" /\ head < MaxRows
    /\ head' = head + 1
    /\ wire' = [d \in Devices |->
                  IF reg[d] = "open" THEN wire[d] \cup {head + 1} ELSE wire[d]]
    /\ task' = [task EXCEPT ![head + 1] = "wait"]
    /\ UNCHANGED <<readUpTo, cursor, daemon, reg, acked, ob, tries, platform, app,
                   have, unannounced, noted, observers, budgets>>

EverySocket == \A d \in Devices : reg[d] = "open"

\* The design (NOTIFY_ON_ACKNOWLEDGEMENT draft 2, owner 2026-12-10; M51
\* section 10 Trigger): one decision for one phone, from the read frontier,
\* the row's number, and the phone's registered socket and what that socket
\* has acked. No phone is pushed if the profile's read_up_to_seq covers the
\* row; a phone whose registered socket has acked the row is skipped; a
\* phone with a socket that has not is held; any other phone is pushed. The
\* second step reads "held" as a push, so a socket by itself skips nobody.
\* The code: decide/3 (push.ex:919-922), the frontier first, then what the
\* phone's registered connection acked (a missing entry is :none). Before
\* the two steps (a451ecb8a) it was presence first, phone by phone: the
\* phones with a registered socket were left out (away_decision); with none
\* left nobody was pushed; else the frontier decided for every phone; else
\* each phone left out was pushed, and a phone with a socket silenced only
\* itself. Nobody was held.
Decision(r, d) ==
    IF DecidesOnEvidence
    THEN IF readUpTo >= r THEN "read"
         ELSE IF reg[d] = "open" /\ acked[d] >= r THEN "acked"
         ELSE IF reg[d] = "open" THEN "held"
         ELSE "pending"
    ELSE IF EverySocket THEN "presence"
         ELSE IF readUpTo >= r THEN "read"
         ELSE IF reg[d] = "open" THEN "presence"
         ELSE "pending"

\* The second step's answer for a held phone: the same decision, with a
\* socket that has not acked the row read as a push.
SecondDecision(r, d) ==
    IF Decision(r, d) = "held" THEN "pending" ELSE Decision(r, d)

\* The task's first step, at once (Mobile.Push.notify -> two_steps -> step,
\* push.ex:209-223, :252-258, :298-317; decide_step, :360-367). It reads
\* the acked cursors of the registered connections (one GenServer call,
\* acked_devices -> DeviceRegistry.acked, :774-785), the registered phones
\* (list_registered_devices, :842-849; registration is not modelled) and
\* then the frontier (one Repo call, read_frontier, :832-840). The reads
\* are folded into one step: both values only grow while a socket lives, a
\* socket that goes takes its acked cursor with it and is then pushed, and
\* a read that lands after the decision is the race Witness_AlertAfterRead
\* keeps in view. The phones it marks "pending" are
\* pushed at once; the held ones wait for DecideHeld.
Decide(r) ==
    /\ daemon = "up" /\ task[r] = "wait"
    /\ task' = [task EXCEPT ![r] = "run"]
    /\ ob' = [ob EXCEPT ![r] = [d \in Devices |-> Decision(r, d)]]
    /\ tries' = [tries EXCEPT ![r] = [d \in Devices |-> 0]]
    /\ UNCHANGED <<durable, daemon, sockets, platform, app, have, unannounced,
                   noted, observers, budgets>>

\* The task's second step, once its one wait of 5 s is over, for the phones
\* the first step held and for them alone: a phone pushed at once is never
\* pushed again here, whatever it did in between (second_step,
\* push.ex:260-268; in_step, :397-398). The wait ends 5 s after the first
\* decision, and a first step that took longer waits no more (hold_rest,
\* :273-276). The same reads as the first step, folded
\* the same way. The task waits only if a phone was held;
\* the first step's pushes may still be in their attempts.
DecideHeld(r) ==
    /\ daemon = "up" /\ task[r] = "run"
    /\ \E d \in Devices : ob[r][d] = "held"
    /\ ob' = [ob EXCEPT ![r] = [d \in Devices |->
                IF ob[r][d] = "held" THEN SecondDecision(r, d) ELSE ob[r][d]]]
    /\ UNCHANGED <<durable, daemon, sockets, task, tries, platform, app, have,
                   unannounced, noted, observers, budgets>>

\* What a failed attempt numbered n leaves. M51 section 10, Retries: "at
\* most three attempts". Today an iPhone gets one (dispatch/3 and
\* handle_dispatch_result, push.ex:590-620). A phone's one send through the
\* relay tries the relay's busy, unavailable or permission, the gateway's
\* 429 or 5xx, or a transport error again, at most three attempts, none
\* starting a minute or more after the first (PushRelay.send/4,
\* push_relay.ex:219-288): this rule and AttemptCap, inside one call. It
\* stops sooner when its wait (a Retry-After, else 2 s then 10 s) would reach
\* that minute, which GivesUpOnlyAfterThree does not allow; the spec has no
\* clock, and does not model that bound.
AfterFailure(n) ==
    IF RetriesTransient /\ (n < Cap \/ ~AttemptCap) THEN "pending" ELSE "failed"

\* One attempt at the push platform for one device. Today an iPhone's is one
\* dispatcher call that carries every away iPhone's notification (dispatch/3,
\* push.ex:590-596); a subscribed phone's is one POST of its own send to the
\* relay, the phones sent beside one another (send_relay, :520-539;
\* Push.RelayLeg.send_all, push_relay_leg.ex:104-114). The platform takes
\* the push and says so, or the call fails, or the platform takes the push
\* and the daemon sees a timeout. The spec stops at a fourth attempt: that is
\* the attempt the rule forbids.
Attempt(r, d) ==
    /\ daemon = "up" /\ task[r] = "run" /\ ob[r][d] = "pending"
    /\ tries[r][d] <= Cap
    /\ tries' = [tries EXCEPT ![r][d] = @ + 1]
    /\ \/ /\ ob' = [ob EXCEPT ![r][d] = "sent"]
          /\ atPlatform' = [atPlatform EXCEPT ![d] = @ \cup {r}]
          /\ accepted' = [accepted EXCEPT ![r][d] = TRUE]
          /\ UNCHANGED failures
       \/ /\ DispatchCanFail /\ failures > 0
          /\ failures' = failures - 1
          /\ ob' = [ob EXCEPT ![r][d] = AfterFailure(tries[r][d] + 1)]
          /\ UNCHANGED platform
       \/ /\ AnswerCanBeLost /\ failures > 0
          /\ failures' = failures - 1
          /\ ob' = [ob EXCEPT ![r][d] = AfterFailure(tries[r][d] + 1)]
          /\ atPlatform' = [atPlatform EXCEPT ![d] = @ \cup {r}]
          /\ accepted' = [accepted EXCEPT ![r][d] = TRUE]
    /\ UNCHANGED <<durable, daemon, sockets, task, app, have, unannounced, noted,
                   observers, faults>>

\* The highest row below which every row concluded.
Watermark(t) ==
    CHOOSE k \in 0..MaxRows :
        /\ \A j \in 1..k : t[j] = "done"
        /\ k = MaxRows \/ t[k + 1] /= "done"

\* M51 section 10, Retries: "When the attempts for a row conclude, the daemon
\* advances the profile's push_attempted_seq in mobile_profile_state
\* (monotonic)." One Repo call: Channels.Mobile.after_push ->
\* advance_push_cursor (channels/mobile.ex:730-748) once Push.notify has
\* returned, the relay's attempts inside it, whether it sent or failed;
\* MobileSql.advance_push_cursor (mobile_sql.ex:812-820) keeps the cursor
\* monotonic and at most the newest row. A task whose own read failed
\* (push_undecided) leaves it, as a task the crash cut does.
Conclude(r) ==
    /\ daemon = "up" /\ task[r] = "run"
    /\ \A d \in Devices : ob[r][d] \in Ended
    /\ task' = [task EXCEPT ![r] = "done"]
    /\ cursor' = IF WatermarkCursor
                 THEN Max(cursor, Watermark([task EXCEPT ![r] = "done"]))
                 ELSE Max(cursor, r)
    /\ UNCHANGED <<head, readUpTo, daemon, sockets, ob, tries, platform, app, have,
                   unannounced, noted, observers, budgets>>

-----------------------------------------------------------------------------
(* The daemon's crash and boot *)

InFlight == \E r \in Rows : task[r] \in {"wait", "run"}

\* The BEAM dies. Every task, the registry and every socket go; what the
\* platform accepted stays there; the rows and both cursors are SQLite. The
\* apps keep running and their reconnect loops find the daemon again.
DaemonCrash ==
    /\ DaemonCanCrash /\ faults > 0
    /\ daemon = "up" /\ InFlight
    /\ faults' = faults - 1
    /\ daemon' = "down"
    /\ task' = [r \in Rows |-> IF task[r] \in {"wait", "run"} THEN "none" ELSE task[r]]
    /\ ob' = [r \in Rows |-> [d \in Devices |->
                IF ob[r][d] \in {"pending", "held"} THEN "none" ELSE ob[r][d]]]
    /\ reg' = [d \in Devices |-> "none"]
    /\ acked' = [d \in Devices |-> 0]
    /\ wire' = [d \in Devices |-> {}]
    /\ UNCHANGED <<durable, tries, platform, app, have, unannounced, noted,
                   observers, failures>>

\* The rows the boot step starts a task for. As written, M51 section 10: the
\* "newest pushable row ... above both push_attempted_seq and read_up_to_seq
\* ... the daemon runs the normal decision once for that row".
Relaunched ==
    IF ~BootCheck THEN {}
    ELSE IF WatermarkCursor THEN {r \in Rows : cursor < r /\ r <= head}
    ELSE IF head > cursor /\ head > readUpTo THEN {head}
    ELSE {}

\* The mobile channel boots (M51 section 11.4: "a boot step runs the
\* restart-gap check once per profile"). Two Repo reads and the task starts,
\* folded into one step: nothing else runs on the channel before it.
\* Mobile.PushResume (push_resume.ex:55-108) runs in Mobile.Supervisor's
\* rest_for_one start, after the push tasks' supervisor and before the
\* RequestCoordinator and the carriers (supervisor.ex:373-379), and starts
\* the row's usual task; MobileSql.push_resume_row (mobile_sql.ex:879-912)
\* also asks the row to be pushable and younger than a day, a clock the
\* spec does not have (see the README).
Boot ==
    /\ daemon = "down"
    /\ daemon' = "up"
    /\ task' = [r \in Rows |-> IF r \in Relaunched THEN "wait" ELSE task[r]]
    /\ ob' = [r \in Rows |->
                IF r \in Relaunched THEN [d \in Devices |-> "none"] ELSE ob[r]]
    /\ tries' = [r \in Rows |->
                IF r \in Relaunched THEN [d \in Devices |-> 0] ELSE tries[r]]
    /\ UNCHANGED <<durable, sockets, platform, app, have, unannounced, noted,
                   observers, budgets>>

-----------------------------------------------------------------------------
(* A socket, seen from the daemon *)

\* Either carrier's idle timeout closes a socket nothing was read from for
\* 150 s (Session.idle_timeout_ms, session.ex:327): the WebSocket's through
\* Bandit's timeout (router.ex:53-60), the iroh bridge connection's through
\* its own timer (bridge_connection.ex:108, :233-241). Session.terminate
\* (session.ex:627-638), which both carriers call, and the registry's :DOWN
\* (device_registry.ex:335) drop the entry, and its acked cursor with it.
\* Only a frozen app leaves its socket to this timeout.
IdleTimeout(d) ==
    /\ daemon = "up" /\ reg[d] = "open" /\ app[d] = "frozen"
    /\ reg' = [reg EXCEPT ![d] = "none"]
    /\ acked' = [acked EXCEPT ![d] = 0]
    /\ wire' = [wire EXCEPT ![d] = {}]
    /\ UNCHANGED <<durable, daemon, pushTask, platform, app, have, unannounced,
                   noted, observers, budgets>>

\* dispatch_event "ack" (session.ex:1761-1764) records it on the registry
\* entry (DeviceRegistry.ack, a cast, device_registry.ex:122-128,
\* :331-332): from the entry's own socket only, and only forward. The
\* app's send and the daemon's handling are one step: an ack lost on the
\* way is an ack sent late, and the app may ack at any moment here.
AckArrives(d) ==
    /\ Linked(d)
    /\ acked[d] < AckTarget(d)
    /\ acked' = [acked EXCEPT ![d] = AckTarget(d)]
    /\ UNCHANGED <<durable, daemon, reg, wire, pushTask, platform, app, have,
                   unannounced, noted, observers, budgets>>

-----------------------------------------------------------------------------
(* The phone's app (another repository; M51 sections 8.2, 10 and 12.5) *)

\* The app's reconnect loop: hello, hello_ack, then the rows it lacks.
\* Attaching replaces any older entry (device_registry.ex:221-231,
\* :404-432), and a new entry starts with no acked cursor.
Connect(d) ==
    /\ Running(d) /\ reg[d] = "none" /\ daemon = "up"
    /\ reg' = [reg EXCEPT ![d] = "open"]
    /\ have' = [have EXCEPT ![d] = head]
    /\ unannounced' = [unannounced EXCEPT ![d] =
                         @ \cup {r \in Rows : have[d] < r /\ r <= head}]
    /\ UNCHANGED <<durable, daemon, acked, wire, pushTask, platform, app, noted,
                   observers, budgets>>

\* The app takes the next row event off its socket and persists it.
TakeRow(d) ==
    /\ Linked(d) /\ wire[d] /= {}
    /\ LET r == Lowest(wire[d]) IN
         /\ wire' = [wire EXCEPT ![d] = @ \ {r}]
         /\ have' = [have EXCEPT ![d] = Max(@, r)]
         /\ unannounced' = [unannounced EXCEPT ![d] = @ \cup {r}]
    /\ UNCHANGED <<durable, daemon, reg, acked, pushTask, platform, app, noted,
                   observers, budgets>>

\* The app announces the next row it persisted: on screen, or as a
\* notification it posts itself. Without LocalNotify the row is only listed.
AnnounceNext(d) ==
    /\ Running(d) /\ unannounced[d] /= {}
    /\ LET r == Lowest(unannounced[d]) IN
         /\ unannounced' = [unannounced EXCEPT ![d] = @ \ {r}]
         /\ IF app[d] = "off" /\ ~LocalNotify
            THEN UNCHANGED <<noted, twice, alertedAfterRead>>
            ELSE Announce(d, r)
    /\ UNCHANGED <<durable, daemon, sockets, pushTask, platform, app, have,
                   budgets>>

\* read_state from the chat on screen (Timeline.advance_read_frontier, one
\* Repo call).
PhoneRead(d) ==
    /\ Linked(d) /\ app[d] = "on"
    /\ unannounced[d] = {} /\ readUpTo < have[d]
    /\ readUpTo' = have[d]
    /\ UNCHANGED <<head, cursor, daemon, sockets, pushTask, platform, app, have,
                   unannounced, noted, observers, budgets>>

\* The platform hands a push to the phone, whatever the app is doing: a
\* high-priority message wakes it. A push the platform never delivers (its
\* TTL, a phone that never returns) is one that stays there.
PushArrives(d, r) ==
    /\ r \in atPlatform[d]
    /\ atPlatform' = [atPlatform EXCEPT ![d] = @ \ {r}]
    /\ Announce(d, r)
    /\ UNCHANGED <<durable, daemon, sockets, pushTask, accepted, app, have,
                   unannounced, budgets>>

-----------------------------------------------------------------------------
(* The owner, and the OS *)

\* The rows a phone holds come on screen with the chat.
Shown(d) == [noted EXCEPT ![d] = @ \cup (1..have[d])]

\* The owner opens the app, on the chat or elsewhere. A frozen app's socket
\* is dead: the daemon closes the older one when the new one attaches (close
\* code 4001), folded here.
Open(d) ==
    /\ d \notin Idle
    /\ app[d] \in {"away", "frozen"}
    /\ \E s \in {"on", "off"} :
         /\ app' = [app EXCEPT ![d] = s]
         /\ noted' = IF s = "on" THEN Shown(d) ELSE noted
         /\ unannounced' = IF s = "on"
                           THEN [unannounced EXCEPT ![d] = {}]
                           ELSE unannounced
    /\ reg' = [reg EXCEPT ![d] = "none"]
    /\ acked' = [acked EXCEPT ![d] = 0]
    /\ wire' = [wire EXCEPT ![d] = {}]
    /\ UNCHANGED <<durable, daemon, pushTask, platform, have, observers, budgets>>

\* The owner moves between the chat and another screen.
Navigate(d) ==
    /\ Running(d)
    /\ IF app[d] = "on"
       THEN /\ app' = [app EXCEPT ![d] = "off"]
            /\ UNCHANGED <<noted, unannounced>>
       ELSE /\ app' = [app EXCEPT ![d] = "on"]
            /\ noted' = Shown(d)
            /\ unannounced' = [unannounced EXCEPT ![d] = {}]
    /\ UNCHANGED <<durable, daemon, sockets, pushTask, platform, have, observers,
                   budgets>>

\* The owner leaves the app and the grace ends: a clean close (M51 section
\* 12.5). Persisting and announcing a row takes milliseconds and the grace
\* is 5 s, so the app has announced what it took; rows still on the socket
\* are lost with it.
Leave(d) ==
    /\ Running(d) /\ unannounced[d] = {}
    /\ app' = [app EXCEPT ![d] = "away"]
    /\ reg' = [reg EXCEPT ![d] = "none"]
    /\ acked' = [acked EXCEPT ![d] = 0]
    /\ wire' = [wire EXCEPT ![d] = {}]
    /\ UNCHANGED <<durable, daemon, pushTask, platform, have, unannounced, noted,
                   observers, budgets>>

\* The OS suspends the app with no clean close. The daemon still holds its
\* socket as registered (R18).
Freeze(d) ==
    /\ SocketsCanFreeze /\ faults > 0
    /\ Running(d)
    /\ faults' = faults - 1
    /\ app' = [app EXCEPT ![d] = "frozen"]
    /\ UNCHANGED <<durable, daemon, sockets, pushTask, platform, have, unannounced,
                   noted, observers, failures>>

\* The owner reads the reply on the Mac: the companion socket's read_state.
ReadElsewhere ==
    /\ OwnerReadsElsewhere
    /\ daemon = "up" /\ readUpTo < head
    /\ readUpTo' = head
    /\ UNCHANGED <<head, cursor, daemon, sockets, pushTask, platform, app, have,
                   unannounced, noted, observers, budgets>>

-----------------------------------------------------------------------------
(* Type invariant *)

TypeOK ==
    /\ head \in 0..MaxRows /\ readUpTo \in 0..MaxRows /\ cursor \in 0..MaxRows
    /\ daemon \in {"up", "down"}
    /\ reg \in [Devices -> {"none", "open"}]
    /\ acked \in [Devices -> 0..MaxRows]
    /\ wire \in [Devices -> SUBSET Rows]
    /\ task \in [Rows -> {"none", "wait", "run", "done"}]
    /\ ob \in [Rows -> [Devices -> {"none", "pending", "held"} \cup Ended]]
    /\ tries \in [Rows -> [Devices -> 0..(Cap + 1)]]
    /\ atPlatform \in [Devices -> SUBSET Rows]
    /\ accepted \in [Rows -> [Devices -> BOOLEAN]]
    /\ app \in [Devices -> {"away", "on", "off", "frozen"}]
    /\ have \in [Devices -> 0..MaxRows]
    /\ unannounced \in [Devices -> SUBSET Rows]
    /\ noted \in [Devices -> SUBSET Rows]
    /\ twice \in BOOLEAN /\ alertedAfterRead \in BOOLEAN
    /\ faults \in 0..MaxFaults /\ failures \in 0..MaxFailures
    /\ Idle \subseteq Devices

-----------------------------------------------------------------------------
Init ==
    /\ head = 0 /\ readUpTo = 0 /\ cursor = 0
    /\ daemon = "up"
    /\ reg = [d \in Devices |-> "none"]
    /\ acked = [d \in Devices |-> 0]
    /\ wire = [d \in Devices |-> {}]
    /\ task = [r \in Rows |-> "none"]
    /\ ob = [r \in Rows |-> [d \in Devices |-> "none"]]
    /\ tries = [r \in Rows |-> [d \in Devices |-> 0]]
    /\ atPlatform = [d \in Devices |-> {}]
    /\ accepted = [r \in Rows |-> [d \in Devices |-> FALSE]]
    /\ app = [d \in Devices |-> "away"]
    /\ have = [d \in Devices |-> 0]
    /\ unannounced = [d \in Devices |-> {}]
    /\ noted = [d \in Devices |-> {}]
    /\ twice = FALSE /\ alertedAfterRead = FALSE
    /\ faults = MaxFaults /\ failures = MaxFailures

\* There is no end state: the owner can always open or leave the app, and a
\* daemon that is down can always boot. Deadlock checking stays on, so a
\* state where nothing at all can happen is still reported.
Next ==
    \/ WriteRow \/ DaemonCrash \/ Boot \/ ReadElsewhere
    \/ \E r \in Rows : Decide(r) \/ DecideHeld(r) \/ Conclude(r)
    \/ \E r \in Rows, d \in Devices : Attempt(r, d) \/ PushArrives(d, r)
    \/ \E d \in Devices :
          \/ IdleTimeout(d) \/ AckArrives(d) \/ Connect(d) \/ TakeRow(d)
          \/ AnnounceNext(d) \/ PhoneRead(d)
          \/ Open(d) \/ Navigate(d) \/ Leave(d) \/ Freeze(d)

\* Fairness only on what Fermix drives: the push task's steps, the boot, the
\* transport's timeout, and a running app's own work (its reconnect loop,
\* taking and announcing rows, its ack and its read_state). None on the
\* writer (a turn may never end), the owner, the OS, the push platform or
\* the faults.
Fairness ==
    /\ WF_vars(Boot)
    /\ \A r \in Rows :
          WF_vars(Decide(r)) /\ WF_vars(DecideHeld(r)) /\ WF_vars(Conclude(r))
    /\ \A r \in Rows, d \in Devices : WF_vars(Attempt(r, d))
    /\ \A d \in Devices :
          /\ WF_vars(IdleTimeout(d)) /\ WF_vars(AckArrives(d))
          /\ WF_vars(Connect(d)) /\ WF_vars(TakeRow(d))
          /\ WF_vars(AnnounceNext(d)) /\ WF_vars(PhoneRead(d))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* PROPERTIES *)

\* M51 section 10, Lifecycle on the phone: "A push or a socket row whose
\* server_seq is already in the set, already read, or on screen adds nothing
\* and alerts nobody."
AtMostOneAlert == ~twice

\* M51 D21 and section 10, Retries: "at most three attempts" per device.
AttemptsBounded == \A r \in Rows, d \in Devices : tries[r][d] <= Cap

\* M51 section 10, Retries: a transient dispatcher error "is retried for that
\* device only". Read as: the daemon gives a device up only after the third
\* attempt.
GivesUpOnlyAfterThree ==
    \A r \in Rows, d \in Devices : ob[r][d] = "failed" => tries[r][d] >= Cap

\* M51 D20: "Decided from evidence, not presence." Read as: a device is
\* skipped only because the owner read the row, or because that phone holds
\* it.
SkippedOnlyOnEvidence ==
    \A r \in Rows, d \in Devices :
        /\ ob[r][d] /= "presence"
        /\ ob[r][d] = "read" => readUpTo >= r
        /\ ob[r][d] = "acked" => have[d] >= r

\* The owner was told of row r on phone d, or the platform holds a push of
\* it for d, or the daemon gave d up and said so.
Accounted(r, d) == r \in noted[d] \/ accepted[r][d] \/ ob[r][d] = "failed"

RowSettled(r) == readUpTo >= r \/ \A d \in Devices : Accounted(r, d)

\* The rule the design claims (M51 goal G4, D20 and D21): a reply the owner
\* has not read is, in the end, announced on every phone, held by the push
\* platform for it, or given up with a logged failure. It is a rule about
\* the chat: it speaks of the newest row.
ChatAccounted == <>[](head = 0 \/ RowSettled(head))

\* Proposed rule: the same for every unread row, not only the newest. The
\* design does not claim it (PUSH-1).
EveryRowAccounted == <>[](\A r \in 1..head : RowSettled(r))

-----------------------------------------------------------------------------
(* WITNESSES: each is violated when its scenario is reachable. *)

\* A phone alerts for a reply the owner has already read: the decision ran
\* before the read, or the phone had no socket to learn of it.
Witness_AlertAfterRead == ~alertedAfterRead

\* A push is on its way to a phone that has told its row already: the
\* notified set has work to do.
Witness_RedundantPush ==
    \A d \in Devices : atPlatform[d] \cap noted[d] = {}

\* The second step marks a held device for a push while its socket is
\* registered, because the socket's ack has not reached the row: the case
\* D20 exists for. It is a rule about the second step, so that a phone
\* connecting after the decision does not count.
Witness_PushBehindOpenSocket ==
    [][\A r \in Rows, d \in Devices :
          (ob[r][d] = "held" /\ ob'[r][d] = "pending") => reg[d] /= "open"]_vars

\* The second step skips a held device because its socket acked the row in
\* the wait: the case the hold exists for. Without it every held phone
\* could be pushed and each holds check would still pass.
Witness_HeldThenAcked ==
    [][\A r \in Rows, d \in Devices :
          ob[r][d] = "held" => ob'[r][d] /= "acked"]_vars

=============================================================================
