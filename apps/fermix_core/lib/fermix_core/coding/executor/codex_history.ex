defmodule FermixCore.Coding.Executor.CodexHistory do
  @moduledoc """
  A Codex session's history (`FermixCore.Coding.Harness`), as Codex reads its own thread
  back (`CodexItems`). A place in it is an item's, or the cursor of the step to go on
  with. Its tail watches the rollout, the file Codex appends to as each step finishes, and
  asks Codex for the items after the last one read once that has grown.
  """
  alias FermixCore.Coding.Executor.CodexItems
  alias FermixCore.Coding.Executor.HistoryPage
  alias FermixCore.Coding.Executor.HistoryRecord
  alias FermixCore.Coding.Executor.Watcher
  alias FermixCore.Coding.Store.Segments

  # How many steps of a Codex thread a page reads to fill itself: most of what
  # an agent does shows something, but nothing says that any of a step does.
  @page_steps 8

  @typedoc "Where a tail reads on from: how far the rollout was read, and what the thread held."
  @type position :: {non_neg_integer(), CodexItems.mark()}

  @doc """
  The page that ends at `from`. Codex reads a new thread back only once it wrote the
  thread's rollout: until then it is `:unwritten` (`CodexItems.open/2`).
  """
  @spec page(map(), map() | nil, pos_integer(), keyword()) ::
          {:ok, HistoryPage.t(), map() | nil} | {:error, term()}
  def page(task, from, limit, opts) do
    with {:ok, at, part} <- place(from),
         {:ok, thread, step} <- step_at(task, at, opts),
         do: filled(thread, step, task, {HistoryPage.new(), part}, limit)
  end

  defp place(nil), do: {:ok, nil, nil}

  defp place(%{"at" => at, "part" => part}) when is_nil(part) or is_integer(part),
    do: if(place?(at), do: {:ok, at, part}, else: {:error, :stale_page})

  defp place(_another), do: {:error, :stale_page}

  defp place?([cursor]), do: is_binary(cursor)
  defp place?([_cursor, turn, id]), do: is_binary(turn) and is_binary(id)
  defp place?(_), do: false

  # The first page after an anchor starts with the step the anchor read.
  defp step_at(task, at, opts) do
    case {at, opts[:read]} do
      {nil, {thread, step}} -> {:ok, thread, step}
      _ -> opened(task, at, opts)
    end
  end

  defp opened(task, at, opts) do
    with {:ok, thread} <- CodexItems.open(task, opts),
         {:ok, step} <- step(thread, at),
         do: {:ok, thread, step}
  end

  defp step(thread, nil), do: CodexItems.newest(thread)
  defp step(thread, [cursor]), do: CodexItems.older(thread, cursor)
  defp step(thread, place), do: CodexItems.from(thread, place)

  # The way back through a Codex thread: a step at a time until the page is
  # full, the thread starts or `@page_steps` were read. Of the first item only
  # its first `part` items are still to come.
  defp filled(thread, step, task, filled, limit, steps \\ 1) do
    {next, page} = taken(step.items, task, filled, limit)

    cond do
      next ->
        {:ok, page, next}

      is_nil(step.older) ->
        {:ok, page, nil}

      steps == @page_steps or page.count >= limit ->
        {:ok, page, %{at: [step.older], part: nil}}

      true ->
        with {:ok, step} <- CodexItems.older(thread, step.older),
             do: filled(thread, step, task, {page, nil}, limit, steps + 1)
    end
  end

  defp taken([], _task, {page, _part}, _limit), do: {nil, page}

  defp taken([{place, _item} = entry | older], task, {page, part}, limit) do
    shown = shown(task, entry)
    shown = if part, do: Enum.take(shown, part), else: shown

    case HistoryPage.take(page, shown, nil, limit) do
      {0, page} -> taken(older, task, {page, nil}, limit)
      {left, page} -> {%{at: place, part: left}, page}
    end
  end

  # One Codex item as this client's history page shows it, in its turn.
  defp shown(task, {[_cursor, turn, _id] = place, item}),
    do: task |> HistoryRecord.items(item, place) |> HistoryPage.in_turn(turn(task, turn))

  defp turn(%{helper: use}, _) when is_binary(use), do: nil
  defp turn(task, turn), do: Segments.reference(task.task_id, turn)

  @doc "Where a tail starts: at the end of the rollout, and after the thread's newest item."
  @spec anchor(map(), keyword()) ::
          {:ok, position(), String.t(), {CodexItems.thread(), CodexItems.step()}}
          | {:error, term()}
  def anchor(%{source_path: path} = task, opts) when is_binary(path) do
    with {:ok, rollout} <- rollout(path, opts),
         {:ok, %{size: size}} <- File.lstat(rollout),
         {:ok, thread} <- CodexItems.open(task, opts),
         {:ok, step} <- CodexItems.newest(thread) do
      {:ok, {size, CodexItems.mark(thread, step)}, rollout, {thread, step}}
    end
  end

  def anchor(_task, _opts), do: {:error, :history_unavailable}

  defp rollout(path, opts) do
    with {:ok, physical} <- Watcher.check(Watcher.source(%{vendor: "codex"}, opts), path),
         {:ok, %{type: :regular}} <- File.lstat(physical) do
      {:ok, physical}
    else
      _ -> {:error, :history_unavailable}
    end
  end

  @doc """
  What the session wrote after `position`, read back from the newest item to the last one
  read. Another app-server reads a turn still running elsewhere as interrupted, so this
  keeps a turn's items, never its status.
  """
  @spec since(map(), position(), keyword()) :: {:ok, [map()], position()} | {:error, term()}
  def since(%{source_path: path} = task, {offset, mark}, opts) when is_integer(offset) do
    with {:ok, %{size: size}} <- File.lstat(path),
         {:ok, thread} <- CodexItems.open(task, opts),
         {:ok, new, mark} <- CodexItems.since(thread, mark) do
      {:ok, new |> Enum.reverse() |> Enum.flat_map(&shown(task, &1)), {size, mark}}
    end
  end

  @doc "The item a page read at `place`: it keeps its turn and its ID."
  @spec record(map(), term(), keyword()) :: {:ok, map()} | {:error, term()}
  def record(task, [_cursor, _turn, _id] = place, opts) do
    with {:ok, thread} <- CodexItems.open(task, opts),
         {:ok, %{items: [{_place, item} | _]}} <- CodexItems.from(thread, place),
         do: {:ok, item}
  end

  def record(_task, _place, _opts), do: {:error, :stale_page}
end
