# job_heal: one job's heal, from its claim to its close

Models one scheduled job's heal (M106 Auto Heal) after the failed run that
opens it: the Scheduler's one heal slot and its claim of the heal under a
lease, the heal run that records the decision and the message, the send, the
mark of delivery that concludes the heal, a rerun asked for through "run
now" and what came of it, waiting and watching, a later run's verdict, the
owner's answer on the card, and the seven-day expiry.

What it is about: who may write the heal row, and when. The row carries the
lease token and the state; the heal run owns the diagnosis and the send; the
job's runs close, join or reopen the heal through their settle; the owner
answers a proposal; the Scheduler claims, adopts and expires; and writes of
the job outside the owner's path move the job's version. Each of them sees the row only
through its own Repo calls, and the owner and the Scheduler see the sends and
the rerun requests on their own. The scene is one job, one heal, at most one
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
- **job_runs takes from job_heal** that a heal asks for at most one rerun
  (`RerunAskedAtMostOnce`), which `job_runs` treats as one more "run now",
  and that a heal run takes no run slot.

The modules it describes:
- `Jobs.HealRun`, whole: the run's guarded writes (`inbox/1`, the diagnosis's
  record, `message/1`), the card's bind, the send (`send_once/3`), the
  concluding write (`delivered/3`, `dead_letter/4`), a failed send
  (`send_failed/3`), a run that ends unsent (`log_unsent/2`), and the rerun
  (`rerun_once/1`, `start_rerun/1`, `record_rerun/2`).
- `Memory.Repo.JobHealsSql`: every write of the heal row. The claim
  (`claim/3`, `take_lease/4`), the heal run's writes (`held_write/5`,
  `held_release/5`, `conclude/5`, all through `write_if_held/4`, and
  `bind_card/5`, with `decided_assignments/1`), `next/2`, the rerun's outcome
  (`rerun_outcome/4`), the settle's (`settle/5`, `take_failure/5`, `open/5`,
  `join/4`, `verdict/5`, `settle_ok/6`, `close_proven/4` with `open_for/2`
  and `proves?/2`, `close_rows/6`), the expiry (`expire_waiting/2`), the
  answer's (`claimant/4`, `answered/5`, `answer_applied/3`,
  `answer_superseded/3`), the supersede in an owner's write
  (`supersede_proposals/3`), `@answerable` and the table's CHECK constraint.
- `Jobs.Scheduler`: the one slot (`@max_heal_runs`), `start_heal_run/2` with
  `adopt_heal_runs/1` and `claim_heal_run/2`, `start_claimed_heal/2`, the heal
  run's DOWN, `init/1` (which claims nothing), `expire_waiting_heals/1`, and
  its own writes of the job (`expire_job/3`, `disable_job/4`).
- `Jobs.HealAnswer` (`apply_change/4`, `leave/3`, `waiting/2`, `answerable/2`,
  `write/6`) and `Jobs.HealCard`'s answer rail (`answer_card/4`), with
  `Registry.heal_write/5`, the Repo's `heal_job_write/5` transaction and
  `HealDecision.job_version/1`, the digest it compares.
- `Memory.Repo`'s call (a request still runs when the Repo reaches it, after
  its caller gave up), `periodic_opts/2`, the settle's transaction, the
  owner's write (`update_scheduled_job_fields_row/3`, `supersede_moved/3`),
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
  `close_superseded`;
- `apps/fermix_core/lib/fermix_core/jobs/scheduler.ex`, by function:
  `@max_heal_runs`, `@heal_lease_s`, `start_link`, `run_now`, `init`,
  `handle_call`, `handle_info`, `start_heal_run`, `adopt_heal_runs`,
  `adopt_heal_run`, `claim_heal_run`, `start_claimed_heal`,
  `expire_waiting_heals`, `claim_opts`, `expire_job`, `disable_job`;
- `apps/fermix_core/lib/fermix_core/jobs/heal_answer.ex`, by function:
  `apply_change`, `leave`, `waiting`, `answerable`, `write`;
- `apps/fermix_core/lib/fermix_core/jobs/heal_card.ex`, by function:
  `answer_card`, `answer`;
- `apps/fermix_core/lib/fermix_core/jobs/registry.ex`, by function:
  `heal_write`, `check_run_now`;
