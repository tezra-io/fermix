# phone_call: one outbound call, from admission to its settled row

Models one outbound phone call (M94) from the moment the Manager admits it to
the moment its ledger row is settled, and the report that tells the owner how
it went. Four owners each see their own phase of the same call:

- the **ledger row** (`phone_calls`, behind the single `Memory.Repo` writer):
  its status, whether the provider's session id and its closure are recorded,
  the hang-ups it counts, whether its slot is released or expired;
- the call's **temporary worker** (`PhoneCalls.Call`) and its tasks:
  dispatching, creating, recording the session, live, counting its hang-up,
  hanging up, draining, finalizing;
- the **Manager** (`PhoneCalls.Manager`): which calls it tracks, its mailbox of
  end reports and DOWNs, the retry timers of the terminal writes that failed and
  the failure kind it keeps per call, its cleanup tasks, the closer it runs, and
  whether it has reconciled since it started;
- the **far side**: OpenAI's session for the call (none, live, closed), a
  create on its way there, the hang-up requests that reached it and that it has
  not acted on yet, and whether the create window has passed.

The scene: one call slot, two requests (each a request id and a brief), one of
them sent twice, the create and the hang-ups that reach OpenAI, and a create
that OpenAI places after its worker stopped waiting for the answer. Workers die
at any step, before and after each request that reaches OpenAI; the Manager dies
and restarts; the store refuses a write (an error, nothing written) or does not
answer it (a timeout, written all the same) wherever the code handles either;
an answer OpenAI sent is lost; OpenAI refuses a hang-up; a task hangs past its
own request bounds; the call's connection drops; the owner stops a call or confirms that
an unresolved one ended.

What it is about:
- every write of the row and which are guarded on the row's state. The
  dispatch claim moves only an `admitted` row; a terminal write only a
  non-terminal one; the closure only a live one; the slot release only an
  uncertain one. The session record checks only that the row has no session id
  and is past `admitted`, and the hang-up count and the report's mark check
  nothing about the call's progress;
- that an uncertain end (`dispatch_unknown`, `closure_unconfirmed`) is never
  shown as a confirmed one (`ended`, `failed`), and keeps the slot while OpenAI
  may still have the call;
- the Manager's terminal writes, each failed one retried on its own timer, and
  what a retry does when another write settled the row meanwhile;
- the one hang-up a session gets, and the states in which OpenAI keeps a call
  that nothing will hang up;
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
  of its row.
- **No session starts after the create window**, the dispatch claim plus
  `Limits.max_create_wait_ms/0` (90 s), which `Limits` calls "the latest a
  provider session can start after the dispatch claim". This is Fermix's own
  wait: `Limits.create_response_wait_ms/0` says the vendor's own initialization
  timeout "is undocumented in length". `CreateWindowPasses` (or the worker's
  watchdog, which fires at that moment) drops a create still in flight.
- **One carrier profile**, `telnyx_credential_v1`: GPT-Live dialing out
  through the owner's Telnyx connection, the default (`carrier_profile.ex:32`).
  It is the one `Config.profile/1` returns for a section that never chose an
  engine or chose `openai_live` (`config.ex:103-108`), and so the one
  admission stamps on that section's rows; its transport is
  `OpenAILive.Transport`. Every bound and step below is that profile's.
  `CarrierProfile` also certifies Grok's (`telnyx_credential_grok_v1`), which
  a section whose `engine` is `xai_realtime` selects, and whose rows this
  spec does not model (see Not modelled).
- **An uncertain slot expires only once its worker and the Manager's cleanup
  tasks are gone, and by then OpenAI has ended the call.** `slot_expires_at` is
  the dispatch claim plus `Limits.slot_hold_ms/1` of the row's profile: the
  create window and the profile's own ringing and connected limits
  (`provider_ringing_limit_ms` and `provider_connected_limit_ms` in
  `CarrierProfile`, 3 min and 2 h for GPT-Live). A worker lives
  minutes at most. `SlotExpires` closes a live session and drops any request
  OpenAI has not acted on, which is the claim `Limits` makes about OpenAI.
- **A task's requests have their own bounds.** `Net.HttpClient.request_once/3`
  waits at most 15 s for a pooled connection (`{:not_sent, _}`,
  `http_client.ex:86`, `132`), then the request's `receive_timeout`
  (`{:unknown, _}`: 60 s for a create, 15 s for a hang-up, `openai_live.ex:316`,
  `329`, `limits.ex:376`, `381`). The create watchdog's 90 s is longer than a
  create's 75 s, so it fires only for a task still running past them; the
  hang-up watchdog's 30 s (`Limits.hangup_wait_ms/0`, `limits.ex:169-172`)
  equals a hang-up's 15 s and 15 s, so it can fire first with nothing hung.
  `TasksHang` lets a task still be running when its watchdog fires, for
  either. With it off, a task's steps are fair and the watchdogs never fire;
  every check sets it `TRUE`.
- **The owner confirms an end only when the Telnyx portal shows no call in
  progress** for it. The model's owner never confirms a call the portal shows
  live. The carrier's one-channel limit, which the setup asks the owner to set
  and which `Management.PhoneCalls.confirm_ended/2` names as the bound on a
  wrong confirmation, is not modelled.
- **The report's hand-off ends inside its lease** (`Limits.handoff_lease_ms/0`,
  120 s, against at most 85 s of hand-off). The report checks also assume the
  terminal write is answered: a retried write runs a second hand-off (CALL-4)
  inside a retry chain of about 40 s, and the model has no clock that keeps the
  120 s lease from ending before it (see Bounds). `harness_delivery` models the
  same lease lapsing.

