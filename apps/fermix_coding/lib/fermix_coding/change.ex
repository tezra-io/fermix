defmodule FermixCoding.Change do
  @moduledoc """
  What an edit changed, in one form whichever harness recorded it: each driver
  reads its own record into `t:t/0`. The live view and history both take it from
  there, so a step shows the same lines in both: `shown/1` is what the step
  carries, `diff/1` a file's whole change.

  The lines of a file Code never shows are dropped as the record is read
  (`FermixCoding.FileName`), so nothing past this module can send them. A file
  outside the session's folder shows its lines under its own name alone.
  No harness was seen to record the lines of a file its shell commands changed,
  or of an edit that did not end well.
  """
  alias FermixCoding.FileName
  alias FermixCoding.Text

  # What a step names and draws of itself; `diff/1` has the rest.
  @files 8
  @lines 5
  @line_bytes 120
  @name_bytes 1024
  @marks [" ", "+", "-", "\\"]
  # The lines a diff keeps around a change, and the most lines that `between/2` compares.
  @context 3
  @compared 1_000
  @no_newline "\n\\ No newline at end of file"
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

  @doc """
  One file an edit changed: how, its path and where it was before that, nil where it was
  nowhere else, and its hunks, nil for a record this module cannot read. A driver makes it
  from its harness's own record of the edit (`c:FermixCoding.Driver.step/2`).
  """
  @spec file(String.t(), String.t(), String.t() | nil, [hunk()] | nil, String.t() | nil) :: t()
  def file(change, path, from, hunks, dir)
      when is_binary(change) and is_binary(path) and path != "" do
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

  @doc "What a change calls the file at `path`, in a session in the folder `dir`."
  @spec named(String.t(), String.t() | nil) :: String.t()
  def named(path, dir) when is_binary(path) and path != "",
    do: path |> FileName.named(dir) |> Text.cut(@name_bytes)

  defp count(hunks, mark),
    do: hunks |> Enum.flat_map(& &1.lines) |> Enum.count(&String.starts_with?(&1, mark))

  @doc "The hunks of a new file, from its text."
  @spec added(term()) :: [hunk()] | nil
  def added(text), do: whole(text, "+", %{old: 0, new: 1})

  @doc "The hunks of a deleted file, from its text."
  @spec removed(term()) :: [hunk()] | nil
  def removed(text), do: whole(text, "-", %{old: 1, new: 0})

  # A file's every line under one mark, as a diff against no file has them.
  defp whole("", _mark, _at), do: []

  defp whole(text, mark, at) when is_binary(text),
    do: [Map.put(at, :lines, text |> lines_of() |> marked(mark))]

  defp whole(_unknown, _mark, _at), do: nil

  @doc """
  The hunks of a file that had one text and has another, for a harness that records both.
  Where the lines from the first that differs to the last are more than #{@compared}, all
  the old ones are shown removed and all the new ones added.
  """
  @spec between(String.t(), String.t()) :: [hunk()]
  def between(same, same) when is_binary(same), do: []
  def between("", new) when is_binary(new), do: added(new)
  def between(old, "") when is_binary(old), do: removed(old)

  def between(old, new) when is_binary(old) and is_binary(new) do
    {head, old, new} = shared(lines_of(old), lines_of(new), [])
    {tail, old, new} = shared(Enum.reverse(old), Enum.reverse(new), [])
    first = head |> Enum.take(@context) |> Enum.reverse()
    edits = edits(Enum.reverse(old), Enum.reverse(new))
    at = length(head) - length(first) + 1
    parts([{:eq, first}] ++ edits ++ [{:eq, Enum.take(tail, @context)}], open(at, at))
  end

  # The lines two texts begin with, the last of them first, and what follows them in each.
  defp shared([line | old], [line | new], same), do: shared(old, new, [line | same])
  defp shared(old, new, same), do: {same, old, new}

  defp edits(old, new) when length(old) + length(new) > @compared, do: [del: old, ins: new]
  defp edits(old, new), do: List.myers_difference(old, new)

  # A hunk ends where more lines than two changes keep around them stayed as they were.
  defp parts([], open), do: [Map.take(open, [:old, :new, :lines])]

  defp parts([{:eq, same} | rest], open) when length(same) > 2 * @context do
    {kept, passed} = Enum.split(same, @context)
    {old, new} = open.at
    begun = length(passed)
    next = open(old + begun, new + begun)
    [ended] = parts([], grown(open, :eq, kept))
    [ended | parts([{:eq, Enum.take(same, -@context)} | rest], next)]
  end

  defp parts([{edit, lines} | rest], open), do: parts(rest, grown(open, edit, lines))

  # `at` is the line each side has reached.
  defp open(old, new), do: %{old: old, new: new, lines: [], at: {old, new}}

  defp grown(%{at: {old, new}} = open, edit, lines) do
    count = length(lines)

    {mark, at} =
      case edit do
        :eq -> {" ", {old + count, new + count}}
        :del -> {"-", {old + count, new}}
        :ins -> {"+", {old, new + count}}
      end

    %{open | lines: open.lines ++ marked(lines, mark), at: at}
  end

  # A text's lines. The last one says so where no line's end follows it, as a diff does.
  defp lines_of(text) do
    case text |> String.split("\n") |> List.pop_at(-1) do
      {"", lines} -> lines
      {last, lines} -> lines ++ [last <> @no_newline]
    end
  end

  defp marked(lines, mark), do: Enum.flat_map(lines, &String.split(mark <> &1, "\n"))

  @doc """
  The hunks of a unified diff. What stands outside of one, such as where a moved file went,
  is no line of the file: no line of a hunk starts as those words do.
  """
  @spec unified(String.t()) :: [hunk()]
  def unified(diff) when is_binary(diff), do: diff |> String.split("\n") |> hunks()

  defp hunks([]), do: []

  defp hunks([head | rest]) do
    {lines, rest} = Enum.split_while(rest, &String.starts_with?(&1, @marks))

    case Regex.run(@hunk, head) do
      [_, old, new] ->
        [
          %{old: String.to_integer(old), new: String.to_integer(new), lines: lines}
          | hunks(rest)
        ]

      nil ->
        hunks(rest)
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
    "--- a/#{from || name}\n+++ b/#{name}\n" <> written(hunks)
  end

  @doc """
  Hunks as a diff writes them, with no file named. They are every line there is, those of
  a file Code never shows too, so only a card that asks for the edit shows this.
  """
  @spec written([hunk()]) :: String.t()
  def written(hunks) when is_list(hunks),
    do: hunks |> Enum.map(&part/1) |> IO.iodata_to_binary()

  defp part(%{old: old, new: new, lines: lines} = hunk) do
    same = count([hunk], " ")
    sides = "-#{old},#{same + count([hunk], "-")} +#{new},#{same + count([hunk], "+")}"
    ["@@ ", sides, " @@\n" | Enum.map(lines, &[&1, "\n"])]
  end
end
