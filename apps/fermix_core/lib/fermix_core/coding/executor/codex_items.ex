defmodule FermixCore.Coding.Executor.CodexItems do
  @moduledoc """
  A Codex thread's items, newest first, a step at a time, as Codex reads its
  own thread back (`CodexReader`).

  Codex keeps a thread in one of two ways and says which. A `paginated` one is
  kept item by item and read so here: a turn can hold thousands of items and
  tens of megabytes, and a step costs the same wherever it is. A `legacy` one,
  from before Codex kept items, is replayed whole for every read and given in
  whole turns.

  A place names one item for good: the cursor of the step it was read in, its
  turn and its ID. The newest item has no step to name, because what is written
  next would push it off that step, so it is read alone, and its place holds
  Codex's own cursor back to it with the cursor of what is older.
  """
  alias FermixCoding.Codex
  alias FermixCore.Coding.Executor.CodexReader
  alias FermixCore.Harness.Vendors

  @helper_pages 4
  # The items of one step, and the turns of one where Codex gives only those.
  @items 25
  @turns 3
  # How many steps are looked through for an item of a legacy thread, after
  # newer turns pushed it off the step it was on.
  @seek 3
  # How many steps are read back to what was the newest item.
  @back 8

  @typep cursor :: String.t() | nil
  @type place :: [cursor() | [cursor()] | String.t()]
  @typedoc "Items with their places, newest first, and the cursor of those before them."
  @type step :: %{items: [{place(), map()}], older: cursor()}
  @type thread :: %{
          id: String.t(),
          kept: String.t() | nil,
          paged?: boolean(),
          ask: (String.t(), map() -> {:ok, term()} | {:error, term()})
        }
  @typedoc "What a thread held at its end, to tell what came after it."
  @type mark :: [String.t()] | nil | MapSet.t(non_neg_integer())

  @doc "The thread of a `task`, or the helper's own when the task names one."
  @spec open(map(), keyword()) :: {:ok, thread()} | {:error, term()}
  def open(%{native_id: id} = task, opts) when is_binary(id) and is_list(opts) do
    with {:ok, exe} <- Vendors.binary("codex", opts),
         ask = &CodexReader.call(exe, &1, &2, opts),
         {:ok, thread} <- thread(ask, task) do
      kept = thread["historyMode"]
      {:ok, %{id: thread["id"], kept: kept, paged?: kept == "paginated", ask: ask}}
    end
  end

  def open(task, opts) when is_map(task) and is_list(opts), do: {:error, :history_unavailable}

  @doc "The thread's newest step: its newest item, or its newest turns."
  @spec newest(thread()) :: {:ok, step()} | {:error, term()}
  def newest(%{paged?: true} = thread) do
    with {:ok, page} <- items(thread, "desc", nil, 1) do
      older = page["nextCursor"]
      {:ok, %{items: placed(page, [page["backwardsCursor"], older]), older: older}}
    end
  end

  def newest(thread) when is_map(thread), do: turns(thread, nil)

  @doc "The step before `cursor`, an earlier step's `older`."
  @spec older(thread(), String.t()) :: {:ok, step()} | {:error, term()}
  def older(%{paged?: true} = thread, cursor) when is_binary(cursor) do
    with {:ok, page} <- items(thread, "desc", cursor, @items),
         do: {:ok, %{items: placed(page, cursor), older: page["nextCursor"]}}
  end

  def older(thread, cursor) when is_map(thread) and is_binary(cursor), do: turns(thread, cursor)

  @doc "The step that starts with the item at `place`, `:stale_page` once it is gone."
  @spec from(thread(), place()) :: {:ok, step()} | {:error, term()}
  def from(%{paged?: true} = thread, [[back, older], _turn, _id] = place) when is_binary(back) do
    with {:ok, page} <- items(thread, "asc", back, 1),
         do: found(%{items: placed(page, [back, older]), older: older}, place)
  end

  def from(%{paged?: true} = thread, [cursor, _turn, _id] = place) when is_binary(cursor),
    do: with({:ok, step} <- older(thread, cursor), do: found(step, place))

  def from(%{paged?: false} = thread, [cursor, _turn, _id] = place)
      when is_binary(cursor) or is_nil(cursor),
      do: seek(thread, cursor, place, @seek)

  def from(thread, place) when is_map(thread) and is_list(place), do: {:error, :stale_page}

  defp seek(_thread, _cursor, _place, 0), do: {:error, :stale_page}

  defp seek(thread, cursor, place, left) do
    with {:ok, step} <- turns(thread, cursor) do
      case {found(step, place), step.older} do
        {{:error, :stale_page}, older} when is_binary(older) ->
          seek(thread, older, place, left - 1)

        {found, _older} ->
          found
      end
    end
  end

  defp found(step, [_, turn, id]) do
    case Enum.drop_while(step.items, fn {[_, t, i], _item} -> {t, i} != {turn, id} end) do
      [] -> {:error, :stale_page}
      items -> {:ok, %{step | items: items}}
    end
  end

  @doc "What tells a later `since/2` which items came after this newest step."
  @spec mark(thread(), step()) :: mark()
  def mark(%{paged?: true}, %{items: []}), do: nil
  def mark(%{paged?: true}, %{items: [{[_, turn, id], _item} | _]}), do: [turn, id]
  def mark(_legacy, %{items: items}), do: MapSet.new(items, &held/1)

  @doc """
  The items written since `mark`, newest first, and the mark they leave. A
  paginated thread's items never change once written, so its newest are read
  back to the marked one, and one no longer there, or further back than a tail
  reads, is `:stale_page`. A legacy thread's newest turns are read again, and
  those items count that are new or read differently.
  """
  @spec since(thread(), mark()) :: {:ok, [{place(), map()}], mark()} | {:error, term()}
  def since(%{paged?: true} = thread, mark) when is_list(mark) or is_nil(mark) do
    with {:ok, step} <- newest(thread),
         {:ok, new} <- back_to(thread, step, mark, [], @back),
         do: {:ok, new, mark(thread, step)}
  end

  def since(%{paged?: false} = thread, %MapSet{} = mark) do
    with {:ok, step} <- turns(thread, nil),
         do: {:ok, Enum.reject(step.items, &(held(&1) in mark)), mark(thread, step)}
  end

  def since(thread, _mark) when is_map(thread), do: {:error, :stale_page}

  defp held({[_cursor, turn, _id], item}), do: :erlang.phash2({turn, item})

  defp back_to(_thread, _step, _mark, _new, 0), do: {:error, :stale_page}

  defp back_to(thread, step, mark, new, left) do
    {fresh, met} = Enum.split_while(step.items, fn {[_, turn, id], _} -> [turn, id] != mark end)
    new = new ++ fresh

    cond do
      met != [] ->
        {:ok, new}

      is_nil(step.older) and is_nil(mark) ->
        {:ok, new}

      is_nil(step.older) ->
        {:error, :stale_page}

      true ->
        with {:ok, step} <- older(thread, step.older),
             do: back_to(thread, step, mark, new, left - 1)
    end
  end

  # Codex leaves out the pictures in a message or a result, which no page shows.
  defp items(thread, direction, cursor, limit) do
    listed(thread, "thread/items/list", %{
      "threadId" => thread.id,
      "cursor" => cursor,
      "limit" => limit,
      "sortDirection" => direction,
      "deferImages" => true
    })
  end

  defp placed(%{"data" => entries}, cursor) do
    for %{"turnId" => turn, "item" => %{"id" => id} = item} <- entries,
        is_binary(turn) and is_binary(id),
        do: {[cursor, turn, id], item}
  end

  defp turns(thread, cursor) do
    params = %{
      "threadId" => thread.id,
      "limit" => @turns,
      "sortDirection" => "desc",
      "itemsView" => "full",
      "cursor" => cursor
    }

    with {:ok, %{"data" => turns} = page} <- listed(thread, "thread/turns/list", params) do
      items =
        for %{"id" => turn, "items" => items} when is_binary(turn) and is_list(items) <- turns,
            %{"id" => id} = item when is_binary(id) <- Enum.reverse(items),
            do: {[cursor, turn, id], item}

      {:ok, %{items: items, older: page["nextCursor"]}}
    end
  end

  defp listed(thread, method, params) do
    case thread.ask.(method, params) do
      {:ok, %{"data" => rows} = page} when is_list(rows) -> {:ok, page}
      {:error, {:start, reason}} -> {:error, reason}
      _ -> {:error, :history_unavailable}
    end
  end

  defp thread(ask, %{helper: use, native_id: id}) when is_binary(use),
    do: helper_thread(ask, id, use, nil, 0)

  # Codex refuses to read a thread it has yet to write a rollout for; a
  # thread whose rollout this computer has seen is there to be read.
  defp thread(ask, %{native_id: id} = task) do
    case ask.("thread/read", %{threadId: id, includeTurns: false}) do
      {:ok, %{"thread" => %{"id" => ^id} = thread}} -> {:ok, thread}
      {:error, {:start, reason}} -> {:error, reason}
      {:error, :rpc_rejected} -> refused(task)
      _ -> {:error, :history_unavailable}
    end
  end

  defp refused(%{source_path: nil}), do: {:error, :unwritten}
  defp refused(_task), do: {:error, :history_unavailable}

  # A Codex helper is a thread its session spawned, named by a digest of
  # its ID, looked for among the session's helpers a page at a time.
  defp helper_thread(_ask, _id, _use, _cursor, @helper_pages), do: {:error, :history_unavailable}

  defp helper_thread(ask, id, use, cursor, n) do
    params = %{parentThreadId: id, limit: 100, cursor: cursor}

    with {:ok, %{"data" => threads} = page} when is_list(threads) <- ask.("thread/list", params) do
      found = Enum.find(threads, &helper?(&1, id, use))
      more = page["nextCursor"]

      cond do
        found -> {:ok, found}
        is_binary(more) -> helper_thread(ask, id, use, more, n + 1)
        true -> {:error, :history_unavailable}
      end
    else
      {:error, {:start, reason}} -> {:error, reason}
      _ -> {:error, :history_unavailable}
    end
  end

  defp helper?(%{"id" => thread, "parentThreadId" => id}, id, use) when is_binary(thread),
    do: Codex.helper_id(thread) == use

  defp helper?(_, _, _), do: false
end