- `apps/fermix_core/lib/fermix_core/memory/repo.ex`, by function: `call`,
  `job_heals_call`, `heal_job_write`, `heal_job_write_tx`,
  `heal_job_write_fenced`, `heal_job_write_in_tx`,
  `update_scheduled_job_fields_row`, `supersede_moved`,
  `settle_job_run_in_tx`, `periodic_opts`, `expire_scheduled_job_row`,
  `disable_scheduled_job_row`, `release_settled_job`;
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
| `HealRunsCanDie` | environment | a heal run dies between two of its steps: a raise, a Repo call past its 5 s bound (the call exits the run; a write it sent still lands), a `:rest_for_one` restart of the `RunnerSupervisor` or of a child before it, the daemon's end |
| `SchedulerCanCrash` | environment | the Scheduler alone dies in any callback and restarts; its heal runs live on under the `RunnerSupervisor` |
| `ClaimsCanTimeOut` | environment, by the code's choice | a Scheduler's claim runs past its bound: the Scheduler starts nothing, and the claim lands anyway, under a token no run holds. It can land only because `claim_heal_run/2` passes the Scheduler's call options as they are (`scheduler.ex:1272`), where the job claims add `skip_when_late` (`claim_opts/1`, `:822`; `claim_manual_run/3`, `:869`) and a Repo past the deadline turns them away unrun |
| `SendsCanFail` | environment | a send is refused retryably, refused for good (or the message is a day old), or lands with its answer lost |
| `UnsentEndsRecur` | environment | a heal run ends before its send with nothing written, any number of times: a read before the send that keeps returning `{:error, _}`, or a raise that recurs. On only in check 25 (HEAL-3); once is already in `HealRunsCanDie` |
| `SchedulerMovesJob` | environment | once, a write of the job outside the owner's path clears `enabled`, a field of the digest (`@version_fields`, `heal_decision.ex:54-67`), with no supersede and no mark: the Scheduler's own expiry or disable (`expire_job/3`, `disable_job/4`, `scheduler.ex:890-922`; `expire_scheduled_job_row/3`, `disable_scheduled_job_row/4` in `repo.ex`), or the settle of a one-off with no next run (`release_settled_job/2`, `repo.ex:9088-9113`, the `enabled` assignment at `:9098`), in every settle's transaction |
| `TokenGuard` | mechanism | every write a heal run makes under its lease is `WHERE id = ? AND lease_token = ? AND state = 'diagnosing'` (`write_if_held/4`, `job_heals_sql.ex:1263-1274`; the same in `bind_card/5`, `:1146-1147`, and `claimant/4`, `:675`); `FALSE`: by id alone. One switch for both conjuncts. In the engine the lease is lost to a close, which sets the state closed and clears the token (`close_rows/6`, `:1092-1101`), so either conjunct alone refuses that run: the state-only and the token-only guard each hold check 01. The token is the second line behind the slot and the adoption: it alone fences a run whose lease another claim took while it lived. With `Adopts` off, a state-only guard breaks `RerunAskedAtMostOnce` (19 states, two live runs both concluding), and the real guard holds it (see Bounds) |
| `StopsOnLostLease` | mechanism | a write refused `:lease_lost` ends the run before its send (`handle_continue/2`'s `with`, `heal_run.ex:194-200`; `deliver/3`'s, `:428-435`); `FALSE`: the run goes on to send |
| `Adopts` | mechanism | `start_heal_run/2` adopts every live heal run under the `RunnerSupervisor` before it looks at its slot (`adopt_heal_runs/1`, `scheduler.ex:1239`, `:1246-1267`) |
| `OneSlot` | mechanism | the claim is made only while the slot holds no heal run (`map_size(state.heal_runs) < @max_heal_runs`, `scheduler.ex:1241`, `@max_heal_runs 1` at `:96`); `FALSE`: whatever the slot holds |
| `ReclaimsExpiredLease` | mechanism | the claim takes a diagnosing heal whose lease ran out (`OR (state = 'diagnosing' AND lease_until <= ?)`, `job_heals_sql.ex:1111`) |
| `RerunOnceHead` | mechanism | `rerun_once/1` asks only for a heal on its first conclusion, decided rerun, whose `rerun_at` the claimed row had unset (`heal_run.ex:603`); `FALSE`: for any heal that decided a rerun. It removes both of the head's tests at once, the first conclusion's and the stamp's, each enough alone for the verdict's run (see What holds), so check 06 cannot say which of them is needed, and neither is singly |
| `StampWithWatching` | mechanism | the concluding write stamps `rerun_at` in the `UPDATE` that moves the heal to watching (`next/2`, `job_heals_sql.ex:1202-1208`). No check rests on it: switched off, every rule still holds, since the head's test of the first conclusion is enough without it (see Bounds) |
| `RefusalOnlyFromWatching` | mechanism | a refused rerun moves the heal to waiting only while it is watching on its first conclusion (the `CASE` in `rerun_outcome/4`, `job_heals_sql.ex:1222-1225`); `FALSE`: whatever its state |
| `AnswerGuarded` | mechanism | the answer's write needs the heal still `@answerable` (`claimant/4`, `job_heals_sql.ex:684-693`; `answered/5`, `:789`); `FALSE`: written whatever the heal now is |
| `ApplyFencedOnDigest` | mechanism | an apply writes the job only while the job's digest equals the proposal's, compared by value (`HealDecision.job_version(job) != version` in `heal_job_write_fenced/5`, `repo.ex:9332-9336`) |
| `ExpiresWaiting` | mechanism | a heal waiting or watching seven days closes expired (`expire_waiting/2`, `job_heals_sql.ex:1278-1293`, from `init/1` and every reconcile tick) |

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

