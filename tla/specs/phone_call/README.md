# phone_call: one outbound call, from admission to its settled row

Models one outbound phone call (M94) from the moment the Manager admits it to
the moment its ledger row is settled, and the report that tells the owner how
it went. Four owners each see their own phase of the same call:

- the **ledger row** (`phone_calls`, behind the single `Memory.Repo` writer):
  its status, whether the dispatch claim, the provider's session id and its
  closure are recorded, the hang-ups it counts, whether its slot is released
  or expired;
- the call's **temporary worker** (`PhoneCalls.Call`) and its tasks:
  dispatching, creating, recording the session, live, counting a hang-up,
  hanging up, waiting to try again, draining, finalizing, and whether its
  window for a further try has passed;
- the **Manager** (`PhoneCalls.Manager`): which calls it tracks and which of
  those it already closed, its mailbox of end reports and DOWNs, the retry
  timers of the terminal writes that failed and the record it keeps per call
  of them (the write that may have landed, and whether it wants a cleanup),
  its cleanup tasks before and after their request left, the try each
  cleanup is on and the timer of its next, the closer it runs, and whether it
  has reconciled since it started;
- the **far side**: OpenAI's session for the call (none, live, closed), a
  create on its way there, the hang-up requests that reached it and that it has
  not acted on yet, and whether the create window has passed.

The scene: one call slot, two requests (each a request id and a brief), one of
them sent twice, the create and the hang-ups that reach OpenAI, and a create
that OpenAI places after its worker stopped waiting for the answer. Workers die
at any step, before and after each request that reaches OpenAI; the Manager dies
and restarts; the store refuses a write (an error, nothing written) or does not
answer it (a timeout, written all the same) wherever the code handles either;
an answer OpenAI sent is lost; OpenAI refuses a hang-up, or its answer is
lost, or it never leaves; a task hangs past its own request bounds; the call's
connection drops; the owner stops a call or confirms that an unresolved one
ended.

What it is about:
- every write of the row and which are guarded on the row's state. The
  dispatch claim moves only an `admitted` row; a terminal write only a
  non-terminal one; the closure only a live one; the slot release only an
  uncertain one. The session record checks only that the row has no session id
  and is past `admitted`, and the hang-up count and the report's mark check
  nothing about the call's progress;
- that an uncertain end (`dispatch_unknown`, `closure_unconfirmed`) is never
  shown as a confirmed one (`ended`, `failed`), and keeps the slot while OpenAI
  may still have the call, the owner's release included;
- the Manager's terminal writes, each failed one retried on its own timer, and
  how a call is closed once, as the write that settled its row, whichever
  write's answer shows it;
- the hang-ups a session gets (at most `Limits.max_hangup_requests/0`, each
  counted before it is sent and one awaited at a time, whoever sends them),
  and the states in which OpenAI keeps a call that nothing will hang up;
- the day's attempts;
- the report's send and its mark, and what a mark the store refuses does.

### What it assumes

- **One engine per home.** `engine_boot` proves it: only the home's daemon
  starts the phone-call subtree, and it takes the daemon lock first. So the
  Manager's reconciliation is modelled only for a row whose worker is gone, and
  there is no second Manager.
- **The Repo runs requests in arrival order**, and one whose caller timed out
  still runs before anything that caller sends next (`Memory.Repo` `call/2`;
  among the call's writes only the admission is `skip_when_late`,
  `Ledger.admit/3`). So a write that timed out is written in the step that timed
  out, the caller hearing an error, and each Repo call is atomic with respect to
  its caller's death: a dead worker's requests all run before the Manager's read
  of its row. The Manager's CALL-4 fix rests on the same order: the first of a
  call's writes to time out, none answered as landed before it, is the one
  that settled the row if any did. It rests on one thing more, which the
  model takes as given: a write that timed out against an open row lands when
  the Repo reaches it. One the store itself then refuses (SQLite's
  `busy_timeout` is the Repo call's own 5 s, so a write held behind another
  connection's lock for that long ends both ways at once) did not land, and
  nothing tells the Manager so (see Not modelled).
- **No session starts after the create window**, the dispatch claim plus
  `Limits.max_create_wait_ms/0` (90 s), which `Limits` calls "the latest a
  provider session can start after the dispatch claim". This is Fermix's own
  wait: `Limits.create_response_wait_ms/0` says the vendor's own initialization
  timeout "is undocumented in length". `CreateWindowPasses` (or the worker's
  watchdog, which fires at that moment) drops a create still in flight, and
  the owner's release of a call whose placement is unknown waits for it
  (CALL-3's fix). A call that was placed has no create outstanding, and its
  release never waits.
- **One carrier profile**, `telnyx_credential_v1`: GPT-Live dialing out
  through the owner's Telnyx connection, the default (`carrier_profile.ex:30`).
  It is the one `Config.profile/1` returns for a section that never chose an
  engine or chose `openai_live` (`config.ex:103-111`), and so the one
  admission stamps on that section's rows; its transport is
  `OpenAILive.Transport`. Every bound and step below is that profile's.
  `CarrierProfile` also certifies Grok's (`telnyx_credential_grok_v1`), which
  a section whose `engine` is `xai_realtime` selects, and whose rows this
  spec does not model (see Not modelled). The four fixes are written once,
  against the seam both engines share, with no branch by engine.
- **An uncertain slot expires only once its worker and the Manager's cleanup
  tasks are gone, and by then OpenAI has ended the call.** `slot_expires_at` is
  the dispatch claim plus `Limits.slot_hold_ms/1` of the row's profile: the
  create window and the profile's own ringing and connected limits
  (`provider_ringing_limit_ms` and `provider_connected_limit_ms` in
  `CarrierProfile`, 3 min and 2 h for GPT-Live). A worker lives
  minutes at most. `SlotExpires` closes a live session and drops any request
  OpenAI has not acted on, which is the claim `Limits` makes about OpenAI.
- **A task's requests have their own bounds.** `Net.HttpClient.request_once/3`
  waits at most Finch's default 5 s for a pooled connection (`{:not_sent, _}`,
  `http_client.ex:126-129`), connects under Mint's own timeout, then waits the
  request's `receive_timeout` (`{:unknown, _}`: 60 s for a create, 15 s for a
  hang-up, `openai_live.ex:316`, `329`, `limits.ex:394`, `399`). The create
  watchdog's 90 s is longer than a create's 65 s of checkout and receive, and
  the hang-up watchdog's 30 s (`Limits.hangup_wait_ms/0`, `limits.ex:170-176`)
  longer than a hang-up's 20 s, but a slow connect can carry either request
  past its watchdog, so either can fire first with nothing hung.
  `TasksHang` lets a task still be running when its watchdog fires, for
  either. With it off, a task's steps are fair and the watchdogs never fire;
  every check sets it `TRUE`.
- **The worker's window is time, which the model does not keep.** A further
  hang-up try is armed only while `Limits.cleanup_window_ms/0` (30 s) from
  the first try has not passed (`resend_in_window?/1`, `call.ex:1156-1162`),
  read at each try's answer. The model lets the window pass at the start of a
  further try (`WWindowPasses`), the moment the next answer is first read
  against it, and never before the first answer: that leaves out only tries
  the code would not make, so no request is missing from what the model
  explores. A hang-up whose own wait ran out (`WHangupWatchdog`, 30 s) has
  spent the window, which runs from the first try and is no longer, so no
  try follows it. The engine's stop, where every hang-up request of the
  call shares one shorter wait, is not modelled (see Not modelled). The
  window passes with strong
  fairness, as the clock: a store that refused every count would otherwise
  keep the worker trying for ever, which the code's window ends.
- **The owner confirms an end only when the Telnyx portal shows no call in
  progress** for it. The model's owner never confirms a call the portal shows
  live. The carrier's one-channel limit, which the setup asks the owner to set
  and which `Management.PhoneCalls.confirm_ended/2` names as the bound on a
  wrong confirmation, is not modelled.
- **The report's hand-off ends inside its lease** (`Limits.handoff_lease_ms/0`,
  120 s, against at most 85 s of hand-off). The report checks also assume the
  terminal write is answered and the subtree does not restart: a restart ends
  the delivery worker, and the marks it holds with it (see Bounds).
  `harness_delivery` models the same lease lapsing.

The modules it describes:
- `PhoneCalls.Manager`: admission (`admit/2`, `admit_row/2`,
  `start_admitted/3`, a `:temporary` child spec it builds itself), every
  terminal write (`write_terminal/4`, `scheduled_write/4`, `run_terminal/3`,
  `after_terminal/3`, `already_terminal/3`, `landed_late/3`, `write_failed/5`,
  `note_failure/4`, `maybe_landed/2`, `row_open/2`, `write_spent/2`,
  `schedule_write/5`), the closer and hand-off, which close the call once
  (`post_terminal/2`, `closed/2`), a lost worker settled by what its row
  proves (`down/3`, `lost_worker/3`, `settle/3`), its cleanup hang-ups and
  their tries (`request_cleanup/3`, `start_cleanup/3`, `cleanup_answered/3`,
  `resend_cleanup/3`, `retry_cleanup/3`, `cleanup_down/3`), boot
  reconciliation (`handle_continue(:reconcile)`,
  `reconcile/1`), the owner's stop (`cancel_row/3`, `stop_tracked/3`,
  `stop_untracked/3`) and the owner's release (`release_on_owners_word/4`,
  `confirmable/2`).
- `PhoneCalls.Call`: `dispatch/1` and the claim, `start_create/2` and the create
  watchdog, `created/2`, `session_created/3` and the session record with the
  carrier's call id, the call's connection, `begin_end/3` from each of its
  causes (the voice's own `finish` among them, `voice_finished/2`) through
  `request_hangup/2` (each try counted, then sent; `hangups_spent/2` at the
  cap), `hangup_answered/2` (another try after an answer that neither ended
  the call nor proved it over, inside the window), `drain_or_finalize/1`,
  `session_closed/2` and the closure record, `report/5`. `Call.EndReport.build/1` decides the reported status;
  `Call.Tasks` the watchdogs' expiry.
- `PhoneCalls.Ledger` and `Memory.Repo.PhoneCallsSql`: every write of the row
  and its guard, the unique index on the request and its brief, the slot rule
  (`@holds_slot_sql`), the day's attempts (`attempts_left/3`), the lease that
  counts the hand-off's attempt (`put_lease/2`) and when the owner's release is
  first taken (`release_waits_until/2`).
- `PhoneCalls.Supervisor` (`:rest_for_one`: CallRegistry, HandoffSupervisor,
  Manager, CallSupervisor, the transports' own processes from
  `CallTransport.children/1`, DeliveryWorker) and `PhoneCalls.CallSupervisor`.
  The transports' processes (Grok's bridges, under `Grok.Supervisor`) come
  after the workers, so the order the spec relies on, the Manager before
  `CallSupervisor`, is the same.
