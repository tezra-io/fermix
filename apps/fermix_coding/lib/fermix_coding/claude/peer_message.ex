defmodule FermixCoding.Claude.PeerMessage do
  @moduledoc """
  A message another Claude Code session sent this one with Claude Code's own
  messaging, whichever program holds either. Claude Code writes it into the
  transcript in the owner's voice, as text wrapped for the agent, and keeps
  who sent it and the words themselves beside it, in the record's `origin`.
  Only that is read: the wrapper is the agent's.
  """
  alias FermixCoding.SessionMessage

  # Claude Code names a session late or never, so one with no name is shown as
  # what it is.
  @unnamed "Claude Code"
  # The longest name shown, as a message Fermix carries bounds its own.
  @name_chars 200

  @doc """
  The sender and the words of such a message, in the form
  `FermixCoding.SessionMessage.read/1` gives. Fermix knows no session of its
  own by the sender's name, so none is named. `:error` for any other origin,
  and for one that holds no words.
  """
  @spec read(term()) :: {:ok, SessionMessage.received()} | :error
  def read(%{"kind" => "peer", "body" => words} = origin) when is_binary(words) and words != "",
    do:
      {:ok,
       %{from: %{title: name(origin["name"]), agent: "claude", kind: "message"}, text: words}}

  def read(_origin), do: :error

  defp name(name) when is_binary(name) do
    shown = name |> String.replace(~r/[\s\p{Cc}]+/u, " ") |> String.trim()
    if shown == "", do: @unnamed, else: String.slice(shown, 0, @name_chars)
  end

  defp name(_name), do: @unnamed
end
