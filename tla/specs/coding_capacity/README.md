# coding_capacity: Code slots, kept sessions and displacement

Models the Code slots of one execution computer (M61 "Capacity" and "When a
session counts"): the `coding_reservations` ledger in the machine store, each
task's live owner (`Coding.Executor.Live`), the Send that admits a
session (`Coding.Executor.Execution`), and the worker that holds each
session's CLI process group (`Coding.Executor.WorkerManager`). A session whose
turn completed with nothing running stays loaded and idle, holding its slot
until a follow-up reuses it, its idle time runs out,
access is revoked, or a Send at the limit displaces it.

Two sessions, one slot, two cold starts each and two worker generations cover
the races that matter: two starts for the last slot, a kept session displaced
by another, and a late exit from an older lease and worker generation reaching
a holder that was loaded again.

**Environment switches** (set per check):
- `OwnersCanStop`: the owner's Stop of a turn that waits for an answer. A
  running turn can always end (failed, stopped, or completed with work still
  running), and then its CLI exits and its row is released.
- `WorkerCanDie`: the worker BEAM dies, with turns running, waiting, kept or
  unloading. Each of its process groups may outlive it and end later unseen
  (`OrphanEnds`); casts it sent before dying still reach the store. A turn
  that was running or waiting is settled unknown and its row fenced
  (`TurnLost`).
- `ProcessesCanExit`: a kept CLI exits on its own; the worker confirms it.
- `AccessCanBeRevoked`: a revoke, coding turned off, a sign-out or another
  app that has a kept Claude session open too unloads it (`Live.revoke`,
  `Live.release`, `Live.yield`).

**Mechanism switches** (`TRUE` is the real code):
- `CountUnderLock`: admission counts and inserts in one transaction of the
  store's one writer (`admission.ex` `capacity/2`, `count/2`).
- `IdleOnly`: a displacement names only an idle Code row
  (`admission.ex` `displace/2`).
- `RetainOnlyQuiet`: only a completed turn with nothing running and no card is
  kept (`live.ex` the idle result clause; the drivers' `quiet?/1` in
  `codex.ex` and `claude.ex`).
- `AckMatchesGeneration`: the worker's confirmed exit releases a row only for
  its own lease, worker generation and group (`admission.ex` `reaped/5`).
- `ReleaseByProof`: an unload or a lost owner never deletes a row; the
  worker's confirmation or the fence check frees it (`live.ex` `unload/1`;
  `machine_store.ex` the kept owner's `:DOWN`, which marks it releasing).
- `ExpiryTimer`: a kept session's ten-minute idle timer (`live.ex`
  `@retain_ms`, `kept/2`).
- `FenceCheck`: the fence check releases a releasing or fenced row whose
  group is gone (`recovery.ex` `pass/1`, `check_pgid`).
- `FencedCounts`: a fenced row counts against the limit until the fence check
  frees it (`admission.ex` `count/2`).

**Steps.** `Admit` is the begin's transaction with the launch folded in (the
row counts from the commit, before any process exists); `ReadCount` and
`Insert` split it when `CountUnderLock` is off. `Displace` is the rolled-back
transaction plus `Admission.displacing/2` in the same store call, which also
sends `{:unload, generation}` to the owner the store watches for that session
and answers the Send with that owner (`machine_store.ex` `displaced/2`). The
mark and the ask are one step in the code as in the model: an owner already
unloading ignores the ask, one that settled idle and has not rested yet reads
it once it rests, and a Send that never reads the answer leaves it delivered.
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
| 01 counted reservations within the limit, no running or waiting session displaced, every live CLI counted | holds | 20,795 |
| 02 without `CountUnderLock` | violated (`CountedWithinLimit`) | 50 |
| 03 without `IdleOnly` | violated (`ActiveNeverDisplaced`) | 8 |
| 04 without `RetainOnlyQuiet` | violated (`ActiveNeverDisplaced`) | 16 |
| 05 without `AckMatchesGeneration` | violated (`LiveProcessesCounted`) | 3,136 |
| 06 without `ReleaseByProof` | violated (`LiveProcessesCounted`) | 19 |
| 07 every idle session reused or unloaded; every releasing or fenced row with no group freed | holds | 20,795 |
| 08 without `ExpiryTimer` | violated (`IdleEventuallyLeaves`) | 20,795 |
| 09 without `FenceCheck` | violated (`ReleasingEventuallyFreed`) | 10,691 |
| 10 to 13 witnesses: a displacement wait, a reuse, a late exit from an older lease, the worker dying mid-release | reachable | 21, 18, 1,189, 57 |
| 14 without `FencedCounts` | violated (`LiveProcessesCounted`) | 27 |
| 15 witness: the worker dies mid-turn and the fenced turn's group is still there | reachable | 27 |