- `PhoneCalls.CallTransport`, the seam a worker reaches its engine through
  and the dispatch of the Manager's cleanup by the row's profile
  (`cleanup_hangup/2`), how each sender takes a hang-up's answer in
  (`hangup_answer/1`, `cleanup_answer/1`: one no transport may give is read
  as unknown, never raised in the process that holds the call), and the one
  rule both senders keep for whether that answer is followed by another
  (`hangup_again?/1`: by its kind,
  never by the engine); `OpenAILive.Transport`, the transport GPT-Live's
  profile names; `OpenAILive` and `Net.HttpClient.request_once/3`: one create
  and one hang-up per request, never retried, and the answers each can give
  within its own bounds.
- `PhoneCalls.CarrierProfile` (the certified profiles and their limits) and
  `PhoneCalls.Config.profile/1`, which picks a row's profile at admission.
- `PhoneCalls.Delivery` (`hand_off/2`, its one send as the report's first
  attempt and its mark) and `PhoneCalls.DeliveryWorker` (the tick, one send
  per due report and its mark, and the marks the store refused, which it
  holds and writes again).
- `Management.PhoneCalls.confirm_ended/2`, the owner's release.

## Pins

The `.tla` header pins these sources, by function where the file is large or
shared:

- `phone_calls/call.ex`, by function: every callback and step the worker's
  actions cite, from `init` through `record_closure`, `event`,
  `finish_request`, `finish_taken` and `voice_finished` included;
- `phone_calls/call/end_report.ex` and `phone_calls/call/tasks.ex`, whole;
- `phone_calls/call/ending.ex`, by function: `new`, `waits_for_speech?`;
- `phone_calls/call_controls.ex`, by function and attribute: `finish_reasons`,
  `@finish_reasons`;
- `phone_calls/manager.ex`, by function: admission, every terminal write and
  its retry (`write_terminal` through `put_failure`, `scheduled_write`,
  `retry_taken`, `refused_end_report`), `post_terminal` and `closed`,
  settling, the cleanup hang-ups and their tries (`request_cleanup` through
  `cleanup_down`), the owner's stop (`stop_unanswered`
  included) and release (`confirmable`, `release_opens`), reconciliation,
  `untrack` and `untracked`;
- `phone_calls/supervisor.ex` and `phone_calls/call_supervisor.ex`, whole;
- `phone_calls/ledger.ex`, by function: the writes the spec models with
  `terminal_fields`, `put_lease` and `check_outcome`, the reads it relies on
  (`get`, `get_for_owner`, `unsettled`, `pending_reports`), `holds_slot?`,
  `release_waits_until`, `terminal?`, `unexpired?`, `cap` and `call`;
- `memory/repo/phone_calls_sql.ex`, by function and attribute: `handle`, every
  modelled write with its guard and refusal, `insert`, `advance`,
  `attempts_left`, `slot_free`, `@holds_slot_sql`, the status lists,
  `@table_body`, `@index_sql` and `@terminal_columns`;
- `phone_calls/limits.ex`, by function: the bounds the spec relies on (the
  slot, the create window, the request timeouts, OpenAI's limits, the
  hang-ups a session gets, the worker's window and spacing and the
  Manager's, the write and report attempts and the retry's base wait, the
  drain, the tick, the hand-off lease);
- `phone_calls/call_transport.ex`, by function: `cleanup_hangup`,
  `hangup_again?`, `hangup_answer`, `cleanup_answer`, `failed_answer`,
  `wired`;
- `phone_calls/openai_live/transport.ex`, by function: `create_session`,
  `hangup`, `cleanup_hangup`, `send_hangup`, `cleanup_key`;
- `phone_calls/openai_live.ex`, by function: `create_session`, `hangup`;
- `phone_calls/carrier_profile.ex`, by function and attribute: `@profiles`,
  `fetch`, `fetch!`, `default`;
- `phone_calls/config.ex`, by function: `profile`, `credentials`;
- `net/http_client.ex`, by function: `request_once`, `classify_once`;
- `phone_calls/delivery.ex` and `phone_calls/delivery_worker.ex`, by function:
  the hand-off, its send and its text, the tick, each send, each mark and the
  marks the worker holds;
- `management/phone_calls.ex`, by function: `confirm_ended`;
- `memory/repo.ex`, by function: `call` and the late-request rule beside it.

## Switches

| Switch | Kind | `TRUE` means |
|---|---|---|
| `WorkersCanDie` | environment | a worker raises or is killed at any step (`MaxWorkerDeaths`) |
| `ManagerCanCrash` | environment | the Manager, or the whole subtree, dies and restarts (`MaxManagerCrashes`) |
| `WorkerWritesFail` | environment | the store refuses or does not answer the worker's claim, session record, hang-up count or closure record |
| `ManagerWritesFail` | environment | the store refuses or does not answer the Manager's terminal writes or its cleanup counts, or fails its boot scan |
| `CreateAnswersLost` | environment | an answer OpenAI sent to a create is lost on the way (a closed connection, a 504); a create OpenAI has not answered ends `{:unknown, _}` at its receive timeout either way |
| `HangupsFail` | environment | OpenAI refuses a hang-up, its answer is lost, or a hang-up never leaves: a hang-up's answer, the worker's or the cleanup's, can say it did not end the call |
| `TasksHang` | environment | a task is still running when its watchdog fires: a create past its own bounds, a hang-up at its 30 s watchdog, which equals its own bounds; the worker's create and hang-up watchdogs can fire |
| `SidebandsDrop` | environment | the call's connection (GPT-Live's sideband) drops or never attaches |
| `OwnerCancels` | environment | the owner stops a call (`MaxCancels`) |
| `OwnerReleases` | environment | the owner confirms an unresolved call ended |
| `ReportSendsFail` | environment | a report's send fails or is not confirmed |
| `MarksFail` | environment | the store refuses a report's mark |
| `OneRowPerRequest` | mechanism | one row per request id and brief: admission's own lookup (`PhoneCallsSql.admit/3`, `phone_calls_sql.ex:436-444`) and the unique index on `(request_id, mandate_hash)` (`@index_sql`, `phone_calls_sql.ex:180-182`); `FALSE` removes both |
| `ReplayAnswersExisting` | mechanism | the lookup alone answers the same request and brief with the call already made (`phone_calls_sql.ex:437-440`); `FALSE` leaves the slot check or the index to refuse the repeat |
| `ClaimGuarded` | mechanism | the dispatch claim moves only an `admitted` row (`claim_dispatch/3`, `phone_calls_sql.ex:507`) |
| `UncertainHoldsSlot` | mechanism | an uncertain row holds the slot until released or expired (`@holds_slot_sql`, `phone_calls_sql.ex:97`) |
| `UnknownCreateUncertain` | mechanism | a create whose answer was lost is reported `dispatch_unknown` (`EndReport.status/1`, `end_report.ex:67`); `FALSE` reports it `failed` |
| `ClosureNeedsEvidence` | mechanism | a known session with no `session.closed` is reported `closure_unconfirmed` whatever the hang-up answered (`end_report.ex:68`); `FALSE` reports it `ended` |
| `SettleNeedsSession` | mechanism | a lost worker's claimed row with no session id is settled `dispatch_unknown` (`Manager.settle/3`, `manager.ex:1138-1139`); `FALSE` settles it `failed` |
| `RestForOne` | mechanism | a Manager crash ends every worker before its successor reconciles (`PhoneCalls.Supervisor.init/1`, `supervisor.ex:99-107`); `FALSE` leaves the workers running with a dead Manager's pid |
| `CountsBeforeHangup` | mechanism | every hang-up request, the worker's and the Manager's, is counted on the row before it is sent (`request_hangup/2`, `call.ex:1079-1093`; `request_cleanup/3`, `manager.ex:1177-1188`) |
| `CountCapped` | mechanism | the count refuses at the cap: `cleanup_attempts < ?` (`consume/4`, `phone_calls_sql.ex:568-571`) with `Limits.max_hangup_requests/0` (`Ledger.cap/1`, `ledger.ex:755`); `FALSE` counts past it |
| `CleanupWaitsAnswer` | mechanism | the Manager arms its next cleanup try only once the one before has answered (`cleanup_answered/3`, `manager.ex:1220-1226`); `FALSE` arms it as the request leaves. The worker needs no switch: its hang-up task is a slot of one (`Call.Tasks.start/3`, `tasks.ex:28-33`), filled again only from `hangup_answered/2` |
| `DropsAlreadyTerminal` | mechanism | a write that finds the row already terminal, with no write of the call kept as its landing, is dropped (`already_terminal/3`, `manager.ex:892-893`): the settle of a worker lost after the owner's stop closed its call (`down/3`, `lost_worker/3`, which do not read `closed?`) runs nothing; `FALSE` closes the call from the row again |
| `OwnLandingCloses` | mechanism | CALL-4's fix: a call is closed once, as the write that settled its row. The first of its writes to time out is kept as its landing (`maybe_landed/2`, `manager.ex:936-938`), an already-terminal answer to any write of the call closes it as that write's, its cleanup included (`already_terminal/3`, `manager.ex:887-895`), and once closed its retries are dropped as they fire (`scheduled_write/4`, `manager.ex:816-826`) and a call stopped while tracked writes nothing on its worker's report (`closed/2`, `ended/3`, `manager.ex:1038-1045`, `764-770`); `FALSE` is the code before it: one failure kind per call, any timeout marking it, the asking write closing, and retries that run whatever wrote the row |
| `UnknownCounts` | mechanism | a `dispatch_unknown` row counts toward the day's attempts (`attempts_left/3`, `phone_calls_sql.ex:479`) |
| `UnconfirmedCounts` | mechanism | CALL-1's fix: a `closure_unconfirmed` row counts toward the day's attempts, whether or not the store kept its session id (`attempts_left/3`, `phone_calls_sql.ex:479`) |
| `LostWorkerSettled` | mechanism | a worker's DOWN with no end report settles its row (`down/3`, `lost_worker/3`, `manager.ex:1077-1109`); `FALSE` only drops the monitor |
| `ReconcilesAtBoot` | mechanism | the restarted Manager settles every non-terminal row (`reconcile/1`, `manager.ex:1474-1479`) |
| `CreateWatchdog` | mechanism | the worker stops waiting for a create task at `Limits.max_create_wait_ms/0` (`call.ex:431`, `1326`) |
| `DrainBounded` | mechanism | the worker waits for `session.closed` only `Limits.terminal_drain_ms/0` (`call.ex:1179`, `1340`) |
| `AttemptsCapped` | mechanism | the delivery worker marks a report `delivery_unconfirmed` at the attempt cap (`DeliveryWorker.failure/5`, `delivery_worker.ex:217-235`) |
| `MarksSentReport` | mechanism | a sent report is marked `written` (`delivery.ex:186`, `delivery_worker.ex:212`) |
| `MarkHeld` | mechanism | CALL-2's fix: the terminal write that leases a report counts the hand-off's attempt (`put_lease/2`, `ledger.ex:821-824`), and the delivery worker holds a mark the store refused, reads the row as that mark left it and writes it again each tick (`attempt/3`, `resume/3`, `write/3`, `hold/4`, `delivery_worker.ex:188-203`, `239-266`); `FALSE` is the code before it: no attempt counted with the lease, a refused mark only logged |
| `ReleaseWaitsCreate` | mechanism | CALL-3's fix: the owner's release of a call whose placement is unknown (`dispatch_unknown`) is refused until its dispatch claim plus `Limits.max_create_wait_ms/0` (`confirmable/2`, `manager.ex:1558-1567`; `Ledger.release_waits_until/2`, `ledger.ex:421-426`, the one rule the guard and the call's words read); a `closure_unconfirmed` call was placed and is released at once |

`Reports` names the calls whose report is modelled. The checks of the call
itself leave it empty: a report starts at the terminal write and touches
nothing the call's rules read. The report checks use a scene of one call.

## What holds

Seven scenes:
- **01** is two requests, one of them sent twice, two call ids: one worker
  death, one Manager crash, one owner's stop, worker writes the store refuses
  or does not answer, lost create answers, hang-ups OpenAI never acts on,
  tasks that hang, dropped connections. The Manager's writes are answered
  here; the owner releases nothing. It runs with one hang-up per session
  (`HangupCap = 1`) and no refused hang-ups (`HangupsFail = FALSE`): what it
  checks besides the hang-ups (the creates, the slot, the ends shown, the
  session id, the closer) does not turn on how many hang-ups a session gets
  or why one failed, since a hang-up OpenAI never acts on leaves the far side
  in the states a refused one does, and with both it more than doubles past
  the runner's bound per check. At a cap of one the Manager wants a cleanup
  only for a row that counts none, the rule before the decision, and no
  answer sends the worker again, so this scene says nothing about a repeated
  hang-up: scene 25 does. Two calls with refused hang-ups at a cap of two
  hold by hand (see Bounds).
- **24** is scene 01's two calls with the owner's release, and what the
  create window touches: worker deaths, a Manager crash, the owner's stop, lost
  create answers and tasks that hang. The worker's own refused writes,
  refused hang-ups and dropped connections, which act on a call once it is
  dialed or never let it dial, are left out to keep the check under the
  runner's bound; the whole scene with the release holds too (see Bounds).
- **25** is one call with every fault the Manager's writes can meet: terminal
  writes, cleanup counts and the boot scan refused or unanswered, each failed
  write retried on its own timer, three tries; and every fault of the
  worker's, refused hang-ups included. It is the hang-up rule's scene, and
  it runs with the code's own three hang-ups a session (`HangupCap = 3`), as
  do the checks that cover it and the hang-ups' witnesses (15 to 18, 23, 58
  to 60).
