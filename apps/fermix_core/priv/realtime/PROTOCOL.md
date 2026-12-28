# Fermix Realtime voice socket protocol

The wire contract between the Fermix daemon and the FermixPet macOS companion.

**Source of truth:** `FermixCore.Realtime.Protocol` (`lib/fermix_core/realtime/protocol.ex`).
This file, `protocol.schema.json`, and `fixtures/*.jsonl` are the machine-readable
export of that module. `protocol_contract_test.exs` asserts they never drift from
it. A downstream consumer (e.g. `fermix-macos`) **vendors the schema and fixtures
pinned by checksum** rather than hand-copying the shapes — that is the single
coordination point across the two independently-released repos.

## Transport

- **Socket:** a Unix-domain stream socket at `$FERMIX_HOME/realtime.sock`
  (default `~/.fermix/realtime.sock`), mode `0600`, owned by the daemon.
- **Framing:** newline-delimited JSON. Each frame is one JSON object followed by
  a single `\n`. There is no length prefix; a line longer than the daemon's wire
  cap, 164,864 bytes before its newline, is rejected with
  `error: line_too_large` and the connection is closed. The cap is sized for
  the longest line the wire carries, a `frame` whose JPEG is at its 60 KiB
  bound, even with every `/` of its base64 escaped as `\/`.
- **Direction:** *client events* flow pet → daemon; *server events* flow
  daemon → pet.
- **Reading:** the daemon writes as the call runs, the voice's audio in real
  time, and waits on no client. A client reads each frame as it arrives: one
  that reads nothing for 10 seconds is gone, and the daemon closes the
  connection, which ends its call, with no `error` frame.

## Versioning

The protocol is versioned by a single integer, `protocol_version`. The daemon
advertises the inclusive range `{min_version, max_version}` it accepts:
`max_version` is the current version, and `min_version` is the oldest version a
released pet may still speak, so a daemon that has moved to `N+1` keeps serving
older pets. The floor is held at `1` on purpose: a v1 pet still runs
`openai_realtime`. Raising it is a release decision of its own, never a side
effect of a version bump.

Current values (see the schema's `x-protocol-version` / `x-supported-version-range`):

| Field | Value |
|---|---|
| `protocol_version` (pet declares) | `3`; a phone with a camera, `4`; a client that takes `call_ended`, `5`; a Mac that shares its camera and screen, `6`; a Mac with the window picker, `7` |
| daemon `min_version` | `1` |
| daemon `max_version` | `7` |

Unknown fields are ignored by older peers, so an additive optional field does
not need a version bump.

### The version each engine requires

The handshake admits every version in the window, but a call needs the version
its engine's frames were added in. A pet older than that is refused at
`call_start`, before any session starts, so an old pet never opens a paid
provider session it cannot render:

| Engine | Minimum `protocol_version` | An older pet at `call_start` |
|---|---|---|
| `openai_realtime` | `1` | — |
| `openai_live` | `2` | refused, `required_for: "openai_live"` |
| `xai_realtime` | `3` | refused, `required_for: "xai_realtime"` |

The refusal is

```json
{"type":"error","reason":"unsupported_protocol_version","kind":"update_required",
 "direction":"client_too_old","client_version":1,"min_version":2,"max_version":7,
 "required_for":"openai_live"}
```

and the connection closes — no session is started. `min_version` in **this**
refusal is the version the configured engine requires, not the handshake floor
the daemon advertises in `server_hello` (1); `required_for` names the engine that
raised it. The handshake itself still succeeds for an older pet, so the refusal
arrives at `call_start`, where the engine is known.

### Version 2 — the Live engine

Version 2 adds the frames the `openai_live` engine needs: `task_cancel` from the
pet, and `call_ready`, `caption` and `task` from the daemon, plus extra fields on
`usage` and `error`. A **v1 pet may still run the Realtime engine** against a
newer daemon, and nothing in the Realtime path changed.

### Version 3 — the Grok engine

Version 3 adds the `xai_realtime` engine: SpaceXAI's Grok Voice, which hands
every task to the Fermix agent as `openai_live` does (both are the *task
engines*), and the playback feedback it needs. Grok's turn detection runs on the
provider, and an interrupted reply has to be cut at what the operator actually
heard, so the daemon must know how much of each reply has played: every
`audio_delta` of a Grok call carries a `playback_id`, and the pet answers with
`playback_progress` (see *Playback feedback*). A Grok call otherwise uses the v2
frames (`call_ready`, `caption`, `task`, `task_cancel`), and `usage` adds
`voice_text_items`.

A v1 or v2 pet keeps running the OpenAI engines unchanged: no frame of an
OpenAI call carries `playback_id`, and `playback_progress` is refused there with
`error: unsupported_by_engine`. A v2 pet on a daemon configured for
`xai_realtime` is refused at `call_start`:

```json
{"type":"error","reason":"unsupported_protocol_version","kind":"update_required",
 "direction":"client_too_old","client_version":2,"min_version":3,"max_version":7,
 "required_for":"xai_realtime"}
```

### Version 4 — the phone's camera

Version 4 adds the camera of a call from the phone (M87): `client_hello` gains
an optional `camera` flag, `true` from an endpoint that has a camera it can
share, and a new client object, `camera` with `on`, turns it on and off. No
engine requires version 4, and no server frame changed: a v1 to v3 pet is served
exactly as before. A StackChan never sends `camera`, and the Mac sends it only
at version 6 (see *Version 6*).

`camera` states the state it wants, so a repeat is harmless, and no frame
answers it. It is taken only during a call on a task engine (`openai_live`,
`xai_realtime`), from an endpoint whose `client_hello` said `camera: true`, a
phone at version 4 or later. Anything else is the client's bug, and closes the
connection after an `error`: `unsupported_by_endpoint` from any other endpoint,
and `unsupported_by_engine` under `openai_realtime`. Turning it on also needs
the daemon's `[fermix_core.realtime] camera_share` setting, as the call read it
when it opened: the call keeps that reading for its life, so the owner changing
the setting reaches the next call, not this one. A client may have learned the
setting before the owner turned it off (a phone's `caps.call.camera`, read when
it connected), so `on: true` while the call's reading is off is refused with
`error` `reason: "camera_off"` and **the call goes on**: that `camera` alone is
refused, the camera stays off, and the client should take the error as "the
camera is off" and stop its camera. `camera_off` does not end the call (nor,
since version 6, does `screen_off`); `on: false` is never refused for it. A
phone's frames do not ride this wire: it carries them on its own transport (its
`call_frame`, `priv/mobile/PROTOCOL.md`), and the voice never sees them.
While the camera is on, each task the voice hands the Fermix agent carries the
newest frame no older than 8 s, and a task with none tells the agent there is no
current picture.

