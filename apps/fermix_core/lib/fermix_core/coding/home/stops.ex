defmodule FermixCore.Coding.Home.Stops do
  @moduledoc """
  The primary can accept an explicit Stop for a linked turn while its computer
  is asleep. Keep the validated, content-free request with its route until the
  executor confirms it. Only Stop can be delivered on reconnect. A new hello
  must still match the requesting device, grant, home epoch and computer.
  The queued Stops themselves are `Coding.Store.Stops`, run inside
  `Memory.Repo`.
  """
  alias FermixCore.Coding.Home.Route
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store
  alias FermixCore.Memory.Repo
  require Logger

  @batch Store.Stops.batch()
  # What the computer answers a Stop with: stopping, or the outcome the turn
  # settled with as the apps read it.
  @confirmed ["stopping" | Enum.map(Protocol.outcomes(), &Protocol.outcome/1)]

  @spec intent(map(), map()) :: map() | nil
  def intent(%{peer: _} = s, %{"type" => "coding_cancel"} = req) do
    %{
      device: s.device,
      generation: s.generation,
      epoch: s.epoch,
      request: req,
      # In the wire shape. A computer answers a Stop with `status` alone;
      # only this receipt, kept by the home, also names the task, the turn
      # and the computer.
      receipt: %{
        "status" => "stop_pending",
        "task_id" => req["task_id"],
        "turn_id" => req["turn_id"],
        "executor_id" => s.executor_id
      }
    }
  end

  def intent(_, _), do: nil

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

  @doc """
  Delivers the queued Stops, oldest first, and stops at the first one its
  computer does not take. That one answers `{:error, {:undelivered, reason}}`
  and is logged here when it starts failing and again when it is answered,
  never at every exchange in between; one that unpairing or pairing its
  device again withdraws is closed there (`Coding.Store.Stops.closed/1`).
  """
  @spec drain(map()) :: :ok | {:error, term()}
  def drain(%{peer: _} = s) do
    with {:ok, rows} <- home(s, {:pending, s}),
         :ok <- Enum.reduce_while(Enum.take(rows, @batch), :ok, &deliver(s, &1, &2)) do
      if length(rows) > @batch, do: {:error, :stop_backlog}, else: :ok
    end
  end

  defp deliver(s, [actor, id, digest, data | _] = row, :ok) do
    queued = Jason.decode(data)

    case send_queued(s, row, queued) do
      {:ok, decision} ->
        :ok = answered(s, queued, decision)
        {:cont, :ok}

      {:error, reason} ->
        :ok = undelivered(s, %{actor: actor, id: id, digest: digest}, reason)
        {:halt, {:error, {:undelivered, reason}}}
    end
  end

  defp send_queued(s, [actor, id, digest, _, device, client, generation, pairing], queued) do
    binding =
      Map.merge(Map.take(s, [:home, :owner, :executor_id, :binding_revision, :epoch]), %{
        device: device,
        client: if(client == "phone", do: :phone, else: :desktop),
        pairing: pairing,
        generation: generation
      })

    with {:ok, %{"request" => %{"type" => "coding_cancel", "request_id" => ^id} = req}} <- queued,
         :ok <- Protocol.validate(req),
         true <- Protocol.digest(req) == digest and req["executor_id"] == s.executor_id,
         {:ok, %{actor: ^actor} = target} <- Service.resume(binding, s.opts) do
      forward(target, %{id: id, digest: digest, stop: intent(target, req)}, req)
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_receipt}
    end
  end

  defp undelivered(s, k, reason) do
    case home(s, {:undelivered, s, k}) do
      {:ok, true} ->
        Logger.warning(
          "coding: a queued Stop for #{s.executor_id} is not delivered yet: #{inspect(reason)}. " <>
            "It is tried again at every exchange and logged again once it is answered."
        )

      {:ok, false} ->
        :ok

      {:error, why} ->
        Logger.warning(
          "coding: a queued Stop for #{s.executor_id} is not delivered yet: #{inspect(reason)}, " <>
            "and the store did not record that: #{inspect(why)}"
        )
    end
  end

  defp answered(s, {:ok, %{"undelivered" => 1}}, decision) do
    Logger.warning(
      "coding: the queued Stop for #{s.executor_id} that was not delivered is answered: " <>
        inspect(decision)
    )
  end

  defp answered(_, _, _), do: :ok

  defp forward(s, k, req) do
    if Service.permitted?(s),
      do: confirm(s, k, Route.call(s, req)),
      else: {:error, :not_authorized}
  end

  defp confirm(s, k, {:ok, %{"status" => status}})
       when status in @confirmed do
    result = %{k.stop.receipt | "status" => status}
    home(s, {:finish, s, k, {:confirmed, result}})
  end

  defp confirm(s, k, {:error, why} = error) do
    if Protocol.uncertain?(why), do: error, else: home(s, {:finish, s, k, {:rejected, why}})
  end

  defp confirm(_, _, _), do: {:error, :outcome_unknown}

  defp home(s, op), do: Repo.coding({:route, {:stop, op}}, server: s.repo)
end