- **32** is one call while the store answers, with crashes, lost answers,
  refused hang-ups, tasks that hang, dropped connections and the owner's stop: the
  liveness scene. It and every scene below run with two hang-ups a session
  (three by hand, see Bounds).
- **38** is scene 32 with the worker's writes refused or unanswered.
- **39** is one call and its report, with failed sends, no restarts and the
  terminal write answered.
- **45** is scene 39 with the report's marks refused.

Scenes 25, 32, 38, 39 and 45 have one request and one call id, so a second
start only replays the first and nothing ever reads a released slot: they run
with `OwnerReleases = FALSE`.

| Rule | Claim it checks | Holds in | Needs |
|---|---|---|---|
| `OneCreatePerRequest` | "A mandate is dialed at most once" (`Limits`); the same request with the same brief "answers the call it already made, whatever holds the slot" (`PhoneCallsSql.admit/3`) | 01 | `OneRowPerRequest` (02) |
| `RepeatAnswered` | "The same request again answers its existing call with `reused: true`" (`Manager.start_call/2`) | 01 | `ReplayAnswersExisting` (03) |
| `NoTwoLive` | one call slot, and "the slot never frees while the provider could still hold the call" (`Limits.slot_hold_ms/1`): no two calls live, or able to become live, at OpenAI at once | 01, 24 | `UncertainHoldsSlot` (04), `ReleaseWaitsCreate` (52) |
| `LiveCallHoldsSlot` | an uncertain call keeps the slot "until the owner's release or the bound": a call OpenAI has, or may still place, holds the slot | 01, 25 | `UncertainHoldsSlot` (05), `ClosureNeedsEvidence` (06, 26) |
| `ConfirmedEndIsTrue` | "The status says what is known about the remote call, never more" (`Call.EndReport`): an `ended` or `failed` row is never written for a call OpenAI has or may still place | 01, 25 | `ClaimGuarded` (07), `UnknownCreateUncertain` (08), `SettleNeedsSession` (09, 27) |
| `SessionNotOnSettledRow` | proposed rule: a session id is written only onto a row that is not settled | 01, 25 | `RestForOne` (10, 28) |
| `HangupsWithinCap` | "The hangup requests a session gets in all, whoever sends them ... Each is counted on the row before it is sent" and "A request follows the one before only once that one answered, or its own wait ran out" (`Limits.max_hangup_requests/0`): at most the cap's hang-ups reach OpenAI per session, none it never counted, and Fermix awaits at most one of them at a time | 01, 25 | `CountsBeforeHangup` (12), `CountCapped` (11), `CleanupWaitsAnswer` (57), `OwnLandingCloses` (31) |
| `OneCloser` | the Manager "writes the terminal row once, leasing the report to the hand-off ..., emits the closer, and runs the hand-off" (`PhoneCalls.Manager`) | 01, 25 | `DropsAlreadyTerminal` (13), `OwnLandingCloses` (30) |
| `DialedCounts` | "An attempt is a row that may have dialed" (`attempts_left/3`): a call OpenAI placed counts toward the day's attempts | 32, 38 | `UnknownCounts` (33), `UnconfirmedCounts` (47) |
| `EveryCallSettles` | proposed rule: every admitted call's row ends terminal while the store answers (a lost worker and a restart are "settled by what the row proves", `PhoneCalls.Manager`) | 32 | `LostWorkerSettled` (34), `ReconcilesAtBoot` (35), `CreateWatchdog` (36), `DrainBounded` (37) |
| `ReportSendsBounded` | "the failure that reaches `Limits.max_report_delivery_attempts/0` ... nothing sends it again" and "the attempts end at the limit whatever the store answers" (`DeliveryWorker`), the hand-off's send counting as the first: at most three sends | 39, 45 | `MarksSentReport` (40), `AttemptsCapped` (42), `MarkHeld` (48) |
| `RepeatsSaySo` | "Every attempt after the first says the earlier one may have arrived" (`Delivery`): at most one send of a report says nothing of a repeat | 45 | `MarkHeld` (49) |
| `OutboxDrains` | a pending report ends `written` or in "`delivery_unconfirmed`, the row's visible end state" (`DeliveryWorker`), on its row or, while the store refuses the mark, in the mark the delivery worker holds for it | 39, 46 | `AttemptsCapped` (41), `MarksSentReport` (43), `MarkHeld` (50) |

Check 46 is check 45's scene for the liveness rule. `OneCloser` holds in
scene 01, where the Manager's writes are answered, and in scene 25, with
every fault they can meet. In scene 01 a call the owner's stop closed while
its worker was tracked meets a second write two ways: its worker's end
report, which writes nothing (`closed?`, `ended/3`), and, when the worker
dies instead, the settle of its exit, which reads the row terminal and is
dropped because nothing of the call is kept as a landing. The second rests on
`DropsAlreadyTerminal` alone (check 13). Scene 25 needs `OwnLandingCloses`.

How each rule rests on its mechanism, and what would break it if the code were
different:
- **One create per request, and the repeat answered.** A worker sends one
  create in its whole life (`dispatch/1` runs once, in `handle_continue`), the
  Manager starts one worker per admitted row, and a worker is never restarted
  (`child_spec/3`, `restart: :temporary`). So two creates for one request need
  two rows. Two lines each stop a second row on their own: the admission's
  lookup answers the repeat with its call, and, without the lookup, the unique
  index refuses the insert and the transaction rolls back, so the repeat is
  answered with an error and dials nothing. `OneRowPerRequest` names both lines;
  check 02 removes both and the request dials a second time once its first call
  freed the slot. The lookup alone is what answers the repeat with its call
  (`RepeatAnswered`): check 03 removes it and the repeat is refused, by the slot
  check while the first call holds the slot and by the index after.
