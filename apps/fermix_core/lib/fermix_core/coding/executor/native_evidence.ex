defmodule FermixCore.Coding.Executor.NativeEvidence do
  @moduledoc """
  Verifies a particular native turn without starting a CLI. Read only
  selected sessions. Never infer completion from silence, file dates or
  process exit. A truncated chain or an unfamiliar record proves nothing.

  A history is read from its end, as far back as the turn's own start: a long
  turn writes many megabytes, and one longer than the last window proves
  nothing either.
  """
  alias FermixCoding.Items
  alias FermixCore.Coding.Executor.Transcript
  alias FermixCore.Coding.Executor.Watcher
  alias FermixCore.Sandbox.PathPolicy

  @marker_bytes 8_192
  @head 262_144
  @windows [1_048_576, 8_388_608, 67_108_864]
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
         {:ok, fd} <- :file.open(file, [:read, :raw, :binary]),
         result = search(fd, size, task, turn),
         {:ok, ^stat} <- File.lstat(file, time: :posix) |> stable(stat) do
      result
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

  defp search(fd, size, task, turn) do
    with {:ok, header} <- header(task, fd, size),
         do: reach(fd, size, header, task, turn, @windows)
  after
    :ok = :file.close(fd)
  end

  # A rollout's first record says whose it is. Every record of a transcript
  # does, and its first can hold a whole picture.
  defp header(%{agent: "claude"}, _fd, _size), do: {:ok, nil}

  defp header(%{agent: "codex"}, fd, size) do
    with {:ok, head} <- :file.pread(fd, 0, min(size, @head)),
         do: head |> :binary.split("\n") |> hd() |> Jason.decode()
  end

  # The next window is read only where this one does not reach the turn's
  # start.
  defp reach(fd, size, header, task, turn, [window | deeper]) do
    with {:ok, rows} <- rows(fd, size, window) do
      case verify(task, turn, {header, rows}) do
        {:error, :unverified_turn} when deeper != [] and window < size ->
          reach(fd, size, header, task, turn, deeper)

        result ->
          result
      end
    end
  end

  defp rows(fd, size, window) do
    with {:ok, tail} <- :file.pread(fd, max(size - window, 0), min(size, window)),
         true <- :binary.last(tail) == 10,
         lines = tail |> :binary.split("\n", [:global]) |> Enum.drop(-1),
         lines = if(size > window, do: tl(lines), else: lines),
         rows = for(line <- lines, {:ok, row} <- [Jason.decode(line)], is_map(row), do: row),
         true <- length(rows) == length(lines) do
      {:ok, rows}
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

    turn = wanted || chain |> Enum.reverse() |> Transcript.latest_turn()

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

  # The turn's own records are those that descend from its prompt with no
  # other prompt between. The newest word of the agent, answer to a tool's
  # call or stop among them says where the turn stands.
  defp claude_outcome(chain, turn) do
    {_own, newest} =
      Enum.reduce(chain, {MapSet.new([turn]), nil}, fn row, {own, newest} ->
        if own?(row, own),
          do: {MapSet.put(own, row["uuid"]), message(row) || newest},
          else: {own, newest}
      end)

    ended(newest)
  end

  defp own?(%{"uuid" => id} = row, own) when is_binary(id),
    do: MapSet.member?(own, parent(row)) and not Transcript.prompt?(row)

  defp own?(_row, _own), do: false

  # What Claude Code writes in the user's name beside those, a caveat before a
  # command or a compaction's summary, says nothing of it.
  defp message(%{"type" => "assistant"} = row), do: row

  defp message(%{"type" => "user", "message" => %{"content" => said}} = row) do
    if said |> List.wrap() |> Enum.any?(&(answer?(&1) or Items.interrupt?(&1))), do: row
  end

  defp message(_row), do: nil

  defp answer?(block), do: match?(%{"type" => "tool_result"}, block)

  # The agent ended its turn, Claude Code gave up on an error of the API's, or
  # someone stopped it. A tool's call or its result is a turn at work.
  defp ended(%{"type" => "assistant", "isApiErrorMessage" => true}), do: "failed"

  defp ended(%{"type" => "assistant", "message" => %{"stop_reason" => "end_turn"}}),
    do: "completed"

  defp ended(%{"type" => "user", "message" => %{"content" => said}}) do
    if said |> List.wrap() |> Enum.any?(&Items.interrupt?/1), do: "interrupted", else: :running
  end

  defp ended(_row), do: :running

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
