defmodule FermixCore.Coding.Discovery do
  @moduledoc """
  At most five source pages per job. A persisted cursor survives work and
  engine boundaries. A scan that could list every session but not all it
  knows of them (`incomplete`, a reason from coding.schema.json) ends its
  last page incomplete for that reason; a failed page is the caller's.
  """

  alias FermixCore.Harness.MachineStore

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

      scan(job, cursor, [], 0, 5)
    end
  end

  defp scan(_, cursor, _seen, changed, 0),
    do: {:ok, %{cursor: cursor, changed: changed, coverage: :indexing}}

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
        do: {:ok, %{changed: changed + n, cursor: nil, coverage: coverage}},
        else: scan(job, next, seen, changed + n, left - 1)
    end
  end

  defp advances(nil, _seen), do: :ok

  defp advances(next, seen) do
    if next in seen, do: {:error, :repeated_cursor}, else: :ok
  end

  defp catalog(store, op), do: MachineStore.operation({:catalog, op}, server: store)
end