### Version 5 — the call that ends itself

Version 5 adds a normal end the daemon starts (M96): the server object
`call_ended` with `reason`, a string. Today one reason exists, `goodbye`: on a
task-engine call (`openai_live`, `xai_realtime`), when the owner's whole turn
was "bye" or "goodbye" in English ("okay, thanks, bye", "goodbye for now") and the
voice's reply to it has played, the daemon ends the call. No engine requires
version 5, and no client object changed.

A client treats any `reason` as a normal end, its own hang-up: stop the
microphone and playback, show the call ended, no error. The daemon sends no
`error` with it, and the connection **stays open** for a fresh `call_start`,
as after `call_stop`; the client sends no `call_stop` for it. Frames the
client sends after it reach no call, and a `call_start` starts a new one. The
ending's frames (see the call sequences):

```
daemon -> pet:   state { state: "idle" }
daemon -> pet:   call_ended { reason: "goodbye" }
daemon -> pet:   task { …, detached: true }   (a call in the chat: a task still running)
daemon -> pet:   usage { …, accounting: … }   (final)
```

Only a client whose `client_hello` was at version 5 or later is given this end:
for an older client the daemon never ends a call on what the owner says, and
the owner keeps the button. On every version the voice greets the owner first
when a task-engine call is ready; that is ordinary `audio_delta` and `caption`
after `call_ready`, and needs no version.

### Version 6 — the Mac's camera and screen

Version 6 lets a call from the Mac show the Fermix agent its camera or its
screen (M117). `client_hello` gains an optional `screen` flag, `true` from an
endpoint that has a screen it can share, and the Mac may now say
`camera: true` too. A new client object, `screen` with `on`, turns the screen
share on and off as `camera` turns the camera, and a new client object,
`frame`, carries one JPEG still of whichever is on. `call_ready` gains
`seen_by`. No engine requires version 6: a v1 to v5 client is served exactly
as before, and a Mac below version 6 is refused a `camera` as it always was.

`screen` is taken only during a call on a task engine (`openai_live`,
`xai_realtime`) from the Mac, whose `client_hello` at version 6 or later said
`screen: true`, and the Mac's `camera` from a `client_hello` at version 6 or
later that said `camera: true`. Their refusals are the camera's: from any
other endpoint `unsupported_by_endpoint`, under `openai_realtime`
`unsupported_by_engine`, and the connection closes after either. `on: true`
while the call's `[fermix_core.realtime] screen_share` reading is off is
refused with `error` `reason: "screen_off"` and **the call goes on**, as
`camera_off` does for `camera_share`: `camera_off` and `screen_off` are the two
`error`s on this wire that do not end the call. Neither object is answered.

A call shows **one source at a time**. Turning one on turns the other off, so
the camera and the screen are never on together; turning off the one that is
not on changes nothing.

```json
{"type":"frame","source":"screen","jpeg":"/9j/4AAQSkZJRgABAQAAAQABAAD/2Q==","width":1440,"height":900,"captured_ms":81250}
```

`frame` is the Mac's alone. `source` is `camera` or `screen`; `jpeg` is the
picture, base64, which decodes to 1 byte to 60 KiB and opens with `FF D8 FF`;
`width` and `height` are its sides, 1 to 4,096 pixels; `captured_ms`, optional,
is when the client took it, in its own milliseconds, and the daemon times a
still by when it arrives. These are the bounds of a phone's `call_frame`. A
client sends at most one still a second, and only of the source that is on.
The daemon drops, without an answer, a still of a source that is off and one
past the call's bounds, one a second and 60 a minute. A still the same as the
last is taken: it says the picture is still current, so a screen that does not
change keeps its still held. A malformed `frame` is refused with `error` `reason: "invalid_frame"`,
one whose JPEG decodes to more than 60 KiB with `reason: "frame_too_large"`,
and a `frame` from any endpoint but the Mac at version 6 or later with
`unsupported_by_endpoint`; the connection closes after each.

While a source is on, the daemon holds its newest still for 8 s, and each
task the voice hands the Fermix agent carries it; a task with none tells the
agent there is no current picture, and the agent says so. No still is kept
after the call. On most calls the voice never sees a still. On an
`openai_live` call whose model is `gpt-live-1.2`, on a daemon whose build
carries its WebRTC helper (the Mac's), the voice sees them too: the daemon
shows it the newest still for as long as it holds one and tells it each time
a source turns on or off, asking it to speak of the picture only when
asked; the agent still reads the newest at a hand-off. Such a call is priced
at OpenAI's video rate for the seconds a source is on (`usage` counts them in
`voice_cost_cents`, with no field of their own). `call_ready.seen_by` says
who sees what the call shows: `agent`, the Fermix agent at a hand-off, the
voice seeing nothing; `voice`, the voice as well as the agent. It is there
only on a call that can show something: a task-engine call from an endpoint
whose hello offered a source at its version, with that source's setting on
when the call opened. **A client shows its camera and screen controls only when
`call_ready` carries `seen_by`**, and may say beside them who sees; nothing
else about the call changes with it. With it
there, the one source whose own setting is off is refused `camera_off` or
`screen_off` as above, and the call goes on.

