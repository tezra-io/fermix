defmodule FermixOpik.Application do
  @moduledoc """
  Starts the exporter only when a destination is enabled.

  Disabled (the default): an empty supervisor — zero overhead, nothing attached.
  Enabled: one `Sender` per enabled destination (`FermixOpik.destinations/0`),
  each under its own name with its own client and config, and one `Aggregator`
  that hands every closed trace to all of them; then `Reporter.attach/1`
  subscribes to Fermix's telemetry. Started automatically because `fermix_opik`
  is an OTP app; add it as a dependency of the Fermix release to switch it on.
  """

  use Application

  require Logger

  alias FermixOpik.Aggregator
  alias FermixOpik.Reporter
  alias FermixOpik.Sender

  @impl true
  def start(_type, _args) do
    destinations = FermixOpik.destinations()
    opts = [strategy: :one_for_one, name: FermixOpik.Supervisor]

    with {:ok, pid} <- Supervisor.start_link(children(destinations), opts) do
      if destinations != [], do: attach(destinations)
      {:ok, pid}
    end
  end

  defp children([]), do: []

  defp children(destinations) do
    senders = Enum.map(destinations, &{&1.name, sender_name(&1.name)})

    Enum.map(destinations, &sender_spec/1) ++
      [
        {Aggregator,
         project: FermixOpik.project_name(),
         senders: senders,
         ttl_ms: Application.get_env(:fermix_opik, :trace_ttl_ms, 120_000),
         max_queue: Application.get_env(:fermix_opik, :max_queue, 500)}
      ]
  end

  defp sender_spec(destination) do
    Supervisor.child_spec(
      {Sender,
       name: sender_name(destination.name), client: destination.client, config: destination.config},
      id: {Sender, destination.name}
    )
  end

  defp sender_name(:opik), do: FermixOpik.Sender.Opik
  defp sender_name(:arize_phoenix), do: FermixOpik.Sender.ArizePhoenix

  defp attach(destinations) do
    case Reporter.attach() do
      :ok ->
        Logger.info("FermixOpik exporting traces to #{describe(destinations)}")

      {:error, :already_exists} ->
        :ok
    end
  end

  defp describe(destinations) do
    Enum.map_join(destinations, " and ", fn destination ->
      "#{destination.name} at #{destination.config.base_url} (project #{destination.project})"
    end)
  end

  @impl true
  def stop(_state) do
    Reporter.detach()
    :ok
  end
end
