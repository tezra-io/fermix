# turn_queue: the per-conversation turn queue

Models `FermixChannels.Gateway.Queue` for one conversation: the FIFO of waiting
messages, the one active turn, the turn task's steps (including a failed
MainAgent checkout), the stop that names one message, and how each turn's
result reaches its channel through
`turn_result_fn`. That callback matters to ACP, mobile and voice, which attach
one and wait on it. It also models `Gateway.QueueSupervisor`, which restarts
the Queue together with the turn tasks it started, and one waiting consumer,
`Acp.Peer`, with its watch on the Queue it handed each prompt to. Other
conversations are independent by construction, so one conversation with two
messages covers the interleavings that matter.

**Environment switches** (set per check):
- `UsersCanStop`: `/stop` (through `Stopper` to `Queue.stop_all`), or an ACP
  cancel (`Queue.stop_conversation`). Both go through one per-conversation
  stop path, so they have the same effect on one conversation.
- `UsersCanStopTurn`: a stop that names one message, `Named`
  (`Queue.stop_turn`): a `cancel` from the companion socket or the phone,
  which `Companion.Turns` sends, or a Live call's cancel or hang-up, which
  `Voice.Bridge` sends for the call's own hand-off by its message id
  (`voice-delegation-<id>-<revision>`). Several senders share that
  conversation (the Mac's and the phone's turns run in the chat's one lane,
  M56 D9, and so do a call's hand-offs unless the call is private, M56 §4.1),
  so a stop can name a waiting message while another sender's turn runs, and
  it can arrive after its own turn ended.
- `TasksCanCrash`: the turn task dies at any step. Its own code raises or
  exits, or a linked helper exits: the typing loop (`typing.ex:24`, linked
  until `with_indicator` returns) or DraftStream (`draft_stream.ex:195`,
  linked until the task exits). A helper's exit can land anywhere, including
  where nothing in the task can raise: between delivering the reply and
  marking it delivered ("shown"), in the claim gap ("invoking"), and after the
  outcome was invoked ("done").
- `QueueCanCrash`: the Queue GenServer dies and its supervisor restarts it with
  empty state.

**Mechanism switches** (`TRUE` is the real code; each is switched off only by
the checks that show a property needs it):
- `OneClaimant`: the Queue hands the callback to the claimant and clears its
  own copy (`queue.ex:250-259`, `:1133-1137`).
- `StartsWhenIdle`: a message starts only when no turn is active
  (`queue.ex:317-325`).
- `CrashFiresOutcome`: a crashed turn's callback, if the Queue still holds it,
  fires `{:failed, _}` (`queue.ex:920-928`).
- `TurnsShareQueueFate`: turn tasks run under a `Task.Supervisor` that
  `QueueSupervisor` (`:one_for_all`) terminates before it restarts the Queue
  (`queue_supervisor.ex:46-51`, `application.ex:247`).
- `CrashClosesUserMessage`: a crashed turn's `:DOWN` writes the stopped marker
  before the next message starts (`queue.ex:879`, `:893-899`).
- `StopSparesClaimedTurn`: a stop leaves a turn that has claimed its outcome
  running (`queue.ex:1091-1093`).
- `StopCancelsPending`: a stop fires `{:cancelled}` for every waiting message
  it drops (`queue.ex:1111-1117`).
- `StopTurnSparesClaimedTurn`: a named stop leaves the named turn running once
  it has claimed its outcome (`queue.ex:1048-1054`).
- `StopTurnNamesTurn`: a named stop ends the named message's turn only: it
  kills that turn if it is active, or drops that message if it is waiting,
  and the next waiting message starts (`stop_named_in`, `queue.ex:1048-1085`).
  `FALSE` is the conversation stop, the only stop the Queue had before, which
  kills whichever turn is running.
- `ConsumerFencesQueue`: the consumer monitors the Queue process it handed the
  message to and answers the message as a failed turn on that Queue's `:DOWN`
  (`Acp.Peer`: `hand_off`, `peer.ex:597-605`; `settle_queue_down`, `:205-207`,
  `:955-960`).

**Timing idealisation:** `CrashInClaimGap`. `TRUE` is the real code. A turn
finishes in two steps (`finish_turn`, `queue.ex:587-593`):
1. The turn claims the callback from the Queue.
2. The turn invokes that callback, inside its own task.

`invoke_turn_result` catches whatever the callback raises, exits or throws
(`queue.ex:939-954`), and a stop no longer kills a claimed turn, so only a
linked helper's exit can land between the two steps. `FALSE` forbids that. A
check that sets it `FALSE` proves a property only for a Queue without the gap.

**Queue restart in two steps:** `QueueDown` (the Queue dies; its turns keep
running and can still deliver and commit, witness 09; no message can start)
and `QueueRestart` (the supervisor kills every turn task, then restarts the
task supervisor and the Queue). A message sent between the two is lost, not
sent later: `enqueue/2` casts to the registered name (`queue.ex:104-107`), and a
cast to an unregistered name is dropped silently (QUEUE-8). `Acp.Peer` is not
exposed to that: it resolves the name first and hands the prompt to that
process, so a prompt that finds no Queue is refused at once, and one handed to
a Queue that dies gets the `:DOWN`. The model disables `Send` there only to
stay small. Without `TurnsShareQueueFate`, `QueueDown` alone is today's
`:one_for_one` restart: the Queue is back at once and its turns keep running.

**The Peer's watch:** `QueueDown` puts a `:DOWN` in the Peer's mailbox for
every message the dead Queue held, active or waiting, unless the Peer already
has that message's result: the result is then ahead of the `:DOWN`, answering
it closes the turn, and closing flushes the `:DOWN`. `PeerSettles` is the Peer
handling the `:DOWN`: it answers the message as a failed turn. The model takes
the Peer's mailbox order to be send order. Erlang orders only each sender's
own messages, so the real order of a `:DOWN` and a result can differ; that
changes which of the two answers the prompt, never whether it is answered or
how often.

## What holds

**Check 01** holds with `/stop` and crashes allowed anywhere, including the gap:
- No turn's result ever fires twice. This rests on `OneClaimant`; check 02
  shows the rule breaks without it: a helper exit after the invoke would make
  the crash path fire a second outcome.
- There are never two live turn tasks for one conversation. This rests on
  `StartsWhenIdle` (check 03).

**Check 04** (idealised): every started turn gets its result, with `/stop` and
crashes allowed everywhere except a crash in the claim gap. This rests on
`CrashFiresOutcome` (check 05). In the real code a helper exit in the gap
still loses the result; see QUEUE-9. Witness 06 shows that a stop or crash can
land exactly when the turn is about to claim.

**Check 07** holds with `/stop`, crashes and Queue restarts: never two live
turn tasks for one conversation, and no turn commits while another turn of the
conversation starts. Both rest on `TurnsShareQueueFate` (checks 07b and 07c).

**Check 12** holds with `/stop` and crashes: once no turn runs, no user message
is left unanswered in history. This rests on `CrashClosesUserMessage`
(check 12b).

**Check 15** holds with `/stop` anywhere: every message sent gets a result,
including the waiting messages a stop drops. This rests on
`StopCancelsPending` (check 15b).

**Check 16** holds with `/stop` anywhere, including between the claim and the
invocation: every started turn gets its result. This rests on
`StopSparesClaimedTurn` (check 16b).

**Check 18** holds with a named stop anywhere and crashes: a stop that names
one message never cancels another. This rests on `StopTurnNamesTurn`
(check 18b, 8 states): the conversation stop, given a waiting message's name,
kills the turn that is running instead. Check 01 also allows a named stop.

**Check 19** holds with a named stop anywhere, including after the named turn
claimed its outcome: every message sent gets a result. This rests on
`StopTurnSparesClaimedTurn` (check 19b): a named stop that killed a claimed
turn would take its outcome with it.

**Check 17** (idealised like check 04): with `/stop`, crashes and Queue
restarts, the Peer answers every message sent, by its result or from the dead
Queue's `:DOWN`. This rests on `ConsumerFencesQueue` (check 17b). Witness 17c
shows that a turn that claimed its result before its Queue died can still send
it after the `:DOWN` reached the Peer, so the Peer holds two answers for one
prompt. It writes only the first: answering closes the turn, and the wire fence
drops every later event for it (`apply_if_open`, `peer.ex:772-778`). The
ExUnit test "a Queue crash answers the prompt in flight as a failed turn,
once, and accepts the next" (`acp/peer_test.exs`) pins that. The model allows
no stop while the Queue is restarting, and check 17 does not cover that
window. There the Peer's cancel goes to the dead Queue it handed the prompt
to (`stop_turn`, `peer.ex:726-734`) and exits `:noproc`: a `session/cancel`
is answered `cancelled` and closing the turn flushes the `:DOWN`
(`cancel_turn`, `:701-706`), and the connection lives on (QUEUE-8, What
remains). ExUnit pins it: "a cancel that finds its prompt's Queue gone
answers cancelled, once", "a cancel by request id that finds its prompt's
Queue gone answers once" and "a bridge disconnect after the Queue died ends
the Peer normally" (`acp/peer_test.exs`).

The checks use two messages. Checks 01, 04, 07, 12, 15, 16 and 17 were also
run once by hand with three messages. All still hold (34,736, 21,922, 709,122,
34,736, 11,482, 11,482 and 587,927 states; 07 was re-run after the Peer's
watch was added to the model).

## Not modelled

- The LLM and tools (one "loop" step), streaming drafts, and typing.
- The access gate's parked confirmation. `run_message_loop` hands AgentLoop
  the owner-inbox closure and the Live call id (`turn_runner.ex:704`,
  `:675`). A parked call is a held tool result inside the one loop step, and
  the owner's confirm later runs it on a task outside the Queue, not as a
  new turn.
- The `terminal_error_owner?` branch, which only changes who sends the error
  text.
- The empty-completion path (`queue.ex:541-544`, `:724-733`). It delivers a
  canned retry, commits nothing and claims `{:completed}`. It leaves the user
  message unanswered by design, so that the owner can retry.
- A daemon stop: the Queue dies and nothing restarts it. Turns in flight leave
  their persisted user message without a marker.
- Which conversation a message keys into. That is decided before the Queue,
  by `ConversationKey.from/1`: a Live hand-off keys into the conversation its
  trusted `voice_call` names (the chat's unless the call is private), and is
  then one more message of that FIFO, persisted by `persist_user_message`
  like any other (marked spoken, a mark only the memory review acts on).
- The compaction notices. A hand-off sends neither the preflight nor the
  post-commit one (`maybe_notify_compacted`), and neither is a step here.
- What a turn tells its channel's stream. A hand-off's runner tells it, before
  the reply, that the reply will carry the Computer History stamp `commit/4`
  puts on it (`tell_history_tainted`, M56 §9), so the Live session never
  says it. It is a send inside the turn's own steps and moves no Queue state.
- What a turn does with its attachments before its loop (M67).
  `run_message_loop` composes their manifest into the user text that
  `persist_user_message` stores and, on the owner's chat turn, first saves
  them to the workspace (`with_attachments`, `turn_runner.ex:513`). These are
  file writes inside the turn's own steps, before its user message is
  persisted, and move no Queue state: a stop or crash during them is one at
  the turn's start, with nothing of the turn in history yet.
- What an owner's turn reads before its loop: the gists of the last voice
  calls (`inject_recent_calls`, M56 §4.2), one Repo read inside the turn's own
  steps that moves no Queue state.
- The boot pass that writes the chat rows Live calls still owe
  (`Voice.CallRowSweep`, M56 §4.2). `application.ex` starts it after every
  other child; it writes timeline rows and never reaches the Queue.
- The timeline's media store and the link-preview task supervisor (M72),
  which `application.ex` starts on every real boot after the Voice supervisor
  and before the companion socket; they store files and preview written rows
  and never reach the Queue.
- The lists' notifier (M85 §07): `application.ex` registers
  `Companion.ChecklistNotifier` in core's app env before it starts any child;
  it only sends the companion connections a message after a list commits and
  never reaches the Queue. A turn the Mac's connection carries after it pulled
  the lists' index is stamped `draws_lists`, which `run_message_loop` reads
  for the list line it appends at the turn's start, with no Queue state.
- A Mac's Messages carried for its server (M97 §6.4): `application.ex`
  registers `IMessage.ComputerHelper` as core's iMessage health provider
  before it starts any child, and starts `IMessage.Bridge` after
  `DeviceSupervisor`, on a linked Mac with the helper installed and nowhere
  else. The bridge runs the helper and the watch that answers the server's
  invocations; it makes no turn on the Mac and never reaches the Queue. The
  server's turns from those messages enter the server's Queue as any
  channel's do.
- Consumers other than `Acp.Peer`. `Companion.Turns`, the settlement owner of
  the companion socket's turns and the phone's alike, watches the Queue it
  handed each turn to and answers the turn the Peer's way, with one
  `turn_error` (`interrupted`), dropping a result that arrives after it. It
  holds the request's fence, so the request is failed once, not released for a
  re-run. A phone call's delegation watcher (`PhoneCalls.Bridge`, M94) watches
  the Queue it enqueued its turn on and answers the call's worker once, on the
  first of the turn's reply, its end, its deadline (after a named stop) and the
  Queue's `:DOWN`. Voice watches nothing.
- A phone call's backend turn (M94). It has a conversation, and so a Queue
  lane, of its own (`{"phone_call", call_id, :root}`), which no other message
  keys into, and the Queue runs it as any turn. `run/5` hands it to
  `PhoneCallTurn.run/2` before `run_message_loop` (`turn_runner.ex:112-126`),
  so it persists no user message, and `commit/4` writes nothing for it
  (`:201-208`; the owner's commit is `commit_turn/4`). That conversation's
  history stays empty, a stop's or crash's marker finds no user message to
  close (`conversation_store.ex:502`), and its Queue steps are the ones the
  spec models.

## Findings

Every finding below was confirmed by walking the counterexample through the
code on `dev`. None has been reproduced on a running daemon. To see a
counterexample, run `make -C tla check SPECS=turn_queue` and open
`tla/out/turn_queue/<check>.txt`.

### QUEUE-1: a Queue restart orphans the running turn
- **Severity:** medium. The trigger is rare, but the outcome is bad.
- **Status:** fixed (d514e149). The outcome half is split
  out as QUEUE-8.
- **Checks:** 07 (holds), 07b and 07c (without `TurnsShareQueueFate` they
  reproduce the old 4-state trace and the orphan commit). Witness 09 now shows
  the window that remains.
- **Counterexample (before the fix):** m1's turn starts, then the Queue
  crashes and restarts. m2 arrives and starts while m1's task is still alive.
- **Code (before the fix):**
  - Turn tasks ran under `FermixCore.TaskSupervisor`, which is not linked to
    the Queue.
  - The Queue was a `:one_for_one` child of `FermixChannels.Supervisor`.
  - The orphan kept the dead Queue's pid. Before `fresh?` it delivered and
    committed nothing; after `fresh?` it delivered and committed its reply
    while the new Queue's turn ran, and nobody could stop it.
- **Fix:** `FermixChannels.Gateway.QueueSupervisor` (`queue_supervisor.ex`)
  runs `{Task.Supervisor, name: FermixChannels.Gateway.TurnTasks}` and the
  Queue, in that order, `:one_for_all`; `application.ex:247` starts it in the
  Queue's slot. `:task_supervisor` is a required Queue option
  (`queue.ex:199`), so no Queue runs turns under a supervisor that outlives
  it. When the Queue dies, the supervisor terminates the task supervisor, and
  with it every turn, before a new Queue exists.
- **What remains:** between the Queue's death and the supervisor handling it,
  a turn that already passed `fresh?` can still deliver and commit (witness
  09); no other turn runs then. The killed turns get no outcome and their user
  messages no marker: QUEUE-8.

### QUEUE-2: a `/stop` just after delivery drops the reply from history
- **Severity:** low.
- **Status:** accepted by design.
- **Check:** 10 (6 states).
- **Counterexample:** the reply is delivered (`deliver_final`, `queue.ex:547`).
  `/stop` then arrives before `runner.commit` persists it (`:551` →
  `turn_runner.ex:227`, `commit_turn/4` `:260`).
- **Code:**
  - `stop_active_turn` kills the task and writes the stopped marker
    (`queue.ex:1101-1106`, `:1151-1164`).
  - The marker is written because the last stored message is still the
    user's (`conversation_store.ex:502`).
- **Impact:** the user saw a full answer, but history says "stopped before I
  finished it". The next turn's model does not know it already answered.
- **Why accepted:** a stop wins until the turn claims its outcome. That is
  consistent with the `{:cancelled}` the channel is told (QUEUE-3) and with
  M29 §8.5's merged re-prompt, for which the marker is "precisely right"
  (`docs/design/MILESTONE_29_ACP_AGENT_SURFACE.md` §8.5). The window runs
  from `deliver_final` returning to the store's `add_message`: a few
  milliseconds. A human `/stop` reacting to the reply arrives hundreds of
  milliseconds later over a long-poll channel, far too late to hit it; only a
  coincident stop or an automated cancel can. The stop docs (`queue.ex:114-136`) and the `self_knowledge` skill
  now say so instead of claiming a stopped turn never delivers.

### QUEUE-3: `cancelled` is reported for a turn the user saw answered
- **Severity:** low.
- **Status:** accepted by design.
- **Check:** 11 (6 states).
- **Counterexample:** the reply is delivered, then `/stop` arrives before the
  task claims its result.
- **Code:** `commit/4` runs auto-compaction synchronously (`queue.ex:551` →
  `turn_runner.ex:227`, `commit_turn/4` `:274`). The claim happens only after that returns
  (`finish_turn`, `queue.ex:519`), so the window also covers post-delivery
  auto-compaction: seconds to tens of seconds when it runs. The kill aborts
  that compaction (safely: `replace_history` is one call into the store, and
  its write to the database is one transaction) and skips
  `carry_context_tokens/3`, so the next turn's preflight gate reads what
  an earlier turn left.
- **Impact:** the channel gets `{:cancelled}` after the full reply. ACP reports
  stop reason `cancelled` for an answered prompt; mobile marks the rendered
  turn failed.
- **Why accepted:** the property is a proposed rule that the ACP contract
  Fermix implements rejects. After `session/cancel` the agent must answer the
  in-flight prompt with `stopReason: "cancelled"`
  (`docs/design/MILESTONE_29_ACP_AGENT_SURFACE.md`, the `session/cancel` row
  of the Buzz table, and §8.5). The race test "a stop landing before the
  turn's terminal claim fires only {:cancelled}" (`queue_test.exs`) pins it.

### QUEUE-4: a crashed turn leaves its user message unanswered
- **Severity:** low. It happens on crash paths only.
- **Status:** fixed (d514e149).
- **Checks:** 12 (holds), 12b (without `CrashClosesUserMessage`: the old
  4-state trace).
- **Counterexample (before the fix):** the user message is persisted, then the
  task crashes.
- **Code (before the fix):** `clear_active_request` sent the generic error and
  failed the turn result, but wrote no stopped marker, while the stop and
  error paths both wrote one.
- **Fix:** `clear_active_request` calls `maybe_close_crashed_turn`
  (`queue.ex:879`, `:893-899`), which writes the marker through
  `mark_stopped_turn` synchronously, inside the `:DOWN` handler, before the
  next message starts. Written later it could close the next turn's user
  message. `mark_stopped_turn` now logs a store exit instead of skipping it
  silently.
- **What remains:** a crash after the reply was delivered but before it was
  committed now gets the marker ("stopped before I finished it"), the same
  trade-off as QUEUE-2. The Queue now makes a synchronous store call in its
  `:DOWN` handler, as its stop path already did. While a stuck store blocked
  the Queue there (up to the 5 s call timeout, once per marker), other
  turns' `fresh?` and claim calls could time out, and those calls treated
  any exit as "Queue gone", so those turns silently discarded their replies.
  Fixed (f1712e1e): a turn's calls to its Queue, and the
  stop calls, wait with no timeout, because every Queue callback is bounded
  (the client API note, `queue.ex:80-91`); each catch now means only a dead
  Queue, and logs it (`queue.ex:597-603`, `:679-702`). The model's
  `Fresh(m)` never allowed the timeout, so no check changed. ExUnit pins it
  in "a Queue busy in a slow store call" (`gateway/queue_test.exs`): each
  test holds the Queue in a gated store call, traces the calls waiting on it
  (the turn's `fresh?`, delivered mark and claim; `stop_all`;
  `stop_conversation`) and asserts that none carries a timeout. The store is
  released as soon as the call is seen waiting, so no test waits out the old
  5 s budget; a call that still carries one fails the trace assertion
  instead.

### QUEUE-5: a crash between delivery and marking it sends an error after the reply
- **Severity:** low. It happens on crash paths only.
- **Status:** accepted by design.
- **Check:** 13 (6 states).
- **Counterexample:** `deliver_final` succeeds, then the task dies before
  `mark_final_reply_delivered` (`queue.ex:547-548`).
- **Code:** `maybe_reply_on_crash` (`queue.ex:904`) checks the flag that the
  second call would have set. Nothing in the task can raise between those two
  calls (`mark_final_reply_delivered` catches exits), so only a linked
  helper's exit (typing loop or DraftStream) can kill it there, within one
  `GenServer.call`.
- **Impact:** the user gets "Sorry, I encountered an error…" after the full
  reply. The turn did crash before its commit, so the error is not false.
- **Why accepted:** setting the flag before delivery would silence the error
  for a crash during delivery, which is worse. The microseconds between the
  two steps are inherent.

### QUEUE-6: a `/stop` or crash between claiming the result and invoking it loses the result
- **Severity:** low to medium. The window is microseconds on the `/stop` path,
  but the waiting channel hangs.
- **Status:** fixed (d514e149). The helper-exit residual is
  split out as QUEUE-9.
- **Checks:** 16 (holds), 16b (without `StopSparesClaimedTurn`: the old
  lasso). Check 14 now records QUEUE-9.
- **Counterexample (before the fix, check 16):** the reply is committed. The
  task claims its callback, and the Queue clears its own copy. A `/stop` then
  kills the task before `invoke_turn_result` runs, and nothing fires.
- **Code (before the fix):**
  - The stop found no callback to fire and dropped the monitor with the
    conversation.
  - `invoke_turn_result` rescued exceptions only, so a callback that exited
    or threw crashed the task; its `:DOWN` then found no callback.
- **Fix:**
  - The active entry records `claimed?` (`queue.ex:848`); the claim handler
    replies the closure (or nil) and sets `claimed?: true` and
    `turn_result_fn: nil` (`:250-259`, `:1133-1137`).
  - `stop_active_turn` leaves a claimed turn running with its slot and
    monitor (`:1091-1093`); its `:DOWN` clears the slot through the normal
    path, so single flight stays exact. It is not counted in
    `active_stopped`.
  - `invoke_turn_result` also catches `:exit` and `:throw`, and logs every
    kind (`:939-954`).
- **Trade-off:** `/stop` can no longer cut a claimed turn whose closure hangs.
  Today's closures are bounded (ACP sends, voice dispatches, and the companion
  and phone channels' call into `Companion.Turns`, whose store calls time
  out).
- **Impact (before the fix):** an ACP prompt was never answered and the
  session refused later prompts; a mobile request stayed `running` and was
  re-run after the next restart; voice lost only a `{:failed}` on the error
  path (a cancel is settled by the Live session itself).

### QUEUE-7: a `/stop` drops waiting messages without ever answering them
- **Severity:** medium on mobile, low elsewhere.
- **Status:** fixed (d514e149).
- **Checks:** 15 (holds), 15b (without `StopCancelsPending`: the old lasso).
- **Counterexample (before the fix):** m1 is running and m2 waits in the
  queue. `/stop` cancels m1 and drops m2 without an outcome.
- **Code (before the fix):** the stop fired only the active turn's callback
  and discarded pending messages with the conversation. That broke the rule
  at `queue.ex:380`: "a turn-result consumer must never be left waiting".
- **Fix:** `stop_all` and `stop_conversation` share one per-conversation
  path (`stop_conversation_runtime`, `queue.ex:1033-1037`), whose
  `cancel_pending` fires `{:cancelled}` for every dropped message through the
  off-process, nil-safe `invoke_turn_result_async` (`:1111-1117`). A claimed
  turn's waiting messages are cancelled the same way. Pending messages were
  never persisted, so no marker is needed.
- **Impact by channel (before the fix):**
  - Mobile: the dropped request stayed `running`; resends were answered as
    duplicates, and the next boot re-ran the message the user stopped. The
    trigger is ordinary: two quick messages, then a stop.
  - ACP: reachable through harness continuations, which ingest into the
    session's conversation; a prompt queued behind one was never answered
    after `session/cancel`.
  - Voice: unaffected; a call holds at most one delegation in the Queue.

### QUEUE-8: a Queue restart gives the dead Queue's turns and waiting messages no result
- **Severity:** medium. The trigger (a bug-class raise in a Queue callback) is
  rare.
- **Status:** mitigated (d514e149). ACP and mobile watch the
  Queue process; voice is accepted. The Queue itself still fires nothing, so
  check 08 stays violated.
- **Checks:** 08 (a liveness lasso; its length is not pinned) on the Queue's
  own results; 17 (holds) and 17b (without `ConsumerFencesQueue`: the lasso
  again) for the Peer; witness 17c.
- **Counterexample (check 08):** m1's turn starts; the Queue dies;
  `QueueSupervisor` kills m1's task and restarts. Nothing ever fires m1's
  result.
- **Code:** the restart kills the turn tasks (QUEUE-1's fix), but no process
  fires the `turn_result_fn` of the dead Queue's active turns or waiting
  messages, and no `:DOWN` handler runs for them, so their user messages get
  no marker either.
- **Owner decision:** `Acp.Peer` monitors the Queue it handed each prompt to
  and answers the prompt on that Queue's `:DOWN` the way it answers a failed
  turn. Voice stays as it is: the call is bounded and the operator can cancel
  it.
- **Fix (ACP):**
  - `hand_off` (`peer.ex:597-605`) resolves the Queue's name to a pid with
    `GenServer.whereis`, as `Companion.Turns` does at its hand-off
    (`turns.ex:339-344`), gives the prompt to that pid, and monitors it.
    The monitor is on the process that holds the prompt, so it also covers a
    Queue that dies during the hand-off. No Queue registered: the prompt is
    refused at once (`{:queue_unavailable, name}`, the existing "could not be
    queued" answer).
  - The turn keeps the monitor (`Session.put_queue_ref`). On the `:DOWN`,
    `settle_queue_down` (`peer.ex:205-207`, `:954-959`) calls
    `apply_turn_result` with `{:failed, {:queue_down, reason}}`: the same path
    as any failed turn, so it answers an error the client may retry, or
    `end_turn` once the turn performed an effect. The error is always -32603:
    the Queue calls no provider, so its exit reason is never read as an auth
    failure (`auth_failure?`). It closes the turn, so the session accepts the
    next prompt.
  - Every answer goes through `close_turn` (`peer.ex:972-982`), which drops
    the monitor with `:flush`: a completed, cancelled or failed turn leaves no
    watch and no stray `:DOWN`. A result that arrives after the `:DOWN`
    answered is dropped by the wire fence (witness 17c).
  - A prompt handed to a Queue that died before the cast now gets the
    Gateway's "I'm restarting" chunk and then the failed answer; before, it
    got the chunk and nothing else.
- **Impact by channel (after the fix):**
  - ACP: every prompt handed to a Queue that dies is answered once; the session
    stays usable.
  - Companion socket: like ACP. `Companion.Turns` tracks every turn it hands
    to a Queue, ends each one on that Queue's `:DOWN` with one `turn_error`
    (`interrupted`), and drops a result that arrives after it.
  - Mobile: like the companion socket. Its turns go through
    `Companion.Turns` too, which holds each request's fence
    (`RequestCoordinator.handoff` moves it there once ingest returns) and
    fails the request once on the Queue's `:DOWN` instead of releasing it for
    a re-run.
  - Voice: accepted. The delegation stays open until the operator cancels it
    or the call ends.
  - Every channel without a watch: a message sent while the Queue is
    restarting is dropped by the cast to the unregistered name and gets no
    outcome.
- **What remains:** the dead Queue's turns still get no stopped marker, so
  their persisted user messages stay open in history; an ACP retry of the
  failed prompt adds a second user message after the open one. A turn that
  finished its reply just as its Queue died can be answered as failed, if the
  `:DOWN` reaches the Peer before the result. A cancel that reached the Peer
  while no Queue was registered (`session/cancel`, `$/cancel_request` or a
  bridge disconnect, all through `stop_turn`) exited `:noproc` in its call
  to the Queue's name: the Peer's connection ended and
  its open prompts got no answer. Fixed (f1712e1e): the
  turn keeps the Queue it was handed to beside its monitor
  (`Session.put_queue_ref`), `stop_turn` (`peer.ex:726-734`) stops that
  Queue and reads only `:noproc` as "gone", a `session/cancel` is then
  answered `cancelled` (`cancel_turn`, `:701-706`), `$/cancel_request`
  still answers -32800, and a disconnect moves on to the next session.
  Closing the turn flushes the dead Queue's `:DOWN`, so each prompt is
  answered once. The model allows no stop while restarting, so check 17
  still does not cover it; ExUnit does (see Check 17). Still open: a Queue
  that dies during the stop call, rather than before it, exits the call with
  its own reason, not `:noproc`, and that still ends the Peer's connection
  (reported, not fixed).

### QUEUE-9: a linked helper exiting between the claim and the invocation loses the result
- **Severity:** low. The window is microseconds.
- **Status:** open. Owner question below; recommended: accept for now.
- **Check:** 14 (a liveness lasso; its length is not pinned).
- **Counterexample:** the reply is committed and the task claims its
  callback. Before `invoke_turn_result` runs, the task dies, and the crash
  path finds no callback to fire.
- **Code:** after QUEUE-6's fix neither a stop nor the callback itself can
  kill the task in that gap. A linked helper still can: the typing loop
  (`typing.ex:24`, linked until `Typing.with_indicator` returns, which is
  after `finish_turn`, `queue.ex:422`) or DraftStream (`draft_stream.ex:195`,
  linked until the task exits; its post-seal sweep runs beside the commit).
- **Owner question:** close this too, by calling `finish_turn` after
  `Typing.with_indicator` returns (`turn_task/7` would take the outcome from
  `checkout_and_run` instead of claiming inside it) and unlinking the
  DraftStream after a successful seal? `typing.ex:4-9` promises that a typing
  exception crashes the turn; that would still hold for the turn's work, but
  no longer for delivering its outcome. Recommendation: accept the residual
  now and revisit if helper crashes show up in traces.

## Re-read for the real-machine fixes (2026-11-12)

`ae8ea336` staled the channels `application.ex` pin: the boot reads the
engine's role once, says which transports it refuses only on the primary,
and records that the channels tree has started (`started?/0`, a
`:persistent_term` the home's link reads to tell a boot from a stopped
rail). The children, their order and the strategy are as before, so
`QueueSupervisor`, its `TurnTasks` and the Queue run as the spec says; the
one cited `application.ex` line moved (`:212`).

## Re-read for events drawn as cards (2026-11-13)

`run_message_loop` now also reads `draws_events`, a stamp the Mac's connection
(from companion 8) and a phone's session (from mobile 3) put on a turn, for the
one line it appends at the turn's start beside the lists' line, with no Queue
state. No claim, start, stop, result or answer the spec models changed, and the
line references into `turn_runner.ex` moved with the code.

## Re-read for Trips (M89 E2, 2026-11-13)

`run_message_loop` now also reads the trips' lines (`Trips.Note.lines/3`, one read
of the store) and the `draws_trips` stamp, and puts `trips_told` and `draws_trips`
in the turn's context for the trip tools, beside the lists' line and stamp, with
no Queue state. No claim, start, stop, result or answer the spec models changed,
and the line references into `turn_runner.ex` moved with the code.

## Re-read for the review's fixes (2026-11-13)

`run_message_loop` now drops the conversation's records a previous turn did not take
(`ReplyBlocks`, an in-memory holder, before any tool runs), so a reply draws only its
own turn's cards and touches. It is one call into the holder with no Queue state; no
claim, start, stop, result or answer the spec models changed, and the line references
into `turn_runner.ex` moved with the code.

## Re-read for the call's lists and trips (2026-11-14)

`run_message_loop` now puts the call's mode in the turn's context
(`voice_conversation`, nil off a call) and takes the lists' and trips' lines for
the channel whose reply this is (`ChannelPresentation.channel_of/1`: the voice's on
a private call's hand-off, the screen's on a call in the chat), `08e03f95`. It is a
context key and a pure choice with no Queue state; no claim, start, stop, result
or answer the spec models changed, and the line references into `turn_runner.ex`
moved with the code.

## Re-read for outbound phone calls (M94, 2026-11-17)

`16727975` staled the `turn_runner.ex` pin. `run/5` hands a phone call's
backend turn to `Agents.PhoneCallTurn.run/2` before anything of the owner's
turn is composed, and `commit/4` writes nothing for such a turn; its old body
is now `commit_turn/4`, unchanged. `run_message_loop` puts the turn's own
`request_id` (`Agents.RequestIdentity`) and, on a call's result turn, its
`phone_call_result` in the tool context, and outside-source seeding picks the
call's source or the coding run's (`continuation_source/1`): context keys with
no Queue state. A phone call's turns run on a conversation and lane of their
own through the same Queue (see *Not modelled*), so for every other message
the turn task's steps are as before: the user message persisted before the
loop, the reply persisted after delivery and before the claim. No claim,
start, stop, result or answer the spec models changed. `run` and
`commit_turn` join the pin, since `run/5` now decides whether those steps run
at all and `commit_turn/4` holds the commit the spec describes. The line
references into `turn_runner.ex`, several of which had drifted before this
change, point at the committed code.

## Re-read for a resumed request's identity and the stop's drain (M94, 2026-11-17)

`f2a874b8` staled the `turn_runner.ex` and channels `application.ex` pins.
`run_message_loop` now takes the turn's `request_id` from `request_id/1`: the
one a grant resume hands back in its metadata when it is valid, else a fresh
one. It is a context key with no Queue state. The channels application gains
`prep_stop/1`, which on an orderly stop asks a phone call in progress to end
(`PhoneCalls.Manager.drain_for_stop/0`, bounded, and at once when another
application drained it already) before this application's tree stops, so the
Queue still runs while the call's last turns finish. Its children, their order
and the strategy are as before, so `QueueSupervisor`, its `TurnTasks` and the
Queue run as the spec says, and a daemon stop stays outside the model. No
claim, start, stop, result or answer the spec models changed. The line
references into `turn_runner.ex` after the context map and into the channels
`application.ex` moved with the code.

## Re-read for the app inbox (M106 S6, 2026-11-26)

M106's stage S6 staled the channels `application.ex`, pinned whole.
- `start/2` now registers `Companion.Approvals` as core's
  `:app_approval_listener` (an `Application.put_env`).
- The companion supervisor is given an `approvals_durable` option
  (`approvals_durable/1`): the heal proposals a hello offers again.

Neither touches the Queue, its supervisor or the children's order, which
this spec rests on. No claim, start, stop, result or answer the spec models
changed, and the `application.ex` citation moved with the code (`:232`).

## Re-read for a compaction's checkpoint and the one-transaction replace (c75ee1097, 2026-11-26)

`c75ee1097` staled the `conversation_store.ex` pin, pinned whole.
- A replace's durable step is one `Repo.replace_messages/3`: one transaction
  that deletes the conversation's chat messages and inserts the replacement,
  where it was a delete and then one call for each row. It leaves the
  conversation's other rows, so a compaction's checkpoint survives the
  replace that follows it. A clear still deletes every row of the
  conversation.
- Each durable step's Repo call waits with no deadline, so a retry never
  follows a write that timed out and could still commit.

The store's calls, its cache and the order of a conversation's writes are as
before: a conversation is loaded before any write to it, and its writes land
one at a time in call order, which is what `history` rests on. Compaction,
clear and replace are still not modelled here. No claim, start, stop, result
or answer the spec models changed, and the one line reference into
`conversation_store.ex` (`:179`, `append_stopped_marker`) still points at
the code. QUEUE-3's note on the compaction a stop aborts now says what is
true of the database as well as of the cache.

## Re-read for a call's report that only reports (M94 D23, 2026-11-26)

`ff0cfdc1b` staled the `turn_runner.ex` pin. `run_message_loop` now hands a
finished phone call's marker (`phone_call_result/1`) to the turn's profile
choice, and the turn that reports the call runs on a profile with no
capability (`RuntimeContext.reply_only_profile/1`). The turn's context no
longer carries the marker, which only a parked request's resume read.

Which tools a turn is offered is not modelled here: that turn is claimed,
started, stopped, committed and answered as any other. No claim, start,
stop, result or answer the spec models changed. The line references into
`turn_runner.ex` moved with the code, and so did the one into `turns.ex`,
which `5adb44fd8` moved.

## Re-read for the owner's answer to a call's report (M94 D26, 2026-11-27)

`3b772f72d` staled the `turn_runner.ex` pin and the `conversation_store.ex` pin,
pinned whole. `run_message_loop` now hands the history it replays to the
seed of the turn's outside sources, which adds the phone call's source when
the owner has sent nothing since a call's report. `persist_user_message`
stores a flag of its own on such a report (`phone_call_result`, beside the
continuation's), and the store carries that flag wherever it carries the
continuation's: the hot path, a reload and a history replace.

What a turn has read and which markers a stored message keeps are not
modelled here: a message is still persisted once, in the same step and
order, and that turn is claimed, started, stopped, committed and answered
as any other. No claim, start, stop, result or answer the spec models
changed. The line reference into `turn_runner.ex` (`persist_user_message`,
which had drifted before this change) points at the function again, and
the one into `conversation_store.ex` (`:179`, `append_stopped_marker`)
still points at the code.

## Re-read for the conversation store's fixes (STORE-6, STORE-7, STORE-9, 2026-11-29)

The fixes for `conversation_store`'s STORE-6, STORE-7 and STORE-9 staled the
`conversation_store.ex` pin, pinned whole.
- A history version names the start of the store that gave it out, so a
  snapshot from before a restart of the store is refused after it.
- A replace's durable step carries the compaction's checkpoint, which
  `Repo.replace_messages/4` writes in the replace's own transaction; the
  compactor writes nothing. The store keeps the conversation's latest
  checkpoint beside its history and version, a snapshot hands it to a
  compaction as its prior, and a cold load reads the stored one for a
  history that begins with a summary or that the read cut at its bound.
- A cold load, still of the newest 1,000 chat rows, puts a compaction's
  summary ahead of the turns, and resolves the Repo once.
- A replace's thread scope, messages, options and checkpoint are checked in
  the caller.

None of it touches what this spec models of the store. A turn's messages
are persisted once, in the same step and order; a conversation is loaded
before any write to it; its writes land one at a time in call order; and
`append_stopped_marker`'s guard reads the newest message, which a read of
the newest rows always holds and a load's reordering never moves (a summary
goes ahead of the turns, not after them). Compaction, clear, replace and
versions are still not modelled here. No claim, start, stop, result or
answer the spec models changed. QUEUE-3's note that a stop aborts the
post-delivery compaction safely now holds for its checkpoint too: a
compaction ended before its replace writes nothing. The one line reference
into `conversation_store.ex` (`append_stopped_marker`) moved with the code,
to `:296`.

## Re-read for the conversation store's durable half (STORE-1 to STORE-5)

The fixes for `conversation_store`'s STORE-1 to STORE-5 staled the
`conversation_store.ex` pin, pinned whole.
- The queue of a conversation's durable steps moved out of the store into
  `Memory.HistoryWriter`, which starts before the Repo and the store and
  outlives both; the store hands it each write.
- A cold load is a step in that queue, behind every write queued before it,
  and the store makes no Repo call: a request for a conversation not in
  memory waits, without holding the store, for its load, and every request
  that comes for it meanwhile waits behind it in the order it came. A load
  that fails fails each waiting caller, which exits with
  `{:conversation_load_failed, reason}`, and the store stays up.
- A write that fails for good drops its conversation from the store's
  memory, so the next read loads what the rows hold.

None of it touches what this spec models of the store. A turn's messages
are persisted once, in the same step and order; a conversation is loaded
before any write to it, and before any read of it, now as a step behind its
earlier writes; its writes land one at a time in call order, from the
writer instead of the store; and `append_stopped_marker`'s guard reads the
newest message of the loaded history. The Queue's synchronous store calls
(the stopped marker in its `:DOWN` handler and on its stop path) wait at
most the store's 5 s call bound, as before: a marker for a conversation not
in memory now waits for its load inside that bound, where the store's own
load did before, and a call past it exits as before, which
`mark_stopped_turn` logs. A failed write, a failed load and the forgetting
are not modelled here, nor a store whose Repo is not running, which loads
nothing and keeps its conversations in memory alone, as it did before the
writer, nor a step that waits for a Repo that died to be started again. No claim, start, stop, result or answer the spec
models changed. The line reference into `conversation_store.ex`
(`append_stopped_marker`'s guard) moved with the code, to `serve/2` at
`:506`.

## Re-read for a boot that is not the daemon's (BOOT-3, 2026-12-03)

BOOT-3's fix (`engine_boot`) staled the channels `application.ex`, pinned
whole. `start/2` hands the plan core's answer to whether this boot is the
daemon's (`FermixCore.Application.daemon_boot?/1`), and `boot_plan/4`
starts the transports, the links to another computer, the enrollment
window, the accessories watcher and `Voice.CallRowSweep`, and serves the
companion and browser-host sockets, in a daemon boot alone; any other
boot (a source run, `mix test`) starts the rest in the same order and
holds no transport for setup. The application's private copy of the
question is gone.

`QueueSupervisor`, its `TurnTasks` and the Queue are still the first child,
started in every boot under the same strategy, and in a daemon's boot the
children and their order are as before. A boot that is not the daemon's
starts no transport and no socket, so the only message that reaches its
Queue from outside is a webhook's (`/webhook/whatsapp`, `/webhook/slack`),
where a source run serves the web endpoint (`mix phx.server`), as before the
fix. No claim, start, stop, result or answer the spec models changed.
The `application.ex` citation moved with the code (`:244`).

## Re-read for the whole load and the store's one hand-off (STORE-8)

The fix for `conversation_store`'s STORE-8, and the change before it that
closed the store's last moments after its Repo died, staled the
`conversation_store.ex` pin, pinned whole.
- A conversation's load reads every chat row it holds, where it read the
  newest 1,000.
- A store with a Repo hands every write, and the load a request needs, to
  its writer whether the Repo runs at that moment or not; it no longer asks
  the process registry (`repo_running?/1` is gone). Whether it has a Repo
  at all the application decides as it builds the tree: none with memory
  turned off or on a device.
- Outside the store, a turn's compaction (the post-delivery one inside
  `commit/4`) may now make several summary calls, a pass each, before it
  returns.

None of it touches what this spec models of the store: a turn's messages
are persisted once, in the same step and order, a conversation is loaded
before any write to it, and `append_stopped_marker`'s guard reads the newest
message of the loaded history, which is now all of it. The post-delivery
compaction is still no step here, so its passes add none: the claim still
comes after `commit/4` returns, which now may take longer, and a stop that
ends the turn's task during a pass ends the compaction with the passes
before it committed, each a replace that writes nothing until it commits.
No claim, start, stop, result or answer the spec models changed. The line
reference into `conversation_store.ex` (`append_stopped_marker`'s guard)
moved with the code, to `serve/2` at `:502`.

## Re-read for the answers a phone draws under a reply (2026-12-04)

`b8aedbf2` staled the `turn_runner.ex` pin, in `run_message_loop`, and
`11302420` the `application.ex` pin, pinned whole.
- `run_message_loop/5` puts one more key in the turn's context,
  `draws_choices`, read from the metadata the mobile channel stamped on the
  message from the phone's hello, and appends one more system line to the
  prompt (`ChannelPresentation.choices_line/0`) on a turn that is offered
  `offer_replies` (`OfferReplies.advertise?/1`). Both are pure: no call, no
  write, no message. The user message is persisted, the run started and
  the outcome committed in the same steps and order.
- `application.ex`: the companion supervisor's `:approvals_durable` source
  is now `Companion.Approvals.waiting_cards/1`, which reads the skill
  proposals after a heal's, and its comment says so. No child is added,
  dropped or moved, and `QueueSupervisor` is still the first child in every
  boot.

No claim, start, stop, result or answer the spec models changed. The
`turn_runner.ex` citations moved with the code.

## Re-read for an email draft a phone draws as a card (2026-12-04)

`c74421c2`, `d12e1a83` and `9bf133b4` staled the `turn_runner.ex` pin, in
`run_message_loop`.
- `run_message_loop/5` puts two more keys in the turn's context:
  `draws_email_drafts`, read from the metadata the mobile channel stamped
  on the message from the phone's hello, and `mailboxes`, the mail plugins
  ready as such a turn begins (`EmailDraft.ready_mailboxes/0`), read once
  and on no other turn. Both are read before the loop and write nothing.
- Its outcome then passes through `with_drafts/3`. On a turn stamped
  `draws_email_drafts`, one call to the `ReplyBlocks` holder seals the
  drafts the turn's `email_draft` calls kept (`ReplyBlocks.seal_drafts/2`),
  and the reply's text becomes its sentence followed by the drafts' words;
  a holder that cannot answer is logged, and the reply stands as its
  sentence. The call runs in the turn's task after the loop and before
  `run/5` returns, inside the one "loop" step: a stop or crash during it is
  one during the loop, with no outcome returned. The Queue delivers, and
  `commit/4` stores, the text `run/5` returns, as before.
- At the turn's start, `drop_earlier_records/2` (not pinned) drops the
  conversation's reply records with one `ReplyBlocks.drop/2` call where it
  made one `take/2` call, so drafts an earlier turn never sealed go with
  them. It is still one caught call before the user message is persisted.

No claim, start, stop, result or answer the spec models changed. The
`turn_runner.ex` citations moved with the code.

## Re-read for the context tokens a turn carries (M111, 2026-12-06)

`23b0fc4f5` staled the `turn_runner.ex` pin, in `commit_turn` and
`run_message_loop`.
- `commit_turn/4` ends with `carry_context_tokens/3` where it ended with
  `record_context_tokens_peak/3`: one cast to `MainAgent`, after the
  post-delivery compaction returns and before `commit/4` does. What it
  carries changed: the turn's own measure, or 0 when the provider reported
  none or the commit compacted, where a measure above 0 was sent and a 0
  never. `MainAgent` now replaces the value it holds, where it kept the
  larger. It is still a cast: it waits on nothing, and a `MainAgent` that
  is gone does not fail the commit.
- `run_message_loop/5` makes the same cast after the run, between
  `run_normal` and `with_drafts/3`, when the run was refused for context
  length, carrying the lead route's context window, and makes none
  otherwise. It runs in the turn's task inside the one "loop" step: a stop
  or crash before it leaves the value as it was, with no outcome returned.

No claim, start, stop, result or answer the spec models changed. The value
decides only whether the next turn's preflight compacts, which this spec
does not model. The `turn_runner.ex` citations moved with the code, and
QUEUE-3's code note names the function a kill now skips.

## Re-read for the types an app names in its hello (2026-12-07)

`2ad181c7d` staled the `turn_runner.ex` pin, in comments only: the ones in
`run_message_loop/5`'s options to the loop, and above `with_drafts/3`,
`sealed_drafts/2`, `draws_choices?/1`, `draws_email_drafts?/1` and
`choices_note/1` (not pinned), now say the app session that carried the
turn where they said the phone. No code changed, so no claim, start, stop,
result or answer did. The `persist_user_message` citation moved down one
line with the code, and QUEUE-8's fix note now names `Companion.Turns`' hand-off at the committed
lines (it named an earlier layout, `turns.ex:322-327`).

## Re-read for what a turn hands its commit (2026-12-15)

`1ce9c27e8` staled the `queue.ex` pin and the `turn_runner.ex` pin, in `run`,
`run_message_loop`, `commit` and `commit_turn`.
- `run/5` answers `{:ok, reply, ran}`, where its third was the run's peak
  context tokens: `ran` is that count and the session the run's provider
  calls ran under (`t:TurnRunner.ran/0`). A phone call's backend turn
  answers the same shape under its call's session (`phone_call_ran/2`).
- The Queue hands `ran` on where it handed the count: `run_and_deliver/1`
  to `deliver_response/3`, and that to `commit/4` (`queue.ex:551`), the
  same call at the same point, after the reply is delivered and before the
  claim.
- `commit/4` takes the map and matches its count and its session, and
  `commit_turn/4` reads the count from it as before. `commit_turn/4` names
  the post-delivery compaction's subject from it
  (`Memory.CompactionTelemetry.subject/3`), and `run_message_loop/5` names
  the preflight compaction's from the session it had already minted. A
  subject is what a compaction's telemetry is told under: it adds no call,
  no wait and no message.

No claim, start, stop, result or answer the spec models changed. The
`turn_runner.ex` citations moved with the code: `commit/4` is `:227` (it
was `:201`) and `commit_turn/4` `:237-283` (`:210-256`).

## Re-read for the engine's stop (2026-12-22)

`ccb6a5bdb` staled the `application.ex` pin, in `prep_stop/1` alone: it calls
`FermixCore.EngineStop.prepare/1`, which drains the phone calls as before and
ends the coding turns too, before any child stops. The channels' children,
their order and `QueueSupervisor`'s place among them (`:244`) are as they
were, and nothing here models the engine's stop.

## Re-read for an answered approval that keeps its card (2026-12-29)

`b4a7f2ae6` staled the `application.ex` pin: `boot_plan/4` starts one more child
in a daemon's boot, `Companion.ApprovalBackfill`, last of all, a task that writes
into rows of the timeline and hands no turn to the Queue. `QueueSupervisor`'s
place among the children (`:247`) and everything started before it are as they
were. No claim, start, stop, result or answer the spec models changed.

## Re-read for window control coming out (2026-12-29)

`a52119b29` staled the `turn_runner.ex` pin: a voice call's window task is gone,
so `run/5` hands a phone call's turn to `PhoneCallTurn` and every other turn
to `run_message_loop/5`, and `commit/4` writes nothing for a phone call and
hands every other turn to `commit_turn/4`, as before the window task came.
`run_owner_turn`, `run_window_control`, `commit_owner_turn` and
`commit_window_control` left the pin, and the note on the window task left
*Not modelled*. No claim, start, stop, result or answer the spec models
changed.

## Re-read for an engine with no home to serve (2026-12-30)

`2aeaf14ac` staled the `application.ex` pin: `boot_plan/4` hands the companion
socket's supervisor whose home it serves (`serves/2`: the engine's own, its
server's, or none) where it handed it a tunnel or nothing. The socket is started
at the same place, in a daemon's boot alone, and an engine in the device role, the
only one whose answer changed, takes no message from it either way.
`QueueSupervisor`'s place among the children (`:252`) and everything started
before it are as they were. No claim, start, stop, result or answer the spec
models changed.
