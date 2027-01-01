# Harness vendor-stream fixtures

Recorded JSONL streams from the two coding-harness vendor CLIs, used by
`FermixCore.Harness.EventStreamTest` to pin line-reassembly, framing, and the
terminal-outcome matrix against real vendor output.

## Files

| Fixture | Vendor stream | Process exit |
|---------|---------------|--------------|
| `codex_exec_success.jsonl`  | `codex exec --json`             | 0 |
| `codex_exec_failure.jsonl`  | `codex exec --json` (bad model) | 1 |
| `claude_stream_success.jsonl` | `claude --output-format stream-json` | 0 |
| `claude_stream_failure.jsonl` | `claude --output-format stream-json` (bad model) | 1 |
| `codex_0_166_0_not_signed_in.jsonl` | `codex exec --json` (no sign-in at all) | 1 |
| `codex_0_166_0_refresh_failed.jsonl` | `codex exec --json` (a sign-in it could not refresh) | 1 |
| `claude_2_1_353_not_logged_in.jsonl` | `claude -p --output-format stream-json --verbose` (no sign-in at all) | 1 |
| `claude_2_1_353_login_expired.jsonl` | `claude -p --output-format stream-json --verbose` (an expired sign-in it could not refresh) | 1 |
| `claude_2_1_353_interactive_refused.jsonl` | Code's interactive `claude` (`ClaudeHost`'s arguments, stream-json in and out), an unexpired sign-in the API refused | 1 |
| `claude_2_1_353_initialize_models.json` | the `models` array, as captured, of the `initialize` answer of Code's interactive `claude` in a clean environment: five aliases, then nine pinned ids with `overflow: true` | not recorded |
| `claude_2_1_353_transcript_login_expired.jsonl` | the row Code's interactive `claude` saved in its session transcript for an expired sign-in it could not refresh (one line) | 1 |
| `claude_2_1_358_get_usage.json` | what Code's interactive `claude` answers to the control request `get_usage` with `skip_behaviors: true` | not recorded |
| `codex_0_180_0_rate_limits.json` | what `codex app-server` answers to `account/rateLimits/read` | not recorded |
| `claude_2_1_358_rate_limit_event.json` | what Code's interactive `claude` says unasked in every turn of what it counted against | not recorded |
| `codex_0_180_0_rate_limits_updated.json` | what `codex app-server` says unasked as those numbers change: `account/rateLimits/updated` | not recorded |
| `antigravity_1_6_7_usage.json` | what `agy usage --json` prints | not recorded |

## Recorded from

- **codex-cli 0.144.4**
- **claude 2.1.215**
- **codex-cli 0.166.0** for the `codex_0_166_0_*` sign-in fixtures (M98 D10), in
  a throwaway `CODEX_HOME` with invented values: one with no `auth.json`, one
  with invented, expired ChatGPT tokens. The file name carries the CLI version
  because a new version's stream gets fixtures of its own.
- **claude 2.1.353** for the `claude_2_1_353_*` sign-in fixtures, on a throwaway
  Ubuntu 24.04 VM, each case under `env -i` with a throwaway `HOME` and
  `CLAUDE_CONFIG_DIR`: one with no credential file, one with an invented, expired
  OAuth credential, and one with an invented, unexpired credential the API refused.
  The one-shot runs used `ClaudeHeadless`'s arguments; the interactive one used
  `ClaudeHost`'s, with `--session-id`, an `initialize` request and then one user
  frame on stdin. No model call was reached. stderr was empty in every case.

## Re-record commands

Run each CLI from a throwaway scratch directory, capturing stdout as JSONL (the
harness merges stderr into the same byte stream; the recordings capture stdout
only, which is where the JSONL lines live). Success uses the default model; the
failure fixtures were produced by requesting a non-existent model so the CLI
emits a real error/terminal sequence and exits non-zero.

```sh
# codex (JSON experimental line stream)
codex exec --json -C "$SCRATCH" 'reply with the single word ok' > codex_exec_success.jsonl
codex exec --json -C "$SCRATCH" -m nonexistent-model-xyz 'hi' > codex_exec_failure.jsonl

# claude (streaming JSON)
claude -p 'reply with the single word ok' --output-format stream-json --verbose \
  > claude_stream_success.jsonl
claude -p 'hi' --model nonexistent-model-xyz --output-format stream-json --verbose \
  > claude_stream_failure.jsonl
```

The sign-in fixtures were made the same way, in an empty scratch folder:

```sh
CODEX_HOME="$EMPTY_CODEX_HOME" codex exec --json -C "$SCRATCH" 'hi' \
  > codex_0_166_0_not_signed_in.jsonl
CODEX_HOME="$EXPIRED_CODEX_HOME" codex exec --json -C "$SCRATCH" 'hi' \
  > codex_0_166_0_refresh_failed.jsonl
```

