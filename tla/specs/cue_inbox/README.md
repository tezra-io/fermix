# cue_inbox: the M60 cue inbox, its filter calls and its cue runs

Models a few cue deliveries from acceptance to their end: `Cues.Ingest`
routing an item to its watchers (`pending` for an `llm` watcher, `passed` for a
`none` one); `Cues.Filters`, the one filter dispatcher, claiming a watcher's
oldest due `pending` delivery and running the call as a task under
`Cues.FilterSupervisor`; the task's fenced settle; the dispatcher's own settle
when a task crashes or misses its 60 s deadline; the boot reset after a
dispatcher restart; the dispatcher's 60 s sweep reclaiming a `filtering` row no
task holds; admission of cue runs inside `Jobs.Scheduler` (the slot ceiling, the
cue share, and no cue run while the last reconcile scan failed) and the cue
claim that takes the job, the run and the delivery in one transaction; the
run's settle by its runner or by the scheduler (a monitored crash or a reap);
reconciliation (adopt or reap) at the scheduler's init and on its tick; the
lifetime expiry sweep; the `tools_started_at` marker
that ends retries once a run made an allowed mandate call or a proposal; and,
behind the `Proposals` switch, one proposal of a mandate in approve mode with the
owner's `/confirm` and `/deny`.

The code it describes is M60 as committed in e0be70a6 (`release/0.17.0`):
the review-1 (R1) fixes, lane R3's fixes of CUE-1 and CUE-2, the review
fixes after them, and the owner's devices answering a proposal. The spec was
written against the uncommitted work (2026-10-17, the app's answer
2026-10-22) and re-read against that commit before its first pin
(2026-10-23); its line references are that commit's.

A `Topology` constant fixes the deliveries (their watcher, subject and order).
The delivery id is the arrival order, so a delivery is accepted only after every
lower id. Each watcher wakes its own task job, named by the watcher, except in
the `follow_up` topologies, whose watchers have a follow-up and no task. Time is
booleans: a delivery's `due` (`ready_at` has passed), a watcher's `wblocked`
(`filter_retry_at` has not passed), a delivery's `valid` (`valid_until` has not
passed) and a proposal's `propLive`. Faults come from a budget (`MaxFaults`), and
every claim that does not end its delivery spends one, so the call and run id
bounds never bind (`IdBoundsNeverBind`, a sanity clause of `TypeOK` checked on
every run; it is a check on the spec, not a Fermix rule).

