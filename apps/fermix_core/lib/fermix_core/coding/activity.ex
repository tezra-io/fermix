defmodule FermixCore.Coding.Activity do
  @moduledoc "A bounded view of a running turn. Native history is authoritative after the turn."
  require Logger
  alias FermixCore.Coding.Journal
  alias FermixCore.Memory.Repo

  @window 48
  @budget 28_000
  @empty %{seq: 0, floor: 0, items: []}
  @kinds ~w(progress plan tool command edit reply warning usage summary attachment compaction user)
  @fields ~w(kind text item_id phase status name files count total input output cached reasoning scope estimate digest
              category summary server)

  @spec append(map(), map()) :: map()
  def append(s, %{"kind" => kind} = event) when is_map(s) and kind in @kinds do
    item = Map.take(event, @fields)
    desktop = record(Map.get(s, :desktop, @empty), item)
    phone = mobile(Map.get(s, :phone, @empty), item)
    Map.merge(s, %{desktop: desktop, phone: phone})
  end

  def append(s, _) when is_map(s), do: s

  defp mobile(stream, %{"kind" => kind}) when kind in ["usage", "summary"], do: stream

  # A phone reads what kind of call ran, never its command, files or words.
  defp mobile(stream, %{"kind" => "command"} = item),
    do: record(stream, Map.drop(item, ["text", "files", "summary"]))

  defp mobile(stream, %{"kind" => kind} = item) when kind in ["edit", "tool"],
    do: record(stream, Map.drop(item, ["files", "summary"]))

  defp mobile(stream, item), do: record(stream, item)

  defp record(stream, item) do
    seq = stream.seq + 1
    {old, rest} = replace(stream.items, item)
    merged = coalesce(item, old) |> Map.put("seq", seq)

    row =
      if byte_size(Jason.encode!(merged)) > 16_384,
        do: %{"kind" => "gap", "seq" => seq},
        else: merged

    {items, dropped} = Enum.split([row | rest], @window)

    floor =
      case dropped do
        [] -> stream.floor
        [last] -> max(stream.floor, last["seq"])
      end

    %{seq: seq, items: items, floor: floor}
  end

  defp replace(items, %{"kind" => kind} = row) do
    key = row["item_id"]

    same = fn candidate ->
      candidate["kind"] == kind and
        (kind in ["usage", "progress"] or
           (is_binary(key) and candidate["item_id"] == key) or
           (kind == "reply" and is_nil(key) and candidate["phase"] == "partial"))
    end

    case Enum.split_with(items, same) do
      {[old | _], other} -> {old, other}
      {[], other} -> {nil, other}
    end
  end

  defp coalesce(%{"phase" => "delta", "text" => text} = item, old) when is_binary(text) do
    prefix = if old && old["phase"] == "partial", do: old["text"], else: ""
    merged = prefix <> text

    if byte_size(merged) <= 12_288 do
      %{item | "text" => merged, "phase" => "partial"}
    else
      item |> Map.put("phase", "partial") |> Map.put("truncated", true)
    end
  end

  defp coalesce(item, _old), do: item

  @spec position(map(), :phone | :desktop) :: non_neg_integer()
  def position(s, client) when is_map(s) and client in [:phone, :desktop],
    do: Map.get(s, client, @empty).seq

  @spec snapshot(map(), atom(), non_neg_integer()) :: map()
  def snapshot(s, client, after_seq)
      when client in [:phone, :desktop] and is_integer(after_seq) and after_seq >= 0 do
    stream = Map.get(s, client, @empty)
    rows = Enum.take_while(stream.items, &(&1["seq"] > after_seq))
    cards = for {_, c} <- s.cards, not Map.get(c, :answered, false), do: c.view
    pending = headers(cards)
    {visible, _} = Enum.reduce_while(rows, {[], byte_size(Jason.encode!(pending))}, &add/2)

    %{
      turn_id: s.r.turn_id,
      seq: stream.seq,
      items: visible,
      pending: pending,
      resync: after_seq > stream.seq or after_seq < stream.floor or length(visible) < length(rows)
    }
  end

  defp headers(cards) do
    if byte_size(Jason.encode!(cards)) <= 10_000 do
      cards
    else
      for card <- cards do
        card |> Map.take([:decision_id, :turn_id, :task_id, :kind]) |> Map.put(:must_open, true)
      end
    end
  end

  defp add(item, {acc, bytes} = state) do
    total = bytes + byte_size(Jason.encode!(item))
    if total > @budget, do: {:halt, state}, else: {:cont, {[item | acc], total}}
  end

  @spec progress(map(), map(), map()) :: :ok
  def progress(scope, r, positions) when is_map(scope) and is_map(r) and is_map(positions) do
    registry = Keyword.get(scope.opts, :registry, FermixCore.Coding.Registry)

    Registry.dispatch(registry, {:index, scope.home, scope.owner}, fn entries ->
      Enum.each(entries, fn {pid, client} ->
        notify(pid, client, scope.executor_id, r.task_id, positions)
      end)
    end)

    :ok
  end

  defp notify(pid, :watch, executor, task, positions) do
    send(pid, {:coding_feed, executor, task, Map.take(positions, [:phone, :desktop])})
  end

  defp notify(pid, client, executor, task, positions) when is_map_key(positions, client) do
    send(pid, {:coding_progress, executor, task, positions[client]})
  end

  defp notify(_pid, _client, _executor, _task, _positions), do: :not_following

  @spec publish(map(), map(), atom()) :: :ok
  def publish(scope, receipt, status)
      when is_map(scope) and is_map(receipt) and is_atom(status) do
    if scope[:repo] &&
         status in [
           :needs_input,
           :resolved,
           :stopping,
           :completed,
           :failed,
           :interrupted,
           :unknown
         ] do
      flush(scope)
    end

    announce(scope, {:coding_activity, scope.executor_id, receipt.task_id, status})
  end

  @spec announce(map(), tuple()) :: :ok
  def announce(scope, event) when is_map(scope) and is_tuple(event) do
    signal(scope.opts, {:index, scope.home, scope.owner}, event)
  end

  @spec signal(keyword(), term(), term()) :: :ok
  def signal(opts, key, event) when is_list(opts) do
    registry = Keyword.get(opts, :registry, FermixCore.Coding.Registry)

    if registry && Process.whereis(registry) do
      Registry.dispatch(registry, key, &notify_entries(&1, event))
    end

    :ok
  end

  defp notify_entries(entries, event), do: Enum.each(entries, fn {pid, _} -> send(pid, event) end)

  @spec committed(map()) :: :ok | {:error, term()}
  def committed(s) when is_map(s) do
    with {:ok, cursor} <- Repo.coding({:head, s}, server: s.repo) do
      :ok = signal(s.opts, :deliveries, :drain)
      announce(s, {:coding_cursor, s.executor_id, cursor})
    end
  end

  defp flush(scope) do
    case Journal.flush(scope, server: scope.repo) do
      {:ok, 0} -> :idle
      {:ok, _} -> committed(scope)
      {:error, reason} -> Logger.warning("Code notice delivery deferred: #{inspect(reason)}")
    end
  end
end
