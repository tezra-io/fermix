# harness_delivery: how a coding run's outcome reaches the owner

Models one local coding-harness run from the moment it ends until its outcome is
delivered. The spec covers:

- the `Harness.Run` reporting its end, or crashing;
- the `Harness.Manager` writing the one terminal ledger row, which also leases
  the row to its own inline first attempt, running the memory write-back, and
  handing the outcome off: a continuation turn, an inline text, or a dead
  letter;
- the `DeliveryWorker`'s 30 s outbox tick;
- a Manager crash at any step, with its `:rest_for_one` restart and boot
  reconciliation;
- the owner's cancel of an active row the Manager no longer tracks;
- a failed terminal write, written again on the Manager's bounded repair
  schedule;
- sends and dispatches that fail, or that time out after the platform had
  already accepted them.

One run is enough. The Manager handles runs one callback at a time, and the
worker handles due rows one at a time. A second run would only widen the
windows below: the Manager is blocked inside one run's hand-off while other
reports queue, and a tick sends later rows long after it selected them. It
adds no new interleaving.

**The Manager's steps** (`mpc`):

```
idle --report/DOWN/cancel--> [terminal write] --ok--> writeback --> handoff --> idle
                               | error or :already_terminal -> idle
crash --> reconcile --> reconciling --> [terminal write] --ok--> writeback --> ...
idle with an outcome owed --repair--> [terminal write] --ok--> writeback --> ...
```

The terminal write and the write-back are separate Repo calls. The UPDATE comes
first; `MemoryWriteback.write` then calls `Repo.upsert_memory` for a completed
run (`manager.ex:641`, `memory_writeback.ex:46-52`, `:159`). A crash between
them, or during the write-back, leaves a terminal pending row and no sender.

**The hand-off lease** (`leased`): the terminal UPDATE also writes
`next_delivery_at = now + @handoff_lease_ms` (120 s; `terminalize_and_notify/4`,
`manager.ex:610-629`, `:93-105`), and the worker selects only due rows
(`repo.ex:8944`). So the row is terminal and leased in one statement, and the
worker cannot select it until the lease ends. The lease clock starts before
the terminal write is served (`manager.ex:618`), so the lease must outlast that write
and the Manager's own hand-off: the terminal write, at most two write-back Repo
calls, the inline watchdog (60 s for a text, 15 s for a dispatch), and the
mark, each Repo call bounded by `GenServer.call`'s 5 s. That is at most 80 s.
**TLC does not check the lease length.** `LeaseEnds` waits for the Manager to leave its hand-off, which stands
for that budget, and the ExUnit test "the lease outlasts the longest inline
hand-off" (`manager_test.exs`) locks the budget against
`Delivery.deliver_timeout_ms/0` and `Continuation.dispatch_timeout_ms/0`. A
lease that ends early anyway (sleep, clock jump) is the environment switch
`LeaseCanLapse`.

**A sender's life** (`ChannelSend.with_timeout`, `channel_send.ex:219-300`):
spawn, linked and monitored in one call (`:224`) → `flying` → `landed` (the
platform or gateway accepted) → resolved by its caller (`:ok`), or refused, or
killed by the watchdog (before or after landing). If its caller dies first, the
link kills a sender still `flying`; one that `landed` has already been seen.
With `SendsDieWithCaller` off, a flying sender instead becomes an orphan that
may still land (the code before the link).

**Origins** (`Origins`, the hand-off chosen by `hand_off_outcome`,
`manager.ex:679-684`):
- `chat`: a chat origin inside the chain cap. The outcome goes out as a
  continuation dispatch.
- `text`: a scheduled origin, a depth-capped chain, an owner halt, or no
  dispatcher configured, on a framework channel. The outcome goes out as one
  inline text.
- `client`: a client-owned (ACP) origin inside the chain cap. The outcome goes
  out as a continuation; if that fails, the row is dead-lettered with its named
  cause. The worker has no wire for it: `acp` has no `ChannelSend` adapter
  (`config/config.exs:117-125`, `channel_send.ex:312-321`). A client-owned row
  the worker finds is one whose hand-off recorded no outcome (the Manager died
  inside it, or the lease lapsed), and the worker dead-letters it on that tick
  as `:handoff_unrecorded`, with no send (`process_row/3`,
  `delivery_worker.ex:134-149`; `Delivery.client_owned?/1`, `delivery.ex:61`).

A row the owner cancelled is an owner halt whatever its origin
(`not_continuable_reason/1`, `manager.ex:705`): a framework origin gets the
inline text, and a client-owned one is dead-lettered as `:owner_halt` with no
send (`manager.ex:756-762`).

**Not modelled:**
- admission and its refusals;
- the vendor-config tripwire (`Harness.VendorConfig`). Its fingerprint and its
  gate belong to admission. Before each terminal write the Manager asks this
  machine's coding store what the run's checks hold by now and re-fingerprints
  its directories, in the same callback (store calls bounded as Repo calls are,
  file reads, and a `git status` with a 5 s timeout where the config changed).
  A store that gives no answer leaves what the run was admitted on. The result
  is one more ledger field of that write, and the lease clock starts after it
  (`with_vendor_config_changes/4`);