- **No two calls live at once.** The slot check, the day's attempts and the
  insert are one `BEGIN IMMEDIATE` in the single writer, and the Manager admits
  one start at a time, so the race to break is not two admissions but a call
  that stops holding the slot while OpenAI may still have it. Check 04 frees an
  uncertain row at once: the first call's create is still on its way to OpenAI
  when the second dials. With the owner's release (scene 24), the release of
  a call whose placement is unknown is taken only once the create window from
  its dispatch claim has passed, after which no create can be placed; check
  52 takes it at once, and the release frees the slot while the first call's
  create may still be placed (CALL-3). A call whose end is unconfirmed had a
  session, so its create was answered and its release, taken at once, frees
  nothing a create could still fill.
  The window is guarded on the claim, not on whether a create was made, so a
  claim that landed with no create and was settled at boot still becomes
  releasable (witness 53).
- **A live call holds the slot.** Two halves. For a row ended or failed, a call
  OpenAI may have breaks `ConfirmedEndIsTrue` as well, and check 06 is that
  half: a session with no closure reported `ended`. For an uncertain row, the
  rule rests on the slot rule keeping the row (check 05: freed at once, a
  `dispatch_unknown` row whose create is still in flight holds nothing). Its
  other two ways out are assumptions, not code: `SlotExpires` ends the call, so
  the rule says nothing about whether OpenAI's bound is what `Limits` says, and
  a released row is excused, so it says nothing about whether the owner read
  the portal rightly.
- **No end is confirmed that is not.** Every confirmed end needs its proof. The
  worker writes `ended` only with `session.closed`, which OpenAI sends only once
  it closed the call; `failed` only for a create refused, never sent or never
  claimed. The Manager writes what the worker reported, and its own settle
  writes `ended` only for a row with `closed_at` and `failed` only for a row
  still `admitted`. Checks 07 to 09 each remove one proof: the owner's stop
  failing an admitted row whose worker's unguarded claim then moves it back to
  `dispatching` and sends the create (07), a create whose answer was lost
  reported `failed` (08), a worker lost mid-create settled `failed` (09).
- **No session id on a settled row.** The session record's guard
  (`provider_session_id IS NULL AND status != 'admitted'`,
  `phone_calls_sql.ex:532`) names no terminal status, so the write itself would
  land on a settled row and keep its status. It never meets one, because only
  the worker writes the session, the worker writes it while it lives, and
  nothing settles a row whose worker lives: the Manager settles a row on its
  worker's DOWN, at boot after `:rest_for_one` ended every worker, for the
  owner's stop of a tracked call only while the row is `admitted`, and for a stop
  of an untracked row, which has no worker. Check 10 keeps the workers running
  through a Manager crash: the successor's reconciliation settles the claimed
  row `dispatch_unknown`, and the worker, holding the create's answer, records
  the session onto it.
- **The hang-ups a session gets, and one closer.** Every hang-up request,
  the worker's and the Manager's, is counted on the row before it is sent,
  and the count refuses at the cap, so the requests that reach OpenAI stay
  within the cap and are all counted, whatever became of each and across a
  worker's death, a Manager's restart and both senders: the Manager's settle
  wants a cleanup while the row counts fewer than the cap and its tries count
  on the same row. Fermix awaits one request of a session at a time: the
  worker's hang-up task is a slot of one, filled again only from its answer,
  the Manager starts a cleanup only for a session no worker owns, and arms
  its next try only from the one before's answer. Check 12 sends uncounted
  (a request reaches OpenAI that the row never counted); check 11 counts
  past the cap (the worker's hang-up leaves, it dies, and the Manager's
  cleanup, refused each time, is tried again twice and leaves a fourth);
  check 57 arms the
  Manager's next try as its request leaves (the next is counted and started
  while the first is awaited). With the Manager's writes failing (scene 25),
  a call is closed once, as the write that settled its row: the first of its
  writes to time out is kept as its landing, an answer that finds the row
  settled closes the call as that write's, with its own cleanup or none, and
  once closed the call's retries are dropped and the end report of a call
  stopped while tracked writes nothing. Checks 30 and 31 put back the code
  before it (CALL-4): a retry finds the row another write settled and runs
  the closer and the hand-off again (30), or starts a second cleanup beside
  the first, both awaited at once (31). Check 13 runs on a write that finds
  the row settled with nothing kept: the owner's stop closes an admitted
  call, its worker dies before its report, and the settle of its exit runs
  the closer and the hand-off again. Witness 55 is the case the old code got
  wrong in the other direction: a write's retry finds the row settled by the
  owner's stop, whose own write timed out, and the call is closed as the
  stop's settle, with the cleanup it wanted.
- **The day's attempts.** A dialed call counts while its row is `admitted` or
  `dispatching`, once it is `dispatch_unknown` or `closure_unconfirmed`, or
  once it carries a session id. `closure_unconfirmed` is written only for a
  call that had a session, so it counts whether or not the store kept the
  session's id. Check 33 stops counting `dispatch_unknown`: a create whose
  answer was lost and that OpenAI placed counts for nothing. Check 47 stops
  counting `closure_unconfirmed` with the worker's writes refused: a session
  whose id the store refused counts for nothing (CALL-1).
- **Every call settles.** Each wait has its own bound: a task's requests end at
  their own timeouts, the worker's watchdogs end a task that outlives them, the
  drain and the call's own timers end the call, the outcome reading has its
  watchdog; and a worker that ends without its report, or a Manager that ends
  with reports unread, leaves a row the Manager settles by what it proves.
  Checks 34 to 37 remove one each: a DOWN that only drops the monitor (34), a
  restart that reconciles nothing (35), a create task that hangs with no
  watchdog (36), a `session.closed` that never comes (37). The rule holds with
  every combination of `CreateAnswersLost`, `HangupsFail`, `TasksHang` and
  `SidebandsDrop` (see Bounds): no answer from OpenAI is needed for a call to
  settle, only the task's own bound.
- **The report.** The delivery worker's count of attempts and its cap end a
  report whose sends fail (41 for `OutboxDrains`, 42 for the bound on sends), and
  a sent report's `written` mark ends one whose send landed (40, 43: left
  pending, it is sent again on every tick and never ends). With the marks
  refused (scene 45), the hand-off's attempt is counted by the terminal write
  that leased it, and the delivery worker holds each mark the store refused and
  reads the row as it left it: a report sent, or out of attempts, is not sent
  again, and one whose send failed waits out its backoff and is tried up to the
  cap. Checks 48 to 50 put back the code before it (CALL-2): the refused mark
  leaves the row pending and uncounted, so it is sent on every tick (48, 50),
  and the delivery worker's copy reads no attempt on the row and is sent as
  the first (49). Each tick is its own step (`TickPasses`), so a report sent
  on every tick is a cycle of steps, not a stutter, and `OutboxDrains` can fail
  where the code does not drain; the clock passing a lease or a held mark's
  backoff has fairness of its own, since a held mark in its backoff is written
  again on every tick.

Witnesses, each defined as "this never happens" and expected `reachable`:
- 14 `Witness_LateCreate`: OpenAI places a create after its worker stopped
  waiting for the answer, inside the create window;
- 15 `Witness_CountedNeverSent`: a worker counts its hang-up and dies before
  the request leaves; the row is settled `closure_unconfirmed`, no hang-up
  ever reached OpenAI, OpenAI still has the call, and nothing will send
  another. The way TLC finds: the Manager's first try never leaves and the
  Manager dies before its next, which is lost with its timer;
- 16 `Witness_CountedNeverSentUnstored`: the same with a session id the store
  refused: the row has no session id, so it is settled `dispatch_unknown`, and
  there is no id to hang up by;
- 17 `Witness_NoHangupEverSent`: with nothing crashing, no try of the worker's
  reaches OpenAI before its window passes, it reports `closure_unconfirmed`,
  and the call is up with nothing to end it;
- 18 `Witness_HangupFailedCallUp`: with nothing crashing, a hang-up reaches
  OpenAI, no further one follows it, the call stays up, and no
  `session.closed` comes;
- 19 `Witness_ReplayAnswered`, 20 `Witness_SlotHeldByUncertain`,
  21 `Witness_SecondCallAfterUncertain`: the repeated request answered with its
  call, a second request refused while an uncertain row holds the slot, and two
  calls dialing in one run with the first ending uncertain;
- 22 `Witness_ClaimAfterCancel`: the owner's stop ends an admitted call, and its
  worker's claim then finds the row ended and sends nothing;
- 23 `Witness_ManagerCleanup`: the Manager's own hang-up for a lost worker's
  session leaves for OpenAI;
- 58 `Witness_LaterHangupEnds`: a hang-up reaches OpenAI and does nothing (its
  answer failed, and OpenAI took it without effect), a later one follows, and
  OpenAI ends the call on that one. The shortest way: the worker's hang-up
  leaves and the worker dies; OpenAI refuses it; the settle wants a cleanup,
  the row counting one of three, and OpenAI ends the call on the Manager's.
  The worker's own second try, after a refused or lost first, is the same
  shape a few steps longer;
- 59 `Witness_CleanupAfterCountedWorker`: a worker counts its hang-up and dies
  before it leaves, and the Manager's own hang-up then reaches OpenAI;
- 60 `Witness_CapSpentCallUp`: every hang-up the session gets reaches OpenAI
  and is taken without ending the call, and nothing sends another: the cap is
  spent with the call up. The way TLC finds: the worker's, then the
  Manager's two after the worker died;
- 29 `Witness_StrandedByStore`: a terminal write the store refused at every
  try leaves the row unsettled with no worker, holding the slot until the next
  boot (`write_failed/5`; `Limits.max_terminal_write_attempts/0` is 5, the model
  tries three times);
- 44 `Witness_ReportResent`: a report sent again after a failed attempt, every
  mark landing;
- 51 `Witness_HeldMarkLands`: a mark the store refused is held by the
  delivery worker and lands on a later tick;
- 53 `Witness_ReleasedWithNoCreate`: a claim that timed out and landed, its
  create never made, is settled `dispatch_unknown` at boot after a Manager
  crash, and the owner's release frees its slot once its create window passed;
- 56 `Witness_PlacedReleasedAtOnce`: a call that was placed, its end
  unconfirmed, is released on the owner's word before the create window from
  its claim has passed;
- 54 `Witness_RetryDropped`: a refused terminal write's retry fires after
  another write closed the call, and is dropped unrun;
- 55 `Witness_ClosedAsLanding`: a write's retry finds the row settled by
  another write that timed out and landed, and the call is closed as that
  write, with the cleanup hang-up it wanted.

