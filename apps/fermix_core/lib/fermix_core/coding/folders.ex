defmodule FermixCore.Coding.Folders do
  @moduledoc """
  Code directory identity is local to one executor. A repository is a
  grouping hint. An approved physical folder is a separate execution grant.
  No personal-agent workspace or shell allowlist grants Code access.
  """

  alias FermixCore.Coding.Protocol
  alias FermixCore.Sandbox.Config
  alias FermixCore.Sandbox.PathPolicy
  alias FermixCore.Setup.ConfigStore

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
    with {:ok, resolved} <- PathPolicy.resolve_links(path) do
      if File.dir?(resolved), do: {:ok, resolved}, else: {:error, :folder_unavailable}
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
         {:ok, target} <- bounded_read(Path.join(metadata, "commondir")),
         {:ok, common} <- physical(Path.expand(String.trim(target), metadata)),
         {:ok, reverse} <- bounded_read(Path.join(metadata, "gitdir")),
         {:ok, ^dot} <- PathPolicy.resolve_links(Path.expand(String.trim(reverse), metadata)) do
      {:ok, dir, common}
    else
      _ -> {:error, :invalid_git_directory}
    end
  end

  defp bounded_read(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular, size: n}} when n <= 4096 -> File.read(path)
      _ -> {:error, :invalid_git_directory}
    end
  end
end