- a run that goes through Code (`rail` is `code`, `Harness.SessionRun`), which
  no harness is offered yet. Its work is a turn there, and its process only
  follows this machine's record of the run: as it hears of the turn it writes
  `first_event_at` to the row, as a local run does at its first event, and no
  step here reads that. So where the process of a local run
  decides its end, here another one is started, a bounded number of times: at a
  DOWN of any reason, a failed terminal write, a boot, or a cancel with no
  process there. Its report then takes the modelled terminal write and
  hand-off. What those steps have to keep is for checks of their own;
- the owner's cancel of a tracked run, and `/stop`, and the rest of the
  client-owned "no continuation" arm. A client-owned row that is depth-capped,
  or has no dispatcher, is dead-lettered with no send at all
  (`manager.ex:694-699`, `:705-709`, `:756-762`).
  The cancel of an untracked row is modelled (`OwnerCancelUntracked`);
- the continuation depth cap itself, a pure per-row rule that ExUnit covers;
- `delivery_mode` `none` and `local`, which succeed with no channel send
  (`delivery.ex:70-72`);
- the files a run left, which the Manager and the worker read before a send: the
  reply, and of a run that went through Code its report
  (`deliver_to_channel/2`, `Continuation.dispatch/4`). They are local reads that
  write no row, and one that fails leaves only its words out of the message;
- advisory notices, those of a run that goes through Code among them, and
  telemetry;
- what the harness of a run that goes through Code asks its chat. Each question
  is a send of its own, by that run's process (`Delivery.question/3`), which
  writes no row and is not tried by the worker. The owner's answer only passes
  through the Manager, which hands it on and waits for nothing
  (`Manager.answer/3`);
- this machine's coding store (`Harness.MachineStore`, `device/coding.db`), the
  first child of `Harness.Supervisor`'s `:rest_for_one` list, and the sign-in
  marks the Manager keeps in it (`Harness.SignIn`, M98 D10). After the
  hand-off, outside the lease, the Manager marks the run's agent signed out or
  clears its mark (`post_terminal/5`), and at boot, after reconciliation and
  the artifact GC, it deletes marks whose sign-in file changed. Neither touches
  a ledger row, a send or the lease. The store never raises on its input or its
  I/O; its own crash restarts the Manager, RunSupervisor and DeliveryWorker
  after it, in the order of the modelled Manager crash; the mark write and the
  boot check are calls to the store that, where it does not answer in time,
  is not running or stops during the call, answer
  `{:error, {:store_unavailable, reason}}`, which `Harness.SignIn` logs
  (`MachineStore.call/2`, `machine_store.ex:287-293`, since `4b4564c1`): the Manager goes on, with the other live runs, so a store
  that does not answer is no longer a cause of the modelled `MgrCrash`,
  whose other causes stay;
- the worker's backoff clock and its max-age rule, and the lease's length (see
  above);
- a failed delivery mark, one that returns an error other than a Repo
  timeout. It is logged and leaves the row pending, which gives the same resend
  as an accepted send that timed out;
- the DeliveryWorker's Repo timeouts, because each is a step already modelled.
  The worker passes `on_timeout: :error` on its tick read and its delivery
  marks (`Repo.periodic_opts/2`, `delivery_worker.ex:85-86`), so a call past
  its 5 s budget returns `{:error, :repo_timeout}` (`repo.ex:5028-5036`) and
  the worker logs it instead of exiting. (It used to exit: a DeliveryWorker
  crash on its own.)
  - A timed-out tick read (`delivery_worker.ex:116-118`) ends the tick with no
    row selected. That is a stutter, and the next tick reads again, so the weak
    fairness on the worker's steps assumes some later tick's read is answered
    in time.
  - A timed-out mark (`:216-225`) is not a failed mark. The Repo serves
    requests one at a time in arrival order and still runs one whose caller
    gave up (`repo.ex` `call/2`; the worker marks none of its requests
    `skip_when_late`, the option that lets the Repo turn a late one away), so
    the UPDATE lands exactly where it would
    have if the worker had waited, ahead of the worker's next request, its
    next tick's read included. The worker reads the answer only to log it,
    and nothing it does in between reaches the row except through the Repo,
    behind that write. So the mark is `WkrResolve` or `WkrDeadLetter`, with
    the worker's return to idle ordered after the write. If the Repo itself
    restarts before serving it, the write is lost, but that restart also
    restarts the harness subtree (see Assumptions): the modelled Manager crash
    with the worker still `sending`;
- the DeliveryWorker crashing on its own.

**Environment switches** (set per check):
- `RunsCanCrash`: the Run raises before it reports, so the Manager gets an
  abnormal DOWN.
- `ManagerCanCrash`: the Manager dies, up to `MaxManagerCrashes` times. Its
  supervisor restarts it, and the restart reconciles.
- `SendsCanFail`: a text send or a dispatch is refused, or the watchdog fires
  before the platform or gateway accepted it.
- `AcceptedSendsCanTimeOut`: the `with_timeout` watchdog fires after the
  platform or gateway had already accepted. The caller sees
  `{:error, :delivery_timeout}` and cannot tell the difference.
- `TerminalWriteCanFail`: the terminal UPDATE returns an error (SQLite busy,
  I/O or full), at most `MaxWriteFailures` times. Every check but 35 and 36
  allows one more failure than the repair has passes (`MaxRepairs`), so a
  write can still fail for good.
