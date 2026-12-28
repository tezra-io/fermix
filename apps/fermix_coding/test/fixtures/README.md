# Coding driver recordings

Lines a vendor CLI printed, byte for byte, used to pin a driver's reading of
them. `codex_test.exs` feeds each one through `FermixCoding.Codex` as the
worker would, in order.

## Files

| Recording | What Codex had | How the turn ends |
|-----------|----------------|-------------------|
| `codex_0_179_0_app_server_not_signed_in.jsonl` | no `auth.json` | nine `error` notifications with `willRetry: true` (`responseStreamDisconnected`, HTTP 401), then one with `willRetry: false` (`httpConnectionFailed`, HTTP 401), then `turn/completed` `failed` |
| `codex_0_179_0_app_server_refresh_failed.jsonl` | invented ChatGPT tokens, expired | one `error`, `codexErrorInfo: "unauthorized"`, then `turn/completed` `failed` |
| `codex_0_179_0_app_server_refused.jsonl` | invented ChatGPT tokens, unexpired, which the API refused | as refresh failed |

## Recorded from

- **codex-cli 0.179.0** (`codex-aarch64-unknown-linux-musl` from the release),
  as `codex app-server --listen stdio://`, on a throwaway Ubuntu 24.04 VM that
  was deleted afterwards.
- Each case ran under `env -i` with a throwaway `HOME`, `CODEX_HOME` and working
  folder. The client sent `initialize`, `initialized`, `thread/start` (the
  working folder, `approvalPolicy: "on-request"`, `sandbox: "read-only"`) and,
  once the thread existed, `turn/start` with one text input, in the order
  `FermixCoding.Codex` sends them.
- The recordings keep only the lines the server printed: the client's own
  lines and the server's stderr are left out.
- Every id, path, timestamp and request id in them is the throwaway VM's own.
  The credentials were invented for the capture and appear in none of the
  files; no model call was reached.

A new Codex release gets recordings of its own, named for its version.

## Written for a test

`claude_record_calls.jsonl` is no recording. Its lines have the shape of lines in a
Claude Code session's own record, with invented names, IDs, paths, commands, words
and times. `claude_record_calls_test.exs` reads them, one or more for each case, and
`history_test.exs` in `fermix_core` reads the results. Anthropic documents none of
these lines.

The first six rows of the table are as Claude Code 2.1.358 wrote them for a session in
a terminal. Those of the other four were found among one computer's records.

| Lines, by the ID of their call | What happened |
|--------------------------------|---------------|
| `Call…`: the message that makes the call, and `call-started` | a call that was asked about began to run |
| `Edit…`: the message that makes the call, and an `api-request-blob` | an Edit: the call's block has `replace_all`, which Claude Code adds, and what the model sent, in `wireToolInputs` and in the second line, has not |
| `AllowedInTerminal…` | Yes, once, at the terminal's question |
| `AllowedByHook…`, `AllowedByRule…` | a hook allowed it; a rule in the settings did, and nothing was asked |
| `DeniedByHook…` | a hook denied it |
| `DeclinedInTerminal…`: `declined-call`, the result, a line that says the request was interrupted, and an `api-request-blob` | No, or Esc, at the terminal's question: both write the first three, in this order. The last is what was sent to the model next, with the result again and none of its marks |
| `StoppedBeforeRun…`, `StoppedDuringRun…` | the session was stopped, not the question answered (2.1.353 to 2.1.358) |
| `RefusedInFermix…` | No, given in Fermix in a turn it ran, not in a terminal |
| `OnlyBeforeRun…` | seen twice (2.1.354 and 2.1.355, `sdk-cli`), and not known |
| `DeclinedInOlderRecord…` | No, in a terminal, by an older Claude Code (2.1.319 to 2.1.332). Its marks are those the engine's own history tests have |

The lines are not whole, and not all in them was seen:

- The message of `Call…` is cut down. That of `Edit…` has every key.
- Claude Code's sentence in the result of a call that did not run is shortened.
- Of the lines of the last four rows only some marks were looked at:
  `toolDenialKind`, `toolDenialByPerson`, `toolDenialBeforeRun`, `toolCallEnded` and
  `permissionDecision`. The rest of those lines is filled in. Whether a stop has
  `toolDenialBeforeRun` was not noted.
- Of the `api-request-blob` of `Edit…` only the call's block is known, not the keys
  around it.
- The words of `toolUseResult` are the tool's own, and `reasonCode` differs by the
  tool too: allowed by a hook, a Bash call had `bashMiss:no-rule-match`, an Edit and
  a Write `unknown`.

So no reading may depend on more than the marks named here, the calls' IDs and their
inputs.
