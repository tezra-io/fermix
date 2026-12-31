# Observability: logs, traces, trace export

## Where to look

| Question | Mac app | Linux and standalone |
|---|---|---|
| Why no reply, or a crash | sidebar **Logs** (**Search**, **Level**, **Pause**, **Copy visible**, **Export…**, **Load older**) | `fermix logs -f` (`-n LINES`, default 100) |
| The service will not start | the app's start-up screen (`macos_app` reference) | `journalctl --user -u fermix` (`journalctl -u fermix` for a `--system` unit): a failure before the log opens is only there |
| Is it healthy | **Doctor**; **Run network checks** probes providers and channels | `fermix doctor`; `--full` adds the network checks |
| What the agent or a tool did | trace files | trace files |
| A bug report | **Doctor** > **Export support bundle** (menu: **Export Support Bundle…**) | `fermix diagnostics export --offline --json > fermix-diagnostics.json` |

On an app-managed Mac the bundled `fermix logs` returns one bounded page and refuses `-f`. The support bundle holds engine identity, Doctor results and up to 500 re-scrubbed log lines, never messages, transcripts, databases, traces, audio or browser data; it is built locally and never uploaded.

## Logs

`~/.fermix/logs/fermix.log` (`FERMIX_LOG_FILE` moves it), rotated at 10 MB, 5 files. All log output, file and console, crash reports included, passes a redaction formatter: credential-shaped tokens (OpenAI and Anthropic `sk-…`, GitHub, Slack, SpaceXAI, Google, Telegram bot tokens, AWS key ids, bearer headers, JWTs such as OAuth access tokens) and whole PEM, OpenSSH and PGP private-key blocks become `[REDACTED:<vendor>]`. A marker means the redactor caught a secret, not that data was lost.

## Trace files