The modules it describes:
- `PhoneCalls.Manager`: admission (`admit/2`, `admit_row/2`,
  `start_admitted/3`, a `:temporary` child spec it builds itself), every
  terminal write (`write_terminal/4`, `run_terminal/3`, `after_terminal/3`,
  `already_terminal/4`, `landed_late/3`, `write_failed/5`, `note_failure/4`,
  `schedule_write/5`), the closer and hand-off (`post_terminal/2`), a lost
  worker settled by what its row proves (`down/3`, `lost_worker/3`, `settle/3`),
  its cleanup hang-up (`request_cleanup/3`), boot reconciliation
  (`handle_continue(:reconcile)`, `reconcile/1`), the owner's stop
  (`cancel_row/3`, `stop_tracked/3`, `stop_untracked/3`) and the owner's release
  (`release_on_owners_word/4`).
- `PhoneCalls.Call`: `dispatch/1` and the claim, `start_create/2` and the create
  watchdog, `created/2`, `session_created/3` and the session record with the
  carrier's call id, the call's connection, `begin_end/3` from each of its
  causes (the voice's own `finish` among them, `voice_finished/2`) through
  `request_hangup/1` (the count, then the one hang-up), `drain_or_finalize/1`, `session_closed/2` and the closure record,
  `report/5`. `Call.EndReport.build/1` decides the reported status;
  `Call.Tasks` the watchdogs' expiry.
- `PhoneCalls.Ledger` and `Memory.Repo.PhoneCallsSql`: every write of the row
  and its guard, the unique index on the request and its brief, the slot rule
  (`@holds_slot_sql`) and the day's attempts (`attempts_left/3`).
- `PhoneCalls.Supervisor` (`:rest_for_one`: CallRegistry, HandoffSupervisor,
  Manager, CallSupervisor, the transports' own processes from
  `CallTransport.children/1`, DeliveryWorker) and `PhoneCalls.CallSupervisor`.
  The transports' processes (Grok's bridges, under `Grok.Supervisor`) come
  after the workers, so the order the spec relies on, the Manager before
  `CallSupervisor`, is the same.
- `PhoneCalls.CallTransport`, the seam a worker reaches its engine through
  and the dispatch of the Manager's cleanup by the row's profile
  (`cleanup_hangup/2`); `OpenAILive.Transport`, the transport GPT-Live's
  profile names; `OpenAILive` and `Net.HttpClient.request_once/3`: one create
  and one hang-up per request, never retried, and the answers each can give
  within its own bounds.
- `PhoneCalls.CarrierProfile` (the certified profiles and their limits) and
  `PhoneCalls.Config.profile/1`, which picks a row's profile at admission.
- `PhoneCalls.Delivery` (`hand_off/2`, its one send and its mark) and
  `PhoneCalls.DeliveryWorker` (the tick, one send per due report and its mark).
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
  its retry (`write_terminal` through `clear_failure`, `refused_end_report`),
  `post_terminal`, settling, the cleanup hang-up, the owner's stop
  (`stop_unanswered` included) and release, reconciliation, `untrack` and
  `untracked`;
- `phone_calls/supervisor.ex` and `phone_calls/call_supervisor.ex`, whole;
- `phone_calls/ledger.ex`, by function: the writes the spec models with
  `terminal_fields` and `check_outcome`, the reads it relies on (`get`,
  `get_for_owner`, `unsettled`, `pending_reports`), `holds_slot?`, `terminal?`,
  `unexpired?`, `cap` and `call`;
- `memory/repo/phone_calls_sql.ex`, by function and attribute: `handle`, every
  modelled write with its guard and refusal, `insert`, `advance`,
  `attempts_left`, `slot_free`, `@holds_slot_sql`, the status lists,
  `@table_body`, `@index_sql` and `@terminal_columns`;
- `phone_calls/limits.ex`, by function: the bounds the spec relies on (the
  slot, the create window, the request timeouts, OpenAI's limits, the hang-up
  counts, the write and report attempts and the retry's base wait, the drain,
  the tick, the hand-off lease);
- `phone_calls/call_transport.ex`, by function: `cleanup_hangup`, `wired`;
- `phone_calls/openai_live/transport.ex`, by function: `create_session`,
  `hangup`, `cleanup_hangup`, `send_hangup`, `cleanup_key`;
- `phone_calls/openai_live.ex`, by function: `create_session`, `hangup`;
- `phone_calls/carrier_profile.ex`, by function and attribute: `@profiles`,
  `fetch`, `fetch!`, `default`;
- `phone_calls/config.ex`, by function: `profile`, `credentials`;
- `net/http_client.ex`, by function and attribute: `request_once`,
  `classify_once`, `@pool_checkout_timeout_ms`;
