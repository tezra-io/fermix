# Fermix SIP helper protocol

The wire contract between the Fermix daemon and the `fermix-sip` helper, the
program that is the telephone on a phone call Fermix dials itself (M108): it
places one call through the owner's carrier connection, carries that call's
audio, sends keypad tones, and hangs up. One helper process is one call. The
helper holds no trust of its own and decides nothing: it never answers a call,
never registers with the carrier, and never dials a second time.

**Source of truth:** the daemon's codec, `FermixCore.PhoneCalls.PhoneLeg.Protocol`,
and the process that owns the helper, `FermixCore.PhoneCalls.PhoneLeg`. This
file and `fixtures/*` are the machine-readable export of those modules, and
the daemon's contract test asserts they never drift from it. The
`tezra-io/fermix-sip` repository **vendors this file and the fixtures** and
tests its own codec against them. Fermix defines the protocol; the helper
implements it. The protocol names no SIP library.

## Roles

- **The daemon** decides that a call is placed, holds the carrier
  connection's username and password and hands them to the helper for that
  one call, owns every bound on the call (how long it may ring, how long it
  may last, how many keys), supplies the audio the called party hears, and
  decides when the call ends.
- **The helper** opens one TLS connection to the carrier's signalling address
  the daemon names, sends one call request (a SIP `INVITE`) for the
  destination with the owner's number as caller, answers the carrier's digest
  challenge for that request with the username and password, and carries the
  call's audio. It never sends `REGISTER`, so the number never receives a
  call through it. It binds UDP sockets for the call's audio on ports the
  system chooses and opens no listener. It contacts the carrier's signalling
  address, the address-discovery server the daemon names (`stun`), and the
  media addresses the carrier names in its answer, and no other host. It
  reads no file but the system's resolver configuration and trust store, and
  writes none. Proxy variables in its environment have no effect.

## Process

- The daemon spawns the helper as an Erlang Port in its own process group (on
  macOS through the `disclaim` exec shim) and is its only parent. The helper
  is started with no arguments and an empty environment, and reads everything
  it needs from `dial`.
- **Control channel:** the helper's stdin and stdout. **stderr is not part of
  the channel**; the daemon does not read it. Diagnostics the daemon should
  keep travel as `log` events.
- **End of stdin is a `hangup`.** A helper whose parent has gone ends its call
  (withdraws it if it was not answered) and exits. This is what bounds a call
  to the life of the engine that placed it. A termination signal (`SIGTERM`,
  `SIGINT`, `SIGHUP`) is the same. End of stdin before `dial` makes the helper
  exit `0` with no event: no call was asked for.
- The helper exits `0` within **2 s** of sending `failed` or `ended`, and `1`
  within **2 s** of sending an `error` event. An exit `1` with no `error`
  before it, any other exit code (`2` included, outside `--version`'s unknown
  argument), an exit after `dial` with no `failed`, `ended` or `error` first,
  or no `hello` within **10 s** is a crash to the daemon. A helper that can no
  longer write its events (its stdout failed, or 30 s of events went unread)
  ends its call and exits `1` with no `error`.
- `fermix-sip --version` prints exactly `fermix-sip <helper_version>` and a
  line break, and exits `0`. Any other argument exits `2`.

## Control framing

**NDJSON**: one compact JSON object per line, UTF-8, `\n`-terminated, in both
directions. A line is at most 64 KiB (65,536 bytes, its `\n` not counted); a
longer line, a line that is not a JSON object, text that is not UTF-8, a last
line with no `\n`, an unknown `op` or `event`, an unknown, missing or repeated
field, a field of the wrong type (a number that is not an integer, a `null`
where the field is not said to take one), or a value outside what this
document states is a protocol error, and the side that sees it ends the
helper. An optional field that is absent is left out, never `null`. Frames the
helper sends carry `"event"`; frames the daemon sends carry `"op"`.

## Versioning

A single integer, `protocol_version`, currently **1**. The helper declares it
in `hello`; the daemon refuses any other value and ends the helper. There is
no negotiation: the helper is bundled with, and pinned by, the engine release
that speaks its version, and both halves move together.

## Sequence

