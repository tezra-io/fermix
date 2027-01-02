defmodule FermixCore.Coding.Executor.ClaudeRewind do
  @moduledoc """
  Where a Claude Code session goes on from when its owner goes back to one of their messages
  (`c:FermixCore.Coding.Harness.rewind_point/3`). Claude Code is told the last reply to keep,
  as it starts, so there is no place before a session's first message. The session itself goes
  back no further than its last compaction. A copy of it goes back to any reply.

  The message is looked for in the transcript, from its end back along the conversation it
  holds now (`ClaudeBranch`).
  """
  alias FermixCoding.Claude.Items
  alias FermixCore.Coding.Executor.ClaudeBranch
  alias FermixCore.Coding.Executor.ClaudeTranscript
  alias FermixCore.Coding.Harness

  # How far back a message is looked for.
  @far 268_435_456

  @doc "The place before the message whose item is `item`, `:rewind_unavailable` where none is."
  @spec point(map(), String.t(), keyword()) :: {:ok, Harness.point()} | {:error, term()}
  def point(%{native_id: id} = task, item, opts) when is_binary(item) and is_list(opts) do
    with {:ok, path} <- ClaudeTranscript.resolve(task, opts),
         {:ok, %{size: size}} <- File.lstat(path),
         {:ok, fd} <- :file.open(path, [:binary, :read, :raw]) do
      try do
        looked(fd, size, %{id: id, item: item, dir: task.cwd, copies: opts[:copies]})
      after
        :ok = :file.close(fd)
      end
    else
      _ -> {:error, :history_unavailable}
    end
  end

  defp looked(fd, size, wanted) do
    seen = %{answered?: false, turns: 0, message: nil, itself: true}

    case ClaudeBranch.back(fd, size, @far, seen, &look(&1, &2, wanted), :refused) do
      {:halt, {reply, seen}} -> {:ok, place(seen, reply)}
      {:start, %{message: id} = seen} when is_binary(id) -> {:ok, place(seen, nil)}
      {:error, :history_unavailable} -> {:error, :history_unavailable}
      _not_there_or_too_far -> {:error, :rewind_unavailable}
    end
  end

  defp place(seen, reply) do
    seen |> Map.take([:message, :turns, :itself]) |> Map.merge(%{to: reply, by: :launch})
  end

  defp look({:long, _stop}, seen, _wanted), do: {:cont, seen}

  defp look({_start, _stop, line}, seen, %{id: id} = wanted) do
    with true <- tells?(line), {:ok, %{"sessionId" => ^id} = row} <- Jason.decode(line) do
      met(row, seen, wanted)
    else
      _ -> {:cont, seen}
    end
  end

  # Only a message, a reply and a compaction's boundary say anything of a place. The rest of a
  # long session, its results above all, is told by its bytes.
  defp tells?(line) do
    ClaudeTranscript.said?(line) or
      :binary.match(line, [~s("assistant"), ~s("compact_boundary")]) != :nomatch
  end

  defp met(%{"isSidechain" => true}, seen, _wanted), do: {:cont, seen}

  defp met(%{"type" => "assistant", "uuid" => id}, %{message: met} = seen, _wanted)
       when is_binary(met) and is_binary(id),
       do: {:halt, {id, seen}}

  defp met(%{"type" => "system", "subtype" => "compact_boundary"}, seen, _wanted),
    do: {:cont, %{seen | itself: false}}

  # A turn between the message and the reply before it, one nobody answered, goes too.
  defp met(row, seen, wanted) do
    {opens?, answered?} = ClaudeTranscript.opens(row, seen.answered?)
    ids = if opens?, do: owners(row, wanted), else: []
    turns = if ids == [], do: seen.turns, else: seen.turns + 1
    message = if wanted.item in ids, do: row["uuid"], else: seen.message
    {:cont, %{seen | answered?: answered?, turns: turns, message: message}}
  end

  # The items of a row that are its owner's own words, and not another session's.
  defp owners(row, %{dir: dir, copies: copies}) do
    for %{kind: "user", item_id: id} = item <-
          Items.items(row, :desktop, %{dir: dir, copies: copies}),
        not is_map_key(item, :from),
        do: id
  end
end
