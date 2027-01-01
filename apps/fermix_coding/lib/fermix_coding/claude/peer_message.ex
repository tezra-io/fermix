defmodule FermixCoding.Claude.PeerMessage do
  @moduledoc """
  A message another Claude Code session sent this one with Claude Code's own
  messaging, whichever program holds either, or one of the session's own
  helpers: what it says as it works, and the report it hands back at its end.
  Claude Code writes it into the transcript in the owner's voice, as text
  wrapped for the agent, and keeps who sent it and the words themselves beside
  it, in the record's `origin`. Only that is read: the wrapper is the agent's.
  """
  alias FermixCoding.Calls
  alias FermixCoding.SessionMessage

  # Claude Code names a session late or never, so one with no name is shown as
  # what it is.
  @unnamed "Claude Code"
  # The longest name shown, as a message Fermix carries bounds its own.
  @name_chars 200

  @doc """
  The sender and the words of such a message, in the form
  `FermixCoding.SessionMessage.read/1` gives. Fermix knows no session of its
  own by the sender's name, so none is named. A helper's report is a `report`,
  named for the helper's task where its reader knows that (`for_task/2`), since
  Claude Code names most helpers by their type alone. `:error` for any other
  origin, and for one that holds no words.
  """
  @spec read(term()) :: {:ok, SessionMessage.received()} | :error
  def read(%{"kind" => "peer", "handback" => true, "handbackReportText" => words} = origin)
      when is_binary(words) and words != "",
      do: {:ok, %{from: from(origin["task"] || origin["name"], "report"), text: words}}

  def read(%{"kind" => "peer", "body" => words} = origin) when is_binary(words) and words != "",
    do: {:ok, %{from: from(origin["name"], "message"), text: words}}

  def read(_origin), do: :error

  @doc "Claude Code's own ID of the helper whose report `origin` holds, nil for no report."
  @spec helper(term()) :: String.t() | nil
  def helper(%{"handback" => true, "senderTaskId" => id}) when is_binary(id), do: id
  def helper(_origin), do: nil

  @doc "A report's `origin` with its helper's task, as the helper's own item has it."
  @spec for_task(map(), term()) :: map()
  def for_task(origin, words) when is_map(origin) do
    case Calls.limit(words) do
      nil -> origin
      task -> Map.put(origin, "task", task)
    end
  end

  defp from(title, kind), do: %{title: name(title), agent: "claude", kind: kind}

  defp name(name) when is_binary(name) do
    shown = name |> String.replace(~r/[\s\p{Cc}]+/u, " ") |> String.trim()
    if shown == "", do: @unnamed, else: String.slice(shown, 0, @name_chars)
  end

  defp name(_name), do: @unnamed
end
