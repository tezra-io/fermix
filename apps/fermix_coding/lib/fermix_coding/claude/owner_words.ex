defmodule FermixCoding.Claude.OwnerWords do
  @moduledoc """
  What the owner typed, in a message as Claude Code records it. Claude Code
  writes a command and what it printed into its transcript in the owner's
  voice, and with an editor puts a reminder or what the editor shows before
  the owner's words, each in a closed element with a name of its own. A
  message that only looks like one, or an element of any other name, is the
  owner's.
  """
  # Around the owner's words, which come after it.
  @before ~r/\A\s*<(system-reminder|ide_opened_file|ide_selection)(?:\s[^>]*)?>/
  # A message holding only these is a command, or what one printed.
  @part ~r/\A\s*<(command-name|command-message|command-args|bash-input|bash-stdout|bash-stderr|local-command-stdout|local-command-stderr|local-command-caveat)(?:\s[^>]*)?>/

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
    case element(text, @before) do
      {_name, _inner, rest} -> after_blocks(rest)
      nil -> text
    end
  end

  defp parts("", found), do: found

  defp parts(text, found) do
    with {name, inner, rest} <- element(text, @part),
         do: parts(rest, Map.put_new(found, name, String.trim(inner)))
  end

  # The element that opens `text` and what follows it. Its end is looked for
  # outside the pattern, which gives up on a long one.
  defp element(text, opening) do
    with [{0, size}, {at, length}] <- Regex.run(opening, text, return: :index),
         name = binary_part(text, at, length),
         [inner, rest] <-
           :binary.split(binary_part(text, size, byte_size(text) - size), "</#{name}>") do
      {name, inner, Regex.replace(~r/\A\s+/, rest, "")}
    else
      _none_or_open -> nil
    end
  end

  defp typed(nil, said), do: {:words, said}
  defp typed(%{"command-name" => name, "command-args" => ""}, _said), do: {:command, name}

  defp typed(%{"command-name" => name, "command-args" => args}, _said),
    do: {:command, name <> " " <> args}

  defp typed(%{"command-name" => name}, _said), do: {:command, name}
  defp typed(%{"bash-input" => line}, _said), do: {:command, "! " <> line}
  defp typed(_printed, _said), do: :none
end
