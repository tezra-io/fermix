# mobile_push: how a reply reaches the owner's phones as a notification

[Code notification recovery](../mobile_code_push/README.md) extends this
model to independent per-turn delivery, revision corrections and replacement
pairings. The chat cursor and Code receipt are independent.

**A design spec, written before the code.** It models the push contract of M51
(`docs/design/MILESTONE_51_ANDROID_COMPANION_APP.md`, decisions D20 to D22 and
§10) for one profile, which is one chat on the phone:
- the writer of a pushable row (the reply that ends a turn, or a proactive
  row), which announces the row to the live sockets and starts the row's push
  task;
- one push task per row: its decision in two steps (at once for a phone
  with no socket, 5 s later for a phone held because it had one), its
  attempts at the dispatcher, and the write of the profile's push cursor
  (`push_attempted_seq`);
- the `DeviceRegistry` and each device's socket, which carries the phone's
  `ack`;
- the push platform, the service a phone is pushed through, which holds what
  it accepted;
- each phone's app: it takes rows off its socket, announces them, and handles
  a push;
- the owner, who opens, leaves and navigates the app, and may read the reply
  on the Mac;
- the faults: an app frozen with its socket open, a dispatcher call that
  fails or whose answer is lost, and a daemon crash.

The SOURCE pins name the code that implements the design since the two
steps landed (`118363f07`, see "Re-read against the implementation"):
`Mobile.Push`, the push scheduling and the cursor's write in
`Channels.Mobile`, the `DeviceRegistry` and its acked cursor, the socket's
`ack` handler, the transport's idle timeout, the attempts of a phone's send
through the push relay (`Push.RelayLeg`, `PushRelay.send/4`), the boot step
(`Mobile.PushResume`, its place in `Mobile.Supervisor`) and the cursor's SQL.
The phone app lives in another repository and has no pin. Its rules are M51
§7, §8.2, §10 and §12.5.

Time is abstract. The task's start is "the first step has not run yet",
and its one wait of 5 s for the held phones is "the second step has not run
yet". The 2 s, 10 s and 30 s between attempts are "the next attempt has not
run yet".

**Bounds.** The one-row checks use two phones, one reply, two faults (freezes
and crashes) and three failing dispatcher calls, which is what it takes to
give a device up. One of the two phones is in `Idle`: its owner never opens
the app, so it only receives pushes. The two-row checks use one phone, two
replies, one fault and one failing call. Two replies on two phones do not fit
the one-minute bound (see "One more of each").

Every check keeps one phone outside `Idle`. The spec has no `Done` state,
because the owner of such a phone can always open or leave the app. For the
same reason deadlock checking finds nothing here by construction. A wedge
shows up as a broken `ChatAccounted` instead.

**Environment switches** (set per check):

| Switch | When `TRUE` |
|---|---|
| `SocketsCanFreeze` | The OS suspends an app with no clean close. The daemon keeps its socket registered until the 150 s idle timeout (`Session.idle_timeout_ms`, `session.ex:330`), which the WebSocket (`router.ex:53-60`) and the iroh bridge connection (`bridge_connection.ex:233-241`) both apply. |
| `DispatchCanFail` | A dispatcher call returns a transient error. |
| `AnswerCanBeLost` | The platform accepted a push and the daemon saw a timeout instead. |
| `DaemonCanCrash` | The daemon dies with push tasks in flight, and boots again. |
| `OwnerReadsElsewhere` | The owner reads the reply on the Mac. |

**Mechanism switches** (`TRUE` is the design; each is switched off by at least
one check):

