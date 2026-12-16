defmodule FermixCore.Coding.Discovery do
  @moduledoc "At most five source pages per job. A persisted cursor survives work and engine boundaries."

  alias FermixCore.Harness.MachineStore

  @spec batch(map(), GenServer.server(), function(), function()) ::
          {:ok, map()} | {:error, term()}
  def batch(source, store, fetch, current \\ fn -> true end)
      when is_map(source) and is_function(fetch, 1) and is_function(current, 0) do
    with {:ok, %{cursor: cursor}} <- catalog(store, {:progress, source}) do
      scan(
        %{source: source, store: store, fetch: fetch, current: current},
        cursor,
        MapSet.new(),
        0,
        5
      )
    end
  end

  defp scan(_, cursor, _seen, changed, 0),
    do: {:ok, %{cursor: cursor, changed: changed, coverage: :indexing}}

  defp scan(job, cursor, seen, changed, left) do
    seen = MapSet.put(seen, cursor)

    with {status, rows, next} when status in [:ok, :incomplete] <- job.fetch.(cursor),
         :ok <- advances(next, seen) do
      save(job, rows, next, seen, changed, left, status)
    else
      {:error, reason} -> incomplete(job, reason)
    end
  end

  defp save(job, rows, next, seen, changed, left, status) do
    coverage =
      cond do
        status == :incomplete or job[:incomplete] -> :incomplete
        is_nil(next) -> :complete
        true -> :indexing
      end

    with true <- job.current.() or {:error, :profile_changed},
         {:ok, n} <- catalog(job.store, {:page, job.source, rows, next, coverage}) do
      if is_nil(next),
        do: {:ok, %{changed: changed + n, cursor: nil, coverage: coverage}},
        else:
          scan(
            Map.put(job, :incomplete, coverage == :incomplete),
            next,
            seen,
            changed + n,
            left - 1
          )
    end
  end

  defp advances(nil, _seen), do: :ok

  defp advances(next, seen) do
    if MapSet.member?(seen, next), do: {:error, :repeated_cursor}, else: :ok
  end

  defp incomplete(job, reason) do
    case catalog(job.store, {:incomplete, job.source}) do
      {:ok, _} -> {:error, reason}
      {:error, other} -> {:error, other}
    end
  end

  defp catalog(store, op), do: MachineStore.operation({:catalog, op}, server: store)
end