- `ReconcileScanCanFail`: the restarted Manager's boot scan
  (`Ledger.active_runs`) returns an error. It is only logged
  (`manager.ex:1024-1045`, `:1054-1057`), so an active row stays active and
  untracked.
- `LeaseCanLapse`: the lease ends while the Manager is still inside its
  hand-off. A laptop sleep or a wall-clock jump mid-send moves the wall clock
  past `next_delivery_at` while BEAM timers pause.
- `OwnerCancels`: the owner cancels (`cancel_coding_run`) a run the Manager no
  longer tracks. An owner action gets no fairness.

**Mechanism switches** (`TRUE` is the real code; each is switched off by at
least one check):
- `CleanDownDropsOnly`: a `:normal` or `:shutdown` DOWN only drops the monitor
  (`manager.ex:588`).
- `IgnoresUntrackedRun`: every way a terminalization ends calls `drop_run`
  (`manager.ex:644`, `:622`, `:659`, `:811-821`), and a report or DOWN for
  a run no longer tracked is ignored (`:565-567`, `:577-583`, `:586-587`,
  `:594-596`). The spec's `tracked` variable is the Manager's `runs` and
  `run_monitors` entry. It is `TRUE` at start and `FALSE` after a crash, because
  the restarted Manager begins with empty maps (`manager.ex:1122-1123`).
- `GuardedTerminalUpdate`: the terminal UPDATE only matches an active row
  (`repo.ex:8812-8818`), and `:already_terminal` is dropped (`manager.ex:622`,
  `:655-660`).
- `RestForOne`: a Manager crash also restarts the `RunSupervisor` and the
  `DeliveryWorker`, killing every live Run first (`supervisor.ex:45-52`).
- `ReconcilesAtBoot`: the restarted Manager finalizes active rows as
  `interrupted` (`manager.ex:211-215`, `:1024-1052`).
- `CrashDownTerminalizes`: an abnormal DOWN terminalizes the row as
  `failed/run_crashed` (`manager.ex:585-602`).
- `MarksDelivered`: a successful hand-off marks the row `delivered`
  (`manager.ex:713`, `:718-725`, `:789`, `:794-804`).
- `ClientDeadLetters`: a failed client-owned dispatch dead-letters the row with
  its named cause (`manager.ex:732-738`, `:766-781`).
- `WorkerDrainsOutbox`: the worker selects terminal rows that are still pending
  (`delivery_worker.ex:113-156`, `repo.ex:8935-8951`).
- `DeadLetterCap`: the worker dead-letters a row at `MaxAttempts`
  (`delivery_worker.ex:162-174`).
- `LeasesFirstAttempt`: the terminal write leases the row to the Manager's
  inline first attempt (`manager.ex:610-629`, `:93-105`; see above).
- `SendsDieWithCaller`: a `with_timeout` sender is linked to its caller
  (`channel_send.ex:219-224`), so a caller that dies takes a sender still in
  flight with it.
- `CancelsStrandedRow`: an owner cancel of an active row the Manager does
  not track terminalizes it `cancelled` (`cancel_untracked/3`,
  `manager.ex:547-560`). Off, it is the code before the fix:
  `terminal_cancel_reply/2` answered `:already_terminal` for any row it found.
- `RepairsWrite`: a terminal write that fails is written again with the
  outcome the run reported, on the Manager's own timer, `MaxRepairs` passes
  in all (`@repair_waits`, eight passes over about four minutes in the code:
  `after_terminalize_error/5`, `repair/2`, `repair_pass/1`). A failure while a
  repair is armed joins it; a pass that writes the row, or finds it terminal,
  ends the repair; after the last pass it gives up and logs once, and the row
  waits for the owner or the next start. A Manager crash loses the repair,
  and boot reconciliation takes the row. Off, it is the code before: a local
  run's row stayed active.
- `WorkerDeadLettersClient`: the worker dead-letters a client-owned row it
  selects as `:handoff_unrecorded` and sends nothing (`delivery_worker.ex:134-149`).
  Off, it is the code before the fix: the worker sent the row a text, which
  `ChannelSend` refuses, and rescheduled it up to the dead-letter cap.

## What holds

Check 01 switches on run and Manager crashes, failed sends, sends that time out
after acceptance, and a lease that lapses mid-hand-off. Under all of these:
- **Reconciliation only finalizes dead runs.** This rests on `RestForOne`
  (check 02).
- **Every run that ends gets a terminal row** (a proposed rule). This rests on
  `ReconcilesAtBoot` (check 03) and `CrashDownTerminalizes` (check 04).
- **The outbox ends delivered or dead-lettered.** This rests on
  `WorkerDrainsOutbox` (check 05) and `DeadLetterCap` (check 06), and on the
  lease ending, which is the clock (weak fairness on `LeaseEnds`).
- **No send outlives its caller** (`channel_send.ex:98-105`), apart from the
  few instructions between the watchdog's unlink and its kill, which are below
  the spec's step granularity (see Assumptions). This rests on
  `SendsDieWithCaller` (check 28): unlinked, a Manager crash mid-send orphans
  its sender.