| Switch | The design | Switched off |
|---|---|---|
| `DecidesOnEvidence` | D20, in two steps (`NOTIFY_ON_ACKNOWLEDGEMENT` draft 2, the owner's decision of 2026-12-10): the decision reads the read frontier and each device's acked cursor. A phone with no socket is pushed at once, and one with a socket is held and decided 5 s later, when a socket that has not acked the row counts as no socket. | **The code before the two steps** (`a451ecb8a`): one decision, and a phone whose socket is registered is not pushed, and the phones beside it are (`away_decision`, `connected_devices`). |
| `AcksAfterAnnounce` | The app acks a row once it has announced it: shown it on screen, or posted its notification. | The design's first draft: the app acks as soon as the row is persisted (PUSH-2). |
| `LocalNotify` | The app posts the notification itself for a row that arrives while its chat is off screen. | The row is only listed. |
| `NotifiedSet` | D22: the app announces an id once, whichever path brought it. | Every arrival alerts. |
| `RetriesTransient` | D21: a transient dispatcher error is retried. | **Today's code for an iPhone:** one APNs attempt, its failure logged (`after_push`, `channels/mobile.ex:730-739`). A phone's send through the relay retries; see "What the code did before the two steps". |
| `AttemptCap` | D21: at most three attempts per device. | The retry has no bound. |
| `BootCheck` | D21: a boot step reads `push_attempted_seq` and decides once for the newest unread row above it. | **The code before the two steps:** nothing ran at boot. |

**Design option** (`FALSE` is the design as written):

| Switch | When `TRUE` |
|---|---|
| `WatermarkCursor` | The cursor is the highest row below which every row concluded, and the boot step decides every row above it. See PUSH-1. |

## What holds

- Check 01, with every fault on, 231,852 states:
  - A phone alerts at most once for a reply (M51 §10, Lifecycle on the phone).
    This rests on `NotifiedSet` (check 02): a push whose answer was lost is
    sent again, and both arrive.
  - No device gets a fourth attempt (D21). This rests on `AttemptCap`
    (check 03).
  - The daemon gives a device up only after the third attempt (D21). This
    rests on `RetriesTransient` (check 04).
  - A device is skipped only on evidence: the owner read the row, or that
    phone holds it (D20). This rests on `DecidesOnEvidence` (check 05).
- Check 06, with every fault on, 231,852 states: a reply the owner has not
  read is in the end announced on every phone, held by the push platform for
  it, or given up with a logged failure (`ChatAccounted`). This rests on:
  - `DecidesOnEvidence` (check 07). With presence, a phone frozen before it
    announced the reply, its socket still registered when the decision
    runs, silences its own push, and nothing tells its owner until the app
    is opened.
  - `AcksAfterAnnounce` (check 08). See PUSH-2.
  - `LocalNotify` (check 09). A phone with the app open on another screen
    acks the row, so the daemon skips it. Only the app can tell its owner.
  - `BootCheck` (check 10). A crash between the decision and the attempt
    takes the task with it.
- Check 11, two replies on one phone with every fault on, 187,315 states:
  `ChatAccounted` still holds for the newest reply, although the cursor can
  pass an older row. This rests on `BootCheck` (check 12).
- Check 14, **hypothetical**, 186,047 states: with `WatermarkCursor` every
  unread reply is accounted for, not only the newest (`EveryRowAccounted`).
  This rests on `WatermarkCursor` (check 15). The design as written breaks the
  same rule in check 13 (PUSH-1).

`ChatAccounted` and `EveryRowAccounted` are liveness rules. They hold under
weak fairness on the push task's steps, the boot, the transport's idle
timeout and a running app's own work (its reconnect loop, taking and
announcing rows, its `ack` and its `read_state`). Nothing is assumed of the
writer, the owner, the OS, the push platform or the faults.

"Held by the push platform" is where the daemon's duty ends. Whether the push
service delivers a push it accepted is outside Fermix.

**Witnesses:**
- 16: a phone alerts for a reply the owner has already read. The decision ran
  before the read, and the phone had no socket to learn of it. The optional
  clearing push of M51 §11.7 is the design's answer.
- 17: a push is on its way to a phone that has already told its owner of that
  reply. The notified set hides it, but the push is still sent.
- 18: the second step marks a held device for a push while its socket is
  registered, because the socket's `ack` has not reached the row. This is
  the case D20 exists for.
- 19: the second step skips a held device because its socket acked the row
  in the wait. This is the case the hold exists for: without it every held
  phone could be pushed and every holds check would still pass.

**One more of each, run by hand** (no time limit, eight workers, rerun on
2026-12-10 for the decision in two steps): every holds check still holds.
Three replies, and a liveness check on three phones, were not run.

| Check | Normal bound | One more | Result |
|---|---|---|---|
| 01 | 2 phones, 1 reply, 2 faults, 3 failing calls: 231,852 states | 3 phones, one of them idle, 3 faults, 4 failing calls | holds, 153,820,783 states |
| 01 | the same | 3 phones, two of them idle, 3 faults, 4 failing calls | holds, 7,921,764 states |
| 01 | the same | 2 replies on 2 phones | holds, 143,188,937 states |
| 06 | 2 phones, 1 reply, 2 faults, 3 failing calls: 231,852 states | 3 faults, 4 failing calls | holds, 597,825 states |
| 11 | 1 phone, 2 replies, 1 fault, 1 failing call: 187,315 states | 2 faults, 2 failing calls | holds, 1,111,989 states |
| 11 | the same | 2 phones, one of them idle | holds, 4,407,752 states |
| 14 | 1 phone, 2 replies, 1 fault, 1 failing call: 186,047 states | 2 faults, 2 failing calls | holds, 950,817 states |

## What the code did before the two steps

Until the two steps landed (`118363f07`), three mechanism switches were the
code when switched off, and their checks the statement of what it got wrong.
One still is: `RetriesTransient` off, for an iPhone. The re-reads below are
kept as they were written, and name that code as today's:
- **Presence** (`DecidesOnEvidence`, checks 05 and 07). A phone whose socket
  is registered when the decision runs is not pushed, though it may not have
  announced the reply: frozen before it did, or gone before it took the row
  off its socket (M51 R18). Since `883e6e4b` the phone silences only
  itself, and the phones beside it are pushed.
- **One attempt** (`RetriesTransient`, check 04), for an iPhone. A transient
  APNs error ends the push (M51 R19). A phone's one send through the relay
  (`PushRelay.send/4`) tries the relay's `busy`, `unavailable` or
  `permission`, the gateway's 429 or 5xx, or a transport error again, at
  most three attempts, none starting a minute or more after the first: the
  retry and the cap of D21, inside one call. A wait that would reach the
  minute ends it sooner, which `GivesUpOnlyAfterThree` does not allow; the
  spec has no clock, and does not model that bound.