One step is one GenServer callback, one `Memory.Repo` call (the single writer, so
one call is atomic whatever SQL it runs) or one side effect. Calls from one
process are served in the order sent, and a call whose caller timed out still
runs, ahead of anything that caller sends next (`repo.ex` `call/2`,
`call_or_timeout_error/3`), unless its caller marked it `skip_when_late`: the
Repo turns such a request away unrun once the caller's deadline has passed
(`handle_call/3`'s `{:with_deadline, ...}` clause). The filter dispatcher's
claim and reclaim, the scheduler's cue claim and the sweeper's steps are
marked, and one turned away writes nothing, a stutter; a call that "times out
and still lands" below is one the Repo had started. No settle or reset is
marked. That ordering is why a filter task killed by a
dispatcher restart cannot write after the new dispatcher's boot reset: its settle,
if it was sent, is already in the Repo's mailbox ahead of the reset.

## Left out, and why

- **Backoff lengths and the held state.** A provider failure blocks the watcher
  until its `filter_retry_at` passes, a content failure or a run retry makes the
  delivery not due until its `ready_at` passes; the lengths (30 s, 2 min, 10 min)
  and the hold from the third provider failure (a 10-minute backoff plus a
  notice) change when, not whether, and the budget of two or three faults never
  reaches a hold.
- **Daily caps and filter budgets.** Both are 0 (no cap), so the liveness rule
  reads "under their caps" trivially. A cap only withholds eligibility; it is a
  single-query rule for ExUnit.
- **The inbox cap of 250 and its eviction, receipts, self-caused items, gaps,
  notices, telemetry, sources and the door.** None moves a live delivery between
  the states the properties read, except eviction, which only expires `pending`
  and `passed` rows exactly as the lifetime sweep does.
- **Other retention steps.** They touch terminal rows only (payloads, receipts,
  30-day prunes); the lifetime sweep is the one step that touches live rows.
- **Cron and manual runs.** The cue share is stated as a bound on live cue
  runners, which is what leaves a cron run its slot. The scheduler's cron claim,
  run now, the owner's pause, resume and edit, and the order between cron and cue
  runs are `job_runs`' scope; the alternation of design §9.9 is a later feature.
- **The slot numbers and attempt caps are scaled.** The code has
  `@max_active_runs 4` and `@max_cue_runs 3`; the checks use `MaxActive = 2,
  MaxCue = 1` (two tasks) or `3, 2` (where one task needs two slots for the
  needs check), the same `MaxCue = MaxActive − 1`. The filter and task attempt
  caps are 3 in code and 2 here, so a cue's exhaustion is reachable within two
  faults.
- **A FilterSupervisor crash alone** (its tasks die with an abnormal reason and
  each counts as a content failure) and the `{:aborted, …}` result of a task shut
  down with its supervisor: the boot reset puts a row back the same way, and
  neither changes a property.
- **R1 details that change no property.** The dispatcher claims nothing
  before its first sweep timer (`ready?`, `filters.ex:112`, `:130`, `:136`):
  under weak fairness that timer fires, so the delay is not modelled. A stale
  settle wakes the scheduler (`filters.ex:376-377`): admission is fair here
  anyway. Admission is gated on `cues_running?` (the cue tree alive,
  `scheduler.ex:221`), always true here, and no longer reads
  `cue_watchers.enabled` (a paused watcher's passed items still run); watchers
  are always enabled and keep every source. The daily budget read and spent
  inside the accept transaction, the gap marking at a settle, the cap notices
  and the `sweep_error` traces of a failed scan, claim or settle touch no
  delivery state. `with_immediate_transaction/2` re-raising a raise, throw or
  exit crashes the Repo process, which restarts everything after it in the
  core tree: a daemon-level restart, outside this spec.
- **The reclaim's age cutoff and its failures (R3).** The sweep reclaims a
  `filtering` row only once its call started more than the 60 s call deadline
  plus a 30 s margin ago (`filters.ex:71`, `:197`); that changes when, not
  whether: a younger orphan is reclaimed by a later sweep. A call the
  dispatcher still holds is never reclaimed, whatever its age, and that is
  modelled (`Orphan`). A reclaim that fails changes no row and is traced
  (`sweep_error`, `filter_reclaim`) and tried by the next sweep, as is one the
  Repo turns away unrun past its deadline; one that times out once started
  still lands, as the step does.
- **The first sweep's scheduler wake (R3).** The filtering group's first sweep
  wakes the scheduler once (`first_sweep/1`, `filters.ex:180-185`), because the
  scheduler's own admission request at init comes before the cue tree runs.
  Admission is fair here, so the wake changes no property.
- **Proposals are modelled abstractly.** One proposal, created by the run's
  first action with `Proposals` on; a failed send, the owner's taps (twice, and
  from the wrong chat with `OwnerCanMistap`), the expiry clock and sweep, the
  winning `/confirm` command re-checking and then running the recorded call or
  refusing it (a re-check that raises is a refusal, `guarded_recheck/3`), and
  that command dying before its call or once the call has started, which may
  have run it (`ConfirmerCrash`): the outcome is reported once as unknown and
  never run again. That report finishes the proposal and its call row
  `unknown` and tells every app surface, which changes no state the model
  reads. The model follows `decide_waiting/5` (one `UPDATE … WHERE
  token_digest = ? AND state = 'waiting' AND sent_platform/chat/user = ? AND
  expires_at > ?`) and `run_confirmed/3`. The validator, pins, the grant
  re-check, the loop breaker and idempotency are single-call rules for ExUnit.
- **The owner's devices answer too (M60 app surface §3.7, D28; 2026-10-22).**
  With `AppAnswers`, the owner may also answer from the Mac app's socket or
  the management socket: `Cues.Proposals.decide/4`, one `UPDATE … WHERE id = ?
  AND state = 'waiting' AND expires_at > ?` (`decide_by_id/5`, with
  `end_denied/4` ending a denial's call row in the same transaction), with no
  chat to match because the transport placed the device. A device's confirm
  runs its call in a task of its own (`start_run/3`, then the same
  `run_confirmed/3`), which is the confirmer the model already has, and it is
  acknowledged at once. The device's answers share the owner's two taps, so a
  chat confirm then a device's answer, and two device answers, are both
  explored. The reach rule (with an app surface a failed chat send leaves the
  proposal waiting instead of refusing it) removes a step; the model keeps the
  refusal in every check, a superset of the code's steps, so the safety
  verdicts cover the app's world too. The phone's answer (`surface: mobile`)
  is the same `UPDATE` and adds no step. The announcements to the app
  (`{:offered, card}`, `{:resolved, …}`) and the owner-only placement of the
  socket's peer change no proposal state and are ExUnit's.
- **Cue intake at scale (M60_CUE_INTAKE_AT_SCALE.md; 2026-10-25).** Three
  changes reach the pinned code and none moves a modelled step:
  - *Words to listen for* decide which deliveries the accept transaction
    writes for feeds, webhooks and local push. An `llm` watcher gets an item
    only if one of its words matched. That changes which deliveries exist, and
    the `Topology` constant already fixes those.
  - *A stream item is judged before it is stored.* `Cues.LiveFilters` holds it
    in memory, judges it, and on a pass writes the cue and the watcher's
    delivery in state `passed` in one transaction (`CuesSql {:pass_live, …}`),
    the entry a `none` watcher's acceptance already has. The live queue, its
    head re-queue after a provider failure, and the live ledger rows are
    outside the inbox's states, and nothing the properties read starts before
    that `passed` row exists, so they are ExUnit's.
  - *The filter's stored-path settle* moved its watcher side into
    `watcher_succeeded`/`watcher_failed`, which the live path shares, with the
    same writes. The new `:live` supervisor group starts before the filtering
    group and is not in the model. The sweeper's `:prune_counts` step is
    another retention step on rows no property reads, and its first-tick
    needs-update notice changes no delivery.
- **Retention indexes (migration 48; 2026-10-26).** `drop_payloads`,
  `drop_snapshots` and `delete_receipts` each search a partial index of the
  rows they change. `delete_receipts` now searches receipts no watcher was
  offered from 8 days and routed ones from 30, and deletes the same rows. All
  three touch terminal rows only, which the model leaves out, so no step moved.
- **Pause and source changes (2026-10-27).** A pass whose watcher was paused
  while its call ran is withheld: `filtering → pending`, fence cleared,
  attempts unchanged, the provider-failure branch's move; watchers are always
  enabled here, so it is not taken. A change to a watcher's sources expires
  its `pending` and `filtering` rows from a source it no longer has, in the
  change's transaction: `pending → expired` is the lifetime sweep's move, and
  `filtering → expired` leaves that call's settle the modelled stale branch
  (`SettleFenced`). Sources are not modelled, so no step moved. A live pass
  for a paused watcher, or one that lost the item's source, writes no row.
- **A decision model as the screen (2026-10-29).** With
  `[fermix_core.cues] screen_provider` set, the accept transaction writes a
  delivery for every `llm` watcher that has words instead of only those whose
  words matched: which deliveries exist is again what `Topology` fixes. The
  filter call's task asks `Cues.Filter.decide/2`, which asks the decision model
  first and the filter model only for an item it lets through; both model
  calls are invisible here, and their outcomes are the pass, drop, provider
  failure and content failure `TaskSettle` already takes. The claim also reads
  the watcher's words for the screen; a list it cannot read fails the claim as
  any other corrupt row does, which is not modelled. No step moved.
- **Watcher follow-ups (M60_WATCHER_CODING_RUNS.md; 2026-10-30).** A watcher
  may have a follow-up, a job of its own that a passing item sets off, as
  well as or instead of a task. Re-read against the six commits on `dev`
  `c3442c3a` that build it (`a190c404` to `90a1f0f1`):
  - *Modelled: a watcher with no task settles at its pass.* The pass writes
    the follow-up's trigger in its own transaction (`CuesFollowUpSql.on_pass`,
    from the filter settle's `pass_delivery` and the accept's
    `accepted_follow_up`), and for a watcher with no task it also moves the
    delivery `passed → acked`, outcome `follow_up` (`settle_taskless`): no
    task will claim it, and what the owner answers stays on the trigger row.
    New: the `follow_up` topology (an `llm` and a `none` watcher with no
    task), `HasTask`, `PassedRow` and `TaskLessSettlesAtPass`, checks 33 and
    34, and the `SOURCE` line for those three functions. `Eligible` now names
    the task the rule's join needs, and `AckedBySettledRun` is read for a
    watcher with a task, since the code no longer claims it for one without.
    A watcher with a task keeps its delivery `passed` for the task; its
    trigger is not modelled. Every other topology gives each watcher a task,
    so checks 01 to 32 explore the states they explored before (only the
    liveness counterexamples of `needs` checks moved, with the order TLC
    explores in).
  - *The confirm's dispatch moves no modelled step.* `Proposals.confirm/3`
    and `deny/3` first read which table holds the token (`{:token_kind, …}`)
    and hand it there; a token is stored once, in one table, and never moves,
    so that read decides nothing the fenced `UPDATE` does not, and a
    mandate's proposal is still confirmed by `decide_waiting`. A chat's
    answer by a card's id (a bare `/confirm`, or `cpr_…`) reads the cards
    waiting in that chat and then runs `decide_by_id`, fenced on id, state
    and expiry: the chat a proposal went to never changes, so this is
    `OwnerConfirm` with the chat checked in the read, and the command runs
    the call as a token's would. A follow-up's card (`waiting → starting`,
    fenced on token, chat and expiry, or by id from a device) and an
    automatic follow-up's approval prompt are answered the same way over
    their own tables; the run a confirmed card starts is `job_runs`'.
  - *Retention and expiry.* `prune_follow_up_triggers` and
    `prune_follow_up_approvals` delete ended rows 30 days on, and the
    sweeper's two expiry steps end unanswered cards and prompts: rows the
    model leaves out.
  - *Admission.* Each pass now offers new cards, admits follow-up runs and
    then cue runs. Follow-up runs hold cue-share slots (trigger `"watcher"`
    in `active_cue_runs`, read from the row for an adopted run) and wait for
    a reconcile scan that succeeded exactly as cue runs do (`free_cue_slots`
    is 0 for both), so `CueShare`'s bound on cue runners is the bound the
    code keeps on both; no follow-up run is modelled here. The daily cap now
    counts a watcher's follow-ups started or proposed beside its task runs;
    caps are 0 here.
  - The runner's settle telemetry carries a follow-up run's trigger, and the
    filter and accept emit the trigger's lifecycle event: nothing modelled.
- **The screen as a two-way choice (2026-10-30).** `screen_provider` is gone:
  `[fermix_core.cues] screen` is `keyword` (the default) or `decision_model`,
  and Fermix picks the decision model's provider. The accept still routes an
  `llm` watcher by its keywords exactly when no decision model screens
  (`words?` is `Cues.Config.screen/0 == :keyword`, as it was
  `screen_provider/0` unset), so which deliveries exist is unchanged. A
  decision model with none set up holds the watcher at its filter call, the
  provider-failure branch `TaskSettle` already takes. No step moved.
- **Claims the Repo may skip; a sweep pass stops at a Repo timeout
  (2026-10-31).** A caller marks a request `skip_when_late` when skipping it is
  safe, and the Repo turns it away unrun once the caller's deadline has passed
  (see the top of this file). Marked here: the filter claim (`FClaimTimesOut`)
  and reclaim (`FReclaim`), the cue claim (`AdmitTimesOut`), the sweeper's
  steps (`SweepExpire`, `PropSweep`) and the follow-up offer claim, which no
  step models. A request turned away writes nothing, so it is a stutter, and
  a claim that times out once started still lands as before. No settle, reset
  or proposal decision is marked. A sweeper pass now also stops at the first
  step that ends in a Repo timeout, as it stops at a spent budget, and the
  next tick starts again at the first step; the sweeper's steps are modelled
  one at a time with no pass, so an early stop changes when a later step
  runs, not whether. No step moved.
- **Always allow replaces automatic mode (M60_WATCHER_CODING_RUNS.md §14;
  2026-10-31).** A follow-up asks first until the owner's Always allow on one
  of its cards, which lets later items run it with no card for exactly what
  the card showed. Re-read against `2dd0e88c`, which builds it:
  - `proposals.ex`: `always_allow/3` and `decide/4` with `:always_allow` hand
    a follow-up's card to `Cues.FollowUps`, whose answer is the card's fenced
    `waiting → starting` (token, chat and expiry, or id and expiry) with the
    approval written in the same transaction over the watcher's row and the
    trigger's: rows the model leaves out. A mandate's proposal refuses it
    before any read or write, so `decide_waiting`, `OwnerConfirm` and the
    proposal's states are as before. The approval prompt's dispatch (`cfa_`)
    is gone.
  - `sweeper.ex`: the prompt's prune and expiry steps are gone, with its
    table; the steps the model has run as before.
  - `cues_sql.ex`: the prompt's retention SQL is gone, and migration 58's
    rebuild of `cue_watchers` (no `follow_up_mode`) is DDL the model does not
    read. The pass hook (`on_pass`, `trigger_pass`, `settle_taskless`) is
    unchanged: what decides a trigger's state now reads Always allow where it
    read the mode, and a watcher with no task still settles its delivery at
    its pass whatever state its trigger takes, which is all
    `TaskLessSettlesAtPass` reads.
  No step moved.

## Switches

**Environment** (what may happen): `ProviderCanFail` (a filter call's provider or
content failure, or a task still running at its deadline), `TasksCanCrash` (a
filter task, or a `/confirm` command, exits abnormally), `FiltersCanRestart`,
`SchedulerCanRestart` (runners survive it: `RunnerSupervisor` starts before the
scheduler), `RunnersCanCrash`, `RunsCanFail`, `RunsCanAct` (an allowed mandate
call or a proposal sets `tools_started_at`), `FilterRepoCanFail` (a filter claim
times out and still lands; a filter settle rolls back), `SchedulerRepoCanFail`
(a cue claim times out and still lands; a crash settle rolls back; the
reconcile scan errors), `LifetimesCanEnd`, `Proposals`, `OwnerCanMistap`,
`AppAnswers` (the owner also answers from one of their devices, by id).

**Mechanisms** (`TRUE` is the code; each is `FALSE` in at least one check):

| Switch | Code |
|---|---|
| `SubjectRule` | the subject clause of `@open_sql` (`cues_runs_sql.ex:97-100`), shared by the candidates and the claim's re-read |
| `SubjectRuleCoversUndecided` | that clause reads `pending` and `filtering` too (PLAN §1; draft 7 read `passed` and `claimed` only) |
| `ExcludesBusyWatchers` | `Cues.Filters` passes the watchers whose call it still holds (`filters.ex:236`) |
| `SettleFenced` | a filter settle needs its call open (`open_call/2`, `cues_filter_sql.ex:434`) and the row's `filter_call_id` (`move/5`, `:545`); a refused settle closes the open call `aborted` (R1, `abort_stale_call/3`, `:423`) |
| `TasksDieWithDispatcher` | the filtering group (`FermixCore.Cues.FilteringSupervisor`, defined inline in `cues/supervisor.ex:44-51`, `:58-63`) is `rest_for_one`, `Cues.Filters` before `FilterSupervisor`; the cue supervisor above the groups is `one_for_one` (`:55`) |
| `BootReset` | `Filters.init` resets `filtering` rows (`filters.ex:103`, `:160`; `cues_filter_sql.ex:640`) |
| `NonePassesAtAccept` | a `none` watcher's delivery is inserted `passed` (`cues_sql.ex:838`) |
| `ClaimNeedsIdleJob` | the cue claim needs the job `scheduled` with no active run (`@open_sql :93-96`; `repo.ex` `fetch_claimable_job`, `ensure_no_active_job_run`) |
| `CueSlotCap` | `free = min(max_active − active, 3 − active_cue)` (`cue_admission.ex:83`) |
| `AtomicCueSettle` | the run row, the job's release and the delivery's move are one transaction (`repo.ex` `settle_cue_run_in_tx`) |
| `RunSettleFenced` | a run settle needs the run active (`ensure_job_run_active`) and the delivery claimed by it (`settle_held/5`, `cues_runs_sql.ex:366`) |
| `ReapsOnlyDeadRuns` | reconciliation reaps a run only when the runner supervisor no longer holds its runner (`scheduler.ex:515`, `:527`) |
| `ReconcilesRuns` | init and the 60 s tick reconcile unsettled runs (`scheduler.ex:236`, `:279`, `:499`) |
| `ExhaustsAfterAction` | a failure once `tools_started_at` is set ends the delivery `exhausted` (`cues_runs_sql.ex:388`) |
| `ToolsMarkWriteOnce` | the run upsert never clears `tools_started_at` (`repo.ex` `upsert_job_run_row`, `coalesce`) |
| `ConfirmFenced` | the confirm is one `UPDATE` fenced on state, token, chat and expiry (`cues_mandate_sql.ex` `decide_waiting`) |
| `AppDecideFenced` | a device's answer is one `UPDATE` fenced on id, state and expiry (`cues_mandate_sql.ex` `decide_by_id`) |
| `ReclaimsOrphans` | every sweep puts back a `filtering` row whose call the dispatcher does not hold, fence cleared, attempts unchanged, its call finished `aborted` (R3, CUE-1: `reclaim_orphans/1`, `filters.ex:193-216`; `{:reclaim_orphans, …}`, `cues_filter_sql.ex:132`, `reclaim_in_tx/4` `:675`) |
| `AdmitsAfterScan` | no cue run is admitted while the last reconcile scan failed, since the monitors may then miss runners that survived a restart (R3, CUE-2: `free_cue_slots/1`, `scheduler.ex:374`; `runs_known?` set by `reconcile_active_runs/1`, `:503`, `:511`) |
| `TaskLessSettlesAtPass` | a watcher with no task settles its delivery `acked`, outcome `follow_up`, in the transaction that passes it (`CuesFollowUpSql.on_pass` → `settle_taskless`, `cues_follow_up_sql.ex:340-347`, `:451-454`) |

## Checks

| Check | Expect | What it says |
|---|---|---|
| 01_filter_and_subject | holds | Subject order, one filter call per watcher, acked only by a settled run, under every filter, run and restart fault. |
| 02_needs_subject_rule | needs `SubjectRule` | |
| 03_needs_subject_rule_undecided | needs `SubjectRuleCoversUndecided` | A content failure leaves the older delivery `pending` while the newer passes; draft 7's rule would claim the newer. |
| 04_needs_excludes_busy_watchers | needs `ExcludesBusyWatchers` | A call that wrote its result but has not reported back keeps its watcher. |
| 05_needs_atomic_cue_settle | needs `AtomicCueSettle` | |
| 06_runs | holds | One active run per task; no retry after an action; with scheduler Repo failures. |
| 07_needs_claim_needs_idle_job | needs `ClaimNeedsIdleJob` | |
| 08_needs_exhausts_after_action | needs `ExhaustsAfterAction` | |
| 09_needs_tools_mark_write_once | needs `ToolsMarkWriteOnce` | The runner's own settle carries the run as it read it at start, marker unset. |
| 10_cue_share | holds | Live cue runners never exceed the share when the adoption scan succeeds. |
| 11_needs_cue_slot_cap | needs `CueSlotCap` | |
| 12_cue_share_after_failed_adoption | holds | Live cue runners never exceed the share with scheduler restarts whose adoption scan fails, and failed reconcile scans: no cue run is admitted until a scan succeeds (CUE-2, fixed). |
| 13_late_filter_write_after_reset | holds | Isolates the fence: a task that outlived a restart writes after the reset and a new claim, and is refused. |
| 14_needs_settle_fenced_reset | needs `SettleFenced` | |
| 15_late_filter_write_after_settle | holds | Isolates the fence: a deadline write lands after another claim of the delivery, and is refused. |
| 16_needs_settle_fenced_settle | needs `SettleFenced` | |
| 17_late_run_write_after_reap | holds | Isolates the run fence: a runner whose run was reaped while alive settles after a new claim, and is refused. |
| 18_needs_run_settle_fenced | needs `RunSettleFenced` | |
| 19_nothing_stranded | holds | Every accepted delivery of an `llm` and a `none` watcher ends terminal (weak fairness on Fermix's processes and timers), and a `none` delivery is `passed` at acceptance; every fault but a failed filter Repo call (check 23 has those). |
| 20_needs_boot_reset | needs `BootReset` | Covers 30: a restart's `filtering` row is decided again, the reclaim aside, only by the boot reset. |
| 21_needs_reconciles_runs | needs `ReconcilesRuns` | |
| 22_needs_none_passes_at_accept | needs `NonePassesAtAccept` | |
| 23_filter_repo_failure_reclaimed | holds | An `llm` delivery ends terminal with claims that time out but land, settles that roll back, provider and content failures, deadlines, task crashes and dispatcher restarts (CUE-1, fixed). |
| 24_proposals | holds | Confirmed only while waiting, unexpired and from its chat or one of the owner's devices; the call runs at most once, whichever surface answered first. |
| 25_needs_confirm_fenced_waiting | needs `ConfirmFenced` | |
| 26_needs_confirm_fenced_once | needs `ConfirmFenced` | |
| 27_witness_waits_behind_undecided | reachable | A passed delivery can wait only because an older one of its subject is still `pending` or `filtering`. |
| 28_needs_admits_after_scan | needs `AdmitsAfterScan` | Covers 12: CUE-2's path, a fourth cue run after a restart whose scan failed. |
| 29_needs_reclaims_orphans | needs `ReclaimsOrphans` | Covers 23: CUE-1's path, a claim that timed out and landed, then nothing. |
| 30_boot_reset_alone | holds | Isolates the boot reset: check 19 with the reclaim off. |
| 31_needs_app_decide_fenced_waiting | needs `AppDecideFenced` | Covers 24: a device's answer after the chat's confirm, or after expiry, counts without the device's fence. |
| 32_needs_app_decide_fenced_once | needs `AppDecideFenced` | Covers 24: a second answer from a device runs the call again without the fence. |
| 33_task_less_nothing_stranded | holds | Two watchers with a follow-up and no task, one `llm` and one `none`: every accepted delivery ends terminal, under every fault but a failed filter Repo call. |
| 34_needs_task_less_settles_at_pass | needs `TaskLessSettlesAtPass` | Covers 33: without the settle at the pass, a task-less watcher's delivery waits `passed` with no task to claim it. |

Checks 13, 15, 17 and 30 switch a mechanism off in a `holds` check on purpose
(the `token_refresh` 16 precedent): with every mechanism on, no stale writer
exists, because the dispatcher's tasks die with it (13), the dispatcher excludes
a watcher whose call it still holds (15) and reconciliation reaps only dead runs
(17). Each fence is defence in depth behind that, and the isolation shows it
holds by itself. Since R3 the sweep's reclaim also puts back a row a
dispatcher restart left `filtering`, so with every mechanism on the boot reset
is no longer what check 19 rests on (it only makes the row due at once instead
of after the cutoff); check 30 switches the reclaim off so check 20 still shows
the boot reset does the work by itself.

**What the checks do not show.** The fences are never exercised with every
mechanism on: a late filter or run write needs a writer the process structure
already rules out. Of design §17's list, "cron and cue runs alternate, a late
cron run goes first, and a yield never makes a cron run stale" (§9.9) is a later
feature and not modelled.

### Hand runs with one more of each entity

Each `holds` check, run once by hand with one more delivery (and a third watcher
for 10) and one more fault, on 2026-10-17:

| Check | Bigger bounds | Result |
|---|---|---|
| 01 | `subject3` (three deliveries, one subject), 3 faults | holds, 168,839 states, 9 s |
| 06 | `two_subjects3`, 3 faults | holds, 192,237 states, 8 s (R3 model) |
| 10 | `three_tasks`, `MaxActive 3`, `MaxCue 2`, 3 faults | holds, 359,566 states, 13 s (R3 model) |
| 12 | `three_tasks`, `MaxActive 3`, `MaxCue 2`, 3 faults | holds, 463,160 states, 17 s (R3 model) |
| 13 | `two_llm`, 3 faults | holds, 38,828 states, 2 s |
| 15 | `two_llm`, 3 faults | holds, 39,083 states, 3 s |
| 17 | `two_none`, 2 faults | holds, 302 states, 0 s |
| 19, 30 | see below | |
| 23 | `two_llm`, 3 faults | holds, 7,477 states, 3 s (R3 model) |
| 24 | `two_none`, 2 faults | holds, 13,751 states, 2 s; again with `AppAnswers` on 2026-10-22: holds, 13,751 states, 1 s (with its fence on, a device's answer reaches no state a tap from the right chat does not; checks 31 and 32 show what it adds without the fence); again on 2026-10-23, with a confirm that dies after its call may have run: holds, 14,211 states, 1 s |
| 33 | `follow_up3` (a second `llm` delivery of the same subject), 2 faults; `follow_up`, 3 faults | holds, 15,469 states, 6 s; holds, 2,374 states, 1 s (2026-10-30) |

Check 19 (liveness) grows fast, so one entity at a time. On the R3 model:
`mixed3` (a second `llm` delivery of the same subject) with 2 faults holds,
527,000 states, 5 min 57 s; `mixed` with 3 faults holds, 127,801 states, 46 s.
Check 30 with 3 faults holds, 127,801 states, 46 s (without a failed filter
Repo call the reclaim is never enabled, so 30 explores 19's states). Before R3,
both together (`mixed3`, 3 faults) was stopped after 21 minutes at 1,309,150
distinct states and 269,461 still queued, with no violation found up to then.

Checks 01, 13, 15, 17 and 24 explore the same states at their check bounds on
the R3 model as before (the new steps need a failed filter or scheduler Repo
call, which none of them injects), so their hand runs above stand.

## Findings

### CUE-1: a filter claim that times out, or a filter settle that rolls back, strands the delivery and its watcher

**Fixed in lane R3 (2026-10-17), committed in e0be70a6.** The
dispatcher's 60 s sweep now reclaims a `filtering` row no task holds (see
"Fix" below). Check 23 holds and check 29 (`needs ReclaimsOrphans`) keeps the
counterexample below.

Proposed rule (design §17): no undecided delivery is stranded while its watcher
is enabled; a held watcher retries until a call succeeds or the lifetime ends.

`Cues.Filters.claim/2` (`filters.ex:234-248`) calls the Repo with periodic
options (`repo_opts/1`, `:490`: `on_timeout: :error`). When the claim times out
it traces `sweep_error` (`filter_claim`) and starts no task (`:244-246`), but the
request still runs: `claim_one/3` (`cues_filter_sql.ex:213`) moves the delivery
`pending → filtering` with a new `filter_call_id` and an open call row. No task
holds that call and the dispatcher's `in_flight` does not know it. A task's
settle (or the dispatcher's own, after a crash or a deadline) that returns an
error other than a timeout or `:stale` (its transaction rolled back) leaves the
same thing: `filtering`, call open, the task reported, the slot freed
(`finish/5`, `filters.ex:381`). A timeout is harmless there: the settle still
runs, ahead of the dispatcher's next claim.

Nothing then moves the row. The claim query skips a watcher that has a
`filtering` delivery (`cues_filter_sql.ex:181`), so the watcher takes no more
calls at all; the lifetime sweep never touches `filtering` (`cues_sql.ex:1316`,
`sweeper.ex` moduledoc); the dispatcher's 60 s sweep only dispatches; the only
reset is the boot reset in `Filters.init`. The delivery and every later delivery
of that watcher wait until the daemon (or the filtering group) restarts. The
reminder rail has the recovery this lacks: its 60 s monitor check resets a
`delivering` row no worker holds (`reminder_delivery`'s `ClaimTimesOut`).

Counterexample (check 23 before R3, now check 29: `one_llm`, only
`FilterRepoCanFail`): `Accept(1)`, `FClaimTimesOut(a)`, then nothing can move
delivery 1.

R1 re-walk (2026-10-17): still open, unchanged. None of the R1 changes gives
the row a way out:
- a stale settle now closes its open call `aborted` (`abort_stale_call/3`,
  `cues_filter_sql.ex:423`), but only a call that receives a result; the
  stranded call has no task, so no result ever comes;
- the first-timer rule (`filters.ex:112`, `:130`, `:136`) only delays the
  dispatcher's first claim after a start;
- `prune_filter_calls` now deletes unfinished calls too (`cues_sql.ex:1402`),
  but only after 30 days, and it leaves the delivery `filtering`: the claim
  query still skips the watcher, and only the boot reset (which fences on the
  delivery's own `filter_call_id`, not the call row) moves it;
- the filtering group's own supervisor (R1) restarts the dispatcher only when
  it crashes, and a claim error does not crash it.

The `jobs` side recovers the same fault: a cue claim that times out leaves a run
with no runner, and reconciliation reaps it on its next tick (check 19 holds with
`SchedulerRepoCanFail` on).

Fix (R3): every sweep (`handle_info(:sweep)`, `filters.ex:134`) first runs
`reclaim_orphans/1` (`:193-216`), skipped while the boot reset is pending: one
`{:reclaim_orphans, held, cutoff, now}` Repo call (`cues_filter_sql.ex:132`,
`reclaim_in_tx/4` `:675`) with the call ids the dispatcher holds and a cutoff of
the 60 s call deadline plus a 30 s margin (`@orphan_margin_ms`, `filters.ex:71`).
In one transaction, every `filtering` row whose `filter_call_id` is not held and
whose call started before the cutoff (or whose call row is gone) goes back to
`pending` through the boot reset's fenced move (`reset_each/2`, `:657`), attempts
unchanged, and its open call is finished `aborted` with "no task held this call
past its deadline" (`abort_orphan_calls/3`, `:707`). A failure is traced as
`sweep_error` (`filter_reclaim`) and tried by the next sweep. ExUnit:
`cues/filters_test.exs` "orphaned filter calls" (a claim that commits while the
dispatcher sees `:repo_timeout` is left alone before the cutoff and freed after
it; a held call is never reclaimed, however old). Model: `FReclaim` behind
`ReclaimsOrphans`. Because the reclaim also puts back a row a dispatcher restart
left, check 20 (`needs BootReset`) now covers the isolation check 30 (19 with
the reclaim off).

### CUE-2: after a scheduler restart whose adoption scan fails, cue runs can take every slot

**Fixed in lane R3 (2026-10-17), committed in e0be70a6.** No
cue run is admitted while the last reconcile scan failed (see "Fix" below).
Check 12 holds and check 28 (`needs AdmitsAfterScan`) keeps the counterexample
below.

Rule (`cue_admission.ex:9-11`): "Cue runs hold at most three of the scheduler's
run slots, counted from the `trigger` each `run_monitors` entry carries, so a cron
run always keeps one"; design §17: "cue runs never take the last slot".

`Jobs.Scheduler` restarts alone and its runners survive (`RunnerSupervisor`
starts before it). `init/1` reconciles first (`scheduler.ex:228`): the scan
`Repo.unsettled_job_runs` runs with periodic options, and when it errors or times
out it is logged and init goes on with no monitors (`:488-502`). Init then asks
for an admission pass (`:231`). `admit_cue_runs/2` (`:311`) computes
`free_slots(active, run_monitors, max)`: `active` is the runner supervisor's
count, which includes the surviving cue runners, but `active_cue` counts monitors,
which are empty, so the cue room is the whole share again (`cue_admission.ex:83`).
With three cue runners alive and four slots, one more cue run starts and the four
slots are all cue runs; the next reconcile tick adopts all four. A due cron run
then finds the scheduler at capacity until a cue run ends (at most 30 minutes
each).

Counterexample (check 12 before R3, now check 28; scaled to `MaxActive 2`,
`MaxCue 1`, 7 states):
accept both, `Admit(a)`, `SchedRestart`, `SchedBoot` with a failed scan,
`Admit(b)`: two live cue runners.

R1 re-walk (2026-10-17): still open, unchanged. The admission gate is now
`cues_running?` (`scheduler.ex:213`, `:301`, `:312`), true while the cue tree
lives, so it does not hold the pass back; `admit_cue_runs/2` (`:311-321`) still
passes `state.run_monitors` to `free_slots/3` (`cue_admission.ex:83-89`);
`reconcile_active_runs/1` (`:528-542`) still leaves the monitors empty on a
failed scan; `claim/4` (`cue_admission.ex:109`) traces a failed scan as
`sweep_error` but changes no count.

Fix (R3, the lead's choice of the two): the scheduler keeps `runs_known?`
(`scheduler.ex:211`), set by every reconcile scan, at init and on each tick:
true when the scan succeeded (`:492`), false when it failed (`:500`, logged
"no cue run starts until a scan succeeds"). `admit_cue_runs/2` (`:311`) takes
its free slots from `free_cue_slots/1` (`:363`): none while the run set is
unknown, else `CueAdmission.free_slots/3` as before. Cron runs keep their own
rule (the ceiling on `active`). ExUnit: `jobs/scheduler_cues_test.exs` "after a
restart whose adoption scan fails, no cue run starts until a reconcile
succeeds" (a failed `unsettled_job_runs` at init with three surviving cue
runners: no fourth cue run, a due cron run still starts, a succeeding reconcile
adopts the three, and the waiting cue starts once a cue run ends). Model:
`runsKnown`, `SchedRescan` (a tick's scan succeeding, fair) and
`SchedRescanFails`, behind `AdmitsAfterScan`. A scan that succeeds but reads at
most 50 unsettled runs (`@reconcile_run_limit`) could still miss a live runner
past the 50th; the spec's bounds never reach it.

## Related specs

`job_runs` and `reminder_delivery` pin the scheduler, runner, registry, settle
and application tree this milestone changed; their re-read is separate work.
Lane R3 changed three things `job_runs` describes: the cue claim waits for a
reconcile scan that succeeded (CUE-2's fix); the filtering group's first sweep
wakes the scheduler, so a boot's admission no longer waits for a tick (its
README calls the init request dead code, and check 37 pins the tick); and the
reaper's final failure report marks the run row's delivery `pending` before
its send (its witness 45 is no longer reachable in the code and is owed a
`holds` check with a `needs` check).

## Re-read for earlier messages' origin (2026-11-02)

The core tree gained `Companion.OriginBackfill`, a `:temporary` task before
the snapshot scheduler that fills in `metadata.origin` on timeline rows a
job's or a cue's run wrote before it existed. It staled the `application.ex`
pin. The task reads `job_runs`, `scheduled_jobs`, `cue_deliveries`,
`cue_follow_up_triggers` and `cue_watchers`, and writes only
`mobile_timeline.metadata_json`: it claims, settles and moves no delivery or
run. The cue tree is still the tree's last child, a crash of anything before
it restarts it as before, and the task's own exit restarts nothing, so
nothing the spec models changed.

## Re-read for the computers' registry (2026-11-10)

The core tree gained `Computers.Registry` (M97), a primary-only process
between `Companion.OriginBackfill` and the snapshot scheduler that keeps what
the home's computers offer, in files under `device/computers/`. It staled
the `application.ex` pin. It reads and writes no delivery, watcher, run or
proposal row. The cue tree is still the tree's last child. A crash of the
registry restarts the snapshot scheduler and the cue tree, as a crash of the
snapshot scheduler already did: for the dispatcher that is the filtering
group's restart, its call tasks first, which the model takes as
`FiltersRestart`, and `Jobs.Scheduler`, before it, is untouched. Nothing the
spec models changed; it cites no `application.ex` line.

## Re-read for the server's calls and the release table (2026-11-10)

The core tree gained two primary-only processes (M97) between
`Computers.Registry` and the snapshot scheduler: `Computers.Calls`, the
invocations the server waits on from the home's computers, and
`Home.ReleaseTable`, the release table an Always On server's update chooses
from. It staled the `application.ex` pin. Neither reads or writes a
delivery, watcher, run or proposal row. The cue tree is still the tree's
last child. A crash of either restarts the snapshot scheduler and the cue
tree, as a crash of the registry or the snapshot scheduler already did,
which the model takes as `FiltersRestart`; `Jobs.Scheduler`, before them, is
untouched. Nothing the spec models changed; it cites no `application.ex`
line.

## Re-read for a computer's screen and Messages (2026-11-11)

The server's use of a computer's screen and Messages (M97 §6.4,
`26196634`) staled the `proposals.ex` and `application.ex` pins:
- `proposals.ex`: a proposal's card goes to the inbox
  `OwnerInbox.for_approval/1` picks (`owner_dm`), no longer `resolve/1`'s.
  It keeps `resolve/1`'s order except that iMessage carried by a computer
  comes after every inbox on this engine and is never picked while that
  computer is asleep or offline; with no inbox left the proposal is refused
  as before. Which chat is picked is not modelled: `OwnerConfirm(right)`
  takes the chat the card was sent to, and `decide_waiting` still fences on
  the `sent_platform`, chat and user written with it, so the confirm and the
  proposal's states are as before.
- `application.ex`: the computer-use supervisor now also starts on an engine
  that drives a computer's screen or has its own driven by its server, and
  `ComputerUse.Seat` joins the tree beside it on a linked computer. Both
  start before the cue tree, which is still the tree's last child, so a
  crash of either restarts the cue tree, which the model takes as
  `FiltersRestart`, and `Jobs.Scheduler`, before them, is untouched.
  Neither reads or writes a delivery, watcher, run or proposal row.

Nothing the spec models changed; it cites no `application.ex` or
`proposals.ex` line the change moved.

## Re-read for computer history on every computer (2026-11-11)

Computer history from every computer (M97 §8.1, `826ba83a`) staled the
`application.ex` pin. The computer-history supervisor is now started with the
engine's role: on every primary, whatever its platform (a Linux server
included, where it was absent before), and on a device only where this system
has a recorder. It keeps its place, after `Jobs.Scheduler` and the temporal
rail and before the cue tree, which is still the tree's last child, so a
crash of it restarts the cue tree, which the model takes as
`FiltersRestart`, and `Jobs.Scheduler`, before it, is untouched. It reads and
writes no delivery, watcher, run or proposal row. Nothing the spec models
changed; it cites no `application.ex` line the change moved.

## Re-read for the review's fixes (2026-11-11)

`c6fe1c48` staled the `application.ex` pin with two comments inside
`supervision_children`: the computers' record is rebuilt by asking each open
session again, and the computer-history store failing to open never stops
the tree. No child moved, so nothing the spec models changed, and it cites
no `application.ex` line the change moved.

## Re-read for the Always On pane's engine half (2026-11-12)

`8e3f586f` staled the `application.ex` pin: `Home.MoveProgress` joins the
core tree before the computers' registry, and so before the cue tree, which
is still the tree's last child. On a primary nothing writes to it (a move
runs on a device, a candidate's tree has none), and its callbacks cannot
fail; were it to crash, the cue tree restarts after it, which the model
takes as `FiltersRestart`, as for the children before it. Nothing the spec
models changed, and it cites no line the change moved.

## Re-read for the place-search pacer (2026-11-14)

`supervision_children` gains `PlaceSearch.Brave.Pacer` right after
`ReplyBlocks` (M89 D13, `eb5fc530`), early in the tree and long before the cue
subtree, which keeps its place after `Jobs.Scheduler` and the temporal rail.
Were the pacer to crash, the cue tree restarts after it, which the model takes
as `FiltersRestart`, as for the children before it. Nothing the spec models
changed, and it cites no `application.ex` line.

## Re-read for the trip placer (2026-11-14)

`supervision_children` gains `Trips.Placer` after `Computers.Calls` and
before `Home.ReleaseTable` (M89 D13 B, `d4f5e1f3`), primary-only: it places
the trip stops that wait for their place, runs each pass in a task linked to
it, and raises on nothing it is sent, so a crash of it restarts only the
children after it, the cue tree among them, which the model takes as
`FiltersRestart`. The cue tree is still last. Nothing the spec models changed,
and it cites no `application.ex` line.

## Re-read for the trips' day turn (2026-11-14)

`supervision_children` gains `Trips.DayTurn` right after `Trips.Placer`
(M89 D14, `fad8eeea`), primary-only: it sends the trips index again at a
day's turn, serves no call, arms one timer and raises on nothing it is sent,
so a crash of it restarts only the children after it, the cue tree among
them, which the model takes as `FiltersRestart`. The cue tree is still last.
Nothing the spec models changed, and it cites no `application.ex` line.

## Re-read for Always On in every build (2026-11-15)

`d195aa17` staled the `application.ex` pin. Every build now serves Always
On: the boot drops the release gate's alias, and `Home.ReleaseTable` fetches
on an Always On server's primary with no build check, its child comment
reworded in place. No child moved or changed order. The cue tree is still last.
Nothing the spec models changed, and it cites no `application.ex` line.

## Re-read for outbound phone calls (2026-11-17)

`16727975` staled the `application.ex` pin. `supervision_children` gains the
phone-call subtree (`PhoneCalls.Supervisor`, M94) right after
`Harness.Supervisor`, primary-only, after `Jobs.Scheduler` and before the cue
tree, which is still last: a crash of it restarts the children after it, the
cue tree among them, which the model takes as `FiltersRestart`, and leaves
`Jobs.Scheduler` and its runners alone. The application also gains
`prep_stop/1`, which on an orderly stop asks a phone call in progress to end,
for at most twelve seconds, before the tree stops; the cue tree stops with
the tree after it, as before. Nothing the spec models changed, and it cites
no `application.ex` line.

## Re-read for M106 retries and heals (2026-11-24)

M106's quiet retry (§5.3) and heal (§5.4) staled the `scheduler.ex` and
`runner.ex` pins: `init`, `handle_info`, `mark_run_error` and the runner's
`mark_failed`. Each was re-read for what this spec models:
- **A cue run's settle is unchanged.** The cue clauses of `mark_failed`
  (`runner.ex:502-531`) and `mark_run_error` (`scheduler.ex:1134-1152`) still
  settle through `CueAdmission.settle/3` → `Repo.settle_cue_run`, which never
  calls `JobRetriesSql` or `JobHealsSql`; only the clauses for every other
  run gained the retry and the heal. `settle_cue_run` and the delivery's move
  are untouched, and a cue run is still never stamped by the runner
  (`tools_started_stamp/1`), so `acted` is still the mandate gate's alone.
- **The Scheduler's new steps touch nothing modelled.** Both DOWN clauses
  now re-arm the due timer (a Repo read) and may start a heal run, a heal
  run's own DOWN clause comes first, `init` and the reconcile tick expire
  waiting heals, and the due and reconcile ticks start a heal run after their
  due scan: Repo calls on `job_heals`, the due timer (cron runs, `job_runs`'
  scope) and a process that writes no delivery or run row. `live_runner_pids`
  skips a heal run (`Runner.run_id/1` reads nil for it), so reconciliation
  adopts and reaps runners as before.
- **A heal run is no run.** A live heal run is a child of the runner
  supervisor, which `active_run_count/1` used to count, so while one lived
  the code's free cue slots could be one fewer than `FreeSlots` says, and a
  cron run and the heal run competed for the slot the share leaves
  (`cue_admission.ex`'s "so a cron run always keeps one"). Fixed in the same
  stage: `active_run_count/1` (`scheduler.ex:713-717`) now counts the
  children that published a run id, as the reconcile pass tells runners
  apart, so a heal run takes neither a run slot nor the cue share, and
  `FreeSlots` is again what the code computes. Heal runs keep their own
  bound, one at a time.

No step, variable or check changed.

## Re-read for the heal's diagnosis and moves (M106, 2026-11-24)

M106's diagnosis, with its fixes (`job_runs`' JOB-10), staled the
Scheduler's `init`, the only function of the `scheduler.ex` pin that
changed. It now also stores the name the Scheduler is registered under
(`state.name`, `scheduler.ex:195`), which the Scheduler gives to heal runs
so that their "run now" and `:job_changed` casts reach whichever Scheduler
runs. Every step `init` takes is as before: the reconcile pass, the expiry
of waiting heals, the due and reconcile timers and the admission request.
A heal run may now pause a watcher's task (`Registry.pause_job`, the
owner's pause, `job_runs`' scope), and its rerun of one is refused before
the Scheduler, as the owner's is (`Registry.check_run_now`). It still
writes no delivery and no run row. The `scheduler.ex` citations above
"Findings" and in the M106 re-read moved with the stage's other lines
and were updated; the findings cite the code as it was then.

No step, variable or check changed.

## Re-read for runs that end ok without working (M106, 2026-11-24)

M106's §6 (S5) changed none of this spec's pinned functions, so it was not
stale. It was re-read for what it models:
- A cue run's settle (`settle_cue_run`) still calls neither
  `JobRetriesSql` nor `JobHealsSql`. So an ok cue run never reads tallies
  or opens a heal, and the trigger's read of a job's earlier runs skips
  trigger `cue`.
- The runner asks for no error words for a cue run, so a cue run's tally
  counts its calls with no words.
- `Jobs.CueRun.present_runs/3` now frames every other run's reply, error
  and prompt inside a heal run's tools. That changes what a model reads,
  not a delivery or a run row.

No step, variable or check changed.

## Re-read for the owner's answer and a heal's one write (M106, 2026-11-25)

M106's §5.7 (S4) staled `runner.ex#mark_failed`. Its cue clause now stores
Fermix's sentence for the failure's kind as the run's `error`. The cue
settle (`CueAdmission.settle/3`) still decides from `CueRun.outcome/3` on
the reason term, and `settle_cue_run` reads no error text.

A heal's one write writes the job as an owner's edit or pause does, which
is `job_runs`' scope, and so does the owner-write mark that guards it. The
owner's answer to a proposal (`Jobs.HealAnswer`) has no caller yet. A job
a watcher wakes never gets a proposal to answer
(`HealDecision.proposal_scope/2`).

No step, variable or check changed.

## Re-read for a heal's proposal answered on its card (M106 S4b, 2026-11-25)

M106's stage S4b staled `cues/proposals.ex`, pinned whole: the answer
rail now asks the `Cues.CardHolder` holders in turn. A mandate's
proposal is asked first, then a follow-up's card, then a heal's proposal.
Read for what this spec models:
- **A mandate's and a follow-up's answers take the steps they took.**
  - Token lookup:
    - before, one `UNION` read (`{:token_kind, _}`) said whose a token
      was;
    - now each holder's store is asked in turn (`token_holder`,
      `proposals.ex:362-370`; `{:token_held, _}` for a mandate's), the
      first that holds it answers, and none means `:unknown`, refused
      with no write, as before.
  - Either way the lookup is a read before the answer, never part of it.
    The answer itself is the same call as before: `confirm_mandate` and
    `deny_mandate` for a mandate (the token's decide in one transaction),
    and the follow-up's own decide for a follow-up. That is the atomic
    `OwnerConfirm` / `OwnerDeny` (or the app's) step the spec has.
  - Two answers racing for one token both pass the lookup, and the decide
    transaction lets only the first change the row, as before.
  - Always allow is refused for every holder but a follow-up's card, as
    before.
- **Changed, but not a step here.** A bare `/confirm` lists every holder's
  cards waiting in that chat (`holders_waiting`), a heal's delivered
  proposals now among them. When a heal's card also waits in the chat, a
  bare `/confirm` that named one mandate proposal before may now be
  ambiguous and answer none. The owner's answers get no fairness here, so
  no step changes.
- The mandate SQL functions this spec pins (`cues_mandate_sql.ex`) and the
  follow-up pass functions (`cues_follow_up_sql.ex#on_pass,trigger_pass,
  settle_taskless`) are unchanged; their citations moved with the file and
  were updated.

No step, variable or check changed.

## Re-read for the app inbox (M106 S6, 2026-11-26)

M106's stage S6 staled `cues/proposals.ex` (pinned whole) and the
Scheduler's `init`.
- `Proposals.owner_dm/1` now asks `OwnerInbox.for_approval(:proposal_card,
  _)`. That is the ladder it asked before, with no app rung: a watcher's
  mandate card is never sent to the app's chat, and a paired phone changes
  nothing for it. `Mandates.owner_inbox/1` asks the same.
- The rail still answers a card id only while its card waits in the
  answering chat. No mandate card waits in the app's chat, so an id sent
  from there finds none, as before.
- `init` keeps the new `heal_card_opts`, which only `expire_waiting_heals`
  reads. Admission, the cue share and the monitors are as they were.

No step, variable or check changed. The `scheduler.ex` citations in the
spec and above Findings moved with the code and were updated.

## Re-read for the home's lock taken first (0705a4fc0, 2026-11-26)

`0705a4fc0` staled the `application.ex` pin. `start_supervision_tree/0` now
starts the tree through `start_holding_home_lock/3`: a daemon boot takes the
lock beside its control socket before the role is read, the home prepared or
any child started, and what the function did before is `start_tree/0`.
`supervision_children/2` gained comments and no child, so the cue tree is
still last, and `maybe_cues_supervisor/1` is as it was. The boot reset and
the orphan reclaim this spec models are the one engine's: a second daemon is
refused before any child starts, which `engine_boot` checks. No step,
variable or check changed; the spec cites no `application.ex` line.

## Re-read for Auto Heal's recovered rerun and counted ends (HEAL-1, HEAL-3, 2026-11-29)

The fixes of `job_heal`'s HEAL-1 and HEAL-3 staled `handle_info` in the
`scheduler.ex` pin. Its reconcile-tick clause now calls
`recover_rerun_asks/2` after `start_heal_run/2` and before
`admit_cue_runs/2`. A heal run's own DOWN clause first counts an abnormal
end of that run on `job_heals`, under the lease it held
(`count_heal_run_end/4`), then calls `start_heal_run/2` as before, then the
same recovery. The recovery reads `job_heals` and the job's latest run, and
for a heal whose concluded rerun no heal run recorded it may claim a manual
run of that job (`manual_run/3`), only while the run ceiling has a free
slot (`at_capacity?/1`, the due scan's own test). This spec does not model
that run, as it models no cron or manual run. On the reconcile tick it is
claimed before admission, as the due scan's cron runs are, so it can only
leave admission fewer free slots: the cue share is still a bound on cue
runners, and `free_cue_slots/1`, the monitors of cue runs and every
delivery are as they were. The count writes no delivery, no run row and no
monitor counted here. The run DOWN clauses, `init` and the reconcile pass
of runs are unchanged. No step, variable or check changed; the comment on
the run's DOWN names the recovered run. The spec's `scheduler.ex` citations
were not moved: they already name an earlier layout of the file
(`@max_active_runs` is cited at `:79`; it was at `:91` before this change).

## Re-read for a heal message a clean run overtook (HEAL-2, 2026-12-02)

The fix of `job_heal`'s HEAL-2 staled `init` in the `scheduler.ex` pin: one
comment inside it, on the `heal_card_opts` test seam, now also names the
Scheduler's heal runs, which `start_claimed_heal/2` (not pinned here) hands
the seam to. `init/1`'s code is unchanged, as are every other pinned
function, admission, the cue share, the monitors of cue runs and every
delivery. No step, variable, check or citation changed.

## Re-read for the conversation store's one Repo decision (2026-12-04)

The change that has the application decide, as it builds the tree, whether
the conversation store has a Repo staled the `application.ex` pin:
`supervision_children/3` passes the role on to `every_boot_children/3`,
which builds the store's child for it (no Repo where the role's tree starts
none). No child is added, dropped or moved, `daemon_children/2` and
`maybe_cues_supervisor/1` are as they were, and the tree is still
`:rest_for_one`. No step, variable or check changed. The spec cites no
`application.ex` line.

## Re-read for the vendors' own model lists (2026-12-06)

The core tree gained `Providers.ListedModels` (`dbf5bc40d`), a process
between the snapshot scheduler and the cue tree that keeps, in memory, the
model lists OpenAI, Anthropic and xAI publish, for the pickers. It staled
the `application.ex` pin. It reads and writes no delivery, watcher, run or
proposal row, and no row of any other kind. The cue tree is still the
tree's last child. A crash of the new child restarts the cue tree alone, as
a crash of the snapshot scheduler already did, which the model takes as
`FiltersRestart`; `Jobs.Scheduler`, before it, is untouched, and
`maybe_cues_supervisor` is as it was. Nothing the spec models changed; it
cites no `application.ex` line.
