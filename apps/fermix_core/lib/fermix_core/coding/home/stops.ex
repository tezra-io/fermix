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
      # In the wire shape, the one the computer's own answer to Stop has.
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
