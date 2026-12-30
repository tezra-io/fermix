# reminder_delivery: Temporal reminder claims, sends and recovery

Models the Temporal reminder rail for one reminder occurrence:
`Temporal.Scheduler` (the single claimer), a `DeliveryWorker` per claim, the
send process each worker spawns, linked to it, under its watchdog
(`ChannelSend.with_timeout`), the platform, the owner's edit or cancel, and every
recovery path: the `:DOWN` handler, the boot sweep, the 60 s monitor check and
the 60 s validity page. One occurrence with up to five attempts covers the
interleavings that matter: the scheduler keys every claim, recovery and
refusal by row, and a second row would add nothing but the other rule's
`superseded` marking, which the spec folds into `expired`.

Time is two booleans, `due` (`ready_at` has passed) and `valid` (`valid_until`
has not). Retry delays and backoff are abstract: a retry is "not due yet", and
whether it still fits inside the validity window is a free choice while the
window is open. Faults come from a budget (`MaxFaults`). The checks use three
worker slots with two faults, so a send orphaned by a restart (with
`SendsDieWithWorker` off) never blocks the next claim. The slot bound
(`FreeSlots`) reads send-process state the scheduler cannot see, so it is the
spec's bound, not scheduler logic. `TypeOK` carries one sanity clause,
`SlotBoundNeverBinds`, which asserts on every check that the bound never blocks
a claim. It is a check on the spec, not a Fermix rule, which is why it needs no
mechanism check.

**Environment switches** (set per check):
- `PlatformDedupes`: the platform drops a second message with the same
  `proactive_key`. Only the companion timeline does, for the mobile and
  companion channels (`output.ex:397-399` → `mobile_sql.ex:509-519`), and
  neither is a reminder platform (see the plan hypotheses).
- `PlatformCanBeSlow`: the platform can answer after the watchdog fired, and can
  still show a message Fermix gave up on.

This computer (M76), the `computer` platform, is a reminder platform that
neither dedupes (its adapter ignores `proactive_key`) nor answers inside the
watchdog for certain (the Mac app is opened on demand), so it is the worst
case the core checks already run (`PlatformDedupes = FALSE`,
`PlatformCanBeSlow = TRUE`): a timed-out post the app still shows is the
known "duplicates without dedupe" below. Its delivery is one `ChannelSend`
attempt like every platform's, so nothing here models it separately.
- `WorkersCanCrash`: a worker exits before settling: a raise before the send, or
  its settlement Repo call returns an error and rolls back
  (`delivery_worker.ex:197-200`, `:66`).
- `SchedulerCanRestart`: the scheduler crashes while the BEAM stays up. Any
  earlier child of the flat `:rest_for_one` list (`Repo`, `MainAgent`,
  `JobScheduler`, …; `application.ex:427-519`) restarts it too. A scheduler
  Repo call that times out no longer does: it returns an error (see
  `RepoCanFail`).
- `DaemonCanCrash`: the whole daemon dies and boots again.
- `RepoCanFail`: a scheduler Repo call returns an error. Either nothing was
  written (its transaction rolled back, a recovery or the boot sweep, or the
  Repo turned a late claim away unrun: the row is unchanged), or it timed out
  and its request still runs later (the claim, `ClaimTimesOut`; see "Repo call
  timeouts" under Assumptions).
- `OwnerCanChange`: the owner edits or cancels the event.
- `DownHandledBeforeRetryDue`: a timing fact, not a code mechanism. A worker
  that settles a retry exits at once, so its `:DOWN` reaches the scheduler long
  before the retry's `ready_at` (at least 60 s later, `delivery.ex:29`,
  `delivery_worker.ex:130`). `delivery.ex:29` is a delay, not an ordering the
  code checks, so this cannot be a `needs` check. It is `TRUE` in every check
  except 20, which shows what breaks without it.

**Mechanism switches** (`TRUE` is the real code; each is switched off by at
least one check):
- `AttemptCap`: `@max_attempts 5` (`temporal_sql.ex:24`), enforced by the claim
  (`:1573`, `:1593`), `apply_retry` (`:1117`), the boot sweep (`:1187`) and the
  schema `CHECK` (`:255`). The layers are redundant; the switch turns off all
  of them.
- `ClaimRequiresPending`: the claim takes only pending rows. The load-bearing
  filter is the due scan's `status = 'pending'` (`temporal_sql.ex:1573`). The
  per-row re-read (`:1593`) and the UPDATE's `WHERE status = 'pending'`
  (`:1033`) repeat it inside the same Repo callback (`repo.ex:3134-3137`), where
  no other writer can interleave, so removing only them would change nothing.
- `WorkersDieWithScheduler`: `DeliverySupervisor` starts after the scheduler
  under `:rest_for_one` (`application.ex:527-528`, `:290`).
- `SendsDieWithWorker`: a worker's send process is spawned linked to it
  (`Process.spawn(fun, [:link, :monitor])`, `channel_send.ex:219-224`), so a
  worker killed mid-send takes its send with it. Off, it is the code before the
  REMIND-2 fix: the send is `spawn_monitor`ed, not linked, and outlives its
  worker.
- `ResetSkipsMonitored`: the 60 s check leaves rows with a monitored worker
  alone (`scheduler.ex:534-537`).
- `RecoverSkipsSettled`: recovery leaves a row that is no longer `delivering`
  untouched (`temporal_sql.ex:1099-1102`).
- `RefusesWhileDelivering`: edit and cancel refuse while a row is `delivering`
  (`temporal_sql.ex:1554-1562`, called at `:589` and `:633`).
- `StableKey`: `proactive_key` is the row id on every attempt
  (`delivery.ex:68-70`).
- `HasWatchdog`: the worker kills its send after `timeout_ms`
  (`channel_send.ex:239`, `kill_and_drain/3` at `:284-300`).
- `ClampsWatchdog`: `timeout_ms = min(60 s, valid_until - now)`
  (`delivery_worker.ex:102-110`).
- `BoundaryExpires`: the 60 s page expires pending rows past `valid_until`
  (`scheduler.ex:411-427` → `temporal_sql.ex:1203-1240`).

