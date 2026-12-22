# TLA+ specs

Hand-written specs of the parts of Fermix where several processes act on the
same state: the turn queue, scheduled deliveries, token refresh and so on. A
spec lists the processes, the steps each can take and the rules that must
always hold. TLC, the TLA+ model checker, then tries every order those steps
can happen in, within small bounds such as two messages or two profiles. For
each rule it either finds no way to break it or prints the shortest sequence
of steps that does.

The specs catch timing bugs that unit tests rarely hit: a result fired twice, a
message never delivered, or work that keeps running after `/stop`. They do not
test LLM behaviour or single-call rules; ExUnit covers those.

## Requirements

- Java 11 or newer on `PATH`. On macOS, `brew install openjdk`; the
  `/usr/bin/java` stub alone is not enough.
- `uv`, as for `benchmark/`.
- On first run, the runner downloads the pinned TLA+ tools (v1.7.4) to
  `~/.cache/fermix/` (or `$XDG_CACHE_HOME/fermix/`). It checks their sha256 on
  every run and refuses a mismatch. Nothing is vendored.

## Run

```sh
make -C tla check                       # every spec, reusing saved passes
make -C tla check SPECS="turn_queue"    # one or more specs by name
make -C tla check-fresh                 # every check in TLC, ignoring saved passes
make -C tla report                      # run in TLC, then write tla/out/report.md for fixing findings
make -C tla list                        # every check, its expectation, stale specs (no Java)
make -C tla repin SPECS="turn_queue"    # after committing and re-reading a stale spec (see below)
make -C tla tests                       # the runner's own tests
```

`tla/bin/check.py` takes the same arguments directly. Each check runs in
under a minute. The exit status is 0 when everything is ok and nothing is stale, and 1
otherwise.

`make -C tla check` saves each passing verdict under
`~/.cache/fermix/tla-verdicts/` and reuses it while the pinned tools, the runner,
the spec and the check's config are unchanged. Editing a spec reruns its checks;
editing a config reruns that check. A re-pin reruns nothing, because `SOURCE`
lines are not part of what TLC explores, and staleness is still computed on every
run. Only a passing result is saved. The `tla-nightly` workflow runs
`check-fresh` on `dev` and opens an issue when it fails.

## Reading the results

Every check declares what TLC should find, and the runner compares.

| Expectation | Meaning | `ok` when |
|---|---|---|
| `holds` | A rule Fermix relies on | TLC finds no way to break it |
| `needs <Mechanism>` | The same setup as a `holds` check, with one mechanism of the real code switched off | TLC breaks the rule, which proves the pass depends on that mechanism |
| `violated <ID>` | A known finding, described in the spec's README | TLC breaks exactly that rule. For a safety rule, the shortest counterexample also has exactly the recorded length. |
| `reachable` | A witness: a risky situation the spec explores | TLC reaches it |

Every rule a `holds` check proves must have a `needs` check. This rule is
enforced, so no pass can be empty.

`FAIL` means the result no longer matches:
- **Expected to hold, but TLC broke it:** either a new bug, or a spec that no
  longer matches the code. Read the counterexample.
- **`<ID>` now holds:** either the finding was fixed (see below), or the spec
  changed so the bug can no longer happen.
- **`<ID>` now has an N-state counterexample:** a different path now breaks the
  rule. Walk the new path through the code before updating `len=`. Only safety
  rules (invariants) pin a length. TLC finds their shortest counterexample, but
  not the shortest one for a liveness rule.
- **Holds without `<Mechanism>`:** the pass no longer depends on that
  mechanism, so the spec or the check has drifted.
- **Witness unreachable:** the spec stopped exploring a scenario.
- **Deadlock:** a state where nothing can happen and the spec's `Done` does
  not hold. This is a wedge in the code, or a step missing from the spec.
- **TLC error, parse error, timeout, or the wrong rule broken:** the spec itself
  is wrong.

Full TLC output for every check is written to `tla/out/<spec>/<check>.txt`
(gitignored). A counterexample is a numbered list of states. Read it top to
bottom: each state names the step that produced it (for example `<Stop line
…>`) and shows every variable.

