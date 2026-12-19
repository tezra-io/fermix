# Fermix WebRTC helper protocol

The wire contract between the Fermix daemon and the `fermix-webrtc` helper, the
program that holds the WebRTC connection of a GPT-Live voice call that can show
the voice a picture (M117). OpenAI's Live API takes video only over WebRTC; the
helper holds that one connection: it carries the call's audio both ways, shows
OpenAI the still pictures the daemon passes it as an H.264 video track, and
relays the connection's data-channel events. One helper process is one
connection. The helper holds no key and decides nothing: it never makes an HTTP
request, never sees an API key, and never reads the events it relays.

**Source of truth:** the daemon's codec for this protocol and its export,
`apps/fermix_core/priv/webrtc_helper/` (this file and `fixtures/*`). The
`tezra-io/fermix-webrtc` repository vendors the export and tests its own codec
against it; its `PROTOCOL_SOURCE` names the fermix commit the export came from.
This revision was drafted in `fermix-webrtc` before the daemon had a codec, and
the daemon adopts it byte for byte. Fermix defines the protocol; the helper
implements it. The protocol names no WebRTC library.

## Roles

- **The daemon** decides that a connection is made and when it ends, holds the
  API key, starts the session itself (`POST /v1/live/sessions` with the
  helper's offer as the transport's `sdp`) and hands the helper the answer,
  writes every client event and reads every server event, and decides what the
  voice hears and sees.
- **The helper** builds one peer connection, writes its offer, applies the
  answer, carries the call's audio both ways, turns the stills it is handed
  into a video track, and relays events both ways without reading them. It
  binds UDP sockets on ports the system chooses, one per IPv4 interface
  address; they answer only ICE checks that carry the offer's and the answer's
  credentials, and carry DTLS and media only with the candidates the answer
  names. It makes no HTTP request, and reads and writes no file.

## Process

- The daemon spawns the helper as an Erlang Port in its own process group (on
  macOS through the `disclaim` exec shim) and is its only parent. The helper
  is started with no arguments and an empty environment, and reads everything
  it needs from its ops.
- **Control channel:** the helper's stdin and stdout. **stderr is not part of
  the channel**; the daemon does not read it. Diagnostics the daemon should
  keep travel as `log` events.
- **End of stdin is a `close`.** A helper whose parent has gone closes its
  connection and exits. This is what bounds a connection to the life of the
  engine that made it. A termination signal (`SIGTERM`, `SIGINT`, `SIGHUP`) is
  the same. End of stdin before `open` makes the helper exit `0` with no event:
  no connection was asked for.
- The helper exits `0` within **2 s** of sending `failed`, `0` within **2 s** of
  reading `close` or the end of stdin (sending nothing after it, unless closing
  the connection faults: then `error`), and `1` within **2 s** of sending an
  `error` event. An exit `1` with no `error`
  before it, any other exit code (`2` included, outside `--version`'s unknown
  argument), an exit after `open` with no `failed` or `error` sent and no
  `close` or end of stdin read, or no `hello` within **10 s** is a crash to the
  daemon. A helper that can no longer write its events (its stdout failed, or
  30 s of events went unread) closes its connection and exits `1` with no
  `error`.
- `fermix-webrtc --version` prints exactly `fermix-webrtc <helper_version>` and
  a line break, and exits `0`. Any other argument exits `2`.

## Control framing

**NDJSON**: one compact JSON object per line, UTF-8, `\n`-terminated, in both
directions. A line is at most 256 KiB (262,144 bytes, its `\n` not counted); a
longer line, a line that is not a JSON object, text that is not UTF-8, a last
line with no `\n`, an unknown `op` or `event`, an unknown, missing or repeated
field, a field of the wrong type (a number that is not an integer, a `null`
where the field is not said to take one), or a value outside what this
document states is a protocol error, and the side that sees it ends the
helper. An optional field that is absent is left out, never `null`. Frames the
helper sends carry `"event"`; frames the daemon sends carry `"op"`.

