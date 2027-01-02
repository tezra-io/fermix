defmodule FermixCoding.Codex.Items do
  @moduledoc """
  What Codex's thread items show. Its app-server gives the same item live and when a
  thread is read back, so the live driver, history and the tail all read one here
  (`FermixCoding.Items`).
  """
  alias FermixCoding.Answers
  alias FermixCoding.Change
  alias FermixCoding.Checklist
  alias FermixCoding.Codex
  alias FermixCoding.Codex.Calls
  alias FermixCoding.Codex.Messages
  alias FermixCoding.Codex.Plan
  alias FermixCoding.Items
  alias FermixCoding.Text

  @tool_items ~w(mcpToolCall dynamicToolCall collabAgentToolCall webSearch imageView imageGeneration)
  @helper_fields %{
    "item_id" => :item_id,
    "role" => :role,
    "started_at" => :started_at,
    "status" => :status,
    "ended_at" => :ended_at
  }
  @plan %{"pending" => "pending", "inProgress" => "running", "completed" => "completed"}

  @doc """
  What one item shows (`c:FermixCoding.Driver.items/3`). Each keeps the ID Codex gave
  it, numbered after the first when one item gives several, so it is the same live, in
  history and in a tail.
  """
  @spec items(map(), :phone | :desktop, map()) :: [map()]
  def items(item, audience, place)
      when is_map(item) and audience in [:phone, :desktop] and is_map(place),
      do: item |> shown(place) |> named(item) |> Items.shown(audience)

  defp shown(%{"type" => "agentMessage", "text" => text}, _), do: Items.text("reply", text)

  defp shown(%{"type" => "userMessage", "content" => blocks}, place) when is_list(blocks) do
    with :error <- Messages.answers(blocks),
         :error <- Plan.approved(blocks) do
      Items.owner(blocks, place[:copies], fn _other -> [] end)
    else
      {:ok, asked} when is_list(asked) -> [Answers.message(asked)]
      {:ok, approved} -> [Items.received(approved)]
    end
  end

  # What a tool gave back shows with its call, but for a message, which has none.
  defp shown(%{"type" => "functionCallOutput"} = item, _place) do
    case Messages.sent(item) do
      {:ok, message} -> [Items.received(message)]
      :error -> []
    end
  end

  defp shown(%{"type" => "reasoning", "summary" => summary}, _) when is_list(summary),
    do: Enum.flat_map(summary, &Items.text("summary", &1))

  defp shown(%{"type" => "plan", "text" => text}, _), do: Items.text("plan", text)

  defp shown(%{"type" => "commandExecution"} = item, place) do
    step = described(status(%{kind: "command"}, Codex.ended(item)), item, place)

    if is_binary(item["command"]),
      do: [Map.put(step, :command, Text.cut(Codex.shown_command(item["command"]), 2048))],
      else: [step]
  end

  defp shown(%{"type" => "fileChange", "changes" => changes} = item, place)
       when is_list(changes) do
    names =
      for %{"path" => path} <- Enum.take(changes, 32), is_binary(path), do: Path.basename(path)

    step = status(%{kind: "files", count: length(changes)}, item["status"])
    step = if names == [], do: step, else: Map.put(step, :files, names)
    [step |> described(item, place) |> Items.changed(changes(item, place[:dir]))]
  end

  # A helper's start and its end are two items under one ID, named for the
  # helper and never for its thread.
  defp shown(%{"type" => "subAgentActivity"} = item, place) do
    case Codex.activity(item) do
      {:started, _, fields} -> [described(helper(fields), item, place)]
      {:ended, _, fields} -> [helper(fields)]
      nil -> []
    end
  end

  defp shown(%{"type" => name} = item, place) when name in @tool_items do
    step = status(%{kind: "tool", name: name}, item["status"])
    [described(step, item, place)]
  end

  defp shown(%{"type" => "contextCompaction"}, _), do: [%{kind: "compaction"}]
  defp shown(_unknown, _place), do: []

  defp named(items, %{"id" => id}) when is_binary(id) and byte_size(id) in 1..120 do
    for {item, n} <- Enum.with_index(items),
        do: Map.put_new(item, :item_id, if(n == 0, do: id, else: "#{id}:#{n}"))
  end

  defp named(items, _), do: items

  defp helper(fields) do
    Map.new(fields, fn {key, value} -> {Map.fetch!(@helper_fields, key), value} end)
    |> Map.put(:kind, "subagent")
  end

  defp described(step, item, place), do: Items.described(step, Calls.said(item, place[:dir]))

  defp status(step, native) do
    case Codex.step_status(native) do
      nil -> step
      status -> Map.put(step, :status, status)
    end
  end

  @doc "The checklist the `plan` of a Codex `turn/plan/updated` notification holds."
  @spec checklist(term()) :: {:ok, map()} | :none
  def checklist(plan) when is_list(plan), do: {:ok, Checklist.of(plan, "step", @plan)}
  def checklist(_), do: :none

  @doc """
  What the command that an item is printed, and the files an edit changed
  (`c:FermixCoding.Driver.step/2`).
  """
  @spec step(map(), String.t() | nil) :: FermixCoding.Driver.step() | nil
  def step(%{"type" => type, "id" => id} = item, dir)
      when type in ["commandExecution", "fileChange"] and is_binary(id),
      do: %{id: id, output: output(item), changes: changes(item, dir)}

  def step(item, _dir) when is_map(item), do: nil

  defp output(%{"type" => "commandExecution", "aggregatedOutput" => text}) when is_binary(text),
    do: text

  defp output(_item), do: nil

  @doc "The files a Codex item changed, `[]` for one that is no edit's good end."
  @spec changes(map(), String.t() | nil) :: [Change.t()]
  def changes(%{"type" => "fileChange", "changes" => changes} = item, dir)
      when is_list(changes) do
    if Codex.step_status(item["status"]) == "completed",
      do: for(one <- changes, patch?(one), do: patched(one, dir)),
      else: []
  end

  def changes(item, _dir) when is_map(item), do: []

  defp patch?(%{"path" => path, "diff" => diff}),
    do: is_binary(path) and path != "" and is_binary(diff)

  defp patch?(_), do: false

  # Codex gives a new file, and a deleted one, as its text rather than a diff.
  defp patched(%{"kind" => %{"type" => "add"}, "path" => path, "diff" => text}, dir),
    do: Change.file("added", path, nil, Change.added(text), dir)

  defp patched(%{"kind" => %{"type" => "delete"}, "path" => path, "diff" => text}, dir),
    do: Change.file("deleted", path, nil, Change.removed(text), dir)

  defp patched(%{"kind" => %{"move_path" => to}, "path" => path, "diff" => diff}, dir)
       when is_binary(to),
       do: Change.file("renamed", to, path, Change.unified(diff), dir)

  defp patched(%{"path" => path, "diff" => diff}, dir),
    do: Change.file("modified", path, nil, Change.unified(diff), dir)
end
