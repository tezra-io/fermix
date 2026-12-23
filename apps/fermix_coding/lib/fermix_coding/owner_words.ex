defmodule FermixCoding.OwnerWords do
  @moduledoc """
  What the owner typed, in a message as Claude Code records it. Claude Code
  writes a command and what it printed into its transcript in the owner's
  voice, and with an editor puts a reminder or what the editor shows before
  the owner's words, each in a closed element with a name of its own. A
  message that only looks like one, or an element of any other name, is the
  owner's.
  """
  # Around the owner's words, which come after it.
  @before ~r/\A\s*<(system-reminder|ide_opened_file|ide_selection)(?:\s[^>]*)?>.*?<\/\1>\s*/s
  # A message holding only these is a command, or what one printed.
  @part ~r/\A\s*<(command-name|command-message|command-args|bash-input|bash-stdout|bash-stderr|local-command-stdout|local-command-stderr|local-command-caveat)(?:\s[^>]*)?>(.*?)<\/\1>\s*/s

  @doc """
  The words of `text` the owner typed: a command as it is typed, `/name` with
  its arguments or `! ` with a shell command, anything else as it stands.
  `:none` for a message that holds none.
  """
  @spec read(String.t()) :: {:words | :command, String.t()} | :none
  def read(text) when is_binary(text) do
    case after_blocks(text) do
      "" -> :none
      said -> said |> parts(%{}) |> typed(said)
    end
  end

  # Each step takes one element off the text, so the text's length bounds it.
  defp after_blocks(text) do
    case Regex.run(@before, text, return: :index) do
      [{0, size} | _] -> text |> past(size) |> after_blocks()
      nil -> text
    end
  end

  defp parts("", found), do: found

  defp parts(text, found) do
    with [{0, size} | captured] <- Regex.run(@part, text, return: :index) do
      [name, inner] = for {at, length} <- captured, do: binary_part(text, at, length)
      text |> past(size) |> parts(Map.put_new(found, name, String.trim(inner)))
    end
  end

  defp past(text, size), do: binary_part(text, size, byte_size(text) - size)

  defp typed(nil, said), do: {:words, said}
  defp typed(%{"command-name" => name, "command-args" => ""}, _said), do: {:command, name}

  defp typed(%{"command-name" => name, "command-args" => args}, _said),
    do: {:command, name <> " " <> args}

  defp typed(%{"command-name" => name}, _said), do: {:command, name}
  defp typed(%{"bash-input" => line}, _said), do: {:command, "! " <> line}
  defp typed(_printed, _said), do: :none
end