```
helper                                   daemon
  hello ────────────────────────────────▶   (within 10 s of spawn)
        ◀──────────────────────────────── dial         (once)
  trying ───────────────────────────────▶   (the call request has left)
  ringing ──────────────────────────────▶   (at most once)
  answered ─────────────────────────────▶   (the call is up; audio starts)
  audio ────────────────────────────────▶   (one frame every 20 ms, from answered to the end)
        ◀──────────────────────────────── audio        (one frame to play)
        ◀──────────────────────────────── clear        (drop what is queued to play)
        ◀──────────────────────────────── key          (one keypad key)
  key_sent ─────────────────────────────▶
  key_failed ───────────────────────────▶
  no_media ─────────────────────────────▶   (answered, and the carrier sends no audio)
        ◀──────────────────────────────── hangup
  failed ───────────────────────────────▶   (the request made no call; then exit 0)
  ended ────────────────────────────────▶   (the call is over; then exit 0)
  log   ────────────────────────────────▶   (any time after hello)
```

Exactly one of `failed` and `ended` is sent, once, and nothing follows it.

## Audio

G.711 mu-law (`PCMU`), 8,000 Hz, mono, in frames of exactly **160 bytes**
(20 ms), base64 in the `pcmu` field. No other format is offered to the
carrier or accepted from it, and it travels over IPv4 only. The audio is
encrypted on the wire (SRTP, its keys exchanged in the call's own signalling);
a carrier that does not agree to that makes the call `failed` with reason
`srtp_not_agreed`, and one whose answer the helper cannot carry otherwise (no
`PCMU`, no IPv4 media address, no usable media description) with reason
`media_not_agreed`. There is no unencrypted call. The helper sends and reads
no RTCP.

**The helper is the call's clock.** From `answered` until the call ends (the
moment either side hangs up, or the connection is lost) it sends exactly one
`audio` event every 20 ms, in order: the frame the carrier sent for that
interval, or a frame of silence (160 bytes of `0xFF`) when none arrived; a
frame the carrier sent waits at most 200 ms for its turn. The daemon sends at most one `audio` op for each `audio` event it
receives, so it needs no timer of its own. The helper plays the frames it is
handed in order, one every 20 ms, and plays silence when it holds none. It
holds at most **100** frames (2 s) to play; a frame handed to a full queue
takes the place of the oldest one, and the helper says so in one `log` event
a call, which only a daemon stalled for longer than the queue can cause. It
sends audio to the carrier from the moment the call is answered, silence
included, so the carrier learns where to send the called party's audio and
never sees a dead line while the call is up. A session refresh from the
carrier is answered with the audio the call already has, which does not
change, and logged once. Before `answered` the helper
carries no audio in either direction: the carrier's ringing tone or
announcement is not passed on. `pcmu` is canonical base64 (padded, the
standard alphabet) of exactly 160 bytes, in both directions.

## Events the helper sends

```json
{"event":"hello","protocol_version":1,"helper_version":"0.1.0"}
{"event":"trying","call_id":"3c1f0a4e7b2d4c1e9a5f6b7c8d9e0f1a"}
{"event":"ringing"}
{"event":"answered"}
{"event":"audio","pcmu":"/////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////w=="}
{"event":"key_sent","id":"k1"}
{"event":"key_failed","id":"k2","reason":"not_negotiated"}
{"event":"no_media"}
{"event":"failed","sent":true,"status":403,"reason":"rejected","detail":"Caller Origination Number is Invalid D35"}
{"event":"failed","sent":true,"status":null,"reason":"media_not_agreed","detail":"the carrier's answer offers no PCMU audio"}
{"event":"failed","sent":false,"status":null,"reason":"unreachable","detail":"the carrier's address did not answer"}
{"event":"ended","by":"remote","acknowledged":true,"duration_ms":183400}
{"event":"ended","by":"local","acknowledged":true,"duration_ms":0}
{"event":"log","level":"warn","message":"the carrier sent a session refresh; answered"}
{"event":"error","code":"bad_request","message":"audio before answered"}
```