- **Nothing at boot** (`BootCheck`, checks 10 and 12). A crash inside the
  task's wait or between attempts loses the push (M51 R19).

Re-read on 2026-09-29 after the phone backend fix (`6d1f802f`), which changed
none of the three. What it changed around them:
- The fan-out to the sockets is `DeviceRegistry.broadcast`, a cast. The row's
  write, its announcement and the start of its task keep their order.
- A reply's push is scheduled where its request settles: `build_turn_result`
  for a request that became a turn, `Mobile.EventRouter.schedule_settled_push`
  for one that did not. A request settles on one of the two paths, so a row
  has one task.
- A proactive row is pushed only while the phone subtree runs
  (`delivered_effects`, `phone_effects` until 5e9ec545). The spec models the
  channel switched on. Since 5e9ec545 the same function previews the row's
  links whether or not the subtree runs (`LinkPreviews`), which no push rule
  reads, so nothing the spec models changed.
- An approval is now pushed too, with no content, in one attempt, and
  suppressed while any device of the profile has a socket
  (`push.ex:133-151`). The spec does not model approvals (see "Not
  modelled"); presence is wrong for them for the same reason as for a reply.

Today's app-side rules are the iOS app's and are not pinned here.

Re-read on 2026-10-17 against M60 (cues and watchers, not yet committed on
`release/0.17.0`), which staled the `mobile.ex` pin: `delivered_effects`
(`channels/mobile.ex:564-571`) skips the link-preview fetch when a send
passes `link_previews: false` (a cue run's message, M60 §9.5,
`schedule_previews`, `:573-576`). The push launch beside it is unchanged, and
no push rule reads a preview, so nothing the spec models changed. Re-read
again on 2026-10-23 for the commit of M60 (on dev `b0246d74`): that is the
only change to the pinned functions, and the comments' `mobile.ex` numbers
(13 lines low past `build_turn_result` after the move onto dev) now point at
the committed file.

Re-read on 2026-10-24 for Android push through FCM (M51 §10, on dev
`a8c399b4`), which staled the `push.ex` and `session.ex` pins and moved the
`mobile.ex` numbers. Each registered device is now pushed through its own
platform's service (APNs or FCM), which is the abstract push platform the
spec already has; an approval's push carries its id and expiry; and a phone's
`push_unregister` clears its token, so the phone is no longer registered. The
decision is unchanged (any socket of the profile suppresses the push, then the
read frontier, then one attempt per row, nothing at boot), so nothing the
spec models changed; the comments' line numbers now point at the new file.

Re-read on 2026-10-25 for the removal of direct FCM push (`dc3025a0`),
which staled the `push.ex` pin and moved the `mobile.ex` numbers. Fermix
pushes through APNs alone: an iPhone, or a phone paired before pairing
recorded a platform, is pushed as before, and an Android phone is refused by
name with a typed reason in the log before any attempt, never sent through
APNs. An approval's push carries no id or expiry again. The spec does not
model a device's platform: its devices are the phones a push service reaches.
Since `dbf03a86`, push settings that do not resolve start the channel
without the dispatcher instead of refusing its boot, which is push turned off
and also outside the spec. The decision is unchanged (any socket of the
profile suppresses the push, then the read frontier, then one attempt per row,
nothing at boot), so nothing the spec models changed; the comments' line
numbers now point at the new file.

Re-read on 2026-10-25 for `push_register`'s return to the shape engine 0.16.0
shipped, `{apns_token, environment}` (M82 D16), which staled the `session.ex`
pin. `dispatch_event` stores any phone's `apns_token` once its environment
matches the configured APNs one, as 0.16.0 did, and no longer checks the
phone's platform; Push still refuses an Android phone by name before any
attempt. The spec models neither registration nor a phone's platform: a
device is registered throughout, and its `platform` is the push service. The
`ack` clause, `terminate` and `idle_timeout_ms` are unchanged, so nothing the
spec models changed; the comments' `session.ex` numbers, which had drifted
since `e6042f1f`, now point at the committed file.

Re-read on 2026-11-02 for a reply's time, which staled the `mobile.ex` pin:
`delivered_text` and `seal_draft` hand `Output.text_done` the row the write
returned rather than its `server_seq`, so a phone's `text_done` carries the
row's time as `ts`. The event, its row and the push decisions after it are
as before, so nothing the spec models changed, and no line the spec cites
moved.

Re-read on 2026-11-09 for a phone's list channel (M85 E4), which staled the
`mobile.ex` pin: `delivered_text` passes `Output.text_done` the reply's
blocks, which a turn's reply now takes from its tools' list and place records
before its row is written, as a Mac turn's does. The row, its event, the
sockets it reaches and the push decisions after it are as before, so nothing
the spec models changed. The comments' `mobile.ex` and `session.ex` numbers,
which had drifted since the phone's call, now point at the committed files.

Re-read on 2026-11-14 for push through Fermix's relay (M99 S2, `883e6e4b`),
which staled the `push.ex`, `device_registry.ex` and `session.ex` pins. Its
decision is the one `81b3fc25` brought with direct Web Push and `c31c1804`
took away, which this spec read on 2026-11-13 and set back on its removal
(`4a805398`); the route is now the relay. What it changed, and what that
does to the model:
- **The decision is per phone.** `Mobile.Push.notify` (`push.ex:164-183`)
  leaves out each phone `DeviceRegistry` lists as connected for the profile
  (`away_decision`, `:216-225`); with none left nobody is pushed
  (`decide_away`, `:230`), else the read frontier decides for every phone
  (`read_decision`, `:235-244`), else each phone left out is pushed. Before,
  one socket of the profile silenced every phone. That is the step
  `Decision` takes with `DecidesOnEvidence` off, and the one modelled step
  that changed: `EverySocket` in place of `AnySocket`, and a phone with a
  registered socket marked `presence` alone. The design's branch is
  unchanged, so every `holds` check, witness and PUSH-1 keep their verdicts
  and state counts, and no expectation moved. Check 05 still breaks
  `SkippedOnlyOnEvidence` at the decision itself in 5 states, now with the
  phone in the owner's hand marked `presence` and the idle phone `pending`
  (both were `presence`). Check 07 still breaks `ChatAccounted`, by another
  path: the idle phone is now pushed, and the reply is lost instead on the
  phone in the owner's hand, which took the row as it connected and froze
  before it announced it, its socket still registered when the decision
  ran, so it was left out, and nothing tells its owner until the app is
  opened. That is M51 R18 narrowed to the phone itself, not a new finding.
- **Two routes, one platform.** Each phone left out has one route, by what
  it registered: the relay for a phone holding a subscription
  (`Push.RelayLeg`, one `PushRelay.send/4` each, the phones sent beside one
  another, eight at a time at most), APNs for an iPhone holding only a
  token, and a refusal by name for any other; the APNs config, off or
  broken, stops the APNs route alone. The spec does not model a phone's
  route: the push platform is whichever service the route reaches, and it
  holds what it accepted (`atPlatform`), a row's push for a day (the TTL,
  not modelled). An iPhone still gets one attempt. A relay send retries
  (What the code did before the two steps): `RetriesTransient` and
  `AttemptCap` for that route, inside one call, lost with the daemon as any
  task is (`BootCheck` off). Its one-minute bound is a clock the spec does not have. An answer
  whose word names a fault, or a status the relay does not retry, is logged
  and not tried again, terminal as `UNREGISTERED` is, and not modelled.