```
pet  -> daemon:  client_hello { protocol_version: 6, camera: true, screen: true }
daemon -> pet:   server_hello { min_version, max_version }
pet  -> daemon:  call_start
daemon -> pet:   call_ready { …, seen_by: "agent" }
pet  -> daemon:  screen { on: true }
pet  -> daemon:  frame { source: "screen", jpeg, width, height } …   (at most one a second)
pet  -> daemon:  camera { on: true }                                 (the screen share stops)
pet  -> daemon:  frame { source: "camera", jpeg, width, height } …
pet  -> daemon:  camera { on: false }
```

### Version 7 — window control

Version 7 lets the owner pick, during a call from the Mac, the one window
Fermix may work in (M119). `client_hello` gains an optional `window_control`
flag, `true` from a client that has the window picker; `call_ready` gains
`window_control`; and `window_list` and `window_control` go **both ways**: the
client's object asks, and the daemon's object of the same `type` answers. No
engine requires version 7, and no frame an older client is sent changes: a v1
to v6 client is served exactly as before and is never offered window control.

**The offer.** `call_ready` carries `window_control: true` when the call
offers window control, and nothing otherwise. The daemon decides it once, as
`call_ready` goes out: a task-engine call (`openai_live`, `xai_realtime`)
from the Mac that runs the daemon, whose `client_hello` at version 7 or
later said `window_control: true`; Computer Use on and not limited to
looking; a build that lets Fermix control some app; and a helper that can
bind a window by its controls alone, with its badge on screen, on macOS (a
helper that binds a window only with its picture is never offered it, since
control captures nothing of the window). **A client shows its
window picker only when `call_ready` carries `window_control: true`.** A
bridged call, a phone's and an accessory's are never offered it.

**The list.**

```json
{"type":"window_list"}
{"type":"window_list","windows":[{"id":"3-1","app":"WindowControlFixture","title":"Order 4417"},{"id":"3-2","app":"WindowControlFixture","title":"Order 4418"}]}
{"type":"window_list","reason":"screen_recording_missing"}
```

The client's `window_list` has no fields. The daemon reads the open windows
afresh for each one and answers with exactly one `window_list`: `windows`,
the windows of the apps Fermix may control in this build, front to back,
Fermix's own left out, at most 40, from every display; or a `reason` no list
could be read. An empty `windows` is a list with nothing in it. Each window's
`id` is a string of at most 32 bytes, good for that list alone: a later list
gives every window a new one, and no id from another call picks a window in
this one. `bundle_id`, optional, is the app's bundle
identifier. The helper reports the identity a window's process proves, but
the daemon does not forward it yet, so no list carries one today. Titles can name
private documents: the daemon writes them to no log, trace, record or
telemetry, and a client keeps them in memory while it shows the list.

**Control.**

```json
{"type":"window_control","on":true,"window_id":"3-2"}
{"type":"window_control","on":true,"target":{"app":"WindowControlFixture","title":"Order 4418"}}
{"type":"window_control","on":false}
{"type":"window_control","on":false,"reason":"ended"}
```

The client's `window_control` with `on: true` and a `window_id` from the
newest list starts control of that window, or swaps to it from the one
controlled; with `on: false` it ends control. The daemon's `window_control`
is always the whole truth: `on: true` with the `target` as the helper bound
it, or `on: false` with a `reason`. It answers every ask with exactly one,
and sends one unasked whenever control ends by itself. An ask refused while
control stays on its target is answered `on: true` with that `target` and the
`reason` (`busy`, `window_gone`); a swap that fails once the first window is
let go is answered `on: false` with its reason. The daemon answers asks one at
a time, in order. A list or a pick not done within 5 s of being taken up is
given up and answered `helper_unavailable`; an ask sent while another is being
answered first waits its turn (four may wait; one more is answered
`helper_unavailable` at once). Ending control, asked or by itself, has no
deadline: the window is let go before its answer and before the next ask is
taken up.

**The reasons**, one closed set shared by both answers:

| `reason` | When |
|---|---|
| `ended` | the owner asked control to end |
| `window_gone` | the window picked is no longer open, or its id is not in the newest list |
| `app_not_approved` | the window's app is not one Fermix may control |
| `busy` | a task is running or waiting; control is not picked meanwhile |
| `window_closed` | the controlled window closed, or its app quit, under a task |
| `stopped` | the owner pressed Stop on the helper's badge |
| `computer_use_off` | Computer Use was turned off, or to look only: control ends, and the call offers it no more |
| `helper_unavailable` | the helper is not running, cannot bind the window, did not answer in time, or its session ended |
| `screen_recording_missing` | the helper needs Screen Recording to read window titles |

A client treats a reason it does not know as `ended` (on `window_list`, as
`helper_unavailable`). None of these is an `error`, and the call goes on after
each. The call's own end ends control first and sends nothing more.

A `window_list` or `window_control` from any endpoint but the Mac whose
`client_hello` at version 7 or later said `window_control: true` is refused
with `error` `reason: "unsupported_by_endpoint"`, under `openai_realtime` with
`unsupported_by_engine`, and a malformed `window_control` with
`invalid_window_control`; the connection closes after each. An ask on a call
that does not offer window control is answered with a reason, and the call
goes on.

```
pet  -> daemon:  client_hello { protocol_version: 7, camera: true, screen: true, window_control: true }
daemon -> pet:   server_hello { min_version, max_version }
pet  -> daemon:  call_start
daemon -> pet:   call_ready { …, window_control: true }               (the picker appears)
pet  -> daemon:  window_list
daemon -> pet:   window_list { windows: [ { id, app, title }, … ] }
pet  -> daemon:  window_control { on: true, window_id }
daemon -> pet:   window_control { on: true, target: { app, title } }
                 … the owner presses Stop on the helper's badge …
daemon -> pet:   window_control { on: false, reason: "stopped" }
```

## Handshake state machine

The connection opens with a **mandatory, one-shot handshake**. No other event is
serviced until it completes.