### The hang-ups

**Decision, 30 November 2026: a hang-up that may not have ended the call is
sent again, a fixed few times, each counted first.** Before it, the code sent
one hang-up request that may reach OpenAI per session
(`Limits.max_immediate_termination_requests/0`): the worker's own, or the
Manager's cleanup, only for a row that counted none. A request that provably
never left was sent again inside the worker's window or on the Manager's
timer, and a count the store refused or did not answer sent nothing and was
not tried again. So a call stayed connected, until the other side hung up or
OpenAI's own limit passed, wherever OpenAI refused the hang-up, its answer was
lost, the worker counted its hang-up and died before sending it, or the
count's write was refused. The owner decided otherwise, and the rule now true
is `HangupsWithinCap`: a session gets at most `Limits.max_hangup_requests/0`
(three) hang-up requests in all, whoever sends them and whatever became of
each, each counted on the row before it is sent, and Fermix awaits at most
one at a time. A request is followed by another once its answer is in, or its
own wait ran out, when that answer neither ended the call nor proved it over
(`CallTransport.hangup_again?/1`: refused, unknown, never left, a count the
store did not take), by the worker inside its window and by the Manager on
its doubling timer; one OpenAI accepted is not repeated. The Manager wants a
cleanup while the row counts fewer than the cap, which reaches the call whose
worker counted and died (witness 59), and a call is still closed once, as the
write that settled its row (CALL-4). The decision closes the cases where no
hang-up ever reached OpenAI because a worker counted and died or a count was
refused; it shortens those where a hang-up was refused or its answer lost
(witness 58); it does nothing for a call whose session id was never stored
(witness 16); and it frees no slot, which only `session.closed` or the slot's
expiry does. It closes no recorded finding.

Witnesses 15 to 18, and 60 beside them, are the states in which OpenAI
keeps a call that nothing will hang up: the row is uncertain and holds the
slot, so `LiveCallHoldsSlot` and `ConfirmedEndIsTrue` hold there. Each of 15
to 18 is still reachable, by fewer ways than before, each found by running
its witness with the other ways switched off:
- 15, a worker that counted and died with no hang-up ever reaching OpenAI,
  in three ways. The Manager's own tries after it never leave, each to the
  cap (a key that does not resolve, a refused transport, no connection to
  send on). Or the Manager dies between two of its tries, or the engine
  stops: its timer goes with it, the row is already settled, so the boot
  reads it no more and the tries left are lost (the way TLC finds). Or the
  counts spent the cap with nothing sent: a count the store did not answer
  is written all the same, so the worker's tries, or the Manager's, can each
  count and send nothing until the row counts the cap, and the Manager then
  wants no cleanup (reachable with `HangupsFail` off and no Manager crash;
  with the worker's writes answered as well it is not);
- 16 as before: the row has no session id, so there is nothing to hang up by;
- 17 where no try of the worker's reaches OpenAI before its window passes
  or its counts reach the cap: its task stopped by its watchdog before the
  request left (the way TLC finds), every count refused or unanswered, or
  every request never sent. The worker then reports, and an end report asks
  the Manager for no cleanup;
- 18 where the hang-up that reached OpenAI is followed by none that reaches
  it: its answer said it was taken, its own wait ran out (which spends the
  window; the way TLC finds), it failed once the window had passed, or the
  tries after it were not counted or never left; and OpenAI never acts on it;
- 60 is the decision's own end: the cap's requests all reached OpenAI and
  none ended the call.

So the decision narrows the first of its cases and does not close it: a
call whose worker counted and died is hung up by the Manager unless the
Manager restarts mid-way, its requests never leave, or the store's
unanswered counts spent the cap; and a count the store refuses is tried
again only inside the worker's window (30 s, 3 s on the engine's stop) or
the Manager's three tries (2 s, then 4 s apart).

The call then ends when the other side hangs up or when OpenAI's own limit
passes, a little over two hours from the dial (`CarrierCloses`,
`SlotExpires`).

## Findings

Every finding below was walked through the code at the export commit, as
found; each is now fixed, and its walk is kept as the record of what was
wrong. Line numbers are this copy's, and where the fix replaced the code a
walk names, the walk says what stands there now. None has been reproduced on
a running daemon. To see a counterexample, run `tla/bin/check.py phone_call`
and open `tla/out/phone_call/<check>.txt`.

### CALL-1: a dialed call whose session id the store refused is not counted toward the day's attempts

**Fixed in `715a9809d`**: `attempts_left/3` counts
`closure_unconfirmed`, the end only a call that had a session can have
(`phone_calls_sql.ex:479`). Check 38 now holds; check 47 (`UnconfirmedCounts`
off) reproduces the finding in ten states.

- **Check:** 47, `DialedCounts`, ten states, in the liveness scene with the
  worker's writes refused (before the fix, check 38).
- **Path:**
  1. `Submit`: `Manager.admit/2` -> `Ledger.admit/3`: the row is `admitted`
     (`phone_calls_sql.ex:436-454`) and its worker starts (`start_admitted/3`).
  2. `WDispatch`: `Call.dispatch/1` claims the row (`claim_dispatch/3`,
     `phone_calls_sql.ex:503-518`): `dispatching`; the one create starts
     (`start_create/2`, `call.ex:426-432`).
  3. `CreateLeaves`, 4. `CarrierTakesCreate`: the create reaches OpenAI, which
     places the call.
  5. `WCreateAnswered`: the task answers `{:ok, %{session_id: _}}` (GPT-Live's
     create carries no carrier call id); `session_created/3` (`call.ex:449-459`)
     calls `Ledger.record_session/4`, which writes the session id and the
     carrier's call id, `nil` here, in one guarded UPDATE
     (`phone_calls_sql.ex:526-542`).
  6. `WRecord`: the store refuses it (an error, not a timeout): nothing is
     written, and `session_not_recorded/2` (`call.ex:472-475`) begins the end.
     `close_call/1`'s advance to `closing` finds a `dispatching` row and changes
     nothing (`advance/4`, `phone_calls_sql.ex:556-566`), and `request_hangup/2`
     counts the hang-up (`call.ex:1079-1093`).
  7. `WCount`: the shortest path has that count refused too, so no hang-up goes
     out and `drain_or_finalize/1` finalizes (never attached). With the count
     landing, the hang-up is sent by the id in hand and the path is longer, to
     the same row.
  8. `WReport`: `EndReport.build/1`: dispatch `:created`, no `session.closed`
     -> `closure_unconfirmed` (`end_report.ex:68`).
  9. `MReport`: `write_end_report/3` -> `Ledger.terminalize/4`
     (`phone_calls_sql.ex:354-356`, `617-624`) moves the `dispatching` row to
     `closure_unconfirmed`. A terminal write never sets the session id
     (`@terminal_columns`, `phone_calls_sql.ex:76-80`).
- **Why it was not counted:** `attempts_left/3` counted
  `status IN ('admitted', 'dispatching', 'dispatch_unknown') OR
  provider_session_id IS NOT NULL` (now `phone_calls_sql.ex:475-488`, with
  `closure_unconfirmed` in the list). The row is `closure_unconfirmed` with no
  session id, so a call OpenAI placed was not an attempt, and the Manager has
  no id for a later cleanup.
