defmodule FermixCore.Coding.Store.Restart do
  @moduledoc """
  Serialized with admission in MachineStore. The revision identifies the
  exact local writers shown to the owner. A deferred restart is event driven:
  the transaction releasing the final writer wakes the requester. No timer
  ends an active operation or turns a missed approval into a restart.
  The count a restart prompt shows is `Coding.Executor.Restart.active/0`.
  """

  alias FermixCore.Coding.Protocol
  alias FermixCore.StoreSql, as: DB

  @type snapshot :: %{
          count: non_neg_integer(),
          waiting: non_neg_integer(),
          revision: String.t(),
          runs: [map()]
        }
  @spec snapshot(term()) :: {:ok, snapshot()} | {:error, term()}
  def snapshot(nil), do: snapshot_of([])

  def snapshot(conn) do
    sql = """
    SELECT g.holder,g.generation,g.request_id,g.source,g.state,r.task_id,r.turn_id,
      COALESCE(t.vendor,one.vendor) FROM coding_reservations g
      LEFT JOIN coding_requests r ON g.holder=r.holder AND g.generation=r.generation
        AND g.request_id=r.request_id
      LEFT JOIN coding_threads t ON t.thread_id=g.holder
      LEFT JOIN coding_runs one ON one.run_id=g.holder
    WHERE g.source IN ('code','one_shot') AND g.state IN ('starting','running','waiting','stopping')
    ORDER BY g.holder
    """

    with {:ok, rows} <- DB.query_all(conn, sql, []), do: snapshot_of(rows)
  end

  defp snapshot_of(rows) do
    runs =
      for [_, _, _, source, status, task, turn, agent] <- Enum.take(rows, 50) do
        Map.reject(
          %{
            "source" => source,
            "state" => status,
            "task_id" => task,
            "turn_id" => turn,
            "agent" => agent
          },
          fn {_, v} -> is_nil(v) end
        )
      end

    waiting = Enum.count(rows, &(Enum.at(&1, 4) == "waiting"))

    {:ok,
     %{
       count: length(rows),
       waiting: waiting,
       runs: runs,
       revision: Protocol.digest(%{writers: rows})
     }}
  end

  @doc false
  @spec decide(map(), :hold | :defer | :now | :cancel, String.t(), pid()) :: {term(), map()}
  def decide(
        %{drain: %{revision: revision, listener: listener}} = state,
        :cancel,
        revision,
        listener
      ),
      do: {{:ok, :cancelled}, clear(state)}

  def decide(state, :cancel, _revision, _listener), do: {{:error, :writers_changed}, state}

  def decide(%{drain: %{listener: owner}} = state, _choice, _revision, listener)
      when owner != listener,
      do: {{:error, :restart_pending}, state}

  def decide(state, choice, revision, listener)
      when choice in [:defer, :hold, :now] and is_binary(revision) and is_pid(listener) do
    case snapshot(state.conn) do
      {:ok, %{revision: ^revision}} -> arm(state, choice, revision, listener)
      {:ok, _} -> {{:error, :writers_changed}, state}
      {:error, reason} -> {{:error, reason}, state}
    end
  end

  defp arm(state, :now, revision, listener) do
    sql = """
    UPDATE coding_reservations SET state='stopping'
    WHERE source!='external' AND state IN ('starting','running','waiting')
    """

    case DB.execute(state.conn, sql, []) do
      :ok ->
        {{:ok, :stopping}, hold(state, revision, listener, :stopping)}

      {:error, reason} ->
        {{:error, reason}, state}
    end
  end

  defp arm(state, :hold, revision, listener),
    do: {{:ok, :held}, hold(state, revision, listener, :held)}

  defp arm(state, :defer, revision, listener) do
    {{:ok, :deferred}, after_commit(hold(state, revision, listener, :deferred))}
  end

  defp hold(state, rev, listener, stage) do
    watch = Process.monitor(listener)
    drain = %{revision: rev, listener: listener, stage: stage, watch: watch}
    Map.put(clear(state), :drain, drain)
  end

  defp clear(%{drain: %{watch: watch}} = state) when is_reference(watch) do
    Process.demonitor(watch, [:flush])
    Map.delete(state, :drain)
  end

  defp clear(state), do: state

  @doc """
  The engine is going away (`FermixCore.EngineStop`): no writer starts here
  again, whatever hold a restart had taken, and a deferred one asks for no
  second restart as its last writer ends. Nothing lifts it.
  """
  @spec engine_stopping(map()) :: map()
  def engine_stopping(state) when is_map(state) do
    drain = %{revision: nil, listener: nil, stage: :engine_stopping, watch: nil}
    Map.put(clear(state), :drain, drain)
  end

  @spec after_commit(map()) :: map()
  def after_commit(%{drain: %{stage: :deferred} = d} = state) do
    case snapshot(state.conn) do
      {:ok, %{count: 0}} ->
        send(d.listener, {:coding_drained, d.revision})
        put_in(state.drain.stage, :ready)

      {:ok, _remaining} ->
        state

      {:error, reason} ->
        notify_error(state, reason)
    end
  end

  def after_commit(state), do: state

  defp notify_error(state, reason) do
    send(state.drain.listener, {:coding_restart_failed, reason})
    clear(state)
  end
end