**What holds:**
- Check 01, with every fault on (no dedupe), 7,173 states:
  - No sixth attempt (`scheduler.ex:332-335`). This rests on `AttemptCap`
    (check 02).
  - Never two workers for the row (`delivery_supervisor.ex:5-10`,
    `application.ex:520-528`). This rests on `ClaimRequiresPending` (check 03),
    `WorkersDieWithScheduler` (check 04) and `ResetSkipsMonitored` (check 05),
    and on the timing fact `DownHandledBeforeRetryDue` (check 20).
  - Never two sends for the row either (the premise of M30 §19.10's no-lease
    design). This rests on `SendsDieWithWorker` (check 18): unlinked, a
    restart orphans the send, the boot sweep re-pends the row, and the
    re-claim starts a second send beside it.
  - A scheduler restart leaves no send running (M30 §6.3 :339,
    `channel_send.ex:98-105`; the unlink-to-kill residual below is under the
    spec's step granularity). This rests on `SendsDieWithWorker` (check 24).
  - No edit or cancel is accepted while a send process runs (`registry.ex:682-685`,
    M30 §16 :1496). This rests on `RefusesWhileDelivering` (check 29) and
    `SendsDieWithWorker` (check 26: unlinked, the boot sweep sets the row back
    to `pending` while the orphan still sends, and the edit is accepted).

  Before the REMIND-2 fix the same check covered 57,661 states: most of them
  were orphaned sends.
- Check 06, **hypothetical**: no reminder platform reads `proactive_key`
  (`registry.ex:48`, enforced at `:1448` and `:1493`). With every fault on and a
  platform that deduplicates, the user sees the reminder at most once (5,223
  states). This rests on `StableKey` (check 07).
- Check 08, with no faults and a platform that answers inside the watchdog, 268
  states:
  - The user sees the reminder at most once. This rests on
    `RecoverSkipsSettled` (check 09): without it, the `:DOWN` after a normal
    exit resets a delivered row and it is sent again.
  - No reminder reaches the user after an accepted edit or cancel. This rests
    on `RefusesWhileDelivering` (check 10).
  - No edit or cancel is accepted while a send process runs. This rests on
    `RefusesWhileDelivering` (check 11). This claimed rule also holds with
    every fault on (check 01). The stronger proposed rule, which also counts a
    request still at the platform, breaks (REMIND-3, check 28).
- Check 12, with every fault on, 7,173 states: no send process is still
  running past `valid_until` (`delivery_worker.ex:11-13`). This rests on
  `ClampsWatchdog` (check 13) and `SendsDieWithWorker` (check 25: unlinked, a
  restart leaves the send with no watchdog, and it can still be running, or not
  even have reached the platform, after `valid_until`). The clamp itself is
  written as a guard on the clock (`Expire` cannot fire while a worker waits on
  its send), so what this check verifies is narrower: **no fault leaves a send
  without its worker**, a scheduler restart included since the fix. The rule
  covers the send process only. A request already at the platform can still
  land after the boundary (REMIND-3's tail), and near the boundary the clamp
  shortens the watchdog enough that an ordinary platform latency can outlast
  it.
- Check 14, with every fault on: the reminder always ends delivered, failed,
  expired or cancelled, and stays there (7,173 states). Weak fairness covers:
  - the scheduler's steps and timers, and the due timer;
  - each worker's next step, its watchdog included;
  - a live send process sending its request, and taking an answer the platform
    has already given.

  None applies to the platform deciding or processing a late request (its
  slowness lives there), the owner, the clock passing `valid_until`, or faults.
  This rests on `HasWatchdog` (check 15: a platform that never answers wedges
  the worker) and `BoundaryExpires` (check 16: a pending row past `valid_until`
  is never claimed again).

**The claimed refusal rule.** The review asked for the literal claim, "an edit or
cancel is refused while the row reads `delivering`", to be dropped as a
property. The refusal and the write are one Repo call
(`temporal_sql.ex:587-599`, `:631-639`), so the property held by construction.
That single-call fact belongs in ExUnit. The spec checks what the refusal is
for instead. `registry.ex:682-685` tells the owner "Wait for the attempt to
finish", and M30's failure table (`:1496`) says the owner "retries after the
bounded attempt", so the claimed rule is `NoChangeWhileSendRunning`: no change
is accepted while a send process runs. M30 §7.3 (`:615-620`) scopes the refusal
to that bounded attempt and disclaims recall, so the stronger
`NoChangeWhileRequestAtPlatform`, which also counts a request the attempt
abandoned at the platform, is a proposed rule (REMIND-3).

**Witnesses and the timing check:**
- 17: a `delivering` row that no worker holds and no `:DOWN` will recover,
  with the scheduler up, which only the 60 s monitor check can reset. The
  shortest path is a claim that times out but still lands (`ClaimTimesOut`,
  three states). A `:DOWN` recovery that rolls back reaches it too, as does a
  restart between the claim and the worker's start followed by a boot sweep
  that rolls back (`scheduler.ex:219`).
- 19: a row claimed while valid reaches its worker after `valid_until` (claim,
  then the boundary passes, then `handle_continue`), a path
  `delivery_worker.ex:160-163` calls impossible (see the drift note).
- 20: with `DownHandledBeforeRetryDue = FALSE`, `SingleWorker` breaks in 14
  states. A worker settles a retry, the retry comes due and is claimed before
  the old `:DOWN` is handled, then that `:DOWN`'s `recover_row` resets the new
  claim under its live worker, and a third claim starts a second live worker.
  This is a reachable check, not a finding: the real timing makes it
  impossible today.

Check 18 was a witness of two sends running at once. Since the REMIND-2 fix
that never happens, so it became `OneSendAtATime`'s mechanism check.

**One more of each, run by hand** (four slots, three faults): every holds check
still holds.

| Check | Normal bound (3 slots, 2 faults) | +1 (4 slots, 3 faults) |
|---|---|---|
| 01 | 7,173 states | 9,652 states |
| 06 | 5,223 states | 7,023 states |
| 08 | 268 states | 268 states (no faults, so one slot is ever used) |
| 12 | 7,173 states | 9,652 states |
| 14 | 7,173 states | 9,652 states |

## Plan hypotheses (TLA_PLUS_MODELS.md §4.4)

- **Duplicates without dedupe, from a retryable `:delivery_timeout` after the
  platform accepted:** confirmed, REMIND-1 (check 21).
- **Duplicates without dedupe, from a crash after the send but before
  settlement:** confirmed, REMIND-1. Check 22 covers a worker whose settlement
  write fails, and check 23 a daemon crash. Before the REMIND-2 fix a
  scheduler-only restart duplicated by a second route too: the orphaned send
  ran beside the re-claimed row's send. The link removed that route (check
  18). A request already at the platform when the restart kills its send is
  still shown, and the re-claim sends again: REMIND-1's accepted duplicate.
- **At most once holds with dedupe:** true in the spec (check 06), but no real
  reminder runs in that configuration. Reminder targets are limited to
  `telegram slack discord signal whatsapp` (`registry.ex:48`, enforced at
  `:1442` and `:1487`). The only adapters that read `proactive_key` are mobile
  and companion, both through `output.ex:397-399`. The `temporal:<id>` key that
  `delivery.ex:53` attaches to every send is ignored by every platform a
  reminder can reach.
- **Never attempt six, never two workers:** both hold (check 01), each covered
  by its mechanism checks.
- **Edit and cancel refused while a delivery is in progress:** the status check
  holds by construction (see "The claimed refusal rule"). What the refusal is
  for, no change accepted while a send process runs, holds with every fault on
  (check 01) since the REMIND-2 fix. A request still at the platform after its
  attempt settled is REMIND-3, accepted by design.
- **Every due reminder ends delivered, failed or expired:** holds (check 14),
  with `cancelled` added as the owner's own end state.

## Findings

Every finding below was confirmed by walking the counterexample through the
code on `dev`. None has been reproduced on a running daemon. To see a
counterexample, run `tla/bin/check.py reminder_delivery` and open
`tla/out/reminder_delivery/<check>.txt`.

### REMIND-1: a send the platform accepted is sent again (at-least-once)
- **Severity:** low. The design chooses it and documents it, and no reminder
  platform deduplicates.
- **Status:** accepted by design (M30 §11.5 :1173-1196, §16 :1485, §19.9
  :1751-1755). `AtMostOnce` is a proposed rule, so checks 21-23 stay
  `violated REMIND-1` as the record of the accepted window.
- **Checks:** 21 (16 states), 22 (16 states), 23 (14 states).
- **Counterexample:**
  - Check 21: the platform shows the reminder, but its answer outlasts the
    watchdog. The worker settles `:delivery_timeout` as a retry, the row is
    claimed again after the delay, and the second send is shown too.
  - Check 22: the platform shows it and answers `:ok`, but the
    `temporal_reminder_delivered` write returns an error. The worker exits
    abnormally, the `:DOWN` recovery returns the row to pending, and it is sent
    again.
  - Check 23: the daemon dies after the platform showed the reminder. The boot
    sweep returns the row to pending with its old `ready_at`, and it is claimed
    and sent again at once.
- **Code:**
  - The watchdog reports `:delivery_timeout` without knowing whether the request
    landed (`channel_send.ex:239`, `:284-300`), and that result is retryable
    (`error.ex:195`, `delivery_worker.ex:121-138`). A result the send posted
    just before the kill is discarded too, so a send that did deliver can still
    be reported as a timeout and sent again.
  - A failed settlement exits with `{:settlement_failed, _}`
    (`delivery_worker.ex:66`, `:197-200`). `recover_row` then applies the retry
    rules to the still-delivering row (`temporal_sql.ex:1104-1126`).
  - The boot sweep keeps `ready_at` (`temporal_sql.ex:1191`, in `sweep_row`,
    `:1182-1193`), so the row is due again at once.
- **Other accepted duplicate paths the spec folds into the watchdog or leaves
  out:**
  - the HTTP client's own receive timeout (Req's 15 s default;
    `telegram.ex:577-580` sets none), which returns a retryable
    `{:transport, :timeout}` (`error.ex:169-173`, `:194`) and is the usual way
    an attempt gives up on a request the platform may already hold, as are a
    connection reset after the write and signal-cli's own timeout
    (`signal.ex:544-547`);
  - `HttpClient.request`'s one immediate retry on `:closed`/`:econnrefused`
    (`http_client.ex:75-77`), which can duplicate inside one attempt (M30 §11.5
    :1181-1186);
  - a multi-chunk message that fails on a later chunk and is re-sent whole
    (`telegram.ex:182`, `signal.ex:96-103`).