| Event | Fields | Meaning |
|---|---|---|
| `hello` | `protocol_version`, `helper_version` | The first line, within **10 s** of spawn. `helper_version` is not empty. |
| `trying` | `call_id` | The call request has been written to the carrier connection. From here the call may exist. `call_id` is the request's SIP `Call-ID`, 1 to 255 bytes of printable ASCII with no space, which the carrier's own records show. Sent once. |
| `ringing` | none | The carrier reports the called party is being alerted (a `180` or a `183`). Sent at most once. A call may be answered with no `ringing` before it. |
| `answered` | none | The called party's side answered and the helper acknowledged it: audio flows from now. It says nothing about who answered (a person, a menu, a machine). Sent once. |
| `audio` | `pcmu` | One 20 ms frame of what the called party's side sent, or silence (**Audio.**). |
| `key_sent` | `id` | The key the `key` op with that `id` asked for has been sent in full. Sent once per `key` that was sent. |
| `key_failed` | `id`, `reason` | The key the `key` op with that `id` asked for was not sent, and neither is any key still queued behind it (each gets its own `key_failed`). `reason` is `not_negotiated` (the carrier did not agree to telephone events for this call) or `call_ended`. Sent once per `key` that was not sent. |
| `no_media` | none | The call is answered and no media packet of any kind has arrived from the carrier for **5 s**, since `answered` or since the last one. Sent once per call at most. The helper keeps the call up; the daemon decides. |
| `failed` | `sent`, `status`, `reason`, `detail` | The request made no call, and the helper exits `0`. `sent` is `false` when the request provably never left (the name did not resolve, the connection or its TLS handshake failed, the certificate was refused, the address-discovery server did not answer) and `true` once it was written. `status` is the carrier's final SIP status (an integer `300`–`699`), or `null` when the carrier gave none. `reason` is one of `unreachable` (`sent` is `false`, and only then; `status` is `null`), `rejected` (the carrier gave a final status, which `status` holds; a challenge the helper cannot answer is this too), `unauthorized` (the carrier refused the username and password: it challenged the answered challenge again, a challenge marked stale included), `no_answer_from_carrier` (the request left and no final answer came within the carrier transaction's own time, **32 s** with no provisional answer; `status` is `null`), `srtp_not_agreed` and `media_not_agreed` (the carrier answered the call and the helper could not carry its audio as **Audio.** requires, so it ended the call at once, without a word on whether the carrier confirmed that end; `status` is `null`; when an answer fails in more than one way the reason is the first of: no usable audio stream, `media_not_agreed`; its encryption, `srtp_not_agreed`; no `PCMU` or no IPv4 address, `media_not_agreed`), `connection_lost` (the connection dropped after the request left and before a final answer; `status` is `null`). `detail` is the carrier's own words for the daemon's record: its reason phrase, then any `Reason` or `Warning` header text (`phrase; Reason: …; Warning: …`), at most 512 bytes; or, with no carrier answer, the helper's own short description. It may be empty. Never the password or an `Authorization` value, and the username and both numbers are replaced wherever the carrier quotes them, in whatever spelling (as they are, percent-encoded in either case, or escaped inside a quoted string), here and in `log` and `error` texts. |
| `ended` | `by`, `acknowledged`, `duration_ms` | The call is over, and the helper exits `0`. `by` is `remote` (the carrier's side hung up), `local` (the daemon's `hangup`, or end of stdin), `limit` (the helper's own `max_call_ms`) or `connection_lost` (the signalling connection dropped while the call was up; the helper has stopped its audio). `acknowledged` is `true` when the carrier confirmed the end: always for `remote`; for `local` and `limit`, when the helper's hang-up (`BYE`, or `CANCEL` for a call not yet answered) got its answer within **5 s**; never for `connection_lost`. A call not yet answered can be withdrawn only once the carrier has given a provisional answer: with none within those 5 s, `acknowledged` is `false`. Any final answer that arrives while the helper is hanging up ends the call as `ended` (never `failed`); an answer that crosses the hang-up is acknowledged and ended at once, with no `answered` and a `duration_ms` of `0`. `duration_ms` is the time from `answered` to the end, `0` for a call that was never answered. |
| `log` | `level` (`info` or `warn`), `message` | A diagnostic for the daemon's log, at most 512 bytes. The daemon logs it and never matches on it. Never a credential, never audio, never a called number. |
| `error` | `code`, `message` | Fatal, and the last event: the helper sends it, then ends its call if it has one (waiting at most **1.5 s** for the carrier's answer) and exits `1` within 2 s of it. Nothing follows `error`, so the daemon has no word on how the call ended. `code` is one of `bad_request` (a malformed or out-of-order `op`, one with an unknown or missing field, or values the helper refuses) or `internal` (a fault of the helper's own, a panic included). `message` is at most 512 bytes and may be empty. |

## Ops the daemon sends

```json
{"op":"dial","server":{"host":"sip.telnyx.com","port":5061},"stun":{"host":"stun.telnyx.com","port":3478},"destination":"+12125550100","caller_number":"+14155550100","username":"owner-connection","password":"invented-connection-password","max_call_ms":660000}
{"op":"dial","server":{"host":"127.0.0.1","port":15061,"roots_pem":"-----BEGIN CERTIFICATE-----\nMIIBinventedstandinroot\n-----END CERTIFICATE-----\n"},"destination":"+12125550100","caller_number":"+14155550100","username":"stand-in","password":"invented-stand-in-password","max_call_ms":60000}
{"op":"audio","pcmu":"/////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////w=="}
{"op":"clear"}
{"op":"key","id":"k1","key":"5"}
{"op":"hangup"}
```

| Op | Fields | Meaning |
|---|---|---|
| `dial` | `server` (`host`, `port`; `roots_pem?`), `stun?` (`host`, `port`), `destination`, `caller_number`, `username`, `password`, `max_call_ms` | Places the call. Exactly one per helper process, first; anything else before it, or a second one, is a `bad_request`. `server` is the carrier's signalling address (`host` a DNS name or an IPv4 address, `port` 1 to 65,535), reached within **10 s** over TLS (1.2 or later) with its certificate verified for `host` against the system's trust store, or, when `roots_pem` is given (PEM text holding certificates only, for a stand-in carrier in a test), against exactly those roots instead. There is no unverified or unencrypted connection, and every request of the call travels on that one connection. `stun`, when given, is asked once over UDP (one binding request, sent again within its time), before the call request, for this computer's public address, which the helper then names as where its audio comes from (the address only; the port is the one its audio socket has); with no answer within **3 s** (resolving its name included) the call is `failed` as `unreachable` and nothing is dialed. Without `stun` the helper names its own interface address. `destination` and `caller_number` are E.164 numbers. `username` (1 to 256 bytes) names the connection in the request itself (its `Contact`, escaped as a SIP address needs), and with `password` (1 to 4,096 bytes) answers the carrier's digest challenge for this request, once; neither holds a CR, LF or NUL, the rule the daemon's settings save them under. `max_call_ms` (1 to 7,200,000) is the helper's own bound on the call from `trying`: reached, it hangs up and reports `ended` with `by` `limit`. |
| `audio` | `pcmu` | One 20 ms frame to play to the called party (**Audio.**). Before `answered` it is a `bad_request`, whether or not the call is ending; once an answered call is ending it is dropped. |
| `clear` | none | Drops every frame queued and not yet played. For when the called party starts speaking over the voice. Before `answered`, and once the call is ending, it does nothing. |
| `key` | `id`, `key` | Sends one keypad key to the carrier as a telephone event (RFC 4733), never as sound in the audio: `key` is one of `0`–`9`, `*`, `#`, `A`–`D`; `id` (1 to 64 bytes) names it in `key_sent` or `key_failed`. Keys are sent one after another, in order, one every 200 ms. Before `answered` it is a `bad_request`, whether or not the call is ending; once an answered call is ending it is answered with `key_failed` and `call_ended`. |
| `hangup` | none | Ends the call: a `BYE` for an answered call, a `CANCEL` for one not yet answered, and, after `dial` and before `trying`, nothing but closing the connection. The helper then reports `ended` (or `failed`, when the request had already failed, or as `unreachable` with `sent` `false` when nothing had left) and exits. Before `dial` it is a `bad_request`. Idempotent: a second one does nothing. |
