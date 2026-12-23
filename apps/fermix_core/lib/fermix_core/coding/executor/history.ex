defmodule FermixCore.Coding.Executor.History do
  @moduledoc "Read a bounded native page on demand. This interface has no launch or approval actions."
  alias FermixCoding.Codex
  alias FermixCoding.Items
  alias FermixCore.Coding.Executor.CodexRPC
  alias FermixCore.Coding.Executor.Files
  alias FermixCore.Coding.Executor.Reference
  alias FermixCore.Coding.Executor.Transcript
  alias FermixCore.Coding.Executor.Watcher
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Segments
  alias FermixCore.Harness.Vendors

  @window 524_288
  @line_cap 16_777_216
  @helper_pages 4
  # How many older Codex pages a cursor looks through for its turn, after
  # newer turns pushed it off the page it was on.
  @codex_seek 3
  # What a page holds, and what one item larger than that passes alone.
  @budget 28_000
  @anchor 4_194_304
  @type position :: {non_neg_integer(), String.t() | nil | :discard | map()}
  @spec page(map(), :phone | :desktop, map(), keyword()) :: {:ok, map()} | {:error, term()}
  def page(task, client, request, opts)
      when is_map(task) and client in [:phone, :desktop] and is_map(request) and is_list(opts) do
    with {:ok, ref} when is_map(ref) <- Keyword.fetch(opts, :reference),
         task =
           Map.merge(task, %{
             reference: ref,
             audience: client,
             copies: opts[:copies],
             helper: request["subagent"]
           }),
         {:ok, offset, part, file} <- cursor(task, request["cursor"]) do
      case read(task, client, offset, opts, file) do
        {:ok, items, file} ->
          slice(items, Map.put(task, :file, file), Map.get(request, "limit", 50), part)

        {:error, reason} ->
          unwritten(task, reason, opts)
      end
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_reference}
    end
  end

  # A session Fermix started has no native history until its first turn
  # runs: Fermix learns a Claude session's ID only once Claude Code opened
  # it, Claude Code writes the transcript once it reads the prompt, and
  # Codex reads a new thread back only once it wrote the thread's rollout.
  # Until then the page is empty with no cursor, as a page that meets a
  # line still being written is, and the turn's live view shows what
  # follows. History there to read and not verifiable, or missing anywhere
  # else, is `history_unavailable`.
  defp unwritten(task, reason, opts) when reason in [:history_unavailable, :unwritten] do
    if pending?(task) and absent?(task, reason, opts),
      do: {:ok, %{task_id: task.task_id, items: [], next_cursor: nil}},
      else: {:error, :history_unavailable}
  end

  defp unwritten(_task, reason, _opts), do: {:error, reason}

  defp pending?(%{source: "code", active_turn_id: turn, last_result: nil, helper: nil})
       when is_binary(turn),
       do: true

  defp pending?(_task), do: false

  defp absent?(%{native_id: nil}, _reason, _opts), do: true
  defp absent?(%{agent: "codex"}, reason, _opts), do: reason == :unwritten

  defp absent?(%{agent: "claude", source_path: nil} = task, _reason, opts),
    do: Transcript.absent?(task, opts)

  defp absent?(_task, _reason, _opts), do: false

  @doc "Re-read only the native page that advertised this output. Never splice a revised item."
  @spec output(map(), map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def output(task, ctx, id, opts)
      when is_map(task) and is_map(ctx) and is_binary(id) and is_list(opts) do
    with {:ok, %{"position" => source, "item" => item, "sha" => hash} = ref} <-
           Reference.open(ctx, id),
         task = Map.put(task, :helper, ref["helper"]),
         {:ok, offset} <- position(task.agent, source),
         {:ok, {entries, _}, _file} <- read(task, {:output, item, hash}, offset, opts, nil),
         [{_, [bytes]} | _] when is_binary(bytes) <- entries do
      {:ok,
       %{
         bytes: bytes,
         native_id: task.native_id,
         sha256: hash,
         size: byte_size(bytes),
         mime: "text/plain"
       }}
    else
      _ -> {:error, :output_changed}
    end
  end

  @doc """
  Where a tail on a session starts, and the checked path of the file it
  watches from then on. A Claude tail starts after the last whole line of
  the transcript, in the turn its last prompt opened; the prompt is looked
  for in the last 4 MiB only, and past that the tail starts outside any
  turn. A Codex tail starts at the end of the rollout, the file Codex
  appends to as each step finishes, having seen what its newest turns
  hold for this client.
  """
  @spec anchor(map(), :phone | :desktop, keyword()) ::
          {:ok, position(), String.t()} | {:error, term()}
  def anchor(%{agent: "claude", task_id: id} = task, client, opts)
      when is_binary(id) and client in [:phone, :desktop] and is_list(opts) do
    transcript(task, opts, &ending(&1, &2, &3, task))
  end

  def anchor(%{agent: "codex", source_path: path} = task, client, opts)
      when is_binary(path) and client in [:phone, :desktop] and is_list(opts) do
    with {:ok, rollout} <- rollout(path, opts),
         {:ok, %{size: size}} <- File.lstat(rollout),
         {:ok, items} <- recent(task, client, opts) do
      {:ok, {size, seen(items)}, rollout}
    end
  end

  def anchor(task, client, opts) when is_map(task) and is_atom(client) and is_list(opts),
    do: {:error, :history_unavailable}

  defp ending(_io, 0, path, _task), do: {:ok, {0, nil}, path}

  defp ending(io, size, path, task) do
    start = max(size - @anchor, 0)

    with {:ok, data} <- pread(io, start, size - start),
         {:ok, position} <- last_turn(data, start, task),
         do: {:ok, position, path}
  end

  @doc """
  What a session wrote after `position`, each item as this client's
  history page shows it, and the position to read on from, which
  `anchor/3` or an earlier read gave. A Claude read is one bounded read to
  the last whole line, and a line still being written waits for the next
  read. A Codex read takes the newest turns again and keeps the items
  that changed since the last one.
  """
  @spec since(map(), :phone | :desktop, position(), keyword()) ::
          {:ok, [map()], position()} | {:error, term()}
  def since(%{agent: "claude"} = task, client, {offset, _} = position, opts)
      when client in [:phone, :desktop] and is_integer(offset) and offset >= 0 and is_list(opts) do
    with {:ok, ref} when is_map(ref) <- Keyword.fetch(opts, :reference) do
      task = Map.merge(task, %{reference: ref, audience: client, copies: opts[:copies]})
      transcript(task, opts, fn io, size, _ -> tail(io, task, client, position, size) end)
    else
      _ -> {:error, :invalid_reference}
    end
  end

  # Another app-server reads a turn still running elsewhere as
  # interrupted, so a Codex read keeps a turn's items, never its status.
  def since(%{agent: "codex", source_path: path} = task, client, {offset, seen}, opts)
      when client in [:phone, :desktop] and is_integer(offset) and is_map(seen) and is_list(opts) do
    with {:ok, %{size: size}} <- File.lstat(path),
         {:ok, items} <- recent(task, client, opts) do
      {:ok, Enum.reject(items, &shown?(seen, &1)), {size, seen(items)}}
    end
  end

  defp rollout(path, opts) do
    with {:ok, physical} <- Watcher.check(Watcher.source(%{vendor: "codex"}, opts), path),
         {:ok, %{type: :regular}} <- File.lstat(physical) do
      {:ok, physical}
    else
      _ -> {:error, :history_unavailable}
    end
  end

  # A Codex session's newest turns, oldest first, each item as this
  # client's history page shows it.
  defp recent(task, client, opts) do
    with {:ok, ref} when is_map(ref) <- Keyword.fetch(opts, :reference),
         task = Map.merge(task, %{reference: ref, audience: client, copies: opts[:copies]}),
         {:ok, {entries, _}, nil} <- read(task, client, {nil, nil}, opts, nil) do
      turns = entries |> Enum.flat_map(&elem(&1, 1)) |> Enum.chunk_by(& &1[:turn_ref])
      {:ok, turns |> Enum.reverse() |> Enum.concat()}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_reference}
    end
  end

  # A helper's start and end share a kind and ID, so each key keeps every
  # form it was shown in. An output handle is sealed anew on every read,
  # so it never counts as a change.
  defp seen(items), do: Enum.group_by(items, &shown_key/1, &shown_digest/1)
  defp shown?(seen, item), do: shown_digest(item) in Map.get(seen, shown_key(item), [])
  defp shown_key(item), do: {item[:kind], item[:item_id]}
  defp shown_digest(item), do: :erlang.phash2(Map.delete(item, :output_id))

  defp tail(_fd, _, _, {offset, _}, size) when offset > size, do: {:error, :stale_page}
  defp tail(_fd, _, _, {offset, _} = position, size) when offset == size, do: {:ok, [], position}

  defp tail(fd, task, client, {offset, group} = position, size) do
    with {:ok, data} <- pread(fd, offset, min(size - offset, @window)) do
      case data |> window(offset, size, task, client, group) |> whole(fd, size, task, client) do
        {:ok, {entries, next}} ->
          {:ok, next_position} = position("claude", next)
          {:ok, Enum.flat_map(entries, &elem(&1, 1)), next_position}

        {:error, :partial_history} ->
          {:ok, [], position}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # The end is after the last newline. Lines are read back from there to
  # the last prompt; the first line of a cut read is not whole.
  defp last_turn(data, start, task) do
    lines = :binary.split(data, "\n", [:global])
    ending = start + byte_size(data) - byte_size(List.last(lines))
    whole = if start > 0, do: lines |> Enum.drop(1) |> Enum.drop(-1), else: Enum.drop(lines, -1)

    if start > 0 and length(lines) == 1,
      do: {:error, :item_too_large},
      else: {:ok, {ending, whole |> Enum.reverse() |> Enum.find_value(&prompt(&1, task))}}
  end

  defp prompt(line, task) do
    case Jason.decode(line) do
      {:ok, %{"sessionId" => id} = row} when id == task.native_id ->
        if Transcript.prompt?(row), do: Segments.reference(task.task_id, row["uuid"])

      _ ->
        nil
    end
  end

  defp project(_, {:output, id, hash}, row, _) do
    case output_bytes(row) do
      {^id, bytes} -> if Files.sha256(bytes) == hash, do: [bytes], else: []
      _ -> []
    end
  end

  defp project(task, client, row, position) do
    place = %{copies: task.copies, dir: task.cwd}

    items =
      if task.agent == "claude",
        do: Items.claude(row, client, place),
        else: Items.codex(row, client, place)

    case {task.reference, items, output_bytes(row)} do
      {%{} = ctx, [entry], {item, bytes}} ->
        shown = %{position: position, item: item, sha: Files.sha256(bytes), helper: task[:helper]}
        id = Reference.issue(ctx, shown)
        if byte_size(id) <= 2048, do: [Map.put(entry, :output_id, id)], else: [entry]

      _ ->
        items
    end
  end

  defp output_bytes(%{"type" => "commandExecution", "id" => id, "aggregatedOutput" => bytes}),
    do: text(id, bytes)

  defp output_bytes(
         %{
           "type" => "user",
           "message" => %{
             "content" => [
               %{"type" => "tool_result", "tool_use_id" => id, "content" => bytes}
             ]
           }
         } = row
       ) do
    unless row["isMeta"] == true or row["isSidechain"] == true, do: text(id, bytes)
  end

  defp output_bytes(_), do: nil

  defp text(id, bytes)
       when is_binary(id) and is_binary(bytes) and byte_size(bytes) in 1..1_048_576 do
    if String.valid?(bytes) and not String.contains?(bytes, <<0>>), do: {id, bytes}
  end

  defp text(_, _), do: nil

  # A cursor names a place in the history: a byte offset in the Claude
  # transcript it was read from (`file`), which writing on leaves where it
  # is, or a Codex item by its turn and its place in that turn.
  defp cursor(%{agent: "claude"}, nil), do: {:ok, {0, nil}, 0, nil}
  defp cursor(%{agent: "codex"}, nil), do: {:ok, {nil, nil}, 0, nil}

  defp cursor(task, token) when is_binary(token) and byte_size(token) <= 1024 do
    scope = page_scope(task)

    with {:ok, %{"history" => index, "part" => n, "scope" => ^scope} = place}
         when is_integer(n) and n >= 0 <-
           Reference.open(task.reference, token),
         {:ok, offset} <- position(task.agent, index) do
      {:ok, offset, n, place["file"]}
    else
      _ -> {:error, :stale_page}
    end
  end

  defp cursor(_, _), do: {:error, :stale_page}

  defp position("claude", [n, "discard"]) when is_integer(n) and n >= 0, do: {:ok, {n, :discard}}
  defp position("claude", n) when is_integer(n) and n >= 0, do: {:ok, {n, nil}}

  defp position("claude", [n, group])
       when is_integer(n) and n >= 0 and
              (is_nil(group) or (is_binary(group) and byte_size(group) == 43)),
       do: {:ok, {n, group}}

  defp position("codex", [cursor, nil]) when is_binary(cursor) or is_nil(cursor),
    do: {:ok, {cursor, nil}}

  defp position("codex", [cursor, [turn, n]])
       when (is_binary(cursor) or is_nil(cursor)) and is_binary(turn) and is_integer(n) and n >= 0,
       do: {:ok, {cursor, {turn, n}}}

  defp position(_, _), do: {:error, :stale_page}

  defp token(_task, {nil, _}), do: {:ok, nil}

  defp token(task, {position, n}) do
    place = %{history: position, part: n, scope: page_scope(task), file: task[:file]}
    handle = Reference.issue(task.reference, place)

    if byte_size(handle) <= 1024, do: {:ok, handle}, else: {:error, :invalid_native_cursor}
  end

  defp page_scope(task) do
    Protocol.digest(%{
      id: task.native_id,
      task: task.task_id,
      client: task.audience,
      helper: task[:helper]
    })
  end

  # A Claude read names the transcript it read, so a cursor from another
  # file at the same path, one written anew, is `stale_page`.
  defp read(%{agent: "claude"} = task, client, offset, opts, file) do
    transcript(task, opts, fn io, size, path ->
      with {:ok, id} <- same_file(path, file),
           {:ok, page} <- read_file(io, task, client, offset, size),
           do: {:ok, page, id}
    end)
  end

  defp read(%{agent: "codex", native_id: id} = task, client, {cursor, mark}, opts, nil)
       when is_binary(id) do
    session = Keyword.put(opts, :timeout_ms, CodexRPC.session_ms(codex_exchanges(task)))

    with {:ok, exe} <- Vendors.binary("codex", opts),
         {:ok, conn} <- CodexRPC.open(exe, session) do
      try do
        with {:ok, page} <- read_codex(conn, task, client, cursor, mark), do: {:ok, page, nil}
      after
        CodexRPC.close(conn)
      end
    end
  end

  defp read(_, _, _, _, _), do: {:error, :history_unavailable}

  defp same_file(path, file) do
    case File.lstat(path) do
      {:ok, %{inode: inode}} ->
        id = Protocol.digest(%{path: path, inode: inode})
        if file in [nil, id], do: {:ok, id}, else: {:error, :stale_page}

      {:error, _} ->
        {:error, :history_unavailable}
    end
  end

  # Open a Claude session's own transcript, or a helper's beside it, under
  # the approved profile and hand it, with its size and checked path, to
  # one read.
  defp transcript(task, opts, read) do
    source = Transcript.source(opts)

    with {:ok, path} <- path(task, opts),
         {:ok, session} <- checked(source, path, task.native_id),
         {:ok, file} <- own(task, source, session),
         {:ok, %{type: :regular, size: size}} <- File.lstat(file),
         {:ok, io} <- :file.open(file, [:binary, :read, :raw]) do
      try do
        read.(io, size, file)
      after
        :ok = :file.close(io)
      end
    else
      _ -> {:error, :history_unavailable}
    end
  end

  defp checked(source, path, name) do
    with {:ok, %{type: :regular}} <- File.lstat(path),
         {:ok, physical} <- Watcher.check(source, path),
         true <- Path.basename(physical, ".jsonl") == name do
      {:ok, physical}
    else
      _ -> {:error, :history_unavailable}
    end
  end

  defp own(%{helper: use, native_id: id}, source, session) when is_binary(use) do
    with {:ok, file} <- Transcript.helper(session, id, use),
         do: checked(source, file, Path.basename(file, ".jsonl"))
  end

  defp own(_, _, session), do: {:ok, session}

  defp path(%{source_path: nil, native_id: id, cwd: cwd} = task, opts)
       when is_binary(id) and is_binary(cwd),
       do: Transcript.resolve(task, opts)

  defp path(%{source_path: path}, _) when is_binary(path), do: {:ok, path}
  defp path(_, _), do: {:error, :history_unavailable}

  defp read_file(_fd, _, _, {offset, _}, size) when offset > size, do: {:error, :stale_page}
  defp read_file(_fd, _, _, {offset, _}, size) when offset == size, do: {:ok, {[], nil}}

  defp read_file(fd, task, client, {offset, group}, size) do
    with {:ok, data} <- pread(fd, offset, min(size - offset, @window)) do
      data
      |> window(offset, size, task, client, group)
      |> whole(fd, size, task, client)
      |> ended(size)
    end
  end

  # A line longer than one read, such as a message carrying pictures, is
  # read whole up to a bound. Past it, the line is a gap and the next read
  # starts after it.
  defp whole({:long, offset, group, held}, fd, size, task, client) do
    case long_line(fd, offset, size, {held, byte_size(held)}) do
      {:ok, line} ->
        native_page([{offset, line}], task, client, group, offset + byte_size(line) + 1)

      :partial ->
        {:error, :partial_history}

      :too_long ->
        gap = gap(task, offset, "item_too_large")
        {:ok, {[{[offset, group], [gap]}], [offset + @line_cap, "discard"]}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp whole(result, _fd, _size, _task, _client), do: result

  # Each read doubles what is held, up to the bound, and only its own bytes
  # are searched for the line's end: a line costs reads near its own length,
  # never one read of the longest line. At most log2(@line_cap / @window)
  # reads.
  defp long_line(_fd, _offset, _size, {_held, length}) when length >= @line_cap, do: :too_long

  defp long_line(fd, offset, size, {held, length}) do
    start = offset + length

    with {:ok, data} <- pread(fd, start, min(size - start, min(length, @line_cap - length))) do
      case :binary.split(data, "\n") do
        [rest, _] -> {:ok, IO.iodata_to_binary([held, rest])}
        [_] when start + byte_size(data) == size -> :partial
        [_] -> long_line(fd, offset, size, {[held, data], length + byte_size(data)})
      end
    end
  end

  # A page that read to the end has no next page; a tail reads on from there.
  # So has a page that met only a line the agent is still writing: the
  # tail starts after the last whole line and shows it once it is whole.
  defp ended({:ok, {entries, [size, _]}}, size), do: {:ok, {entries, nil}}
  defp ended({:error, :partial_history}, _size), do: {:ok, {[], nil}}
  defp ended(result, _size), do: result

  defp pread(fd, offset, length) do
    case :file.pread(fd, offset, length) do
      {:ok, data} -> {:ok, data}
      _ -> {:error, :history_unavailable}
    end
  end

  # One bounded read per page, and growing ones for a line longer than it.
  # Never decode the middle of a record or skip later replies because one
  # JSON line exceeded the read budget.
  defp window(data, offset, size, task, client, :discard) do
    case :binary.split(data, "\n") do
      [prefix, rest] ->
        window(rest, offset + byte_size(prefix) + 1, size, task, client, nil)

      [_] ->
        {:ok, {[], [offset + byte_size(data), "discard"]}}
    end
  end

  defp window(data, offset, size, task, client, group) do
    complete = data |> :binary.split("\n", [:global]) |> Enum.drop(-1)

    {records, after_line} =
      Enum.map_reduce(complete, offset, fn line, pos ->
        {{pos, line}, pos + byte_size(line) + 1}
      end)

    cond do
      records != [] ->
        native_page(records, task, client, group, after_line)

      offset == size ->
        {:ok, {[], [offset, group]}}

      offset + byte_size(data) == size ->
        {:error, :partial_history}

      byte_size(data) < @window ->
        {:ok, {[], [offset, group]}}

      true ->
        {:long, offset, group, data}
    end
  end

  defp native_page(records, task, client, group, after_line) do
    {entries, last} =
      Enum.reduce(records, {[], group}, fn {position, line}, acc ->
        case Jason.decode(line) do
          {:ok, %{"sessionId" => id} = row} when id == task.native_id ->
            native_entry(task, client, position, row, acc)

          {:error, _reason} when client in [:phone, :desktop] ->
            invalid(task, position, acc)

          _ ->
            acc
        end
      end)

    {:ok, {Enum.reverse(entries), [after_line, last]}}
  end

  defp invalid(task, position, {entries, group}) do
    {[{[position, group], [gap(task, position, "invalid_record")]} | entries], nil}
  end

  # A gap is an item like any other: its ID names its place in the
  # session's transcript, the same on every read.
  defp gap(task, offset, reason),
    do: %{
      kind: "gap",
      reason: reason,
      item_id: Protocol.digest(%{task: task.task_id, gap: offset})
    }

  # A helper's rows are its own line, outside its session's turns.
  defp native_entry(task, client, position, row, {entries, group}) do
    {row, current} =
      cond do
        is_binary(task[:helper]) -> {Map.delete(row, "isSidechain"), nil}
        Transcript.prompt?(row) -> {row, Segments.reference(task.task_id, row["uuid"])}
        true -> {row, group}
      end

    case project(task, client, row, position) do
      [] -> {entries, current}
      items -> {[{[position, current], attribute(items, client, current)} | entries], current}
    end
  end

  defp attribute(items, _, nil), do: items
  defp attribute(items, {:output, _, _}, _), do: items
  defp attribute(items, _, ref), do: Enum.map(items, &Map.put(&1, :turn_ref, ref))

  # Each item's place is its turn and its index in that turn, which a turn
  # that grows keeps; a page resumes at the place its cursor names, looking
  # through a few older pages when newer turns pushed that turn down.
  defp read_codex(conn, task, client, cursor, mark) do
    with {:ok, thread, next} <- codex_thread(conn, task),
         do: codex_pages(next, task, client, {thread, cursor}, mark, 0)
  end

  # A read's calls after initialize: the thread's own read, or its helper's
  # lookup a page at a time, then every page it seeks.
  defp codex_exchanges(%{helper: use}) when is_binary(use), do: @helper_pages + @codex_seek
  defp codex_exchanges(_task), do: 1 + @codex_seek

  defp codex_pages(_conn, _task, _client, _at, _mark, @codex_seek), do: {:error, :stale_page}

  defp codex_pages(conn, task, client, {thread, cursor}, mark, n) do
    params = %{
      "threadId" => thread,
      "limit" => 3,
      "sortDirection" => direction(task),
      "itemsView" => "full",
      "cursor" => cursor
    }

    with {:ok, %{"data" => turns} = page, next} when is_list(turns) <-
           CodexRPC.call(conn, 3 + 10 * n, "thread/turns/list", params) do
      older = page["nextCursor"]

      case resume(codex_entries(task, client, turns, cursor), mark) do
        {:ok, entries} ->
          {:ok, {entries, if(older, do: [older, nil])}}

        :missing when is_binary(older) ->
          codex_pages(next, task, client, {thread, older}, mark, n + 1)

        :missing ->
          {:error, :stale_page}
      end
    else
      _ -> {:error, :history_unavailable}
    end
  end

  defp codex_entries(task, client, turns, cursor) do
    for %{"items" => items, "id" => turn} = native <- turns,
        is_list(items) and is_binary(turn),
        {item, i} <- Enum.with_index(items),
        projected = project(task, client, item, [cursor, nil]),
        projected != [],
        do: {[cursor, [turn, i]], attribute(projected, client, codex_turn(task, native["id"]))}
  end

  defp resume(entries, nil), do: {:ok, entries}

  defp resume(entries, {turn, n}) do
    case Enum.drop_while(entries, fn {[_, [t, i]], _} -> t != turn or i < n end) do
      [] ->
        if Enum.any?(entries, &match?({[_, [^turn, _]], _}, &1)), do: {:ok, []}, else: :missing

      rest ->
        {:ok, rest}
    end
  end

  # A session's turns come newest first and the app groups them by
  # `turn_ref`. A helper's carry none, so they come in the order they ran,
  # as a Claude helper's transcript reads, its ask first.
  defp direction(%{helper: use}) when is_binary(use), do: "asc"
  defp direction(_task), do: "desc"

  defp codex_thread(conn, %{helper: use, native_id: id}) when is_binary(use),
    do: helper_thread(conn, id, use, nil, 0)

  # Codex refuses to read a thread it has yet to write a rollout for; a
  # thread whose rollout this computer has seen is there to be read.
  defp codex_thread(conn, %{native_id: id} = task) do
    case CodexRPC.call(conn, 2, "thread/read", %{threadId: id, includeTurns: false}) do
      {:ok, %{"thread" => %{"id" => ^id}}, next} -> {:ok, id, next}
      {:error, :rpc_rejected} -> refused(task)
      _ -> {:error, :history_unavailable}
    end
  end

  defp refused(%{source_path: nil}), do: {:error, :unwritten}
  defp refused(_task), do: {:error, :history_unavailable}

  # A Codex helper is a thread its session spawned, named by a digest of
  # its ID, looked for among the session's helpers a page at a time.
  defp helper_thread(_conn, _id, _use, _cursor, @helper_pages), do: {:error, :history_unavailable}

  defp helper_thread(conn, id, use, cursor, n) do
    params = %{parentThreadId: id, limit: 100, cursor: cursor}

    with {:ok, %{"data" => threads} = page, next} when is_list(threads) <-
           CodexRPC.call(conn, 4 + n, "thread/list", params) do
      found = Enum.find(threads, &helper?(&1, id, use))
      more = page["nextCursor"]

      cond do
        found -> {:ok, found["id"], next}
        is_binary(more) -> helper_thread(next, id, use, more, n + 1)
        true -> {:error, :history_unavailable}
      end
    else
      _ -> {:error, :history_unavailable}
    end
  end

  defp helper?(%{"id" => thread, "parentThreadId" => id}, id, use) when is_binary(thread),
    do: Codex.helper_id(thread) == use

  defp helper?(_, _, _), do: false

  defp codex_turn(%{helper: use}, _) when is_binary(use), do: nil
  defp codex_turn(task, turn), do: Segments.reference(task.task_id, turn)

  defp slice({entries, next}, task, limit, part) do
    {items, _, cursor} =
      entries
      |> Stream.flat_map(&numbered/1)
      |> Stream.drop(part)
      |> Enum.reduce_while({[], 0, {next, 0}}, &take(&1, &2, limit))

    with {:ok, token} <- token(task, cursor) do
      {:ok, %{task_id: task.task_id, items: Enum.reverse(items), next_cursor: token}}
    end
  end

  defp numbered({position, items}) do
    items
    |> Stream.with_index()
    |> Stream.map(fn {item, n} -> {{position, n}, item} end)
  end

  defp take({position, item}, {acc, size, next}, limit) do
    {item, bytes} = fit(item)

    if length(acc) >= limit or (acc != [] and size + bytes > @budget),
      do: {:halt, {acc, size, position}},
      else: {:cont, {[item | acc], size + bytes, next}}
  end

  defp fit(item) do
    bytes = byte_size(Jason.encode!(item)) + 1

    if bytes > Protocol.item_bytes() do
      gap =
        Map.merge(%{kind: "gap", reason: "item_too_large"}, Map.take(item, [:item_id, :turn_ref]))

      {gap, byte_size(Jason.encode!(gap)) + 1}
    else
      {item, bytes}
    end
  end
end
