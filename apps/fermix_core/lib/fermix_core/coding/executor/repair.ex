defmodule FermixCore.Coding.Executor.Repair do
  @moduledoc """
  Refresh at most one page of metadata. A quiet tick never starts a provider:
  the harness is asked only of files that are new or changed
  (`c:FermixCore.Coding.Harness.refresh/3`). One whose sessions are not files has none: its
  list is looked at instead, where it has one (`Index`).
  `deleted` says that a listed session's transcript is gone: whether its agent
  deleted it only a complete scan can tell (`Discovery`), which is the caller's
  to start.
  """
  require Logger

  alias FermixCore.Coding.Executor.Discovery
  alias FermixCore.Coding.Executor.SessionFile
  alias FermixCore.Coding.Executor.Sources
  alias FermixCore.Coding.Executor.Watcher
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Harness.MachineStore

  @spec run(map(), GenServer.server(), keyword(), :repair | MapSet.t(), String.t() | nil) ::
          {:ok, map()} | {:error, term()}
  def run(source, store, opts, work, cursor) when is_map(source) and is_list(opts) do
    with {:ok, files, after_file} <- paths(source, work, cursor),
         {:ok, marks} <- catalog(store, {:marks, source, files}),
         changed = changed_files(files, marks),
         {:ok, seen} <- refresh(source, store, opts, changed, after_file),
         {:ok, deleted} <- deleted(source, store, work, files) do
      {:ok, Map.put(seen, :deleted, deleted)}
    end
  end

  # Looked for once the changes are saved, among them the new place of a
  # transcript that moved: at every regular check, and when a named file is
  # no longer there.
  defp deleted(source, store, work, files) do
    if work == :repair or Enum.any?(files, &match?({:error, :enoent}, File.lstat(&1))) do
      with {:ok, gone} <- Discovery.gone(source, store), do: {:ok, gone != []}
    else
      {:ok, false}
    end
  end

  defp paths(%{vendor: vendor, dir: dir}, :repair, cursor) do
    if Harnesses.can?(vendor, :files) do
      with {:ok, files} <- Harnesses.fetch!(vendor).files(dir, cursor), do: slice(files)
    else
      {:ok, [], nil}
    end
  end

  defp paths(source, %MapSet{} = set, cursor) do
    paths = for file <- set, {:ok, verified} <- [Watcher.check(source, file)], do: verified
    {:ok, paths, cursor}
  end

  defp slice(files) do
    after_file = if length(files) > 50, do: Enum.at(files, 49)
    {:ok, Enum.take(files, 50), after_file}
  end

  defp changed_files(files, marks) do
    for path <- files,
        {:ok, %{type: :regular} = stat} <- [File.lstat(path, time: :posix)],
        stamp = SessionFile.stamp(stat),
        marks[path] != stamp,
        do: {path, stamp}
  end

  defp refresh(_source, _store, _opts, [], cursor),
    do: {:ok, %{changed: 0, reads: 0, after_file: cursor}}

  defp refresh(source, store, opts, files, cursor) do
    with {:ok, rows} <- Harnesses.fetch!(source.vendor).refresh(source, files, opts),
         do: save(source, store, opts, rows, length(files), cursor)
  end

  # A file the computer cannot read yet, such as one still being written
  # or a rollout Codex has not indexed for this account, stays pending for
  # the next change or pass; it never makes the agent's list incomplete.
  defp save(source, store, opts, rows, count, cursor) do
    pending = count - length(rows)
    if pending > 0, do: Logger.debug("Code left #{pending} #{source.vendor} files pending")

    with true <- Sources.current(opts).() or {:error, :profile_changed},
         {:ok, n} <- catalog(store, {:delta, source, rows}),
         do: {:ok, %{changed: n, reads: count, after_file: cursor}}
  end

  defp catalog(store, op), do: MachineStore.operation({:catalog, op}, server: store)
end
