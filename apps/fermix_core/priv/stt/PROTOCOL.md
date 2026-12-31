# Fermix STT sidecar protocol

The wire contract between the Fermix daemon and the `fermix-stt` sidecar: a
Rust process that decodes an audio container to PCM and runs local speech
recognition (TinyASR, with its Silero voice detector), returning a whole
transcript for a recording, and words while they are spoken for a live stream.

**Source of truth:** `FermixCore.Transcription.Local.Sidecar`
(`lib/fermix_core/transcription/local/sidecar.ex`) and
`FermixCore.Transcription.Local.StreamSession` in the fermix repo. This file and
`fixtures/*.json` beside it (`apps/fermix_core/priv/stt/`) are the
machine-readable export of those modules; the daemon's codec tests and its
stand-in sidecar read the fixtures. The fermix-stt repo **vendors this file and
the fixtures** and tests its own codec against them, so a drift on either side
fails CI. Fermix defines the protocol; the sidecar implements it.

## Transport

- **Channel:** the sidecar's stdin/stdout, spawned by the daemon as an Erlang
  Port. Nothing is listened on and no socket is opened.
- **Framing:** **NDJSON**: one JSON object per line, UTF-8, `\n`-terminated, no
  pretty-printing, in both directions. Audio rides base64 inside frames. At
  16 kHz mono s16le that is ~43 KB/s over a local pipe, so a binary framing
  would save nothing worth running two framing disciplines on one pipe.
- Lines are routinely long: a 64 KB chunk is ~87 KB of base64 and a transcript
  can reach ~1 MB. Both sides reassemble across read boundaries up to
  **8 MiB**; a line past that is a protocol error. Keep every line one compact
  JSON object followed by exactly one `\n`.
- **stderr is not part of the channel.** The daemon does not read it. Emit
  diagnostics there for a human tailing the process, or nothing at all: a stray
  byte on stdout desyncs NDJSON parsing.
- Fields this file does not name are ignored by the sidecar, so a later version
  of this file may add an optional one (the names of people and things a
  recognition should expect, say) without a new protocol version.

## Versioning

A single integer, `protocol_version`, currently **2**. The sidecar declares it
in `hello`; the daemon refuses anything but its own version and tears down. There
is no negotiation: the sidecar binary is pinned by the fermix build that
downloads it, so both halves ship together. Bump this only on a wire-incompatible
change, in lockstep with the daemon's `@protocol_version`.

## The process

`fermix-stt --pack <dir>`: one process holds one language pack for its life.
`<dir>` is an absolute path to a folder holding exactly the two files a pack is
made of, by these names:

```
model.tzf          TinyASR's recognizer for a group of languages, unzipped
silero_vad.onnx    Silero VAD v5 or v6
```

The sidecar reads nothing else. On Linux it locks itself before `hello`
(Landlock: this folder, read-only, and no other file; seccomp: no socket, no
`exec`); a kernel that cannot hold the lock is a refusal, exit code 4, before
`hello`. On macOS the daemon starts it under a Seatbelt profile that allows the
same. The daemon starts it with an empty environment on both.

`fermix-stt --version` prints the version and exits 0. Any other argument list
is exit code 2.

## Frames the sidecar sends (each carries `"event"`)

```json
{"event":"hello","protocol_version":2,"engine":"tinyasr","stt_version":"0.2.0"}
{"event":"result","id":"b1","text":"The quick brown fox jumps over the lazy dog.","duration_ms":1840}
{"event":"stream_started","id":"s1"}
{"event":"segment","id":"s1","text":"The quick brown","t0_ms":280,"t1_ms":1200,"final":false,"join":false}
{"event":"stream_done","id":"s1","segments":2}
{"event":"pong","id":"s1"}
{"event":"error","id":"b1","code":"decode_failed","message":"unsupported container: audio/amr"}
```

| Event | Fields | Semantics |
|---|---|---|
| `hello` | `protocol_version`, `engine`, `stt_version` | MUST be the first line, within **10 s** of spawn, before the pack is read. `engine` is `"tinyasr"`. |
| `result` | `id`, `text`, `duration_ms` | A recording's transcript. `id` echoes the request. `duration_ms` is the length of the audio recognized. |
| `stream_started` | `id` | The pack is loaded and the language is one it has: ready for `audio`. |
| `segment` | `id`, `text`, `t0_ms`, `t1_ms`, `final`, `join` | Words of the live stream; see *Segments* below. Times are milliseconds **from the stream's first audio**. |
| `stream_done` | `id`, `segments` | After `stream_end`, every word is settled and sent. `segments` counts the `segment` events of the stream. |
| `pong` | `id` | Answers `ping`, with its `id`. |
| `error` | `id`, `code`, `message` | Terminal for that request or stream. `code` ∈ `model_load_failed`, `decode_failed`, `io_error`, `bad_request`, `internal`. |