- **Impact:** the user gets the reminder twice. The same timeout can also
  settle a row the user did see as `failed` (on the fifth attempt, which
  `event_list` reports as a failed delivery, `temporal_sql.ex:1467-1472`) or
  `expired` (near `valid_until`); §11.5's ambiguity clause covers that too.
- **Why by design:** marking the row delivered before the send would lose
  reminders in the opposite crash window (M30 §11.5 :1193-1196), and no reminder
  platform offers an idempotency key.

### REMIND-2: a scheduler restart kills the worker but not its send
- **Severity:** low. The trigger is rare (a restart during a send) and the
  outcome bounded (one extra, late or obsolete reminder). It contradicted the
  premise M30 §6.3 and §19.10 rest on.
- **Status:** fixed (d514e149). The send process is linked
  to its caller.
- **Checks:** the old checks 24, 25 and 26 and witness 18 are now the
  `SendsDieWithWorker` mechanism checks 24, 25, 26 and 18: their rules
  (`RestartKillsSends`, `SendEndsBeforeBoundary`, `NoChangeWhileSendRunning`,
  `OneSendAtATime`) hold in checks 01 and 12 with every fault on, and break
  with the link switched off.
- **Counterexample (before the fix):** a worker starts its send, and the
  scheduler restarts before the send answers. `:rest_for_one` kills the worker,
  but its send process keeps running (check 24). The send has no watchdog
  left, so it can still be running, or not even have reached the platform,
  after `valid_until` (check 25). The boot sweep sets the row back to
  `pending`, so the owner's cancel is accepted while the orphaned send is still
  running (check 26), and the re-claimed row's send runs beside it (witness 18).
