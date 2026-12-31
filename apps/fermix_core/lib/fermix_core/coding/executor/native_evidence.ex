defmodule FermixCore.Coding.Executor.NativeEvidence do
  @moduledoc """
  Verifies a particular native turn without starting a CLI. Read only
  selected sessions. Never infer completion from silence, file dates or
  process exit. A truncated chain or an unfamiliar record proves nothing.

  What a record says of a turn, each harness knows (`c:FermixCore.Coding.Harness.evidence/3`).
  One that keeps its sessions in files reads its own through `from_file/3`.
  """
  alias FermixCore.Coding.Executor.Watcher
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Harnesses

  @windows [1_048_576, 8_388_608, 67_108_864]
  @type result :: Harness.evidence()

  @doc """
  How the native turn `turn` of a session ended, or its newest where that is nil: `:running`,
  or `completed`, `failed` or `interrupted`, whatever words its harness has for that.
  """
  @spec read(map(), String.t() | nil, keyword()) :: {:ok, result()} | {:error, term()}
  def read(%{agent: agent} = task, turn, opts)
      when (is_nil(turn) or is_binary(turn)) and is_list(opts),
      do: Harnesses.fetch!(agent).evidence(task, turn, opts)

  @doc """
  What a session's file proves. It is read from its end, as far back as the turn's own
  start: a long turn writes many megabytes, and one longer than the last window proves
  nothing either. `begin` is given the open file and its size once, and answers what
  judges the records of a window, oldest first. That says `{:error, :unverified_turn}`
  where they do not reach the turn's start. A file that was written meanwhile proves nothing.
  """
  @spec from_file(
          map(),
          keyword(),
          (:file.fd(), pos_integer() ->
             {:ok, ([map()] -> {:ok, result()} | {:error, term()})} | {:error, term()})
        ) :: {:ok, result()} | {:error, term()}
  def from_file(%{agent: agent, source_path: path}, opts, begin)
      when is_binary(path) and is_list(opts) and is_function(begin, 2) do
    source = Watcher.source(%{vendor: agent, dir: opts[:dir]}, opts)

    with {:ok, file} <- Watcher.check(source, path),
         {:ok, %{type: :regular, size: size} = stat} <- File.lstat(file, time: :posix),
         true <- size > 0,
         {:ok, fd} <- :file.open(file, [:read, :raw, :binary]),
         result = search(fd, size, begin),
         {:ok, ^stat} <- File.lstat(file, time: :posix) |> stable(stat) do
      result
    else
      _ -> {:error, :unverified_transcript}
    end
  end

  def from_file(task, opts, begin) when is_map(task) and is_list(opts) and is_function(begin, 2),
    do: {:error, :missing_transcript}

  @doc "The stat a file had before, where the one it has `later` says that nothing was written."
  @spec stable({:ok, File.Stat.t()} | {:error, term()}, File.Stat.t()) ::
          {:ok, File.Stat.t()} | :changed
  def stable({:ok, later}, stat) do
    same = [:inode, :size, :mtime, :ctime, :major_device]
    if Map.take(later, same) == Map.take(stat, same), do: {:ok, stat}, else: :changed
  end

  def stable(_, _), do: :changed

  @doc "Whether that can be the ID of a harness's turn."
  @spec turn_id?(term()) :: boolean()
  def turn_id?(id), do: is_binary(id) and byte_size(id) in 1..256

  defp search(fd, size, begin) do
    with {:ok, judge} <- begin.(fd, size), do: reach(fd, size, judge, @windows)
  after
    :ok = :file.close(fd)
  end

  # The next window is read only where this one does not reach the turn's
  # start.
  defp reach(fd, size, judge, [window | deeper]) do
    with {:ok, rows} <- rows(fd, size, window) do
      case judge.(rows) do
        {:error, :unverified_turn} when deeper != [] and window < size ->
          reach(fd, size, judge, deeper)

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
end
