# Transcription (speech to text)

Inbound audio is transcribed before the agent sees it on every media channel: Telegram (voice notes, audio files, round video notes), WhatsApp, Slack, Discord, Signal, iMessage, the phone and `fermix ask --attach`. A file is audio by its bytes, so an audio file sent as a document is transcribed too. A voice note with a caption delivers both, the caption first, then the transcript under `[voice note transcript]`. A forwarded voice note's transcript (Telegram and WhatsApp mark forwards) always arrives under `[forwarded voice note transcript]`, caption or not. A video's sound is transcribed too, beside its pictures, under `[video sound: <name>]`; when it holds no speech or cannot be transcribed, the attachment list says so and the message still runs, so the replies below are for voice notes and audio only (detail: `images`). The meeting notetaker uses the same backends.

## Choosing a backend

- **Mac app**: Settings > Voice, section **Voice notes**: **Transcribe with**, **Model**, and the backend's key row. **Speech language** is under **Dictation**.
- **Linux and dev installs**: browser setup's **Voice notes** tab, or `fermix setup --transcription-backend`, `--transcription-model`, `--transcription-api-key` (stored under the selected backend's key).
- Config: `[fermix_core.transcription]` `backend`, `model` (one shared key, reset to the new backend's default on a switch), `max_file_mb`, per-backend keys (in the keychain). An unknown backend or a non-positive `max_file_mb` fails config load.
- `fermix doctor`'s `transcription` row reports the backend and whether what it needs resolves, without transcribing anything.

| Backend | Models | Key |
|---|---|---|
| `openai` (default) | `gpt-4o-mini-transcribe` (default), `gpt-transcribe`, `gpt-4o-transcribe`, `whisper-1` | `openai_api_key` overrides the chat provider's OpenAI key, else reuses it |
| `xai` (SpaceXAI) | none to pick | `xai_api_key` overrides the chat key, else reuses it; an API key is required, because a Grok subscription sign-in does not work for speech to text |
| `deepgram` | `nova-3` (default), `nova-2` | `deepgram_api_key`, required |
| `local` (**On your computer**) | the pack of the **Speech language** | none |

## Speech on your computer (`local`)

- It runs Telegram's TinyASR through the `fermix-stt` helper, over the pack of the Speech language, on the machine that runs Fermix (on an Always On server, the server): no sound leaves that machine. It needs the helper and the pack, and names the missing half rather than falling back to a hosted backend.
- **Offered as On your computer** in **Transcribe with**, **Dictate with** and the notetaker's choice, wherever this machine has a build. Nothing of it ships inside Fermix: choosing it starts the download of the helper and the pack in the background, each checked against a checksum this build pins; the install reports its bytes as it goes. Boot never downloads, and writing `backend = "local"` by hand installs nothing: every call fails naming the missing half until it is installed, and Voice settings say under the row that it is not installed yet.
- When the install finishes on a home that never chose where it dictates, dictation is set to it; a provider someone chose is kept.
- **Speech language** (Settings > Voice, section **Dictation**; browser setup has no field for it; config `[fermix_core.transcription] speech_language`, English when unset): the one language it hears, for dictation, voice notes and meetings alike, from 81. A pack covers several languages. Changing it reports speech on your computer not installed until that language's pack is installed, and an install removes every other pack. An unknown code fails config load.
- The helper gets an empty environment and no network. On macOS it runs inside a deny-by-default sandbox profile that lets it read only its pack; on Linux it locks itself the same way (Landlock and seccomp) and refuses to start on a kernel without Landlock (older than 5.13, or with it turned off).
- Builds exist for Apple Silicon macOS, Linux x86_64 and Linux arm64; on any other machine (an Intel Mac) it is not offered. The install starts it once before it sets dictation to it, so where it cannot start (an older Linux C library, or a kernel without Landlock) the install fails with the reason and dictation stays as it was. A configuration that already names it there shows it disabled with the reason, `fermix doctor` says it is not available, and a voice note gets a reply to choose another backend.

## Live streams

A voice note is one round trip. A meeting is a live stream of 16 kHz mono s16le PCM: `deepgram`, `xai` and `local` stream natively (lower latency, word timings), and `openai` is driven in short spoken chunks, so every backend can feed a live listener. Each transcription is a traced provider call (`purpose: :transcription`, no token cost).

## Live dictation

An app that offers it writes into its message box while the owner speaks; nothing is sent until they send the message, and nothing is stored. It uses the provider chosen in **Dictate with** (Settings > Voice, section **Dictation**, right after **Voice notes**; browser setup's **Voice notes** tab; `fermix setup --dictation-backend`, `--dictation-api-key`; config `[fermix_core.transcription] dictation_backend`): `openai` through `gpt-live-transcribe` whatever **Model** says, `xai`, `deepgram`, or `local`, which dictates on the machine that runs Fermix in the Speech language. Unset, which the row shows as **Same as voice notes**, it uses the backend above. The recorded clip Code takes on Linux and on a phone goes to the same provider. A key row shows there only for a provider voice notes does not use. There is no model to pick: a provider of its own dictates with that provider's default. No agent tool starts it. One dictation runs per app connection, ten minutes at most, and it ends after 15 seconds with no sound arriving. The words and the sound are in no log or trace.

**A connection to OpenAI stays open while the app is in front.** So that the first words come at once, an app that asks for it has Fermix connect to OpenAI before anyone clicks, when dictation uses `openai`, and keep that connection open while the app is the one in front. No sound is taken from the microphone and none is sent before the click: until then OpenAI is told only which model and sound format the connection is for, and is asked every 15 seconds whether it is still there. It closes within five minutes of the app leaving the front, sooner when the app says so or quits, and is replaced after 45 minutes. A changed key, address or provider is never dictated to over the old one. Nothing of it is in a trace, since nothing was dictated; when it cannot be made, one log line says why (`dictation's early connection failed`), the next failures on that app connection say nothing until it works again, which is a line too, or somebody dictates, and dictation connects at the click as it otherwise would. There is no setting for it. `xai` and `deepgram` are connected to only at the click.

| The app says | Fix |
|---|---|
| Dictation uses a provider that has no key yet | add that provider's key under **Dictation**, or under **Voice notes** when dictation follows it, or choose another in **Dictate with**; when one already has a key the sentence names it, and Fermix never switches by itself |
| Dictation's speech is still being installed | wait until Voice settings shows speech on your computer installed, then try again |
| Dictation's speech has no build for the computer Fermix runs on | choose a provider in **Dictate with** |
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
| Speech on your computer chosen, its helper or the Speech language's pack not installed | "…selected but not installed yet. Install it in Fermix's Voice settings." | install it there, or choose a hosted backend in **Transcribe with** |
| No on-device build for this machine | choose another backend | **Transcribe with** |
| No speech in the recording | "I couldn't hear any speech in your voice note — check your microphone…" | check the microphone and record again |
| Provider error | "transcription failed. Please try again." | try again; check the key |

The replies name `fermix setup`; translate them for a Mac app user.