## The report: fixing a finding

`make -C tla report` runs the checks and then writes `tla/out/report.md`, with
the same content as JSON in `tla/out/report.json`. For every finding it gives:
- the finding's write-up from the spec's README;
- the counterexample as numbered steps. Each step names the spec action, the
  Elixir function and `path:line` that action mirrors, and only the variables
  that step changed.

Unexpected results (`FAIL`) get the same treatment. The report opens with how
to use it. In short:
1. A counterexample is a path through the spec, not a recording of the daemon,
   so walk it through the cited code first.
2. Reproduce it as a failing ExUnit test.
3. Change the spec to the fixed design and check that only that finding
   flips.
4. Then write the code.

The runner refuses a `violated <ID>` check whose ID has no `### <ID>:` section
in the spec's README, so no counterexample ever arrives without its
explanation.

## When you change a feature

A spec does not read the code; it describes it. Each spec pins the code it
describes by content hash:
- A whole file: `\* SOURCE: <path> @ <hash>`.
- For a large shared file, only the functions and module attributes the spec
  relies on: `\* SOURCE: <path>#claim_due_job,@schema_sql @ <hash>`. This
  covers every clause of each function and the full text of each attribute,
  heredocs included.

When the pinned code changes, every run reports the spec as **STALE** and exits
1. Update the spec only after the change is committed:

1. Open the spec's `.tla` file. Every step has a comment naming the function
   and `path:line` it mirrors. Re-read those against your change: each step
   should still do the same thing, in the same order and in the same process.
2. If behaviour changed, update the spec's steps, comments and line numbers.
3. Run `make -C tla repin SPECS=<spec>` to record that the spec matches the
   committed code. Re-pinning refuses a `SOURCE` file with uncommitted changes,
   so a pin always names code that exists in history.
4. Run `make -C tla check SPECS=<spec>`. A `FAIL` after an honest update is the
   point of the exercise: the change broke a rule, or fixed a finding.

Name every function whose behaviour the spec encodes, including the helpers
it calls. A function pin does not see changes anywhere else in the file. A
comment-only edit to pinned code also marks the spec stale. The re-read then takes a minute,
and that is the cost of knowing each result describes the code as it is. If
you move or rename a `SOURCE` file, the runner refuses to run the spec until
you fix the path.

### When you fix a finding

1. Update the spec to match the fixed code, then re-pin it.
2. The finding's check now fails with "`<ID>` now holds". Change its header to
   `EXPECT: holds` and add a `needs` check for whatever mechanism the fix
   introduced.
3. Mark the finding fixed in the spec's README, with the commit.

## Anatomy of a spec

```
tla/specs/<name>/
  <Name>.tla             the spec
  checks/NN_<what>.cfg   one check each
  README.md              scope, switches, what holds, findings
```

- **The `.tla` header** pins every `\* SOURCE:` file and says what is
  deliberately left out.
- **Environment switches** (`UsersCanStop`, `TasksCanCrash`, …) turn on failures
  the environment can inject. **Mechanism switches** (`OneClaimant`, …) name
  what the code does about them, with `path:line`; `TRUE` is the real code.
  Every check sets every switch, so each verdict reads "holds when these things
  can happen, because of these mechanisms".
- **Steps.** Each action is one indivisible step of the real code and names the
  function and `path:line` it mirrors. A step is one of:
  - one GenServer callback;
  - one `Memory.Repo` call (every SQLite access goes through that one process);
  - one file write;
  - one side effect at a provider or platform.

  A read-modify-write done as two calls is two steps. Each variable belongs to
  one process, and a step only reads what its process can see.
- **Properties** quote the code or doc claim they check. A rule Fermix does not
  claim is labelled a proposed rule.
- **`Done`** is the legitimate end state. Deadlock checking is always on, and
  the runner refuses `CHECK_DEADLOCK FALSE`, so any other stuck state is
  reported.
- **Witnesses** are named `Witness_<Scenario>` and defined as "the scenario
  never happens". TLC breaking one proves the scenario is reachable.

Each `.cfg` starts with two header lines, which TLC reads as comments:

```
\* EXPECT: holds | violated <ID> [len=<N>] | mechanism <Switch> covers <holds-check> | reachable
\* CHECKS: one plain sentence
```

A `needs` (mechanism) check sets its switch to `FALSE`. Every other constant
must equal the `holds` check it covers, and the runner checks this.

`violated` checks:
- An invariant violation pins `len=<N>`.
- A temporal-property violation does not pin a length.
- Every run is reproducible: TLC runs with one worker, a fixed fingerprint and
  its own temporary directory.

### Adding a spec

1. Copy the shape of `turn_queue`.
2. Pin the sources with `make -C tla repin SPECS=<name>`.
3. Give every rule in a `holds` check a `needs` check.
4. Walk every violation through the real code before recording it as a
   finding.
5. Keep bounds small, two or three of each thing, and every check under a
   minute. Run each `holds` check once by hand with one more of each entity,
   and note the result in the spec's README.
6. Use fairness only on steps Fermix itself drives, such as a process's next
   callback or its own timer. Never use it on users, providers, platforms or
   crashes.

## Specs

| Spec | Covers |
|---|---|
| [turn_queue](specs/turn_queue/README.md) | One conversation's turn queue: FIFO, `/stop`, crashes, Queue restarts, and how each turn's result reaches ACP, mobile and voice |
| [job_runs](specs/job_runs/README.md) | Scheduled jobs: the atomic claim and settle, reconciliation, owner pause/resume/edit and run now, a watcher's follow-up runs from its triggers, and delivery |
| [token_refresh](specs/token_refresh/README.md) | OAuth refresh across per-profile managers, the CLI and `auth.json`: rotation, reuse and logout |
| [harness_delivery](specs/harness_delivery/README.md) | Coding-run outcomes: one terminal write, the inline hand-off versus the delivery worker, and continuations |
| [reminder_delivery](specs/reminder_delivery/README.md) | Reminders: the single claimer, attempt cap, boot sweep, validity window and duplicate sends |
| [cue_inbox](specs/cue_inbox/README.md) | Cues (M60): accept and route, one filter call per watcher with its fenced settle, boot reset and orphan reclaim, the cue claim and its settles by the runner and the scheduler, subject order over undecided items, cue runs never taking the last slot, no retry after an action, a proposal run at most once, and a task-less watcher's item settled at its pass |
| [computer_history](specs/computer_history/README.md) | The capture buffer against pause, `/history off` and purge: M32 invariant 12 |
| [realtime_session](specs/realtime_session/README.md) | One voice call: how a tool result reaches the next spoken response, keeping one upstream OpenAI socket across drops and reconnects, and ending the call when OpenAI refuses to configure one |
| [companion_session](specs/companion_session/README.md) | The companion chat socket: two clients sharing one conversation. Dedupe, the outbox and seq cursor, pages cut to their byte budget and live rows, cancel by name and before the hand-off, each request settled once whether or not it became a turn, a failed settlement included, turn endings, and approval cards kept across drops and dropped once they end |
| [browser_host](specs/browser_host/README.md) | Design spec: browser tasks on the person's Mac through the app. Deciding host or Chrome once at a task's start, the hidden launch and its deadline, tab ownership and release, caps, idle, and the quit handshake |
| [mobile_code_push](specs/mobile_code_push/README.md) | Code inbox recovery, presentation, retry budget, pairing replacement, and corrected outcomes |
| [mobile_push](specs/mobile_push/README.md) | Design spec, now the code's (M51 §10, NOTIFY_ON_ACKNOWLEDGEMENT draft 2): how a reply reaches the owner's phones as a notification. The decision in two steps from the acked cursor and the read frontier, retries, the push cursor and the boot step, and the phone's notified set, across frozen sockets, lost answers and a daemon crash |
| [open_loop_lifecycle](specs/open_loop_lifecycle/README.md) | One open loop (M78, M83) in either timing (something to do by a date, something waited on or gone through) and either reach (conversation only, or also a message): the due scan, a conversation window's lapse to the next slot, rung 1 raises and the rung 2 claim, the check-in run with the owner's answer, a moved date and a reach change racing it, the daily budget, a crash and the boot sweep, and expiry |
| [native_host](specs/native_host/README.md) | This Mac's own services through the app (M76 D10): a due reminder posting on the attached app, or opening it once under one deadline and a cooldown, two reminders at once included, and the app's quit, refused requests behind it and its answer |
| [home_move](specs/home_move/README.md) | Moving a home to another host (M75 §7.2): the source's worker, the candidate's staging and activation, and the rail between them, across lost and late messages, late offers from abandoned rails, crashes and failed transfers. At most one primary, a source that retires only for a staged candidate, and an ending written only by the engine that came back after its restart |
| [always_on_act](specs/always_on_act/README.md) | Always On's steps through one `home.act`, with Restore here on a linked desktop: two surfaces pressing at once under the serializer and the key rule, its request kept before its job and taken back by a refused start, and the job's ending taking it back however the run ended while the job still counts running. One job at a time, a request that stands only beside its job, and a running restore that keeps its request |
| [home_return](specs/home_return/README.md) | Always On's Move back: the home back from its server to the computer it left, received in that computer's device engine. The server's move worker, the Mac's candidate and its activation (steps a to g, one durable write each), Move back, Move now with its start written ahead, Cancel, and Restore here, offered only where nothing answers, with its request beside its job once the owner deleted or stopped the server and its ending settling what a stopped job left, across lost messages, crashes on both sides, a failed staging or marker, a job stopped from outside and a network that fails. One primary, a boot never refused for the marker, the retired copy never served, a screen that always offers a way out while the server answers, and Restore here after any stop; findings HR-1 to HR-3 fixed |
| [computer_invoke](specs/computer_invoke/README.md) | What the server asks of a computer (M97 §6.1 to §6.3): a request admitted, journaled before it runs and answered, across a session that drops, a computer that stops, answers that leave memory, the master switch going off and a newer copy of the home. An effect happens at most once, whatever acted is in the journal, an older copy is never admitted, the switch off wins, a request that waited included and a browser request its turn's held process took (INVOKE-1, fixed), a computer that said it has no record of a request never runs it, a refusal says whether the work ran (stopped here only for a run that started, M102 N7), and every call ends; what waited is answered when Admission restarts; finding INVOKE-2 fixed: a restart on the computer tells the server, whose waiting callers ask again, so a long-lived request that restart lost is never left unanswered while the session stays up |
| [history_submit](specs/history_submit/README.md) | Computer history from every computer (M97 §8.1, §8.5): a computer's sittings sent to the home with the mark of what it applied, the home's refusal and its recheck in the note's write, a purge from chat for one computer or all, delivery to a computer that was away with its fences before its mark, a Mac that is its own home applying every interval it owes before its mark moves, and a home restored from a backup, its store's ids starting again, under which a mark from the store before counts for nothing. A purged window never gains a note in either order, on a computer or on that Mac, across a restore too, and every event a computer holds is noted in the end; findings HS-1 to HS-3 fixed; finding HS-4 fixed: each restore gives the home's store a new identity, so a mark from an earlier restore of the same backup never steps over a new purge; finding HS-5 fixed: the D27 upgrade switches a linked computer's recorder off where its old history switch was off, so history the server never took stays out of its reach |
| [engine_boot](specs/engine_boot/README.md) | One engine per home: two processes boot a tree on one home, in any order, as daemons or as commands that boot the tree beside one. The daemon lock taken before the home is read, written or swept, a command's tree ending before the first rail, and no other child of it sweeping, before that end or in a source run's channels application, so no boot settles a row a running engine's worker holds, a refused boot leaves the home unwritten, and a serving engine finds no claim but its own; the assumption every rail's boot sweep rests on. Finding BOOT-1, fixed: a command that boots the tree (`fermix memory`, a supervised `fermix setup`) swept the running engine's job runs, reminders, coding runs and meetings. Findings BOOT-2 and BOOT-3, fixed: a command's tree swept the plugin store's token files and started every MCP server a second time, and a source run started the channels application's transports and its call-row sweep beside the daemon |
| [conversation_store](specs/conversation_store/README.md) | One conversation's history behind `ConversationStore`'s cache and its history writer: the writer, a process of its own that starts before the Repo and the store and outlives both, holding the conversation's queue of durable steps and running them one at a time, each in a task that ends with it; the cold load as a step in that queue, behind every write an earlier store queued, which reads every chat row of the conversation, puts a summary first and takes the stored checkpoint for a history its summary leads; the requests the store parks behind a load and serves in the order they came, the store asking the Repo nothing and handing every write to the writer whether its Repo runs or not; a write that fails for good, which makes the store forget the conversation and move its version on; the version a compaction's replace carries and the store it names, the latest checkpoint the store keeps and hands a compaction as its prior, the Repo's arrival order and a task's retry window, compactions one after another, each keeping the newest turns and its checkpoint committing in its replace, a request's passes among them; and three deaths: the store's, the Repo's, which the store answers past until the tree stops it, and the writer's with both. Once the writes drain, the rows are the cache and what the calls the store took describe across a store's death and across the Repo's, whose return its steps wait for, what the store took after the Repo died included (the Repo's death, the store's stop and the Repo's return are three steps, and the rule rests on the wait and on the store handing every write over); where the Repo is still away when that wait is spent the writes fail for good, and the rows are still the cache; memory and the rows agree across the writer's death and after a write that fails for good, and a clear whose delete failed shows as undone; a Repo past its bound ends no store; a cleared conversation stays cleared and keeps no checkpoint from before the clear, a checkpoint row an earlier build left behind a clear is no compaction's prior, a stale replace, one from another start of the store, or one an earlier store queued erases no later append, a replace deletes no checkpoint row and only what it read, every turn stays in the history or in its summary, the rows begin with the summary, a load puts the summary first, and what the stored checkpoint covers stays in the summary or the prior across a load. Finding STORE-8, fixed: a compaction after a cold load of the newest 1,000 rows deleted the older ones it never read (every load now reads the whole conversation, and a backlog larger than one summary call takes is compacted in passes, each a compaction on the one before). Findings STORE-1 to STORE-5, fixed: a dying store lost its queued writes; an insert, delete or replace it had running landed after the new store had read or written; a delete that failed was followed by the writes behind it, so the cleared conversation came back silently at the next restart; a Repo busy past 5 s exited the store from its own callback; and a failed write left the cache ahead of the database (the queue now lives in the history writer, a step waits for a Repo that is not running, a load waits behind the writes before it, the writer's tasks end with it, the store asks the Repo nothing, and a write that fails for good drops its conversation from memory). Findings STORE-6, STORE-7 and STORE-9, fixed: versions restarted at 0, so a compaction from before a restart passed the version check (a version now names the store's start); a compaction that read before `/new` wrote its checkpoint after it (the checkpoint now commits in the replace's transaction, the prior comes with the snapshot, and a load takes a stored checkpoint only when its summary leads it); and a compaction could keep a turn older than one it summarized, so the summary reloaded behind it and the Anthropic adapter refused the conversation (the split now keeps a suffix, and a load puts the summary first) |
| [job_heal](specs/job_heal/README.md) | One scheduled job's heal (M106 Auto Heal), beside `job_runs`, whose settle it takes as input and whose "run now" it hands a rerun: the Scheduler's one heal slot, its claim under a lease and its adoption of a heal run that outlived its restart, the heal run's guarded writes, its read of the heal before each send, the send and the mark of delivery, the one line that follows a message a good run overtook, an attempt that did not deliver counted to the cap that dead-letters it, by the heal run or, for a heal run that ended abnormally, by the Scheduler at its DOWN, the rerun and what came of it, the Scheduler's recovery of a concluded rerun whose outcome was never recorded, waiting and watching, a later run's verdict, the owner's answer on the card, writes of the job outside the owner's path, and expiry. One live heal run, a closed heal's row left as it was and a run whose lease was lost, by a refused write or by its read before a send, sending nothing after it, a failure message a good run overtook followed by that line unless its one send fails or its run dies first, and one such line per heal, a heal's rerun requests starting one run at most and none the recovery asks for past the run freshness window, a verdict never left waiting, one answer per proposal and none onto a version other than the proposal's, a heal left diagnosing claimed again, a concluded rerun asked for, every heal told, and every heal closed; findings HEAL-1 fixed (a heal run that died after its concluding write and before its rerun request left the heal watching for a rerun nothing asked for: the Scheduler now asks from the record, leaving a live heal run's heal alone, recording a run created since the stamp instead of a second, and asking for none once the stamp is older than the run freshness window), HEAL-3 fixed (a heal whose runs kept ending before their send was claimed again every lease, without end: such an end now counts as an attempt, whether a step returned an error or the run raised, exited or was killed, and the cap dead-letters it), and HEAL-2 fixed as far as a fix can go (a heal a good run closed after its run's last guarded write still sent its failure message: the run now reads the heal before each send and sends nothing for a closed one, and since a close can still land between that read and the channel taking the message, a message so overtaken is followed by one line that the job has since run without an error) |
| [phone_call](specs/phone_call/README.md) | One outbound phone call (M94) on the carrier profile admission selects (GPT-Live through the owner's Telnyx connection; Grok's, selected by nothing, is not modelled), from admission to its settled row, and its report: the admission's one transaction with its lookup and unique index for a request sent again, the dispatch claim, the one create within its own timeouts and the worker's watchdog and a create OpenAI places after its worker stopped waiting, the session record with the carrier's call id, the end by the call's own causes or the voice's finish, each hang-up counted before it is sent and another after one that did not end the call (the worker's inside its window, the Manager's on its timer, three in all whoever sends them), the drain, the end report, a lost worker settled by what its row proves, the Manager's cleanup hang-up through the row's transport while the row counts fewer than the cap, each refused terminal write retried on its own timer, boot reconciliation behind `:rest_for_one`, the owner's stop and its release, which for a call whose placement is unknown waits until the create window from the claim has passed, and the report's send and mark, with the marks the delivery worker holds when the store refuses them. One create per request and the repeat answered with its call, no two calls live at OpenAI (the owner's release included), a call OpenAI may have holds the slot, no end shown confirmed that is not, no session id on a settled row (the session record's guard names no status; `:rest_for_one` keeps a settled row from meeting it), every call settles while the store answers, a dialed call counts toward the day, at most the cap's hang-ups per session, each counted first and one awaited at a time, and one closer per call whatever the Manager's writes meet, and a report sent at most three times by one run of the delivery worker, every copy after the first saying it is a repeat, whatever the store answers its marks (a worker that starts again while the marks are still refused sends it again). Findings CALL-1 to CALL-4, fixed: a dialed call whose session id the store refused is counted toward the day (`closure_unconfirmed` counts); a report whose mark the store refuses is sent a bounded number of times, each copy after the first a repeat (the terminal write counts the hand-off's attempt, and the delivery worker holds the refused mark); the owner's release of a call whose placement is unknown waits out the create window from the dispatch claim, and a call that was placed is released at once; and a call is closed once, as the write that settled its row, so a retried terminal write runs no second closer, hand-off or cleanup hang-up. The owner's decision of 30 November 2026 (a hang-up that may not have ended the call is sent again, a fixed few times, each counted first) replaced the rule of one hang-up per session |
| [coding_capacity](specs/coding_capacity/README.md) | Code slots on one computer: starts racing for the last slot, a session kept loaded and idle after a quiet completed turn and reused by the next Send, displacement of the longest-idle session through releasing, an unload confirmed only against the same lease and worker generation, a worker that dies mid-release or mid-turn while its process groups may outlive it (a fenced row keeps its slot), the owner's Stop, revoke and sign-out. Counted reservations never exceed the limit, a running or waiting session is never displaced, every live CLI stays counted (a late or older-generation exit frees no reassigned slot), and every idle session is reused or unloaded |

## Learning TLA+

- Read `specs/turn_queue/TurnQueue.tla` beside
  `apps/fermix_channels/lib/fermix_channels/gateway/queue.ex`. Each step
  names the function it mirrors.
- [Learn TLA+](https://learntla.com): a practical, programmer-oriented guide.
- [Leslie Lamport's video course](https://lamport.azurewebsites.net/video/videos.html).
- The TLA+ extension for VS Code runs TLC inside the editor and can step
  through a counterexample.