- `phone_calls/delivery.ex` and `phone_calls/delivery_worker.ex`, by function:
  the hand-off, its text, the tick, each send and each mark;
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
| `HangupsFail` | environment | OpenAI refuses a hang-up, or a hang-up never leaves |
| `TasksHang` | environment | a task is still running when its watchdog fires: a create past its own bounds, a hang-up at its 30 s watchdog, which equals its own bounds; the worker's create and hang-up watchdogs can fire |
| `SidebandsDrop` | environment | the call's connection (GPT-Live's sideband) drops or never attaches |
| `OwnerCancels` | environment | the owner stops a call (`MaxCancels`) |
| `OwnerReleases` | environment | the owner confirms an unresolved call ended |
| `ReportSendsFail` | environment | a report's send fails or is not confirmed |
| `MarksFail` | environment | the store refuses a report's mark |
| `OneRowPerRequest` | mechanism | one row per request id and brief: admission's own lookup (`PhoneCallsSql.admit/3`, `phone_calls_sql.ex:434-442`) and the unique index on `(request_id, mandate_hash)` (`@index_sql`, `phone_calls_sql.ex:179-180`); `FALSE` removes both |
| `ReplayAnswersExisting` | mechanism | the lookup alone answers the same request and brief with the call already made (`phone_calls_sql.ex:437-438`); `FALSE` leaves the slot check or the index to refuse the repeat |
| `ClaimGuarded` | mechanism | the dispatch claim moves only an `admitted` row (`claim_dispatch/3`, `phone_calls_sql.ex:503`) |
| `UncertainHoldsSlot` | mechanism | an uncertain row holds the slot until released or expired (`@holds_slot_sql`, `phone_calls_sql.ex:95`) |
| `UnknownCreateUncertain` | mechanism | a create whose answer was lost is reported `dispatch_unknown` (`EndReport.status/1`, `end_report.ex:67`); `FALSE` reports it `failed` |
| `ClosureNeedsEvidence` | mechanism | a known session with no `session.closed` is reported `closure_unconfirmed` whatever the hang-up answered (`end_report.ex:68`); `FALSE` reports it `ended` |
| `SettleNeedsSession` | mechanism | a lost worker's claimed row with no session id is settled `dispatch_unknown` (`Manager.settle/3`, `manager.ex:1006-1007`); `FALSE` settles it `failed` |
| `RestForOne` | mechanism | a Manager crash ends every worker before its successor reconciles (`PhoneCalls.Supervisor.init/1`, `supervisor.ex:99-107`); `FALSE` leaves the workers running with a dead Manager's pid |
| `CountsBeforeHangup` | mechanism | the worker counts its hang-up on the row before sending it (`request_hangup/1`, `call.ex:1046`) |
| `CleanupOnlyIfNoneCounted` | mechanism | the Manager's settle wants a cleanup hang-up only for a row that counts none (`unconfirmed_end/3`, `manager.ex:1036`) |
| `DropsAlreadyTerminal` | mechanism | a write that finds the row already terminal is dropped, unless a try of the call's writes timed out (`already_terminal/4`, `manager.ex:802`); `FALSE` runs the closer for every such answer |
| `UnknownCounts` | mechanism | a `dispatch_unknown` row counts toward the day's attempts (`attempts_left/3`, `phone_calls_sql.ex:475`) |
| `LostWorkerSettled` | mechanism | a worker's DOWN with no end report settles its row (`down/3`, `lost_worker/3`, `manager.ex:945-977`); `FALSE` only drops the monitor |
| `ReconcilesAtBoot` | mechanism | the restarted Manager settles every non-terminal row (`reconcile/1`, `manager.ex:1311-1316`) |
| `CreateWatchdog` | mechanism | the worker stops waiting for a create task at `Limits.max_create_wait_ms/0` (`call.ex:411`, `1245`) |
| `DrainBounded` | mechanism | the worker waits for `session.closed` only `Limits.terminal_drain_ms/0` (`call.ex:1105`, `1259`) |
| `AttemptsCapped` | mechanism | the delivery worker marks a report `delivery_unconfirmed` at the attempt cap (`DeliveryWorker.failed/4`, `delivery_worker.ex:163`) |
| `MarksSentReport` | mechanism | a sent report is marked `written` (`delivery.ex:184`, `delivery_worker.ex:154`) |

`Reports` names the calls whose report is modelled. The checks of the call
itself leave it empty: a report starts at the terminal write and touches
nothing the call's rules read. The report checks use a scene of one call.

## What holds

Four scenes:
- **01** is two requests, one of them sent twice, two call ids: one worker
  death, one Manager crash, one owner's stop, worker writes the store refuses
  or does not answer, lost create answers, refused hang-ups, tasks that hang,
  dropped connections. The Manager's writes are answered here; the owner releases
  nothing (see CALL-3).
- **25** is one call with every fault the Manager's writes can meet: terminal
  writes, cleanup counts and the boot scan refused or unanswered, each failed
  write retried on its own timer, three tries. Two rules of scene 01 do not hold
  here (CALL-4).
- **32** is one call while the store answers, with crashes, lost answers,
  refused hang-ups, tasks that hang, dropped connections and the owner's stop: the
  liveness scene.
- **39** is one call and its report, with failed sends, no restarts and the
  terminal write answered.

Scenes 25, 32 and 39 have one request and one call id, so a second start only
replays the first and nothing ever reads a released slot: they run with
`OwnerReleases = FALSE`.

