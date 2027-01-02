defmodule FermixTestSupport.PaperDriver do
  @moduledoc """
  The driver of `FermixTestSupport.PaperHarness`, whose program runs one turn, with its
  message on its command line, and ends. It is told nothing meanwhile, so this driver takes
  no control: it reads the sheet's records as the program prints them, after the one that
  names the sheet.

  A record has the names Codex gives its own, on purpose, so that a sheet read by another
  harness's driver shows that harness's items, and a test sees it.
  """

  @behaviour FermixCoding.Driver

  alias FermixCoding.Change
  alias FermixCoding.Driver
  alias FermixCoding.Items

  @limits %{"quota" => :quota, "rate_limited" => :rate_limited}

  @impl true
  def new(spec), do: %{stage: :opening, sheet: spec["sheet"]}

  # The first record names the sheet, which is the one it was asked to go on with.
  @impl true
  def native(%{stage: :opening} = s, %{"type" => "sheet", "id" => id, "by" => model})
      when is_binary(id) do
    if s.sheet in [nil, id],
      do: {:ok, %{s | stage: :bound}, [event("bound", %{"native_id" => id, "model" => model})]},
      else: Driver.refused(:binding_mismatch, "opened another sheet")
  end

  def native(%{stage: :bound} = s, %{"type" => "folding", "turn" => id}),
    do: {:ok, %{s | stage: :folding}, [event("started", %{"native_turn" => id})]}

  def native(%{stage: :folding} = s, %{"type" => "folded"}),
    do: {:ok, %{s | stage: :done}, [event("result", %{"outcome" => "completed"})]}

  # There is no more paper, or its maker takes no more sheets so soon.
  def native(%{stage: :folding} = s, %{"type" => "spent", "word" => word, "why" => why}),
    do: Driver.failed(s, Map.fetch!(@limits, word), why)

  def native(%{stage: :folding} = s, record),
    do: {:ok, s, Enum.map(items(record, :desktop, %{}), &live/1)}

  def native(s, %{"type" => type}),
    do: Driver.refused(:unexpected_turn, "#{Driver.named(type)} while #{s.stage}")

  defp event(type, fields), do: {:event, Map.put(fields, "type", type)}

  # Paper says each message whole, once.
  defp live(%{kind: "reply"} = item), do: Driver.projected(Map.put(item, :phase, "final"))
  defp live(item), do: Driver.projected(item)

  # A program that runs once is stopped by its end. One that was asked to stop here instead
  # would seem to have ended well, and a test sees that.
  @impl true
  def control(s, %{"type" => "interrupt"}),
    do: {:ok, s, [event("result", %{"outcome" => "completed"})]}

  def control(_state, _control), do: {:error, :invalid_control}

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
    do: for(line <- summary, do: %{kind: "summary", text: line, item_id: "sheet-#{id}-#{line}"})

  defp shown(%{"type" => "commandExecution", "id" => id, "command" => command}),
    do: [
      %{kind: "command", command: "paper " <> command, category: "run", item_id: "sheet-" <> id}
    ]

  defp shown(%{"type" => "fileChange"} = record) do
    %{id: id, changes: changes} = step(record, nil)
    [Items.changed(%{kind: "files", category: "edit", item_id: id}, changes)]
  end

  defp shown(%{"type" => "torn", "id" => id, "why" => why}) do
    torn = %{kind: "warning", status: "failed", failure: "native_error", vendor_message: why}
    [Map.put(torn, :item_id, "sheet-" <> id)]
  end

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
