# companion_session: the companion chat socket, one shared conversation

Models the companion chat socket (`companion.sock`) for one conversation that
two clients share:
- each client's `Companion.Connection`, connecting and dropping at any time;
- the request path both transports share (`Companion.Requests`): the durable
  claim, `accepted`, the request coordinator's attempt fence, the user's row,
  announced as it is written, and the request's settlement once ingest
  returned;
- `Companion.Turns`, one process with one mailbox, the settlement owner of both
  transports. It hands every turn to the Queue, sends every stop of a turn it
  handed off, ends every turn on the wire from the Queue's outcome, and settles
  a request the gateway answered without a turn;
- the Gateway Queue;
- the timeline (`FermixCore.Companion.Timeline`, written through
  `Memory.Repo`);
- a scheduled job reporting back through `Channels.Companion.send_message`,
  which stands for a GPT-Live call's rows too (`write_call_row`, written and
  announced the same way);
- one approval, kept by `Companion.Approvals` until it resolves or expires,
  and answered by a `/confirm` or `/deny` command.

The clients follow the rules `FermixCore.Companion.Protocol` exports in
`apps/fermix_core/priv/companion/PROTOCOL.md` ("Keeping a client's timeline",
"Delivery and the outbox", "Approvals"). Each keeps an outbox, resent on every
connection, and a seq cursor that applies a live row (a `row` or a
`text_done`) at cursor + 1. It drops every approval card it shows when
`server_hello` arrives. `PROTOCOL.md` is pinned whole, so a change to those
rules marks the spec STALE.