- **Registration.** `dispatch_event`'s `push_register` and `push_unregister`
  now write a phone's whole registration, and `push_subscribe` writes a
  relay subscription, refused where the session was not told `fcm` and
  written only when it differs from the phone's row. Of the relay's
  answers, `gone` alone clears a subscription, until the phone next
  connects. The spec models no registration: a device is registered
  throughout. The `ack` clause, `terminate` and `idle_timeout_ms` are
  unchanged.
- **The registry's new fact.** `DeviceRegistry` holds in memory whether the
  relay could be reached when last asked: `relay_outcome/2`, a cast the leg
  sends once its phones settle, and `push_relay/1`, a call the channel's
  status and Doctor make. It changes no socket entry, attach, `:DOWN` or
  broadcast, and no push decision reads it, so no variable here moves.
- **The pins** gain `push_relay_leg.ex#deliver,send_all` and
  `push_relay.ex#send,deliver,classify,classify_answer,settle,next_step,@max_attempts,@budget_ms,@retried_words`,
  the attempts the switch tables now cite for a phone sent through the
  relay. The comments' `push.ex`, `session.ex` and `device_registry.ex`
  numbers point at the commit, and `end_phone_turn`'s `event_router.ex`
  number, which `4a805398` set back to one that no longer named it, is
  `:197-202` again.

## What the spec changed in the design

- **The `ack` rule.** M51 §7 first said the app acks "as soon as the row is
  persisted locally". It now says: once the row is announced (PUSH-2).
- **The claimed rule is per chat.** M51 §10 now states `ChatAccounted` as the
  guarantee, and names PUSH-1 as what it leaves out (M51 §19 Q19).

## What the implementation must keep

Stage D2 is re-read against these, in the daemon:
- the decision reads the registry entry's acked cursor and the read frontier,
  never `DeviceRegistry.connected` alone;
- the first step pushes a phone with no socket at once and holds a phone
  with one; the second step decides the held phones alone, and there a
  socket that has not acked the row is a push;
- a socket that goes takes its acked cursor with it;
- the cursor is written after the attempts of a row conclude, never before;
- the boot step runs before the channel accepts a turn.

And in the app:
- `ack` follows the announcement;
- the notified set is read on every path that can alert: a socket row, a
  push, and a row loaded on connect;
- a row that arrives off screen is announced by the app itself.

## Findings

Both findings are about the design, not about code that runs today. Each was
found by the model checker and walked through the design text. To see a
counterexample, run `tla/bin/check.py mobile_push` and open
`tla/out/mobile_push/<check>.txt`. TLC's counterexample to a liveness rule is
not the shortest: several have the owner open and leave the app before it
connects. The paths below are the short ones.

