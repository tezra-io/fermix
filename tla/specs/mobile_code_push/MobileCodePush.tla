--------------------------- MODULE MobileCodePush ---------------------------
(***************************************************************************)
(* The per-turn extension of MobilePush for M61. One authenticated phone,   *)
(* several managed turns, one arbitrary turn followed through delivery.   *)
(* The grant and notice negotiation have already succeeded. Turning off   *)
(* Code stops admission. No model action requires successful delivery.      *)
(* The ordinary chat cursor and a coding notice have no common ordering.   *)
(* A commit is one primary transaction after the numbered executor log.    *)
(* A crash can lose a transport answer but cannot take a commit back.       *)
(*                                                                         *)
(* A lease expiry and its recovery are folded into Crash. The five-second  *)
(* presentation grace is one step. A read can arrive on a different app.   *)
(* Replacing the pairing forbids a send to the new key. A packet already   *)
(* sealed for the old key can still arrive. No app or platform is fair.    *)
(* A failed preflight can defer a delivery before a transport attempt.   *)
(* This has a separate durable budget. A corrected revision resets both. *)
(* Provider login incidents are separate from per-turn deliveries. An     *)
(* incident's recovery and a delayed alert check withdraw only the exact   *)
(* notice they verified. Account changes are exercised in engine tests.    *)
(* While an app has the session open, a new alert first waits five        *)
(* seconds as a row that is already due later (enqueue/3). That is a       *)
(* delay before Claim, which nothing here promises to be prompt. A read,   *)
(* an answer or a presentation in that time ends it as it ends any other.  *)
(* CodingInbox.sweep/2 withdraws a result nobody read for seven days, and  *)
(* deletes a notice fourteen days after it was read or withdrawn. Neither  *)
(* starts a send, and both are left out.                                   *)
(* A session's recap comes in by the same journal and makes no notice, so  *)
(* it enqueues no delivery and is no step here.                            *)
(* Multiple devices, lock screens and provider outcomes are outside this   *)
(* model. The execution journal, protocol and relay have separate tests.   *)
(***************************************************************************)
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/repo/coding_delivery.ex @ 509861f778ed
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/repo/coding_notices.ex @ 48bbe9a04b97
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/repo/coding_inbox.ex @ a1df7b211a7c
\* SOURCE: apps/fermix_core/lib/fermix_core/coding/store/schema.ex#notifications,deferral_columns,inbox @ 5bbdf44c0bbe
\* SOURCE: apps/fermix_core/lib/fermix_core/coding/home/alert.ex @ 2c48f2ce7384
\* SOURCE: apps/fermix_channels/lib/fermix_channels/companion/code_dispatcher.ex @ 44c62a898f21
\* SOURCE: apps/fermix_channels/lib/fermix_channels/mobile/push.ex#notify_code,pairing,deliver_code,code_apns,routes @ 3a10a3546959
\* SOURCE: apps/fermix_channels/lib/fermix_channels/mobile/push_relay.ex#send_once,attempt_once,prepare,request,classify,classify_answer @ 9b24a8aacd3b
\* SOURCE: apps/fermix_channels/lib/fermix_channels/mobile/push_relay_leg.ex#code,code_result,timed_send,subscription @ 3a9b23d0c3e7
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS MaxTurns, Cap, MaxCrashes, MaxDeferrals, BoundDeferrals, CanCorrect, CanReplace,
          PerTurn, WritesFirst, PairCheck, ExactReads, NeedsPresentation

VARIABLES head, retained, focus, revision, readAt, state, attempts, sends, deferrals,
          replaced, wrongKey, staleRead, lostAfterPost, crashes

vars == <<head, retained, focus, revision, readAt, state, attempts, sends, deferrals,
          replaced, wrongKey, staleRead, lostAfterPost, crashes>>
records == <<head, retained, focus, revision, readAt>>
flags == <<replaced, wrongKey, staleRead, lostAfterPost, crashes>>
Final == {"presented","accepted","exhausted","read","cancelled"}
TypeOK ==
  /\ head \in 0..MaxTurns /\ retained \subseteq 1..MaxTurns
  /\ focus \in 1..MaxTurns /\ revision \in 1..2 /\ readAt \in 0..revision
  /\ deferrals \in 0..MaxDeferrals
  /\ attempts \in 0..Cap /\ sends \in 0..(Cap+MaxCrashes)
  /\ lostAfterPost \in BOOLEAN
  /\ crashes \in 0..MaxCrashes /\ replaced \in BOOLEAN
  /\ wrongKey \in BOOLEAN /\ staleRead \in BOOLEAN
  /\ state \in Final \cup {"absent","due","leased","held","ready","charged",
                          "sealed","transport","lost","suppressed"}

Init ==
  /\ head = 0 /\ retained = {} /\ focus \in 1..MaxTurns
  /\ revision = 1 /\ readAt = 0 /\ state = "absent"
  /\ deferrals = 0 /\ attempts = 0 /\ sends = 0 /\ crashes = 0
  /\ replaced = FALSE /\ wrongKey = FALSE /\ staleRead = FALSE /\ lostAfterPost = FALSE

\* CodingNotices.accept/4, advance/4 and insert/5 (coding_notices.ex:19-141)
\* write one result and CodingDelivery.enqueue/3 in one Repo operation.
Commit ==
  /\ head < MaxTurns
  /\ head' = head + 1 /\ retained' = retained \cup {head'}
  /\ state' = IF head' = focus THEN "due" ELSE state
  /\ UNCHANGED <<deferrals, focus, revision, readAt, attempts, sends, flags>>

\* A verified correction to an unknown outcome has a fresh delivery key.
\* This checks the prior and new attempts separately by starting a new epoch.
Correct ==
  /\ CanCorrect /\ revision = 1 /\ focus \in retained
  /\ state \in Final /\ ~replaced
  /\ deferrals' = 0
  /\ revision' = 2 /\ state' = "due" /\ sends' = 0 /\ attempts' = 0
  /\ UNCHANGED <<head, retained, focus, readAt, flags>>

\* CodingInbox.read/4 (coding_inbox.ex:94) marks what was last changed at or
\* before the place the app shows. A correction moves the notice to a new
\* place, so a late read for the first result never clears a newer revision.
Read(r) ==
  /\ focus \in retained /\ r \in 1..revision /\ readAt < revision
  /\ ExactReads => r = revision
  /\ readAt' = revision /\ state' = "read" /\ staleRead' = (staleRead \/ r # revision)
  /\ UNCHANGED <<deferrals, head, retained, focus, revision, attempts, sends, replaced, wrongKey, lostAfterPost, crashes>>

\* DeviceStore replacement after a durable claim, before the transport
\* resolves its subscription. A previously sealed packet stays on its key.
Replace ==
  /\ CanReplace /\ ~replaced /\ focus \in retained
  /\ replaced' = TRUE
  /\ UNCHANGED <<deferrals, records, state, attempts, sends, wrongKey, staleRead, lostAfterPost, crashes>>

\* Alert.publish and CodingDelivery.execute({:finish,...,:live,...})
\* (alert.ex:61, coding_delivery.ex:105). A socket can accept the event
\* without the phone displaying it. Only the app can send Presented.
Live ==
  /\ state = "leased" /\ attempts = 0
  /\ state' = IF NeedsPresentation THEN "held" ELSE "suppressed"
  /\ UNCHANGED <<deferrals, records, attempts, sends, flags>>

Presented ==
  /\ state \in {"held","ready","leased","due"} /\ ~replaced
  /\ state' = "presented"
  /\ UNCHANGED <<deferrals, records, attempts, sends, flags>>

\* Dispatcher.drain/1 (code_dispatcher.ex:87), then its task's live
\* checks and the five-second timer. Each step below that changes a
\* durable field is one call to the home writer.
Claim ==
  /\ state \in {"due","held"}
  /\ state' = IF state = "due" THEN "leased" ELSE "ready"
  /\ UNCHANGED <<deferrals, records, attempts, sends, flags>>

\* Alert.deliver/2 and check/3 (alert.ex:20-43), then the :deferred
\* receipt (coding_delivery.ex:105-116,239-242). A failed verification
\* spends no transport attempt. The next lease observes the same live
\* presentation state. Without the bound, repeated deferral can cycle.
Defer ==
  /\ state \in {"leased","ready"}
  /\ deferrals' = IF BoundDeferrals THEN deferrals + 1 ELSE deferrals
  /\ state' = IF deferrals' = MaxDeferrals THEN "exhausted"
              ELSE IF state = "ready" THEN "held" ELSE "due"
  /\ UNCHANGED <<records, attempts, sends, flags>>

\* Alert.offline/2 (alert.ex:74), CodingDelivery.execute/2
\* (coding_delivery.ex:96). A reservation counts before the socket write.
Charge ==
  /\ state \in {"ready","leased"} /\ attempts < Cap
  /\ state' = "charged"
  /\ attempts' = IF WritesFirst THEN attempts + 1 ELSE attempts
  /\ UNCHANGED <<deferrals, records, sends, flags>>

\* Push.notify_code/2 (push.ex:271) fixes the subscription for one send.
Resolve ==
  /\ state = "charged"
  /\ state' = IF replaced /\ PairCheck THEN "cancelled" ELSE "sealed"
  /\ wrongKey' = (wrongKey \/ (replaced /\ ~PairCheck))
  /\ UNCHANGED <<deferrals, records, attempts, sends, replaced, staleRead, lostAfterPost, crashes>>

\* One APNs dispatch or PushRelay.send_once/4 (push_relay.ex:144).
Post ==
  /\ state = "sealed" /\ state' = "transport" /\ sends' = sends + 1
  /\ UNCHANGED <<deferrals, records, attempts, flags>>

\* The relay may accept a packet and lose the response. The IO bound in
\* CodeDispatcher ends a wait even when no platform answer ever comes.
Settle ==
  /\ state = "transport"
  /\ attempts' = IF WritesFirst THEN attempts ELSE attempts + 1
  /\ state' \in {"accepted", IF attempts' = Cap THEN "exhausted" ELSE "due"}
  /\ UNCHANGED <<deferrals, records, sends, flags>>

\* The lease expires after the daemon dies. The next claimant sees every
\* committed turn, including older turns whose pushes were interrupted.
\* PerTurn off instead models recovering just the newest chat watermark.
Crash ==
  /\ state \in {"leased","ready","charged","sealed","transport"}
  /\ crashes < MaxCrashes /\ crashes' = crashes + 1
  /\ lostAfterPost' = (lostAfterPost \/ state = "transport")
  /\ retained' = IF PerTurn THEN retained ELSE {head}
  /\ state' = IF focus \notin retained' THEN "lost"
              ELSE IF attempts = Cap THEN "exhausted" ELSE "due"
  /\ UNCHANGED <<deferrals, head, focus, revision, readAt, attempts, sends, replaced, wrongKey, staleRead>>

Work == Claim \/ Defer \/ Charge \/ Resolve \/ Post \/ Settle
Done ==
  /\ head = MaxTurns /\ state \in Final \cup {"lost","suppressed"}
  /\ UNCHANGED vars
Next == Commit \/ Correct \/ Replace \/ (\E r \in 1..2 : Read(r))
        \/ Live \/ Presented \/ Work \/ Crash \/ Done
Spec == Init /\ [][Next]_vars /\ WF_vars(Work)

AllTurns == retained = 1..head
WithinBudget == sends <= Cap
SamePairing == ~wrongKey
CurrentRead == ~staleRead
Settles == []((focus \in retained) => <>(state \in Final))
Witness_DeferredUnread ==
  ~(state = "exhausted" /\ deferrals = MaxDeferrals /\ sends = 0 /\ readAt < revision)
Witness_LostReply == ~(lostAfterPost /\ sends >= 2 /\ state = "accepted")
Witness_NewUnread == ~(revision = 2 /\ readAt = 1 /\ state = "due")
=============================================================================