- **What it needs:** a store error on exactly the session record of a create
  that succeeded. A store that only does not answer records the session anyway
  (the Repo runs the timed-out request before the worker's next one): the
  timeout outcome of `WRecord` writes it, and `DialedCounts` holds through it.
  On a transport that reports the carrier's call id, which GPT-Live's does
  not and Grok's does, the ledger also refuses an id it cannot keep, before
  any Repo call (`Ledger.record_session/4`, `ledger.ex:212-233`:
  `{:invalid, :carrier_call_id, _}`), and the call takes the same path to the
  same row; `Limits.max_carrier_call_id_bytes/0` says so ("the
  session is not recorded and the call is hung up"), and `call_test.exs` pins
  that path ("a carrier call id the ledger refuses is hung up by the session,
  never attached"). The fix counts that row too.
- **Likelihood and cost:** low; one uncounted attempt against a cap of twenty a
  day per occurrence.
- **At the root:** `closure_unconfirmed` is written only for a call that had a
  session: by the worker with dispatch `:created`, by the Manager only for a row
  with a session id (`unconfirmed_end/3`, past `settle/3`'s session-id test).
  Counting `closure_unconfirmed` in `attempts_left/3` makes the rule hold. A
  plain defect.
- **Test:** `ledger_test.exs`, describe "the day's attempts", "a dialed call
  whose session id the store never kept counts": admit up to one below the cap
  of dialed calls, then `Ledger.admit`, `Ledger.claim_dispatch` and
  `Ledger.terminalize(id, "closure_unconfirmed", ...)` with no
  `record_session`, its slot released on the owner's word; `Ledger.admit` is
  refused `{:daily_attempts_exhausted, cap}`. Before the fix it was admitted.

### CALL-2: a report whose mark the store refuses goes out again on every tick, uncounted

**Fixed in `715a9809d`**: the terminal write that leases a report
counts the hand-off's attempt with it (`put_lease/2`, `ledger.ex:821-824`), so
every copy after the hand-off says it is a repeat whatever the store answered
the hand-off's mark; and the delivery worker holds a mark the store refused,
reads the row as that mark left it, and writes it again on each tick that
still reads its row (`delivery_worker.ex:188-266`), so a report is sent at
most three times while the worker runs. The bound rests on both: the row's
count, which the terminal write made, and the worker's memory of what the
store refused since. A worker that starts again holds no mark and counts from
the row (see Bounds). Checks 45 and 46 now hold; checks 48 to 50 (`MarkHeld`
off) reproduce the finding.

- **Checks:** 48, `ReportSendsBounded`, ten states; 49, `RepeatsSaySo`; 50,
  `OutboxDrains`, the report never ends (before the fix, checks 45 and 46).
- **Path:**
  1. `Submit`, 2. `OwnerCancel`: the owner stops the admitted call;
     `stop_tracked/3` fails it undispatched with the hand-off lease
     (`manager.ex:1318-1329`) and `post_terminal/2` starts the hand-off
     (`manager.ex:1014-1032`). Any terminal row starts the same way.
  3. `HandOff`: `Delivery.hand_off/2` -> `send_inline/2` sends the report
     (`delivery.ex:184-189`), then `mark/3` (`delivery.ex:199-207`) asks for
     `written`; the store refuses the UPDATE, and the refusal is only logged
     (`delivery.ex:205`). Before the fix the row kept `report_status =
     'pending'`, `delivery_attempts = 0` and the lease as its
     `next_delivery_at`.
  4. `LeaseEnds`: 120 s pass.
  5. to 9. `DwAttempt` and `TickPasses`: each tick (`run_tick/1`,
     `delivery_worker.ex:153-160`) selects the row again: pending, terminal and
     due, with no age limit (`pending_reports`, `phone_calls_sql.ex:411-421`);
     `attempt/3` sent it and `write/3` asked for `written`, refused and only
     logged (now `send_report/3` and `write/3`, `delivery_worker.ex:208-246`,
     which hold it). The fourth send broke the bound.
- **Why nothing stopped it:** the only count was `delivery_attempts` on the
  row, written by the same refused UPDATE, and a failed send's count (then
  `failed/4`, now `failure/5`, `delivery_worker.ex:217-235`) was refused the
  same way. Nothing in the worker remembered a row between ticks. The resend
  label read the row's count (then `Delivery.text/1`; now `text/2` reads the
  attempt number, `delivery.ex:144-151`), so every copy read as the first.
- **What it needs:** a store that refuses writes while it serves reads, as a
  full disk does. The report then went out every 30 s
  (`Limits.delivery_tick_ms/0`) for as long as that lasted.
- **At the root:** the bound on attempts cannot live only in the row the store
  refuses to write. A plain defect against the code's own bound.
- **Tests:** `delivery_test.exs`, describe "the delivery worker": "a sent
  report whose mark the store refuses is not sent again, and is marked once
  the store takes it" (four ticks, one send; before the fix, four), "failed
  sends whose marks the store refuses stop at the attempt limit, each a
  repeat, and end delivery_unconfirmed once the store takes the mark" (before
  the fix, six sends where two are allowed), "a copy sent after a hand-off
  whose mark the store refused says it is a repeat", "a row a full tick
  leaves out keeps its held mark, and is not sent again"; `ledger_test.exs`,
  "a terminal write that leases the report counts the hand-off's attempt with
  it".

`harness_delivery` describes the same send and mark for a coding run's
report, which keeps the defect: its fix is not part of this one.

### CALL-3: the owner's release can free the slot inside the create window

**Fixed in `715a9809d`**: `confirmable/2` refuses the release of a call
whose placement is unknown (`dispatch_unknown`) before its dispatch claim
plus `Limits.max_create_wait_ms/0` (`Ledger.release_waits_until/2`,
`ledger.ex:421-426`; `manager.ex:1558-1567`), as `{:not_yet, at}`, which the
apps, the settings command and the `phone_call` tool say as "not yet" with
that time. It is guarded on the claim's time, not on whether a create was
made. A call that was placed (`closure_unconfirmed`) cannot still be placed:
it is released at once and nothing says "not yet" of it; the one function
answers both the guard and the words. Check 24 now holds; check 52
(`ReleaseWaitsCreate` off) reproduces the finding in nine states, and witness
53 shows a claim with no create released once its window passed.

- **Check:** 52, `NoTwoLive`, nine states, check 24's scene with the release
  taken at once (before the fix, check 24).
- **Path:**
  1. `Submit`, 2. `WDispatch`: the first call is claimed at `t`, so its
     `slot_expires_at` is `t + Limits.slot_hold_ms/1` of its profile
     (`Ledger.claim_dispatch/4`, `ledger.ex:178-187`), and its create starts.
  3. `CreateLeaves`: the create leaves.
  4. `WCreateTransportUnknown`: its answer does not come (a closed connection, a
     504, or OpenAI slower than the receive timeout): `created/2` reports
     `:unknown` (`call.ex:443-447`) and the end report says `dispatch_unknown`
     (`end_report.ex:67`). OpenAI may still place the call: "The call may exist"
     (`OpenAILive`).
  5. `MReport`: the row is `dispatch_unknown`, holding the slot.
  6. `OwnerRelease`: the portal shows no call, and the owner confirms the end.
     `release_on_owners_word/4` -> `confirmable/2` asked only that the row be
     terminal and hold the slot (now `manager.ex:1558-1567`, which also waits
     out the window), and `release_slot/4` frees it
     (`phone_calls_sql.ex:631-640`).
  7. `Submit`: the second request finds the slot free and is admitted.
  8. `WDispatch`: its create starts while the first one's may still be placed.
  The create window has not passed in this path (`CreateWindowPasses` has not
  run): after it, no create can be placed, and a release then frees nothing that
  OpenAI may still have. `CreateWindowPasses` is guarded on the claim
  (`claimed`), not on `created`: a claim that timed out and landed, then
  settled `dispatch_unknown` at boot, made no create and must still pass the
  window, or the owner could never release its slot (witness 53). The step
  runs only for a create in flight, or for a `dispatch_unknown` row in a scene
  with the owner's release, the one row whose release reads the flag; a call
  whose worker has left `creating` with no create in flight can never get one
  again, and no other row's release waits, so elsewhere the flag would only
  split states. It is a cut of the state space, not a guard of the code.
- **What it needs:** a create whose answer is lost before OpenAI placed the call,
  the owner's confirmation inside what is left of the window (at most 90 s from
  the claim), and a new request in that window. Low.
- **Accepted and bounded before the fix:** `Management.PhoneCalls.confirm_ended/2`
  says "If the owner is wrong, a second call can be placed while the first is
  still up, and the carrier's one-channel limit bounds it", and the recovery
  view tells the owner to turn the connection off, which refuses a late call.
  With the one channel set as the setup asks, the second call here is refused
  by the carrier rather than placed beside the first; the spec does not model
  that limit. The difference from that accepted case: here the owner is not
  wrong. The portal shows no call because none has started, and the slot still
  freed before the latest moment the first call could start, the moment the
  slot's own expiry waits out.
- **At the root:** `confirmable/2` now refuses the release of a
  `dispatch_unknown` call before
  `dispatch_claimed_at + Limits.max_create_wait_ms/0`. That narrows the window
  rather than closing it: the 90 s is Fermix's wait, and the vendor's own
  initialization timeout is undocumented in length (`Limits`), so the model's
  window, and the fix's check flipping, rest on the same assumption the slot's
  expiry does.
- **Test:** `owner_release_test.exs`, describe "the owner's release waits out
  the create": `Ledger.admit`, `Ledger.claim_dispatch` at `t0`,
  `Ledger.terminalize(id, "dispatch_unknown", ...)` at `t0 + 1 s`, then
  `Manager.confirm_ended` at `t0 + 10 s` and one millisecond before
  `t0 + 90 s` is refused `{:not_yet, t0 + 90 s}`, and taken at `t0 + 90 s`;
  the same for a claim the Manager's boot settled with no create made. Before
  the fix it was released at `t0 + 10 s`. Describe "the owner's release of a
  call that was placed": a `closure_unconfirmed` call, its session id
  recorded or refused by the store, is released at `t0 + 10 s`.

### CALL-4: a retried terminal write runs the closer, the hand-off and the cleanup hang-up again for a row another write settled

**Fixed in `715a9809d`**: a call is closed once, as the write that
settled its row. The first of the call's writes to time out, none answered as
landed before it, is kept as its landing (`maybe_landed/2`,
`manager.ex:936-938`; `note_failure/4`, `922-932`) until a read finds the row
open (`row_open/2`, `942-947`); an already-terminal answer to any write of the
call closes it as that write's, its own cleanup or none (`already_terminal/3`,
`887-895`); once closed, what is kept of its failed writes goes, so the
retries still on their timers are dropped unrun as they fire
(`scheduled_write/4`, `816-826`), and the end report of a call this process
closed while it tracked it writes nothing (`closed/2`, `ended/3`,
`1038-1045`, `764-770`). Scene 25 now holds `OneCloser` and the hang-up
rule (`OneHangupReachesCarrier` then, `HangupsWithinCap` since the decision
of 30 November 2026, see The hang-ups); checks 30 and 31 (`OwnLandingCloses`
off) reproduce the finding. Check 30 still does it in six states. Check 31
did it as a second cleanup hang-up leaving, in fourteen states; under the
decision a second cleanup is counted against the same cap, so it now shows
as two cleanups of the call awaited at once, in twelve.

