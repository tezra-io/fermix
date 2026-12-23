defmodule FermixCore.Coding.Executor.SessionNote do
  @moduledoc """
  What Fermix tells a session's agent that its CLI cannot know: which other
  agent is installed, or what a Fermix turn's end does. An owner types what
  they want, such as a review by the other agent, and these facts are what
  the agent needs to do it by itself. Each is told beside the CLI's own
  instructions and the owner's, never in their place, and shows in no history.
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

  @doc "What a Codex session is told: that Claude Code is there to ask, when it is."
  @spec codex(keyword()) :: String.t() | nil
  def codex(opts) when is_list(opts),
    do: if(Vendors.available?("claude", opts), do: @claude_installed)

  @doc "What a Claude session is told: what the end of its turn ends."
  @spec claude() :: String.t()
  def claude, do: @turn_end
end