- **Code (before the fix):**
  - `ChannelSend.with_timeout` ran the adapter call in a `spawn_monitor`ed
    process. It was not linked to the worker, and no supervisor owns it.
  - The worker does not trap exits, so the `DeliverySupervisor` shutdown under
    `:rest_for_one` (`application.ex:270-271`, `:301`) kills it at once, inside
    the watchdog's `receive`.
  - The watchdog is the worker's own `receive … after`, so the orphan was
    bounded only by the HTTP client's own timeouts (for example the 15 s pool
    checkout, `http_client.ex:68`).
  - The refusal sees only the status column (`temporal_sql.ex:1554-1562`),
    which the boot sweep has already set back to `pending`
    (`temporal_sql.ex:1182-1193`).
- **Fix** (`monitored_call/2`, `channel_send.ex:219-300`), shared by every
  `with_timeout` caller:
  - The send process is spawned linked and monitored in one atomic call
    (`Process.spawn(fun, [:link, :monitor])`, `:224`), so a worker killed
    mid-send (a restart, a clean daemon stop, a `DeliverySupervisor` crash)
    takes its send with it.
  - The link carries only that direction. `report/1` catches every raise,
    throw and exit in the send and returns it as a value, logged with a bounded
    message (`:248-258`), so the send always exits `:normal` and a crashing
    adapter still gives the terminal `{:error, {:delivery_crashed, _}}`.
  - Every exit of the wait releases the send the same way: unlink, flush a
    `{:EXIT, pid, _}` a trapping caller may hold, demonitor with `:flush`
    (`release/2`, `:264-269`).
  - The watchdog unlinks before it kills, waits for the killed send's `:DOWN`
    (`:kill` cannot be trapped, so it always arrives), then drops any result
    the send posted before it died (`kill_and_drain/3`, `:284-300`). This also
    closes a stray `:DOWN` the old zero-timeout flush left in the caller's
    mailbox.
- **Tests:** `channel_send_test.exs`: "the send process dies with its caller";
  "regression: nothing of a finished send is left in a trapping caller's
  mailbox". `temporal/delivery_worker_test.exs`: "a worker torn down mid-send
  takes its send with it" (the row stays `delivering` for the boot sweep).
- **Residual:** a caller killed in the few instructions between the watchdog's
  unlink and its kill (`channel_send.ex:281-287`) leaves its send unlinked,
  bounded only by the send's own client timeouts. It is below this spec's step
  granularity. A request already at the platform when its send is killed is
  still processed there: that is REMIND-1 and REMIND-3, which no process
  change can recall.

### REMIND-3: the refusal ends when the attempt settles, not when the platform is done
- **Severity:** low. The platform has to process a request after Fermix gave up
  on it, and the owner has to change the event inside that tail.
- **Status:** accepted by design (M30 §7.3 :609-614, §16 :1490).
  `NoChangeWhileRequestAtPlatform` and `NoReminderAfterChange` are proposed
  rules, so checks 27 and 28 stay `violated REMIND-3`.
- **Checks:** 28 (9 states), 27 (10 states).
- **Counterexample:** the send reaches the platform, and the watchdog fires
  before the platform answers. The worker settles the row as a retry (here it
  no longer fits, so `expired`). The owner edits the event, which is accepted
  because nothing is `delivering`, although the request is still at the
  platform (check 28). The platform then shows the old reminder (check 27).
- **Code:**
  - The watchdog kills the send process but cannot recall a request already at
    the platform (`channel_send.ex:284-300`). In practice the usual give-up is
    not the 60 s watchdog but the HTTP client's own 15 s receive timeout,
    which ends the attempt the same way (see REMIND-1).
  - The refusal checks only for `delivering` rows
    (`temporal_sql.ex:1554-1562`), and it tells the owner to "Wait for the
    attempt to finish" (`registry.ex:676-679`), which is exactly when it stops
    refusing.
  - A daemon crash with a request in flight opens the same window.
- **Impact:** after the owner moved or cancelled the event, they can still
  receive the reminder for the old one. That looks the same as a reminder the
  platform delivered just before the edit, which no design can prevent.
- **Confidence:** needs a platform that shows a request after Fermix's attempt
  abandoned it, and the owner's change accepted inside that delay. With
  ordinary platform latency the gap is sub-second; near `valid_until` the
  clamped watchdog can be milliseconds long, which widens it. Signal cannot
  do this: CommandHost ends signal-cli when the send process dies
  (`command_host.ex:22`, `:118`, `:313`).
- **Why by design:** M30 §7.3 says "A channel send cannot be recalled once it
  starts, so Fermix asks the owner to retry the mutation after the bounded send
  attempt finishes instead of pretending it revoked an external side effect."
  A time-based cool-down after an ambiguous attempt could not bound the
  platform's delay either, and would be a second guard beside the status guard.
- **Why a separate ID from REMIND-2:** REMIND-2 was an orphaned send process
  with no watchdog; the fix linked it. REMIND-3 happens with every process
  behaving as designed: the request has left Fermix, and no process change can
  recall it.

Re-read on 2026-10-17 after every row's links became previewed (5e9ec545):
`mobile.ex` moved its preview code to `LinkPreviews` and previews a delivered
row whether or not the phone subtree runs, `mobile_sql.ex` keeps a preview's
optional `link`, and `output.ex` carries it. The proactive dedupe the spec
cites (`output.ex:279-281`, `mobile_sql.ex:377-387`) is unchanged, and no
reminder platform is either channel, so nothing the spec models changed.

Re-read on 2026-10-17 against M60 (cues and watchers, not yet committed on
`release/0.17.0`), which staled the `application.ex` and `mobile.ex` pins:
- `application.ex`: the cue subsystem's supervisor
  (`maybe_cues_supervisor/0`, `:284`, `:507-513`) joins the core tree as its
  LAST child, after the harness, realtime, computer-use, computer-history and
  skill-curation children. It is absent under `:test` and wherever
  `Cues.enabled?/0` is false. The children the spec relies on keep their
  order (`Repo` … `JobScheduler`, then `TemporalScheduler` and
  `DeliverySupervisor`, `:249`, `:263-265`), so a
  temporal scheduler crash still tears down the delivery supervisor and its
  workers first. It now also restarts the cue subtree, which runs no reminder
  code, and a crash inside the cue subtree (its own supervisor is
  `one_for_one` over its intake and filtering groups and its sweeper)
  restarts nothing the spec models.
