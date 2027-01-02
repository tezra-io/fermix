# Fermix mobile companion protocol

This is the canonical wire contract between the Fermix daemon and the phone
companion apps. The daemon implementation is `FermixChannels.Mobile.Protocol`
plus `FermixChannels.Mobile.Noise`; the chat events it shares with the Mac's
companion socket are validated by `FermixCore.Companion.Protocol`. A phone app
vendors this directory pinned by checksum; it does not hand-copy event shapes.

| File | What it pins |
|---|---|
| `protocol.schema.json` | every frame header, and the pairing link (`$defs/pairingLink`) |
| `fixtures/client_events.jsonl`, `fixtures/server_events.jsonl` | one golden header per event, and more for the shapes that matter |
| `fixtures/client_binary_frames.jsonl`, `fixtures/server_binary_frames.jsonl` | frames with a raw tail, as `{header, bytes_b64}`, including one whole `event_part` run and whole chunked runs (see *Chunked payloads*) |
| `fixtures/coding_packed_line.json` | one packed Code line: its frame's `header`, its `bytes_b64` and the `line` they unpack to (see *Packed lines*) |
| `fixtures/coding_offer.json` | the payload of `offers` from a computer that has a harness beside the two its Code `detail` tells (see *Linked execution*) |
| `fixtures/pairing_links.jsonl` | a pairing link and its decoded fields, as the daemon builds it |
| `noise_vectors.json`, `push_vectors.json` | the Noise handshakes and the push encryption, byte for byte |
| `webpush_vectors.json` | the sealing of an Android phone's push, byte for byte: the Web Push standard's own example (RFC 8291) and one Fermix message with the phone's private key so an app can open it (see *Android, through Fermix's push relay*) |
| `attestation_roots.json`, `android_signers.json` | the Google attestation roots and the app's signing certificates a pairing is verified against (see *Attestation*); both are built into the daemon when it is compiled, so a change to either takes a new build |
| `relays.json` | every list of Fermix relays a release has shipped, built into the daemon; a phone takes its relays from the route it is given, never from this file (see *Remote reach*) |

**Optional fields are absent, never null.** Every field marked `?` below is
optional by omission: a value the daemon does not have is an absent key, never
an explicit `null`, and no exported field accepts one. The daemon's encoder
refuses a server event with a top-level null, and a fanned-out event it cannot
encode is dropped for that phone, logged, and the session stays up. Unknown
fields are ignored by older peers, so an additive optional field needs no
version bump.

## Transport

The listener serves TLS on its configured port (4031 by default). Its
certificate is the daemon's own, and a phone trusts it by the fingerprint the
pairing link carries (`tls_fp`), not by a certificate authority. It has two
routes and nothing else:

- `GET /healthz` answers `200` with `{"fermix":"mobile","v":<protocol version>}`,
  the version this daemon serves (the schema's `x-protocol-version`).
- `GET /ws` upgrades to the WebSocket every session runs on. A request without
  the upgrade headers is answered `426`. Any other path is `404`.

It speaks HTTP/1.1 only. A connection carries one request: any answer but the
upgrade closes it, so `/healthz` takes a connection of its own.

WebSocket compression is off, and only binary messages are accepted: a text
message closes the connection with `1003`. What the listener bounds:

| Bound | Value | Past it |
|---|---|---|
| Connections at once | 64 | a new connection waits a few seconds for a free slot, then is closed |
| TLS handshake | 10 s | the connection is closed |
| HTTP request before the upgrade | 10 s between reads; a request line of 2,048 bytes, 32 headers of 4,096 bytes each | the connection is closed; an oversized request is answered `414` or `431` first |
| From accept to the upgrade, the TLS handshake included | 15 s | the connection is closed |
| Handshake deadline: the prelude and Noise handshake, then `hello` or `pair_request` | 10 s from the upgrade; a fresh 10 s for the `hello` after `pair_approved` | close `1008` |
| One WebSocket message | 65,535 payload bytes | close `1009` |
| No inbound frame | 150 s | close `1002` |
| One Noise session | 1 hour (a phone's; a desktop's has no lifetime) | close `1000` |
| Memory of a connection that has not said `hello` | 4 MiB, fragments included | the connection is dropped with no close frame |
| Memory of a paired phone's connection | 64 MiB plus 4 × `caps.max_media_bytes` | the connection is dropped with no close frame |

A client pings well inside the 150 s idle bound, during a long download too.

## Remote reach

A daemon whose remote reach is on (`[fermix_channels.mobile] iroh`, on unless
the owner turns it off) can also be reached from any network, through
Fermix's relays and with no Tailscale. The daemon runs `fermix-iroh`, an iroh
endpoint (`../iroh_helper/PROTOCOL.md`), and gives a phone its route: the
pairing link's `iroh`, `relays` and `relays_rev` (see *Pairing link*) and an
`iroh` candidate, last, in `hello_ack` and `pair_approved` (see *Server
events*). Neither appears until the daemon's endpoint is ready, so a route a
phone holds always worked once.

The same endpoint carries the home's computers, which have no other route, so
it may run while remote reach is off for phones: the phone channel itself off,
or its `iroh` switch. A phone is then told of no route here, and one that
dials a route it holds from before is refused once its handshake names it: a
paired phone's `IK`, and a pairing's first message, are closed `1008`
(`phones not served`), with nothing sent and no failed pairing counted. A
phone already connected when the owner turns either switch off is closed the
same way. A computer's session is served throughout.

The phone dials the route's `node_id` with ALPN `fermix/mobile/1`, through the
route's relays, and opens one bidirectional stream per session. iroh's TLS 1.3
handshake proves the daemon holds the key behind `node_id`; the session inside
the stream is exactly the one a WebSocket carries, the same prelude, Noise
handshake, frames and bounds, so a relay sees addresses, sizes and timing,
never content. The daemon knows a phone by its Noise key, never by its iroh
endpoint id, which a phone may change at any time (the reference app keeps its
iroh key in memory only).

The stream carries frames where a WebSocket carries messages:

```text
uint32be length | type | payload
```

`length` counts the type byte and the payload, and is at most 65,536.

| `type` | Payload | Carries |
|---|---|---|
| `1` | one Noise message, 1 to 65,535 bytes; the prelude and the handshake messages included | what one binary WebSocket message carries |
| `2` | `uint16be` close code, then a UTF-8 reason of at most 123 bytes | a close, with the codes of *Close codes* |

- A length over 65,536 ends the stream with no close frame, before the frame is
  read. Any other frame that breaks these rules (an empty message, a close
  shorter than its code or with a reason that is not UTF-8, a `type` other
  than `1` or `2`) is closed `1002` (`mobile protocol error`).
- The daemon ends a session with a type `2` frame and then ends the stream. A
  phone that ends a session sends a type `2` frame, or none, and then finishes
  or resets its sending half. A stream whose sending half the phone leaves open
  holds one of the connection's four stream slots until the connection closes.
- A phone may keep its iroh connection between sessions and open the next
  session's stream on it, as the last one ends. A connection with no stream for
  30 s is closed (code `0`, reason `idle`); the phone dials again when it next
  needs one.
- A session that ends before `hello` or the pair request, for any reason (the
  prelude, the Noise handshake, the handshake deadline, or the phone ending
  the stream itself), ends its connection too. The daemon resets every stream
  the phone opens on that connection afterwards (code `0`) and closes it
  (code `0`, reason `refused`) once the connection's other streams have ended
  and the daemon's close frame has reached the phone. A phone whose renewal
  fails before `hello` on a kept connection dials a new one for its next
  session.
- The bounds of *Transport* hold per stream: the handshake deadline, the
  150 s idle bound (close `1002`, `no inbound frame`), the one-hour session,
  and the two memory bounds. A phone can open at most four streams at once on
  one connection.
- The outer bound is 1,024 remote connections at once. When all are taken, a
  new connection takes the place of the one that has gone longest with no
  stream open, which is closed (code `0`, reason `room`), or dropped if still
  in its handshake; the phone dials again when it next needs a connection, as
  after `idle`. A connection is refused before its handshake only while every
  one has a stream open.
- The daemon serves 64 streams at once. A stream that arrives while all 64 are
  served takes the place of the oldest one still in its handshake, which is
  closed `1008` (`mobile handshake deadline`) as the deadline would close it. A
  stream keeps its place once its IK handshake proved a paired phone's key, or
  once its `pair_request` waits for the owner; IKpsk2's first message proves
  no pairing secret, so a stream that has sent only that can still be closed.
  A pairing phone therefore stays closable through the round trip to its
  `pair_request`; a phone that makes its attestation only after the daemon's
  reply stretches that to seconds, and a stranger who opens streams faster
  than that can still close it. Once the `pair_request` arrives, the daemon
  checks it before it reads any request to make room, so its own check adds
  nothing to that window. A phone narrows that
  window by preparing its attestation before it dials (the challenge comes
  from the pairing link's secret), so that `pair_request` follows the daemon's
  reply at once. Only phones hold places so, and a pairing window takes one
  `pair_request`, so strangers cannot fill them, and a stranger's stream that
  gets a place ends its connection with its session (above). A stream that
  finds every place so held is refused before it
  reaches a session, so its connection is not ended with it: it stays open until
  it has had no stream for 30 s, and a further stream refused the same way
  starts that wait again. A stream that got past its handshake in the moment the
  daemon chose it to make room keeps its place too, so the daemon serves one
  more than 64 for each such stream, until a stream ends.
- A pairing over the route is counted like any other (see *Noise modes and
  pairing*), with the phone's endpoint id as its source: an endpoint's fifth
  failure refuses that endpoint, and no failures from other endpoints refuse
  anyone else.

The phone keeps the relays and the revision of the last route it was given and
names that revision in `hello.relay_list_rev`. The daemon's endpoint uses only
the relays every paired phone has named, so when a release adds a relay a phone
that has not reconnected since still reaches the daemon at one it knows. A
relay is never removed from the list, only repointed.

## Stack and bounds

For an established connection the layers are:

1. one WSS binary message, or one type `1` frame of a remote stream (see
   *Remote reach*); neither is the trust anchor;
2. one Noise transport message (`Noise_IK_25519_ChaChaPoly_SHA256` after pairing);
3. one mobile plaintext frame.

A mobile plaintext frame is:

```text
uint32be json_header_length | JSON header | optional raw bytes
```

The length is a 32-bit unsigned big-endian integer. There is no newline framing
and no second decoder path. The JSON header is at most 4,096 bytes. A raw chunk
is at most **60 KiB** (61,440 bytes). The complete plaintext is at most 65,519
bytes because a Noise message is at most 65,535 bytes and ChaChaPoly adds a
16-byte tag. Therefore a maximum-size raw chunk may carry at most a 4,075-byte
header including its four-byte length prefix.

Only `attach_chunk`, `pair_request` and the chunked and streamed events of
*Desktop sessions* and *Enrollment and the move* (client to daemon), and
`media_chunk`, `event_part` and those sections' chunked and streamed events
(daemon to client) carry raw bytes, and theirs is never empty, except that a
`loopback_request` or a `loopback_response` may carry an empty payload. Every
other event must have an empty raw tail. Binary golden fixtures represent the actual frame as
`{header, bytes_b64}` only so JSONL can store it; that wrapper is not sent on
the wire.

## Continuation frames (`event_part`)

A server event whose JSON header would be over 4,096 bytes (a long reply, a
history page, a `hello_ack` with long candidate names, an error with a long
message) is sent as one run of `event_part` frames instead of one frame:

```json
{"v":2,"t":"event_part","seq":S,"index":I,"count":N}
```

- The run is `N` frames, `2 ≤ N ≤ 18`, with `index` `0` to `N-1` in order and
  consecutive `seq`, and no other frame between them: the daemon encodes the
  whole run before it sends any of it.
- Each frame's raw tail is one slice, at most 60 KiB, of the logical event's
  JSON object text. That object carries `t` and the event's fields, but not
  `v` or `seq`.
- The client concatenates the tails in `index` order, decodes the result, and
  handles it as the event its `t` names, with the run's `v` and its first
  frame's `seq`. That is also how it validates it against the schema.
- The logical event is at most **1 MiB** (1,048,576 bytes, the schema's
  `x-max-event-bytes`). Past it, a `text_done` or `row` text, or the `content`
  of the one message of a `history_page`, is cut on a UTF-8 boundary and
  marked `"truncated": true`; the row in the timeline stays whole. Any other
  event that large is never sent.
- `event_part` is server-only; a client that sends one is refused as an
  unknown event. Any server event can arrive this way, `hello_ack`,
  `pair_approved` and `error` included, except `media_chunk`, whose own tail
  already fills a frame.
- A run that breaks these rules (an index out of order, a `count` that
  changes, another event inside it, a tail missing) is a protocol error the
  client closes on; the daemon never sends one.

`fixtures/server_binary_frames.jsonl` carries a whole two-frame run.

## Chunked payloads

A payload too large for one frame (a desktop's management call, a tunneled
companion line, a computer's offers, an invocation's arguments or result)
travels as frames of one event, each
with `index` (from 0) and `last` (boolean) in its header and at most 60 KiB
of the payload as its raw tail. A chunked event's header stays within 4,075
bytes, so a full tail still fits one plaintext.

- One payload's frames carry the same value of the event's key field and the
  same header fields, and arrive in `index` order, the last one marked
  `last: true`; the receiver concatenates their tails. Frames of other
  payloads, and other events, may come between them.
- A payload ends at its `last` frame. The key's next frame starts the next
  payload at `index` 0: a channel's next line, say.
- The receiver refuses with close `1002` a frame out of order (a gap), one it
  already has (a repeat), a frame whose header fields differ from its
  payload's first, and a payload past its bound. A second `last` for a payload
  that ended comes at an `index` past 0, so it is a gap.
- An empty payload is one frame, `index` 0 and `last` true, with an empty
  tail; only `loopback_response` may carry one.
- The primary holds at most 32 of a desktop's payloads open at once; one more
  closes that desktop's session `1002`.

| Chunked event | Key | Payload bound |
|---|---|---|
| `companion_line` | `channel` | 1 MiB |
| `manage` | `call_id` | 1 MiB |
| `manage_result` | `call_id` | 4 MiB |
| `loopback_response` | `request_id` | 256 KiB |
| `offers` | `rev` | 64 KiB |
| `invoke_open` | `id` | 1 MiB |
| `invoke_result` | `id` | 4 MiB |

A payload whose header says `z` is packed (see *Packed lines*). Its frames cut
the packed bytes, and its bound holds for those and for what they unpack to.

`snapshot_chunk` and `move_chunk` are streams, not chunked payloads: `index`
alone, contiguous from 0, ended by `snapshot_end` or `move_end`, and bounded
only by the disk. The binary fixtures carry a whole two-frame run each way.
`invoke_part` is a stream too, with `index` from 0 and `last`, bounded by the
size its invocation announced (see *Invocations*).

## Lanes

What a session writes rides one of three lanes: an order inside the one
session, not a second connection, and nothing on the wire names it.

| Lane | Events | Rule |
|---|---|---|
| live | `call_open`, `call_attached`, `call_line`, `call_audio`, `call_frame`, `call_close` | written first |
| interactive | every event of no other lane: chat, `manage` and `manage_result`, `companion_*`, `loopback_*`, a computer's `offers` and `link_path`, `invoke_open`, `invoke_cancel`, `invoke_result`, `invoke_status` and `invoke_restarted`, an `invoke_part` whose `size_bytes` is at most 256 KiB, `hello`, `ping`, `pong`, `error`, `ack` | written before bulk |
| bulk | `media_fetch`, `media_begin`, `media_chunk`, `media_end`, `attach_*`, `snapshot_*`, `move_*`, an `invoke_part` whose `size_bytes` is over 256 KiB, an `invoke_open`, `invoke_cancel` or `invoke_status` that names a history sitting's submit (`capability` `history`, `op` `submit`) | written when nothing live or interactive waits, one frame at a time |

- A family's events share one lane, so a lane never reorders a family's own
  events (a snapshot's `snapshot_stored` rides bulk with its chunks), except
  the invocation's: `invoke_part`, `invoke_open`, `invoke_cancel` and
  `invoke_status` take their lane from their header, so a large part's
  frames ride bulk while its `invoke_result` rides interactive (see
  *Invocations*). A request's own `invoke_cancel` and `invoke_status` name
  its `capability` and `op` and so ride its lane, and never pass it. Events
  of different lanes may overtake one another: a reply's `row` may arrive
  before the blob a `media_begin` push carries, as it does during a call.
- Within a lane, frames go in the order they were handed over: a chunked
  payload's frames stay in `index` order, and an `event_part` run is written
  whole and never split.
- `seq` still rises by exactly one per frame, in the order frames are written.
- The daemon writes, at each read, the live frames waiting (at most 128),
  then, before a bulk frame, up to 16 interactive events waiting behind it,
  then that one bulk frame; past 16 the rest go at the next read, so a flood
  of interactive events still lets one bulk frame through per 16.
- A desktop engine queues what it sends per lane, at most 256 KiB of raw
  tails live, 16 MiB interactive and 4 MiB bulk, and 4,096 frames each. An
  event its lane cannot take is refused before any of it is sent: a forwarded
  call is answered `busy` and a tunneled chat ends as too busy.
- A receiver holds every rule it held before (`seq`, chunk order,
  `event_part` runs); lanes add none.

## Noise modes and pairing

The phone is always the Noise initiator and the daemon is the responder. The
first handshake message starts with one fixed, clear five-byte prelude:

| Prelude | Pattern | Use | Responder |
|---|---|---|---|
| `46 58 4d 31 01` (`FXM1` + `0x01`) | `IK` | a paired phone's or desktop's session | the primary |
| `46 58 4d 31 02` (`FXM1` + `0x02`) | `IKpsk2` | owner-open pairing window | the primary |
| `46 58 4d 31 03` (`FXM1` + `0x03`) | `IKpsk2` | enrollment of a candidate primary, or a computer joining the home (see *Enrollment and the move*) | the primary, only while an enrollment window is open |
| `46 58 4d 31 04` (`FXM1` + `0x04`) | `IK` | the move of a home to its candidate (see *Enrollment and the move*) | the candidate engine |

The responder validates this prelude before initializing cryptographic state.
An unknown or unexpected mode is terminal; it must not try another handshake.
The phone listener (a WebSocket or a remote stream) serves `0x01` and `0x02`
alone: it closes a `0x03` or a `0x04` with `1002` (`mobile protocol error`)
before any Noise state exists. Only an open enrollment window on the primary
serves `0x03`, and only a candidate engine serves `0x04`.
The authenticated prologue is exactly the ASCII bytes `fermix-mobile-v1`
followed by the same five-byte prelude. The prelude appears on the wire only
before the first Noise message.

`IKpsk2` uses the 32-byte one-time secret of the pairing link as its PSK and
the link's `gateway_pk` as the responder's static key. After a successful
pairing handshake both sides show a six-digit SAS derived exactly as follows:

1. `digest = HMAC-SHA256(key: handshake_hash, data: "fermix-mobile-sas-v1")`
2. read the first four digest bytes as an unsigned big-endian integer;
3. reduce modulo 1,000,000 and zero-pad to six decimal digits.

A pairing session runs in this order:

1. The phone sends `pair_request` (`seq` 1) within the handshake deadline, 10 s
   after the upgrade, with the proof of its key (see *Attestation* below). A
   peer that finishes the handshake and sends nothing is closed with `1008`,
   and that counts as a failed pairing attempt from its address.
2. The daemon verifies the proof (see *Attestation*); only a phone it
   verified reaches the owner. The owner compares the SAS and decides. A
   pairing window lasts at most 120 seconds. While the owner decides, the
   daemon answers `ping` with `pong` and refuses every other event, so a
   keepalive never has to stop; an idle disconnect while a decision is pending
   is not a failed pairing handshake.
3. Approved: `pair_approved{device_id, candidates[], profiles[], push_salt,
   push[]?, primary_epoch?}`, where `push_salt` is the device's 32-byte push salt in standard
   base64 and `push[]` the push services this daemon sends through, which a
   daemon older than the list leaves out (see *Push notifications*), and
   `primary_epoch` the daemon's primary epoch, the value the newly paired phone
   starts its highest-seen epoch from (see *Primary epoch*). The phone then sends `hello` on the same session (its
   next `seq`) within a fresh 10 s, and the session goes on as a paired one.
   An iPhone's `hello` carries its assertion here as in every session, made
   for this pairing handshake (see *Attestation*).
4. Not approved: `pair_denied{reason}`, then close `4003` with the text
   `pairing <reason>`. `reason` is one word, the one the management protocol
   uses for the same ending: `denied` (the owner said no), `timeout` (the
   window ran out), `cancelled` (the owner closed the window),
   `device_disconnected` (the phone was gone when the owner approved), one
   of the three refusals of *Attestation* below, sent before the owner is asked
   (`attestation`, `attestation_unavailable` or `platform_unsupported`), or
   `busy`: another phone's request waits for the owner in this window, and
   that one goes on (below).

Failed pairing attempts are counted per source: the address of a WebSocket, or
the endpoint id of a remote stream. A source's fifth failure refuses that
source for the rest of the window: its next handshake is closed with `1002`
before any Noise state exists. Failures never close the window, so nobody but
the owner can end one, and nothing is counted while a request waits for the
owner. A window remembers at most 1,024 sources, addresses and endpoint ids
together; a failure from another source is not counted. A `pair_request` from
the same phone key as the one waiting replaces it, and the older socket is
closed with `4001`. A `pair_request` from another phone key while one waits is
answered `pair_denied{reason: "busy"}` and closed `4003` (`pairing busy`),
whether its attestation verified or not: the waiting request goes on, the
window stays open, and nothing is counted against the second phone's source.
A daemon older than `busy` closed that phone with `1002` and no `pair_denied`.
A phone that was approved but never said `hello` can pair again.

### Attestation

`pair_request` names the phone's `platform` (`ios` or `android`) and carries
`attestation`, which says what the frame's raw tail is. The tail is the proof
of the phone's key, at most 16 KiB:

| `kind` | `platform` | `attestation` | Raw tail |
|---|---|---|---|
| `android_keymint` | `android` | `{kind, cert_lengths[]}` | the Key Attestation DER certificate chain, leaf first. `cert_lengths` holds each certificate's length, 1 to 6 of them, and they sum to the tail |
| `apple_app_attest` | `ios` | `{kind, key_id}` | the one CBOR attestation object `attestKey` returned, whole, about 6 KiB. `key_id` is the key identifier `generateKey` returned, 32 bytes in standard base64 with padding |

Each kind's field is refused on the other, and so is a kind not in the table.
A request whose attestation breaks these bounds is a failed pairing attempt,
closed with `1002`.

The daemon verifies the proof before the owner is asked. The `platform` of
the device row is the one its proof verified as, never the phone's word: a
request whose `platform` is not its kind's is refused, and the row's platform
decides what each later session must show.

#### An Android phone

The daemon pairs only an Android phone whose chain:

1. attests the X25519 key the phone made the pairing handshake with;
2. leads to one of Google's attestation roots in `attestation_roots.json`. A
   root is trusted by its key, so a phone presenting an older, expired
   certificate of it still chains; every other certificate must be valid now;
3. describes a KeyMint key (attestation version 100 or later) generated in the
   phone's TEE or StrongBox, the attestation and KeyMint levels agreeing, for
   key agreement only: purpose `AGREE_KEY`, algorithm EC, curve 25519;
4. carries the challenge `SHA-256("fermix-mobile-attest-v1" || secret)`, where
   `secret` is the pairing link's 32-byte one-time secret;
5. reports a locked bootloader and a `Verified` boot;
6. names the app `io.tezra.fermix`, signed only by certificates listed in
   `android_signers.json`, all of one role (`development` or `release`);
7. has no certificate on Google's attestation status list
   (`https://android.googleapis.com/attestation/status`), `REVOKED` or
   `SUSPENDED`.

The status list is fetched when a pairing window opens, not when a phone asks,
and is used for as long as its `cache-control` max-age allows, at most a day.
A fetch is bounded at 10 s of network silence, 20 s in all and 2 MiB. A
`pair_request` that arrives while the list is still being fetched waits for it
at most 10 s. An iPhone's pairing neither reads this list nor waits for it.

An Android phone's attestation is pairing-time evidence: a reconnect is never
verified again, because its Noise key cannot leave the phone's secure
hardware. A phone paired before the daemon verified attestation keeps
working.

#### An iPhone

An iPhone's Noise key is not held in hardware that attests it, so the phone
proves a second key, made by Apple's App Attest: once at pairing, and again
in every session.

At pairing the phone makes an App Attest key (`generateKey`) and attests it
(`attestKey`) with the client data hash

```text
SHA-256("fermix-mobile-attest-v2" || secret || noise_pk)
```

where `secret` is the pairing link's 32-byte one-time secret and `noise_pk`
the 32-byte X25519 static key the phone makes the pairing handshake with. The
daemon pairs only an iPhone whose attestation object:

1. is Apple's: its `fmt` is `apple-appattest`, and `attStmt.x5c` holds the
   credential certificate and the intermediate that signed it, two
   certificates and no more, which lead to
   the Apple App Attestation Root CA in `attestation_roots.json`
   (`apple_app_attest`). The root is trusted by its key; every certificate
   under it must be valid now, and the credential certificate lives three
   days;
2. is bound to this pairing: the credential certificate's extension
   `1.2.840.113635.100.8.2` holds `SHA-256(authData || clientDataHash)`, for
   the client data hash the daemon makes from this window's secret and the
   Noise key this handshake authenticated;
3. names its key: `key_id` is the SHA-256 of the credential certificate's
   public key as an X9.62 uncompressed point (65 bytes, not its
   SubjectPublicKeyInfo), a P-256 key, and equals the credential id in
   `authData`;
4. is the app's: the RP ID hash in `authData` is the SHA-256 of an App ID
   (`<Team ID>.<bundle ID>`) listed in `apple_app_ids.json`;
5. is in an environment that App ID is listed for: the `aaguid` is
   `appattest` and seven zero bytes for production, `appattestdevelop` or
   `appattestsandbox` for development. The entry for that environment gives
   the row its role, `release` or `development`;
6. names a build that entry allows, when it names one. From iOS 27 `authData`
   ends with a CBOR map of extensions: `apple_validation_category_01`, a byte
   string of 4 bytes, little endian (2 TestFlight, 3 signed for development,
   4 App Store), must be among the entry's `categories`, and
   `apple_bundle_version_01`, a text, is recorded. An iPhone that names none
   is judged by its environment alone;
7. is for a new key: the counter in `authData` is 0, and the key is on no
   other device row.

`authData` is read by its layout and never by its flags byte: 37 bytes (the
RP ID hash, the flags, the counter), then in an attestation the `aaguid`, the
credential id and the key, and then the extensions map when bytes remain. On
iOS 27 the flags of an assertion say that attested credential data follows,
and none does.

The row keeps the key, its counter, the App ID, and the entry's role and
environment, with the category and bundle version when the phone named them.

In every session an iPhone calls `generateAssertion` after the handshake,
with the client data hash

```text
SHA-256("fermix-mobile-session-v2" || h)
```

where `h` is that session's Noise handshake hash, and sends the CBOR
assertion in `hello.attest_assertion`: standard base64, at most 512
characters (an iPhone's is about 272). The first `hello` on a pairing session
carries one too, made with that `IKpsk2` handshake's hash. The daemon serves
an iPhone's row only when:

1. the signature verifies with the row's key: ECDSA P-256 with SHA-256, over
   `nonce = SHA-256(authenticatorData || clientDataHash)` as the message, so
   those bytes are hashed twice;
2. the RP ID hash is the row's App ID's;
3. the counter is greater than the row's. It is compared and stored in one
   step, so of two sessions that show one counter, one is served;
4. a validation category, when named, is one the row's own entry allows: a
   TestFlight build replaced by the App Store's is served, and a build signed
   for development is not served on a `release` row. The category and the
   bundle version are recorded.

A `hello` that fails one of these, or carries no assertion, is answered
`error{code: "attestation"}` and closed `4003` with the text
`attestation refused`, before `hello_ack` and with nothing stored. The row
stays: the phone is not unpaired, and it pairs again to get a new key. A row
of any other platform holds no such key; it is served without an assertion,
and refused the same way when its `hello` carries one. So is a row that
records no platform, which was paired before pairing asked a phone for any
proof: it is served on its Noise key as it always was, until the owner
forgets it. An `ios` row that
holds no key, written before iPhones paired, is served to no one. The daemon
takes assertions in the order the phone made them, so a phone says `hello` on
one session at a time.

App Attest says that a genuine Apple device runs an unmodified build of the
app, and that each session comes from the phone that paired, whose key never
leaves its Secure Enclave. It says nothing of the phone's boot or of a
jailbreak, so an iPhone's pairing request and its row carry no boot state.

#### What cannot pair

A phone that fails is sent `pair_denied{reason}` and closed `4003`, and the
pairing session ends `failed` with the check that refused it; the owner is
never asked:

| `reason` | When |
|---|---|
| `platform_unsupported` | this daemon holds no trust for the request's `kind`: a daemon whose `apple_app_ids.json` lists no app pairs no iPhone. A daemon from before iPhones paired answers every iPhone so, and its pairing link names no `phones` (see *Pairing link*) |
| `attestation` | a check of the phone's platform above fails, or `platform` is not its kind's |
| `attestation_unavailable` | an Android phone's pairing: the status list is missing, past its max-age, or could not be fetched in time |

An emulator cannot pair: its key is attested at the software level under the
Android software attestation root, not Google's. Neither can a phone with an
unlocked bootloader or an unverified system, an app signed by any key but the
pinned ones (a debug keystore included), or a rebuilt app. Development pairs a
real, locked phone running a build signed with the `development` key; a build
signed with the `release` key pairs as a release build.

The iOS Simulator cannot pair: App Attest does not run there. Neither can an
app with another Team ID or bundle ID, which a re-signed app has. An iPhone
build signed for development pairs as a development build, in Apple's
development environment. A build a developer signed with the production
entitlement is in the production environment with category 3, and is refused
as a release.

The shared deterministic `noise_vectors.json` pins X25519 keys, both handshake
messages, handshake hashes, SAS values, and the first transport ciphertext for
both patterns. Private keys in that file are test material only.

After a paired `IK` handshake, the daemon authorizes the authenticated initiator
static against `devices.toml`; a key it holds no row for (a device that was
revoked, or never paired) is closed with `4003` `device unknown` before the
daemon answers, and a trust store it cannot read with `1002`.
Noise transport nonces and the application sequence both restart on every new
session. Each direction performs a deterministic Noise REKEY after exactly 2^20
frames, replacing only that direction's key while
preserving that direction's current transport nonce. A phone's one-hour
session lifetime closes and reconnects with a fresh handshake; a desktop's
session (*Desktop sessions*) has no lifetime on either side and stays up, its
keys bounded by the same 2^20-frame rekey.
A peer never performs a unilateral time-based rekey.

## Pairing link

The owner's QR code, and the `uri` of the management protocol's
`mobile.pair.start`, carry one link:

```text
fermix://pair?v=2&candidates=<JSON array>&port=<port>&tls_fp=<hex>&gateway_pk=<base64>&secret=<base64>&name=<name>&profile=<profile>&phones=<platforms>
```

The query is `application/x-www-form-urlencoded`: a space is `+`, and a `+`,
`/` or `=` of base64 is percent-encoded, so a phone decodes it with a form
decoder. An unknown parameter is ignored, so the link can gain one.

| Parameter | Value |
|---|---|
| `v` | `2`, this link format; a phone refuses a link of format `1`, which a daemon serving protocol 1 wrote |
| `candidates` | a JSON array of at most 16 hosts to try, best first: tailnet MagicDNS names, then tailnet addresses, then private LAN addresses. Like `hello_ack`'s, it keeps the best 16 of what the host finds; unlike them, these carry no interface or scope. |
| `port` | the listener's TCP port, in decimal |
| `tls_fp` | the SHA-256 of the listener's TLS certificate (DER), 64 lowercase hex digits; the phone pins it |
| `gateway_pk` | the gateway's X25519 static public key, 32 bytes, standard base64 with padding |
| `secret` | the one-time 32-byte pairing PSK, standard base64 with padding |
| `name` | the host's name, for the phone to show |
| `profile` | the daemon's configured profile (`[fermix_core] profile`, `general` unless set), which tells two Fermix homes on one host apart |
| `phones` | the platforms whose phones this daemon pairs, as `pair_request.platform` names them, joined by `,`: `android,ios`. A link without it is from a daemon that pairs Android phones alone. A phone whose platform is not named says so before it makes a key or connects, and ignores a name it does not know. It guides the phone's words only: the daemon's refusal of a `pair_request` is the check |
| `iroh` | only while remote reach is ready: the daemon's iroh endpoint id, 64 lowercase hex digits |
| `relays` | with `iroh`: the relays to reach it through, at most 8, as `host:quic_port` joined by `,`; each is the relay `https://<host>/` with QUIC address discovery on `quic_port` |
| `relays_rev` | with `iroh`: that list's revision, 16 lowercase hex digits |

The phone connects to `wss://<candidate>:<port>/ws`, trusts the certificate
whose SHA-256 is `tls_fp`, and runs `IKpsk2` against `gateway_pk` with
`secret`. The link is good while its window is open, at most 120 s, and only
once. It is shown on the call that opens the window and never logged,
traced or kept. A link with a route lets the phone pair from any network: it
tries the candidates and the route together. `fixtures/pairing_links.jsonl`
pins two links the daemon built, without and with a route, with their decoded
fields; their secrets and keys are test material only.

## Envelope, ordering, and version negotiation

Every JSON header has these required fields:

```json
{"v":2,"t":"event_name","seq":1}
```

- `v` is the event schema version.
- `t` is a closed event name. An unknown client `t` receives an `unsupported`
  error; it is never silently ignored. A client ignores a server `t` it does
  not know: it logs it and reads on, so a daemon can add a server event
  without a version bump.
- `seq` is an unsigned 64-bit integer. It starts at 1, increases by exactly one
  per sender within a Noise session, and resets only with a new session. An
  `event_part` frame takes one `seq` like any other frame. The codec validates
  its range; the socket owner validates ordering.
- Unknown payload fields are preserved and ignored by older peers, so additive
  optional fields do not require a version bump.

The first encrypted event in a paired session is `hello` and its `seq` is 1.
`hello.protocol_v` must equal the envelope `v`: it is the newest version the
client speaks. A hello may also name the oldest it speaks, `min_protocol_v`
(at least 1 and at most `protocol_v`); one that names none speaks
`protocol_v` alone, as a phone's does. The daemon serves the newest version
both windows hold: the hello's own when its window holds it, and its own
newest for a hello newer than its window whose `min_protocol_v` the window
holds. It replies with `hello_ack` at the version it serves, so the
`hello_ack`'s `v` says which, and every later frame of the session, both
ways, carries that `v`. The `hello_ack`'s `min_version` and `max_version` are
a window holding that version: to a phone the daemon's own, to a desktop the
versions both engines speak (see *Desktop sessions*). This daemon serves
protocols 2 and 3, an **N/N-1** window: the current protocol and the previous
one. (Protocol 1 shipped in daemons but no phone app ever spoke it, so
protocol 2's window was protocol 2 alone.) No other event is serviced before
hello and a second hello is terminal. A client reads `hello_ack` at the
version its `v` names, one the client speaks, and the window it names must
hold that version, whatever the daemon's own newest is. A hello that names no
oldest is served exactly as before `min_protocol_v` existed.

**Protocol 3: a row may carry any number of block types.** On protocol 3 a
`text_done`, a `row` and a history message may carry any number of block
types under `blocks`, one block of each, and a phone skips a type it does not
know. Protocol 3 brings two, `events` and `trips` (see *Timeline shapes*), so
a phone that names no type is sent at most four; a type added after protocol
3 is sent only to a phone at protocol 3 that named it (see *What a phone
draws*). A session at protocol 2 is sent only `places` and `checklists`
blocks, wherever a row reaches it (its `text_done`, its `row`, a
`history_page` message), since a protocol 2 phone app refuses a row with
more than two blocks; and its turns are written for a phone that draws no
events. A session at protocol 3 has its
turns told that their events are drawn under the reply. Beside this and push
through the relay, below, nothing changes: every protocol 2 event, field and
rule holds unchanged on protocol 3.

**Protocol 3: push through the relay.** On protocol 3 a phone's `hello_ack`
`caps.push` and its `pair_approved` `push` name `fcm`, Google's push service
through Fermix's push relay, after `apns` when both run, and the phone answers
with `push_subscribe` (see *Android, through Fermix's push relay*). A session
at protocol 2 is told exactly what it was before: its push lists name `apns`
alone, and `push_subscribe` there is the unknown event it always was
(`unsupported`, close `1002`), since a protocol 2 phone app reads the push
list as `apns` alone. A desktop's session is never told `fcm`: a computer is
not pushed.

**An engine's hello names its window** when it is the initiator (a
computer's desktop session to its server, a move's check of its new server;
see *Desktop sessions*): it says `hello` at its newest version and names its
oldest as `min_protocol_v`, then speaks the version the `hello_ack`'s `v`
chose. A server frame at a version the engine does not speak is refused,
naming the server's side (`server_too_old` or `server_too_new`), and the
session closes `1002`. So a computer a version ahead of its server links, as
does one a version behind, which the server's own window serves; two apart,
the server refuses the hello naming the side that must update. A session
that says no `hello` (an enrollment, a move's copy) speaks the oldest version
its engine serves and is served the version of its first frame.

A `pair_request` whose `v` is outside the window, or a `hello` with no
version in common with it, is answered with a typed refusal, then close
`1002` with the text `unsupported mobile protocol version`. The refusal is
encoded at the daemon's own version, `seq` 1:

```json
{"v":3,"t":"error","seq":1,"code":"unsupported_protocol_version","message":"…","direction":"client_too_old","client_version":1,"min_version":2,"max_version":3}
```

`direction` is `client_too_old` (the app must update) or `client_too_new`
(Fermix must update). It is never counted as a failed pairing attempt.

Rollout order is daemon first (add N+1 while retaining N), then app. Rollback is
the reverse. The app must never ship a required version before a released daemon
accepts it.

### What a phone draws

Protocol 3 is the phone's wire, and a block type added after it moves no
version: a phone names the types it draws in its `hello`, as
`caps.phone.draws`, and such a type is sent only to a session whose hello
named it. The two such types, `choices` and `email_drafts`, are in
*Timeline shapes*.

```json
{"v":3,"t":"hello","seq":1,"device_id":"device-1","app_version":"0.2.0","last_server_seq":0,"protocol_v":3,"caps":{"phone":{"draws":["choices","email_drafts"]}}}
```

- `caps.phone.draws` holds at most 32 names, each matching
  `^[a-z][a-z0-9_]{0,31}$`, as a phone sends it. The daemon reads more than
  that, so a later phone that names more still gets its chat: it reads the
  first 32 entries and skips an entry it cannot read (one that is not a
  string of that form). Only a `caps.phone` that is not an object, or a
  `draws` that is not a list, refuses the hello `invalid_field`
  (`caps.phone`), as a malformed `caps.computer` does. Any other key of
  `caps.phone` is ignored.
- The daemon reads the names it sends by name, `choices` and
  `email_drafts`, and ignores every other name: one it does not know, and
  `places`, `checklists`, `events` and `trips`, which keep protocol 3's
  version rule whatever the list says.
- What the hello named holds for the session. Only such a session at
  protocol 3 is sent the type, on a `text_done`, a `row` and a
  `history_page` message alike, and only a turn on it is offered a tool that
  makes the block. Every other session, a phone's that named none and one
  at protocol 2 among them, is sent neither type. A Fermix app's companion
  connection names its own, by the same rule (`priv/companion/PROTOCOL.md`,
  *Which blocks a client draws*).
- Nothing is echoed: `hello_ack` says nothing of it. A daemon older than the
  list ignores the key, as it ignores any key of `caps` it does not know,
  and sends neither type, so a phone names its types to any daemon and draws
  what it is sent. A desktop's session reads none of it.

### Primary epoch

`hello_ack` and `pair_approved` carry `primary_epoch`, a positive integer: how
many times this daemon's home has become the primary engine. It is 1 from the
home's first boot as the primary and goes up by one each time the home moves to
another host or is restored from a snapshot; it never goes down. The gateway key moves
with the home, so a retired copy of it presents the same key, and the epoch is
what tells the two apart. This daemon always sends it; a daemon older than the
epoch leaves it out, as it leaves out every field added after protocol 2
shipped, so neither event needs a version bump.

A phone keeps the highest `primary_epoch` it has seen, across sessions,
starting from the one `pair_approved` gave it, and sends it as
`hello.primary_epoch`. A `hello_ack` with a lower one, or with none once the
phone has seen one, is a stale primary: the phone refuses it by that name,
closes the session without showing that daemon's timeline or sending it
anything, and tells the owner that this Fermix is an older copy of the one that
moved. The phone resets the value only when it re-pairs.

The daemon refuses a `hello` whose `primary_epoch` is greater than its own with
the `error` code `stale_primary`, `message` `This engine is at epoch <mine>; you
have seen epoch <theirs>: the primary moved, reconnect to the current one`,
then closes `1002` with the text `stale primary`. It serves nothing of that
session and records nothing of the phone. A lower or absent `primary_epoch` is
served.

## Client events

| `t` | Required payload | Rules |
|---|---|---|
| `hello` | `device_id`, `app_version`, `last_server_seq`, `protocol_v`; `min_protocol_v?`, `relay_list_rev?`, `primary_epoch?`, `platform?`, `attest_assertion?`, `caps?` | first paired-session event; `protocol_v` is the newest version the client speaks and `min_protocol_v` the oldest, at most `protocol_v`, absent when it speaks `protocol_v` alone (see *Envelope, ordering, and version negotiation*); `relay_list_rev` is the revision of the relay list the phone holds (see *Remote reach*), 16 lowercase hex digits; `primary_epoch` is the highest primary epoch the phone has seen, absent when it has seen none (see *Primary epoch*); `platform` is a desktop's alone, the system its computer runs, and a phone never sends it (see *A computer's own record*); `attest_assertion` is an iPhone's alone, its App Attest assertion for this session in standard base64, at most 512 characters, sent in every `hello` (see *Attestation*); `caps` is what the client says of itself beyond its version: a phone's `caps.phone.draws`, the block types it draws that are sent by name (see *What a phone draws*), a desktop's `caps.computer` (see *A computer's own record*) |
| `msg` | `client_msg_id`, `profile_id`, `text`, `attach_ids[]` | text or at least one attachment is required |
| `attach_begin` | `attach_id`, `kind`, `mime`, `size_bytes`, `sha256`; `name?`, `poster_of?` | SHA-256 is announced before transfer so the host can deduplicate. `kind` is one of `image`, `animation`, `video`, `audio`, `voice`, `document`, `file`; the daemon names the kind from the bytes itself and reads `kind` as a hint. `voice` is a recording the owner made in the app: the daemon treats it as the owner's own words, while `audio` (an audio file attached or forwarded) is treated as content someone else could have written. The row's `media_refs` and every media event name a `voice` upload `audio`. A daemon older than `voice` reads it as no hint and handles the recording as an audio file, so a phone sends `voice` without checking the daemon's version. A still sent with `poster_of` set to a video's `attach_id` is that video's poster frame, not an attachment of its own |
| `attach_chunk` | `attach_id`, `index` + raw bytes | contiguous zero-based indexes; raw bytes ≤60 KiB |
| `attach_end` | `attach_id`, `sha256` | host verifies announced size and digest |
| `command` | `client_msg_id`, `profile_id`, `name`; `args?` | uses the normal command registry; `name` is lowercase letters, digits and `_` |
| `cancel` | `profile_id`, `client_msg_id` | stops that request's turn, running or waiting, and no other; never answered |
| `history_pull` | `profile_id`, `limit`, and exactly one of `after_seq` or `before_seq` | limit is 1–200; `after_seq` (≥ 0) pages forward and `before_seq` (≥ 1) backward, each any unsigned 64-bit value |
| `media_fetch` | `ref` | re-download a content-addressed blob |
| `push_register` | `apns_token`, `environment` | environment is `development` or `production`; it replaces a subscription the phone held (see *Push notifications*) |
| `push_unregister` | — | clears this phone's token or subscription: its notifications cannot show, so no push may come. A phone sends it only to a daemon whose `caps` carries `push[]`, which came with it: an older daemon answers it `unsupported` and closes, as it does any unknown event |
| `push_subscribe` | `service`, `address`, `p256dh`, `auth` | protocol 3 only: the phone's subscription through Fermix's push relay, which replaces an APNs token it held (see *Android, through Fermix's push relay*). `service` is `fcm`, the only one; `address` is the phone's address at Google, its Firebase Installation ID, 1 to 256 letters, digits, `_` and `-`; `p256dh` is the phone's P-256 public key, 65 bytes whose first is `0x04` and a point on the curve, and `auth` its 16-byte secret, each in base64url without padding. A field outside its shape is a malformed frame |
| `ack` | `server_seq` | cumulative cursor of the rows this connection has announced (drawn in an open chat, or notified), never only received; a row at or below it pushes this phone nothing (see *Push notifications*) |
| `read_state` | `profile_id`, `read_up_to_seq` | monotonic read frontier |
| `request_status` | `client_msg_ids[]` | 1 to 32 ids of requests this phone sent; see *Requests after a reconnect* |
| `pair_request` | `device_name`, `model`, `app_version`, `platform`, `attestation{kind, cert_lengths[]}` or `attestation{kind, key_id}` + raw bytes | first event inside an IKpsk2 pairing session; each text field is ≤128 bytes of valid UTF-8 and must contain no C0/C1/DEL control characters; the raw bytes are the proof `attestation` names, an Android phone's certificate chain or an iPhone's attestation object (see *Attestation*) |
| `unpair` | — | best-effort self-removal; host CLI remains authoritative |
| `ping` | — | keepalive |

`profile_id` is `main`, the one profile; any other is refused with
`unsupported_profile`.

These are a phone's chat events; its call events are in *Calls from the
phone*. A desktop's, enrollment and the move have sections of their own
below, and *Who may send what* says which session may send which.

What each is answered with:

| Client event | Answer |
|---|---|
| `hello` | `hello_ack`, then every approval still waiting (see *Approvals*) |
| `msg`, `command` | `accepted`, then the request's rows and turn; `error{client_msg_id}` if it fails |
| `attach_begin` | `attach_status{status:"upload"}`, or `attach_status{status:"present"}` when the digest is already stored |
| `attach_chunk` | nothing; a refused chunk is an `error` |
| `attach_end` | `attach_status{status:"present"}` once size and digest check out |
| `cancel`, `ack`, `push_register`, `push_unregister`, `push_subscribe` | nothing; a refused one is an `error` |
| `read_state` | the frontier as `read_state`, to every client of the profile, this one included |
| `history_pull` | `history_page` |
| `request_status` | `request_status_page` |
| `media_fetch` | the blob as `media_begin`, `media_chunk`s and `media_end`, or an `error` naming its `ref` |
| `unpair` | close `4003` |
| `ping` | `pong` |

A client must not upload chunks after `present`.

## Server events

| `t` | Required payload | Rules |
|---|---|---|
| `hello_ack` | `session_id`, `min_version`, `max_version`, `profiles[]`, `candidates[]`, `history_head_seq`, `read_up_to_seq`, `caps{}`; `primary_epoch?` | completes hello negotiation; its `v` is the version the session is served, which `min_version` to `max_version` holds: the daemon's window to a phone, the versions both engines speak to a desktop; `primary_epoch` is the daemon's primary epoch, which this daemon always sends and a daemon older than the epoch leaves out (see *Primary epoch*) |
| `accepted` | `client_msg_id`, `duplicate`; `server_seq?` | durable receipt for a `msg` or `command`; clears the outbox item |
| `attach_status` | `attach_id`, `status` | status is `upload` or `present` |
| `turn_started` | `profile_id`, `turn_id`, `in_reply_to` | begins streamed draft |
| `text_delta` | `turn_id`, `text`; `replace?` | streamed delta; `replace: true` makes `text` the whole bubble |
| `tool_event` | `turn_id`, `tool`, `phase`; `detail?` | phase is `start` or `stop`; detail ≤512 bytes |
| `text_done` | `turn_id`, `server_seq`, `text`; `ts?`, `blocks[]?`, `echoes_approval?`, `truncated?` | seals one bubble of a turn: its canonical text at its row (to a phone that draws `email_drafts`, a row with drafts as its sentence alone; see *Timeline shapes*), and `ts`, the time that row stores as its `row` and history message carry it (absent from an older daemon); `echoes_approval` is the row's, on an answer that only repeats how an approval card ended (see *Approvals*) |
| `turn_done` | `turn_id` | a completed turn's ending, once, after its last `text_done` |
| `media_begin` | `ref`, `server_seq`, `kind`, `mime`, `size_bytes`, `sha256`; `filename?`, `caption?` | starts outbound media |
| `media_chunk` | `ref`, `index` + raw bytes | contiguous zero-based indexes; raw bytes ≤60 KiB |
| `media_end` | `ref`, `sha256` | completes outbound media |
| `turn_error` | `turn_id`, `code`, `message` | terminal turn failure; message ≤512 bytes; `code` `uncertain_after_restart` ends a request the daemon will not run again after a restart (see *Delivery and failure behavior*) |
| `row` | `profile_id`, `server_seq`, `role`, `text`, `ts`, `media_refs[]`; `kind?`, `client_msg_id?`, `in_reply_to?`, `metadata?`, `link_previews[]?`, `blocks[]?`, `echoes_approval?`, `truncated?` | a timeline row this client did not stream |
| `reaction` | `in_reply_to`, `emoji` | reacts to a client message id |
| `approval` | `approval_id`, `kind`, `text`, `token`, `ttl_s`, `approve_command`, `deny_command`; `detail?`, `always_command?` | command routes are nonempty and at most 1,024 characters; token is submitted but never rendered; `always_command` is sent only on a card that offers Always allow (see *Approvals*) |
| `approval_resolved` | `approval_id`, `outcome` | approved, denied, or expired |
| `link_preview` | `in_reply_to`, `url`, `site`, `title`; `link?`, `description?`, `image_ref?`, `icon_ref?` | host-resolved preview of the row at `in_reply_to` |
| `read_state` | `profile_id`, `read_up_to_seq` | the frontier, after any client moved it |
| `history_page` | `profile_id`, `messages[]`, `next_after_seq`, `history_head_seq`; `prev_before_seq?` | exact server-sequence cursor page; see *History pages* |
| `request_status_page` | `requests[]` | how each request `request_status` named stands |
| `notice` | `kind`, `text` | reserved: in the catalog, never sent yet |
| `pair_approved` | `device_id`, `candidates[]`, `profiles[]`, `push_salt`; `push[]?`, `primary_epoch?` | completes pairing; `push_salt` is the device's push salt, 32 bytes in standard base64; `push[]` as `caps.push`, which this daemon always sends and a daemon older than the list leaves out; `primary_epoch` as `hello_ack`'s, the phone's first highest-seen epoch |
| `pair_denied` | `reason` | terminal pairing refusal |
| `error` | `code`, `message`; `client_msg_id?`, `ref?`, `direction?`, `client_version?`, `min_version?`, `max_version?` | a refusal; message ≤512 bytes; see *Errors* |
| `pong` | — | keepalive response |
| `event_part` | `index`, `count` + raw bytes | one frame of a longer event; see *Continuation frames* |

`accepted.server_seq` is present only on a duplicate whose request already has
a reply row: that reply's seq. A first `accepted` never carries it.

`hello_ack.candidates[]` and `pair_approved.candidates[]` hold at most 16
routes for later reconnects, best first: `{host, interface, scope}`, where
`host` is an address or a MagicDNS name of at most 253 bytes and `scope` is
`lan` or `tailnet`. While remote reach is ready the last of them is the route
`{kind: "iroh", node_id, relays[], relays_rev}`, each relay `{url,
quic_port}`, and the host routes are cut to 15. On a desktop's session the
route also carries `addrs[]`, 1 to 8 direct UDP addresses (`ip:port`, an IPv6
address in brackets) the desktop dials beside the relays: an Always On
server's tailnet addresses at its fixed port, read when the `hello_ack` is
sent, and absent when it has none; a phone's route never carries them. A host route has no `kind`;
a phone skips a candidate whose `kind` it does not know. A daemon whose listener is bound to one address lists only
that address, with its MagicDNS name when it is a tailnet address, here and in
the pairing link. A daemon that cannot list its addresses sends an empty list,
and the phone keeps the routes it holds. `profiles[]` is `{id, name}`, the
name at most 128 bytes.
`caps` carries `commands[]` (`{name, aliases[], description}`, the command
palette), `media`, `streaming`, `turn_done` (true: every turn a request opened
ends with `turn_done` or `turn_error`), `max_media_bytes`, the largest
attachment the daemon takes, and `push[]`, the push services this daemon sends
through, each once, empty when it pushes through none: `apns` while its APNs
push runs, then, on protocol 3 and to a phone, `fcm`, which every phone
channel sends through and which needs no setting (see *Android, through
Fermix's push relay*). Every phone gets the same list, and a phone offers
notifications only when its own platform's service is in it: an iPhone does
when `apns` is listed, an Android phone when `fcm` is. A daemon older than the
list sends no `push`. A phone's `hello_ack` also carries
`call`, whether this primary serves a call from the phone now (see *Calls
from the phone*), `lists: true`, that it takes the phone's list channel
(see *Lists on a phone*), `trips: true`, that the channel serves the
owner's trips too (see *Trips on a phone*), and `dictation: true`, that it
takes the owner's live dictation (see *Dictation on a phone*); an older
primary's may lack any of them, and a phone opens a list channel only on
`lists: true` and sends a trip event on it only on `trips: true` and a
dictation event only on `dictation: true`. A desktop's
carries `computer` instead, which of a computer's own events the primary
takes (see *A computer's own record*); a phone's never does. A `hello_ack` with 16 numeric candidates and the whole
command catalog fits one frame; one whose candidates are long MagicDNS names
arrives as an `event_part` run.

`error.ref_seq` is reserved: the schema names it, and the daemon never sends
it.

### Timeline shapes

A `history_page` message is the exported timeline shape and nothing else:
`server_seq`, `role`, `content`, `ts` (RFC 3339, UTC), `media_refs[]`, plus
optional `kind` (`text` or `media`), `client_msg_id`, `in_reply_to`,
`metadata`, `link_previews[]`, `blocks[]`, `echoes_approval` (the
`approval_id` of the card an answer only repeats the end of),
`answers_approval` (the card the user's row answered and how it ended; see
*Approvals* for both, which never sit inside `metadata`) and `truncated`.
Internal storage columns are never shipped, and `metadata` never holds a null.

A `media_refs[]` entry carries `ref`, `kind`, `mime`, and `size_bytes`, plus
optional `sha256`, `filename`, and `caption`.

A `link_previews[]` entry is a preview stored on its row, as `link_preview`
sent it: `url`, `site`, `title`, and optional `description`, `image_ref` and
`icon_ref`, plus optional `link`, the address the row's text wrote (a preview
stored before links were kept has none). A row carries at most 4, and has the
key only when it has one.

`blocks[]` are records a reply carries, such as the places a search found
that it recommends, the lists or trips its turn read or changed, or the events
its turn stored, changed or listed, which the Mac's chat draws beside the text,
and a phone's turn carries too (*Lists on a phone*): the shape and rules are
the companion socket's (`priv/companion/PROTOCOL.md`, *Blocks under a reply*,
*Which blocks a client draws*). A row has the key only when it has one. The
text stands alone, so a phone may ignore them, and skips a block `type` it
does not know. Which types a session is sent is its protocol's: at protocol
2, `places` and `checklists`, at most one of each; at protocol 3 any number
of types, one block of each, `events` and `trips` among them. A snapshot of
tool records (`places`, `events`) is drawn from the protocol that brought it;
a kept kind (`checklists`, and from protocol 3 `trips`) by a phone whose list
channel pulled its index. A type sent by name (`choices`, `email_drafts`) is
sent to, and drawn by, a phone at protocol 3 whose hello named it, and a
companion connection on version 8 or later whose hello named it, and no
other session (see *What a phone draws*).

An `events` block is the companion socket's, field for field: every event
the turn's event tools returned, one to eight, each `{event_id, title, kind,
date, time?, timezone, yearly?, status, change?, when, reminds?, rings?}`,
the engine's sentences in `when`, `reminds` and `rings`, and a date a phone
draws its tile from. A turn on a protocol 3 session is told its events are
drawn, so its text confirms in a sentence.

A `trips` block is the companion socket's too, field for field: the owner's
trips the turn's trip tools read or changed, one to four, each `{trip_id,
title, rows[]}`, the ids of the days and stops the turn added or changed,
none for a trip it only read. Ids and the title, never a stop's words: a
phone draws a trip as it stands now, once its channel pulled the trips index.

A `choices` block is sent by name: the two or three short
answers the reply's question offers, in the order the reply gives them.

```json
{"type":"choices","choices":["Book Thursday","Friday instead","Not now"]}
```

A chip is plain words and carries nothing else: a phone draws each as a
chip, and a tap sends exactly those words as the owner's ordinary `msg`, so a
tap adds nothing to the wire. The reply's text names the options itself; the
block only adds. A reply whose sentence is empty or blank carries no
`choices` block: its text, less any drafts' words (see *A row's text differs
by reader*), so a reply that is its email drafts alone carries none. Each
chip:

- is 1 to 32 characters (code points) and at most 128 bytes;
- has no leading or trailing space;
- holds no character the owner cannot see (below) but U+0020, the ordinary
  space;
- holds no `://` and no `www.`, in any case, and none of
  `` * _ ` ~ [ ] < > | # ``;
- does not start with `/`;
- is not the words of an approval card's answer, `Approve`, `Deny` or
  `Always allow`, in any case (see *Approvals*), so a question a page or a
  message shaped can never look like a card;
- equals no other chip of its block, ignoring case.

**A character the owner cannot see**, which no chip and no address (below)
holds, is one of general category Cc, Cf, Co or Z (a control character, a
format character such as a direction mark or a zero-width joiner, a
private-use code point, and every space and separator), or, whatever its
category, one of U+034F, U+115F–U+1160, U+17B4–U+17B5, U+180B–U+180F,
U+2065, U+2800, U+3164, U+FE00–U+FE0F, U+FFA0, U+FFF0–U+FFF8 and
U+E0000–U+E0FFF, which draw nothing or a blank. A variation selector is
one, so a chip of an emoji drawn with one (U+2764 U+FE0F) is refused where
a plain one (U+1F44D) passes. A code point Unicode has not assigned is not
one by that alone: which those are changes with each checker's Unicode
tables, and a phone's own check gives the daemon's answer.

An `email_drafts` block is sent by name: the email drafts the
turn made, one to three, in the order it made them,
`{"type":"email_drafts","drafts":[draft, …]}`. A draft:

```json
{"draft_id":"dr_0a1b2c3d4e","from":{"plugin":"gmail","name":"Gmail","address":"me@example.com"},"to":["anna@example.com"],"cc":["bob@example.com"],"bcc":["carol@example.com"],"subject":"Lunch on Thursday","body":"Hi Anna,\n…","text":"…"}
```

| Field | What |
|---|---|
| `draft_id` | The engine's id for the draft: `dr_` and 10 of `0-9a-z`. |
| `from?` | The mailbox the mail would leave from, written by the engine; the key is absent when the draft was made with no mail plugin connected, which names no mailbox to send it from. `plugin` is the mail plugin's id, an open set (`gmail`, `agentmail`, later others), matching `^[a-z][a-z0-9_]{0,63}$`; `name` its display name, for the card's head line, 1 to 64 bytes on one line: no control character and no line or paragraph separator; both are never the model's. `address?` is the mailbox's address, absent when there is none: Gmail's signed-in address, or for AgentMail the inbox the draft names, when that inbox is a bare address. The engine does not check that an AgentMail inbox is the owner's when it drafts; AgentMail refuses to send from an inbox that is not. |
| `to?` | 1 to 20 addresses; the key is absent while the draft names no recipient yet. |
| `cc?`, `bcc?` | 1 to 20 addresses each; the key is absent when there are none. |
| `subject` | 1 to 250 bytes on one line: no control character and no line or paragraph separator. |
| `body` | Plain text, 1 byte to 16 KiB: line breaks (`\n`) and tabs allowed, no other control character. |
| `text` | The engine's words for the draft: exactly what every reader that does not draw the card reads at the end of the row's text, and what a card whose fields a phone cannot read is drawn from; Copy on a card takes the body, or these words where the card is drawn from them. Plain text, 1 byte to 32 KiB (32,768 bytes): line breaks and tabs allowed, no other control character. Its form is not part of this contract, and a phone never parses it. |

An address is bare, `local@domain`: one `@`, no display name, none of
`< > , ; "`, no character the owner cannot see (above; a space among them),
at most 254 bytes.

**A draft has what it has.** A mailbox is needed only to send a mail and a
recipient only once it is known, so a draft made with no mail plugin
connected has no `from`, and one that names no recipient yet has no `to`;
each is an absent key, never `null` or an empty list, and a phone draws what
a draft has. Such a draft rides only the `email_drafts` block, which is sent
only to a session whose hello named `email_drafts`, so no phone older than
the block is ever sent one, with or without `from` and `to`. A phone that
reads a draft's fields whole, as the phone app built before either could be
absent does, draws such a draft from its `text` under the word "Email", and
refuses nothing: the row, its sentence and its other blocks stand.

```json
{"draft_id":"dr_3y4z5a6b7c","subject":"Broken heater","body":"Hello,\n…","text":"Email draft, not sent\n\n- Subject: Broken heater\n\n…"}
```

**A row's text differs by reader.** A row with an `email_drafts` block is
stored with the reply's sentence, then each draft's `text` in block order,
joined by a blank line (`"\n\n"`); a row whose sentence is empty is stored
with the drafts' words alone. A session sent `email_drafts` is sent that text
with the drafts' words cut off its end, the sentence alone, as `text_done`'s
`text`, `row`'s `text` and a history message's `content`. The sentence may
be empty, and a phone then draws the card alone. Every other reader, a phone
or a companion connection that named no `email_drafts` among them, is sent
the whole text and no `email_drafts` block, so it reads the drafts in words.
The cut is by
the block's own `text` values: the text is cut to `""` when it is the drafts'
words joined, and to the part before `"\n\n"` and those words when it ends
with them. A row whose text does not end with them is one the daemon never
writes; were one stored, every session would be sent it whole and without
its `email_drafts` block. A row's link previews come from its sentence
alone.

A `row` is the same message with `text` in place of `content`, plus
`profile_id`. It is the companion socket's `row` event, which on that wire
carries only `server_seq`, `role`, `text`, `ts`, `client_msg_id`, `kind` and
`metadata`; on this wire it carries the whole message, so a phone shows a row
it did not write as a history page would. A GPT-Live call's row carries
`metadata.call` (`priv/companion/PROTOCOL.md`, *A Live call's rows*), and a
message a scheduled job's or a cue's run sent carries `metadata.origin`
(`priv/companion/PROTOCOL.md`, *Where a message came from*).

## One timeline

The profile's timeline is one, shared by every phone and by the Mac's
companion socket (`priv/companion/`): its rows, `server_seq` numbering and read
frontier are the same whoever reads them. `server_seq` is assigned inside the
write that stores the row, from a per-profile counter that never goes back; the
daemon never renumbers or reorders a row.

Every row is announced live to every connected phone as it is written:

- the reply to a phone's request, as a `text_done` at its row, to every
  phone: the reply of a turn a phone started and the answer to a phone's slash
  command, under the request's `turn_id`, which `turn_done` then ends (see
  *Streaming a turn*). A media reply arrives as `media_begin`…`media_end`;
- every other row as a `row`: a user's message from any phone or the Mac (the
  sender's own included, with its `client_msg_id`, to match its outbox), the
  reply of a turn the Mac started, what the daemon delivers on its own (a
  scheduled job, a reminder, a background result), and every other row written
  for the Mac.

A client keeps a cursor, the last `server_seq` it shows, and:

- pulls `history_pull{after_seq: cursor}` after every `hello_ack`, and again
  while a page's `next_after_seq` is below its `history_head_seq`; a client
  with no rows yet pulls the newest page instead,
  `history_pull{before_seq: history_head_seq + 1}`, and older pages as it
  needs them;
- applies a live row (a `row`, or a `text_done` at its `server_seq`) when its
  seq is `cursor + 1`, drops one at or below the cursor, and on a gap pulls
  from the cursor instead of showing it;
- never keys the cursor on arrival order.

A row can change after it was announced: a voice note's transcript replaces
its text once transcription finishes, and no event says so yet. A client that
shows a voice note from a live `row` refreshes it from history
(`history_pull{after_seq: seq - 1, limit: 1}`).

### History pages

`history_pull{after_seq, limit}` answers the rows after `after_seq`, oldest
first. A page holds at most `limit` rows and at most 256 KiB of them, so it
can hold fewer than asked; it always holds at least one row when there is
one. `next_after_seq` is the last row sent, or `after_seq` itself on an empty
page, and `history_head_seq` is the newest row. A cursor above 2^63-1 (the
largest row number the store holds) is one past every row: the page is empty
and echoes it. A page over 4,096 bytes arrives as an `event_part` run; a row
whose own content passes 1 MiB arrives alone, cut and marked `truncated`.

`history_pull{before_seq, limit}` pages backward: it answers the newest rows
before `before_seq`, oldest first, under the same bounds, keeping the newest
rows when the byte budget cuts it. `prev_before_seq` is its oldest row, and
it is present only while an older row exists: pull back from it for the page
before. `next_after_seq` is its newest row, or `before_seq - 1` on an empty
page. A pull with both cursors, or neither, is a malformed frame (close
`1002`).

### Read state

`read_state{read_up_to_seq}` from any client moves the profile's frontier
forward and never past the newest row: the daemon stores
`min(max(stored, reported), history_head_seq)` and sends the result as
`read_state` to every client of the profile, on both transports. A frontier
stored past the newest row earlier comes back to it on the next report.

## Requests after a reconnect

A phone that reconnects with a request it never saw end (one still in its
outbox, or a turn it still shows) asks how it stands:
`request_status{client_msg_ids: [...]}`, 1 to 32 ids. The answer is
`request_status_page{requests: [...]}`, one entry for each id the daemon holds,
in the order asked; an id it does not hold (never claimed, or cleared once its
24-hour claim ran out) is left out. An entry is `{client_msg_id, status}`, `status` one of
`accepted`, `running`, `completed` or `failed`, with `turn_id?`,
`result_server_seq?` (the request's reply row) and, on a failed one, `error`:
`cancelled` when it was stopped, `uncertain_after_restart` when it may have
run before the daemon restarted (see *Delivery and failure behavior*),
`request_failed` otherwise. A completed or
failed request ended while the phone was away, so it ends the turn the phone
shows for it; an accepted or running one goes on, and its stream and ending
arrive as usual.

## Streaming a turn

A `msg` or `command` that becomes a turn streams to every phone of the
profile. `turn_started{profile_id, turn_id, in_reply_to}` opens it
(`turn_id` is `turn-` followed by the request's `client_msg_id`), and
`text_delta` carries the reply as it is written: from its first character, at
most every 100 ms, with no cap on how many. Each one extends the bubble,
except one marked `replace: true`, whose `text` is the whole bubble: the draft
was rewritten rather than grown. `tool_event` reports each tool's
`start` and `stop`. A route that does not stream sends no `turn_started` or
`text_delta`, only the ending.

A turn need not answer a request a phone sent: a request the owner's approval
resumed begins one too, on the transport that confirmed it. Its `turn_id` is
`turn-` followed by an id no client sent, which its `turn_started` gives as
`in_reply_to`, and every event of it, its ending included, carries that one
`turn_id`. A `cancel` names a request, so it stops no such turn. A report
Fermix starts in the Mac's chat when a phone call or a coding run finishes is
no turn on either wire: a phone hears its reply as a `row`.

A reply is one or more bubbles, each sealed by a `text_done` at its row; a
`text_done` seals a bubble and never ends the turn. A turn ends on the wire
exactly once:

- it completed: `turn_done{turn_id}`, after its last `text_done`. A request
  the daemon answers without a turn (a slash command answered at once, an
  empty message) ends the same way, once it settles, so every request a phone
  sent ends with `turn_done` or `turn_error`;
- it was cancelled or failed: one `turn_error` whose `code` is `cancelled`,
  `interrupted` (the daemon lost the turn), a failure's own word, or
  `turn_failed`, and whose message is at most 512 bytes;
- it may have run before the daemon restarted: one `turn_error` whose `code`
  is `uncertain_after_restart` (see *Delivery and failure behavior*);
- a request whose hand-off to the turn queue failed also ends in
  `turn_error`, not `error`.

A turn's stream and its ending stay with the transport that ran it: a turn
started on the Mac reaches phones only as the `row` of its reply.

`cancel{profile_id, client_msg_id}` names the request whose turn to stop,
whichever client sent it and whether it runs or still waits; it never stops
another turn, and the daemon never answers it. It is recorded on the request
first, so a cancel that arrives after `accepted` but before the request reached
the turn queue is not lost: the request is never queued, ends with
`turn_error{code:"cancelled"}`, and is not run again after a restart. A turn
that had already finished ends with its `turn_done`, and a cancel for a request
that already ended changes nothing.

## Approvals

When the owner's approval is needed, the daemon sends `approval`: for a tool
a turn is waiting on, or for something Fermix asks the owner in the app with
no turn (below). Its `kind` is `sandbox`, `soul`, `job_change` or `skill`; a
client draws a kind it does not know as it draws any other card. The client
answers by sending one of the routes as a `command`: drop the leading `/`, the
first word is `name` and the rest is `args`. `/confirm TOKEN` is
`command{name:"confirm", args:"TOKEN"}`, and `/soul apply TOKEN` is
`command{name:"soul", args:"apply TOKEN"}`. The token is submitted, never
rendered.

- A card that offers a third answer, Always allow, carries its route as
  `always_command`, a route as the other two are: `/always TOKEN` is
  `command{name:"always", args:"TOKEN"}`. A card without the field offers
  Approve and Deny alone. Always allow approves the card, which ends as
  `approved`, and stops Fermix asking that question again. One question
  offers it: whether a job that signs in to websites may be set up or pointed
  elsewhere by a turn that read outside content. The field needs no version
  and no capability: a client that does not read it shows Approve and Deny,
  and the card's `text` ends by naming `/always`, which the owner can type.
- A card a turn raised belongs to the transport whose turn raised it, the
  only one its token resolves from: a phone's turn's card goes to phones only,
  and a Mac's to the Mac only. Its re-send, expiry and resolution go to that
  transport too.
- A card Fermix asks in the app with no turn, while the app is the owner's
  inbox (a paired phone makes it so), goes to the phones and the Mac alike, is
  answered from either, and its re-send and resolution go to both: an access
  confirmation that had no chat of its own, a change a heal proposes for a
  scheduled job (`kind` `job_change`, whose `text` is the job and each
  changed field, and whose `detail` holds every changed field whole), and a
  skill proposal (`kind` `skill`, whose `text` is a question that names the
  skill and whose `detail` holds the proposal).
- `approval_resolved{approval_id, outcome}` withdraws it: `approved` or
  `denied` when the owner answered, `expired` when its `ttl_s` ran out or it
  can no longer be answered.
- Right after `hello_ack`, in the same push, the daemon sends again every card
  of the profile still waiting that a phone's turn raised or that was asked in
  the app, oldest first, the `job_change` cards after the rest and the `skill`
  cards after those, each with `ttl_s` set to the seconds it has left, rounded
  up (a `skill` card's is below). A client keys cards by `approval_id`, so a
  card it already shows is replaced, not doubled.
- When `hello_ack` arrives, a client drops every card it shows and keeps only
  the ones the daemon sends after it. `approval_resolved` goes only to the
  connections open when a card is answered or expires, so a card that ended
  while the phone was away is never withdrawn: it is simply not sent again.
- A `job_change` card is kept in the home's record, not in memory, and lives
  up to seven days: its `ttl_s` is what is left of them, up to 604,800. It is
  sent again after every `hello_ack` while it waits, after a restart too, and
  `approval_resolved` ends it however it ends: `approved` (the change was
  made), `denied` (the job was left as it is), or `expired` (the seven days
  passed, the owner edited, paused or resumed the job so the proposal no
  longer applies, the job ran cleanly, or the job was removed). Its `token`
  and its routes name the proposal, and `/confirm` or `/deny` with it is
  answered from the app and nowhere else.
- A `skill` card is kept in the home's record too, with its proposal, whose
  message is a row of the timeline, one line that names the skill. The card
  is sent again after every `hello_ack` while the proposal waits and is bound
  to the app, after a restart too. A proposal waits until a later curation
  cycle supersedes it, a moment its record does not hold, so the card's
  `ttl_s` is no deadline: every offer carries 1,296,000 (fifteen days, one
  cycle), and `approval_resolved` ends the card. It ends `approved` or
  `denied` when the owner answered from the app, `expired` when a cycle
  expired the proposal, and `expired` too after an answer the daemon did not
  take (curation switched off, a proposal answered already or moved to
  another chat), which the daemon's reply explains; such a card comes again
  with the next `hello_ack` while its proposal still waits there. An
  approval the daemon took and could not carry out (an archive refused
  because a job uses the skill, or one that failed) ends `expired` as well,
  never `approved`, and the reply says why. Its routes are
  `/skills approve TOKEN` and `/skills deny TOKEN`.
- Every other card lives in the daemon's memory, as its token does: a restart
  forgets it without resolving it, so a client also drops a card when its own
  `ttl_s` runs out. The daemon keeps at most 64 of these; past that a card
  still goes out live but is not sent again, so a reconnect drops it.
- A card a phone's turn raises, and one asked in the app, also sends each
  registered phone a push with no content but the card's `approval_id`, in
  the two steps of a row's push (see *Push notifications*): a phone with no
  connection at once, and one with a connection 5 s later if the card still
  waits, since a phone cannot acknowledge a card; a phone shows nothing for
  the push of a card it already announced. The push lives as long as the
  card does. A `skill` card sends none: its row's push is the proposal's one
  notification.
- An answer, typed or tapped, whose reply only repeats how its card ended is
  written and sent as every reply is, and names the card: its `text_done`, its
  `row` and its `history_page` message carry `echoes_approval`: the card's
  `approval_id`, as its `approval` event carried it, never its token, and the
  `approval_id` its `approval_resolved` carried. These replies say nothing
  beyond the card's end: `Denied.` and `Approved.` for a question waiting in
  its call, `Approved. Fermix will not ask this again.` for Always allow, `Not
  sent: the command was not approved.` for a command held for the owner, and
  the line a denied sandbox or SOUL.md change gets. A reply that says more
  than the card's end (what a confirmed command did, what a change made, why
  an answer failed or found nothing waiting) carries none, and no other row
  does. No phone is pushed for a row that carries it (see *Push
  notifications*): the owner gave the answer, and a phone gets the row when
  it next connects.
- The answer ends the card before it replies. Every connection the daemon
  sends the card's `approval_resolved` to receives that end before the row or
  `text_done` that echoes the card, so a client that is sent the end never
  draws the row and then takes it away. On a phone that order rests on the
  daemon being one node: the answer's resolution (`Approvals.resolve`) is a
  call that returns only after it has cast the end to the registry that
  relays events to the phones (`DeviceRegistry`), and the reply's
  `text_done` or `row` is cast to that registry after the call returns, from
  another process, so the registry relays the end first, and the phone's
  session sends the two on one lane in the order it was handed them. A reply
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
  `hello_ack`, or never had it) draws the row, and no client refuses one.
  `echoes_approval` needs no version and no capability: a phone that does not
  read it draws the row, as before.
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
  has ended, after the row's own `row` event, which never carries it, so a
  phone reads it with its next `history_pull` that covers the row. An answer
  that ended no card (its token was unknown or spent, or nothing waited)
  carries none, and no other row does. A row written before the daemon kept its
  card carries one only when its card was a skill proposal's, whose record
  outlives its answer. `history_search` finds no row that carries it: its text
  is a command. `answers_approval` needs no version and no capability: a client
  that does not read it draws the command, as before.

## Attachments

`attach_begin` announces a blob before its bytes. The daemon answers
`attach_status{status:"upload"}`, or `present` when it already holds that
digest, and then takes `attach_chunk`s from index 0, each at most 60 KiB,
until `attach_end`, which it answers `present` once the size and SHA-256 match.
A blob is at most `caps.max_media_bytes`. A zero-byte blob announced with the
SHA-256 of the empty string is `present` at once, with no chunks and no
`attach_end`; announced with any other digest it is refused
(`sha256_mismatch`).

At most 4 uploads run at once on one connection (`upload_limit_reached`) and
16 in the daemon (`store_upload_limit_reached`). An upload is refused when its
size and the uploads already running would pass the media store's quota
(`store_quota_exceeded`); it never evicts stored media to make room. A
connection that closes takes its unfinished uploads with it.

A `msg`'s `attach_ids` name blobs by the `attach_id` of their `attach_begin`.
An id lasts 48 hours; a blob keeps its 8 newest ids, and the daemon its 4,096
newest. A `msg` naming an id past that fails as a request
(`error{code:"attachment_unavailable", client_msg_id}`).

A GIF or video can carry the still the phone made of it: upload that picture
with `attach_begin.poster_of` set to the video's `attach_id`, and name both in
the `msg`'s `attach_ids`. The daemon pairs them: the still is the video's
poster frame, which reaches the model in its place when the host has no
ffmpeg, and it is neither an attachment of its own nor a `media_refs[]` entry
of the stored row. A `poster_of` naming no video in the same `msg` leaves the
still unused.

## Media downloads

`media_fetch{ref}` downloads a blob a row names: any `ref` of its
`media_refs[]`, or the `image_ref` or `icon_ref` of one of its link previews.
Blobs are served one at a time, first in, first out, and up to 8 fetches
wait; one more is refused at once with `error{code:"media_fetch_backlog_full",
ref}`, naming the fetch it refuses.

A blob streams as `media_begin`, its `media_chunk`s (indexes from 0, each at
most 60 KiB) and `media_end`, one chunk a step in the bulk lane (see
*Lanes*): other frames, `pong` included, can arrive between them, but one
blob's frames stay in order and two blobs never mix. The daemon checks the size and SHA-256 as it streams: a blob
that no longer matches its row ends with `error{code:"media_descriptor_mismatch",
ref}` in place of `media_end`, and the client discards what it received. A
fetch that cannot start is `error{code, ref}`, such as `not_found` or
`media_gone`.

A media reply is sent to every phone the same way, as it is written, with no
`media_fetch`.

## Link previews

After a row with links is written, the daemon may resolve previews for it,
store each on the row as it resolves, and only then send it as
`link_preview{in_reply_to, url, site, title, link?, description?, image_ref?,
icon_ref?}`, where `in_reply_to` is the row's `server_seq`. From then on the
row's history carries it in `link_previews[]`.

- `link` is the address the row's text wrote, which a client pairs the card
  with; `url` is where its page answered from after redirects. A daemon from
  before `link` was sent live omits it, and such a card pairs by `url`.
- `site` is at most 120 bytes, `title` 300 and `description` 600, cut on a
  UTF-8 boundary; a `url` or `link` over 2,048 bytes is no preview at all.
- A row gets at most 4. Resolving them has a 20 s deadline for the whole row,
  and at most 4 rows resolve at once. Past the deadline, the previews that
  already resolved stay and the rest never come; past the row bound, no
  preview.
- `image_ref` is the page's picture and `icon_ref` the site's icon, each
  served by `media_fetch` and never in `media_refs[]`. The icon is read from
  the page's head: a PNG `rel="icon"` nearest 64 px, else `apple-touch-icon`,
  else another icon that is not SVG, else `/favicon.ico` at the page's final
  origin, at most two fetches a site, and links on one site share one. It is
  at most 64 KiB and one of PNG, GIF, JPEG, WebP or ICO by content type and by
  its first bytes; SVG is refused. Its bytes are stored as fetched, so a
  client decodes them under its own bounds. The same icon bytes have the same
  ref, so a site's icon is fetched once.

## Push notifications

Push is the one payload that leaves the socket, so it carries its own
end-to-end encryption. Each phone is decided on its own, by what its
connection acknowledged, in two steps. A row the daemon writes into the chat
pushes at once every phone with a registration and no connection for the
profile. A phone whose connection acknowledged the row (`ack`) is not pushed;
one whose connection has not is held and decided once more 5 s after the
first decision, and pushed then unless its connection acknowledged the row in
the meantime, so a phone whose app froze or was killed while its connection
stayed up is still told. A phone pushed in the first step is not decided
again, and a connection that ends takes its acknowledgements with it. A row
the profile has already read pushes nobody, in either step. A phone
acknowledges a row only once it has announced it (drawn it in an open chat,
or posted its notification), never on receipt alone: an `ack` sent on receipt
would silence the push of a row an app frozen in the background never showed.
A push the daemon was stopped before making, between the row and its push or
inside the hold, is made when it starts again, for the profile's newest unread
row above the last one pushed, while that row is less than a day old; a phone
pushed before the stop may be pushed that row again, so a phone announces each
row once. A row written while the phone channel is switched off is pushed to
nobody, then or later: switching the channel on again pushes nothing for it,
and a phone gets the row when it next connects. A waiting approval is pushed
in the same two steps (see *Approvals*), and since a phone cannot acknowledge
a card, a connected phone that shows it is pushed it too: an approval push
names its card by `approval_id`, so the phone can show nothing for a card it
already announced (an iPhone's extension cannot withdraw the alert; see
*APNs*). A row that carries `echoes_approval`,
a reply that only repeats how an approval card ended (see *Approvals*),
pushes nobody either: the owner gave that answer, and a phone gets the row
when it next connects. A phone has one registration, the
last of `push_register` and `push_subscribe` it sent, and is pushed by that
route alone: an iPhone (an `ios` phone, or one paired before pairing recorded
a platform, which was an iPhone) through APNs with its token, and an Android
phone through Fermix's push relay with its subscription (see *Android, through
Fermix's push relay*). Neither route is ever tried for the other, and one that
cannot run stops only its own phones: APNs settings that do not resolve leave
every Android phone pushed, and a relay that cannot be reached leaves every
iPhone pushed. An `android` phone holding only a `push_register` token (an
app from before the relay) is pushed nothing: the token is kept and never
goes to APNs, and each push it would have had is logged as refused for that
phone.

### APNs

The daemon sends nothing readable to Apple: the alert is
a fixed string and the real content rides in a separate `fx` object that only
the paired device can open, inside the Notification Service Extension.

The per-device key is derived once per notification from the two static
X25519 identities already established by pairing:

```text
shared  = X25519(gateway_static_private, device_static_public)
push_key = HKDF-SHA256(salt: apns_key_salt, ikm: shared, info: "fermix-push-v1", L: 32)
```

`apns_key_salt` is the 32-byte per-device salt stored in `devices.toml`, so two
devices paired to the same gateway never share a key; `pair_approved` gives it
to the phone as `push_salt`. The device derives the
identical key from its own side as `X25519(device_static_private,
gateway_static_public)`.

The payload is:

```json
{
  "aps": {"alert": {"title": "Fermix", "body": "New message"}, "mutable-content": 1},
  "fx": {"n": "<base64 12-byte nonce>", "c": "<base64 ciphertext||tag>"}
}
```

`fx.c` is ChaCha20-Poly1305 over the JSON object `{"preview_text":…,
"profile_id":…}` with `push_key`, the 12-byte nonce from `fx.n`, **empty**
associated data, and the 16-byte tag appended to the ciphertext. `aps.alert`
never contains conversation content, and `mutable-content: 1` is what lets the
extension replace it after decrypting. The whole APNs JSON is at most 4,096
bytes; when the encrypted preview would exceed that, the daemon sends
`preview_text: null` with a title-only alert rather than truncating content, so
the extension must accept a null preview.

An approval waiting for the owner sends each registered iPhone it pushes (see
*Approvals*) a notification with no content: the alert is
`{"title": "Fermix", "body": "Approval needed"}` and the encrypted object is
`{"approval_id": …, "preview_text": null, "profile_id": …}`, naming the card
and nothing else. The extension cannot withdraw an alert without Apple's
notification-filtering entitlement, so an iPhone whose app is not in the
foreground shows it even for a card the app already announced. With APNs push off, no iPhone is
pushed.

`push_vectors.json` pins one complete example — both static keypairs, the salt,
the shared secret, the derived key, the nonce, the exact inner plaintext, and
the resulting payload — and is generated by an implementation independent of the
daemon's. The extension must reproduce it before shipping.

### Android, through Fermix's push relay

An Android phone is pushed through Google's push service (Firebase Cloud
Messaging) by way of Fermix's push relay, `https://push.fermix.ai`, which
Tezra runs, with nothing for the owner to set up: no Firebase project, no
service account, no setting, and no key of the home's own. The app carries
Tezra's Firebase config, so Google gives each install an address, its
Firebase Installation ID, and the phone keeps a P-256 key pair and a 16-byte
secret for each Fermix it pairs with. The daemon seals each notification to
the phone's key by the Web Push standard's encryption (RFC 8291) and posts it,
with the phone's address, to the relay, which passes it to Google. Neither
the relay nor Google can read it.

**Subscribing.** After every `hello_ack` whose `caps.push` names `fcm`, while
that Fermix's notifications are on in the app and Android allows them, the
phone sends `push_subscribe{service, address, p256dh, auth}`: `fcm`, its
current Firebase Installation ID, the public key of the key pair it keeps for
this Fermix, and the secret. The daemon stores the four on the phone's row, in
place of any APNs token, only when they differ from what the row holds, and
answers nothing, so an address Google changed (after a reinstall, cleared app
data or a restore to a new phone) or one the daemon dropped is mended at the
next connection. A `push_subscribe` to a session whose `hello_ack` named no
`fcm` is refused `push_unavailable`, and the session stays open.
`push_unregister` clears the subscription, as it clears an APNs token.

**The request.** One per phone pushed, from the daemon to the
relay: `POST https://push.fermix.ai/v1/push` with `Content-Type:
application/json` and the body

```json
{"service":"fcm","address":"<the phone's address>","ttl":86400,"body":"<the sealed message>"}
```

`ttl` is how long Google keeps the message for a phone it cannot reach:
86,400 seconds (a day) for a row and, for an approval, as long as the card
itself lives, at most a day, since an alert after the approval ended is noise. `body` is the sealed message in
base64url without padding, always 2,867 characters. No credential goes with
it, and the address travels in the body alone. The relay hands Google a
high-priority message whose one data field, `m`, holds `body`, with no
notification text, so the app receives `m` and nothing else.

**The relay's answers.** `204`: Google accepted it. `410` with
`{"error":"gone"}`: Google no longer knows the address, or it is not this
app's, and the daemon drops the phone's subscription; the phone hands over its
address again at its next connection. `429` `busy`, `503` `unavailable` or
`permission`, each with `Retry-After` in seconds, the relay's gateway
answering `429` or a `5xx` of its own with no `Retry-After` and no error word,
and a failed connection are tried again: at most three tries, none starting a
minute or more after the first, waiting as long as `Retry-After` asks or else
2 s and then 10 s. Any other answer is a fault in the daemon or the relay
(`400` `malformed`, `service`, `address`, `ttl` or `body`, `413` `too_large`,
`502` `refused`, `404` `not_found`), logged and never tried again. A push that
fails leaves its row in the chat, which the phone shows when the app is
opened; after one that could not reach the relay, the daemon's status and
`fermix doctor` say the push service cannot be reached, until a later push is
accepted. There is no second route.

**The body** is always 2,150 bytes, RFC 8291 in one record: an 86-byte header
(a fresh 16-byte salt, the record size 4,096, and the daemon's 65-byte public
key made for this message alone), a 2,048-byte padded record sealed with
AES-128-GCM, and its 16-byte tag, so its length tells the relay and Google
nothing. The plaintext, before its padding, is compact JSON with its keys in
this order:

```json
{"v":1,"kind":"message","profile_id":"main","server_seq":42,"approval_id":null,"preview_text":"…"}
```

`kind` is `message`, a row the daemon wrote into the chat, whose `approval_id`
is `null`, or `approval`, a card that waits for the owner, named by its
`approval_id` (the one its `approval` event carries), whose `server_seq` and
`preview_text` are `null`: no row number and no text. A preview too long for
the record is cut at a character and ends with "…". The phone tries the
message against the key and secret of each Fermix it has notifications on
for, shows nothing for a message none of them opens, a row it already
notified, or an approval it already announced (drew its card in an open chat,
or posted its notification), and otherwise posts the notification itself,
"New message" when that Fermix's previews are off. It opens no connection to
Fermix first, and a tap never approves anything.

`webpush_vectors.json` pins the standard's own example and one Fermix message
with the phone's private key, so an app can open it. An app must reproduce it
before shipping.

## Calls from the phone

A phone talks to Fermix by voice over its own session. A call is a Realtime
protocol conversation (`priv/realtime/PROTOCOL.md`), the one the Mac's voice
companion speaks over its local socket, carried in four events each way
beside the chat, and a fifth from the phone for its camera's stills. A
computer whose home moved calls its server the same way (M97 §9.2; see *A
computer's call*, below).

`hello_ack.caps.call` says whether this primary serves a call now:
`{available, reason?, min_version, max_version, camera}`. When `available` is
false, `reason` says why: `voice_off` (Talk to Fermix is off, or turned on and
waiting for a restart), `no_key` (its provider key is missing) or
`engine_not_for_phones` (the configured engine is `openai_realtime`, which
serves the Mac alone). `min_version` and `max_version` are the Realtime
protocol versions a call's lines may speak; `min_version` is the configured
engine's floor, and an app whose own range does not reach it needs an update.
`camera` is true when a call takes the phone's camera (below): on a task
engine (`openai_live`, `xai_realtime`) while the owner's `[fermix_core.realtime]
camera_share` setting is on. `reason` is a string, as
`error.code` is: these are the values this primary sends, and a later one may
give another, which an app reads as needing an update. A primary older than
calls, and a desktop's `hello_ack`, carry no `call`. The primary checks again
at every new call's `call_open`, so an app that offers a call still handles a
refusal.

The phone sends:

| `t` | Required payload | Rules |
|---|---|---|
| `call_open` | `call_id`, `resume` | open a call under a new `call_id`, or with `resume: true` take back the call this phone holds; answered `call_attached`, or `call_close` |
| `call_line` | `call_id`; `control_seq?` + raw bytes | one Realtime client line, its JSON without the newline, in one frame of at most 60 KiB; `control_seq` numbers a control line (below) |
| `call_audio` | `call_id` + raw bytes | the microphone: PCM16 at 24 kHz mono, whole samples, 2 to 4,800 bytes (100 ms) a frame |
| `call_frame` | `call_id`, `width`, `height`, `captured_ms` + raw bytes | one camera still while the call's camera is on (below): one JPEG, opening `FF D8 FF`, of 1 byte to 60 KiB; `width` and `height` are its pixels, 1 to 4,096; `captured_ms` is when the phone took it, on its own clock, for logs |
| `call_close` | `call_id`; `reason?` | the owner ended the call; `reason`, at most 512 bytes of text, is for logs; answered with the call's last lines and `call_close{reason:"ended"}`, or `call_close{reason:"unknown_call"}` |

The primary sends:

| `t` | Required payload | Rules |
|---|---|---|
| `call_attached` | `call_id`, `resumed`, `muted`, `camera`, `control_seq` | this session carries the call: `resumed` is true when the call was held across a reconnect, `muted` and `camera` are its state as the primary holds it, and `control_seq` is the last control line applied, 0 for none |
| `call_line` | `call_id` + raw bytes | one Realtime server line, its JSON without the newline, in one frame |
| `call_audio` | `call_id`, `playback_id` + raw bytes | the assistant's audio: PCM16 at 24 kHz mono, whole samples, at most 4,800 bytes a frame; `playback_id` is 1 to 64 letters, digits, `.`, `_`, `:` and `-` |
| `call_close` | `call_id`, `reason` | the call ended: `ended` (hung up, refused or failed), `link_too_slow`, `revoked` (the phone was removed), `unknown_call` (this primary holds no such call) or `lost` (reserved: the window runs out only while no session carries the call, so a phone that comes back after it is answered `unknown_call`); `reason` is a string, as `error.code` is, and a phone reads one it does not know as an ended call |

**Lines.** A `call_line` carries one line of the Realtime wire as the Mac's
socket would, without its newline. A call starts with the Realtime handshake
on its lines (`client_hello`, answered `server_hello`), which belongs to the
call, not to a session. A link can drop with it in flight, so on resume the
phone sends `client_hello` again only if it never saw `server_hello`: on a
call whose handshake never completed it is the first; at the version already
negotiated it is answered with `server_hello` again; at any other version it
is refused (`unexpected_client_hello`) and the call ends. Audio never rides a line: the
phone's `audio_chunk` is refused (`audio_on_call_line`), and the session's
`audio_delta` arrives as `call_audio`. A refusal at `call_open` (Talk to Fermix
off or its key missing) is a Realtime `error` line before any handshake, then
`call_close{reason:"ended"}`; `engine_not_for_phones` comes the same way at
`call_start`. A Realtime error that would close the Mac's socket ends the call
the same way: the error line, then `call_close{reason:"ended"}`. Nothing about
a call closes the session or touches the chat; a malformed call frame is a
protocol error like any frame's (`1002`).

**One call, held by the phone.** The call belongs to the phone, not to a
session: one session carries it at a time, the last to open or resume it, and
call frames from any other are dropped. A home holds one call at a time across
every endpoint: a `call_start` while the Mac or another endpoint holds it is
answered `error{reason:"call_in_progress", held_by}` as on the Mac's socket,
then `call_close{reason:"ended"}`, and a `call_open` under a new `call_id`
while this phone's call runs is answered the same way, `held_by` naming
`phone:<device_id>`.

**Reconnects.** A session that closes, for any reason (its one-hour lifetime
and `4001` included), leaves the call held for 20 s. So does one that goes
silent mid-call: while the phone holds audio it reports on, no call frame
from its session for 1.5 s is a link that died without closing, and the
primary lets that session go as if it had closed, then closes it
(`1000`, `call link silent`, not a protocol error), so a phone whose link
is in fact alive reconnects at once and resumes. The phone's next session
sends `call_open{resume: true}` with the same `call_id`, and is answered
`call_attached{resumed: true}`, then the lines that came while it was away
(at most 512, the oldest dropped past that), then the call's audio. Past the
20 s the call ends, and a resume is answered `call_close{reason:"unknown_call"}`,
as it is by a primary that restarted. While the phone is away, `call_close`
from any of its sessions ends the call, no `call_open` needed. On a Grok call,
a reply the phone had not finished hearing when its session closed is
interrupted then, cut at what it reported playing, since Grok ends a call
whose audio goes unreported for 2 s.

**Controls.** The phone numbers each control line it sends (`call_start`,
`mute`, `camera`, `interrupt`, `task_cancel`, `call_stop`) with `control_seq`,
rising from 1 within a call, and each states its result (a `mute` names
`enabled`, a `camera` names `on`). The primary applies each once and drops one
at or below the last it applied, which `call_attached.control_seq` names, so
after a resume the phone sends again only the controls after it, before any
audio. A control the primary refused and the call outlived (a `camera` refused
`camera_off`) counts as applied: its `control_seq` is consumed, and the phone
does not send it again after a resume. A line without `control_seq`
(`client_hello`, `playback_progress`) is applied as it comes.

**Audio.** Every `call_audio` the primary sends carries a `playback_id`: on a
Grok call, Grok's own, passed through; on any other engine one the primary
mints, which names every stretch of audio up to the next `playback_stop` line,
with a new one after each (an id that drained takes more audio when the next
reply comes before any stop, as Grok's may). The phone reports
`playback_progress` (a Realtime line: `playback_id`, `played_ms`, `drained`)
against it on every engine, at most every 100 ms and at once when a playback
drains or stops. The primary checks each report as the Realtime session
does, on every engine: an id it never sent (or no longer holds; it keeps the
latest 64), a `played_ms` below one already reported for the id, or one past
the audio it wrote to the phone under the id ends the call with the error
line `unknown_playback`, `playback_regressed` or `playback_beyond_sent` and
`call_close{reason:"ended"}`. The primary
keeps at most 1 s of audio sent and not yet reported played (a playback
reported drained counts nothing sent before the report), room for a playout
cushion the phone keeps against a provider that delivers unevenly and for the
link's round trip. The phone never
reports the audio it drops after a `playback_stop`, or what was in flight when
its link went, so a `playback_stop` and a resume count everything sent so far
as played; a later report is still checked against all of it. The primary
drops its audio that waited 300 ms before writing it, and ends a call whose
link kept audio waiting 5 s (a report that frees credit starts the 5 s again)
with the error line `link_too_slow`, then the session's last lines, then
`call_close{reason:"link_too_slow"}`. It drops the phone's audio that waited
300 ms before reaching the call. The report goes on to the voice session only
on a Grok call, whose audio the session paces to the phone in a 300 ms window,
inside the credit.

**Ordering.** A session writes a call's frames ahead of everything else it has
queued (the live lane, see *Lanes*), its control frames (`call_attached`,
`call_line`, `call_close`) ahead of its audio. A `playback_stop` line would so overtake audio queued before it,
so the session drops that call's audio queued behind it unwritten. Audio
already written can still arrive after the stop, so after a `playback_stop`
the phone drops every `call_audio` under a `playback_id` it saw before that
line. From `call_attached` until the call's `call_close`, the primary holds
this phone's media (`media_begin`, `media_chunk`, `media_end`, pushed or
fetched) and sends it after; text still flows. It holds at most 32 MiB: a
download past that is dropped whole, and the phone fetches it again by its
`ref`. A call that ends on a fault, without its own `call_close`, is closed
by the session with `call_close{reason:"ended"}`, and the held media follows.

**The camera.** The camera is Realtime version 4's
(`priv/realtime/PROTOCOL.md`): a phone that has one says `camera: true` in its
`client_hello` at version 4, and turns it on and off with the control line
`camera{on}`. A `camera` from a phone whose hello did not say so is refused
with `unsupported_by_endpoint`, which ends the call as a Realtime error does.
The call reads the owner's `camera_share` when it opens (`call_open`) and
keeps that reading for its life, resumes included; `caps.call.camera` is read
when the phone connects, so the owner may have turned it off between the two.
`camera{on: true}` while the call's reading is off is then refused alone with
the error line `camera_off`: the call goes on, the camera stays off
(`call_attached.camera` false), and a `call_frame` sent anyway is dropped and
counted. The phone takes `camera_off` as "the camera is off" and stops its
camera. It is the one error line that does not end a call; `unknown_playback`
and the other playback errors, and `unsupported_by_endpoint`, end it.
`call_attached.camera` is the camera's state as the primary holds it: it stays
on across a reconnect, so a phone that turned it off while away sends that
again after `call_attached`. While it is on, the phone sends its stills as
`call_frame`, not as lines: at most one a second and at least one every 6 s,
sooner when the scene changes (a still each second while the owner speaks,
each two otherwise, and each six once the scene is still). The primary takes
at most one a second (give or take 100 ms of the link's jitter) and at most 60
a minute (a fixed minute from the first still taken), whatever the phone
sends, so a phone at that cadence is never dropped. It drops a still past
those bounds, one that comes while the camera is off, and one from a session
the call is not attached to, and takes one identical to the last, which says
the picture is still current; a dropped
still is counted in the primary's log and never ends the call. The voice never
sees a still. The primary keeps the newest still for 8 s, the phone's longest
gap and 2 s for the link's jitter, so each task the voice hands the Fermix
agent while the camera is on carries the newest still the primary took within
the last 8 s, and a task with none tells the agent there is no current
picture, so the voice says it cannot see right now. The newest still is let go
once it is 8 s old, and on Camera off, a detach and the call's end; the
primary keeps none longer, never logs its bytes, and cannot take back a still
a task already carried to a provider.

**A computer's call** (M97 §9.2). A desktop engine whose home moved carries
its app's calls to its server on its own desktop session: its app keeps the
Mac's or Linux's local socket and audio stack, and the engine bridges each
call to this channel. The primary admits it as the endpoint
`computer:<device_id>` (its device row's id), under the home's one call, so
a phone's `call_start` while a computer holds the call is refused `held_by:
"computer:<device_id>"`, and the reverse. A desktop sends a call's events
only to a primary whose `hello_ack` says `caps.computer.call: true`, which
also carries `caps.call` for the computer: `available` and `reason` as a
phone's (`engine_not_for_phones` never: a computer's call runs on the
configured engine, any of the three), the Realtime window, and `camera`
always false. Everything above holds, with three differences:

- no camera: a desktop sends no `call_frame` (`unsupported_event`), and a
  `camera` line ends its call as `unsupported_by_endpoint`;
- no screen: the call's voice is offered no screen share, whatever the
  primary's setting;
- a silent session ends the call alone: a desktop's session carries its
  chat and settings too, so no call frame from it for 1.5 s while the
  computer holds audio it reports on ends the call with the error line
  `link_too_slow`, then the session's last lines and
  `call_close{reason:"link_too_slow"}`, and the session stays open.

A desktop's session that closes leaves the call held for 20 s, as a phone's
does, and its next session resumes it with `call_open{resume: true}`.

**Revocation.** A phone revoked mid-call is sent the error line `revoked`
first; then it is muted, the hand-offs its call started that have not settled
are cancelled, the session's last lines follow, and the call ends with
`call_close{reason:"revoked"}`. The session's `4003` close may overtake any of
these.

## Desktop sessions

A desktop engine that handed its home to another host (the move, below)
keeps a session to the new primary as a `desktop` device. Its row in
`devices.toml` names `kind = "desktop"` and carries no attestation or push
field; a row that names no kind is a phone's, as every row written before
desktops did. A
desktop authenticates exactly as a paired phone does: `IK` (`0x01`) with its
own static key, then `hello` with the highest `primary_epoch` it has seen and
the system its computer runs (`platform`, see *A computer's own record*),
answered with `hello_ack`. Its `hello` is sent at its engine's newest
protocol and names its oldest (`min_protocol_v`, see *Envelope, ordering, and
version negotiation*), so a computer a version ahead of its server, or a
version behind it, connects, and the session speaks the version the
`hello_ack`'s `v` names. A desktop's `hello_ack` names as `min_version` and
`max_version` the versions both engines speak, so a desktop engine from
before `min_protocol_v`, whose hello names none and which reads that window as
its own, is told its own version alone (`{2, 2}` for a protocol 2 engine);
a phone's names the daemon's own window. The primary reads the row's kind and admits that
kind's events alone (see *Who may send what*). The desktop's Mac or Linux app
speaks only its local sockets; the desktop's engine carries them over this
session. A desktop's session is meant to stay up: it has no one-hour lifetime
on either side (the 2^20-frame rekey still bounds its keys), and a session
the primary ends normally (`1000`, a daemon stopping) is renewed at once
without being shown as an outage, once in a row: a renewed session the
primary ends normally again within a minute of opening is an outage from then
on, redialed with the usual backoff. A desktop the primary revoked (`4003`,
live or at the handshake) does not dial again until its engine restarts. The
owner removes a computer as a phone is forgotten (management
`mobile.devices.revoke`; the one that keeps the home's backup copies only
once they confirmed it), and a computer that disconnects itself asks for the
same over its own session (`manage`) before it deletes its key. The primary
drops the row and what it kept of the computer's offers, and closes its
session `4003` (`device revoked`). A removed computer comes back only by
joining again with a code (see *Enrollment and the move*).

A desktop's session takes the phone events `hello`, `ping`, `media_fetch` and
`ack`, and these (the companion family, `companion_open`, `companion_line` and
`companion_close`, is a phone's list channel too, one channel and lists only:
see *Lists on a phone*):

| `t` | Required payload | Rules |
|---|---|---|
| `companion_open` | `channel`; `scope?`, `deflate?` | a connection to the desktop's companion socket opened; `channel` is 1 to 64, at most 4 open at once; the primary runs an ordinary companion connection for it, with owner trust; `scope` and `deflate` are a phone's (see *First-party Code channel*) |
| `companion_line` | `channel`, `index`, `last` + raw bytes; `z?`, `deflate?` | one line of that connection without its newline, chunked, at most 1 MiB; both directions; `z` marks a packed line, and `deflate` is a desktop's word that it reads them (see *Packed lines*) |
| `companion_close` | `channel`; `reason?` | the connection ended; both directions, `reason` (the primary's, at most 512 bytes) for logs |
| `manage` | `call_id`, `method`, `protocol_version`, `index`, `last` + raw bytes | one management call the desktop forwards, its params JSON chunked, at most 1 MiB; at most 8 in flight; `method` as the management protocol names it |
| `loopback_request` | `loopback_id`, `request_id`, `method`, `target`, `headers[]` + raw bytes | one request a browser made to a forwarded sign-in loopback, its body as the raw tail, at most 16 KiB and empty for none; at most 8 per loopback; `target` is the request's path and query |
| `loopback_failed` | `loopback_id`, `port`, `reason` | the desktop would not or could not listen on `127.0.0.1` on `port` of the loopback: `port_in_use` (something listens there), `not_permitted` (the system refused, or the port is below 1024 or one of the desktop engine's own) or `failed` (anything else, or 8 loopbacks already open); the sign-in ends with that sentence |
| `snapshot_stored` | `snapshot_id`, `sha256` | the desktop kept a snapshot, and the SHA-256 of what it wrote |
| `snapshot_refused` | `snapshot_id`, `reason` | the desktop kept no copy: `disk_floor` (it would have left under 2 GiB free), `space_unknown`, `mismatch` (size or SHA-256 not `snapshot_begin`'s), `out_of_order`, `invalid_name` or `write_failed`; nothing partial is left |
| `offers` | `rev`, `index`, `last` + raw bytes | what the computer offers its server, a JSON payload chunked, at most 64 KiB; `rev` is the payload's revision; sent only when `hello_ack` says `caps.computer.offers: true` (see *A computer's own record*) |
| `link_path` | `path` | the session the desktop dialed runs `direct` or through a `relay`; sent only when `hello_ack` says `caps.computer.link_path: true` |
| `invoke_restarted` | (none) | the desktop's request handler started again while the session stayed up; sent only when `hello_ack` says `caps.computer.invoke: true` (see *After a reconnect*) |

The invocation's five events (`invoke_open`, `invoke_part`, `invoke_cancel`,
`invoke_result`, `invoke_status`) go both ways on a desktop's session, a
desktop sending them, and `invoke_restarted`, only when `hello_ack` says
`caps.computer.invoke: true` (see *Invocations*).

A desktop also sends the phone's call events but its camera (`call_open`,
`call_line`, `call_audio`, `call_close`; see *A computer's call*) only when
`hello_ack` says `caps.computer.call: true`, and the phone's upload
(`attach_begin`, `attach_chunk`, `attach_end`; see *Attachments*) only when it
says `caps.computer.attach: true` (M97 §9.3): its engine takes the files its
app attaches into an inbox of its own and uploads each one so, one at a time,
in the bulk lane, and the app's `msg` that names it, which its chat tunnel
carries, finds it in the primary's store. The primary answers an upload as it
answers a phone's (`attach_status`, or an `error` naming no upload, which is
why a desktop sends one at a time).

The primary sends a desktop `hello_ack`, `pong`, `error`, `event_part`,
`media_begin`, `media_chunk` and `media_end`, `companion_line` and
`companion_close` (above), the invocation's events, a call's events
(`call_attached`, `call_line`, `call_audio`, `call_close`), `attach_status`,
and these:

| `t` | Required payload | Rules |
|---|---|---|
| `manage_result` | `call_id`, `index`, `last` + raw bytes | the management response to one `manage`, as `daemon.sock` would answer it, chunked, at most 4 MiB |
| `loopback_open` | `loopback_id`, `ports[]`, `expires_in_s` | bind `127.0.0.1` on 1 to 8 ports, for at most 900 s, and forward what arrives; a desktop binds only a port nothing else on it listens on, never one below 1024 or one of its engine's own, and holds at most 8 loopbacks open |
| `loopback_response` | `request_id`, `status`, `headers[]`, `index`, `last` + raw bytes | the answer to one `loopback_request`, its body chunked, at most 256 KiB, and empty for none; `status` is 100 to 599 |
| `loopback_close` | `loopback_id` | the sign-in ended or expired; close the loopback |
| `snapshot_begin` | `snapshot_id`, `name`, `size_bytes`, `sha256` | an encrypted snapshot of the home follows, to keep |
| `snapshot_chunk` | `snapshot_id`, `index` + raw bytes | the snapshot's next bytes, a stream |
| `snapshot_end` | `snapshot_id` | the snapshot is complete |

`headers[]` is a list of `[name, value]` pairs, in order: a name is an HTTP
token of at most 256 bytes, a value at most 4,096 bytes with no CR, LF or NUL,
and there are at most 64. An id (`call_id`, `loopback_id`, `request_id`,
`snapshot_id`, and on the other sessions `candidate_id` and `move_id`) is 1
to 128 letters, digits, `.`, `_`, `:` and `-`, starting with a letter or a
digit. A name a person reads (`name`, `primary_name`, an enrollment's
texts) is at most 128 bytes of UTF-8 with no control character.

A desktop's event outside the families the primary serves is answered
`error{code:"unsupported_event"}`, and the session stays open (a
forward-compatibility rule). A desktop is
sent no approval card and no phone's broadcast: its chat, approvals included,
rides its companion tunnel. A desktop's session closes `1011` (`desktop peer
failed`) when the primary's side of it fails or does not start. A desktop
holds at most 32 chunked payloads open at once, as the primary does; the
primary also holds at most 64 MiB across a desktop's open payloads. Past
either, the session closes `1002`.

### A computer's own record

A desktop tells the primary about the computer it runs on: its system, what
it offers the home, and the path its session runs. The primary keeps each
computer's record; a phone sends none of it.

- **Its system.** `hello.platform` is `macos` or `linux`; any other value is a
  malformed frame (close `1002`). A desktop always sends it, a phone never
  does, and a desktop engine older than the record leaves it out. The primary
  writes it on the desktop's row when the row names no platform or another
  one; a phone's `hello` never moves its row's platform.
- **What the primary takes.** A desktop's `hello_ack` carries
  `caps.computer`, with
  `{"v":1,"offers":true,"link_path":true,"invoke":true,"machine_settings":true,"call":true,"attach":true}`
  among its keys from this primary: `v` is a positive integer, and `offers`,
  `link_path`, `invoke` (the five events of *Invocations*, and
  `invoke_restarted`), `call` (a call's four events, *A computer's call*) and
  `attach` (the upload's three), each a
  boolean when present, say whether the primary takes that event. A later
  primary may add keys, which a desktop ignores. A phone's `hello_ack`, and a
  primary's older than the record, carry no `computer`.
- **One set of settings** (M97 §19, D28). `caps.computer.machine_settings:
  true` in a desktop's `hello_ack` says the primary applies the rule that a
  management setting's id names its machine (`computer` and `computer.<id>`
  the computer's own, every other id the home's, the primary's own sandbox,
  browser and coding approval included; the management protocol's *One set
  of settings*), and the same key in a desktop's `hello`
  (`hello.caps.computer.machine_settings: true`, absent from a phone's and
  from an older desktop) says the desktop does. A desktop sends a primary
  whose `hello_ack` does not say it none of the primary's machine settings,
  and a primary refuses a sandbox value from a desktop whose `hello` did not
  say it.
- **Where it stands.** The primary leads: it updates on its own, and serves
  a computer up to two minor versions behind it. `caps.computer.standing`
  says where this computer stands, by the `app_version` its `hello` named,
  counted by major.minor and never by patch: `current` (the primary's
  major.minor), `behind` (the same major, at most two minor versions behind,
  served as `current` is), `ahead` (newer than the primary, which it speaks
  to in the primary's versions) or `settings_only` (further behind, or an
  older major). A `settings_only` computer keeps its link for settings
  alone: every `companion_open` is answered `companion_close` with "Update
  Fermix on this computer to chat through your server.", and the primary
  treats it as offering nothing until it updates; it never holds the primary
  back. `caps.computer.versions` is what the primary speaks: its `engine`
  version, and its `companion` and `management` protocol ranges, each
  `[min, max]`. A primary older than the window sends neither.
- **Sent only when taken.** A desktop sends `offers` only when
  `caps.computer.offers` is true, `link_path` only when
  `caps.computer.link_path` is true, and an `invoke_*` event, including
  `invoke_restarted`, only when `caps.computer.invoke` is true. A primary older than these events does
  not know their `t`, and an unknown client event is refused `unsupported`
  and closes the session (`1002`, see *Errors*), so a desktop that sent
  one unasked would lose its session at every reconnect.

**Offers.** `offers` carries the computer's whole list as one chunked payload
(see *Chunked payloads*), a UTF-8 JSON object:

```json
{"v":1,"offers":[{"id":"files","state":"on","roots":["/Users/avery/.fermix/workspace","/Users/avery/Projects"],"home":"/Users/avery"},{"id":"shell","state":"on","detail":"standard"},{"id":"imessage","state":"off","sentence":"Switched off on this Mac. Only someone at this Mac can switch it on."}]}
```

| Field | Rule |
|---|---|
| `v` | `1` |
| `offers` | 0 to 32 offers, each `id` named once |
| `id` | `^[a-z][a-z0-9_]{0,31}$`: `files`, `shell`, `browser`, `computer_use`, `imessage`, `history`, `places`, `voice`, `attachments`, `accessory` and `notifications` today; the primary keeps an id it does not know as it came, since a newer computer may offer more |
| `state` | `on`, `off` or `unavailable` |
| `sentence?` | why the offer is not on, for the owner to read: required unless `state` is `on`, 1 to 300 bytes of UTF-8 with no control character |
| `detail?` | a short note on the offer, such as the sandbox mode `shell` runs commands in, or the access level `computer_use` gives (its sandbox mode: `strict` looks only): 1 to 64 bytes of UTF-8 with no control character |
| `helper?` | what the offer's helper offers, which the primary's tool for it follows (`computer_use`: what this computer's screen helper says it does): `{actions, input_methods}`, 1 to 64 action names and 0 to 8 input methods, each `^[a-z][a-z0-9_]{0,31}$`; absent while the helper has said nothing, and from a computer older than it, which the primary reads as the actions every helper has |
| `roots?` | the folders files and commands reach on this computer (`files`, while on: its sandbox's roots in its mode, the workspace and the folders allowed there), which the primary tells the model and names when it refuses a path outside them: 1 to 32 absolute paths, each 1 to 1,024 bytes of UTF-8 with no control character; a folder the wire cannot carry is left out by the computer, and only the first 32 are sent; absent from a computer older than it, which the primary reads as folders it was not told |
| `home?` | beside `roots`, the folder a path's `~` stands for on this computer (its account's home, which every file and command tool resolves `~` and `~/…` against there): one absolute path, as a root is; the primary says a folder under it from `~`, with the computer's name, so the account's name stays out of what the model reads; absent from a computer older than it, whose folders are said whole |
| `agents?` | the harnesses the computer has beside the two its `detail` has a digit for (`coding`, while on; see *Linked execution*): 1 to 32 of `{vendor, state}`, both `^[a-z][a-z0-9_]{0,31}$`, each `vendor` named once; absent from a computer that has no other, and from one older than it |
| `usage_v?` | that a request may say its app draws what is left of a harness's plan (`coding`, while on; see *Linked execution*): `1`, an integer of 1 or more; a fact of the computer's engine, decided by no setting; absent from a computer older than it |
| `fast_v?` | that a request may say its app draws fast mode (`coding`, while on; see *Linked execution*): `1`, by the same rules |
| `compact_v?` | that a request may say its app can ask for a session to be compressed (`coding`, while on; see *Linked execution*): `1`, by the same rules |
| `commands_v?` | that a request may say its app offers a harness's commands and skills (`coding`, while on; see *Linked execution*): `1`, by the same rules |
| `reason_v?` | that a request may say its app can send the owner's words on why with a no (`coding`, while on; see *Linked execution*): `1`, by the same rules |
| `stop_step_v?` | that a request may say its app can stop what one step left running (`coding`, while on; see *Linked execution*): `1`, by the same rules |
| `folders_v?` | that a request may say its app shows the folders a session works in beside its own (`coding`, while on; see *Linked execution*): `1`, by the same rules |
| `rewind_v?` | that a request may say its app can go back to an earlier message of the owner's (`coding`, while on; see *Linked execution*): `1`, by the same rules |
| `goal_v?` | that a request may say its app can give a session a goal (`coding`, while on; see *Linked execution*): `1`, by the same rules |
| `runs_v?` | that a request may say its app shows how the session of a run stands in a folder that waits for the owner's approval (`coding`, while on; see *Linked execution*): `1`, by the same rules |

The header's `rev` is the payload's revision, the first 8 bytes of its
SHA-256 as 16 lowercase hex digits, and the payload's chunk key. A desktop
sends its offers at each session's start, as soon as `hello_ack` says the
primary takes them (the primary holds none from an earlier session), and
again whenever the revision changes.

The primary decodes the whole payload and checks that `rev` is its own. A
payload it refuses, or whose `rev` is another payload's, is answered
`error{code:"invalid_offers"}`, whose `message` names the first thing wrong,
and the session stays open. The computer then offers nothing until it sends
a payload the primary takes: a bad payload fails closed, for that computer
alone, as does a session that has sent none yet. A header that breaks the
codec's rules (a `rev` that is not 16 lowercase hex digits, say) is a
malformed frame like any other (close `1002`).

**The path.** Only the side that dials learns whether its session runs
`direct` or through a `relay`, so the desktop tells the primary with
`link_path{path}`: at the session's start, once it knows, and again at each
change.

### Invocations

The primary and a computer ask each other to run one operation: the primary
one of the capabilities the computer offers, the computer one of the home's
services. Both directions use the same five events with the same fields. The
side that sends `invoke_open` is the caller, and the other side answers. A
computer sends none of them unless its `hello_ack` says
`caps.computer.invoke: true`. The primary asks only a computer that is
connected and has sent its offers this session, and refuses on its own side,
before anything is sent, an operation whose offer the computer says is not
on.

| `t` | Required payload | Rules |
|---|---|---|
| `invoke_open` | `id`, `capability`, `op`, `deadline_ms`, `epoch`, `origin`, `index`, `last` + raw bytes; `turn?`, `part?`, `z?` | the request: its arguments, a JSON object, chunked, at most 1 MiB; `z` for Code alone (see *Linked execution*) |
| `invoke_part` | `id`, `index`, `last`, `size_bytes` + raw bytes | the one part a request or its answer announced, a stream (see *The part*) |
| `invoke_cancel` | `id`, `capability`, `op` | the caller cancels its request, naming the request's `capability` and `op` (its lane); answered with exactly one `invoke_result` |
| `invoke_status` | `id`, `capability`, `op` | the caller asks for the answer again, naming the request's `capability` and `op` (its lane; see *After a reconnect*) |
| `invoke_result` | `id`, `status`, `duration_ms`, `index`, `last` + raw bytes; `refusal?`, `message?`, `receipt?`, `part?`, `z?` | how the request ended: its result, a JSON object, chunked, at most 4 MiB (each operation's own bound is tighter), `{}` for none; `z` for Code alone |

**The request.**

| Field | Rule |
|---|---|
| `id` | the caller's, never reused; this primary mints `inv-` and 26 lowercase base32 characters |
| `capability` | `^[a-z][a-z0-9_]{0,31}$` |
| `op` | lowercase words joined by `.`, as a management method is named, at most 64 bytes |
| `deadline_ms` | 0 to 900,000, counted from the request's arrival, its wait included; 0 means until cancelled and is taken only for a long-lived op |
| `epoch` | the caller's primary epoch, 1 to 2^64−1 |
| `origin` | the kind of turn that asked: `chat`, `voice`, `scheduled`, `cue`, `worker` or `background`; `computer` for a computer's own request |
| `turn?` | `{session_id, tool_call_id}`, each at most 128 bytes: the turn that asked (the invocation's `id` as `tool_call_id` when the turn gives none), required for every origin but `computer` |
| `part?` | `{size_bytes, sha256, mime}`: an upload follows, 1 to 20 MiB, its SHA-256 in lowercase hex, its media type at most 127 bytes with no white space |

The origin is the primary's word. A computer applies its own rules to it
(computer use runs only for a turn the owner is in), which guards against a
mistake on the primary, not against a primary that was taken over. An
operation the receiver does not have is refused `unavailable`.

**The answer.**

| Field | Rule |
|---|---|
| `status` | `ok` (it ran; the payload is its result), `failed` (it ran and failed), `refused` (it never ran), `timed_out` (it did not finish within its deadline), `cancelled`, or `unknown` (whether it ran is not known) |
| `refusal?` | for `refused` alone: `off` (switched off on that computer), `unavailable` (it cannot run there), `outside_sandbox`, `not_attended` (it runs only while the owner is in the conversation), `stopped_here` (the person at the computer stopped it), `busy` or `stale_epoch` (an older copy of the home asked) |
| `message?` | 1 to 512 bytes of UTF-8 with no control character: required for `failed` (the operation's own words) and `refused` (the answering side's sentence), optional for `unknown`, absent otherwise |
| `receipt?` | `{at, target}`, the answering side's record that it took the request: when, in UTC as ISO 8601 writes it, and what it acted on, a path, a host or an action of at most 256 bytes, never content |
| `part?` | `{size_bytes, sha256, mime}`: a part follows, as for a request |
| `duration_ms` | from the request's arrival to its answer |

The payload `{"receipt_only":true}` marks an answer that holds only the
journal's receipt, and no result. A caller that cannot read an answer (a
refusal on another status, a message where none rides, a result that is not
a JSON object) ends its request `failed`. No invocation's failure is an
`error`; a header the codec refuses is a malformed frame (close `1002`).

**The part.** An invocation carries at most one part each way: an upload its
request announces, or a file its answer announces. The part follows as
`invoke_part` frames under the invocation's `id`: `index` from 0 and
contiguous, each tail 1 to 60 KiB, `last` on the final frame, and on every
frame `size_bytes`, the whole part's announced size, which picks its lane
(see *Lanes*). The receiver joins the frames and checks their total and
SHA-256 against the announcement. A gap, a frame past the announced size, a
`size_bytes` that changes, or a total or SHA-256 that differs fails the
invocation ("The upload did not arrive whole." on a computer, "The answer's
file did not arrive whole." on the primary), and the session stays open; an
operation that changed something and lost only its answer's part stays
`ok`. A computer holds at most 20 MiB of one upload and 64 MiB across its
uploads, and refuses a request past that `busy`; the primary holds at most
20 MiB of one answer's part and 64 MiB across a computer's.

**An answer and its part.** An `invoke_result` rides the interactive lane,
and its part rides interactive up to 256 KiB announced and bulk above, so
other events come between them. The caller is done only once the
`invoke_result` and any part it announced have both arrived, and takes them
in either order.

**Cancel.** `invoke_cancel` is answered with exactly one `invoke_result` for
its `id`: `cancelled`, or the outcome the request reached first. A request
the receiver already answered is answered as `invoke_status` is, and the
caller keeps the first answer it took.

**After a reconnect.** The primary waits on its invocations, not on a
session. When a computer's session comes back, the primary sends
`invoke_status` for every invocation it still waits on from that computer,
each only once that invocation's `invoke_open` was sent and from the same
sender, so a computer is never asked about a request it was not sent yet
and never hears the ask before the request. The computer answers each:

- an answer it still holds is sent again, its part included;
- holding only its journal's record, an `invoke_result` of the recorded
  status with the receipt, the payload `{"receipt_only":true}` and no part;
- with no record, `unknown` with no receipt;
- a request still running or waiting is answered when it ends.

The same happens, with the session up, when a computer sends
`invoke_restarted`: its request handler started again, so a request on its
way to it while it was down, or one that waited there when it stopped, may
be lost, with no record, and is answered `unknown`. A computer sends it each
time its request handler starts.

The primary never sends an operation that changes something (an effect)
again: an answer that is `unknown`, or that holds only the receipt, ends it
as it stands. A read is asked once more under a new `id`, with the time it
has left, when a second or more is left. When no answer comes within the
deadline and 2 s more, an effect ends `unknown` and a read `timed_out`, and
the primary sends `invoke_cancel`, best-effort. A computer never runs an
`id` twice: an `invoke_open` whose `id` it knows is answered as
`invoke_status` is. The primary holds no answer to a computer's own request
once sent, so its `invoke_status` for one that ended is answered `unknown`.

**Computer history (M97 §8).** One of the home's services a computer asks is
`history` `submit`: one finished sitting of its computer history, sent with no
part in the bulk lane, as its cancel and status ask are (`capability`
`history`, `op` `submit`), origin `computer`. Its arguments: `v` (1),
`sitting` (its key, at most 128 bytes), `from_ts` and `to_ts` (epoch ms),
`event_count`, `field_values`, `mark` (the highest of the home's purge and
pause intervals this computer has applied), `apps`, `sites`, `titles` and
`urls` (each at most 12 strings of at most 2,048 characters), and either
`text` (the rendered sitting, at most 60,000 characters) or `note` (`summary`,
at most 901 characters, and `model`) from a computer that summarizes on its
own device. A sitting with any other field is refused `invalid`. The result
is `{status, reason, intervals}`: `status` `summarized`, `abstained`,
`no_signal` or `refused`; on a refusal, `reason` `purged` or `paused` with
`intervals`, every interval of that computer or of every computer above its
`mark`, oldest first, at most 256 (`id`, `from_ts`, `to_ts`, `issued_at`,
`kind` `purge` or `pause`), which the computer applies before it sends what is
left; or `invalid` (never sent again), `no_summarizer`, `route_not_permitted`,
`summarizer_unavailable` or `store` (sent again later). The home never writes
the sitting's text down. The primary hands a computer the intervals it has not
applied with its capability `history` `apply` (`{intervals}`, the same five
fields each), gated by the computer's master switch alone and answered
`{applied}`, the highest id applied.

**Notifications (M99 §10.1).** An Always On server's primary shows a
notification on the owner's computers with the computer's capability
`notifications`, which has no offer of its own: the master switch alone
gates it. It asks every connected computer, at most 16, each once, origin
`background` with `turn` `{session_id: "reminder-<reminder id>"}` (or
`notification-<key>` for one that is no reminder's). `post` shows one
notification, an effect, deadline 15,000 ms; its arguments are `key`
(`^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$`, the reminder's own key, the same on
every retry), `title` (1 to 256 Unicode scalars), `body` (0 to 1,800),
`sound` (boolean) and `reminder_id?` (1 to 64), and no other field; the
computer posts it the way its own home would (the Fermix app's native host on
a Mac, which offers Snooze 10 minutes for a `reminder_id`; the session bus on
Linux), and its result is at most 1 KiB with no part: `{"shown": "now"}`, or
`{"shown": "before"}` for a key it already showed in the last 24 hours (it
keeps at most 512 keys, in memory, so an engine restart between a lost answer
and the retry can show one twice); a post that did not show is `failed`, its
`message` the backend's words and its result `{"reason": …}`, one of
`not_authorized`, `no_server`, `host_unavailable`, `timeout`,
`backend_missing`, `not_offered` or `failed`, and its key is let go so a
retry posts again. `ready` takes `{}`, a read, deadline 10,000 ms, recorded in
no journal, and is answered `{"ready": true}` or `{"ready": false, "sentence":
…}`, the backend's own clause in at most 300 bytes; it never raises a
permission prompt on the computer. The primary reads the answers together:
shown on one computer is delivered; else a computer that could not be reached
(`refused` `unavailable` with no receipt, made by the primary before anything
was sent), `busy`, `timed_out`, `unknown`, `cancelled` or a transient
`reason` (`no_server`, `host_unavailable`, `timeout`) is retried on the
reminder's own schedule; else the first computer's reason, in name order,
ends it: `off` or `stopped_here` as `not_authorized`, and a computer's own
`unavailable` or `stale_epoch` in its words, never retried.

**Reminders (M99 §10.1).** A Snooze pressed on such a notification on a
computer goes to the home that holds the reminder, as the home's service
`reminders` `snooze`, origin `computer`, an effect with no part, deadline
15,000 ms, under an id the computer mints, `snz-` and 24 lowercase hex
characters, in the interactive lane, as its cancel is. Its arguments are
`reminder_id` (1 to 64 characters) and `minutes` (an integer, 1 to 1,440),
and no other field. The home snoozes the reminder as a press on its own
notification would, the owner's act with no model turn, and answers `{"status":
"created"}`, or `"existing"` for the same snooze made again; a reminder that
did not ring on "this computer", or one already gone, is `failed` in the
home's sentence. A computer keeps at most 16 snoozes waiting on the home,
drops a press past that, and sends `invoke_cancel` 5 s past the deadline for
one with no answer.

**On the computer.** A computer admits a request in this order, each step a
refusal with the computer's sentence:

1. the request's `epoch` is at least its link's (`stale_epoch`: an older
   copy of the home never acts here);
2. it has the capability and its op (`unavailable`);
3. its master switch is on, its switches are reviewed and the capability's
   offer is on, read at that moment (`off`);
4. a `deadline_ms` of 0 only for a long-lived op, and a `turn` for every
   origin but `computer` (`unavailable`);
5. arguments the capability takes (`failed`, with the capability's
   sentence);
6. the capability's own rules, such as the origin and the sandbox's folders
   (`not_attended`, `outside_sandbox`).

It runs at most 8 requests at once and keeps at most 32 waiting, first come
first served, a request whose upload has not arrived among them; past that
it answers `busy`. A request still waiting when its deadline passes never
runs, and a run past it is stopped; both are answered `timed_out`. Turning
the master switch off ends everything running or waiting as `refused`
`stopped_here`.

Each request is recorded in the computer's journal, `device/invocations/`
in its home, one file per UTC day. A `started` record is written to disk
before the run, and a journal that cannot be written runs nothing; a
`finished` record is written before the answer goes. A request refused
before it ran has only its `finished` record. The journal holds ids, times,
the capability, op, target, origin, status and sizes, never arguments,
results or files, and keeps 7 days and at most 2,000 invocations. At start,
a request a crash left started is recorded `unknown` (`interrupted`).
`device/` never travels with the home.

Each answer also stays in memory for 10 minutes, at most 32 answers and
32 MiB, the oldest leaving first, for an `invoke_status` after a lost
answer; past that, the journal's record alone answers.

### The sign-in forward and snapshot copies

**Sign-in forward.** A browser sign-in the desktop started (its forwarded
`auth.start`) listens on the primary's `127.0.0.1`, and its authorize url
opens in the desktop's browser. While that listener is open the primary sends
`loopback_open` with its port and the time it has left; the desktop listens on
`127.0.0.1` on the same port, sends each request its browser makes there as
`loopback_request`, and writes the matching `loopback_response` (by
`request_id`) back to the browser. The primary replays each request against
its own listener as it came, `Host` included. A request past the eighth is
answered `429`, one for a loopback that ended `410`, both by the side that
counts it. `loopback_close`, or the time running out, ends the desktop's
listener. A port the desktop cannot listen on is `loopback_failed`, and the
sign-in ends with that sentence. The desktop binds without `SO_REUSEADDR`;
a taken port is probed with a connect to `127.0.0.1`, and only one nothing
answers on (closed connections of an earlier sign-in) is bound again with it,
so the primary can never take over a service the desktop runs on
`localhost`. HTTP/1.1, one request per connection, no hop-by-hop header and
no `Content-Length` on the wire (each end writes its own); a chunked request
body is refused.

**Snapshot copies.** The primary sends each snapshot it writes, still
encrypted, to each connected desktop that keeps the home's backup copies
(the computer the home moved from does; one that joined with a code does
not): `snapshot_begin`, `snapshot_chunk`s of at most 60 KiB from
`index` 0, `snapshot_end`. The desktop answers `snapshot_stored` with the
SHA-256 it computed, which verifies the copy when it is `snapshot_begin`'s,
or `snapshot_refused`. A new `snapshot_begin` abandons a copy in progress.
The desktop writes a copy apart from the rest of its session, so its disk
delays no other event; a copy whose frames outrun its disk by 256 is refused
`write_failed`, and the next run sends it again.

## Lists on a phone

A phone reads and changes the owner's lists over one list channel in its own
session: the companion family a desktop's tunnel uses (`companion_open`,
`companion_line`, `companion_close`, above), carrying the companion wire's
list events line for line (`priv/companion/PROTOCOL.md`, *Lists*). A phone
opens it only when its `hello_ack` says `caps.lists: true`; an older daemon
says nothing and is sent no `companion_open`.

The channel's first line is the phone's `client_hello`, in the companion
window (`{7, 10}` today; a phone keeps up with companion versions as the Mac
does, and one too old is refused `client_too_old`). On the primary it is an
ordinary companion connection placed as the owner's, the phone's pairing being
the proof, in the lists scope: it takes `client_hello`, `checklists_pull`,
`checklist_pull` and `checklist_edit`, and is sent `server_hello`,
`checklists`, `checklist`, `accepted` (to a `checklist_edit`) and `error`,
the trips' events from companion 8 (see *Trips on a phone*) and dictation's
from companion 9 (see *Dictation on a phone*).
Any other client event is refused `error{reason:"unknown_event", event}` on
the channel, which then closes (`companion_close`); the session stays open.
It is never sent a row, read state, history, a turn's stream, an approval, a
proposal or `home_status_changed`: the phone has those on its own session.
Its edits record `made_via: "phone"`.

One channel per session: a second `companion_open`, whatever its number, is
answered `companion_close` with "One list channel is open from this phone.",
and the session stays open. The channel ends with the session; the phone
opens it again after each `hello_ack`, and does not open it again in a session
whose channel the primary closed. A line is at most 1 MiB, and a long list
passes one frame's 60 KiB, so a whole list goes as one `companion_line` cut
into chunks (the fixtures carry a 500-row list in two); the companion wire's
own bounds hold inside it (a client line at most 65,536 bytes).

Once the channel has pulled the index, the phone's turns say they draw lists:
a reply that read or changed a list carries the `checklists` block (see
*Timeline shapes*) on its `text_done` and `row`, and the model is told
the list is drawn under its reply rather than to write it out.

## Trips on a phone

The same channel carries the owner's trips (M89) when the phone's `hello_ack`
says `caps.trips: true`; an older daemon says nothing, and a phone sends it no
trip event. A phone that wants trips says hello on the channel at companion 8,
the version that brought them: the channel then takes `trips_pull`,
`trip_pull`, `trip_edit` and `trip_share`, and is sent `trips`, `trip`,
`trip_shared`, `accepted` (to a `trip_edit`) and `error`, line for line as the
companion wire carries them (`priv/companion/PROTOCOL.md`, *Trips*). A channel
whose hello said companion 7 is refused each trip event
`error{reason:"unknown_event", event}` and closes, as any event it does not
take. Its edits record `made_via: "phone"`, a trip's as a list's. A
`client_msg_id` names one edit of any kind, a list's or a trip's: a phone
mints a new one for every edit it sends, and an edit whose id an edit of the
other kind already used is refused and changes nothing.

The `trips` index is the companion wire's too: in the engine's picker order,
a trip happening now first and the trips that are over last. Only a trip that
is over carries `past: true`; every other trip has no `past`. A channel that
pulled the index is sent it again within minutes of a local midnight that
starts or ends a trip, when that moves the order.

A trip holds at most 1,000 days and stops. An op that can grow a trip is
refused when its whole `trip`, with the `removed[]` a pull with `removed:
true` carries and the widest town on every day (a day's `town`, found after
the call that made it), would pass 768 KiB; removing, moving and restoring
are never refused and add under 70 KB, so a trip goes as one
`companion_line` cut into chunks inside the 1 MiB line (the fixtures carry a
trip of 1,000 rows, a town on every day, in four). A day row is the
companion wire's, `town` and all: the phone draws a day's town from it and
geocodes nothing.

Once the channel has pulled the trips index, a phone at protocol 3 says its
turns draw trips: a reply that read or changed a trip carries the `trips`
block (see *Timeline shapes*) on its `text_done` and `row`, and the model is
told the trip is drawn under its reply rather than to write its days out. A
phone at protocol 2 is sent no `trips` block, so its turns write the days out
whatever its channel pulled.

## Dictation on a phone

The same channel takes the owner's live dictation when the phone's `hello_ack`
says `caps.dictation: true`; an older daemon says nothing, and a phone sends it
no dictation event, and says no higher companion version on the channel than
it did before: one the daemon does not know closes the channel, and the lists
with it. A phone that dictates says hello on the channel at companion 9, the
version that brought it: the channel then takes
`dictation_start`, `dictation_audio`, `dictation_finish` and
`dictation_cancel`, and is sent `dictation_started`, `dictation_text` and
`dictation_ended`, line for line as the companion wire carries them, with its
rules and bounds (`priv/companion/PROTOCOL.md`, *Dictation*). A channel whose
hello said companion 7 or 8 is refused each of the four
`error{reason:"unknown_event", event}` and closes, as any event it does not
take. From companion 10 it takes `dictation_prepare` and `dictation_release`
too, by the same rules (*Dictation*, *Before the click*).

It is the one way a phone dictates live, whichever message box is open, and it
needs no `code` scope. The words are a draft the phone holds: nothing is
stored, and the owner sends the message as any other. The phone's own chat
waits for none of it: the session hands each line on to the channel and goes
on. On the channel itself a line waits its turn, so sound or words can wait
for a list or a trip being sent. Every text goes out, also to a phone that
reads slowly, and each replaces the one before. A phone has this one channel,
so none for dictation alone. The dictation ends with the channel, and so
with the session, and does not go on in the next one. An `action` of
`voice_settings` names a page a phone may not have; the `message` says what
to do without it.

## Enrollment and the move

Two more sessions use the prelude, the frames and the bounds above, each with
its own responder. The phone listener serves neither.

**Enrollment** (`FXM1 0x03`, `IKpsk2`). A candidate primary, a new host the
owner made from the enrollment code, enrolls with the primary while the
owner's enrollment window is open. The PSK is the code's secret and the
responder's static key the code's `gateway_pk`. Only an open enrollment window
on the primary serves it, and one enrollment burns the window. `IKpsk2` mixes
the PSK into the responder's reply, so the candidate's first frame, which only
decrypts under keys the PSK derived, is the proof: it uses the window up. A
frame that does not decrypt (a wrong secret) closes the stream `1002` and the
window stays open; the initiator of a wrong secret already fails the
handshake. A window the primary still holds but that was used or ran out
answers the proven frame with the refusal below. The candidate sends its
first frame within 10 s of the handshake, or the stream closes `1008`.

| `t` | Required payload | Rules |
|---|---|---|
| `enroll_request` | `host{name, os, arch, version, home_format?}`, `candidate{node_id, relays[], recipient, addrs[]?}`; `snapshots?{s3_bucket, s3_region}` | candidate to primary, the session's first event; `home_format` the home format the candidate's Fermix reads and writes (M97 D16), absent from an engine before home formats, which the move's review then judges by `version`; `node_id` and `relays` (1 to 8) as a route's; `recipient` the one-time X25519 public key (32 bytes, standard base64) the move's stream will be encrypted to; `addrs` (1 to 8, absent when it has none) the direct addresses an Always On server listens on, as a desktop route's, which the move dials and the moved desktop's link keeps; each text at most 128 bytes |
| `enroll_accepted` | `candidate_id`, `primary_name` | primary to candidate; the session then closes `1000` |

A refused enrollment is an `error` with `code` `enrollment_expired`,
`enrollment_used`, `enrollment_limit` (4 candidates already held) or
`enrollment_purpose` (below), then
close `4003` with the text `enrollment expired`, `enrollment used`,
`enrollment limit` or `enrollment purpose`.

**A computer joining the home** (M97) uses the same session. The owner opens
a window for a computer (Add a computer); its code is version 2 and names
its purpose (`"v": 2, "purpose": "computer"`), where a candidate's stays
version 1, so a decoder that knows only version 1 refuses a computer's code
on `v`. One window is held at a time: a code of the other purpose is refused
while one is open, and the open window stays as it is. The window takes the
first event of its own purpose alone: `join_request` on a candidate's
window, and `enroll_request` on a computer's, are answered `error` with
`code` `enrollment_purpose` and closed `4003` (`enrollment purpose`).

| `t` | Required payload | Rules |
|---|---|---|
| `join_request` | `host{name, os, arch, version}`, `platform` | computer to primary, the session's first event, within 10 s of the handshake; `platform` is `macos` or `linux`; each text at most 128 bytes |
| `join_approved` | `device_id`, `name`, `primary_epoch`, `primary{name, node_id, relays[], relays_rev, addrs[]?}` | primary to computer, once the owner approved; `name` is the home's name for the computer, the one it said unless another device holds it (then suffixed ` 2`, ` 3` and on); `primary` is where the computer reaches the primary from now on, as a desktop route's (`relays` 1 to 8, `addrs` 0 to 8); the session then closes `1000` (`joined`) |
| `join_denied` | `reason` | primary to computer; `reason` is `denied` (the owner said no, or typed digits that are not the computer's), `timeout` (the window's thirty minutes ran out) or `cancelled` (the owner cancelled the code or opened another); the session then closes `4003` (`join <reason>`) |

The join has the second step a phone's pairing has. After the handshake both
ends derive six digits from the handshake hash exactly as a pairing's SAS is
derived (see *Noise modes and pairing*), with a label of their own:

1. `digest = HMAC-SHA256(key: handshake_hash, data: "fermix-computer-sas-v1")`
2. read the first four digest bytes as an unsigned big-endian integer;
3. reduce modulo 1,000,000 and zero-pad to six decimal digits.

The label differs from a pairing's, so a phone's digits and a computer's
never match by construction (`noise_vectors.json` carries both for each
vector, as `sas` and `computer_sas`). The computer shows the digits with its
name and system. The primary never shows or sends them: the owner reads them
on the new computer and types them where it is approved (management
`home.act`'s `approve_computer`, `home.enroll.approve`), so a join cannot be
approved without looking at the computer that asks.
The `join_request` burns the window as an enrollment does, and the primary
then holds the session with no deadline but the window's own: while the
owner decides it answers `ping` with `pong` and refuses every other event
(`unsupported_event`), so a keepalive never has to stop. Until the owner
approves, the computer has no row and no access. Approval writes its
`desktop` row (its `platform`, no backup copies, every offer off) and
answers `join_approved`; a denial, digits that are not the computer's, a
cancelled code and the window running out answer `join_denied` where the
session still stands and write nothing. The code is spent either way. A
session that ends while the computer waits ends nothing: nobody waits until
the computer dials again with the same key, which the window admits while
it lasts, and it then waits with the digits of its new session. A computer
whose answer was lost dials again with the same key while the window lasts
and is answered as it was: `join_approved` again, or `join_denied` with the
reason kept; any other key is `enrollment_used`. Once approved, the computer links with `IK` (`0x01`)
as every desktop does (see *Desktop sessions*).

**The move** (`FXM1 0x04`, `IK`). The source of a move, the old primary in the
device role, streams the home to its candidate. The initiator's static key is
the source's gateway key, and the responder's the candidate's key from its
enrollment. Only a candidate engine serves it, and only to the primary it
enrolled with: an initiator whose static key is not that primary's gateway key
is closed `1002`.

The source captures the home before it dials, encrypted to the recipient the
candidate gave in `enroll_request`, so `move_offer` names the exact stream:
its length and SHA-256. The candidate answers `move_accept` with the same
recipient (a source refuses to stream to any other), takes the chunks in
order and no more bytes than offered, and checks both before it restores.

A `move_id` sorts by when its move started. A candidate takes an offer only
when it is later than the move it holds (a later `move_id`, or the same one at
a later `attempt`) and refuses an earlier one `move_mismatch`: an offer that
arrives late, on a session its source already gave up on, must never discard
a staged home the source may have retired for.

| `t` | Required payload | Rules |
|---|---|---|
| `move_offer` | `move_id`, `size_bytes`, `sha256`, `source_epoch`, `attempt`; `recovery_recipient?`, `device_id?` | source to candidate: the home's snapshot is ready to stream; `size_bytes` and `sha256` are the encrypted stream's; `attempt` counts the source's attempts at this move (1, 2, …; it only grows across restarts); `recovery_recipient` is the snapshot recipient the new primary keeps, `fxsnap1.<salt>.<key>`; `device_id` is the source's own row in the moved device list when it stays as a linked computer (M97), and the new primary names the home's own computer-history notes for that computer |
| `move_accept` | `move_id`, `recipient` | candidate to source: the one-time X25519 public key, 32 bytes in standard base64, the stream is encrypted to |
| `move_chunk` | `move_id`, `index` + raw bytes | source to candidate: the encrypted stream, contiguous from 0 |
| `move_end` | `move_id` | source to candidate: the stream is complete |
| `move_ready` | `move_id`, `epoch` | candidate to source: the home is restored and staged, at `epoch` |
| `move_commit` | `move_id` | source to candidate: the source wrote its moved marker; activate |
| `move_done` | `move_id`, `epoch` | candidate to source: the staged home is in place at `epoch`, and the candidate restarts as the primary |
| `move_resume` | `move_id` | source to candidate after a lost `move_commit` or `move_done`: answered `move_ready` (still staged) or `move_done` (activated) |

A refused move step is an `error` with `code` `move_unknown`, `move_mismatch`
or `move_failed` and a sentence, then close `4003` with the text `move <code>`.
The candidate never activates without `move_commit`.

Both sessions answer `ping` with `pong`, as a phone's does: the initiator
(`Mobile.Rail`) pings every 60 s once it has sent its first event, and a long
stream or restore must not idle the session out.

## Who may send what

A session's kind is what its handshake proved: a paired device's row
(`phone` or `desktop`), or the prelude (`enrollment`, `move`). A client event
the codec knows that the session's kind may not send is answered
`error{code:"unsupported_event"}`, and the connection stays open; an unknown
`t` is `unsupported` and closes, as before. A server event a kind may not be
sent is never sent to it. `FermixChannels.Mobile.Peers` is this table.

| Kind | Sends | Is sent |
|---|---|---|
| phone | `hello` `msg` `attach_begin` `attach_chunk` `attach_end` `command` `cancel` `history_pull` `media_fetch` `push_register` `push_unregister` `push_subscribe` `ack` `read_state` `request_status` `unpair` `ping` `call_open` `call_line` `call_audio` `call_frame` `call_close` `companion_open` `companion_line` `companion_close` | `hello_ack` `accepted` `attach_status` `turn_started` `text_delta` `tool_event` `text_done` `turn_done` `media_begin` `media_chunk` `media_end` `turn_error` `row` `reaction` `approval` `approval_resolved` `link_preview` `read_state` `history_page` `request_status_page` `notice` `error` `pong` `event_part` `call_attached` `call_line` `call_audio` `call_close` `companion_line` `companion_close` |
| desktop | `hello` `ping` `media_fetch` `ack` `companion_open` `companion_line` `companion_close` `manage` `loopback_request` `loopback_failed` `snapshot_stored` `snapshot_refused` `offers` `link_path` `invoke_open` `invoke_part` `invoke_cancel` `invoke_result` `invoke_status` `invoke_restarted` `call_open` `call_line` `call_audio` `call_close` `attach_begin` `attach_chunk` `attach_end` | `hello_ack` `error` `pong` `event_part` `media_begin` `media_chunk` `media_end` `companion_line` `companion_close` `manage_result` `loopback_open` `loopback_response` `loopback_close` `snapshot_begin` `snapshot_chunk` `snapshot_end` `invoke_open` `invoke_part` `invoke_cancel` `invoke_result` `invoke_status` `call_attached` `call_line` `call_audio` `call_close` `attach_status` |
| enrollment | `enroll_request` `join_request` `ping` | `enroll_accepted` `join_approved` `join_denied` `error` `pong` |
| move | `move_offer` `move_chunk` `move_end` `move_commit` `move_resume` `ping` | `move_accept` `move_ready` `move_done` `error` `pong` |

A pairing session (`0x02`), until the owner decides, sends `pair_request` and
`ping` alone, and is sent `pair_approved`, `pair_denied`, `pong` and `error`.

## Delivery and failure behavior

`msg` and `command` are at-least-once from the phone. The daemon durably claims
`client_msg_id` before replying `accepted`; resends return `accepted` with
`duplicate:true` and never run the turn twice. The same `client_msg_id` with
different content is refused with `client_message_conflict`. Claims last 24
hours.

After a restart the daemon never runs again a request that may already have
run. One it accepted but never started runs when it comes back; one whose
turn had started does not; and when its home moved to another host or was
restored from a snapshot (its primary epoch changed), none it had not
finished runs. A request still accepted from before the daemon recorded which
boot claimed it (one waiting when the daemon was upgraded to this rule) counts
as started: it is settled once, not run. Each that does not run ends, once,
whether recovery or a resend reaches it first, with
`turn_error{code:"uncertain_after_restart"}` (`cancelled` when it carried a
cancel) on every phone connected then, and `request_status` answers it
`failed` with that word. Its `client_msg_id` stays claimed: a resend under it
is a `duplicate:true` that never runs, since a resend the user meant looks
like a blind outbox retry, and after that `accepted` the phone that resent it
alone is sent the same `turn_error` again. To run it again the phone sends it
under a new `client_msg_id`, only when the user asks. A request that failed stays failed: its
resend is a duplicate and never runs again. `ack.server_seq` is a separate,
cumulative acknowledgement of daemon output and must not be used as the outbox
receipt. History is recovered exactly with `history_pull(after_seq)`.

One connection runs one request at a time, in the order sent, and holds at
most 32 waiting (`request_backlog_full`). A request that fails after
`accepted` is answered `error{code, message, client_msg_id}`, addressed to the
device, so the socket that replaced the one that sent it gets it; its message
is at most 512 bytes. A `msg` or `command` that runs a command answering later
(`/background` and `/bg`, `/skills review`, `/skills approve`) stays running
until the command reports, and its later answer is that request's output.

Revoking a phone (`fermix devices revoke`, the management protocol, or its own
`unpair`) closes its socket with `4003`, cancels every request it sent that
has not ended and stops their turns; none is run again after a restart. It
also ends the phone's call (see *Calls from the phone*).

Malformed JSON, an invalid length, an oversized frame/chunk, a sequence gap,
authentication failure, a repeated hello, or a version mismatch fails loudly.
The daemon may emit one typed `error` when an authenticated transport still
exists, then closes. Noise authentication failures close without an application
error because the plaintext cannot be trusted.

## Errors

`error.code` is the refusal's own word when the daemon has one, and
`request_failed` for a failure only the daemon can explain; a client branches
on `code`. `message` describes it for logs, is at most 512 bytes and is never
parsed.

| `code` | When | Context | Connection |
|---|---|---|---|
| `unsupported` | an unknown `t` once paired, `event_part` from a client included | — | closed `1002` |
| `repeated_hello` | a second `hello` | — | closed `1002` |
| `unsupported_protocol_version` | a `pair_request` outside the version window, or a `hello` with no version in common with it | `direction`, `client_version`, `min_version`, `max_version` | closed `1002` |
| `stale_primary` | a `hello` whose `primary_epoch` is greater than this daemon's (see *Primary epoch*) | — | closed `1002` |
| `attestation` | a `hello` on an iPhone's row with no App Attest assertion or one the daemon refuses, or an assertion on any other row (see *Attestation*) | — | closed `4003` (`attestation refused`) |
| `request_failed`, `client_message_conflict`, `unsupported_profile` | a request refused or failed after `accepted`, or any refusal with no word of its own | `client_msg_id` for a `msg` or `command` | open |
| `attachment_unavailable` | a `msg` naming an `attach_id` the daemon no longer holds | `client_msg_id` | open |
| `invalid_field`, `missing_field` | a field the daemon refuses once the frame decoded, such as a `msg`'s `attach_ids` | `client_msg_id` for a `msg` or `command` | open |
| `unsupported_event` | a known event this session's kind may not send (see *Who may send what*), such as `pair_request` on a paired socket, or a desktop's event outside the families the primary serves | — | open |
| `invalid_offers` | a desktop's `offers` payload the primary refuses, or whose `rev` is not its own; the computer offers nothing until it sends one the primary takes (see *A computer's own record*) | — | open |
| `enrollment_expired`, `enrollment_used`, `enrollment_limit`, `enrollment_purpose` | a refused enrollment, or a first event for a window of the other purpose (see *Enrollment and the move*) | — | closed `4003` |
| `move_unknown`, `move_mismatch`, `move_failed` | a refused move step (see *Enrollment and the move*) | — | closed `4003` |
| `request_backlog_full` | 32 requests already waiting | — | open |
| `media_fetch_backlog_full` | 8 fetches already waiting | `ref` | open |
| `media_descriptor_mismatch`, `not_found`, `media_gone` | a `media_fetch` that failed | `ref` | open |
| `upload_limit_reached`, `store_upload_limit_reached`, `upload_exists`, `attachment_exists`, `unknown_upload` | an upload refused | — | open |
| `store_quota_exceeded`, `media_too_large` | an upload that would pass the media store's quota or the largest blob | — | open |
| `unexpected_chunk`, `size_exceeded`, `size_mismatch`, `sha256_mismatch`, `announced_hash_mismatch` | an upload whose chunks, size or digest differ from its `attach_begin`, or a zero-byte one announced with another digest | — | open |
| `push_environment_mismatch` | a token for the other APNs environment | — | open |
| `push_unavailable` | a `push_subscribe` on a session whose `hello_ack` named no `fcm` | — | open |

Every other failure a frame can be refused with is closed `1002` with no
`error`: malformed JSON or framing, a sequence gap or replay, a frame whose `v`
differs from the session's, an event before `hello`, and a frame from a socket
the device has since replaced.

## Close codes

| Code | Why | Client |
|---|---|---|
| `1000` | a phone's one-hour session lifetime ran out (`Noise session lifetime reached`; a desktop's session has none), the daemon is shutting down, an enrollment was accepted, a computer's join was approved (`joined`), or a phone's session went silent mid-call: no call frame for 1.5 s while the phone holds the call's audio (`call link silent`) | reconnect with a new handshake (a desktop at once, showing no outage, once in a row: then with the backoff); a candidate does not |
| `1002` | a protocol error (`mobile protocol error`, `invalid mobile prelude`, `unsupported mobile protocol version`, `stale primary`), no inbound frame for 150 s, or a malformed WebSocket frame | reconnect; after `unsupported_protocol_version`, update first; after `stale_primary`, tell the owner and keep the highest epoch it has seen |
| `1003` | a text message | send binary messages |
| `1008` | the handshake deadline (`mobile handshake deadline`); on the remote route, also a stream still in its handshake closed to make room for a newer one, and a phone where remote reach is off for phones (`phones not served`, see *Remote reach*) | reconnect |
| `1009` | a message over 65,535 bytes (`mobile frame too large`) | never send one |
| `1011` | the daemon's socket failed, or the primary's side of a desktop's session, or of a phone's list channel, failed or did not start (`desktop peer failed`) | reconnect |
| `4001` | `connection replaced`: a newer connection of the same phone, or a pairing request from the same phone key | do not reconnect this connection; the newer one is live |
| `4003` | `device revoked`, `device unknown` (an `IK` handshake from a key no row holds), `pairing <reason>` after `pair_denied`, `attestation refused` after `error{code: "attestation"}` (the row stays: the phone pairs again, and is not told it was unpaired), `authenticated device mismatch` (the `hello` named another device), `enrollment <reason>` after a refused enrollment, `join <reason>` after `join_denied`, or `move <code>` after a refused move step | do not reconnect with this identity until it pairs again; a candidate, a joining computer or a move's source reads the `error` or the `join_denied` before it |

A connection past its memory bound is dropped with no close frame.

## First-party Code channel

Code uses an explicitly negotiated companion scope. The mobile outer
protocol stays at 2–3, with Code available only at 3 and companion 8.
The existing unscoped phone channel remains restricted to Lists and Trips.
Both ends must opt in to `caps.coding.version = 2` before opening Code.
A session that did not negotiate it receives no Code frames. Enrollment,
joining and move messages retain their released versions. The capability
remains unpublished until the engine can serve it.

Open a second channel with `companion_open` carrying a distinct positive
`channel` and `scope = "code"`. Send the companion Code hello as the
first reassembled `companion_line`. Framing, fragment indexes and limits
are those of the paired list channel. Only one channel of each scope may
be open. A new connection negotiates again. Never send Code operations
through `msg`, the list channel, or a third-party route.

### Packed lines

A Code line repeats its own field names and paths, so it shrinks to a fraction
of its size. A phone asks for that with `deflate: true` beside
`scope = "code"` in its `companion_open`:

```json
{"v":3,"t":"companion_open","seq":2,"channel":2,"scope":"code","deflate":true}
```

- A line is packed when its header says `"z": "deflate"`, on each of its
  frames, and is itself when it says nothing. Read each line by its own header:
  the engine packs a line of 1,400 bytes or more, and only when that makes it
  smaller.
- The payload is the line as one raw Deflate stream (RFC 1951), with no zlib or
  gzip header and no checksum: on Android, `Inflater(true)` and
  `Deflater(level, true)`. Join the frames up to `last`, then unpack.
- Each line is packed alone. Use a new stream for each, finish it, and put
  nothing after its end.
- A phone that asked may pack its own lines under the same rule, from its first
  line on. It waits for no answer: every engine that negotiates
  `caps.coding.version = 2` reads them.
- A line is at most 1 MiB packed and at most 1 MiB unpacked. Stop unpacking as
  soon as more comes out, rather than after.
- A line that unpacks past 1 MiB, one whose bytes are not one whole stream or go
  on after its end, and a packed line on a channel that did not ask each end the
  channel with `companion_close` and its `reason`. A phone closes the channel on
  the first two as well. The session stays open, and the phone may open Code
  again.

Without `deflate: true` no line of the channel is packed, either way. A list
channel's lines never are, whatever its `companion_open` says, and no other
event of a phone's session is.

Hold a reader to `fixtures/coding_packed_line.json` by unpacking its bytes and
comparing the line. Two Deflate writers may give different bytes for the same
line, so never compare what a writer of your own gives with those bytes.

### Linked execution

An M97 computer with local consent advertises `coding`. Its on-state
`detail` is `2.<executor_id>.<binding_revision>.<codex><claude>`. The
last two digits describe passive discovery. Zero means missing, one
means unverified, and two means login files were found. Confirm readiness
on the selected computer before Send. Use a fresh authenticated link after
a move. A disabled offer carries no executor or login detail.

The `detail` says no more than those two: a home that reads another shape
finds no Code there. A computer that has a further harness names it in the
offer's `agents`, with `missing`, `unverified` or `login_found` as its `state`
(`fixtures/coding_offer.json`). A home that knows no such field passes over it
and lists the two. A home lists of the others those it knows by name, and reads
a `state` it does not know as `unverified`.

Only a negotiated first-party Code request uses the non-turn origin
`code` with capability `coding`. The invocation carries the home reference,
peer ID, authenticated device and actor, client class and closed Code
request. To a computer whose offer has `agents` it also carries `knows`, the
names of the harnesses this home knows; any other computer would refuse the
word. Where a request has none, the computer takes its home to know `codex` and
`claude` alone, says nothing of another when asked which harnesses it has, and
sends a change of another's session as one of kind `forgotten`, so that the
home takes in each number in its turn.

What is left of a harness's plan is read on the computer that has the harness, and
only for an app that draws it (`usage_v` in the companion `PROTOCOL.md`), or once for
a turn that a limit stopped, or may have, to name that limit with the turn. So a
computer that takes that word says `usage_v: 1` in its offer, whatever harnesses it
has. To one that does, and for an app that said `usage_v = 1`, the home adds
`usage_v: 1` to the invocation, beside `knows`. Any other computer would refuse the
word, and is asked as before. Where a request has none, the computer asks no harness
of a plan for it, puts no `usage` in the answer and does not wait for one. The limits of
a refused turn are fields of the turn, in every answer that has it. When what it holds
of a plan changes, its next `watch` answer has a signal `{kind: "usage", agent,
usage?}`, the newest for each harness, with the `usage` of the app's frame and none
where nothing is held any more. The home sends each of its apps that draws it the
frame `coding_usage_changed`, and takes no `usage` of another form.

Fast mode goes the same way: a computer that takes the word says `fast_v: 1` in its
offer, and the home adds `fast_v: 1` to a request of an app that said it. Where a
request has none, `coding_options` answers without `fast`.

So does the word of an app that can ask for a session to be compressed, `compact_v: 1`.
Where a request has none, no session's `allowed_actions` in its answer have `compact`.

And so does that of an app that offers a harness's commands and skills, `commands_v: 1`. A
computer whose offer has it takes `coding_commands`, and its home says `commands` of its
harnesses to such an app. Of a computer without it the home says nothing of them.

And so does the word of an app that can send the owner's words on why with a no,
`reason_v: 1`. Where a request has none, no choice of a card in its answer has `reason`.

And so does the word of an app that can stop what one step left running, `stop_step_v: 1`.
Where a request has none, its answer has no `stoppable`.

The word of an app that shows the folders a session works in beside its own,
`folders_v: 1`, goes as that one does. A computer whose offer has it takes `extra_folders`
with a message, and its home says `folders` of its harnesses to such an app. Where a
request has none, no answer has `extra_folders`.

The word of an app that can go back to an earlier message of the owner's, `rewind_v: 1`, goes
the same way. A computer whose offer has it takes `before_item_id` with a message, and
`coding_rewind`, and its home says `rewind` of its harnesses to such an app. Where a request
has none, no session's `allowed_actions` in its answer have `restore_files`.

The word of an app that can give a session a goal, `goal_v: 1`, goes the same way too. A computer
whose offer has it takes `goal` with a message, `resume_goal` as a turn and `coding_goal`, and its
home says `goal` of its harnesses to such an app. Where a request has none, no answer has `goal`,
and no session's `allowed_actions` have any of its actions.

And so does the word of an app that shows how the session of a run stands in a folder that waits
for the owner's approval, `runs_v: 1`. Where a request has none, such a session is as any other in
that folder: its `allowed_actions` have no `open` and no `cancel`, and a request about it that
needs the folder is answered `access_required`.

The executor verifies the home epoch, link, revision and local
permission. A `read` returns one page, `change` modifies session metadata,
`start` returns a receipt and `status` looks up the original request.
`answer`, `cancel` and `watch` act on that same executor. Dropping an
invocation cannot cancel a turn. Provider credentials stay on the target.

A reconnected computer offers nothing until the home receives its current
permissions. On `executor_unavailable`, keep the draft and any pending
receipt. Once the offer returns, check the original request by ID.
Do not automatically repeat a start or answer.

A long Code request and its answer cross packed, by the rule of *Packed lines*:
`z` in the header of an `invoke_open` whose `capability` is `coding`, or of its
`invoke_result`, says so. The offer's leading `2` is what both ends go by. The
home asks only a computer that offers it, and a computer offers it only to be
asked by a home that reads it. No other capability's payload is packed.

The tunnel a linked computer's own app talks through learns it on its channel.
Once the primary answered the app's Code hello with a `coding_hello` whose
`coding_v` is 2, the computer packs that channel's lines and says
`deflate: true` in the header of each, and the primary packs its own lines there
from the first that says so. Before that, and to an engine that answers
otherwise, neither field is sent. The app's own socket never carries a packed
line.

### The harnesses a phone can start

A phone that can start a session of any harness the Code hello names includes
`agents_v = 1` alongside `version = 2` under `caps.coding`, reads the negotiated
value on `hello_ack`, and repeats `agents_v = 1` on the Code companion hello.
Without it that hello names `codex` and `claude` alone (companion `PROTOCOL.md`,
*The harnesses an app is told of*).

A phone that draws what is left of the owner's plan with each harness includes
`usage_v = 1` alongside `version = 2` in the same place, and repeats it in the same
way. Without it the phone is sent nothing of a plan but the limits that a refused turn
ran into, and no harness is asked of one for it (companion `PROTOCOL.md`, *Agent choices
and login* and *How a turn failed*).

A phone that draws the switch of fast mode includes `fast_v = 1` in the same place, and
repeats it in the same way (companion `PROTOCOL.md`, *Agent choices and login*).

A phone that can ask for a session to be compressed includes `compact_v = 1` there too, and
repeats it in the same way (companion `PROTOCOL.md`, *Compress a session*).

A phone that offers a harness's commands and skills includes `commands_v = 1` beside them,
and repeats it in the same way (companion `PROTOCOL.md`, *Commands and skills*).

A phone that can send the owner's words on why with a no includes `reason_v = 1` with these,
and repeats it in the same way (companion `PROTOCOL.md`, *A plan, and a no that says why*).

A phone that can stop what one step left running includes `stop_step_v = 1` with these, and
repeats it in the same way (companion `PROTOCOL.md`, *Stop what one step left running*).

A phone that shows the folders a session works in beside its own, and can change them,
includes `folders_v = 1` in the same place, and repeats it in the same way (companion
`PROTOCOL.md`, *More folders*).

A phone that can go back to an earlier message of the owner's includes `rewind_v = 1` in the
same place too, and repeats it in the same way (companion `PROTOCOL.md`, *Go back to an
earlier message*).

A phone that can give a session a goal includes `goal_v = 1` with them, and repeats it in the same
way (companion `PROTOCOL.md`, *A goal*).

A phone that shows how the session of a run stands in a folder that waits for the owner's approval
includes `runs_v = 1` beside these, and repeats it in the same way (companion `PROTOCOL.md`,
*Sessions that a chat or a job started*).

### Code alerts

On mobile 3, a phone supporting the Code inbox includes `notices_v = 1`
alongside `version = 2` under `caps.coding`. Read the negotiated value on
`hello_ack` and repeat `notices_v = 1` on the Code companion hello.
Omitting that offer on a later phone hello disables Code push. A new
pairing cannot inherit deliveries. Normal chat push is unchanged.

An alert is generic. Open is the only action. Both APNs and the phone's
encrypted Web Push subscription carry the same private object shown
in `fixtures/coding_push.json` with `kind`, `version`, `notice_id` and
`revision`. The outer alert never identifies a task, action or agent. The
receiving app binds the reference to the authenticated home that decrypted
it. Resolve `notice_id` with `coding_notice` after unlock, on each of that
home's executors until one knows it, and use the executor and session in that
record: a notice that was read or settled still names its session for 14 days,
and its question or result can be obsolete. Never open a URL or submit a
decision from a push.

No Code socket means immediate push, except for a session some app has open,
whose alerts wait five seconds on every device (the companion protocol's *Code
inbox and delivery receipts*). With a live subscription, acknowledge
presentation after posting or displaying the exact revision within five
seconds. A missing receipt allows a push. The home leases each pending
device delivery and records up to three total attempts across restarts.
A relay or APNs receipt means transport acceptance only. One relay POST
is one attempt. Its retry hint is persisted for the next attempt. A lost
reply may cause a duplicate, so deduplicate by home, ID and revision even
after restarting the app. Fetch outstanding results on return even if
no alert arrived.