The spec was first written as a design spec, ahead of the code (70dc7e86). It
was then re-read against the implementation, and re-read again after its
fixes. COMPANION-1 to COMPANION-5 are what the design spec asked of the
implementation. COMPANION-6 and COMPANION-7 were found in the first re-read,
and COMPANION-8 in the implementation's own review. COMPANION-9 to
COMPANION-13 were found in the 2026-09-27 review of the phone channel, which
made `Companion.Turns` the settlement owner of both transports; the re-reads
after it added the settlement, the settlement that fails, and the approval
cards kept across drops and dropped at `server_hello`. All thirteen are fixed
or hold, in the code or in `PROTOCOL.md`'s client rules. The 2026-10-03
re-read for M56's typed turns during a voice call added a turn that ends with
no reply, `turn_done` on companion protocol 2, and each client's version. The
re-read after M56 stage 5 found a second writer the job's row stands for, a
GPT-Live call's row, and the Mac's `row` carrying `kind` and `metadata`,
which no rule reads; nothing the spec models changed. The re-read after M56
stage 6 found one more row that writer stands for, a call's own row when it
ends, written by the task that made the call's gist or by the boot pass after
a restart, and `PROTOCOL.md` describing it; again nothing the spec models
changed. The re-read after M56 stage 7 found two more rows that writer stands
for, a GPT-Live task's running and done rows, written by `Voice.Detached`
after the call has ended (a job's row can be written at any time), and a new
clause of `Requests.cancel`: a version 2 `cancel` with `task_ref` names no
request and never reaches the request store or `Turns`, and stops one voice
task's own turn through its owner, a named stop `turn_queue` proves; a refused
one is an `error` the client acts on no rule for. The request `cancel` the
spec models is unchanged, so nothing it models changed. The re-read after M72
found a reply's `blocks`: in the step that writes a turn's replies, `Turns`
takes the conversation's place records from `FermixCore.ReplyBlocks` once (a
bounded call whose exit is caught as a store call's is), each reply's blocks
are inserted in the transaction that inserts its row (`append_in_tx`) and ride
its `text_done`, and the Mac's `row` carries them, as `PROTOCOL.md`'s new
*Blocks under a reply* says. No client rule reads them, and every row, seq,
ending and settlement is as before, so nothing the spec models changed. The
re-read after M72 section 14 found a place in a block carrying an optional
`apple_place_id` when Apple Maps found it, and the section saying which
backend searched and what a place from each one has. A block's contents are
read by no client rule either, so nothing the spec models changed; nor did
the next re-read, which found the section naming the builds rather than the
platform (the Fermix Mac app's engine searches Apple Maps, the Homebrew and
Linux builds Brave). The re-read after every reply's links became previewed
(`LinkPreviews`, 5e9ec545) found `Turns` scheduling a reply's previews once
its row is written and announced, and `Companion.send_message/3` scheduling a
delivery's after its push; each preview is stored on that row later and
announced as `row_updated`, which the header already leaves out (no seq, no
cursor), and `PROTOCOL.md` naming a stored preview's optional `link`. Every
row, seq, ending and settlement is as before, so nothing the spec models
changed. The re-read after M60 found companion protocol 4: the daemon's
window moves to {3, 4}, and `proposal` and `proposal_resolved` reach only the
owner's version 4 connections, the cards of the proposals still waiting
written after the approval cards in the step that joined the registry
(`send_waiting_proposals`). A proposal has no seq, request or turn, and a
`proposal_answer` is served in the Connection's own step, so `server_hello`,
the approval cards behind it and every rule here are as before; the header
leaves proposals out. The re-read after watcher follow-ups (2026-10-30) found
companion protocol 5: the window moves to {4, 5}; a follow-up's card, a
`proposal` that carries `follow_up` in place of `mandate`, `tool` and
`outside.args_text`, reaches only the owner's version 5 connections, the
waiting cards written after `server_hello` now chosen card by card
(`send_waiting_proposals`, `owner_reads?` reading
`Protocol.server_payload_version`), and its `proposal_resolved` reaches every
owner connection; a mandate's card gains `outside.args` and `outside.reason`,
additive and sent on every version. These are proposal events, with no seq,
request or turn, written in the same steps as before, so `server_hello`, the
approval cards behind it and every rule here are as before; the header names
them among what it leaves out. The line references into `sandbox.ex`, which
had drifted, now point at the pinned functions. The re-read after M85 found a
second block type in `PROTOCOL.md`, `checklists`: the lists a turn's list tools
read or changed, by id, which `Turns` takes with the place records in the same
call, and which rides the same row, `text_done` and history message. No client
rule reads it, and every row, seq, ending and settlement is as before, so
nothing the spec models changed. The re-read after M85 §07 found the owner's
lists on companion protocol 6: `checklists_pull`, `checklist_pull` and
`checklist_edit` are served in the Connection's own step against the lists'
tables, an edit answered `accepted` (or `request_failed`) by its own
`client_msg_id`, deduplicated in the lists' own table and never in the
request store; `checklists` and `checklist` reach only the owner's version 6
connections that pulled the index or hold the list, written from two new
`handle_info` clauses, `{:checklists_changed, _}`, which only marks what is
pending and arms the window's timer, and `:checklists_flush`, which writes
them whole and, on a failed write, ends the connection as a drop does; and
`message` stamps a turn with whether its connection draws lists, which the
turn's prompt reads. None of them has a seq, request or turn, none moves a
cursor or the outbox, and every row, seq, ending and settlement is as
before, so nothing the spec models changed; the header names them among
what it leaves out. The re-read after Always allow (2026-10-31) found a
follow-up's card carrying `follow_up.offers_always_allow` and `proposal_answer`
taking the decision `always_allow`, both additive with no version, and the
approval prompt's card (`cfa_…`) gone: proposal events and a client request
served in the Connection's own step, as before, so nothing the spec models
changed. The re-read after Always On's notice
(2026-10-31) found `home_status_changed` in the same companion protocol 6,
whose window stays {5, 6}: a version 6 connection subscribes to
`Home.StatusWatch` in the step that joins the registry, before it writes
`server_hello` (`watch_home`, a cast that writes nothing), and writes the
notice from its own mailbox whenever the watch tells it. The notice carries no
row, seq, request or turn, and the app answers it by reading management's
`home.status`, so `server_hello`, the approval cards behind it and every rule
here are as before; the header names it among what it leaves out. The line
references into `connection.ex` moved with the code.

The re-read after companion protocol 7 (2026-11-01) found the owner's files:
the window moves to {6, 7}; every `server_hello` carries `commands`, and one
to a connection placed as the owner's carries `attachments` while the media
store runs, both built in the `join` step before the hello is written
(`offer_attachments`, one call to `Companion.Inbox`); an `attach_file` is
served in the Connection's own step through `Companion.Inbox`, which reads
the file into the media store and removes it, answered `attach_status` or
`request_failed` by its `attach_id`, with no seq, request or turn; `dispatch`
refuses a `msg` that names attachments with `attachments_unsupported` before
anything is claimed unless a version 7 owner's connection sent it, as the
codec refused every such `msg` before; and such a `msg` takes the same
claim, `accepted`, attempt and user row, its attachments resolved in
`ingest_span` before the row is written (`resolve_attachments`, unchanged,
and `Channels.Companion.message` now carries what it declared), the row
carrying their `media_refs`. One naming a file the store no longer holds
fails in `ingest_span` before its row, as a request error there always did.
None of it moves a seq, a cursor or the outbox, and every row, ending and
settlement is as before, so nothing the spec models changed; the header
names the files among what it leaves out. The line references into
`connection.ex` moved with the code, and those into `channels/companion.ex`,
which had drifted before, now point at the functions they name.

The re-read after a message's origin (2026-11-02) found `PROTOCOL.md`'s new
*Where a message came from*: a scheduled job's or a cue's message carries
`metadata.origin` (`kind` and `name`) on its row, additive and on every
version, which no client rule reads. `Output.persist_output` now checks a
given origin before it writes and, for one outside its shape, writes nothing
and answers an error, as a refused store write does; the job's row the spec
models is written by engine code that builds only well-formed origins, so
its write and announcement are as before. Every row, seq, ending and
settlement is unchanged, so nothing the spec models changed. The line
references into `channels/companion.ex` moved with the code.

The re-read for earlier messages' origin (2026-11-02) found `PROTOCOL.md`
saying that a row a job's or a cue's run wrote before `origin` existed is
given it when the daemon starts (`Companion.OriginBackfill`). That pass
rewrites only the stored `metadata_json` of rows already written, and only
while it is still what the pass read: it appends no row, takes no
`server_seq`, settles no request and sends no event, so every row, seq,
ending and settlement the spec models is unchanged. Its read and write sit
above most of the `mobile_sql.ex` functions the spec cites, and the line
references below them moved with the code.

The re-read for a reply's time (2026-11-02) found `text_done` carrying `ts`,
the time its row stores, in `PROTOCOL.md`, in `Output.text_done`, and in the
one line of `turns.ex` that builds it: `Output.text_done` now takes the row
the write just returned, where it took that row's `server_seq`, and reads
the row's time from it, as `timeline_message` does. No read, write, seq or
announcement is added or moved, and the event reaches the same connections
at the same point, so nothing the spec models changed. No line the spec
cites moved.

The re-read for a phone's list channel (M85 E4, 2026-11-09) found a third
kind of connection on this socket's code: a phone's lists reach the daemon
as a `Connection` in the lists scope, carried in the phone's own session
(`PROTOCOL.md`'s *Lists*, the mobile protocol's *Lists on a phone*). It
takes only the hello and the three list events, and `dispatch` refuses
anything else from it as `unknown_event` and closes; `join` registers it
under `{:lists, profile}`, which only the list notifier reaches, never under
the profile the fan-out writes rows, read state and streams to; and
`send_pending_approvals` writes it no card. It sends no `msg` or `command`,
so it runs no request and no turn, and it never sees a row, a seq or a
settlement. For the owner's connections the spec's two clients are, each of
those steps is as before: the scope test passes every event, the key is the
profile, the cards are written. `turns.ex` changed only in its docs. So
nothing the spec models changed. The `connection.ex` and `turns.ex` line
references, which had drifted by up to six lines before this change, now
point at the committed code.

The re-read for the window running both ways (M97, 2026-11-10) found
`client_hello.min_protocol_version` in `PROTOCOL.md` and in `hello`: a
client newer than the daemon's window that still speaks its newest version
is served that version, joins the registry under it and is told so in
`server_hello.protocol_version`; a client that sends no such field is
negotiated as before. The connection's version is still fixed in the one
step that joins the registry and writes `server_hello`, before any event,
and it is what the silence gate and the version filter read, so `Connect`
and every rule are as before; the header and `Connect`'s comment now say
the version is the one the connection is served. The line references into
`connection.ex` moved with the code.

The re-read for companion protocol 8 (events drawn as cards, 2026-11-13)
found the window at {7, 8} and a reply's `events` block, built from the
turn's event tools' records beside its places and lists. Every frame a
connection writes now passes `ReplyBlocks.for_session/4` in `encode`, which
keeps only the block types the connection's version carries, and a turn it
carries is stamped `draws_events` from version 8 beside `draws_lists`. Both
are a block's contents and a stamp no step here reads: no seq, cursor,
claim, request or turn changes, and no check's setup or verdict moves. The
line references into `connection.ex` moved with the code.

The re-read for the lift of the lists' mechanism (M89 S0, 2026-11-13) found the
connection's pull, edit and flush serving any kept kind through one set of
functions over a `Companion.KeptKind` module, with the lists' `Companion.Checklists`
the one kind, and the holding state in `Companion.Kept`. The messages and steps
the spec names are as before: `{:checklists_changed, _}` and `:checklists_flush` in
`handle_info`, a pull or a `checklist_edit` served in the Connection's own step
against the lists' tables, a write that fails ending the connection as a drop
does. No seq, cursor, claim, request or turn changed. The line references into
`connection.ex` moved with the code.

The re-read for the owner's trips (M89 E2 and E3, 2026-11-13) found a reply's
`trips` block beside the others, and the trip family on companion 8: `trips_pull`,
`trip_pull`, `trip_edit` and `trip_share` served in the Connection's own step through
`Companion.Trips`, the second kept kind, and `{:trips_changed, _}` and `:trips_flush`
in `handle_info`, each with no seq, request or turn, as the lists' are; a phone's list
channel takes the same events; and a turn stamped `draws_trips` once its connection
pulled the trips index (`Channels.Companion.message`), which no step reads. No seq,
cursor, claim, request or turn changed. The line references into `connection.ex`
moved with the code.

The re-read for the review's fixes (2026-11-13) found `PROTOCOL.md` changed in
words only: the trips' size bound, a trip edit refused for an id a list's edit
used, titles kept in Unicode NFC, and a day's move before `day_id`'s day. No event,
field, step or rule the spec reads changed. A later change said in words that a device's add or move after a day's own
row puts the stop first in that day; nothing the spec reads changed.

The re-read for outbound phone calls (M94, 2026-11-17) found the token's
window chosen per request in `store_pending_grant`: an access-sensitive
request may name its own (`ttl_ms`, at most 15 minutes, `grant_ttl_ms`), which
the access gate's new kind, a phone call the owner confirms, sets to five
minutes and shows as its card's `ttl_s`; every other token still lives 60
seconds, as its card says. The token and its card still expire together, the
first `take` still consumes the token, and the confirm and deny paths are
unchanged, so nothing the spec models changed. `grant_ttl_ms` and
`grant_pending_record`, which set the expiry `validate_pending` reads, are now
pinned beside `store_pending_grant`. A phone call's result turn that parked
on an approval now carries its call (`phone_call_result`) into the turn its
confirmation re-ingests, a part of the grant resume the spec leaves out. The
line references into `sandbox.ex` moved with the code.

`f2a874b8` (M94, 2026-11-17) made the grant resume carry the owner request's
identity (`request_id`) into the re-ingested turn, in `synthesize_resume_message`,
a part of the resume the spec leaves out; no pinned function changed. The
citations of `take_pending` and `validate_pending` moved down by six with the
code.

**The Queue is one abstract process.** The runner takes one `.tla` per spec,
and `turn_queue` proves the Queue's rules against `queue.ex`, so this spec takes
them as given:
- one turn at a time per conversation (`maybe_start_next_request`;
  `turn_queue`'s `SingleFlight`, which rests on `StartsWhenIdle`);
- one outcome per turn, through the claim (`claim_active_turn`;
  `AtMostOneOutcome`);
- a named stop (`stop_turn`) that ends the named message's turn only, and spares
  it once it has claimed its outcome. This is `turn_queue`'s
  `OnlyNamedTurnCancelled`, which rests on `StopTurnNamesTurn` (its checks 18
  to 19b). This spec uses the same switch and rule names for the same claim,
  observed on the wire.

As in `queue.ex`, a turn starts in the callback that enqueues it or that clears
the previous turn. It then claims its outcome (after the commit) and invokes it.

**Only the daemon-to-client side of a socket is a queue**: the Connection's
mailbox, then the socket, in order. A client event, the Connection's handling
of it, and the request worker, Repo and Queue calls it makes are one step, up
to the worker's casts into `Turns`. Nothing distinct is lost this way:
- A client event lost in a drop looks to the client exactly like one whose
  answer was lost, because the client acts only on answers.
- An event delivered late is the same as one sent late, and users here cancel,
  answer or resend at any moment.

`Turns` is a separate process: hand-offs, settlements, cancels and the Queue's
outcomes queue in its mailbox and are handled in order. Nobody waits on it for
a request's fate: the hand-off and the settlement are casts. `Turns` itself
waits on the Queue for each stop it sends, with no timeout, and the Queue
answers however busy it is, so the model folds the Queue's stop into that
`Turns` step.

**What the code does, as modelled:**
- A `msg` is claimed under its `client_msg_id` and answered `accepted` before
  anything runs (`claim_and_run`). The coordinator starts one attempt
  (`acquire_and_run`). The attempt writes the user's row and announces it to
  every connection as a `row` (`announce_user_row`, through
  `Companion.Fanout`). It then calls `Turns.handle_message`, which casts the
  hand-off into `Turns`' mailbox. A slash command the gateway answers without a
  turn hands nothing off.
- Once ingest returned, the worker moves the coordinator's fence onto `Turns`
  and casts the request's settlement behind its hand-off
  (`settle_after_ingest`). `Turns` completes the request only if no turn was
  handed off for it (`settle_unless_handed_off`): a turn settles from its
  outcome instead. A completion that fails, in the store or by a raise in the
  request path's settle code, is followed by one failure write for the
  attempt and by `error{request_failed, client_msg_id}` to the connection that
  sent the request (`run_settle`; `Requests.fail_attempt`, `report_failure`).
- `Turns` hands the turn off in one step of its process (`hand_off`): it reads
  the request's cancel mark and either ends a marked request with one
  `turn_error` (settling it failed) or enqueues it. A `cancel` goes through
  `Requests.cancel`, for both transports: it marks the request first
  (`cancel_request`, one Repo call), then asks `Turns`, which sends
  `Queue.stop_turn` for a turn it handed off, after that turn's enqueue, and
  waits for the answer (`stop_in_queue`).
- `Turns` holds a turn's reply until the Queue's outcome:
  - `{:completed}` writes the reply row, fenced to the running attempt, and
    announces `text_done{server_seq}`, then completes the request;
  - `{:completed}` of a turn its runner said ends with no reply (M56 §4.4: a
    turn of the chat during a GPT-Live call, which answered exactly
    `[SILENT]`) writes no row, completes the request and announces
    `turn_done`, live-only and sent only to a client that declared companion
    protocol 2. The runner's word (`Turns.silent`), its reply and its outcome
    come from the turn's one process in that order, so they are one event,
    `"quiet"`;
  - `{:cancelled}` settles the request failed and announces one `turn_error`,
    which is live-only.
- Whether a turn may end with no reply is frozen when it starts, at the
  queue's checkout (`MainAgent.turn_state` -> `Voice.Bridge.chat_call` ->
  `Companion.every_client_reads?`): only a turn this socket's transport runs,
  while every client joined then declared version 2. A phone turn in the chat
  (M56 D9) is never offered it: the phone's channel writes a reply as it
  comes, so there is no held reply to drop (`Voice.Bridge.chat_call` offers it
  to the companion channel alone). Each
  client's version is fixed for the run (`V1Clients`), and the clients joined
  at the start are kept as the turn's watchers.
- Every writer gets `server_seq` from the per-profile counter inside the
  insert's transaction (`append_in_tx`).
- A Connection joins the registry before it writes `server_hello`, and writes
  every approval card still waiting right behind it. It writes every
  `history_page` to the socket in the step that read it (`read_opts`). A page
  is cut to fit its byte budget (60 KiB on this socket): it keeps its oldest
  rows, at least one, and its `next_after_seq` names the last row it kept.
- A job's row is written, then announced as a `row` by the job's own process
  (`send_message` -> `announce_written`).
- An approval is a single-use token, stored by `store_pending_grant` for a
  directory grant or for a coding run's vendor-config change to acknowledge.
  `Companion.Approvals` keeps its card for the transport that raised it and
  announces it there in the same call, through the one announce that also
  carries its end. The first `/confirm` or `/deny` that `take`s the token
  applies the answer; `Approvals.resolve` forgets the card and announces
  `approval_resolved`. When the card's `ttl_s` runs out, `Approvals` drops it
  and announces `approval_resolved{expired}`. The turn does not wait on it. A
  client drops every card it shows when `server_hello` arrives and keeps only
  the cards sent after it, since `approval_resolved` goes only to the
  connections open when the card ends.

**Environment switches** (set per check):
- `ClientsCanDisconnect`: a connection drops, and what is in its mailbox or on
  the socket is lost. A request worker runs on, since it is not linked. The
  client keeps its outbox, its view, and any approval card it shows until its
  next `server_hello`. `MaxDrops` bounds the drops.
- `MessagesCanBeResent`: a client resends a message it has no `accepted` for
  yet, at any moment on a live connection, at most once per message.
- `TurnsCanBeCancelled`: a user sends `cancel{client_msg_id}` for any message of
  the shared conversation, whatever state its request is in. `MaxCancels`
  bounds the cancels.
- `DeliveriesWhileOffline`: a scheduled job reports back once, at any moment,
  including while no client is connected.
- `PagesCanBeCut`: rows are long enough that a `history_page` holds fewer rows
  than its limit, at least one.
- `SettlesCanFail`: the settlement of a request answered without a turn fails:
  its completion write returns an error or exits, or the request path's settle
  code raises.
- `SilentTurns`: a GPT-Live call in the chat is up, so a turn whose snapshot
  lets it end with no reply may answer exactly `[SILENT]`. With it off the
  silence decision is never taken and the state space is the one before.
  `V1Clients` names the clients on companion protocol 1. Since protocol 3 the
  daemon refuses a version 1 hello (since protocol 4 a version 2 one too, and
  since protocol 5 a version 3 one, its window being {4, 5}), so only checks
  34 and 35, which prove the silence gate the code keeps, name one.

**Mechanism switches** (`TRUE` is the real code; each is switched off only by
the checks that show a rule needs it):
- `OutboxResend`: the client's outbox, resent on every new connection
  (`PROTOCOL.md`).
- `AcceptedDedupe`: a known `client_msg_id` is claimed as a duplicate
  (`claim_request_in_tx`, `classify_claim`). The coordinator starts no second
  attempt of a request running, completed or failed
  (`request_coordinator.ex:166-173`).
- `SeqCursor`: the client's cursor rules (`PROTOCOL.md`).
- `SubscribeBeforePull`: the Connection joins the registry before
  `server_hello` (`join`, `connection.ex:708-726`).
- `PageWrittenInReadStep`: the Connection writes `history_page` to the socket
  in the step that read it (`read_opts`, `connection.ex:1542-1546`). `FALSE`
  sends it through its own mailbox, where a live row sent after the read can
  overtake it.
- `AnnouncesEveryRow`: every row written outside a turn's completion is
  announced as a `row` as it is written: the user's row (`announce_user_row`,
  `connection.ex:1530-1531`) and a delivery (`announce_written`,
  `channels/companion.ex:501-504`), both built by `Companion.Output.row` and
  sent through `Companion.Fanout.announce`. `FALSE` announces no user row.
