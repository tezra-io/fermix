defmodule FermixCore.Coding.Executor.Files do
  @moduledoc "Read explicit checkout files on the executor. Never open a client-supplied path."
  require Logger
  alias FermixCoding.FileName
  alias FermixCore.Coding.Executor.Checkout
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Reference
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Sandbox.Config
  alias FermixCore.Sandbox.PathPolicy
  alias FermixCore.Setup.ConfigStore

  @limit 4_194_304

  @doc """
  Whether the folder's files say anything of the session `task`: not where its harness does not
  work in its folder (`Harnesses.works_in_folder?/1`), and then a request for one is refused.
  A folder that is asked about by itself, for a specification, is no session's.
  """
  @spec worked_in(map()) :: :ok | {:error, :unsupported_operation}
  def worked_in(%{agent: agent}),
    do: if(Harnesses.works_in_folder?(agent), do: :ok, else: {:error, :unsupported_operation})

  def worked_in(task) when is_map(task), do: :ok

  @spec page(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def page(s, task, req) when is_map(s) and is_map(task) and is_map(req) do
    # Fifty of the longest handles and escaped names fit a Code line.
    limit = Map.get(req, "limit", 50)

    with :ok <- worked_in(task),
         {:ok, ctx} <- Reference.context(s, task),
         {:ok, dir, path} <- directory(ctx, task, req["directory_id"], s.opts),
         {:ok, entries} <- Folders.names(path),
         names = entries |> Enum.filter(&FileName.visible?/1) |> order(),
         digest = sha256(:erlang.term_to_binary({dir, names})),
         {:ok, index} <- offset(ctx, digest, req["cursor"]) do
      items = entries(ctx, task, dir, Enum.slice(names, index, limit), s.opts)

      next =
        if index + limit < length(names),
          do: Reference.issue(ctx, %{page: digest, index: index + limit})

      {:ok, %{files: items, next_cursor: next}}
    end
  end

  @doc """
  Names in the order a listing shows them, as Finder orders them: case and
  accents aside, a run of digits as one unit by its value ("file2" before
  "file10"), and names equal that way by their exact bytes, so the order
  is total and a page cursor, an index into it, stays where it was.
  """
  @spec order([String.t()]) :: [String.t()]
  def order(names) when is_list(names), do: Enum.sort_by(names, &{order_key(&1), &1})

  # A character is its folded code point; a run of digits stands where its
  # first digit would, after any character below `0` and before any above.
  defp order_key(name) when is_binary(name) do
    folded =
      name
      |> :unicode.characters_to_nfd_binary()
      |> String.replace(~r/\p{Mn}/u, "")
      |> String.downcase()

    for [run] <- Regex.scan(~r/[0-9]+|[^0-9]/u, folded) do
      case run do
        <<digit, _::binary>> when digit in ?0..?9 -> {?0, String.to_integer(run)}
        <<char::utf8>> -> {char, 0}
      end
    end
  end

  defp entries(ctx, task, dir, names, opts) do
    found =
      for name <- names,
          rel = if(dir == "", do: name, else: Path.join(dir, name)),
          {:ok, _, stat} <- [locate(task, rel, opts)],
          do: {name, rel, stat}

    changed = changed(task, for({_, rel, %{type: :regular}} <- found, do: rel))

    for {name, rel, stat} <- found,
        id = Reference.issue(ctx, %{relative: rel, stamp: stamp(stat)}),
        byte_size(id) <= 2048 do
      %{file_id: id, name: name, directory: stat.type == :directory, size: stat.size}
      |> mark(rel, stat, changed)
    end
  end

  # A folder outside Git, or a repository with no commit, has no word on
  # change; any other fault is logged and leaves the word out.
  defp changed(task, files) do
    case Checkout.changed(task, files) do
      {:ok, changed} ->
        changed

      {:error, :no_commit} ->
        nil

      {:error, reason} ->
        Logger.warning("Code could not compare listed files with the commit: #{inspect(reason)}")
        nil
    end
  end

  defp mark(item, rel, %{type: :regular}, %MapSet{} = changed),
    do: Map.put(item, :changed, MapSet.member?(changed, rel))

  defp mark(item, _rel, _stat, _changed), do: item

  defp directory(_ctx, t, nil, _opts), do: {:ok, "", t.cwd}

  # A handle that names no folder Code may list (another view's, a file's,
  # a page's, or one gone or outside the folder) is `invalid_directory`; a
  # fault that kept the computer from looking keeps its own code.
  defp directory(ctx, t, id, opts) do
    with {:ok, %{"relative" => rel}} <- Reference.open(ctx, id),
         {:ok, path, %{type: :directory}} <- locate(t, rel, opts) do
      {:ok, rel, path}
    else
      {:ok, _not_a_folder} ->
        {:error, :invalid_directory}

      {:ok, _path, _not_a_folder} ->
        {:error, :invalid_directory}

      {:error, reason} when reason in [:invalid_reference, :access_required] ->
        {:error, :invalid_directory}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp offset(_, _, nil), do: {:ok, 0}

  defp offset(ctx, digest, id) do
    case Reference.open(ctx, id) do
      {:ok, %{"page" => ^digest, "index" => n}} when is_integer(n) and n >= 0 -> {:ok, n}
      _ -> {:error, :stale_page}
    end
  end

  @spec get(map(), map(), String.t()) :: {:ok, map()} | {:error, term()}
  def get(s, t, id) when is_map(s) and is_map(t) and is_binary(id) do
    with :ok <- worked_in(t),
         {:ok, ctx} <- Reference.context(s, t),
         {:ok, %{"relative" => rel, "stamp" => stamp}} <- Reference.open(ctx, id),
         {:ok, path, stat} <- locate(t, rel, s.opts),
         true <- stat.type == :regular and stamp(stat) == stamp,
         {:ok, bytes} <- read(path, stat),
         {:ok, mime} <- mime(bytes, rel) do
      {:ok,
       %{
         file_id: id,
         relative: rel,
         bytes: bytes,
         mime: mime,
         sha256: sha256(bytes),
         size: byte_size(bytes),
         stamp: stamp
       }}
    else
      false -> {:error, :file_changed}
      {:ok, _not_a_file} -> {:error, :invalid_reference}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Reopen a previously approved reference, with the same path and content
  checks. A file gone, no longer a plain file or with other bytes is
  `file_changed`; a file the computer cannot read keeps its own fault.
  """
  @spec verified(map(), map(), String.t(), String.t()) :: {:ok, binary()} | {:error, atom()}
  def verified(s, t, relative, digest)
      when is_map(s) and is_map(t) and is_binary(relative) and is_binary(digest) do
    with {:ok, path, %{type: :regular} = stat} <- locate(t, relative, s.opts),
         {:ok, bytes} <- read(path, stat),
         true <- sha256(bytes) == digest do
      {:ok, bytes}
    else
      false -> {:error, :file_changed}
      {:ok, _path, _not_a_file} -> {:error, :file_changed}
      {:error, :access_required} -> {:error, :file_changed}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Whether `file`, opened earlier, is still that file, by its stamp alone:
  `:current`; `:changed` once it is edited, gone or no longer a file Code
  may open; or the fault that kept the computer from looking.
  """
  @spec current(map(), map(), map()) :: :current | :changed | {:error, term()}
  def current(s, t, file) when is_map(s) and is_map(t) and is_map(file) do
    case locate(t, file.relative, s.opts) do
      {:ok, _, stat} -> if stamp(stat) == file.stamp, do: :current, else: :changed
      {:error, :access_required} -> :changed
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The physical path and status of `rel` inside the task's folder. A path
  Code may not open, or one that is gone, is `access_required`; a folder on
  the way the OS will not let the computer look through is
  `folder_unreadable`, and any other fault keeps its own code.
  """
  @spec locate(map(), String.t(), keyword()) ::
          {:ok, String.t(), File.Stat.t()} | {:error, atom()}
  def locate(%{cwd: dir}, rel, opts) when is_binary(rel) and is_list(opts) do
    candidate = Path.join(dir, rel)

    with true <- Path.type(rel) == :relative and byte_size(rel) in 1..1024,
         true <- FileName.visible?(rel),
         {:ok, ^candidate} <- PathPolicy.resolve_links(candidate),
         false <- protected?(candidate, opts),
         {:ok, stat} <- File.lstat(candidate, time: :posix),
         true <- stat.type == :directory or (stat.type == :regular and stat.links == 1) do
      {:ok, candidate, stat}
    else
      {:error, reason} when is_atom(reason) and reason not in [:enoent, :enotdir] ->
        {:error, Folders.read_fault(reason)}

      _ ->
        {:error, :access_required}
    end
  end

  defp protected?(path, opts) do
    opts = resolved(opts)
    PathPolicy.protected?(path, [opts[:home] | opts[:protected]])
  end

  @doc """
  `opts` with the protected roots and Fermix's home `locate/3` checks every
  path against, read once for a pass that locates many files.
  """
  @spec resolved(keyword()) :: keyword()
  def resolved(opts) when is_list(opts) do
    opts
    |> Keyword.put_new_lazy(:protected, fn -> PathPolicy.protected_paths(Config.current()) end)
    |> Keyword.put_new_lazy(:home, &ConfigStore.fermix_home/0)
  end

  @doc """
  The bytes of the file `locate/3` found at `path` as `stat`: `file_changed`
  once it is no longer that file, `file_too_large` past 4 MiB.
  """
  @spec read(String.t(), File.Stat.t()) :: {:ok, binary()} | {:error, term()}
  def read(_path, %{size: size}) when size > @limit, do: {:error, :file_too_large}

  def read(path, stat) when is_binary(path) do
    with {:ok, fd} <- :file.open(path, [:binary, :raw, :read]) do
      try do
        with {:ok, actual} <- :file.read_file_info(fd, time: :posix),
             true <- stamp(File.Stat.from_record(actual)) == stamp(stat),
             {:ok, data} <- bytes(fd, stat.size),
             {:ok, last} <- File.lstat(path, time: :posix),
             true <- stamp(last) == stamp(stat) do
          {:ok, data}
        else
          failed -> read_failed(failed)
        end
      after
        :ok = :file.close(fd)
      end
    else
      failed -> read_failed(failed)
    end
  end

  # A stamp that moved, or a file that shrank or went away while it was
  # read, is a changed file; any other read fault keeps its own code.
  defp read_failed(false), do: {:error, :file_changed}
  defp read_failed(:eof), do: {:error, :file_changed}
  defp read_failed({:error, :enoent}), do: {:error, :file_changed}
  defp read_failed({:error, reason}), do: {:error, reason}

  defp bytes(_, 0), do: {:ok, ""}
  defp bytes(fd, n), do: :file.pread(fd, 0, n)

  @doc """
  How many seconds must lie between a file's times and a read of it for its
  stamp to show every later edit: a file changed closer to the read can
  change again within its stamp's second (Git's racy-file rule).
  """
  @spec racy_s() :: pos_integer()
  def racy_s, do: 2

  @doc "What a handle keeps of a file to know it again: device, inode, size and both times."
  @spec stamp(File.Stat.t()) :: [integer()]
  def stamp(stat), do: [stat.major_device, stat.inode, stat.size, stat.mtime, stat.ctime]

  @spec sha256(binary()) :: String.t()
  def sha256(data) when is_binary(data),
    do: Base.encode16(:crypto.hash(:sha256, data), case: :lower)

  @spec mime(binary(), String.t()) :: {:ok, String.t()} | {:error, atom()}
  def mime(<<137, "PNG\r\n", 26, 10, 13::32, "IHDR", width::32, height::32, _::binary>>, _)
      when width > 0 and height > 0 and width * height <= 24_000_000, do: {:ok, "image/png"}

  def mime(<<255, 216, 255, _::binary>>, _), do: {:ok, "image/jpeg"}

  def mime(bytes, rel) when is_binary(bytes) and is_binary(rel) do
    cond do
      String.downcase(Path.extname(rel)) in ~w(.png .jpg .jpeg .gif .webp) ->
        {:error, :unsupported_format}

      String.valid?(bytes) and not String.contains?(bytes, <<0>>) ->
        {:ok, "text/plain"}

      true ->
        {:error, :unsupported_format}
    end
  end
end