### PUSH-1: a restart can lose the push of an older unread reply
- **Severity:** low. The owner is still told of the chat, and opening it shows
  every reply.
- **Status:** open. The owner decides (M51 §19 Q19). `EveryRowAccounted` is a
  proposed rule, so check 13 stays `violated PUSH-1` until then.
- **Checks:** 13 breaks `EveryRowAccounted`; 11 holds `ChatAccounted` in the
  same setup; 14 holds `EveryRowAccounted` with `WatermarkCursor`.
- **Two paths break the rule.** TLC reports one or the other, from one run to
  the next.
- **Counterexample, through the boot step:**
  1. Two replies are written while the phone is in a pocket. Both push tasks
     are in their wait.
  2. The daemon crashes. Both tasks are gone and the cursor is still 0.
  3. The boot step finds the newest row above the cursor and the read
     frontier, and starts one task, for reply 2.
  4. Reply 2 is pushed. Nothing is ever sent for reply 1.
- **Counterexample, through the cursor:**
  1. Two replies are written. Reply 1's task is still in its wait, or its
     first attempt failed and waits for its retry.
  2. Reply 2 is pushed and concludes. The cursor, a plain maximum, moves to 2.
  3. The daemon crashes. Reply 1's task is gone.
  4. The boot step finds nothing above the cursor.
- **Design text:** M51 §10, Retries and the restart gap: the cursor is
  "monotonic", and the boot step takes the "newest pushable row ... above both
  `push_attempted_seq` and `read_up_to_seq`".
- **Impact:** the phone shows one notification where two replies wait. With
  previews on, the owner reads the newer reply's first words and not the
  older one's. A scheduled job's report followed by an unrelated reply is the
  likely pair.
- **Choices:**
  - Keep the design and claim the rule per chat. This is the recommendation:
    one notification opens the chat, and the chat shows both replies.
  - `WatermarkCursor`: the cursor moves only past rows that concluded, and
    the boot step decides every row above it, bounded by the push TTL. It
    costs a per-row conclusion record, since a maximum no longer says which
    rows concluded.

### PUSH-2: an ack on persist silences a reply the owner never saw
- **Severity:** medium. The owner is never told of the reply on that phone,
  and with one phone is never told at all.
- **Status:** fixed in the design (2026-09-27). M51 §7 `ack` and onboarding
  gotcha 14 now say the app acks a row once it has announced it.
- **Checks:** 06 holds; 08 breaks `ChatAccounted` with the ack on persist.
- **Counterexample:**
  1. A reply is written. The app connects and persists the row.
  2. The app acks the row at once.
  3. The OS freezes the app before it has shown the row or posted its
     notification.
  4. The decision finds the row acked on that phone's socket, and skips the
     phone.
  5. The socket times out. Nothing is sent to that phone.
- **Why the window is real:** the freeze needs no bad luck. Android suspends
  a backgrounded process inside the app's 5 s grace, and a row that arrives
  in that grace is persisted by the socket's reader before the notification
  is posted.
- **Cost of the fix:** an ack that waits for the announcement arrives later,
  so a slow phone is pushed although it holds the row. The notified set hides
  that push (witness 17).

## Not modelled

- **Approvals and failed turns.** They carry no `server_seq`, and a phone
  cannot ack them. An approval takes the same two steps: a phone with no
  socket is pushed at once, and one with a socket is held and pushed 5 s
  later if the approval still waits (`Companion.Approvals.waiting/3`),
  whether or not that phone is still connected. Its push names the card by
  `approval_id`, so a phone can show nothing for a card it already holds.
  What is theirs alone (no retry past
  `expires_at`, a late approval shown as expired) is a single-call rule.
- **Registration:** `push_register`, `push_subscribe` and `push_unregister`,
  each a phone's whole registration; `UNREGISTERED` / `NOT_FOUND`, the
  relay's `gone` and its answers that name a fault, terminal before any
  retry, `gone` alone clearing the phone's registration until it next
  connects; and a device with no token. A device is registered throughout.
- **A phone's route:** the push relay for a phone holding a subscription,
  APNs for an iPhone holding a token, a refusal by name for any other. The
  push platform is whichever service the route reaches. Push turned off,
  the APNs config, which stops the APNs route alone, and what the relay said
  of itself, which the `DeviceRegistry` holds for the status and Doctor, are
  outside the spec.
- **The push TTL (24 h)** and the boot check's "younger than the TTL".
- **The plaintext, its padding and the encryption.** These are single-call
  rules, pinned by `push_vectors.json`.
- **Rows that are not pushable:** the owner's own messages, the sealed
  bubbles before the last one, and a reply that only repeats how an approval
  card ended (`echoes_approval`), the owner's own answer: its push task reads
  the row and ends there, deciding nothing.
- **The phone channel's switch.** Phones are served throughout. A row
  written while the channel is switched off has its push decided as it is
  written (`Channels.Mobile.push_row/3`): nobody, and the cursor passes over
  it, so the boot step never takes it up.
