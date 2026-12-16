defmodule FermixCore.Coding.Repair do
  @moduledoc """
  Refresh at most one page of metadata. A quiet tick never starts a provider.
  Claude headers are local. For Codex a new or changed rollout is verified
  against the account-scoped native index before it can acquire an identity.
  """
  alias FermixCore.Coding.Sources
  alias FermixCore.Coding.Transcript
  alias FermixCore.Coding.Watcher
  alias FermixCore.Harness.MachineStore

  @spec run(map(), GenServer.server(), keyword(), :repair | MapSet.t(), String.t() | nil) ::
          {:ok, map()} | {:error, term()}
  def run(source, store, opts, work, cursor) when is_map(source) and is_list(opts) do
    with {:ok, files, after_file} <- paths(source, work, cursor),
         {:ok, marks} <- catalog(store, {:marks, source, files}) do
      changed = changed_files(files, marks)
      refresh(source, store, opts, changed, after_file)
    end
  end

  defp paths(%{vendor: "claude", dir: dir}, :repair, cursor) do
    with {:ok, files} <- Sources.files(dir, cursor), do: slice(files)
  end

  defp paths(%{vendor: "codex", dir: dir}, :repair, cursor) do
    folders = [Path.join(dir, "sessions"), Path.join(dir, "archived_sessions")]

    files =
      folders
      |> Enum.sort()
      |> Stream.flat_map(&rollouts(&1, 4))
      |> Stream.filter(&(is_nil(cursor) or &1 > cursor))
      |> Enum.take(51)

    slice(files)
  end

  defp paths(source, %MapSet{} = set, cursor) do
    paths = for file <- set, {:ok, verified} <- [Watcher.check(source, file)], do: verified
    {:ok, paths, cursor}
  end

  defp slice(files) do
    after_file = if length(files) > 50, do: Enum.at(files, 49)
    {:ok, Enum.take(files, 50), after_file}
  end

  defp rollouts(dir, depth) do
    with {:ok, %{type: :directory}} <- File.lstat(dir), {:ok, names} <- File.ls(dir) do
      names |> Enum.sort() |> Stream.flat_map(&children(dir, &1, depth))
    else
      _ -> []
    end
  end

  defp children(dir, name, depth) do
    cond do
      String.ends_with?(name, ".jsonl") -> [Path.join(dir, name)]
      depth > 0 and Regex.match?(~r/^\d{2,4}$/, name) -> rollouts(Path.join(dir, name), depth - 1)
      true -> []
    end
  end

  defp changed_files(files, marks) do
    for path <- files,
        {:ok, %{type: :regular} = stat} <- [File.lstat(path, time: :posix)],
        stamp = Transcript.stamp(stat),
        marks[path] != stamp,
        do: {path, stamp}
  end

  defp refresh(_source, _store, _opts, [], cursor),
    do: {:ok, %{changed: 0, reads: 0, after_file: cursor}}

  defp refresh(%{vendor: "claude"} = source, store, opts, files, cursor) do
    results = for {file, _} <- files, do: Sources.claude_entry(file, source, [], opts)
    rows = for {:ok, row} <- results, do: row
    coverage = if length(results) == length(rows), do: :complete, else: :incomplete

    with true <- Sources.current(opts).() or {:error, :profile_changed},
         {:ok, n} <- catalog(store, {:delta, source, rows}),
         :ok <- coverage(store, source, coverage) do
      {:ok, %{changed: n, reads: length(files), after_file: cursor, coverage: coverage}}
    end
  end

  defp refresh(%{vendor: "codex"} = source, store, opts, files, cursor) do
    with {:ok, result} <- Sources.scan(source, store, opts),
         true <- Sources.current(opts).() or {:error, :profile_changed},
         {:ok, :marked} <- catalog(store, {:mark_files, source, files}) do
      {:ok, Map.merge(result, %{reads: length(files), after_file: cursor})}
    end
  end

  defp coverage(_store, _s, :complete), do: :ok

  defp coverage(store, s, :incomplete) do
    with {:ok, :updated} <- catalog(store, {:incomplete, s}), do: :ok
  end

  defp catalog(store, op), do: MachineStore.operation({:catalog, op}, server: store)
end
