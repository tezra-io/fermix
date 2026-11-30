# job_heal: one job's heal, from its claim to its close

Models one scheduled job's heal (M106 Auto Heal) after the failed run that
opens it: the Scheduler's one heal slot and its claim of the heal under a
lease, the heal run that records the decision and the message, the send, the
mark of delivery that concludes the heal, an attempt that did not deliver (a
failed send, or an end before it) counted to the cap that dead-letters it, a
rerun asked for through "run now" and what came of it, the Scheduler's
recovery of a concluded rerun whose outcome was never recorded, waiting and
watching, a later run's verdict, the owner's answer on the card, and the
seven-day expiry.

What it is about: who may write the heal row, and when. The row carries the
lease token and the state; the heal run owns the diagnosis and the send; the
job's runs close, join or reopen the heal through their settle; the owner
answers a proposal; the Scheduler claims, adopts, recovers a lost rerun ask
and expires; and writes of the job outside the owner's path move the job's
version. Each of them sees the row only through its own Repo calls, and the
owner and the Scheduler see the sends and the rerun requests on their own. The scene is one job, one heal, at most one
live heal run while the code's mechanisms hold, one owner edit, two delivery
attempts and one crash of each kind.

## Beside job_runs

`job_runs` models the job's runs, from the due claim to the settle and the
delivery, and the owner's writes of the job. The two specs do not compose;
each takes the other's guarantee as given.

- **job_heal takes from job_runs** the settle's disposition, as input at any
  step: a failed run that no retry takes opens the heal, joins it, or (on a
  watching heal) concludes it a second time; an ok run closes it. `job_runs`
  proves the settle is one transaction with the run's final row and that a
  job has one active run (its `AtomicSettle`, `OneActiveRun`), which is why
  the settle is one step here. It also takes the answers a "run now" gives a
  rerun (`job_runs`' `ManualRun`, `claim_job_now_tx`): started, running,
  refused, or no clear answer.
- **job_runs keeps** the heal run's guarded write of the job (a raised limit
  or a pause) and the owner's-write mark that fences it (its checks 73 to 76),
  and the Scheduler's own writes of a job (77 to 80). Here a decision is a
  rerun or a proposal, neither of which writes the job from the heal run, and
  a write of the job outside the owner's path that clears `enabled` (the
  Scheduler's expiry or disable, a one-off's settle) is one step that moves
  the job's version.
- **job_runs takes from job_heal** that a heal's rerun requests start at
  most one run (`RerunStartedAtMostOnce`), each of which `job_runs` treats
  as one more "run now", and that a heal run takes no run slot. A heal's
  rerun can be asked for more than once: a heal run's ask that started no
  run and whose outcome it died before recording leaves the record of one
  never made, so the Scheduler's recovery asks again (witness 38).

The modules it describes:
- `Jobs.HealRun`, whole: the steps before the send (`prepare/1`,
  `prepare_send/2`) with the run's guarded writes (`inbox/1`, the
  diagnosis's record, `message/1`) and the card's bind, the send
  (`deliver/3`, `send_once/3`), the concluding write (`delivered/3`,
  `log_unmarked/2`, `dead_letter/4`), the one count of an attempt that did
  not deliver (`attempt/3`, `retry_later/4`, `dead?/4`) with its three
  callers (a failed send and an end before the send that a step returned,
  through `attempt_failed/3` and `unsent/2`; a heal run's abnormal end,
  through `count_ended_run/3`, which the Scheduler calls), a run that ends
  unsent and counts nothing (`log_unsent/2`), and the rerun (`rerun_once/1`,
  `start_rerun/1`, `settle_rerun/3`, `record_rerun/4`).
- `Memory.Repo.JobHealsSql`: every write of the heal row, and the
  recovery's read of the heals awaiting an ask (`{:unasked_reruns}`,
  `unasked_reruns/1`). The claim (`claim/3`, `take_lease/4`), the heal
  run's writes (`held_write/5`,
  `held_release/5`, `conclude/5`, all through `write_if_held/4`, and
  `bind_card/5`, with `decided_assignments/1`), `next/2`, the rerun's outcome
  (`rerun_outcome/4`), the settle's (`settle/5`, `take_failure/5`, `open/5`,
  `join/4`, `verdict/5`, `settle_ok/6`, `close_proven/4` with `open_for/2`
  and `proves?/2`, `close_rows/6`), the expiry (`expire_waiting/2`), the
  answer's (`claimant/4`, `answered/5`, `answer_applied/3`,
  `answer_superseded/3`), the supersede in an owner's write
  (`supersede_proposals/3`), `@answerable` and the table's CHECK constraint.
- `Jobs.Scheduler`: the one slot (`@max_heal_runs`), `start_heal_run/2` with
  `adopt_heal_runs/1` (and `adopted_heal/2`, its read of the lease an
  adopted run holds) and `claim_heal_run/2`, `start_claimed_heal/2`, the heal
  run's DOWN with its count of an abnormal end (`count_heal_run_end/4`), the
  recovery of a concluded rerun (`recover_rerun_asks/2`,
  `recover_rerun_ask/3`, `run_since_stamp/2`, `ask_unless_late/3` with
  `too_late?/3` and `at_capacity?/1`, `ask_rerun/3` with
  `Registry.check_run_now/2` and `run_now_refused?/1`, `leave_rerun/3`,
  `settle_recovered_rerun/4`, with `manual_run/3`), `init/1` (which claims
  and recovers nothing), `expire_waiting_heals/1`, and its own writes of the
  job (`expire_job/3`, `disable_job/4`).
- `Jobs.HealAnswer` (`apply_change/4`, `leave/3`, `waiting/2`, `answerable/2`,
  `write/6`) and `Jobs.HealCard`'s answer rail (`answer_card/4`), with
  `Registry.heal_write/5`, the Repo's `heal_job_write/5` transaction and
  `HealDecision.job_version/1`, the digest it compares.
- `Memory.Repo`'s call (a request still runs when the Repo reaches it, after
  its caller gave up), `periodic_opts/2`, the recovery's read of the job's
  latest run (`list_job_runs/2`, `fetch_job_runs/3`), the settle's
  transaction, the owner's write (`update_scheduled_job_fields_row/3`,
  `supersede_moved/3`),
  the Scheduler's guarded expiry and disable of a job, the settle's release
  of the job (`release_settled_job/2`, which for a one-off with no next run
  clears `enabled`), and `CuesSql.with_immediate_transaction/2`.
- The bounds a heal run's steps end within: `ChannelSend.with_timeout/2`
  (60 s per send), the diagnosis's watchdog (`HealDiagnosis`, 120 s), the
  Repo call's 5 s.
- `Application.daemon_children/2`: the `RunnerSupervisor` starts before the
  Scheduler under `:rest_for_one`, so a heal run outlives a Scheduler that
  restarts alone.

## Pins

The `.tla` header pins these sources by hash; `make -C tla check` reports the
spec STALE when one changes:

- `apps/fermix_core/lib/fermix_core/jobs/heal_run.ex`, whole;
- `apps/fermix_core/lib/fermix_core/memory/repo/job_heals_sql.ex`, by
  function: `@answerable`, `@schema_sql`, `settle`, `settle_ok`,
  `close_proven`, `close_ids`, `close_rows`, `take_failure`, `not_closed`,
  `verdict`, `join`, `open_or_quiet`, `open`, `subject`, `open_for`,
  `query_open_for`, `proves?`, `handle`, `claim`, `take_lease`, `bind_card`,
  `write_card`, `held_write`, `held_release`, `conclude`, `next`,
  `rerun_outcome`, `decided_assignments`, `card_message`, `write_if_held`,
  `expire_waiting`, `expire_rows`, `claimant`, `claim_written`, `moved_on`,
  `answer_applied`, `answer_superseded`, `answered`, `supersede_proposals`,
  `close_superseded`, `unasked_reruns`, `@unasked_limit`, `get`;
