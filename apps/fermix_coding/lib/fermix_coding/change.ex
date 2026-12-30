defmodule FermixCoding.Change do
  @moduledoc """
  What an edit changed, in one form from Claude Code's record of it and from
  Codex's. The live view and history both read it here, so a step shows the
  same lines in both: `shown/1` is what the step carries, `diff/1` a file's
  whole change.

  The lines of a file Code never shows are dropped as the record is read
  (`FermixCoding.FileName`), so nothing past this module can send them. A file
  outside the session's folder shows its lines under its own name alone.
  Neither agent records the lines of
  a file its shell commands changed, or of an edit that did not end well.
  """
  alias FermixCoding.Codex
  alias FermixCoding.FileName
  alias FermixCoding.Text

  # What a step names and draws of itself; `diff/1` has the rest.
  @files 8
  @lines 5
  @line_bytes 120
  @name_bytes 1024
  @marks [" ", "+", "-", "\\"]
  @hunk ~r/\A@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@/

  @typedoc "A part of a file, with the line it starts at on each side; a line keeps its diff's mark."
  @type hunk :: %{old: non_neg_integer(), new: non_neg_integer(), lines: [String.t()]}

  @typedoc """
  One file of a step. `hunks` is nil for a file whose lines stay here, that
  has no text, or whose record has a form this module does not know.
  """
  @type t :: %{
          name: String.t(),
          from: String.t() | nil,
          change: String.t(),
          totals: {non_neg_integer(), non_neg_integer()} | nil,
          withheld: boolean(),
          hunks: [hunk()] | nil
        }

  @doc "The file a row of Claude Code's changed, `[]` for a row that is no edit's good end."
  @spec claude(map(), String.t() | nil) :: [t()]
  def claude(
        %{
          "toolUseResult" => %{"filePath" => path, "structuredPatch" => patch} = made,
          "message" => %{"content" => [%{"type" => "tool_result"} = result]}
        },
        dir
      )
      when is_binary(path) and path != "" and is_list(patch) do
    cond do
      result["is_error"] == true -> []
      made["type"] == "create" -> [file("added", path, nil, added(made["content"]), dir)]
      true -> [file("modified", path, nil, structured(patch), dir)]
    end
  end

  def claude(row, _dir) when is_map(row), do: []

  @doc "The files a Codex item changed, `[]` for one that is no edit's good end."
  @spec codex(map(), String.t() | nil) :: [t()]
  def codex(%{"type" => "fileChange", "changes" => changes} = item, dir) when is_list(changes) do
    if Codex.step_status(item["status"]) == "completed",
      do: for(one <- changes, patch?(one), do: patched(one, dir)),
      else: []
  end

  def codex(item, _dir) when is_map(item), do: []

  defp patch?(%{"path" => path, "diff" => diff}),
    do: is_binary(path) and path != "" and is_binary(diff)

  defp patch?(_), do: false

  # Codex gives a new file, and a deleted one, as its text rather than a diff.
  defp patched(%{"kind" => %{"type" => "add"}, "path" => path, "diff" => text}, dir),
    do: file("added", path, nil, added(text), dir)

  defp patched(%{"kind" => %{"type" => "delete"}, "path" => path, "diff" => text}, dir),
    do: file("deleted", path, nil, whole(text, "-", %{old: 1, new: 0}), dir)

  defp patched(%{"kind" => %{"move_path" => to}, "path" => path, "diff" => diff}, dir)
       when is_binary(to),
       do: file("renamed", to, path, unified(String.split(diff, "\n")), dir)

  defp patched(%{"path" => path, "diff" => diff}, dir),
    do: file("modified", path, nil, unified(String.split(diff, "\n")), dir)

  defp file(change, path, from, hunks, dir) do
    withheld = not Enum.all?([path, from || path], &FileName.shown?(&1, dir))
    text? = is_list(hunks) and Enum.all?(hunks, fn hunk -> Enum.all?(hunk.lines, &line?/1) end)

    %{
      name: named(path, dir),
      from: if(from, do: named(from, dir)),
      change: change,
      totals: if(text?, do: {count(hunks, "+"), count(hunks, "-")}),
      withheld: withheld,
      hunks: if(text? and not withheld, do: hunks)
    }
  end

  defp line?(line),
    do:
      is_binary(line) and String.starts_with?(line, @marks) and not String.contains?(line, <<0>>)

  defp named(path, dir), do: path |> FileName.named(dir) |> Text.cut(@name_bytes)

  defp count(hunks, mark),
    do: hunks |> Enum.flat_map(& &1.lines) |> Enum.count(&String.starts_with?(&1, mark))

  defp added(text), do: whole(text, "+", %{old: 0, new: 1})

  # A file's every line under one mark, as a diff against no file has them.
  defp whole("", _mark, _at), do: []

  defp whole(text, mark, at) when is_binary(text) do
    lines =
      case text |> String.split("\n") |> List.pop_at(-1) do
        {"", lines} ->
          Enum.map(lines, &(mark <> &1))

        {last, lines} ->
          Enum.map(lines ++ [last], &(mark <> &1)) ++ ["\\ No newline at end of file"]
      end

    [Map.put(at, :lines, lines)]
  end

  defp whole(_unknown, _mark, _at), do: nil

  defp structured(patch) do
    hunks =
      for %{"oldStart" => old, "newStart" => new, "lines" => lines} <- patch,
          is_integer(old) and is_integer(new) and is_list(lines),
          do: %{old: old, new: new, lines: lines}

    if length(hunks) == length(patch), do: hunks
  end

  # Codex writes where a moved file went after its diff: no line of a hunk
  # starts as those words do.
  defp unified([]), do: []

  defp unified([head | rest]) do
    {lines, rest} = Enum.split_while(rest, &String.starts_with?(&1, @marks))

    case Regex.run(@hunk, head) do
      [_, old, new] ->
        [
          %{old: String.to_integer(old), new: String.to_integer(new), lines: lines}
          | unified(rest)
        ]

      nil ->
        unified(rest)
    end
  end

  @doc """
  What a step carries of its change: how many files, the first #{@files} by
  name with their totals, and up to #{@lines} lines of the first one that has
  any. `more` marks a file with changed lines that are not among them. Nil
  for a step that changed nothing.
  """
  @spec shown([t()]) :: map() | nil
  def shown([]), do: nil

  def shown([_ | _] = files) do
    {named, _} = files |> Enum.take(@files) |> Enum.map_reduce(@lines, &carried/2)
    %{file_count: length(files), files: named}
  end

  # The first file with lines takes the room; each after it says it has more.
  defp carried(file, room) do
    first = file |> lines() |> Enum.take(room) |> to_last_change()
    {added, removed} = file.totals || {nil, nil}

    named =
      Map.reject(
        %{
          name: file.name,
          from: file.from,
          change: file.change,
          added: added,
          removed: removed,
          withheld: file.withheld || nil,
          more: more?(file, first) || nil,
          lines: if(first != [], do: first)
        },
        fn {_key, value} -> is_nil(value) end
      )

    {named, if(first == [], do: room, else: 0)}
  end

  defp more?(%{hunks: nil}, _first), do: false

  defp more?(%{totals: {added, removed}}, first),
    do: Enum.count(first, &changed?/1) < added + removed or Enum.any?(first, & &1[:cut])

  # Each place the edit reached, from the line before its first change to its
  # last change, with a gap between two.
  defp lines(%{hunks: nil}), do: []

  defp lines(%{hunks: hunks}) do
    hunks
    |> Enum.map(&place/1)
    |> Enum.intersperse([%{k: "gap"}])
    |> Enum.concat()
  end

  defp place(hunk) do
    lines = numbered(hunk)
    first = Enum.find_index(lines, &changed?/1) || 0
    lines |> Enum.drop(max(first - 1, 0)) |> to_last_change()
  end

  defp to_last_change(lines),
    do: lines |> Enum.reverse() |> Enum.drop_while(&(not changed?(&1))) |> Enum.reverse()

  defp changed?(%{k: k}), do: k in ["added", "removed"]

  defp numbered(%{old: old, new: new, lines: lines}) do
    {numbered, _} = Enum.flat_map_reduce(lines, {old, new}, &number/2)
    numbered
  end

  defp number(" " <> text, {old, new}),
    do: {[Map.merge(%{k: "same", old: old, new: new}, text(text))], {old + 1, new + 1}}

  defp number("-" <> text, {old, new}),
    do: {[Map.merge(%{k: "removed", old: old}, text(text))], {old + 1, new}}

  defp number("+" <> text, {old, new}),
    do: {[Map.merge(%{k: "added", new: new}, text(text))], {old, new + 1}}

  # "\ No newline at end of file" says something of the line before it.
  defp number("\\" <> _, at), do: {[], at}

  defp text(text) do
    case Text.cut(text, @line_bytes) do
      ^text -> %{text: text}
      shown -> %{text: shown, cut: true}
    end
  end

  @doc """
  A file's whole change as a unified diff, in the form the Changes list opens
  one. Nil for a file whose lines stay on the computer or that has no text.
  """
  @spec diff(t()) :: String.t() | nil
  def diff(%{hunks: nil}), do: nil

  def diff(%{hunks: hunks, name: name, from: from}) do
    head = "--- a/#{from || name}\n+++ b/#{name}\n"
    IO.iodata_to_binary([head | Enum.map(hunks, &part/1)])
  end

  defp part(%{old: old, new: new, lines: lines} = hunk) do
    same = count([hunk], " ")
    sides = "-#{old},#{same + count([hunk], "-")} +#{new},#{same + count([hunk], "+")}"
    ["@@ ", sides, " @@\n" | Enum.map(lines, &[&1, "\n"])]
  end
end