- **Checks:** 30, `OneCloser`, six states; 31, `OneHangupReachesCarrier`,
  fourteen states (now `HangupsWithinCap`, twelve); both in scene 25 (the
  Manager's writes refused or unanswered, three tries) with the code before
  the fix.
- **The code it rested on:**
  - `schedule_write/5` arms each failed write's retry with
    `state.write_schedule` and drops the timer ref (`manager.ex:964-967`):
    nothing cancels it, so it fired whatever wrote the row since (now a retry
    runs only while its call keeps a record, `scheduled_write/4`);
  - `write_failures` held one kind per call, not per write: `note_failure/4`
    set it, `:maybe_landed` for any timeout (then `failure_kind/2`, replaced
    by `maybe_landed/2`), even one that ran against a row already settled,
    whose guarded UPDATE matched nothing; `clear_failure/2` dropped the kind
    only (`manager.ex:977-978`);
  - `already_terminal/4` took `:maybe_landed` as "my write landed late" and ran
    `landed_late/3` (now `already_terminal/3`, `landed_late/3`,
    `manager.ex:887-902`), which runs `after_terminal/3` on the row as it is,
    whoever settled it, with the asking write's op;
  - `post_terminal/2` had no test of whether the closer and the hand-off
    already ran (`manager.ex:1014-1032`), and `Delivery.hand_off/2` sends
    without reading `report_status` (`delivery.ex:153-189`);
  - `request_cleanup/3` counts with `Ledger.consume/3`, which checks only the cap
    of three, and hands the row to the cleanup through its profile's transport
    (`manager.ex:1175-1195`, `phone_calls_sql.ex:568-571`): the decision that
    a cleanup is wanted (`cleanup_attempts == 0`; since the decision of
    30 November 2026, fewer than `Limits.max_hangup_requests/0`,
    `unconfirmed_end/3`, `manager.ex:1166-1169`) was made from a row read
    before the other write's cleanup counted.
- **Path in check 30 (the closer twice):**
  1. `Submit`: admitted; the worker starts.
  2. `WDispatch`: the store refuses the claim; the worker reports `failed`
     (`dispatch/1`, `call.ex:384`), its report queued.
  3. `OwnerCancel`: the call is still tracked and `admitted`: `stop_tracked/3`
     fails it undispatched and runs `post_terminal/2`: the closer and the first
     hand-off (`manager.ex:1318-1329`).
  4. `MReport`: `ended/3` -> `write_end_report/3` -> `Ledger.terminalize/4` on
     the settled row; the store does not answer in time. `write_failed/5` ->
     `note_failure/4` marks the call `:maybe_landed` and schedules try 2.
  5. `MRetry`: try 2 answers `:already_terminal`; `already_terminal/4` finds
     `:maybe_landed`, and `landed_late/3` -> `after_terminal/3` ->
     `post_terminal/2` runs the closer (`Telemetry.run_end/1`, a second
     `run_end`) and a second `Delivery.hand_off/2`, which sends the report again.
  The owner's stop first and the worker's claim then refused by its guard is the
  same path. With the fix, step 4 writes nothing: the call was closed while
  tracked.
- **Path in check 31 (a second hang-up):**
  1. to 6. `Submit`, `WDispatch`, `CreateLeaves`, `CarrierTakesCreate`,
     `WCreateAnswered`, `WRecord`: the call is live with its session recorded
     and no hang-up counted.
  7. `WDies`: the worker dies.
  8. `MDown`: `down/3` -> `settle/3`: `closure_unconfirmed` with a cleanup wanted
     (`cleanup_attempts == 0`); the store refuses the write, and try 2 is
     scheduled.
  9. `OwnerCancel`: the row is untracked: `stop_untracked/3` -> `settle_row/3`
     settles it; the write lands, `write_landed/3` clears the call's kind, and
     `after_terminal/3` runs the closer and `request_cleanup/3`: counted (1), the
     task started.
  10. `MCleanupSends`: the first hang-up leaves.
  11. `MRetry`: the old try 2 times out on the settled row: `:maybe_landed`,
      try 3 scheduled.
  12. `MRetry`: try 3 answers `:already_terminal`; `landed_late/3` ->
      `after_terminal/3` with the old op's cleanup wanted: the closer again, and
      `request_cleanup/3`'s count passes (2 of 3).
  13. `MCleanupSends`: a second hang-up leaves.
  With the fix, step 11 drops the retry unrun: the call was closed at step 9.
  Under the decision of 30 November 2026 the check meets the rule one step
  sooner: step 12's cleanup starts while step 9's is still awaited.
- **One finding, two checks:** one root explains both. `landed_late/3` could
  not tell "my write landed" from "the row was already settled", because the
  failure kind it read was the call's, set by any timed-out try, and the retry
  that read it was a timer no other write cancelled. The same root also lost
  a cleanup the other way round, which no check of the old spec showed: a
  write refused, then the owner's stop timing out and landing with a cleanup
  wanted, and the first write's retry closing the call as itself, with none
  (witness 55 is that path under the fix, closed as the stop).
- **What it needs:** a store that refuses or does not answer a terminal write
  during the few seconds of a retry chain (1, 2, 4 and 8 s apart), and a second
  writer of the same row inside it: the owner's stop, or the off switch, which
  stops rows the same way. Low.
- **Cost:** the owner's report sent twice, the run's `run_end` emitted twice,
  and a second hang-up request to OpenAI, which documents nothing about one. With
  failed sends, the second hand-off also sent a report the delivery worker had
  ended `delivery_unconfirmed`, and its failure reset `delivery_attempts` to 1.
- **At the root:** a retry must run only while its call owes a write, and a
  write that finds the row settled must close the call only as the write that
  settled it. The README proposed a re-read of `cleanup_attempts` as well;
  removing the misattribution alone closes both paths, and the count is left
  as it was.
- **Tests:** `manager_test.exs`, describe "a ledger that does not answer":
  "a call the owner's stop ended is closed once, whatever its worker's report
  meets" (before the fix, two closers and two sends); "a retry of a write
  another write settled is dropped, on openai_live" and "on xai_realtime: one
  closer, one hang-up" (before, two of each); "a write that landed unseen is
  closed as itself, whichever write's retry finds it" (before, no hang-up);
  "a stop that did not land is never taken for the write that did", "a write
  spent at its bound leaves another write's retry of the same call to land"
  and "a stop that timed out but landed is closed once, by its worker's
  report".

## Done

Fermix has nothing left to do: no worker runs, the Manager's mailbox is empty and
no retry timer is armed (a retry for a closed call fires and is dropped), no
cleanup task runs and no cleanup try is armed, and every modelled report is `written` or
`delivery_unconfirmed`. OpenAI may still hold a call nothing can end
(witnesses 15 to 18), or a request it has not acted on; that is for the
properties to judge. With marks the store keeps refusing, the row stays
pending and the delivery worker writes its held mark again on every tick, a
cycle of steps rather than a stop.

Fairness is only on what Fermix drives: each worker's continue, timers and own
messages; its tasks' and the Manager's cleanup tasks' steps, each request and
its answer within the request's own bounds (`TaskStep`, unless `TasksHang`);
the Manager's messages, its retry timers and its cleanup's; the hand-off, the
clock past a lease or a held mark's backoff, the delivery ticks, and the
worker's window, whose passing is strongly fair: it is enabled once at each
further try, and with only weak fairness a store that refused every count
would keep the worker trying for ever, which the code's window ends. OpenAI,
the carrier, the owner and crashes get none. The worker's watchdogs are enabled only with
`TasksHang`: a create's own bounds (75 s) end before its 90 s watchdog, while
a hang-up's (30 s) equal its 30 s watchdog, so that one can fire first with
nothing hung (see What it assumes).

## Bounds

`HangupCap`, the hang-up requests a session gets, is the code's
`Limits.max_hangup_requests/0` (three) bounded for the checks, as
`MaxWriteAttempts` bounds the terminal write's five tries. Scene 25, the
hang-up rule's, the checks that cover it (11, 26 to 28, 30, 31, 57), its
witnesses (29, 54, 55) and the hang-ups' (15 to 18, 23, 58 to 60) run with
the code's three; scene 01 and the checks that
cover it with one, where no hang-up is repeated; every other check with two.
So what the runner proves of a repeated hang-up it proves at the code's cap,
for one call with every fault; for two calls it rests on scene 01 at a cap
of one and on the runs by hand below.

Check 01: two requests, three starts, two call ids, one worker death, one
Manager crash, one owner's stop, one hang-up a session: 742,715 distinct
states. Check 24: 788,369. Check 25: one call, two starts, three tries of a
terminal write, three hang-ups a session: 163,539 (69,893 with two). Check 32: 6,891. Check 38:
11,223. Check 39: 8,498. Checks 45 and 46: 22,918. Before the decision of
30 November 2026 they were 758,903, 643,561, 28,331, 2,419, 3,987, 3,157 and
8,589; check 01 with two hang-ups a session, `HangupsFail` off as it is,
grows to 1,850,779, and on the same busy machine took 92 s where the export's
took 40 s.

Each `holds` check was also run by hand with one more of each entity, and
the hang-up scenes with the code's own cap:
- 01 with two worker deaths, two Manager crashes and two stops holds over
  2,875,443 distinct states. With two hang-ups a session it holds over
  1,850,779, with the code's three over 3,440,139 (three minutes and a
  quarter), and with two and refused hang-ups as well, the scene as it stood
  before the decision, over 4,485,771 (six minutes on a busy machine). Two
  calls with refused hang-ups at the code's three were not run.
- 24 with two worker deaths and two stops holds over 2,209,435. The whole of
  scene 01 with the owner's release (the worker's refused writes, refused
  hang-ups and dropped connections included, one hang-up a session) holds
  over 2,623,837, in two minutes and forty seconds on a busy machine, past
  the runner's bound per check.
- 25 with four hang-ups a session, one more than the code's, holds over
  333,655 distinct states. With two worker deaths, two Manager crashes, two
  stops and four tries of a terminal write, at the code's three, it holds
  over 968,563 (412,027 with two). Retries are kept one per
  call and source (`Srcs`), which is exact while each source writes once per
  call; with two stops, the second stop's failed write overwrites the first
  stop's pending retry, where the code keeps both timers, so this run explores
  fewer retries than the code makes.
- 32 with two requests, three starts and two call ids holds over 271,807
  distinct states with one hang-up a session; with two it was past 1,130,000
  states and still running at ten minutes, and was stopped.
- 38 with two requests, three starts and two call ids holds over 4,485,771.
- 32 and 38 as they are, with the code's three hang-ups a session, hold over
  15,777 and 24,583.
- 39 with two worker deaths and two stops holds over 13,991 distinct states.
- 45 and 46 with two worker deaths and two stops hold over 37,875.

The liveness check 32 also holds with each of the 16 settings of
`CreateAnswersLost`, `HangupsFail`, `TasksHang` and `SidebandsDrop`.

Scene 45 with one Manager crash breaks `ReportSendsBounded` (4,811 distinct
states): a restart of the subtree ends the delivery worker, the marks it held
go with it, and the one that starts again counts from the row, so a report
whose marks the store keeps refusing can be sent past three, by at most what
the row has not counted, once per restart. That is the fix's stated limit:
the bound holds for each run of the delivery worker.

## Not modelled

- The keypad, backend turns, the opening line, the wait for speech, the
  transcript and its bound, progress (`ringing`, `active`, `closing`: one live
  status here) and usage records: none writes a guard the rules read, and each
  is a record the worker logs and goes past.
- The outcome reading's content and its watchdog: the reading ends in the one
  report either way (`WReport`). A carrier's call failure reports `failed` only
  with `session.closed` (`end_report.ex:69`), so it is folded into `ended`.
- Readiness, credentials and the prompt refused at dispatch: `failed` with
  nothing claimed, the same as a claim the row refuses.
- A worker whose start fails (`start_failed/3`): `failed` with nothing dialed,
  as a worker that dies before its claim.
