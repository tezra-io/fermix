defmodule FermixCore.Coding.History do
  @moduledoc "Read a bounded native page on demand. This interface has no launch or approval actions."
  alias FermixCore.Coding.CodexRPC
  alias FermixCore.Coding.Items
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Transcript
  alias FermixCore.Coding.Watcher
  alias FermixCore.Harness.Vendors

  @window 524_288
  @budget 28_000
  @spec page(map(), :phone | :desktop, map(), keyword()) :: {:ok, map()} | {:error, term()}
  def page(task, client, request, opts)
      when is_map(task) and client in [:phone, :desktop] and is_map(request) and is_list(opts) do
    with {:ok, offset} <- cursor(task, request["cursor"]),
         {:ok, items} <- read(task, client, offset, opts) do
      slice(items, task, Map.get(request, "limit", 50))
    end
  end

  defp cursor(%{agent: "claude"}, nil), do: {:ok, 0}
  defp cursor(%{agent: "codex"}, nil), do: {:ok, {nil, 0}}

  defp cursor(task, token) when is_binary(token) and byte_size(token) <= 1024 do
    with {:ok, bytes} <- Base.url_decode64(token, padding: false),
         {:ok, [index, signature]} <- Jason.decode(bytes),
         true <- signature == signature(task, index) do
      position(task.agent, index)
    else
      _ -> {:error, :stale_page}
    end
  end

  defp cursor(_, _), do: {:error, :stale_page}
  defp position("claude", n) when is_integer(n) and n >= 0, do: {:ok, n}

  defp position("codex", [cursor, n])
       when (is_binary(cursor) or is_nil(cursor)) and is_integer(n) and n >= 0,
       do: {:ok, {cursor, n}}

  defp position(_, _), do: {:error, :stale_page}

  defp token(_task, nil), do: nil

  defp token(task, index),
    do: Base.url_encode64(Jason.encode!([index, signature(task, index)]), padding: false)

  defp signature(task, index),
    do:
      Protocol.digest(%{
        id: task.native_id,
        task: task.task_id,
        rev: task[:revision],
        offset: index
      })

  defp read(
         %{agent: "claude", source_path: nil, native_id: id, cwd: cwd} = task,
         client,
         offset,
         opts
       )
       when is_binary(id) and is_binary(cwd) do
    with {:ok, path} <- Transcript.resolve(task, opts),
         do: claude(task, path, client, offset, opts)
  end

  defp read(%{agent: "claude", source_path: path} = task, client, offset, opts)
       when is_binary(path),
       do: claude(task, path, client, offset, opts)

  defp read(%{agent: "codex", native_id: id} = task, client, {cursor, skip}, opts)
       when is_binary(id) do
    with {:ok, exe} <- Vendors.binary("codex", opts),
         {:ok, conn} <- CodexRPC.open(exe, opts) do
      try do
        read_codex(conn, task, client, cursor, skip)
      after
        CodexRPC.close(conn)
      end
    end
  end

  defp read(_, _, _, _), do: {:error, :history_unavailable}

  defp claude(task, path, client, offset, opts) do
    source = Transcript.source(opts)

    with {:ok, %{type: :regular, size: size}} <- File.lstat(path),
         {:ok, physical} <- Watcher.check(source, path),
         true <- Path.basename(physical, ".jsonl") == task.native_id,
         {:ok, io} <- :file.open(physical, [:binary, :read, :raw]) do
      try do
        read_file(io, task, client, offset, size)
      after
        :ok = :file.close(io)
      end
    else
      _ -> {:error, :history_unavailable}
    end
  end

  defp read_file(_fd, _, _, offset, size) when offset > size, do: {:error, :stale_page}
  defp read_file(_fd, _, _, offset, size) when offset == size, do: {:ok, {[], nil}}

  defp read_file(fd, task, client, offset, size) do
    with {:ok, data} <- :file.pread(fd, offset, min(size - offset, @window)) do
      complete = data |> :binary.split("\n", [:global]) |> Enum.drop(-1)

      {records, after_line} =
        Enum.map_reduce(complete, offset, fn line, pos ->
          {{pos, line}, pos + byte_size(line) + 1}
        end)

      native_page(records, task, client, after_line, size)
    else
      _ -> {:error, :history_unavailable}
    end
  end

  defp native_page([], _task, _client, _after, _size), do: {:error, :partial_history}

  defp native_page(records, task, client, after_line, size) do
    entries =
      for {position, line} <- records,
          {:ok, %{"sessionId" => id} = row} <- [Jason.decode(line)],
          id == task.native_id,
          projected = Items.claude(row, client),
          projected != [],
          do: {position, projected}

    {:ok, {entries, if(after_line < size, do: after_line)}}
  end

  defp read_codex(conn, task, client, cursor, skip) do
    params = %{
      "threadId" => task.native_id,
      "limit" => 3,
      "sortDirection" => "desc",
      "itemsView" => "full",
      "cursor" => cursor
    }

    with {:ok, %{"thread" => %{"id" => id}}, next} when id == task.native_id <-
           CodexRPC.call(conn, 2, "thread/read", %{threadId: task.native_id, includeTurns: false}),
         {:ok, %{"data" => turns} = page, _} when is_list(turns) <-
           CodexRPC.call(next, 3, "thread/turns/list", params) do
      entries =
        for %{"items" => items} <- turns,
            is_list(items),
            item <- items,
            projected = Items.codex(item, client),
            projected != [],
            do: projected

      numbered =
        entries
        |> Enum.with_index()
        |> Enum.drop(skip)
        |> Enum.map(fn {group, i} -> {[cursor, i], group} end)

      {:ok, {numbered, if(page["nextCursor"], do: [page["nextCursor"], 0])}}
    else
      _ -> {:error, :history_unavailable}
    end
  end

  defp slice({entries, next}, task, limit) do
    {items, _, cursor} =
      Enum.reduce_while(entries, {[], 0, next}, fn {position, block}, {acc, size, _} ->
        bytes = byte_size(Jason.encode!(block))

        cond do
          bytes > @budget ->
            {:halt, {[%{kind: "gap", reason: "item_too_large"} | acc], size, next}}

          length(acc) >= limit or size + bytes > @budget ->
            {:halt, {acc, size, position}}

          true ->
            {:cont, {Enum.reverse(block, acc), size + bytes, next}}
        end
      end)

    pagination(task, items, cursor)
  end

  defp pagination(task, items, cursor) do
    {:ok, %{task_id: task.task_id, items: Enum.reverse(items), next_cursor: token(task, cursor)}}
  end
end
