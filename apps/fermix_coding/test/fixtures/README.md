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
