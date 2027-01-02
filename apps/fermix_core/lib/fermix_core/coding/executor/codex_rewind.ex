defmodule FermixCore.Coding.Executor.CodexRewind do
  @moduledoc """
  Where a Codex thread goes on from when its owner goes back to one of their messages
  (`c:FermixCore.Coding.Harness.rewind_point/3`). Codex names the place by the turn that goes
  first, so there is one before a thread's first message too. It takes a thread back where it
  keeps it item by item (`paginated`), and only copies one it keeps in the earlier way.

  The message is looked for from the thread's end back, a step at a time, as Codex reads its
  own thread (`CodexItems`).

  A Codex that does not say how it keeps a thread is from before it could go back. It would
  copy the whole thread, and not say that it knows of no place, so it is given none.
  """
  alias FermixCoding.Codex.Items
  alias FermixCore.Coding.Executor.CodexItems
  alias FermixCore.Coding.Harness

  # How many steps back a message is looked for, ten thousand items.
  @steps 400

  @doc "The place before the message whose item is `item`, `:rewind_unavailable` where none is."
  @spec point(map(), String.t(), keyword()) :: {:ok, Harness.point()} | {:error, term()}
  def point(task, item, opts) when is_map(task) and is_binary(item) and is_list(opts) do
    seen = %{item: item, copies: opts[:copies], turn: nil, opened: [], turns: 0}

    with {:ok, %{kept: kept} = thread} when is_binary(kept) <- CodexItems.open(task, opts),
         {:ok, step} <- CodexItems.newest(thread),
         {:ok, turn, turns} <- back(thread, step, seen, @steps) do
      {:ok, %{message: turn, to: turn, by: :driver, itself: thread.paged?, turns: turns}}
    else
      {:ok, %{kept: nil}} -> {:error, :rewind_unavailable}
      {:error, reason} -> {:error, reason}
    end
  end

  defp back(_thread, _step, _seen, 0), do: {:error, :rewind_unavailable}

  defp back(thread, step, seen, left) do
    case Enum.reduce_while(step.items, seen, &look/2) do
      {:found, turn, turns} -> {:ok, turn, turns}
      seen -> further(thread, step.older, seen, left)
    end
  end

  defp further(_thread, nil, seen, _left) do
    case over(seen) do
      {:found, turn, turns} -> {:ok, turn, turns}
      _not_there -> {:error, :rewind_unavailable}
    end
  end

  defp further(thread, older, seen, left) do
    with {:ok, step} <- CodexItems.older(thread, older),
         do: back(thread, step, seen, left - 1)
  end

  defp look({[_cursor, turn, _id], item}, %{turn: turn} = seen),
    do: {:cont, %{seen | opened: said(item, seen) || seen.opened}}

  # An item of an earlier turn: all of the one before it was read.
  defp look({[_cursor, turn, _id], item}, seen) do
    case over(seen) do
      {:found, _turn, _turns} = found -> {:halt, found}
      seen -> {:cont, %{seen | turn: turn, opened: said(item, seen) || []}}
    end
  end

  # A turn opens at its first message. One sent into it as it ran is no place to go back to.
  defp over(%{opened: []} = seen), do: seen

  defp over(%{opened: ids, turns: turns} = seen) do
    if seen.item in ids, do: {:found, seen.turn, turns + 1}, else: %{seen | turns: turns + 1}
  end

  # The items of a message that are its owner's own words, `[]` for another session's, and nil
  # for what is no message.
  defp said(%{"type" => "userMessage"} = item, %{copies: copies}) do
    for %{kind: "user", item_id: id} = shown <- Items.items(item, :desktop, %{copies: copies}),
        not is_map_key(shown, :from),
        do: id
  end

  defp said(_item, _seen), do: nil
end