- **History paging.** A connecting phone receives every row at once.
- **What a turn is, and the Queue** (`turn_queue`, `companion_session`).
- **More than one profile.** The cursor, the read frontier and the decision
  are per profile.

## Assumptions

- **Folded steps.** Four steps fold calls together, and each says why in the
  spec:
  - `WriteRow` is the row's write, its announcement to the sockets and the
    start of its task. A crash between them leaves what a crash right after
    them leaves: a durable row with no task.
  - `Decide`, the first step, and `DecideHeld`, the second, are each the
    read of the frontier and the read of the registry. Both values only grow
    while a socket lives, and a read that lands after the decision is
    witness 16.
  - `Boot` is two Repo reads and the task starts. In the design as it will
    be built (2026-12-10), the push tasks run under a task supervisor of
    their own in the phone subtree, right after `DeviceRegistry`, and the
    boot step is the child right after it. Another app (a job's delivery
    through the Mac's channel, a call's reply, a settled request) can still
    write a row and start its task in the moment between those two children
    starting. Such a row then has two tasks, each with its own cap of three
    attempts. So in that window one row can see up to six attempts at one
    phone and two pushes, and the notified set shows it once.
    `AttemptsBounded` is per row and device, and this bound is outside it.
    Apart from that window, nothing else runs on the
    channel before it.
- **An ack lost on the way is an ack sent late.** The app's send and the
  daemon's handling are one step, and the app may ack at any moment.
- **A clean close announces first.** `Leave` requires that the app has
  announced what it took. Persisting and announcing a row takes milliseconds
  and the background grace is 5 s. A freeze has no such guard.
- **A push wakes the app.** `PushArrives` can happen whatever the app is
  doing. A push the platform never delivers is one that stays there.
- **A phone knows the read frontier only while it has a socket.** Away from
  it, a push for a row read elsewhere alerts (witness 16).

## Re-read for voice from a computer (M97 stage A, 2026-11-14)