- `~/.fermix/traces/<date>/<type>.jsonl` (`FERMIX_TRACE_DIR` moves them). Folders are named by the **UTC** date: "today" is `$(date -u +%F)`, and in the evening in the Americas the local date names the wrong folder. Fermix keeps 14 days of them and at most 1 GiB: when it starts and every hour it removes whole day folders, oldest first, never today's; a folder not named as a date, or holding anything but `.jsonl` files, is left alone. Keys are hidden before a row is written: a credential-shaped token as in the logs, and a value beside a name such as `api_key`, `password` or `SOME_VARIABLE=`, become `[REDACTED:<kind>]`. A secret with no such shape or name is written as it is.
- On an Always On server Fermix keeps the bodies of its traces about a day (through the previous UTC day). A server here is the Linux package running, as the primary, a home that moved or was restored onto it, on a machine with no Fermix app. There a record that carries a body (`input`, `output`, `task_summary`, `query`, `content`, `context` or `command`: the prompt, the reply, a tool's arguments and result, a delegated task's words, a shell command's text) is written twice: without them to `<type>.jsonl`, and whole to `<type>.bodies.jsonl`. Each pass removes the bodies files of every day before yesterday (UTC), and the records, with their times, models, tokens, statuses, errors and ids, stay 14 days. A prompt or a reply on a server is in today's or yesterday's `<type>.bodies.jsonl`, tied to its record by the same `ts`. Everywhere else every record is written whole and kept 14 days.
- **Keep every trace** turns those bounds off, bodies included: the switch under Settings > Memory > Traces in the Mac and Linux apps, `fermix settings set traces trace_retention_keep_all=true` on an install with no app, or `[fermix_core.trace_retention] keep_all = true` in `config.toml`. It is off by default. While it is on Fermix removes no day folder and no bodies file, so the traces grow until the owner deletes day folders themselves; once it is off again the next hourly pass removes what the bounds no longer keep. It needs no restart either way: every pass reads it.
- On a full disk a trace entry Fermix cannot write is dropped, and the engine keeps running. The log says so once (`Trace cannot write <file>: no space left on device`), and once more when space returns (`Trace writes again in <dir> after dropping N entries`): a gap in a trace file between such a pair is the full disk, not a missing run.
- Types written: `llm_call`, `tool_exec`, `agent_event`, `channel_msg`, `sandbox_event`. Nothing writes `error.jsonl`. Failures are `status: "error"` rows in `llm_call` (with `error_kind`, `error_code`, `error_status`, `error`), `success: false` rows in `tool_exec`, `event: "turn_error"` or `"job_run_error"` in `agent_event`, and the log.
- A trace file is not a run: bucket rows by run window before counting error kinds. There is no `fermix traces` verb.

| Run | `session_id` |
|---|---|
| main turn | `main-<n>` |
| sub-agent | 32 hex characters, linked to its parent by `parent_session` events |
| scheduled job | `cron_<job>_<ts>` |
| Auto Heal's look at a failed job | `heal_<job_id>_<ts>_<hex>`, with the failed run as `parent_session` |
| coding run | `harness_<run_id>`, linked to the turn that started it by `origin_session_id` |
| Code turn | `harness_code_<turn_id>` |
| open-loop check-in | `open_loop_<loop_id>_<touch>` |
| memory review | `memory_review:<agent>:<channel>:<chat>:<thread>:<max_message_id>` |
| Realtime voice call | `session:<n>` |
| GPT-Live call | `voice_live:<n>`; each delegated task is its own run with the call as `parent_session` |
| computer-use session | `cua_<id>` |
| a request from the home's server, on the computer that runs it | `inv_<id>`, on that computer's own trace, with the server turn that asked as `parent_session` |
| meeting | `meeting_<id>_<ts>` |

## Content capture

- On by default. Traces sit under the `0700` Fermix home, so bodies stay on the machine unless the trace exporter sends them to a remote Opik or Arize Phoenix, or `FERMIX_TRACE_DIR` moves them. On an Always On server that machine's disk is one its hosting provider can technically read, so the bodies stay about a day (through the previous UTC day) there unless Keep every trace is on (above).
- Capture on: input and output bodies are attached whole (no truncation), and a failed browser action carries the page's recent console and JS-exception buffer, so the trace is the one place to debug. Capture off: bounded, body-free rows.
- `FERMIX_TRACE_CONTENT=0` in the daemon's environment is the one switch; `FERMIX_OPIK_ENABLED` and `FERMIX_ARIZE_PHOENIX_ENABLED` control the exporter only. The Mac app has no setting for any of them.
- Adapters record the cache split their vendor reports; Opik gets `cached_input_tokens` and `cache_creation_input_tokens` beside a blended `prompt_tokens` (Arize Phoenix: `llm.token_count.prompt_details.cache_read` and `cache_write` beside `llm.token_count.prompt`), and a count the vendor did not report is dropped rather than written as zero.
- Reminders: `[:fermix, :reminder, :lifecycle]` phases `materialized`, `claimed`, `delivered`, `retry_scheduled`, `failed`, `expired`, `superseded`, `cancelled`, `event_completed` and `scheduler_error`, each a point event with no session: a reminder runs no model.
- Open loops: a check-in run (`open_loop_<loop_id>_<touch>`) has `open_loop_checkin_start`, `open_loop_checkin_complete` and `open_loop_checkin_error` bookends with outcome `spoke`, `silent`, `closed`, `empty` or `delivery_failed`, or status `timeout` or `error`; `open_loop_skipped` (reason `disabled`, `budget`, `active_hours`, `no_target`, `max_children` or `closed_meanwhile`; no session) and `open_loop_settled` (from and to state, answer, and by `main_agent`, `checkin` or `scheduler`) are point events, as are `open_loop_fault` (a scheduler step that failed: stage `scan`, `claim`, `release`, `timer`, `start_checkin` or `sweep`, the loop when there is one, and an error class; no session) and `open_loop_reaction` (a follow-up's outcome was recorded: the loop, rung 1 raised in conversation or 2 sent by message, outcome `replied` with `reply_after_ms` or `no_reply`, and the observing turn's session when there is one; never the text of the follow-up or the reply). A refused `open_loop_note`, `open_loop_update`, `open_loop_list` or `open_loop_respond` call is a `success: false` `tool_exec` row with `error_code`, the refusal's tag, and `error_summary`, the sentence the agent received.
- Scheduled jobs: a failed run's `job_run_error` row says what became of it, `retry_disposition` (`none`, `retry` or `exhausted`, with `retry_attempts` and `retry_at`) and `heal` with `heal_id`; a quiet retry is an ordinary run whose bookends carry `trigger: "retry"`. Every step of a heal is a `job_heal` row keyed by `heal_id` (`phase` `opened`, `joined`, `verdict`, `decided`, `rerun`, `delivered`, `delivery_failed`, `answered` or `closed` with its `outcome`), and Fermix's look at the failure has `job_heal_run_start`, `_complete` and `_error` bookends. Each step, the look's start (with its whole session id) and its end included, is also one line in the engine log, `Job heal <heal_id>: ...`: a warning when something went wrong (a watched run that did not work either, a send that failed on an attempt that was not its last, a heal closed still failing, a look that ran out of time), info otherwise. Those lines hold only ids and Fermix's own words (job, run, failure kind, subject, decision, outcome, platform), never the failure's words or the look's note. A step already logged where it happens keeps that one line instead, and those lines quote an error or a check's refusal, which can hold a provider's or a chat app's words: a warning for a refused decision, a dead letter, a message never sent, a look that failed and a rerun refused or unanswered, info for a rerun that found the job already running. A failed run is one line too, `Scheduled job <job_id> run <run_id> failed (<kind>); ...`: its quiet retry and when it runs, its quiet retries used up (a warning), the owner not told because a heal for the same failure closed lately, or no heal opened for a job the owner did not set up; an ok run whose tool never worked and was kept quiet says `ended ok without working`. A failure a heal opened, joined or concluded is said by the heal's line, except quiet retries used up, which the run's line says before the heal's.
- Code writes `code_notice`, `code_message`, `code_recap`, `code_terminal_switch` and `code_terminal_request` rows to `agent_event`; they belong to no session.
- Mobile pairing and push write `channel_pair` and `channel_push` rows to `agent_event` (counts, duration, channel and status only).

## Trace export: Opik and Arize Phoenix

Each turn and run is reassembled once into one trace, which goes to every destination that is switched on. Each destination has its own switch (`1`/`true`/`yes`) and is off unless it reaches the daemon:

- **Opik**: `FERMIX_OPIK_ENABLED`; `FERMIX_OPIK_BASE_URL` and `FERMIX_OPIK_PROJECT` pick the target, and `FERMIX_OPIK_API_KEY` and `FERMIX_OPIK_WORKSPACE` serve Opik Cloud or any authenticated Opik.
- **Arize Phoenix**: `FERMIX_ARIZE_PHOENIX_ENABLED`; `FERMIX_ARIZE_PHOENIX_BASE_URL` (default `http://localhost:6006`) and `FERMIX_ARIZE_PHOENIX_PROJECT` (default the exporter's project, `fermix`; a name with `/`, `?` or `#` stops the engine at start) pick the target. The trace becomes Phoenix spans: a root span for the turn, with `session.id` from the conversation, and one span per call.
- **Both**: every trace goes to both, independently. Each destination has its own queue; one that is down or slow drops only its own traces, with a log line naming it, and never sends them to the other.

A shell export never reaches a service.

1. **Foreground run** (`fermix run`): set the variables in the shell that starts the daemon.
2. **Standalone service**: export them, then `fermix service install`, which snapshots `FERMIX_OPIK_ENABLED`, `FERMIX_OPIK_BASE_URL`, `FERMIX_OPIK_PROJECT`, `FERMIX_ARIZE_PHOENIX_ENABLED`, `FERMIX_ARIZE_PHOENIX_BASE_URL`, `FERMIX_ARIZE_PHOENIX_PROJECT` and `FERMIX_TRACE_CONTENT` (plus the `FERMIX_HOME` baseline) into the unit; reinstall after changing them. The API key and workspace are never written to a unit.
3. **Linux package**: put them in `~/.config/fermix/env`, then `fermix restart`.
4. **Mac app**: not available; the exporter stays off.

- `fermix doctor`'s `trace export` row asks the daemon whether the exporter is off, enabled but not bundled, or ready, with each destination's endpoint and project.
- A Realtime call reassembles into one trace: its lifecycle events (`[:fermix, :realtime, :call_start|session_created|session_updated|provider_error|reconnect|call_stop]`, written to `agent_event`), the model turn and its tool calls share one `session_id`. On GPT-Live (`[:fermix, :voice_live, …]` events) each delegated task is a child run of the call.
- Uploads to either destination retry a transient failure twice (500 ms, 1 s) with the same ids (Phoenix answers a re-sent trace as duplicates, which counts as delivered); a permanent or exhausted failure is a logged error. A turn can succeed while its upload failed, so read the daemon log before widening trace filters. Restart after any exporter change.

## What a restart or crash loses

| What | After a restart |
|---|---|
| Conversation history | kept, and brought back whole: the first read after a restart loads every message since the conversation's last compaction, with that compaction's summary. Each message is written to SQLite right after it is taken, in order. One still waiting to be written survives a crash of the conversation store, and a restart of the database process, which it waits for and is then written, one taken while that process restarts included (if the database is still away after a minute, it is logged as a failed write); it is lost when the engine stops or the history writer itself crashes. A write that fails for good leaves the conversation at once, which then reads what SQLite holds, so a `/new` that could not be saved is visibly undone |
| A running turn, `/background` work | ended |
| A parked access-sensitive command | forgotten; the owner is asked again |
| A pending `/confirm` token | lost (held in memory); ask again |
| An in-flight scheduled run | marked `reaped: no live runner (daemon or scheduler restart, or a memory store that answered too late)` |
| An active meeting | marked failed, `daemon_restarted`; not rejoined |
| A local coding run | finalized `interrupted`, with resume guidance in its delivery |
| A mobile or companion request accepted but unfinished | runs again at the next start |