The `payload` field of `send` and `received` is one OpenAI event: a JSON
object whose members this protocol does not read. Any members, in any order, a
repeated name included, are the business of the daemon and OpenAI. It is
carried as it was written but for the whitespace between its tokens, which is
removed, and is at most **256,000 bytes** so written.

`fixtures/*.json` are valid frames, each one line, byte for byte what its
sender writes. `fixtures/invalid/*.json` are lines the receiving side refuses,
each one line, named for its fault.

## Versioning

A single integer, `protocol_version`, currently **1**. The helper declares it
in `hello`; the daemon refuses any other value and ends the helper. There is
no negotiation: the helper is bundled with, and pinned by, the engine release
that speaks its version, and both halves move together.

## Sequence

```
helper                                   daemon
  hello ────────────────────────────────▶   (within 10 s of spawn)
        ◀──────────────────────────────── open         (once, first)
  offer ────────────────────────────────▶   (within 5 s of open)
        ◀──────────────────────────────── answer       (once)
  connected ────────────────────────────▶   (within 10 s of answer, or failed)
  received ─────────────────────────────▶   (one server event)
        ◀──────────────────────────────── send         (one client event)
  audio ────────────────────────────────▶   (20 ms of the voice, from connected to the end)
        ◀──────────────────────────────── audio        (microphone audio)
        ◀──────────────────────────────── picture      (the newest still)
        ◀──────────────────────────────── picture_off
        ◀──────────────────────────────── close
  failed ───────────────────────────────▶   (the connection failed; then exit 0)
  log   ────────────────────────────────▶   (any time after hello)
```

`failed` is sent at most once, and nothing follows it. From `close` (or the end
of stdin) on, the helper reads no more ops and sends nothing, but an `error`
if closing the connection faults.

## The connection

The offer holds, in this order: one audio transceiver, `sendrecv`, offering
Opus (`opus/48000/2`, `minptime=10;useinbandfec=1`) and nothing else; when
`open` asks for video, one video transceiver, `sendonly`, offering H.264
constrained baseline (`profile-level-id=42e01f;packetization-mode=1;level-asymmetry-allowed=1`,
with `nack`, `nack pli` and `ccm fir` feedback) and its `rtx`, and nothing
else; and one data channel, labelled `oai-events`, ordered and reliable, called
the event channel here. Media and the event channel share one transport
(`BUNDLE`), secured with DTLS-SRTP.

ICE uses this computer's own addresses only: host candidates over UDP on every
IPv4 interface address, loopback included. There is no STUN or TURN server and
no mDNS candidate, so the offer names real addresses. Gathering is complete
before the offer is sent; there is no trickle. A network that carries no UDP
to OpenAI's addresses cannot connect.

The helper applies the answer and checks that it accepts the audio (Opus), the
video when it was asked for (H.264, received by OpenAI), and the event channel;
an answer that cannot be applied, or that refuses any of the three, is `failed`
with reason `answer_refused`. ICE then has **8 s** to find a working pair and
the whole connection **10 s** from `answer` to `connected`. Once connected, a
connection from which nothing has arrived for **8 s** is lost; one from which
nothing has arrived for 3 s is said once in a `log` event, and its recovery in
another.

## Audio

Both directions carry PCM16LE (signed 16-bit little-endian), mono, 24,000 Hz,
base64 in the `pcm` field: canonical base64 (padded, the standard alphabet).
On the connection the helper speaks Opus at 48,000 Hz, resampling each way
with a low-pass filter.

**The microphone.** The daemon sends the microphone's audio in `audio` ops of
whole samples, 2 to 16,384 bytes each, in order, as it arrives. The helper
holds up to **2 s** of it (48,000 samples) and, from `connected` until the end,
sends one 20 ms Opus frame every 20 ms on its own clock: the next 480 samples
it holds, or silence when it holds fewer (a partial frame waits for the rest).
It never drops microphone audio to catch up: lateness it has absorbed stays as
delay. An `audio` op that would take what it holds past 2 s is a `bad_request`
and none of it is kept: the daemon sends audio no faster than it arrives, so
only a daemon that sent more than 2 s ahead of the clock can cause it.