- `mobile.ex`: `delivered_effects` (`:624-628`) skips the link-preview fetch
  when a send passes `link_previews: false` (a cue run's message, M60 §9.5).
  A reminder send passes no such option, the proactive dedupe the spec cites
  is unchanged, and no reminder platform is either channel.

Nothing the spec models changed. Re-read again on 2026-10-23 for the commit
of M60 (on dev `b0246d74`): the same two changes, nothing else in the pinned
code. The comments' `application.ex` and `mobile.ex` numbers had drifted
before M60 too (`:274` named the computer-use child, not the strategy); they
now point at the committed file.

Re-read on 2026-10-24 for Android push through FCM (on dev `a8c399b4`), which
staled the `mobile.ex` pin: `send_approval` now hands the approval's id and
expiry to its push. No delivery path the spec models (the reminder's send, its
row, its push launch) changed.

Re-read on 2026-10-25 for the removal of direct FCM push (`dc3025a0`),
which staled the `mobile.ex` pin again: `send_approval` no longer hands its
push an id and expiry. No delivery path the spec models changed.

Re-read on 2026-11-01 for companion protocol 7, which staled the `mobile.ex`
pin: `command_catalog/0` moved to `Gateway.Commands.Registry.catalog/0`, the
one command list both companion wires now send, and nothing else in the file
changed. No delivery path the spec models changed.

Re-read on 2026-11-02 for a message's origin, which staled the `mobile.ex`
and `output.ex` pins: a media row now stores the `origin` a scheduled job's
or a cue's send names, and `persist_output` checks a given origin before it
writes. A reminder's send names no origin, so its row, its proactive dedupe
and its push are as before; the comment's `output.ex` numbers moved with the
code. No delivery path the spec models changed.

Re-read on 2026-11-02 for earlier messages' origin, which staled the
`mobile_sql.ex` and `application.ex` pins: `MobileSql` gained a read of the
rows a job's or a cue's run sent with no origin and a write of their
metadata, made only while it is still what was read, and the core tree a
`:temporary` task (`Companion.OriginBackfill`) that runs them at start.
Neither touches a reminder's `temporal:` row, the proactive append or its
dedupe, and the temporal scheduler and its delivery supervisor keep their
order; the comments' `application.ex` and `repo.ex` numbers moved with the
code. No delivery path the spec models changed.

Re-read on 2026-11-02 for a reply's time, which staled the `mobile.ex` and
`output.ex` pins: a turn's `text_done` now carries its row's time as `ts`,
taken from the row its write returned. A reminder is delivered as a `row`,
never a `text_done`, so its row, its proactive dedupe and its push are as
before; the comments' `output.ex` numbers moved with the code. No delivery
path the spec models changed.

Re-read on 2026-11-09 for a phone's list channel (M85 E4), which staled the
`mobile.ex` pin: a phone turn's reply now carries the blocks of its list and
place records, and a phone's message says when its list channel draws lists.
A reminder is delivered with no `turn_id`, so it takes no records and its
row, proactive dedupe and push are as before. The spec cites no `mobile.ex`
line. No delivery path the spec models changed.

Re-read on 2026-11-10 for the computers' registry (M97), which staled the
`application.ex` pin: the core tree gained `Computers.Registry`, a
primary-only process after `Companion.OriginBackfill` and before the
snapshot scheduler, which keeps what the home's computers offer in files
under `device/computers/`. It starts after the temporal scheduler and its
delivery supervisor, which keep their order, so a crash of it reaches
neither, and it touches no `temporal:` row. The comments' `application.ex`
numbers had drifted before this change (`:183` named a sidecar call, not the
strategy at `:185`); they now point at the committed file. No delivery path
the spec models changed.

Re-read on 2026-11-10 for the server's calls and the release table (M97),
which staled the `application.ex` pin: the core tree gained
`Computers.Calls` (the invocations the server waits on from the home's
computers) and `Home.ReleaseTable` (the release table an Always On server's
update chooses from), both primary-only, after `Computers.Registry` and
before the snapshot scheduler. They start after the temporal scheduler and
its delivery supervisor, which keep their order, so a crash of either
reaches neither, and they touch no `temporal:` row. The commit's new alias
moved every cited `application.ex` line down by one; the comments point at
the committed file. No delivery path the spec models changed.

Re-read on 2026-11-11 for the server's use of a computer's screen and
Messages (M97, `26196634`), which staled the `error.ex` and `application.ex`
pins:
- `error.ex`: one more permanent kind, `:carrier_away`, which the iMessage
  adapter returns at once when the Mac that carries Messages for the server
  is asleep or offline. `retryable?/1` answers false for it, as for every
  permanent kind, so a reminder sent over iMessage while that Mac is away
  ends `failed` on its first attempt: the spec's `"permanent"` answer, whose
  path (`settle_failed`) is unchanged. The comments' `error.ex` numbers moved
  down by four with the new lines.
- `application.ex`: the computer-use supervisor now also starts on an engine
  that drives a computer's screen or has its own driven by its server, and
  `ComputerUse.Seat` (this computer's screen while its server drives it)
  joins the tree beside it on a linked computer. Both start after the
  temporal scheduler and its delivery supervisor, which keep their order, so
  a crash of either reaches neither, and neither touches a `temporal:` row.
  The commit's new alias moved every cited `application.ex` line down by
  one; the comments point at the committed file.

No delivery path the spec models changed.

Re-read on 2026-11-11 for computer history on every computer (M97,
`826ba83a`), which staled the `application.ex` pin: the computer-history
supervisor is now started with the engine's role, on every primary whatever
its platform and on a device only where this system has a recorder. It keeps
its place after the temporal scheduler and its delivery supervisor, which
keep their order, so a crash of it reaches neither, and it touches no
`temporal:` row. The change touched only that child's line and the function
below the tree, so every cited `application.ex` line is where it was. No
delivery path the spec models changed.

Re-read on 2026-11-11 for the review's fixes (`c6fe1c48`), which staled the
`application.ex` pin with two comments inside `supervision_children`. No
child moved and no delivery path the spec models changed; the spec cites no
line the change moved.

Re-read on 2026-11-12 for the Always On pane's engine half (`8e3f586f`),
which staled the `application.ex` pin: `Home.MoveProgress` joins the core
tree after the temporal scheduler and its delivery supervisor, so its crash
reaches neither. No delivery path the spec models changed; the cited
`application.ex` lines point at the committed code.

Re-read on 2026-11-12 for the real-machine fixes (`ae8ea336`), which staled
the `registry.ex` pin: `stated_as/2`, the sentence a write's acknowledgement
states an occurrence in, is public for the reply's event card
(`Temporal.Card`). No delivery path changed; the cited `registry.ex` lines
point at the committed code.

Re-read on 2026-11-13 for events drawn as cards, which staled the `mobile.ex`
pin: a phone's message now also says it draws events when its session
negotiated mobile 3, and trips once its list channel pulled the trips index, by the
same answer that decides which blocks it is sent; `registry.ex`'s yearly `stated_as`
reads with a comma where it had an em dash, a word of the text it sends.
A reminder is delivered with no `turn_id`, so it takes no records and carries
no block; its row, proactive dedupe and push are as before. The spec cites no
`mobile.ex` line. No delivery path the spec models changed.

Re-read on 2026-11-14 for the place-search pacer (`eb5fc530`), which staled
the `application.ex` pin: `supervision_children` gains
`PlaceSearch.Brave.Pacer` right after `ReplyBlocks`, before `AgentSupervisor`,
so it is one more early child whose crash restarts every later one, the
temporal rail included, as the model already allows. `TemporalScheduler`
still starts before `TemporalDeliverySupervisor`, the order the spec rests on.
No delivery path the spec models changed; the six lines move its citations to
`application.ex:292-384`, `:385-393` and `:392-393`.

Re-read on 2026-11-14 for the trip placer (`d4f5e1f3`), which staled the
`application.ex` pin. `supervision_children` gains `Trips.Placer` after
`Computers.Calls` and before `Home.ReleaseTable` (M89 D13 B, `d4f5e1f3`),
primary-only: it places the trip stops that wait for their place, runs each
pass in a task linked to it, and raises on nothing it is sent, so a crash of
it restarts only the children after it, the cue tree among them, which the
model already takes as a `:rest_for_one` restart. `TemporalScheduler` still
starts before `TemporalDeliverySupervisor`, both before the placer. No
delivery path the spec models changed, and no citation moved.

Re-read on 2026-11-14 for the trips' day turn (`fad8eeea`), which staled the
`application.ex` pin. `supervision_children` gains `Trips.DayTurn` right
after `Trips.Placer` (M89 D14), primary-only: it sends the trips index again
at a day's turn, serves no call, arms one timer and raises on nothing it is
sent, so a crash of it restarts only the children after it, the cue tree
among them, which the model already takes as a `:rest_for_one` restart.
`TemporalScheduler` still starts before `TemporalDeliverySupervisor`, both
before the day turn. No delivery path the spec models changed, and no
citation moved.

Re-read on 2026-11-15 for Always On in every build (`d195aa17`), which
staled the `application.ex` pin. The boot drops the release gate's alias,
and `Home.ReleaseTable` fetches on an Always On server's primary with no
build check, its child comment reworded in place. No child moved or changed
order, and `TemporalScheduler` still starts before
`TemporalDeliverySupervisor`. No delivery path the spec models changed, and
the spec cites no `application.ex` line.

Re-read on 2026-11-17 for outbound phone calls (`16727975`, M94), which
staled the `application.ex` pin. `supervision_children` gains the phone-call
subtree (`PhoneCalls.Supervisor`) right after `Harness.Supervisor`,
primary-only, so after `TemporalScheduler` and `TemporalDeliverySupervisor`,
which keep their order: a crash of it restarts only the children after it,
none of the temporal rail. The application also gains `prep_stop/1`, which
on an orderly stop asks a phone call in progress to end, for at most twelve
seconds, before the tree stops; the scheduler, its workers and their sends
stop with the tree after it, as before, which the model's daemon crash
covers. No delivery path the spec models changed. The citations had fallen
behind the file: two changes after `d195aa17` moved the tree fourteen lines
down without touching a pinned function, and this one adds aliases and
`prep_stop/1` above it. They now point at the committed file:
`application.ex:338-430` for the children before the scheduler, `:431-439`
and `:438-439` for the temporal rail, `:209` for the tree's strategy, and
`:410` and `:414` for the parked confirmations and the place records.

`f2a874b8` (M94, 2026-11-17) shortened the comment above `prep_stop/1` and
changed none of the pinned functions; the `application.ex` citations below it
moved up by two with the code.

Re-read on 2026-11-26 for the app inbox (M106 S6), which staled the
`mobile.ex` and `output.ex` pins.
- `mobile.ex`:
  - `send_approval` now pushes with the card's own lifetime
    (`push_approval/3`, `notify_approval/2`);
  - `phone_paired?/0` and `computer_linked?/0` answer `OwnerInbox`;
  - the reminder's delivery path (the proactive send, its dedupe key and
    its push) is unchanged.
- `output.ex`: only the approval card changed (a new `job_change` kind, its
  routes, `ttl_s` and text). The proactive dedupe the spec cites is as it
  was and moved down eleven lines.
- A reminder's targets still come from `OwnerInbox.derived_candidates/1`
  (`temporal/registry.ex`), the derived rung alone, which S6 left as it
  was. The app rung it added is only in `resolve/1` and
  `for_approval(:approval_card, _)`, so no reminder is delivered to the
  app's chat by it.

No delivery path the spec models changed, and the cited lines were updated.

Re-read on 2026-11-26 for the home's lock taken first (`0705a4fc0`), which
staled the `application.ex` pin. `start_supervision_tree/0` now starts the
tree through `start_holding_home_lock/3`: a daemon boot takes the lock beside
its control socket before the role is read, the home prepared or any child
started, and what the function did before is `start_tree/0`.
`supervision_children/2` gained comments and no child, and
`temporal_scheduler_opts/0` is as it was. The children keep their order
(`Repo` … `JobScheduler`, then `TemporalScheduler` and
`TemporalDeliverySupervisor`), which is what "no delivery worker outlives the
scheduler" rests on, and the tree is still `:rest_for_one`. The boot sweep
this spec models is the one engine's: a second daemon is refused before the
scheduler starts, which `engine_boot` checks. No modelled step changed, and
the `application.ex` lines cited above moved with the code.

Re-read on 2026-11-26 for a turn's one id (`5adb44fd8`), which staled the
`mobile.ex` pin, pinned whole. `turn_id/1` now asks
`Companion.Turns.turn_id/1`, the id a turn ends by, where it minted one for
a message that carried none, and `new_turn_id/0` is gone. A reminder is a
delivery no turn streamed: its send names no turn, so it reaches the phones
as the row it is, with its dedupe key and its push, as before. No delivery
path the spec models changed.

Re-read on 2026-12-04 for the conversation store's one Repo decision, which
staled the `application.ex` pin: `supervision_children/3` passes the role on
to `every_boot_children/3`, which builds the store's child for it (no Repo
where the role's tree starts none). No child is added, dropped or moved,
`temporal_scheduler_opts/0` is as it was, and the tree is still
`:rest_for_one`. No modelled step changed. The `application.ex` citations
above were not moved: they already name an earlier layout of the file
(`:290` is `remember_launch_cwd()`, before this change and after it).

Re-read on 2026-12-04 for the blocks a phone names and Always allow on an
approval card (`d24d003f`, `11302420`), which staled the `mobile.ex` and
`output.ex` pins, pinned whole.
- `mobile.ex`: `draws/2` copies two more flags the phone's session holds
  (`draws_choices`, `draws_email_drafts`) onto the message a phone sends,
  as it copies the lists', trips' and events'. That is a phone's own turn,
  not a delivery.
- `output.ex`: only the approval card changed (a `:sandbox` card's Always
  allow route, a new `skill` kind, its routes and text). The proactive
  dedupe the spec cites is as it was and moved down eleven lines.

No delivery path the spec models changed, and the cited `output.ex` lines
were updated.

Re-read on 2026-12-04 for an email draft a phone draws as a card
(`d12e1a83`, `1617cce4`), which staled the `mobile.ex` pin, pinned whole.
`delivered_effects` previews the links of a row's text that its blocks do
not draw, and of a reply with email drafts its sentence's alone
(`ReplyBlocks.links/2`), and a comment says that a reply's take leaves the
drafts no turn has sealed. A reminder's send carries no blocks, the
proactive dedupe the spec cites is as it was, and no reminder platform is
either channel. No delivery path the spec models changed, and the
`delivered_effects` citation above points at the committed code.

Re-read on 2026-12-05 for a reply that only echoes a card's end
(`4ae7614c`), which staled the `mobile.ex` and `output.ex` pins, pinned
whole.
- `mobile.ex`: a new `send_approval_echo/3` sends a slash command's answer
  through `send_message`, as `build_text_reply/1`'s reply goes, with one
  more option, the card's id. That is an answer to the owner's command, not
  a delivery.
- `output.ex`: `persist_output/5` refuses an `:echoes_approval` that is not
  a non-empty string before it routes the write, `text_metadata` stores one
  in the row's metadata when given, and `timeline_message`, `row` and
  `text_done` ship it beside the metadata. A reminder's send names no card,
  so its check passes, its metadata is as before, and its write takes the
  proactive branch as before.

No delivery path the spec models changed. The proactive dedupe the spec
cites moved down fourteen lines and its citations point at the committed
code, the two in the environment switches and the findings among them,
which had named earlier layouts (`:290-292`, `:279-281`).

Re-read on 2026-12-05 for no push for a reply that only echoes a card's
end (`1e2d9471`), which staled the `mobile.ex` pin, pinned whole.
`notify_timeline_row`, the push task every pushed row starts, reads the
row and now ends there, pushing nothing, when its metadata carries
`echoes_approval`. A reminder's send names no card, no reminder platform is
either channel, and the spec models no push. No delivery path the spec
models changed, and it cites no `mobile.ex` line that moved.

Re-read on 2026-12-06 for the vendors' own model lists (`dbf5bc40d`), which
staled the `application.ex` pin: `daemon_children/2` gained
`Providers.ListedModels`, between the snapshot scheduler and the cue tree,
which keeps the model lists OpenAI, Anthropic and xAI publish in memory. It
sends no reminder and reads no reminder row; the temporal scheduler still
starts before its delivery supervisor, both before the new child, and
`temporal_scheduler_opts/0` is as it was. No delivery path the spec models
changed. The `application.ex` citations above were not moved: the change is
below every line they name.

Re-read on 2026-12-07 for the types an app names in its hello
(`2ad181c7d`), which staled the `mobile.ex` pin, pinned whole. `draws/2`
copies the stamps a phone's session put on its request through
`ReplyBlocks.draws_stamps_in/1`, where it filtered the same five flags
itself: the same copy, on a phone's own turn, not a delivery. No delivery
path the spec models changed. The `delivered_effects` citation above moved
up five lines with the code and now names the function's own lines (it had
drifted to `:564-571`).