| Rule | Claim it checks | Holds in | Needs | Does not hold in |
|---|---|---|---|---|
| `OneCreatePerRequest` | "A mandate is dialed at most once" (`Limits`); the same request with the same brief "answers the call it already made, whatever holds the slot" (`PhoneCallsSql.admit/3`) | 01 | `OneRowPerRequest` (02) | |
| `RepeatAnswered` | "The same request again answers its existing call with `reused: true`" (`Manager.start_call/2`) | 01 | `ReplayAnswersExisting` (03) | |
| `NoTwoLive` | one call slot, and "the slot never frees while the provider could still hold the call" (`Limits.slot_hold_ms/1`): no two calls live, or able to become live, at OpenAI at once | 01 | `UncertainHoldsSlot` (04) | 01 with the owner's release (CALL-3) |
| `LiveCallHoldsSlot` | an uncertain call keeps the slot "until the owner's release or the bound": a call OpenAI has, or may still place, holds the slot | 01, 25 | `UncertainHoldsSlot` (05), `ClosureNeedsEvidence` (06, 26) | |
| `ConfirmedEndIsTrue` | "The status says what is known about the remote call, never more" (`Call.EndReport`): an `ended` or `failed` row is never written for a call OpenAI has or may still place | 01, 25 | `ClaimGuarded` (07), `UnknownCreateUncertain` (08), `SettleNeedsSession` (09, 27) | |
| `SessionNotOnSettledRow` | proposed rule: a session id is written only onto a row that is not settled | 01, 25 | `RestForOne` (10, 28) | |
| `OneHangupReachesCarrier` | "One hangup request that may reach the provider, per session ... never repeated, by anyone" (`Limits`) | 01 | `CleanupOnlyIfNoneCounted` (11), `CountsBeforeHangup` (12) | 25 (CALL-4, check 31) |
| `OneCloser` | the Manager "writes the terminal row once, leasing the report to the hand-off ..., emits the closer, and runs the hand-off" (`PhoneCalls.Manager`) | 01 | `DropsAlreadyTerminal` (13) | 25 (CALL-4, check 30) |
| `DialedCounts` | "An attempt is a row that may have dialed" (`attempts_left/3`): a call OpenAI placed counts toward the day's attempts | 32 | `UnknownCounts` (33) | 32 with the worker's writes refused (CALL-1) |
| `EveryCallSettles` | proposed rule: every admitted call's row ends terminal while the store answers (a lost worker and a restart are "settled by what the row proves", `PhoneCalls.Manager`) | 32 | `LostWorkerSettled` (34), `ReconcilesAtBoot` (35), `CreateWatchdog` (36), `DrainBounded` (37) | |
| `ReportSendsBounded` | "the failure that reaches `Limits.max_report_delivery_attempts/0` ... nothing sends it again" (`DeliveryWorker`), the hand-off's send counting as the first: at most three sends | 39 | `MarksSentReport` (40), `AttemptsCapped` (42) | 39 with marks refused (CALL-2) |
| `OutboxDrains` | a pending report ends `written` or in "`delivery_unconfirmed`, the row's visible end state" (`DeliveryWorker`) | 39 | `AttemptsCapped` (41), `MarksSentReport` (43) | 39 with marks refused (CALL-2) |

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
  when the second dials.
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
  `phone_calls_sql.ex:528`) names no terminal status, so the write itself would
  land on a settled row and keep its status. It never meets one, because only
  the worker writes the session, the worker writes it while it lives, and
  nothing settles a row whose worker lives: the Manager settles a row on its
  worker's DOWN, at boot after `:rest_for_one` ended every worker, for the
  owner's stop of a tracked call only while the row is `admitted`, and for a stop
  of an untracked row, which has no worker. Check 10 keeps the workers running
  through a Manager crash: the successor's reconciliation settles the claimed
  row `dispatch_unknown`, and the worker, holding the create's answer, records
  the session onto it.
- **One hang-up per session, and one closer, while the Manager's writes are
  answered.** The worker counts before it sends, and the Manager's settle wants a
  cleanup only for a row that counts none. Checks 11 and 12 each remove one: the
  worker's hang-up leaves, the worker dies before its answer, and the Manager's
  cleanup follows it. A write that finds the row already settled is dropped:
  check 13 runs the closer for it, and the worker's report after the owner's stop
  runs the closer and the hand-off a second time. With the Manager's writes
  failing, neither rule holds (CALL-4).
- **The day's attempts.** A dialed call counts while its row is `admitted` or
  `dispatching`, once it is `dispatch_unknown`, or once it carries a session id.
  Check 33 stops counting `dispatch_unknown`: a create whose answer was lost and
  that OpenAI placed counts for nothing.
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
  pending, it is sent again on every tick and never ends). Each tick is its own
  step (`TickPasses`), so a report sent on every tick is a cycle of steps, not a
  stutter, and `OutboxDrains` can fail where the code does not drain.

Witnesses, each defined as "this never happens" and expected `reachable`:
- 14 `Witness_LateCreate`: OpenAI places a create after its worker stopped
  waiting for the answer, inside the create window;
- 15 `Witness_CountedNeverSent`: a worker counts its hang-up and dies before
  the request leaves; the row is settled `closure_unconfirmed`, OpenAI still has
  the call, nothing will send a hang-up (the Manager's settle wants a cleanup
  only for a row that counts none);
- 16 `Witness_CountedNeverSentUnstored`: the same with a session id the store
  refused: the row has no session id, so it is settled `dispatch_unknown`, and
  there is no id to hang up by;
- 17 `Witness_NoHangupEverSent`: with nothing crashing, the worker's hang-up
  count is refused (`request_hangup/1` goes straight to `after_hangup/2`, no
  resend), it reports `closure_unconfirmed`, and the call is up with nothing to
  end it;
- 18 `Witness_HangupFailedCallUp`: with nothing crashing, the one hang-up
  leaves, the call stays up, no `session.closed` comes, and nothing sends
  another;
- 19 `Witness_ReplayAnswered`, 20 `Witness_SlotHeldByUncertain`,
  21 `Witness_SecondCallAfterUncertain`: the repeated request answered with its
  call, a second request refused while an uncertain row holds the slot, and two
  calls dialing in one run with the first ending uncertain;
- 22 `Witness_ClaimAfterCancel`: the owner's stop ends an admitted call, and its
  worker's claim then finds the row ended and sends nothing;
- 23 `Witness_ManagerCleanup`: the Manager's own hang-up for a lost worker's
  session leaves for OpenAI;
- 29 `Witness_StrandedByStore`: a terminal write the store refused at every
  try leaves the row unsettled with no worker, holding the slot until the next
  boot (`write_failed/5`; `Limits.max_terminal_write_attempts/0` is 5, the model
  tries three times);
- 44 `Witness_ReportResent`: a report sent again after a failed attempt, every
  mark landing.

### The one hang-up

Witnesses 15 to 18 are the states in which OpenAI keeps a call that nothing will
hang up: the row is uncertain and holds the slot, so `LiveCallHoldsSlot` and
`ConfirmedEndIsTrue` hold there. The code sends one hang-up request that may
reach OpenAI per session (`Limits.max_immediate_termination_requests/0`) while
its writes are answered; a request that provably never left is sent again inside
the cleanup window, and a count the store refused or did not answer sends
nothing at all and is not tried again. The call then ends when the other side
hangs up or when OpenAI's own limit passes, a little over two hours from the
dial (`CarrierCloses`, `SlotExpires`). The spec models the one request the code
sends today.

