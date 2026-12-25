defmodule FermixCore.Coding.Executor.SessionNote do
  @moduledoc """
  What Fermix tells a session's agent that its CLI cannot know: which other
  agent is installed, what a Fermix turn's end does, how it reaches the
  person's other sessions, and that its project has a list. An owner types
  what they want, such as a review by the other agent, and these facts are
  what the agent needs to do it by itself. Each is told beside the CLI's own
  instructions and the owner's, never in their place, and shows in no
  history.
  """
  alias FermixCore.Harness.Vendors

  # Codex runs a command in a sandbox that blocks both the network and the
  # keychain, where Claude Code keeps its login on a Mac.
  @claude_installed """
  Claude Code is installed on this computer as the `claude` command. When the person asks for \
  Claude, run it yourself: `claude -p "<what to do>"`, adding `--model` when they name one. It \
  needs its own login and the network, so ask from the start to run it outside your sandbox. It \
  sees the project but not this conversation, so tell it what it needs to know. It can work for \
  many minutes: wait until it ends before you answer. Do not use it unless the person asks.\
  """

  # Claude Code waits for the commands it left running only while its process
  # stays, and Fermix ends that with the turn.
  @turn_end """
  When your turn ends, every command you left running in the background is ended with it, and its \
  result is lost. Wait for a command whose result you need before you end your turn, however long \
  it takes.\
  """

  # An answer comes as a message of its own, however late, so an agent that
  # waits for one inside its turn only spends the person's tokens.
  @sessions """
  Fermix's `list_sessions` and `message_session` tools reach the person's other coding sessions \
  in Fermix, of either agent, closed ones included. Use them when the person asks to involve \
  another session, or when a message from one calls for it, not on your own idea. When you cannot \
  go on without an answer, end your turn: Fermix brings the answer as your next message, and \
  waiting or checking for it in a loop only costs.\
  """

  # The list is right only if the agent that did the work says so, and no one
  # else sees what it left undone. An agent told of the list only as its turn
  # ends often forgets it, so the list is also what its work begins with.
  # Claude Code holds a server's tools back until the model asks for one by its
  # full name, which is Codex's name for it too.
  @backlog """
  The person and their other sessions go by one list of what is left to do in this project, in \
  Fermix's `mcp__fermix_sessions__project_backlog` tool. Keeping it right is part of any work \
  that changes something, and they want it without asking: read the list before you change \
  anything, and before your last message tick each item that is now really done and add what you \
  found or left undone that someone still has to do. Nothing else belongs on it.\
  """

  @own_messages " Your own SendMessage still serves your helpers and the sessions open in a terminal."

  @doc """
  What a Codex session is told: that Claude Code is there to ask, when it is,
  and of the person's other sessions and the project's list, when Fermix gives
  it the tools to reach them (`session_tools`). Nil when there is nothing to
  tell.
  """
  @spec codex(keyword()) :: String.t() | nil
  def codex(opts) when is_list(opts) do
    installed = if Vendors.available?("claude", opts), do: [@claude_installed], else: []
    told(installed ++ sessions(opts, @sessions))
  end

  @doc """
  What a Claude session is told: what the end of its turn ends, and of the
  person's other sessions and the project's list, when Fermix gives it the
  tools to reach them.
  """
  @spec claude(keyword()) :: String.t()
  def claude(opts) when is_list(opts),
    do: told([@turn_end | sessions(opts, @sessions <> @own_messages)])

  defp sessions(opts, words),
    do: if(opts[:session_tools] == true, do: [words, @backlog], else: [])

  # Each thing told is a paragraph of its own.
  defp told([]), do: nil
  defp told(paragraphs), do: Enum.join(paragraphs, "\n\n")
end
