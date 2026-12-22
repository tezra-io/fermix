defmodule FermixCore.Coding.Executor.NativeEvidence do
  @moduledoc """
  Verifies a particular native turn without starting a CLI. Read only
  selected sessions. Never infer completion from silence, file dates or
  process exit. A truncated chain or an unfamiliar record proves nothing.
  """
  alias FermixCore.Coding.Executor.Transcript
  alias FermixCore.Coding.Executor.Watcher
  alias FermixCore.Sandbox.PathPolicy

  @marker_bytes 8_192
  @head 262_144
  @tail 1_048_576
  @max_records 4096
  @type result :: %{native_turn: String.t(), outcome: :running | String.t()}

  @doc """
  Correlate a verified rollout when the lightweight thread listing omits
  turns. A tail marker identifies a turn only. It never proves an outcome.
  """
  @spec codex_marker(String.t(), File.Stat.t()) :: String.t() | nil
  def codex_marker(path, %File.Stat{size: size} = stat) when is_binary(path) and size > 0 do
    offset = max(0, size - @marker_bytes)
    read = fn fd -> :file.pread(fd, offset, size - offset) end

    with {:ok, {:ok, bytes}} <- File.open(path, [:raw, :binary, :read], read),
         true <- byte_size(bytes) == size - offset and :binary.last(bytes) == 10,
         {:ok, ^stat} <- File.lstat(path, time: :posix) |> stable(stat) do
      bytes
      |> :binary.split("\n", [:global])
      |> Enum.drop(if(offset == 0, do: 0, else: 1))
      |> Enum.reverse()
      |> Enum.take(64)
      |> Enum.find_value(&marker/1)
    else
      _ -> nil
    end
  end

  def codex_marker(_, _), do: nil

  defp marker(bytes) do
    with true <- :binary.match(bytes, ~s("turn_id")) != :nomatch,
         {:ok, %{"type" => "event_msg", "payload" => %{"type" => type, "turn_id" => id}}} <-
           Jason.decode(bytes, strings: :copy),
         true <-
           type in ~w(task_started task_complete turn_aborted item_completed) and valid_id?(id) do
      id
    else
      _ -> nil
    end
  end

  @spec read(map(), String.t() | nil, keyword()) :: {:ok, result()} | {:error, term()}
  def read(%{agent: vendor, source_path: path} = task, turn, opts)
      when vendor in ["codex", "claude"] and is_binary(path) and is_list(opts) do
    source = source(vendor, opts)

    with {:ok, file} <- Watcher.check(source, path),
         {:ok, %{type: :regular, size: size} = stat} <- File.lstat(file, time: :posix),
         true <- size > 0,
         {:ok, rows} <- records(file, size),
         {:ok, ^stat} <- File.lstat(file, time: :posix) |> stable(stat) do
      verify(task, turn, rows)
    else
      _ -> {:error, :unverified_transcript}
    end
  end

  def read(_, _, _), do: {:error, :missing_transcript}

  defp source(vendor, opts), do: Watcher.source(%{vendor: vendor, dir: opts[:dir]}, opts)

  defp stable({:ok, later}, stat) do
    same = [:inode, :size, :mtime, :ctime, :major_device]
    if Map.take(later, same) == Map.take(stat, same), do: {:ok, stat}, else: :changed
  end

  defp stable(_, _), do: :changed

  defp records(file, size) do
    with {:ok, fd} <- :file.open(file, [:read, :raw, :binary]) do
      try do
        with {:ok, head} <- :file.pread(fd, 0, min(size, @head)),
             {:ok, tail} <- :file.pread(fd, max(size - @tail, 0), min(size, @tail)),
             true <- :binary.last(tail) == 10 do
          parse(head, tail, size)
        else
          _ -> {:error, :partial}
        end
      after
        :ok = :file.close(fd)
      end
    end
  end

  defp parse(head, tail, size) do
    [first | _] = :binary.split(head, "\n")
    lines = :binary.split(tail, "\n", [:global]) |> Enum.drop(-1)
    lines = if size > @tail, do: tl(lines), else: lines
    lines = Enum.take(lines, -@max_records)
    rows = for line <- lines, {:ok, row} <- [Jason.decode(line)], is_map(row), do: row

    with {:ok, header} <- Jason.decode(first),
         true <- length(rows) == length(lines) do
      {:ok, {header, rows}}
    else
      _ -> {:error, :partial}
    end
  end

  defp verify(
         %{agent: "codex", native_id: id, cwd: cwd},
         wanted,
         {%{"type" => "session_meta", "payload" => %{"id" => id, "cwd" => recorded}}, rows}
       ) do
    events = for %{"type" => "event_msg", "payload" => data} <- rows, is_map(data), do: data

    starts =
      for %{"type" => "task_started", "turn_id" => turn} <- events, is_binary(turn), do: turn

    id = wanted || List.last(starts)

    with true <- same?(cwd, recorded) and valid_id?(id) and id in starts do
      result =
        events
        |> Enum.drop_while(&(&1["type"] != "task_started" or &1["turn_id"] != id))
        |> Enum.find_value(:running, &codex_outcome(&1, id))

      {:ok, %{native_turn: id, outcome: result}}
    else
      _ -> {:error, :unverified_turn}
    end
  end

  # The transcript's name and its records' session id say whose turn it is. A
  # prompt's own folder does not: it is where the last command's `cd` left
  # Claude Code.
  defp verify(%{agent: "claude", native_id: id, source_path: path}, wanted, {_, rows}) do
    chain = Enum.filter(rows, &(&1["sessionId"] == id and &1["isSidechain"] != true))

    users =
      for %{"type" => "user", "uuid" => uuid} = entry <- chain,
          Transcript.prompt?(entry),
          do: uuid

    turn = wanted || List.last(users)

    if valid_id?(turn) and turn in users and Path.basename(path, ".jsonl") == id,
      do: {:ok, %{native_turn: turn, outcome: claude_outcome(chain, turn)}},
      else: {:error, :unverified_turn}
  end

  defp verify(_, _, _), do: {:error, :unverified_turn}

  defp codex_outcome(%{"type" => type, "turn_id" => id, "completed_at" => at} = event, id)
       when is_number(at) and at > 0 do
    case type do
      "task_complete" -> if is_nil(event["error"]), do: "completed", else: "failed"
      "turn_aborted" -> "interrupted"
      _ -> nil
    end
  end

  defp codex_outcome(_, _), do: nil

  defp claude_outcome(chain, turn) do
    tree = Map.new(chain, &{&1["uuid"], &1})
    leaves = for %{"type" => "last-prompt", "leafUuid" => leaf} <- chain, do: leaf

    with leaf when is_binary(leaf) <- List.last(leaves),
         %{"type" => "assistant", "message" => %{"stop_reason" => "end_turn"}} = final <-
           tree[leaf],
         true <- final["isApiErrorMessage"] != true and descends?(tree, final, turn, @max_records) do
      "completed"
    else
      _ -> :running
    end
  end

  defp descends?(_tree, _entry, _turn, 0), do: false

  defp descends?(tree, entry, turn, left) do
    case parent(entry) do
      ^turn ->
        true

      id when is_binary(id) ->
        row = tree[id]
        not Transcript.prompt?(row) and descends?(tree, row, turn, left - 1)

      _ ->
        false
    end
  end

  # A compaction starts the chain again; its boundary names the record the
  # chain continues from, so a turn that ran through one still reaches its
  # prompt.
  defp parent(%{
         "type" => "system",
         "subtype" => "compact_boundary",
         "parentUuid" => nil,
         "logicalParentUuid" => id
       }),
       do: id

  defp parent(%{"parentUuid" => id}), do: id
  defp parent(_), do: nil

  defp valid_id?(id), do: is_binary(id) and byte_size(id) in 1..256

  defp same?(cwd, recorded) when is_binary(cwd) and is_binary(recorded) do
    with {:ok, path} <- PathPolicy.resolve_links(cwd),
         {:ok, ^path} <- PathPolicy.resolve_links(recorded) do
      true
    else
      _ -> false
    end
  end

  defp same?(_, _), do: false
end