## Findings

Every finding below was walked through the code at this commit. None has been
reproduced on a running daemon. To see a counterexample, run
`tla/bin/check.py phone_call` and open `tla/out/phone_call/<check>.txt`.

### CALL-1: a dialed call whose session id the store refused is not counted toward the day's attempts

- **Check:** 38, `DialedCounts`, ten states, in the liveness scene with the
  worker's writes refused.
- **Path:**
  1. `Submit`: `Manager.admit/2` -> `Ledger.admit/3`: the row is `admitted`
     (`phone_calls_sql.ex:434-452`) and its worker starts (`start_admitted/3`).
  2. `WDispatch`: `Call.dispatch/1` claims the row (`claim_dispatch/3`,
     `phone_calls_sql.ex:499-514`): `dispatching`; the one create starts
     (`start_create/2`, `call.ex:406-412`).
  3. `CreateLeaves`, 4. `CarrierTakesCreate`: the create reaches OpenAI, which
     places the call.
  5. `WCreateAnswered`: the task answers `{:ok, %{session_id: _}}` (GPT-Live's
     create carries no carrier call id); `session_created/3` (`call.ex:429-439`)
     calls `Ledger.record_session/4`, which writes the session id and the
     carrier's call id, `nil` here, in one guarded UPDATE
     (`phone_calls_sql.ex:522-538`).
  6. `WRecord`: the store refuses it (an error, not a timeout): nothing is
     written, and `session_not_recorded/2` (`call.ex:452-455`) begins the end.
     `close_call/1`'s advance to `closing` finds a `dispatching` row and changes
     nothing (`advance/4`, `phone_calls_sql.ex:552-562`), and `request_hangup/1`
     counts the hang-up (`call.ex:1045-1054`).
  7. `WCount`: the shortest path has that count refused too, so no hang-up goes
     out and `drain_or_finalize/1` finalizes (never attached). With the count
     landing, the hang-up is sent by the id in hand and the path is longer, to
     the same row.
  8. `WReport`: `EndReport.build/1`: dispatch `:created`, no `session.closed`
     -> `closure_unconfirmed` (`end_report.ex:68`).
  9. `MReport`: `write_end_report/3` -> `Ledger.terminalize/4`
     (`phone_calls_sql.ex:352-354`, `613-620`) moves the `dispatching` row to
     `closure_unconfirmed`. A terminal write never sets the session id
     (`@terminal_columns`, `phone_calls_sql.ex:72-78`).
- **Why it is not counted:** `attempts_left/3` counts
  `status IN ('admitted', 'dispatching', 'dispatch_unknown') OR
  provider_session_id IS NOT NULL` (`phone_calls_sql.ex:471-484`). The row is
  `closure_unconfirmed` with no session id, so a call OpenAI placed is not an
  attempt, and the Manager has no id for a later cleanup.