Re-read on 2026-12-11 for a phone's push on acknowledgement (`118363f07`),
which staled the `mobile_sql.ex` and `mobile.ex` pins, both pinned whole.
`mobile_sql.ex` gains the push cursor (migration 78's column of
`mobile_profile_state`, `advance_push_cursor`, `push_cursor`, `profiles`,
`push_resume_row`), which no reminder's send or row reads. In `mobile.ex`,
the push task every pushed row starts (`notify_timeline_row`) now moves the
profile's cursor when it ends (`after_push`, `advance_push_cursor`), the push
tasks run under their own `Task.Supervisor` (`default_push_launcher`), and an
approval's push names its card (`push_approval/4`). A reminder's send, its
row, its proactive dedupe and the launch of its push are as before, and the
spec models no push, so no delivery path the spec models changed. The
`delivered_effects` citation above moved down three lines with the code
(`:572-579` is `:575-582`). Its 29 checks keep their verdicts.

Re-read on 2026-12-12 for the phone channel's switch (`a73ab652e`), which
staled the `mobile.ex` and `mobile_sql.ex` pins, both pinned whole.
`delivered_effects` hands a delivered row's push to `push_row/3`, which, with
the phone channel switched off, moves the profile's push cursor past the row
in the store that wrote it instead of doing nothing; a phone turn's reply goes
the same way. In `mobile_sql.ex` only the push cursor's comment changed. A
reminder's send, its row and its proactive dedupe are as before, and the spec
models no push, so no delivery path the spec models changed. The
`delivered_effects` citation above moved down with the code and now names the
function's own lines (`:575-582` is `:624-628`).

