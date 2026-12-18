# Code sessions

Use this reference for direct coding work from compatible Fermix phone and desktop apps. The owner chooses the computer and talks to its installed Codex or Claude Code CLI. Interactive Code bypasses the personal conversation, gateway, memory writeback and chat continuation. Chat, jobs and third-party channels cannot browse the sessions, send instructions, stop a turn or answer a card. For a separate coding job requested in chat, see `skill_view(name: "self-knowledge", file: "coding_harness")`.

## Computers and sign-in

- Each paired app uses its existing authenticated connection. **Continue** on a computer allows the app to see its indexed sessions. Open a restricted session and confirm the folder and computer shown there. This lets your paired apps read history and work with Code sessions in that folder and every folder inside it until you remove access; access to a folder that comes from one around it is removed there. Your CLI’s own permissions still apply. The home's `harness.enabled` master switch must be on. **Allow coding from chat and jobs** and **Share project summaries** are independent and can both stay off.
- With Always On, the phone reaches the home server. The server routes to the selected computer, which needs its own local **This computer → Coding agents** permission. It starts off, including after a move. The server needs a CLI only to run work there. A linked computer must be awake and connected. A lost connection never changes the target. A computer may appear online before it reports its current permissions. Keep the draft, wait for Code to become available there and check the original request before sending anything again.
- Use the saved default where applicable. A ready Always On server can be suggested when the choice is clear. Check the computer and project before sending. A one-time choice leaves the saved preference alone. An offline destination keeps the draft.
- Install the supported CLI on the execution computer and sign in under the OS account running Fermix. A desktop app alone, a key alone or the personal agent's ChatGPT sign-in cannot replace that CLI and its own login. Check the reported account, workspace and billing method. API billing and a subscription are separate.
- Check the agent on the named computer. A missing program, an unverified login, denied access, rate limiting and a spending limit call for different actions. When prompted for host sign-in, use the provider on that computer and then **Check again**. Claude Code sign-in requires that host. Only offer a Codex device flow if the engine explicitly advertises it. Keep any challenge in the initiating app. Never request a credential, password or verification code in chat.
- A known approaching deadline or confirmed sign-out can raise a login alert. Login duration depends on the provider and account. A different account requires confirmation and cannot resume the original account's work. Rechecking a login never sends a failed prompt again.
- An interrupted verification or an unavailable coding worker pauses checks and preserves the existing account. Wait for the computer to recover and check again. A new sign-in cannot repair a worker outage.

## Starting and following work

**New session** opens an editable draft. Only an explicit Send starts work. Dictation sends a finished voice clip to the home's transcription backend and returns editable text privately. The coding CLI receives only the submitted text and any files attached to it.

A message to a session on the home's own computer can carry up to eight files; a linked computer cannot take them yet. Fermix copies each one for the turn and checks it before anything starts. A PNG, JPEG, GIF or WebP reaches the agent as a picture: Codex takes still pictures, and Claude takes pictures of up to 7.5 MB and 8,000 pixels a side, 20 MB in one message. Any other file is named after the message with the path of its copy, which lasts as long as the turn. A refused file starts nothing and the message says which file and why; a file Fermix no longer holds must be attached again. Steering a running turn is text only, and a one-time review takes no files.

The selected computer keeps the session index and turn references. The CLI holds its native history. A session shows its computer, provider, project, last observation and unread results. Code groups related work by repository or by a project chosen by the owner. A project can have several approved destinations. Starting from a project preserves membership. Renaming or regrouping a session leaves the checkout in place.

Fermix observes authorized session directories after first use, including while the apps are closed. A light repair pass checks metadata every fifteen minutes. An unchanged pass runs no CLI. Refresh when observation is delayed. A missing CLI can leave an unavailable entry. Forgetting Fermix metadata leaves the provider's own history intact.

When live coverage is incomplete, refresh before assuming a terminal session is missing. If a folder is too large to list safely, choose a narrower approved folder on that computer. A session whose folder is gone from its computer, or is one Code never opens such as the home folder itself, cannot be approved; Forget removes it from the list. Threads Codex runs for a session by itself, such as its approval reviewer, are not listed as sessions.

Terminal and IDE sessions can be watch-only. A saved ID does not grant control of a running process. Answer where the request originated unless Code presents a live card. Each session shows one state: starting, running, stopping or needing an answer while Fermix runs a turn, open elsewhere while another app holds it, otherwise idle; a turn's outcome shows with its result, not as the state. While a Claude Code session is open in Code, its state follows Claude Code's own list of live sessions, so it frees within seconds of the other app closing it. A Codex session shows open elsewhere only after Codex refused Fermix because another app was writing, and a new message is a try that clears it once Codex accepts. If a terminal owns the session, finish or release it there first. A matched result can verify how an observed turn ended. A file change alone cannot.