- **What it needs:** a store error on exactly the session record of a create
  that succeeded. A store that only does not answer records the session anyway
  (the Repo runs the timed-out request before the worker's next one): the
  timeout outcome of `WRecord` writes it, and `DialedCounts` holds through it.
  On a transport that reports the carrier's call id, which GPT-Live's does
  not and Grok's (selected by nothing) does, the ledger also refuses an id it cannot keep, before
  any Repo call (`Ledger.record_session/4`, `ledger.ex:209-229`:
  `{:invalid, :carrier_call_id, _}`), and the call takes the same path to the
  same uncounted row; `Limits.max_carrier_call_id_bytes/0` says so ("the
  session is not recorded and the call is hung up"), and `call_test.exs` pins
  that path ("a carrier call id the ledger refuses is hung up by the session,
  never attached").
- **Likelihood and cost:** low; one uncounted attempt against a cap of twenty a
  day per occurrence.
- **At the root:** `closure_unconfirmed` is written only for a call that had a
  session: by the worker with dispatch `:created`, by the Manager only for a row
  with a session id (`unconfirmed_end/3`, past `settle/3`'s session-id test).
  Counting `closure_unconfirmed` in `attempts_left/3` makes the rule hold. A
  plain defect.
- **Test:** `ledger_test.exs`, describe "the day's attempts": admit up to one
  below the cap of dialed calls, then `Ledger.admit`, `Ledger.claim_dispatch`
  (with `CarrierProfile.default()`)
  and `Ledger.terminalize(id, "closure_unconfirmed", ...)` with no
  `record_session`. That row holds the slot, and `admit_new/3` checks the slot
  before the day's attempts, so first free it: `Ledger.release_slot(id,
  :owner_confirmed, ...)`, or make the last admission at a time past its
  `slot_expires_at` (the claim plus `Limits.slot_hold_ms/1`, about two hours)
  and inside the 24 h window. Then `Ledger.admit` must be refused
  `{:daily_attempts_exhausted, cap}`. Today it is admitted.

### CALL-2: a report whose mark the store refuses goes out again on every tick, uncounted

- **Checks:** 45, `ReportSendsBounded`, ten states; 46, `OutboxDrains`, the
  report never ends.
- **Path:**
  1. `Submit`, 2. `OwnerCancel`: the owner stops the admitted call;
     `stop_tracked/3` fails it undispatched with the hand-off lease
     (`manager.ex:1158-1163`) and `post_terminal/2` starts the hand-off
     (`manager.ex:897-914`). Any terminal row starts the same way.
  3. `HandOff`: `Delivery.hand_off/2` -> `send_inline/2` sends the report
     (`delivery.ex:182-187`), then `mark/3` (`delivery.ex:197-205`) asks for
     `written`; the store refuses the UPDATE, and the refusal is only logged
     (`delivery.ex:203`). The row keeps `report_status = 'pending'`,
     `delivery_attempts = 0` and the lease as its `next_delivery_at`.
  4. `LeaseEnds`: 120 s pass.
  5. to 9. `DwAttempt` and `TickPasses`: each tick (`run_tick/1`,
     `delivery_worker.ex:125-136`) selects the row again: pending, terminal and
     due, with no age limit (`pending_reports`, `phone_calls_sql.ex:409-419`);
     `attempt/3` sends it and `write/3` asks for `written`, refused and logged
     (`delivery_worker.ex:180-188`). The fourth send breaks the bound.
- **Why nothing stops it:** the only count is `delivery_attempts` on the row,
  written by the same refused UPDATE, and a failed send's count
  (`failed/4`, `delivery_worker.ex:159-178`) is refused the same way. Nothing in
  the worker remembers a row between ticks. The resend label
  (`Delivery.text/1`, `delivery.ex:139-143`) also reads the row's count, so
  every copy reads as the first.
- **What it needs:** a store that refuses writes while it serves reads, as a
  full disk does. The report then goes out every 30 s (`Limits.delivery_tick_ms/0`)
  for as long as that lasts.
- **At the root:** the bound on attempts cannot live only in the row the store
  refuses to write. The worker can keep, per row id, the attempts it made in
  this process and stop at the cap, or back off a row whose mark failed. A plain
  defect against the code's own bound; the choice between the two is small.
- **Test:** `delivery_test.exs`, describe "the delivery worker": a due terminal
  row, a store that answers `pending_reports` and refuses `mark_report`, and the
  sink adapter; tick four times; assert at most
  `Limits.max_report_delivery_attempts/0` sends. Today there are four.

### CALL-3: the owner's release can free the slot inside the create window

- **Check:** 24, `NoTwoLive`, nine states, check 01's scene with the owner's
  release.
- **Path:**
  1. `Submit`, 2. `WDispatch`: the first call is claimed at `t`, so its
     `slot_expires_at` is `t + Limits.slot_hold_ms/1` of its profile
     (`Ledger.claim_dispatch/4`, `ledger.ex:175-184`), and its create starts.
  3. `CreateLeaves`: the create leaves.
  4. `WCreateTransportUnknown`: its answer does not come (a closed connection, a
     504, or OpenAI slower than the receive timeout): `created/2` reports
     `:unknown` (`call.ex:423-424`) and the end report says `dispatch_unknown`
     (`end_report.ex:67`). OpenAI may still place the call: "The call may exist"
     (`OpenAILive`).
  5. `MReport`: the row is `dispatch_unknown`, holding the slot.
  6. `OwnerRelease`: the portal shows no call, and the owner confirms the end.
     `release_on_owners_word/4` -> `confirmable/2` asks only that the row be
     terminal and hold the slot (`manager.ex:1392-1398`), and
     `release_slot/4` frees it (`phone_calls_sql.ex:627-636`).
  7. `Submit`: the second request finds the slot free and is admitted.
  8. `WDispatch`: its create starts while the first one's may still be placed.
  The create window has not passed in this path (`CreateWindowPasses` has not
  run): after it, no create can be placed, and a release then frees nothing that
  OpenAI may still have. With `confirmable/2` refusing a release before the
  window ends, check 24 holds (a hand run over 4,166,225 distinct states).
  `windowOver` exists for that fix variant: nothing else reads it but the
  window step's own one-shot guard. The step runs only for a create in flight,
  or in a scene with the owner's release; a call whose worker has left
  `creating` with no create in flight can never get one again, so elsewhere
  the flag would only split states. It is a cut of the state space, not a guard
  of the code: without it scenes 01, 25 and 32 still hold (1,649,739, 56,191 and
  4,129 distinct states). Whoever builds the fix should guard the step on the
  claim rather than on `created[c]`: a claim that timed out and landed, then
  settled `dispatch_unknown` at boot, made no create, would never pass the
  window, and the owner could then never release its slot.
- **What it needs:** a create whose answer is lost before OpenAI placed the call,
  the owner's confirmation inside what is left of the window (at most 90 s from
  the claim), and a new request in that window. Low.
- **Accepted and bounded today:** `Management.PhoneCalls.confirm_ended/2` says
  "If the owner is wrong, a second call can be placed while the first is still
  up, and the carrier's one-channel limit bounds it", and the recovery view tells
  the owner to turn the connection off, which refuses a late call. With the one
  channel set as the setup asks, the second call here is refused by the carrier
  rather than placed beside the first; the spec does not model that limit. The
  difference from that accepted case: here the owner is not wrong. The portal
  shows no call because none has started, and the slot still frees before the
  latest moment the first call could start, the moment the slot's own expiry
  waits out. The bound that limits the harm is an owner's setting at the
  carrier, which the engine neither enforces nor checks.
- **At the root:** `confirmable/2` can refuse a release before
  `dispatch_claimed_at + Limits.max_create_wait_ms/0`. That narrows the window
  rather than closing it: the 90 s is Fermix's wait, and the vendor's own
  initialization timeout is undocumented in length (`Limits`), so the model's
  window, and the fix's check flipping, rest on the same assumption the slot's
  expiry does. What the recovery view says before then is a product decision.
- **Test:** `owner_release_test.exs`: `Ledger.admit`, `Ledger.claim_dispatch`
  (with `CarrierProfile.default()`) at `t0`, `Ledger.terminalize(id, "dispatch_unknown", ...)` at `t0 + 1 s`, then
  `Manager.confirm_ended` at `t0 + 10 s`: it must be refused. Today it is
  released.

### CALL-4: a retried terminal write runs the closer, the hand-off and the cleanup hang-up again for a row another write settled

- **Checks:** 30, `OneCloser`, six states; 31, `OneHangupReachesCarrier`,
  fourteen states; both in scene 25 (the Manager's writes refused or
  unanswered, three tries).
- **The code it rests on:**
  - `schedule_write/5` arms each failed write's retry with
    `state.write_schedule` and drops the timer ref (`manager.ex:848-851`):
    nothing cancels it, so it fires whatever wrote the row since;
  - `write_failures` holds one kind per call, not per write: `note_failure/4`
    sets it, `:maybe_landed` for any timeout (`failure_kind/2`,
    `manager.ex:841-843`), even one that ran against a row already settled,
    whose guarded UPDATE matched nothing; `clear_failure/2` drops the kind only
    (`manager.ex:861-862`);
  - `already_terminal/4` takes `:maybe_landed` as "my write landed late" and
    runs `landed_late/3` (`manager.ex:799-811`), which runs `after_terminal/3`
    on the row as it is, whoever settled it;
  - `post_terminal/2` has no test of whether the closer and the hand-off already
    ran (`manager.ex:897-914`), and `Delivery.hand_off/2` sends without reading
    `report_status` (`delivery.ex:150-187`);
  - `request_cleanup/3` counts with `Ledger.consume/3`, which checks only the cap
    of three, and hands the row to the cleanup through its profile's transport
    (`manager.ex:1044-1052`, `phone_calls_sql.ex:564-567`): the
    decision that a cleanup is wanted (`cleanup_attempts == 0`) was made from a
    row read before the other write's cleanup counted.
- **Path in check 30 (the closer twice):**
  1. `Submit`: admitted; the worker starts.
  2. `WDispatch`: the store refuses the claim; the worker reports `failed`
     (`dispatch/1`, `call.ex:365`), its report queued.
  3. `OwnerCancel`: the call is still tracked and `admitted`: `stop_tracked/3`
     fails it undispatched and runs `post_terminal/2`: the closer and the first
     hand-off (`manager.ex:1158-1163`).
  4. `MReport`: `ended/3` -> `write_end_report/3` -> `Ledger.terminalize/4` on
     the settled row; the store does not answer in time. `write_failed/5` ->
     `note_failure/4` marks the call `:maybe_landed` and schedules try 2.
  5. `MRetry`: try 2 answers `:already_terminal`; `already_terminal/4` finds
     `:maybe_landed`, and `landed_late/3` -> `after_terminal/3` ->
     `post_terminal/2` runs the closer (`Telemetry.run_end/1`, a second
     `run_end`) and a second `Delivery.hand_off/2`, which sends the report again.
  The owner's stop first and the worker's claim then refused by its guard is the
  same path.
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
- **One finding, two checks:** one root explains both. `landed_late/3` cannot
  tell "my write landed" from "the row was already settled", because the
  failure kind it reads is the call's, set by any timed-out try, and the retry
  that reads it is a timer no other write cancels. The second hang-up needs one
  thing more, a cleanup count that does not re-check that none was counted;
  removing the misattribution alone closes both paths.
- **What it needs:** a store that refuses or does not answer a terminal write
  during the few seconds of a retry chain (1, 2, 4 and 8 s apart), and a second
  writer of the same row inside it: the owner's stop, or the off switch, which
  stops rows the same way. Low.
- **Cost:** the owner's report sent twice, the run's `run_end` emitted twice,
  and a second hang-up request to OpenAI, which documents nothing about one. With
  failed sends, the second hand-off also sends a report the delivery worker had
  ended `delivery_unconfirmed`, and its failure resets `delivery_attempts` to 1.
- **At the root:** `landed_late/3` must tell "my write landed" from "the row was
  already settled": for example, compare the row it reads with the write's own
  status and `ended_at`, or have the guarded UPDATE record which write settled
  the row; and `request_cleanup/3` must re-read `cleanup_attempts` (a count
  guarded on `cleanup_attempts = 0` for the settle's cleanup). A plain defect
  against the Manager's own claims.
- **Tests:** `manager_test.exs`, describe "a ledger that does not answer", with
  the `:write_schedule` seam capturing the retry and the ledger stub answering
  each write in turn:
  - the closer: start a call, `Manager.cancel/3` it before its claim (one
    `run_end`, one hand-off), let the worker report `failed`, answer that
    report's `terminalize` with `{:error, :timeout}`, then deliver the retry:
    assert one `run_end` and one hand-off. Today there are two.
  - the hang-up: a worker lost live with a recorded session and no count; answer
    the settle's `terminalize` with an error; `Manager.cancel/3` the untracked
    row (the first cleanup hang-up); deliver the retry with `{:error, :timeout}`,
    then the next with the row already terminal: assert one hang-up. Today there
    are two.

## Done

Fermix has nothing left to do: no worker runs, the Manager's mailbox is empty and
no retry timer is armed, no cleanup task waits to send, and every modelled
report is `written` or `delivery_unconfirmed`. OpenAI may still hold a call
nothing can end (witnesses 15 to 18), or a request it has not acted on; that is
for the properties to judge.

Fairness is only on what Fermix drives: each worker's continue, timers and own
messages; its tasks' and the Manager's cleanup tasks' steps, each request and
its answer within the request's own bounds (`TaskStep`, unless `TasksHang`);
the Manager's messages and retry timers; the hand-off, the clock past a lease
and the delivery ticks. OpenAI, the carrier, the owner and crashes get none. The
worker's watchdogs are enabled only with `TasksHang`: a create's own bounds
(75 s) end before its 90 s watchdog, while a hang-up's (30 s) equal its 30 s
watchdog, so that one can fire first with nothing hung (see What it assumes).

## Bounds

Check 01: two requests, three starts, two call ids, one worker death, one Manager
crash, one owner's stop: 742,987 distinct states. Check 25: one call, two starts,
three tries of a terminal write: 33,647. Check 32: 2,419. Check 39: 3,157.

Each `holds` check was also run by hand with one more of each entity:
- 01 with two worker deaths, two Manager crashes and two stops holds over
  3,009,153 distinct states. With three requests, four starts and three call ids
  it found no violation in 9,185,929 distinct states (depth 24) before it was
  stopped after 9.5 minutes, its queue still growing.
- 25 with two worker deaths, two Manager crashes, two stops and four tries of a
  terminal write holds over 219,667 distinct states. Retries are kept one per
  call and source (`Srcs`), which is exact while each source writes once per
  call; with two stops, the second stop's failed write overwrites the first
  stop's pending retry, where the code keeps both timers, so this run explores
  fewer retries than the code makes (the merge CALL-4 came from, within one
  source). The other two-stop runs have no retries: their Manager's writes are
  answered. With two requests, three
  starts and two call ids it found no violation in 4,956,303 distinct states
  (depth 20) before it was stopped after 9.7 minutes.
- 32 with two requests, three starts and two call ids holds over 250,199
  distinct states (1 minute 20 seconds); with two worker deaths, two Manager
  crashes and two stops, over 6,459.
- 39 with two worker deaths and two stops holds over 5,161 distinct states. With
  two calls and both reports modelled, `ReportSendsBounded` holds over
  2,062,837.

The liveness check 32 also holds with each of the 16 settings of
`CreateAnswersLost`, `HangupsFail`, `TasksHang` and `SidebandsDrop`.

Scene 01 with the owner's release breaks only `NoTwoLive` (CALL-3); the other
seven rules hold over 6,167,055 distinct states. Scene 01 with the Manager's
writes failing reaches CALL-4 (`OneHangupReachesCarrier`, `OneCloser`); the
other six rules found no violation in 12,447,314 distinct states (depth 24)
before the run was stopped after 25 minutes. Scene 39 with the
Manager's writes failing breaks `ReportSendsBounded` by a fourth send from
CALL-4's second hand-off after the delivery worker's three: the model lets the
lease end and three ticks pass before the retry, which in the code needs 120 s
of lease and two backoffs inside a retry chain of about 40 s.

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
- A hang-up that provably never left and its resends, by the worker inside the
  cleanup window and by the Manager on its timer (`hangup_answered/2`,
  `record_cleanup/4`, `retry_cleanup/3`): to OpenAI it is no request, and each
  resend is counted first and capped (`Ledger.cap/1`: three in all). Here a
  hang-up that never left ends at once (`WHangupUnsent`, `MCleanupUnsent`).
- A hang-up that reached OpenAI is counted when it leaves; OpenAI acting on it
  later, or not at all, is `CarrierTakesHangup`. A late acceptance after the
  worker's own answer is the same step.
- The owner's stop with the store refusing or not answering
  (`stop_unanswered/2`), a refused owner's release, and failing reads
  (`get_for_owner`, the settle's read: retried, it decides the same, since
  nothing else writes the row of a worker that is gone).
- One row's write failing inside a boot reconciliation that settles others: the
  scan fails, or every row is settled.
- A Manager death between a terminal write that landed and its cleanup count
  leaves the row terminal with no hang-up, and so does a settle's write that
  times out on its last try (`write_failed/5` at the bound clears the call's
  kind, so no later answer runs `landed_late/3`): `closure_unconfirmed` with
  nothing to end the call, the states of witnesses 15 to 18 by another way.
- The cleanup's recorded error (`record_cleanup_error/3`), retention
  (`prune/4` deletes only terminal rows that no longer hold the slot), and the
  slot fact published for turns (`slot_held?/2`).
- The day's limit of twenty attempts: `Counts` says what the limit counts.
- The carrier's one-channel limit (an owner's setting at Telnyx): a second call
  placed while the first is up would be refused there.
- A restart between a delivery tick's send and its mark: the DeliveryWorker is
  after the Manager, `CallSupervisor` and the transports' own processes in
  `:rest_for_one`, so a crash of any of them there sends the report once more,
  uncounted. The report checks run without restarts.
- The hand-off lease lapsing (a sleep, a clock jump) and the continuation's
  dispatch beside the inline send: `harness_delivery` models both for the same
  shared send; here the hand-off is one send.
- A second Manager or a second engine on the home: `engine_boot`.
- The second carrier profile, `telnyx_credential_grok_v1` (Grok, with Fermix
  itself the telephone, `Grok.Transport`; `carrier_profile.ex:34-42`,
  `108-121`). A section whose `engine` is `xai_realtime` selects it
  (`Config.profile/1`, `config.ex:103-108`), and a row keeps the profile it
  was admitted on. The model is the default profile's rows only. What the
  code at this commit says differs for a Grok row:
  - **Its slot's bounds** are its own: `Limits.slot_hold_ms/1` reads the row's
    profile, and Grok's limits are 3 min ringing and 10 min connected,
    "unmeasured placeholders, to be set from a real call's measurements"
    (`carrier_profile.ex:34-42`, `119-120`), against GPT-Live's 3 min and 2 h.
    `SlotExpires` would need each row's own bound. Its create's wait is the
    bridge's `Limits.max_place_wait_ms/0` (`limits.ex:426`, `grok/transport.ex:283`)
    inside the worker's same 90 s watchdog.
  - **Who holds the call:** Fermix, not the vendor. The call's audio runs
    through a bridge of Fermix's own (`Grok.Session`), and "a bridge that is
    gone has ended its call with its own process", so "a call cannot outlive
    the process that carries its audio by more than the carrier's own no-audio
    timeout" (`grok/transport.ex:23-30`). The far side the spec models,
    OpenAI holding the session past Fermix, is GPT-Live's alone.
  - **Its cleanup hang-up** finds the bridge by session id and, for one that is
    gone, answers that there was nothing to end with nothing sent:
    `Grok.Transport.cleanup_hangup/2` -> `hang_up/2` -> `{:ok, {:already_ended,
    nil, _}}`, so `:ok` (`grok/transport.ex:197-202`, `291-301`). The count
    before it is the same (`request_cleanup/3`).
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