```
pet: connect socket
pet  -> daemon:  client_hello { protocol_version: P }
                 daemon negotiates P against {min, max}:
                   P in [min, max]   -> daemon -> pet: server_hello { min_version, max_version }
                   P < min           -> daemon -> pet: error(unsupported_protocol_version, client_too_old); close
                   P > max           -> daemon -> pet: error(unsupported_protocol_version, client_too_new); close
pet: on server_hello, validate its own version V in [min_version, max_version]:
       in range -> connected
       out of range -> refuse; report which side must update
```

Rules the daemon enforces:

1. Any client event other than `client_hello` received **before** a successful
   handshake is rejected with `error: handshake_required` and the connection is
   closed.
2. A second `client_hello` after the handshake has completed is rejected with
   `error: unexpected_client_hello` and the connection is closed. The handshake
   is a single transition, not a re-negotiable state.

Rules the pet enforces:

3. The pet does **not** consider itself connected until it has received *and
   validated* the daemon's `server_hello`. A version outside the advertised range
   surfaces a directional message (update the pet, or update Fermix) rather than a
   generic "offline" flicker.
4. Unrecognized server events are logged, never silently dropped.

## Direction of an unsupported version

`error(unsupported_protocol_version)` carries `direction`, `client_version`,
`min_version`, and `max_version` so the pet can tell the user which component to
update without re-deriving it:

- `client_too_old` — the pet speaks a version below the daemon's floor → **update
  the pet**.
- `client_too_new` — the pet speaks a version above the daemon's ceiling → **update
  Fermix**.

## Rollout / rollback order

Because the daemon and the pet ship from separate repos on independent cadences,
a version bump must land in a fixed order so the two are never mutually
unintelligible:

1. **Daemon first.** Ship a daemon that *adds* support for `N+1` while keeping
   every version a released pet still speaks. Never remove support for a version
   a released pet still requires.
2. **Pet second.** Only after that daemon is released, ship a pet that speaks
   `N+1`. A pet must never require a version the released daemon lacks.
3. **Rollback** is the reverse: roll the pet back to `N` before dropping `N` from
   the daemon.

The `protocol_version` constant plus the cross-version compatibility tests are the
enforced coordination point; a paired wire change touches `protocol.ex` (daemon)
and `CompanionState.swift` (pet) together.

## Client events (pet → daemon)