- **The worker never sends to a client-owned origin** (a proposed rule; fixed
  in 3bda2df8). A client-owned row reaches the worker only when
  its hand-off recorded no outcome, and the worker dead-letters it on that
  tick. This rests on `WorkerDeadLettersClient` (check 34): without it, the
  worker sends the row a text `ChannelSend` refuses. Before the fix that went
  on for `delivery_max_attempts` (20) refused attempts over about 7 h, ending
  in a dead letter that read `unsupported_delivery_platform`, even when the
  continuation had reached the client. Tests: `delivery_worker_test.exs`
  ("dead-letters a client-owned row on its first due tick without a send")
  and `manager_test.exs` ("a Manager death mid-dispatch dead-letters on the
  worker's first due tick").

**A run is terminalized once**, and its outcome is handed off once. This is
checked per layer because three layers each keep it on their own. Checks 07, 09
and 11 each run check 01's environment with only one layer on:
- 07: only the clean-DOWN filter;
- 09: only the runs-map lookup;
- 11: only the guarded UPDATE.

Each holds. Checks 08, 10 and 12 switch that last layer off too, and the run's
clean DOWN is terminalized a second time. The real code, with all three layers
on, was also run once by hand with this rule added to check 01, and it holds
(1,274 distinct states). The runner cannot carry it in check 01: no single
switch breaks it there. The guard's `:already_terminal` branch is never taken
with the other layers on. It is the backstop the moduledoc calls it
(`manager.ex:26`).

Check 13 runs the real timing with the lease, run crashes and failed sends, but
no accepted send timing out and no Manager crash (both notify twice by design,
see "Designed behaviour"):
- **The owner hears each outcome once** (a proposed rule). This rests on
  `MarksDelivered` (check 14).
- **No text follows a confirmed continuation.** This rests on `MarksDelivered`
  (check 15).
- **A client dead letter keeps its named cause.** This rests on
  `ClientDeadLetters` (check 16).

**The hand-off lease** (HARNESS-1, fixed). Checks 17, 18 and 19 are the three
races HARNESS-1 found, with nothing failing: a worker tick during the inline
text hand-off (17), during the continuation dispatch (18), and during a failing
client-owned dispatch (19). All three hold, and each rests on
`LeasesFirstAttempt` (checks 25, 26, 27: without the lease the worker races the
hand-off again). `NoTextAfterConfirmedContinuation` was also run once by hand
in check 01's environment with `LeaseCanLapse = FALSE`, and it holds under
Manager crashes and accepted-send timeouts too (721 distinct states); with a
lapsing lease it breaks, as witness 33 shows.

**The owner's cancel of a stranded row** (HARNESS-4, mitigated). Check 29 adds
failed terminal writes, failed boot scans and the owner cancelling to check
01's environment:
- **A cancel never answers `:already_terminal` for an active row**
  (`manager.ex:155-162`). This rests on `CancelsStrandedRow` (check 30).
- **Only a row whose Run is gone is cancelled that way.** The cancel reads only
  what the Manager can see (idle, run not tracked, row active), so this is
  checked rather than assumed. It rests on `RestForOne` (check 31): without it,
  a crash leaves a live, stale Run, a failed boot scan leaves its row untracked,
  and the owner's cancel finalizes the row of a run that is still executing.

**A failed terminal write is repaired** (HARNESS-4, narrowed). Check 35 runs
check 01's environment with terminal writes that fail, fewer times than the
repair has passes: every ended run still gets its terminal row, with no owner
action and no restart. This rests on `RepairsWrite` (check 36).

The checks use `MaxAttempts = 2` and `MaxManagerCrashes = 1`. Every `holds`
check was also run once by hand with `MaxAttempts = 3` and
`MaxManagerCrashes = 2`, and all still hold:
- checks 01, 07, 09 and 11: 3,269 distinct states each;
- check 13: 132 distinct states;
- checks 17 and 18: 9 distinct states each; check 19: 13;
- check 29: 31,325 distinct states (5,276 before the repair);
- check 35: 10,165 distinct states.

All three origins are in checks 01 to 16, 29 and 34. The run count is fixed at one
(see above).

## Plan hypotheses

- **A freshly terminalized row is at once selectable by the worker:** confirmed
  on the code the spec was written against, and the cause of HARNESS-1. It is
  no longer true: the terminal UPDATE now writes the lease with the status.
  - `admit_attrs` writes neither `delivery_status` nor `next_delivery_at`
    (`manager.ex:450-487`), so the insert stores `'pending'` and `NULL`
    (`repo.ex:507-510`, `:7036-7038`).
  - The terminal UPDATE writes the status, the outcome's ledger fields,
    `completed_at` and, since the fix, `next_delivery_at` (`repo.ex:6570-6582`;
    the fields come from `manager.ex:618`, `:825-898`).
  - The worker's query takes any non-active row that is `pending` with a
    `NULL` or past `next_delivery_at` (`repo.ex:6700-6712`).
- **A tick during the inline hand-off sends the outcome twice:** confirmed,
  then fixed. See HARNESS-1 (checks 17 and 25).
- **A tick during the hand-off sends a text on top of the continuation turn:**
  confirmed, then fixed. See HARNESS-1 (checks 18 and 26). A dispatch that was
  accepted but not confirmed is still followed by the text, by design: see
  HARNESS-2.
- **Continuation chains stop at depth 3** (plan §4.5): not modelled.
  `continuable?/1` is a pure check on one row (`continuation.ex:101-104`), and
  ExUnit is the right tool for it.

## Findings

Every finding below was confirmed by walking the counterexample through the code
on `dev`. None has been reproduced on a running daemon. To see a counterexample,
run `tla/bin/check.py harness_delivery` and open
`tla/out/harness_delivery/<check>.txt`.

### HARNESS-1: a worker tick during the Manager's hand-off notifies the owner twice
- **Severity:** medium. The trigger is ordinary timing, not a failure. The
  outcome is a duplicate notification, and three code claims were broken.
- **Status:** fixed (d514e149). The terminal write leases
  the row to the Manager's inline first attempt.
- **Checks:** 17, 18 and 19 now hold; 25, 26 and 27 show each breaks without
  the lease (7, 8 and 7 states).
- **Counterexample (before the fix):**
  1. The Run reports.
  2. The Manager writes the terminal row, runs the write-back, and starts its
     inline hand-off.
  3. The worker's tick selects the same row, which is still `pending`, and
     starts its own send.
  4. Both sends land.

  The outcome depended on the origin:
  - Check 17 (text origin): the owner gets the same `[run <id>]` message twice.
  - Check 18 (chat origin): the owner gets the continuation turn and the text.
  - Check 19 (client-owned origin): the dispatch fails and the Manager
    dead-letters the row with its named cause. The worker's refused send to
    `acp` then fails, and `reschedule/5` overwrites `last_delivery_error` with
    `unsupported_delivery_platform`. The client-owned arm that dead-letters
    with no send was exposed the same way.
- **Code (before the fix):**
  - The terminal UPDATE left the row due for the worker (see the first plan
    hypothesis).
  - `post_terminal/5` then runs telemetry, the memory write-back (a second Repo
    call) and the inline hand-off (`manager.ex:639-645`). A text send can
    take up to 60 s (`delivery.ex:51`, `:292-305`), and a dispatch up to 15 s
    (`continuation.ex:55`, `:156-168`). Only then does the Manager mark the row
    (`manager.ex:794-804`).
  - Meanwhile `run_tick/1` selected the row (`delivery_worker.ex:113-120`), and
    `process_row/3` sends from that snapshot without re-reading the row
    (`:134-140`, through `send_row/3`, `:151-156`). Nothing claims the row
    between the select and the send.
  - Both sides mark the row with an unguarded `UPDATE ... WHERE id = ?`
    (`repo.ex:6611-6618`). `reschedule/5` writes `last_delivery_error` without
    checking `delivery_status` (`delivery_worker.ex:193-201`).
- **Fix:** `terminalize_and_notify/4` passes
  `next_delivery_at = now + @handoff_lease_ms` (120 s) to `Ledger.terminalize`,
  so the guarded UPDATE writes the status and the lease in one statement
  (`manager.ex:610-629`, `:93-105`). Every terminal write goes through it:
  report, crash DOWN, launch failure, scheduled blocks, reconciliation and
  the owner's cancel of a stranded row. No Repo, schema or
  worker change. A successful hand-off marks the row delivered and a failed
  client-owned one dead-letters it, so the worker never sees either. A failed
  attempt or a Manager death leaves the row pending, and the worker takes it
  over when the lease ends: today's outcome, only later.
- **Cost:** after a failed inline attempt, the worker's first retry arrives at
  lease end (about 2 to 2.5 min) instead of within 30 s.
- **Tests:** `manager_test.exs`, describe "hand-off lease (HARNESS-1)": a tick
  during the text hand-off, the dispatch, and a failing client-owned dispatch
  (the row still `pending` with `delivery_attempts == 0` after the tick, then
  the named dead letter with the lease still set), and the budget invariant.
  "a failed dispatch leaves delivery pending so the worker delivers the text"
  now shows a real-clock tick sending nothing and a tick past the lease
  delivering.
- **Residual (by design):** a lease that lapses mid-hand-off (sleep, clock
  jump) still lets a tick race the resumed send; witness 33. The duplicate is
  the at-least-once notification every message's `[run <id>]` prefix exists
  for. For a client-owned origin the racing tick sends nothing, but its
  `:handoff_unrecorded` dead letter is an unguarded UPDATE, so it can land
  after the Manager's delivered mark or named dead letter and leave that word
  on the row; no property here judges a client-owned row's final word under a
  lapsed lease.

### HARNESS-4: a failed terminal write strands the run until the next restart
- **Severity:** low. It needs a SQLite write error. The outcome was silent and
  holds the run's locks.
- **Status:** mitigated (d514e149), then narrowed by the repair while running
  (`f48063834`). The owner's cancel recovers a stranded row, and a failed
  terminal write is now written again for about four minutes (check 35). A
  write error that outlasts the repair, and a failed boot scan, still wait for
  the owner or the next restart (accepted residual). Checks 23 and 32 stay
  `violated HARNESS-4`, because `EveryRunEndsTerminal` then needs someone to
  act and an owner action gets no fairness: the owner may never cancel.
- **Checks:** 23 (a failed terminal write) and 32 (a failed boot scan after a
  Manager crash), both liveness violations whose lasso length is not pinned.
  Check 29 holds for the cancel itself.
- **Counterexample:**
  - Check 23: the Run reports; `Ledger.terminalize` returns an error; the
    Manager logs, drops the run and arms the repair, then ignores its
    `:normal` DOWN. Each repair pass fails too, the last one gives up, and the
    row stays active; nothing runs for it unless the owner cancels.
  - Check 32: the Manager crashes and `:rest_for_one` kills the Run; the
    restarted Manager's boot scan returns an error and is only logged. The row
    stays active and untracked the same way.
- **Code:**
  - `after_terminalize_error/5` drops the run and arms the repair
    (`manager.ex:631-635`).
  - `reconcile/1` only logs a scan error (`manager.ex:1024-1045`,
    `:1054-1057`), and the restarted Manager tracks nothing.
  - The worker never selects an active row (`repo.ex:6708`).
  - Only the next Manager start with a working scan reconciles the row, as
    `interrupted` (`manager.ex:1049-1052`).
- **Impact before the fix:**
  - The owner was never told.
  - `list_coding_runs` showed the run as running, yet `cancel_coding_run` on it
    answered `{:error, :already_terminal}`: the run was no longer in `runs`, and
    `terminal_cancel_reply/2` treated any row it found as terminal. The owner
    could not cancel it.
  - Its workspace lock roots and capacity slot stay held, because admission
    counts active rows (`repo.ex:6471-6499`). Later runs in that worktree are
    refused `workspace_locked`.
- **Fix:** an owner cancel of a run absent from the runs map now reads the row
  (`cancel_untracked/3`, `manager.ex:547-560`). An active row has no live
  Run: every live run is tracked in the callback that launches it, and a
  restart sweeps the Runs first. So the Manager replies `:ok` first (the
  terminal write runs the inline hand-off, which can outlast the caller's 5 s
  call) and then terminalizes the row `cancelled` through
  `terminalize_and_notify/4`, so the lease applies, the locks and capacity slot
  are released, and `post_terminal` emits the missing `run_error` bookend. A
  terminal row answers `:already_terminal`; a read error is returned as
  itself, no longer mapped to `:not_found`.
- **Tests:** `manager_test.exs`, describe "cancel": a stranded row is cancelled
  (`:ok`, row `cancelled`, the text delivered, `active_runs` empty).
- **Residual:** a bounded retry of the failed terminal write was first
  considered and not taken, on the reasoning that the Repo already waits 5 s
  on a busy lock, so an error that surfaces is usually persistent. The M61
  fix round (`f48063834`) took it: the terminal write now crosses the machine
  store as well as the home, and a store that answered late (a coding-tree
  restart inside its 60 s cooldown) is transient. A write error past the
  repair's four minutes, and a failed boot scan, are still the next restart's.

## Designed behaviour

These were findings of the first pass. The code chooses them; the checks that
showed them are now `reachable` witnesses.

### HARNESS-2: a continuation the Manager could not confirm is followed by a text
- **Status:** accepted by design. Notification is at-least-once and execution
  at-most-once (design §23.2). The code's claim covers a CONFIRMED dispatch
  only (`manager.ex:662-674`), and that claim holds: check 18,
  `NoTextAfterConfirmedContinuation`.
- **Checks:** witnesses 20 and 21 (`Witness_TextAfterUnconfirmedTurn`).
- **Paths:**
  - Check 20: `Gateway.ingest` casts the continuation to the agent queue, and
    the 15 s watchdog kills the sender before it can report back. The Manager
    sees `{:error, :delivery_timeout}` and leaves the row `pending`; when the
    lease ends the worker sends the text. `Gateway.ingest` does nothing after
    its cast but emit telemetry and return (`gateway.ex:36-44`, `:455-468`), so
    the 15 s must elapse *before* the cast, and the kill must land in the few
    instructions between the cast and the sender's reply.
  - Check 21: the dispatch lands, and the Manager dies before it reads the
    answer. The row stays `pending`, and the restarted worker sends the text
    when the lease ends. With the sender now linked to its caller
    (`channel_send.ex:219-224`), a Manager that dies while its sender is still
    in flight takes the sender with it, so the turn lands only if the gateway
    cast already happened: the crash must fall between the cast and the
    Manager's `MgrResolve`.
- **Why by design:** `continuation.ex:135-139` says "a timeout/crash is an
  `{:error, _}` dispatch, so the row stays `pending` and the `DeliveryWorker`
  delivers the outcome as text"; the core behaviour doc says the caller "treats
  an expiry as a failed dispatch" (`continuation_dispatcher.ex:51-52` in core).
  Treating an unconfirmed dispatch as delivered would silently lose the outcome
  whenever the dispatch really failed before the gateway accepted it. The
  continuation, which executes work, is never re-dispatched: the worker only
  sends text.

### HARNESS-3: a Manager stop with a report still queued records the finished run as interrupted
- **Status:** accepted and documented (owner default: accept). The Manager
  moduledoc (`manager.ex:58-62`) says an interrupted row may belong to a
  finished run whose report was lost in a restart, and that its result stays
  readable through `get_coding_run`.
- **Check:** witness 22 (`Witness_ReportLostOnRestart`).
- **Path:**
  1. The Run sends its report and exits `:normal`.
  2. The Manager dies before handling the report.
  3. The restarted Manager's reconciliation finds the row still active and
     terminalizes it `interrupted`.
- **Code:**
  - The report is only a message in the Manager's mailbox (`run.ex:659`,
    `manager.ex:240-242`), and the mailbox dies with the process.
  - `reconcile_row/2` finalizes every active row as `interrupted`
    (`manager.ex:1049-1052`, `:859-861`).
  - The Manager blocks for up to 60 s in each inline hand-off, so reports can
    queue behind it.
  - Triggers: an orderly shutdown (a daemon restart or upgrade: the supervisor
    stops the DeliveryWorker, then the RunSupervisor, then the Manager, which
    does not trap exits), or a restart of any earlier child of the core
    `:rest_for_one` tree (`application.ex:336-450`), such as `Memory.Repo`,
    `MainAgent`, `JobScheduler` or the Temporal supervisors. Every trigger
    needs a report queued behind a busy Manager at that moment.
