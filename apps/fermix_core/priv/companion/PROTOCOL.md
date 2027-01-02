# Fermix companion chat socket protocol

The wire contract between the Fermix daemon and a native companion's chat (the
Mac app first).

**Source of truth:** `FermixCore.Companion.Protocol` (`lib/fermix_core/companion/protocol.ex`).
This file, `protocol.schema.json`, and `fixtures/*.jsonl` are the machine-readable
export of that module. `protocol_contract_test.exs` asserts they never drift from
it. A downstream consumer (e.g. `fermix-macos`) **vendors the schema and fixtures
pinned by checksum** rather than hand-copying the shapes.

**One chat vocabulary.** The chat events are the same payloads the mobile wire
(`priv/mobile/`) carries inside its Noise envelope; the mobile codec validates
the ones it shares (`msg`, `command`, `cancel`, `read_state`, `accepted`,
`turn_started`, `text_delta`, `tool_event`, `text_done`, `turn_error`, `row`,
`approval`, `approval_resolved`) through the same module. This wire adds
`history_search`, `search_results`, and a backward cursor on `history_pull`
and `history_page`. The phone's `row` carries more than this wire's: the whole
history message. This wire's `row` carries the message's `kind`, `metadata`,
`media_refs`, `link_previews`, `blocks` and `echoes_approval` beside its own
fields. This wire's
`media_fetch` (version 3) is not the phone's: the phone's streams the bytes in
chunks inside its envelope, and this one grants a managed file on the same
machine, so neither it nor its answers are shared. The proposal events
(version 4, and the follow-up's card of version 5) are this wire's alone for
now: the phone's wire carries them at its next version. So are what a turn is
doing (version 6): `reasoning`, and the `activity` a `tool_event` that starts
a tool carries here, which the phone's `tool_event` does not. So are the
owner's lists (version 6): the phone's wire does not carry them yet, and gains
them with the Android app's lists. So is `home_status_changed` (version 6):
Always On is set up and watched from the computer, never from a phone. So are
the owner's files (version 7): `attach_file` and `attach_status` hand the
daemon a file by path on the same machine, where the phone's `attach_begin`,
`attach_chunk` and `attach_end` stream its bytes; both land in the same media
store, and the `msg` that names them is the shared one. Live dictation
(version 9), and the connection it can have opened ahead of time (version 10),
are this wire's alone too: a phone has them over the channel that carries its
lists (the mobile protocol's *Dictation on a phone*).

## Transport

- **Socket:** a Unix-domain stream socket at `$FERMIX_HOME/companion.sock`
  (default `~/.fermix/companion.sock`), mode `0600`, owned by the daemon. It is
  served whenever the daemon runs; no setting or feature flag turns it on. A
  socket the daemon cannot bind is logged and skipped, and the daemon runs on.
- **Trust:** the socket's owner is the daemon's user, so a client is the owner.
  A turn from this socket runs as the operator, and slash commands are served.
  Before it reads a line, the daemon asks the kernel which process connected:
  a turn from a client the daemon itself started (an agent's shell command) or
  from a detached one with no terminal runs unattended, without host desktop
  control or reminder and event changes. A connection whose process the daemon
  cannot identify is answered with `error: unidentified_client` and closed.
- **Framing:** newline-delimited JSON. Each frame is one JSON object followed by
  a single `\n`, with a `type` discriminator. There is no length prefix; a
  client line longer than **65,536 bytes** is refused with
  `error: line_too_large` and the connection is closed. Daemon lines are not
  capped, though a `history_page` is kept to about 60 KiB (see *Delivery and
  the outbox*).
- **Clients:** at most **4** connections at once. A fifth is answered with
  `error: max_clients_reached` and closed.
- **After a move:** a desktop whose home moved to another host keeps this
  socket; its engine carries each connection to the primary (see *After a
  move: the desktop's tunnel*). Everything in this document holds there.
- **Direction:** *client events* flow companion → daemon; *server events* flow
  daemon → companion.
- **Absent is absent:** an optional field the daemon has no value for is an
  absent key, never an explicit `null`. Unknown fields are ignored by older
  peers, so an additive optional field does not need a version bump.

## Versioning

The protocol is versioned by a single integer, `protocol_version`. The daemon
advertises the inclusive range `{min_version, max_version}` it accepts:
`max_version` is the current version and `min_version` the oldest still
served. That is never newer than the version before the current one, and stays
older for as long as a released engine's contract names an older one, so a
client built against any of them connects.

| Field | Value |
|---|---|
| `protocol_version` (companion declares) | `10` |
| daemon `min_version` | `7` |
| daemon `max_version` | `10` |

**The window runs both ways** (M97: the server leads). After a move a
computer's chat is carried to its server, which updates on its own and may
run ahead of the computer or behind it. A computer behind the server is
served inside `{min_version, max_version}`; one ahead of it names the oldest
version it still speaks in `client_hello.min_protocol_version` (at most its
own `protocol_version`). When that is at most the daemon's `max_version`,
the daemon serves `max_version` and says so in `server_hello.protocol_version`,
and the client speaks that version on the connection from then on: it sends
no event, and expects none, that a later version brought. Both fields are
additive and optional; a client that sends no `min_protocol_version` is
served exactly as before. The policy: `min_version` is never above the
version the engine release two minor versions back speaks, so every computer
inside the server's window (two minor versions) connects; a release that
bumps this protocol on consecutive minor versions keeps the older version in
the window for that long.

### Version 2: a turn that ends with no reply

Version 2 adds one server event, `turn_done { turn_id }`: the turn completed and
wrote no reply, so no `text_done` ends it. It happens during a GPT-Live voice
call in the chat, where a message typed may be material for the call rather
than a request, and the agent may answer it with nothing. A version 1 client
clears a turn only on `text_done` or `turn_error`, so it would show such a turn
as thinking until the next one began. So the daemon:

- sends a server event only to a connection whose `client_hello` declared the
  version that brought it, so `turn_done` reaches version 2 connections only
  (the schema names that version as `x-since-version`);
- lets a turn end with no reply only while every connection attached declared
  version 2. With a version 1 client attached the agent is told to answer
  briefly instead, and its answer ends the turn with `text_done` as always.

Version 2 also adds one client field, `cancel.task_ref`, which stops a
GPT-Live task that outlived its call (see *A Live call's rows*). A version 1
client never sends it.

A version 1 client was served as before and never saw `turn_done`. Every
version 1 event, field and rule holds unchanged on version 2. Since version 3
the window is {2, 3}, so a version 1 client is refused and every connection
reads `turn_done`.

### Version 3: phone-side media and rows that change

Version 3 lets the Mac's chat show what the phones put in the timeline: a
voice note, a picture or a file sent from a phone, a picture Fermix sent to
one, and the picture and site icon of a link preview stored on a row. A
picture or file Fermix sends in the Mac's chat, or from a voice call, is the
same: an assistant row of `kind: "media"` whose `media_refs[]` names it,
announced as a `row`. Their bytes are in the daemon's media store, by `ref`,
the sha256 of the bytes. It adds:

- two client events: `media_fetch { profile_id, ref }` asks for a managed
  local file holding the bytes of a ref, and `media_release { profile_id,
  ref }` lets it go (see *Managed media files*);
- three server events: `media_path`, the grant, or `media_missing`, in answer
  to `media_fetch`, and `row_updated { profile_id, server_seq }`, which says a
  row already written changed (see *When a row changes*).

Each of the five names version 3 as its `x-since-version`. The three server
events reach version 3 connections only, and a version 2 connection that sends
`media_fetch` or `media_release` is refused with `error: unknown_event` and
closed, as for any event its version does not have.

A `row` now carries the row's `media_refs[]` (always, possibly empty) and
`link_previews[]` (only when it has one, at most 4), in the shapes a
`history_page` message carries them (see *Timeline shapes*). They are
additive, so they are sent on every version and an older client ignores them;
a new row needs no history read for its media.

Every version 2 event, field and rule holds unchanged on version 3. A version
1 client is refused with `error: unsupported_protocol_version`
(`client_too_old`).

### Version 4: proposals on the owner's devices

Version 4 lets the owner answer a mandate's proposal in the Mac's chat. A task
running under a mandate in approve mode that wants to act stores a proposal and
waits for the owner; the owner's Telegram, Signal, WhatsApp or iMessage chat,
when there is one, still gets its message, and the first answer from any
surface wins. It adds:

- one client event: `proposal_answer { client_msg_id, profile_id, proposal_id,
  decision }`, the owner's `confirm` or `deny`, by id (no token: the socket's
  peer is the proof of who answered);
- two server events: `proposal`, the card, and `proposal_resolved`, the
  proposal's end (see *Proposals*).

Each of the three names version 4 as its `x-since-version`. The two server
events reach version 4 connections only, and only those the daemon placed as
the owner's (see *Transport*): a client the daemon started, or a detached one,
is never sent a proposal, and its `proposal_answer` is refused. A version 3
connection that sends `proposal_answer` is refused with `error: unknown_event`
and closed, as for any event its version does not have.

Every version 3 event, field and rule holds unchanged on version 4. Since
version 4 the window is {3, 4}, so a version 2 client is refused with
`error: unsupported_protocol_version` (`client_too_old`).

### Version 5: a watcher's follow-ups on the owner's devices

Version 5 lets the owner answer a watcher's follow-up in the Mac's chat. A
watcher may have a follow-up, a job of the owner's own words that an item
passing the watcher sets off; it waits for the owner on a card, a card of
the `proposal` event keyed by its own `proposal_id` (`cft_…`), answered with
`proposal_answer` and ended with `proposal_resolved`, as a mandate's proposal
is. It adds no event:

- one card field, `follow_up`, in place of `mandate`, `tool` and
  `outside.args_text`, which a follow-up's card does not carry (see
  *Proposals*). A version 4 client requires those three, so a card that
  carries `follow_up` is sent only to a version 5 connection; its
  `proposal_resolved` goes to every owner connection, and a client that never
  held the card has nothing to show for it.

A mandate's card gains `outside.args` and `outside.reason`, the compact card's
lines. They are additive, so they are sent on every version and an older
client ignores them.

A follow-up's card also offers Always allow: `follow_up.offers_always_allow`
is `true`, and `proposal_answer` takes the `decision` `always_allow` for it,
which runs it as `confirm` does and lets the follow-up's later items run with
no card until what it runs or what sets it off changes. Neither needs a
version: the field is additive, so an older client ignores it and answers
with `confirm` and `deny` as before, and a client sends `always_allow` only to
a card whose `offers_always_allow` it read, which a daemon that takes it
alone writes. A mandate's card does not offer it, and refuses it with
`error: request_failed`. The approval prompt (`cfa_…`) a daemon before Always
allow sent for an automatic follow-up is gone, with its `follow_up.asks`
value `automatic` and the `daily_cap` and `set_off_by` it carried.

Every version 4 event, field and rule holds unchanged on version 5. Since
version 5 the window is {4, 5}, so a version 3 client is refused with
`error: unsupported_protocol_version` (`client_too_old`).

### Version 6: what a turn is doing, the owner's lists, and Always On without polling

Version 6 says what a turn is doing while it runs, in words a person reads,
never a tool's name, so a long turn shows its steps rather than only that it
is thinking. It adds:

- one server event: `reasoning { turn_id, text }`, the model's summary of one
  step of its reasoning, sent as the step completes, as the provider wrote it
  (markdown, often opening with a bold line that names the step), trimmed and
  at most 4,096 bytes, cut on a character. A turn may send several, or none:
  only a provider that writes a summary of its reasoning sends one (today, a
  ChatGPT sign-in). It is live-only, like `text_delta`: it carries no seq, it
  is never stored, and a client that joins mid-turn has not seen the earlier
  ones. It names version 6 as its `x-since-version` and reaches version 6
  connections only;
- one field: `activity` on a `tool_event` whose `phase` is `start`, the
  engine's sentence for the step (`Searching the web`, `Running a command`,
  `Using Notion`): sentence case, no final period, at most 120 bytes, never
  the tool's name. A built-in tool says its own; a tool a plugin brings says
  `Using` and the plugin's name, and one from an MCP server the owner added
  `Using` and the name the owner gave the server; anything else, a skill
  among them, says `Working on it`. This daemon sends it on every start. It is
  additive, so it is sent on every version and an older client ignores it.

A client shows the latest of the two as the turn's current step, and keeps
`tool` for its logs: the activity is the words, the tool is the id.

Version 6 also brings the owner's lists (M85) to the Mac, drawn and changed
live beside the chat. It adds:

- three client events: `checklists_pull { profile_id }`, the index;
  `checklist_pull { profile_id, list_id, removed? }`, one whole list; and
  `checklist_edit { client_msg_id, profile_id, list_id?, op }`, one change by
  row id;
- two server events: `checklists`, the index, and `checklist`, one whole list,
  each the answer to its pull and pushed again, whole, after every committed
  change (see *Lists*).

Each of the five names version 6 as its `x-since-version`. The daemon takes
them from, and sends them to, only a connection on version 6 or later placed as the
owner's, and sends a list event only to a connection that pulled: the index
to one that pulled the index, a list to one that holds it. A version 5
connection that sends one is refused with `error: unknown_event` and closed,
and is never sent one. A phone carries the same events over its list channel
on the mobile wire (see *Lists*).

Version 6 also lets an app stop asking for Always On's state on a timer. It
adds one more server event, `home_status_changed`, with no fields: Always
On's summary (management `home.status`'s `summary`, the one source of its
words) changed, and the app reads `home.status` again over management for
what it is now (see *When Always On changes*). It names version 6 as its
`x-since-version` and reaches connections on version 6 or later only.

Every version 5 event, field and rule holds unchanged on version 6. Since
version 6 the window is {5, 6}, so a version 4 client is refused with
`error: unsupported_protocol_version` (`client_too_old`).

### Version 7: files the owner attaches

Version 7 lets the owner attach files in the Mac's chat: a picture, a
recording, a document. The Mac and the daemon share a file system, so a file
crosses by path, never in chunks on this line. It adds:

- one client event: `attach_file { attach_id, kind, mime, size_bytes, sha256,
  name? }`, which hands the daemon a file the client wrote in the inbox (see
  *Attachments*);
- one server event: `attach_status { attach_id, status }`, its answer once the
  daemon holds the file; a refusal is `error: request_failed` with the
  daemon's sentence and the `attach_id`;
- a non-empty `msg.attach_ids`, naming those files: the message's turn reads
  them as it reads a phone's attachments, and its user's `row` carries them
  in `media_refs`.

Each of the two events names version 7 as its `x-since-version`. The daemon
takes `attach_file`, and a `msg` that names a file, only from a connection
on version 7 or later placed as the owner's (see *Transport*), and sends `attach_status`
only to that connection. A version 6 connection that sends `attach_file` is
refused with `error: unknown_event` and closed; a `msg` that names a file from
a version 6 connection, or from one not placed as the owner's, is refused with
`error: attachments_unsupported` and closed, as every such `msg` was before.

`server_hello` gains two fields, additive and optional, so on every version:
`commands`, the slash commands an app offers in its palette, each `{ name,
aliases[], description }`, the list the phone's `caps.commands` carries,
sent on every hello from this daemon; and `attachments { dir, max_bytes }`,
the inbox and the largest file the daemon takes, sent only to a connection
placed as the owner's and only while the media store runs. An app offers
attachments only when its hello carried `attachments`.

Every version 6 event, field and rule holds unchanged on version 7. Since
version 7 the window is {6, 7}, so a version 5 client is refused with
`error: unsupported_protocol_version` (`client_too_old`).

### Version 8: a reply's events, and blocks that can grow

Version 8 is the version in which a reply may carry a block type beyond
`places` and `checklists`: `blocks` holds at most one block of each type, in
no fixed number, and a client skips a type it does not know. It brings two
types: `events`, the events the reply's turn stored, changed, cancelled,
snoozed or listed, each as the engine's card of it, which a client draws
under the reply as a calendar shows an event; and `trips`, the owner's trips
the reply's turn read or changed, by id, which a client that pulled the trips
index draws as it draws a list (see *Blocks under a reply*).

The blocks add no event and no field: a block's `type` names what it needs. The
daemon sends a connection on version 7 only `places` and `checklists`
blocks, wherever a reply reaches it (its `text_done`, its `row`, and a
`history_page` message), so a reply stored with an `events` or a `trips`
block reaches a version 7 client without it, and a turn a version 7 connection carries is
written for a client that draws no events. A turn a version 8 connection
carries is told its events are drawn under the reply, so its text confirms
in a sentence and does not write each event out (see *Blocks under a
reply*, *Which blocks a client draws*).

Version 8 also brings the owner's trips (M89) to the Mac, drawn and changed
live beside the chat as the lists are. It adds:

- four client events: `trips_pull { profile_id }`, the index; `trip_pull {
  profile_id, trip_id, removed? }`, one whole trip; `trip_edit {
  client_msg_id, profile_id, trip_id?, op }`, one change by row id; and
  `trip_share { client_msg_id, profile_id, trip_id }`, the trip as it is
  shared;
- three server events: `trips`, the index, and `trip`, one whole trip, each
  the answer to its pull and pushed again, whole, after every committed
  change; and `trip_shared`, the answer to a share (see *Trips*).

Each of the seven names version 8 as its `x-since-version`. The daemon takes
them from, and sends them to, only a connection on version 8 placed as the
owner's, and sends a trip event only to a connection that pulled: the index
to one that pulled the index, a trip to one that holds it. A version 7
connection that sends one is refused with `error: unknown_event` and closed,
and is never sent one. A phone carries the trips' events over its list
channel on the mobile wire, on a channel whose hello says version 8 (see
*Trips*).

Version 8 is also the version from which a connection is sent the block
types sent by name, `choices` and `email_drafts`, once its hello named them
in `client_hello.draws`, a field that moves no version (see *Which blocks a
client draws*).

Every version 7 event, field and rule holds unchanged on version 8. Since
version 8 a version 6 client is refused with
`error: unsupported_protocol_version` (`client_too_old`).

### Version 9: live dictation

Version 9 lets an app write what the owner says into the message box while
they say it. It adds:

- four client events: `dictation_start { dictation_id }`, `dictation_audio {
  dictation_id, audio }`, `dictation_finish { dictation_id }` and
  `dictation_cancel { dictation_id }`;
- three server events: `dictation_started { dictation_id, provider }`,
  `dictation_text { dictation_id, text }` and `dictation_ended {
  dictation_id, reason, message?, action? }` (see *Dictation*).

Each of the seven names version 9 as its `x-since-version`. The daemon takes
them from, and sends them to, only a connection on version 9 placed as the
owner's (see *Transport*), a phone's list channel among them, and never a
connection in the Code scope. A version 7 or 8 connection that sends one is
refused with `error: unknown_event` and closed, and is never sent one.

Every version 8 event, field and rule holds unchanged on version 9, and the
window is {7, 9}: versions 7 and 8 are served as before.

### Version 10: a dictation that starts at once

The first words of a dictation wait for the daemon to connect to its provider.
Version 10 lets a client have that connection opened before the owner clicks.
It adds two client events, `dictation_prepare {}` and `dictation_release {}`
(see *Dictation*, *Before the click*), and no server event: neither is ever
answered.

Both name version 10 as their `x-since-version`. The daemon takes them only
from a connection on version 10 placed as the owner's, a phone's list channel
among them, and never from a connection in the Code scope. A version 7, 8 or 9
connection that sends one is refused with `error: unknown_event` and closed.

Every version 9 event, field and rule holds unchanged on version 10, and the
window is {7, 10}: versions 7 to 9 are served as before. A client that never
sends either dictates as it did on version 9.

## Handshake state machine

The connection opens with a **mandatory, one-shot handshake**, exactly as the
Realtime voice socket's. No other event is serviced until it completes.

```
companion: connect socket
companion -> daemon:  client_hello { protocol_version: P, min_protocol_version?: L, primary_epoch?: E, draws?: [type] }
                      daemon negotiates P against {min, max}:
                        P in [min, max]       -> daemon -> companion: server_hello { min_version, max_version, primary_epoch?, role, commands, attachments? }
                        P < min               -> error(unsupported_protocol_version, client_too_old); close
                        P > max, L <= max     -> daemon -> companion: server_hello { ..., protocol_version: max }; the connection speaks max
                        P > max, L absent or > max -> error(unsupported_protocol_version, client_too_new); close
                      then, on the primary, E against the home's primary epoch M:
                        E > M           -> error(stale_primary); close
companion: on server_hello, take V = server_hello.protocol_version when present, else its own,
           and validate V in [min_version, max_version]:
             in range     -> connected, speaking V
             out of range -> refuse; report which side must update
```

Rules the daemon enforces:

1. Any client event other than `client_hello` received **before** a successful
   handshake is rejected with `error: handshake_required` and the connection is
   closed.
2. A second `client_hello` is rejected with `error: unexpected_client_hello`
   and the connection is closed.
3. A `client_hello` without a positive integer `protocol_version` is rejected
   with `error: missing_protocol_version` or `error: invalid_protocol_version`;
   a `min_protocol_version` that is not a positive integer at most
   `protocol_version`, and a `draws` that is not a list, are rejected with
   `error: invalid_field`.

Rules the companion enforces:

4. It does not consider itself connected until it has received and validated
   `server_hello`. A version outside the range surfaces a directional message
   (update the app, or update Fermix), not a generic offline state.
5. Unrecognized server events are logged, never silently dropped.

`error(unsupported_protocol_version)` carries `direction` (`client_too_old`:
update the app; `client_too_new`: update Fermix), `client_version`,
`min_version`, and `max_version`.

### Primary epoch

`server_hello` carries `primary_epoch`, a positive integer: how many times this
home has become the primary engine. It is 1 from the home's first boot as the
primary and goes up by one each time the home moves to another host or is
restored from a snapshot; it never goes down. It is also the generation id of
the home's store: rows a client cached under one epoch belong to another store
than rows served under a different one. The field is absent only from a home
that has never booted as the primary, and from a daemon older than the epoch.
Both hellos' fields are additive and optional, so neither needs a version bump.

`server_hello` also carries `role`, the role of the engine that serves the
connection. This daemon sends it on every hello, always `primary`: an engine in
the device role has no home of its own to serve, so it carries each connection
to its server (see *After a move: the desktop's tunnel*) or, with no link to
one, sends no hello at all (see *An engine with no home to serve*). Only an
older daemon on a retired copy says `device`, and a `server_hello` without the
field, from an older daemon still, is treated as `primary`.

A client keeps the highest `primary_epoch` it has seen from a `primary` only,
and sends it as `client_hello.primary_epoch`. A `device` engine's epoch is
never compared and never raises the highest-seen value. A `server_hello` from
a `primary` with a lower epoch, or with none once the client has seen one, is a
stale primary: the client refuses it by that name, sends nothing more, and
tells the owner that this Fermix is an older copy of the one that moved.

The primary refuses a `client_hello` whose `primary_epoch` is greater than its
own with `error: stale_primary`, `message` `This engine is at epoch <mine>; you
have seen epoch <theirs>: the primary moved, reconnect to the current one`, and
closes the connection; it joins nothing and sends no `server_hello`. A lower or
absent `primary_epoch` is served, and a home with no epoch compares none. An
epoch file the daemon cannot read refuses the hello with
`error: primary_epoch_unavailable`, its `message` naming why, and closes.

## Rollout / rollback order

The daemon and the app ship from separate repositories, so a version bump lands
in a fixed order:

1. **Daemon first.** Ship a daemon that adds `N+1` while keeping `N`.
2. **App second.** Only after that daemon is released, ship an app that speaks
   `N+1`. An app never requires a version the released daemon lacks.
3. **Rollback** is the reverse: roll the app back to `N` before dropping `N`
   from the daemon.

## Client events (companion → daemon)

| `type` | Fields | Notes |
|---|---|---|
| `client_hello` | `protocol_version` (int > 0); `primary_epoch?` (int > 0); `draws?` (block types) | First frame. Opens the handshake. `primary_epoch` is the highest primary epoch the client has seen, absent when it has seen none; see *Primary epoch*. `draws` names the block types sent by name that the client draws; see *Which blocks a client draws*. |
| `msg` | `client_msg_id`, `profile_id`, `text`, `attach_ids[]` | A message to the agent. `text` must not be blank unless `attach_ids` names a file. Version 7: `attach_ids` names files whose `attach_file` was answered `present`, from a connection on version 7 or later placed as the owner's only; on version 6, or from any other connection, a non-empty list is refused with `error: attachments_unsupported`. See *Attachments*. |
| `command` | `client_msg_id`, `profile_id`, `name`; `args?` | A slash command, `/name args`. An approval's routes are sent this way. |
| `cancel` | `profile_id`, `client_msg_id`; `task_ref?` | Stops the turn of that request, running or waiting, and no other, whichever client sent the request (the Mac or a phone). Never answered itself; see *Streaming a turn*. Version 2: with `task_ref { call_uuid, task_id, revision }` it stops instead the GPT-Live task those ids name, one that outlived its call, and `client_msg_id` names the cancel itself; see *A Live call's rows*. |
| `history_pull` | `profile_id`, `limit` (1–200), and exactly one of `after_seq` (≥ 0) or `before_seq` (≥ 1) | `after_seq` pages forward (the catch-up read); `before_seq` pages backward from it (scroll to the top). Either is any unsigned 64-bit value. |
| `history_search` | `profile_id`, `query` (1–256 characters), `limit` (1–50); `before_seq?` | Full-text search of the timeline, newest first, below `before_seq` when given. |
| `read_state` | `profile_id`, `read_up_to_seq` | Advances the monotonic read frontier, never past the newest row. |
| `media_fetch` | `profile_id`, `ref` (64 lowercase hex digits) | Version 3. Asks for a managed local file holding the bytes of `ref`, a media ref a row of the profile names. Answered by `media_path`, `media_missing`, or `error: request_failed` with `ref`. Any other `ref` is refused with `error: invalid_field` (`ref`) and the connection is closed. See *Managed media files*. |
| `media_release` | `profile_id`, `ref` (64 lowercase hex digits) | Version 3. The client has finished with the file `media_path` granted for `ref`. Never answered. Releasing a ref this connection does not hold changes nothing. |
| `proposal_answer` | `client_msg_id`, `profile_id`, `proposal_id`, `decision` (`confirm`, `deny`, or `always_allow` for a follow-up's card that offers it) | Version 4. The owner's answer to a proposal. Answered `accepted` (`duplicate: false`) once the decision is recorded, then `proposal_resolved`; a refusal is `error: request_failed` with the daemon's sentence and `client_msg_id`. Taken only from a connection placed as the owner's; see *Proposals*. |
| `checklists_pull` | `profile_id` | Version 6. Asks for the index of the owner's lists, answered `checklists`; from then on this connection is sent the index again after any change. Taken only from a connection placed as the owner's; see *Lists*. |
| `checklist_pull` | `profile_id`, `list_id` (`ck_` id); `removed?` (boolean) | Version 6. Asks for one whole list, answered `checklist`; the connection then holds it (at most 16) and is sent it again after every change. `removed: true` adds the rows removed in the last 30 days. Owner's connection only; see *Lists*. |
| `checklist_edit` | `client_msg_id` (at most 128 characters), `profile_id`, `op`; `list_id?` (`ck_` id, for every op but `create`) | Version 6. One op on the owner's lists, by row id. Answered `accepted` once applied, `duplicate: true` when the `client_msg_id` was already applied; a refusal is `error: request_failed` with the engine's sentence and `client_msg_id`, and changes nothing. Owner's connection only; see *Lists*. |
| `attach_file` | `attach_id` (1–64 of `A–Z a–z 0–9 _ -`), `kind`, `mime` (at most 255 bytes), `size_bytes`, `sha256` (64 lowercase hex digits); `name?` (at most 255 bytes) | Version 7. Hands the daemon the file the client wrote at `<attachments.dir>/<attach_id>`; there is no path field. `kind` is `image`, `animation`, `video`, `audio`, `voice`, `document` or `file`, a hint. Answered `attach_status` (`present`), or `error: request_failed` with the daemon's sentence and `attach_id`; the daemon removes the file either way. Owner's connection only; see *Attachments*. |
| `trips_pull` | `profile_id` | Version 8. Asks for the index of the owner's trips, answered `trips`; from then on this connection is sent the index again after any change. Taken only from a connection placed as the owner's; see *Trips*. |
| `trip_pull` | `profile_id`, `trip_id` (`tr_` id); `removed?` (boolean) | Version 8. Asks for one whole trip, answered `trip`; the connection then holds it (at most 16) and is sent it again after every change. `removed: true` adds the days and stops removed in the last 30 days. Owner's connection only; see *Trips*. |
| `trip_edit` | `client_msg_id` (at most 128 characters), `profile_id`, `op`; `trip_id?` (`tr_` id, for every op but `create`) | Version 8. One op on the owner's trips, by row id. Answered `accepted` once applied, `duplicate: true` when the `client_msg_id` was already applied; a refusal is `error: request_failed` with the engine's sentence and `client_msg_id`, and changes nothing. Owner's connection only; see *Trips*. |
| `trip_share` | `client_msg_id` (at most 128 characters), `profile_id`, `trip_id` (`tr_` id) | Version 8. Asks for the trip in its shared form, answered `trip_shared`; a refusal is `error: request_failed` with the engine's sentence and `client_msg_id`. Changes nothing. Owner's connection only; see *Trips*. |
| `dictation_start` | `dictation_id` (1–64 of `A–Z a–z 0–9 _ -`) | Version 9. Starts live dictation, under an id the client makes. Answered `dictation_started`, or `dictation_ended` with why not. Owner's connection only; see *Dictation*. |
| `dictation_audio` | `dictation_id`, `audio` | Version 9. The next sound: base64 of PCM16 little-endian mono at 16 kHz, 2 to 32,000 bytes decoded, whole samples. Never answered; ignored for a dictation that is not running. Owner's connection only; see *Dictation*. |
| `dictation_finish` | `dictation_id` | Version 9. There is no more sound: the last words follow, then `dictation_ended`. Owner's connection only; see *Dictation*. |
| `dictation_cancel` | `dictation_id` | Version 9. Stop now. Never answered: nothing more is sent for this id. Owner's connection only; see *Dictation*. |
| `dictation_prepare` | — | Version 10. A dictation may be near: have the provider's connection ready for it. Never answered; ignored while a dictation runs. Owner's connection only; see *Dictation*. |
| `dictation_release` | — | Version 10. None is near any more: close what `dictation_prepare` had opened. Never answered; a dictation that runs goes on. Owner's connection only; see *Dictation*. |

`profile_id` is `main`, the one profile; any other is refused with
`error: unsupported_profile`, and the connection stays open.

## Server events (daemon → companion)

| `type` | Fields | Notes |
|---|---|---|
| `server_hello` | `min_version`, `max_version`; `primary_epoch?`, `role?`, `commands[]?`, `attachments?` | Handshake reply. `primary_epoch` is the home's primary epoch, absent only from a home that has never booted as the primary; `role` is the engine's, `primary` or `device`, which this daemon always sends and an older daemon leaves out; see *Primary epoch*. `commands` is the slash command palette, each `{name, aliases[], description}`, which this daemon always sends; `attachments` is `{dir, max_bytes}`, sent only to a connection placed as the owner's while the media store runs; see *Version 7* and *Attachments*. |
| `accepted` | `client_msg_id`, `duplicate`; `server_seq?` | Durable receipt for a `msg`, a `command`, (version 6) a `checklist_edit` or (version 8) a `trip_edit`; clears the outbox item. `server_seq` is present only on a duplicate whose request already has a reply row: that reply's seq. A first `accepted` never carries it; the request's own row arrives as a `row`. |
| `turn_started` | `profile_id`, `turn_id`, `in_reply_to` | A turn began answering `in_reply_to`. |
| `text_delta` | `turn_id`, `text` | Text to append to the turn's draft, exactly as sent. |
| `tool_event` | `turn_id`, `tool`, `phase`; `detail?`, `activity?` | `phase` is `start` or `stop`. `detail` is at most 512 bytes. `activity`, on a start, is the engine's sentence for the step, at most 120 bytes; see *Version 6*. |
| `reasoning` | `turn_id`, `text` | Version 6. The model's summary of one step of its reasoning, at most 4,096 bytes. Live-only, no seq; see *Version 6*. Sent only to a connection on version 6 or later. |
| `text_done` | `turn_id`, `server_seq`, `text`; `ts?`, `blocks[]?`, `echoes_approval?` | A reply's canonical text at its timeline row, sent once the turn has completed; replaces the draft. A turn may send more than one, each at its own row; a `choices` or `email_drafts` block rides only the turn's last, the reply that ends with its question and its drafts' words, and an earlier one carries the turn's other blocks as its text makes them. `ts` is the time that row stores, exactly as its `row` and its `history_page` message carry it, so a client shows when the reply was written without reading history; this daemon always sends it and an older daemon leaves it out. `blocks` are the row's, present only when it has one; see *Blocks under a reply*. `echoes_approval` is the row's too, present only on an answer that only repeats how an approval card ended; see *Approvals*. |
| `turn_error` | `turn_id`, `code`, `message` | The turn's terminal failure: `code` is `cancelled` after a `cancel`, `interrupted` when the daemon lost the turn, `uncertain_after_restart` when the request may have run before the daemon restarted (see *Delivery and the outbox*). `message` is at most 512 bytes. |
| `turn_done` | `turn_id` | Version 2. The turn completed and wrote no reply: it ends the turn, and nothing of its draft is kept. Sent only to a connection on version 2 or later; see *Version 2*. |
| `row` | `profile_id`, `server_seq`, `role`, `text`, `ts`, `media_refs[]`; `client_msg_id?`, `kind?`, `metadata?`, `link_previews[]?`, `blocks[]?`, `echoes_approval?` | A timeline row this socket did not stream, announced to every connection as it is written: the sender's own message (with its `client_msg_id`, to match the outbox), a slash command's answer, a scheduled delivery, a message from a phone, the reply to a phone's turn, and a Live call's row. `kind`, `metadata`, `media_refs`, `link_previews`, `blocks` and `echoes_approval` are the history message's, as a `history_page` carries them (see *Timeline shapes*); a Live call's row carries `metadata.call` (see *A Live call's rows*), a message a scheduled job's or a cue's run sent carries `metadata.origin` (see *Where a message came from*), and an answer that only repeats how an approval card ended carries `echoes_approval` (see *Approvals*). |
| `row_updated` | `profile_id`, `server_seq` | Version 3. A row already written changed: its text, its media refs, its link previews or the card it answered. Carries no content; see *When a row changes*. Sent only to a connection on version 3 or later. |
| `approval` | `approval_id`, `kind`, `text`, `token`, `ttl_s`, `approve_command`, `deny_command`; `detail?`, `always_command?` | An owner-approval card raised by a turn on this socket, or asked in the Fermix app with no turn. The token is submitted, never rendered. Routes are nonempty and at most 1,024 characters; `always_command` is sent only on a card that offers Always allow. Sent again after `server_hello` while it waits; see *Approvals*. |
| `approval_resolved` | `approval_id`, `outcome` | `approved` or `denied` when the owner answered, `expired` when its `ttl_s` ran out. |
| `read_state` | `profile_id`, `read_up_to_seq` | The read frontier, sent to every connection, whichever client (the Mac or a phone) moved it. |
| `history_page` | `profile_id`, `messages[]`, `history_head_seq`; `next_after_seq?`, `next_before_seq?` | Messages oldest first, at most `limit` and about 60 KiB of them. |
| `search_results` | `profile_id`, `query`, `hits[]`; `next_before_seq?` | Hits newest first. |
| `media_path` | `ref`, `path`, `kind`, `mime`, `size_bytes`, `sha256` | Version 3. The grant answering `media_fetch`: an absolute path to a managed file holding the ref's bytes, held for this connection; see *Managed media files*. Sent only to a connection on version 3 or later. |
| `media_missing` | `ref` | Version 3. Nothing to grant for `ref`; see *Managed media files*. Sent only to a connection on version 3 or later. |
| `proposal` | `profile_id`, `proposal` (the card) | Version 4. A proposal waiting for the owner: sent when it is stored, and again after `server_hello` for each still waiting, oldest first. Sent only to a connection on version 4 or later placed as the owner's; see *Proposals*. |
| `proposal_resolved` | `profile_id`, `proposal_id`, `state`, `sentence`; `result_status?`, `result_text?` | Version 4. A proposal left `waiting`: `denied`, `expired` or `refused`, or `confirmed` once its call has finished, whichever surface decided it. Sent only to a connection on version 4 or later placed as the owner's; see *Proposals*. |
| `home_status_changed` | none | Version 6. Always On's summary changed: read `home.status` over management. Carries no content. Sent once after `server_hello` unless Always On is off, then at each change, never while it stays off, only to a connection on version 6 or later; see *When Always On changes*. |
| `checklists` | `profile_id`, `lists[]` | Version 6. The index: every live list as `{list_id, title, folder?, open, done, rev}`, in picker order. The answer to `checklists_pull`, and pushed again, whole, after any change. Sent only to a connection on version 6 or later placed as the owner's that pulled the index; see *Lists*. |
| `checklist` | `profile_id`, `list`; `made?` | Version 6. One whole list, `{list_id, title, rev, rows[], removed[]?, removed_at?}`. The answer to `checklist_pull`, and pushed again, whole, after every committed change to it, at most once per 100 ms. Sent only to a connection on version 6 or later placed as the owner's that holds the list; see *Lists*. |
| `attach_status` | `attach_id`, `status` | Version 7. The answer to an `attach_file` the daemon now holds: `status` is `present`, the only value this wire sends, and a `msg` may name `attach_id` from then on. Sent only to the owner's connection on version 7 or later that sent it; see *Attachments*. |
| `trips` | `profile_id`, `trips[]` | Version 8. The index: every live trip as `{trip_id, title, days, stops, rev, starts_on?, ends_on?, past?}`, in picker order. The answer to `trips_pull`, and pushed again, whole, after any change and within minutes of a local midnight that starts or ends a trip. Sent only to a connection on version 8 placed as the owner's that pulled the index; see *Trips*. |
| `trip` | `profile_id`, `trip`; `made?` | Version 8. One whole trip, `{trip_id, title, rev, starts_on?, timezone?, rows[], removed[]?, removed_at?}`. The answer to `trip_pull`, and pushed again, whole, after every committed change to it, at most once per 100 ms. Sent only to a connection on version 8 placed as the owner's that holds the trip; see *Trips*. |
| `trip_shared` | `profile_id`, `client_msg_id`, `trip_id`, `rev`, `text` | Version 8. The answer to `trip_share`: the trip in its shared form, as plain text the engine writes, at the `rev` it shows. Sent only to the owner's connection that asked; see *Trips*. |
| `dictation_started` | `dictation_id`, `provider` | Version 9. The dictation is running; `provider` is the name a person reads for the provider writing it (`OpenAI`). Sent only to the version 9 owner's connection that started it, as are the two below; see *Dictation*. |
| `dictation_text` | `dictation_id`, `text` | Version 9. Every word heard so far, whole, at most 24,576 bytes: it replaces what the last one said, and its last words may still change. |
| `dictation_ended` | `dictation_id`, `reason`; `message?`, `action?` | Version 9. The dictation's last event. Every `reason` but `done` carries `message`, the engine's sentence; `action` is `voice_settings` when that is where it is put right. |
| `error` | `reason`; `message?`, `field?`, `event?`, `client_msg_id?`, `ref?`, `attach_id?`, `direction?`, `client_version?`, `min_version?`, `max_version?` | A refusal; see *Errors*. |

### Timeline shapes

A `history_page` message is the exported timeline row and nothing else:
`server_seq`, `role`, `content`, `ts` (RFC 3339, UTC), `media_refs[]`, plus
optional `kind`, `client_msg_id`, `in_reply_to`, `metadata`,
`link_previews[]`, `blocks[]` (see *Blocks under a reply*),
`echoes_approval`, the `approval_id` of the card an answer only repeats the
end of, and `answers_approval`, the card the user's row answered and how it
ended (see *Approvals* for both), which never sit inside `metadata`. A
`media_refs[]` entry carries `ref`, `kind`, `mime`, and
`size_bytes`, plus optional `sha256`, `filename`, and `caption`. A
`link_previews[]` entry is a link preview stored on the row once it was
written, whichever client's row it is: `url` (at most 2,048 bytes), where the
page answered from after redirects, `site` (120), `title` (300), and optional
`link` (2,048), the address the row's text wrote, which is what a client pairs
the card with (a preview stored before links were kept has none, and pairs by
its `url`), `description` (600), `image_ref` (the page's picture) and
`icon_ref` (the site's icon, read by the daemon under the phone protocol's
bounds); a row carries at most 4, and has the key only when it has one. A
reply's previews are of the links its `blocks[]` do not draw. `metadata` never
holds a null. Internal storage columns are never shipped.

A `search_results` hit carries `server_seq`, `role`, `ts`, `excerpt` (plain
text around the matches, `…` where it was cut), and `ranges[]`, each
`{start, length}` in **Unicode scalar values** of `excerpt`, one per matched
word.

### A Live call's rows

A GPT-Live voice call in the chat writes rows of its own to the timeline, each
`kind: "text"`, `role: "assistant"` and `media_refs: []`, so every client
draws one as text. A task's result that is too long to say, or cannot be said
(a link, code, a table), is one: the voice says a short line and the whole
result is written here, at most 32 KB (cut at the end behind a marker). The
call's own row when it ends is another (`event: "ended"`): the daemon's
sentence, `Voice call, 6 minutes` (`under a minute` below one), then, on its
own paragraph, the call's gist, a few sentences on what was asked, done,
decided and left open; or, when the gist could not be made, the call's tasks,
one a line, each its state and summary (`Still running` for a task that
outlived the call); or nothing more when the call had neither. It is written
once the gist is made or has failed, so it always carries the settled cost.
A private call writes no row. A picture or file a call's task sends, in a call
in the chat or a private one, is not a call row: it is a media row like any
other (see *Version 3*), with no `metadata.call`.

A task still running when a call in the chat ends is not cancelled: it
finishes into the chat, so it writes two rows of its own. The first, as the
call ends, says it is still running (`event: "task_running"`): `Still working
on:` and the request on one line. The second, when it ends
(`event: "task_done"`, with its terminal `state`), is its result as the
shown part of a reply (or the whole reply), its failure's sentence, or a fixed
sentence for a task cancelled, timed out (it may run 30 minutes) or lost to a
daemon restart (`failed`). A client resolves the running row with the done row
of the same `uuid`, `task_id` and `revision`. While the running row stands, a
version 2 client may stop the task with `cancel { task_ref: { call_uuid,
task_id, revision } }`, the three ids that row carries: only that task's turn
is stopped, and the acknowledgement is its done row with `state: "cancelled"`
(or the state it reached first, when it was already finishing). A `task_ref`
that names no task still running under exactly those ids (another revision, a
task already done, a private call's) is refused with
`error { reason: "request_failed", message }`, and the connection stays open.
A `/stop` stops such a task too, which then writes its `cancelled` row. Such a
row's `metadata.call` says what it is about:

| Key | Type | Notes |
|---|---|---|
| `uuid` | UUID | The call, as `call_ready.call_uuid` names it on the realtime wire. Always present. |
| `event` | `shared` \| `ended` \| `task_running` \| `task_done` | Always present. `shared` is a task's result shown here during the call; `ended` the call's row when it ends; `task_running` and `task_done` the two rows of a task that outlived its call. |
| `task_id` | string | The task, the realtime wire's `delegation_id`. Present on `shared`, `task_running` and `task_done`. |
| `revision` | int ≥ 1 | The task's revision, beside `task_id`. |
| `state` | `completed` \| `failed` \| `cancelled` \| `timed_out` | A task's terminal state. Present on `task_done`. |
| `engine` | string | The call's voice engine, `openai_live` or `xai_realtime`. Present on `ended`. |
| `duration_s` | int ≥ 0 | The call's length. Present on `ended`. |
| `voice_cost_cents` | number ≥ 0 | The call's settled voice cost. On `ended` when it is known. |
| `accounting` | `complete` \| `incomplete` | Whether that cost is settled. Present on `ended`. |
| `gist_status` | `written` \| `failed` \| `none` | What became of the call's gist: in the text, could not be made (the text lists the tasks), or none was needed (nothing was said). Present on `ended`. |

No other key appears in it. A call's row is written once: a write repeated for
the same task revision and event, or for the same call's end, finds the row
already written, and the realtime wire's `task.server_seq` names a task's, so
the app can say the result is in the chat.

### Where a message came from

A message Fermix sends on its own, from a scheduled job's run or from what a
cue set off, is an assistant row like a reply. Its `metadata.origin` says
where it came from, so a client can name the source above it:

| Key | Type | Notes |
|---|---|---|
| `kind` | `job` \| `cue` | `job`: a run of a scheduled job, whether its schedule or the owner's Run now started it. `cue`: what a cue set off through a watcher: the run of the watcher's task (its reply, Fermix's report of it, and its final failure), the run of the watcher's follow-up, and the watcher's notices (a hold, a reached cap, a gap, a follow-up that did not start). Always present. |
| `name` | string, never empty | For `job`, the job's name, as the owner's jobs list names it. For `cue`, the watcher's name exactly as `cues.status` publishes it in a watcher's `name`, the key a client opens that watcher's page by, never the name of the task or follow-up the watcher runs. Always present. |

No other key appears in it. Every row of such a message carries the same
origin: its text, and each picture or file the run sends (`kind: "media"`).
A row with nothing to name has no `origin`: the owner's own message, a
turn's reply, a slash command's answer, a Live call's row, a reminder,
Fermix's notice about a cue source, a mandate or a confirmed call whose
outcome is unknown, and a run with no name to give (a follow-up whose
watcher was removed before it ran). A name is never
made up. A row a job's or a cue's run wrote before `origin` existed is given
the origin its run gives a row today when the daemon starts, as long as what
names it is still on record: the run, and for a cue the watcher and the cue
delivery or follow-up trigger that led to the run, which are kept about 30
days after they end. A watcher's notice from then, and a row whose run,
delivery, trigger or watcher is gone, have none. Nothing is announced: a
client sees it the next time a history page carries the row. The key is
additive, so it is sent on every version: a client that
does not know `origin`, or meets a `kind` it does not know, ignores it and
draws the row as it draws any other.

## Managed media files

A `media_fetch` names a ref a row of the profile names, in its `media_refs` or
as a link preview's `image_ref` or `icon_ref`. The daemon answers with one of:

- `media_path { ref, path, kind, mime, size_bytes, sha256 }`, the grant.
  `path` is absolute: the managed file `$FERMIX_HOME/companion/media/<ref><ext>`,
  its extension taken from the mime the way every inbound copy is named
  (`audio/ogg` is `.ogg`). `kind`, `mime` and `size_bytes` are the ones the row
  names for the ref, and `sha256` equals `ref`: the file's bytes were checked
  against it when the file was made.
- `media_missing { ref }`: nothing to grant. No row of the profile names the
  ref, the media store no longer holds its bytes, its bytes no longer match the
  row, or the phone channel whose store keeps them is off.
- `error { reason: "request_failed", message, ref }`: the daemon could not
  serve it for a reason of its own, such as a disk error making the copy. The
  connection stays open.

A `media_release` is never answered. The daemon owns the files and keeps these
rules:

1. **One file per ref.** Asking again returns the same path while the file
   exists, so repeated viewing piles nothing up. A file that has disappeared
   (removed from outside) is made again at the same path.
2. **Held while in use.** A `media_path` holds the file for its connection
   until that connection sends `media_release` for the ref or closes. A
   connection holds a ref once, however many times it fetched it.
3. **Held means held.** A held file is never removed or rewritten, whatever
   the budget says.
4. **Kept after release.** A file no connection holds stays at least 60 s
   after its last release, so a reconnect takes back what was playing or
   showing: on reconnect a client sends `media_fetch` again for every ref it
   still holds, and gets the same path.
5. **Reclaimed under a budget.** Beyond that, the daemon keeps its managed
   files within 512 MiB, removing the least recently released first.
6. **The budget gives way.** When held and kept files alone pass the budget,
   the daemon removes every other file, still grants the next `media_fetch`
   (viewing never fails for the budget's sake), logs the overage once with the
   held total, and comes back under the budget as files are released and their
   60 s pass.
7. **Fresh at start.** Every managed file is removed when the daemon starts,
   which also clears what a crash left. A path granted before a restart is
   gone, and the client asks again.
8. **No processing.** The daemon makes no thumbnails, and decodes and
   transcodes nothing. The file is a reusable copy of the stored blob (a
   filesystem clone may replace the copy later, behind the same rules); the
   stored original is never handed out.

The two numbers are the schema's `x-media-budget-bytes` (536,870,912) and
`x-media-release-grace-s` (60).

## Attachments

The owner's connection hands the daemon a file by writing it where the daemon
reads it, on the same machine (version 7):

1. **The inbox.** `server_hello.attachments.dir` is the inbox,
   `$FERMIX_HOME/companion/inbox` (default `~/.fermix/companion/inbox`), which
   the daemon makes at mode `0700`. `max_bytes` is the largest file the daemon
   takes: the media store's bound, the same `max_media_bytes` setting the
   phone's `caps.max_media_bytes` comes from, 20 MiB by default. A hello
   without `attachments` (a connection not placed as the owner's, the media
   store not running, a desktop whose server takes no file from it) means no
   file can be handed over, and the app offers none. A desktop whose home
   moved offers its own inbox, at the same path, and the server's bound (see
   *After a move: the desktop's tunnel*).
2. **Write, then announce.** The client picks an `attach_id`, 1 to 64 ASCII
   letters, digits, `_` or `-`, new for each file it attaches (it is the
   file's name: an `attach_id` the daemon already took is refused), writes
   the whole file at `<dir>/<attach_id>` with mode `0600`, and then sends
   `attach_file { attach_id, kind, mime, size_bytes, sha256, name? }`.
   `size_bytes` and `sha256` (lowercase hex) are the file's. `kind` is
   `image`, `animation`, `video`, `audio`, `voice`, `document` or `file`, a
   hint as the phone's is: the daemon names the kind from the bytes, `voice`
   is a recording the owner made in the app, and the row names it `audio`.
   `name` is the file's name to show; it and `mime` are at most 255 bytes.
   There is no path field.
3. **The daemon reads it.** It reads `<dir>/<attach_id>`, a regular file and
   never a symlink, into the media store the phone's uploads use, under the
   same limits and with the same checks: the bytes must be `size_bytes` long
   and hash to `sha256`, or nothing is kept. A file whose bytes the store
   already holds is taken without being read again.
4. **One answer.** `attach_status { attach_id, status: "present" }` once the
   store holds the file, or `error { reason: "request_failed", message,
   attach_id }`, the daemon's sentence for why not: the file is too large
   (`This file is too large: Fermix takes files of up to 20 MB.`), the store
   has no room, the file is missing or not a plain file, its bytes do not
   match what was announced, the store is not running, or the connection is
   not the owner's. The connection stays open either way, and a client shows
   the sentence.
5. **The daemon removes the file.** Once it has read the file, or refused it,
   the daemon removes `<dir>/<attach_id>` before it answers, so the inbox
   holds nothing of it when the answer arrives. The app never deletes
   anything in the inbox. Every file in it is removed when the daemon starts.
6. **Then the message.** A `msg` names files by their `attach_id` in
   `attach_ids`, each one whose `attach_file` was answered `present`; its
   `text` may be blank when it names at least one. Its turn reads them as it reads a phone's
   attachments, and the user's `row` carries each in `media_refs` (`kind:
   "media"`), as a phone message's does. The daemon keeps an `attach_id` for
   48 hours after it took it: a message naming one it no longer holds is
   answered `accepted` and then `error { reason: "request_failed", message,
   client_msg_id }`, `message` `Fermix no longer has a file this message
   names. Attach it again.`, and runs no turn.

## When a row changes

`row_updated { profile_id, server_seq }` (version 3) says a row already
written changed, and carries none of it: a client that holds the row reads it
again from history (`history_pull { after_seq: server_seq - 1, limit: 1 }`),
and one that does not drops the notice, since it reads that row as it stands
when it pages it in. The daemon sends it to every version 3 connection
watching the profile:

- when a phone's voice note's transcript replaces its user row's text, and
  only when the stored text did change: a Mac message, which has nothing to
  transcribe, passes through the same step unchanged and sends none;
- when a link preview is stored on a row, after it is stored;
- when the user's row that answered an approval card keeps that card
  (`answers_approval`, see *Approvals*), after the card's `approval_resolved`.

The phones are not sent it: their wire has `link_preview`, which reaches them
as before. A notice sent while a client was disconnected is lost, so a client
that reconnects reads again the rows it shows.

## When Always On changes

`home_status_changed` (version 6) says that Always On's summary changed, and
carries none of it: the app reads management's `home.status` and draws its
`summary`, so the words come from one place. The daemon sends it to every
connection on version 6 or later:

- **once after `server_hello`**, after the approvals and proposals that
  follow it, unless Always On is `off`: an app that connects while Always On
  is set up, moving or running reads its state once, and one that connects
  while it is off reads nothing and asks nothing until it is told;
- **at each change** of the summary after that: each time its `key` moves
  (management's *The Always On summary*), which is every change the app
  draws (the state, an action and its confirm, an alternative, a Details
  line, the step in hand, the notice) and never the clock alone (a sentence
  on `on` and `problem` and `off` with an age or a percentage in it, what
  was last seen). On the server, which its desktops' summaries read in their
  `primary_home`, a change of its newest backup counts as well. The newest
  backup the summary counts from turning 7 days old moves the summary's
  notice, so it is told once.
- **never while Always On stays `off`**: an app forgets Always On while it is
  off. A settings write that changes what the `off` sentence names (iMessage,
  voice calls, meetings) is not told; the app reads that line when the owner
  opens the pane. Entering `off` from another state (a code cancelled
  before the move) is a change, told once.

The daemon works this out without polling anything. It reads the summary
again only when something it rests on happens (the move's phase or a move
back's record, a server enrolling or its code being opened, used, withdrawn
or expiring, the link to the server going up or down, a backup run
finishing) and at the next time the summary changes by the clock alone (a
link down 10 minutes while it is awake, a waiting server's 24 hours, a
backup's 3 days and its 7), on one timer, armed again at each read; and only
while a connection on version 6 or later is attached. While Always On is `off` it arms
nothing and reads only on what could end `off` (a code, a move).

A notice sent while the app was disconnected is lost, so an app that
connects reads nothing on its own: the notice after `server_hello` is its
cue. The figures in `on` and `problem` sentences move without a notice, so
an app that shows one reads `home.status` again when the owner opens the
pane. A server's disk filling has no event of its own: its summary is read
again at the next event (on the server, every backup run).

**After a move.** The app's Always On pane reads the desktop's own
`home.status`, so the desktop's engine sends the notice for its summary, not
the server's (see *After a move: the desktop's tunnel*). While the server is
unreachable the tunnel refuses every connection with `primary_unreachable`,
so the app reads `home.status` when it is refused and when its connection
ends that way: that is when the summary moves to `cannot_reach` and back. So it
does while a computer joins or its home moves away (*An engine with no home to
serve*).

## Blocks under a reply

A reply can carry `blocks[]`: records its text links, and the lists and trips
its turn read or changed, which a client draws beside the text. Its `text_done`, its `row` and its history message carry the
same `blocks`, and have the key only when the reply has one. The rules:

- **The text stands alone.** Every reply is complete as text, each place it
  recommends linked by name. A block adds to the text and never replaces it,
  so a client that draws no blocks, every other channel and the transcript
  search lose nothing.
- **A client skips a block `type` it does not know.** The types are
  `places`, `checklists` and (version 8) `events` and `trips`, and `blocks`
  holds at most one block of each type, in no fixed number. Two more types,
  `choices` and `email_drafts`, are sent by name: from version 8, only to a
  connection whose `client_hello.draws` named them (see *Which blocks a
  client draws*). Their shapes are the mobile protocol's (*Timeline
  shapes*), field for field: the two or three short answers a reply's
  question offers, which a client draws as chips and sends, when the owner
  picks one, as the owner's own `msg`; and the one to three email drafts its
  turn made, under the reply's sentence alone. A draft has no `from` when it
  was made with no mail plugin connected, and no `to` while it names no
  recipient yet, each an absent key, and a client draws what a draft has;
  only a connection whose `client_hello.draws` named `email_drafts` is ever
  sent a draft, so no client older than the block is sent one (the mobile
  protocol's *A draft has what it has*).
- **Additive within a type, so no version bump.** An older client ignores the
  key (*Absent is absent*, under *Transport*). A new block type is not: it
  comes with the version that brought it, since a client before version 8
  refused a row with more than two blocks, and a connection below that
  version is sent only the types its version carries. `places` and
  `checklists` ride every version; `events` and `trips` came with version 8.
  A type sent by name comes with the hello's name for it instead.
- **Places, in first-link order.** A `places` block holds the places a
  `place_search` in the same conversation found in the last 30 minutes that
  the reply's text links, one to ten, in the order the text first links them,
  each once. A link names a place when it is the place's `canonical_url` or
  `source_url`, compared with the scheme and host in lower case, without the
  fragment and without a trailing slash on the path. A place found but not
  linked is not in it, and a reply that links none has no block.
- **A place is the search's own record**, cut to these fields under the
  record's own names: `name` and `location {latitude, longitude}`, always (a
  place without coordinates stays a link in the text); at least one of
  `canonical_url` and `source_url`, HTTPS addresses exactly as returned; and,
  each only when the source gave it, `apple_place_id`, `address`, `rating
  {value?, best?, count?}`, `price_range`, `categories[]` (at most 5),
  `opening_hours {current_day}` and `distance {value, units}`. The
  description, contact details, cuisines, the other days' hours and the
  picture are left out. The coordinates are the place's, never the person's.
- **Two sources, one record.** The Fermix Mac app's engine searches Apple
  Maps and the Homebrew and Linux builds Brave, or whichever its settings name. A place Apple Maps found
  carries `apple_place_id`, Apple Maps' identifier for it, by which a Mac opens
  Apple's own place card; its `source_url` is Apple's page for the place
  (`https://maps.apple.com/place?place-id=` and the identifier), and it has a
  kind and an address but no rating, price or hours. A `distance` is present
  only when the search was anchored on coordinates. A client draws what a place
  has, and opens a place without an identifier from its name and coordinates.
- **Hours as given.** `opening_hours.current_day` is today's hours as the
  source wrote them (`Thursday 07:00-19:00`); a client shows it as it is and
  never works out whether the place is open now.
- **Bounds.** The counts are the search's own: at most 10 places and 5
  categories a place. Strings are as the source gave them, inside its 1 MiB
  response.
- **Lists, by id.** A `checklists` block (M85) names the owner's lists that
  `checklist_read` or `checklist_edit` read or changed in the reply's turn, in
  the order the turn first touched them, one to eight: each `{list_id, title,
  rows[]}`, `list_id` a `ck_` id, `title` the list's title when the turn ended
  (at most 80 characters), and `rows` the `ci_` ids of the rows the turn added
  or changed, empty for a list it only read. It holds ids and the title, never
  an item's words: a client that draws it draws each list's rows as they stand
  now (from version 6, by `checklist_pull`; see *Lists*), and the reply's text
  stays the record of what happened. A scheduled
  job's message carries one the same way.
- **Events, as the reply left them** (version 8). An `events` block carries
  every event the turn's event tools (`event_store`, `event_update`,
  `event_remove`, `event_list`, `reminder_snooze`) returned, one to eight,
  each once in its last state: the ones the turn changed first, in the order
  it first changed them, then the rest by date, an event with no time first
  on its day. A list of more says so in the reply's text. A turn that stores
  an event and then changes it carries it once, as changed. It is a receipt,
  never pulled again: a later reply that moves the event carries its own.
  Each event is the card the engine made of the tool's record:

  | Field | What |
  |---|---|
  | `event_id`, `title`, `kind` | As stored. The engine's kinds are `birthday`, `anniversary`, `appointment`, `deadline`, `event`, `follow_up` and `explicit_reminder`; a kind a client does not know draws as a plain event. |
  | `date`, `time?`, `timezone` | The occurrence the reply is about, in the event's own zone: for a yearly event, the next one. `date` is `YYYY-MM-DD`; `time` is `HH:MM`, only for an event with a time. |
  | `yearly?` | `true` for a yearly event, absent otherwise. |
  | `status` | `active`, `completed` or `cancelled`. |
  | `change?` | What the reply's turn did: `stored`, `changed`, `cancelled` or `snoozed`. Absent for an event the turn only listed, or found already stored or already snoozed to that time. |
  | `when` | The engine's sentence for the occurrence, as the tool told the model: `Friday, November 13 at 10:30 AM EST`, or for a yearly event `every November 16, next on Monday, November 16`. |
  | `reminds?`, `rings?` | The reminder plan and where it rings, in the engine's words: `1 day and 1 hour before`, `1 week before and on the day, at 9:00 AM`, `at the time`; `on Telegram`, `on your computer`. Both absent when no reminder is left (a cancelled or past event, one stored with none). For a snooze, `reminds` says when it rings next: `again on Thursday, November 12 at 3:40 PM EST`. |

  The engine writes every sentence about the event; a client draws a date
  tile from `date` and writes none of its own. An event's card is under 400
  bytes for an ordinary title (a title holds at most 240 bytes).
- **Trips, by id** (version 8). A `trips` block (M89) names the owner's trips
  that `trip_read` or `trip_edit` read or changed in the reply's turn, in the
  order the turn first touched them, one to four: each `{trip_id, title,
  rows[]}`, `trip_id` a `tr_` id, `title` the trip's title when the turn
  ended (at most 80 characters), and `rows` the `ti_` ids of the days and
  stops the turn added or changed, empty for a trip it only read. As a list's,
  it holds ids and the title, never a stop's words or place: a client that
  pulled the trips index draws each trip as it stands now, and the reply's
  text stays the record of what happened. A scheduled job's message carries
  one the same way.

### Which blocks a client draws

A block is drawn by one of three rules, and the daemon tells the model a block
is drawn only where its rule holds, so it never says a card is drawn that a
client is not sent:

- **A snapshot of tool records** (`places`, `events`) is drawn from the
  protocol version that brought it: `places` on every version, `events` from
  version 8. A turn a version 8 connection carries is told its events are
  drawn under the reply.
- **A kept kind** (`checklists`, the owner's lists, and `trips`, the owner's trips)
  is drawn by a connection that pulled its index (`checklists_pull`, see
  *Lists*, and `trips_pull`, see *Trips*), and is sent to every connection
  whose version carries its block, since its block names the ids a client
  pulls to draw it. A turn is told a kept kind is drawn under the reply only
  when its connection pulled that index; every other turn is told to write
  the list or the trip's days out.
- **A type sent by name** (`choices`, `email_drafts`) is drawn and sent only
  where a hello named it: here, a connection on version 8 or later whose
  `client_hello.draws` named it; on the phone's wire, a phone whose
  `caps.phone.draws` did (the mobile protocol's *What a phone draws*). A
  turn such a connection carries is told the type is drawn under the reply.
  Every other connection, one that named none and one on version 7, is sent
  a reply that carries one without it, with its whole text.

`client_hello.draws` is the list of the types sent by name that the client
draws, read by the phone's rule:

```json
{"type":"client_hello","protocol_version":8,"draws":["choices","email_drafts"]}
```

- It holds at most 32 names, each matching `^[a-z][a-z0-9_]{0,31}$`, as a
  client sends it. The daemon reads the first 32 entries and skips an entry
  it cannot read (one that is not a string of that form), so a later client
  that names more keeps its chat; only a `draws` that is not a list refuses
  the hello with `error: invalid_field`. It reads `choices` and
  `email_drafts` and ignores every other name, `places`, `checklists`,
  `events` and `trips` among them, which keep their version rule whatever
  the list says.
- What the hello named holds for the connection, and nothing is echoed:
  `server_hello` says nothing of it. A phone's list channel (see *Lists*)
  carries no reply, so the names its `draws` holds are sent nothing; a
  `draws` there that is not a list still refuses its hello, as anywhere.
- The field is additive and optional, so it needs no version: a daemon older
  than it ignores the key, as it ignores any key it does not know, and sends
  neither type, so a client names its types to any daemon and draws what it
  is sent; an older client names none and is sent every reply whole, as
  before.
- A row with an `email_drafts` block is stored with the reply's sentence,
  then each draft's words, so a connection sent the block is sent the
  sentence alone as the row's `text` (a `text_done`'s and a `row`'s) and a
  history message's `content`, which may be empty, and every other
  connection the whole text (the mobile protocol's *A row's text differs by
  reader*).

The phones' `row` carries the history message whole, so it carries `blocks`
too, under the same rules by the phone session's own version (the mobile
protocol's *Timeline shapes*); a phone app may ignore them.

## After a move: the desktop's tunnel

When a desktop's home moves to another host (M75), the desktop's engine keeps
running in the device role and keeps serving this socket at the same path, so
the app changes nothing. Each connection is carried over the engine's one
encrypted session to the primary as one channel of the mobile wire
(`priv/mobile/PROTOCOL.md`, *Desktop sessions*: `companion_open`,
`companion_line`, `companion_close`), and the primary serves it with an
ordinary connection of its own companion socket and the owner's trust. So
the hello, history, search, requests, streams, approvals and proposals are
the primary's, exactly as described here: `server_hello` comes from the
primary, with its `role` (`primary`) and `primary_epoch`, and the primary
refuses a client that has seen a later primary.

- **Who may connect.** Before it reads a line, the desktop's engine places the
  process that connected, as above, and carries only the owner's app: a
  client the engine itself started, or a detached one, is answered with
  `error: unattended_client` and its sentence, and one it cannot identify with
  `error: unidentified_client`; either is closed, and nothing reaches the
  primary. The 4-client bound holds on this socket.
- **Media stays local.** `media_fetch` asks for a file on this machine, so the
  desktop's engine answers it: it fetches the blob from the primary, checks
  it against its ref and grants the managed file under its own home, as
  *Managed media files* says, once the connection's `client_hello` declared a
  version that has it. `media_release` is answered by nothing, as always.
- **Files are taken here** (M97 §9.3). The app writes a file on the
  desktop, which the primary's inbox is not on, so the desktop's engine
  keeps an inbox of its own, at the same path on the desktop, and adds it
  to the primary's `server_hello` on a version 7 connection (`attachments {
  dir, max_bytes }`, `max_bytes` the primary's bound), while its primary
  takes a computer's uploads. The app attaches exactly as above. The
  desktop's engine answers each `attach_file` itself: it reads the file
  with the same checks, removes it, uploads it to the primary over its link
  (the phone's upload, its SHA-256 first, so a file the primary holds is not
  sent again), and answers `attach_status { status: "present" }` once the
  primary holds it, or `error: request_failed` with its sentence and the
  `attach_id` (the sentences above, the link's own when it is down, or
  that a move back to this computer dropped it, naming the file). The
  `msg` that names it is the primary's, which finds the file in its store.
  A primary that takes no upload from a computer gets no `attachments` in
  its hello, and an `attach_file` sent anyway is refused there with `error:
  request_failed` and its sentence.
- **Always On is the desktop's.** The app's Always On pane reads this
  computer's `home.status`, so on a connection whose `client_hello` declared
  version 6 the desktop's engine sends its own `home_status_changed` after
  the primary's `server_hello` and at each change of its own summary. The
  primary's `home_status_changed` on that connection is never passed on: it
  says the primary's part of the desktop's `home.status` (`primary_home`) may
  have moved, and the desktop reads its summary again, telling the app only
  if that changed.
- **The primary unreachable.** A connection made while the engine cannot reach
  the primary is answered with
  `error: primary_unreachable` and closed, its `message` naming the primary:
  `The server <name> is unreachable. Fermix keeps your message until it is
  back.` Every open connection is ended the same way when the session to the
  primary drops. The app keeps its outbox (see *Delivery and the outbox*) and
  reconnects; the engine reconnects on its own, after 1 s and doubling to
  60 s.
- **This desktop revoked.** Once the primary no longer knows this computer
  (it was removed from the server's devices, or the server was restored from
  a snapshot taken before this computer joined it), the engine stops trying
  until it restarts, and every open connection, and every one made after, is
  answered with `error: desktop_revoked` and closed, its `message` saying so:
  `The server <name> does not know this computer: it was removed from the
  server's devices, or the server was restored from a snapshot taken before
  this computer joined it. Fermix stopped reaching it.` Nothing waiting in the
  outbox can be sent: the app says so rather than keeping it for later.

## An engine with no home to serve

An engine in the device role that has no link to a server opens no database and
has nothing to carry a connection to. It answers whatever the client says
first, its hello included, with `error: primary_unreachable` and closes: no
`server_hello`, nothing of its home read, no `home_status_changed`. The
`message` says why:

- while this computer joins a home (`home.status`'s `join`): where the join
  stands, `Connecting to your Fermix on <name>.`, `Waiting for you to add this
  computer in Always On on a computer already in your Fermix.`, or why it was
  not added;
- while its own home moves away, until the restart the move ends with: `Fermix
  is moving this home to <name>; your message is kept until it is done.`;
- on a retired copy that nothing links: `This engine runs in the device role;
  the primary is <host>.`

The app does what it does while a server is unreachable: it keeps its outbox,
says the sentence, reads `home.status` on the management socket, which answers
throughout, and connects again after its own wait. Each of these states ends
with a restart of the engine, which then serves the app or carries it.

## One timeline with the phone

The profile's timeline is the one the phone's mobile channel reads and writes:
its rows, `server_seq` numbering and read frontier are shared. **Every row is
announced live** to every connection watching the profile at the moment it is
written, whoever writes it: the reply of a turn started on this socket as
that turn's `text_done`, and every other row as a `row` (the user's message,
including to the connection that sent it; a slash command's answer; a
scheduled job's delivery, written whether or not a client is connected; a
message from a phone and the reply to a phone's turn).

The phones hear this socket the same way: every row written here reaches them
as their own `row`, which carries the whole history message, and the reply of
a turn started here reaches them as a `row` too, since they never saw that
turn start. What crosses the two transports is the timeline and the read
frontier. A turn's stream and its ending (`turn_started`, `text_delta`,
`tool_event`, `text_done`, `turn_error`, `turn_done`) stay with the transport
that ran the turn, and so do the approvals a turn raised, whose token
resolves only there; an approval Fermix asks in the app with no turn reaches
both (see *Approvals*).

`server_seq` is assigned inside the write that stores the row, from a
per-profile counter that never goes back, whoever writes (a turn, a job, the
phone): no two rows share one, and the daemon never renumbers or reorders a
row to hide how its announcement arrived.

## Keeping a client's timeline

A connection is watching the profile from its `server_hello` on, before it can
ask for history, and the daemon writes each `history_page` to the socket in the
same step that read it. So no row can fall between a page and the live events:
a row written after the read is announced after the page reaches the socket,
and a live event that arrives ahead of a page is for a row already committed
when the page was read (in that page, or a later one of the same pull). Live
announcements can still arrive out of `server_seq` order (a job's row can be
announced after a later reply's), and a page and a live event can carry the
same row. So a client keeps a cursor, the last `server_seq` it shows, and:

- pulls `history_pull{after_seq: cursor}` after every `server_hello`, and again
  while a page's `next_after_seq` is below its `history_head_seq`; a pull, here
  or on a gap, may start below the cursor, so one page brings held rows again
  together with the rows after it, and the pull after a page that says more
  starts no lower than that page's `next_after_seq`;
- applies a live row (a `row`, or a `text_done` at its `server_seq`) when its
  seq is `cursor + 1`, drops one at or below the cursor, and on a gap pulls
  from the cursor (unless a pull is already out) instead of showing it;
- never keys the cursor on arrival order.

## Delivery and the outbox

`msg` and `command` are at-least-once from the companion. The daemon durably
claims `client_msg_id` before it answers `accepted`; a resend of the same
request is answered `accepted` with `duplicate: true` and never runs the turn
twice. The same `client_msg_id` with different content is refused with
`error: client_message_conflict`. `accepted` is the point after which the
companion stops resending. Claims last 24 hours.

After a restart the daemon never runs again a request that may already have
run. One it accepted but never started runs when it comes back; one whose
turn had started does not; and when its home moved to another host or was
restored from a snapshot (its primary epoch changed), none it had not
finished runs. A request still accepted from before the daemon recorded
which boot claimed it (one waiting when the daemon was upgraded to this rule)
counts as started: it is settled once, not run. Each that does not run ends,
once, whether recovery or a resend reaches it first, with a `turn_error` of
code `uncertain_after_restart` (`cancelled` when it carried a cancel) to every
connection attached then. Its `client_msg_id` stays claimed: a resend under it
is a `duplicate: true` that never runs, since a resend the user meant looks
like a blind outbox retry, and after that `accepted` the connection that
resent it alone is sent the same `turn_error` again. To run it again the
companion sends it under a new `client_msg_id`, only when the user asks.

History is recovered exactly: `history_pull(after_seq)` returns the rows after
a cursor, oldest first, with `next_after_seq` (the last row returned, or the
cursor itself on an empty page) and `history_head_seq`.
`history_pull(before_seq)` returns the newest rows before a cursor, oldest
first, and `next_before_seq` (its oldest row) only when an older row exists.
`history_search` pages the same way.

A page holds at most `limit` rows and at most about 60 KiB of them, so it can
hold fewer than asked; it always holds at least one row when there is one. A
forward page keeps its oldest rows and its `next_after_seq` names the last one
sent; a backward page keeps its newest rows and its `next_before_seq` names
the oldest one sent. A client pulls on from that cursor. A cursor above
2^63-1 (the largest row number the store holds) is one past every row: a
forward page is then empty and echoes the cursor, and a backward page or a
search starts from the newest row.

The read frontier moves forward and never past the newest row: the daemon
stores `min(max(stored, reported), history_head_seq)` and sends the result to
every connection. A frontier stored past the newest row earlier comes back to
it on the next report.

A request that fails after `accepted` is answered
`error{reason: "request_failed", message, client_msg_id}` with a message of at
most 512 bytes. A request that failed stays failed: its resend is a duplicate
and never runs again. A `msg` whose text runs a command that answers later
(`/background` and `/bg`, `/skills review`, `/skills approve`) stays running
until the command reports, and its later answer arrives as a `row`.

## Streaming a turn

`turn_started` is sent when the turn begins. `text_delta` then carries the
reply as it is generated: each is the text this connection has not received
yet, to be appended exactly as sent, never trimmed or spaced. When the agent
starts another model call in the same turn (after a tool), the next text starts
a new stretch and is appended after the previous one. A connection that joins
mid-turn receives the text so far as its first `text_delta` for that turn,
possibly without having seen `turn_started`. Deltas are live-only.

Between them, a `tool_event` pair brackets each tool the turn runs, its start
carrying the step's `activity`, and on version 6 a `reasoning` carries the
model's summary of each step of its reasoning as it completes (see *Version
6*). Both say what the turn is doing; neither is part of its reply, and
neither is kept once the turn ends.

A turn need not answer a request a client sent: a request the owner's
approval resumed begins one, on the transport that confirmed it. Its
`turn_started` names in `in_reply_to` an id no client sent and no row carries.
It streams and ends as any other turn does, every event of it under the one
`turn_id` its `turn_started` gave. A `cancel` names a request, so it stops no
such turn.

A report Fermix starts in the chat itself, when a phone call or a coding run
started there finishes, is no turn on this wire: no client started it, so
nothing of it is streamed and nothing ends. Its reply arrives as a `row` once
it is written, as a job's message does. A report that could not be written
arrives as a `row` that says so, and one that was stopped sends nothing.

A turn ends on the wire exactly once, and only from its outcome in the
daemon's turn queue:

- it completed: each reply part is written to the timeline then, and sent as
  a `text_done` at its row, replacing the draft;
- it completed and wrote no reply (version 2): one `turn_done`, and nothing of
  its draft is kept. Only a turn the agent was told it may leave unanswered
  ends this way, and only while every connection speaks version 2 (see
  *Version 2*); no `text_delta` carries the reply it did not write;
- it was cancelled or failed: one `turn_error` (`cancelled`, or the failure's
  code), and nothing of its draft is kept;
- the daemon lost the turn (its queue restarted under it): one `turn_error`
  with code `interrupted`;
- the request may have run before the daemon restarted: one `turn_error`
  with code `uncertain_after_restart` (see *Delivery and the outbox*);
- the request could not be handed to the turn queue: one `turn_error` with
  code `turn_failed`.

`turn_error` and `turn_done` are live-only and carry no seq: a cancelled or
failed message, or one that ended with no reply, leaves its user's row
(announced as a `row` when it was written) with no answer after it. `cancel` names the request whose turn to stop, whichever
client sent it and whether it runs or still waits; it never stops another
turn, and the daemon never answers it itself. It is recorded on the request
before anything else, so a cancel that arrives after `accepted` but before
the request has reached the turn queue is not lost: the request is never
queued and ends with `turn_error` (code `cancelled`), and a request the
daemon recovers after a restart is not run again. A turn that had already
finished when the cancel arrived ends with its `text_done`, not an error, and
a cancel for a request that already ended changes nothing. A `cancel` with
`task_ref` (version 2) is the one a `cancel` is answered for: a task the
daemon is not running under exactly those ids is refused with
`request_failed`; see *A Live call's rows*.

## Approvals

When the owner's approval is needed, the daemon sends `approval`: for a tool
a turn is waiting on, or for something Fermix asks the owner in the app with
no turn (below). Its `kind` is `sandbox`, `soul`, `job_change` or `skill`; a
client draws a kind it does not know as it draws any other card. The companion
answers by sending one of the routes as a `command`: drop the leading `/`, the
first word is `name` and the rest is `args`. `/confirm TOKEN` is
`command{name: "confirm", args: "TOKEN"}`, and `/soul apply TOKEN` is
`command{name: "soul", args: "apply TOKEN"}`.

- A card that offers a third answer, Always allow, carries its route as
  `always_command`, a route as the other two are: `/always TOKEN` is
  `command{name: "always", args: "TOKEN"}`. A card without the field offers
  Approve and Deny alone. Always allow approves the card, which ends as
  `approved`, and stops Fermix asking that question again. One question
  offers it: whether a job that signs in to websites may be set up or pointed
  elsewhere by a turn that read outside content. The field needs no version:
  a client that does not read it shows Approve and Deny, and the card's
  `text` ends by naming `/always`, which the owner can type.
- A card a turn raised belongs to the transport whose turn raised it, the only
  one its token resolves from: this socket gets the cards its own turns raise,
  and never a phone's. Its re-send, expiry and resolution go to this socket's
  connections alone.
- A card Fermix asks in the app with no turn, while the app is the owner's
  inbox (a paired phone makes it so, or this Mac's chat alone when the owner
  has no other), goes to this socket and the phones alike, is answered from
  either, and its re-send and resolution go to both: an access confirmation
  that had no chat of its own, a change a heal proposes for a scheduled job
  (`kind` `job_change`, whose `text` is the job and each changed field, and
  whose `detail` holds every changed field whole), and a skill proposal
  (`kind` `skill`, whose `text` is a question that names the skill and whose
  `detail` holds the proposal).
- `approval_resolved` reports the outcome to every connection of this socket:
  `approved` or `denied` when the owner answered, `expired` when the card's
  `ttl_s` ran out or it can no longer be answered.
- Right after `server_hello`, the daemon sends again every card of the profile
  still waiting that this socket's turns raised or that was asked in the app,
  oldest first, the `job_change` cards after the rest and the `skill` cards
  after those, each with `ttl_s` set to the seconds it has left, rounded up
  (a `skill` card's is below). A client keys cards by `approval_id`, so a
  card it already shows is replaced, not doubled.
- When `server_hello` arrives, a client drops every card it shows and keeps
  only the ones the daemon sends after it. `approval_resolved` goes only to the
  connections open when a card is answered or expires, so a card that ended
  while the client was away is never withdrawn: it is simply not sent again.
- A `job_change` card is kept in the home's record, not in memory, and lives
  up to seven days: its `ttl_s` is what is left of them, up to 604,800. It is
  sent again after every `server_hello` while it waits, after a restart too,
  and `approval_resolved` ends it however it ends: `approved` (the change was
  made), `denied` (the job was left as it is), or `expired` (the seven days
  passed, the owner edited, paused or resumed the job so the proposal no
  longer applies, the job ran cleanly, or the job was removed). Its `token`
  and its routes name the proposal, and `/confirm` or `/deny` with it is
  answered from the app and nowhere else.
- A `skill` card is kept in the home's record too, with its proposal, whose
  message is a row of the timeline, one line that names the skill. The card
  is sent again after every `server_hello` while the proposal waits and is
  bound to the app, after a restart too. A proposal waits until a later
  curation cycle supersedes it, a moment its record does not hold, so the
  card's `ttl_s` is no deadline: every offer carries 1,296,000 (fifteen days,
  one cycle), and `approval_resolved` ends the card. It ends `approved` or
  `denied` when the owner answered from the app, `expired` when a cycle
  expired the proposal, and `expired` too after an answer the daemon did not
  take (curation switched off, a proposal answered already or moved to
  another chat), which the daemon's reply explains; such a card comes again
  with the next `server_hello` while its proposal still waits there. An
  approval the daemon took and could not carry out (an archive refused
  because a job uses the skill, or one that failed) ends `expired` as well,
  never `approved`, and the reply says why. Its routes are
  `/skills approve TOKEN` and `/skills deny TOKEN`.
- Every other card lives in the daemon's memory, as its token does: a restart
  forgets it without resolving it, so a client also drops a card when its own
  `ttl_s` runs out. The daemon keeps at most 64 of these; past that a card
  still goes out live but is not sent again, so a reconnect drops it.
- An answer, typed or tapped, whose reply only repeats how its card ended is
  written and sent as every reply is, and names the card: its `row`, its
  `text_done` and its `history_page` message carry `echoes_approval`: the
  card's `approval_id`, as its `approval` event carried it, never its token,
  and the `approval_id` its `approval_resolved` carried. These replies say
  nothing beyond the card's end: `Denied.` and `Approved.` for a question
  waiting in its call, `Approved. Fermix will not ask this again.` for Always
  allow, `Not sent: the command was not approved.` for a command held for the
  owner, and the line a denied sandbox or SOUL.md change gets. A reply that
  says more than the card's end (what a confirmed command did, what a change
  made, why an answer failed or found nothing waiting) carries none, and no
  other row does.
- The answer ends the card before it replies. Every connection the daemon
  sends the card's `approval_resolved` to receives that end before the row or
  `text_done` that echoes the card, so a client that is sent the end never
  draws the row and then takes it away. That order rests on the daemon being
  one node: the answer's resolution (`Approvals.resolve`) is a call that
  returns only after it has sent the end to each Mac connection and cast it
  to the registry that relays events to the phones (`DeviceRegistry`), and
  the reply's row or `text_done` is sent to the same connections, and cast to
  the same registry, after the call returns, from another process. A reply
  whose card's end the daemon could not announce names no card.
- A client may hide a row whose `echoes_approval` names a card it holds ended,
  with one exception: a card that carried `always_command` and ended
  `approved` through an answer this client did not send. That client draws the
  row, because the reply may be the only place it learns the question is
  switched off: an Always allow and a plain approval both end such a card
  `approved`, and only the reply, `Approved. Fermix will not ask this again.`,
  tells them apart. A client that sent the answer itself knows which one it
  sent, and may hide the row. A client that hides such a row hides it whenever
  that becomes true, whichever of the two it got first: a row it holds before
  the card's end shows only until the end arrives. The hidden row is still the
  row at its `server_seq` and moves the client's cursor as every row does. A
  client that hides it also leaves it out of everything it derives from rows:
  the chat list's last line, the unread count and a notification's words. A
  client that does not hold the card ended (it dropped the card at
  `server_hello`, or never had it) draws the row, and no client refuses one. A
  `search_results` hit carries no `echoes_approval`: a client hides a hit only
  through the row it holds at the hit's `server_seq`. `echoes_approval` needs
  no version: a client that does not read it draws the row, as before.
- The user's row that answered a card, typed or tapped, on this wire or the
  other, holds only the command that carried the answer (`/confirm TOKEN`,
  `/skills approve TOKEN`), and the card is gone once it has ended. So the
  daemon keeps the card on the row: its `history_page` message carries
  `answers_approval`, `{approval_id, kind, text, outcome}` with optional
  `detail` and `always`. `approval_id`, `kind`, `text` and `detail` are what
  the `approval` event carried, `text` without the last paragraph that said
  how to answer or until when, `text` and `detail` cut to 8,192 bytes each;
  `outcome` is what its `approval_resolved` carried; `always` is `true` when
  the answer was Always allow and absent otherwise. The token is not in it. A
  client may draw the row as the card it answered, with what was asked and how
  it ended, in place of the command, and may then hide the row that echoes that
  card: `always` says what that reply says. The daemon writes it once the card
  has ended, after the row's own `row` event, which never carries it, and says
  so with a `row_updated`, sent after the card's `approval_resolved`. An answer
  that ended no card (its token was unknown or spent, or nothing waited)
  carries none, and no other row does. A row written before the daemon kept its
  card carries one only when its card was a skill proposal's, whose record
  outlives its answer. `history_search` finds no row that carries it: its text
  is a command. `answers_approval` needs no version: a client that does not
  read it draws the command, as before.

## Proposals

A cue's task running under a mandate in approve mode does not act on its own:
Fermix stores what it wants to run as a proposal and waits, for the proposal's
lifetime, for the owner. Version 4 brings it to this socket. The proposal is
durable (it lives in `memory.db`, not in daemon memory, unlike a turn's
approval), so it survives a restart.

- **Who.** Proposal events go only to connections the daemon placed as the
  owner's: a process it did not start, with a terminal or launched by the
  system (the app). A `proposal_answer` from any other connection is refused
  with `error: request_failed`, `message` "Only the owner can answer a
  proposal, from the Fermix app or a paired phone.", and runs nothing.
- **The card** (`proposal`). Fermix's record: `proposal_id`, `state`,
  `mandate`, `task { job_id, name? }`, `watcher?`, `source_ref?`, `tool`,
  `created_at`, `expires_at`, `received_at?` (when Fermix received the cue),
  `decided_at?`, `decided_from?` (`telegram`, `signal`, `whatsapp`,
  `imessage`, `companion`, `mobile`, `management`), `result_status?` (`ok`,
  `error`, `unknown`) and `status_sentence`; `summary`, Fermix's sentence with
  no outside text in it; and `outside`, everything a model or a stranger wrote,
  kept apart by structure: `args_text`, the recorded call's arguments as pretty
  JSON (at most 3,500 characters), and `cue? { type?, subject?, text?,
  occurred_at? }`, the cue's snapshot, absent when Fermix no longer keeps it
  (`occurred_at` is the producer's claim, so it is outside text too). Beside
  them, for the compact card's lines: `args?`, each argument as `{ name,
  value }` (a string value as itself, any other as JSON), and `reason?`, the
  filter's one-sentence reason for passing the item. A client draws `outside`
  as outside text, never as Fermix's words. Times are RFC 3339 UTC.
- **A follow-up's card** (version 5). In place of `mandate`, `tool` and the
  call's arguments it carries `follow_up { asks, offers_always_allow?, name,
  instructions, tools, reports_to }`, the follow-up in Fermix's and the
  owner's words: `asks` is `run` (once, now), and `offers_always_allow`, when
  `true`, says the card also takes `always_allow`. `task` is the follow-up's
  job; `outside` holds only the item (`cue?`) and the filter's `reason?`,
  since the follow-up is handed nothing of the item. Its states read as a
  proposal's: a confirmed card is starting its run, whether by `confirm` or
  `always_allow`, and a denied one was skipped.
- **When.** A card is sent when the proposal is stored. Right after
  `server_hello`, the daemon sends the card of every proposal still waiting,
  oldest first (at most 100). A client keys cards by `proposal_id`, so a card
  it already shows is replaced, not doubled. When `server_hello` arrives, a
  client drops every waiting card it shows and keeps the ones the daemon sends
  after it; a card already resolved stays in the conversation as a record
  until the chat is reloaded.
- **The answer** (`proposal_answer`). The first answer from any surface wins:
  one write moves the proposal out of `waiting`, fenced on its id and its
  expiry. `deny` runs nothing. `confirm` checks the mandate's switches, its
  pins, its grant and its validator again, and runs exactly the recorded call,
  once, with no model; on a follow-up's card it starts the follow-up's run.
  `always_allow`, on a follow-up's card only, starts the run as `confirm` does
  and, in the same write, lets the follow-up's later items run with no card
  for what the card showed; one whose follow-up or what sets it off changed
  since the card was shown allows nothing, and its `proposal_resolved`
  sentence says which. `accepted` comes as soon as the decision is recorded,
  before the call has run. A second answer, from this socket, a phone, the
  management socket or the owner's chat, is refused with its sentence ("That
  call was already confirmed; it runs at most once."); so is an answer after
  the proposal expired ("That proposal expired; nothing ran.").
- **The end** (`proposal_resolved`). Sent to every owner connection when a
  proposal leaves `waiting` for `denied`, `expired` or `refused` (Fermix's
  checks refused it at the owner's yes), and for `confirmed` once its call has
  finished, with `result_status`. `sentence` is Fermix's ("Denied.
  github_create_issue will not run."); `result_text`, when present, is outside
  text: what the tool answered, or the validator's words, at most 2,000
  characters. A proposal that ended while the client was away is not sent
  again: its waiting card is dropped at the next `server_hello`, since the
  daemon does not send it back.

## Lists

The owner's lists (M85) live in the engine's store, and the model, a scheduled
job and the Mac change them through one transaction. Version 6 brings them to
this socket: the Mac reads the index and whole lists, changes them by row id,
and draws every change as it commits, whoever made it.

- **Who.** List events go only to connections on version 6 or later the
  daemon placed as the owner's (see *Transport*). A pull or an edit from any other connection
  is refused with `error: request_failed`, `message` "Only the owner's own
  Fermix app can read or change the owner's lists.", and reads or changes
  nothing.
- **The index** (`checklists_pull`, answered `checklists`). Every live list
  in picker order, each `{list_id, title, folder?, open, done, rev}`: `open`
  and `done` count its items, and `rev` moves with every change to it. Once a
  connection has pulled the index it is sent the index again, whole, after any
  change to any list.
- **A list** (`checklist_pull`, answered `checklist`). `list` is `{list_id,
  title, rev, rows[]}`, the rows in order: an item is `{row_id, kind: "item",
  text, done, note?, done_at?}` and a section heading `{row_id, kind:
  "section", text}`. With `removed: true` the list also carries `removed[]`,
  the rows removed in the last 30 days, newest first, each with its
  `removed_at`; Recently removed is drawn from it. A list itself removed and
  not yet swept still answers, with `removed_at`, so it can be restored. A
  list that is gone is `error: request_failed` ("No list has that id; it may
  have been removed more than 30 days ago."). Times are RFC 3339 UTC with
  microseconds.
- **Holding.** A connection holds each list it pulled, and the list a
  `create` from it made, at most 16: pulling another lets the one it pulled
  longest ago go, and nothing more of that list is sent to it until it pulls
  it again. A list is held with or without its removed rows, as its last pull
  asked. A list swept while held is let go.
- **Pushes.** After every committed change to a list, by the model, a job or
  any device, every connection that holds it is sent `checklist`, the whole
  list again, and every connection that pulled the index `checklists`, at
  most once per 100 ms per connection: a burst of changes is one push of each
  list carrying the rev it ended on, then the index. Every push is whole
  state, never a delta; a client drops one whose `rev` is below the one it
  shows. A connection that never pulled is sent nothing.
- **An edit** (`checklist_edit`). One `op`, applied in the same transaction
  as the model's edits, its rows recorded as made from the Mac, or from the
  phone over a phone's list channel (`made_via: "phone"`). `list_id`
  names the list for every op but `create`. It is answered `accepted`
  (`duplicate: false`) once applied, and its change reaches every holder as a
  push, the sender too. An edit sent again with a `client_msg_id` already
  applied (kept 30 days) is answered `accepted` with `duplicate: true`,
  changes nothing, and the sender, when it holds the list, is sent it again.
  `made` on the next push of a list maps the `client_msg_id` of each `create`
  or `add` a device sent since the last one to what it made: a `create`'s
  `list_id`, an `add`'s `row_id`. A client matches the ids it sent and
  ignores the rest. A `client_msg_id` names one edit of any kind, a list's
  or a trip's (see *Trips*): a client mints a new one for every edit it
  sends, and an edit whose id an edit of the other kind already used is
  refused and changes nothing.
- **Refusals.** An op the engine cannot take changes nothing and is answered
  `error: request_failed` with the engine's sentence as `message` and the
  edit's `client_msg_id`; the connection stays open. A client shows the
  sentence and pulls the list again. A `row_id` the list no longer has is
  "That row is not in this list any more; pull the list again."
- **Bounds.** A title is at most 80 characters, a folder 40, an item's or a
  section's text 280 and a note 1,000, each one line, trimmed (a note may
  hold line breaks). The owner keeps at most 50 lists and a list holds at
  most 500 rows. Ids are the engine's: `ck_` and ten lowercase letters or
  digits for a list, `ci_` for a row, stable for the row's life.
- **The reply.** A turn this connection carries after it pulled the index is
  told the app draws lists, so the reply says in a sentence what changed and
  leaves the items to the list drawn under it (the reply's `checklists` block,
  see *Blocks under a reply*). A turn from a connection that never pulled the
  index writes the list out as text.
- **A phone's list channel.** A paired phone reads and changes the lists
  over one companion connection carried in its own mobile session (the mobile
  protocol's *Lists on a phone*). It is placed as the owner's, the pairing
  being the proof, and speaks these events and nothing else: `client_hello`,
  `checklists_pull`, `checklist_pull` and `checklist_edit` in, `server_hello`,
  `checklists`, `checklist`, `accepted` and `error` out, and on version 8 the
  trips' events too (see *Trips*). Any other client event is refused `error:
  unknown_event` and the channel closes. Holding, pushes, edits, refusals and
  bounds are as above; its edits are made via the phone, and a phone turn
  after its pull of the index is told the app draws lists, as a Mac turn is.

The ops, the model's by row id without its `replace`, with `clear_done` and
`restore`:

| `op` | Fields | Effect |
|---|---|---|
| `create` | `title`; `folder?` | Makes a list, held by the sending connection. A live list with the title is refused. |
| `add` | `text`; `note?`; `section_id?` or `after_id?` | Adds an item at the end of that section, or right after that row; with neither, at the end of the list's first group. |
| `check`, `uncheck` | `row_id` | Marks the item done or not done. |
| `edit` | `row_id`; `text?`, `note?` (one at least) | Changes the item's words; `note: ""` clears its note. |
| `move` | `row_id`; `section_id?` or `after_id?`; `to_list_id?` (one at least) | Moves the item within the list, or to another list, placed as an add is. |
| `section` | `text`; `after_id?` | Adds a section heading after that row, which must end its section, or at the end. |
| `remove` | `row_id` | Removes the row; it stays in Recently removed for 30 days. A section must be empty. |
| `folder` | `folder` | Puts the list in that folder; `""` takes it out of its folder. |
| `rename` | `text` | Renames the list. |
| `remove_list` | — | Removes the list; it can be restored for 30 days. |
| `clear_done` | — | Removes every done item; each stays in Recently removed. |
| `restore` | `row_id?`; `title?` | With `row_id`, brings that removed row back at its place. Without it, brings the removed list back, under `title` when given, else under its own; a live list holding that title refuses it ("Another list is named "…" now, so this one cannot come back under that name; restore it with a new title, or rename the other list first."). |

## Trips

The owner's trips (M89) live in the engine's store beside the lists, and the
model, a scheduled job and the Mac change them through one transaction.
Version 8 brings them to this socket as the lists' family again, under the
lists' rules: the Mac reads the index and whole trips, changes them by row
id, asks for a trip's shared form, and draws every change as it commits,
whoever made it.

- **Who.** Trip events go only to connections on version 8 the daemon placed
  as the owner's (see *Transport*). A pull, an edit or a share from any other
  connection is refused with `error: request_failed`, `message` "Only the
  owner's own Fermix app can read or change the owner's trips.", and reads or
  changes nothing.
- **The index** (`trips_pull`, answered `trips`). Every live trip in picker
  order, each `{trip_id, title, days, stops, rev, starts_on?, ends_on?,
  past?}`: `days` and `stops` count its rows, `rev` moves with every change
  to it, `starts_on` and `ends_on`, its first and last days' dates, are there
  only when it has a start, and `past` is there, `true`, only on a trip that
  is over. Picker order is the engine's, and a client draws it as sent: a
  trip happening now first; then the trips to come, by first day, soonest
  first; then the trips with no dates, newest made first; then the trips that
  are over, most recently ended first; a tie goes to the trip made first. A
  trip is happening now from its first day through its last, and over once
  its last day has ended, each judged against today in the trip's own time
  zone, or in the home's when it names none; a trip with no dates is never
  either. A past trip stays until it is removed, and opens and changes as any
  other. Once a connection has pulled the index it is sent the index again,
  whole, after any change to any trip, and within minutes of a local midnight
  that starts or ends a trip, when the date alone moves the order or a trip's
  `past` (a Mac that slept through the midnight sends it within minutes of
  waking). It may also be sent once unchanged after the engine restarts the
  part of it that watches the date; a client draws it as any push.
- **A trip** (`trip_pull`, answered `trip`). `trip` is `{trip_id, title, rev,
  starts_on?, timezone?, rows[]}`, the rows in order: each day, then its
  stops. A day is `{row_id, kind: "day", text?, date?, timezone?, town?}`:
  `text` only when it is named, `date` only when the trip has a start (the
  start plus its place among the days, so no client adds days to a date),
  `timezone` only when it names its own, and `town` only once the near in
  force for it is found. That near is the day's own, else the trip's, and
  `town` is on every day it is in force, placed stops or not: `{name,
  latitude, longitude, radius_meters}`, where `name` is the geocoder's own
  words for what it found (its place or locality, then its administrative
  area, then its country, a part equal to the one before it dropped), never
  the near's words, so a misread shows; `latitude` and `longitude` are the
  found place's own point;
  and `radius_meters` is the geocoder's own region about it, a whole number
  from 1, a scale, never a search's bounds. It is absent with no near in
  force, with a near not looked up yet or one the search found no town by,
  and on a day whose own near has no town, which never borrows the trip's;
  a stop and a removed row never carry one. No client geocodes. A stop is `{row_id, kind: "stop",
  text, time?, duration?, fixed?, note?, place?, leg_m?}`: `time` is `HH:MM`,
  the wall clock where the stop is, `duration` its minutes, `fixed` present
  only when true (a booking, a timed ticket), and `place` the record a
  lookup or a device made (`tripPlace`: `name` and `location` always,
  `address`, `apple_place_id`, `source_url`, `canonical_url` and `categories`
  where given). `leg_m` is the straight line in metres from the placed stop
  before it in its day, passing over any unplaced stop between; the day's
  first placed stop and an unplaced stop have none. A client builds every
  Maps address from the record and opens no link a row carries. With
  `removed: true` the trip also carries `removed[]`, the days and stops
  removed in the last 30 days, newest first, each with its `removed_at` and
  no `date` or `leg_m`; a day and the stops removed with it share one
  `removed_at`. A trip itself removed and not yet swept still answers, with
  `removed_at`, so it can be restored. A trip that is gone is `error:
  request_failed` ("No trip has that id; it may have been removed more than
  30 days ago."). Times are RFC 3339 UTC with microseconds.
- **Holding.** A connection holds each trip it pulled, and the trip a
  `create` from it made, at most 16, apart from the lists it holds: pulling
  another lets the one it pulled longest ago go, and nothing more of that
  trip is sent to it until it pulls it again. A trip is held with or without
  its removed rows, as its last pull asked. A trip swept while held is let
  go.
- **Pushes.** After every committed change to a trip, by the model, a job or
  any device, every connection that holds it is sent `trip`, the whole trip
  again, and every connection that pulled the index `trips`, at most once per
  100 ms per connection, in a window of the trips' own: a burst of changes is
  one push of each trip carrying the rev it ended on, then the index. Every
  push is whole state, never a delta; a client drops one whose `rev` is below
  the one it shows. A connection that never pulled is sent nothing. An op
  that can grow a trip (`create`, `add`, `edit`, `day`, `rename`, `dates`)
  is refused when the trip's whole `trip` object, with the `removed[]` a pull
  with `removed: true` carries and the widest town on every day, would pass
  768 KiB; a removed row counts for the 30 days it is kept, and a town found
  later is inside what was reserved for it. `remove`, `move`, `restore` and `remove_trip` are
  never refused for size, so a trip at the bound can always shrink: what they
  add (a row's `removed_at`, a stop's `leg_m`) is under 70 KB for a trip of
  1,000 rows, so every push stays inside a client's 1 MiB line.
- **An edit** (`trip_edit`). One `op`, applied in the same transaction as the
  model's edits, its rows recorded as made from the Mac, or from the phone
  over a phone's list channel (`made_via: "phone"`). `trip_id` names the
  trip for every op but `create`. It is answered `accepted` (`duplicate:
  false`) once applied, and its change reaches every holder as a push, the
  sender too. An edit sent again with a `client_msg_id` already applied (kept
  30 days) is answered `accepted` with `duplicate: true`, changes nothing,
  and the sender, when it holds the trip, is sent it again. `made` on the
  next push of a trip maps the `client_msg_id` of each `create`, `add` or new
  `day` a device sent since the last one to what it made: a `create`'s
  `trip_id`, an `add`'s or a new day's `row_id`. A client matches the ids it
  sent and ignores the rest. A `client_msg_id` names one edit of any kind, a
  list's or a trip's: a client mints a new one for every edit it sends, and
  a trip's edit whose id a list's edit already used is refused ("That
  client_msg_id already named another edit, so nothing changed; send each
  edit with an id of its own.") and changes nothing. There is no rev on an edit: a row another edit removed
  refuses the op with its sentence, and the client pulls the trip again.
- **A share** (`trip_share`, answered `trip_shared`). The trip in its one
  shared form, which the engine writes and a client hands to the pasteboard
  or the share sheet as it is: plain text, the title and dates, each day by
  its date (or its number) and name, a line a stop with its time and words,
  and on every placed stop a link to it in Apple Maps; no notes and no fixed
  mark. `rev` is the trip's when it was written. A share changes nothing; a
  removed trip has none, and is refused as one that is gone.
- **Refusals.** An op the engine cannot take changes nothing and is answered
  `error: request_failed` with the engine's sentence as `message` and the
  edit's `client_msg_id`, as a refused share is with the share's; the
  connection stays open. A client shows the sentence and pulls the trip
  again. A `row_id` the trip no longer has is "That row is not in this trip
  any more; pull the trip again."
- **Bounds.** A title is at most 80 characters, a day's name 80, a stop's
  text 200 and a note 1,000, each one line, trimmed (a note may hold line
  breaks); a duration is 1 to 1,440 minutes. The owner keeps at most 30
  trips and a trip holds at most 1,000 days and stops together. Ids are the
  engine's: `tr_` and ten lowercase letters or digits for a trip, `ti_` for a
  day or a stop, stable for the row's life.
- **The reply.** A turn this connection carries after it pulled the trips
  index is told the app draws trips, so the reply says in a sentence or two
  what changed and leaves the days to the trip drawn under it (the reply's
  `trips` block, see *Blocks under a reply*). A turn from a connection that
  never pulled the index writes the days that changed out as text.
- **A phone's list channel.** A paired phone reads, changes and shares the
  trips over the companion connection that carries its lists (the mobile
  protocol's *Trips on a phone*), placed as the owner's, the pairing being
  the proof. Its `hello_ack` says `caps.trips: true` when the daemon serves
  them there, and a phone that wants them says hello on the channel at
  version 8: the channel then takes `trips_pull`, `trip_pull`, `trip_edit`
  and `trip_share` and is sent `trips`, `trip`, `trip_shared`, `accepted` and
  `error`, beside the lists' events. A channel on version 7 is refused each
  as `error: unknown_event` and closes. Holding, pushes, edits, shares,
  refusals and bounds are as above; its edits are made via the phone
  (`made_via: "phone"`), and a phone turn after its pull of the trips index
  is told the app draws trips, as a Mac turn is, when the phone's own
  session sends the `trips` block (mobile protocol 3).

The ops, the model's by row id, with `restore`:

| `op` | Fields | Effect |
|---|---|---|
| `create` | `title` | Makes a trip of one day, with no start, held by the sending connection. A live trip with the title, compared without case and however its accents are written (a title is kept in Unicode NFC), is refused. |
| `add` | `text`; `day_id` or `after_id`; `time?`, `duration?`, `fixed?`, `note?`, `place?` | Adds a stop at the end of that day, or right after that row: after a day's own row, it is that day's first stop. |
| `edit` | `row_id`; `text?`, `time?`, `duration?`, `fixed?`, `note?`, `place?` or `unplace?` (one at least) | Changes the stop; `time: ""`, `note: ""` or `duration: 0` clears it, and `unplace: true` takes its place away. |
| `move` | `row_id`; `day_id?` or `after_id?` | Moves a stop to the end of that day, or right after that row (one of the two), first in a day when the row is that day's own. A day's `row_id` moves the day with its stops before `day_id`'s day, after `after_id`'s day, or first with neither; every day's date follows its new place. |
| `day` | `row_id?`; `text?`, `after_id?` | With `row_id`, names that day (`text: ""` takes its name away). Without it, adds a day after `after_id`'s day, or at the end. |
| `remove` | `row_id` | Removes the stop, or the day with its stops; each stays in Recently removed for 30 days. A trip keeps at least one day. |
| `restore` | `row_id?`; `title?` | With `row_id`, brings that removed row back at its place, a day with the stops removed with it. Without it, brings the removed trip back, under `title` when given, else under its own; a live trip holding that title refuses it ("Another trip is named "…" now, so this one cannot come back under that name; restore it with a new title, or rename the other trip first."). |
| `rename` | `text` | Renames the trip. |
| `dates` | `starts_on` | Sets the first day's date, `YYYY-MM-DD`, or `""` for none; every day's date follows. |
| `remove_trip` | — | Removes the trip; it can be restored for 30 days. |

## Dictation

Version 9. The owner speaks, and the words fill the message box as they do.
The client captures the sound, decides when it is over and holds the text;
the daemon has the provider's key and turns the sound into words. What is
dictated is a draft: nothing is stored, nothing starts a turn, and the owner
sends the message like any other.

```
companion -> daemon:  dictation_start  { dictation_id: "d1" }
daemon -> companion:  dictation_started { dictation_id: "d1", provider: "OpenAI" }
companion -> daemon:  dictation_audio  { dictation_id: "d1", audio }     (again and again)
daemon -> companion:  dictation_text   { dictation_id: "d1", text: "Tell Anna" }
daemon -> companion:  dictation_text   { dictation_id: "d1", text: "Tell Anna I'm late" }
companion -> daemon:  dictation_finish { dictation_id: "d1" }
daemon -> companion:  dictation_text   { dictation_id: "d1", text: "Tell Anna I'm late." }
daemon -> companion:  dictation_ended  { dictation_id: "d1", reason: "done" }
```

- **Starting.** `dictation_started` says the provider chosen for dictation is
  set up, not that it has answered: the daemon connects to it after that, and
  holds the sound that arrives meanwhile. So a client records from the click
  and sends as it goes.
- **Before the click.** Version 10. `dictation_prepare` says a dictation may be
  near, as when the app comes to the front, and the daemon connects to the
  provider then; the next `dictation_start` on this connection takes what it
  finds open, or still being opened, and its words come sooner by the time
  that takes. Nothing else about the dictation differs: its silence, its ten
  minutes and its events are the same, and count from the start. Until the
  start no sound goes to the provider and none is asked of the client; all it
  is sent is what the connection is for.
  - Only OpenAI's connection can wait. With another provider chosen, or no key,
    a `dictation_prepare` does nothing, and the start connects as it always
    did.
  - The daemon keeps the connection for five minutes after the last
    `dictation_prepare`, so a client that still wants it says so again before
    that, every four minutes or so. It lets it go at `dictation_release`, when
    the client's own connection ends, and at 45 minutes of age.
  - It opens one again only at the next `dictation_prepare`, whatever ended the
    last: too old, lost, or used by a dictation. So a client sends it again
    after `dictation_ended`; one sent while a dictation runs is ignored.
  - A connection is taken only if it was opened with the provider, address and
    key now chosen, and answered within the last 20 seconds by the clock on the
    wall, so none is taken that a sleeping computer lost. Otherwise the start
    connects afresh, and the client need not know. So does one that took a
    connection still being opened, if it then cannot be: once, with the sound
    held meanwhile. A dictation is never worse off for a `dictation_prepare`.
  - So a choice or a key that changes is noticed at the next
    `dictation_prepare` or at the start, not at the moment it changes: the
    connection made with the old one may stand until then, with no sound sent
    on it.
  - There is at most one on each client connection, and nothing says whether it
    is there: a `dictation_prepare` that fails is the daemon's to log, and what
    is wrong is said by the dictation, if one starts.
- **The choice.** It is **Dictate with** in the Dictation section of Voice
  settings: a provider of dictation's own, or the same as Voice notes, which
  is what it is until somebody chooses. A provider's key is asked for in the
  section of the one that uses it.
- **Words.** `dictation_text` is always the whole text, so a client replaces
  what the last one gave and never adds to it. Words not settled yet are in
  it and may change with the next. It can be empty: a guess the provider took
  back. A client that reads slowly may be sent fewer of them, never an older
  one after a newer.
- **When the owner goes quiet.** The client decides, and sends
  `dictation_finish`; the numbers here are advice, and the daemon holds nobody
  to them. The microphone tells first: end after three quiet seconds, or after
  eight when nobody has spoken yet. The words come later than the voice, so a
  client that has only them to go by, or whose microphone never goes quiet in
  a noisy place, ends the dictation when `dictation_text` has not changed for
  5 seconds, or when no word has come within 8. A client may use both. A guess
  that comes again unchanged is no change. Five seconds without a new word
  allow about the pause three quiet ones do: measured with OpenAI and SpaceXAI,
  on an engine on the same machine, the text stood still for 1.3 seconds at
  most in speech without a pause, and for up to 1.6 seconds longer than a
  pause itself. Deepgram and a phone's link are not measured. Other people
  talking, or a television, keep a client that goes by the words listening, so
  its stop button always works. Whichever ends it, the last words still follow
  the finish, those said while the provider was still being connected among
  them.
- **Waiting for the last words.** On an ordinary connection they follow the
  finish within a second or two. On one slower than speech they take as long as
  the sound still needs to reach the provider, and the daemon waits while
  anything moves. When nothing has for ten seconds, or two minutes after the
  finish whatever moves, it gives up and `dictation_ended` says
  `provider_unreachable`. Both count from when the provider was connected if
  that is later, which is twenty-five seconds more at most, or fifty when a
  connection begun before the click could not be made and the dictation makes
  its own. A client lets the owner stop waiting (`dictation_cancel`; the text it
  has stands), and gives up by itself no sooner than the daemon does.
- **The end.** `dictation_ended` is always the last event of a dictation, and
  text already sent stands after any end:

  | `reason` | When | `action` |
  |---|---|---|
  | `done` | After `dictation_finish`, once the last words are in. The only end with no `message`. | |
  | `not_configured` | No provider is chosen, or the one chosen has no key; or speech on the computer the engine runs on is chosen and is still being installed there, or has no build for it. Nothing was connected. | `voice_settings` |
  | `not_live` | The provider voice notes use, which dictation follows, cannot write words as they are spoken. No shipped provider is such now. | `voice_settings` |
  | `provider_refused` | The provider did not accept the key, or its account is out of credit, at its spending limit, or may not use the model. | `voice_settings` |
  | `provider_unreachable` | The provider could not be reached, or the connection to it was lost, or it stopped taking the sound, of which the daemon holds 30 seconds at most. | |
  | `limit` | Ten minutes of sound, whose last words are still sent first; or the text would pass 24,576 bytes, and the last text that fitted stands. | |
  | `busy` | A `dictation_start` while another runs on this connection. That other one goes on. | |
  | `interrupted` | 15 seconds with no sound and no `dictation_finish`. | |
  | `failed` | Anything else: the provider ended it, or this engine is not the primary. | |

- **Crossing.** An event for a `dictation_id` that is not running is ignored,
  since it may have crossed that dictation's end. So is a second
  `dictation_start` of the one that is running. `dictation_cancel` is never
  answered, and another dictation may start at once. An id is not kept after
  its dictation, so a client makes a new one each time.
- **The connection.** A dictation is its connection's: at most one at a time
  on each, and it ends when the connection does. It needs nothing of the chat
  but the hello, so a client may open a second connection for dictation alone
  (it counts toward the 4). On the chat's own connection the chat never
  waits for the provider, which is dealt with apart from the connection. The
  connection passes the sound on and the words back in turn with the chat's
  own lines, so either can wait for a long page to be written.
- **A phone's list channel.** A paired phone dictates over the companion
  connection that carries its lists (the mobile protocol's *Dictation on a
  phone*), placed as the owner's, the pairing being the proof. Its `hello_ack`
  says `caps.dictation: true` when the daemon takes it there. What is said here
  holds on it but for the two things that section names: a phone that reads
  slowly is sent every text, and it has no second connection.
- **Another provider.** When the one chosen has no key or cannot dictate, and
  another has a key the daemon could dictate with, the `message` names that
  one. It is an offer: the daemon never switches.
- **The provider.** OpenAI writes with `gpt-live-transcribe` whatever model
  voice notes use; SpaceXAI and Deepgram with the models they have. Voice
  notes and meetings are not affected.
- **Private.** No sound, no word and nothing the provider said about either is
  in a log or a trace.
- **After a move** the dictation is the primary's, like the rest of the chat:
  its key, its settings, its provider.

## Errors

| `reason` | Context | Connection |
|---|---|---|
| `invalid_json`, `invalid_event`, `missing_type` | — | closed |
| `unknown_event` | `event` | closed |
| `missing_field`, `invalid_field` | `field` | closed |
| `attachments_unsupported` | — | closed (a `msg` that names a file on version 6, or from a connection not placed as the owner's) |
| `line_too_large` | — | closed |
| `handshake_required`, `unexpected_client_hello` | — | closed |
| `missing_protocol_version`, `invalid_protocol_version` | — | closed |
| `unsupported_protocol_version` | `direction`, `client_version`, `min_version`, `max_version` | closed |
| `stale_primary`, `primary_epoch_unavailable` | `message` | closed |
| `max_clients_reached` | — | closed |
| `unidentified_client` | `message` | closed |
| `unattended_client` | `message` | closed |
| `primary_unreachable` | `message` | closed |
| `desktop_revoked` | `message` | closed |
| `client_message_conflict` | `client_msg_id` | open |
| `unsupported_profile` | `client_msg_id?` | open |
| `request_backlog_full` | — | open |
| `request_failed` | `message` (at most 512 bytes), `client_msg_id?`, `ref?`, `attach_id?` | open |

`unknown_event` also refuses an event newer than the version the connection's
`client_hello` declared. `unattended_client`, `primary_unreachable` and
`desktop_revoked` come only from a desktop whose home is on a server (see
*After a move: the desktop's tunnel*), and `primary_unreachable` also from an
engine that has no home to serve and no server yet (see *An engine with no home
to serve*). `ref` is set only on the `request_failed` that answers
a `media_fetch`, and `attach_id` only on an error that answers an
`attach_file`, whose `message` is the daemon's sentence (see *Attachments*); a
`msg` naming a file the daemon no longer holds fails with its sentence and the
message's `client_msg_id`. A refused `proposal_answer` is a `request_failed` whose
`message` is the daemon's sentence, with the answer's `client_msg_id`. So is
a refused `checklist_edit`, with the edit's `client_msg_id`; a refused
`checklists_pull` or `checklist_pull` carries none. So are a refused
`trip_edit` and a refused `trip_share` (version 8), each with its
`client_msg_id`; a refused `trips_pull` or `trip_pull` carries none.

## Chat sequence

```
companion -> daemon:  client_hello { protocol_version: 7 }
daemon -> companion:  server_hello { min_version: 6, max_version: 7, commands: [...], attachments: { dir, max_bytes } }
daemon -> companion:  home_status_changed {}                                (Always On is not off)
                      (the app reads management home.status)
companion -> daemon:  history_pull { profile_id: "main", after_seq: 12, limit: 200 }
daemon -> companion:  history_page { messages: [...], next_after_seq: 12, history_head_seq: 12 }
companion -> daemon:  msg { client_msg_id: "mac-1", profile_id: "main", text, attach_ids: [] }
daemon -> companion:  accepted { client_msg_id: "mac-1", duplicate: false }
daemon -> companion:  row { server_seq: 13, role: "user", text, ts, media_refs: [], client_msg_id: "mac-1" }
daemon -> companion:  turn_started { turn_id: "turn-mac-1", in_reply_to: "mac-1" }
daemon -> companion:  reasoning { turn_id, text: "**Checking today's calendar**\n\n…" }
daemon -> companion:  tool_event { turn_id, tool, phase: "start", activity: "Checking your reminders and events" } / { phase: "stop" }
daemon -> companion:  text_delta { turn_id, text } …
daemon -> companion:  text_done { turn_id, server_seq: 14, text, ts }
companion -> daemon:  read_state { profile_id: "main", read_up_to_seq: 14 }
daemon -> companion:  read_state { profile_id: "main", read_up_to_seq: 14 }
                      (reconnect; the outbox resends "mac-1")
companion -> daemon:  msg { client_msg_id: "mac-1", … }
daemon -> companion:  accepted { client_msg_id: "mac-1", duplicate: true, server_seq: 14 }
```

A picture the owner attaches, on version 7:

```
                      (the app writes ~/.fermix/companion/inbox/mac-att-7f3a9c, mode 0600)
companion -> daemon:  attach_file { attach_id: "mac-att-7f3a9c", kind: "image", mime: "image/jpeg", size_bytes: 183204, sha256: "<64 hex>", name: "IMG_0412.jpg" }
daemon -> companion:  attach_status { attach_id: "mac-att-7f3a9c", status: "present" }       (the inbox file is gone)
companion -> daemon:  msg { client_msg_id: "mac-40", profile_id: "main", text: "What is in this picture?", attach_ids: ["mac-att-7f3a9c"] }
daemon -> companion:  accepted { client_msg_id: "mac-40", duplicate: false }
daemon -> companion:  row { server_seq: 30, role: "user", text, ts, kind: "media", client_msg_id: "mac-40",
                            media_refs: [{ ref: "<64 hex>", kind: "image", mime: "image/jpeg", size_bytes: 183204, filename: "IMG_0412.jpg" }] }
daemon -> companion:  turn_started { turn_id: "turn-mac-40", in_reply_to: "mac-40" } …
```

A phone's voice note, on version 3:

```
daemon -> companion:  row { server_seq: 21, role: "user", text: "", ts, kind: "media",
                            media_refs: [{ ref: "<64 hex>", kind: "audio", mime: "audio/ogg", size_bytes: 48213, sha256: "<same>" }] }
daemon -> companion:  row_updated { profile_id: "main", server_seq: 21 }        (the transcript was stored)
companion -> daemon:  history_pull { profile_id: "main", after_seq: 20, limit: 1 }
daemon -> companion:  history_page { messages: [{ server_seq: 21, content: "Pick up milk", ... }], ... }
companion -> daemon:  media_fetch { profile_id: "main", ref: "<64 hex>" }          (the person pressed play)
daemon -> companion:  media_path { ref, path: "/Users/me/.fermix/companion/media/<ref>.ogg", kind: "audio", mime: "audio/ogg", size_bytes: 48213, sha256: "<same>" }
companion -> daemon:  media_release { profile_id: "main", ref: "<64 hex>" }        (the player let it go)
```

A follow-up's card, on version 5:

```
daemon -> companion:  proposal { profile_id: "main", proposal: { proposal_id: "cft_…", state: "waiting", task, watcher: "codex-limits", summary, outside: { reason, cue }, follow_up: { asks: "run", name: "Codex review", instructions, tools: ["coding_run"], reports_to }, … } }
companion -> daemon:  proposal_answer { client_msg_id: "mac-12", profile_id: "main", proposal_id: "cft_…", decision: "confirm" }
daemon -> companion:  accepted { client_msg_id: "mac-12", duplicate: false }
daemon -> companion:  proposal_resolved { profile_id: "main", proposal_id: "cft_…", state: "confirmed", sentence: "Confirmed; the follow-up is starting." }
```

A proposal, on version 4:

```
daemon -> companion:  proposal { profile_id: "main", proposal: { proposal_id: "cpr_…", state: "waiting", tool: "github_create_issue", summary, outside: { args_text, cue }, … } }
companion -> daemon:  proposal_answer { client_msg_id: "mac-10", profile_id: "main", proposal_id: "cpr_…", decision: "confirm" }
daemon -> companion:  accepted { client_msg_id: "mac-10", duplicate: false }
daemon -> companion:  proposal_resolved { profile_id: "main", proposal_id: "cpr_…", state: "confirmed", result_status: "ok", sentence: "Confirmed. github_create_issue ran.", result_text: "{\"number\":42}" }
```

## First-party Code scope

Both apps use the same companion 8 scope and Code revision 2, negotiated
separately from the chat and list vocabularies. On the normal desktop
`client_hello` offer `caps.coding.version = 2` and optionally
`caps.coding.notices_v = 1`, `caps.coding.agents_v = 1` (*The harnesses an
app is told of*), `caps.coding.usage_v = 1` and `caps.coding.fast_v = 1`
(*Agent choices and login*), `caps.coding.compact_v = 1` (*Compress a
session*), `caps.coding.commands_v = 1` (*Commands and skills*),
`caps.coding.reason_v = 1` (*A plan, and a no that says why*),
`caps.coding.stop_step_v = 1` (*Stop what one step left running*),
`caps.coding.folders_v = 1` (*More folders*), `caps.coding.rewind_v = 1`
(*Go back to an earlier message*), `caps.coding.goal_v = 1` (*A goal*), and
`caps.coding.runs_v = 1` (*Sessions that a chat or a job started*). A
primary that can serve Code echoes the supported selection on `server_hello`. A
phone offers the same capability
on the paired mobile 3 hello and reads its `hello_ack`. Omission means
the client keeps its existing channels and sends no Code operations.
This exchange starts no scan or provider. Open a separate Code stream
on the same authenticated connection. See `coding.schema.json` and
`fixtures/coding_requests.jsonl`. Each request names one advertised
execution computer and binding revision. The connection supplies the owner,
profile, origin and device identity. Apps send opaque folder handles.
They cannot select an arbitrary path or vendor command.

A new task uses revision zero. Continuing a task keeps its original
provider. Retrying an identical request that carries `action_window` and
`expected_rev` retrieves the recorded receipt, which keeps only these of the
first reply's fields: `upload_id`, `login_id`, `callback`, `received`,
`cancelled`, `executor_id`,
`revision`, `task_id`, `thread_id`, `turn_id`, `status`, `accepted`,
`folder_id`, `approved`, `armed`, `forgotten`, `notice_id`, `presented`,
`project_id`, `spec_digest`, `decision_id`, `source_revision`, `spec_id`,
`pinned`, `archived`, `backend` and `processing`.
Any other is missing, one the reply's schema requires included, such as a
grant's `name`. `coding_continue`,
`coding_read`, `coding_presented` and `coding_rule_preview` run again and
answer in full, as a request without both fields does, and a repeated
`coding_dictation_finish` is refused `already_consumed`.
Reuse with different input is a conflict. On an uncertain reply the app
queries the original ID. Closing the scope detaches the reader.

Begin a fresh stream with `client_hello`, `protocol_version = 8`,
`scope = "code"` and `coding_v = 2`, which every Code request and frame on
the stream repeats; no other revision is served. The home adds frame types while
`coding_v` stays `2`, so an app skips a Code frame whose `type` it does not know
and keeps the connection. A successful `coding_hello` carries
the primary epoch, an expiring action window, the default agent and the
targets. Only a home on Always On includes `always_on_executor_id`.
It also carries `unavailable`, each computer Code cannot reach now with its
`reason`, the saved `preference`, `dictation` and `coding_v`; `default_agent`
is null when no default agent is set, and when the one that is set is a harness
this app is not told of. Its shape is `coding_hello` in `coding.schema.json`.
A desktop app finds the computer it runs on as the target that says
`this_computer: true`. No other target has the field, and a phone gets none.
An `unavailable` entry is a computer that is still there. Match it with one
held by `executor_id`, which the entry has once the home heard an offer of
Code from that computer, and by `name` only where it has none. It is the same
computer under a new `name`; a new `binding_revision` in `targets` still ends
what was open. Keep its drafts, rows, cursors and open session through every
`reason`, ask nothing of it meanwhile, and open its sessions again once
`targets` names it. Only a computer in neither list is gone.
A computer `targets` names is reached, whatever an entry here says of it, and
no entry carries the `executor_id` of one.
`executor_unavailable` comes at each reconnect, before the computer said what
it offers, and while the home continues it for a desktop app
(`coding_continue`), and passes, or stays while that computer cannot read its own store
of Code. `ambiguous_binding`, two computers under one executor
or a store of the home that did not answer, can pass. `link_denied` (coding
agents are switched off there), `update_required` (its Fermix is too old) and
`unsupported` (it offers no Code, or Code of another `coding_v`: one of the two
needs an update) last until someone changes that.
`computers_unavailable` is one entry with neither `name` nor `online`: the home
could not read its list of linked computers, so that frame names none of them
and says nothing of any. Any other reason names a store the home or that
computer could not read.
A request to such a computer answers that same `reason`, or
`executor_unavailable` where there is no one reason to give: it was offered
again meanwhile, two computers go by that `executor_id`, or the home has yet to
hear one computer's. So does a read whose answer comes just as its computer
drops out; a request that does work answers `outcome_unknown` then, since it
may have run. None of these says anything of access. Nor does `wrong_executor`, for an `executor_id` that is no
computer's of this home. A request to a computer the home is continuing answers
`continue_required`, as to any that this device may not use yet.
The client suggests that target for an unbound draft only when ready.
An explicit choice, a project destination or a saved preference wins.
Never retarget work automatically.

What Code can reach changes while an app is connected. Each change comes as
one `coding_targets` frame, which carries `targets` and `unavailable` as the
hello does and replaces both: a computer that came or went, its name, its
binding, whether this device may use Code there (`continued`, so an app's
own first `coding_continue`, or the home's for it, brings one too), or its `projects_rev`. No frame
comes while nothing changed. What was open on a linked computer ended with its
link, and a request that was running there is answered as for any computer
that cannot be reached: once the computer is online again, open its sessions
again. A frame that repeats the last one says that a linked computer went
and came back between the two: open again what is open on linked computers.

Use `coding_continue` after the first-use disclosure for that computer.
It authorizes discovery for this pairing, separately from any folder
approval. A desktop app is not asked about a linked computer: one is in reach
only while its own **Coding harnesses** switch is on, which the owner turned on
there, so the home continues it for that app by itself as the app connects or
the computer comes in reach. Until that ends, within seconds as a rule, the
computer is in `unavailable` with `executor_unavailable`, in the hello too. As
it ends, a `coding_targets` frame has it as a target. Where the computer did not
answer, or another app of the same device holds it, its `continued` is false and
the app's own Continue is there. Either way the alerts of that
computer's sessions start for that app with it. A phone is still asked once for
each computer, and every app once for the home's own.

The reply (`coding_continue_result`) carries `continued: true`,
the computer's `executor_id`, its `total_memory_bytes` and
`code_session_limit` or, when its memory cannot be read,
`code_capacity_error`, and each agent as the computer checked it:
`vendor`, `state` (one of `coding_agent_state`), `ready`, `recovery` and
`checked_at` in Unix seconds, with, when known, `version`, and once signed
in `billing` and, when known, `account_label` and `expires_at`. One whose CLI
refused to run can have a `vendor_message`, and one signed in with a plan has
its `usage`, for an app that draws it (*Agent choices and login*).
`recovery` says how an account is signed in on that computer, from the app
(`device_code`) or there (`host`), and never that it has to be: a `ready`
agent carries it too. Offer a sign-in by `state`: for `missing_login`,
`signed_out`, `expired` and `expiring`. `coding_hello` and `coding_targets`
only read whether a login is there, so on `login_found` nobody has asked the
provider yet, and on `unverified` nobody can tell: offer `coding_check`.

`coding_list` returns the rows asked for, 50 unless `limit` says fewer, and
an opaque cursor. Only rows too long for one Code line end a page early:
page while `next_cursor` is there, never by a count.
The `filter` `active` lists each session whose `activity` is not `idle`:
one only open in another app is not among them.
Give `automated` as `false` to leave out the sessions a program started, as
`claude -p`, the SDK and `codex exec` do, and those a scheduled job of the
home's started, and as `true` to get only those;
without it every session comes. Every row says which it is in its own
`automated`, so a changed row finds its place with no read, and one without
the field is `false`. A session stops being one once the owner takes it up
(they send something in it from Fermix, pin it or rename it) and is none
while a request in it waits for them. A job's is taken up by a message that
starts a turn, not by words that join the job's own, and also by a turn that
somebody runs in it in another app. A session that a chat started is never
one: its owner asked for it. Take the row's word and work it out
from nothing else.
Keep the filters while paging. A page's `next_cursor` names its last
row's place in the list's order, not a revision, so paging goes on while
sessions change: a row that moved since comes in the changes from the
first page's `change_cursor`, and a row that comes twice keeps its higher
revision. Both cursors hold over a reconnect of this device and a restart
of the engine. On `stale_page`, which a cursor from another list or filter
gets, restart the list.
`coding_changed` invalidates the named executor. Open a row with
`history: true`, which answers its newest page of history with it, and
fetch older pages with `coding_history`. A restricted row requires its folder's
current revision on `coding_grant`. A terminal-owned session is watch-only.
A malformed frame closes the stream. An operation error carries the
original `request_id`. Limit each stream to eight outstanding calls: a
ninth answers `busy`.
The example exchange in `fixtures/coding_session.jsonl` uses fictitious
identifiers. An app can receive changes between any two replies. Every frame
in the `fixtures/coding_*.jsonl` exchanges, every reply among them, holds to
the schema `coding.schema.json` gives its kind.

For an existing session, show the access question in the selected session.
Rows in `coding_list`, `coding_changes` and `coding_rows`, granted or not, and
the `coding_open` reply include `folder_name`, the final component of the
working directory on the executor, whenever that name is safe to show; a row
offering `grant` always has it. It can differ from the project name. Where no
`project_label` applies, show it as the session's place rather than the agent.
Show it with the computer and session title in the access question. Never
infer a folder from a title, browse for it, or send its name as authority.
If the name is missing or unsafe, withhold the inline action.

Explain that access covers Code sessions in this folder and every folder
inside it, on that computer for this owner and home, until revoked. A row
or `coding_folders` entry such a grant covers is already approved, including
one found later. Removing a grant takes back every folder no other grant
still covers. `coding_ungrant` on a folder covered by a grant on a folder
around it answers `access_inherited`: remove access on that folder instead. Only explicit confirmation sends
`coding_grant` with that row's `folder_id` and `folder_revision` as
`expected_rev`. The executor rechecks the directory and revision. Only
after a matching approved reply with the next revision may the app open
the still-selected task on the same binding. Open it at once: the grant ends
the list's cursors, and no changed row tells of it (*List changes*). Never
replay an uncertain
grant, create a new task or send a turn. A stale grant requires fresh
metadata and a new decision. In both `coding_grant` and `coding_destination`
replies (`coding_grant_result`), `approved` is true, `folder_id` and
`folder_revision` name the folder as approved, `project_id` is its project,
null outside a Git checkout, and `name` identifies the approved working
folder. When it sits below the checkout root, `worktree_name` supplies the
suggested project label.
The project label never identifies the scope of an approval.

A linked computer can reconnect before its current permissions arrive.
On `executor_unavailable`, preserve the draft and any outstanding receipt.
After the computer advertises Code again, check `coding_status` with the
original request ID of a start or a Stop, the only requests it knows the
outcome of. For an approval that arrived it answers `not_found`: read a fresh
view to see whether it took.
Its `status` is the turn's outcome once it ends; before that it is
`reserved`, `dispatching`, `running`, `needs_input` or `stopping`, and a
Stop the home has yet to deliver reads `stop_pending`.
Never resend a start or approval automatically.

List and open rows identify the execution `folder_id` and `folder_revision`,
task `revision`, `project_id`, `project_label` and `project_revision`,
`agent`, `holder`, `activity`, `observed_at`, `updated_at`,
`selected_model`, `effective_model`, `active_turn_id`, `active_agent`,
`needs_input`, `last_result`, `unread_count` and `children`. The home
attaches the current project label and unread count.
List and open rows, and the rows of `coding_rows`, carry `git`, the
session folder's Git state as the computer that runs the session last read
it: `branch` (null when HEAD is detached), `commit` (HEAD's short id, null
before the first commit), `changed` (the number of files
`coding_changed_files` lists, null when it lists none: before the first
commit, past its limits or on its fault) and `worktree` (a linked
worktree's folder name, as `worktree_name` gives it, null in the main
one). `git` is null for a folder outside Git and until the computer first
reads it. The computer reads it once a turn Fermix runs has ended and that
end is announced, when `coding_open` asks and on each
`coding_changed_files` read, and only in a folder the owner approved; work
another app does there shows at the next of those. Neither a list nor an
open waits for Git: both show the value the computer kept, and the read an
open asks for arrives later as a row change. A computer reads one
session's folder once at a time, also while Fermix runs a turn there, and
every request made while a read runs shares the next one. A changed value
reaches `coding_rows` and `coding_changes` as a row change. Show it as
`fix/x · 2 changed`.
`git` also has `repository` where the folder's repository belongs to a
GitHub project: that project's host and path, such as
`github.com/harbor-lab/ledger-api`. It is a fact about the folder, read with
the rest from what Git's settings there say of the remote named `origin`.
Nobody sets it, and no session is filed or joined by it. A remote's address
can hold a password, so the computer sends its host and path and nothing else
of it. The field is left out, never null, where there is no such project,
where the computer cannot read the address, and by a computer from before the
field.
A harness may work somewhere other than its session's folder. How the folder
stands then says nothing of the session: `branch`, `commit`, `changed` and
`worktree` are all null and `git` has only its `repository`, or is null where
the folder has none. `coding_files`, `coding_changed_files` and a
`coding_preview` of a file of the folder answer `unsupported_operation` for
such a session. See `fixtures/coding_repository.jsonl`.
A row change keeps the session's `revision` when only what the row shows
changed: its `git`, a model's label (`model_label` and the others), its
`activity`, `restriction` or `allowed_actions` a minute after another app's
last write, as a Stop reaches the turn or while a settings change waits for
its review, the title the agent gives a session whose latest turn is
Fermix's, or a first prompt's title in place of a stand-in (below). It
keeps it too as a refused turn comes to name its limits (`limits_reached`,
*How a turn failed*), which the row itself does not carry.
Adopt its fields as any row change's. The revision is what an action
carries and the computer checks (a Send, a Stop, an answer or a steer),
and only what such an action depends on moves it, so a revision read
before a display change still holds, and pages read after it answer
the same one.
A session Fermix starts is titled from the first line of its first prompt
until the agent's own title or the owner's rename replaces it. Claude Code
makes that title itself: beside the first message the engine asks it to
title the session from the opening of the prompt, as it titles a session
started at its terminal. The turn never waits for the title, which can
land while it runs, after it ended or in a later one. The row takes it once
Claude Code has written it to the session's transcript, as a change that
shows no other app at work and moves no `updated_at`, unless another app
holds the session by then. When Claude Code makes none, or the session
unloads before it has, the prompt's title stays.
Codex makes none, so a new thread takes the prompt's title as its own name,
and a build or a fork takes the title it starts with as its name in either
CLI: the engine sends the name beside the first message and never waits for
the answer either. A title or a name the CLI refuses changes nothing in
Code; the engine logs it and the turn runs on.
A listed session its CLI named none is titled from its first prompt too,
until the CLI names it. A title from a prompt shows a marker such as
`[REDACTED:env]` in place of what the engine recognises as a secret, and so
does the name a new Codex thread takes from it.
A title only stands in for a name when the computer
reads no prompt with anything to show: `New session` for one Fermix starts,
`Codex session` or `Claude Code session` for a listed one, which takes its
prompt's title once the computer reads one. A stand-in is never sent to the
CLI as a name. A session takes the agent's latest title until the owner
renames it; an owner's title stays, also when Claude Code's lands after it.
Pinning, archiving or grouping a session leaves its title to the agent.
A row no longer carries `source`, the agent's own word for where a session
came from (`automated` says whether a program or a job started it, and
`started_by` whether a chat or a job did); a helper's row
from `coding_children` keeps it. `holder` is one of `managed`, `external`,
`idle` and `unknown`. `external` means another app holds the session,
whether it works there or sits at its prompt: `activity` beside it says which
(below). Render controls from `allowed_actions`, never from `holder` alone. An app that keys its composer
on `holder` keys it on `turn` in `allowed_actions` first. `coding.schema.json`
holds the shape of a row (`coding_row`), an item (`coding_item`, its
`kind` one of `coding_item_kind`, each kind with fields of its own and no
others), coverage and the list, rows, open, history, live and details
replies, each closed at its top as at every level below it, with a golden
reply for each in `fixtures/coding_replies.jsonl`;
the history reply is the page the engine gives for a Claude Code
transcript, and the open reply has one more for each way it answers
`history: true`. Of a turn that was refused at a limit there is an open reply
with its page of history, and a details reply. The same file has a golden, each
the engine's own reply with its handles renamed, for the `coding_hello`, `coding_targets`,
`coding_notice`, `coding_inbox_changed`, `coding_options_changed`,
`coding_commands_changed` and
`coding_usage_changed` frames (the last has one with the numbers and one with
nothing held) and
for the status, children, options (one for each agent, one for a harness
without menus, and one with what is left of the plan), commands, files, changed files,
preview, blob, projects, folders, inbox (a page, the changes after a cursor and
one to reload), continue, grant, Send
(`coding_turn`), Stop (`coding_cancel`), presented, read and rule preview
replies and the decision card, and for the reply to every other request
(`coding_login_begin` and `coding_login_status` have one more for a sign-in in
the browser, the status has another for the agent once signed in, and
`coding_check` has one more for a CLI that refused to run and one for a plan
that could not be read), each held to a closed schema of its own
(`coding_status_result` and so on, `coding_decision_card` for the card,
`coding_notice_row` for a `coding_notice` reply and `coding_grant_result` for
a `coding_destination` one).
Every history item, a `gap` included, carries an `item_id`. A
live item (`coding_live_item`, in a `coding_live` or `coding_open` answer)
is an item as history gives it, with its `seq`; a `progress` or `usage`
item, a reply still streaming, or the `user` item of the message that
started the turn or of an accepted steer, has no `item_id`, and neither has
a `gap` in place of one of these.
Beside the row's fields, all but `restricted`, `pinned`, `archived` and
`automated`, the `coding_open` reply carries `mode`, Claude Code's permission
mode or Codex's sandbox, whichever mode that is in; `effective`, the permissions the agent confirmed when Fermix last launched
it (the values `coding_options` reports as `effective`); `observed_policy`,
where another app ran the newest turn (below); `observed_model`,
`started_at`, `last_activity` and `ended_at` of the latest turn, in Unix
seconds; `notify_when_finished`; `source_task` and `source_revision`, the
session it was forked or built from; `spec_id` for a build; `purpose`, the
intent that started it (`start`, `build` or `fork`); and the live view's
`seq`, `items`, `pending` and `resync`, with `turn_id` while a Fermix turn
runs. A `coding_live` reply carries `turn_id`, null when no Fermix turn
runs, and, while one does, `observed_at`, when it last reported, in Unix
seconds. Either reply carries `unconfirmed` where the owner's answer to a request of
a terminal is not confirmed yet (*Requests that wait in a terminal*), and `goal` for an app that
said `goal_v = 1` (*A goal*).
`observed_policy`, on a `coding_open` and a `coding_live` reply, is what
another app, such as a terminal, runs the session with, as the session's own
file says: what its newest turn there began with. A Codex access is `Custom`
where the owner made the profile, or where it can write to more places than its
short name tells. A folder added to the session is no such place. The `network` field
is left out where the file says more of it than on or off. It holds words to
show as they are: `label` in short, such as `Workspace write · Auto-review`,
and `fields`, each with its `id` (`mode`, `sandbox`, `approval`, `reviewer` or
`network` for Codex, `mode` for Claude Code), its `label` and its `value`. They
are the words of `coding_options` for the same thing, and the agent's own word
where that has none, so an app keeps no table of them. It is there only while
the newest turn is that app's: show it then in place of `mode` and `effective`,
which go on naming what Fermix last launched the session with. Its `label` is
`Not known`, and `fields` is empty, where the newest turn is that app's and the
file does not say what it runs with, or where Claude Code wrote another mode
there since that turn began. It is never null. A message from Code that failed
`external_writer`, `held_elsewhere` or `resume_unconfirmed` never ran, so the
newest turn stays the other app's. Each reply says it anew, so take it from the
last one. The next reply after a message from Code has started a turn comes
without it, so an app never works out for itself when to drop it. A new turn or
item there is announced as any change is. Permissions changed there with
neither are not: an app shows them from the next reply it asks for. It is
absent where Fermix ran the newest turn, and from an earlier engine. It is for
showing only: preselect nothing from it. What a message from Code starts on is
`coding_options`' `selected_permission_id`.
Asked with `history: true`, the open answers in one request what an app
draws first: `history` is the session's newest page, shaped as a
`coding_history` reply, and holds at most the request's `limit` items. The
engine finds where the live view or the tail begins before it reads the page,
so what is written meanwhile is on the page, in what follows it, or in both:
join the two by `item_id`. A page that cannot be read never refuses the
open. `history` is then null and `history_error` holds the code a
`coding_history` request would have been refused with. A row that does not
offer `history` answers it null without `history_error`. A session, its live
view and its page can be longer together than one line holds, when a very
long message is in both: `history` is null then too, with `history_error`
`frame_too_large`, and `coding_history` answers the page on its own. Leave
`history` out to open a session again only to learn its state: the reply then
has neither field.
A row, on a list, a list change or an open, carries `waiting_for` while the
session waits for the answer of another one it wrote to (*Messages between
sessions*): each such session by its `task_id` and `title`, the one written to
first ahead, at most 20. Without it the session waits for none. Its `activity`
says what the session itself is doing, which is often `idle`.
Unknown observations and handles are null. Pages carry `coverage` for
each source with its agent, state and last observation in Unix seconds. An
`incomplete` source also carries `reason`: `agent_unavailable` when its
CLI could not run, `list_failed` when its list could not be read,
`agent_list_unavailable` when Claude Code's list of running sessions could
not be read, so who holds each session is unknown until it is,
`events_missed` when the computer missed file events and reads the folder
again, `scan_stopped` when a read stopped before its end, or
`watch_stopped` when the computer's watch on the agent's session files
stopped. A failed read is tried again after 30 seconds, 2 minutes and 10
minutes, then on Refresh. A stopped watch starts again after 5 seconds, 30
seconds and 2 minutes, then on Refresh, and reads the folder again once it
does; `observation` is `refresh_only` meanwhile. A session file the computer cannot read yet leaves the rest of
the list complete. A session whose transcript the agent deleted leaves
the list, in `removed`, once a complete read finds the file gone, unless
Fermix ran a turn there; a transcript put back is listed again. A page can end
early at the byte limit. Follow `next_cursor` until null.

`activity` is the session's one state. While Fermix runs a turn it is
`running`, `stopping` or `needs_answer`; otherwise it is `needs_answer` while a
request of the owner's own terminal waits for an answer (*Requests that wait in
a terminal*), `open_elsewhere`
while another app works in the session or wrote to it in the last minute,
else `idle`. A write counts when the session's native file grew more than
five seconds after Fermix's own last turn there ended, since the agent
writes a few rows after its own result, and the row changes again when
that minute ends, at the revision it had, so what an app composed meanwhile
still goes: take a row at the revision you hold as you take a newer one. What
another app wrote by the end of a turn the computer saw end there (below) opens
no such minute, and one already open ends with it: the session is `idle` as soon
as the computer sees that app at rest in it, whichever agent it is. A session
that keeps growing changes its row only when what the row shows changes: its
activity, hold, model, title or turns. `updated_at`
is when the session's work last started or ended, and the list's order:
sessions with `needs_input` first, then pinned ones, then the latest
`updated_at`, then the lowest `task_id`. It holds still while the work goes on,
in Fermix or in another app, so sessions at work do not change places with each
write. It moves to the start of new work, and as the work ends to the last
write, or for a turn of Fermix's to that turn's end. With `activity` `idle` it
is therefore the time of the last activity. With any other it is when the work
was first seen: say it began then, or show no time. A name
Fermix gives a session ends and starts work the same way. Opening or
closing a Claude Code session in a terminal, with nothing asked in it, is no
write and moves no time, and neither is a command nobody answers or what Claude
Code writes there by itself, such as its own recap for an owner who is away:
that session's time is that of the last record a turn wrote at the end of its
transcript, or the file's own where that end holds no date, such as inside one
very long reply. A session another app keeps idle at its prompt
writes nothing and works in nothing, so it reads `idle`, with `holder`
`external` while that app holds it (below). So does one whose turn is over
while a command it left in the background still runs. An outcome
is never an activity: `last_result` reports it. A turn's outcome, in
`last_result`, a `coding_details` entry's `status`, the `status` of a
`coding_status` or `coding_cancel` answer and a result notice's `kind`, is
`completed`, `failed`, `stopped` (the owner stopped it, the engine stopped
or restarted while it ran, revoked access ended it or it stopped before it
was sent) or `unknown`, when the computer lost track of how it ended, as
after a crash. A turn whose agent gave its result keeps that
outcome, and with a failure the agent's words, even when the computer cannot
confirm that the agent's process ended: the row's `holder` is then `unknown`
and the session takes no turn until the computer proves that process gone.
A session another app has open, such as a terminal, takes no turn from Fermix,
whichever agent it is: only a fork, or following along. That app would show
nothing of the turn and go on from its own conversation. While it works in the
session, the session is `open_elsewhere` with `restriction` `external_writer`
and offers `notify` and `fork`; a turn sent there is refused `external_writer`.
While it has the session open at its prompt, for however many days, the session
is `idle` with `holder` `external` and `restriction` `held_elsewhere`, and offers
`fork`, `update` and `forget`, no `turn` and no `notify`; a turn sent there is
refused `held_elsewhere`. That shows before anyone sends there. In place of the
message field say why, such as "This session is open in a terminal. Fork it, or
close it there to continue here. That can take up to a minute." Where that app
wrote there and the computer has yet to see whether it still works, which takes
it about half a minute at most, the session reads `open_elsewhere` with
`held_elsewhere`. A turn sent just as another app took the session fails with one
of the two, and never ran.
Not every harness can say that one of its sessions is closed. A session of such a
harness that Fermix did not start has `restriction` `hold_unknown` while nobody is
known to have it open: it is `idle` with `holder` `idle`, offers `history` and
`fork`, `update` and `forget`, no `turn` and no `notify`, and a turn sent there is
refused `hold_unknown`. In place of the message field say why, with the harness's
`label`: "This session was started outside Fermix and may still be open in Paper
Harness. Fork it to continue here." Where `allowed_actions` has no `fork`, "Continue
it there." ends it. The refusal's `message` says the same. While another app is known
to have it, it reads as any other. A session Fermix started there, a fork among them,
takes a turn as ever. See `fixtures/coding_outside.jsonl`.
Who has a Claude session open is what Claude Code's own list of its live sessions
says: at work is a process it reports busy, or a background session that has not
finished. The computer reads that list within a few seconds of a terminal opening
or closing a session, whether or not an app has the session open. It reads it at
most every five seconds then, and at most every thirty where a session that stays
open only started or ended work. It also reads it every five seconds while an app
has a session open, that is until `coding_close` or ten minutes after its last
`coding_open`, `coding_live` or `coding_history`, and once before it refuses a
turn: where that finds the session free, the turn goes in at the revision the app
showed. A change arrives as a row change. Fermix's own process is no other app: a
session Fermix keeps loaded after a turn takes the next one, and unloads as soon
as another app opens it too.
Who has a Codex session open follows the lock Codex keeps on each session a
process has open and that session's newest turn, which the computer looks at every
five seconds, whether or not an app has the session open. Codex keeps its lock for
about a minute after the last app leaves the session, and `turn` is offered once
the computer has seen it let go. A `codex exec` run shows no hold. Where a
process was killed in the middle of a turn while the engine was off, and another
has the session open since, that turn can read as running until the session's
next one.
No session locks its folder, whether Fermix or another app runs it: a turn on any
other session there, and a run, start beside it. A computer on an older engine can
still answer `workspace_locked`, while a Fermix turn or run writes there.
So an app tells what another app does in a session by `activity` and `holder`
together, in a list and in the session, for a row with any `restriction`:

- `open_elsewhere` with `holder` `external`: another app is at work there. Show it
  as running.
- `needs_answer` with `holder` `external`: that work waits for an answer.
- `idle` with `holder` `external`: another app has it open and rests. Mark it as
  open in a terminal.
- `open_elsewhere` with any other `holder`: another app wrote there in the last
  minute, and none is known to have it open. Show neither.

Never read `allowed_actions` for a word or a mark: it says only what the owner
can do now.
A Claude turn that hands work to a helper in the background stays
`running` until Claude has answered the helper's report, which it does in
a turn of its own that Fermix counts as part of the same one; a stop ends it
without waiting. Claude may also report on a helper when a session reopens,
before the owner's message reaches it: that report shows in the owner's turn,
and the message goes in once Claude has answered it. A helper's own steps
are not the agent's: they never come on `coding_live`, and the report Claude Code writes to the agent in the
owner's voice is not a `user` item in `coding_history`. A helper's own
question or approval, from either agent, comes as the turn's, and the
turn waits on it as on the agent's.
A computer whose engine publishes no `activity` leaves it out.

A `coding_open` answer carries `tail: true` when the computer follows the
session's new items for this app: a Claude session whose transcript or a
Codex session whose rollout it can read, while Fermix runs no turn on it.
Until `coding_close`, or ten minutes
after this app's last `coding_open`, `coding_live` or `coding_history`,
each item another app such as a terminal writes there comes on
`coding_live`, with `turn_id` null, shaped as `coding_history` gives it,
with the same `item_id` and `turn_ref`; a progress signal wakes the
reader. Codex writes a step once it has finished, so a Codex step comes
when it ends, and again whole when it changes. An item can come both from
history and on `coding_live` near the moment of opening: keep the one
history gave, and lay a `subagent` end over its start as in history. A
command typed in Claude Code comes as it is run, without a `turn_ref`, and
comes again with one once Claude answers it: the later form replaces it.
With `tail`, take a row
change for the open session as a row update and a `coding_live` pull, and
read history again on `resync` or when a Fermix turn starts or ends, after
which the tail starts again after that turn. Every `coding_live` answer
carries `tail`, true while this app's tail runs, also while it waits on a
Fermix turn. A tail that ends other than by `coding_close`, at its lease, on
a read the computer cannot make or where part of what it can show was taken
back, in another app or by a Send with `before_item_id`, sends a row change for the session
(`coding_changed` with `status` `tail_ended`) once it is gone, so the pull
answers `tail: false`: open the session again, which starts a new tail.
A tail belongs to one connection: two apps, or two connections of one app,
that have the same session open each follow it with positions of their
own, and a tail's progress signal and its `tail_ended` reach only the
connection whose tail it is, on a linked computer as here.
Without `tail`, read history again on a change. A connection that ends
closes every session it had open, as `coding_close` would: an app that
connects again opens the session again.

Use `allowed_actions` to render the current controls. `restriction` explains
blocked actions. Opening or following a row grants no launch authority.
`verification_required` means another app wrote to a Claude session
since the computer last read Claude Code's live list, so who holds it is
not known. The computer reads that list while the session is open, as a terminal
opens or closes a session and on `coding_refresh`, and the row then changes to a
hold or a free session;
`coding_options` checks nothing. `outcome_unknown` means the computer lost
track of a turn and cannot yet prove that its agent's process is gone: only
`open` and `history` are offered. The computer checks on its own, within
seconds and then at least once a minute, and the row changes once that
process is gone. Its `last_result` is still `unknown`, with the `failure`
beside it, and `turn` and `fork` are offered again: the owner's next message
continues the session. Nobody was there to compare the project's startup
settings as that turn ended, so the computer compares them before the next
options page, Send or chat run in the folder: left alone they ask nothing,
and only a change answers `vendor_config_changed`. `folder_unavailable` means the working
directory is gone from that computer or is one Code never opens, such as the
home folder itself, so no grant can cover it, not even one on a folder around
it: only `forget` is offered, and opening it answers `folder_unavailable`.
`folder_unreadable` means the computer could not read the working
directory, or the Git repository around it, the last time it looked,
such as behind a permission error; it offers only `forget` and opening it
answers `folder_unreadable`. Both change to the folder once a later look
at the session finds it, such as a volume mounted again, with every
session in that folder.
A live request still requires its
current card and exact allowed choice. `coding_children` uses the task ID
and an optional cursor and limit to page opaque `thread_id` references with
role, agent, source, model, holder and observation.
A thread a Codex session ran for itself with no parent named, such as its
approval reviewer, is neither a row nor a child. Each child comes once,
and the page's `next_cursor` names the last child listed, so a change to
the session does not end the paging. Do not create sidebar sessions from
these rows.

### The harnesses an app is told of

A harness goes by an open name, `^[a-z][a-z0-9_]{0,31}$`. The schema lists none:
a target's `agents` say which ones that computer has. Each entry
has a `label` beside its `vendor`, the name to show, so an app shows a harness it
has never heard of. A home older than the field sends none, and names only
`codex` and `claude`.

Two more words on an entry say what that harness takes none of. Each is only ever
`false` and is left out where the harness can, so an entry without them reads as
it did before there were any:

- `attachments: false`: its turns take no files. Offer no Attach for it, whatever
  the target's own `attachments` say (*Files with a message*). A turn of it with
  `attach_ids` is refused `attachments_unsupported`.
- `rename: false`: its sessions take no new name. Offer no Rename on them, though
  `update` stands in their `allowed_actions` as in every other's: they are pinned,
  archived and grouped like any. An update of one with a `title` is refused
  `unsupported_operation`.

An app that said `compact_v = 1` is told one thing more, of a harness that can be asked to
compress a session: `compact: {"words": true}`, or `false` where it takes no words on what
to keep (*Compress a session*).

An app that said `commands_v = 1` is told of a harness whose commands and skills can be
listed: `commands: true` (*Commands and skills*). No harness of a linked computer whose
engine cannot be asked for them has it.

An app that said `folders_v = 1` is told of a harness whose sessions can work in folders
beside their own: `folders: {"remove": true}`, or `false` where a folder that a session has
stays with it (*More folders*). No harness of a linked computer whose engine cannot do that
has it.

An app that said `rewind_v = 1` is told of a harness whose sessions can go back to an earlier
message of the owner's: `rewind: {"files": true}`, or `false` where only the conversation goes
back and never the files (*Go back to an earlier message*). No harness of a linked computer whose
engine cannot do that has it.

An app that said `goal_v = 1` is told of a harness whose sessions can be given a goal:
`goal: true` (*A goal*). No harness of a linked computer whose engine cannot do that has it.

They come wherever the harness is told of: in the `agents` of `coding_hello` and
`coding_targets`, in those of `coding_continue_result` and
`coding_refresh_result`, and on the one agent a `coding_check` or a finished
sign-in answers. The home says them, as it does the `label`, for a harness of its
own computer and of a linked one.

`agents_v = 1` says that this app can start a session of any harness it is told
of, with the fields the answer to `coding_options` asks for. It is offered and
echoed as `notices_v` is, under `caps.coding`, and repeated as `agents_v = 1` on
the `client_hello` of the Code stream. An app that does not say so is told of
`codex` and `claude` alone: in the `agents` of `coding_hello` and
`coding_targets`, in those of `coding_continue_result` and
`coding_refresh_result`, and in `default_agent`. Nothing else is held back from
it: the sessions, alerts and recaps of every harness reach every app, each with
its `agent`. See `fixtures/coding_harnesses.jsonl`.

`usage_v = 1` says that this app draws what is left of the owner's plan with each
harness (`usage`, in *Agent choices and login*). It is offered, echoed and repeated
in the same way, and stands by itself: an app can have either word without the other.
See `fixtures/coding_usage.jsonl`.

`fast_v = 1` says that this app draws the switch of fast mode (`fast`, in *Agent choices
and login*). It too is offered, echoed and repeated in the same way, and stands by itself.
See `fixtures/coding_fast.jsonl`.

`compact_v = 1` says that this app can ask for a session to be compressed (*Compress a
session*). It too is offered, echoed and repeated in the same way, and stands by itself.
See `fixtures/coding_compact.jsonl`.

`commands_v = 1` says that this app offers a harness's commands and skills as the owner
writes (*Commands and skills*). It too is offered, echoed and repeated in the same way, and
stands by itself. See `fixtures/coding_commands.jsonl`.

`reason_v = 1` says that this app can send the owner's words on why with a no (*A plan, and a
no that says why*). It too is offered, echoed and repeated in the same way, and stands by
itself. See `fixtures/coding_plan.jsonl`.

`stop_step_v = 1` says that this app can stop what one step left running (*Stop what one step
left running*). It too is offered, echoed and repeated in the same way, and stands by itself.
See `fixtures/coding_stop_step.jsonl`.

`folders_v = 1` says that this app shows the folders a session works in beside its own, and
lets the owner choose them (*More folders*). It too is offered, echoed and repeated in the
same way, and stands by itself. See `fixtures/coding_folders.jsonl`.

`rewind_v = 1` says that this app can go back to an earlier message of the owner's (*Go back to
an earlier message*). It too is offered, echoed and repeated in the same way, and stands by
itself. See `fixtures/coding_rewind.jsonl`.

`goal_v = 1` says that this app can give a session a goal, and shows the one it has (*A goal*).
It too is offered, echoed and repeated in the same way, and stands by itself. See
`fixtures/coding_goal.jsonl`.

`runs_v = 1` says that this app shows how the session of a run stands in a folder that waits
for the owner's approval (*Sessions that a chat or a job started*). It too is offered, echoed
and repeated in the same way, and stands by itself. See `fixtures/coding_runs.jsonl`.

### Sessions that a chat or a job started

A chat of the home's or one of its scheduled jobs can have a harness do its
work in Code. That run's session is in the list as any other is.
`started_by`, on its row and in the `coding_open` reply, is `chat` or `job`,
for which of the two started it. It is how the session came to be, so it
stays when the owner goes on there, pins it or renames it. It is absent on
every other session, a fork of such a one among them, and from an earlier
engine. It is for showing only: `automated` says whether a list leaves the
session out, and `allowed_actions` what can be done with it.

Such a run can work in a folder that the owner has not approved for Code.
Its row then has `restricted` true and `access_required` as its
`restriction`, as any session's there has. To an app that has not said
`runs_v = 1`, the session is as any other there in all else too:
`allowed_actions` are `grant` and `forget`, and `coding_open`, `coding_live`,
`coding_details`, `coding_cancel` and every other request about it that needs
the folder answer `access_required`. Its row still says `started_by`, and how
the session stands. `fixtures/coding_runs.jsonl` has the list and the refused
open of such an app.

To an app that said it, `allowed_actions` offers more than for the other
sessions there: `open`, and `cancel` while its turn is at work, beside
`grant` and `forget`. Show how the session stands and its Stop together with
the access question. Until the folder is approved nothing in it is read, and:

- `coding_open` answers what the row says, with `observed_model`, and the live
  view of the turn at work: `turn_id`, `seq`, `items`, `pending`, `queued` and
  `resync`. It says nothing of how the session is set up or how its last turn
  failed. Asked with `history: true`, its `history` is null with no
  `history_error`, since no later request would answer more.
- `coding_live` answers that view with `tail` false, and an empty one once the
  turn is over. What another app writes there is not followed.
- `coding_details` answers its turns, without `extra_folders` or a `goal`.
- `coding_cancel` stops its turn.
- `git` is null, or what was read while the folder was approved.
- A request that waits in its turn is in `pending`, to be shown.
  `coding_answer` for it, and every other request about the session, answers
  `access_required`. Only `coding_close`, `coding_forget`, `coding_read` and
  `coding_release`, which need nothing of the folder, answer as ever.

After the grant, open the session again. All of this holds while the session
is the run's. Once its owner has sent a message in it, or somebody has gone on
in it in another app, it is as any other session in its folder is.
`fixtures/coding_replies.jsonl` has, for an app that said `runs_v = 1`, a list
with a job's and a chat's session, the chat's in a folder that is not
approved, and the open and the details replies of that one.

### List changes

Each coverage row reports `observation` as `starting`, `live`,
`refresh_only` or `paused`. A local listener watches only session
directories. When no live listener is available, show the most recent
observation and provide Refresh. The maintenance pass is independent of
the app. An overflow marks coverage incomplete until reconciliation.

The scope registers before the initial page. Save its `change_cursor`
separately from the filter's `next_cursor` and the inbox cursor. An
observed list receives `coding_rows` with `executor_id`, `from_cursor`,
`change_cursor`, `revision`, `rows`, `removed`, `coverage` and `more`.
Apply a frame only at its starting cursor. Merge by executor and task
ID and revision, reapplying local filters: a row at the revision already
held replaces it too, since a change to what the row only shows, such as
`git` or a model label, keeps the revision. A removal (`coding_removed`)
contains the task ID, a later revision and `removed: true`. A metadata
change can update more than one view of a task. No command output travels
on this stream.

Use `coding_changes` with the last applied change cursor on reconnect,
a missed frame or `more`. Its reply has the fields of a `coding_rows` frame
without `type`, `coding_v` and `from_cursor`. Continue until `more` is false.
Once it is, every row held that no answer named is what a page of
`coding_list` would show now, so an app that kept its rows and its change
cursor shows them and reads no page. Two fields stand outside that rule.
`unread_count` follows the inbox (*Code inbox and delivery receipts*).
`observed_at`, the time of the last write seen, moves with each write of
another app and is told only with a change to something else: never show it
as the time of the last activity, which `updated_at` is while a session is
idle.
A change cursor holds over a reconnect of the same device and a restart of
the engine. Keep it as it came, with the rows it belongs to.
On `stale_page`, or a `coding_changed` with `resync: true`, that computer's
cursors are at an end: drop them, read `coding_list` again and put its rows in
place of the old ones once they are there. No `coding_rows` of that computer
comes until that read. Keep the old ones on show until then and ask no agent
again, since neither says that access was lost: that is
`not_authorized`, a target that is no longer `continued`, or an ended
connection. `resync: true` comes when a folder's access or a project
changed, when changed startup settings were accepted, or when the row changes
could not be sent, on every connection of the owner that reads that list.
A `coding_grant`, a `coding_ungrant`, a `coding_acknowledge`, an agent set up,
removed, gone or found again on the computer, or a change to the projects the
home keeps answers `stale_page` on purpose, since it can move any row. No
changed row follows one of them, so never wait for a row to go on: open the
session from the reply (`fixtures/coding_grant.jsonl`). The connection that
asked can have the `resync` before the reply or after it, and a
`coding_changes` on its way meanwhile answers `stale_page`. `coding_forget` differs:
it comes as that session's removal, and the cursor goes on. `stale_page` also
answers a cursor more than 1,024 row changes old, the most the executor keeps,
one read before the computer's clock was set back, or one from an engine whose
rows had other fields. An app that starts to read a field the engine sent
before it drops its rows and cursors itself: nothing here knows what an app
reads. Read and withdrawal changes have their own durable notice cursor.

### Owner turns and recovery

`coding_folders` pages the executing account's visible directories. Use
`parent_id` to descend and only the returned handle and revision to grant
or revoke access. The account home and protected folders cannot be granted.
`coding_default` saves an explicit destination for this home or clears the
preference. Its revision starts at zero. A suggestion never updates it.

Every projected Code line is at most 1,048,576 bytes, including JSON
escaping and the final newline. Most are far smaller: only a long message,
a page of entries with very long names or a step of a file on a computer
(*Scoped previews*) makes one longer than about 60,000 bytes. A reader
takes a line of that size and leaves at most 4 MiB unread on the
daemon's socket. A stalled connection
can be closed without stopping the work. Recover using receipts, the
last row cursor and the notice cursor. A `detached` reply means Close
arrived while a detail request was in flight. It carries no content.
For `coding_error`, use `code` to choose recovery and `message` to
explain it. A `stale_revision` also returns the current `revision`.
`not_authorized` means only that this device's Code access is gone. A
session, sign-in or recording the device cannot reach answers a code of
its own: `not_found`, `agent_not_set_up` for a session whose coding CLI
Code is not set up for on that computer (never checked there, or one that
may not run there), which a Send to it answers too, or `upload_closed`. A
session whose agent's CLI is signed out stays listed and readable; only
what runs the CLI, such as a Send or an options read, answers
`signed_out`.
`stale_spec` means the approved specification changed. A store, git or
file fault keeps its own code, such as
`store_unavailable` or `invalid_git_directory`; `no_commit` means only
that the checkout has no commit to compare with (a repository with none,
or a folder outside Git). A computer without Git answers
`git_unavailable`, a Git or `diff` call past its ten seconds
`executor_timeout`, and `diff_unavailable` means only that the comparison
itself failed. A folder the computer may not read, such as behind a
permission error, answers `folder_unreadable` wherever Code reads it:
browsing or choosing it, listing it, or opening a file inside it. A later
request finds it once the folder may be read. A file the computer may not
read itself answers `operation_failed`. Every code arrives with a `message`
of its own; a failure the computer has no sentence for arrives as
`operation_failed`. coding.schema.json lists every code in
`coding_error_code` and closes the reply as `coding_error`.

On Send use the `coding_turn` variant for the intent. Store the receipt's
`executor_id`, `task_id`, `thread_id`, `turn_id` and `revision`. It also
carries `project_id`, null outside a project; its shape is
`coding_turn_result`.
`intent: "fork"` names a session whose `allowed_actions` include `fork`,
with its `task_id` and current revision as `expected_rev`, and the
settings `coding_options` gives for it, which it answers for a session
another app holds as well. Its turn starts a new session on
the same computer, folder and agent from a copy of that session's native
history, and leaves the source as it was, even while another app holds
it. Never while Fermix runs a turn there: that is `turn_active`. The
receipt names the new session, whose row carries the source's title and
whose `coding_open` answer carries `purpose: "fork"` and `source_task`.
`coding_status` names the original request. An unknown result must be
reconciled on that same computer. No transport retry can launch a new turn.
Three of its errors say what became of a request.
`outcome_unknown`: a Send is still being prepared, or this stream still owes
the request its reply, so ask again after a few seconds. `never_started`:
nothing with that request ID ever ran and nothing will. The ID was made void
before the answer, so a request that still arrives with it is refused and
runs nothing. After a lost reply only this word lets an app send the same
words again, under a new ID: they cannot run twice. `not_found` promises
nothing of the kind: the request was no Send, it went to another computer or
came from another pairing of the app, its session was forgotten since, or the
computer runs an older engine. Ask only for a request whose repeat retrieves
a recorded receipt, such as a `coding_turn`, `coding_steer`, `coding_answer`,
`coding_stop_step` or `coding_cancel`: the home keeps no record of any other, and the word means
nothing for one of those.
Losing the link or dismissing the composer does not stop work.

`coding_open` attaches a reader. `coding_changed` names a task when known.
Pull `coding_live` with `after_seq`. On `resync`, reopen the native history
and current live view. There are at most eight followed tasks per stream.
A progress signal is a hint and carries no tool output. The phone never
receives public reasoning summaries or usage events. An accepted steering
message appears in the live view as a `user` item at the point it was sent,
with no `item_id`: the agent names the message only later, so history's `user`
item for it, which has one, replaces it when the app reads history again,
and two steers are two items.
A running turn of either agent takes a steer, and more before the agent has
read the first: it holds eight at once, another session's message among them
(*Messages between sessions*), and refuses the next with
`steering_unavailable`. Earlier engines took one at a time. The reply to
`coding_steer` waits for the CLI: `accepted` alone means the agent has the
message, and `steering_unavailable` means it never reads it, so the live view
shows no `user` item for it. `queued: true` beside `accepted` means that the
CLI holds the message: Claude Code gives it to the agent after the step it is
on, which can take minutes. Say that it was sent, and draw its `user` item
when the live view brings it, as the agent reads it. Earlier engines never sent
`queued`. A turn that ends first never read it: history then has a `warning`
item with `failure` `message_unread` after what it holds of that turn, for
thirty days, whose `text` is the owner's message, so that the words are not
lost: one item for each. Offer them to be sent again. A message the CLI gives
back while its turn runs on is that item in the live view too, under the same
`item_id`.

A `coding_changed` (its shape is `coding_changed` in coding.schema.json)
takes one of four forms. With only `executor_id`, that computer's list
changed. With `resync: true`, read that list again (*List changes*). With `task_id` and
`status`, the session changed: `running`; `needs_input` when a question
waits, sent again as each of several is settled except the last;
`resolved` when it no longer waits on one; `stopping` while a Stop
takes effect; the turn's outcome, `completed`, `failed`, `stopped` or
`unknown`, the words every other reply uses; or `tail_ended` when this
connection's tail ended. With `status` `progress` it also carries `seq`,
the newest position of the session's live view. `needs_input` and `resolved`
also say what came of a request of a terminal, on the one change that ends it
(*Requests that wait in a terminal*).

Every status but `progress` is followed by `coding_rows` on a connection that
has read that computer's list (`coding_list` or `coding_changes`), so ask for
no row then: only for what *List changes* names. Statuses close together can
share one frame, and one with no row, as after `tail_ended`, can end at the
cursor it starts at. A change that comes while such a read is unanswered, the
first of a connection too, is in its reply or in a frame before or after it.
Where the reply's own `revision`, the one beside `rows`, is lower than that of
a frame already applied, the frame's rows stand.

`pending`, in the `coding_live` and `coding_open` replies, holds the
session's waiting cards, the oldest first, each a whole card
(`coding_decision_card` in coding.schema.json). Keep that order, so a new
card never takes the place of the one the owner is about to answer. When
together they pass 10,000 bytes, each is its
header instead (`coding_decision_header`): `decision_id`, `turn_id`,
`task_id`, `kind` and `must_open: true`, and nothing else. For a header,
fetch `coding_decision` using its ID before offering a response. A card that a
terminal asks as well, and its header, carry `asked_in: "terminal"`, and other
rules hold for it (*Requests that wait in a terminal*). A card's
`item_id` is the `item_id` of the step it gates, live and in history, or
null when that step is unknown, as it always is on a card that a terminal asks
as well; a request from inside a helper names the
helper's step, since a helper's own steps never come on `coding_live`.
Show that step as waiting, not running, while the card is open. A card
names a path inside the session's folder from it (the folder itself as
`.`) and any other path in full, the owner's home as `~`. In its texts, and in
those of a `coding_rule_preview`, a character that draws nothing or that turns the
text around it stands as its escape, such as `\u{202E}`: show the text as it is.
Line ends and tabs are themselves, and in a question, a plan, an `elicitation` and
an `edit` so are the two joiners, U+200C and U+200D. Use only the
displayed actions and field options, and show a choice by its `label`. A `deny`
refuses and the turn goes on; a `cancel`, Deny and stop, refuses and the turn
ends, and a CLI whose turn ends with any refusal has that one alone. (Earlier
engines gave that CLI's as a `deny`, and Codex's card for an MCP server a
`cancel` that stopped nothing.) `coding_answer` must identify the
exact turn, task revision, decision, digest, and selected choice. A taken
answer replies `accepted: true` (`coding_answer_result`). Question
answers are a list of `field_id` and `value` pairs. Never reconstruct a
choice from history. A stale or already answered question requires a new
view.

An MCP server can ask the owner something while its tool runs, in Codex and in Claude
Code. Its card is titled `MCP server <name> needs input`. A form is a `question` card with
`fields` and the choice Answer (`submit`). A form with nothing to fill in and a link to
open are `elicitation` cards without fields, whose yes (`allow_once`) reads Accept and
Continue; the link is a line of `detail`, and the owner opens it. Each also has Decline
(`deny`), after which the turn goes on. A request in a form no card can show is titled
`MCP server needs input`, shows its raw form and has Decline alone. Codex's request to
run a server's tool is a `tool` card, titled `Use <tool> from MCP server <name>`, with
Allow once, Deny, and Allow this tool for this session (`allow_session`) where Codex offers
it; one whose words cannot be read is `Tool needs approval`, with Deny alone. Everything
in such a card but the server's name in its title can be the server's own words: show the
title whole.

`queued`, in the `coding_live` and `coding_open` replies, holds the owner's
messages to the running turn that its CLI still holds (the `queued: true` of
a `coding_steer`), all of them each time and the oldest first, so every app
shows them, not only the one that sent them. An entry is `text`, cut at 4,096
bytes with `truncated: true`. Draw them after the live items as sent and not
read yet. An entry leaves in the same reply that brings its `user` item, or
its `message_unread` warning. As the turn ends all leave with its live view,
and history has the warnings. Take the list from each reply as it is. With
none held the field is absent. A change of it moves `seq` even when `items` is
empty.

`coding_cancel` requests Stop for exactly one turn at its displayed
revision. Keep the request ID. When a linked computer is offline or its
reply is lost, the home returns `stop_pending`. The computer answers a Stop
with `status` alone: `stopping` while it takes effect, or the turn's outcome
when the turn had already ended. A `stop_pending` receipt also names the
`task_id`, `turn_id` and `executor_id` it is kept for. Its shape is
`coding_cancel_result`. It delivers the original
Stop first on a verified reconnect, even if the app has closed. The
executor checks the same turn and revision. Revocation invalidates the
queued request. A stale Stop requires a fresh view and owner action.
The home never queues a start, a steering message or an answer for
delivery on reconnect.

Ask `coding_status` with the Stop request ID on the initiating device.
`stopping` withdraws the decision cards. Wait for the final result before
showing that work ended. A turn that completed first keeps its actual
outcome. See `fixtures/coding_stop.jsonl`. Use the original Send request
ID to recover a lost start reply. A confirmed lookup repairs the home
receipt without starting another turn.

A choice marked `requires_confirmation` is persistent. Fetch
`coding_rule_preview` with the same computer, binding, action window,
task, turn, revision, decision, choice and digest. Its reply
(`coding_rule_preview_result`) carries the `rule`, a `confirmation_id`
and the decision, choice and digest it is for. Display `rule.match`. `rule.destination` (where the rule is saved), `impact` and
`revoke` are plain words to show as given; none names a computer, so show
which computer beside them. Require an explicit second confirmation. Only then send `coding_answer` with
`confirmation_id` and a fresh request ID. This proof works only on that
device, in that window for that exact action. Never submit a new rule,
store the proof or interpret it as a session-wide grant. Dismissal sends
nothing. A new device or action window requires another preview.
A card with `blocked_reason = "action_too_large"` cannot offer approval.
Show the provider's available denial or cancellation choices and Stop.
A request with no usable answer ends visibly as unsupported.

`coding_inbox` reads what the owner has not seen on one target and
`coding_read` marks its results as seen (*Code inbox and delivery receipts*).
The primary acknowledges linked changes only after committing the whole
contiguous prefix. An app cannot acknowledge that internal exchange.

### A plan, and a no that says why

A plan an agent asks to start is a `plan` card titled "Review the plan" whose `detail` is the
plan's own markdown, which an app may render as markdown.

Claude Code asks as it leaves its Plan mode, in the middle of its turn. Approve plan
(`allow_once`) lets it go on in its default mode, and it can be let go on in another one of
the session's menu that asks the owner less: Approve, and accept edits, and where the model
has Auto, Approve, in auto mode (both `allow_session`). The session keeps the mode it went on
in, and its row says so. Keep planning (`deny`) has it plan on in the same turn, and Deny and
stop (`cancel`) ends the turn.

Codex in its Plan mode ends a turn with a plan and asks nothing itself. Fermix then asks
with the same card, so that turn waits for an answer in place of ending. Approve plan
(`allow_once`) has Codex carry the plan out in the same turn, and the session is in Default
from then on. Keep planning (`deny`) ends the turn, which is complete, and the session stays
in Plan. Stop ends it as it ends any turn that waits. What Codex is sent to carry a plan out
is a `user` item with `from`, titled `Plan approved` (*Messages between sessions*): no owner
typed it.

Antigravity in its Plan mode ends a turn with a plan too, and there is no card for it: its
program asks nothing then, over the protocol or on its own screen. The plan is its `plan`
item (*Reading a session at work*), and the owner's next message says what to change in it, or
to go ahead.

A plan too long for a card, past about 31,000 bytes, can be refused alone, as any action that
is (`action_too_large`, above). Its own step still shows it. The way on for the owner is then
the session's mode: a refusal, and the next message sent in another one than Plan.

A choice with `reason: true` takes the owner's words on why, which today only the Keep
planning of these cards does. An app that said `reason_v = 1` can offer a field for them, and
sends them as the `reason` of its `coding_answer`, of at most 4,000 bytes and never blank;
one that did not say the word gets no such key and answers as before. The words stay
optional. Claude Code is told them in its own sentence for a refusal, so its agent takes them
for the owner's, and plans on in the same turn. Codex gets them as the owner's next message:
the turn goes on with them in Plan in place of ending. With both they show as a `user` item of
the owner's, live and in history, where the words that a step of Claude Code's was refused with
in its own terminal show so too. A `reason` with any other choice is refused `invalid_choice` and the card waits
on, and one too long or blank is refused `invalid_field`.

See `fixtures/coding_plan.jsonl`.

### Stop what one step left running

Claude Code can leave a command running in the background and have a helper work beside the
agent, and the turn goes on meanwhile. An app that said `stop_step_v = 1` can stop one of them
and nothing else.

`stoppable`, in the `coding_live` and `coding_open` replies, holds the `item_id` of each step
that left something running which can be stopped by itself, all of them each time. Say there
that it still runs, and offer to stop it, also where the item is `final`: a command that runs
in the background has given its step's answer already. Take the list from each reply as it
is. Without one the field is absent, which it always is for an app that did not say the word,
while the turn is being stopped, and for a harness that cannot stop one task, as today each
but Claude Code. What a helper started is not in it. A change of it moves `seq` even when
`items` is empty.

Ask with `coding_stop_step`: the `task_id`, the `turn_id`, the step's `item_id` and the row's
revision as `expected_rev`. A card that waits does not keep it from being asked. The reply
waits for the harness's program. `accepted` means that the program stops it: the step leaves
`stoppable` once the program says that it has ended, and a helper's item then reads `stopped`.
`step_not_stopped` means that nothing was stopped and the turn is as it was: the step is not in
`stoppable`, the program refused, or the turn ended first. What the program said of it is kept
in that computer's log. A program that says nothing for 15 seconds leaves it
`outcome_unknown`: the next view says what still runs.

See `fixtures/coding_stop_step.jsonl`.

### Compress a session

A harness can shorten a long session itself: it goes on with a summary in place of what
came before. An app that said `compact_v = 1` can ask for that. A harness that can be
asked has `compact` on its entry (*The harnesses an app is told of*), and a session has
`compact` in its `allowed_actions` exactly while it takes a continue and has a history
of its own to shorten. Offer it there and nowhere else. An app that does not say the word is
told neither, and a computer of an older engine offers it on no session.

Ask with `coding_turn` and `intent: "compact"`, its `task_id`, the row's revision as
`expected_rev`, and `policy_revision` as a continue has it. Where the harness's `words`
is `true` it can have `text` too, what the owner wants the summary to keep, of at most
4,000 bytes. `text` for a harness that takes none is refused `unknown_field`, a longer one
`invalid_field`, and a session whose harness cannot be asked `unsupported_operation`; the
session then stands as it was. It names no model, effort or switch, and no file: it runs with what
the session runs with. It names a `permission_id` only where a continue must, which is where
the options select none.

It is a turn like any other: it counts, has a receipt and a `coding_status`, can be
stopped, and ends with an outcome, a failure and the owner's notice. While it runs the
session takes no other turn, and no steer. It shows one `compaction` item, as one that the
harness makes by itself does, and no `user` item: the words are no message of the
owner's. It is `completed` only where the session was shortened. Where it was not, such as
one with nothing to shorten, the turn is `failed` with `not_compacted` or with the
provider's own failure, and what the harness said of it is the `vendor_message`. It gives
the session no title and asks for no recap.

Claude Code's history has no turn of its own for it. So its live item carries no
`turn_ref`, and `coding_history` gives the same item, by its `kind` and `item_id`, in the
turn before it. Codex has a turn for it, and its item carries that.

Antigravity's program says nothing while it shortens a session, so that turn shows no item
while it runs. `coding_history` has its `compaction` item once the turn has ended, in a turn
of its own, and an app gets it as it reads on at the turn's end (*Stream positions and usage*).
The item stands wherever the program's own history has the command with no answer. That can be
so too after a turn that was stopped, and after one that `failed` with `not_compacted` and no
words of the program's: that history does not tell them apart. For Antigravity `completed` says
that a model wrote in the turn and the program showed none of it, which is how it makes its
summary, not how much that took out.

See `fixtures/coding_compact.jsonl`.

### Go back to an earlier message

A session can go on from before one of the owner's earlier messages. Their next one goes in
where that one stood, and what came after it is no part of the session any more. An app that
said `rewind_v = 1` can offer that on a session whose harness has `rewind` on its entry (*The
harnesses an app is told of*).

Going back is no request of its own, since nothing is lost until the owner sends. An app shows
less, puts the words of the message back in the box, and sends what the owner makes of them
with `before_item_id`, the `item_id` that history gives the message, in a `coding_turn` of:

- `continue`: the session itself goes on from there.
- `fork`: a copy goes on from there, and the session stays whole. A session that takes no
  continue, such as one open in a terminal, still takes this.

All else of the Send is as it is without one. The message named is one of the owner's that opened
a turn: not one sent into a turn while it ran, and not another session's. The session goes on
from the last reply before that one. So in a Claude Code session a message right before it that
got no reply goes too, and `turns` of `coding_rewind` counts it. A Send that cannot go back is
refused, and nothing starts:

| `code` | `message` | When |
|---|---|---|
| `rewind_unavailable` | You cannot go back to this message. It did not start a turn, or the session cannot go on from before it. | Also where it was taken back already, and for the first message of a Claude Code session: a new session is the same. |
| `rewind_copy_only` | This session itself cannot go back that far. Fork it from that message instead. | A `continue` to before the last time that a Claude Code session was compressed, or of a Codex session from before Codex kept each item by itself. |
| `unsupported_operation` | This session cannot do that on that computer. Refresh it to see what it offers. | The harness has no `rewind`. |

Where the harness itself goes back to no such place, the turn is `failed` with `not_rewound`,
the message was not sent, and the harness's words are the `vendor_message`.

Codex takes the thread back first and is sent the message next. Where that second step fails, the
turn is `failed` with its own word, the message was not sent, and the session already goes on
from the earlier place, as its history then shows. So an app that sends the message again does so
without `before_item_id`, once the history no longer has the one it named.

The app that sent it shows the message and all that came after it no more, as the Send is
accepted. Any other reads the history again as that turn starts and as it ends, which it does
for every turn. What was taken back is in no page then, and a cursor to a place in it is
`stale_page`. `coding_details` still has the turns that were taken back, since they ran and
were paid for. The files stay as the agent left them.

Where the harness's `rewind` has `files: true`, its program keeps what a file was before the
agent changed it, and can give the files back as they were before such a message. That is a turn
of its own, which leaves the conversation as it is. Ask with `coding_turn`,
`intent: "restore_files"` and the message as `before_item_id`; it has the `task_id`,
`expected_rev`, `policy_revision` and `permission_id` that a `compact` has (*Compress a session*)
and nothing else. A session has `restore_files` in its `allowed_actions` exactly while it takes
that turn. Offer it there and nowhere else. An app that does not say `rewind_v = 1` is told of no
such action. For an owner who wants both, send this first, and the next message once it has
ended.

It too is a turn like any other, which counts, can be stopped and ends with an outcome, and
while it runs the session takes no other turn and no steer. It takes back no message, so the
first one of a Claude Code session can be named too. It has no item, in the live view or in
history, gives the session no title and asks for no recap. It is `completed` only where the
program gave the files back. Otherwise the turn is `failed` with `files_not_restored` or with
the provider's own failure, and the program's words are the `vendor_message`. Claude Code writes
through no link: where a file is one by now, it stays as it is, the others go back, and the turn
is `failed` with `files_partly_restored`. Nothing tells afterwards which files went back, so an
app shows the look (`coding_rewind`) before the owner decides. Claude Code gives
back what its own editing tools changed and nothing that a command changed. Once its process has
ended, it has none for a message from before the session was last compressed.

`coding_rewind` tells what going back to a message would take, before the owner decides. It
names the `task_id` and the message as `item_id`, changes nothing, and is asked of the program
each time, so ask when the owner looks and not for every message. The answer has:

- `conversation`: `itself` where the session itself can go on from before the message, `copy`
  where only a fork can, and null where neither can.
- `turns`: how many of the owner's turns that takes back, the message's own with them.
- `files`: null where the harness gives none back. Else the files that would change as
  `changed`, at most 200, and `more`, how many are left out, with the lines that would come and
  go as `insertions` and `deletions`. A file in the session's folder is named from there, and
  any other by its own name alone. An empty `changed` says that no file would change. It is
  `{"unavailable": true}` where the program keeps none for that message.

A message that opened no turn is refused `rewind_unavailable`, a session whose harness has no
`rewind` `unsupported_operation`, and a look that the program did not answer `request_failed`.

See `fixtures/coding_rewind.jsonl`.

### A goal

A session can work toward a goal by itself, a sentence of its owner's. As one turn of the
harness's ends the harness starts the next, until the goal is done or something stops it. An app
that said `goal_v = 1` can set one in a session whose harness has `goal` on its entry (*The
harnesses an app is told of*), and is told of the one a session has, whoever set it and wherever.

Set it with a `coding_turn` of `start` or `continue` that has
`goal: {"token_limit": n}`: `text` is the goal, and `token_limit` is the most tokens it may use,
null for no limit. The session has `goal` in its `allowed_actions` exactly while it takes that
Send. All else of the Send is as it is without one, and the goal's turns run with the model, the
effort, the switches, the permissions and the folders that it names. A goal takes the place of the
one before it, and begins with numbers of its own. The Send is refused, and nothing starts:

| `code` | When |
|---|---|
| `invalid_field` | `text` has more than 4,000 bytes, the limit is no whole number of 1 or more, or the Send has a `command_id` or a `before_item_id`. |
| `attachments_unsupported` | It has files. |
| `invalid_permission` | It is for Codex's Plan mode, in which Codex leaves a goal alone. |
| `unsupported_operation` | The harness has no `goal`. |

It is one turn for as long as the harness goes on by itself: one receipt, one place among the
turns that can run at once, one Stop, one outcome, one notice and one recap. Each of the harness's
own turns has its own `turn_ref`, live and in history, and its usage counts for the one turn. An
app that does not say the word sees the same turn and is told of no goal. A turn that began with a
message, or compressed the session, goes on over the goal's turns in the same way. One in Plan mode
does not: the goal waits and stays `active`, also where its plan is carried out, and the session's
next turn in another mode goes on with it. Nor does one that began with another session's message:
that is answered, and the goal waits for its owner's next turn. A session forked from one that has a
goal has none.

A steer goes into the harness's turn that runs, and one that comes between two of them into the
next. Stop pauses the goal first, and then stops the turn: none follows, and the turn is
`interrupted`. It leaves the goal as it is where that waits beside the turn, and where the harness
has not taken the Send yet. The turn ends too once the goal goes on no more, and is then
`completed`: the goal is paused, blocked, at its limit or done. Where the owner's plan is used up
the turn is `failed` with `quota`, as any turn is that it stops. A turn that ends in another way
leaves the goal as the harness has it: one that failed, one that ended because the engine stopped,
or one whose harness began no next turn in 30 seconds. An `active` goal goes on only in a turn of
Fermix's then, or in an app that opens the session.

`goal` is what the session has now, in `coding_open` and `coding_details`, and in `coding_live`
while a turn of Fermix's runs. It is null where the session has none, and else has:

- `objective`: the goal in its owner's words.
- `state`: `active` goes on by itself. `paused`, `blocked`, `usage_limited` and `budget_limited`
  do not, and `complete` is done. `blocked` is the agent's own word that it cannot go on.
- `tokens_used`, and `token_limit`, null for no limit.
- `seconds_used`: how long the harness worked on it.

It is left out for an app that did not say the word, for a harness that has no goals, and where
the harness did not say how the goal stands, or not within a few seconds: show nothing of it
then. In a live view it moves `seq` even when `items` is empty, at most once a second, so a number
can be that much behind. Read `coding_open` again once the turn is over. No row of a list has any
of it.

As a turn that sets a goal begins, the view can have the one before it, and then null, until the
harness has the new one. The turn's `user` item with `goal: true` is there by then, so show that as
the goal and not as a message, and keep the goal that was sent in view.

`coding_open` also says what can be done with the goal now, in `allowed_actions` after the
session's own. No other reply does. They follow the goal, so read it again as a live view's goal
comes, goes or has another `state`. Offer each exactly where it is there:

- `pause_goal`, for an active one, and `clear_goal`, for any. Ask with `coding_goal`, the
  `task_id`, the row's revision as `expected_rev`, and `action`: `pause` or `clear`. Both are
  there beside a turn of Fermix's too. That turn goes on to the end of the harness's own, and none
  follows. To end it now as well, use Stop. The answer has `accepted` and the `goal` as it is
  then. A repeat of the request is answered `accepted` alone.
- `resume_goal`, for one that is not done and not at its limit. Ask with a `coding_turn` of `intent:
  "resume_goal"`, which has the `task_id`, `expected_rev` and `policy_revision` that a `compact` has
  (*Compress a session*), can name a `permission_id` as a continue does, also where the options
  select one, and has nothing else. Name the one its owner picked: a session in Codex's Plan mode
  goes on with no goal there, and is refused `invalid_permission` where the turn names no other. It
  is a turn as the one that set the goal, with no `user` item. It is there for an active goal too,
  which nothing goes on with while the session is at rest. A goal at its limit would stop at once:
  set a new one.

An action that the goal as it is now does not take is refused `goal_unavailable`, one that the
harness does not do `request_failed`, and a session that another app has open `held_elsewhere`, as
a Send is.

The goal stands in history as no message: the harness has none for it. Say from `goal` what the
session works toward. The live view has it as the `user` item that the turn began with, which then
has `goal: true`, for every app: pair it with nothing in history (*Reading a session at work*).

See `fixtures/coding_goal.jsonl`.

### Commands and skills

Codex, Claude Code and Antigravity each have commands and skills that the owner can start a
message with: the program's own, the owner's, the project's and those of plugins. Fermix has no
list of them. An app that said `commands_v = 1` can ask for the one that the program gives in a
folder, and offer it as the owner writes. A harness that has one says so with `commands: true` on
its entry (*The harnesses an app is told of*).

Ask with `coding_commands`, which names the agent and the folder as `coding_options` does, and
the `task_id` of a session there. A session can be asked about while its turn runs. The answer
is the whole list, at most 500 `commands` in the program's own order, each with:

- `id`: opaque, and the same for as long as that entry stands.
- `name`, and `kind`, which is `command` or `skill`.
- `description`: what it is for in the program's words, one line of at most 240 bytes. It is
  empty where the program says nothing.
- `hint`: what may follow the name, left out where the program says nothing.
- `source`: the program's own word for where it comes from, such as `user`, left out where it
  gives none. The words are open: show one or leave it out, and decide nothing by it.
- `insert`: what goes into the message box as the owner chooses it, `/name ` for Claude Code
  and Antigravity, and `$name ` for Codex.

Antigravity says its list as a session opens for a message, so it is empty in a folder until one
has since Fermix started. Every entry of it is a `command`, with no `hint` and no `source`.

Left out are Claude Code's commands for what an app does in its own way (the model, the
effort, fast mode, a new name, a new session) and the two it runs for itself, and the skills
that the owner turned off in Codex. A harness that has no list, and a program too old to give
one, is refused `unsupported_operation`.

The owner writes on behind `insert`. Send the message as it then stands, with the entry's `id`
as `command_id`, in a `coding_turn` of any intent but `compact`, `restore_files` and
`resume_goal`, and without a `goal`. `text`
stays what the owner wrote, and is shown as that. Claude Code and Antigravity run the command it
starts with. Codex is given the skill beside the text while the text still has its `$name`; where
the owner took that out, the message goes as words alone. An entry that is on the list no more,
or whose skill's file is gone, is refused `command_unavailable`, and nothing starts. Keep the
owner's words, read the list again and let them choose. They can also send the words as they
stand, without the `command_id`: a message that has none goes as it always did, so one that
starts with `/` still runs that command in Claude Code and Antigravity. A `coding_steer` takes
none.

What a skill tells the agent is no message of the owner's: no item has it, live or in history.
What a command that Claude Code runs itself printed, such as `/context`, is a `reply` item with
one `item_id` live and in history. No model wrote it, and its turn tells no `usage`.
`/compact` is on Claude Code's list. A message that runs it shows its `compaction` item and ends
as the turn of any message does, `completed` with nothing to shorten too. It is on
Antigravity's list as well: a message that runs it shows nothing of it while its turn runs, and
history has a `compaction` item in its place where the program answered it with nothing. To have
a session compressed with no message, see *Compress a session*.

The first answer in a folder can take as long as the one to `coding_options`. Later ones come
at once from what the computer kept. The program is asked again behind one where that is more
than a minute old, or where it may have changed since: a session there said so, or an entry was
refused. `coding_commands_changed` says that such a look found another list, or that a session of
Antigravity said another, which the first in a folder is too. Nothing else brings it, so read the
list as the owner begins to choose from it. The frame names the `executor_id`, the `agent` and
the `folder_id`, and comes only to an app that said the word. Read a list that is on screen again
then, for a session in that folder too. Missing the frame is safe.
See `fixtures/coding_commands.jsonl`.

### More folders

A session works in its own folder, and a harness can let it write in others beside that one.
An app that said `folders_v = 1` can show them and let the owner choose them. A harness that
can has `folders` on its entry (*The harnesses an app is told of*). An app that does not say
the word is sent none of this, and its Send leaves the folders as they are.

`coding_open`, `coding_details` and `coding_options` have `extra_folders`, the session's folders
beside its own: each with its `folder_id`, its `folder_name`, left out where the folder's name
cannot be shown, and `approved`, whether access for Code covers it now. No path comes with them.
The list is empty where there are none. It is left out where the harness takes none, and where
nothing tells which folders the session works in: a Codex session that ran only in a terminal
tells them in its own record, and one whose last turn there could write everywhere, or nowhere,
does not. The folders of the owner's own Codex settings are among those such a session tells.
One that Code cannot work in by now is not among them: it is gone, Fermix may not read it or
never opens it, or the owner took its access back. Antigravity does not say which folders a
terminal gave a session, so none of those is in its list.

Send `extra_folders` with a `coding_turn` of `start`, `build`, `continue` or `fork`, as a model
is sent: a list of `folder_id`s, in any order, that is the whole list from this message on.

- Left out, the list stays as it is. An empty one takes every folder away.
- At most 32 folders. A longer list, or one with anything else in it, is refused `invalid_field`.
- Only a folder that access for Code covers now, on that computer, can be added. One that the
  session has already, such as one a terminal gave it, may stay in the list though access never
  covered it.
- The session's own folder, and any folder in it, adds nothing. It is left out, and no refusal
  says so.
- Where `remove` is `false`, as for Antigravity, whose program keeps each folder that a session
  was given, a list without a folder that the session has is refused `folder_kept`. It has one
  there from when the program opened it with that folder: after a turn that failed before, the
  list is as it was. A fork has its source's folders in the same way.

The computer keeps the list with the session, the same for every device. It stands for every
later turn: one that answers a card, compresses the session or is started by another session.
A fork starts with the list of the session it was made from. A Codex session that ran only in a
terminal goes on with the list it is shown with, and in its own folder alone where none is shown.
That is its list from then on: folders that a terminal gives or takes later change nothing in
Code, and Code's next turn has Codex work in its own list again. Folders that Codex's settings
name are open to every session there, and no list takes them away: the owner's own settings, and
those of a project they trust in Codex.

As a turn starts, each folder of the list is looked at as the session's own folder is. Where one
cannot be used the Send is refused, and nothing starts: no turn runs in fewer folders than its
list has. The `coding_error` then has the `folder_id` that it is about beside its `code`,
so an app can offer to take that one out of the list, where `remove` is `true`.

| `code` | `message` | `folder_id` |
|---|---|---|
| `folders_unavailable` | A session of this harness works in its own folder only. |  |
| `folder_kept` | This harness cannot take a folder away from a session once it has it. Keep it on the list, or start a new session without it. | yes |
| `access_required` | A folder for this session to work in is not allowed for Code. Allow it, or take it out of the list. Where it cannot be taken out, start a new session. | yes |
| `folder_unavailable` | A folder this session also works in is gone from that computer or is one Code never opens. Put it back, or take it out of the list. Where it cannot be taken out, start a new session. | yes |
| `vendor_config_changed` | The project's startup settings changed. Review them before a session goes on there. | yes |

Any other word for a folder, such as `folder_unreadable`, can come in the same way. A harness
reads startup settings from these folders too, so a change there is reviewed as one in the
session's own folder is (*Changed project startup settings*): call `coding_configuration` with
the `folder_id` of the refusal. A folder that access never covered has to be allowed before its
review opens. The session's own row says nothing of it: the refused Send is what names the folder. Access that is withdrawn from one of them ends a turn that runs
in it, as it does for the session's own.

The rest stays with the session's own folder: `coding_files`, `coding_changed_files`, `git` and
the recap. A step that touched a file in another folder names it as any file outside the
session's folder, by its own name alone.

See `fixtures/coding_folders.jsonl`.

### Requests that wait in a terminal

A session of Claude Code or Codex that the owner runs in a terminal can ask in
Fermix as well as there. Claude Code's do where that computer is set to, and
Codex's while Code is on. Every field here is an addition: an app that knows none
of them reads past it. Only the home's own computer carries these yet: a request in
a terminal of a linked computer does not reach the home's apps this way. A run with
no terminal, such as `claude -p` in a script, has no card, and neither has a session
inside the Claude desktop app or an editor's extension. The turn stays the
terminal's, so no turn, steer or Stop of Fermix's touches it.
`fixtures/coding_terminal.jsonl` shows one request answered from an app and one
whose answer is not confirmed, then a question answered, a plan approved, and a
rule read and saved.

*The row.* While at least one request waits for an answer, four fields differ
from those of any other session a terminal works in: `activity` is
`needs_answer`, `needs_input` is true, `active_turn_id` is the ID of the
terminal's turn as the computer observed it, and `allowed_actions` are `open`,
`history`, `answer` and `fork`. `holder` stays `external`, `restriction` stays
`external_writer`, and `started_at`, `ended_at` and the rest stay as they were.
The row stands first in the list with the others that need an answer. Once none
waits, `active_turn_id` is null again, and `activity` is `open_elsewhere` while an
answered one has yet to end. After that the computer's own look at who works there
decides again, as for any session: `open_elsewhere` once it has seen the terminal
at work and `idle` until then, though the terminal's turn goes on. While a request
waits, a turn sent there is refused `external_writer`, a rename `turn_active`, and
a Stop or a steer `operation_failed`.

*The cards.* `pending` carries them, the oldest first, and two asked in the same
instant in an order that every read has the same. Each has
`asked_in: "terminal"`, a field that no card of a turn Fermix runs has, and a
`turn_id` that equals the row's `active_turn_id`: all that wait in one session
are under one turn, until the last of them has ended. `item_id` is there and null:
the step mostly comes into the session only once the request is answered, so do not
look for one to mark as waiting. The reply itself names no
turn: `turn_id` is null on `coding_live` and absent on `coding_open`. `tail` stays
true, so an app goes on following the terminal's own steps, and `seq` does not
move with the cards. The terminal asks the same question all the while, and
whichever is answered first counts.

Each is the card that a turn Fermix runs has for the same request, so an app draws
it as it draws those. Only Deny and stop (`cancel`) is never there, since
there is no turn of Fermix's to stop, and no choice takes a `reason`. Of Claude Code its `kind` is one of `command`,
`edit`, `tool`, `question` and `plan`, and of Codex one of `command`, `edit`,
`permission`, `tool`, `elicitation` and `question`: a plan never comes from Codex. A
question has its `fields` and the choice Answer (`submit`). Claude Code's has Deny
(`deny`) too, and an MCP server's in Codex has Decline (`deny`), while a question of
Codex's own has Answer alone. A plan has Approve plan (`allow_once`) and Deny, and an
approved one gives the session back the mode it had before it planned. Any other has
its yes (`allow_once`), what the harness itself suggests with the request, if
anything: to allow such calls for this session (`allow_session`), or to save a rule
(`save_rule`), and its no last, which stands alone for a change whose files Codex did
not name. It can suggest several, so a card can carry more than
one `allow_session` and more than one `save_rule` choice, each with its own `id`: tell
choices apart by `id`, never by `kind`. With more than eight suggestions of Claude
Code's none is offered. As on every card, `requires_confirmation` is true on
`save_rule` and on nothing else, there are at most 16 choices and 12 fields, and a
field has at most 24 options. `detail` is never blank and no `blocked_reason` comes: a
request that a card could not show whole has none, and the terminal alone asks. What a
helper of a Codex session asks stands in that session, and its `detail` begins with who
asks.

Codex can ask a question and go on with its work, or end its turn on it. Such a
question waits until the owner answered each part of it, so several of them can wait
at once, beside a request that holds the turn or with no turn at work. The app's
answer is sent into the session as a message in Codex's own form for it, which names
the question: the terminal and the session's history show it as the answer, and every
other card stays. An answer given in the terminal ends the card of its question,
`allowed` by `terminal`. Any other message of the owner's there ends all that wait in
the same way, and Codex unloading the session ends them unanswered (`session_closed`).

*The answer.* `coding_answer` has its usual shape, with `answers` for a question
and, for a rule to save, the `confirmation_id` of its `coding_rule_preview`. The
card, its `digest` and its `turn_id` are checked. `expected_rev` is not, on
either of the two requests: the terminal's own steps can move the row while the
card waits, so a preview and the answer after it can name different revisions.
The proof works as ever only on that device, in that window, for that card and
choice, and `coding_rule_preview` is refused `already_resolved` once the card
takes no answer. Its other refusals are `changed_action` for another `digest`,
`invalid_choice` for a choice that is not the card's or saves no rule,
`wrong_turn` for another `turn_id`, `expired_decision` for a terminal's card while
nothing on the computer holds it, and `operation_failed` for an ID that is no card
of the session, or when what holds the card gave no reply. An answer that is
refused for what it holds, as with `answer_required`, `invalid_answer` or
`confirmation_required`, never reaches the harness, and the card still waits. A
terminal's card is answered from Fermix once: after one `coding_answer` was sent
on to the harness, a second, from this device or another, gets `already_resolved`
and never reaches the harness. The cards of one session can be answered in any
order. The reply waits until it is known what came of the answer, ten seconds and a
little more at most. Codex says so at once, and for Claude Code the session's own
file does:

- `accepted: true`: the answer was taken. For a rule to save, or one for the
  session, it says that the call ran on an allow, not that the harness kept the
  rule: an answer in the terminal that crossed it can leave no rule.
- `already_resolved`: the terminal, or another answer, was first, or the request
  has ended. Its `message` is "This request is no longer waiting for an answer."
- `outcome_unknown`: the answer was sent, and nothing has confirmed it within
  ten seconds, or the request ended meanwhile with nothing said of it. Its
  `message` is made with the harness's name, as in "Claude Code has not confirmed
  your answer yet. Look in the terminal." That is usual for a slow call of Claude
  Code's that only reads, such as the fetch of a page, of which it writes nothing
  until it has its result. Of Codex it is rare.

Show the `message` of these two as it is. A repeat of the request itself, with
the same `request_id`, is answered from its receipt and never reaches the card.
After `accepted: true` it is accepted again. After `outcome_unknown` it stays
`outcome_unknown`, with the general `message` of that code, even once the card has
ended: the session says what came of it. After a refusal, such as
`already_resolved`, it is `previously_rejected`.

*Not confirmed yet.* `unconfirmed`, beside `pending` and absent when empty, holds
each card that was answered and that nothing has confirmed, the oldest first in
the same order. An entry has `decision_id`, `turn_id` and `title` of the card,
the `answer` that was given, by the `kind` of its choice (`allow_once`,
`allow_session`, `save_rule`, `submit` or `deny`), `answered_at`, in Unix
seconds, and `message`, the sentence of `outcome_unknown`. Show the sentence for
as long as the entry is there and keep nothing of it: a second device and an app
that connects again read the same. It offers no answer, and does not say which
of the owner's devices gave the one it has. Such a card does not make the row
need an answer. It stays in the list until its one ending, which comes about ten
minutes after the answer at the latest.

From the moment an app's answer is sent on until it is confirmed or in
`unconfirmed`, ten seconds and a little more at most, the card is in neither
list. Show nothing for it: the app that answered waits for its reply, and any
other shows the session as the terminal's turn, or its other cards.
`coding_decision` for a card answers it whole only while it is in `pending`:
after an answer it is refused `already_resolved`, and once it has ended
`expired_decision`. One that the terminal is just seen to decide stays in
`pending` a moment longer, until its ending, and is refused `already_resolved`
the same way.

*The changes.* Each change of either list moves the row's revision and sends a
`coding_changed` with the `task_id`, followed by `coding_rows` as ever: when a
request comes, when an answer to it is sent on, when that answer enters
`unconfirmed`, and when the request ends. `status` is `needs_input` while another
card of the session still waits in `pending` and `resolved` when none does. A
request ends once, and the change that tells it carries three fields more:
`decision_id`; `outcome`, `allowed`, `denied` or `unanswered`; and `by`, `app`
for an answer from an app of this Fermix or `terminal` for one given in the
terminal's own session, or in an app of another Fermix on that computer, absent
when `unanswered`. `unanswered` says that nobody's answer is
known: the terminal's turn ended or was stopped first, the request timed out,
the ten minutes ran out, the computer no longer asks Fermix, or its connection to
Codex was lost. A request of Codex's that still waits then comes back as a new card
within seconds. No list keeps what has ended: an app that was away reads the session
again, and the step in its history says what became of it. A line that the terminal's
turn writes while a card waits moves the row only when what the row shows changes, as
ever.

*Inbox and alerts.* A request makes its entry in the inbox and its alert as any
card does, and both are withdrawn as soon as it can no longer be answered from
an app: with an answer from one, confirmed or not, with one in the terminal, or
unanswered.

### Files with a message

While the home's media store runs, the target for the home's own computer
carries `attachments` with `max_files` (8) and `max_bytes`, the bound
`server_hello.attachments` names. A linked computer never offers it.
Hand each file to the home on the owner's chat stream (`attach_file`) and
wait for `present`. Then list up to `max_files` distinct attach IDs in
`attach_ids` on a `start`, `build`, `continue` or `fork` turn. `text`
stays required. The attach IDs are part of the request's identity.
Steering carries text only.

The executor copies and checks every file before the turn starts, and a
refusal starts nothing. `attachments_unsupported`: this target or its
store cannot take files. `attachment_missing`: the home
no longer holds a named file, so attach it again. `attachment_invalid`:
too many files, a repeat, or a file the chosen agent cannot take, named
in `message`. Send again with a new request ID.

A PNG, JPEG, GIF or WebP, recognized by its bytes, reaches the agent as
a picture. Codex takes still pictures. Claude takes pictures of up to
7.5 MB and 8,000 pixels a side, 20 MB in one message. Any other file is
named after the message text with the path of the executor's copy, which
keeps the name the app gave the file and which the agent reads without
asking. The copies last as long as the turn. An attach ID stays usable while the home
keeps the file, so a later message can name it again.

### Changed project startup settings

When a row has `configuration_pending` or an operation returns
`vendor_config_changed`, call `coding_configuration` with its approved
`folder_id`. The executor returns `revision`, `pending`, `changes` and a
`digest`. Each change names a project-relative file or group, its source
and whether it was created, modified or removed. No settings contents,
credentials or machine paths are returned. For a folder in a linked git
worktree the personal settings of the repository's main checkout count too,
since Claude Code reads them in every worktree. That one file is named
`.claude/settings.local.json (main checkout)`. Review the named files on
the computer. An exact revert clears the warning on inspection.
For `config_unverifiable` or `config_too_large`, resolve unreadable files,
out-of-project links, or an incomplete scan on the host, then inspect again.
The app cannot accept an incomplete fingerprint.
What a turn, or a chat's or job's run, still at work has made of these files
counts too: until the review, nothing new starts in the folder, and its
running turns take no steer or answer.

For a change the owner trusts, send `coding_acknowledge` with the same
folder and digest, the returned revision as `expected_rev`, a fresh
request ID and the current action window. A change to the files, grant,
actor or computer requires a fresh review. A review waits for no session or
run: those at work in the folder go on from what was accepted, and a later
change is a new one. Acceptance never answers a permission card,
marks a notice read, changes the chat approval or launches another turn.
Fetch fresh options before the next explicit Send.

### Agent choices and login

Read `coding_options` with the displayed folder and vendor, adding the
task ID for a continuation. Return the exact `policy_revision`
on a native Send. Use only the offered model, effort and permission IDs.
An effort's `name` is the word to show, such as `Extra high`; its `id` is
what to send.
Every model row in `coding_options` names one model. At most one row is
`default`: the one that runs the model the agent itself runs when a launch
names none, as its own settings say, so an app starts a new session on that
row and shows which model it is. Where Codex's settings name no model, it is
the row Codex marks as its default. Claude Code also lists a row called
Default, which names no model and is not offered. With no row `default`, no
row runs the agent's own model: an app selects none, and a new session's Send
without a `model_id` runs that model.
Every row also carries `overflow`. A row whose
`overflow` is true goes under a "More models" submenu and every other row
stays on top, in the order given; an app reads every page before it
decides, and leaves the submenu out when no
row has it. The `default` row and a session's model are never `overflow`.
Claude Code's `overflow` is the CLI's own; for Codex, the newest version of
each model line stays on top.
For a session, `effective_model_id` is the `id` of the row it runs, absent
when no row runs its model, and `effective_effort_id` the `id` of that
row's effort its latest Fermix turn was sent, absent when it was sent none
or the session has changed model in the terminal since:
an app checks that row and effort in its menu, and draws nothing checked
for an absent one. They are the same on every device. To change only the
effort send the new `effort_id` with that `model_id`. A Send without a
`model_id` keeps the session's model and effort; one with a `model_id` and
no `effort_id` runs at that model's own default effort.
`ultracode` is Claude Code's own Ultracode switch for one session, on or
off at any effort; it is not an effort. `coding_options` carries it only
while the computer's Claude Code offers the switch, so an app draws the
switch exactly when the field is there. Codex has none, and neither does a
computer whose engine or Claude Code is too old for it. Its value is the
switch's position now: what the session's latest Fermix turn was sent, the
same on every device, and before one, what Claude Code itself has in
effect, which the owner's own Claude settings can turn on. On a `start`,
`build`, `continue` or `fork` turn, send `ultracode` only when the options
for it carried the field, with the position the owner chose. A Send without
it runs at the position the options show; a fork starts from its source's.
A Send that names it where it is not offered, on or off, starts nothing and
answers `ultracode_unavailable`.
`fast` is the harness's own fast mode: the same model, quicker, for more of the
plan or for money. To an app that said `fast_v = 1`, each model row that has it
carries `fast`, with `note`, what the harness itself says it gives and costs, to
show as it is; the note is left out where the harness says nothing of it. Draw the
switch exactly when the chosen row has `fast`, and no switch for another row. Where
any row has it, `coding_options` carries `fast` too, on every page: the switch's
position, `true` or `false`. It is what the owner last chose for the session, the same
on every device, and while they have chosen nothing, what their own settings of the
harness have in effect now; a fork starts from its source's choice. It stays as the
session moves to a model without fast mode and back. On a `start`, `build`, `continue`
or `fork` turn, `fast` names the position the owner chose. Send it only where they
moved the switch, since it stands for the session from then on. A Send without it runs
at the one the options show. Fermix always tells the harness which,
on or off, for a model that has it, and nothing for any other. A Send that names
`fast`, on or off, for a model without it starts nothing and answers
`fast_unavailable`. An app that does not say the word gets neither field, and its
Send keeps the position. A linked computer of an older engine has none of this: its
options carry no `fast`.
A session Fermix keeps loaded after its turn answers from the settings it
runs its next turn with, while its CLI stays signed in to the account it
loaded under; after a switch the next Send loads it afresh, and so does one
after another app ran a turn in a Claude Code session meanwhile, so the
answer knows that turn. When the computer cannot read the agent's
settings, the read answers `unverified_cli` for a fault of the CLI's own,
such as an exit, a refusal or no answer, and the worker's own word, such
as `worker_unavailable`, only for the coding worker; the computer's log
names the step and the reason.
A stale option requires a fresh preview.

The computer keeps what an agent said of its models, permissions and
settings in a folder, so neither reading the options again nor a Send waits
for the agent to say it again. It asks again once anything that answer came
from has changed: the program, the settings of the owner, the project or an
administrator, the folder or the account. An answer more than ten minutes old
is still given, and the agent is asked again behind it.
A harness that says its models only as it opens a session is not started to ask.
Its `models`, and its `permissions` where it has any to choose, are what it
offered with the last turn on that computer, under the account signed in now.
Until there was one, `models` is empty and the harness's own settings are the
one choice of permissions.
The computer also keeps the account it last found the agent signed in to. A
read of the options goes by that account at once and has it checked behind
the answer; with none kept, as after Fermix starts or the program changes, the
read waits for the check. A Send and a `coding_permission` always wait for a
check of their own, except where Codex's sign-in file shows that nothing
changed. A check behind a read that could not finish changes nothing and tells
nobody, so a Send can be refused where the menu showed its choices.
When the agent then says something else, a turn finds that such a harness offers
something else, or the check behind a read finds another account or none,
`coding_options_changed` names the `executor_id`, the
`agent` and the `folder_id`: read `coding_options` again for that agent in that
folder, for a session there too, before the menu is used. That read answers
for the account signed in now, or with the error a Send would get, such as
`signed_out`. Missing the frame is safe: a
choice from the old menu answers `stale_options`. A turn that fails with
`model_unavailable` or `incompatible` shows the answer was wrong, so the
computer drops it: read the options again after one.

Saving `coding_permission` updates only that agent's future default on that
host.
An existing session keeps its effective policy. A question that permits
multiple selections accepts an array of unique option IDs. Where a field has
`free_text`, a reply that the owner typed goes as one string, in place of an
option's ID or of that array.
A field with `required` false may stay empty: say so beside it, and leave it out of
`answers` while it is, and `answers` out while every field is. Any other field needs
an answer, one without `required` too. A field that takes a number says so in its
`label`; a reply that is none is refused `invalid_answer`, and the card stays open.

The `binding` in `coding_options` includes computer and binding revision,
agent, folder and grant revision and, on resume, task and revision. Show a single Permissions control. Each `permission_fields`
entry supplies `id`, `label`, `applicability`, `editable`, `reason`,
`choices`, `reported` (host), `requested` and `effective` (verified
session). Unknown values are null. Show the Bash sandbox and network
state as reports only. Codex's first field is its `mode`, Default or Plan, where its
program has one: every combination of the others comes in both, and in Plan Codex is told to
change nothing, whatever the access. A Codex without the mode has no such field. A session
or a default chosen before it had one goes on in Default. Each choice names the `permission_ids` of complete
compatible combinations. Intersect them with the selected model's
`permission_ids`. Send one offered combination, never field text or flags.
Every such list is in one order, the usual combination first: what the host's own settings
say, then Default before Plan and You before Auto-review. So where the owner chose one part
and left others open, the first combination of the model's that fits fills them.
At Send the host checks the choice against the options as they are then, and
the agent holds the turn to its own policy and models when it starts.
In a session, `selected_permission_id` names what Fermix last ran it with. One
Fermix has yet to run starts on what another app, such as a terminal, ran its
newest turn with, where that is one of the choices offered; the owner can pick
another, and once Fermix has run the session their choice stands. When that app
changes it first, the options are `stale_options` at Send.
A harness can have no menus. Empty `permission_fields` means that it has no
permissions to choose from: show no permission control, and send a start, or a
message to one of its sessions, with the `policy_revision` and no
`permission_id`. Its `selected_permission_id` is null and asks for nothing. Empty
`models` means no model menu, and a turn names no `model_id`.
Where there are `permission_fields`, a null `selected_permission_id` requires a
deliberate choice. This can
happen when what the session ran with is not known or not offered, as full
access never is, or a restriction invalidated an existing preference. Never
assume a terminal's mode from the default for new drafts.

`coding_options` accepts the last page's `next_cursor` as `cursor`. A
changed policy or model list invalidates it. On a task, `model_state` is
`pending`, `confirmed` or `unknown`. A selected alias and a resolved model
can differ. Only the provider's observed model establishes confirmation.
Each model id an app may show comes with `<field>_label` beside it
(`model_label`, `selected_model_label`, `effective_model_label`,
`observed_model_label`, `requested_model_label`): the vendor's own name
for that model as the computer's CLI last listed it, or the id itself
when it never listed it, and null with a null id. Draw the label and keep
the id for matching. A session's row changes, at its revision, when the
CLI first names one of its models or changes that name, so a page read
before the CLI listed its models catches up.

An explicit `coding_check` reports the installed version and, when
known, a workspace or masked account label. Fermix sets no version
limit: any installed release is offered, and a reply Fermix cannot take
fails its turn on the word for what went wrong: `incompatible` when the
CLI does not confirm the model or permissions asked, `folders_unconfirmed`
when it does not confirm the folders the session works in beside its own, `binding_mismatch`
when it opens another session or folder, and `unexpected_turn` when it does
anything else Fermix does not expect, such as a turn of its own. Code
follows whatever account the CLI is signed in to; switching accounts
never pauses Code or hides a session. A sign-out between two accounts
keeps every session listed, readable and watched, and the next sign-in
goes on with no app action. A sign-in check that cannot finish changes
nothing and runs again at the next sign-in change or Check. Fermix never
switches the CLI's account itself.

Codex asks OpenAI for its account over the network, which can take many
seconds. An options read and a Send take its last ready answer
while the sign-in file and the Codex program on that computer are unchanged,
and ask again once either changed, once a turn or a check found Codex signed
out, or when no file holds the sign-in. `coding_check`, `coding_refresh`
and `coding_continue` always ask, and Claude Code is always asked.
`coding_refresh` and `coding_continue` ask both agents at the same time.
What one finds counts at once, whatever the other does: its sessions reach
the list as row changes while the other is still asked. The reply names
both. An agent whose check did not finish, or whose answer the computer
could not take in, reads `worker_unavailable` there, which says nothing of
its sign-in, and only a request that took in no answer at all is an error.
So send `coding_list` beside `coding_refresh`, never after it.

An agent whose CLI ended with an error, or ended before it answered, adds
`vendor_message`: the last thing it wrote, its keys hidden, at most 500 bytes
with the end kept. A CLI that does not run until it is updated says so there.
Show it as the harness's words, beside what you draw for `state`, never as
Fermix's. It comes on the `agents` of `coding_continue_result` and
`coding_refresh_result` and on the one agent a `coding_check` answers, and is
left out where there is none: a CLI that ended well has none, also where Fermix
could not read its answer, and neither has the agent of a finished sign-in, which
is ready. Each of these requests asks the CLI again, so the words are those of
the check just made. `coding_hello` and `coding_targets` carry none, and no
notice and no push does. A linked computer's come from that computer: one of an
older engine sends none, and a home of an older engine passes them on to the app.

To an app that says `usage_v = 1` an agent can add `usage`: what its harness says is
left of the owner's plan, in the harness's own numbers. For any other app none of what
follows happens: no harness is asked of a plan on its behalf, no answer to it has
`usage` or takes longer for it, and it is sent no frame of it. The limits that a
refused turn ran into are apart from this, and told to every app (`limits_reached`,
*How a turn failed*). Fermix adds nothing up and estimates nothing. `state`
is `read`, or `unreadable` where the harness gave no answer, or one that Fermix
does not know. An unreadable one has no `limits`: draw no number, also none of an
earlier answer, and say that it could not be read. `read_at` is when, in Unix
seconds. Each of the `limits` has:

- `length`, the length of time it covers, in words to show as they are (`5 hours`,
  `Week`);
- `model`, the shown name of the one model, or the one family, that it is for. It
  is left out where the limit counts for every model;
- `used`, the share used, of 100;
- `opens_at`, when it opens again, where the harness says so;
- `mark`: `ok`, `close`, or `used_up` where the harness will not go on. Go by the
  mark and never by `used`: each harness marks its limits by a rule of its own, and
  a full one that paid use carries on past is `close`.

No turn is refused, held or changed for any of it.

It comes on the `agents` of `coding_continue_result` and `coding_refresh_result`,
on the one agent a `coding_check` answers, and on `coding_options_result`, for the
agent whose choices it gives, on every page of them. There alone a limit with a
`model` has `model_ids` too: the `id` of each model row it counts for, whichever
page that row is on, and none where the harness does not say which. A limit counts
for the chosen model when it has no `model`, or when its `model_ids` has the `id`
of the chosen row. Any other counts for another model: list it by its name, and
never show it beside the chosen one.

`usage` is left out where the harness has no such question, where nobody is signed
in, where the account pays for what it uses (`billing` `api`), and from the options
until the harness has answered for the first time. An agent that reads `unverified` or
`worker_unavailable` has none either. A check that could not finish says nothing of the
plan: what is kept stands, no `coding_usage_changed` comes for it, and the app keeps the
numbers it draws. `coding_hello`, `coding_targets` and the agent of a finished sign-in
carry none. A linked computer's is of the account signed in there. One of an older
engine sends none, and so does one whose home is of an older engine: that home has no
app that said `usage_v`, and no word for it on the link.

A harness is asked only about an account that is signed in with a plan, and only as one
of these requests comes in, or once for a turn that a limit stopped, or may have (*How a turn
failed*). It is asked one question at a time, and its last answer is kept for the next.
There is no timer, so an app that shows the numbers sends the request:

- `coding_options` for the chosen agent: as the message box that has the menu of
  harnesses is shown, when another harness is picked, and when it comes back on show
  with choices a minute old or older. It waits for no harness: it gives what is kept,
  and where that is more than a minute old, or nothing is, the harness is asked behind
  it.
- `coding_refresh` as a page that lists the harnesses opens. It takes what is kept
  for up to a minute, and else asks and waits up to 20 seconds for the answer. Where
  an older answer is kept it asks beside the account check, and where none is, after
  it. `coding_continue` does the same.
- `coding_check` for the owner's own "check again". It asks whatever is kept, after
  the account check.

None of them fails for it: a question that failed, or took longer, is `unreadable`
there.

Whenever what is kept of a harness's plan draws something else than before,
`coding_usage_changed` names the `executor_id` and the `agent`, with the new `usage`
as an agent has it, without `model_ids`. It comes once for each change, whoever asked,
the first answer included, and never for a later `read_at` alone. It has no `usage`
where nothing is kept any more, as when that account is signed out or another one is
found: take the numbers away. An app that refreshed gets the answer and the frame,
with the same numbers, in either order.

Draw the frame's `usage` on that agent's row, and where the app shows what is left
for that agent. For a message box with that agent chosen, read `coding_options` again:
it gives the same numbers with their `model_ids`. Meanwhile the choices stay on screen
and Send stays as it is, for the frame changes no choice and no `policy_revision`.
Where such a read is under way already, read once more after it. A missed frame is
safe: the next request brings the same.

When Codex is asked, its account and
each page of its models may take up to 30 seconds. A request that may ask
an agent (`coding_continue`, `coding_check`, `coding_refresh`,
`coding_options`, `coding_commands`, `coding_rewind`, `coding_goal`,
`coding_permission`, `coding_turn`) can take up to 330 seconds on a linked computer. A rename there can
take up to 60 (*Projects*) and any other request 30. The home waits two seconds beyond each, so keep a
request pending that long before calling it lost. One takes longer:
`coding_dictation_finish`, up to 15 minutes for the transcript.

The executor compares known issuer deadlines during ordinary metadata
repair. It emits one attention item in the final seven days or on confirmed
sign-out, for the account the CLI is signed in to now; signing in to
another account withdraws the old one's. Every check that asks the CLI,
an options read's and a Send's included, records what it
found, so a switch no sign-in file shows, such
as Claude Code's in the macOS keychain, moves the alert too. Every warning is tied to one
current incident. A verified
recovery withdraws that incident. A sign-in alert directs the owner to the
provider on the named computer even if it has no associated task. A
missing deadline conveys no assurance of uninterrupted service.

On `coding_open` and in each `coding_details` entry, `failure` is the
stable reason, one of the words in *How a turn failed*, and
`failure_message` is safe to show beside the computer
name. `vendor_message`, null when nobody gave any, is one line of at most
500 bytes that Fermix did not write: the provider's own words for that
failure, or the CLI's own, which stand beside `incomplete_result` as the last
it wrote on its error output before it closed, such as that it must be updated
before it runs, and beside `invalid_event` as the line Fermix could not read.
Fermix hides the keys it knows by their shape in the CLI's own words, and of
more than fits it keeps the end. Any `failure` can have words, and any can have
none. Choose the icon and the alert from
`failure`, never from the words, and show the words as the harness's, never as
Fermix's. No notice and no push carries them. Beside a `failure` of `quota` or
`rate_limited` there can be `limits_reached`, the limits of the plan that are used up
(*How a turn failed*). A Claude Code turn whose login is
missing or expired fails `signed_out` like a Codex one, and a missing
cloud credential `authentication_required`.
Treat `signed_out` and `authentication_required` as account issues.
`forbidden`, `rate_limited` and `quota` have separate recovery steps.
A retry or native authentication recovery progress item does not mean
the turn failed. Show sign-in alerts only for
the current incident. Checking the account never resends a prompt or
changes the outcome of an earlier turn.

`recovery = "device_code"` says that the app can begin the agent's sign-in, by
either method below, which a computer the owner runs does for Codex. It takes
`coding_login_begin`, `coding_login_status` and `coding_login_cancel` in one
action window. Only the status request returns a challenge. Keep it in
volatile memory and cancel on revocation.

- **With a code**: `coding_login_begin` without `method`. The status gives a
  `url` and a `code` that the owner enters there, on any device.
- **In the browser**: `method: "browser"`, for a desktop app. A phone is
  refused `login_unavailable`. The status gives `method: "browser"` and a `url`
  of `https://auth.openai.com/oauth/authorize`, with no code: check it and open
  it in the owner's browser. OpenAI then sends the browser to the `redirect_uri`
  in that `url`, an address on the browser's own computer
  (`http://127.0.0.1:1455/auth/callback`; port 1457 and the host `localhost`
  are the others it can be). The begin's `callback` says who listens there.
  `cli`: Codex does, on this same computer, and the app only opens the page.
  `app`: Codex runs on another computer, so the app listens at that port on
  127.0.0.1 before it opens the page, and hands the answer over.

`coding_login_callback` hands it over: `query` is the raw query string the
browser asked for, without the `?`, with the `login_id` and the revision of the
begin. Take only a `GET` of that path whose `state` begins with the `state` in
the `url`, since any page can make a browser ask for it: answer another with an
error and listen on. An answer that carries `error` goes the same way. It is
`received: true` once it is on its way to Codex, which alone can redeem it; a
second one is `received` too and goes nowhere. Hand it over as it came: a stray
byte in `query`, which no URL may hold, is percent-encoded on its way to Codex
and never refused. `login_mismatch` says that it
answers another sign-in, and this one waits on. `not_found` says that the
sign-in is over. On any other error, or none, send the same `query` again
under a new `request_id`, after a reconnect once `coding_login_begin` has
answered: the browser asks only once. What Codex makes of the answer comes by
the status: `login_failed`, or the agent signed in. Where that port is taken on
the app's computer, cancel the sign-in and say so before any page opens.
`fixtures/coding_sign_in.jsonl` is such a sign-in.

The owner leaves the app for the vendor's page, which can end its connection:
the sign-in waits on for ten minutes. Back in the app, ask
`coding_check` first: a ready agent needs no more. An answer of `unverified`
or `worker_unavailable`, whose `recovery` is null, says nothing about the
sign-in that waits: keep it and ask again. Otherwise `coding_login_begin` from
the same device by the same method in a new window answers that same `login_id`,
and the window before it no longer finds it. Its status gives the
same code or page with the seconds it has left, or the signed-in agent if the
owner finished meanwhile. A sign-in that failed, or whose end a status told,
makes way for a new one. Another device is refused `login_pending` while a
sign-in waits, and so is the same one by the other method, and until the CLI has
given its code or page or let go of one. A
`coding_login_cancel` is answered once the CLI has let go, which can take
seconds, with `not_found` where the sign-in ended by itself first. Revoking a
device cancels the sign-in it began, also on a linked computer if that is
reached then.
When recovery is `host`, direct the owner to the named computer and
the vendor CLI. Never ask for credentials in a draft or chat. On the target
that says `this_computer`, a desktop app can open a terminal with the CLI's
own sign-in: it asks its own computer's engine for the command
(`computer.sign_in_command` in the management protocol) and then
`coding_check` until the agent is signed in.

### How a turn failed

A turn that did not complete names why in `failure`, on `coding_open`, in
each `coding_details` entry and on a `warning` item: one of the words
below (`coding_failure` in `coding.schema.json`), with `failure_message`,
its sentence, beside it. Earlier engines sent no sentence on a `warning`
item. `message_unread` is no turn's: it is only ever on a `warning` item, for
a steer. A stopped turn says who stopped it (`owner_stop`, `access_revoked`, or `engine_stopped` when Fermix stopped or
restarted on that computer while the turn ran or waited to start), or
`start_failed` when the computer lost it before the agent started, and an
`unknown` one what the computer lost (`worker_lost`, `cleanup_unconfirmed`,
`stop_unconfirmed`): an engine that was killed leaves `worker_lost`. A turn
whose access the computer's coding database could not check fails
`store_unavailable`, never `access_changed`. The computer checks access
again as a turn starts, before it sends the prompt, and before each steer,
rule preview or answer: `access_changed` means the folder moved, went or became one
Code never opens, or its grant was withdrawn or changed, and for a turn that
starts or sends its prompt also that the project startup settings changed. A
steer, preview or answer says `vendor_config_changed` for that one: review the
settings, then send it again. A persistent rule the owner confirmed in a turn
of that folder, saved by the agent exactly as previewed, is not a settings
change for any session there, nor at the end of a turn. A folder it may not read there, such as behind a
permission error, fails the turn `folder_unreadable`. Any other fault, such
as project startup settings it cannot verify, fails it `launch_failed` as
it starts and `input_failed` at the prompt, and the computer's log names
the fault; a steer or an answer refused there answers the fault's own
code, such as `folder_unreadable` or `config_unverifiable`. No other word is sent: a reason the computer has no word for arrives as
`operation_failed`, and the computer's log names it. That holds for a turn
recorded before this list too: a stored word the list does not name is
read as `operation_failed`. Choose the icon and
the alert from `failure`, and draw a word this table does not list, from
a later engine, as a failure with no recovery of its own. An account issue
also raises a sign-in notice.

A turn that its harness refused at a limit fails `quota` or `rate_limited`,
and neither word says which limit that was: a harness can have one of them
for a plan that is used up and for too many requests at once. So once such a
turn is over, the computer that ran it asks the harness what is left of the
plan. Where that says so, the turn has `limits_reached`, on `coding_open`, in
its `coding_details` entry and in the `turns` of a `coding_history` page, and
never on a `warning` item: each limit that was used up then and counts for the
model the turn ran on, in the harness's own order. Each is a limit as an
agent's `usage` has it (*Agent choices and login*): its `length`, `used`, a
`mark` that is always `used_up`, `opens_at` where the harness says when, and
`model` only where it is that model's alone.

Every app gets it, whatever it said of `usage_v`. Where it is there, say each
limit and when it opens in place of the advice in `failure_message`, which
knows of none, with the `vendor_message` beside it as ever. Show them all: two
that are used up open at different times.

It is left out where nothing is named, never empty and never null: no limit was
used up, the harness gave no answer, or none that Fermix knows, it has no such
question, or the account has no plan or is no longer the turn's. A used-up
limit of a model that is not provably the turn's is not named either. Then say
what `failure_message` and the harness's words say, and never work out a limit
or a time from them. It is a record of that moment: no later answer moves it,
and one that has opened since stays on its turn.

A program can also end such a turn as if it were done, with words of its own that
used no model. The harness is then asked before the turn is told: it runs until the
answer is there, and ends `quota` where the plan is used up, or `completed` where it
is not, or where no answer came.

A turn that its harness refused is told as failed before the harness is asked.
Either way the limits are kept once the turn is told, so the first read of it can
have none. Once it has them, the session's row changes, at the `revision` it had
and with nothing else new to it. So while the newest turn shown is a `quota` or a
`rate_limited` one without `limits_reached`, read the session again with
`coding_open` when its row changes. A linked computer's come from that computer:
one of an older engine names none, and a home of an older engine passes them on.

| `failure` | `failure_message` | Account issue |
|---|---|---|
| `signed_out` | Sign in to the coding CLI on the selected computer, then check again. | yes |
| `authentication_required` | Check the CLI account on the selected computer before resuming. | yes |
| `forbidden` | The provider denied access. Check account and workspace permissions. |  |
| `quota` | The provider’s usage or spending limit was reached. Check the plan before sending again. |  |
| `rate_limited` | The provider is rate limiting this request. Check usage before trying again. |  |
| `provider_busy` | The provider could not serve the request. Check the last result before retrying. |  |
| `context_full` | The provider’s context is full. Review the last result before continuing. |  |
| `model_unavailable` | The model is unavailable. Review the choices for this session. |  |
| `sandbox_unavailable` | The provider reported a sandbox error. Check its setup on the execution computer. |  |
| `incompatible` | The CLI did not confirm the chosen model or settings. Refresh the session options. |  |
| `unexpected_turn` | The CLI did something Fermix did not expect, so the turn was stopped. Check for partial changes before continuing. |  |
| `external_writer` | This session is active elsewhere. Follow it here and answer where it started. |  |
| `held_elsewhere` | This session is open in a terminal. Fork it, or close it there to continue here. That can take up to a minute. |  |
| `unsupported_decision` | This request needs attention in the provider’s own interface. |  |
| `input_failed` | The harness could not receive the prompt. Check the session before retrying. |  |
| `native_error` | The harness reported an error. Check its history on the execution computer. |  |
| `not_compacted` | The session was not compressed. It is as it was, and you can go on with it. |  |
| `folders_unconfirmed` | The CLI did not open every folder this session works in, so nothing was sent. Update it, or go on without those folders. |  |
| `not_rewound` | The session did not go back to that message, so yours was not sent. The session is as it was. |  |
| `files_not_restored` | The files were not given back. The conversation is as it was, and you can go on with it. |  |
| `files_partly_restored` | Some files were not given back, because each is a link now. The others were, and the conversation is as it was. |  |
| `owner_stop` | You stopped this turn. Check for partial changes before continuing. |  |
| `access_revoked` | Code access was withdrawn. Check permissions on the execution computer. |  |
| `engine_stopped` | Fermix stopped or restarted on that computer, which ended this turn. Check for partial changes before continuing. |  |
| `access_changed` | The project, its settings or its access changed, so Fermix did not send this. |  |
| `folder_unreadable` | That computer could not read this folder when it last looked. Refresh to check again. |  |
| `stale_spec` | The approved specification changed. Review the current file before building. |  |
| `binding_mismatch` | The CLI opened a different session. Check the original session before resuming. |  |
| `cli_unavailable` | Install the coding CLI on the selected computer and check again. |  |
| `launch_failed` | The harness could not start. Check the CLI and project access. |  |
| `invalid_launch` | Fermix could not prepare the harness’s launch. Check the CLI and project on the execution computer. |  |
| `start_failed` | The harness did not start, so nothing ran. Send it again. If it still does not start, check the CLI on the execution computer. |  |
| `unsupported_platform` | This computer’s system cannot run harnesses for Fermix. Use a Mac or a Linux computer. |  |
| `open_failed` | Fermix could not ask the CLI to open the session, so your message was not sent. Send it again. |  |
| `handshake_timeout` | The CLI did not open its session in time, so the turn was stopped. Check the CLI on the execution computer. |  |
| `resume_unconfirmed` | The CLI could not verify this saved session. Check its account, folder and active terminal. |  |
| `invalid_event` | The CLI returned an unreadable event. Check its version on the execution computer. |  |
| `incomplete_result` | The CLI closed without a final result. Check for partial changes. |  |
| `output_limit` | The harness’s output passed its limit, so the turn was stopped. Check for partial changes. |  |
| `subscriber_stalled` | Fermix fell behind the harness’s output and stopped the turn. Check for partial changes. |  |
| `input_stalled` | The CLI stopped reading what Fermix sent, so the turn was stopped. Check for partial changes. |  |
| `port_closed` | The CLI closed its input before the turn ended. Check for partial changes. |  |
| `invalid_input` | Fermix could not pass its input to the CLI and stopped the turn. Check for partial changes. |  |
| `timeout` | The harness ran past its time limit, so it was stopped. Check for partial changes. |  |
| `cancelled` | The work was cancelled before it finished. Check the execution computer before trying again. |  |
| `worker_lost` | Fermix was interrupted while this ran. Check for partial changes before continuing. |  |
| `worker_unavailable` | Fermix cannot run harnesses on this computer right now. Restart Fermix there and try again. |  |
| `store_unavailable` | The coding database is unavailable on this computer. Check the engine before continuing. |  |
| `transport_timeout` | Fermix lost contact with the harness. Check for partial changes before continuing. |  |
| `cleanup_unconfirmed` | Fermix could not confirm that the harness stopped. Check the execution computer before continuing. |  |
| `stop_unconfirmed` | Fermix could not confirm the stop. Check the original computer. |  |
| `answer_unconfirmed` | Fermix could not confirm that the harness got your answer, so the turn was stopped. Check for partial changes before continuing. |  |
| `pending_decision` | The harness stopped with a request still unanswered. Check for partial changes before continuing. |  |
| `message_unread` | The harness did not read this message before its turn ended. Send it again if it is still needed. |  |
| `too_many_decisions` | The harness asked for too many answers at once, so the turn was stopped. Check for partial changes before continuing. |  |
| `operation_failed` | Code could not complete this request. Check the session status. |  |

### Projects

Page `coding_projects` separately for each authorized executor. Merge rows
by project ID inside the home. `coding_project_create` requires a name,
its `label`, and an approved folder. Approving a folder of a Git checkout
makes a project named after it; creating one there while the owner has
changed nothing of it names that project and answers its ID, so approving a
folder and creating its project makes one. Creating one there after that
project was removed answers the same ID again, so the folder's sessions are
in it. Attach or detach additional destinations, select
one as default, rename or remove a project at its current revision.
Changing a name preserves its identity. Project membership grants no
folder access. A row also says whether the project keeps recaps (`recaps`,
*Recaps*).

`projects_rev` is in each `coding_projects` reply and in each target of
`coding_hello` and `coding_targets`. It is opaque, and the same exactly while
every page of the projects for that computer reads the same: page them again
when it changes, and only then.

Pass the project ID and `project_revision` on first Send from the
project. The home checks the destination and the executor checks the
folder grant. The receipt preserves the project ID at creation.
`coding_update` can change title, pin, archive or grouping on an idle
task. Set `ungrouped` to true to clear its explicit assignment. Use
the same task ID for filtered lists and All. A `title` reaches the CLI's
own session first: Codex's thread list shows the same name, and Claude
Code keeps it as the session's title, though its interactive `/resume`
picker lists only sessions first started at its terminal, never one Code
started. The task's title changes only once the CLI has taken it; an
update without a `title` starts no CLI. The revision and
any turn are checked before the CLI is asked: once the CLI has the name,
the update is written with it whatever changed the task meanwhile, and
the CLI's own write of the name shows no other app at work and moves no
`updated_at`. A refused rename changes nothing in the update, its pin,
archive or grouping included. `stale_revision` means the task changed,
and `stale_or_active`, for a task whose CLI holds no session yet, that it
changed or a turn began; `turn_active` that a turn or another rename runs
or starts there, or that a request of a terminal waits there; `not_found` or a
folder's word (`folder_unavailable`,
`folder_unreadable`, `folder_changed`, `protected_root`,
`invalid_folder`, `folder_too_deep`, `invalid_git_directory`) that the
task or its folder cannot be used; and `driver_unavailable` that the
rename could not hold the session. For a Claude Code session, which the
CLI resumes in its folder, `external_writer` means another app works in
it (one holding it at its prompt does not refuse), and
`vendor_config_changed` refuses it as it refuses a Send. `rename_refused` means the CLI answered the name with an error,
and `cli_unavailable`, `unverified_cli`, `resume_unconfirmed` or
`worker_unavailable` that the CLI could not be asked. While a Claude Code
session's rename runs, a Send to it is refused `turn_active`; a Codex
rename names the thread outside its folder and refuses nothing beside it.
A session whose CLI has not yet named a session of its own is renamed in
Code alone. A rename on a linked computer can take up to 60 seconds
(*Agent choices and login* has the other waits).

### Stream positions and usage

`coding_changed` with a progress position wakes an open reader. Pull
`coding_live` after the last applied position. Positions belong to one
turn and one display class. Never share them between phone and desktop.
Replace a partial item with the same item ID, then replace it by its final
form. An item from a Fermix turn carries `phase`: `started` when a call, a
helper or a Codex item begins, `partial` while a reply, plan or summary
streams, and `final` once it is whole; an item a tail read carries none.
A `progress` item's `phase` says what the turn is doing instead:
`thinking`, `retry` when the agent's request to its provider failed and it
tries again, or `auth_recovery_started` and then `auth_recovery_completed`
while Codex renews its sign-in. A reply Claude streams is a partial `reply` with no `item_id`, which
the reply's final form, with its `item_id`, replaces; an item that comes
after the owner's accepted steer is a new one.

A streamed text is sent once. A `reply`, `plan` or `summary` item that
grew since `after_seq` carries `text_offset`, how many bytes of its text,
as UTF-8, the reader at that position already holds, and `text` is the
rest: append it to the text held. Without `text_offset`, `text` is the
whole text and replaces the one held. Pull after the `seq` of the last view
applied, not the `seq` of an item or of a wake: a text goes on from where a
view left it, however much came since, and from anywhere else it comes whole. The final form can carry it too: it
then goes on from the partial item it replaces, and its `text` is empty
when nothing came after. A reader that does not hold exactly
`text_offset` bytes of that item pulls again with `after_seq` 0. Only
`coding_live` sends `text_offset`; history and `coding_open` never do.

Items come in the order they first appeared: a step updated later
keeps its place and takes a new `seq`, its latest change, so draw items in
the order they come, never sorted by `seq`. `usage` and `progress` say how
the turn stands now and move to the end when they change. On a gap, use
the current view and an explicit history page. Only
the desktop receives public summaries or live usage. No raw reasoning
content or signature is forwarded.

`coding_details` returns up to 25 settled turns and observed intervals,
newest first. Its first page holds the newest, and `before_seq`, the lowest
`seq` of a page, reads the ones before. A turn that ends, or an entry that
changes, after a page was read is on the first page read again, in its place
by `seq`. It is for a session's turn history: a `coding_history` page names
the turns of its own items (below). An entry includes the source,
requested and observed models, outcome, timestamps and the last reported
usage snapshot, where available. Group `coding_history` items with the
matching opaque `turn_ref`. An entry can carry `previous_ref` for the
previous boundary on that thread. Neither is an execution handle.
An external entry marked `observed` records activity on the computer.
Its times describe observation, and it conveys no result, usage or right
to answer. A file-only interval has no known turn reference. Preserve
observation order even if a vendor clock moves backward. A later verified
outcome updates the matching entry. Keep gaps visible when history is
missing.
The first page of `coding_history` holds the session's newest items, and
each `next_cursor` reads the ones before, so an app puts each page above
the one it holds. Items inside a page are in the order they ran. The rule
is the same for Claude Code, for Codex and for a helper's own history. A page
costs the same however long the session is, and it can be short, or empty,
and still have a `next_cursor`: read on when the view is not filled. The
oldest page has none.
A page carries `turns`, one entry for each turn with an item on it, in the
order they ran: `turn_ref`, `model_label`, `status`, `failure`, `started_at`
and `ended_at`, and the `limits_reached` of a turn that has any, as
`coding_details` gives them, which is all an answer's heading and a turn's end
need. `status` and `ended_at` are null for a turn
that runs. A turn worked in a terminal that this computer never saw as the
latest has no record: every field but `turn_ref` and `model_label` is null,
`started_at` too, which a running turn has. `model_label` is null when
nothing read so far names the model, such as on a page that ends before a
Claude turn's first reply: keep what another page of the same turn gave. A
helper's page has no turns.
An item has its `turn_ref` also when its turn's message is on an older page.
An item without one is in no turn, or in one that cannot be told: a `gap`,
what follows a `gap` until the next message, or an item more than 64 MiB of
transcript after its turn's message.
A result can come before its call. Hold a `tool_result`, or a `subagent`
end, whose start is not held yet, and join them by `item_id` when an older
page brings it. Never draw it as a step of its own, and drop it when the
last page came without its call.
Read one more page when the owner scrolls near the top. Only after a turn's
end, a reconnect or `tail_ended` read on without being asked: from the newest
page back until a page holds an item already held, at most 8 pages, and past
that replace what is held.
Use `next_cursor` from the same device, display
class and folder grant. A cursor names a place in the session's history,
not a revision: a session another app is writing pages on from where it
was, and its new items are on the first page read again. A page can contain a
`gap` for a damaged or oversized record, with `reason` `invalid_record` or
`item_too_large`. Continue while a cursor is present,
including after a gap or an empty page. Reload on `stale_page`, which a
cursor gets once its history is no longer the one it was read from: a
Claude transcript written anew or cut shorter, a place in turns the owner
has taken back since, or a Codex turn newer turns have pushed past reach.
What an owner took back, in Code or in a terminal, is in no page read after
the message that did it.
`history_unavailable` means the original history cannot be verified.
`history_too_large` means that it is more than the computer can read at once:
nothing of it is shown, and reading again answers the same.
`vendor_config_changed` is the answer where reading a page means starting the
harness's own program in the session's folder, as Antigravity's history is
read, while that folder's startup settings wait for a review: the program is
started there no sooner than for a turn. A page of what was read before is
still answered, and so is what a step in it printed or changed. Review the
settings, then read again.
Some harnesses keep a session's history in no file the computer can follow, and
their program says all of it again when it is asked. Such a session has no `tail`:
what another app adds there shows once the newest page is read again, and a
running turn's own messages and steps are in its live view alone until it ends.
The first page ends before a line the agent is still writing, and the live
tail shows that line once it is whole; a session Fermix started whose agent
has yet to write its history
likewise answers an empty page with no `next_cursor`, and its running
turn's live view shows what follows. An earlier engine answered
`partial_history` for a line still being written instead, which
asks the client to refresh after the next native write.
A `user` item can carry `attachments`, the files its message carried in
order, each `{kind: "picture" | "file", name}`: pictures first and without
a name, then files by the name the app gave them, or `File 2` for one sent
nameless. The block Fermix added after the words to name its copies is
taken out of `text`, and no path is sent. A message of pictures alone is a
`user` item with empty `text`.
A command the owner typed in Claude Code is a `user` item as it was typed,
`/name` with its arguments or `! ` with a shell command; what a shell command
printed, and what Claude Code itself puts before the owner's words, are not
shown. Nor is `/compact`, whoever asked for it: its `compaction` item stands for it
(*Compress a session*). In an Antigravity session that item stands for a `/compact` that got no
answer, and one the program answered is the `user` item it was typed as. A message of an
Antigravity session that begins with `/plan` and words is read back as the words alone: that
is how its program keeps a message sent in its Plan mode. It keeps one the owner typed with
the command in the same way, so history does not tell the two apart.
A command Claude answers opens a turn as any message does. One it does
not answer, such as `/model`, is in no turn: it carries no `turn_ref`, and neither does the
`reply` item with what Claude Code printed for it. A skill of either agent
is in the message that named it, as the owner typed it, and the skill's own text is not shown.
The `text` of a `user`, `reply`, `plan` or `summary` item is the whole
message, live and in history. Only one past 262,144 bytes is cut, at a
whole character, and carries `truncated: true`; no request returns the
rest. One made mostly of control characters, which JSON writes as six
bytes each, is cut sooner, so an item always fits a line. A page of
history holds at most 28,000 bytes of items, but one item longer than that
comes whole on a page of its own.
Every history item carries an `item_id`: a call keeps its own, a Codex
item the ID Codex gave it, and any other item an opaque ID that is the
same on every read. That opaque ID changed once with this engine for every
Claude item that is not a call: an app that kept one from an earlier
engine drops it and keys the item anew. Key an item by `kind` and `item_id`; only a helper's
start and end share both (see `subagent` below).
An item on `coding_live`, from a Fermix turn or from the tail, is the
item `coding_history` gives for the same record: the same `kind`,
`item_id`, `turn_ref` and fields, so an app can keep what it followed live
once the turn ends. A live item can also carry `phase` and `seq`, a Claude
call its `status` (below) and a Codex helper its `calls`, which history
does not keep. Only history, and a tail, which reads it, carry the
handles: an `output_id`, to a step's output, on a Codex `command` and on
the `tool_result` that answers a Claude call, and the `file_id` of a file
in a step's `change` (*What an edit changed*). History
shows each of the owner's messages as a `user` item. On `coding_live`, a
Fermix turn's view shows the message that started the turn and each accepted
steer as one, without an `item_id` (*Reading a session at work*), and a tail shows a message the owner
typed in the other app as history does, with history's `item_id`. A line
the agent wrote too long to read at
all is a live `gap` with an `item_id` of its own, which history names by
its place in the transcript.

**Messages between sessions.** A session's agent can write to another session
of the same computer, whichever agent runs either, with two tools Fermix gives
it (`list_sessions` and `message_session`). The message reaches the other
session inside its running turn or as the first message of its next one, under
that session's own model and permissions, and the answer comes back the same
way: the final reply of a turn the message started, or what a turn at work
sends back, which can come while that turn still runs. A session its owner
stopped takes none until they write there again. An app sends none: it shows
them. Such a message is a `user` item with
`from`, who sent it, and only the sender's words as `text`: draw it as that
session's, never as the owner's. `from` holds the sender's `title` and `agent`,
its `project` where it is in one, and `kind`: `message`; `answer`, the answer to
one this session sent; `notice`, Fermix's own word that no answer comes, that a
message was not read, or that the owner approved a plan, whose title is then
`Plan approved`; or `report`, what a helper of this session's own
handed back at its end. Draw another as `message`. A report's `title` is the
task its helper was given, the `summary` of its `subagent` item on one line, or
the helper's type where the agent keeps no task; what a helper says before its
end is a `message` under its type. `task_id` opens the sender; it is absent for
a helper, and for a message that came by the agent's own messaging, from a
session Fermix cannot name (one from Codex has the `title` `Codex`), and such an
item has an `item_id` on `coding_live` too. A `task_id` can
name a session that was forgotten since. A turn that a message started raises
the same notices as any other. Earlier engines never sent `from`; later ones
sent a report as a `message`, with Claude Code's words to the agent before the
helper's, and left a message between two Codex sessions out.

**Reading a session at work.** Every app shows the same session, whichever
one sent the message. A row offers `history` while a Fermix turn runs, waits
on an answer or stops, as it does at rest: an app that opens a session at
work reads the earlier turns there. The running turn's own message is the
first item of its live view, a `user` item with the turn's `turn_ref`, the
`text` and `attachments` history gives it and, like a steer, no `item_id`.
It comes when the agent starts the turn, stays first however long the turn
runs, and every `coding_open` of the turn carries it. History holds the
same message, and each accepted steer, once the agent has written it
down, and what else it has written of the turn, each item with the
`item_id` the live view gives it. Pair the owner's messages within one
`turn_ref` by `text`, from the last one back: each live `user` item is the
last of history's not yet paired with the same `text`. The turn's first
message, the live view's first item, pairs with history's first `user` item of
that turn: once an item of an older turn is held, once history has no
`next_cursor`, or when the oldest `user` item held of that turn is not yet
paired and has the same `text`. Until then the oldest one held can be a later
message to the same turn. One that has `goal: true` is a goal, which history has
as no message (*A goal*): it pairs with none, and history's first is a steer. While the turn runs draw the live one of each pair; a steer in one of the
two only is drawn too, since the agent may not have written a new one down
and a long turn's view can have dropped an old one. Once the turn has ended
draw only history's. Any other live item takes
the place of history's with the same `kind` and `item_id`. The app that sent
the message shows its own copy until the live one comes. Merge a history
page read during a turn into the pages already held, by `kind` and `item_id`,
never in place of them.
Earlier engines offered no `history` while a turn ran and left its message
out of the live view: when a running row offers no `history`, the live
view's first `user` item is a steer.

A call item (`command`, `files` or `tool`), in `coding_history` and on
`coding_live` alike, carries
`category`, what kind of step it was: `run`,
`edit`, `read`, `search`, `web`, `mcp`, `plan`, `subagent` or `other`.
Count by it and treat any other value as `other`. Its `status` is
`running`, `completed`, `failed`, `declined` or `stopped`, and is absent
while the step's result is not known, such as a Claude call in history
before its result. That result is a `tool_result` item of its own in
Claude history, under the call's `item_id`, with `status` `completed`,
`failed`, `declined` or `stopped`: draw it as the call's status. A step the
owner denied, alone or with its turn, is `declined`. One that a stop ended,
before or while it ran, or that was cut off when Claude Code itself ended, is
`stopped`, and it may have done part of its work.
One that a rule, a hook or auto mode refused is `failed`, as is any other
error. A step of a terminal's that the owner denied from a Fermix app is
`declined` too, though Claude Code records that a hook refused it: the computer
knows which step the request was for as the request ends, and history says
`declined` from then on. A read in the moment between the two has `failed`. A
step that `coding_live` itself brought as `failed` comes again as `declined`
as soon as Claude Code writes anything more to the session; where it writes
nothing more, the step stays `failed` until the session is opened again. One that
a `coding_history` page had stays `failed` until history is read again. A step is
`failed` for good where the request ended and nothing said which step it was for.
A request that no app answered changes nothing in history. A step denied in
a terminal, or before this engine, can say `stopped`, since Claude Code did not
always record which it was. Earlier engines sent every one of a Claude session's as
`failed`. On `coding_live` a Claude call
starts with `status` `running`, and its result comes as the same
`tool_result` item, after which the call's own item carries the result's
`status`; a Codex call changes in place. Earlier engines sent a file
change on `coding_live` as an `edit` item and a Claude call's result as a
new form of the call; both now come as history gives them. On the desktop
a command carries `command`, what it ran, at most 2,048 bytes (earlier
engines sent it on `coding_live` as `text`, at most 256), a file change
`files`, the names of up to 32 of the files it changed, and a step that
names one file, such as an edit or a read, that file's name in `files`
and `count` 1. A phone receives `count` and neither `command` nor
`files`. A Codex command that only reads files carries `count` too, on
every client: how many files it read. Every live item of a turn carries the turn's `turn_ref`. A `gap`
comes on `coding_live` as in history, in the place of an item too large
to keep, with `reason` `item_too_large` and that item's `item_id` and
`turn_ref`. An API error during a Claude turn is a `warning` item with
`status` `failed`, live as in history, with `failure`, the type Fermix reads
from Claude Code's own tag, with its sentence in `failure_message`, and
`vendor_message`, Claude Code's own words for it (one line of at most 500
bytes), each only where Claude Code gave one. A warning read from history or a tail raises no notice and no push. A `warning`
with `failure` `message_unread` is a steer its turn ended without reading, and
alone carries `text`, the owner's words (see `coding_steer`). A helper whose call fails, is
declined or is stopped before the helper reports ends there, with a
`tool_result` and no `subagent` end. A Claude call also
carries `name`, Claude Code's own name for the tool (such as `Bash`,
`Edit` or an MCP tool's full name), at most 128 bytes; a Codex `tool`
carries the kind of Codex item it is (`mcpToolCall`, `dynamicToolCall`,
`collabAgentToolCall`, `webSearch`, `imageView` or `imageGeneration`).
Count by `category`, not by `name`. An MCP call carries
`server`, the tool's server. The desktop also receives `summary`, at most
160 bytes: the agent's own short phrase for the step where it gave one,
otherwise the step's subject (a search pattern or query, a web host, a
command's first line, or the files it touched), or Fermix's words for a
step with neither (`Proposed a plan`, `Waited for helpers`). A file is
named relative
to the session's folder, or by its name alone when it lies outside, so no
folder above the session's is named for it. The phone receives no
`summary`. A compaction of the agent's context is a `compaction` item,
live and in history, from either agent, and is not a call. It stands for
the summary the agent carries forward, which Claude Code writes in the
owner's voice: that summary is never a `user` item and never opens a turn.

**What an edit changed.** The step that ends an edit well carries
`change`, live and in history alike, on a phone as on a desktop: a Claude
edit's `tool_result`, and a Codex `files` item once it is `completed`.

```json
{"file_count":2,"files":[
  {"file_id":"…","name":"lib/orders.ex","change":"modified","added":4,"removed":1,"more":true,
   "lines":[{"k":"same","old":41,"new":41,"text":"def total(order) do"},
            {"k":"removed","old":42,"text":"  sum(order.lines)"},
            {"k":"added","new":42,"text":"  order.lines"}]},
  {"name":".env","change":"modified","added":1,"removed":1,"withheld":true}]}
```

`file_count` counts the step's files, and `files` holds the first 8. A
file's `name` is from the session's folder, or its own name alone when it
lies outside. `change` is `added`, `modified`, `deleted` or `renamed` (with
`from`, its old name), as `coding_changed_files` says them: draw another as
`modified`. `added` and `removed` count the lines of its whole change, and
are absent for a file with no text.

`lines` are the first lines of the change, for the first file that has any:
at most 5, starting with the unchanged line before the first change. `k` is
`same`, `removed`, `added`, or `gap` where lines between two places are left
out; draw another as `same`. `old` and `new` number the line before and
after the edit. `text` is at most 120 bytes, with `cut` when the line is
longer.

`more` is true when the file has changed lines that `lines` lacks, or one
is cut. Its `file_id`, which only history and a tail give, opens the file's
whole change: `coding_preview` with `view` `diff`, as for a file of the
Changes list. A step followed live says `more` before it can be opened, so
offer it once the item comes with its `file_id`. A change past 1 MiB has none.

`withheld` marks a file whose lines stay on its computer: one of a name that
`coding_files` never lists, such as `.env`, or under a folder of one,
whether in the session's folder or outside it. Say so; nothing opens them.
An edit that failed or was declined, a file changed by a shell command and an
edit neither agent recorded lines for carry no `change`. It is what the step
did, read from the agent's own record, so later edits leave it as it was.

The agent's own checklist for a turn (Claude Code's todo list, Codex's
turn plan) is a `checklist` item with `steps`, each `{text, state}` with
`state` `pending`, `running` or `completed`, and `count`, the number of steps;
`steps` holds at most the first 40, each `text` at most 160 bytes. Its
`item_id` is always `checklist`, and its turn scopes it: on `coding_live`
each rewrite replaces its turn's checklist where it was first written, a
tail keeping each turn's own, and in
`coding_history` key it by `turn_ref` and `item_id` and draw the newest
at the place of the first. A Claude checklist follows the todo call,
whose `category` is `plan`, in history and live. Codex keeps no copy of
its checklist, so it appears only on `coding_live`. Both apps receive
it. `plan` stays Codex's written plan, with `text`. Antigravity's is one
too: it writes its plan as a file of its own outside the session's folder,
and the call that wrote it is the `plan` item with the file's text, once it
is written, in place of a `files` step. The call by which
Claude asks to start its plan (`ExitPlanMode`) also has `category` `plan`,
and on the desktop the `summary` "Proposed a plan"; the call by which it
asks the owner something (`AskUserQuestion`) has `category` `other` and the
`summary` "Asked a question"; a Claude `Skill` call
has `category` `other` and the `summary` "Used the <skill> skill", never
its arguments.

**What the owner answered.** When the agent asked the owner something, the
item that holds the answers carries `questions`, in the order asked, on
`coding_live` as in history and on a phone as on a desktop:

```json
{"kind":"tool_result","item_id":"…","status":"completed","question_count":2,"questions":[
  {"text":"Should the crates be pine or oak?","answers":["Pine"],"note":"as thin as it goes"},
  {"text":"Which row comes first?"}]}
```

`text` is the question, and `answers` what the owner chose or typed, absent for
a question they left open; several choices can come as one answer, as the
agent's record writes them. `note` is what they typed beside it, absent for
none. `question_count` counts the questions, and `questions` holds the first
12. A question and a note are at most 2,048 bytes each, and the answers to one
question at most 24, of 4,096 bytes together; a question of which anything was
cut has `cut`. Of Claude Code it is the `tool_result` of the step that asked:
one the owner declined or a stop ended has no `questions`. Codex asks in a
`reply` and works on, and an answer given in Codex itself is a `user` item, with
the answers alone as its `text`, one a line and as whole as any message's, those past the
twelfth question too: draw that or `questions`, not both.
One written in a Fermix app is an ordinary message. Codex gives no item for a
question it waits on, and Antigravity's record keeps no answers, so of those
only the card shows one. A card is never an item, so an answer never comes twice.
Earlier engines never sent `questions`, and gave an answer to Codex with Codex's
tags around it.

A helper agent the agent starts (a Claude Code `Agent` call, a Codex
subagent) is a `subagent` item, live and in history, from either agent.
It carries `category` `subagent`; `role`, the helper's type or name where
the agent gave one, at most 64 characters; `started_at` and, once it ends,
`ended_at`, both in Unix seconds; and `calls`, the steps the helper took,
where known. The desktop also receives `summary`, the agent's own phrase
for the helper's task. On `coding_live` it is one item from start to end,
each update laid over it as history's end over its start: `status` is
`running` while it works (absent on a tail, which shapes it as history
does), then `completed`, `failed`, `stopped` or, when the owner denied the
call that would start it, `declined`. When a turn ends with a helper or another step still working, as
after a stop, its live item gets no last update; history has the rest. In
`coding_history` a helper is two `subagent` items with one `item_id`,
which can fall in different turns: its start, without `status`, where the
agent called it, and its end, with `status`, `ended_at` and, where known,
`calls` and `role`, where its result or report came. Key them by
`item_id`, draw them as one at the start's place with the end's fields
over the start's, and show a start with no end without a status. The end can
come first, on a newer page: hold it until the start comes. Codex
reports a helper's end only as completed or interrupted, so a Codex helper
never ends `failed`, and its own steps only while it runs, so in history
it has no `calls`.

`coding_history` with `subagent`, the `item_id` of a `subagent` item,
reads that helper's own steps and words, from either agent and in the
same items: a Claude Code helper's own transcript, a Codex helper's own
thread. They carry no `turn_ref` and page as a session's do, its newest
items first, so the first `user` item of the last page is what its agent
asked of it. Its `next_cursor` reads on only in that helper's history. A helper this computer cannot find, such as one whose
agent kept no history for it, is `history_unavailable`.

A `usage` item, which only the desktop receives, carries `scope`, which
identifies a whole thread (`thread`) or a turn (`turn`), and the token
counts `input`, `output`, `cached`, `reasoning` and `total`, each null
where the agent gave none; Claude Code gives no `total`. Reasoning counts are part of
the output count when included by the provider. Do not add them again.

### Code dictation

Use the `dictation` capability of this Code hello. Display its processing
location and backend before recording. The current limit is ten minutes
and 20,000,000 bytes. Accepted files are mono Ogg Opus or canonical mono
16-bit PCM WAV at 16, 24 or 48 kHz. Honor any shorter local recording limit.

`coding_dictation_begin` names a draft and revision, optionally an
authorized task and the revision the app shows of it, byte count and
SHA-256. The text changes nothing in that task, so one that moved since
never refuses the recording or its text. The answer to the begin names the
`backend` and `processing` that take this recording, with the hello's
meaning, since the owner may have changed the provider after the hello.
Where either differs from what the app showed, show the new one and send no
chunk until the owner agrees. Cancel when they do not, or leave: a device
has one recording open at a time. A home from before the two fields sends
neither, so read them as optional and keep to the hello's. No other provider
hears the recording: if the owner changes it again before the finish, the
finish is refused `upload_closed`, and a new recording goes to the new one.
Use `coding_dictation_chunk` with the returned ID, original action window,
contiguous offset and up to 18,432 bytes encoded in Base64. Send one
chunk per acknowledgement. `coding_dictation_finish` returns only to
that editor. Finish and Cancel take revision one. Remove pending text on
revocation or a binding change. Never attach the recording to a turn.
An expired or consumed transfer needs a new deliberate recording request.

### Scoped previews

`coding_files` lists one directory of an approved task. Descend using a
returned handle. A page holds the entries asked for, 50 unless `limit` says
fewer. Entries come in Finder's order, case and accents aside
and a run of digits by its value ("file2" before "file10"), a folder in
its place by name; draw them as sent, since `next_cursor` follows that
order. A file carries `changed`, true when its bytes differ
from the commit's as its diff against HEAD compares them, a file the
commit lacks included; a directory, and every entry of a folder outside
Git or of a repository with no commit, carries none. A `directory_id`
that names no folder Code may list (a file's handle, a page cursor, or a
folder since gone) answers `invalid_directory`, and a page cursor sent as
a `file_id` answers `invalid_reference`. Each entry carries `directory`
and `size`; a directory's `size` is the computer's own figure for it, not
its contents. `coding_preview` opens the named file, its unified diff
against HEAD, a history row’s `output_id` with `view = "output"`, or a file
of a step’s `change` with `view = "diff"`, as that step changed it; the last
two answer `output_changed` once the agent's record is no longer the one
that was shown. A
PNG or JPEG comes as its image, any text file as `text/plain`, an SVG
included: show its source, never draw it. Any other file answers
`unsupported_format`.
The opaque reference is valid only for this device, task, computer and
current grant. No absolute path is accepted.

`coding_changed_files` lists the session folder's changed files against
HEAD, compared as `changed` compares a file: the raw working bytes against
the committed blob, with none of the checkout's filters, diff drivers or
hooks run. Each entry carries `file_id`, `name` from the session's folder
(never absolute), `change` (`added` for a file staged but not committed,
`modified`, `deleted`, `renamed` or `untracked`), `from` (a rename's old
name, else null) and its `added` and `removed` lines, null for a binary
file, one past 4 MiB, one written while it was read, one the computer may
not read, or one past the read's counting limits. A rename is exact: a
deleted file whose bytes are back, unchanged, under another name, also one
that changes only its case on a folder that ignores case; a file renamed
and edited lists as deleted and as added or untracked. The list leaves out
what `coding_files` never lists (dot names, secrets, excluded folders such
as `node_modules`, links, and a name HEAD has as a link or submodule) and
the files Git ignores, which `coding_files` still marks `changed`. `total`
has the list's `files` and, once the computer counted every file in the
read (at most 100 files and 32 MiB compared), their `added` and `removed`,
null otherwise; a binary file adds none. A page holds 50 files: follow
`next_cursor`, and on `stale_page` start again from the first page. A folder outside Git or with
no commit answers `no_commit`; one with more than 10,000 files to compare
or 256 MiB to read answers `directory_too_large`, and a committed file the
computer may not read `folder_unreadable`, since it may or may not have
changed. A new file is listed past those bytes or unread, as no rename. A
page waits for a read that starts after it, so it never lists the folder
as it was before; each read ends within ten seconds and a page within 25,
and one that cannot answers `executor_timeout`. A page counts lines only
within its ten seconds; the counts the computer read stay with the list
until it changes, so a later page or a page read again does not count them
again (a new file written in the last two seconds aside). Each `file_id`
opens in `coding_preview`. A deleted file's diff
removes every line of the committed file the list named, even once HEAD
moved on; it has no `file` view (`invalid_reference`), and its steps end
as `file_changed` once a file is back at its name; a rename's diff
compares the committed bytes it was renamed from.

A `coding_preview` reply names the file's `sha256` and `size`, so an app that
still holds that file sends `coding_release` and pulls nothing. Otherwise
pull it with `coding_blob`, its blob ID and digest, in steps of
`chunk_bytes`: each holds that many bytes, the last one what is left. Take
the number from each reply: a phone's step is smaller than a computer's, so
that it fits one part of the phone's connection and live text and a call's
audio pass between two of them. Every multiple of `chunk_bytes` below `size`
is an `offset`, zero alone for an empty file, and any other answers
`invalid_offset`. Up to four steps of one preview may be asked at once, in
any order, and one may be asked again. `next_offset` is the offset after
this step, null on the step that ends the file, which carries `done`. Bytes
are Base64. The preview ends with the reply that serves the last step not
served yet.

Put the steps together by offset, show nothing before all are there, and
validate the MIME, size and SHA-256. A mismatch, revoked grant or expiry
discards the entire partial preview. Each step comes only from the file the
preview opened: once that file changed, `coding_blob` answers
`file_changed`, at the latest with the last step asked; when the computer
could not check it, the fault's own code (`store_unavailable`,
`invalid_git_directory`, `folder_unreadable` for a folder it may not read,
or `operation_failed` for any other file fault), and the file may be
unchanged. Either ends the preview. A viewer can release early
with `coding_release`. Opening another preview on this device and executor
or closing the task releases the prior snapshot. Fetching never changes
the worktree or drives the agent.

### Build from an approved spec

In a design session pick a text file from `coding_files` and inspect its
current digest. For an outside spec use `coding_spec_files` and
`coding_spec_read` on an approved folder. Require the complete selected
content before approving. `coding_approve_spec` confirms SHA-256 and
the current project, folder and source revisions; a named task from
another project is refused `wrong_project`. The source revision
is the task revision when a task is named, or the grant revision for an
outside spec.

Use `intent = "build"` with the returned spec ID, digest, source revision,
current project destination and a new instruction. A spec approved in
another project is refused `wrong_project`. The executor checks
the approved bytes at admission and again before sending input. The new
numbered task has a fresh provider conversation. The source stays in its
original project and its conversation is never forwarded.

### Recaps

A recap is what a session's own agent says of its work. It is for the owner's
own agent and the jobs they set up: no request reads one, and an app shows only
the switch.

Four minutes after a session's last turn, with nobody at work in it, the
computer that runs it has the session's own agent asked. A temporary copy of
the session is asked: it may run nothing, neither CLI keeps it, and the session
never shows it. A new turn starts the four minutes again. The answer is a recap
of the whole session, which takes the place of the one before, and what was
settled since then, a line each. Those lines are only added to, each with its
time. What the engine recognises as a secret is taken out before anything
leaves the computer.

Every project with an approved folder keeps recaps from the start.
`coding_project_recaps` with `on` and the project's `expected_rev` switches
them off or on, and `recaps` on its row says which. `projects_rev` moves with
it. Off deletes all the project has, recaps and settled lines, on the home and
on each of its computers, and takes in none that is still on its way. Switched
on again it starts afresh: a session has a recap once it worked after that.
Forgetting a session, or taking back access to its folder, deletes its recap
and its lines as well.

### Code inbox and delivery receipts

The inbox is what the owner has not seen, one entry a session: a session with
three finished turns, or a question and a result, stands once. A reply is
complete, so an app draws its list and its badge from it alone. Each request
names one computer, and each inbox has a cursor of its own that no other
computer's changes move. An app shows the entries of all its computers as
one list, newest `at` first, and the sum of their `sessions` as the badge.

`coding_inbox` returns up to 50 `entries` (`coding_inbox_entry`), or as many
as its `limit`, newest `at` first. `next_before`, null on the last page, is a
place in that order, not a revision: send it back as `before` for the next
page, which stays right while entries change above it. The reply also carries
`sessions`, how many entries there are, `waiting`, how many of them wait for
an answer or a sign-in, `notice_cursor`, and `delayed`, true while the
computer is away or has more than the home holds yet, all for that computer
alone. The inbox stays readable while the computer is away.

- `kind` is `request`, a question that waits, `login`, a sign-in the computer
  needs, or `result`. A question shows before a sign-in and both before a
  result. Once it is settled, the session's next one shows, with its own `at`.
  A sign-in that stopped no session's turn is an entry of its own, one for
  each agent on that computer: its `task_id` is `login.claude` or
  `login.codex`, which names no session, and its `title` is null.
- `status` is `needs_input` for the first two, and `completed`, `failed`,
  `stopped` or `unknown` for a result.
- `at`, in Unix seconds, and `agent` come from the computer that ran the turn:
  when the turn ended, the question came or the sign-in was found missing. A
  result that is corrected later is unseen again under a higher `revision`,
  and keeps its turn's end. A time ahead of the home's own clock counts as when
  the home heard of it, so a computer whose clock runs ahead leads no list.
- `unread` counts the session's results the owner has not seen, zero while
  only a question or a sign-in waits. It equals the `unread_count` of the
  session's row.
- `title`, `folder_name` and `project_label` are read as the reply is made.
  The home asks a linked computer for them once, waits four seconds at most
  and keeps none of them, so all three are null while it cannot reach that
  computer: show the computer's name then. Each can also be null alone.
- `turn_id`, `notice_id`, `revision` and `subject` name what the entry shows:
  the decision ID of a `request`, the agent a `login` is for (`login.codex`).
- `presented` and `alert` are this device's own (*alerts*, below).

Once an app has read a first page, each change of that inbox comes as
`coding_inbox_changed`: `from_cursor`, the cursor the app held, the new
`notice_cursor`, `entries`, those that changed, `removed`, the `task_id` of
each session with nothing left, and the new `sessions`, `waiting` and
`delayed`. One also comes, without entries, when only `delayed` changed. Apply
it in one step: put each entry in its session's place, drop the removed
sessions, and sort. The same step sets a held row's `unread_count`, to the
entry's `unread` or, for a removed session, to zero: a notice sends no
`coding_rows` frame.

The cursor holds over a restart of the app and of the engine. Keep it on disk
with the hello's `primary_epoch`, and after a start or a reconnect send
`coding_inbox` with it as `after`: the reply has the fields of the frame, and
frames follow from there. Under another epoch, read the first page. A frame or
reply with `reload: true` names no changes, because more than a page of them
came or the home cannot say what changed since that cursor: read the first
page again, and no frame comes for that inbox until then. Only a first page,
an `after` reply and a frame move the cursor, never a page read with `before`.
One request takes `before` or `after`, not both (`invalid_field`).

`coding_read` marks results as seen, on every device: all up to `through`, the
`notice_cursor` of what the app shows, in the session `task_id` names or,
without one, in the whole inbox. It answers `through` and `read`, how many
results it marked. A result that came later stays unseen, a question and a
sign-in wait until they are settled, and the same read again marks none. A
`through` past the inbox's own cursor answers `invalid_cursor` and marks
nothing. Send it for a session once its newest messages are drawn, while its
page is in front in a window in use, the screen is unlocked and the owner used
the device in the last two minutes; on a phone, open, unlocked and with its
screen on is enough. Send it again for each new result while that holds, and
leave that session's entry out of the app's own list and count meanwhile.
"Mark as read" sends an entry's session, "Mark all as read" no `task_id`.
Nothing else marks a result as seen: not a list, an alert or a tap on one.

An unseen result leaves the inbox 7 days after the home recorded it, which
for a computer that was away is later than its `at`, and is announced in
`removed`. What was seen, settled or left that way is deleted 14 days later, so
an alert tapped late still finds its session. A question or a sign-in that
still waits never ages out.

For alerts, advertise `notices_v = 1` in the Code hello. The server echoes the
negotiated version. A phone also negotiates it on the mobile transport. A
`coding_notice` frame, an executor, an opaque ID and a revision, asks this
device for one alert. A connected app alerts for that frame alone, once for
each `notice_id` and `revision`, however often it comes, a push included, and
never for a `coding_inbox_changed`. After a start or a reconnect it alerts for
each entry that is not yet `presented`, except one whose `alert` is `held`. It
can show the first few of them only, what waits before the newest results, and
send `coding_presented` for the others once its list and its count show them,
so a device that was away for long is not met by one alert for each session.

While an app has a session open (`coding_open`), the alerts of that session
wait five seconds on every device, the push too, and `alert` is `held` for each
of them. A read, an answer or a withdrawal in that time ends them; otherwise
they come then, also when the engine restarted meanwhile. Every other alert
comes at once.

`coding_presented` says that this device showed this exact `expected_rev`: as
an alert, in its inbox among the others after a start (above), or because the
question's own card was in front of the owner, for which an app posts no alert. It counts for this device alone, settles no
question and marks no result as seen. Its reply is `presented: true` with the
notice's `notice_id` and `revision` (`coding_presented_result`). The exchange
in `fixtures/coding_notices.jsonl` shows an alert, its receipt, the read and
what each sends.

`coding_notice` resolves an alert's opaque reference after authentication, also
once it was seen or settled (`withdrawn`): its reply is a `coding_notice_row`
with the same three names as an entry and `unread_count`, its session's
`unread`. A `request` names its decision ID in `subject`: check the current
decision before showing its controls. A `login` carries no challenge data. A
result names the task, turn and outcome. A notice since withdrawn answers
`stale_notice` to `coding_presented`, and one the home does not hold any more
answers `notice_unavailable`. The Code transcript and the ordinary conversation
keep cursors of their own.

`accepted` says only that a transport accepted a send. `presented` is the
device's receipt. `alert` names where the alert's delivery stands: `held`,
`sending`, `retrying`, `delayed`, `exhausted` once retries ran out, or why it
was not sent (`disabled`, `offline`, `revoked`, `rejected`, `unavailable`,
`withdrawn`). An exhausted push leaves the result unseen in the inbox.

### External turn notifications and recovery

`coding_open` includes `notify_when_finished`. On an externally owned
session send `coding_notify` with the task ID, current task revision and
that boolean. Bind the watch to one verifiable, in-progress native turn.
`allowed_actions` offers `notify` only while another app works in the
session, which reads `open_elsewhere` with `restriction` `external_writer`.
`no_live_external_turn` means there is no turn running in the other app
to follow: that app holds the session at its prompt, or this provider has
no supported live turn there. Disarming affects only the alert. No Code slot, permission
response, takeover or Stop is involved. A verified outcome appears as
one `external` item in `coding_details` for the same task.

An engine that stops in order (a restart, "Restart now" included, an update,
the computer's own shutdown) first stops the turns it runs, as the owner's
Stop does, and records them: each is `stopped` with `failure`
`engine_stopped`, and its session can continue once the engine is back. New
work is refused `restart_pending` meanwhile. The engine waits up to 10
seconds for them.

An engine that was killed records nothing. The coding worker it leaves asks
each agent to end, which ends the commands that agent runs, and ends with
them; the turn is `unknown` with `failure` `worker_lost` once the engine is
back. An interrupted engine cannot use a previously saved process ID to stop
a process. Check group presence without signalling it. If the old group
could still exist, the session takes no turn. Once it is gone the
outcome can still be `unknown`. Only a matching current sign-in, session,
checkout and positive native terminal record can correct that result. A turn
the agent itself recorded as interrupted is then `stopped`, and its `failure`
stays `worker_lost`, or `transport_timeout` when Fermix lost contact with the
agent first, which is why it ended.
A correction advances the existing notice revision. A truncated log
or ambiguous turn leaves the result uncertain. Continuing requires a
fresh instruction from the owner.