Four `holds` checks. `01_lease_and_slot` and `11_heal_ends` are the same
scene: a diagnosis that reruns or proposes, a heal run that can die, a
Scheduler that can restart alone, a claim that can land after the Scheduler
stopped waiting, sends that fail or lose their answer, a verdict and a good
run (49,322 states). `08_owner_answers` adds two answers on the card, an
owner edit and a write of the job outside the owner's path to a proposal
(815,954 states). `27_owner_answers_no_edit` is 08 without the owner edit
(268,207 states), so its fence check prints the other path.

| Rule | Claim it checks | Needs |
|---|---|---|
| `OneLiveHealRun` (01) | "one at a time in the engine" (`HealRun`); "A heal run that survived a Scheduler restart is adopted, not doubled" (`Scheduler`): no two heal runs of the heal live at once | `Adopts` (02: a Scheduler restart, the lease runs out under the run that lives on, and the new Scheduler claims again, 8 states); `OneSlot` (03: the lease runs out under a live run and a pass claims beside it, 7 states) |
| `ClosedRowStays` (01, 08, an action rule) | "every write the heal run makes after it holds that lease (`{:error, :lease_lost}` otherwise)" (`JobHealsSql`): a write under a lost lease changes nothing. In the engine the lease is lost to a close, so: a closed heal's row never changes again, but for its rerun outcome, which is written after the lease is let go, by design. Under the owner's answers the same row rule asks that no answer writes a closed heal | `TokenGuard` (04, on 01: a good run closes the heal between the claim and the run's first write; by id alone the run writes its decision and its message onto the closed row, 6 states); `AnswerGuarded` (29, on 08: an answer reads the proposal waiting, an owner edit supersedes it, and the answer is written onto the closed heal, 11 states) |
| `LostLeaseSendsNothing` (01) | the same claim's other half: the run whose write was refused for a lost lease stops, and sends nothing after it | `StopsOnLostLease` (05: the write refused, the run going on, and the message of the closed heal sent, 7 states) |
| `RerunAskedAtMostOnce` (01) | "a rerun's one run ... once per heal" (`HealRun`): the Scheduler is asked for a heal's rerun at most once | `RerunOnceHead` (06: a failure reopens the watching heal, and the run that tells the verdict asks again, 17 states) |
| `VerdictNeverWaits` (01) | "A heal the job's own run moved meanwhile stays where it is" (`JobHealsSql`, on the rerun's outcome): a heal on its verdict never waits on the owner, so its verdict is told | `RefusalOnlyFromWatching` (07: the rerun's refusal is recorded after a failure reopened the heal, and parks it waiting, 11 states) |
| `AnsweredOnce` (08) | "A waiting proposal on its first conclusion is answered once" (`JobHealsSql`) | `AnswerGuarded` (09: two answers both read the proposal waiting, and both land, 12 states) |
| `ApplyOnProposalVersion` (08, 27) | an apply "writes the job ... while the job is still that version, and otherwise closes it `superseded` and writes nothing to the job" (`JobHealsSql`): an apply never lands onto a version other than the proposal's, by the digest's value | `ApplyFencedOnDigest`, twice. 10, on 08, prints the owner's edit: the owner edits the job while the heal still diagnoses, which supersedes no proposal yet, and the apply writes the change onto the edited job (11 states). 28, on 27 (no owner edit), prints the other path: a write outside the owner's path clears `enabled` while the heal diagnoses, and the apply writes onto the moved job (11 states) |
| `StrandedIsClaimedAgain` (11, liveness) | "A heal run that dies leaves its lease to run out, and a later pass claims the heal again" (`HealRun`): a heal left diagnosing under a token no live run holds (a dead run, a claim whose run never started, a claim that landed after the Scheduler gave up) is claimed again or closed | `ReclaimsExpiredLease` (12) |
| `HealEventuallyCloses` (11, liveness) | "A heal waiting on the owner, or watching a job that never runs again ..., closes after the same seven days" (`JobHealsSql`): every heal that opens closes | `ExpiresWaiting` (13) |
| `EventuallyDone` (11, liveness) | the engine ends: every heal run gone and told to the Scheduler, no answer mid-write, the heal closed or never opened, for good | `ExpiresWaiting` (24) |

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
  off and the guard on, the row still stays (52,260 states); the send does
  not. A second claim under a live run does not happen while the slot and
  the adoption hold; behind them, the token comparison fences the old run's
  writes (see `TokenGuard`).
- **One ask per heal.** No test in `rerun_once/1` can guard the first
  conclusion: both read the row as the run claimed it, before any
  conclusion. There, one ask rests on one concluding write per conclusion:
  either one live run or the token guard is enough (each switched off alone,
  the rule holds; both off, two live runs both conclude and both ask). The
  verdict's run has two guards in the head, each enough alone: its test of
  the first conclusion, and the stamp, since `verdict/5` keeps `rerun_at` and
  a watching rerun heal is always stamped. A head that tests only the stamp
  holds check 01 with the stamp written and breaks it without (17 states); a
  head that tests only the first conclusion holds without the stamp. So
  neither guard is needed singly.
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
pops it (`scheduler.ex:327-337`), which the spec does not switch.
`EventuallyDone` covers both: it needs every run gone and told.

Witnesses: `16_witness_adopted_survivor` (a heal run outlives a Scheduler
restart and the new Scheduler adopts it, 6 states),
`17_witness_lease_out_under_live_run` (5), `18_witness_close_under_live_run`
(a good run closes the heal under its live run, 5),
`19_witness_retry_sends_closed` (a retried text send, which makes no guarded
step after its claim, lands for a heal a good run closed, 12),
`20_witness_stranded_reclaimed` (a claim that landed after the Scheduler gave
up is claimed again once its lease runs out, 5), `21_witness_verdict_concluded`
(a failure reopens the watching heal, and its run closes it still failing,
15), `22_witness_sent_twice` (the owner gets the same message twice, 11),
`23_witness_answer_meets_moved_heal` (an answer read the proposal waiting and
the heal moved before its write, 10), and
`26_witness_version_moves_under_answer` (an answer read the proposal on its
own version, then a write outside the owner's path cleared `enabled` while
the proposal still waits, so the claimant passes and only the digest can
refuse, 10).

A message sent twice is accepted by the code, and no check forbids it. A send
that lands and whose run dies before the mark, or whose answer is lost, is
sent again by the next claim's run (`HealRun`'s moduledoc), under the same
send key, `job_heal:<id>` for the first message and `job_heal:<id>:verdict`
for the verdict (`HealMessage.send_key/1`), which a channel that keys sends
answers as already sent.

