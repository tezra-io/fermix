defmodule FermixCore.Coding.Executor.SessionNote do
  @moduledoc """
  What Fermix tells a session's agent that its CLI cannot know: how it reaches the
  person's other sessions, and what its harness has for it to say (which other agent is
  installed, what a Fermix turn's end does). An owner types what they want, such as a
  review by the other agent, and these facts are what the agent needs to do it by
  itself. Each is told beside the CLI's own instructions and the owner's,
  never in their place, and shows in no history.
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

  @doc """
  The note of one session: `own`, what its harness has to say, a paragraph each, and
  then the person's other sessions, where Fermix gives it the tools to reach them
  (`session_tools`), which ends with `beside`, a harness's own word on them. Nil when
  there is nothing to tell.
  """
  @spec tell([String.t()], keyword(), String.t()) :: String.t() | nil
  def tell(own, opts, beside \\ "")
      when is_list(own) and is_list(opts) and is_binary(beside) do
    sessions = if opts[:session_tools] == true, do: [@sessions <> beside], else: []
    told(own ++ sessions)
  end

  # Each thing told is a paragraph of its own.
  defp told([]), do: nil
  defp told(paragraphs), do: Enum.join(paragraphs, "\n\n")
end
