defmodule FermixOpik.Aggregator do
  @moduledoc """
  GenServer that drives `FermixOpik.Aggregation` for live telemetry.

  The `Reporter` casts raw events here (cheap, off the emitting process). This
  server folds them into the session/trace tree and, whenever a top-level run
  finishes, hands the assembled trace to every destination's `Sender`. A
  periodic sweep force-flushes traces whose root never signalled completion, and
  a queue-length guard on each `Sender` keeps a stalled destination from ever
  building unbounded state. The guard is per sender: a backed-up destination, or
  one whose sender is not running, drops only its own copy of a trace, with a
  warning saying which, and the others still receive it.
  """

  use GenServer

  require Logger

  alias FermixOpik.Aggregation
  alias FermixOpik.Sender

  @sweep_interval_ms 30_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Fold one telemetry event (called from the Reporter)."
  @spec record(GenServer.server(), [atom()], map(), map(), DateTime.t()) :: :ok
  def record(server \\ __MODULE__, event, measurements, metadata, at) do
    GenServer.cast(server, {:event, event, measurements, metadata, at})
  end

  @impl true
  def init(opts) do
    state = %{
      agg:
        Aggregation.new(
          project: Keyword.fetch!(opts, :project),
          ttl_ms: Keyword.get(opts, :ttl_ms, 120_000)
        ),
      # `[{destination_name, sender}]`, one per enabled destination.
      senders: senders!(Keyword.fetch!(opts, :senders)),
      max_queue: Keyword.get(opts, :max_queue, 500)
    }

    schedule_sweep()
    {:ok, state}
  end

  @impl true
  def handle_cast({:event, event, measurements, metadata, at}, state) do
    {agg, closed} =
      Aggregation.apply_event(state.agg, event, measurements, metadata, %{
        at: at,
        mono: System.monotonic_time(:microsecond)
      })

    deliver_all(closed, state)
    {:noreply, %{state | agg: agg}}
  end

  @impl true
  def handle_info(:sweep, state) do
    {agg, closed} = Aggregation.sweep(state.agg, System.monotonic_time(:microsecond))
    deliver_all(closed, state)
    schedule_sweep()
    {:noreply, %{state | agg: agg}}
  end

  @impl true
  def terminate(_reason, state) do
    {_agg, closed} = Aggregation.drain(state.agg)
    deliver_all(closed, state)
    :ok
  end

  defp deliver_all(closed, state), do: Enum.each(closed, &deliver(&1, state))

  # Every sender gets its own copy by cast, so one destination's backlog or
  # failure never stops, delays or reroutes another's delivery.
  defp deliver(closed, state) do
    Enum.each(state.senders, fn {destination, sender} ->
      deliver_to(destination, sender, closed, state.max_queue)
    end)
  end

  defp deliver_to(destination, sender, closed, max_queue) do
    case queue_length(sender) do
      :not_running ->
        Logger.warning("FermixOpik #{destination} sender is not running; dropping a trace")

      queued when queued > max_queue ->
        Logger.warning(
          "FermixOpik #{destination} sender backlog over #{max_queue}; dropping a trace"
        )

      _queued ->
        Sender.deliver(sender, closed)
    end
  end

  # A sender that is not registered (restarting) or has exited is not running:
  # a cast to it would be lost without a word.
  defp queue_length(sender) do
    with pid when is_pid(pid) <- GenServer.whereis(sender),
         {:message_queue_len, queued} <- Process.info(pid, :message_queue_len) do
      queued
    else
      _not_running -> :not_running
    end
  end

  defp senders!(senders) do
    if senders != [] and Keyword.keyword?(senders),
      do: senders,
      else:
        raise(
          ArgumentError,
          "expected :senders as [{destination, sender}], got: #{inspect(senders)}"
        )
  end

  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_interval_ms)
end