- `apps/fermix_core/lib/fermix_core/jobs/scheduler.ex`, by function:
  `@max_heal_runs`, `@heal_lease_s`, `start_link`, `run_now`, `init`,
  `handle_call`, `handle_info`, `start_heal_run`, `adopt_heal_runs`,
  `adopt_heal_run`, `claim_heal_run`, `start_claimed_heal`,
  `expire_waiting_heals`, `claim_opts`, `expire_job`, `disable_job`,
  `recover_rerun_asks`, `recover_rerun_ask`, `run_since_stamp`, `ask_rerun`,
  `settle_recovered_rerun`, `manual_run`, `manual_run_job`,
  `claim_manual_run`, `adopted_heal`, `heal_run_ids`, `count_heal_run_end`,
  `ask_unless_late`, `leave_rerun`, `too_late?`, `at_capacity?`,
  `active_run_count`;
- `apps/fermix_core/lib/fermix_core/jobs/heal_answer.ex`, by function:
  `apply_change`, `leave`, `waiting`, `answerable`, `write`;
- `apps/fermix_core/lib/fermix_core/jobs/heal_card.ex`, by function:
  `answer_card`, `answer`;
- `apps/fermix_core/lib/fermix_core/jobs/registry.ex`, by function:
  `heal_write`, `check_run_now`, `run_now_refused?`;
- `apps/fermix_core/lib/fermix_core/memory/repo.ex`, by function: `call`,
  `job_heals_call`, `heal_job_write`, `heal_job_write_tx`,
  `heal_job_write_fenced`, `heal_job_write_in_tx`,
  `update_scheduled_job_fields_row`, `supersede_moved`,
  `settle_job_run_in_tx`, `periodic_opts`, `expire_scheduled_job_row`,
  `disable_scheduled_job_row`, `release_settled_job`, `list_job_runs`,
  `fetch_job_runs`;
- `apps/fermix_core/lib/fermix_core/memory/repo/cues_sql.ex`, by function:
  `with_immediate_transaction`, `run_in_transaction`, `settle_transaction`,
  `rollback`;
- `apps/fermix_core/lib/fermix_core/jobs/runner_supervisor.ex`, whole;
- `apps/fermix_core/lib/fermix_core/application.ex`, by function:
  `daemon_children`;
- `apps/fermix_core/lib/fermix_core/delivery/channel_send.ex`, by function:
  `with_timeout`, `monitored_call`;
- `apps/fermix_core/lib/fermix_core/jobs/heal_diagnosis.ex`, by function:
  `@watchdog_ms`, `watchdog_ms`, `supervise_loop`, `await_loop`, `kill_loop`;
- `apps/fermix_core/lib/fermix_core/jobs/heal_decision.ex`, by function:
  `job_version`, `@version_fields`;
- `apps/fermix_core/lib/fermix_core/timeouts.ex`, by function: `repo_call`,
  `@repo_call_ms`.

The comments in the spec cite `path:line`; the lines are those of the pinned
commit.

## Switches

| Switch | Kind | `TRUE` means |
|---|---|---|
| `HealRunsCanDie` | environment | a heal run dies between two of its steps, once: a raise, a Repo call past its 5 s bound (the call exits the run; a write it sent still lands), a kill, a `:rest_for_one` restart of the `RunnerSupervisor` or of a child before it, the daemon's end. Each is an abnormal end the Scheduler counts at the DOWN (`CountsAbnormalEnds`); a restart or the daemon's end takes the Scheduler too (`SchedulerCrash`), and then no DOWN is seen and nothing is counted |
| `SchedulerCanCrash` | environment | the Scheduler alone dies in any callback and restarts; its heal runs live on under the `RunnerSupervisor`, and a recovery it was in stops where it was |
| `ClaimsCanTimeOut` | environment, by the code's choice | a Scheduler's claim runs past its bound: the Scheduler starts nothing, and the claim lands anyway, under a token no run holds. It can land only because `claim_heal_run/2` passes the Scheduler's call options as they are (`scheduler.ex:1334`), where the job claims add `skip_when_late` (`claim_opts/1`, `:850`; `claim_manual_run/3`, `:897`) and a Repo past the deadline turns them away unrun |
| `SendsCanFail` | environment | a send is refused retryably, refused for good (or the message is a day old), or lands with its answer lost |
| `UnsentEndsRecur` | environment | a heal run ends before its send, any number of times: a read before the send that keeps returning `{:error, _}` (`EndsUnsent`, counted by the run), or a step before it that keeps raising or exiting (`DiesUnsent`, an abnormal end counted by the Scheduler). On only in checks 25, 30, 35, 36, 40 and 41 (HEAL-3), and in the Bounds' hand runs over checks 01 and 11 |
| `RecoveryCanBeLate` | environment | a recovery pass comes more than the run freshness window (`run_freshness_window_seconds`, an hour) after the heal's `rerun_at`: the engine was down, or the pass that would ask came that much later. A choice at each `RecoverRead`. With no clock in the model it is a flag of the pass, not a time |
| `SchedulerMovesJob` | environment | once, a write of the job outside the owner's path clears `enabled`, a field of the digest (`@version_fields`, `heal_decision.ex:54-67`), with no supersede and no mark: the Scheduler's own expiry or disable (`expire_job/3`, `disable_job/4`, `scheduler.ex:918-950`; `expire_scheduled_job_row/3`, `disable_scheduled_job_row/4` in `repo.ex`), or the settle of a one-off with no next run (`release_settled_job/2`, `repo.ex:9088-9113`, the `enabled` assignment at `:9098`), in every settle's transaction |
| `TokenGuard` | mechanism | every write a heal run makes under its lease is `WHERE id = ? AND lease_token = ? AND state = 'diagnosing'` (`write_if_held/4`, `job_heals_sql.ex:1271-1282`; the same in `bind_card/5`, `:1154-1155`, and `claimant/4`, `:683`); `FALSE`: by id alone. One switch for both conjuncts. In the engine the lease is lost to a close, which sets the state closed and clears the token (`close_rows/6`, `:1100-1109`), so either conjunct alone refuses that run: the state-only and the token-only guard each hold check 01. The token is the second line behind the slot and the adoption: it alone fences a run whose lease another claim took while it lived. Before HEAL-1's fix, with `Adopts` off, a state-only guard broke one ask per heal (19 states, two live runs both concluding) and the real guard held it; with the recovery, `Adopts` off breaks `RerunStartedAtMostOnce` whatever the guard, through the recovery (check 39). See Bounds |
| `StopsOnLostLease` | mechanism | a write refused `:lease_lost` ends the run before its send (`prepare/1`'s and `prepare_send/2`'s `with`, `heal_run.ex:221-237`, which hand the refusal to `unsent/2`, `:889-901`, which counts nothing); `FALSE`: the run goes on to send |
| `Adopts` | mechanism | `start_heal_run/2` adopts every live heal run under the `RunnerSupervisor` before it looks at its slot (`adopt_heal_runs/1`, `scheduler.ex:1267`, `:1274-1295`), reading each one's heal for the lease it holds (`adopted_heal/2`, `:1301-1314`); the recovery runs only just after a `start_heal_run/2` (`:329`, `:355`), so it looks at the heal runs that call adopted (the spec's `RecoverRead` adopts as part of its step) |
| `OneSlot` | mechanism | the claim is made only while the slot holds no heal run (`map_size(state.heal_runs) < @max_heal_runs`, `scheduler.ex:1269`, `@max_heal_runs 1` at `:114`); `FALSE`: whatever the slot holds |
| `ReclaimsExpiredLease` | mechanism | the claim takes a diagnosing heal whose lease ran out (`OR (state = 'diagnosing' AND lease_until <= ?)`, `job_heals_sql.ex:1119`) |
| `RerunOnceHead` | mechanism | `rerun_once/1` asks only for a heal on its first conclusion, decided rerun, whose `rerun_at` the claimed row had unset (`heal_run.ex:659`); `FALSE`: for any heal that decided a rerun. It removes both of the head's tests at once, the first conclusion's and the stamp's, each enough alone for the verdict's run (see What holds), so check 06 cannot say which of them is needed, and neither is singly |
| `StampWithWatching` | mechanism | the concluding write stamps `rerun_at` in the `UPDATE` that moves the heal to watching (`next/2`, `job_heals_sql.ex:1210-1216`). Since HEAL-1's fix the recovery finds a concluded rerun by its stamp (`rerun_at IS NOT NULL`, `unasked_reruns/1`, `:1303-1313`), so `ConcludedRerunIsAsked` rests on it (check 34). Every other rule holds without it, since the head's test of the first conclusion is enough (see Bounds) |
| `RefusalOnlyFromWatching` | mechanism | a refused rerun moves the heal to waiting only while it is watching on its first conclusion (the `CASE` in `rerun_outcome/4`, `job_heals_sql.ex:1230-1233`); `FALSE`: whatever its state |
| `AnswerGuarded` | mechanism | the answer's write needs the heal still `@answerable` (`claimant/4`, `job_heals_sql.ex:692-701`; `answered/5`, `:797`); `FALSE`: written whatever the heal now is |
| `ApplyFencedOnDigest` | mechanism | an apply writes the job only while the job's digest equals the proposal's, compared by value (`HealDecision.job_version(job) != version` in `heal_job_write_fenced/5`, `repo.ex:9332-9336`) |
| `ExpiresWaiting` | mechanism | a heal waiting or watching seven days closes expired (`expire_waiting/2`, `job_heals_sql.ex:1286-1301`, from `init/1` and every reconcile tick) |
| `CountsUnsentEnds` | mechanism | a run whose step returns an error before its send, but for a lost lease, a card whose send was concluded or a removed job, is an attempt that did not deliver: `unsent/2` (`heal_run.ex:889-901`) logs the error and hands it to `attempt_failed/3` (`:906-910`) and `attempt/3` (`:997-1016`), a failed send's one path, which counts it under the lease and makes it a dead letter at the 20th attempt or a day after the heal was due (`dead?/4`, `:1021-1028`; the channel's "no wait clears this" test is a send's own error's only); `FALSE`: nothing is written, as before HEAL-3's fix |
| `CountsAbnormalEnds` | mechanism | at a heal run's abnormal DOWN, before its claim and its recovery, the Scheduler counts the attempt that run was making, through the same `attempt/3` (`count_heal_run_end/4`, `scheduler.ex:1322-1329`, -> `HealRun.count_ended_run/3`, `heal_run.ex:934-951`), under the lease that run held: the claimed row's token, or for an adopted run the one read at adoption (`adopted_heal/2`, `scheduler.ex:1301-1314`); refused `:lease_lost` once the run had let go of it, as after its concluding write or its own count. A normal end, and a supervisor's `:shutdown`, count nothing. `FALSE`: a raise, an exit or a kill writes nothing and its lease runs out, as before HEAL-3's fix (and as a death no Scheduler saw still does) |
| `RecoversRerunAsk` | mechanism | on a heal run's DOWN and every reconcile tick (`scheduler.ex:349-356`, `:320-334`) the Scheduler reads the heals watching on their first conclusion, decided rerun, stamped and with no outcome (`recover_rerun_asks/2`, `:1397-1412`) and, for each it does not leave alone, records the run since the stamp or asks for the rerun (`recover_rerun_ask/3`, `:1417-1437`), through the heal run's own record (`HealRun.settle_rerun/3`); `FALSE`: nothing does, as before HEAL-1's fix |
| `LeavesLiveHealAlone` | mechanism | the recovery leaves alone the heal of any heal run it tracks, the live ones adopted just before (`Enum.reject(&(&1.id in held))`, `scheduler.ex:1405`); `FALSE`: it acts whatever its slot holds |
| `ReadsRunSinceStamp` | mechanism | before it asks, the recovery reads the job's latest run and records one created at or after `rerun_at` as started, with no ask (`run_since_stamp/2`, `scheduler.ex:1460-1471`); `FALSE`: it asks regardless |
| `BoundsRecoveredAsk` | mechanism | a recovered rerun whose `rerun_at` is past the run freshness window is recorded `unanswered`, with no ask, and the heal keeps watching (`ask_unless_late/3`, `scheduler.ex:1445-1457`, through `too_late?/3`, `:761-764`, the test the due scan's `stale?/3` and the retry's `stale_retry?/3` read too); `FALSE`: the recovery asks however late it comes |

