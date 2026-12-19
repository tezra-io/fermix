# coding_capacity: Code slots, kept sessions and displacement

Models the Code slots of one execution computer (M61 "Capacity" and "When a
session counts"): the `coding_reservations` ledger in the machine store, each
task's live owner (`Coding.Live`), the Send that admits a session
(`Coding.Execution`), and the worker that holds each session's CLI process
group (`Coding.WorkerManager`). A session whose turn completed with nothing
running stays loaded and idle, holding its slot and no write roots, until a
follow-up reuses it, its idle time runs out, access is revoked, or a Send at
the limit displaces it.

Two sessions, one slot, two cold starts each and two worker generations cover
the races that matter: two starts for the last slot, a kept session displaced
by another, and a late exit from an older lease and worker generation reaching
a holder that was loaded again.

**Environment switches** (set per check):
- `OwnersCanStop`: the owner's Stop of a turn that waits for an answer. A
  running turn can always end (failed, stopped, or completed with work still
  running), and then its CLI exits and its row is released.
- `WorkerCanDie`: the worker BEAM dies while no turn runs or waits, with
  sessions kept or unloading. Each of its process groups may outlive it and
  end later unseen (`OrphanEnds`); casts it sent before dying still reach the
  store.
- `ProcessesCanExit`: a kept CLI exits on its own; the worker confirms it.
- `AccessCanBeRevoked`: a revoke, coding turned off or a sign-out unloads a
  kept session (`Live.revoke`, `Live.release`).

**Mechanism switches** (`TRUE` is the real code):
- `CountUnderLock`: admission counts and inserts in one transaction of the
  store's one writer (`admission.ex` `capacity/2`, `count/2`).
- `IdleOnly`: a displacement names only an idle Code row
  (`admission.ex` `displace/2`).
- `RetainOnlyQuiet`: only a completed turn with nothing running and no card is
  kept (`live.ex` the idle result clause and `keeps?/1`; the drivers'
  `quiet?/1` in `codex.ex` and `claude.ex`).
- `AckMatchesGeneration`: the worker's confirmed exit releases a row only for
  its own lease, worker generation and group (`admission.ex` `reaped/5`).
- `ReleaseByProof`: an unload or a lost owner never deletes a row; the
  worker's confirmation or the fence check frees it (`live.ex` `unload/1`;
  `machine_store.ex` the kept owner's `:DOWN`, which marks it releasing).
- `ExpiryTimer`: a kept session's ten-minute idle timer (`live.ex`
  `@retain_ms`, `kept/2`).
- `FenceCheck`: the fence check releases a releasing row whose group is gone
  (`recovery.ex` `pass/1`, `check_pgid`).

**Steps.** `Admit` is the begin's transaction with the launch folded in (the
row counts from the commit, before any process exists); `ReadCount` and
`Insert` split it when `CountUnderLock` is off. `Displace` is the rolled-back
transaction plus `Admission.displacing/2` in the same store call;
`WaitDone`/`GiveUp` are `Execution.retry/4` and `unloaded?/1` with its 30 s
bound. `FollowUp` is `Execution.reuse/5` with `Live.follow/5` and the
`:resume` continuation. `EndIdle` is `Live.retain/1`; `Expire`, `Displaced`
and `Revoked` are `Live.unload/1`; `Kill` and `ProcExit` are the worker's
`record_exit`; `StoreReap` is `Admission.execute({:reaped, ...})`;
`OwnerExit` and `OwnerLost` are `Live.kept/2` on the worker's exit or its
`:DOWN`, with the store's watch on a kept owner; `Fence` is `Recovery.pass/1`.

**What holds** (2 sessions, limit 1, 2 cold starts each, 2 worker generations):

| Check | Expect | States |
|---|---|---|
| 01 counted reservations within the limit, no running or waiting session displaced, every live CLI counted | holds | 19,131 |
| 02 without `CountUnderLock` | violated (`CountedWithinLimit`) | 38 |
| 03 without `IdleOnly` | violated (`ActiveNeverDisplaced`) | 8 |
| 04 without `RetainOnlyQuiet` | violated (`ActiveNeverDisplaced`) | 12 |
| 05 without `AckMatchesGeneration` | violated (`LiveProcessesCounted`) | 2,698 |
| 06 without `ReleaseByProof` | violated (`LiveProcessesCounted`) | 13 |
| 07 every idle session reused or unloaded; every releasing row with no group freed | holds | 19,131 |
| 08 without `ExpiryTimer` | violated (`IdleEventuallyLeaves`) | 19,131 |
| 09 without `FenceCheck` | violated (`ReleasingEventuallyFreed`) | 9,667 |
| 10 to 13 witnesses: a displacement wait, a reuse, a late exit from an older lease, the worker dying mid-release | reachable | 15, 12, 1,008, 37 |

Check 05's counterexample is the stale acknowledgement: a kept CLI exits, the
worker dies before the store takes its exit, the owner is lost and the row is
marked releasing, the fence check frees it, the session is loaded again on a
new lease in the next worker, and the old exit then arrives.

With one more of each entity (3 sessions, limit 2, 3 cold starts, 3 worker
generations), checks 01 and 07 found no violation in the states TLC explored
before a 600 s bound on 4 workers, so neither run is exhaustive: check 01
covered 126,311,806 distinct states (814,142,075 generated, depth 31); check 07
found 3,903,752 distinct states (depth 19), and its last temporal pass, over a
behaviour graph of 20,375,238 nodes, found no violating cycle among them.

**Fairness** is only on what Fermix drives: the idle timer, the owner's
callbacks, the worker's kill, the store's reap, the fence check and the
worker's restart. A Send, a follow-up, an answer, a Stop, a revoke, a CLI's own
exit, a worker's death and an orphan's end are never fair.

**Not modelled:** write roots and the workspace lock (an idle row holds none,
and the roots check runs before a displacement in the same transaction;
`admission_test` covers it); one-shot reservations; a running turn whose
worker dies (Live settles it unknown and the ledger fences it, which holds
roots but no slot; that path predates retention); the launch's own steps; a
follow-up's begin racing its process's exit; process-group id reuse.

**Findings:** none.
