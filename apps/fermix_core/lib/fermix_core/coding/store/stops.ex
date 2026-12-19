defmodule FermixCore.Coding.Store.Stops do
  @moduledoc """
  The queued Stops `Memory.Repo` keeps with their routes, run in its own
  process: queue a Stop in the request claim, list the ones waiting for a
  computer, mark one it did not take, and record the first durable decision.
  The home's side, which sends and delivers them, is `Coding.Home.Stops`.
  """
  alias FermixCore.Coding.Protocol
  alias FermixCore.StoreSql, as: DB

  @batch 32
  @outcome_kinds Enum.map_join(Protocol.outcomes(), ",", &"'#{&1}'")

  @doc "The most queued Stops one drain delivers."
  @spec batch() :: pos_integer()
  def batch, do: @batch

  @doc "In the request claim transaction, before the first transport write."
  @spec queue(term(), map()) :: {:ok, tuple()} | {:error, term()}
  def queue(conn, %{stop: %{receipt: receipt} = stop} = k) do
    sql = """
    UPDATE coding_routes SET state='stop_pending',task_id=?,turn_id=?,destination=?
    WHERE home=? AND actor=? AND request_id=? AND state='claimed' AND origin='coding_cancel'
      AND EXISTS (SELECT 1 FROM coding_devices d WHERE d.home=coding_routes.home
        AND d.owner=coding_routes.owner AND d.executor_id=coding_routes.executor_id AND d.device=?
        AND d.generation=? AND d.epoch=? AND d.binding_revision=?)
    """

    args = [
      receipt["task_id"],
      receipt["turn_id"],
      Jason.encode!(stop),
      k.home,
      k.actor,
      k.id,
      stop.device,
      stop.generation,
      stop.epoch,
      k.binding_revision
    ]

    case DB.execute_changes(conn, sql, args) do
      {:ok, 1} -> {:ok, {:new, nil}}
      {:ok, 0} -> {:error, :not_authorized}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec execute(term(), tuple()) :: {:ok, term()} | {:error, term()}
  def execute(conn, {:pending, s}) do
    sql = """
    SELECT r.actor,r.request_id,r.digest,r.destination,d.device,d.client,d.generation,d.pairing
    FROM coding_routes r JOIN coding_devices d USING(home,owner,executor_id)
    WHERE r.state='stop_pending' AND r.home=? AND r.owner=? AND r.executor_id=?
      AND d.epoch=? AND d.binding_revision=? AND d.device=json_extract(r.destination,'$.device')
      AND d.generation=json_extract(r.destination,'$.generation') AND d.epoch=json_extract(r.destination,'$.epoch')
    ORDER BY r.created_at,r.rowid LIMIT ?
    """

    DB.query_all(conn, sql, [
      s.home,
      s.owner,
      s.executor_id,
      s.epoch,
      s.binding_revision,
      @batch + 1
    ])
  end

  def execute(conn, {:finish, s, k, decision}) do
    sql = """
    UPDATE coding_routes SET state=?,destination=?
    WHERE home=? AND actor=? AND request_id=? AND digest=? AND executor_id=? AND state='stop_pending'
    """

    {state, data} =
      case decision do
        {:confirmed, result} -> {"accepted", Jason.encode!(%{device: s.device, receipt: result})}
        {:rejected, _} -> {"rejected", nil}
      end

    case DB.execute_changes(conn, sql, [
           state,
           data,
           s.home,
           s.actor,
           k.id,
           k.digest,
           s.executor_id
         ]) do
      {:ok, 1} -> {:ok, decision}
      {:ok, 0} -> settled(conn, s, k.id)
      {:error, reason} -> {:error, reason}
    end
  end

  # Marks a queued Stop its computer did not take, once: `true` only the
  # first time, so the home logs when it starts failing and not at every
  # exchange. The decision `:finish` records replaces the mark.
  def execute(conn, {:undelivered, s, k}) do
    sql = """
    UPDATE coding_routes SET destination=json_set(destination,'$.undelivered',1)
    WHERE home=? AND actor=? AND request_id=? AND digest=? AND executor_id=? AND state='stop_pending'
      AND json_extract(destination,'$.undelivered') IS NULL
    """

    case DB.execute_changes(conn, sql, [s.home, k.actor, k.id, k.digest, s.executor_id]) do
      {:ok, changed} -> {:ok, changed == 1}
      {:error, reason} -> {:error, reason}
    end
  end

  def execute(conn, {:status, s, id}) do
    sql = """
    SELECT r.state,r.task_id,r.turn_id,coalesce(n.kind,json_extract(r.destination,'$.receipt.status'))
    FROM coding_routes r LEFT JOIN coding_notices n
      ON n.home=r.home AND n.owner=r.owner AND n.executor_id=r.executor_id
      AND n.task_id=r.task_id AND n.turn_id=r.turn_id AND n.kind IN (#{@outcome_kinds})
    WHERE r.home=? AND r.actor=? AND r.request_id=? AND r.owner=? AND r.executor_id=?
      AND r.origin='coding_cancel' AND r.turn_id IS NOT NULL
    """

    case DB.query_all(conn, sql, [s.home, s.actor, id, s.owner, s.executor_id]) do
      {:ok, []} ->
        {:ok, :other}

      {:ok, [["rejected", _, _, _]]} ->
        {:error, :previously_rejected}

      {:ok, [[_, task, turn, status]]} ->
        {:ok,
         %{
           "executor_id" => s.executor_id,
           "task_id" => task,
           "turn_id" => turn,
           "status" => Protocol.outcome(status)
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A watch can reconcile the route while the first reply is in flight.
  # The first durable decision wins for both callers.
  defp settled(conn, s, id) do
    case execute(conn, {:status, s, id}) do
      {:ok, %{"status" => status} = row} when status != "stop_pending" -> {:ok, {:confirmed, row}}
      {:error, :previously_rejected} -> {:ok, {:rejected, :previously_rejected}}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_receipt}
    end
  end
end