## Findings

### HEAL-1: a heal run that dies between its concluding write and its rerun request leaves the heal watching for a rerun nothing asks for

- **Check:** `15_concluded_rerun_never_asked`, `ConcludedRerunIsAsked` (a
  proposed rule: a rerun whose concluding write landed, the heal watching on
  its first conclusion and decided rerun, is asked for, or what came of it is
  recorded). The rule reads the conclusion, not the stamp, and breaks the
  same way with `StampWithWatching` off. The check switches the expiry off
  so the printed lasso ends with the heal watching; with the expiry on it
  breaks the same way.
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
- **Holds without deaths:** with `HealRunsCanDie` `FALSE` the rule holds over
  the check's scene (24 states; 38 with the expiry on): every run that
  concludes a rerun goes on to ask.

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
     (`inbox/1`, `record/3`, `message/1`, `heal_run.ex:216-237`, `:384-389`,
     each through `write_if_held/4`, `job_heals_sql.ex:1263-1274`).
  6. `OkRunSettles`: a run of the job ends ok. Its settle
     (`JobHealsSql.settle/5`, `:407-411`, `settle_ok/6`, `:830-834`,
     `close_proven/4`, `:850-857`) finds the job's heal not closed
     (`open_for/2`, `query_open_for/2`, `:1051-1079`), proves it (a job's heal
     not about a tool, `proves?/2`, `:872-873`) and closes it healed
     (`close_ids/3`, `close_rows/6`, `:1083-1101`), clearing its token.
     Nothing in that transaction reads the lease.
  7. `Send`: `deliver/3` (`heal_run.ex:427-436`) sends the text
     (`outgoing/3`, `:454`; `send_once/3`, `:512-527`), after one read of the
     job for its name (`job_name/1`, `:531-544`). Nothing between the
     message's write and the send reads the heal. The owner gets the failure
     message of a job that has just run cleanly. The concluding write then
     finds no row under the token (`:lease_lost`), and the run logs that "a
     later pass may send it again", which none will: the heal is closed.