- `SingleAnswer`: `Confirmations.take` is an `:ets.take`, the sole consumer of
  a token (`confirmations.ex:21-31`).
- `ResendsPendingApprovals`: the Connection writes every card still waiting
  right after `server_hello`, in the step that joined the registry
  (`send_pending_approvals`, `connection.ex:787-798`, from
  `Approvals.pending`). `FALSE`: a card goes out once, live.
- `DropsCardsAtHello`: when `server_hello` arrives the client drops every card
  it shows and keeps only those sent after it (`PROTOCOL.md` "Approvals").
  `FALSE` keeps a card across a drop until an `approval_resolved` reaches it.
- `OneTurnAtATime`: `maybe_start_next_request` (`queue.ex:317-325`).
- `StopTurnNamesTurn`: a stop ends the named message's turn only
  (`Queue.stop_turn`, `stop_named_in`, `queue.ex:185`, `:1048-1085`). `FALSE`
  is the conversation stop.
- `CancelMarksRequest`: a cancel is recorded on its request first
  (`Requests.cancel`, `requests.ex:197-213`; `cancel_request`,
  `mobile_sql.ex:1061-1080`). `Turns` reads the mark and enqueues in one step
  (`hand_off`, `turns.ex:394-408`), and sends every stop of a turn it handed
  off itself, after the enqueue (`turns.ex:309-312`, `stop_in_queue`,
  `:525-536`). `FALSE` is the code before 431d5663: the Connection called
  `Queue.stop_turn` directly.
- `OutcomeEndsTurn`: a turn ends on the wire only from the Queue's outcome, in
  `Turns`; the cancel writes nothing.
- `SettleAfterIngest`: once ingest returned, the request worker casts the
  request's settlement to `Turns` (`settle_after_ingest`,
  `requests.ex:488-492`). `FALSE` is the code before: a message the gateway
  answered without a turn stayed `running`, and the next boot ran it again.
- `SettleUnlessHandedOff`: `Turns` settles that request only if no turn was
  handed off for it (`handle_cast({:settle_unless_handed_off, ...})`,
  `turns.ex:354-360`). `FALSE` completes it regardless, as the code before did
  for every `command`, so a command that became a turn (`/ultra`) had its reply
  refused.
- `FailsUnsettled`: a settlement that fails is followed by one failure write
  for the attempt and by `error{request_failed, client_msg_id}` to the client
  that sent the request (`settle_inline`, `run_settle`, `turns.ex:435-470`;
  `fail_attempt`, `report_failure`, `requests.ex:525-545`), through the
  transport's `report_failure`, which the connection writes as a failed
  worker's error (`connection.ex:1518-1525`, `:459-460`). `FALSE` only logs the
  failure: the request stays `running`, and the next boot runs the command
  again.
- `SeqAssignedOnInsert`: the seq comes from the counter inside the inserting
  transaction (`append_in_tx`, `mobile_sql.ex:1296-1303`). `FALSE`: a writer
  reads the counter, then inserts in a second call.