The Claude Code sign-in fixtures, from inside the VM (`$PROMPT` is "Reply with
the word ready."):

```sh
env -i HOME="$H" PATH=/usr/bin:/bin USER=admin LANG=C.UTF-8 CLAUDE_CONFIG_DIR="$C" \
  DISABLE_AUTOUPDATER=1 claude -p --output-format stream-json --verbose -- "$PROMPT" \
  > claude_2_1_353_not_logged_in.jsonl   # and _login_expired with the expired file in $C
{ printf '%s\n' '{"type":"control_request","request_id":"req-1","request":{"subtype":"initialize"}}'
  sleep 3; printf '%s\n' "$USER_FRAME"; sleep 30; } |
  env -i ... claude -p --verbose --input-format stream-json --output-format stream-json \
    --include-partial-messages --permission-prompt-tool stdio --permission-prompts host \
    --session-id "$SID" > claude_2_1_353_interactive_refused.jsonl
```

## Sanitization

Structure and keys are byte-faithful. The only edit replaces the recording
operator's macOS username with `operator` everywhere (covers both the `/Users/...`
paths and the dash-encoded project-directory form). No account ids, emails, or org
ids appear in the raw recordings; ephemeral thread/session UUIDs are kept as-is.
The `claude_2_1_353_*` streams needed no edit and are byte-faithful: the VM's
throwaway paths name no person, the credentials were invented and never appear
in the output, and no account, email or organization is in them. The saved
transcript row keeps every key and value Claude Code wrote except its ids,
timestamp and working folder, which are invented.
The three answers on what is left of a plan (`*_get_usage.json`, `*_rate_limits.json`
and `*_usage.json`) are no recordings: they have the keys, types and nesting of a real
answer of that version, and every name, share, amount and time in them is invented.
Claude Code's leaves out keys that had no value in the real one and that nothing reads.
Codex's has invented members in the owner's own limit and in the reset credits, which were
empty there, so that a test sees if a reader lets one through.
The two notes are no recordings either, and every value in them is invented. Claude Code's
has the keys, types and nesting of a real one. Codex's was never seen from a real turn: it is
made from the schema that the app server of that version writes of itself, so it proves only
that the schema is read.

## Protocol facts these recordings establish (asserted by the tests)

- **A codex SUCCESS stream contains `item.completed` items whose `item.type` is
  `"error"`** (e.g. the skills-budget warning). An error *item* is not a failed
  *run* — the exit code plus the `turn.completed` event decide the outcome.
- **codex failure** emits a top-level `{"type":"error", ...}` event, then
  `turn.failed`, then exits 1.
- **claude's `result` event is NOT reliably the last line** — operator hook events
  (`hook_response`) can trail it. Terminal detection must be position-independent:
  any `type=result` event marks the terminal as seen.
- **claude `result` can carry `subtype: "success"` together with `is_error: true`**
  (invalid-model run). `subtype` is unreliable; the process exit code stays
  authoritative for the outcome.
- **codex with no sign-in** calls the API with no credential and retries (each
  retry a top-level `error` event), then ends on `turn.failed` with the API's
  `401 Unauthorized: Missing bearer or basic authentication in header`; it
  never prints "Not logged in" (that is `codex login status`'s wording).
- **codex with a sign-in it cannot refresh** ends on an `error` event and a
  `turn.failed` carrying the same sentence, "… Please log out and sign in
  again." Neither carries a structured failure, so these words are the one
  source `CodexExec` types the run from: both end `signed_out`, with Codex's
  words as the result.
- **claude that cannot sign in** says so in two structured places and never by
  an HTTP status: a synthetic `assistant` event (`message.model` `<synthetic>`,
  `is_api_error_message: true`) tagged `error: "authentication_failed"` whose
  content is the words, then a `result` with `subtype: "success"`,
  `is_error: true`, `terminal_reason: "api_error"`, the same words as `result`
  and `api_error_status: null` (the key is present). The words differ by state
  ("Not logged in · Please run /login"; "Failed to authenticate: OAuth session
  expired and could not be refreshed" for both an expired and a refused sign-in);
  the tag does not. It exits 1.
- **claude's interactive session reaches its `result` signed out**: it answers
  `initialize`, sends `system/init` and `system/status` `requesting`, and, for
  a sign-in the API refused, one `system/api_retry` with `error_status: 401` and
  the same tag before the tagged message. The 401 is not on the `result`, so the
  tag is the only signal. `command_lifecycle` frames (`queued`, `started`,
  `cancelled`) come around the turn.
- **claude streams include the operator's hook events** (`system/hook_started`,
  `hook_response`, `hook_progress`) and other unknown types (`rate_limit_event`) —
  realistic noise the vendor-agnostic parser passes through as events untouched.
