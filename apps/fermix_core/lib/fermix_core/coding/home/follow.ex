defmodule FermixCore.Coding.Home.Follow do
  @moduledoc """
  Owns the home's per-computer change subscriptions. A standing watch
  has one bounded request on the linked computer. Its renewal is also a
  cursor heartbeat for the apps. No CLI poll or session process is needed.
  """
  use GenServer
  require Logger

  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.Sync
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Harness.Config
  alias FermixCore.Memory.Repo

  @repair_ms 30_000
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @spec reconcile(keyword()) :: :ok
  def reconcile(opts \\ []) when is_list(opts),
    do: Activity.signal(opts, :code_follow, :reconcile)

  @spec following?(map()) :: boolean()
  def following?(s) when is_map(s) do
    reg = Keyword.get(s.opts, :registry, FermixCore.Coding.Registry)

    is_atom(reg) and reg != nil and Process.whereis(reg) != nil and
      Registry.lookup(reg, {:following, s.executor_id}) != []
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    registry = Keyword.get(opts, :registry, FermixCore.Coding.Registry)
    {:ok, _} = Registry.register(registry, :code_follow, nil)

    s = %{
      opts: opts,
      registry: registry,
      repo: Keyword.get(opts, :repo, Repo),
      jobs: %{},
      timer: nil
    }

    {:ok, s, {:continue, :boot}}
  end

  @impl true
  def handle_continue(:boot, s), do: {:noreply, refresh(s)}

  @impl true
  def handle_info(:reconcile, s), do: {:noreply, refresh(s)}
  def handle_info(:repair, s), do: {:noreply, refresh(%{s | timer: nil})}

  def handle_info({ref, result}, s) when is_map_key(s.jobs, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, finished(s, ref, result)}
  end

  def handle_info({:DOWN, ref, :process, _, _}, s) when is_map_key(s.jobs, ref),
    do: {:noreply, finished(s, ref, {:error, :watch_stopped})}

  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def terminate(_, s) do
    if s.timer, do: Process.cancel_timer(s.timer)
    Enum.each(s.jobs, fn {_, job} -> Task.shutdown(job.task, :brutal_kill) end)
  end

  defp refresh(s) do
    with true <- Keyword.get(s.opts, :enabled?, &Config.enabled?/0).(),
         {:ok, true} <- Repo.coding(:present?, server: s.repo),
         {:ok, [_ | _] = rows} <- Repo.coding(:watch_bindings, server: s.repo) do
      rows |> Enum.reduce(s, &subscribe/2) |> schedule()
    else
      {:error, _} ->
        Logger.warning("Code could not restore its change subscriptions")
        schedule(s)

      _ ->
        s
    end
  end

  defp schedule(%{timer: nil} = s),
    do: %{s | timer: Process.send_after(self(), :repair, @repair_ms)}

  defp schedule(s), do: s

  defp subscribe(row, s) do
    # A new offer can arrive before the previous link reports its loss.
    # Keep the latest binding and coalesce requests behind that one watch.
    case Enum.find(s.jobs, fn {_, job} -> job.row.executor_id == row.executor_id end) do
      nil -> start(row, s)
      {ref, job} -> put_in(s.jobs[ref], %{job | row: row, pending: true})
    end
  end

  # `seen` is the list revision the computer's last answer carried, which
  # the next watch hands back so a change between two watches is not lost.
  defp start(row, s, seen \\ nil) do
    opts = s.opts
    task = Task.async(fn -> follow(row, opts, seen) end)
    put_in(s.jobs[task.ref], %{row: row, task: task, pending: false, seen: seen})
  end

  defp follow(row, opts, seen) do
    with {:ok, s} <- Service.resume(row, opts) do
      case s do
        %{peer: _} -> remote(s, seen)
        _ -> local(s)
      end
    end
  end

  defp remote(s, seen) do
    registry = Keyword.get(s.opts, :registry, FermixCore.Coding.Registry)

    with {:ok, _} <- Registry.register(registry, {:following, s.executor_id}, nil),
         {:ok, _, rev} <- Sync.follow(s, seen),
         :ok <- Activity.committed(s),
         do: {:renew, rev}
  end

  defp local(s) do
    with {:ok, n} <- Sync.pull(s),
         :ok <- Activity.committed(s) do
      if n == 100, do: :renew, else: :idle
    end
  end

  defp finished(s, ref, result) do
    {job, jobs} = Map.pop(s.jobs, ref)
    next = settled(%{s | jobs: jobs}, result)

    case result do
      {:renew, rev} -> start(job.row, next, rev)
      _ when job.pending or result == :renew -> start(job.row, next, job.seen)
      _ -> next
    end
  end

  defp settled(s, {:renew, rev}) when is_integer(rev), do: s
  defp settled(s, result) when result in [:renew, :idle], do: s

  defp settled(s, {:error, why})
       when why in [:link_denied, :stale_binding, :not_authorized, :disabled, :executor_offline],
       do: s

  defp settled(s, _problem) do
    Logger.warning("Code delivery is delayed on an execution computer")
    schedule(s)
  end
end