- `SilenceGate`: a turn may end with no reply only if every client joined
  when it started declared version 2 (`MainAgent.live_call`,
  `Voice.Bridge.chat_call` for a turn on this socket's channel,
  `Companion.every_client_reads?`, frozen into the turn's snapshot). `FALSE`
  offers silence whoever is joined.

**Bounds** (set per check): `Clients` (always two), `Senders` (the clients
whose users type), `InlineSenders` (the senders whose messages are slash
commands answered without a turn), `MsgsPerSender`, `PageLimit` (2),
`Approvals` (0 or 1), `MaxDrops`, `MaxCancels`. Each check uses only the
entities its rules need. Invariant checks in which both clients type the same
kind of message reduce by their symmetry.

## What holds

**Check 01** holds with one client typing, a drop, resends, pages cut to their
byte budget, and a job reporting back at any moment:
- Every client shows a gapless, duplicate-free prefix of the timeline at all
  times, and all of it once it and the conversation are at rest
  (`TimelineConverges`). This rests on:
  - `SeqCursor` (check 02);
  - `SubscribeBeforePull` (check 03);
  - `PageWrittenInReadStep` (check 20), COMPANION-6's fix.
- Every row's seq is higher than the one before (`SeqStrictlyIncreasing`).
  This rests on `SeqAssignedOnInsert` (check 04).

Witnesses 18 and 19 show why the cursor rule has two halves: live rows arrive
out of seq order, and a page and a live row can carry the same row. Witness 30
shows a page cut to its byte budget reaching a client, with more to pull.

**Check 05** holds with a drop and resends, both clients typing:
- No message is handed to the Queue twice (`RunAtMostOnce`). This rests on
  `AcceptedDedupe` (check 06).
- The conversation never runs two turns at once (`OneTurnOnTheWire`). This
  rests on `OneTurnAtATime` (check 07).

Witness 08 shows a resend claimed while its message's turn is running.

**Check 09** holds with a cancel for any message at any moment, both clients
typing:
- No `text_done` follows a `turn_error{cancelled}` for the same turn
  (`NoDoneAfterCancel`). This rests on `OutcomeEndsTurn` (check 10).
- A cancel ends only the turn it names (`OnlyNamedTurnCancelled`). This rests
  on `StopTurnNamesTurn` (check 11), as it does in `turn_queue`.
- A message whose cancel arrived after its claim and before its hand-off never
  runs and is never answered (`CancelledRequestNeverRuns`). This rests on
  `CancelMarksRequest` (check 24), COMPANION-8's fix. Witness 25 reaches that
  window.

**Check 21** holds in check 09's setup, with pages cut to their byte budget:
every client shows the timeline, a cancelled message's row included
(`TimelineConverges`). This rests on `AnnouncesEveryRow` (check 22),
COMPANION-7's fix, and still on `SeqCursor` (check 23).

**Check 26** holds with one client's message becoming a turn and the other
client's a slash command answered without one, whose settlement can fail,
resends, and a cancel for any message at any moment:
- Once `Turns` has nothing left to do and no turn waits or runs, every
  accepted request is settled, so no boot runs again a request that was
  answered or failed (`RequestsSettle`). This rests on `SettleAfterIngest`
  (check 27), COMPANION-9's fix, and on `FailsUnsettled` (check 31),
  COMPANION-12's fix.
- No turn completes after its request was settled, which would refuse its
  reply (`ReplyNeverRefused`). This rests on `SettleUnlessHandedOff` (check
  28), COMPANION-10's fix.

Witness 32 shows a settlement that fails: the request is failed and its
client told.

**Check 12** holds with both clients shown the approval, a drop, and a cancel:
- At most one answer to it is ever applied (`ApprovalAnsweredOnce`). This
  rests on `SingleAnswer` (check 13). Witness 14 shows both clients answering:
  one take resolves the approval, and the other client, still showing the
  card, answers too and is refused.
- While the approval waits, every client that has caught up shows its card,
  one that connected after the card went out included
  (`PendingApprovalShown`). This rests on `ResendsPendingApprovals` (check
  29), COMPANION-11's fix.
- Once it no longer waits, no client that has caught up shows it, one that was
  away when it was answered or expired included (`NoStaleCard`). This rests on
  `DropsCardsAtHello` (check 33), COMPANION-13's fix.

**Check 34** holds with a GPT-Live call in the chat, a version 2 client typing,
a version 1 client that may drop and reconnect, and a turn free to end with no
reply whenever its snapshot allows: no turn ends with `turn_done` while a
version 1 client watched it start (`NoTurnLeftThinking`), so no version 1
client is left showing a turn as thinking. This rests on `SilenceGate` (check
35). Witness 36 shows a turn ending with `turn_done` while a client watches
it: the version 1 client had dropped before the turn started.

**Check 15** (liveness) holds with a drop that can lose any answer, and a job
reporting back while no client is connected. Fairness is on the steps Fermix
drives only: the clients' reconnect loop, their reading and their outbox, the
Connections, `Turns`, a running turn, and the job's announcement.
- Every typed message is acknowledged to the client that sent it
  (`AckAtLeastOnce`). This rests on `OutboxResend` (check 16).
- Every client shows the delivery (`OfflineDeliveryArrives`). This rests on
  `SeqCursor` (check 17).

Each `needs` check breaks its rule by this path (states in TLC's
counterexample):

| Check | Switched off | Counterexample |
|---|---|---|
| 02 | `SeqCursor` | 5 states: the job writes and announces row 1 while no client is connected; the client connects and never pulls it |
| 03 | `SubscribeBeforePull` | 7 states: the client's page is read before its Connection joins the registry, and a row is announced in between |
| 04 | `SeqAssignedOnInsert` | 6 states: the job reads the counter (0), the client's message writes row 1, and the job inserts a second row 1 |
| 06 | `AcceptedDedupe` | 8 states: a resend, before its `accepted` is read, is handed to the Queue a second time |
| 07 | `OneTurnAtATime` | 10 states: the second client's message starts while the first client's turn runs |
| 10 | `OutcomeEndsTurn` | 10 states: the turn has finished, its `{:completed}` is still in `Turns`' mailbox, and a cancel answered at once is followed by `text_done` |
| 11 | `StopTurnNamesTurn` | 14 states: a cancelled request is ended at its hand-off; the cancel's stop, still in `Turns`' mailbox, then reaches the Queue as the conversation stop and kills the other client's turn |
| 13 | `SingleAnswer` | 15 states: one client's answer takes the token; the other, still showing the card, answers too and is applied as well |
| 16 | `OutboxResend` | a lasso: a drop loses the `accepted`, and the client never sends the message again |
| 17 | `SeqCursor` | a lasso: the delivery lands while a client is offline, and it never pulls it |
| 20 | `PageWrittenInReadStep` | 14 states: COMPANION-6's path |
| 22 | `AnnouncesEveryRow` | 10 states: COMPANION-7's path |
| 23 | `SeqCursor` | 9 states: a client that connects after a message's row was announced never pulls it |
| 24 | `CancelMarksRequest` | 6 states: COMPANION-8's path |
| 27 | `SettleAfterIngest` | 4 states: COMPANION-9's path |
| 28 | `SettleUnlessHandedOff` | 9 states: COMPANION-10's path |
| 29 | `ResendsPendingApprovals` | 13 states: COMPANION-11's path |
| 31 | `FailsUnsettled` | 5 states: COMPANION-12's path |
| 33 | `DropsCardsAtHello` | 18 states: COMPANION-13's path |
| 35 | `SilenceGate` | 10 states: the version 1 client connects, the version 2 client's message starts its turn with both joined, and the turn ends with `turn_done`, which the version 1 client is never sent |

The settlement `Turns` is sent after every hand-off made several paths one or
two states longer than they were before it: `Turns` handles that settlement
between the hand-off and what follows.

The whole spec runs in about a minute and a half with the runner's one worker
(96 s; up to two minutes on a loaded laptop). The largest checks are 15
(63,810 states and its liveness graph, 22 s), 05 (644,722 states, 16 s), 01
(568,195 states, 12 s), 12 (256,995 states, 6 s) and 26 (147,864 states,
5 s). Every other check takes a few seconds.

Each `holds` check was also run once by hand, with four workers, with one more
of an entity its rules are about. All still hold:

| Check | One more | States |
|---|---|---|
| 01 | drop (2) | 1,452,877 |
| 05 | drop (2) | 2,564,390 |
| 09 | cancel (2) | 140,954 |
| 12 | drop (2) | 981,243 |
| 15 | drop (2) | 210,613 |
| 21 | cancel (2) | 182,444 |
| 26 | cancel (2) | 540,622 |

## Not modelled

- `text_delta`, `tool_event`, `turn_started` and `read_state`: live-only, never
  in the timeline, and no rule reads them. `read_state` is a frontier the
  daemon caps at the newest row and announces to every watcher, the phones
  included.
- A voice call's hand-off turn reporting what it read (`{:outside_sources,
  set}` on its stream before its reply, 2026-10-27): only a turn with a voice
  call id sends it, to the voice channel, and no companion client reads it.
- `history_search` and scroll-back through `history_pull{before_seq}`: reads
  below the cursor that never move it. `search_results` is written in the
  reading step like a page (453c24fc).
- The phone. It shares this timeline: its rows and `read_state` reach this
  socket through `Companion.Fanout`, each wire in its own shape (a row is built
  once, by `Companion.Output.row`), and this socket's reach the phones, a
  turn's reply as a `row`. A turn's stream and its ending, and an approval card
  with its resolution, stay on the transport that raised them, the only one
  its token resolves from. A phone's row reaches this spec's clients as the
  job's row does. This spec is two clients on `companion.sock`. The phone's
  turns run in this conversation's queue too (M56 D9): a phone turn waits as
  another sender's would, its cancel names its own message id (the named stop
  `turn_queue` proves), it is never offered silence, and it ends on its own
  wire: a completed one with `turn_done` after the rows it wrote (mobile
  protocol 2, `announce_completed`), which no rule here reads. A delivery written through `Channels.Companion.send_message` (the
  job's row) is also pushed to the phones while their channel runs, after its
  announce (`Mobile.schedule_push`, the proactive row's push `mobile_push`
  models); no rule here reads it.
- A phone's revocation. `Turns` runs it in its own mailbox as a cancel of
  every unsettled request the device claimed: one step marks them all and
  stops each turn it handed off (`handle_cast({:revoke_device, ...})`,
  `turns.ex:362-374`), so the device registry that forgot the phone never
  waits on the store.
- A cancel that arrives before its request is claimed. There is no request to
  mark, so `cancel_request` answers `not_found`. `PROTOCOL.md` scopes the
  guarantee to a cancel after `accepted`, and so does
  `CancelledRequestNeverRuns`.
- A failed turn: `{:failed}` ends a turn through the same path as
  `{:cancelled}`.
- A daemon restart and boot recovery. Recovery hands a request off through the
  same `Turns` step, so it reads the mark (431d5663); the model has no boot
  step to check that.
- A Queue crash (`Turns` ends its turns as `interrupted`, `turns.ex:377-383`),
  and a hand-off `Turns` cannot complete (a mark it cannot read, a Queue
  already gone), which ends like a marked one. A cancel whose stop finds its
  Queue gone is left to that `:DOWN`: `stop_in_queue` (`turns.ex:525-536`)
  waits with no timeout, so its call exits only when the Queue was already dead
  (`:noproc`) or dies during the stop (its exit reason), and it catches only
  that exit of its own call; until the review's third round (its R3-2) a Queue
  that died during the stop crashed `Turns`. A store call that exits inside
  `Turns` is logged as that request's error and the turn still ends once
  (`guarded/3`, `turns.ex:733-743`). A raise in `Turns`' own code or store
  calls is a defect: it crashes `Turns` to `Companion.Supervisor`
  (`rest_for_one`), which releases the requests it fenced. A request worker's
  crash.
- A slash command's answer: `Turns` writes and announces it as a `row`
  (`write_untracked`), as a delivery is. Only the command's settlement is
  modelled. A command that answers later (`/background`, a `/skills` review or
  approval), typed as a `msg` or sent as a `command`, defers its request, which
  settles when the command reports.
- The report of a failed settlement. Its `error{request_failed}` goes to the
  connection that ran the request, best effort (lost if that connection
  dropped), and it can follow the command's own answer row; no client rule
  reads it, so the model only records it (`told`). The failure write never
  fails here: with the store down for both writes, the request stays `running`
  and the next boot runs it again, and both failures are logged. A failure
  after the completion committed (a raise in the phone's `after_settle`) tells
  the phone `request_failed` for a request it saw answered; only a defect
  reaches it.
- The two casts of one request worker are appended to `Turns`' mailbox
  together. Another process's message can land between them in the daemon;
  the only one that could change the settlement's decision is the turn's own
  outcome, and `Turns` keeps the request in its `ended` list, so the
  settlement is still skipped.
- The grant resume a confirmed approval re-ingests as a new turn (`sandbox.ex`
  `resume_request`).
- What the harness of a coding run asks the chat the run is from. Its message is
  a row, written and announced as a job's is, with no card, so no step here shows
  it, drops it or announces its end. Its token is a kind of its own, which keeps
  how it ended once it was taken (`Confirmations.finish`), and its answer is a
  command that answers later.
- Companion protocol 4's proposals (M60). `proposal` and `proposal_resolved`
  reach only the owner's version 4 connections (`write_in_version`), announced
  through `Channels.Companion.broadcast` (`Companion.Proposals`) with no seq,
  request or turn, so they move no cursor. The card of every proposal still
  waiting follows the approval cards in the step that joined the registry
  (`join`, `send_waiting_proposals`), so `server_hello` and the approval cards
  keep their order, and a write there that fails ends the connection as a drop
  does. A `proposal_answer` is served in the Connection's own step against
  `cue_proposals`, which no step here reads, and its `accepted` answers no
  `msg` or `command`, so no outbox rule reads it. That a confirmed proposal
  runs at most once is `cue_inbox`'s.
- Companion protocol 5's follow-up cards (watcher follow-ups). A card that
  carries `follow_up` in place of `mandate`, `tool` and `outside.args_text`
  reaches only the owner's version 5 connections (`owner_reads?`, from
  `Protocol.server_payload_version`), a waiting one after `server_hello`
  included, and its `proposal_resolved` every owner connection. A mandate
  card's `outside.args` and `outside.reason` are additive and ride every
  version. They are proposal events, left out as above.
- The peer check at the hand-over (`handle_info(:socket_handover)`,
  `connection.ex:390-397`). A client the daemon cannot place is sent
  `error: unidentified_client` and closed before a line is read, which the
  client sees as a drop before `server_hello`. The caller it places rides on
  each turn (`metadata.caller`) and decides only what the turn's tools may do.
- The LLM and tools, the ConversationStore, attachments, authentication and
  the socket's 0600 mode: single-call rules that ExUnit covers.
- A GPT-Live call's rows (`Channels.Companion.write_call_row`, M56 §4.2,
  §4.5): a result the voice cannot say, written from the call's session, and
  the call's one row when it ends, written after the session has gone by the
  task that made its gist (`Realtime.CallGist`) or, after a restart, by the
  boot pass (`Voice.CallRowSweep`). Each goes through the same proactive
  write and announcement as a job's delivery (`Output.persist_text` with its
  key, then `announce_written`), so the job's row stands for them. They are
  deduplicated per task revision or per call, as a keyed delivery is, and
  their `kind` and `metadata.call`, which the Mac's `row` carries, are read by
  no client rule.
- The Live voice mirror (`Voice.ChatMirror`, M56 §4.3). While a call in the
  chat is up, `Turns` tells it each turn of the chat's conversation it hands
  off and, as one completes, its answer: a cast to the call's session and one
  ConversationStore read, whose exit is logged. No request, turn or wire state
  moves, so no rule here reads it.
- Between a turn's checkout and its `turn_started` the runner reads history
  and builds the prompt; the model folds both into the turn's start. A version
  1 client that joins in that window, after the silence decision and before
  `turn_started`, would see the turn start and, if it ends with no reply,
  never see it end until the next turn begins. The window is the runner's own
  set-up, milliseconds; it is not modelled.
- `turn_done` on the wire: no client rule reads it (a client clears the turn
  it shows, which the model does not track), so it is recorded as the turn's
  ending (`ends`) and not put on the wire. A version 1 connection drops it
  (`write_in_version`), an ExUnit rule.
- Other conversations: the Queue keys all state by conversation.

## Findings

Every finding below was walked through the code and is fixed, or holds by
construction. None was reproduced on a running daemon. The `needs` check named
under each brings its counterexample back with its fix's mechanism switched
off; open `tla/out/companion_session/<check>.txt` after a run to see the path.

### COMPANION-1: `cancel` could not be built on `Queue.stop_conversation`
- **Severity:** medium. One client's cancel stopped the other client's turn.
- **Status:** fixed (286b43dd, 768ea8df). `Queue.stop_turn/3` stops one message
  by its id, and `cancel` names the `client_msg_id`. `turn_queue` models the
  stop (checks 18 to 19b).
- **Checks:** 09 holds; 11 breaks `OnlyNamedTurnCancelled` with the
  conversation stop.

### COMPANION-2: a connection must join the fan-out before its history is read
- **Status:** holds in the code (b9248004): `join` registers the Connection
  before it writes `server_hello` (`connection.ex:708-726`).
- **Checks:** 01 holds; 03 breaks `TimelineConverges` with the join after the
  first page.

### COMPANION-3: a cancel must not end the turn on the wire
- **Status:** fixed (768ea8df). `Companion.Turns` ends every turn from the
  Queue's outcome and only from it, and the cancel writes nothing.
- **Checks:** 09 holds; 10 breaks `NoDoneAfterCancel`.

### COMPANION-4: a client must drop rows at or below its cursor, and pull on a gap
- **Status:** documented in `PROTOCOL.md`'s client rules. They now apply to
  every live row, a `row` or a `text_done` (7f4e122d). The clients live outside
  this repository.
- **Checks:** 01, 15 and 21 hold; 02, 17 and 23 break without the cursor.

### COMPANION-5: `server_seq` must be assigned in the insert
- **Status:** holds in the code. Every writer (`append_in_tx`) reads and bumps
  the per-profile counter inside one transactional Repo call.
- **Checks:** 01 holds; 04 breaks `SeqStrictlyIncreasing`.

### COMPANION-6: a live reply that overtakes a history page is lost
- **Severity:** medium. The window was short, but the reply a user waited for
  could stay unshown for as long as the conversation stayed quiet.
- **Status:** fixed (453c24fc). `history_page` and `search_results` are written
  to the socket in the step that read them (`read_opts`), so a live row for a
  row written after the read reaches the socket after the page.
- **Checks:** 01 holds; 20 (14 states) breaks `TimelineConverges` with the page
  sent through the Connection's mailbox.
- **Counterexample (check 20):**
  1. A client's pull after `server_hello` is read: its page is not yet sent.
  2. A message's turn completes, and `Turns` writes the reply as row 2 and
     announces its `text_done`. That lands in the Connection's mailbox ahead
     of the page.
  3. The client drops row 2 as a gap, because its pull is still out.
  4. The page, read before row 2 existed, lacks it. The client is at rest
     without the reply.

### COMPANION-7: a message whose turn writes no reply stayed off every client's timeline
- **Severity:** low. The other client never showed a cancelled or failed
  message until the conversation moved on or it reconnected.
- **Status:** fixed (7f4e122d). Every row written outside a turn's completion
  is announced to every connection as a `row` as it is written: the sender's
  own user row, a slash command's answer, a delivery, and a row the phone
  writes. `accepted.server_seq` is set only on a duplicate, as the reply's seq.
- **Checks:** 21 holds; 22 (10 states) breaks `TimelineConverges` with the user
  row not announced.
- **Counterexample (check 22):** a client sends a message; its row 1 is written
  and not announced. The client cancels it before the hand-off, and `Turns`
  ends it with one `turn_error`. The conversation is at rest, and no client
  shows row 1.

### COMPANION-8: a cancel between `accepted` and the hand-off was lost
- **Severity:** medium. A user who cancelled right after `accepted` still got
  the message run and answered.
- **Status:** fixed (431d5663), found in the implementation's review, not by
  this spec. The cancel is recorded on the request first (`cancelled_at`,
  `cancel_request`). `Turns` owns the hand-off: in one step of its process it
  reads the mark and either ends a marked request with one `turn_error` or
  enqueues it. It sends every `Queue.stop_turn` itself, after its own
  enqueue, so a stop never overtakes the turn it names. Boot recovery hands off
  through the same step (not modelled). `Requests.cancel` now runs this flow
  for both transports, the phone's included.
- **Checks:** 09 holds `CancelledRequestNeverRuns`; 24 (6 states) breaks it
  with the old code. Witness 25 reaches the window.
- **Counterexample (check 24):**
  1. A client's message is claimed, answered `accepted`, and its row written.
     The worker's hand-off waits in `Turns`' mailbox.
  2. The client cancels it. The Connection's `Queue.stop_turn` finds no such
     turn (`not_found`) and nothing else records the cancel.
  3. `Turns` hands the turn off, and it runs.

### COMPANION-9: a slash command typed as a message was run again at the next boot
- **Severity:** high. The Mac app sends what the user types as a `msg`, so
  `/help` or `/new` typed in the chat left its request `running`, and the next
  boot within the claim's 24 hours ran it again and wrote a second answer.
- **Status:** fixed (6d1f802f) in the 2026-09-27 phone-channel review (its STB-4), found
  there, not by this spec. Once ingest returns, the request worker casts the
  request's settlement to `Turns` behind its hand-off (`settle_after_ingest`),
  and `Turns` completes a request no turn was handed off for.
- **Checks:** 26 holds `RequestsSettle`; 27 (4 states) breaks it with the old
  code.
- **Counterexample (check 27):** a client connects and sends a slash command.
  It is claimed, answered `accepted`, and answered by the gateway without a
  turn. Nothing is left to run, and the request is still `running`.

### COMPANION-10: a command that became a turn had its reply refused
- **Severity:** high. `/ultra <prompt>` (or any command the gateway turns into
  a turn) was completed as soon as ingest returned, so its turn's reply was
  refused as a stale attempt and the client never saw an answer.
- **Status:** fixed (6d1f802f) in the same review (its STB-3). `Turns` settles a request
  after ingest only when no turn was handed off for it, decided in its own
  mailbox after the hand-off the same worker cast
  (`settle_unless_handed_off`); a turn settles from its outcome.
- **Checks:** 26 holds `ReplyNeverRefused`; 28 (9 states) breaks it with the
  settlement made regardless.
- **Counterexample (check 28):**
  1. A client's message is claimed and handed off, and its settlement cast
     behind the hand-off.
  2. `Turns` hands it to the Queue; the turn runs, commits and claims its
     outcome, and `{:completed}` joins `Turns`' mailbox behind the settlement.
  3. The settlement completes the request, and the turn's reply is refused.

### COMPANION-11: a client that connected after an approval went out never showed it
- **Severity:** high. An approval raised while the app was closed, or while it
  reconnected, reached no one, so the owner could never grant what the turn
  asked for.
- **Status:** fixed (6d1f802f) in the same review (its FEAT-2). `Companion.Approvals`
  keeps each card for the transport that raised it until it resolves or its
  `ttl_s` runs out, and the Connection writes every card still waiting right
  after `server_hello`, with the time it has left as its `ttl_s`. A card's end
  is announced as `approval_resolved`, `expired` included.
- **Checks:** 12 holds `PendingApprovalShown`; 29 (13 states) breaks it with
  the card sent once, live.
- **Counterexample (check 29):** one client's turn raises the card while the
  other client is not connected. The turn completes. The other client
  connects, reads its history and is at rest, and the approval still waits
  without its card.

### COMPANION-12: a slash command whose answer could not be recorded stayed running
- **Severity:** low: it needs the store to fail at that moment. A store that
  timed out or restarted while `Turns` completed a slash command left the
  request `running`. The chat got no word of the failure, and the next boot
  within the claim's 24 hours ran the command again.
- **Status:** fixed (6d1f802f) in the same review's third round (its R3-4), found there,
  not by this spec, in the settlement COMPANION-9's fix moved into `Turns`,
  which only logged a failure. `Turns` now runs the settlement's completion
  (`run_settle`, which also contains a raise in the request path's settle
  code), and on a failure fails the request once for its attempt and sends
  `error{request_failed, client_msg_id}` to the connection that sent it,
  whether or not the failure write took (`settle_inline`;
  `Requests.fail_attempt`, `report_failure`). `guarded/3` now catches exits
  only.
- **Checks:** 26 holds `RequestsSettle` with `SettlesCanFail`; 31 (5 states)
  breaks it with the failure only logged. Witness 32 reaches the failure path.
- **Counterexample (check 31):** a client connects and sends a slash command.
  It is claimed and answered by the gateway without a turn, and `Turns`'
  completion of it fails. Nothing is left to run, and the request is still
  `running`.

### COMPANION-13: a card that ended while a client was away stayed on it
- **Severity:** low. A reconnected client kept showing an approval that was
  answered elsewhere or had expired; tapping it answered "Confirmation
  failed".
- **Status:** documented (6d1f802f) in `PROTOCOL.md`'s client rules (found in the same
  review's contract pass). `approval_resolved` goes only to the connections
  open when a card ends, and what follows `server_hello` is only the cards
  still waiting, so the daemon never withdraws such a card. A client drops
  every card it shows when `server_hello` arrives and keeps only the cards sent
  after it. The clients live outside this repository.
- **Checks:** 12 holds `NoStaleCard`; 33 (18 states) breaks it with the card
  kept across the drop.
- **Counterexample (check 33):**
  1. One client's turn raises the card, and the other client shows it.
  2. That client drops, and the card expires while it is away.
  3. It reconnects, reads `server_hello` and its history, and is at rest
     still showing the card.

### Design notes
- **Where `text_done` comes from:** from `{:completed}` in `Turns` (768ea8df),
  so a stop between the reply callback and the claim (`turn_queue`'s QUEUE-2
  and QUEUE-3) never leaves the timeline holding an answer the history marks
  as stopped.
- **A turn whose outcome is lost:** `Turns` watches the Queue it handed each
  turn to and ends the turn as `interrupted` on that Queue's `:DOWN`, on both
  transports, and holds each request's fence, so a dead Queue fails the
  request once instead of releasing it to run again. Not modelled.
- **`turn_error` is live-only and carries no seq.** Since 7f4e122d the user's
  row reaches every client anyway, as a `row`.
- **The claim and the user row are two writes.** A restart between them
  leaves a claim with no row. Boot recovery re-runs the request under the
  attempt fence, and the row is written then. Not modelled.
- **Approvals:** a card is announced only to the transport whose turn raised
  it, because its token resolves only there (M19 §9.5); a phone's cards never
  reach this socket. `approval_resolved` is live-only, so a card that ended
  while a client was away leaves that client only by the client's own rule
  at `server_hello` (COMPANION-13). The daemon keeps at most 64 cards; one
  past that goes out live only, so a reconnect drops it while it still waits
  (not modelled: one approval here). A confirmed grant resumes its request as
  a new turn even if the turn that asked for it was cancelled: the token
  outlives the turn. That breaks no rule here.

## Re-read for attachments from a computer (M97 stage A, 2026-11-14)

`4c58837a` staled the `PROTOCOL.md` pin: on a desktop whose home moved, the
desktop's engine keeps an inbox of its own at the same path, adds it to the
primary's `server_hello` while the primary takes a computer's uploads, and
answers each `attach_file` itself, uploading the file to the primary over
its link before `attach_status`. Attachments are outside this spec (Not
modelled: protocol 7's files), and the `msg` that names one is the
primary's, served as before. No modelled step changed.

## Re-read for past trips (M89 D14, 2026-11-14)

`fad8eeea` staled the `PROTOCOL.md` pin: the `trips` index lists the owner's trips
in one order the engine owns (now, to come, undated, past) with `past: true` on a
trip that is over, and a connection that pulled the index is sent it again
within minutes of a local midnight that starts or ends a trip, by the same
`{:trips_changed, _}` then `:trips_flush` steps any trips change takes, and once
after a restart of the process that sends it. The trip family is outside this
spec (Not modelled: protocol 8's trips), and the push carries no seq, request or
turn. No modelled step changed.

## Re-read for each day's town (M89, 2026-11-15)

`21267798` staled the `PROTOCOL.md` pin: a live day row in a trip gains an
optional `town` (the town in force for that day, found once by the place
search), a town found after the call that set its near pushes the trip again by
the same `{:trips_changed, _}` then `:trips_flush` steps any trips change takes,
and the size guard counts a town on every day. The trip family is outside this
spec (Not modelled: protocol 8's trips), and the push carries no seq, request or
turn. No modelled step changed.

## Re-read for the app inbox (M106 S6, 2026-11-26)

M106's stage S6 staled `PROTOCOL.md`, `output.ex#approval`,
`approvals.ex` (whole) and `channels/companion.ex#send_approval`. Function
by function:
- **`Channels.Companion.send_approval/2`.** A card a turn on this socket
  raised (`:sandbox`, `:soul`, no `owner_inbox` mark) takes the clause it
  took: `Approvals.announce(..., :companion)`, kept, this socket's clients
  alone. Two clauses are new.
  - A heal's proposal (`:job_change`) is offered to both transports and
    never kept (`Approvals.offer/3`).
  - An access confirmation asked in the owner's inbox when that is the app
    (`owner_inbox: true`) is kept for `:all`.

  Neither is a turn's card. The spec's one approval is still raised by a
  turn of the socket.
