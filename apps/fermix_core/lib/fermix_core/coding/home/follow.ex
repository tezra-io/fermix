defmodule FermixCore.Coding.Home.Follow do
  @moduledoc """
  Owns the home's per-computer change subscriptions. A standing watch
  has one bounded request on the linked computer. Its renewal is also a
  cursor heartbeat for the apps. No CLI poll or session process is needed.

  A linked computer whose last watch brought all it had is caught up, under
  a key of this process, until a watch of it fails: that is what an inbox's
  `delayed` reads, and the apps are told as it changes. Each look also
  settles one step of what is too old for an inbox.
  """
  use GenServer
  require Logger

  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Home.Sync
  alias FermixCore.Harness.Config
  alias FermixCore.Memory.Repo

  @repair_ms 30_000
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @spec reconcile(keyword()) :: :ok
  def reconcile(opts \\ []) when is_list(opts),
    do: Activity.signal(opts, :code_follow, :reconcile)

  @doc "Whether the home holds every change the scope's linked computer has recorded."
  @spec caught_up?(map()) :: boolean()
  def caught_up?(%{opts: opts, executor_id: id}), do: Activity.heard?(opts, {:caught_up, id})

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
         :ok = sweep(s),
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

  # What age takes out of an inbox reaches its apps as any change does. A
  # step that fails is taken again at the next look.
  defp sweep(s) do
    clock = Keyword.get(s.opts, :clock, fn -> System.system_time(:millisecond) end)

    with {:ok, aged} <- Repo.coding({:sweep, div(clock.(), 1000)}, server: s.repo),
         [] <- Enum.reject(aged, &(tell(&1, s) == :ok)) do
      :ok
    else
      problem -> Logger.warning("Code could not clear its old notices: #{inspect(problem)}")
    end
  end

  defp tell(scope, s), do: Sync.committed(Map.merge(scope, %{opts: s.opts, repo: s.repo}))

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
  # Without one the computer answers at once, which says what it still holds.
  defp start(row, s, seen \\ nil) do
    opts = s.opts
    task = Task.async(fn -> follow(row, opts, seen) end)
    put_in(s.jobs[task.ref], %{row: row, task: task, pending: false})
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
    with {:ok, _n, rev, more} <- Sync.follow(s, seen),
         :ok <- Sync.committed(s),
         do: {:renew, rev, not more}
  end

  defp local(s) do
    with :ok <- Sync.keep(s),
         {:ok, _n} <- Sync.flush(s, server: s.repo),
         :ok <- Sync.committed(s),
         {:ok, more} <- Sync.waiting?(s) do
      if more, do: :renew, else: :idle
    end
  end

  defp finished(s, ref, result) do
    {job, jobs} = Map.pop(s.jobs, ref)
    :ok = mark(s, job.row, match?({:renew, _, true}, result))
    next = settled(%{s | jobs: jobs}, result)

    case result do
      {:renew, rev, _} -> start(job.row, next, rev)
      _ when job.pending or result == :renew -> start(job.row, next)
      _ -> next
    end
  end

  defp mark(s, row, caught_up) do
    key = {:caught_up, row.executor_id}

    if caught_up == key in Registry.keys(s.registry, self()),
      do: :ok,
      else: turn(s, row, key, caught_up)
  end

  defp turn(s, row, key, caught_up) do
    if caught_up,
      do: {:ok, _} = Registry.register(s.registry, key, nil),
      else: :ok = Registry.unregister(s.registry, key)

    scope = %{opts: s.opts, home: row.home, owner: row.owner}
    Activity.announce(scope, {:coding_delayed, row.executor_id})
  end

  defp settled(s, {:renew, rev, _}) when is_integer(rev), do: s
  defp settled(s, result) when result in [:renew, :idle], do: s

  defp settled(s, {:error, why})
       when why in [:link_denied, :stale_binding, :not_authorized, :disabled, :executor_offline],
       do: s

  defp settled(s, _problem) do
    Logger.warning("Code delivery is delayed on an execution computer")
    schedule(s)
  end
end
