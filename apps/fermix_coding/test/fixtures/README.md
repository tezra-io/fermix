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

The rows of the table down to `PlanDenied…` are as Claude Code 2.1.358 wrote them for a
session in a terminal, and the prompts as it did for one and for a run with none. Those of
the other four were found among one computer's records.

| Lines, by the ID of their call | What happened |
|--------------------------------|---------------|
| `Call…`: the message that makes the call, and `call-started` | a call that was asked about began to run |
| `Edit…`: the message that makes the call, and an `api-request-blob` | an Edit: the call's block has `replace_all`, which Claude Code adds, and what the model sent, in `wireToolInputs` and in the second line, has not |
| `AllowedInTerminal…` | Yes, once, at the terminal's question |
| `AllowedByHook…`, `AllowedByRule…` | a hook allowed it; a rule in the settings did, and nothing was asked |
| `ReadAllowedByHook…`: the message that makes the call, and the result | a hook allowed a Read. It has no `call-started`: of a read the record says nothing between these two |
| `ServerToolByHook…`: the message that makes the call, `call-started`, and the result | a hook allowed a tool of a connected server that does not say it only reads |
| `ServerReadByHook…`, `WebFetchByHook…`: the message that makes the call, and the result | a hook allowed a server's tool that says it only reads, and a page to fetch. Like a Read they have no `call-started`, though the server's ran for 14 seconds |
| `DeniedByHook…` | a hook denied it |
| `DeclinedInTerminal…`: `declined-call`, the result, a line that says the request was interrupted, and an `api-request-blob` | No, or Esc, at the terminal's question: both write the first three, in this order. The last is what was sent to the model next, with the result again and none of its marks |
| `StoppedDuringRun…`: the message that makes the call, and the result | a hook allowed a server's tool that says it only reads, and the person pressed Esc as it ran. The result has no `permissionDecision`: that it was stopped as it ran is the only word that it began |
| `QuestionByHook…`: the message that makes the call, and the result | Claude asked the person a question, and a hook answered it. It has no `call-started` |
| `QuestionInTerminal…`, `QuestionDenied…` | the person answered such a question at the terminal; a hook refused one, with words of its own |
| `PlanByHook…`: the message that makes the call, `call-started`, and the result | a hook let a plan begin. The call's block has the plan, and what the model sent, in `wireToolInputs`, has nothing |
| `PlanDenied…` | a hook refused a plan, with words of its own |
| the file's last two lines, of no call: a prompt typed in a terminal, and the prompt of a `claude -p` | each opened a turn. A hook was asked about the calls of both with the same words. Without a word from the hook the second one's call was refused as soon as that was done, and with its Yes it ran |
| `StoppedBeforeRun…` | the session was stopped, not the question answered (2.1.353 to 2.1.358) |
| `RefusedInFermix…` | No, given in Fermix in a turn it ran, not in a terminal |
| `OnlyBeforeRun…` | seen twice (2.1.354 and 2.1.355, `sdk-cli`), and not known |
| `DeclinedInOlderRecord…` | No, in a terminal, by an older Claude Code (2.1.319 to 2.1.332). Its marks are those the engine's own history tests have |

The order of the lines is not the file's here. In Claude Code 2.1.358, on 2026-12-28, in
sessions in a terminal with a hook for `PermissionRequest`:

- The message that makes a call was mostly written only once its question was answered:
  late in 10 of 13 requests that were timed, on time in 3. With a hook that runs before
  each call (`PreToolUse`) it was mostly there about a tenth of a second after the
  request, and was seen to come after the answer with one as well.
- Allowed, by a hook or with Yes at the terminal: `call-started` came first, up to a tenth
  of a second after the answer, then the message, then the result.
- Denied by a hook: the message and the result came together, 0.2 seconds after the answer,
  with no `call-started`.
- A question that a hook answered: the message and the result came together too, 0.12
  seconds after. The call's block has the input that was asked about, without the answers.
- No at the terminal: `declined-call` was seen before the message and after it, and the
  result after both.
- Of two commands in one message the second was asked about once the first was answered.
  Until then the record was seen to have a line of neither, for 40 seconds. `call-started`
  of the first was there before the second request, and its result was seen to come after
  that.
- The `input` of `call-started` equalled, as a value, that of the call's own block in all 21
  that were compared, and the request's `tool_input`: commands, edits, new files, a plan and
  a server's tools.
- A request has a `prompt_id`. The prompt that opened the turn has the same value as
  `promptId` and as `turnPromptId`, and was in the record as the hook ran, looked for by the
  hook itself: at the first request of a new session, at one in a later turn, and at the
  first after `claude --continue`. A result in the turn has it as `promptId` alone, so
  `turnPromptId` tells the line that opened the turn, and a `call-started` has it as
  `promptUuid`. `promptSource` was `typed`, `queued`, `system` or `sdk`.

The lines are not whole, and not all in them was seen:

- The message of `Call…` is cut down. The others have every key.
- Claude Code's sentence in the result of a call that did not run is shortened.
- Of the lines of the last four rows only some marks were looked at:
  `toolDenialKind`, `toolDenialByPerson`, `toolDenialBeforeRun`, `toolCallEnded` and
  `permissionDecision`. The rest of those lines is filled in. Whether a stop before
  the run has `toolDenialBeforeRun` was not noted.
- Of the `api-request-blob` of `Edit…` only the call's block is known, not the keys
  around it.
- `entrypoint` says where Claude Code ran: `cli` in the lines kept from a terminal, a
  helper's too, and `sdk-cli` in those of `claude -p`. Other records had `sdk-py` and
  `claude-desktop`. The prompts, the messages and the results have it, while `call-started`,
  `declined-call` and `api-request-blob` do not.
- The words of `toolUseResult` are the tool's own, and `reasonCode` differs by the
  tool too: allowed by a hook, a Bash call had `bashMiss:no-rule-match`, a Read
  `workingDir`, and an Edit, a Write, a server's tool, a WebFetch, a question and a
  plan `unknown`.
  `mcpCallNotReadOnly` is in the result of a server's tool that does not say it only
  reads.

So no reading may depend on more than the marks named here, the calls' IDs and their
inputs. A terminal's card needs three more, as 2.1.358 has them: `prompt_id` in what the
hook is given, and `promptId` with `entrypoint` in the turn's `user` lines. A Claude Code
without them gets no card, and the engine's log says why: `turn_unnamed`, `turn_not_found`
or `no_terminal`.