- An admission the store refuses: the transaction writes nothing, so it is a
  start that changes nothing. An admission the Repo did not answer: it is
  `skip_when_late`, and a row it committed late is failed undispatched with no
  worker started (`admission_unanswered/2`), so nothing can dial it; ExUnit
  covers it ("an admission it committed late is refused, and the row fails with
  nothing dialed").
- An end report the ledger refuses as invalid is settled by the row
  (`refused_end_report/3`, `run_terminal/3`): a settle like a lost worker's.
- The off switch (`disable/1`) and the orderly stop's drain (`drain/1`): per row
  each is the owner's stop (`cancel_row/3`), and after the drain's bound a stop of
  the tree, whose rows the next boot settles as after a crash
  (`worker_gone/3` leaves them while stopping).
- The hang-ups of the engine's stop. There every hang-up request of the call
  shares one wait, `Limits.shutdown_hangup_wait_ms/0` (3 s): the first, or
  one outstanding when the stop comes, has all of it, a further one only
  what is left of it from the call's first try (`hangup_wait_ms/2`,
  `call.ex:1129-1133`), and none is armed or made once less than
  `Limits.shutdown_hangup_min_wait_ms/0` (500 ms) would be left
  (`resend_in_window?/1`, `next_hangup/1`, `call.ex:1156-1173`); a stop that
  comes between two tries drops the next (`engine_stops/1`, `call.ex:992-996`).
  So a call's end fits the drain's bound, the hang-up wait, the terminal
  drain and a second for the report (`limits_test.exs`, "the orderly stop's
  drain fits the smallest stop window the engine runs under"). It is time,
  which the model does not keep, and it sends fewer requests than the model
  explores, never more. ExUnit holds it: `call_test.exs`, describe "the
  hangups of an engine stop" (a request that fails at once or at 500 ms is
  asked once more and waited for only the 1,000 or 500 ms left; one that
  fails at 501 ms or 1 s is followed by none; a try that comes due too late
  is neither counted nor sent; a request after a hang-up outstanding when
  the stop came, or after a first try the store did not count, gets what is
  left from the first; a stop between two tries drops the next), and
  `drain_test.exs`, "a hangup refused a second into the stop is followed by
  none, and the call is drained".
- The worker's window as a span of time: it passes at the start of a further
  try, never before the first answer (see What it assumes); and the spacing
  of the worker's tries and the Manager's, which only delay them.
- Which answer a hang-up gets beside what OpenAI does with it: an answer that
  says it was taken, or that failed, comes whatever OpenAI does with the
  request, so every pairing is explored. A hang-up that reached OpenAI is
  counted when it leaves; OpenAI acting on it later, or not at all, is
  `CarrierTakesHangup`, and a request that reaches a session already closed
  acts on nothing and is not kept. A late acceptance after the worker's own
  answer is the same step.
- A boot's cleanup count that fails (its retry would be the one any refused
  count gets): it ends with fewer requests, never more. The Manager's
  cleanup try whose read of the row the store refuses or does not answer is
  modelled, as the count it refuses: `retry_cleanup/3` sends nothing and
  arms the next try while the tries allow (`MRetryCleanup`).
- The owner's stop with the store refusing or not answering
  (`stop_unanswered/3`), a refused owner's release, and failing reads
  (`get_for_owner`, the settle's read: retried, it decides the same, since
  nothing else writes the row of a worker that is gone). An unanswered stop is
  the one write whose timeout may not land (its guard is `admitted`, and the
  worker's claim can come first): the fix keeps it as the call's landing until
  a read finds the row open (`row_open/2`), so its worker's report or the
  settle of its exit closes the call as the stop's, or drops it. Here every
  timed-out write meets an open row only if it lands, so no read finds a kept
  landing wrong; ExUnit covers it ("a stop that did not land is never taken
  for the write that did", "a stop that timed out but landed is closed once,
  by its worker's report").
- One row's write failing inside a boot reconciliation that settles others: the
  scan fails, or every row is settled.
- A Manager death between a terminal write that landed and its cleanup count
  leaves the row terminal with no hang-up, and so does a settle's write that
  times out on its last try (`write_failed/5` at the bound keeps no landing, so
  no later answer closes the call): `closure_unconfirmed` with nothing to end
  the call, the states of witnesses 15 to 18 by another way.
- A write that timed out and that the store then refused. The Manager keeps
  it as the call's landing all the same; if a later write of the call then
  times out and lands (a retry with no read before it), the answer that finds
  the row settled closes the call as the kept write: once, from the row, but
  with the kept write's cleanup or none, where the write that landed may
  have decided otherwise. Never a second closer or hand-off, and the
  hang-ups within the cap. It needs two writers of the row inside one retry
  chain and both faults.
- The read after a late landing (`landed_late/3`) failing: the record of the
  call's failed writes is already dropped, so the call is not closed by this
  Manager: no closer, no cleanup hang-up, and its report goes out from the
  delivery worker once the lease ends, as a repeat. As before the fixes.
- The cleanup's recorded error (`record_cleanup_error/3`), retention
  (`prune/4` deletes only terminal rows that no longer hold the slot), and the
  slot fact published for turns (`slot_held?/2`).
- The day's limit of twenty attempts: `Counts` says what the limit counts.
- The carrier's one-channel limit (an owner's setting at Telnyx): a second call
  placed while the first is up would be refused there.
- A restart between a delivery tick's send and its mark: the DeliveryWorker is
  after the Manager, `CallSupervisor` and the transports' own processes in
  `:rest_for_one`, so a crash of any of them there sends the report once more.
  The report checks run without restarts; a restart ends the held marks
  (`MCrash`; see Bounds).
- The tick's limit of `Limits.max_reports_per_tick/0` rows, oldest first: a
  held mark is dropped only when a read that came back whole no longer lists
  its row (`forget_settled/2`), so a row a full read left out keeps its mark.
  The model has one report, which nothing else writes while a mark is held;
  ExUnit covers it ("a row a full tick leaves out keeps its held mark, and is
  not sent again").
- The hand-off lease lapsing (a sleep, a clock jump) and the continuation's
  dispatch beside the inline send: `harness_delivery` models both for the same
  shared send; here the hand-off is one send.
- A second Manager or a second engine on the home: `engine_boot`.
- The second carrier profile, `telnyx_credential_grok_v1` (Grok, with Fermix
  itself the telephone, `Grok.Transport`; `carrier_profile.ex:34-42`,
  `108-121`). A section whose `engine` is `xai_realtime` selects it
  (`Config.profile/1`, `config.ex:103-111`), and a row keeps the profile it
  was admitted on. The model is the default profile's rows only. What the
  code at this commit says differs for a Grok row:
  - **Its slot's bounds** are its own: `Limits.slot_hold_ms/1` reads the row's
    profile, and Grok's limits are 3 min ringing and 10 min connected,
    "unmeasured placeholders, to be set from a real call's measurements"
    (`carrier_profile.ex:34-42`, `119-120`), against GPT-Live's 3 min and 2 h.
    `SlotExpires` would need each row's own bound. Its create's wait is the
    bridge's `Limits.max_place_wait_ms/0` (`limits.ex:444`, `grok/transport.ex:302`)
    inside the worker's same 90 s watchdog, so the owner's release of a call
    whose placement is unknown waits the same 90 s from the claim on both
    engines.
  - **Who holds the call:** Fermix, not the vendor. The call's audio runs
    through a bridge of Fermix's own (`Grok.Session`), and "a bridge that is
    gone has ended its call with its own process", so "a call cannot outlive
    the process that carries its audio by more than the carrier's own no-audio
    timeout" (`grok/transport.ex:22-30`). The far side the spec models,
    OpenAI holding the session past Fermix, is GPT-Live's alone.
  - **Its cleanup hang-up** finds the bridge by session id and, for one that is
    gone, answers that there was nothing to end with nothing sent:
    `Grok.Transport.cleanup_hangup/2` -> `hang_up/2` -> `{:ok, {:already_ended,
    nil, _}}`, so `:ok` (`grok/transport.ex:213-218`, `310-320`). The count
    before it, the cap, the tries and the one cleanup per call the CALL-4 fix
    keeps are the same (`request_cleanup/3`, `cleanup_answered/3`).
  - **Its hang-ups' answers** are read by the same rule
    (`CallTransport.hangup_again?/1`): a bridge whose call is up takes the
    hang-up (`{:ok, :accepted}`) and its first cause stands, so a repeat asks
    its leg nothing more (`Grok.Session.hang_up/2`); a bridge that did not
    answer in time or went down is `{:unknown, :bridge_timeout}` or
    `{:unknown, {:bridge_down, kind}}`, tried again; a wiring that refuses is
    `{:not_sent, reason}` each time, tried to the cap. What ends a call that
    never closes is the bridge going: the worker's drain ends in `close/1`
    and a bridge it gave up attaching to in `stop/1`, and the leg's port
    closes with it (ExUnit: "a hang-up taken and the call never closing:
    asked once, the bridge ended at the drain", "the session's hang-ups
    spent: none sent, the bridge ended at the drain").
  - **Its transport** reports the carrier's call id with the session
    (`Grok.Session`), so the refusal in CALL-1's second trigger is reachable on
    it; sends the voice's own `finish` (`Grok.Conversation`), which begins the
    end as `WEnds` does; closes the session on its own for its close
    words (`voice_lost`, `no_media`, `voice_overrun`, and `call_failed`,
    `busy`, `declined` for a call the carrier refused or nobody took,
    `Call.Ending`), each a `session_closed` event; reports a failure the
    phone helper found itself as a `call_failed` that names it
    (`carrier_unanswered`, `carrier_connection_lost`, `encryption_not_agreed`,
    `audio_not_agreed`, `Call.Ending.failed_cause/1`), with no close after it,
    so that row's end is unconfirmed; and tells the worker when the called
    party starts to speak (`remote_speech_started`), which counts as their
    first words do and is no step of the model (the opening is not modelled).
  - **Its processes** run under `Grok.Supervisor`, one more group of the
    phone-call subtree after `CallSupervisor` (`supervisor.ex:22-29`, `99-107`).
- The voice's own `finish` on GPT-Live: its transport never sends one
  (`OpenAILive.Events` has no such event), so it is one more cause folded into
  `WEnds`.