| `type` | Fields | Notes |
|---|---|---|
| `client_hello` | `protocol_version` (int > 0, required), `camera` (bool, optional, default `false`), `screen` (bool, optional, default `false`), `window_control` (bool, optional, default `false`) | First frame. Opens the handshake. `camera` (**v4**; the Mac's, **v6**) says the endpoint has a camera it can share in a call, `screen` (**v6**) a screen, and `window_control` (**v7**) that the client has the window picker. |
| `call_start` | — | Begins a voice call; starts the realtime session. Requires a completed handshake. |
| `audio_chunk` | `audio` (base64 PCM16, required) | Mic audio. Decoded size is capped by `[fermix_core.realtime] max_chunk_bytes`. |
| `interrupt` | `audio_end_ms` (int ≥ 0, optional) | Barge-in; `audio_end_ms` is how much of the assistant's audio actually played. |
| `mute` | `enabled` (bool, default `true`) | Mutes/unmutes capture. |
| `call_stop` | — | Ends the active call and closes the session. |
| `task_cancel` | `delegation_id` (non-empty string, required) | **v2.** Cancels one backend delegation of a task-engine call (`openai_live`, `xai_realtime`). Under `openai_realtime` it is refused with `error: unsupported_by_engine` and the connection closes. |
| `playback_progress` | `playback_id` (non-empty string ≤ 64 bytes, required), `played_ms` (int ≥ 0, required), `drained` (bool, required) | **v3**, `xai_realtime` only. How much of one playback id's audio the pet has rendered (see *Playback feedback*). Under the OpenAI engines it is refused with `error: unsupported_by_engine` and the connection closes. |
| `camera` | `on` (bool, required) | **v4** (the Mac's, **v6**), a task-engine call from an endpoint whose hello said `camera: true`. Turns the call's camera on or off, and a shared screen off (see *Version 4* and *Version 6*). Refused with `error: unsupported_by_endpoint` or `unsupported_by_engine`, and the connection closes; for `on: true` while the call's `camera_share` reading is off, refused alone with `error: camera_off`, and the call goes on. |
| `screen` | `on` (bool, required) | **v6**, a task-engine call from the Mac, whose hello said `screen: true`. Turns the call's screen share on or off, and the camera off (see *Version 6*). Refused with `error: unsupported_by_endpoint` or `unsupported_by_engine`, and the connection closes; for `on: true` while the call's `screen_share` reading is off, refused alone with `error: screen_off`, and the call goes on. |
| `frame` | `source` (`camera` \| `screen`, required), `jpeg` (base64 JPEG, 1 B–60 KiB decoded, required), `width` and `height` (int 1–4,096, required), `captured_ms` (int ≥ 0, optional) | **v6**, the Mac only. One still of the source that is on, at most one a second (see *Version 6*). A still of a source that is off, or past the call's bounds, is dropped unanswered. Refused with `error: invalid_frame` or `frame_too_large`, or from any other endpoint `unsupported_by_endpoint`, and the connection closes. |
| `window_list` | — | **v7**, the Mac only, on a call whose `call_ready` said `window_control: true`. Asks for the windows the owner may pick from; answered with one `window_list` (see *Version 7*). From any other endpoint refused with `error: unsupported_by_endpoint`, under `openai_realtime` with `unsupported_by_engine`, and the connection closes. |
| `window_control` | `on` (bool, required), `window_id` (non-empty string ≤ 32 bytes, required with `on: true`) | **v7**, as `window_list`. `on: true` controls the window `window_id` names in the newest list, or swaps to it; `on: false` ends control. Answered with one `window_control` (see *Version 7*). Refused as `window_list` is, and a malformed one with `error: invalid_window_control`, and the connection closes. |

## Client audio

`audio_chunk` carries the microphone as the provider will hear it: the daemon
relays it untouched. A client streams 24 kHz mono PCM16 in 100 ms chunks from
`listening` to the end of the call, silence included, and before sending it:

- **cancels echo and suppresses noise.** GPT-Live's session takes no noise,
  echo or voice-detection settings, and Realtime's server-side noise reduction
  runs after the pet's own voice is already in the microphone. The macOS app
  uses Apple's voice processing (`AVAudioInputNode.setVoiceProcessingEnabled`);
  a Linux client needs the same from its audio stack, such as PipeWire's
  echo-cancel module, with the pet's playback routed through it as the echo
  reference.
- **reads the processed channel.** With voice processing on, macOS delivers
  several channels (six from a two-channel USB microphone) and the processed
  voice is channel 0; a converter left to mix them to mono produces digital
  silence.

Echo cancellation can still fail on a route: display speakers over HDMI play
about 90 ms later than they report. So under `openai_live` the daemon takes no
words heard during a reply, or for 2 s after it, as the operator's turn.

## Server events (daemon → pet)

| `type` | Fields | Notes |
|---|---|---|
| `server_hello` | `min_version`, `max_version` | Handshake reply; advertises the accepted range. |
| `state` | `state` (`idle` \| `listening` \| `speaking` \| `muted` \| `thinking` \| `reconnecting`) | Turn/session state. The vocabulary is OPEN and additive: a client that does not recognise a value falls back to its idle presentation, so the daemon may add one without a version bump — but it must never invent a value it has not documented here, or older clients silently render the call as idle. |
| `audio_delta` | `audio` (base64 PCM16), `playback_id?` | A chunk of assistant voice output. `playback_id` (**v3**, `xai_realtime` only) is the call-local id the pet reports `playback_progress` against; absent on every OpenAI call. |
| `transcript_delta` | `text`, `role` (`user`) | Realtime only. The user's whole utterance, once the provider has transcribed it. |
| `assistant_text_delta` | `text` | Realtime only. Incremental assistant text: the reply's words as they stream. |
| `assistant_text_done` | `text` | Realtime only. The reply's whole text, once its words are done. It follows the reply's deltas and is never itself a delta. |
| `tool_event` | `status`, `name`, `reason?` | Realtime only. One tool call's lifecycle, as the voice model calls Fermix's tools itself, several at once. `status` is one of three: `running` when the call starts, then `completed` or `error` when it settles; `name` is the tool's name; `reason` comes only with `error`. No field identifies the call, so a client counts the calls running. A provider reconnect (`state: "reconnecting"`) abandons every call still running: no further `tool_event` names any of them. |
| `usage` | token/cost fields | Per-turn usage. The task engines add `call_uuid`, `status: "live"`, `voice_seconds`, `voice_cost_cents` (3 decimals), `backend_turns`, `backend_cost: "unknown"` and `accounting` (`complete` \| `incomplete` \| `running`). Grok adds `voice_text_items`, the text items the call sent the voice provider, each billed as a text event; SpaceXAI reports no settled usage, so a Grok call's final `accounting` is always `incomplete`. Unknown is not zero: a backend on a subscription allowance reports `unknown`, never `0`. |
| `error` | `reason`, plus context fields | A failure; the daemon closes the connection after most errors. `reason: "call_in_progress"` refuses a `call_start` while another call is up, on any engine and from any endpoint, and optional `held_by` names the endpoint holding it (see *One call at a time*). `reason: "voice_device_elsewhere"` refuses this socket's `call_start` while the owner's voice device is a paired accessory, with `voice_device` and the daemon's `sentence`, and `reason: "voice_device_unreadable"` while the choice cannot be read, with `sentence` (see *One call at a time*). On a Grok call, `unknown_playback`, `playback_regressed` and `playback_beyond_sent` refuse a `playback_progress`, and `playback_stalled`, `playback_overflow` and `call_ids_exhausted` end one (see *Playback feedback*). For a `camera` or a `screen`, `unsupported_by_endpoint` and `unsupported_by_engine` end the call, and `camera_off` or `screen_off` refuses that object alone and the call goes on: the two `error`s that do not end a call (see *Version 4* and *Version 6*). For a `frame`, `invalid_frame`, `frame_too_large` and `unsupported_by_endpoint` end the call (see *Version 6*). For a `window_list` or `window_control`, `unsupported_by_endpoint`, `unsupported_by_engine` and `invalid_window_control` end the call; window control's own refusals ride its answers as a `reason`, never as an `error` (see *Version 7*). Optional `kind` (`update_required` \| `provider_refused` \| `cost_limit` \| `session_expired` \| `close_timeout` \| `bridge_unavailable` \| `max_session_duration` \| `provider_disconnected`) is the typed failure, and optional `detail` carries the vendor's own bounded sentence. This engine never sends `cost_limit`: a call has no limit on what it costs. An older engine, which an app may be linked to, ends a call with it, after a `usage` whose `status` is `limit_reached`. |
| `playback_stop` | — | The assistant's audio playback has stopped. |
| `call_ready` | `engine`, `call_id`, `call_uuid?`, `conversation?`, `tasks_outlive_call?`, `provider_session_id?`, `expires_at?`, `captions`, `seen_by?`, `window_control?` | **v2.** The provider session is established. Under `openai_live` the call carries audio from the `listening` before it (see *Live call sequence*). `call_uuid` is the call's durable identity and the key of its record, the same on every `task` and `usage` of the call; `call_id` stays the trace session id and restarts with the daemon. `conversation` (`chat` \| `private`, task engines only) says where the call's tasks run: `chat`, the chat's own conversation, where a task reads what was typed and the chat later reads what was asked aloud; `private`, a conversation of the call's own, kept apart from the chat. `tasks_outlive_call` (task engines only) is `true` for a call in the chat: a task still running when the call ends is not cancelled but finishes into the chat (see *A task that outlives its call*); `false` for a private call, whose tasks end with it. `expires_at` is unix seconds and is absent when the provider did not say; `captions` is true when `caption` frames will follow. `seen_by` (**v6**, task engines only) says who sees what the call shows: `agent`, the Fermix agent reading the newest still at a hand-off, the voice seeing nothing; `voice`, on a `gpt-live-1.2` call on a daemon that carries its WebRTC helper, the voice seeing the stills as well; it is there only on a call that can show something, and a client shows its camera and screen controls only then (see *Version 6*). `window_control` (**v7**, task engines only) is `true` when the call offers window control, and absent otherwise: a client shows its window picker only then (see *Version 7*). |
| `window_list` | `windows` (array of `{ id, app, title, bundle_id? }`, at most 40) or `reason` | **v7.** The answer to one `window_list` ask: the windows the owner may pick from, each `id` good for this list alone, or the reason no list could be read (see *Version 7*). Never sent unasked. |
| `window_control` | `on`, `target?` (`{ app, title }`), `reason?` | **v7.** The whole truth about window control in the call: `on: true` with its `target`, plus a `reason` when an ask was refused while control stayed on; or `on: false` with its `reason`. Sent after every `window_control` ask and whenever control ends by itself (see *Version 7*). |
| `caption` | `speaker` (`user` \| `assistant`), `delta`, `start_ms`, `end_ms` | **v2.** One verbatim transcript fragment. Concatenate `delta` bytes as received — never trim them or insert spaces — and allow user and assistant captions to overlap in time. A missing fragment is not proof of silence. |
| `call_ended` | `reason` | **v5.** The daemon ended the call itself, normally, after `state: "idle"` and before the call's last `task` and `usage` (see *Version 5*). `reason` is `goodbye` today: the owner said goodbye and the voice's goodbye has played. A client treats any `reason` as its own hang-up: no error, and the connection stays open for a fresh `call_start`. Sent only to a client at version 5 or later. |
| `task` | `call_uuid?`, `delegation_id`, `revision`, `status`, `summary?`, `server_seq?`, `detached?` | **v2.** Lifecycle of one backend delegation: `pending` \| `running` \| `completed` \| `failed` \| `cancelled`. `revision` fences a re-asked task so a late frame from an earlier revision can be dropped. `summary` is bounded to 240 characters. Backend progress belongs here, outside the spoken captions. `server_seq` (a task-engine call in the chat) is the chat timeline row the result was shown at: a result too long to say, or that cannot be said (a link, code, a table), is written to the chat whole while the voice says a short line, so a client can say the result is in the chat. Absent when nothing was shown. `detached` (a task-engine call in the chat) is `true` on the one `running` frame the daemon sends as the call ends for a task that will finish into the chat; no later `task` frame names it, since the call is over. Absent on every other frame. |

## Live call sequence

Under `openai_live` the daemon speaks to the pet in this order. Every frame
except `call_ready` is optional and may repeat; there is no spoken-response
completion event, so nothing here waits for one.

The daemon says `listening` as soon as it has accepted the call, before the
provider session is up, which takes the provider over a second: a pet streams
from that `listening` as it always does, and the daemon holds the audio, up to
ten seconds of it, until `call_ready`, then passes it on in order. So the
operator can speak as soon as the pet listens and the first words reach the
voice. A start that fails after that `listening` says so with an `error`.
A call whose voice sees (`seen_by: voice`) holds nothing: its connection plays
the microphone on its own clock, so audio held while the call starts would
stay as delay for the rest of the call. On it the daemon says `listening` only
once the voice is up, just before `call_ready` (unless the call is muted by
then), drops any audio before it, and an unmute before then says nothing until
that `listening`.

Live publishes no turn boundaries either, so the daemon reads the turn from the
audio and words it relays: `thinking` once Live's recognition has stopped
sending the operator's words for a moment and no reply has started (words heard
during a reply or just after it do not count: they are its echo), and `listening` once the voice
of a reply has had time to play out. They drive only the pet's presentation. Live's output
never stops: between replies `audio_delta` carries digital silence, one chunk
every 100 ms (every 20 ms on a `gpt-live-1.2` call whose voice sees), so a pet must read speaking from the daemon's `state` and from
the voice in the audio, never from audio merely arriving.

```
pet  -> daemon:  call_start
daemon -> pet:   state { state: "listening" }      (the call is accepted)
pet  -> daemon:  audio_chunk …                     (continuous PCM, including silence)
                 daemon opens the provider session and the backend bridge, holding the audio
daemon -> pet:   call_ready { engine: "openai_live", call_id, call_uuid, conversation, tasks_outlive_call, provider_session_id?, expires_at?, captions, seen_by? }
                 daemon passes the held audio on, in order, then each chunk as it arrives
daemon -> pet:   audio_delta … / caption …         (the voice greets the owner first; Live may stay silent)
daemon -> pet:   caption …                         (user and assistant fragments, overlapping)
daemon -> pet:   state { state: "thinking" }       (the operator has stopped speaking)
daemon -> pet:   audio_delta … / state { speaking }
daemon -> pet:   state { state: "listening" }      (the reply has had time to play out)
daemon -> pet:   task { delegation_id, revision, status: "running" }      (backend work started)
pet  -> daemon:  task_cancel { delegation_id }                            (optional)
daemon -> pet:   task { …, status: "completed" | "failed" | "cancelled", summary?, server_seq? }
daemon -> pet:   usage { status: "live", voice_seconds, voice_cost_cents, backend_turns,
                         backend_cost: "unknown", accounting: "running" }
pet  -> daemon:  call_stop
daemon -> pet:   state { state: "idle" }
daemon -> pet:   task { …, status: "running", summary?, detached: true }  (a call in the chat: a task still running)
daemon -> pet:   usage { …, accounting: "complete" | "incomplete" }       (final)
```

Or, in place of `call_stop`, the owner says goodbye (v5 client): once the voice's
reply has had time to play and its output has carried no voice for a second,

```
daemon -> pet:   state { state: "idle" }
daemon -> pet:   call_ended { reason: "goodbye" }
daemon -> pet:   task { …, status: "running", summary?, detached: true }  (a call in the chat: a task still running)
daemon -> pet:   usage { …, accounting: "complete" | "incomplete" }       (final)
```

Live cannot cancel a reply, so an `interrupt` stops it at the relay: the daemon
answers `playback_stop` and `state: "listening"`, and forwards none of the rest
of that reply. Audio after its stream has been quiet for a moment is a new reply.

The final `usage` is the settled bill for the call: `accounting: "incomplete"`
says the provider never reported a terminal duration, and an incomplete total is
never overwritten with zero. A call the daemon ends itself (session expiry, max
duration, provider disconnect) sends the same `state: "idle"` and final `usage`,
followed by `error` carrying the matching `kind`.

## Grok call sequence

Under `xai_realtime` the daemon speaks to the pet in this order. As under
`openai_live`, the daemon says `listening` as soon as it has accepted the call
and holds the pet's audio until `call_ready`; every frame except `call_ready` is
optional and may repeat.

```
pet  -> daemon:  call_start
daemon -> pet:   state { state: "listening" }      (the call is accepted)
pet  -> daemon:  audio_chunk …                     (continuous PCM, including silence)
                 daemon opens the provider session and the backend bridge, holding the audio
daemon -> pet:   call_ready { engine: "xai_realtime", call_id, call_uuid, conversation, tasks_outlive_call, provider_session_id?, captions, seen_by? }
daemon -> pet:   audio_delta { playback_id, audio } … / caption …   (the voice greets the owner first)
daemon -> pet:   caption …                         (each finished utterance once)
daemon -> pet:   state { state: "thinking" | "speaking" | "listening" }      (as the turn moves)
daemon -> pet:   audio_delta { playback_id, audio } …
pet  -> daemon:  playback_progress { playback_id, played_ms, drained: false } …   (at most every 100 ms)
pet  -> daemon:  playback_progress { playback_id, played_ms, drained: true }      (at once, on drain)
daemon -> pet:   task { delegation_id, revision, status: "running" }              (backend work started)
pet  -> daemon:  task_cancel { delegation_id }                                    (optional)
daemon -> pet:   task { …, status: "completed" | "failed" | "cancelled", summary?, server_seq? }
daemon -> pet:   usage { status: "live", voice_seconds, voice_cost_cents, voice_text_items,
                         backend_turns, backend_cost: "unknown", accounting: "running" }
pet  -> daemon:  call_stop
daemon -> pet:   state { state: "idle" }
daemon -> pet:   task { …, status: "running", summary?, detached: true }  (a call in the chat: a task still running)
daemon -> pet:   usage { …, accounting: "incomplete" }                    (final)
```

Or, in place of `call_stop`, the owner says goodbye (v5 client): once the pet
reports the voice's reply drained and nothing more is being generated,

```
daemon -> pet:   state { state: "idle" }
daemon -> pet:   call_ended { reason: "goodbye" }
daemon -> pet:   task { …, status: "running", summary?, detached: true }  (a call in the chat: a task still running)
daemon -> pet:   usage { …, accounting: "incomplete" }                    (final)
```

An `interrupt`, or the operator speaking over a reply, stops the reply: the
daemon answers `playback_stop`, and no more audio of that reply follows. An
interruption stops speech only; a task the call handed off keeps running. An
interruption of the voice's goodbye keeps the call up.

## Playback feedback

Under `xai_realtime` (v3) each stretch of assistant audio is sent under a
**playback id**: a call-local id the daemon mints, one per audio part of a
provider output item, carried on every `audio_delta` of that stretch. The pet treats the id as opaque,
at most 64 bytes, and echoes it back unchanged. Under the OpenAI engines no frame
carries one, and `playback_progress` is refused.

The pet reports what it has rendered of each id with

```json
{"type":"playback_progress","playback_id":"p17","played_ms":420,"drained":false}
```

- `played_ms` is the milliseconds of that id's audio rendered so far (PCM16,
  24 kHz, mono: 48 bytes per millisecond). It never decreases, and it never
  exceeds the audio the daemon has sent under the id.
