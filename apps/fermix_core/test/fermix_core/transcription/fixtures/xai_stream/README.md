# xAI streaming STT fixtures — provenance

Every field name and value spelling in these files comes from xAI's streaming
speech-to-text reference, retrieved 2026-08-17:

- https://docs.x.ai/developers/model-capabilities/audio/speech-to-text
- https://docs.x.ai/developers/rest-api-reference/inference/voice

What the docs pin, and what the codec therefore encodes:

- connection is configured by query parameters only, no setup message:
  `encoding=pcm` (signed 16-bit little-endian), `sample_rate`, `channels`,
  `interim_results`
- the WebSocket upgrade authenticates with `Authorization: Bearer <key>`
- server events are `transcript.created` (ready — wait for it before sending
  audio), `transcript.partial` (`text`, `words`, `is_final`, `speech_final`,
  `start`, `duration`), `transcript.done` (`text`, `duration`) and `error`
  (`message`)
- the client's end-of-audio control frame is `{"type":"audio.done"}`

`capture_final.jsonl` and `capture_live.jsonl` are real, one server event a
line, byte for byte: 21 seconds of a synthetic voice saying one word, a long
sentence and a second one, streamed to `wss://api.x.ai/v1/stt` on 2026-12-24
without and with `interim_results`. They show what the reference leaves open:

- the event with `speech_final` repeats every `is_final` event of its utterance,
  whole. So does the one for a single word;
- a pause of a second did not end an utterance, one of two and a half did;
- an interim event starts after the last locked words;
- an event can open with the punctuation that ends the words before it, an
  interim one after a settled utterance (`". When the server"`) and, in another
  recording of that day, a final one too (`", Coffee, Purple"`). The whole
  utterance has it in its place.
