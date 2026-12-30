defmodule FermixCore.Coding.Executor.Title do
  @moduledoc """
  The title a session takes from its first prompt: one Fermix starts, until
  its agent or the owner names it, and a listed one its CLI named none.
  """
  alias FermixCoding.SessionMessage
  alias FermixCore.Management.Text

  # The most characters a title taken from a prompt shows, "…" included.
  @length 80
  # The most of a line looked at for secrets, far past any the title shows.
  @scanned 8_192
  # A line has something to show when it holds a character that is not
  # whitespace, a control or a format character.
  @shown ~r/[^\s\p{Cc}\p{Cf}]/u

  @doc """
  The first line of `text` with anything to show, each run of whitespace or
  control characters one space and a marker in place of anything
  `Management.Text.scrub_secrets/1` takes for a secret, at most #{@length} characters
  as they show. A longer line is cut at its last space within that, or at the
  limit when it has none, and ends in "…". Nil for a prompt with nothing to
  show. Of a message another session sent it is that session's words, never
  what is written around them for the agent.
  """
  @spec from_prompt(String.t()) :: String.t() | nil
  def from_prompt(text) when is_binary(text) do
    case text |> words() |> String.split(~r/\R/u) |> Enum.find(&Regex.match?(@shown, &1)) do
      nil -> nil
      line -> line |> spaced() |> scrubbed() |> shortened()
    end
  end

  defp words(text) do
    case SessionMessage.read(text) do
      {:ok, %{text: words}} -> words
      :error -> text
    end
  end

  defp spaced(line), do: line |> String.replace(~r/[\s\p{Cc}]+/u, " ") |> String.trim()

  # A secret is found whole or not at all, so before the title is cut.
  defp scrubbed(line), do: line |> String.slice(0, @scanned) |> Text.scrub_secrets()

  defp shortened(line) do
    if String.length(line) <= @length do
      line
    else
      room = String.slice(line, 0, @length)

      words =
        case :binary.matches(room, " ") do
          [] -> String.slice(room, 0, @length - 1)
          spaces -> binary_part(room, 0, spaces |> List.last() |> elem(0))
        end

      words <> "…"
    end
  end
end
