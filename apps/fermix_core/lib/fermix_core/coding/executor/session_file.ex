defmodule FermixCore.Coding.Executor.SessionFile do
  @moduledoc """
  A file that holds one session, for a harness that keeps its sessions in files, a
  record on each line.
  """
  alias FermixCore.Coding.Executor.LineReader
  alias FermixCore.Coding.Executor.Watcher

  @back_bytes 67_108_864

  @filename ~r/\A[0-9A-Fa-f]{8}-(?:[0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}\.jsonl\z/

  @doc "Whether `name` is a session's ID with `.jsonl` after it."
  @spec name?(String.t()) :: boolean()
  def name?(name) when is_binary(name), do: Regex.match?(@filename, name)

  @doc """
  The mark a file has as it is: another one means that it was written since. The stat is
  one taken with `time: :posix`.
  """
  @spec stamp(File.Stat.t()) :: String.t()
  def stamp(%File.Stat{} = stat), do: "#{stat.inode}:#{stat.size}:#{stat.mtime}"

  @doc """
  What `look` finds in the file of `session`, which is one of `source`'s, read from its end
  and 64 MiB of it at most. `look` is given a line and what it answered last (`{:cont, met}`,
  nil at first), and `{:halt, found}` ends the read. Nil is what a file says that `look`
  found nothing in, and what a session without a known file does. A line too long to be read
  is passed over.
  """
  @spec back(map(), map(), (binary(), term() -> {:cont | :halt, term()})) ::
          {:ok, term()} | {:error, term()}
  def back(_source, %{source_path: nil}, look) when is_function(look, 2), do: {:ok, nil}

  def back(%{dir: _} = source, %{native_id: id, source_path: path}, look)
      when is_binary(id) and is_binary(path) and is_function(look, 2) do
    # A session's file is named after it.
    with true <- String.ends_with?(path, id <> ".jsonl"),
         {:ok, file} <- Watcher.check(source, path),
         {:ok, %{type: :regular, size: size}} <- File.lstat(file),
         {:ok, fd} <- :file.open(file, [:read, :raw, :binary]) do
      try do
        fd |> LineReader.back(size, @back_bytes, nil, &line(look, &1, &2)) |> found()
      after
        :ok = :file.close(fd)
      end
    else
      {:error, reason} -> {:error, reason}
      _no_session_file -> {:error, :history_unavailable}
    end
  end

  defp line(_look, {:long, _stop}, met), do: {:cont, met}
  defp line(look, {_start, _stop, line}, met), do: look.(line, met)

  defp found({:halt, found}), do: {:ok, found}
  defp found({:error, reason}), do: {:error, reason}
  defp found(_nothing_met), do: {:ok, nil}
end
