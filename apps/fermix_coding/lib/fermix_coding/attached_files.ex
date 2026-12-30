defmodule FermixCoding.AttachedFiles do
  @moduledoc """
  The short block of files Fermix names after the owner's words in a
  message to a coding agent: each file that is not sent as a picture, by
  its name and the path of its copy, kept under that name in a folder of
  its turn's own in the copies folder. The engine writes it (`block/1`), and
  every reader of the session's history takes it back out (`detach/2`), so
  the owner sees their own words and the files by name, never a path.
  """

  @block "\n\nAttached files:\n"

  @doc "The block naming `files` after a message, each `%{name, path}`; empty for none."
  @spec block([%{name: String.t() | nil, path: String.t()}]) :: String.t()
  def block([]), do: ""

  def block(files) when is_list(files) do
    lines =
      files
      |> Enum.with_index(1)
      |> Enum.map(fn {file, n} -> "- #{file.name || "File #{n}"}: #{file.path}" end)

    @block <> Enum.join(lines, "\n")
  end

  @doc """
  The owner's words and the file names of the block `block/1` added after
  them, read back from history. The block is Fermix's own only when every
  line names a copy in a turn's folder directly in `copies`, the folder
  copies are made in; otherwise, or with no folder known, the text is the
  owner's as it stands.
  """
  @spec detach(String.t(), String.t() | nil) :: {String.t(), [String.t()]}
  def detach(text, nil) when is_binary(text), do: {text, []}

  def detach(text, "/" <> _ = copies) when is_binary(text) do
    with [_ | _] = found <- :binary.matches(text, @block),
         {at, size} = List.last(found),
         lines = String.split(binary_part(text, at + size, byte_size(text) - at - size), "\n"),
         names = Enum.map(lines, &copy_name(&1, ": " <> copies <> "/")),
         false <- nil in names do
      {binary_part(text, 0, at), names}
    else
      _ -> {text, []}
    end
  end

  defp copy_name("- " <> line, separator) do
    with [_ | _] = found <- :binary.matches(line, separator),
         {at, size} = List.last(found),
         name = binary_part(line, 0, at),
         file = binary_part(line, at + size, byte_size(line) - at - size),
         [turn, copy] when turn != "" and copy != "" <- String.split(file, "/"),
         true <- name != "" do
      name
    else
      _ -> nil
    end
  end

  defp copy_name(_line, _separator), do: nil
end
