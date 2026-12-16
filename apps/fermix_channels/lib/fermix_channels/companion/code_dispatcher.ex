defmodule FermixChannels.Companion.CodeDispatcher do
  @moduledoc """
  Primary-only Code outbox. Each delivery runs in a separate task with
  its own durable lease. A failed task or a home restart leaves the lease
  recoverable. A quiet outbox has no timer.
  """
  use GenServer
  require Logger
  alias FermixChannels.Mobile.Push
  alias FermixChannels.Mobile.Served
  alias FermixChannels.Mobile.Supervisor, as: MobileSupervisor
  alias FermixCore.Coding.Alert
  alias FermixCore.Coding.Protocol
  alias FermixCore.Memory.Repo

  @concurrency 8
  @io_ms 40_000
  @repair_ms 15_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    opts = Keyword.put_new(opts, :push, &push/1)
    registry = Keyword.get(opts, :registry, FermixCore.Coding.Registry)
    {:ok, _} = Registry.register(registry, :deliveries, nil)

    state = %{
      opts: opts,
      repo: Keyword.get(opts, :repo, Repo),
      jobs: %{},
      timer: nil,
      clock: Keyword.get(opts, :clock, fn -> System.system_time(:millisecond) end)
    }

    {:ok, state, {:continue, :recover}}
  end

  @impl true
  def handle_continue(:recover, s), do: {:noreply, drain(s)}

  @impl true
  def handle_info(:drain, s), do: {:noreply, drain(disarm(s))}
  def handle_info({:due, key}, %{timer: {key, _}} = s), do: {:noreply, drain(%{s | timer: nil})}

  def handle_info({ref, outcome}, s) when is_map_key(s.jobs, ref) do
    Process.demonitor(ref, [:flush])
    if outcome not in [:ok, :stale], do: Logger.warning("Code delivery was not recorded")
    {:noreply, completed(s, ref)}
  end

  def handle_info({:DOWN, ref, :process, _, _}, s) when is_map_key(s.jobs, ref) do
    Logger.warning("Code notification task stopped before recording its result")
    {:noreply, completed(s, ref)}
  end

  def handle_info({:bound, ref}, s) when is_map_key(s.jobs, ref) do
    {task, _} = Map.fetch!(s.jobs, ref)
    Task.shutdown(task, :brutal_kill)
    Logger.warning("Code notification transport did not answer within its lease")
    {:noreply, completed(s, ref)}
  end

  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def terminate(_, s) do
    disarm(s)

    Enum.each(s.jobs, fn {_, {task, timer}} ->
      Process.cancel_timer(timer)
      Task.shutdown(task, :brutal_kill)
    end)
  end

  defp completed(s, ref) do
    {{_, timer}, jobs} = Map.pop(s.jobs, ref)
    Process.cancel_timer(timer)
    drain(disarm(%{s | jobs: jobs}))
  end

  defp drain(%{jobs: jobs} = s) when map_size(jobs) >= @concurrency, do: s

  defp drain(s) do
    with true <- Keyword.get_lazy(s.opts, :published?, &Protocol.available?/0),
         {:ok, true} <- Repo.coding(:present?, server: s.repo),
         slots = @concurrency - map_size(s.jobs),
         {:ok, page} <- operation(s, {:claim, s.clock.(), slots}) do
      page |> Enum.reduce(s, &start/2) |> schedule()
    else
      {:error, _reason} -> recover(s)
      _ -> s
    end
  end

  defp start(d, s) do
    opts = s.opts

    task =
      Task.async(fn ->
        Process.flag(:sensitive, true)
        Alert.deliver(d, opts)
      end)

    bound = Process.send_after(self(), {:bound, task.ref}, @io_ms)
    put_in(s.jobs[task.ref], {task, bound})
  end

  defp operation(s, op), do: Repo.coding({:delivery, op}, server: s.repo)

  defp schedule(%{jobs: jobs} = s) when map_size(jobs) >= @concurrency, do: s

  defp schedule(s) do
    case operation(s, :next) do
      {:ok, nil} -> s
      {:ok, at} -> arm(s, at - s.clock.())
      {:error, _reason} -> recover(s)
    end
  end

  defp recover(s) do
    Logger.warning("The Code inbox is waiting for its delivery store")
    arm(s, @repair_ms)
  end

  defp arm(s, ms) do
    key = make_ref()
    timer = Process.send_after(self(), {:due, key}, ms |> max(0) |> min(:timer.hours(1)))
    %{s | timer: {key, timer}}
  end

  defp disarm(%{timer: nil} = s), do: s

  defp disarm(%{timer: {_, timer}} = s) do
    Process.cancel_timer(timer)
    %{s | timer: nil}
  end

  defp push(notice) do
    cond do
      MobileSupervisor.serving_phones?() -> Push.notify_code(notice)
      Served.phones?() -> {:retry, 0}
      true -> :disabled
    end
  end
end
