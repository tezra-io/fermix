defmodule FermixCore.Coding.Executor.LockFiles do
  @moduledoc """
  Which files of a folder a process on this computer has locked. A harness can keep a file
  `<session>.lock` for each session that is open, locked while it is. The file a killed
  process left is there and not locked. The locks are looked at and never taken: one taken
  for a moment would refuse whoever wants the session then. What a held lock means, and what a
  free one does not, is the harness's to know.
  """

  @table "/proc/locks"

  @doc """
  The names in `folder`, without their `.lock`, whose files are held, each with its file's
  time, and why any other could not be looked at. That time is when the file was made: one
  a killed process left keeps its time as the next takes it. A folder that is not there holds
  none, and one of more files than `FermixNif.directory_names/2` lists is an error.
  """
  @spec held(Path.t()) ::
          {:ok, %{String.t() => integer()}, %{String.t() => term()}} | {:error, term()}
  def held(folder) when is_binary(folder) and folder != "" do
    with {:ok, names} <- names(folder), {:ok, locked?} <- probe(:os.type()) do
      names |> Enum.filter(&(Path.extname(&1) == ".lock")) |> locks(folder, locked?)
    end
  end

  defp names(folder) do
    case FermixNif.directory_names(folder) do
      {:error, :enoent} -> {:ok, []}
      result -> result
    end
  end

  # A Mac answers for one file. Linux lists every lock there is, by inode: the
  # device beside it is not the one a file on btrfs or overlayfs reports. It
  # gives a long list in pieces, and a lock let go meanwhile can make it leave
  # another out, so the list is read twice and a lock in either is held.
  defp probe({:unix, :linux}) do
    with {:ok, table} <- File.read(@table), {:ok, again} <- File.read(@table) do
      locked = MapSet.union(flocked(table), flocked(again))
      {:ok, fn _path, stat -> {:ok, stat.inode in locked} end}
    end
  end

  defp probe(_mac), do: {:ok, fn path, _stat -> FermixNif.lock_held(path) end}

  @doc "The inodes of the files `/proc/locks` shows locked with flock(2)."
  @spec flocked(String.t()) :: MapSet.t(non_neg_integer())
  def flocked(table) when is_binary(table) do
    for line <- String.split(table, "\n"),
        [_number, "FLOCK", _advisory, _mode, _pid, file | _range] <- [String.split(line)],
        [_major, _minor, inode] <- [String.split(file, ":")],
        into: MapSet.new(),
        do: String.to_integer(inode)
  end

  # One that goes away meanwhile is held by none, and so is what is no file.
  defp locks(names, folder, locked?) do
    Enum.reduce(names, {:ok, %{}, %{}}, fn name, {:ok, held, unread} ->
      path = Path.join(folder, name)
      session = Path.rootname(name)

      with {:ok, %{type: :regular} = stat} <- File.lstat(path, time: :posix),
           {:ok, true} <- locked?.(path, stat) do
        {:ok, Map.put(held, session, stat.mtime), unread}
      else
        {:ok, _other} -> {:ok, held, unread}
        {:error, :enoent} -> {:ok, held, unread}
        {:error, reason} -> {:ok, held, Map.put(unread, session, reason)}
      end
    end)
  end
end