- `drained` is `true` when everything sent under the id so far has played. An id
  that drained becomes undrained again if more audio arrives under it.
- **Cadence:** at most every 100 ms while an id is playing, and **immediately**
  when it drains or when playback stops (an `interrupt`, a `playback_stop`), so
  the daemon cuts an interrupted reply at what was actually heard.

The daemon closes the connection with an `error` whose `reason` is
`unknown_playback` (an id it never sent on this call), `playback_regressed` (a
`played_ms` below one already reported for the id) or `playback_beyond_sent` (a
`played_ms` beyond the audio sent under the id).

The daemon paces the audio by these reports: it keeps about ten seconds of
unplayed audio on the pet and holds the rest until progress frees room, so a pet
that stops reporting stops receiving audio. A Grok call whose sent audio goes
unacknowledged for 2 seconds, with nothing more reported played meanwhile, ends
with `error` `reason: "playback_stalled"`. A reply that outgrows what the
daemon holds besides (about two minutes of audio) ends the call with
`reason: "playback_overflow"`, and a call that has raised more function calls
than it can remember (1,024) ends with `reason: "call_ids_exhausted"` rather
than risk running one twice.

## A task that outlives its call

In a call in the chat (`call_ready.tasks_outlive_call: true`) a task still
running when the call ends, however it ends, is not cancelled. The daemon
sends one `task { status: "running", detached: true }` for it after
`state: "idle"` and before the final `usage`, and the task finishes into the
chat: its result is written there as a row, and the owner can cancel it from
the chat (`priv/companion/PROTOCOL.md`, *A Live call's rows*). A task that was
still waiting is started behind it when its words were heard, and otherwise
ends `failed`. Nothing more about either reaches this socket: the call is over.
A private call's tasks are cancelled when it ends, as before.

## One call at a time

A Fermix home holds one owner-voice call, whichever engine runs it
(`openai_realtime`, `openai_live` or `xai_realtime`) and whichever endpoint it
is for: this socket's calls are the `desktop` endpoint's, and a paired Fermix
accessory's are `accessory:<accessory_id>`. A `call_start` while a call is up,
or still settling (its provider session closing and its bill being settled),
is refused before any session starts with

```json
{"type":"error","reason":"call_in_progress","held_by":"desktop"}
```

and the connection closes. `held_by` names the endpoint holding the call
(`desktop` or `accessory:<accessory_id>`), so the companion can say where the
call is; it is an additive optional field, absent only when the call that held
it ended while the daemon was reading it. The call that was up is untouched. A
repeated `call_start` on the connection that holds the call is not a second
call.

The owner's **voice device** is this Mac or a paired Fermix accessory, chosen
in the Mac app's Pet (`accessories.voice_device.set` in
`priv/management/PROTOCOL.md`). While an accessory is chosen, this socket's
`call_start` is refused before any session starts, whatever the engine, with