- **Impact:**
  - The owner's text reads "`[run <id>] interrupted`", with the completed result
    shown as if it were the vendor's error text, and a resume hint. The text is
    re-read from `result.txt` (`delivery.ex:145-146`, `:231`).
  - A chat continuation carries no result body. It closes with "This run ended
    without reporting a result ... check the working tree before redoing
    anything" (`continuation.ex:89`, `:223`), so the agent finds the finished
    changes before it redoes anything.
- **If the owner wants it closed:** make the report durable before it is sent.
  The Run writes its status and ledger fields to `<artifacts_dir>/terminal.json`
  before it sends its report, and `reconcile_row/2` terminalizes a row
  from that file when it exists; an absent or malformed file still means
  `interrupted`. The spec would then split `RunReports` into a file write and a
  send, and `Witness_ReportLostOnRestart` would become a holds check.

## Assumptions

- **Message order:** BEAM delivers the Run's report before its DOWN (same
  sender). A Repo request the dying Manager already sent is served before the
  restarted Manager's reconciliation scan (single node; the old process enqueued
  it before the new one existed). The spec therefore treats each Repo call as
  atomic with respect to a Manager crash.
- **Continuation turns:** a gateway cast counts as a turn the owner will see.
  Whether the queue later drops it (for example on `/stop`) is `turn_queue`'s
  scope.
