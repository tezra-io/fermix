defmodule FermixCore.Coding.Executor.CodexTurns do
  @moduledoc """
  A few turns of a Codex thread, newest first, as Codex reads its own thread
  back: each a map with its `id` and its `items` in the order they ran
  (`CodexReader`).
  """
  alias FermixCoding.Codex
  alias FermixCore.Coding.Executor.CodexReader
  alias FermixCore.Harness.Vendors

  @helper_pages 4
  # How many older pages are looked through for a turn, after newer ones
  # pushed it off the page it was on.
  @seek 3
  @limit 3

  @typedoc "The page read, its turns, and the cursor of the turns before them."
  @type page :: %{cursor: String.t() | nil, turns: [map()], older: String.t() | nil}

  @doc """
  The turns of the page at `cursor`, the newest without one. With `turn`
  they start at that turn, on the page it is now on. A `task` naming a
  helper reads that helper's own thread.
  """
  @spec read(map(), String.t() | nil, String.t() | nil, keyword()) ::
          {:ok, page()} | {:error, term()}
  def read(%{native_id: id} = task, cursor, turn, opts)
      when is_binary(id) and (is_binary(cursor) or is_nil(cursor)) and
             (is_binary(turn) or is_nil(turn)) and is_list(opts) do
    with {:ok, exe} <- Vendors.binary("codex", opts) do
      ask = &CodexReader.call(exe, &1, &2, opts)
      with {:ok, thread} <- thread(ask, task), do: page(ask, thread, cursor, turn, 0)
    end
  end

  def read(task, _cursor, _turn, opts) when is_map(task) and is_list(opts),
    do: {:error, :history_unavailable}

  defp page(_ask, _thread, _cursor, _turn, @seek), do: {:error, :stale_page}

  defp page(ask, thread, cursor, turn, n) do
    params = %{
      "threadId" => thread,
      "limit" => @limit,
      "sortDirection" => "desc",
      "itemsView" => "full",
      "cursor" => cursor
    }

    with {:ok, %{"data" => turns} = answer} when is_list(turns) <-
           ask.("thread/turns/list", params) do
      older = answer["nextCursor"]

      case {from(turns, turn), older} do
        {[], nil} when is_binary(turn) -> {:error, :stale_page}
        {[], older} when is_binary(turn) -> page(ask, thread, older, turn, n + 1)
        {turns, older} -> {:ok, %{cursor: cursor, turns: turns, older: older}}
      end
    else
      _ -> {:error, :history_unavailable}
    end
  end

  defp from(turns, nil), do: Enum.filter(turns, &turn?/1)
  defp from(turns, turn), do: turns |> from(nil) |> Enum.drop_while(&(&1["id"] != turn))

  defp turn?(%{"id" => id, "items" => items}), do: is_binary(id) and is_list(items)
  defp turn?(_), do: false

  defp thread(ask, %{helper: use, native_id: id}) when is_binary(use),
    do: helper_thread(ask, id, use, nil, 0)

  # Codex refuses to read a thread it has yet to write a rollout for; a
  # thread whose rollout this computer has seen is there to be read.
  defp thread(ask, %{native_id: id} = task) do
    case ask.("thread/read", %{threadId: id, includeTurns: false}) do
      {:ok, %{"thread" => %{"id" => ^id}}} -> {:ok, id}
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
        found -> {:ok, found["id"]}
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