`4c58837a` staled the `session.ex` pin of `dispatch_event`: a session opens
its call at an endpoint it builds (`call_endpoint/1`: the phone's device, or
`computer:<id>` for a linked computer's desktop session), where it passed the
device id. A desktop session now carries the app's calls bridged to the
server; a call is no state this spec reads, and the acked cursor, the read
frontier, the push decision, its retries and the boot step are as before. No
modelled step changed; the cited `session.ex` lines point at the committed
code.

## Re-read for an email draft a phone draws as a card (2026-12-04)

`1617cce4` staled the `channels/mobile.ex` pin, in `delivered_effects`: it
now hands the row's blocks to `schedule_previews`, which previews the links
`ReplyBlocks.links/2` reads from the row's text and blocks, the links the
blocks do not draw and, of a reply with email drafts, its sentence's alone.
The push launch beside it is unchanged, and no push rule reads a preview, so
no modelled step changed. The cited `channels/mobile.ex` and `session.ex`
lines had drifted before this change (`session.ex:301` was a type, not
`idle_timeout_ms`, and `:864-874` a media send, not
`schedule_request_push`); they now point at the committed code.

## Re-read for a reply that only echoes a card's end (2026-12-05)

`1e2d9471` staled the `channels/mobile.ex` pin, in `notify_timeline_row`.
Every push of a row starts there, whichever path scheduled it (a settled
request's reply, a turn's, a delivery, a voice call's): the task reads the
row for its preview, and now ends at that read, pushing nothing, when the
row's metadata carries `echoes_approval`, a reply that only repeats how an
approval card ended. Every other row goes on to `Push.notify` as before.

Whether a row is pushable is not modelled: the spec's rows are the pushable
ones, written by `WriteRow`, and the rows that are not (the owner's own
messages, the sealed bubbles before the last one) are left out. A row that
echoes a card's end joins them, as the owner's own answer repeated: its task
never reaches `Decide`, it writes nothing a modelled step reads, and the
phone takes the row off its socket when it next connects, as any row. So no
modelled step changed, and `ChatAccounted` and the per-reply properties are
about the same rows as before. The cited `channels/mobile.ex` lines point
at the committed code: they had drifted by thirteen to twenty-six lines with
the commits before this one, and `notify_timeline_row`'s by four more with
its new comment. The header and "Not modelled" name the new row among those
left out.

## The decision in two steps (2026-12-10)

The owner chose the design of `NOTIFY_ON_ACKNOWLEDGEMENT` draft 2
(`fermix-design-docs/fermix-android/`): the decision of D20, the push cursor
and the boot step, with the decision made in two steps so that a phone with
no socket is pushed as soon as today. No code changed and no pin moved: the
spec is still ahead of the code, and the three switched-off mechanisms are
still today's code.

What changed in the spec:
- `Decision` is one phone's answer: `read`, `acked`, `held` (a registered
  socket that has not acked the row) or `pending`. `Decide` is the first
  step, at once, which pushes the `pending` phones and holds the others.
  `DecideHeld` is the second step, after the one wait, for the held phones
  alone, with `held` read as a push (`SecondDecision`). A phone pushed in the
  first step is never decided again. A crash drops a held phone with the
  task, as it drops a pending one.
- With `DecidesOnEvidence` off the first step is today's whole decision and
  nobody is held, so checks 05 and 07 describe today's code as before.
- Witness 18 is now about the second step, the only one that can mark a
  phone with a socket for a push. Witness 19 is new: the second step skips a
  held phone on its ack.
- Approvals, still not modelled, take the same two steps by whether the
  approval still waits ("Not modelled").

Every check that held still holds with every fault on, every `needs` check
still breaks its rule, and PUSH-1 is still reached. The state counts moved:
checks 01 and 06 from 194,363 to 231,852, check 11 from 164,534 to 187,315,
and check 14 from 160,783 to 186,047.

Three broken second steps were planted in a copy of the spec, each run
whole:
- a second step that skips a held phone whose socket is still registered,
  acked or not: checks 01, 06, 11 and 14 break and witness 18 is
  unreachable;
- a second step that pushes every held phone, acked or not: only witness 19
  is unreachable, which is why it was added;
- no fairness on the second step: checks 06, 11 and 14 break.

## Re-read against the implementation (2026-12-11)

`118363f07` implements the design of `NOTIFY_ON_ACKNOWLEDGEMENT` draft 2,
which staled the `push.ex`, `device_registry.ex`, `session.ex` and
`channels/mobile.ex` pins. Each rule of "What the implementation must keep"
for the daemon holds in it:
- **The decision reads evidence.** `decide/3` (`push.ex:910-913`) reads the
  read frontier, then the acked cursor of the phone's registered connection,
  which `DeviceRegistry.acked/2` lists for the profile (`acked_devices`,
  `:753-764`). No push reads `DeviceRegistry.connected`.
- **Two steps.** `two_steps` (`:236-262`) runs the first step at once: a
  phone with no connection is pushed, one with a connection that has not
  acked the row is held. When a phone was held it waits once, 5 s from the
  first decision (`hold_rest`, `:247-250`), so the first step's sends never
  lengthen the hold, then decides the held phones alone (`in_step`,
  `:376-377`), where a connection that has not acked the row counts as none.
  Each step logs one line of counts.
- **A connection takes its acked cursor with it.** The cursor is a field of
  the registry entry. Only the entry's own socket moves it, and only forward;
  a new or replaced connection starts with none (`put_socket`,
  `device_registry.ex:404-432`), and the entry goes on its `:DOWN` (`:335`).
- **The cursor after the attempts.** `after_push`
  (`channels/mobile.ex:683-701`) writes it once `Push.notify` returns, the
  relay's attempts inside that call, whether the push sent or failed. A task
  whose own read failed (`push_undecided`) leaves it, as do a row the task
  could not read and a row that only echoes a card's end, which no push is
  for. The SQL keeps it monotonic and at most the newest row
  (`mobile_sql.ex:811-819`). Migration 78 adds it at each profile's newest
  row, so a home that upgrades resumes nothing older.
- **The boot step before a turn.** `Mobile.PushResume` is a child of
  `Mobile.Supervisor` whose start runs the check and returns `:ignore`. It
  comes after the push tasks' `Task.Supervisor` and before the
  `RequestCoordinator` and the carriers (`supervisor.ex:373-379`), so no turn
  or connection runs before it, and under `rest_for_one` it runs again
  whenever the push tasks restart. It looks at each profile with a phone
  timeline (at most 64, a cut logged) and starts the usual push task for the
  newest row above both cursors, if that row is pushable.

What the code adds that the spec does not model:
- **Which row is pushable.** The boot step's SQL (`push_resume_row`,
  `mobile_sql.ex:878-911`) reads it from the row, as the paths that push
  decide: one Fermix wrote, no echo of a card's end, no row of a call but a
  detached task's done row, and either answering nobody or the last bubble of
  a completed phone request. Three rows differ from the live paths: a
  deferred command's reply when the command then failed (pushed live, not
  resumed), a turn's reply when the turn outlived its request's day (the
  same), and the done row the boot writes as `failed` for a detached task
  the restart cut (never pushed live, resumed once if it is the newest
  unread row). The spec's rows are the pushable ones, so this stays outside
  it, as before.
- **A day.** The boot step resumes only a row younger than a day, as long as
  its push would live; the spec has no clock. It looks at the newest row
  alone, as `Relaunched` takes `head`.
- **Approvals** take the two steps, decided in the second by whether the
  approval still waits (`Approvals.waiting/3`), and are still not modelled.
- **A failed read** in either step decides nothing for that step's phones
  (`push_undecided`): it is logged, the cursor stays, and only the next boot
  tries again, as for a task a crash cut.

Nothing the spec models changed: `Decision`, `DecideHeld`, `Conclude` and
`Boot` are the design's branch as the 2026-12-10 section left it, and the
code is that branch. The pins gain `push_resume.ex`, `supervisor.ex#init` and
`mobile_sql.ex#advance_push_cursor,push_resume_row`, and the `channels/mobile.ex`
pin gains `after_push` and `advance_push_cursor`. The comments' line numbers
name the commit; `session.ex:325`, which had drifted from `idle_timeout_ms`,
is `:327`. The header and the switch tables name the code before the two
steps (`a451ecb8a`) where they named today's. With the comments changed,
all 19 checks ran fresh and keep their verdicts and state counts (01 and 06
231,852, 11 187,315, 14 186,047).