Re-read on 2026-12-29 for an answered approval that keeps its card
(`b4a7f2ae6`), which staled the `mobile_sql.ex` and `output.ex` pins, both
pinned whole. `mobile_sql.ex` gains `record_answered_approval`, which writes
into the metadata of a user's row already there, and the read of the answers
that have none yet (`unrecorded_skill_answers`), and chat search leaves such
rows out. `output.ex` gains the shape of that record and hands it to a history
message. A reminder's row is Fermix's, never the user's, so neither touches one,
and `append_proactive` and its unique index, which are the dedupe the spec
cites, are as before. No delivery path the spec models changed.

## Code and doc drift

- `delivery_worker.ex:160-163` says a claim past the validity boundary "cannot
  happen through the scheduler's due scan", and `expire_unclaimable` logs it as
  an error (`:165-167`). Witness 19 reaches it in 6 states: the claim is valid,
  then `valid_until` passes before the worker's `handle_continue` computes its
  watchdog. The window is the claim-to-start latency, so it is rare, but the log
  line would report a broken invariant that is not broken.
- `delivery_worker.ex:7-9` says the scheduler has monitored the worker "before
  the channel is touched". The worker's `handle_continue` runs as soon as
  `init/1` returns, in parallel with the scheduler's `Process.monitor`. This is
  harmless: monitoring a pid that has already exited yields an immediate
  `:DOWN` (`:noproc`), and `worker_down` recovers it the same way. The spec
  folds the monitor into the start.