- **Sends and fairness:** a send's landing and a platform refusal get no
  fairness. The caller's own watchdog does, so every liveness check runs with
  `SendsCanFail = TRUE`.
- **Manager crashes:** a Manager crash also stands for any restart of the
  harness subtree. A sender still in flight dies with its caller. The one gap
  is below the spec's step granularity: a caller killed in the few instructions
  between the watchdog's unlink and its kill (`channel_send.ex:284-287`) leaves
  that sender unlinked. On a full daemon stop every sender dies with the VM.
- **The owner's cancel:** it is a `GenServer.call`, served only between
  callbacks and never before `handle_continue(:reconcile)` has run, so the spec
  lets it fire only when the Manager is idle.

## Re-read for the coding agents' groundwork (M98, 2026-11-12)

`04e204f7` staled the `manager.ex`, `run.ex`, `continuation.ex`,
`delivery.ex` and `supervisor.ex` pins: this machine's coding store is the
first child of `Harness.Supervisor`'s `:rest_for_one` list; a failed run whose
words are the vendor's sign-in failure gets the reason `signed_out`
(`Run.classify_sign_in/3`, in the run's terminal write); the Manager writes the
agent's sign-in mark after the hand-off, outside the lease
(`post_terminal/5`), and checks the marks at boot after reconciliation and the
GC; the notices carry a sign-in sentence. None is a ledger write, a send or a
lease step, so no modelled step changed (Not modelled, above). The line
numbers in the spec and in this README's current-code sections point at the
committed files.

## Re-read for outbound phone calls (M94, 2026-11-17)

`cc3ba2f5` and `16727975` staled the `manager.ex`, `continuation.ex` and
`delivery.ex` pins. Code moved; no modelled step changed:
- The one bounded send to a run's frozen destination is now
  `Delivery.FrozenSend.send_text/3`, shared with a phone call's report.
  `deliver_to_channel` hands it the composed text and `Harness.Delivery`'s own
  60 s watchdog when the caller named none (`Keyword.put_new`), so the
  Manager's inline attempt and each of the worker's attempts is still one send
  (`delivery_max_attempts: 1`) under that watchdog, through the same
  `ChannelSend.with_timeout` and its linked sender. The thread and send-option
  mapping moved with it (`FrozenSend.send_opts/1`, the same closed allowlist),
  and the advisory notices read it there. The other options reach
  `ChannelSend.send/5` as before, which reads no `:timeout_ms`; the
  `:link_previews` option `FrozenSend` takes is a cue run's, and no harness
  caller passes it.
- The dispatcher lookup moved from `Harness.Continuation.dispatcher/1` to
  `Delivery.Continuation.dispatcher/1`, with the same seam, config key, check
  and log text, and the Manager's `dispatcher_or_disabled/1` calls it: a host
  with no dispatcher still takes the text hand-off, or, for a client-owned
  origin, the dead letter.
- The Manager gains one alias line, which moves every line after it by one.

So the inline attempt, the lease, the worker's retries and the choice of
continuation or text are what the spec says, and no check's setup or verdict
moves. `delivery/frozen_send.ex` and `delivery/continuation.ex` are now pinned
whole, since the modelled send and the no-dispatcher hand-off run in them. The
line numbers in the spec and in this README's current-code sections point at
the committed files. Most `manager.ex` citations past its line 1040 still
named the lines from before the M98 change added its sign-in code, about nine
short; each now names the lines of the function it cites.

## Re-read for the frozen origin's move (M94, 2026-11-17)

`f2a874b8` staled the `delivery.ex` pin. `resolve_snapshot/2`, where a run's
destination and origin kind are frozen at tool-execute time, moved with its
helpers to `Delivery.FrozenOrigin.resolve/2`, which the coding-run tools call,
shared with a phone call; the only change in its body is the excerpt's UTF-8
cut, now `Text.truncate_utf8/2`, which keeps the same prefix. That happens
before admission, which the spec leaves out: it takes the row's origin as
frozen and reads only `client_owned?/1`, `deliver/2` and the send, all still
in `delivery.ex` and unchanged. So no modelled step changed, and
`delivery/frozen_origin.ex` is not pinned. The line numbers into `delivery.ex`
moved up with the removal. The ones into `repo.ex`, two thousand lines short
after the file's growth, now name the harness functions they cite, and the
core tree's range in HARNESS-3 follows `application.ex`.

## Re-read for the channel's own agent (2026-11-26)

`5adb44fd8` staled the channels `continuation_dispatcher.ex` pin, pinned whole.
The notice is still one message built here and handed to `Gateway.ingest/2`,
whose verdict is still this function's return. What changed is the agent the
ingest names: the one the channel's own transport hands its turns to
(`ChannelRegistry.agent/1`), where it was always the Queue.
- For every channel but the Mac app's chat that agent is the Queue, as
  before.
- In the Mac app's chat it is `Companion.Turns`, which takes the hand-off
  without waiting and hands the turn to the same Queue in its next step. A
  `Turns` that is not running refuses the hand-off, and ingest returns that
  refusal, so the run's delivery stays pending, as for any refused ingest.
- The liveness check before the ingest still names the Queue.

So a dispatch succeeds or fails as the spec says, and no check's setup or
verdict moves.

## Re-read for the M61 fix round (2026-12-18)

`f48063834` and `388c4f35e` staled the `manager.ex` pin, pinned whole.
- `f48063834` added the repair while running: a failed local terminal write
  is no longer only logged and dropped, it is written again on a bounded
  schedule, and a failed admission runs `Ledger.recover_pending` (admission,
  not modelled). The spec gains `RepairsWrite`, `MaxRepairs`,
  `MaxWriteFailures`, `MgrRepair` and checks 35 and 36; HARNESS-4 narrows.
  Every earlier check keeps its verdict.
- `388c4f35e` moved the fence check from the Manager's boot into the machine
  store, which this spec does not model (see Not modelled); no delivery
  changes.
- `b64338ed7` (staled `run.ex`, pinned whole) records the worker's own reason
  for a run's end, and an end without proof that the process group is gone
  as `interrupted` rather than `failed`. That is an outcome the Run reports,
  which the spec already writes as the reported `result`; its write and
  hand-off are unchanged, and `ReconcileFindsDeadRuns` still speaks of the
  `interrupted` that reconciliation writes.

## Re-read for a run typed by its adapter (2026-12-19)

The sign-in round staled the `run.ex` pin, pinned whole. `Run.classify_sign_in/3`
(cited in the M98 re-read above) and the adapters' `signed_out?/1` are gone: a
failed run's reason now comes from the `:failure` its adapter's `extract/1`
names on an event, kept on the Run's state and read in `from_outcome/3` when
the process exits (Claude Code's structured signals for `ClaudeHeadless`, its
words for `CodexExec`, the one source `codex exec` gives). That is still the
reported `result` and reason the spec writes; the terminal write, the
hand-off, the sign-in mark after it and the lease are unchanged, so no check's
setup or verdict moves.

## Re-read for a session another app has open (2026-12-28)

`manager.ex` refuses one more request before a run is admitted: one that would go on
in a vendor session another app has open (`not_elsewhere/1`, by what the caller just
read). Admission and its refusals are outside this spec, whose row starts admitted, so
nothing in it changed.

## Re-read for one tool that starts any harness (2027-01-01)

`delivery.ex`, pinned whole, asks the adapter of the run's harness for the line that says
how to go on with it (`resume_hint/1`, through `Vendors.adapter/1`), where it wrote out the
two it knew. A harness no adapter runs has no such line, as before. The text a message
carries is the spec's one atomic send, so no step, variable or check changed; the line
numbers into `delivery.ex` moved up by one.

## Re-read for a table that takes any harness's name (2027-01-01)

`ledger.ex`, pinned whole, refuses a run that names no known harness before it claims
anything (`ensure_known_harness/1`). Admission and its refusals are outside this spec,
whose row starts admitted. The table `harness_runs` was made again by migration 91, to take
any name and a third rail; the columns this spec reads and their rules are as they were,
and the migration runs before the Manager or the worker starts. So no step, variable or
check changed; the two line numbers into `ledger.ex` are today's.
