defmodule FermixTestSupport.PaperDriver do
  @moduledoc """
  The driver of `FermixTestSupport.PaperHarness`. It runs no turn: it says what one record
  of a sheet shows. A record has the names Codex gives its own, on purpose, so that a
  sheet read by another harness's driver shows that harness's items, and a test sees it.
  """

  @behaviour FermixCoding.Driver

  alias FermixCoding.Change
  alias FermixCoding.Driver
  alias FermixCoding.Items

  @impl true
  def new(spec), do: Map.put(spec, :stage, :done)

  @impl true
  def native(_state, _message), do: Driver.refused(:unexpected_turn, "paper runs no turn")

  @impl true
  def control(state, %{"type" => type}), do: Driver.rejected(state, type)

  @impl true
  def inline_picture_bytes, do: nil

  @impl true
  def oversized(state), do: {:ok, state, []}

  @impl true
  def exited(state), do: {:ok, state, []}

  @impl true
  def items(record, audience, _place), do: record |> shown() |> Items.shown(audience)

  defp shown(%{"type" => "agentMessage", "id" => id, "text" => text}),
    do: for(item <- Items.text("reply", text), do: Map.put(item, :item_id, "sheet-" <> id))

  # Two items of one record, so that a page can end between them.
  defp shown(%{"type" => "reasoning", "id" => id, "summary" => summary}),
    do: for(line <- summary, do: %{kind: "note", text: line, item_id: "sheet-#{id}-#{line}"})

  defp shown(%{"type" => "commandExecution", "id" => id, "command" => command}),
    do: [%{kind: "command", command: "paper " <> command, item_id: "sheet-" <> id}]

  defp shown(%{"type" => "fileChange"} = record) do
    %{id: id, changes: changes} = step(record, nil)
    [Items.changed(%{kind: "files", item_id: id}, changes)]
  end

  defp shown(%{"type" => "torn", "id" => id, "why" => why}),
    do: [
      %{kind: "warning", failure: "native_error", vendor_message: why, item_id: "sheet-" <> id}
    ]

  defp shown(_told_elsewhere), do: []

  @impl true
  def step(%{"type" => "commandExecution", "id" => id, "aggregatedOutput" => said}, _dir),
    do: %{id: "sheet-" <> id, output: "paper: " <> said, changes: []}

  def step(%{"type" => "fileChange", "id" => id, "changes" => changes}, dir) do
    files =
      for %{"path" => path, "diff" => text} <- changes,
          do: Change.file("added", path, nil, Change.added(text), dir)

    %{id: "sheet-" <> id, output: nil, changes: files}
  end

  def step(_record, _dir), do: nil
end
