# Transcription (speech to text)

Inbound audio is transcribed before the agent sees it on every media channel: Telegram (voice notes, audio files, round video notes), WhatsApp, Slack, Discord, Signal, iMessage, the phone and `fermix ask --attach`. A file is audio by its bytes, so an audio file sent as a document is transcribed too. A voice note with a caption delivers both, the caption first, then the transcript under `[voice note transcript]`. A forwarded voice note's transcript (Telegram and WhatsApp mark forwards) always arrives under `[forwarded voice note transcript]`, caption or not. A video's sound is transcribed too, beside its pictures, under `[video sound: <name>]`; when it holds no speech or cannot be transcribed, the attachment list says so and the message still runs, so the replies below are for voice notes and audio only (detail: `images`). The meeting notetaker uses the same backends.

## Choosing a backend

- **Mac app**: Settings > Voice, section **Voice notes**: **Transcribe with**, **Model**, and the backend's key row.
- **Linux and dev installs**: browser setup's **Voice notes** tab, or `fermix setup --transcription-backend`, `--transcription-model`, `--transcription-api-key` (stored under the selected backend's key).
- Config: `[fermix_core.transcription]` `backend`, `model` (one shared key, reset to the new backend's default on a switch), `max_file_mb`, per-backend keys (in the keychain). An unknown backend or a non-positive `max_file_mb` fails config load.
- `fermix doctor`'s `transcription` row reports the backend and whether what it needs resolves, without transcribing anything.

| Backend | Models | Key |
|---|---|---|
| `openai` (default) | `gpt-4o-mini-transcribe` (default), `gpt-transcribe`, `gpt-4o-transcribe`, `whisper-1` | `openai_api_key` overrides the chat provider's OpenAI key, else reuses it |
| `xai` (SpaceXAI) | none to pick | `xai_api_key` overrides the chat key, else reuses it; an API key is required, because a Grok subscription sign-in does not work for speech to text |
| `deepgram` | `nova-3` (default), `nova-2` | `deepgram_api_key`, required |
| `local` (on-device) | the installed speech model | none |

## The on-device `local` backend

- It runs a `fermix-stt` helper over a locally installed model: audio never leaves the machine. It needs both the helper and the model, and names the missing half rather than falling back to a hosted backend.
- **Setup does not offer it**: no picker lists it (Voice notes, either app, or the notetaker's choice), because its model download has not been walked end to end. A configuration that already names it keeps working and shows it, disabled; the Mac app's install refuses too. `local_offered = true` under `[fermix_core.transcription]` puts the choice back.
- Writing `backend = "local"` by hand installs nothing: every call fails naming the missing half, and boot never downloads. Builds exist for Apple Silicon macOS, Linux x86_64 and Linux arm64; on any other machine (an Intel Mac) it is unavailable, and an older Linux C library can install it but not start it. There, `fermix doctor` says it is not available and a voice note gets a reply to choose another backend.

## Live streams

A voice note is one round trip. A meeting is a live stream of 16 kHz mono s16le PCM: `deepgram`, `xai` and `local` stream natively (lower latency, word timings), and `openai` is driven in short spoken chunks, so every backend can feed a live listener. Each transcription is a traced provider call (`purpose: :transcription`, no token cost).

## Live dictation

An app that offers it writes into its message box while the owner speaks; nothing is sent until they send the message, and nothing is stored. It uses the provider chosen in **Dictate with** (Settings > Voice, section **Dictation**, right after **Voice notes**; browser setup's **Voice notes** tab; `fermix setup --dictation-backend`, `--dictation-api-key`; config `[fermix_core.transcription] dictation_backend`): `openai` through `gpt-live-transcribe` whatever **Model** says, `xai`, or `deepgram`. Unset, which the row shows as **Same as voice notes**, it uses the backend above. `local` cannot dictate live, so with on-device voice notes dictation needs a choice of its own. The recorded clip Code takes on Linux and on a phone goes to the same provider, and there `local` works. A key row shows there only for a provider voice notes does not use. There is no model to pick: a provider of its own dictates with that provider's default. No agent tool starts it. One dictation runs per app connection, ten minutes at most, and it ends after 15 seconds with no sound arriving. The words and the sound are in no log or trace.

**A connection to OpenAI stays open while the app is in front.** So that the first words come at once, an app that asks for it has Fermix connect to OpenAI before anyone clicks, when dictation uses `openai`, and keep that connection open while the app is the one in front. No sound is taken from the microphone and none is sent before the click: until then OpenAI is told only which model and sound format the connection is for, and is asked every 15 seconds whether it is still there. It closes within five minutes of the app leaving the front, sooner when the app says so or quits, and is replaced after 45 minutes. A changed key, address or provider is never dictated to over the old one. Nothing of it is in a trace, since nothing was dictated; when it cannot be made, one log line says why (`dictation's early connection failed`), the next failures on that app connection say nothing until it works again, which is a line too, or somebody dictates, and dictation connects at the click as it otherwise would. There is no setting for it. `xai` and `deepgram` are connected to only at the click.

| The app says | Fix |
|---|---|
| Dictation uses a provider that has no key yet | add that provider's key under **Dictation**, or under **Voice notes** when dictation follows it, or choose another in **Dictate with**; when one already has a key the sentence names it, and Fermix never switches by itself |
| On-device transcription cannot dictate live | choose a provider in **Dictate with** |
| The provider did not accept the API key | replace the key |
| Fermix could not reach the provider, or lost the connection | check the internet connection and try again; the words already written stay |
| Dictation cannot go through the network proxy | add the provider's host to `proxy_bypass` (detail: `config`) |

## When it cannot transcribe

The sender gets a reply and no turn is scheduled:

| Condition | Reply | Fix on a Mac |
|---|---|---|
| No backend configured | "…no transcription backend is configured. Choose one in Fermix's Voice notes settings." | Settings > Voice > **Voice notes** |
| File over `max_file_mb` | the size limit | send a shorter clip |
| Over the 20 MB download limit, or the download failed | names the voice note and why | send a shorter clip, or send it again |
| On-device helper or model missing | "…Install it in Fermix's Voice notes settings." | install it there, or choose a hosted backend in **Transcribe with** |
| No on-device build for this machine | choose another backend | **Transcribe with** |
| No speech in the recording | "I couldn't hear any speech in your voice note — check your microphone…" | check the microphone and record again |
| Provider error | "transcription failed. Please try again." | try again; check the key |

The replies name `fermix setup`; translate them for a Mac app user.
