defmodule FermixCore.Coding.Executor.Discovery do
  @moduledoc """
  At most five source pages per job. A persisted cursor survives work and
  engine boundaries. A scan that could list every session but not all it
  knows of them (`incomplete`, a reason from coding.schema.json) ends its
  last page incomplete for that reason; a failed page is the caller's.
  `paged` says whether a page left the list "indexing" on the way, which
  whoever asked meanwhile was told.
  """

  alias FermixCore.Harness.MachineStore

  @pages 5

  @doc "How many source pages one job reads at most."
  @spec pages() :: pos_integer()
  def pages, do: @pages

  @spec batch(map(), GenServer.server(), function(), function(), String.t() | nil) ::
          {:ok, map()} | {:error, term()}
  def batch(source, store, fetch, current \\ fn -> true end, incomplete \\ nil)
      when is_map(source) and is_function(fetch, 1) and is_function(current, 0) and
             (is_nil(incomplete) or is_binary(incomplete)) do
    with {:ok, %{cursor: cursor}} <- catalog(store, {:progress, source}) do
      job = %{
        source: source,
        store: store,
        fetch: fetch,
        current: current,
        incomplete: incomplete
      }

      scan(job, cursor, [], 0, @pages)
    end
  end

  defp scan(_, cursor, _seen, changed, 0),
    do: {:ok, %{cursor: cursor, changed: changed, coverage: :indexing, paged: true}}

  defp scan(job, cursor, seen, changed, left) do
    seen = [cursor | seen]

    with {:ok, rows, next} <- job.fetch.(cursor),
         :ok <- advances(next, seen) do
      save(job, rows, next, seen, changed, left)
    end
  end

  defp save(job, rows, next, seen, changed, left) do
    coverage =
      cond do
        not is_nil(next) -> :indexing
        job.incomplete -> {:incomplete, job.incomplete}
        true -> :complete
      end

    with true <- job.current.() or {:error, :profile_changed},
         {:ok, n} <- catalog(job.store, {:page, job.source, rows, next, coverage}) do
      if is_nil(next),
        do: finish(job, coverage, changed + n, left < @pages),
        else: scan(job, next, seen, changed + n, left - 1)
    end
  end

  @doc """
  The sessions `source` lists that only the agent wrote and whose transcript
  is gone from disk, each with its revision. Outside a complete pass one may
  have moved, as a rollout Codex archives does.
  """
  @spec gone(map(), GenServer.server()) :: {:ok, [[term()]]} | {:error, term()}
  def gone(source, store) when is_map(source) do
    with {:ok, known} <- catalog(store, {:transcripts, source}),
         do: {:ok, for([id, revision, path] <- known, deleted?(path), do: [id, revision])}
  end

  # A complete pass saw every session the agent keeps, each at its current
  # transcript. A session it knows of whose transcript is gone from disk
  # was deleted by the agent and leaves the list.
  defp finish(job, :complete, changed, paged) do
    with {:ok, gone} <- gone(job.source, job.store),
         {:ok, n} <- catalog(job.store, {:vanished, job.source, gone}) do
      {:ok, %{changed: changed + n, cursor: nil, coverage: :complete, paged: paged}}
    end
  end

  defp finish(_job, coverage, changed, paged),
    do: {:ok, %{changed: changed, cursor: nil, coverage: coverage, paged: paged}}

  defp deleted?(path), do: match?({:error, :enoent}, File.lstat(path))

  defp advances(nil, _seen), do: :ok

  defp advances(next, seen) do
    if next in seen, do: {:error, :repeated_cursor}, else: :ok
  end

  defp catalog(store, op), do: MachineStore.operation({:catalog, op}, server: store)
end