The daemon treats an event other than one it awaits as a protocol error
(`{:unexpected_event, …}`), so never interleave a `segment` into a recording's
reply or a `result` into a stream.

### Segments

A stream is a run of stretches of speech. Each stretch is sent as segments that
all carry the same `t0_ms`: the earliest start of any word heard in it since
the stretch before it was settled. A later segment with that `t0_ms` replaces
the one before it, as the daemon's `LiveText` composes them:

- `final: false`: the stretch's words as recognized so far. The next segment
  of the stretch replaces them. An empty `text` takes them back.
- `final: true`: the stretch, settled. It is never replaced, and the next
  stretch starts after it.

`t0_ms` never grows within a stretch, so no guess is left standing beside the
one that replaced it, and it is never before the end of the stretch settled
last. `t1_ms` is the end of the stretch's last word, and never before `t0_ms`.

`text` is the stretch's words, each written with a space before it unless the
word joins the one before (Chinese, Japanese, Khmer, Thai, ...). `join` says
whether the stretch's first word joins the text before the stretch, so the
daemon puts no space there.

A stream started with `live: false` sends only settled stretches.

## Frames the daemon sends (each carries `"op"`)

```json
{"op":"transcribe","id":"b1","language":"en","bytes":61440}
{"op":"recording","id":"b1","data":"<base64 container bytes>"}
{"op":"stream_start","id":"s1","language":"en","live":true,"sample_rate":16000,"format":"s16le","channels":1}
{"op":"audio","id":"s1","pcm":"<base64 s16le>"}
{"op":"stream_end","id":"s1"}
{"op":"ping","id":"s1"}
{"op":"shutdown"}
```

| Op | Fields | Meaning |
|---|---|---|
| `transcribe` | `id`, `language`, `bytes` | A recording: `bytes` bytes of an audio container follow in `recording` frames. Once they have all arrived, decode them in-process (Ogg/Opus, Ogg/Vorbis, MP3, M4A/MP4/AAC, WAV), recognize them in TinyASR's file mode, and reply one `result` (or `error`). `bytes` is 1 to 104857600 (100 MiB). |
| `recording` | `id`, `data` | Base64 bytes of the recording `transcribe` announced, ≤ 65536 raw bytes per frame, in order. More than `bytes` in all is `bad_request`. |
| `stream_start` | `id`, `language`, `live`, `sample_rate` (16000), `format` (`"s16le"`), `channels` (1) | Load the pack and open a live stream in `language`. Reply `stream_started`. Exactly one stream per process at a time; the time of its first `audio` is its zero. |
| `audio` | `id`, `pcm` | Base64 s16le PCM for the stream, ≤ 65536 raw bytes per frame. |
| `stream_end` | `id` | No more audio: settle what is open, send the last segments, then `stream_done`. |
| `ping` | `id` | Answer `pong` with the same `id`, at any time, without changing anything. |
| `shutdown` | none | Exit 0 promptly. stdin EOF means the same. |

`language` is one of the pack's language codes (`"en"`, `"uz-Cyrl"`, ...), as
TinyASR names them. A code the pack does not have, or more than one, is
`bad_request`, and the `message` lists the pack's codes. TinyASR recognizes
exactly one language and never guesses one.

The daemon uses fixed correlation ids: `"b1"` for a recording and `"s1"` for
the stream. Echo the received `id` in every event.

## Obligations

- **hello within 10 s of spawn, before reading the pack.** The pack is read at
  `transcribe` and at `stream_start`; the daemon bounds those separately.
- **The sidecar downloads nothing and opens no socket.** The pack arrives as a
  folder the daemon installed and checked.
- **One request in flight at a time** (one recording, or one stream). An
  unknown `op`, or one that does not fit what is in flight, is `error`
  `bad_request` (never silent), and ends what was in flight. That error carries
  the `id` of what was in flight, so the daemon reads it as that request's end;
  with nothing in flight it carries the line's own `id` (empty when it has
  none). A crash is a non-zero exit; the daemon reads the exit status.
- **No ffmpeg:** containers decode in-process. Android and Telegram voice notes
  are Ogg/Opus, and MP4/M4A video notes must decode too.
- Exit 0 on `shutdown` or stdin EOF.

## Fixtures

`fixtures/*.json` are the exact bytes for `hello`, `result`, `stream_started`,
`segment`, `stream_done`, `pong` and `error`. The sidecar's codec test asserts
each round-trips through its own serializer to the same bytes, so a field
rename or type change here breaks CI before it ships.
