defmodule FermixTestSupport.SafeRm do
  @moduledoc """
  Fail-closed cleanup helpers for tests.

  These helpers are intentionally stricter than File.rm*/1. They only delete
  paths that resolve under a Fermix-marked test path and reject ambiguous or
  high-risk locations.

  Nearly every test runs them, so they do their file work in the caller's
  process (`File` with its `[:raw]` option, `:file` with `:raw`, `:prim_file`
  where neither has a raw form), not in the VM's one file server, which every
  other test's file calls queue behind (`FermixTestSupport.FileServerCalls`).
  Only `System.tmp_dir!/0`'s look at the temp folder, and `Path.expand/1`'s at
  the current folder for a relative path, still ask it. A marker is looked for
  from the path up, so the nearest one ends the search, and a folder is made
  from the leaf up, so one call makes it when its parent exists.
  """

  # The most folders a path walk goes up, as the marker search always has.
  @max_depth 64
  # Deeper than a full path can reach: PATH_MAX is 4,096 bytes on Linux and
  # 1,024 on macOS, and each level takes two or more.
  @max_tree_depth 2_048

  @spec make_tmp_dir!(String.t()) :: String.t()
  def make_tmp_dir!(prefix) when is_binary(prefix) and prefix != "" do
    suffix =
      "#{System.system_time(:nanosecond)}-#{System.unique_integer([:positive, :monotonic])}"

    # Nest under a fixed "fermix-test" component so the returned dir is deep
    # enough that paths created under it clear the strictest SafeRm floor on
    # every host. Linux CI's System.tmp_dir!() is /tmp, so without this the dir
    # is 3 segments and a path one level under it (e.g. <dir>/<plugin>) is only
    # 4 — below FermixCore.Plugins.Dist.SafeRm's @min_segments (5). That guard
    # is green on macOS's deep /var/folders tmp and red on Linux CI.
    dir =
      System.tmp_dir!()
      |> Path.join("fermix-test")
      |> Path.join(safe_prefix(prefix) <> "-#{suffix}")
      |> Path.expand()

    mark!(dir)
    dir
  end

  @spec mark!(String.t()) :: :ok
  def mark!(path) when is_binary(path) do
    dir = Path.expand(path)
    :ok = mkdir_p!(dir, @max_depth)
    marker = Path.join(dir, marker_name())
    ok!(:file.write_file(marker, "", [:raw]), "write to file", marker)
  end

  @spec rm(String.t()) :: :ok | {:error, term()}
  def rm(path) do
    with {:ok, checked} <- checked_path(path),
         result when result in [:ok, {:error, :enoent}] <- :file.delete(checked, [:raw]) do
      :ok
    else
      {:error, reason} -> {:error, reason}
    end
  end

  @spec rm!(String.t()) :: :ok
  def rm!(path) do
    case rm(path) do
      :ok -> :ok
      {:error, reason} -> raise ArgumentError, "unsafe test cleanup rejected: #{inspect(reason)}"
    end
  end

  @spec rm_rf(String.t()) :: :ok | {:error, term()}
  def rm_rf(path) do
    with {:ok, checked} <- checked_path(path) do
      remove_tree(checked, @max_tree_depth)
    end
  end

  @spec rm_rf!(String.t()) :: :ok
  def rm_rf!(path) do
    case rm_rf(path) do
      :ok -> :ok
      {:error, reason} -> raise ArgumentError, "unsafe test cleanup rejected: #{inspect(reason)}"
    end
  end

  defp checked_path(path) when is_binary(path) and path != "" do
    expanded = Path.expand(path)

    with {:ok, resolved} <- resolve_for_check(expanded),
         :ok <- reject_protected(expanded),
         :ok <- reject_protected(resolved),
         :ok <- reject_shallow(resolved),
         :ok <- require_safe_test_path(expanded, resolved) do
      {:ok, expanded}
    end
  end

  defp checked_path(_path), do: {:error, :invalid_path}

  defp resolve_for_check(path) do
    if exists?(path) do
      realpath(path)
    else
      resolve_missing(path)
    end
  end

  defp resolve_missing(path) do
    parent = Path.dirname(path)

    case realpath(parent) do
      {:ok, resolved_parent} -> {:ok, Path.join(resolved_parent, Path.basename(path))}
      {:error, reason} -> {:error, {:unresolved_parent, reason, parent}}
    end
  end

  defp reject_protected(path) do
    if protected_path?(path) do
      {:error, {:protected_path, path}}
    else
      :ok
    end
  end

  defp reject_shallow(path) do
    parts = Path.split(path)

    if length(parts) < 3 do
      {:error, {:path_too_shallow, path}}
    else
      :ok
    end
  end

  defp require_safe_test_path(expanded, resolved) do
    cond do
      marker_in_ancestors?(expanded) -> :ok
      marker_in_ancestors?(resolved) -> :ok
      fermix_tmp_path?(resolved) -> :ok
      true -> {:error, {:missing_test_marker, expanded}}
    end
  end

  defp marker_in_ancestors?(path) do
    path
    |> ancestors()
    |> Enum.any?(&exists?(Path.join(&1, marker_name())))
  end

  defp fermix_tmp_path?(path) do
    with {:ok, tmp} <- realpath(System.tmp_dir!()) do
      inside_or_equal?(path, tmp) and Enum.any?(Path.split(path), &fermix_component?/1)
    else
      {:error, _reason} -> false
    end
  end

  # The path and each folder above it, nearest first.
  defp ancestors(path) do
    path
    |> Path.expand()
    |> do_ancestors([], @max_depth)
  end

  defp do_ancestors(_path, acc, 0), do: Enum.reverse(acc)

  defp do_ancestors(path, acc, remaining) do
    parent = Path.dirname(path)
    acc = [path | acc]

    if parent == path do
      Enum.reverse(acc)
    else
      do_ancestors(parent, acc, remaining - 1)
    end
  end

  defp safe_prefix(prefix) do
    if String.starts_with?(prefix, "fermix-"), do: prefix, else: "fermix-#{prefix}"
  end

  defp protected_path?(path) do
    Enum.any?(protected_paths(), &inside_or_equal?(path, &1)) or unsafe_fermix_home?(path)
  end

  defp protected_paths do
    [
      "/",
      System.user_home!(),
      Path.join(System.user_home!(), ".fermix"),
      Path.join(System.user_home!(), ".fermix-dev"),
      "/etc",
      "/usr",
      "/bin",
      "/sbin",
      "/System",
      "/Library"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&Path.expand/1)
  end

  defp unsafe_fermix_home?(path) do
    case System.get_env("FERMIX_HOME") do
      nil -> false
      home -> inside_or_equal?(path, Path.expand(home)) and not fermix_tmp_path?(path)
    end
  end

  defp realpath(path) do
    path
    |> String.to_charlist()
    |> :prim_file.read_link_all()
    |> case do
      {:ok, chars} -> {:ok, chars |> List.to_string() |> Path.expand()}
      {:error, :einval} -> {:ok, Path.expand(path)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp exists?(path), do: File.exists?(path, [:raw])

  # What File.mkdir_p!/1 leaves, made from the leaf up: File.mkdir_p!/1 makes
  # and stats every folder from the root down, even where all of them exist.
  defp mkdir_p!(dir, 0),
    do: raise(ArgumentError, "more than #{@max_depth} folders to make: #{dir}")

  defp mkdir_p!(dir, remaining) do
    case :prim_file.make_dir(dir) do
      :ok ->
        :ok

      {:error, :eexist} ->
        if File.dir?(dir, [:raw]),
          do: :ok,
          else: ok!({:error, :eexist}, "make directory (with -p)", dir)

      {:error, :enoent} ->
        :ok = mkdir_p!(Path.dirname(dir), remaining - 1)
        mkdir_p!(dir, remaining - 1)

      {:error, _reason} = error ->
        ok!(error, "make directory (with -p)", dir)
    end
  end

  defp ok!(:ok, _action, _path), do: :ok

  defp ok!({:error, reason}, action, path),
    do: raise(File.Error, reason: reason, action: action, path: path)

  # File.rm_rf/1's walk, run here: a symlink is removed and never followed,
  # every child is tried even after one stays, a folder that cannot be listed
  # is still removed when empty, and a path already gone is no error. What
  # stays is the error: the first entry that could not be removed, or a
  # folder that could not be listed, since either is why the tree stays.
  defp remove_tree(path, 0), do: {:error, {:too_deep, path}}

  defp remove_tree(path, remaining) do
    case :file.read_link_info(path, [:raw]) do
      {:ok, info} -> remove_entry(path, File.Stat.from_record(info).type, remaining)
      {:error, reason} when reason in [:enoent, :enotdir] -> :ok
      {:error, reason} -> {:error, {reason, path}}
    end
  end

  defp remove_entry(path, :directory, remaining) do
    children = remove_children(path, remaining)

    case removed(:prim_file.del_dir(path), path) do
      :ok -> :ok
      folder_error -> first_error(children, folder_error)
    end
  end

  defp remove_entry(path, _type, _remaining), do: removed(:file.delete(path, [:raw]), path)

  defp remove_children(path, remaining) do
    case :prim_file.list_dir_all(path) do
      {:ok, names} ->
        Enum.reduce(names, :ok, fn name, result ->
          first_error(result, remove_tree(Path.join(path, name), remaining - 1))
        end)

      {:error, reason} ->
        {:error, {reason, path}}
    end
  end

  defp first_error(:ok, result), do: result
  defp first_error(error, _result), do: error

  defp removed(:ok, _path), do: :ok
  defp removed({:error, :enoent}, _path), do: :ok
  defp removed({:error, reason}, path), do: {:error, {reason, path}}

  defp inside_or_equal?(path, root), do: path == root or String.starts_with?(path, root <> "/")
  defp fermix_component?(part), do: String.starts_with?(part, "fermix")
  defp marker_name, do: ".fermix-test-root"
end