- **`Companion.Approvals`.**
  - `announce` and `resolve` now take an audience (a transport, or `:all`).
    For a turn's card it is its transport, as before.
  - `resolve` announces to the audience the card was kept with.
  - `pending/3` returns the kept cards for the transport or for `:all`,
    then the heal proposals its `:durable` source reads in the caller (the
    Connection's join). That source never raises: a store that does not
    answer gives none.
  - The modelled card's announce, its kept deadline, its expiry
    (`handle_info({:approval_expired, ...})`, `expire/3`), its resend at
    hello and its resolution are as they were.
  - `heal_card_ended/3` resolves a heal's card to both transports. It is
    another card id, which the spec's one approval never is.
- **`Output.approval/1`** builds the new kind's routes from the heal's id
  (`approval_routes(:job_change, _)`), takes its `ttl_s` from the spec and
  its text from its lines. A `:sandbox` or `:soul` card is built as before.
- **`PROTOCOL.md`** documents `job_change` and a card's audience. The wire's
  events and their order are as they were.

No step, variable or check changed. A heal's card and an owner-inbox
confirmation are approval cards the spec leaves out: they are not raised by
a turn, and no property here is about them. Their answers go through the
answer rail and the sandbox confirmations, unchanged in what this spec pins.
The `approvals.ex`, `companion.ex` and `sandbox.ex` citations in the spec and
above Findings moved with the code and were updated.

The re-read for a report Fermix starts (2026-11-26) found `Turns` tracking
one more kind of turn, and `PROTOCOL.md`'s *Streaming a turn* saying what it
shows (`5adb44fd8`). A finished phone call's or coding run's notice re-enters the
chat through the continuation dispatcher, which now hands it to `Turns`, as
the chat's own transport hands its turns (`ChannelRegistry.agent/1`), where
it went straight to the Queue. `Turns` hands it on and tracks it as it
tracks a resumed request, with no request behind it: no cancel mark is read
and nothing is settled. No client started that turn, so none is shown one:
`build_raw_stream_callback` streams nothing of it, and at its outcome `Turns`
writes each reply through `Channels.Companion.send_message`, the delivery
write the job's row stands for, in the step that writes a turn's replies,
and sends no `text_done`, `turn_done` or `turn_error` for it. Before, that
reply was written through the same call as soon as it arrived, as an
untracked message's still is. `turn_id/1` is the one id a turn with no
request behind it is named by, where each adapter minted its own. A
report whose turn failed leaves one row that says it could not be written,
through the same delivery write, and one that was stopped writes nothing.
A call in the chat is told nothing of a report, and `MainAgent.live_call/3`
tells a report of no call, so it is never offered the ending with no reply
(`ff0cfdc1b`). The spec's turns are the ones a client's request starts: each is
handed off, stopped, ended and settled as before, an owner's typed turn is
told of a call as before, a report's row is one more row of the writer the
job stands for, which writes at any time, and no client rule changed. So
nothing the spec models changed. The line references into `turns.ex` and
`channels/companion.ex` moved with the code.

## Re-read for Always allow on a card, a skill proposal's card and the blocks a phone names (2026-12-04)

`11302420` staled `PROTOCOL.md`, `output.ex#approval` and `approvals.ex`
(whole), and `d24d003f` and `50c4cf04` staled `PROTOCOL.md` again. Function
by function:
- **`Output.approval/1`.** A `:sandbox` card whose spec's `actions` name
  Always allow carries a third route, `always_command` (`/always TOKEN`),
  scrubbed from its text as the other two are, and its text is its lines.
  Only an access confirmation waiting in a call offers it
  (`Capabilities.AccessGate`), asked in the owner's inbox with no turn of
  this socket; `/always` was already a command of `Gateway.Commands.Sandbox`,
  which applies it only to such a confirmation and answers any other token
  with a reply that it takes none. A new kind, `skill`, takes its routes
  (`/skills approve|deny TOKEN`) and its text from its lines. A turn's
  `:sandbox` or `:soul` card is built as before, in the step that announces
  it.
- **`Companion.Approvals`.**
  - `offer/3` takes a `skill` card as it takes a `job_change` one: offered
    to both transports, never kept.
  - The store's `:durable` source is now `waiting_cards/2`, a heal's
    proposals then the skill proposals (`skill_cards/2`,
    `SkillCuration.AppCard`), still read in the caller, the Connection's
    join, after the cards in memory.
  - `skill_card_ended/3` resolves a skill proposal's card to both
    transports, through the same `card_ended/4` that `heal_card_ended/3`
    now calls. Each is another card id, which the spec's one approval never
    is.
  - The modelled card's announce, its kept deadline, its expiry, its resend
    at hello and its resolution are as they were; two log lines changed
    their words.
- **`PROTOCOL.md`** documents `always_command`, the `skill` kind and its
  place after the `job_change` cards in a resend, that a `skill` card whose
  approval the daemon took and could not carry out (an archive refused
  because a job uses the skill, or one that failed) ends `expired`, never
  `approved`, and two block types (`choices`, `email_drafts`) a phone is
  sent by name and this socket never is. The wire's events and their order
  are as they were.

No step, variable or check changed. A skill proposal's card is an approval
card the spec leaves out, as a heal's is: it is not raised by a turn, and no
property here is about it. The answer a client can send to the modelled
card is the same set of commands as before. The `approvals.ex`,
`connection.ex` and `channels/companion.ex` citations in the spec and above
Findings moved with the code and were updated.

## Re-read for a reply that only echoes a card's end (2026-12-05)

`4ae7614c` staled `PROTOCOL.md`, `turns.ex` (whole), `output.ex`'s pinned
functions, `fanout.ex` (whole) and `sandbox.ex#…,deny,…`. Function by
function:
- **`Gateway.Commands.Sandbox`.** `deny` takes the token and resolves the
  card as before (`take_pending`, then `notify_approval`); only its reply's
  part changed. A reply that only repeats the card's end ("Denied.", "Not
  sent: the command was not approved.", a denied grant's line) goes out as
  `{:approval_echo, approval_id, text}`, the id `Output.approval_id/2` gives
  the card's kind and token, the id its `approval_resolved` carries; a reply
  that says more is text. `confirm` is unchanged; the "Approved." of a
  question waiting in its call and Always allow's reply (`apply_confirmed`,
  `always`, neither pinned) name their card the same way.
