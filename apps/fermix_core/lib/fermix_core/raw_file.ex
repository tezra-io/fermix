defmodule FermixCore.RawFile do
  @moduledoc """
  File work run in the calling process, for code that runs often or that every
  test runs.

  Every `File` call runs in the VM's one file server (`:file_server_2`), which
  runs one call at a time to its end, so each waits behind every other file
  call in the VM; on a loaded machine that queue has held callers for a minute.
  These run where they are called, through `:file` with `:raw`, or `:prim_file`
  where `:file` has no raw form, and answer as the `File` function each is
  named for, except where its doc says otherwise. `FermixTestSupport.FileServerCalls`
  is how a test holds a caller to them. None raises for a path given as a
  binary: a path the system cannot take (a NUL byte) is `{:error, :badarg}`.
  """

  @type reason :: File.posix() | :badarg

  # Deeper than a full path can reach: PATH_MAX is 4,096 bytes on Linux and
  # 1,024 on macOS, and each level takes two or more. Reaching it answers what
  # the system answers for such a path.
  @max_depth 2_048

  @doc "`File.ls/1`."
  @spec ls(Path.t()) :: {:ok, [String.t()]} | {:error, reason() | {:no_translation, binary()}}
  def ls(dir) when is_binary(dir) do
    with {:ok, names} <- :prim_file.list_dir(dir),
         do: {:ok, Enum.map(names, &IO.chardata_to_string/1)}
  end

  @doc "`File.lstat/1`."
  @spec lstat(Path.t()) :: {:ok, File.Stat.t()} | {:error, reason()}
  def lstat(path) when is_binary(path) do
    with {:ok, info} <- :file.read_link_info(path, [:raw, {:time, :universal}]),
         do: {:ok, File.Stat.from_record(info)}
  end

  @doc "`File.stat/1`, which follows a link."
  @spec stat(Path.t()) :: {:ok, File.Stat.t()} | {:error, reason()}
  def stat(path) when is_binary(path) do
    with {:ok, info} <- :file.read_file_info(path, [:raw, {:time, :universal}]),
         do: {:ok, File.Stat.from_record(info)}
  end

  @doc "`File.read_link/1`."
  @spec read_link(Path.t()) :: {:ok, String.t()} | {:error, reason()}
  def read_link(path) when is_binary(path) do
    with {:ok, target} <- :prim_file.read_link(path),
         do: {:ok, IO.chardata_to_string(target)}
  end

  @doc """
  The first `max` bytes of a file, all of it when it is no longer. Opened and read here: a file
  that `File.open/2` opens has a process of its own, which the file server starts.
  """
  @spec read(Path.t(), pos_integer()) :: {:ok, binary()} | {:error, reason()}
  def read(path, max) when is_binary(path) and is_integer(max) and max > 0 do
    with {:ok, file} <- :file.open(path, [:read, :binary, :raw]) do
      try do
        case :file.read(file, max) do
          :eof -> {:ok, ""}
          answer -> answer
        end
      after
        :ok = :file.close(file)
      end
    end
  end

  @doc """
  `System.find_executable/1` for a program's bare name: the first folder of `PATH` that holds a
  file of that name which someone may run. An empty entry, which stands for the current folder,
  is passed over.
  """
  @spec find_executable(String.t()) :: String.t() | nil
  def find_executable(name) when is_binary(name) and name != "" do
    "PATH"
    |> System.get_env("")
    |> String.split(":", trim: true)
    |> Enum.map(&Path.absname(Path.join(&1, name)))
    |> Enum.find(&executable?/1)
  end

  defp executable?(path) do
    case stat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _ -> false
    end
  end

  @doc "`File.rm/1`."
  @spec rm(Path.t()) :: :ok | {:error, reason()}
  def rm(path) when is_binary(path), do: :file.delete(path, [:raw])

  @doc """
  `File.mkdir_p/1`, made from the leaf up: one call when the parent is there,
  where `File.mkdir_p/1` makes and looks at every folder from the root down.
  """
  @spec mkdir_p(Path.t()) :: :ok | {:error, reason()}
  def mkdir_p(dir) when is_binary(dir), do: mkdir_p(dir, @max_depth)

  @doc """
  `File.rm_rf/1`'s walk: a symlink is removed and never followed, every entry
  is tried even after one stays, a folder that cannot be listed is still
  removed when empty, and a path already gone is no error. Answers `:ok`, or
  the first entry that stayed and why (a folder that could not be listed, or
  an entry in it), which is why the tree stays; `File.rm_rf/1` names the
  outermost folder instead, and lists what it removed.
  """
  @spec rm_rf(Path.t()) :: :ok | {:error, reason(), Path.t()}
  def rm_rf(path) when is_binary(path), do: rm_tree(path, @max_depth)

  defp mkdir_p(_dir, 0), do: {:error, :enametoolong}

  defp mkdir_p(dir, remaining) do
    case :prim_file.make_dir(dir) do
      {:error, :enoent} ->
        with :ok <- mkdir_p(Path.dirname(dir), remaining - 1),
             do: made(:prim_file.make_dir(dir), dir)

      result ->
        made(result, dir)
    end
  end

  # A folder another process made meanwhile is made; anything else in its
  # place is refused as `File.mkdir_p/1` refuses it.
  defp made(:ok, _dir), do: :ok
  defp made({:error, :eexist}, dir), do: if(directory?(dir), do: :ok, else: {:error, :enotdir})
  defp made({:error, _reason} = error, _dir), do: error

  defp directory?(path), do: match?({:ok, %File.Stat{type: :directory}}, stat(path))

  defp rm_tree(path, 0), do: {:error, :enametoolong, path}

  defp rm_tree(path, remaining) do
    case lstat(path) do
      {:ok, %File.Stat{type: :directory}} -> rm_folder(path, remaining)
      {:ok, %File.Stat{}} -> removed(rm(path), path)
      {:error, reason} when reason in [:enoent, :enotdir] -> :ok
      {:error, reason} -> {:error, reason, path}
    end
  end

  defp rm_folder(path, remaining) do
    entries = rm_entries(path, remaining)

    case removed(:prim_file.del_dir(path), path) do
      :ok -> :ok
      folder_error -> first_error(entries, folder_error)
    end
  end

  defp rm_entries(path, remaining) do
    case :prim_file.list_dir_all(path) do
      {:ok, names} ->
        Enum.reduce(names, :ok, fn name, result ->
          first_error(result, rm_tree(Path.join(path, name), remaining - 1))
        end)

      {:error, reason} ->
        {:error, reason, path}
    end
  end

  defp first_error(:ok, result), do: result
  defp first_error(error, _result), do: error

  defp removed(:ok, _path), do: :ok
  defp removed({:error, :enoent}, _path), do: :ok
  defp removed({:error, reason}, path), do: {:error, reason, path}
end
