defmodule FermixCore.Coding.Home.Stops do
  @moduledoc """
  The primary can accept an explicit Stop for a linked turn while its computer
  is asleep. Keep the validated, content-free request with its route until the
  executor confirms it. Only Stop can be delivered on reconnect. A new hello
  must still match the requesting device, grant, home epoch and computer.
  """
  alias FermixCore.Coding.Home.Route
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Protocol
  alias FermixCore.Memory.Repo
  alias FermixCore.StoreSql, as: DB

  @batch 32

  @spec intent(map(), map()) :: map() | nil
  def intent(%{peer: _} = s, %{"type" => "coding_cancel"} = req) do
    %{
      device: s.device,
      generation: s.generation,
      epoch: s.epoch,
      request: req,
      receipt: %{
        status: "stop_pending",
        task_id: req["task_id"],
        turn_id: req["turn_id"],
        executor_id: s.executor_id
      }
    }
  end

  def intent(_, _), do: nil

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
      receipt.task_id,
      receipt.turn_id,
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

  @spec send_request(map(), map()) :: {:ok, map()} | {:error, term()}
  def send_request(%{peer: %{connected: false}}, %{stop: stop}), do: {:ok, stop.receipt}

  def send_request(%{peer: _} = s, %{stop: stop} = k) do
    case forward(s, k, stop.request) do
      {:ok, {:confirmed, receipt}} ->
        {:ok, receipt}

      {:ok, {:rejected, reason}} ->
        {:error, reason}

      {:error, reason} = error ->
        if Protocol.uncertain?(reason), do: {:ok, stop.receipt}, else: error
    end
  end

  @spec drain(map()) :: :ok | {:error, term()}
  def drain(%{peer: _} = s) do
    with {:ok, rows} <- home(s, {:pending, s}),
         :ok <- Enum.reduce_while(Enum.take(rows, @batch), :ok, &deliver(s, &1, &2)) do
      if length(rows) > @batch, do: {:error, :stop_backlog}, else: :ok
    end
  end

  defp deliver(s, [actor, id, digest, data, device, client, generation, pairing], :ok) do
    binding =
      Map.merge(Map.take(s, [:home, :owner, :executor_id, :binding_revision, :epoch]), %{
        device: device,
        client: if(client == "phone", do: :phone, else: :desktop),
        pairing: pairing,
        generation: generation
      })

    with {:ok, %{"request" => %{"type" => "coding_cancel", "request_id" => ^id} = req}} <-
           Jason.decode(data),
         :ok <- Protocol.validate(req),
         true <- Protocol.digest(req) == digest and req["executor_id"] == s.executor_id,
         {:ok, %{actor: ^actor} = target} <- Service.resume(binding, s.opts),
         key = %{id: id, digest: digest, stop: intent(target, req)},
         {:ok, _decision} <- forward(target, key, req) do
      {:cont, :ok}
    else
      {:error, reason} -> {:halt, {:error, reason}}
      _ -> {:halt, {:error, :invalid_receipt}}
    end
  end

  defp forward(s, k, req) do
    if Service.permitted?(s),
      do: confirm(s, k, Route.call(s, req)),
      else: {:error, :not_authorized}
  end

  defp confirm(s, k, {:ok, %{"status" => status}})
       when status in ~w(stopping completed failed stopped unknown) do
    result = %{k.stop.receipt | status: status}
    home(s, {:finish, s, k, {:confirmed, result}})
  end

  defp confirm(s, k, {:error, why} = error) do
    if Protocol.uncertain?(why), do: error, else: home(s, {:finish, s, k, {:rejected, why}})
  end

  defp confirm(_, _, _), do: {:error, :outcome_unknown}

  defp home(s, op), do: Repo.coding({:route, {:stop, op}}, server: s.repo)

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

  def execute(conn, {:status, s, id}) do
    sql = """
    SELECT r.state,r.task_id,r.turn_id,coalesce(n.kind,json_extract(r.destination,'$.receipt.status'))
    FROM coding_routes r LEFT JOIN coding_notices n
      ON n.home=r.home AND n.owner=r.owner AND n.executor_id=r.executor_id
      AND n.task_id=r.task_id AND n.turn_id=r.turn_id AND n.kind IN ('completed','failed','interrupted','unknown')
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
           executor_id: s.executor_id,
           task_id: task,
           turn_id: turn,
           status: Protocol.outcome(status)
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A watch can reconcile the route while the first reply is in flight.
  # The first durable decision wins for both callers.
  defp settled(conn, s, id) do
    case execute(conn, {:status, s, id}) do
      {:ok, %{status: status} = row} when status != "stop_pending" -> {:ok, {:confirmed, row}}
      {:error, :previously_rejected} -> {:ok, {:rejected, :previously_rejected}}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_receipt}
    end
  end
end