```json
{"type":"error","reason":"voice_device_elsewhere","voice_device":"accessory:<accessory_id>","sentence":"StackChan is your voice device, so this Mac's microphone stays off. Choose This Mac in Pet to talk here."}
```

and the connection closes. `voice_device` names the chosen device in the
endpoint form, and `sentence` is the daemon's, which a client shows as it is:
while accessories are switched off and the robot is still chosen, it is
"StackChan is off but is still your voice device. Choose This Mac in Pet to
talk here." The choice never changes by itself. A choice that cannot be read
is no choice of this Mac either: the call is refused with

```json
{"type":"error","reason":"voice_device_unreadable","sentence":"The voice device could not be read. Choose one in Pet."}
```

and a tap on a robot is refused the same way, until the owner chooses again,
which writes the choice whole. `voice_device` and `sentence` are additive
optional fields that only these refusals carry, so an older client renders
them as any other `error`. An accessory's call started from the Mac and a
phone's are not refused for the choice.

## After a move: the socket bridged to the server

On a computer whose home moved to an Always On server (M97 §9.2), the
socket is the same, at the same path, and so is its handshake, answered by
this computer's engine at its own window. Every call after it runs on the
server: the computer's engine carries it over its link to the server, which
runs the voice session with its own key, tools, memory and voice setting,
and holds it as the endpoint `computer:<device_id>` under the home's one
call. An app speaks to it exactly as above, but for these:

- **Playback ids on every engine.** Every `audio_delta` of a bridged call
  carries a `playback_id`, on every engine, not only on Grok, and the
  server keeps at most about 1 s of audio unreported. A client reports
  `playback_progress` against every `playback_id` it is given, as in
  *Playback feedback*, whatever the engine: a client that reports nothing
  on an OpenAI call hears about a second of each reply, then the call ends
  `link_too_slow`. A client below version 3, which has no
  `playback_progress`, is refused at `call_start`:

  ```json
  {"type":"error","reason":"unsupported_protocol_version","kind":"update_required",
   "direction":"client_too_old","client_version":2,"min_version":3,"max_version":7,
   "sentence":"Update the Fermix app on this computer to call your server from it."}
  ```

- **The versions.** The call speaks the app's version, or the server's
  newest when the app is newer than the server.
- **One call at a time** covers the server's whole home: a `call_start`
  while a phone, or another computer, holds the call is refused
  `call_in_progress` with `held_by` `phone:<device_id>` or
  `computer:<device_id>`; a phone is refused the same way, `held_by`
  naming this computer, while it holds the call.
- **No screen and no camera.** A bridged call shows nothing: its voice is
  offered no screen share, whatever the server's `screen_share`, and its
  `call_ready` carries no `seen_by`, so the app shows no camera or screen
  controls. A `camera` or a `screen` is refused `unsupported_by_endpoint`,
  which ends the call, and a `frame` is dropped.
- **No window control.** A bridged call is never offered it: its
  `call_ready` carries no `window_control`, and a `window_list` or a
  `window_control` is refused `unsupported_by_endpoint`, which ends the
  call.
- **A link too slow, or silent.** Audio that waited 300 ms is dropped on
  either side. A link that keeps the server's audio waiting 5 s, or that
  carries nothing from this computer for 1.5 s while the server holds audio
  it waits to hear reported, ends the call with
  `{"type":"error","reason":"link_too_slow"}`, and the connection closes.
- **A dropped link** is held for 20 s: frames arrive late or not at all
  meanwhile, and the call carries on once the link is back, its state as
  the server holds it; the app's controls sent meanwhile are applied then.
- **Refusals of the engine's own**, each an `error` whose `sentence` a
  client shows as it is, after which the connection closes:

  | `reason` | When |
  |---|---|
  | `server_unreachable` | `call_start` while the computer has no link to its server, or once its server has taken a move back to this computer, until a session to it comes up again (its `sentence` says which) |
  | `desktop_revoked` | `call_start` once the server no longer knows this computer |
  | `server_too_old` | `call_start` on a server whose Fermix takes no call from a computer |
  | `busy` | `call_start` while this computer carries as many calls as it can |
  | `call_ended` | the engine ended a call itself: the link did not come back within 20 s of its first drop, the link was lost, the server no longer held the call, the server's frames waited too long for the app, or the server has taken a move back to this computer (its `sentence` says which) |

  Every other `error` is the server's, as above. Talk to Fermix off on the
  server, or its key missing there, is `error{reason: "voice_off" | "no_key"}`
  at `call_start`.
- **Ends.** A call that ends normally (`call_stop`, the server's
  `call_ended`, an end the server started with no `error`) keeps the
  connection for a fresh `call_start`, as above; one that ends after an
  `error` closes it.

After a move back the computer is the home again and its own sessions
serve the socket, as everything above describes; nothing of the bridge
carries over.