The constants `MaxTokens`, `MaxAnswers`, `MaxFailedRuns`, `MaxOkRuns`,
`OwnerEdits`, `MaxAttempts` and `Crashes` bound the scene; `Decisions` is
what a diagnosis can decide (`"rerun"`, `"propose"`).

The owner answers only a card that reached them (`AnswerRead` needs a landed
send): a chat's card token travels only in its send, and a bare answer and
the app find only delivered cards (`{:cards_in_chat, _}`, `{:app_cards, _}`,
`delivery_status = 'delivered'`). The answer's reads before its write (the
heal, its job, the change's checks) are one step: whatever they found, the
write checks again in its own transaction.

## What holds

Seven `holds` checks. `01_lease_and_slot` and `11_heal_ends` are the same
scene: a diagnosis that reruns or proposes, a heal run that can die, a
Scheduler that can restart alone, a claim that can land after the Scheduler
stopped waiting, sends that fail or lose their answer, a verdict and a good
run, and a recovery pass that can come past the run freshness window
(75,793 states). `08_owner_answers` adds two answers on the card, an owner
edit and a write of the job outside the owner's path to a proposal (669,538
states). `27_owner_answers_no_edit` is 08 without the owner edit (219,534
states), so its fence check prints the other path. Neither 08 nor 27
decides a rerun or has a heal run end unsent, but their heal runs can die,
and since HEAL-3's fix the Scheduler counts that death as an attempt: the
heal goes back on the ladder, or is a dead letter, where before the fix it
stayed diagnosing until its lease ran out.
`15_concluded_rerun_is_asked` is HEAL-1's scene: a rerun, a heal run that
can die anywhere, and the expiry off (165 states; see the rule's row).
`25_unsent_heal_is_told` and `30_unsent_heal_closes` are HEAL-3's: a heal
run that keeps ending before its send, by an error a step returns or by a
raise or an exit (96 states).

| Rule | Claim it checks | Needs |
|---|---|---|
| `OneLiveHealRun` (01) | "one at a time in the engine" (`HealRun`); "A heal run that survived a Scheduler restart is adopted, not doubled" (`Scheduler`): no two heal runs of the heal live at once | `Adopts` (02: a Scheduler restart, the lease runs out under the run that lives on, and the new Scheduler claims again, 8 states); `OneSlot` (03: the lease runs out under a live run and a pass claims beside it, 7 states) |
| `ClosedRowStays` (01, 08, an action rule) | "every write the heal run makes after it holds that lease (`{:error, :lease_lost}` otherwise)" (`JobHealsSql`): a write under a lost lease changes nothing. In the engine the lease is lost to a close, so: a closed heal's row never changes again, but for its rerun outcome, which is written after the lease is let go, by design. Under the owner's answers the same row rule asks that no answer writes a closed heal | `TokenGuard` (04, on 01: a good run closes the heal between the claim and the run's first write; by id alone the run writes its decision and its message onto the closed row, 6 states); `AnswerGuarded` (29, on 08: an answer reads the proposal waiting, an owner edit supersedes it, and the answer is written onto the closed heal, 11 states) |
| `LostLeaseSendsNothing` (01) | the same claim's other half: the run whose write was refused for a lost lease stops, and sends nothing after it | `StopsOnLostLease` (05: the write refused, the run going on, and the message of the closed heal sent, 7 states) |
| `RecoveredRerunInWindow` (01) | "unless the stamp is further back than the run freshness window, the bound its due runs and retries have: that one is recorded unanswered" (`Scheduler`): no run the recovery asks for starts on a pass that came past the window | `BoundsRecoveredAsk` (42: a heal run decides a rerun and dies before its send, the Scheduler's count of that end, a day on, makes the message a dead letter, which concludes the heal and asks nothing, and a late pass asks and starts the run, 9 states) |
| `RerunStartedAtMostOnce` (01) | "a rerun's one run ... once per heal" (`HealRun`): the rerun requests of a heal, its heal run's and the Scheduler's recovery's, start at most one run | `RerunOnceHead` (06: a failure reopens the watching heal, and the run that tells the verdict asks again and starts a second run, 17 states); `LeavesLiveHealAlone` (31: a heal run dead-letters a rerun's message and is about to ask, the recovery asks beside it, and both asks start a run, 11 states); `ReadsRunSinceStamp` (32: a heal run's ask starts a run and the run dies before recording it, and the recovery asks again and starts a second, 12 states); `Adopts` (39: a Scheduler restart leaves a heal run unmonitored, it dead-letters a rerun's message, and the recovery, adopting nothing, asks beside it, 12 states) |
| `VerdictNeverWaits` (01) | "A heal the job's own run moved meanwhile stays where it is" (`JobHealsSql`, on the rerun's outcome): a heal on its verdict never waits on the owner, so its verdict is told | `RefusalOnlyFromWatching` (07: the rerun's refusal is recorded after a failure reopened the heal, and parks it waiting, 10 states) |
| `AnsweredOnce` (08) | "A waiting proposal on its first conclusion is answered once" (`JobHealsSql`) | `AnswerGuarded` (09: two answers both read the proposal waiting, and both land, 12 states) |
| `ApplyOnProposalVersion` (08, 27) | an apply "writes the job ... while the job is still that version, and otherwise closes it `superseded` and writes nothing to the job" (`JobHealsSql`): an apply never lands onto a version other than the proposal's, by the digest's value | `ApplyFencedOnDigest`, twice. 10, on 08, prints the owner's edit: the owner edits the job while the heal still diagnoses, which supersedes no proposal yet, and the apply writes the change onto the edited job (11 states). 28, on 27 (no owner edit), prints the other path: a write outside the owner's path clears `enabled` while the heal diagnoses, and the apply writes onto the moved job (11 states) |
| `StrandedIsClaimedAgain` (11, liveness) | "one that dies with no Scheduler to see it leaves its lease to run out, and a later pass claims the heal again" (`HealRun`): a heal left diagnosing under a token no live run holds (a dead run whose end nothing counted, a claim whose run never started, a claim that landed after the Scheduler gave up) is claimed again or closed | `ReclaimsExpiredLease` (12) |
| `HealEventuallyCloses` (11, 30, liveness) | "A heal waiting on the owner, or watching a job that never runs again ..., closes after the same seven days" (`JobHealsSql`): every heal that opens closes | `ExpiresWaiting` (13, on 11); `CountsUnsentEnds` (36, on 30: a heal whose runs keep returning an error before their send is claimed again every lease, without end, HEAL-3 as it was, 21 states); `CountsAbnormalEnds` (41, on 30: the same with runs that keep raising or exiting, which only the Scheduler can count, 21 states) |
| `EventuallyDone` (11, liveness) | the engine ends: every heal run gone and told to the Scheduler, no recovery mid-callback, no answer mid-write, the heal closed or never opened, for good | `ExpiresWaiting` (24) |
| `ConcludedRerunIsAsked` (15, liveness) | "The Scheduler finds those heals ... otherwise it asks for the rerun as the heal run does" (`Scheduler`): a rerun whose concluding write landed is asked for, or what came of it is recorded, unless the job's own run settled the heal first: closed it healed, or concluded it a second time. Checked with the expiry off: with no clock in the model the seven days can close the heal between the concluding write and the ask, which the engine's clock never allows, and with the expiry on the rule breaks so (11 states, check 15's scene). An expired close is no longer accepted as settled, so the rule cannot pass on it | `RecoversRerunAsk` (33: the heal run dies after its concluding write and before its ask, and nothing asks, HEAL-1 as it was, 10 states); `StampWithWatching` (34: the same death, and a heal the recovery never reads, since nothing stamped it, 9 states) |
| `HealIsTold` (25, liveness) | "A run that ends before its send ... is an attempt that did not deliver, counted and decided the same way, so one that recurs ends at the 20th attempt or a day on as a dead letter" and "A heal run that ends abnormally ... is counted by the Scheduler at its DOWN, under the lease it held, through the same count" (`HealRun`): every heal is told, each of its messages delivered or dead-lettered, unless a clean run healed it first | `CountsUnsentEnds` (35: runs that keep returning an error before their send, the heal claimed again every lease, without end, and never told, HEAL-3 as it was, 21 states); `CountsAbnormalEnds` (40: the same with runs that keep raising or exiting before their send, 21 states) |

What each rule rests on, read against the code:

- **One live heal run** rests on the slot and the adoption together. A lease
  can run out under a live run: the lease is 300 s, a diagnosis runs up to its
  120 s watchdog, and a send is bounded at 60 s (two in the app), with Repo
  calls of up to 5 s each between. Only the slot keeps a pass from claiming
  then, and only the adoption puts the run back in the slot after the
  Scheduler restarts, before its first claim (`init/1` claims nothing).
- **A lost lease** comes, in the engine, from a good run's settle closing the
  heal under its run (`close_proven/4` closes a diagnosing heal and clears its
  token). `ClosedRowStays` and `LostLeaseSendsNothing` are one chain: the
  guard refuses the run's next write, so the closed row keeps what it had
  (04), and the refusal ends the run, so nothing is sent (05). With the stop
  off and the guard on, the row still stays (80,399 states); the send does
  not. A second claim under a live run does not happen while the slot and
  the adoption hold; behind them, the token comparison fences the old run's
  writes (see `TokenGuard`).
- **One run per heal's rerun.** Two can ask: the heal run, after its
  concluding write, and since HEAL-1's fix the Scheduler's recovery, for a
  heal whose outcome nobody recorded. The requests are not one: a heal run's
  ask that started no run (the job already running, refused, unanswered)
  and whose run died before recording it leaves exactly the record of an ask
  never made, and the recovery asks again (witness 38). Nothing written
  before an ask could tell the two apart, short of a column the ask stamps
  first. What one ask per heal meant to say holds: the asks start one run at
  most, so the job's side effects happen once for the rerun. It rests on:
  - the head of `rerun_once/1`, for the heal run's own asks. No test there
    can guard the first conclusion: both read the row as the run claimed
    it, before any conclusion. There, one ask rests on one concluding write
    per conclusion: either one live run or the token guard is enough. The
    verdict's run has two guards in the head, each enough alone: its test
    of the first conclusion, and the stamp, since `verdict/5` keeps
    `rerun_at` and a watching rerun heal is always stamped. A head that
    tests only the stamp holds check 01 with the stamp written and breaks
    it without (17 states); a head that tests only the first conclusion
    holds without the stamp (51,452). So neither guard is needed singly
    (06 switches both off);
  - the recovery leaving alone the heal of a heal run it tracks (31), once
    it has adopted the live ones (39): a heal run between its concluding
    write and its record may still ask, or already has, and after a
    Scheduler restart only the adoption puts it among the tracked;
  - the recovery's read of the job's latest run (32): an ask that started a
    run leaves that run, created at or after the stamp, and the recovery
    records it instead of asking beside it, or beside the retry it failed
    into. The read and the ask are separate Repo calls, but the Scheduler
    is in the callback between them, and every claim of a run is the
    Scheduler's, so nothing can start one in between;
  - the outcome's write landing once (`WHERE ... rerun_outcome IS NULL`), so
    a pass after a recorded outcome finds nothing to ask.
- **A concluded rerun is asked for** (15) because the recovery runs on the
  heal run's DOWN and on every reconcile tick, reads the record by its stamp
  (34), and acts on any heal no tracked heal run holds. Over check 01's scene
  with the expiry off the rule holds too (65,741 states), and breaks there
  without the recovery or without the stamp (10 states each).
- **Every heal is told, and closes, with runs that keep ending unsent** (25,
  30) because each such end is counted against the cap by the one path a
  failed send takes, by the run itself when a step returns an error and by
  the Scheduler at the DOWN when the run raises, exits or is killed, and
  the cap or the day dead-letters the message, which concludes the heal as
  a delivered send does. The Scheduler's count is a step of its own
  (`SchedDown`): the run's death, the job's settles and the lease's end can
  each come between that death and the count, and the count's write is
  refused once the lease is gone. Over check 11's scene with
  `UnsentEndsRecur` on, `HealIsTold`, `HealEventuallyCloses`,
  `StrandedIsClaimedAgain` and `EventuallyDone` all hold (93,932 states), and
  `HealIsTold` breaks there without the run's own count (20 states) or
  without the Scheduler's (21); check 01's invariants hold with it on
  (93,932). Ends that count nothing, a lost lease and a concluded card, end
  a run whose heal another run or a close holds, so they cannot repeat for
  one heal. A death no Scheduler saw counts nothing either, and is bounded
  here as a crash is: it is no cause that recurs with the heal.
- **The state column of a closed heal** is kept closed by more than the
  guard: every write that sets the state carries its own `WHERE` (the
  claim's, `write_if_held/4`'s, the verdict's, the rerun outcome's `CASE`,
  `@answerable`, `close_rows/6`'s), and behind them the table's
  `CHECK ((state = 'closed') = (outcome IS NOT NULL))` refuses any write
  that would move a closed heal, outcome left. The spec encodes the `CHECK`
  as a refused write. The heal run's other columns (decision, message, card)
  have only the guard, which is what check 04 shows.
- **The apply's version** is the fence's own condition, so with the fence
  on the rule restates it. What the checks add is the moves the fence alone
  sees, since the owner's write supersedes a proposal only while it waits:
  an owner edit while the heal still diagnoses (10), and a write of the job
  outside the owner's path (the Scheduler's expiry or disable, a one-off's
  settle), which supersedes nothing at all, at any moment (28), between the
  answer's read and its write included (witness 26).

`RunsEnd` (every heal run ends) and `SlotFrees` (the slot is empty
infinitely often) also hold over check 11's scene, but are not checks: no
switch of the spec breaks either. A run ends because each of its steps is
fair and ends within its bound; the slot frees because the heal run's DOWN
pops it (`scheduler.ex:349-356`), which the spec does not switch.
`EventuallyDone` covers both: it needs every run gone and told.

Witnesses: `16_witness_adopted_survivor` (a heal run outlives a Scheduler
restart and the new Scheduler adopts it, 6 states),
`17_witness_lease_out_under_live_run` (5), `18_witness_close_under_live_run`
(a good run closes the heal under its live run, 5),
`19_witness_retry_sends_closed` (a retried text send, which makes no guarded
step after its claim, lands for a heal a good run closed, 11),
`20_witness_stranded_reclaimed` (a claim that landed after the Scheduler gave
up is claimed again once its lease runs out, 5), `21_witness_verdict_concluded`
(a failure reopens the watching heal, and its run closes it still failing,
13), `22_witness_sent_twice` (the owner gets the same message twice, 11),
`23_witness_answer_meets_moved_heal` (an answer read the proposal waiting and
the heal moved before its write, 10),
`26_witness_version_moves_under_answer` (an answer read the proposal on its
own version, then a write outside the owner's path cleared `enabled` while
the proposal still waits, so the claimant passes and only the digest can
refuse, 10), `37_witness_recovered_ask` (a heal run that decided a rerun
dies before its send, the Scheduler's count of that end, a day on, makes
the message a dead letter, which concludes the heal, and the recovery asks
for the rerun from the record, 9), and `38_witness_asked_twice` (a heal run's ask that
started no run, its run dead before recording it, is made again by the
recovery, 12).

A message sent twice is accepted by the code, and no check forbids it. A send
that lands and whose run dies before the mark, or whose answer is lost, is
sent again by the next claim's run (`HealRun`'s moduledoc), under the same
send key, `job_heal:<id>` for the first message and `job_heal:<id>:verdict`
for the verdict (`HealMessage.send_key/1`), which a channel that keys sends
answers as already sent.

## Findings

### HEAL-1: a heal run that dies between its concluding write and its rerun request leaves the heal watching for a rerun nothing asks for

- **Status:** fixed (2c93a66d7). The check is now
  `15_concluded_rerun_is_asked` (holds), and `33_needs_recovers_rerun_ask`,
  with the fix's one switch off, breaks it as below. What follows to "Holds
  without deaths" is the record of the finding: its citations are the lines
  of `aaf52757b`, before the fix.
- **Check (before the fix):** `15_concluded_rerun_never_asked`,
  `ConcludedRerunIsAsked` (then a proposed rule: a rerun whose concluding
  write landed, the heal watching on its first conclusion and decided rerun,
  is asked for, or what came of it is recorded). The rule reads the
  conclusion, not the stamp, and broke the same way with `StampWithWatching`
  off. The check switches the expiry off so the printed lasso ends with the
  heal watching; with the expiry on it broke too, the expiry closing the
  heal with nothing asked.
- **The cause:** the order in `delivered/3`: first the concluding write
  (`heal_run.ex:549`), then the ask (`rerun_once/1`, `:554`); the same in
  `dead_letter/4` (`:835`, `:838`). The order is deliberate: the rerun's own
  settle must find the heal watching. Nothing asks after a run that ended
  between the two.
- **Counterexample (10 states, a lasso):**
  1. No heal.
  2. `FailedRunSettles`: a failed run that no retry takes settles
     (`settle_job_run_in_tx/3`, `repo.ex:9003-9015`, then
     `JobHealsSql.settle/5`, `job_heals_sql.ex:420-433`, `take_failure/5`,
     `:918-925`, `open/5`, `:1011-1042`): the heal opens.
  3. `SchedClaim`: the runner's DOWN (`scheduler.ex:343-367`) calls
     `start_heal_run/2` (`:1236-1244`); nothing to adopt, the slot empty,
     `claim_heal_run/2` (`:1269-1283`) takes the heal under token 1
     (`claim/3`, `take_lease/4`, `job_heals_sql.ex:1105-1137`).
  4. `StartRun`: `start_claimed_heal/2` (`scheduler.ex:1292-1324`) starts the
     heal run and monitors it.
  5. `Prepare`: the inbox, the diagnosis's decision `rerun`
     (`carry_out/4`'s last clause, `record/3`, `heal_run.ex:340`,
     `:384-389`) and the message, which says "Fermix has asked for it to run
     again now" (`heal_message.ex:327`), each written under the lease.
  6. `Send`: the message lands (`send_once/3`, `heal_run.ex:512-527`).
  7. `Conclude`: `delivered/3` (`:548-562`) writes `{:delivered, ...}`:
     `conclude/5` (`job_heals_sql.ex:1183-1192`) with `next/2`
     (`:1202-1208`) moves the heal to watching, stamps `rerun_at` and lets
     the lease go. The run's next step is `rerun_once/1`, whose head
     matches (`heal_run.ex:603`).
  8. `HealRunDies`: the run ends before `Scheduler.run_now/3`. In the code,
     between the concluding write and the call it traces, writes the history
     row (`record_history/3`, `:567-572`, a `ConversationStore` call of up to
     5 s) and reads the job (`Registry.check_run_now/2`, `:625-629`): a
     `:rest_for_one` restart of the `RunnerSupervisor` or of a child before
     it, or the daemon stopping, kills it there. Or the concluding call
     itself ran past 5 s: `job_heals_call/2` passes no `on_timeout`, so the
     call exits the run (`repo.ex:5394-5403`), and the write, already in the
     Repo's mailbox, lands after it with the same result.
  9. `SchedDown`: the heal run's DOWN (`scheduler.ex:327-337`) frees the
     slot, and `start_heal_run/2` claims: `claim/3` takes an open heal or a
     diagnosing one whose lease ran out, never a watching one.
  10. Nothing more: `rerun_once/1` runs only inside a heal run, and no heal
      run starts for a watching heal. The heal watches the job's next
      scheduled run, or closes expired after seven days.
- **What the owner sees:** the message said the rerun was asked for; no run
  comes until the job's next scheduled run; `list_jobs` shows the rerun's
  outcome as none.
- **Beside JOB-10** (`job_runs`, fixed): there a heal run's ask reached a
  Scheduler that was gone and started nothing; since its fix such a call is
  recorded (`refused` for `:noproc`, the heal then waits on the owner and
  says so). Here no call is made and nothing is recorded: the heal watches
  with no outcome.
- **How likely:** low. The window is the trace, the history write and the
  check's read, or a Repo that answers the concluding write later than 5 s.
- **Holds without deaths:** with `HealRunsCanDie` `FALSE` the rule held over
  the check's scene (24 states; 38 with the expiry on): every run that
  concludes a rerun goes on to ask.
- **Fix:** the order stays: the rerun's own settle must find the heal
  watching. The Scheduler recovers the ask from the record. On a heal run's
  DOWN and on every reconcile tick, just after `start_heal_run/2`, which
  adopts the live heal runs (`scheduler.ex:349-356`, `:320-334`),
  `recover_rerun_asks/2` (`:1397-1412`) reads the heals watching on their
  first conclusion, decided rerun, stamped and with no outcome
  (`:unasked_reruns`, `unasked_reruns/1`, `job_heals_sql.ex:1303-1313`, at
  most 50 a pass), and leaves alone any a heal run it tracks holds
  (`scheduler.ex:1405`). For each other, `recover_rerun_ask/3`
  (`:1417-1437`) reads the job's latest run (`run_since_stamp/2`,
  `:1460-1471`): one created at or after `rerun_at` is the run that started,
  recorded with no ask. Otherwise `ask_unless_late/3` (`:1445-1457`) holds
  the ask to what a run of the Scheduler's own is held to. A stamp further
  back than the run freshness window (`too_late?/3`, `:761-764`, the one
  test a stale due run and a stale retry read too) is recorded `unanswered`
  with no ask, and the heal watches the job's next run. With no free run
  slot (`at_capacity?/1`) the heal is left for the next pass, so a pass asks
  for at most as many reruns as the run ceiling has free slots. Then
  `ask_rerun/3` (`:1477-1493`) asks as the heal run does, the cue rule and
  then the Scheduler's own `manual_run/3`; a check the store could not
  answer leaves the heal for the next pass, and only a refusal
  (`Registry.run_now_refused?/1`, `registry.ex:124-126`) is recorded. Every
  record goes through `HealRun.settle_rerun/3` (`heal_run.ex:688-693`), the
  heal run's own record of a rerun since the fix: the `rerun_outcome` write
  that lands once, its log lines and the `rerun` trace phase with the
  outcome. In the spec: `RecoverRead`, `RecoverAsk`, `RecoverRecord`, with
  `RecoversRerunAsk`, `LeavesLiveHealAlone`, `ReadsRunSinceStamp` and
  `BoundsRecoveredAsk`.
  - The heal run's DOWN covers a run that ended between its concluding
    write and its ask (killed, an exit), one killed after the Scheduler
    answered its ask and before the outcome landed (its call is served
    before its DOWN, so a run it started is there to read), one that ended
    normally with its outcome write failed, and a heal the Scheduler's own
    count at that DOWN concluded with a dead letter (HEAL-3's fix).
  - The reconcile tick covers the same when no Scheduler saw the DOWN: a
    run that ended while the Scheduler restarted or before a pass adopted
    it, and a whole daemon's restart (the first reconcile tick after boot,
    whose `start_heal_run/2` adopts first). It also retries a recovery whose
    read or record failed, and one a pass left for want of a run slot or of
    an answer to the cue check.
- **Tests:** `scheduler_heal_verdict_test.exs`, "a concluded rerun whose
  heal run ended before what came of its ask was recorded": the real heal
  run killed between its concluding write and its ask (the held history
  store), the Scheduler asking on its DOWN; a second pass asking nothing
  more; a live heal run between its conclusion and its ask left alone, after
  a Scheduler restart too, and asked for on its normal end; one that ended
  while no Scheduler watched it, asked for by the reconcile pass; a run
  created since the stamp, which failed into a quiet retry, recorded as the
  rerun with no second run; a rerun older than the run freshness window
  recorded unanswered and not run, nor asked for by the pass after; one
  that waits for a free run slot; and one whose check the store could not
  answer, left for the next pass.

### HEAL-2: a heal a good run closes after its run's last guarded write still sends its failure message

- **Check:** `14_closed_heal_sends`, `ClosedHealSendsNothing` (a proposed
  rule: a closed heal sends no message).
- **Counterexample (7 states):**
  1. No heal.
  2. `FailedRunSettles`: a failed run opens the heal (as HEAL-1's step 2).
  3. `SchedClaim`: the Scheduler claims it under token 1 (as HEAL-1's step
     3).
  4. `StartRun`: the heal run starts.
  5. `Prepare`: its inbox, decision and message are written under the lease
     (`inbox/1`, `message/1`, `heal_run.ex:241-274`, `record/3`, `:421-426`,
     each through `write_if_held/4`, `job_heals_sql.ex:1271-1282`).
  6. `OkRunSettles`: a run of the job ends ok. Its settle
     (`JobHealsSql.settle/5`, `job_heals_sql.ex:410-414`, `settle_ok/6`,
     `:838-842`, `close_proven/4`, `:858-865`) finds the job's heal not
     closed (`open_for/2`, `query_open_for/2`, `:1059-1087`), proves it (a
     job's heal not about a tool, `proves?/2`, `:880-881`) and closes it
     healed (`close_ids/3`, `close_rows/6`, `:1091-1109`), clearing its
     token. Nothing in that transaction reads the lease.
  7. `Send`: `deliver/3` (`heal_run.ex:464-469`) sends the text
     `prepare_send/2` built (`outgoing/3`, `:475-487`; `send_once/3`,
     `:531-560`), after one read of the job for its name (`job_name/1`,
     `:564-579`). Nothing between the message's write and the send reads the
     heal. The owner gets the failure message of a job that has just run
     cleanly. The concluding write then finds no row under the token
     (`:lease_lost`), and the run logs that "its lease was lost before the
     delivery was marked: the heal was closed, and nothing sends it again, or
     a later claim holds it, whose run may send it again"
     (`log_unmarked/2`, `:598-618`); here the heal is closed. Until the
     line's wording was fixed (beside HEAL-3's fix) it said "a later pass may
     send it again", which none would.
- **Where else:** every send has the window, from its run's last guarded step
  to the channel's acceptance. A retried text makes no guarded step after its
  claim at all (`19_witness_retry_sends_closed`: the stored inbox, decision
  and message, then the send). A card's last guarded step is its bind
  (`bind_card/5`), just before its send. In the app the row and then the card
  are two sends, with the window between them too.
- **What closes it in the engine:** only an ok run's settle, of the closers
  that can meet a send. With no ok run (`MaxOkRuns = 0`) the rule holds over
  the same scene (45,680 states): the expiry and the owner's answers close
  only a heal that waits or watches, which its run has already concluded.
- **How likely:** low. An ok run of the same job has to settle between the
  run's last guarded step and the channel's acceptance, a window of a Repo
  read and the send's own latency, bounded at 60 s. A frequent job whose
  failure is followed at once by a clean run, on a slow channel, is the case.
- **Why no fix closes it:** the send is an effect at the channel, outside any
  transaction of the Repo. A guarded step just before each send, a retry's
  included, narrows the window to that step and the send's latency, but a
  close can still land between them.

### HEAL-3: a heal whose runs keep ending before their send is claimed again every lease, without end

- **Status:** fixed (2c93a66d7). Both checks now hold:
  `25_unsent_heal_is_told` and `30_unsent_heal_closes`. With the heal run's
  own count off (`35_needs_counts_unsent_ends`,
  `36_needs_counts_unsent_ends_closes`) or the Scheduler's count of an
  abnormal end off (`40_needs_counts_abnormal_ends`,
  `41_needs_counts_abnormal_ends_closes`) they break as below. What follows
  to "How likely" is the record of the finding: its citations are the lines
  of `aaf52757b`, before the fix.
- **Checks (before the fix):** two, both with `UnsentEndsRecur` on.
  - `25_unsent_heal_claimed_forever`, `HealIsTold` (then a proposed rule:
    every heal is told, each of its messages delivered or dead-lettered,
    unless a clean run healed it first). This is the check that pinned the
    finding.
  - `30_unsent_heal_never_closes`, `HealEventuallyCloses`.
  With `UnsentEndsRecur` off both rules held over the same scene, and
  `HealIsTold` also held over check 11's (49,322 states).
- **Which fix each rule accepts:** counting each unsent end against the
  attempt cap and dead-lettering at the cap makes both rules hold. Widening
  the expiry to open and diagnosing heals makes `HealEventuallyCloses` hold
  and leaves `HealIsTold` broken, since it counts nothing, dead-letters
  nothing and never tells the owner. So check 25 flips only for a fix that
  bounds the attempts; check 30 flips for either.
- **The cause:** what bounds a heal's attempts runs only after a send that
  failed. `delivery_attempts`, the cap of 20 and the day since the heal was
  due are read and written only in `send_failed/3` and `dead?/4`
  (`heal_run.ex:777-800`, `job_heals_sql.ex:518-544`). A run that ends before
  its send writes nothing, and the claim counts nothing.
- **Counterexample (a lasso):**
  1. No heal.
  2. `FailedRunSettles`: a failed run opens the heal (as HEAL-1's step 2).
  3. `SchedClaim`: the Scheduler claims it under token 1.
  4. `StartRun`: the heal run starts.
  5. `EndsUnsent`: a read before the send returns `{:error, _}` (the job or
     its runs in `diagnose/2`, `heal_run.ex:254-263`; the message's facts in
     `offer_card/3` or `message/1`, `:269-284`, `:230-237`; the card's bind
     in `card_out/5`, `:459-470`), and `handle_continue/2`'s `with`
     (`:193-203`) goes to `log_unsent/2` (`:857-866`): "a later pass tries
     again once its lease runs out". Or a raise does the same. Nothing is
     written: the heal stays diagnosing under token 1, its attempts as they
     were.
  6. `SchedDown`: the heal run's DOWN (`scheduler.ex:327-337`); its pass
     finds the lease still held and claims nothing.
  7. `LeaseRunsOut`: 300 s pass.
  8. `SchedClaim`: `claim/3` takes the diagnosing heal whose lease ran out
     (`job_heals_sql.ex:1111`); `take_lease/4` (`:1123-1137`) writes a new
     token and counts nothing.
  9. From here the same again: a run, its end before the send, the lease,
     the claim, back to step 8.
- **Nothing else ends it:** the expiry takes only waiting and watching heals
  (`expire_waiting/2`); the owner's answer needs a waiting one; a failure of
  the job joins it (`join/4`). Only an ok run of the job, which closes it, or
  the job's removal ends it.
- **What it costs:** a claim and a heal run every lease, for good, and the
  owner is never told. A heal not yet decided is diagnosed again, a model run
  of up to 120 s, by every run whose failure falls after the diagnosis and
  before its record (`offer_card/3`'s read, or a raise in
  `HealDecision.resolve/3` or in building the card).
- **How likely:** low: it needs a failure that recurs on every run, a store
  read that keeps failing or a raise the row's content provokes each time.
  Once it happens it never stops.
- **Fix:** an end before the send is an attempt that did not deliver,
  counted by the one path a failed send takes (`attempt/3`,
  `heal_run.ex:997-1016`): the attempt counted from the row the claim read,
  written under the lease (`{:delivery_failed, ...}`, the heal open again on
  the delivery ladder), and at the 20th attempt or a day after the heal was
  due a dead letter (`dead?/4`, `:1021-1028`, whose "no wait clears this"
  test is a send's own error's only), which concludes the heal as a
  delivered send does. The trace phase is the failed delivery's,
  `dead_letter` false before the cap and true at it. No column was added.
  Two callers take the path:
  - **The heal run, for a step that returns an error.** `prepare/1` and
    `prepare_send/2` (`:221-237`) take over the steps before the send, and
    `handle_continue/2` (`:207-214`) hands an end before the send to
    `unsent/2` (`:889-901`). No inbox is a dead letter already (`inbox/1`).
    A lost lease and a card whose send was concluded count nothing, since
    another run or a close holds the heal, and neither does a job that was
    removed, since its heal went with it. Every other end is logged with
    its reason and goes to `attempt_failed/3` (`:906-910`) as
    `{:unsent, reason}`. In the spec: `EndsUnsent` with `CountsUnsentEnds`.
  - **The Scheduler, for a heal run that ends abnormally** (a raise, a Repo
    call past its bound or another exit, a kill; the heal run rescues
    none). At that run's DOWN, before the claim and the recovery that follow
    (`scheduler.ex:349-356`), `count_heal_run_end/4` (`:1322-1329`) ->
    `HealRun.count_ended_run/3` (`heal_run.ex:934-951`) makes the same
    count, as `{:heal_run_ended, kind}`: the end by its kind, never its
    words. It is written under the lease that run held. The Scheduler has
    that lease from the row it claimed; for a run it adopted after its own
    restart it reads the heal's row (`adopted_heal/2`,
    `scheduler.ex:1301-1314`), and a read that fails leaves that run's end
    uncounted and its lease to run out, as before the fix. The write is
    guarded on the lease, so a run that had concluded, had counted its own
    attempt or had lost its lease counts nothing; a normal end and a
    supervisor's `:shutdown` are not counted at all. A dead letter written
    here concludes the heal, and the recovery in the same DOWN asks for its
    rerun (HEAL-1's fix). In the spec: `DiesUnsent` and `HealRunDies`, then
    `SchedDown` with `CountsAbnormalEnds`; `Counted` is the one write both
    callers and `SendFailed` share.
  - A home with no delivery target was a dead letter at once before the fix
    (`inbox/1`), and still is.
  - Between attempts the heal is now open on the ladder (30 s doubling to a
    30 min cap) where it waited out its 5 min lease before. From the first
    such end to the dead letter is at most 20 attempts, so at most 20
    diagnoses of an undecided heal, over about 7 to 8 hours of ladder
    waits. A heal a day old is a dead letter on its first such end, with no
    send tried.
  - A run that died after its send landed and before its mark is an
    attempt too: the message is sent again after the ladder's wait, the
    duplicate the code already accepts (witness 22), now bounded by the cap.
  - A death no Scheduler saw (the Scheduler restarting with the run, the
    daemon's end) still counts nothing: its lease runs out and a later pass
    claims the heal (`StrandedIsClaimedAgain`). It is no cause that recurs
    with the heal.
- **Tests:** `scheduler_heals_test.exs`: "a heal whose runs keep ending
  before their send (raise, exit, kill) is a dead letter at the cap" (the
  real heal run, its inbox read raising, exiting as a call past its bound
  does, or hanging until killed, claimed at each next delivery: open with
  the attempts counted 1 to 19, then a dead letter at 20, and no claim after
  it); "a heal whose run ends before its send a day after it opened is a
  dead letter"; "a heal run that died is counted and claimed again at its
  next delivery"; "a heal run that died while no Scheduler watched it is
  claimed again once its lease runs out"; "an adopted heal run that ends
  before its send is counted by the Scheduler that adopted it"; "an adopted
  heal run whose lease could not be read is not counted when it dies"; "a
  heal run stopped with :shutdown counts no attempt" (and with
  `{:shutdown, _}`); "a heal run that counted its own attempt and then died
  is not counted again"; "a heal run that ends abnormally after its job was
  removed counts nothing, and says why". `scheduler_heal_verdict_test.exs`:
  "a heal run killed after its concluding write counts no attempt"; "a heal
  run killed before its send at the last attempt: dead letter, then the
  rerun". `heal_run_test.exs`: "an end before the send from an error a step
  returned is counted and logs that error"; "a run whose job was removed
  before its send counts nothing, and says why"; "a run whose card's send
  was already concluded counts nothing".

## Done

Every heal run has ended and been told to the Scheduler, the Scheduler is
in no recovery, no answer is mid-write, and the heal is closed or was never
opened (`EventuallyDone` checks that this is where every behaviour ends).
The Scheduler's reconcile tick is always armed, so its pass (`SchedClaim`)
is a next step in every state and deadlock checking finds nothing: a wedge
shows as a broken liveness rule (`StrandedIsClaimedAgain`,
`HealEventuallyCloses`, `EventuallyDone`, `ConcludedRerunIsAsked`,
`HealIsTold`), as checks 12, 13, 24, 33 to 36, 40 and 41 show.

Fairness is on the heal run's own steps, the Scheduler's callbacks, its
timers (the reconcile tick that claims, recovers and expires) and the clock reaching a
deadline it set (a lease, the seven days). A run's steps each end within a
bound of the code's: `Prepare` waits on a model provider, bounded by the
diagnosis's 120 s watchdog (`HealDiagnosis.watchdog_ms/0`, `await_loop/2`,
`kill_loop/1`); a send returns within its own 60 s
(`ChannelSend.with_timeout/2`), whatever it did at the channel; "run now" is
waited 5 s; each Repo call returns within its 5 s or exits the run. Fairness
is never on the job's runs, the owner, a send's landing, or a crash.

## Bounds

Four lease tokens (a claim takes the lowest no process holds, so tokens are
reused), two failed runs and one ok run, two delivery attempts, one crash of
each kind. `08_owner_answers` has two answers, one edit and one write of the
job outside the owner's path; `27_owner_answers_no_edit` the same without the
edit. `15_concluded_rerun_is_asked`, `25_unsent_heal_is_told` and
`30_unsent_heal_closes` have three tokens, one failed run and no ok run.

Each `holds` check was run by hand with one more of each entity, one at a
time, and held each time (distinct states; the machine was shared with
another build at the time, so run times are left out):

| Check | +1 failed run | +1 attempt | +1 crash of each kind | other |
|---|---|---|---|---|
| 01 | 131,821 | 124,796 | 470,878 | |
| 08 | 1,085,373 | 1,175,814 | 2,280,282 | +1 answer: 5,382,442; +1 edit: 1,224,598 |
| 27 | 358,042 | 385,838 | 755,880 | +1 answer: 1,648,422 |
| 11 | 131,821 | 124,796 | 470,878 | |
| 15 | 833 | 165 | 302 | +1 ok run: 337 |
| 25 | 368 | 144 | 96 | +1 ok run: 157 |
| 30 | 368 | 144 | 96 | +1 ok run: 157 |

A second crash of each kind changes nothing in 25 and 30, whose scene has
no death that happens once and no Scheduler restart. A second ok run and a
fifth token change nothing in 01 and 08 (75,793 and 669,538 states, as
without them): the first ok run closes the heal, and a claim never needs
more than the tokens live runs hold.

Other hand runs, over check 01's scene unless named:
- `StampWithWatching` `FALSE`: all of check 01's rules hold (51,452 states),
  check 11's three hold (51,452), and check 08's two hold with both
  decisions (2,895,465). Only `ConcludedRerunIsAsked` needs the stamp
  (check 34).
- The head of `rerun_once/1` with one test: the stamp's alone holds check 01
  with the stamp written (75,793) and breaks `RerunStartedAtMostOnce`
  without it (17 states); the first conclusion's alone holds without the
  stamp (51,452).
- `TokenGuard`: the state conjunct alone and the token conjunct alone each
  hold check 01 (75,793), and the whole guard off alone holds
  `RerunStartedAtMostOnce` (91,140). With `Adopts` `FALSE` that rule breaks
  whatever the guard, in 12 states, through the recovery (check 39), and
  `LostLeaseSendsNothing` still holds (568,517). With the recovery off as
  well, the code before HEAL-1's fix, the guard's own part shows as it did:
  with `Adopts` `FALSE` a state-only guard breaks the rule (19 states, two
  live runs both concluding) and the token-only guard holds it (306,398);
  `Adopts` off alone holds it and `LostLeaseSendsNothing` (306,398); and
  the whole guard off with it breaks it in 15 states.
- `StopsOnLostLease` `FALSE`: `ClosedRowStays` holds (80,399).
- `ConcludedRerunIsAsked` with the expiry off: holds (65,741), and breaks
  without the recovery or without the stamp (10 states each). Over check
  15's own scene with the expiry on it breaks in 11 states: the seven days
  close the heal with nothing asked.
- `UnsentEndsRecur` `TRUE`: check 01's rules hold (93,932); over check 11's
  scene `HealIsTold`, `HealEventuallyCloses`, `StrandedIsClaimedAgain` and
  `EventuallyDone` hold (93,932), and `HealIsTold` breaks there without the
  heal run's own count (20 states) or without the Scheduler's count of an
  abnormal end (21). `HealIsTold` holds over check 11's own scene too
  (75,793).
- HEAL-2's check with no ok run (`MaxOkRuns = 0`): `ClosedHealSendsNothing`
  holds (45,680).
- With the slot off and a lease that keeps running out, claims are unbounded
  and the token bound is reached; check 03 breaks its rule first.

## Not modelled

- Other heals: the slot (`@max_heal_runs 1`) and the claim (the oldest of
  all claimable heals, `ORDER BY opened_at`) are the engine's, so the
  liveness rules are proven for a heal alone in the engine.
- A raised limit, a pause, "tell" and "none": the heal run's move on the job
  is `job_runs`' (73 to 76), and "tell" and "none" wait as a proposal does,
  with no card and no answer.
- The digest by value with two values only: any second move puts back the
  first one's value, so the fence lets an apply land more often than in the
  code, never less. The Scheduler's stale skip writes no field of the digest
  and is left out.
- An owner with no inbox (`inbox/1`'s dead letter before any diagnosis) and an
  inbox with no chat a card's answer can come from (a proposal sent as text).
- The delivery backoff (`next_delivery_at`): a released heal may be claimed
  at any later step, as any amount of time may pass.
- The history row, traces and the app's card announcements: none writes the
  heal.
- The quiet days and a second heal: a failure after this heal closed opens
  another heal or is quiet.
- Removal of the job (`ON DELETE CASCADE` takes the heal row; a heal run's
  writes then find no row, `:lease_lost`, its reads and a dead letter's
  write `:not_found`, and neither the run nor the Scheduler counts
  anything) and the migrations.
- A provider's or a plugin's heal, and a run that ended ok without working
  (`tool_never_succeeded`, proven only by its tool): this is a job's heal of a
  kind a model can help with.
- A check that stops the rerun before the Scheduler is asked
  (`check_run_now/2`): folded into the answer `refused`, so the spec counts an
  ask that was not made; it starts no run, so `RerunStartedAtMostOnce` is
  unmoved by it.
- A run of the job created since the stamp by anything but a rerun's ask
  (the job's own scheduled run): the recovery's read then finds a run and
  records it as the rerun's with no ask, which only takes an ask away.
- A store error on the recovery's reads or on its record, a cue check the
  store could not answer, and a pass with no free run slot: the recovery
  logs it and leaves the heal for the next pass, a stutter here. A heal so
  left for longer than the run freshness window is then recorded
  `unanswered`. The bounded read (50 heals a pass, the oldest stamp first)
  is one heal here.
- An adopted heal run whose lease the Scheduler could not read: its abnormal
  end is not counted and its lease runs out, as a death no Scheduler saw
  does here. The adoption's read gives the lease of the adopted run because
  one heal run lives at a time (`OneLiveHealRun`): the spec names a run by
  its token, where the Scheduler learns an adopted run's from the row.
- A heal run that ended before the Scheduler's monitor was in place: its
  DOWN says only that the process is gone, and is counted as an abnormal
  end, which the lease guard refuses for a run that had concluded or counted
  its own attempt.
- The daemon's crash as one event: it is a heal run's death and a Scheduler
  crash, each of which the spec has; the row survives.
- The several guarded writes before a send are one step (`Prepare`): a write
  refused there ends the run wherever it falls, and a run that dies or ends
  unsent between two of them leaves what the next claim's run redoes from the
  row. Since HEAL-3's fix an end there is also counted, and at the cap
  concludes the heal with the decision the row holds by then; here an end
  falls before the first write or after the last.
- A heal run's "run now" and the Scheduler serving it are one step
  (`AskRerun`): its call is served before its DOWN, whether or not the run
  lives to read the reply, or is lost with a Scheduler that crashed, which
  the answer `unanswered` with no run stands for. That order holds for a
  heal run the Scheduler monitors. One it has not adopted yet that died
  with its call still queued behind a reconcile tick is not modelled: the
  recovery would ask first, and the queued call would then find the job
  running, or start a second run only if the first had already ended.
  Nothing in the engine ends a heal run alone while it waits on that call
  (the wait is 5 s, and its timeout is recorded as `unanswered`). The recovery's two reads
  (the heals awaiting an ask, the job's latest run) are one step too: the
  Scheduler is in that callback, and every claim of a run is its own.