- **Where else:** every send has the window, from its run's last guarded step
  to the channel's acceptance. A retried text makes no guarded step after its
  claim at all (`19_witness_retry_sends_closed`: the stored inbox, decision
  and message, then the send). A card's last guarded step is its bind
  (`bind_card/5`), just before its send. In the app the row and then the card
  are two sends, with the window between them too.
- **What closes it in the engine:** only an ok run's settle, of the closers
  that can meet a send. With no ok run (`MaxOkRuns = 0`) the rule holds over
  the same scene (30,038 states): the expiry and the owner's answers close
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

- **Checks:** two, both with `UnsentEndsRecur` on.
  - `25_unsent_heal_claimed_forever`, `HealIsTold` (a proposed rule: every
    heal is told, each of its messages delivered or dead-lettered, unless a
    clean run healed it first). This is the check that pins the finding.
  - `30_unsent_heal_never_closes`, `HealEventuallyCloses`.
  With `UnsentEndsRecur` off both rules hold over the same scene, and
  `HealIsTold` also holds over check 11's (49,322 states).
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

## Done

Every heal run has ended and been told to the Scheduler, no answer is
mid-write, and the heal is closed or was never opened (`EventuallyDone`
checks that this is where every behaviour ends). The Scheduler's reconcile
tick is always armed, so its pass (`SchedClaim`) is a next step in every
state and deadlock checking finds nothing: a wedge shows as a broken
liveness rule (`StrandedIsClaimedAgain`, `HealEventuallyCloses`,
`EventuallyDone`), as checks 12, 13 and 24 show.

Fairness is on the heal run's own steps, the Scheduler's callbacks, its
timers (the reconcile tick that claims and expires) and the clock reaching a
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
edit.

Each `holds` check was run by hand with one more of each entity, one at a
time, and held each time:

| Check | +1 failed run | +1 attempt | +1 crash of each kind | other |
|---|---|---|---|---|
| 01 | 83,031 | 80,020 | 264,739 | |
| 08 | 1,317,812 (33 s) | 1,369,548 (39 s) | 2,744,340 (1 min 12 s) | +1 answer: 6,386,108 (2 min 58 s); +1 edit: 1,490,132 (39 s) |
| 27 | 435,595 (10 s) | 450,410 (10 s) | 907,038 (22 s) | +1 answer: 1,957,261 (47 s) |
| 11 | 83,031 (38 s) | 80,020 (30 s) | 264,739 (2 min 4 s) | |

A second ok run and a fifth token change nothing: the first ok run closes the
heal, and a claim never needs more than the tokens live runs hold.

Other hand runs, over check 01's scene unless named:
- `StampWithWatching` `FALSE`: all of check 01's rules hold (49,322 states),
  check 11's three hold (49,322), and check 08's two hold with both
  decisions (2,954,936).
- The head of `rerun_once/1` with one test: the stamp's alone holds check 01
  with the stamp written (49,322) and breaks `RerunAskedAtMostOnce` without
  it (17 states); the first conclusion's alone holds without the stamp
  (49,322).
- `TokenGuard`: the state conjunct alone holds check 01 (49,322), and with
  `Adopts` `FALSE` breaks `RerunAskedAtMostOnce` (19 states); the token
  conjunct alone holds check 01 (49,322) and, with `Adopts` `FALSE`, holds
  (342,648). The whole guard off alone holds `RerunAskedAtMostOnce` (54,202);
  `Adopts` off alone holds it and `LostLeaseSendsNothing` (342,648); both off
  break it in 15 states.
- `StopsOnLostLease` `FALSE`: `ClosedRowStays` holds (52,260).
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
  writes then find no row, `:lease_lost`) and the migrations.
- A provider's or a plugin's heal, and a run that ended ok without working
  (`tool_never_succeeded`, proven only by its tool): this is a job's heal of a
  kind a model can help with.
- A check that stops the rerun before the Scheduler is asked
  (`check_run_now/2`): folded into the answer `refused`, so the spec counts an
  ask that was not made, which only makes `RerunAskedAtMostOnce` harder to
  hold.
- The daemon's crash as one event: it is a heal run's death and a Scheduler
  crash, each of which the spec has; the row survives.
- The several guarded writes before a send are one step (`Prepare`): a write
  refused there ends the run wherever it falls, and a run that dies or ends
  unsent between two of them leaves what the next claim's run redoes from the
  row.
