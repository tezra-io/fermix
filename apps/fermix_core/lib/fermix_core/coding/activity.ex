defmodule FermixCore.Coding.Activity do
  @moduledoc "A bounded view of a running turn. Native history is authoritative after the turn."
  require Logger
  alias FermixCore.Coding.Journal

  @window 48
  @budget 44_000
  @kinds ~w(progress plan tool command edit output reply warning usage summary attachment compaction)

  @spec append(map(), map()) :: map()
  def append(%{seq: seq, items: items} = s, %{"kind" => kind} = event) when kind in @kinds do
    row =
      Map.take(event, ~w(kind text item_id phase status name files count input output digest))
      |> Map.put("seq", seq + 1)

    view =
      if byte_size(Jason.encode!(row)) > @budget,
        do: %{"kind" => "gap", "seq" => seq + 1},
        else: row

    %{s | items: Enum.take([view | items], @window), seq: seq + 1}
  end

  def append(s, _event) when is_map(s), do: s

  @spec snapshot(map(), atom(), non_neg_integer()) :: map()
  def snapshot(s, client, after_seq) when is_integer(after_seq) and after_seq >= 0 do
    rows = for row <- s.items, row["seq"] > after_seq, visible?(row, client), do: row
    visible = Enum.reduce_while(rows, {[], 0}, &add/2) |> elem(0)
    pending = for {_, card} <- s.cards, not Map.get(card, :answered, false), do: card.view

    %{
      turn_id: s.r.turn_id,
      seq: s.seq,
      items: visible,
      pending: cards(pending),
      resync: after_seq > s.seq or after_seq + @window < s.seq or length(visible) < length(rows)
    }
  end

  defp cards(pending) do
    if byte_size(Jason.encode!(pending)) <= 10_000 do
      pending
    else
      for card <- pending do
        card |> Map.take([:decision_id, :turn_id, :task_id, :kind]) |> Map.put(:must_open, true)
      end
    end
  end

  defp visible?(%{"kind" => kind}, :phone) when kind in ["summary", "usage"], do: false
  defp visible?(_, _), do: true

  defp add(item, {acc, bytes} = state) do
    total = bytes + byte_size(Jason.encode!(item))
    if total > @budget, do: {:halt, state}, else: {:cont, {[item | acc], total}}
  end

  @spec publish(map(), map(), atom()) :: :ok
  def publish(scope, receipt, status)
      when is_map(scope) and is_map(receipt) and is_atom(status) do
    if scope[:repo] &&
         status in [:needs_input, :resolved, :completed, :failed, :interrupted, :unknown] do
      flush(scope)
    end

    registry = Keyword.get(scope.opts, :registry, FermixCore.Coding.Registry)

    Registry.dispatch(registry, {:index, scope.home, scope.owner}, fn entries ->
      msg = {:coding_activity, scope.executor_id, receipt.task_id, status}
      Enum.each(entries, fn {pid, _} -> send(pid, msg) end)
    end)

    :ok
  end

  defp flush(scope) do
    case Journal.flush(scope, server: scope.repo) do
      {:ok, _} -> :flushed
      {:error, reason} -> Logger.warning("Code notice delivery deferred: #{inspect(reason)}")
    end
  end
end