- M30 §6.3:339 ("a scheduler-only crash kills in-flight sends") and §10.2
  (:892-898): closed by the REMIND-2 fix, which makes both true for the send
  process. §19.10 (:1757-1769) says "Neither the jobs scheduler nor the harness
  delivery worker uses leases"; the harness now writes a hand-off lease
  (`next_delivery_at`) at its terminal write (harness_delivery, HARNESS-1). It
  is a delay, not a claim token, and fences nothing, but the sentence reads
  otherwise.

## Assumptions

- **Timing (`DownHandledBeforeRetryDue`).** See the environment switch and
  check 20. `recover_row` re-reads the row by id only
  (`temporal_sql.ex:1091-1106`) and does not check that the `delivering` status
  belongs to the dead worker's claim. A future change that makes a retry due
  within the `:DOWN` latency (a zero delay, or a settlement path that does not
  exit) would turn check 20 into a real bug.
- **Platform behaviour.** Whether Telegram, Slack, Discord, Signal or WhatsApp
  can show a message after the HTTP call was abandoned is the platform's
  business. With `PlatformCanBeSlow = FALSE` the platform always answers inside
  the watchdog, so the watchdog can only catch a send that never reached it.
- **Repo call timeouts.** `Memory.Repo` serves every request in order, and a
  call gives up after 5 s (`repo.ex` `call/2`). Every call the scheduler
  process makes passes `Repo.periodic_opts/2` (`scheduler.ex:175-185`), so a
  timeout returns `{:error, :repo_timeout}`: the scheduler takes that site's
  error branch and keeps running, monitors intact. The request is not
  cancelled. It still runs, ahead of anything the scheduler sends next, so its
  write lands whole and no scheduler step can read the row in between. That
  is unlike a Repo error, which rolls back (`RepoFails`). The due claim is the
  one exception: the scheduler marks it `skip_when_late` (`claim_due/3`), so
  the Repo turns it away unrun once the scheduler's deadline has passed
  (`handle_call/3`'s `{:with_deadline, ...}` clause). That writes nothing, the
  `RepoFails` branch; a claim the Repo had started by then still lands
  (`ClaimTimesOut`). Every other request, a delivery worker's settlement
  included, still runs however late.
  - A timed-out claim lands as a `delivering` row with its attempt consumed,
    no worker and no monitor (`ClaimTimesOut`). Only the 60 s monitor check
    resets it, or a restart's boot sweep. Before the change the timeout crashed
    the scheduler (a `SchedulerRestart`, which also killed every in-flight
    worker and send), and the boot sweep reset the row.
  - At every other site the timeout is an existing step taken where the write
    lands: a `:DOWN` recover is `Down`'s `RecoverRow` branch, the boot sweep
    `Boot`'s sweep branch, a monitor-check recover `MonitorCheck`'s
    `RecoverRow` branch, a boundary page `BoundaryPage`. A timed-out read (the
    monitor check's list, the next-wakeup lookup) changes nothing. The only
    scheduler-side difference is that it logs and, after a `:DOWN`, skips
    re-arming its due timer, which the 60 s tick's due scan covers.
  - In particular a late `:DOWN` recover never races the monitor check's own
    recover: the check's list, like a new claim, is a later request of the
    same process and is served after it. The check resets a row whose `:DOWN`
    recovery failed only when that recovery never ran (it rolled back, or the
    Repo died first, which restarts the scheduler too).
  - Delivery workers still use the plain call. A timed-out settlement crashes
    the worker, but the settlement still lands before the `:DOWN` recovery,
    which then sees a settled row. In the spec that is `Settle` followed by
    `Down`, not `WorkerCrash`.
  - Only a settlement that returns an error leaves the row `delivering`, which
    is what `WorkerCrash` models.
- **Folded steps.** The 60 s monitor check's list and recovery calls are one
  step, because `recover_row` re-reads the row. Settlement and the worker's exit
  are one step, because nothing between them changes shared state.
- **The send's link.** A worker killed in the few instructions between its
  watchdog's unlink and kill leaves its send unlinked
  (`channel_send.ex:281-287`); the spec does not split the watchdog that finely.
  A clean daemon stop (reverse-order shutdown) kills the worker with
  `:shutdown`, and since the fix its send with it; the spec's `DaemonCrash`
  kills everything at once, which gives the same result.
- **Bounds.** One occurrence, three worker slots, two faults, a sixth claim at
  most (the one `NeverAttemptSix` forbids), and `seen` saturating at 2.