Phones show replies and progress. Session details can show settled usage when reported. A desktop can also show the provider's public progress summary and live usage. Raw reasoning stays private. Inspect authorized files, screenshots, diffs and command output on demand. Refresh stale previews. Treat gaps as missing evidence.

## Permissions and review

The worker runs under the engine's OS account and can reach files accessible to that account. A separate BEAM isolates working memory. The CLI enforces its own permissions, independently of the personal agent's sandbox. A project can contain hooks and other executable settings. Choose only a trusted checkout.

- Claude Code can offer Manual, Accept edits, Auto or Plan. Check the reported mode and Bash sandbox state. Automatic approval may yield no card. Codex reports Access, Approvals and Reviewer separately. The available choices depend on the host policy, model and CLI.
- Open the full action and use only the provider's current choices. A persistent rule needs a second confirmation on the same device. Review its scope, destination and removal instructions. If the full action cannot be shown, approval is unavailable.
- A change to startup files such as hooks or MCP server settings can block the next launch on the checkout. Inspect the named files on that computer and accept only the exact changes you trust, or restore the originals. Unreadable or oversized files and out-of-project links need local attention. This review is separate from an agent's tool question.
- Model changes stay within the same provider and thread. Use only the offered models, effort and permission choices. An unknown policy needs a fresh selection. A new choice is pending until the CLI confirms it.
- Approve the saved text spec to start a separate build in the project. The build receives that revision and the new instruction. The design conversation remains separate. Approve a changed spec again.
- Only the owner requests a second opinion. Preview selected evidence for a one-time review by another eligible model or provider. Findings and helper threads stay under the original session. Forward only findings the owner selects with a new instruction. Review is unavailable when the required isolation cannot be verified.

## Long-running turns and results

Closing an app leaves an accepted turn running. There is no Fermix wall-clock limit for interactive work. Native provider retries leave it in progress. A question can wait for the owner. Check the original receipt on the selected computer if Send loses its reply. Never send a duplicate to recover it.

The home keeps an inbox for each computer. An alert can report a live decision, a login problem or the result of a turn or review. A compatible phone can receive an encrypted generic alert when there is no live display receipt within five seconds. Push can be delayed, repeated or dropped. Reopen Code to catch up. Reading a result clears that revision across devices. A display receipt neither answers a question nor marks the result read. **Notify when finished** on an external turn requires verifiable native evidence and grants no control.

Stop applies to the named turn. When a linked computer is offline, the home holds the request until the original computer and revision can be checked. Wait for confirmation. A stop, crash or failed turn can leave partial edits. An uncertain writer keeps its checkout reserved until the process is known to have ended. Review the actual changes before giving a fresh instruction.

**Restart when finished** pauses new local launches while existing work drains. Answer or stop a waiting task, or cancel the restart. **Restart now** can interrupt local tools. Restarting only the personal agent leaves Code running.

Capacity is per execution computer, one Code slot per full 2 GiB of total memory with at least one when known. A lower Linux service or container memory limit counts. Free memory does not set the limit. Waiting work keeps its slot and checkout. Lists, saved sessions and external watches consume no slots. Chat and scheduled jobs have a separate limit. Both paths share checkout reservations.

## Optional project context

**Share project summaries** (`code_briefs`) requires durable memory, selected projects and an approved summarizer and personal model route. It works independently of delegation. New projects remain private. Only short filtered source statements reach the summarizer. The home tracks up to twelve summary calls per day. A task's dated source trail belongs to the separate `coding_task` category on its computer for up to thirty inactive days.

On an authenticated private owner turn in a phone or desktop app, a question about a named project or an outstanding decision can bring up to two dated updates. A project name in unrelated conversation is insufficient. The read-only `coding_brief` tool can look up shared summaries. It cannot read transcripts or authorize actions. Keep owner decisions, agent reports and observed outcomes distinct. A completed turn alone proves neither testing nor deployment. Only the requesting app receives the private answer live. History, alerts and later conversation carry a private marker.

Use Code to correct or forget a summary, exclude a project or explicitly cover earlier work. A new change invalidates stale summaries. Revoking sharing stops new calls and removes derived records as each computer reconnects. It cannot recall data already displayed or sent. Guests, other channels, delegated agents, calls and scheduled runs cannot use this category.
