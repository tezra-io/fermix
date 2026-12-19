defmodule FermixCore.Coding.Executor.Folders do
  @moduledoc """
  Code directory identity is local to one executor. A repository is a
  grouping hint. A grant on a physical folder covers it and every folder
  inside it, for execution as for reading.
  No personal-agent workspace or shell allowlist grants Code access.
  """

  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Sandbox.Config
  alias FermixCore.Sandbox.PathPolicy
  alias FermixCore.Setup.ConfigStore

  # A folder that is gone, not a path, or one Code never opens (the home
  # folder, Fermix's own) has no grant. Any other refusal, such as a
  # permission error or a damaged repository, is the computer failing to
  # read it, and the next look tries again.
  @gone [:folder_unavailable, :protected_root, :invalid_folder]

  @doc "Browse directories from opaque handles. The user home is a listing anchor, never a grant."
  @spec page(map(), map()) :: {:ok, map()} | {:error, term()}
  def page(scope, request) when is_map(scope) and is_map(request) do
    limit = min(32, Map.get(request, "limit", 32))

    with {:ok, root} <- directory(scope, request["parent_id"]),
         {:ok, names} <- FermixNif.directory_names(root),
         sorted = Enum.sort(names),
         {:ok, start} <- page_start(root, sorted, request["cursor"]),
         candidates = Enum.slice(sorted, start, limit),
         folders = entries(candidates, root, scope),
         {:ok, rows} <- catalog(scope, {:folders, scope, folders}) do
      next = if length(sorted) > start + limit, do: position(root, sorted, start + limit)
      {:ok, %{folders: Enum.reverse(rows), next_cursor: next}}
    end
  end

  defp directory(s, nil), do: physical(Keyword.get_lazy(s.opts, :os_home, &System.user_home!/0))

  defp directory(s, id) do
    with {:ok, item} <- catalog(s, {:folder, s, id}),
         {:ok, %{folder_id: ^id, cwd: dir}} <- folder(item.cwd, s, s.opts) do
      {:ok, dir}
    else
      {:ok, _} -> {:error, :folder_changed}
      {:error, reason} -> {:error, reason}
    end
  end

  defp entries(names, root, s) do
    opts = for_scan(s.opts)

    for name <- names,
        String.valid?(name),
        not String.starts_with?(name, "."),
        not Regex.match?(~r/[\x00-\x1F\x7F]/, name),
        byte_size(name) <= 255,
        path = Path.join(root, name),
        {:ok, %{type: :directory}} <- [File.lstat(path)],
        {:ok, row} <- [folder(path, s, opts)],
        do: row
  end

  defp page_start(_, _, nil), do: {:ok, 0}

  defp page_start(root, names, token) do
    with {:ok, <<offset::64, _::binary>>} <- Base.url_decode64(token, padding: false),
         true <- offset < length(names) and position(root, names, offset) == token do
      {:ok, offset}
    else
      _ -> {:error, :stale_page}
    end
  end

  defp position(root, names, offset) do
    digest = Protocol.digest(%{root: root, entries: names, offset: offset})
    Base.url_encode64(<<offset::64, digest::binary>>, padding: false)
  end

  defp catalog(s, op), do: MachineStore.operation({:catalog, op}, server: s.store)

  @spec folder(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def folder("/" <> _ = dir, %{executor_id: executor} = scope, opts)
      when is_binary(executor) and is_list(opts) do
    with {:ok, cwd} <- physical(dir),
         {:ok, policy} <- Keyword.get_lazy(opts, :page_policy, fn -> policy(opts) end),
         :ok <- allowed(cwd, policy),
         {:ok, root, common} <- worktree_root(cwd),
         :ok <- allowed(root, policy) do
      key = Map.take(scope, [:home, :owner, :executor_id])
      project = if common, do: Protocol.digest(Map.put(key, :repository, common))

      {:ok,
       %{
         folder_id: Protocol.digest(Map.put(key, :folder, cwd)),
         project_id: project,
         root: root,
         cwd: cwd
       }}
    end
  end

  def folder(_, _, _), do: {:error, :invalid_folder}

  @doc "The handle of a working directory no grant can cover: gone, or one Code never opens."
  @spec unavailable(String.t()) :: String.t()
  def unavailable(cwd) when is_binary(cwd), do: Protocol.digest(%{missing: cwd})

  @doc "The handle of a working directory the computer could not read when it last looked."
  @spec unreadable(String.t()) :: String.t()
  def unreadable(cwd) when is_binary(cwd), do: Protocol.digest(%{unreadable: cwd})

  @doc "The handle a session takes for its working directory when `folder/3` refuses it."
  @spec refused(String.t(), term()) :: String.t()
  def refused(cwd, reason) when is_binary(cwd) and reason in @gone, do: unavailable(cwd)
  def refused(cwd, _reason) when is_binary(cwd), do: unreadable(cwd)

  @doc "Whether a handle is one `refused/2` gave for this working directory."
  @spec refused?(String.t(), String.t()) :: boolean()
  def refused?(id, cwd) when is_binary(id) and is_binary(cwd),
    do: id in [unavailable(cwd), unreadable(cwd)]

  @spec recheck(map(), map(), keyword()) :: :ok | {:error, term()}
  def recheck(%{root: root, cwd: cwd, folder_id: id}, scope, opts)
      when is_map(scope) and is_list(opts) do
    case folder(cwd, scope, opts) do
      {:ok, %{folder_id: ^id, root: ^root, cwd: ^cwd}} -> :ok
      {:ok, _} -> {:error, :folder_changed}
      {:error, reason} -> {:error, reason}
    end
  end

  defp physical(path) do
    with {:ok, resolved} <- PathPolicy.resolve_links(path),
         {:ok, %{type: :directory}} <- File.stat(resolved) do
      {:ok, resolved}
    else
      {:ok, _} -> {:error, :folder_unavailable}
      {:error, reason} when reason in [:enoent, :enotdir] -> {:error, :folder_unavailable}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Resolve protected roots once per read-only discovery page. Approval always rechecks them."
  @spec for_scan(keyword()) :: keyword()
  def for_scan(opts) when is_list(opts), do: Keyword.put(opts, :page_policy, policy(opts))

  defp policy(opts) do
    protected =
      Keyword.get_lazy(opts, :protected, fn -> PathPolicy.protected_paths(Config.current()) end)

    home = Keyword.get_lazy(opts, :home, &ConfigStore.fermix_home/0)
    user = Keyword.get_lazy(opts, :os_home, &System.user_home!/0)

    with {:ok, protected} <- protected_paths(protected),
         {:ok, private} <- PathPolicy.resolve_links(home),
         {:ok, account} <- PathPolicy.resolve_links(user) do
      {:ok, {private, protected, account}}
    end
  end

  defp allowed(root, {private, protected, account}) do
    if PathPolicy.protected?(root, [private | protected]) or
         PathPolicy.protected?(private, [root]) or
         PathPolicy.protected?(account, [root]), do: {:error, :protected_root}, else: :ok
  end

  defp protected_paths(paths) do
    Enum.reduce_while(paths, {:ok, []}, fn name, {:ok, acc} ->
      case PathPolicy.resolve_links(name) do
        {:ok, path} -> {:cont, {:ok, [path | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp worktree_root(cwd) do
    case repository(cwd, 64) do
      :plain -> {:ok, cwd, nil}
      found -> found
    end
  end

  defp repository(_dir, 0), do: {:error, :folder_too_deep}

  defp repository(dir, remaining) do
    dot = Path.join(dir, ".git")

    case File.lstat(dot) do
      {:ok, %{type: :directory}} -> {:ok, dir, dot}
      {:ok, %{type: :regular, size: n}} when n <= 4096 -> worktree(dir, dot)
      {:ok, _} -> {:error, :invalid_git_directory}
      {:error, :enoent} -> ascend(dir, remaining)
      {:error, reason} -> {:error, reason}
    end
  end

  defp ascend("/", _), do: :plain
  defp ascend(dir, n), do: repository(Path.dirname(dir), n - 1)

  defp worktree(dir, dot) do
    with {:ok, "gitdir: " <> git} <- bounded_read(dot),
         {:ok, metadata} <- physical(Path.expand(String.trim(git), dir)),
         {:ok, common} <- common_dir(metadata, dot) do
      {:ok, dir, common}
    else
      _ -> {:error, :invalid_git_directory}
    end
  end

  # A linked worktree names its repository's shared directory and points
  # back at this folder. Without `commondir` the metadata is a repository
  # of its own, as a submodule's is, once it holds a `HEAD`.
  defp common_dir(metadata, dot) do
    commondir = Path.join(metadata, "commondir")

    case File.lstat(commondir) do
      {:error, :enoent} -> own_repository(metadata)
      _ -> linked(metadata, commondir, dot)
    end
  end

  defp linked(metadata, commondir, dot) do
    with {:ok, target} <- bounded_read(commondir),
         {:ok, common} <- physical(Path.expand(String.trim(target), metadata)),
         {:ok, reverse} <- bounded_read(Path.join(metadata, "gitdir")),
         {:ok, ^dot} <- PathPolicy.resolve_links(Path.expand(String.trim(reverse), metadata)) do
      {:ok, common}
    end
  end

  defp own_repository(metadata) do
    case bounded_read(Path.join(metadata, "HEAD")) do
      {:ok, _head} -> {:ok, metadata}
      {:error, reason} -> {:error, reason}
    end
  end

  defp bounded_read(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular, size: n}} when n <= 4096 -> File.read(path)
      _ -> {:error, :invalid_git_directory}
    end
  end
end
