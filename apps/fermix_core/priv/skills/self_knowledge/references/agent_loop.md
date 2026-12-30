# The agent loop: context budget, caps, and deferred tool schemas

## Context budget inside a turn

- Every tool result is kept for the whole run. When a turn's results near the model's context window, older ones are compressed in place into task-guided digests; the step being answered and the two before it stay raw.
- A digest names its call id, and `tool_result_recall` reads the original back (search a phrase, or a line range). Nothing is dropped or cut.
- If the provider still refuses the request as too large, the loop compresses more and re-issues the call, at most three times, and never re-runs a tool.
- A request that still does not fit fails the turn with a sentence saying so; a scheduled job's notice carries the same sentence and the raw reason. Superseded looks aside, a run that never nears its window is unchanged.
- Only the newest look at a page stays: an earlier `browser` result carrying the page text of the same tab and the same whole address (its `#` fragment too, so each screen of a hash-routed app is a page of its own) is superseded. Once superseded looks add up to about 32 KB they are all replaced at once, without a model call, by the same result with its page text swapped for a one-line note that names its call id, as a digest does, so `tool_result_recall` reads the original back on a run that has it. A look at another address or in another tab is kept, and so is the step being answered.
- Between turns, auto-compaction summarizes the conversation at a threshold (default 0.85; Mac Settings > Memory > **Compact a conversation at**); `/compact` forces it. It runs after a reply; it runs ahead of one, with a "Trimmed older conversation history" notice, only when the turn before left the conversation over the threshold uncompacted or was refused as larger than the model's context window, so the message after such a refusal has the older history summarized before it is answered (a single message larger than the window still needs `/new`). A compaction keeps only the newest exchanges word for word, about 8,000 tokens whatever the model (a model with a very small window keeps less), and summarizes everything older: the summary is what the conversation carries of its past. An exchange (the owner's message and the replies to it) is kept whole or summarized whole, so a reply is never kept without the message it answers and no message is cut; the newest exchange is kept even when it is larger than that. Each summary is built on the one before it, so what an earlier compaction kept carries forward, and the history is replaced whole or not at all. A backlog larger than one summary call can take (a long conversation after a restart, or one moved to a model with a smaller window) is compacted in passes, the oldest exchanges first, up to four each time a turn compacts (before its call, and again after its reply) or `/compact` runs, until nothing older than the kept exchanges is left; what four passes do not reach is kept, never dropped, for a later compaction. `/compact` on a conversation under half the model's context budget answers "Nothing to compact". A turn waits for its passes, each one summary call.

## Caps and fan-out

| Run | Cap |
|---|---|
| Main turn, new scheduled job | 100 iterations |
| `subagents` | up to 10 tasks, 4 at once by default (max 8), 100 iterations each |
| `/ultra` | up to about 50 narrow probes, 12 at once, with less depth per probe |

- `/ultra` is a run mode of the normal turn, not a separate orchestrator: it tags the turn and adds an exhaustive-mode prompt that drives breadth (many narrow probes) and best-of-N depth (independent `subagents` on the same hard sub-problem, keeping the best-supported answer). Workers nest under the parent trace and stay brief by instruction.
- `subagents` takes a one-shot `model`; the main agent never changes its own model.
- Repeated identical tool calls trip the loop detector: the fifth identical call in a row ends the turn. A page's WebMCP tool (`browser` `webmcp` `call`) counts its repeats only since it last returned something new, so following a page's own wait (watching a game) goes on while each answer is new; an unchanged answer, a repeated timeout included, still counts.
- These caps are internal constants, not `config.toml` settings.

## Deferred tool schemas

On by default: `[fermix_core.tools.tool_search] enabled` absent means `true`; `false` turns it off. When on, plugin and MCP tool schemas leave the provider request (their names stay listed under `## Plugins`) and three bridges register: `tool_search` (BM25 over the deferred tools), `tool_describe` (one tool's full schema), `tool_call` (invoke a deferred tool; traces and policy see the real tool name, and calling it directly by name also works). Off: no bridges, every schema inline.
