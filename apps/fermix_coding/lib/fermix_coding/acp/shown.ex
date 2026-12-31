defmodule FermixCoding.Acp.Shown do
  @moduledoc """
  What a turn of an ACP session shows while it runs: its records (`FermixCoding.Acp.Records`)
  as events, a reply as its words come, and nothing twice. The program repeats all it said
  of a call with each change to it.
  """
  alias FermixCoding.Acp.Items
  alias FermixCoding.Acp.Records
  alias FermixCoding.Driver

  @doc """
  Before the turn has shown anything: that it has not said it started, the plan that waits
  for that, whether the last thing it said is that it thinks, and what each open record,
  by its place, last showed.
  """
  @spec new() :: map()
  def new, do: %{begun: false, plan: nil, thinking: false, shown: %{}}

  @doc """
  What changed in the turn's records. The owner's message is left out, which the engine
  shows itself where the program says it again.
  """
  @spec shown(map(), [Records.change()]) :: {:ok, map(), [Driver.action()]}
  def shown(s, changes) do
    {said, s} =
      changes
      |> Enum.reject(&match?(%{"role" => "user"}, elem(&1, 1)))
      |> Enum.flat_map_reduce(s, &change/2)

    {:ok, s, said}
  end

  @doc """
  What the turn still had open as it ended, shown as it stands. A turn that ended before the
  program said anything says here that it started: until then the engine does not show the
  message it ran for.
  """
  @spec settled(map()) :: {map(), [Driver.action()]}
  def settled(%{stage: stage} = s) when stage in [:running, :stopping] do
    {records, changes} = Records.close(s.records)
    {:ok, s, last} = shown(%{s | records: records}, changes)
    {left, s} = if s.begun, do: {[], s}, else: begun(s, nil)
    {s, last ++ left}
  end

  def settled(s), do: {s, []}

  # A plan has no ID to name the turn by.
  defp change({:ended, %{"type" => "plan"} = plan}, %{begun: false} = s),
    do: {[], %{s | plan: plan}}

  defp change(change, %{begun: false} = s) do
    {started, s} = begun(s, elem(change, 1)["id"])
    {said, s} = change(change, s)
    {started ++ said, s}
  end

  # That it thinks is shown once until something else is, and never what.
  defp change({_, %{"type" => "thought"}}, %{thinking: true} = s), do: {[], s}

  defp change({_, %{"type" => "thought"}}, s),
    do: {[Driver.item("progress", %{"phase" => "thinking"})], %{s | thinking: true}}

  # Words that go on after a call go on from what is shown, and stand there whole. Any
  # others come as they are said.
  defp change({:grew, %{"at" => at} = message, _more}, s) when is_map_key(s.shown, at),
    do: stands(s, message, "final")

  defp change({:grew, message, more}, s) do
    {text, _cut?} = FermixCoding.Items.whole(more)
    piece = %{kind: "reply", text: text, phase: "delta"}
    piece = if id = message["id"], do: Map.put(piece, :item_id, id), else: piece
    {[Driver.projected(piece)], %{s | thinking: false}}
  end

  defp change({:stands, %{"type" => "message"} = message}, s), do: stands(s, message, "final")
  defp change({:stands, call}, s), do: stands(s, call, "started")

  defp change({:ended, record}, s) do
    {said, s} = stands(s, record, "final")
    {said, %{s | shown: Map.delete(s.shown, record["at"])}}
  end

  defp stands(s, %{"at" => at} = record, phase) do
    items =
      for item <- Items.items(record, :desktop, %{dir: s.cwd}), do: Map.put(item, :phase, phase)

    if s.shown[at] == items,
      do: {[], s},
      else:
        {Enum.map(items, &Driver.projected/1),
         %{s | shown: Map.put(s.shown, at, items), thinking: false}}
  end

  # A turn is named by the first thing the program says in it, so that the session read
  # back names it the same: a message of the owner's has no ID there. What the program gave
  # no ID gets a name for this turn alone.
  defp begun(s, id) do
    started = %{"type" => "started", "native_turn" => id || Driver.token(), "model" => s.model}
    {held, s} = held(%{s | begun: true, plan: nil}, s.plan)
    {[{:event, started} | held], s}
  end

  defp held(s, nil), do: {[], s}
  defp held(s, plan), do: change({:ended, plan}, s)
end
