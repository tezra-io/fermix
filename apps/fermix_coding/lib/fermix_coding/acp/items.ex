defmodule FermixCoding.Acp.Items do
  @moduledoc """
  What the records of an ACP session show (`FermixCoding.Acp.Records`), live and when the
  session is read back. The protocol sorts calls by kind, which is all that is known of
  one here: its title is the program's own words for it.

  The program says nothing of a compaction. In a session read back, its command for one
  (`compact/0`) stands for it where nothing answered the command (`unanswered/1`).

  Its plan is a file that it writes outside the session's folder and marks as one that asks
  for the owner's word. That call shows as the plan, with the file's text, once it is written.
  """
  alias FermixCoding.Calls
  alias FermixCoding.Change
  alias FermixCoding.Checklist
  alias FermixCoding.Driver
  alias FermixCoding.Items
  alias FermixCoding.Text

  @categories %{
    "read" => "read",
    "edit" => "edit",
    "delete" => "edit",
    "move" => "edit",
    "search" => "search",
    "execute" => "run",
    "fetch" => "web"
  }
  @edits ~w(edit delete move)
  # A call that waits for its approval is one under way, as every harness's is.
  @statuses %{
    "pending" => "running",
    "in_progress" => "running",
    "completed" => "completed",
    "failed" => "failed"
  }
  @plan %{"pending" => "pending", "in_progress" => "running", "completed" => "completed"}
  @name_bytes 128
  @files 32
  @compact "/compact"
  # How the program keeps a message that was sent in its Plan mode: its command for a plan, and
  # the owner's words after it.
  @planned "/plan "

  @doc "The program's command that shortens a session, which a message runs that says it alone."
  @spec compact() :: String.t()
  def compact, do: @compact

  @doc """
  What a record stands for that is alone in its turn: the owner's message that is the program's
  command to shorten the session (`compact/0`) is the compaction, still at the owner's word, and
  any other record is what it is.
  """
  @spec unanswered(map()) :: map()
  def unanswered(
        %{"type" => "message", "role" => "user", "text" => @compact, "pictures" => 0} = asked
      ),
      do: asked |> Map.take(~w(role at id)) |> Map.put("type", "compaction")

  def unanswered(record) when is_map(record), do: record

  @doc "What one record shows (`c:FermixCoding.Driver.items/3`)."
  @spec items(map(), :phone | :desktop, map()) :: [map()]
  def items(record, audience, place)
      when is_map(record) and audience in [:phone, :desktop] and is_map(place),
      do: record |> shown(place) |> named(record) |> Items.shown(audience)

  defp shown(%{"type" => "message", "role" => "agent", "text" => text}, _place),
    do: Items.text("reply", text)

  defp shown(%{"type" => "message", "role" => "user", "text" => text} = message, place) do
    text = written(text)
    words = if text == "", do: [], else: [text]
    pictures = List.duplicate(%{"type" => "image"}, message["pictures"])
    Items.owner(words ++ pictures, place[:copies], fn _other -> [] end)
  end

  defp shown(%{"type" => "call", "asks" => true, "status" => status} = call, place)
       when status != "failed" do
    case {status, diffs(call)} do
      {"completed", [%{new: plan}]} -> Items.text("plan", plan)
      {"completed", _other} -> shown(Map.delete(call, "asks"), place)
      {_under_way, _diffs} -> []
    end
  end

  defp shown(%{"type" => "call", "kind" => "execute"} = call, place) do
    step = %{kind: "command"} |> status(call) |> described(call, place)
    if title = call["title"], do: [Map.put(step, :command, Text.cut(title, 2048))], else: [step]
  end

  defp shown(%{"type" => "call", "kind" => kind} = call, place) when kind in @edits do
    names = call |> paths() |> Enum.map(&Path.basename/1) |> Enum.reject(&(&1 == ""))
    step = %{kind: "files", count: length(names)} |> status(call) |> described(call, place)
    step = if names == [], do: step, else: Map.put(step, :files, Enum.take(names, @files))
    [Items.changed(step, changes(call, place[:dir]))]
  end

  defp shown(%{"type" => "call"} = call, place) do
    name = Text.cut(call["name"] || call["kind"] || "other", @name_bytes)
    [%{kind: "tool", name: name} |> status(call) |> described(call, place)]
  end

  defp shown(%{"type" => "plan", "entries" => entries}, _place) do
    list = Checklist.of(entries, "content", @plan)

    [
      %{
        kind: "checklist",
        item_id: list["item_id"],
        steps: list["steps"],
        count: list["count"]
      }
    ]
  end

  defp shown(%{"type" => "compaction"}, _place), do: [%{kind: "compaction"}]

  # The live view says that it thinks (`FermixCoding.Acp.Shown`), and history nothing.
  defp shown(%{"type" => "thought"}, _place), do: []

  defp shown(%{"type" => "gap", "at" => at}, _place),
    do: [%{kind: "gap", reason: "item_too_large", item_id: "gap-#{at}"}]

  # The words as the owner wrote them, which is what the program's own screen shows of them.
  defp written(@planned <> words) when words != "", do: words
  defp written(text), do: text

  # A message gives one item, as every other record does.
  defp named(items, %{"id" => id}) when is_binary(id),
    do: Enum.map(items, &Map.put_new(&1, :item_id, id))

  defp named(items, _record), do: items

  defp status(step, %{"status" => status}) when is_map_key(@statuses, status),
    do: Map.put(step, :status, @statuses[status])

  defp status(step, _call), do: step

  # A command is told by its title, which is the command. Any other call is told by the
  # file it names, as history names files, and by its title where it names none.
  defp described(step, call, place) do
    category = Map.get(@categories, call["kind"], "other")
    file = if category != "run", do: call |> paths() |> List.first() |> Calls.named(place[:dir])
    Items.described(step, Calls.words(category, file || call["title"]))
  end

  @doc "The files a call names, in the order it names them: those it changes, then the others."
  @spec paths(map()) :: [String.t()]
  def paths(%{"type" => "call"} = call) do
    changed = for %{path: path} <- diffs(call), do: path
    named = for %{"path" => path} <- call["locations"] || [], path?(path), do: path
    Enum.uniq(changed ++ named)
  end

  @doc "The changes a call shows of files: each path with its text before, nil for a new file, and after."
  @spec diffs(map()) :: [%{path: String.t(), old: String.t() | nil, new: String.t()}]
  def diffs(%{"type" => "call"} = call) do
    for %{"type" => "diff", "path" => path, "newText" => new} = diff <- call["content"] || [],
        path?(path) and is_binary(new) and (is_nil(diff["oldText"]) or is_binary(diff["oldText"])),
        do: %{path: path, old: diff["oldText"], new: new}
  end

  defp path?(path), do: is_binary(path) and path != ""

  @doc """
  What the command that a record is printed, and the files an edit changed
  (`c:FermixCoding.Driver.step/2`).
  """
  @spec step(map(), String.t() | nil) :: Driver.step() | nil
  # The plan shows its text itself.
  def step(%{"type" => "call", "asks" => true, "status" => "completed"} = call, dir) do
    case diffs(call) do
      [_plan] -> nil
      _other -> step(Map.delete(call, "asks"), dir)
    end
  end

  def step(%{"type" => "call", "kind" => "execute", "id" => id} = call, _dir),
    do: %{id: id, output: printed(call), changes: []}

  def step(%{"type" => "call", "kind" => kind, "id" => id} = call, dir) when kind in @edits,
    do: %{id: id, output: nil, changes: changes(call, dir)}

  def step(record, _dir) when is_map(record), do: nil

  @doc "The text a call shows of itself, which is what a command printed. Nil for none."
  @spec printed(map()) :: String.t() | nil
  def printed(%{"type" => "call"} = call) do
    texts =
      for %{"type" => "content", "content" => %{"type" => "text", "text" => text}} <-
            call["content"] || [],
          is_binary(text),
          do: text

    if texts != [], do: Enum.join(texts, "\n")
  end

  # Only an edit that ended well changed anything.
  defp changes(%{"status" => "completed"} = call, dir),
    do: for(diff <- diffs(call), do: changed(call["kind"], diff, dir))

  defp changes(_call, _dir), do: []

  defp changed("delete", %{path: path, old: old}, dir),
    do: Change.file("deleted", path, nil, Change.removed(old), dir)

  defp changed(_kind, %{path: path, old: nil, new: new}, dir),
    do: Change.file("added", path, nil, Change.added(new), dir)

  defp changed(_kind, %{path: path, old: old, new: new}, dir),
    do: Change.file("modified", path, nil, Change.between(old, new), dir)
end