Check 05's counterexample is the stale acknowledgement: a kept CLI exits, the
worker dies before the store takes its exit, the owner is lost and the row is
marked releasing, the fence check frees it, the session is loaded again on a
new lease in the next worker, and the old exit then arrives.

Check 14's counterexample is the case WP6 found in the code: a turn runs, its
worker dies, Live settles the turn unknown and the ledger fences its row, and
the group outlives the worker; without `FencedCounts` the row no longer counts,
so another Send can take the slot while that CLI still runs.

Before the worker could die mid-turn in this model (the round that added
retention), with one more of each entity (3 sessions, limit 2, 3 cold starts,
3 worker generations), checks 01 and 07 found no violation in the states TLC explored
before a 600 s bound on 4 workers, so neither run is exhaustive: check 01
covered 126,311,806 distinct states (814,142,075 generated, depth 31); check 07
found 3,903,752 distinct states (depth 19), and its last temporal pass, over a
behaviour graph of 20,375,238 nodes, found no violating cycle among them.

**Fairness** is only on what Fermix drives: the idle timer, the owner's
callbacks, the worker's kill, the store's reap, the fence check and the
worker's restart. A Send, a follow-up, an answer, a Stop, a revoke, a CLI's own
exit, a worker's death and an orphan's end are never fair.

**Not modelled:** write roots and the workspace lock (only chat and job runs
take one, against each other; a Code session shares its folder with everyone;
`admission_test` covers it); one-shot reservations (their own count, under the
same rule that a fenced row counts, `admission_test`; the one of a run whose work
is a turn in Code passes to that session's thread as the turn begins, which moves
no count and displaces nobody, `run_turn_test`); the launch's own steps; a
follow-up's begin racing its process's exit; process-group id reuse; the
commands a CLI runs, each in a process group of its own that no row records (a
CLI is asked to end, which ends them, and one still there is killed with every
group it started: `FermixNif.kill_tree/1`, `worker_manager_test`); setup CLIs
(the worker's `@setup_modes`: the account check, the settings probe, history and
listing reads, and the owner's rename of a session at its CLI), each one
exchange bounded by its own limit that runs no turn and records no process
group (`worker_manager.ex` `record_group/3`), so none holds a slot. A session's
recap is one more: a copy of it is asked, two at most at once (`recaps.ex`), and
the session itself is neither loaded nor displaced. A Claude
Code rename and a change of a Codex session's goal hold the task's owner while they
run (`at_rest.ex`), so no turn of that task starts beside one, and a session kept
loaded unloads first. A turn over a goal goes on over all the turns that Codex starts
for it and is one turn here: one busy row and one owner from its first to its last, and
a session whose goal is active is never kept (`codex.ex` `quiet?/1`). A title
Claude Code still makes for a new session as its turn ends holds up no Send: the
session rests as with nothing running (`claude.ex` `quiet?/1`), the title's
answer wakes nothing (`live.ex` `kept/2`), and any unload ends it with the
process. An unload first records in the store when the close began
(`live.ex` `closing/1`, `admission.ex` `{:closing, ...}`), and a release when
the process was seen gone: times on the session's thread, which no slot, lease
or owner reads.
The engine's own stop (`live.ex` `engine_stopping/1`) ends a turn as the owner's
Stop does and unloads a kept session as a revoke does, after which the store
admits nothing until the next start. A fence's end also puts the session's
holder back to idle (`admission.ex` `unfenced/2`) and announces its row
(`machine_store.ex` `tell_freed/2`), which no slot, lease or owner reads
either. A Send that may not reuse a kept session, for other choices, another
account, a turn another app ran in it or a goal that the turn is to leave alone
(`execution.ex` `current/3` and `reusable?/2`), unloads
it as a revoke does and is then an `Admit` like any other. A request to compress a
session is a turn as any other here, admitted, rested and reused the same way, and
one that shortened nothing ends failed, so its process is not kept. A Send to a session
another app has open, at work in it or at its prompt, is refused before any of
this (`execution.ex` `target/2`): it is no `Admit`,
counts nothing and displaces nobody. One sent just as that app took the session
is an `Admit` whose turn fails.

**Findings:** a fenced row held no slot (`admission.ex` `count/2` skipped
`state='fenced'`), so a group that outlived its worker ran outside the limit;
check 14 is that code. Fixed by counting every row.
