# computer_history: the capture buffer versus pause, disable and purge

Models Computer History's write path against the owner's three privacy
controls. The compux sidecar stamps each observed event with the wall clock.
The `Capturer` GenServer keeps it in an in-memory buffer, and a flush (the 2 s
timer, the 25-event size trigger, or `terminate/2`) hands the buffer to
`Ingest`. `Ingest` makes two calls to this machine's own store
(`ComputerHistory.Spool`, `device/history.db`, one GenServer and the one
writer of that file here): it reads the pause horizon and drops each event
stamped before it (or arriving while it is in force), then inserts the rest
into the spool, which refuses a row stamped inside an interval of the
store's fence. Against that it models:

- `/history pause <d>`: on this machine's store, one transaction that deletes
  the rows stamped in `[now, now + d]` and records that window in the fence,
  then the horizon (`pause_until`), then the reply. The home records the
  pause for every machine first and tells the computers before the reply;
  neither touches this store.
- `/history purge <w>`: the home's transaction (its notes and its interval,
  in `memory.db`), then, on this machine's store, one transaction that
  deletes spool rows in `[now - w, now]` and records that interval in the
  fence.
- `/history off`: flip the app env, call the `Controller`, save
  `machine.toml` whatever the call returned, and reply with what the stop
  confirmed (`ComputerHistory.switch_off/1`). A computer told from chat
  (`/history off` with its name, on its home) runs the same steps.

It also models the processes around the Capturer and their real supervision:
the `DynamicSupervisor` that restarts it (every start re-reads the enable bit),
the `Controller` that stops it (a `Process.whereis` lookup, then a
`terminate_child` call, as two steps), and the `:rest_for_one` supervisor that
restarts the Controller.

Two events and a clock of 0..3 cover the interleavings that matter: an event
stamped inside a window, and a flush before or after the window ends. Out of
scope as single calls (TLA_PLUS_MODELS.md §5.1), and covered by ExUnit: the
roll-up's purge guard, the carry of `memory.db`'s spool into this store
(migration 59), pruning at the 48 h sweep, `purge all` (`[0, now]`, a window
like any other) and the Setup UI disable path. The sending of sittings, the
home's refusal and note write, the home's half of a purge or pause and the
delivery to computers are `history_submit`'s. The spec header lists
everything else left out.

**Environment switches** (set per check):
- `OwnerCanPause`, `OwnerCanPurge`, `OwnerCanDisable`: the owner sends that
  command. Pause and purge are sent at most once. `/history off` is sent once,
  or again if a daemon restart killed it before its reply.
- `DaemonCanRestart`: the daemon stops and boots again. Only this machine's
  store (the spool, `pause_until`, the fence's intervals) and `machine.toml`
  survive.
- `ControllerCanCrash`: the Controller dies alone, at any point (for example
  `do_reconcile` raises), and `ComputerHistory.Supervisor` restarts it.
- `CapturerCanCrash`: a Capturer callback raises, and its DynamicSupervisor
  restarts it.
- `ReconcileCanTimeOut`: `/history off`'s reconcile call gives up after its
  15 s timeout (`controller.ex:55`, `:63-64`). The timer starts at
  `computer_history.ex:306`.
- `ReconcileCanStall`: that timeout can fire before the DynamicSupervisor has
  sent the Capturer `:shutdown`. Setting it `FALSE` is a timing assumption:
  the work before the `:shutdown` is app-env reads, `File.regular?` stats in
  `SidecarInstaller.installed?` (`controller.ex:150`,
  `sidecar_installer.ex:123-128`) and a `Process.whereis` (`controller.ex:197`),
  so the assumption fails only if the filesystem or the scheduler stalls for
  seconds. No safety rule needs it any more (see What holds).
- `MaxFaults` bounds restarts and crashes together (1 in every check).

**Mechanism switches** (`TRUE` is the real code; each is switched off by the
`needs` checks that show a rule depends on it):
- `IngestChecksPause`: Ingest has a pause gate at all. It reads the horizon
  once per batch and drops each event while the pause is in force,
  `now < pause_until` (`ingest.ex:181`, `:184`, `:237-246`). Off, nothing is
  dropped.
- `PauseByStamp`: the gate also drops each event stamped before the horizon,
  however late its batch is flushed: the `ts` half of
  `min(ts, now) < pause_until` (`ingest.ex:240-241`), the CH-1 fix. Off, the
  gate is the flush-time rule of 693970b7.
- `StopBeforeReply`: `/history off` replies only after its reconcile call
  returns, and that call returns only after the Capturer has exited
  (`computer_history.ex:235`, `:243-247`, `:306`, `controller.ex:63-64`,
  `:202`).
- `SaveBeforeReply`: `/history off` writes `machine.toml` before it replies
  (`computer_history.ex:234-237` before `history.ex:758-759`).
- `BootReconciles`: a started or restarted Controller reconciles in
  `handle_continue` (`controller.ex:67-89`).
- `OffConfirmsStop`: an exit of the reconcile call (no Controller, a crash
  mid-call, a timeout) comes back as `{:error, {:reconcile_failed, _}}`
  (`computer_history.ex:304-311`), and `/history off` then says the stop could
  not be confirmed instead of "nothing new is captured" (`history.ex:838-843`).
  Off, the exit reads as a confirmed stop (the code at 693970b7).
- `InitChecksEnabled`: every Capturer start, a DynamicSupervisor restart
  included, re-reads `ComputerHistory.operative?/0` and returns `:ignore`
  while the feature is off (`capturer.ex:130-136`); the DynamicSupervisor then
  deletes the child.
- `InsertChecksIntervals`: the spool insert refuses, inside its own
  transaction, each row whose `ts` lies inside an interval of the store's
  fence, a purge's or a pause's, bounds inclusive like the fence's `DELETE`
  (`computer_history_sql.ex:659-702`, `:1047`, `:1162-1173`), the CH-2 fix.
  Off, it is the plain `INSERT OR IGNORE` of 693970b7.
- `StopsBeforeFlush`: `terminate/2` runs `stop_driver` and the lock release
  before its best-effort flush (`capturer.ex:603-605`), the C1 fix. Off, it is
  the code before the fix: the flush first, then the stop.
- `PauseFences`: `/history pause` applies its window `[now, until]` to this
  machine's store before it stores the horizon (`history.ex` `apply_here/2`
  → `Delivery.apply_here/1` → `Spool.apply_intervals/3`): one `fence_window`
  transaction deletes the rows stamped inside it and records it in the fence,
  then `pause_from` stores the horizon (`raise_pause_until/2`). Off, the pause
  is the horizon alone, the code before 826ba83a.

