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
(* Provider login incidents are separate from per-turn deliveries. An     *)
(* incident's recovery and a delayed alert check withdraw only the exact   *)
(* notice they verified. Account changes are exercised in engine tests.    *)
(* Multiple devices, lock screens and provider outcomes are outside this   *)
(* model. The execution journal, protocol and relay have separate tests.   *)
(***************************************************************************)
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/repo/coding_delivery.ex @ 7c7e8f6af63d
\* SOURCE: apps/fermix_core/lib/fermix_core/memory/repo/coding_notices.ex @ fd082b06d26f
\* SOURCE: apps/fermix_core/lib/fermix_core/coding/schema.ex#notifications @ 1e8aee7fea4a
\* SOURCE: apps/fermix_core/lib/fermix_core/coding/alert.ex @ 92729452be8a
\* SOURCE: apps/fermix_channels/lib/fermix_channels/companion/code_dispatcher.ex @ 8aba3323dcc1
\* SOURCE: apps/fermix_channels/lib/fermix_channels/mobile/push.ex#notify_code,pairing,deliver_code,code_apns,routes @ 3a10a3546959
\* SOURCE: apps/fermix_channels/lib/fermix_channels/mobile/push_relay.ex#send_once,attempt_once,prepare,request,classify,classify_answer @ 9b24a8aacd3b
\* SOURCE: apps/fermix_channels/lib/fermix_channels/mobile/push_relay_leg.ex#code,code_result,timed_send,subscription @ 3a9b23d0c3e7
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS MaxTurns, Cap, MaxCrashes, CanCorrect, CanReplace,
          PerTurn, WritesFirst, PairCheck, ExactReads, NeedsPresentation

VARIABLES head, retained, focus, revision, readAt, state, attempts, sends,
          replaced, wrongKey, staleRead, lostAfterPost, crashes

vars == <<head, retained, focus, revision, readAt, state, attempts, sends,
          replaced, wrongKey, staleRead, lostAfterPost, crashes>>
records == <<head, retained, focus, revision, readAt>>
flags == <<replaced, wrongKey, staleRead, lostAfterPost, crashes>>
Final == {"presented","accepted","exhausted","read","cancelled"}
TypeOK ==
  /\ head \in 0..MaxTurns /\ retained \subseteq 1..MaxTurns
  /\ focus \in 1..MaxTurns /\ revision \in 1..2 /\ readAt \in 0..revision
  /\ attempts \in 0..Cap /\ sends \in 0..(Cap+MaxCrashes)
  /\ lostAfterPost \in BOOLEAN
  /\ crashes \in 0..MaxCrashes /\ replaced \in BOOLEAN
  /\ wrongKey \in BOOLEAN /\ staleRead \in BOOLEAN
  /\ state \in Final \cup {"absent","due","leased","held","ready","charged",
                          "sealed","transport","lost","suppressed"}

Init ==
  /\ head = 0 /\ retained = {} /\ focus \in 1..MaxTurns
  /\ revision = 1 /\ readAt = 0 /\ state = "absent"
  /\ attempts = 0 /\ sends = 0 /\ crashes = 0
  /\ replaced = FALSE /\ wrongKey = FALSE /\ staleRead = FALSE /\ lostAfterPost = FALSE

\* CodingNotices.accept/3, advance/3 and insert/4 (coding_notices.ex:13-115)
\* write one result and CodingDelivery.enqueue/2 in one Repo operation.
Commit ==
  /\ head < MaxTurns
  /\ head' = head + 1 /\ retained' = retained \cup {head'}
  /\ state' = IF head' = focus THEN "due" ELSE state
  /\ UNCHANGED <<focus, revision, readAt, attempts, sends, flags>>

\* A verified correction to an unknown outcome has a fresh delivery key.
\* This checks the prior and new attempts separately by starting a new epoch.
Correct ==
  /\ CanCorrect /\ revision = 1 /\ focus \in retained
  /\ state \in Final /\ ~replaced
  /\ revision' = 2 /\ state' = "due" /\ sends' = 0 /\ attempts' = 0
  /\ UNCHANGED <<head, retained, focus, readAt, flags>>

\* CodingNotices.read/4 (coding_notices.ex:117). A late read for the first
\* result must never clear a newer revision.
Read(r) ==
  /\ focus \in retained /\ r \in 1..revision /\ readAt < revision
  /\ ExactReads => r = revision
  /\ readAt' = revision /\ state' = "read" /\ staleRead' = (staleRead \/ r # revision)
  /\ UNCHANGED <<head, retained, focus, revision, attempts, sends, replaced, wrongKey, lostAfterPost, crashes>>

\* DeviceStore replacement after a durable claim, before the transport
\* resolves its subscription. A previously sealed packet stays on its key.
Replace ==
  /\ CanReplace /\ ~replaced /\ focus \in retained
  /\ replaced' = TRUE
  /\ UNCHANGED <<records, state, attempts, sends, wrongKey, staleRead, lostAfterPost, crashes>>

\* Alert.publish and CodingDelivery.execute({:finish,...,:live,...})
\* (alert.ex:59, coding_delivery.ex:90). A socket can accept the event
\* without the phone displaying it. Only the app can send Presented.
Live ==
  /\ state = "leased" /\ attempts = 0
  /\ state' = IF NeedsPresentation THEN "held" ELSE "suppressed"
  /\ UNCHANGED <<records, attempts, sends, flags>>

Presented ==
  /\ state \in {"held","ready","leased","due"} /\ ~replaced
  /\ state' = "presented"
  /\ UNCHANGED <<records, attempts, sends, flags>>

\* Dispatcher.drain/1 (code_dispatcher.ex:85), then its task's live
\* checks and the five-second timer. Each step below that changes a
\* durable field is one call to the home writer.
Claim ==
  /\ state \in {"due","held"}
  /\ state' = IF state = "due" THEN "leased" ELSE "ready"
  /\ UNCHANGED <<records, attempts, sends, flags>>

\* Alert.offline/2 (alert.ex:75), CodingDelivery.execute/2
\* (coding_delivery.ex:81). A reservation counts before the socket write.
Charge ==
  /\ state \in {"ready","leased"} /\ attempts < Cap
  /\ state' = "charged"
  /\ attempts' = IF WritesFirst THEN attempts + 1 ELSE attempts
  /\ UNCHANGED <<records, sends, flags>>

\* Push.notify_code/2 (push.ex:271) fixes the subscription for one send.
Resolve ==
  /\ state = "charged"
  /\ state' = IF replaced /\ PairCheck THEN "cancelled" ELSE "sealed"
  /\ wrongKey' = (wrongKey \/ (replaced /\ ~PairCheck))
  /\ UNCHANGED <<records, attempts, sends, replaced, staleRead, lostAfterPost, crashes>>

\* One APNs dispatch or PushRelay.send_once/4 (push_relay.ex:144).
Post ==
  /\ state = "sealed" /\ state' = "transport" /\ sends' = sends + 1
  /\ UNCHANGED <<records, attempts, flags>>

\* The relay may accept a packet and lose the response. The IO bound in
\* CodeDispatcher ends a wait even when no platform answer ever comes.
Settle ==
  /\ state = "transport"
  /\ attempts' = IF WritesFirst THEN attempts ELSE attempts + 1
  /\ state' \in {"accepted", IF attempts' = Cap THEN "exhausted" ELSE "due"}
  /\ UNCHANGED <<records, sends, flags>>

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
  /\ UNCHANGED <<head, focus, revision, readAt, attempts, sends, replaced, wrongKey, staleRead>>

Work == Claim \/ Charge \/ Resolve \/ Post \/ Settle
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
Witness_LostReply == ~(lostAfterPost /\ sends >= 2 /\ state = "accepted")
Witness_NewUnread == ~(revision = 2 /\ readAt = 1 /\ state = "due")
=============================================================================
