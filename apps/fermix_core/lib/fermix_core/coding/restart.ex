defmodule FermixCore.Coding.Restart do
  @moduledoc """
  Serialized with admission in MachineStore. The revision identifies the
  exact local writers shown to the owner. A deferred restart is event driven:
  the transaction releasing the final writer wakes the requester. No timer
  ends an active operation or turns a missed approval into a restart.
  """

  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.Repo.KeptSql, as: DB

  @type snapshot :: %{count: non_neg_integer(), revision: String.t()}
  @spec snapshot(term()) :: {:ok, snapshot()} | {:error, term()}
  def snapshot(conn) do
    sql = """
    SELECT holder, generation, request_id FROM coding_reservations
    WHERE source IN ('code','one_shot') AND state IN ('starting','running','waiting','stopping')
    ORDER BY holder
    """

    with {:ok, rows} <- DB.query_all(conn, sql, []) do
      {:ok, %{count: length(rows), revision: Protocol.digest(%{writers: rows})}}
    end
  end

  @spec active() :: non_neg_integer() | :unknown
  def active do
    case MachineStore.operation(:restart_snapshot) do
      {:ok, %{count: count}} -> count
      {:error, :no_coding_agent} -> 0
      {:error, {:store_unavailable, :not_running}} -> 0
      {:error, _reason} -> :unknown
    end
  end

  @doc false
  @spec decide(map(), :defer | :now | :cancel, String.t(), pid()) :: {term(), map()}
  def decide(
        %{drain: %{revision: revision, listener: listener}} = state,
        :cancel,
        revision,
        listener
      ),
      do: {{:ok, :cancelled}, Map.delete(state, :drain)}

  def decide(state, :cancel, _revision, _listener), do: {{:error, :writers_changed}, state}

  def decide(state, choice, revision, listener)
      when choice in [:defer, :now] and is_binary(revision) and is_pid(listener) do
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
        {{:ok, :stopping},
         Map.put(state, :drain, %{revision: revision, listener: listener, stage: :stopping})}

      {:error, reason} ->
        {{:error, reason}, state}
    end
  end

  defp arm(state, :defer, revision, listener) do
    hold = %{revision: revision, listener: listener, stage: :deferred}
    {{:ok, :deferred}, after_commit(Map.put(state, :drain, hold))}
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
    Map.delete(state, :drain)
  end
end