**The voice.** The helper decodes every Opus packet OpenAI sends and sends the
voice's audio as `audio` events of exactly **960 bytes** (20 ms), in order,
silence included: OpenAI sends audio continuously, and the daemon tells
silence from speech. A gap of 1 to 5 lost packets is filled before the next
packet is decoded (the last missing packet from that packet's in-band FEC, the
others by Opus loss concealment); a longer gap, or one before the first packet
that carries audio, is not filled. A packet older
than the last one decoded is dropped. Audio that arrives before `connected` is
not carried.

## Pictures

The daemon sends the newest still it has as a `picture` op, on a connection
opened with video, after `connected`. The helper decodes it and scales it to
the largest size within 1,280 × 720 that keeps its aspect ratio (each side
even, and at least 16); once it is ready, the helper encodes it as an H.264
key frame and sends it at once, then sends it again once a second (as a frame
that refers to the key frame) until a later still is shown or `picture_off`.
It prepares one still at a time, and preparing one holds up neither the
call's audio nor its events. A still is shown only if no later `picture` or
`picture_off` has come by the time it is ready, so a `picture_off` is never
undone by a still sent before it; a still that arrives while another is being
prepared replaces any still waiting, which is then neither shown nor
reported. RTP timestamps follow the time each frame is sent. Each PLI or FIR
from OpenAI is answered with a key frame of the picture shown, at most one
key frame every **300 ms** (a request that comes sooner is answered when the
300 ms are up); with no picture shown it is ignored. `picture_off` stops the
frames; the video track stays negotiated, and the next `picture` is a key
frame. A still whose header holds (the `picture` row) but whose image data
does not decode in full is not shown and ends nothing: the helper sends one
`log` at level `warn` saying why (never the image's bytes), and the picture
it was showing, if any, stays until a later still is shown or `picture_off`.
A connection's pictures are the daemon's to announce to the voice (OpenAI's
`session.instructions.append`, sent with `send`); the helper says nothing
about them.

## Events the helper sends

```json
{"event":"hello","protocol_version":1,"helper_version":"0.1.0"}
{"event":"offer","sdp":"v=0\r\no=- 4518726730184459922 1797664943 IN IP4 0.0.0.0\r\n..."}
{"event":"connected"}
{"event":"received","payload":{"type":"session.output_transcript.delta","start_ms":5200,"end_ms":5400,"delta":"It says","event_id":"event_InventedTranscript01"}}
{"event":"audio","pcm":"AAAAAAAA...(960 bytes)"}
{"event":"failed","reason":"ice_failed","detail":"no candidate pair answered within 8s"}
{"event":"failed","reason":"channel_closed"}
{"event":"log","level":"warn","message":"nothing has arrived from OpenAI for 3s"}
{"event":"error","code":"bad_request","message":"audio before connected"}
```

| Event | Fields | Meaning |
|---|---|---|
| `hello` | `protocol_version`, `helper_version` | The first line, within **10 s** of spawn. `helper_version` is not empty. |
| `offer` | `sdp` | The offer (**The connection.**), every candidate gathered, within **5 s** of `open`; the daemon posts it to OpenAI as the transport's `sdp`. `sdp` is SDP text with CRLF line ends, 1 to 65,536 bytes. Sent once. |
| `connected` | none | ICE has a working pair, DTLS is up with the certificate the answer's fingerprint names, and the event channel is open: events and audio flow from now. Sent once, within **10 s** of `answer`, or `failed` is sent instead. |
| `received` | `payload` | One message OpenAI sent on the event channel, as it was written (**Control framing.**). Every message is carried, in order, from `connected` on. A message that is not UTF-8 text, not one JSON object or longer than 256,000 bytes is not carried: the connection is `failed` with reason `bad_event`. |
| `audio` | `pcm` | 20 ms of the voice's audio, exactly 960 bytes (**Audio.**). |
| `failed` | `reason`, `detail?` | The connection failed, and the helper exits `0`; nothing follows it. `reason` is one of `answer_refused` (the answer could not be applied, or refuses the audio, the video asked for, or the event channel), `connect_timeout` (no `connected` within **10 s** of `answer`, and none of the failures below first), `ice_failed` (before `connected`: no candidate pair answered within **8 s**), `dtls_failed` (before `connected`: the DTLS handshake failed, the peer's certificate not matching the answer's fingerprint included), `channel_closed` (the event channel closed, before or after `connected`, by OpenAI or with the connection carrying it, or an event could not be sent on it: what a session OpenAI ends looks like), `connection_lost` (after `connected`: nothing arrived from OpenAI for **8 s**, or DTLS failed), `bad_event` (OpenAI sent a message on the event channel that is not UTF-8 text, not one JSON object, or longer than 256,000 bytes), `encoder_failed` (the H.264 encoder could not encode a picture), `audio_codec_failed` (the Opus encoder or decoder failed, a packet OpenAI sent that does not decode included). When two failures are seen together, the first the helper sees is the one sent. `detail`, when present, is the helper's own short description or the library's words for the daemon's record, 1 to 512 bytes; never an event's content, audio or SDP. A session OpenAI ended (`session.closed` among the `received` events) is followed by `failed` with `channel_closed` unless the daemon's `close` comes first: the helper does not read the events it carries, so it cannot tell an ended session from a broken one, and the daemon can. |
| `log` | `level` (`info` or `warn`), `message` | A diagnostic for the daemon's log, at most 512 bytes. The daemon logs it and never matches on it. Never an event's content, audio or SDP. |
| `error` | `code`, `message` | Fatal, and the last event: the helper sends it, then closes its connection (unless it is already closing) and exits `1` within 2 s of it. `code` is one of `bad_request` (a malformed or out-of-order `op`, one with an unknown or missing field, or values the helper refuses) or `internal` (a fault of the helper's own, a panic included). `message` is at most 512 bytes and may be empty. |

## Ops the daemon sends

```json
{"op":"open","video":true}
{"op":"answer","sdp":"v=0\r\no=- 794215324097187443 1797664943 IN IP4 0.0.0.0\r\n..."}
{"op":"send","payload":{"type":"session.instructions.append","event_id":"ev_share_on","delegation_id":null,"content":"Sharing has started. Use new frames to describe the current view. Don't announce this change."}}
{"op":"audio","pcm":"AAAAAAAA..."}
{"op":"picture","jpeg":"/9j/4AAQSkZJRg...","width":64,"height":48}
{"op":"picture_off"}
{"op":"close"}
```

| Op | Fields | Meaning |
|---|---|---|
| `open` | `video` | Builds the peer connection and makes the offer (**The connection.**), with a video transceiver when `video` is `true`. Exactly one per helper process, first; anything else before it, or a second one, is a `bad_request`. |
| `answer` | `sdp` | OpenAI's answer to the offer, as its `transport.sdp` gave it: SDP text, 1 to 65,536 bytes. After `offer`, once; before `offer`, or a second one, is a `bad_request`. An answer the helper cannot apply or carry is `failed` with `answer_refused`. |
| `send` | `payload` | One client event, sent as one text message on the event channel (**Control framing.**). The helper does not read it. Before `connected` it is a `bad_request`. |
| `audio` | `pcm` | Microphone audio: whole samples, 2 to 16,384 bytes (**Audio.**). Before `connected` it is a `bad_request`, as is one that would take the helper past the 2 s it holds. |
| `picture` | `jpeg`, `width`, `height` | The newest still (**Pictures.**): `jpeg` a baseline or progressive JPEG opening with the bytes `FF D8 FF`, at most 61,440 bytes (60 KiB) decoded; `width` and `height` the sides its start-of-frame header gives, each 1 to 4,096. Before `connected`, on a connection opened without video, or with values that do not hold (a `jpeg` whose start-of-frame header does not read included), it is a `bad_request`. A still that holds all of these but whose image data does not decode in full is not a protocol error: it is not shown (**Pictures.**). |
| `picture_off` | none | Stops sending frames (**Pictures.**). With no picture shown it does nothing. Before `connected`, or on a connection opened without video, it is a `bad_request`. |
| `close` | none | Closes the connection: the helper reads no more ops, sends nothing more (but an `error` if closing faults) and exits `0` within **2 s**. Before `open` it is a `bad_request`. |