- **`Channels.Companion.send_approval_echo/3` and `Turns.reply/3`.** The
  Mac's reply to a command still reaches `Turns` as one call, now with
  options. A tracked turn's reply is held as text, as before; an untracked
  one, the command's answer, is written by `write_untracked` through the same
  `Channels.Companion.send_message` write, which takes `:echoes_approval`
  from the options and nothing else. No message, write or announcement is
  added or moved.
- **`Output`.** `persist_text` stores the id in the row's metadata, in the
  write that stores the row; `persist_output` refuses one that is not a
  non-empty string before it writes anything. `timeline_message`, `row` and
  `text_done` ship it beside the metadata as `echoes_approval`. The row, its
  seq and its announcement are as before.
- **`Fanout`** keeps `echoes_approval` in the Mac's `row`.
- **`PROTOCOL.md`** gives the field on `row`, `text_done` and a history
  message, and a client rule: a client that shows the card ended may hide
  such a row, which is still the row at its `server_seq` and moves the
  cursor as every row does.

No step, variable or check changed. The answer step models the token's take,
the card's resolution and how many answers applied, never the answer's own
row, which is one more row of a command's answer, written and announced at
once. No client rule the spec models (the seq cursor, the outbox, the cards
dropped at `server_hello`) reads the field, and a hidden row still moves the
cursor. The `turns.ex`, `sandbox.ex` and `channels/companion.ex` citations in
the spec and above Findings now point at the committed code. Several had
drifted before this change: the `sandbox.ex` ones by four to forty-four lines
(`take_pending` was cited at `:762-771`), `stop`, `stop_in_queue` and
`guarded/3` in `turns.ex` by eight and `finish` by fourteen,
`announce_written` and `dispatch` in `channels/companion.ex` by two, and
`stop_in_queue` above Findings named an earlier layout (`:449-460`).