## What holds

Check 01 runs with daemon restarts, a Controller or a Capturer crash at any
point, reconcile timeouts that may fire before the `:shutdown`
(`ReconcileCanStall = TRUE`, so it needs no timing assumption), and a pause.
Checks 31 and 32 run in the same setting:
- Nothing captured after the `/history off` reply lands in the spool (the
  disable half of M32 invariant 12). This rests on `StopBeforeReply` (check
  02), on `SaveBeforeReply` across a restart (check 03), on `OffConfirmsStop`
  when the Controller dies or the call times out (check 18, today's CH-3
  paths), and on `InitChecksEnabled` when a Capturer restart races the
  disable (check 19, today's CH-4 path).
- Nothing captured after the pause reply is stored, and nothing captured
  while the stored pause is in force is ever stored, whenever its batch is
  flushed (M32 invariant 12's pause half, and the claim at
  `ingest.ex:225-236`). Since 826ba83a two mechanisms each hold this alone:
  Ingest's gate, and the pause's own fence (`PauseFences`), which records the
  window before the horizon is stored, so every event a stored pause covers
  reaches an insert that refuses it. With both on, as in the code, no single
  switch breaks the rule, so each is checked with the other off, and the
  code holds a fortiori (a fence or a gate only ever keeps an event out):
  - 31, the fence off: the rules rest on the gate existing at all
    (`IngestChecksPause` off, checks 17 and 04, store an event while the
    pause is still in force, in 7 and 6 states) and the first also on the
    CH-1 fix (`PauseByStamp` off, check 27, brings back CH-1's path, a flush
    after the horizon, in 8 states).
  - 32, the gate off: the rules rest on the fence (`PauseFences` off, checks
    34 and 33, the same configurations as 17 and 04) and on the insert
    reading it (`InsertChecksIntervals` off, check 35, 6 states: the window
    is recorded but never read).
- `terminate/2` stops the sidecar and releases the lock before its flush
  makes any store call (a proposed rule from the Capturer moduledoc; C1, fixed in
  eebf68fb). Those store calls can outlast the
  DynamicSupervisor's 5 s shutdown, and the kill that follows skips whatever
  `terminate/2` has not reached. This rests on `StopsBeforeFlush` (check 30):
  flush-first, a Capturer crash reaches the flush's pause check with the
  sidecar still alive, in 2 states. The lock is not modelled; its release is
  in the same step as the stop. Test: `capturer_test.exs` "a flush blocked on
  the Repo leaves the sidecar reaped and the lock released". A degrade
  (`degrade/2`, `capturer.ex:580-586`, not modelled) takes the same order,
  because a `:shutdown` that arrives during its flush is killed 5 s later.
  Test: "a degrade flush blocked on the Repo leaves the sidecar reaped and the
  lock released".

Check 05 runs with a Controller or a Capturer crash at any point, daemon
restarts and reconcile timeouts, including ones that fire before the
`:shutdown`:
- After the `/history off` reply, confirmed or not, capture eventually stops
  for good. This rests on `BootReconciles` (check 06) and on
  `InitChecksEnabled` (check 20, today's CH-4 lasso).
- Fairness is weak fairness on the Capturer, the DynamicSupervisor, the
  Controller and its supervisor, and the steps of a command already running.
  The owner, the clock, the sidecar's events, crashes and timeouts get none.
- The pause is off in 05, because a pause only decides whether a batch is
  dropped or stored.

Check 11 runs with a purge, `/history off`, Capturer crashes and daemon
restarts:
- No event stamped inside the purged window lands in the spool after the
  purge, whether it was still buffered, in a batch already past its pause
  check, or flushed by `terminate/2` (`purge.ex:3-14`, the claim at
  `computer_history_sql.ex:679-685`, and M32 §12). This rests on
  `InsertChecksIntervals`: off (check 28), CH-2's 5-state
  path is back. With the fence switched off for `terminate/2`'s insert only
  (a hand edit, reverted), 11 fails in 6 states through a Capturer crash, so
  11 covers that path too.
- The pause is off in 11: the pause gate runs before the insert and never
  moves an event into the spool.

The checks that found CH-1, CH-3 and CH-4 now hold in their original,
smaller settings, each with a `needs` check that switches the fix off and
gets the old counterexample back: 09 and 10 (CH-1; checks 21, 22 with
`PauseByStamp` off; these four run with the pause's own fence off, which
would otherwise hold them alone), 12 and 15 (CH-3; checks 23, 26 with
`OffConfirmsStop` off), 13 and 14 (CH-4; checks 24, 25 with
`InitChecksEnabled` off).

Witnesses:
- Check 07: the terminate-time flush of `/history off` writes buffered events
  before the reply. This covers the plan's hypothesis that this flush writes
  only events from before the acknowledgement.
- Check 08: a batch whose pause check ran before the pause was stored is
  inserted after the owner has read "paused until …". The rows land after the
  ack, but every one was stamped before it, so invariant 12 is not broken.
- Check 16: CH-4's second path, now harmless. The Controller's `whereis`
  returns a Capturer that then exits; its restart declines because the
  feature is off, so the Controller's `terminate_child` is answered
  `{:error, :not_found}`, logged "already gone" (`controller.ex:211-212`),
  with no Capturer running.
- Check 29: CH-2's path, now closed. A row stamped inside the purged window
  reaches the spool insert after the purge committed, and the fence refuses
  it (`computer_history_sql.ex:686-696`), so the fence is not vacuous.

**One more of each entity, run by hand** (TLC 2.19, `-workers auto`): each row
changes the check's constants as shown, and every other constant stays as in
the check.

Checks 31 and 32 (826ba83a) were not re-run by hand with one more of each
entity; 01, 31 and 32 each take about 40 s at the committed bounds.

On this revision (per-event pause gate, `OffConfirmsStop`,
`InitChecksEnabled`, and 01/05 with every fault switch on). These runs predate
the `PauseByStamp` switch; with it `TRUE`, as in 01 and 05, the model is the
same:

| Check | Change | Result | Distinct states |
|---|---|---|---|
| 01 | `MaxFaults = 2` | holds | 14,393,154 |
| 05 | `MaxFaults = 2` | holds | 535,592 |

With `StopsBeforeFlush` (the C1 fix), 05 at `MaxFaults = 2`, with
`TeardownBeforeTermFlush` added, holds with 577,452 distinct states
(`-workers 1`). The 01 row above predates the switch and was not re-run.

On the previous revision (before the CH-1, CH-3 and CH-4 fixes, with 01 at
`ControllerCanCrash = CapturerCanCrash = ReconcileCanStall = FALSE` and 05 at
`CapturerCanCrash = FALSE`):

| Check | Change | Result | Distinct states |
|---|---|---|---|
| 01 | 3 events | holds | 10,977,935 |
| 01 | clock 0..4 | holds | 1,307,319 |
| 01 | `MaxFaults = 2` | holds | 1,775,112 |
| 05 | 3 events | holds | 1,022,558 |
| 05 | clock 0..4 | holds | 170,755 |
| 05 | `MaxFaults = 2` | holds | 419,266 |
| 05 | `OwnerCanPause = TRUE` | holds | 2,874,210 |

All three bumps at once did not finish on that revision: the machine had
under 3 GB of free disk, TLC's state files filled it, and the run was
stopped. On the revision before it (before `ReconcileCanStall`, the
Controller's split lookup and crashes at any point) both held: 01 with
63,913,510 distinct states and 05 with 2,868,075.

## Plan hypotheses

- **Ingest checks the pause at write time: confirmed** (at 693970b7).
  `Ingest.ingest` called `capture_paused?`, which read `pause_until` through
  `computer_history_ensure_state` and compared it with `DateTime.utc_now()`,
  never the event's own `ts`. Since the CH-1 fix it reads the horizon once
  (`ingest.ex:176`, `:244`) and judges each event by `min(ts, now)`
  (`:179`, `:232-241`).
- **Purge is one transaction that sets the watermark, and spool inserts do
  not check it: confirmed** (at 693970b7). `purge_window`
  (`computer_history_sql.ex:510-562`) deleted, then raised
  `purge_watermark_ts` (`:549`), inside one `BEGIN IMMEDIATE` (`:1212`), all
  in one Repo call. `insert_events` (`:311-336`) was a plain `INSERT OR
  IGNORE`. Only the summarizer's `write_cycle_result` read the watermark
  (`:996-1024`). Since the CH-2 and CH-5 fix the purge records an interval
  in the same transaction as its `DELETE`, today in this machine's store
  (`fence_window`, `:1037-1059`), and the insert checks every recorded interval
  (`:659-702`).
- **`/history off`: env flip, then terminate the Capturer, then save
  config: confirmed.** The order is (`ComputerHistory.switch_off/1`, from
  `disable/1`, `history.ex:870-875`):
  1. flip (`computer_history.ex:224-230`);
  2. a synchronous reconcile (`:235`, `:243-247`), which returns after
     `DynamicSupervisor.terminate_child` returns, which waits for
     `terminate/2`; since the CH-3 fix an exit of the call comes back as an
     error, not `:ok`;
  3. save to `machine.toml` (`:236`), whatever the reconcile returned;
  4. reply (`history.ex:823-854`), chosen by both outcomes.
- **Events captured during a pause but flushed after it ends are stored:
  confirmed → CH-1 (fixed).**
- **Buffered events land inside a purged window, known and tolerated:
  confirmed → CH-2 (fixed).** At 693970b7 the summarizer test
  (`summarizer_test.exs:1297-1312`, "a note the repo refuses is never logged
  as ok") purged `[0, 5000]`, inserted an event stamped 1000 afterwards, and
  asserted `memory_written: false`. It covered the memory only; no test
  covered the raw spool row, which stayed. The test now purges from inside the
  stub adapter's call, after the batch was read, and `purge_test.exs` "the
  spool fence" covers the row.
- **The terminate-time flush of `/history off` writes only events captured
  before the acknowledgement: confirmed (check 01, witness 07).** The EXIT
  queues behind the Capturer's earlier messages, and `terminate/2` flushes
  only what is already buffered (`capturer.ex:595-607`). The reply waits for
  that. The plan did not anticipate the other paths to the same reply that
  broke the disable half, CH-3 and CH-4; with both fixed, 01 no longer needs
  the timing assumption it once did.

## Findings

Every finding below was confirmed by walking the counterexample through the
code on `dev`. None has been reproduced on a running daemon. To see a
counterexample, run `make -C tla check SPECS=computer_history` and open
`tla/out/computer_history/<check>.txt`. The counterexample and **Code** lines
of a fixed finding cite 693970b7, where it was found; its **Fix** lines cite
the fixed code.

### CH-1: a pause does not cover events flushed after it ends
- **Severity:** medium (it happens at the end of every pause while the owner
  is active; the leak is bounded to what is buffered at the horizon, at most
  one 2 s flush interval or 25 events).
- **Status:** fixed (d514e149).
- **Checks:** 09 (M32 invariant 12) and 10 (the rule the fix now claims) hold;
  21 and 22 get the old counterexamples back with `PauseByStamp` off (the
  flush-time gate), in 8 and 7 states (7 and 6 before 826ba83a, whose pause
  stores its horizon a step after its fence). 31 holds both rules with every
  fault on; 27 gets the same path back there with `PauseByStamp` off. 04 and
  17 switch the whole gate off (`IngestChecksPause`), so their 6- and 7-state
  traces store an event while the pause is still in force, not CH-1's flush
  after the horizon. All of these run with the pause's own fence off: since
  826ba83a the fence alone also holds both rules (32).
- **Counterexample:**
  1. The owner pauses for one tick, and the reply comes back.
  2. The sidecar observes an event inside the pause, and the Capturer buffers
     it.
  3. The horizon passes.
  4. The next flush's pause check reads the horizon, finds it past, and
     inserts the batch, including the event stamped inside the pause.
- **Code:**
  - `ingest_event` buffers the event (`capturer.ex:419-430`), and the 2 s
    timer flushes the buffer (`:325-335`).
  - `capture_paused?` compares `utc_now()` with `pause_until`
    (`ingest.ex:213-222`) and never the event's `ts`, then inserts
    (`:212`).
  - Nothing flushes or fences the buffer at the pause ack. The design
    describes that step (MILESTONE_32 §7.1, and invariant 12: "the capturer
    stamps a stop-fence and drops later-stamped events"), and the code has
    none.
  - `history_test.exs:332-354` shows the same event being written once the
    horizon is in the past.
- **Clock:** the event's `ts` is the sidecar's clock (`wire.ex:95`); the pause
  check reads the daemon's `utc_now()` (`ingest.ex:221`). The spec uses one
  clock for both, since both read the same machine's wall clock.
- **Impact:** the last seconds of every pause are recorded, although the owner
  was told "paused until X". This breaks M32 invariant 12 for the pause.
  Frames held while the recorder is handshaking (`capturer.ex:453-458`) can
  widen the window.
- **Fix:** Ingest reads the horizon once and splits the batch event by event
  (`ingest.ex:173-179`): an event is dropped when `min(ts, now) < pause_until`
  (`:231-235`), an unparseable horizon drops every event (`:232`), and an
  event with no integer `ts` is dropped while a horizon is set (`:237-240`).
  The paused count is added to `dropped`, and a batch with no survivors makes
  no insert call (`:183-192`). Every flush path (timer, size trigger, ack,
  `exit_status`, degrade, `terminate/2`) reaches Ingest through `do_flush`
  (`capturer.ex:489-493`), so each is covered. Side effect, allowed by
  MILESTONE_32 §7.1 ("discarded"): events still buffered from before the pause
  began are dropped too, as the old flush-time check already did. Tests:
  `ingest_test.exs` "pause horizon (inv. 12)"; `history_test.exs` "pause is
  ENFORCED at ingest" now asserts the pre-horizon event stays out after the
  horizon.

### CH-2: buffered events land inside a purged window
- **Severity:** low (bounded to what is buffered or in flight at the purge:
  at most one 2 s flush or 25 events).
- **Status:** fixed (d514e149).
- **Checks:** 11 holds with `/history off`, Capturer crashes and daemon
  restarts; 28 gets the old 5-state counterexample back with
  `InsertChecksIntervals` off; witness 29 shows the fence refusing the late
  row.
- **Counterexample:**
  1. An event is captured, and a flush passes its pause check, so the batch
     is in flight.
  2. The owner's purge of that window commits.
  3. The flush's insert lands the event inside the purged window.

  An event still in the buffer at the purge lands the same way.
- **Code:**
  - The purge window is `[now - ms, now]` (`purge.ex:77`), and it deletes only
    rows already in the spool (`computer_history_sql.ex:518`).
  - The insert (`:323-336`) never reads the watermark (`:549`).
  - `ingest.ex:174` and `:188` are two Repo calls, so a purge can commit
    between them.
- **Clock:** the purge window comes from the daemon's clock (`purge.ex:57`),
  and the event's `ts` from the sidecar's (`wire.ex:95`); the spec uses one
  clock for both.
- **Impact:**
  - Raw activity from the purged window reappears in the spool after "Purged
    N event(s)". It stays until the 48 h sweep and is counted in `/history
    status`.
  - The late row gets a fresh id above the summarizer's cursor, so the next
    cycle reads it (`summarizer.ex:429-430`, no purge check) and sends it to
    the summarizer's route, after the owner was told it was purged.
  - The summarizer then refuses the note, because its `provenance_from_ts`
    (the sitting's earliest `ts`, `summarizer.ex:952`) is at or before the
    watermark (`computer_history_sql.ex:1021-1024`), and the cursor still
    advances (`:986-993`), so the sitting's post-purge activity is never
    summarized.
- **Fix:** the one high-water watermark is replaced by recorded purge
  intervals (owner decision). `purge_window` records `[from, to]` with its
  `issued_at` in the transaction that deletes the rows
  (`computer_history_sql.ex:607-648`). The spool insert checks each row's
  integer `ts` against every recorded interval, inclusive, inside its own
  transaction (`:359-403`, `:665-676`): that is the one placement that also
  stops a batch already past Ingest's pause check, because the purge and the
  insert are each one transaction on the single writer. The fenced count is
  logged (`:406-412`); a row with no integer `ts` is left to the `NOT NULL`
  refusal. Every flush path reaches this insert (`ingest.ex:201` is its only
  caller). Tests: `purge_test.exs` "the spool fence" (a late row at and
  inside the bounds, and an older window still fencing after a newer one),
  `purge_fence_log_test.exs`.
- **Also fixed with it** (the over-refusal the validator found in the
  summarizer, outside this model): a note or thread is now refused only when
  a purge issued after its batch was read reaches it. The reader takes the
  purge mark, the id of the latest recorded purge, before it reads
  (`Summarizer.run_session/4`, `Rollup.maybe_run/3`), and the write refuses
  when an interval with a higher id intersects the note's provenance
  (`computer_history_sql.ex:1122-1132`) or the window of everything the
  roll-up read (`:1201-1209`, `Rollup.read_scope/3`). A windowed purge no
  longer voids every later note of a sitting that began before it, and a
  purge before the roll-up no longer refuses the threads built from the
  notes around it. Ids, not clocks: a clock step cannot reorder a purge and a
  read. Tests: `summarizer_test.exs` "purge intervals and the note write"
  (including a purge landing right after the batch read, which pins the mark
  before the read), `summarizer_rollup_test.exs` (a purge before the roll-up;
  a purge right after its notes read; a purge during it that reaches a note
  no thread cites), `persistence_test.exs` "roll-up write".
- **Not fixed by it:** the purge acknowledgement used to say the removed
  threads "are rebuilt at the next roll-up from what remains". The roll-up
  reads only the surviving threads and the notes written since the last
  roll-up (M32 §24: "the next roll-up rebuilds from the surviving notes since
  the last roll-up"), so an older note that only a removed thread cited backs
  no thread again, and with no new note there is no roll-up at all. The
  acknowledgement now says what the roll-up does (`history.ex`, `run_purge/2`;
  owner copy sign-off pending). Re-reading those orphaned notes would be a
  design change and is an open owner question.

### CH-3: `/history off` replies without confirming the Capturer stopped
- **Severity:** low (both triggers are unlikely, and capture stops once the
  Controller reconciles).
- **Status:** fixed (d514e149).
- **Checks:** 12 (dead Controller) and 15 (stalled reconcile) hold; 23 and 26
  get the old 9-state counterexamples back with `OffConfirmsStop` off. 01
  holds the disable half with both triggers on (18).
- **Counterexample, check 12:**
  1. The Controller dies.
  2. `/history off` flips the env. Its reconcile call exits (`:noproc`), and
     `reconcile_runtime` returns `:ok`.
  3. The config is saved, and the owner is told "nothing new is captured".
  4. The still-running Capturer buffers and flushes an event captured after
     the reply.

  The restarted Controller's boot reconcile (`controller.ex:55-63`) stops the
  Capturer later, so capture does stop (check 05).
- **Counterexample, check 15:** the reconcile call times out before the
  Controller has had the DynamicSupervisor send `:shutdown`. The same
  `catch :exit` returns `:ok`, the reply goes out, and the running Capturer
  stores an event captured after it. The Controller then stops the Capturer.
- **Code:**
  - `computer_history.ex:67-74` catches every `:exit` (`:noproc`, a timeout,
    a crash mid-call) and returns `:ok`, and `history.ex:448` ignores the
    result.
  - Neither the Capturer nor Ingest reads the enable bit
    (`capturer.ex:112-162`, `ingest.ex:171-202`).
- **Impact:** events captured between the reply and the Capturer's actual stop
  are stored.
- **Confidence, check 12:** it needs the Controller to die **alone**, for
  example `do_reconcile` raising (`controller.ex:82-85`), right at
  `/history off`. A DynamicSupervisor crash also restarts the Controller
  (`:rest_for_one`, `supervisor.ex:55-66`), but it shuts the Capturer down
  first, so it cannot cause this. The window is then the supervisor's
  restart latency.
- **Confidence, check 15:** it needs the reconcile to take longer than the
  5 s call timeout before the `:shutdown` is sent. The work before it is
  app-env reads, file stats and a `whereis` (see `ReconcileCanStall`), so only
  a stalled filesystem or scheduler does this.
- **Fix:** `reconcile_runtime(server \\ Controller)` returns any exit of the
  call as `{:error, {:reconcile_failed, reason}}` and logs it at error
  (`computer_history.ex:68-75`). `/history off` reconciles only on macOS, the
  one host with a rail (`history.ex:482`, `:487-488`), through a
  `:computer_history_controller` context seam (`:64`), always saves
  (`:490-493`), and picks one of four replies from `{stop, save}`
  (`:426-459`): "nothing new is captured" only for a confirmed stop and a
  saved setting; an unconfirmed stop says the recorder could not be confirmed
  stopped and points to `/history status`. There a Capturer that does not
  answer the status call in time reads "not answering (it may still be
  running)", not "not running" (`capturer.ex:113-122`, `history.ex:123`), so
  "not running" means the process is gone. `Controller.reconcile/2` waits
  15 s (`controller.ex:50`, `:58-59`), above the two children's 5 s
  shutdowns, so a slow `terminate/2` flush no longer turns into a false
  failure. Side effect: a timeout after the `:shutdown` (a Repo stalled for
  over 15 s) now reports an unconfirmed stop, which is true. Tests:
  `history_test.exs` (absent controller, crashing controller, non-macOS host,
  confirmed stop, a status that does not answer), `controller_test.exs`
  (`reconcile_runtime` with no controller, `reconcile/2`'s timeout),
  `capturer_test.exs` "status/2". The two save-failure replies have no
  ExUnit test: `ConfigStore` offers no failure seam.

### CH-4: a Capturer restart racing `/history off` keeps capturing until the next boot
- **Severity:** medium (the trigger is rare, but the owner is told capture is
  off while it goes on indefinitely).
- **Status:** fixed (d514e149).
- **Checks:** 13 and 14 (liveness) hold; 24 gets the old 13-state
  counterexample back with `InitChecksEnabled` off, and 25 the old lasso. 01
  and 05 hold with Capturer crashes on (19, 20). Witness 16 now shows the
  second path ending in "already gone" with no Capturer running.
- **Counterexample, check 13:**
  1. A Capturer callback raises. `terminate/2` runs, and the process exits.
  2. Before the DynamicSupervisor restarts it, `/history off` flips the env.
  3. The Controller's `Process.whereis(Capturer)` finds no process, so
     `ensure_stopped` does nothing and the reconcile returns.
  4. The DynamicSupervisor restarts the Capturer.
  5. `/history off` saves and replies.
  6. The new Capturer captures and stores events.

  Nothing reconciles again while the daemon runs (check 14).
- **Second path (witness 16):**
  1. `whereis` returns the Capturer while it is still in `terminate/2`.
  2. It exits, and the DynamicSupervisor restarts it.
  3. The Controller's `terminate_child` then names the old pid.
  4. OTP answers `{:error, :not_found}` for a pid whose EXIT it has already
     handled. That was checked against a plain DynamicSupervisor. The error
     is ignored (`_ =`, `controller.ex:118`), and the log still says
     "stopped".
- **Code:**
  - `ensure_stopped` returns `:ok` on a nil pid and ignores a `terminate_child`
    error (`controller.ex:112-121`).
  - The Capturer is a `:permanent` child (the `use GenServer` default,
    `capturer.ex:49`) of the DynamicSupervisor (`supervisor.ex:61`).
  - Its `init` (`capturer.ex:112-162`) and Ingest never check the enable bit.
  - `reconcile_runtime` is called only from `history.ex:448`.
- **Impact:** capture continues after "Computer history disabled — nothing new
  is captured" until the daemon restarts. `config.toml` says disabled, so the
  next boot does not start it. Meanwhile `/history status` shows "Computer
  history: off" beside "Capture: running".
- **Confidence:** it needs a Capturer crash, for example a Repo call past its
  5 s default (`repo.ex:3936-3944`), and the windows are tiny:
  - The first path needs the Controller's `whereis` to run between the old
    Capturer's exit and its restart. The DynamicSupervisor restarts the child
    in the same message that handles its EXIT, and `Capturer.init` does no
    I/O (`capturer.ex:112-162`; the lock and the Port wait for
    `handle_continue`). So the window is the time the EXIT spends in the
    DynamicSupervisor's mailbox: microseconds when it is idle.
  - The second path needs the Capturer to exit and be restarted between the
    Controller's `whereis` and its call. That window is a few instructions of
    Controller code, and a slow crash `terminate/2` flush (a Repo call) can
    widen it.
- **Fix:** `Capturer.init/1` re-reads the one resolver,
  `ComputerHistory.operative?/0` (injectable as `:operative_fun`), and
  returns `:ignore` while the feature is off, before it traps exits or builds
  any state (`capturer.ex:130-136`). On a restart the DynamicSupervisor then
  deletes the child. The name is registered before `init` runs and History
  flips the env before it calls, so either the Controller's `whereis` sees
  the new pid and stops it, or `init` reads the flip and declines: both paths
  close. The Controller takes `:ignore` from `start_child` (a start racing
  the flip, `controller.ex:126-127`) and logs `terminate_child`'s answer:
  `:ok` as "stopped", `{:error, :not_found}` as "already gone"
  (`:142`, `:146-152`). Tests: `capturer_test.exs` "a restart racing
  /history off (CH-4)" (the DynamicSupervisor is suspended to hold the EXIT),
  `controller_test.exs` (a child that declines), `controller_stop_log_test.exs`
  (a not-found stop).

### CH-5: `/history purge all` stops every later session note and thread
- **Severity:** high (after one `purge all`, the rail never writes another
  session note or thread, silently, until the state row is repaired).
- **Status:** fixed (d514e149).
- **Check:** none. It is a single-call fact about stored state, outside the
  model (`purge all` is out of scope, see the spec header); ExUnit covers it.
- **Code:**
  - `purge all` bounds its window with a far-future ceiling:
    `@max_ts 9_999_999_999_999` (`purge.ex:26`), `bounds(:all, _now)` →
    `{0, @max_ts}` (`:76`).
  - `purge_window` raises the watermark to the window's end and never lowers
    it: `SET purge_watermark_ts = MAX(COALESCE(purge_watermark_ts, 0), ?)`
    (`computer_history_sql.ex:546-550`). After `purge all` it is
    9_999_999_999_999 for good.
  - The summarizer's note write refuses any note whose
    `provenance_from_ts <= watermark` (`computer_history_sql.ex:1021-1024`),
    and the roll-up rejects threads the same way (`:1079-1081`). Every future
    timestamp is below the watermark, so every note and every thread is
    refused.
- **Impact:** once the owner runs `/history purge all`, capture goes on and
  raw events keep reaching the summarizer's route, but no session note or
  thread is ever written again; recall and "what am I working on" go stale
  with nothing in `/history status` to say why.
- **Fix:** `purge all` is `[0, now]` (`purge.ex:75-79`; `@max_ts` is gone).
  A row stamped in the future by a backwards clock step is therefore not
  covered; the 48 h sweep deletes it 48 h after its stamp (owner decision).
  Migration 32 (`repo.ex:4210-4229`, `computer_history_sql.ex:276-299`)
  carries a stored watermark W over as one interval `[0, min(W, now)]` issued
  at the migration, the sentinel included; nothing reads or writes a
  watermark any more. The old column stays, unread, because `fermix upgrade`
  can roll back to the previous engine, which reads it on every state read
  (a later release drops it). Because the note and thread guard
  now counts only purges issued after a batch was read, that interval
  refuses nothing, and the fence refuses only rows stamped before the
  upgrade, which a restarted daemon no longer holds. The retention sweep
  prunes an interval once it was both issued and ended before the 48 h cutoff
  (`computer_history_sql.ex:421-445`). Tests: `persistence_test.exs`
  "migration 32" (a windowed watermark, the sentinel, a store that never
  purged) and "purge intervals" (issue order, pruning), `purge_test.exs`
  "purge all records [0, now] and later capture is still stored",
  `summarizer_test.exs` "a note is written for activity after purge all".

## Assumptions

- **Timing:** no `holds` check of a safety rule needs `ReconcileCanStall =
  FALSE` any more: 01-04 and 17-19 set it `TRUE`, and so do 05, 06 and 20.
  The smaller checks that set it `FALSE` do so only to keep their scenario
  small; 15 and 26 set it `TRUE` for CH-3's stalled-reconcile path.
- A daemon restart is a hard stop, and buffered events are lost. A clean
  shutdown's `terminate/2` flush is the same as a flush just before the stop,
  which the model allows.
- A `:flush` timer message queued ahead of the EXIT writes the same buffer
  `terminate/2` writes, so flushes are modelled only before the EXIT.
- `terminate/2` finishes within the DynamicSupervisor's 5 s shutdown. A kill
  after it would only lose buffered events: `stop_driver` and the lock release
  run before the flush (`capturer.ex:603-604`), which `TeardownBeforeTermFlush`
  checks. A `:kill` that skips `terminate/2` altogether closes the Port, the
  sidecar exits on stdin EOF (one wedged in a native call does not, and leaks
  until killed: `Compux.Port.kill/1`'s doc), and the lock goes stale 30 s after
  its last heartbeat and is broken by the next acquire (`singleton_lock.ex:34`);
  the lock is not modelled.
- The sidecar's `ts` and the daemon's `utc_now()` read the same machine clock
  (CH-1, CH-2).
- The purge fence works at tick granularity: an event captured after the
  purge in the same tick (`ts = clock = hi`) is refused too. That
  over-approximates the code's 1 ms edge, and no property depends on it.
- A backwards clock step after a purge: until the clock passes the
  interval's end again, the insert refuses an event the sidecar stamps inside
  it (logged at info, counts only). The window stays purged, so this is the
  fence working, not a defect; the model has one clock that never steps back.
  A row stamped after `now` by the same step survives `purge all` (see CH-5).
- The owner purges once and pauses once, so the model holds at most one
  interval of each; that the insert checks every recorded interval, not only
  the latest, is covered by ExUnit (`purge_test.exs`).
- A purge or pause from chat is two transactions on two stores: the home's
  (`purge_notes/5` or `pause_window/5`, in `memory.db`), then this machine's
  (`fence_window/4`). Only the second touches what this spec models, and it
  is one `BEGIN IMMEDIATE` transaction on this store's single writer, as the
  insert is, so the fence's either-or (the `DELETE` removes the row, or the
  insert sees the interval) holds as it did when the purge was one
  transaction. The window is fixed when the command starts, so an event
  captured between the two transactions is stamped after a purge's window.
  Where the second fails after the first, the first stands (the home takes
  nothing from the window), the reply says this machine has not applied it
  yet, and the home scheduler's tick applies it (see `history_submit`'s
  README). On a computer,
  a purge or pause delivered by its home reaches this store through a
  connection of its own (`Spool.apply_at/3`), whose transactions SQLite
  serializes with the `Spool` process's, so the same holds there.
- The pause's horizon is written in one statement that only ever raises it
  (`ComputerHistorySql.raise_pause_until/2`, from `Spool.pause_from/4`), so a
  pause the home names in a refusal or a delivery, written beside a pause from
  chat, can no longer lower it (it was a read and a write until 18710c89).
- `/history off`'s env flip is a `get_env` (`Config.current/0`) and a
  `put_env` (`computer_history.ex:224-230`), folded into one step: no other
  writer of that key is in scope.
- The Controller's start of a Capturer (`ensure_started`) is folded with the
  DynamicSupervisor's `start_child` and the Capturer's `init` read of the
  enable bit. It runs only on a boot with the feature enabled, which no
  property depends on; the `:ignore` answer of a start that races a disable
  is covered by ExUnit (`controller_test.exs`).
- A DynamicSupervisor restart folds the new Capturer's name registration and
  its `init` read of the enable bit into one step. That is sound: a
  Controller `whereis` after the flip either sees the new pid and stops it,
  or the `init` read sees the flip.
- The model's host has a recorder (a Mac, or since 8240551b a Linux computer
  whose paired helper records there). On a host with none, `/history
  off` makes no reconcile call (`reconcile_here/2`, `computer_history.ex:243-249`),
  and the rail's supervisor runs there only as the home's primary, with no
  store and no recorder to stop (`supervisor.ex:59-66`); on a device its
  `init/1` answers `:ignore`.
- Two `/history` commands from different channels can run at once (each runs
  in its ingress process, `gateway.ex:377`), so each command is its own actor.

## Seen while reading, not modelled

These are single-call facts rather than interleavings, so each belongs in
ExUnit or a doc fix.
- Ingest's pause check fails **open** on a state-read error
  (`ingest.ex:248-251`: "a state-read error: not paused"). An unparseable
  horizon fails **closed** (`:255-267`, `:233`), and its comment calls the
  pause "a privacy control". Since 826ba83a a pause's own fence refuses the
  events it covers whatever the horizon read says.
- There is no resume verb. The design says "resume is explicit or after the
  duration, announced either way" (MILESTONE_32 §12). The code has only the
  horizon: `history.ex:79-94`; nothing clears it (`Spool.set_pause_until/2`
  is gone, H8 of the M97 review). It
  sends no announcement when the horizon passes. Because the horizon is never
  cleared, an event with no integer `ts` is dropped for good once any pause
  was set (`ingest.ex:238-241`); every real event carries one.
- Resolved: the design's stop-fence (MILESTONE_32 §12, invariant 12) does not
  exist as such. For `/history off` the synchronous terminate makes it
  unnecessary on the normal path; for the pause, Ingest's per-event stamp
  check now does its job (CH-1).
- Resolved: `controller.ex` called the Controller "the LAST child of the
  Supervisor", but `Retention` comes after it (`supervisor.ex:73-78`). The
  moduledoc now says it follows the DynamicSupervisor (`controller.ex:12-15`).
- Resolved: `controller.ex` said reconcile re-runs "on every enable/disable
  act (the wizard's enable, `/history off`)". The moduledoc now says it runs
  only from `/history off`, and an enable takes effect at the next boot
  (`controller.ex:15-17`).
- Resolved in 18710c89: `history.ex` said the rail runs only on macOS
  because `FermixCore.Application` starts its supervisor there alone. The
  off is now `ComputerHistory.switch_off/1`, which makes the reconcile call
  only where this system has a recorder, and says so.
- Resolved in 18710c89: the failure reply of `/history pause` said "capture
  is NOT paused" when this machine's apply failed, though the home had
  already recorded the pause. It now says the home holds the pause, that
  this Mac's recorder could not be paused yet, and that the scheduler's tick
  tries again (`pause_text/2`, `history.ex:571-580`); a home transaction
  that does not commit says nothing changed.

## Re-read for computer history on every computer (826ba83a, 2026-11-11)

Computer history from every computer (M97 §8.1, §8.5) staled every pin:
- **The store.** The raw spool moved out of `memory.db` into this machine's
  own store, `ComputerHistory.Spool` (`device/history.db`), one GenServer
  that runs the same SQL (`ComputerHistorySql`) on its own connection.
  `Ingest`'s two calls, the Capturer's flush and the fence are the same calls
  on that process, each one transaction; the `memory/repo.ex` pins gave way
  to a `spool.ex` pin (`call`, `handle_call`, `insert_events`, `state`,
  `set_pause_until`, `fence`, `apply_intervals`, `apply_interval`,
  `pause_from`, `later_pause`, `mark_applied`). The Capturer's text changed
  only from Repo to store calls. No modelled step changed.
- **The purge** deletes the home's notes and records the home's interval
  first, then fences this machine's store (`Purge.fence_here/4`). The second
  is the spec's `PurgeCommit`, still one transaction; see Assumptions for why
  the atomicity the fence rests on still holds. The text and citations
  changed; the step did not.
- **The pause changed what the model does.** It now records its window in
  this store's fence before it stores the horizon, so the store refuses the
  events it covers, beside Ingest's gate. The model splits the pause into
  `PauseFence` and `PauseSet` and adds the mechanism `PauseFences`. With
  both on, checks 04, 17, 21, 22 and 27 would hold (their switch no longer
  breaks the rule), so the pause half left 01: 31 holds it with the fence
  off (04, 17 and 27 now cover 31), 32 with the gate off (33, 34 and 35 cover
  it), and 09, 10, 21 and 22 run with the fence off. Every pause
  counterexample is one state longer (the horizon is its own step).
- **The Controller** keeps the summarizer's scheduler running on the home and
  stops it with the Capturer on a computer; the scheduler is not modelled.
  The Capturer's reconcile is as before. The rail's supervisor gained `Spool`
  as its first child, and now starts on every primary and on a computer with
  a recorder.
- **Line numbers** in the spec and in this README's current-code sections
  point at the committed files. The findings' **Code** lines cite the code at
  693970b7 and their **Fix** lines the code at their fix, and were not moved.

## Re-read for history on the home and off for a named computer (18710c89, 2026-11-11)

18710c89 staled the `controller.ex`, `supervisor.ex`, `computer_history.ex`,
`purge.ex`, `computer_history_sql.ex`, `spool.ex` and `history.ex` pins:
- **The pause and the purge apply what this machine owes.** Both commands
  now apply this machine's store through `Delivery.apply_here/1`: every
  interval of this machine above its mark, oldest first, each one's fence
  and then a pause's horizon, the mark last (history_submit's HS-2 fix). In
  this scene the owner sends one pause and one purge, so what the step
  applies is the command's own interval, and one applied first by the other
  command's apply or by the home scheduler's tick is the same transaction at
  another moment. `PauseFence`, `PauseSet` and `PurgeCommit` are as before;
  their comments cite the new path, and the spec now pins
  `delivery.ex#apply_here`.
- **The pause's horizon only rises** (`raise_pause_until/2`, one `UPDATE`
  where `later_pause/2` was a read and a write). With one pause in the
  model it stores what `PauseSet` stores; `later_pause` left the `spool.ex`
  pin.
- **A failed apply here is said, and retried.** The reply to a pause or
  purge whose apply here fails says the home holds it and this Mac does not
  yet, and the scheduler's tick applies it. The model has no failing apply
  (header).
- **`/history off`** is `ComputerHistory.switch_off/1`: the env flip, the
  reconcile call where this system has a recorder, then the save, now to
  this machine's `machine.toml` (`ConfigStore.put_machine_table/3`, one
  write under the config lock), which boot reads `enabled` from. Same steps
  in the same order; `config` now names that file. `/history off <name>`
  has the named computer run the same function from an invocation
  (`MachineService` op `off`), its server's `history` offer switched off
  too, and it answers off only after a confirmed stop: the same steps.
- **The rail's supervisor** starts only where this system has a recorder,
  or on a home a computer can contribute to or that holds notes, with
  `Spool` only where there is a recorder; elsewhere `init/1` answers
  `:ignore`. The model's host is a Mac, where it is as before: `Spool`,
  `DynamicSupervisor`, `Controller`, `Retention` under `:rest_for_one`.
- **The Controller** hands the scheduler the store and, on a computer, the
  recorder's report; the Capturer's reconcile is as before.
- **`computer_history_sql.ex`** gained the off request, the computer's
  report, `raise_pause_until/2` and `rename_machine/3` (a move's), and the
  roll-up reads only the machines that contribute; none is a step here, and
  the insert's fence and `fence_window` are as before.

No modelled step changed. The line numbers in the spec and in this README's
current-code sections point at the committed files; the 826ba83a section
above again names `Purge.fence_here/4`, the code it read.

## Re-read for the review's fixes (c6fe1c48, 2026-11-11)

`c6fe1c48` staled every pin but the Capturer's, `wire.ex`, `ingest.ex` and
the sidecar installer's:
- **A store that does not open** no longer stops the rail: `Spool` stays up
  answering every call `store_unavailable`, and the Controller's reconcile
  wants the recorder only when the store opened (`store_open?/1`, a call to
  the Spool after the env and `installed?`). The model's store always opens
  (the header says so), and `/history off` never reaches the call: the env
  is read first and `and` stops there, so the work before the `:shutdown`
  is as `ReconcileCanStall` says.
- **`/history off`** dispatches through `off/2`: on a home with no computer,
  or alone where this machine records, it is `disable/1` and
  `ComputerHistory.switch_off/1` as before; on a home that records nothing
  it names the computers and changes nothing; a name goes to that computer.
- **`Spool.set_pause_until/2` is gone** (and its SQL): nothing writes the
  horizon but `raise_pause_until/2`. It left the `spool.ex` pin.
- **The home store's identity**: the pause and the purge apply here through
  `Delivery.apply_here/1`, which now reads the store's identity and counts
  the mark only under it, and `set_home_mark/3` takes the store. In this
  scene the store never changes, so the steps are as before;
  `history_submit` models the identity.
- **`computer_history.ex`, `supervisor.ex`, `purge.ex`,
  `computer_history_sql.ex`**: the identity, the store's status, the
  roll-up's machines and the retention sweep before each cycle; none is a
  step here.

No modelled step changed. The line numbers in the spec and in this README's
current-code sections point at the committed files.

## Re-read for HS-4's fix (1a89beae, 2026-11-11)

`1a89beae` staled the `computer_history.ex`, `delivery.ex#apply_here` and
`computer_history_sql.ex` pins: the home's history identity is its store's
token alone (`home_identity/1`), renewed when a stored copy is installed
(`renew_home_token/1`), and `Delivery.apply_here/1` reads it from the store
alone. In this scene the store never changes; no modelled step changed. The
line numbers in the spec and in this README's current-code sections point at
the committed files.

## Re-read for the computer's switches (M97 D27, 2026-11-12)

`101830533` staled the `computer_history.ex` pin. `switch_off/1` is now
`switch_recorder(false, _)`: the env flip, the reconcile where this system
has a recorder (`reconcile_here/2`, was `stop_here/2`), the save to
`machine.toml`, then, on the running engine's home, a word to the offers
reporter (`Switches.offers_changed/0`), since a computer's history offer now
follows its recorder; the offer step of `/history off <name>` is gone. The
modelled steps and their order are as before, and the word to the reporter
comes after the save and changes nothing this spec reads. `switch_on/1`, the
same steps the other way for a history line ticked at the computer, is no
step here (no re-enable is modelled). The line numbers into
`computer_history.ex` point at the committed file.

## Re-read for a Linux computer's recorder (M97 stage 4, 2026-11-14)

`8240551b` staled the `ingest.ex`, `controller.ex`, `supervisor.ex`,
`computer_history.ex`, `computer_history_sql.ex` and `history.ex` pins.
`recorder?/1` is now whether the paired helper records on this system
(`Compux.Protocol.history_systems/0`: macOS, and Linux through its
accessibility bus) and this engine is not an Always On server's primary,
where nobody sits; the supervisor and the Controller follow it. A Linux
computer runs the same Capturer, Ingest, store, Controller and commands as a
Mac, so the scene's host is either, and `/history off` there makes the same
reconcile call. Ingest also drops the text of `password text` and `terminal`
elements, a per-event gate (Not modelled); `/history status` names the
listed apps that recorded nothing in 48 hours (`recorded_apps/2`, a read);
the replies name the machine. The singleton lock's Linux path is not
modelled. No modelled step changed; the line numbers in the spec and in
this README's current-code sections point at the committed files.

## Re-read for the review fixes of stages A, C and 4 (2026-11-14)

`4fdc1bcd` staled the `computer_history.ex` pin: `recorder?/1` decides
"an Always On server" by `Home.AlwaysOn.here?/1`, the rule Google Meet asks
too, which reads the booted record or, for a tree-less verb, the home's,
and fails closed: an engine whose facts cannot be read is taken for a
server and records nothing. The scene's host is a computer that records,
for which the answer is as before; no modelled step changed, and the line
numbers into `computer_history.ex` point at the committed file.


## Re-read for compux 0.12.1's content rules (2026-11-14)

`388b45d4` staled the `ingest.ex` pin. Its secure-text step, a per-event
gate (Not modelled), also drops the text of any event the helper marked
`content_withheld`, behind compux's own rules for a Mac password field, a
terminal and a GTK 4 single-line field. It runs after the pause gate and
the split, on events already kept, and calls no store. A longer comment
above the secure roles moves every line the spec cites by four. No
modelled step changed; the line numbers in the spec and in this README's
current-code sections point at the committed file.

## Re-read for Always On in every build (d195aa17, 2026-11-15)

`d195aa17` staled the `supervisor.ex` pin. Every build now serves Always
On, so the rail's start rule loses its Always On and holds-notes probes:
`init/1` starts the rail where this system has a recorder or the engine is
the primary, and answers `:ignore` on a device with no recorder. The model's
host has a recorder, so the rail runs there under either rule, and its
children, their order and `:rest_for_one` are unchanged. No modelled step
changed; the moduledoc and the removed probe move the lines the spec cites
by 32, and the spec and this README's Assumptions point at the committed
file.

## Re-read for a computer's apps in its report (M102 N15, 2026-11-17)

Re-read for M102 N15, which stales the `history.ex` pin. A computer's
report of its recorder (`ComputerHistory.Report`, version 2) counts the
apps chosen there, and `/history status` says "no apps chosen there, so
nothing is recorded" for one that reports none (`recorded_clause/1`). A
status read is no step here, which models the capture path, pause, purge
and off, and none of those changed. The comments' line numbers into
`history.ex` move by eleven and point at this code.