## Re-read for the hold's clock (2026-12-11)

`2d31ae133` changed how the hold is measured, not what it decides. The wait
is handed the milliseconds left until 5 s after the first decision, read from
an injected clock (`hold_rest`, `now_ms`), so a test runs the real arithmetic;
a first step that took longer than the hold, a relay retrying another phone,
waits no more, and the moduledoc now says so instead of saying the first
step's sends never lengthen the hold. A step with no registered phone logs
nothing. `Decide`, `DecideHeld` and `Conclude` are unchanged, and so is every
check's expectation.

What the re-read corrected in the text:
- The `push.ex` line numbers in the comments name `2d31ae133`, and
  `DecideHeld` says the wait ends 5 s after the first decision.
- Five `channels/mobile.ex` citations in `WriteRow` were five lines high, and
  had been since before `a451ecb8a`: `delivered_text` is `:552-557`,
  `emit_after_commit` `:619-624`, `broadcast` `:848-861`,
  `schedule_request_push` `:964-974`, and the delivery functions
  `:540-582`.
- The `mobile_sql.ex` pin gains `max_merge_push_cursor`, whose
  `MIN(MAX(push_attempted_seq, ?), ?)` is what `Conclude` cites as monotonic
  and at most the newest row, and `history_head`, which bounds it.
- Checks 05, 07 and 10 name the code before the two steps (`a451ecb8a`)
  where they still named it as today's.
- *Not modelled* names `Approvals.waiting/3`, and says that an approval's push
  names no approval, so a phone cannot match it to a card it already holds.

With the comments and checks changed, all 19 checks ran fresh and keep their
verdicts and state counts (01 and 06 231,852, 11 187,315, 14 186,047).

## Re-read for the approval's id and the phone channel's switch (2026-12-12)

`a73ab652e` takes two of the owner's decisions, which staled the `push.ex`,
`push_resume.ex`, `channels/mobile.ex` and `event_router.ex` pins (and renamed
two functions the `channels/mobile.ex` pin names). Function by function:
- **`Push`** carries an approval's `approval_id` inside the push's fields, into
  the relay's sealed message and the APNs encrypted object, so a phone can
  match the push to a card it holds. Who is pushed, and when, is unchanged.
- **`Channels.Mobile.push_row/3`** is the one decision for a row a push could
  be for, as it is written: with phones served it schedules the push task, as
  `schedule_push` was called before; with the channel on and its subtree not
  running it does nothing and leaves the row to the boot step, as before; with
  the channel switched off it moves the push cursor past the row, so the boot
  step never takes it up. Every writer goes through it: a delivery
  (`maybe_push_delivered`, `delivered_effects`), a phone turn's reply
  (`push_request_reply`, which was `schedule_request_push`), a request
  `EventRouter` settles (`schedule_settled_push`), and the Mac chat's and a
  call's writers (`channels/companion.ex`, unpinned here).
- **`Mobile.PushResume`**'s moduledoc says a row written while the channel was
  switched off is never among the rows it looks at.

No step, variable or check changed: the spec serves the phones throughout,
and *Not modelled* now names the switch. One divergence noted in "Re-read
against the implementation" is gone: the done row the boot writes for a
detached task the restart cut is now decided as it is written, like every
task's end (`Companion.write_call_row/3`), instead of being left to the next
boot step. *Not modelled* says an approval's push names its card.

The citations moved with the code and name the same lines: in `push.ex`,
`decide/3` is `:934-937`, `notify` `:209-223` (a line longer for the
`approval_id` field), `two_steps` and its helpers `:252-279`, `step`
`:298-317`, `decide_step` `:360-367`, `in_step` `:397-398`, `hold_rest`
`:273-276`, `acked_devices` `:774-785`, `read_frontier` `:832-840`,
`list_registered_devices` `:842-849`, `send_relay` `:520-539` and `dispatch`
through `handle_dispatch_result` `:590-620`; in `channels/mobile.ex`, the
delivery functions are `:589-628`, `build_turn_result` `:191-197`,
`push_request_reply` `:1011-1021`, `emit_after_commit` `:665-670`, `broadcast`
`:895-908`, `push_row` `:426-450`, `schedule_push` `:397-402`, the launch
`:686-708`, `delivered_text` `:601-606` and `after_push` `:730-748`
(`:730-739` in the table above); `schedule_settled_push` is
`event_router.ex:191-218`; `PushResume`'s check is `push_resume.ex:55-108`;
and `mobile_sql.ex`'s `advance_push_cursor` and `push_resume_row` moved one
line, to `:812-820` and `:879-912`, under a corrected comment.

Re-read on 26 December 2026 after `8837b2f0f`, which staled the
`session.ex` pin of `terminate`: a phone's session writes one line to the
log as it ends, before it releases anything. It still leaves the registry
and drops its acked cursor in the same call, so no modelled step changed.
The cited `session.ex` lines point at the committed code.