## Re-read for the card's end before its echo (2026-12-05)

`8aa672d7` staled `PROTOCOL.md` and `sandbox.ex#…,confirm,deny,notify_approval,…`
again. Function by function:
- **`notify_approval`** answers whether the apps were told the card's end:
  `:ok`, or `:untold` when the resolution failed or timed out, which it logs
  as before, where it answered `:ok` either way. It still calls the
  resolution once, in the answer's own step, before any reply.
- **`confirm` and `deny`** take the token and resolve the card as before,
  then hand the reply the token and that answer: a reply that would echo the
  card names it only when the apps were told, and is text otherwise.
- **`PROTOCOL.md`**'s Approvals section says the echo's id is the card's
  `approval_id`, never its token, that every connection the card's
  `approval_resolved` is sent to receives it before the row or `text_done`
  that echoes the card, that a reply whose end could not be announced names
  no card, and that a client that hides such a row leaves it out of what it
  derives from rows (the chat list's last line, the unread count, a
  notification's words).

No step, variable or check changed. The answer step's take, resolution and
count of applied answers are as before, and the order the section states is
the order of that step: the resolution's announcement, then the reply,
which the spec does not model. A row left out of a client's derived views
is still a row at its `server_seq`, so no cursor rule moves. The
`sandbox.ex` citations in the spec moved with the code.

## Re-read for Always allow taking its token first, and an echo a client hides (2026-12-05)

`b341e1be` and `1e2d9471` staled `PROTOCOL.md`; the pinned `sandbox.ex`
functions are as they were. Function by function:
- **`always`** (not pinned) now takes the token before it answers the call.
  It checks the token as `take_pending` does (expiry and origin) and asks the
  gate whether the call offers Always allow, then `Confirmations.take`s the
  token, and only the answer that took it answers the call and announces
  `approval_resolved`; one that finds the token taken announces nothing and
  replies, unmarked, that the request expired or was already handled. It
  answered the call first and took the token after, so a `/deny` that took
  the token in between announced `denied` and `/always` then announced
  `approved` as well. The sentence above that the first answer that `take`s
  the token applies it, and the answer step's comment that only a take that
  finds the token applies the answer and announces `approval_resolved`, now
  hold for `/always` too. The modelled card is a grant or a vendor-config
  change, which `/always` never takes, as before.
- **`PROTOCOL.md`**'s Approvals section says what the end-before-echo order
  rests on: one node, `Approvals.resolve` is a call that returns only after
  it sent the end to each Mac connection and cast it to `DeviceRegistry`,
  and the reply is sent or cast after the call returns, from another
  process. A client may hide an echo row only when the end its card shows
  says what the row says (Always allow's "Approved. Fermix will not ask
  this again." under a card that shows only that it was approved is drawn),
  and one that hides it does so whenever that becomes true, so a row it
  holds before the end shows only until the end arrives. A `search_results`
  hit carries no `echoes_approval`, and a client hides a hit only through
  the row it holds.

No step, variable or check changed. The answer step's take, resolution and
count of applied answers are as before, and the order basis the section
states is the order of that step and the reply, which the spec does not
model. A hidden row is still a row at its `server_seq`, so no cursor rule
moves, and a search hit moves no cursor. The `sandbox.ex` citations in the
spec moved with the code, by one line before `always` and by sixteen past
it.

## Re-read for the echo rule a client decides from the wire (2026-12-05)

`cf4b31a7` staled `PROTOCOL.md`; no code changed. The Approvals section's
client rule no longer asks a client whether the end its card shows says
what the row says, which no field tells it. A client may hide a row whose
`echoes_approval` names a card it holds ended, except a card that carried
`always_command` and ended `approved` through an answer this client did not
send: that row it draws, since an Always allow and a plain approval end
such a card alike and only the reply tells them apart. A client that sent
the answer itself may hide it. The rest of the bullet (hiding whichever of
the end and the row arrives first, the hidden row's `server_seq`, the views
derived from rows, the `search_results` hit, no version) is as it was.

No step, variable or check changed. The rule is a client's choice of what
to draw, which the spec does not model, and a hidden row is still a row at
its `server_seq`, so no cursor rule moves. The modelled card is a grant or
a vendor-config change, which carries no `always_command`, so the
exception never applies to it.

## Re-read for the types an app names in its hello (2026-12-07)

`2ad181c7d` staled `PROTOCOL.md`, `turns.ex` (whole), `connection.ex`'s
pinned functions (in `hello`) and `channels/companion.ex#…,message,…`.
Function by function:
- **`Connection.hello`** reads the hello's `draws` into the connection's
  `named_draws` before it negotiates (`ReplyBlocks.hello_draws/1`,
  `named_types/1`; none on a phone's list channel). The negotiation, the
  join, `server_hello` and the cards behind it are as before. `encode`
  (not pinned) passes `named_draws` to `ReplyBlocks.for_session`, so a
  version 8 connection that named `choices` or `email_drafts` keeps those
  blocks on a `text_done`, a `row` and a page's messages, and
  `queue_request` (not pinned) stamps a request with one
  `ReplyBlocks.draws_stamps/1` map, now with `draws_choices` and
  `draws_email_drafts` beside the lists', trips' and events'.
- **`Channels.Companion.message`** copies those stamps onto the turn's
  message through `ReplyBlocks.draws_stamps_in/1`, where three helpers
  copied the lists', trips' and events' one by one.
- **`Turns.finish`** (both `{:completed}` clauses) pairs each held reply
  with its records through `held_replies/2`: the last reply with every
  record, each earlier one with `ReplyBlocks.before_last_reply/1`, which
  leaves out the chips and the sealed drafts. The records are still taken
  once, and the replies still written oldest first, one row, one Repo call
  and one `text_done` each, before `announce_completed`, `mirror_answer` and
  the settlement, as before.
- **`PROTOCOL.md`** adds `client_hello.draws` (optional, at most 32 names;
  one that is not a list refuses the hello with `invalid_field`), says which
  blocks a client on this socket draws, puts the two types under a turn's
  last `text_done` alone, and says a phone's list channel is sent nothing
  for the names it gives.

No step, variable or check changed. The names a hello keeps decide which
block types a frame carries and which stamps a turn carries, a block's
contents and a stamp no step here reads, so no seq, cursor, claim, request
or turn changes. A turn's held replies are the same rows in the same order
with the same endings; only the earlier ones' blocks lose two types. A hello
the codec refuses is a malformed one no client here sends. The header's
list of what the spec leaves out now names the types sent by name. The
`connection.ex` and `turns.ex` citations in the spec and above Findings now
point at the committed code. Most had drifted by one line before this
change (`join` was cited at `:639-657`), the failed worker's error named
`init`'s end (`:332-333`), `send_event` named `:1154-1158`, and the steps of
`Turns`' mailbox in the spec named an earlier layout (`hand_off` at
`:330-345`, `write_reply` at `:507-526`).

## Re-read for a phone's push on acknowledgement (2026-12-11)

`118363f07` staled `approvals.ex` (pinned whole) and
`channels/companion.ex#…,send_approval,…`, and moved the `mobile_sql.ex`
lines the spec cites. Function by function:
- **`Approvals.waiting/3`** is new: whether one card still waits for a
  phone, and its time left, for the second step of the card's push
  (NOTIFY_ON_ACKNOWLEDGEMENT §3.2). It reads the cards through the same
  `{:pending, profile, :mobile}` call a phone's hello makes, which changes
  nothing in the server, and a record source that fails is its answer
  (`recorded_cards`), never "no card". It writes nothing and sends nothing.
- **`Channels.Companion.send_approval`** hands the card's `approval_id` to
  the push (`Mobile.push_approval/4`), which takes the two steps by whether
  the card still waits. The card, its `offer` or `announce`, and their order
  are as before.

No step, variable or check changed: no step here reads a push, and the
cards, their order and their ends are as before. The citations moved with
the code and name the same lines: `approvals.ex` by the 21 lines of
`waiting/3` (`:262-266` is `:283-287`, `:271-279` is `:292-300`,
`:286-291` is `:307-312`) and the 15 of its helpers (`:373-382` is
`:409-418`), and `mobile_sql.ex` by the 157 lines of the push cursor's SQL
(`:821-840` is `:978-997`, `:1056-1063` is `:1213-1220`, `:1078` is
`:1235`, `:1084-1093` is `:1241-1250`, `:1297-1306` is `:1454-1463`,
`:1578-1588` is `:1735-1745`). With the citations changed, all 36 checks ran
fresh and keep their verdicts.

## Re-read for the phone channel's switch (2026-12-12)

`a73ab652e` staled `channels/companion.ex#…,send_message,write_call_row,…`.
Function by function:
- **`send_message`** decides a delivery's push through
  `Mobile.push_row/3`, in the store that wrote the row, where it called
  `Mobile.schedule_push` while the phones were served: a row written while
  the phone channel is switched off now moves the push cursor past it.
- **`write_call_row`** decides the push of a task's end (`task_done`, a task
  that outlived its call) when it creates that row (`push_task_end`), which
  `Voice.Detached` did after the write; a repeated write pushes nothing.

No step, variable or check changed: no step here reads a push, and each row
is written and announced as before, the push decided after the announce.
The spec's comment on the job's row names `Mobile.push_row/3`, and the
citations moved with the code and name the same lines: `announce_written`
is `:501-504` (it was `:492-495`, in the spec and in `AnnouncesEveryRow`
above), and `write_call_row` `:409-430` (`:409-428`).

## Re-read for what a turn hands its commit (2026-12-15)

`1ce9c27e8` staled `turn_runner.ex#run_normal,tell_silent`, in `run_normal`
alone: a run that answers returns, third, its peak context tokens together
with the session it ran under (`ran_of/2`, `t:TurnRunner.ran/0`), where it
returned the count. `tell_silent` is as it was and is called at the same
point, before the outcome is returned.

No step, variable or check changed: nothing here reads what a run returns
beyond its reply.

## Re-read for live dictation (2026-12-24)

Companion protocol 9 staled `PROTOCOL.md` (pinned whole) and
`connection.ex#handle_info,dispatch,...`. Function by function:
- **`PROTOCOL.md`.** The window is {7, 9}: version 7 stays served because a
  released engine's contract names it. A section on dictation is new. *Keeping
  a client's timeline*, *Delivery and the outbox* and *Approvals*, which the
  clients here follow, are as they were.
- **`dispatch`** refuses the four dictation events, as unknown, from a
  connection not placed as the owner's, in the `cond` that refuses an event
  newer than the hello's version.
- **`handle_info`** has three clauses more: an event of the dictation that
  runs is written (`write_event`), one of a dictation that was cancelled is
  dropped, and the dictation's own `:DOWN` writes its end. They stand before
  the request worker's `:DOWN` and match a monitor of their own, so a request's
  failure is reported as before.

No step, variable or check changed: a dictation has no seq, request, turn or
row, the Connection waits for nothing of it (`Companion.Dictation` and the
stream session behind it are processes of their own), and every rule here
reads the same writes in the same order. The spec's header says so under *Not
modelled*.

`PROTOCOL.md` was read again after two sentences of that section changed. The
row for `provider_refused` now names an account that is out of credit, and the
note on the connection says that the sound and the words take their turn with
the chat's own lines. That turn is the Connection's own mailbox, which is what
the steps here are, so nothing else changed.

`PROTOCOL.md` was read again after *Code dictation* changed: the answer to
`coding_dictation_begin` names the provider that takes the recording, a change
of provider ends it, and a repeated request's receipt keeps the two fields. All
of it is said of a connection with the `code` scope. The clients here follow
the chat's timeline, its outbox and its approvals, and none of those sections
changed.

`PROTOCOL.md` was read again when live dictation opened to a phone's list
channel. The four dictation events and the three answers are the ones a
computer already had, taken on one more kind of connection, and none of them
writes the timeline, the outbox or an approval. The words on a project's page
changed in the same reading: which sessions it lists, said of the `code` scope
alone. The clients here keep to the timeline, the outbox and the approvals, so
nothing in the spec changed.

`PROTOCOL.md` was read again when a project's recaps stopped being shown in an
app. The section on them is shorter, and `coding_project_status` and the
`coding_project_changed` frame are gone. Both were said of the `code` scope
alone. The clients here keep to the timeline, the outbox and the approvals, so
nothing in the spec changed.

`PROTOCOL.md` was read again when *Dictation* came to say how long the last
words can take after `dictation_finish`: ten seconds with nothing moving, two
minutes at most. That wait is in the `Companion.Dictation` process and its
stream. The Connection waits for neither, and serves the chat meanwhile as it
did, so nothing in the spec changed.

`PROTOCOL.md` was read again when *Projects* gained a sentence: a project made
on a folder whose own was removed answers the same ID again. It is said of the
`code` scope alone. The clients here keep to the timeline, the outbox and the
approvals, so nothing in the spec changed.

`PROTOCOL.md` was read again for one number in *Waiting for the last words*:
connecting to the provider can add twenty-five seconds to that wait, not ten.
Nothing in the spec changed.

Companion protocol 10 staled `PROTOCOL.md` (pinned whole) and
`connection.ex`:

- **`PROTOCOL.md`.** The window is {7, 10}, and *Dictation* says how a client
  has its provider's connection made before the start. The sections the clients
  here follow are as they were.
- **`dispatch`** counts `dictation_prepare` and `dictation_release` among the
  dictation events, so they are refused where those are.
- **`handle_info`** has one clause more: the `:DOWN` of the process that awaits
  a dictation clears it and writes nothing. It stands before the request
  worker's `:DOWN` and matches a monitor of its own.

No step, variable or check changed: neither event is answered, and that process
sends the Connection nothing before it has a dictation, which is then the one
read here already. The spec's header says so under *Not modelled*.

`PROTOCOL.md` was read again for the review of that change. The versioning table
says 10 where it still said 9; a dictation that took a connection still being
opened makes its own when that one cannot be made; and waiting for the last
words can so take fifty seconds more, not twenty-five. All of it is between the
dictation's process and its provider, so nothing in the spec changed.

`PROTOCOL.md` was read again when *First-party Code scope* came to say that a
Codex session another program works in is open elsewhere, as its lock and its
newest turn show, that it takes no turn meanwhile, and when that ends. It is
said of the `code` scope alone. The clients here keep to the timeline, the
outbox and the approvals, so nothing in the spec changed.

`PROTOCOL.md` was read again for one sentence more there: a turn whose process
was killed while the engine was off can read as running until the next one.
Nothing in the spec changed.

`PROTOCOL.md` was read again for `observed_policy` (`a9409fb0a`), the words an
app shows for the permissions a terminal's session runs with. It is said of the
`code` scope's replies alone, so nothing in the spec changed.

`PROTOCOL.md` was read again for when a Code app need not ask for a changed row
(`6b686b44c`). It is said of the `code` scope's list alone, so nothing in the
spec changed.

`PROTOCOL.md` was read again when *First-party Code scope* came to say that a
session another app works in locks no folder, so a turn or a run there starts
beside it, and lost the error code for the refusal. It is said of the `code`
scope alone, so nothing in the spec changed.

`PROTOCOL.md` was read again for `held_elsewhere`, what a Codex session only
open in another app says and why it takes no turn, and for a row that changes at
the revision it had as another app's last minute ends. Both are said of the
`code` scope alone, so nothing in the spec changed.

`PROTOCOL.md` was read again for what the card of a Claude Code session in a
terminal can be answered with: a question with its fields, a plan, and a rule
that Claude Code suggests; for which requests have no such card; and for what a
`coding_rule_preview` of one is refused with. All of it is said of the `code`
scope's cards, which are none of the chat's approvals here, so nothing in the
spec changed.

`PROTOCOL.md` was read again for one sentence more on a question's answer: a
reply that the owner typed goes as one string, also where the question takes
several choices. It is said of the `code` scope's cards, so nothing in the spec
changed.

`PROTOCOL.md` was read again for a terminal's card that names no step: its
`item_id` is always null, and a step that the owner denied from an app reads
`declined` once the request has ended, and `failed` for the moment before. It is
said of the `code` scope's cards and its history, so nothing in the spec changed.

`PROTOCOL.md` was read again when *First-party Code scope* came to say that a
session another app has open takes no turn, whichever agent it is, that an app
tells work elsewhere from a session only open there by `activity` and `holder`,
and that a list can leave out what a program started. All of it is said of the
`code` scope's list and sessions, so nothing in the spec changed.

Re-read on 2026-12-29 for an answered approval that keeps its card
(`b4a7f2ae6`), which staled `PROTOCOL.md`, `approvals.ex` and the `requests.ex`
and `output.ex` pins. `ingest_span` hands its ingest to `ingest_answer`, which
reads the waiting cards first (`Approvals.pending` and `ended/2`, reads) and,
when the row's text is one's route and this answer ended it, writes that card and
its end into the row's metadata: once when ingest returns, and once more when a
deferred command reports, after that command's own finish. `resolve/5` takes the
name of the answer that ended the card, so of two answers only the first one's
row keeps it; which answer ends the card is decided where it was. The settlement is cast by `settle_after_ingest` after
ingest as before, with the same result, so no step the spec orders moved. The
approvals store notes each end in the call that forgets the card and in the
expiry's own step, and answers `ended/2` from it; no card lives longer and no
answer is applied twice for it. The write assigns no `server_seq`, moves no
cursor and is announced as `row_updated`, which *Not modelled* already leaves
out, and a read or a write that fails is logged and changes nothing the request
does. The spec's account of what it leaves out says so, and its line citations of
`requests.ex`, `approvals.ex`, `sandbox.ex` and `mobile_sql.ex` name the
functions' lines as they are now. No step, variable or check changed.

Re-read on 2026-12-30 for an engine with no home to serve (`2aeaf14ac`), which
staled `PROTOCOL.md` and the `connection.ex` pin. A device-role engine opens no
database, and now its companion socket runs no `Companion.Connection` at all: it
is carried to the server, as before, or each connection is answered
`primary_unreachable` and closed (`Desktop.Unlinked`). So `dispatch` hands
every admitted event to `serve`, where it asked the engine's role first; `hello`
always names the role `primary`; and a request's failure is written and the
connection kept, where a refusal while the home moved closed it. On the primary,
the only engine the spec models, each of those took this same way before. A
connection answered so sees no `server_hello` and no row, as one the daemon
cannot place does. `PROTOCOL.md` says the same, and its rules for keeping a
timeline are as they were. The line references into `connection.ex` moved with
the code. No step, variable or check changed.

`PROTOCOL.md` was read again for two rows of `dictation_ended` when speech came
to run on the engine's own computer (M129): `not_configured` also ends a
dictation whose speech there is still being installed or has no build for that
computer, and `not_live` names the provider that voice notes use, which
dictation follows. Both ends are decided by the dictation's process before any
sound moves, and the Connection writes them as it wrote every end, so nothing in
the spec changed.

`PROTOCOL.md` was read again when the home came to continue a linked computer
for a desktop app by itself (`coding_continue`). That is the Code stream's own,
which opens beside the chat socket this spec models: it writes no row, request
or approval of a conversation, and the rules for a client's timeline, outbox and
approval cards are as they were, so nothing in the spec changed. It was read once
more when such a computer came to be named in `unavailable` until that ends, and
when what a request to it answers then was written down, which is the Code
stream's own too.
