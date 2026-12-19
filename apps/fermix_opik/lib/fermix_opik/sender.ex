defmodule FermixOpik.Sender do
  @moduledoc """
  Serializes trace deliveries to one destination off the agent's hot path.

  One process runs per enabled destination, each holding that destination's
  client (a `FermixOpik.Destination`) and its config. Closed traces are cast
  here and shipped one at a time. The `Aggregator` checks this process's mailbox
  length before casting and drops (with a log) once it exceeds `max_queue`, so a
  slow or unreachable destination can never apply backpressure to Fermix, nor
  delay another destination — observability must not degrade the thing it
  observes.
  """

  use GenServer

  require Logger

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @spec deliver(GenServer.server(), %{trace: map(), spans: [map()]}) :: :ok
  def deliver(server \\ __MODULE__, closed), do: GenServer.cast(server, {:deliver, closed})

  @impl true
  def init(opts) do
    {:ok, %{config: Keyword.fetch!(opts, :config), client: Keyword.fetch!(opts, :client)}}
  end

  @impl true
  def handle_cast({:deliver, closed}, state) do
    try do
      _result = state.client.send_trace(state.config, closed)
    rescue
      e ->
        Logger.warning(
          "FermixOpik.Sender (#{inspect(state.client)}): dropping trace — #{Exception.message(e)}"
        )
    end

    {:noreply, state}
  end
end
