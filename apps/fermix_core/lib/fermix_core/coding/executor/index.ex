defmodule FermixCore.Coding.Executor.Index do
  @moduledoc """
  One observer per execution computer. It owns native watches and the
  maintenance clock, never a provider session. Subscribe before scanning,
  coalesce hints by source and run at most one bounded batch per source.
  A session another app wrote to reads as open elsewhere for a minute, so
  one timer ends the earliest such minute with a row change. A sign that a
  process of a harness came or went is `Shown`'s, which asks that harness who has what.
  """
  use GenServer
  require Logger

  alias FermixCore.Coding.Executor.AccountCheck
  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.Host
  alias FermixCore.Coding.Executor.Link
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Executor.NativeOutcomes
  alias FermixCore.Coding.Executor.Repair
  alias FermixCore.Coding.Executor.Shown
  alias FermixCore.Coding.Executor.Sources
  alias FermixCore.Coding.Executor.Watcher
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Home.Follow
  alias FermixCore.Computers.Switches
  alias FermixCore.Harness.Config
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.SignIn
  alias FermixCore.Home.Role

  @repair_ms 15 * 60_000
  # A failed scan is tried again after each of these, then waits for the
  # next refresh; the list says why it is incomplete meanwhile.
  @retry_ms [30_000, 120_000, 600_000]
  # A lost file listener starts again after each of these, then waits for the
  # next regular check or refresh; the list says why it is incomplete meanwhile.
  @rewatch_ms [5_000, 30_000, 120_000]
  @coalesce_ms 200
  # Where each look at a changed file starts the harness's program, as Codex's do,
  # its changes wait for a quiet moment, though no longer than this many seconds
  # after the first.
  @quiet_ms 2_000
  @quiet_max_s 15
  @watch_start_ms 10_000
  # How many times in a row a sign-in file that changed during its own check
  # has the CLI checked again.
  @rechecks 3
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @spec activate(map(), GenServer.server()) :: :ok | {:error, term()}
  def activate(source, server \\ __MODULE__) when is_map(source),
    do: GenServer.call(server, {:activate, source})

  @spec revoke(map(), GenServer.server()) :: :ok | {:error, term()}
  def revoke(source, server \\ __MODULE__) when is_map(source),
    do: GenServer.call(server, {:revoke, source})

  @doc """
  What an app's check that found the CLI of `key` not ready, for `reason`,
  changes (`unready/3`).
  """
  @spec not_ready({String.t(), String.t(), String.t()}, atom(), GenServer.server()) ::
          :ok | {:error, term()}
  def not_ready({h, o, vendor}, reason, server) when is_binary(h) and is_binary(o),
    do: GenServer.call(server, {:not_ready, {h, o, Harnesses.known!(vendor)}, reason})

  @spec status(GenServer.server()) :: map()
  def status(server \\ __MODULE__), do: GenServer.call(server, :status)

  @doc "The sources of `vendor` watched here, each with the directory its CLI keeps."
  @spec watched(String.t(), GenServer.server()) :: [map()]
  def watched(vendor, server \\ __MODULE__),
    do: GenServer.call(server, {:watched, Harnesses.known!(vendor)})

  @spec hint(GenServer.server(), map(), String.t()) :: :ok
  def hint(server, s, path) when is_map(s) and is_binary(path),
    do: GenServer.cast(server, {:hint, key(s), path})

  @spec repair(GenServer.server()) :: :ok
  def repair(server \\ __MODULE__), do: GenServer.cast(server, :repair)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    clock = Keyword.get(opts, :clock, fn -> System.os_time(:second) end)

    state = %{
      clock: clock,
      lapse: nil,
      lapsed_at: clock.(),
      linked?:
        Keyword.get_lazy(opts, :linked?, fn -> match?(%{role: :device}, Role.booted()) end),
      sources: %{},
      ports: %{},
      tasks: %{},
      timer: nil,
      store: Keyword.get(opts, :store, MachineStore),
      enabled?: Keyword.get(opts, :enabled?, &Config.enabled?/0),
      registry: Keyword.get(opts, :registry, FermixCore.Coding.Registry),
      shown: Keyword.get(opts, :shown),
      watch: Keyword.get(opts, :watch, &Watcher.open/1),
      scan: Keyword.get(opts, :scan, &Sources.scan/3),
      check: Keyword.get(opts, :check, &Host.check/2),
      mark: Keyword.get(opts, :profile_mark, &Host.mark/1),
      account_check: Keyword.get(opts, :account_check, AccountCheck),
      task_supervisor: Keyword.get(opts, :task_supervisor, FermixCore.TaskSupervisor),
      report: Keyword.get(opts, :report, fn source, result -> announce(source, result, opts) end),
      opts: Keyword.get(opts, :source_opts, [])
    }

    {:ok, state, {:continue, :restore}}
  end

  @impl true
  def handle_continue(:restore, state) do
    case state.enabled?.() && catalog(state, :sources) do
      {:ok, sources} ->
        eligible =
          if state.linked?,
            do: Enum.filter(sources, &Link.eligible?(&1, state.store)),
            else: sources

        :ok = settle(state)
        state = Enum.reduce(eligible, state, &verify(&2, source(&1, state.opts)))
        {:noreply, watch_writes(state)}

      false ->
        {:noreply, state}

      {:error, :no_coding_agent} ->
        {:noreply, state}

      {:error, reason} ->
        Logger.warning("Cannot restore Code observations: #{inspect(reason)}")
        {:noreply, state}
    end
  end

  @impl true
  def handle_call(:status, _from, state) do
    views = Map.new(state.sources, fn {k, item} -> {k, Map.take(item, [:status, :watching])} end)
    {:reply, views, state}
  end

  def handle_call({:watched, vendor}, _from, state) do
    sources =
      for {{_home, _owner, ^vendor}, item} <- state.sources,
          item.watching != :checking,
          do: item.source

    {:reply, sources, state}
  end

  def handle_call({:activate, s}, _from, state) do
    source = source(s, state.opts)

    case state.enabled?.() && ready(state, source) do
      false ->
        {:reply, {:error, :disabled}, state}

      {:ok, :active} ->
        :ok = Follow.reconcile(registry: state.registry)

        {:reply, :ok,
         ensure_watch(state, Map.drop(source, [:account_id, :expires_at, :checked_at]))}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:not_ready, k, reason}, _from, state) do
    case state.sources[k] do
      nil ->
        {:reply, :ok, state}

      item ->
        case unready(state, item.source, reason) do
          {:ok, taken} when taken in [:paused, :revoked] ->
            {:reply, :ok, removed(state, item.source)}

          {:ok, _kept} ->
            :ok = signal(state, item.source)
            {:reply, :ok, state}

          {:error, why} ->
            {:reply, {:error, why}, state}
        end
    end
  end

  def handle_call({:revoke, s}, _from, state) do
    case catalog(state, {:revoke, s}) do
      {:ok, :revoked} -> {:reply, :ok, removed(state, s)}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_cast(:disabled, state) do
    {:noreply, Enum.reduce(Map.keys(state.sources), state, &detach(&2, &1))}
  end

  def handle_cast({:hint, k, path}, state), do: {:noreply, queue(state, k, path)}
  def handle_cast(:repair, state), do: {:noreply, repair_all(state)}

  def handle_cast(:switches_changed, %{linked?: true} = state),
    do: handle_cast({:linked_access, Switches.on?(Switches.current(), :coding)}, state)

  def handle_cast({:linked_access, false}, %{linked?: true} = state) do
    :ok = Live.revoke(state.registry, :all)

    case MachineStore.operation({:binding, :revoke}, server: state.store) do
      {:ok, :revoked} ->
        :revoked

      {:error, :no_coding_agent} ->
        :absent

      {:error, reason} ->
        Logger.error("Could not record linked coding revocation: #{inspect(reason)}")
    end

    {:noreply, Enum.reduce(Map.keys(state.sources), state, &detach(&2, &1))}
  end

  def handle_cast(:switches_changed, state), do: {:noreply, state}
  def handle_cast({:linked_access, true}, state), do: {:noreply, state}

  @impl true
  def handle_info(:repair, state), do: {:noreply, repair_all(%{state | timer: nil}) |> arm()}

  def handle_info({:lapse, token}, %{lapse: {token, _}} = state) do
    now = state.clock.()

    case catalog(state, {:lapse, state.lapsed_at, now}) do
      {:ok, scopes} ->
        :ok = tell(state, scopes)
        {:noreply, watch_writes(%{state | lapse: nil, lapsed_at: now})}

      # Tried again a minute later: `lapsed_at` stays, so that end covers this
      # one's minutes too.
      {:error, reason} ->
        Logger.warning(
          "Cannot end the minute of a Code session's outside writes: #{inspect(reason)}"
        )

        {:noreply, lapse_at(%{state | lapse: nil}, now + 60)}
    end
  end

  def handle_info({:retry, k, token}, state) do
    case state.sources[k] do
      %{retry: {^token, _}} = item ->
        {:noreply, queue(put_in(state.sources[k], %{item | retry: nil}), k, :full)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:rewatch, k, token}, state) do
    case state.sources[k] do
      %{rewatch: {^token, _}} = item -> {:noreply, rewatch(state, k, %{item | rewatch: nil})}
      _ -> {:noreply, state}
    end
  end

  def handle_info({:scan, k, token}, state) do
    case state.sources[k] do
      %{timer: {^token, _}} = item ->
        {:noreply, launch(state, k, %{item | timer: nil, quiet: nil})}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({ref, result}, state) when is_map_key(state.tasks, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, completed(state, ref, result)}
  end

  def handle_info({:DOWN, ref, :process, _, _}, state) when is_map_key(state.tasks, ref),
    do: {:noreply, completed(state, ref, {:error, :scanner_stopped})}

  def handle_info({port, {:data, {:eol, line}}}, state) when is_map_key(state.ports, port) do
    k = state.ports[port]
    {:noreply, file_event(state, k, Watcher.hint(state.sources[k].source, line))}
  end

  def handle_info({port, {:data, {:noeol, _}}}, state) when is_map_key(state.ports, port),
    do: {:noreply, queue(state, state.ports[port], :full)}

  def handle_info({:watch_deadline, port}, state) when is_map_key(state.ports, port) do
    k = state.ports[port]

    if state.sources[k].watching == :starting,
      do: {:noreply, lost_listener(state, k, :not_ready)},
      else: {:noreply, state}
  end

  def handle_info({port, {:exit_status, status}}, state) when is_map_key(state.ports, port) do
    k = state.ports[port]
    {:noreply, lost_listener(state, k, {:exit_status, status})}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.sources, fn {_k, item} -> release(item) end)
  end

  defp key(s), do: {s.home, s.owner, s.vendor}

  defp source(s, opts), do: Watcher.source(s, opts)

  # Check the CLI's sign-in before the next file watch or scan. Code follows
  # whatever account it is signed in to, so nothing is paused meanwhile: the
  # sessions stay listed and open. The CLI status call runs off the
  # observer, which can still serve a request. The mark is taken before the
  # check starts and stays the source's after it (`checked/4`), so a sign-in
  # that changes meanwhile is checked again.
  defp verify(state, s, rechecks \\ 0) do
    k = key(s)
    mark = state.mark.(s)
    opts = state.opts
    asking = [account_check: state.account_check, check: state.check, profile_mark: state.mark]

    task =
      Task.Supervisor.async_nolink(state.task_supervisor, fn ->
        AccountCheck.ask(k, opts, asking)
      end)

    item = %{
      source: s,
      ports: [],
      watching: :checking,
      active: task,
      timer: nil,
      pending: nil,
      cursor: nil,
      status: :checking,
      mark: mark,
      rechecks: rechecks,
      retry: nil,
      retries: 0,
      rewatch: nil,
      rewatches: 0,
      lost: false
    }

    state = put_in(state.tasks[task.ref], k)
    put_in(state.sources[k], item)
  end

  # Whatever account the CLI is signed in to now; the source goes on under
  # it, and the sign-in alert follows it (`Store.LoginStatus`).
  defp checked(state, s, asked, %{ready: true, account_id: id} = info) when is_binary(id) do
    verified = Map.merge(s, Map.take(info, [:account_id, :expires_at, :checked_at]))

    with true <- state.enabled?.(),
         {:ok, :active} <- ready(state, verified) do
      :ok = signal(state, s)
      observe(state, s, asked)
    else
      false -> state
      {:error, why} -> reject(state, s, asked, why)
    end
  end

  defp checked(state, s, asked, %{state: reason}), do: reject(state, s, asked, reason)
  defp checked(state, s, asked, {:error, reason}), do: reject(state, s, asked, reason)
  defp checked(state, s, asked, _), do: reject(state, s, asked, :unverified)

  # Where every check of the CLI's sign-in that found one is recorded, and where a
  # mark that a run could not sign in goes. A message that waits for one of its
  # sessions may have waited for that.
  defp ready(state, source) do
    :ok = SignIn.checked(source.vendor, store: state.store)

    with {:ok, :active} <- catalog(state, {:activate, source}) do
      :ok = Activity.look(registry: state.registry)
      {:ok, :active}
    end
  end

  # A report of a failed check reaches no log, so the observer names it
  # here. A source the check leaves is watched again, so the next sign-in
  # change is checked with no app asking.
  defp reject(state, s, asked, reason) do
    result = unready(state, s, reason)

    Logger.warning(
      "Code could not confirm the #{s.vendor} sign-in (#{inspect(reason)}); " <>
        "its sessions answered #{inspect(result)}"
    )

    :ok = signal(state, s)

    case result do
      {:ok, taken} when taken in [:paused, :revoked] ->
        state.report.(s, {:error, reason})
        state

      {:ok, _kept} ->
        state.report.(s, {:error, reason})
        observe(state, s, asked)

      {:error, why} ->
        state.report.(s, {:error, why})
        observe(state, s, asked)
    end
  end

  # What a CLI found not ready changes. Code follows whatever account the CLI
  # is signed in to, so only a CLI that is gone or not permitted here takes
  # its sessions away. A sign-out, often the moment between two accounts,
  # keeps them listed and open and raises the sign-in alert; only a Send is
  # refused, by its own check. A probe that failed proves nothing and
  # changes nothing.
  defp unready(state, s, :missing), do: catalog(state, {:pause, s, :missing})

  defp unready(state, s, :not_permitted) do
    with {:ok, :revoked} = result <- catalog(state, {:revoke, s}) do
      :ok = Live.release(state.registry, {s.home, s.owner, s.vendor})
      :ok = Follow.reconcile(registry: state.registry)
      result
    end
  end

  # A sign-out also unloads the sessions this profile keeps loaded.
  defp unready(state, s, reason) when reason in [:signed_out, :expired] do
    with {:ok, :recorded} <- catalog(state, {:login, s, %{ready: false, state: reason}}) do
      :ok = Live.release(state.registry, {s.home, s.owner, s.vendor})
      :ok = Follow.reconcile(registry: state.registry)
      {:ok, :signed_out}
    end
  end

  defp unready(_state, _s, _reason), do: {:ok, :unchanged}

  defp ensure_watch(state, source) do
    k = key(source)

    case state.sources[k] do
      %{source: ^source, watching: w} = item when w in [:native, :starting] ->
        queue(put_in(state.sources[k], %{item | retries: 0}), k, :full)

      previous ->
        state = observe(detach(state, k), source, {state.mark.(source), 0})
        if match?(%{lost: true}, previous), do: refreshed(state, k), else: state
    end
  end

  # A refresh that starts a lost listener again ends the loss once it is up.
  defp refreshed(state, k) do
    item = state.sources[k]
    if item.watching == :native, do: Logger.info(again(item))
    put_in(state.sources[k], %{item | lost: item.watching != :native})
  end

  defp observe(state, s, {mark, rechecks}) do
    {watching, ports} =
      case state.watch.(s) do
        {:ok, handles} -> {watch_state(handles), handles}
        {:error, reason} -> {unwatched(s, reason), []}
      end

    k = key(s)

    item = %{
      source: s,
      mark: mark,
      rechecks: rechecks,
      ports: ports,
      watching: watching,
      active: nil,
      timer: nil,
      pending: :full,
      cursor: nil,
      status: :indexing,
      retry: nil,
      retries: 0,
      rewatch: nil,
      rewatches: 0,
      lost: false,
      quiet: nil
    }

    state = %{state | ports: Enum.reduce(ports, state.ports, &Map.put(&2, &1, k))}
    state = arm(put_in(state.sources[k], item))
    if watching == :starting, do: state, else: launch(state, k, item)
  end

  # A CLI that has kept no session yet has nothing to watch. Any other cause
  # leaves the list to refreshes and the regular check, so the log says why.
  defp unwatched(_s, :no_session_directory), do: {:unavailable, :no_session_directory}

  defp unwatched(s, reason) do
    Logger.warning("Code cannot watch #{s.vendor} session files: #{inspect(reason)}")
    {:unavailable, reason}
  end

  defp watch_state([port]) when is_port(port) do
    Process.send_after(self(), {:watch_deadline, port}, @watch_start_ms)
    :starting
  end

  defp watch_state(_), do: :native

  # The loss is logged once when it starts and once when the listener is
  # back (`watching_again/2`), however many tries it takes.
  defp lost_listener(state, k, reason) do
    item = state.sources[k]
    Watcher.close(item.ports)
    state = %{state | ports: Map.drop(state.ports, item.ports)}

    if not item.lost,
      do:
        Logger.warning(
          "Code lost its watch on #{item.source.vendor} session files: #{inspect(reason)}"
        )

    unavailable = rewatch_later(%{item | watching: :unavailable, ports: [], lost: true})

    case catalog(state, {:incomplete, item.source, "watch_stopped"}) do
      {:ok, :updated} -> :ok
      {:error, why} -> Logger.warning("Code could not record an incomplete list: #{inspect(why)}")
    end

    :ok = signal(state, item.source)
    schedule(state, k, unavailable)
  end

  defp rewatch_later(item) do
    case Enum.at(@rewatch_ms, item.rewatches) do
      nil ->
        item

      delay ->
        token = make_ref()
        timer = Process.send_after(self(), {:rewatch, key(item.source), token}, delay)
        %{item | rewatch: {token, timer}, rewatches: item.rewatches + 1}
    end
  end

  defp rewatch(state, k, item) do
    case state.watch.(item.source) do
      {:ok, handles} -> listening(state, k, item, handles)
      {:error, reason} -> lost_listener(put_in(state.sources[k], %{item | ports: []}), k, reason)
    end
  end

  defp listening(state, k, item, handles) do
    watching = watch_state(handles)
    state = %{state | ports: Enum.reduce(handles, state.ports, &Map.put(&2, &1, k))}
    state = put_in(state.sources[k], %{item | ports: handles, watching: watching})
    if watching == :starting, do: state, else: watching_again(state, k)
  end

  # At the regular check a listener that runs has all its tries again, and a
  # source without one gets one more. What keeps it away was said when it began.
  defp listen_again(state, k) do
    case state.sources[k] do
      %{watching: watching} = item when watching in [:native, :limited] ->
        put_in(state.sources[k], %{item | rewatches: 0})

      %{watching: watching, rewatch: nil} = item
      when watching == :unavailable or is_tuple(watching) ->
        case state.watch.(item.source) do
          {:ok, handles} -> listening(state, k, item, handles)
          {:error, _said} -> state
        end

      _ ->
        state
    end
  end

  # The listener is back: a full scan reads what it missed meanwhile.
  defp watching_again(state, k) do
    item = state.sources[k]
    Logger.info(again(item))
    queue(put_in(state.sources[k], %{item | lost: false}), k, :full)
  end

  defp again(item), do: "Code watches #{item.source.vendor} session files again"

  defp file_event(state, k, :ready) do
    case state.sources[k] do
      %{watching: :starting, lost: true} = item ->
        watching_again(put_in(state.sources[k], %{item | watching: :native}), k)

      %{watching: :starting} = item ->
        queue(put_in(state.sources[k], %{item | watching: :native}), k, :full)

      _ ->
        state
    end
  end

  defp file_event(state, _k, :ignore), do: state

  defp file_event(state, k, :holds) do
    source = state.sources[k].source
    :ok = Shown.changed(state.shown || Shown.server(source.vendor), source)
    state
  end

  defp file_event(state, k, :limited) do
    # Keep the valid hints. Never represent partial watch coverage as live.
    state = put_in(state.sources[k].watching, :limited)
    file_event(state, k, :overflow)
  end

  defp file_event(state, k, :overflow) do
    item = state.sources[k]

    case catalog(state, {:incomplete, item.source, "events_missed"}) do
      {:ok, :updated} ->
        :ok = signal(state, item.source)
        state = put_in(state.sources[k].status, {:incomplete, "events_missed"})
        queue(state, k, :full)

      {:error, why} ->
        state.report.(item.source, {:error, why})
        detach(state, k)
    end
  end

  defp file_event(state, k, {:ok, file}), do: queue(state, k, file)

  defp repair_all(state) do
    Enum.reduce(Map.keys(state.sources), state, &(&2 |> listen_again(&1) |> queue(&1, :repair)))
  end

  defp queue(state, k, work) do
    case state.sources[k] do
      nil -> state
      item -> schedule(state, k, %{item | pending: combine(item.pending, work)})
    end
  end

  defp combine(:full, _), do: :full
  defp combine(_, :full), do: :full
  defp combine(nil, :repair), do: :repair
  defp combine(existing, :repair), do: existing

  defp combine(%MapSet{} = seen, path) do
    if MapSet.size(seen) >= 50, do: :full, else: MapSet.put(seen, path)
  end

  defp combine(_, path), do: MapSet.new([path])

  defp schedule(state, k, %{watching: :starting} = item), do: put_in(state.sources[k], item)

  defp schedule(state, k, %{pending: pending, active: nil} = item) when not is_nil(pending) do
    case wait(state, item) do
      nil ->
        put_in(state.sources[k], item)

      {delay, quiet} ->
        cancel(item.timer)
        token = make_ref()
        timer = Process.send_after(self(), {:scan, k, token}, delay)
        put_in(state.sources[k], %{item | timer: {token, timer}, quiet: quiet})
    end
  end

  defp schedule(state, k, item), do: put_in(state.sources[k], item)

  # How long the next job waits, and since when the source has waited for
  # quiet, or nil to keep the timer already set. Where each look starts the
  # harness's program, a new change to one of its files starts the quiet wait
  # again until it has lasted @quiet_max_s.
  defp wait(state, %{pending: %MapSet{}} = item) do
    case Harnesses.source(item.source.vendor) do
      %{starts_program: true} -> quiet(item, state.clock.())
      _reads_files -> coalesce(item)
    end
  end

  defp wait(_state, item), do: coalesce(item)

  defp quiet(item, now) do
    since = item.quiet || now

    cond do
      now - since < @quiet_max_s -> {@quiet_ms, since}
      is_nil(item.timer) -> {0, since}
      true -> nil
    end
  end

  defp coalesce(%{timer: nil}), do: {@coalesce_ms, nil}
  defp coalesce(_item), do: nil

  defp launch(state, k, item) do
    cond do
      not state.enabled?.() ->
        detach(state, k)

      state.mark.(item.source) != item.mark ->
        verify(detach(state, k), item.source, item.rechecks + 1)

      true ->
        :ok = check_due(state, item)
        start_job(state, k, %{item | rechecks: 0})
    end
  end

  defp check_due(state, %{pending: :repair, source: s}) do
    now = System.system_time(:second)

    case MachineStore.operation({:login_due, s, now}, server: state.store) do
      {:ok, :quiet} ->
        :ok

      {:ok, :changed} ->
        :ok = Follow.reconcile(registry: state.registry)
        signal(state, s)

      {:error, reason} ->
        Logger.warning("Code login deadline check failed: #{inspect(reason)}")
    end
  end

  defp check_due(_, _), do: :ok

  defp start_job(state, k, item) do
    %{store: store, opts: opts, scan: scan, mark: mark, enabled?: enabled} = state

    opts =
      Keyword.put(opts, :profile_current?, fn ->
        enabled.() and mark.(item.source) == item.mark
      end)

    task =
      Task.Supervisor.async_nolink(state.task_supervisor, fn ->
        result =
          case work(item) do
            :full -> scan.(item.source, store, opts)
            paths -> Repair.run(item.source, store, opts, paths, item.cursor)
          end

        reconcile(result, item.source, store, opts)
      end)

    state = put_in(state.tasks[task.ref], k)
    put_in(state.sources[k], %{item | active: task, pending: nil})
  end

  # The regular check reads what changed in a harness's files. One that lists its sessions and
  # keeps no file of them has only its list to look at.
  defp work(%{pending: :repair, source: %{vendor: vendor}}) do
    if Harnesses.can?(vendor, :scan) and not Harnesses.can?(vendor, :files),
      do: :full,
      else: :repair
  end

  defp work(%{pending: work}), do: work

  defp completed(state, ref, result) do
    {k, tasks} = Map.pop(state.tasks, ref)
    item = state.sources[k]
    state = %{state | tasks: tasks}
    item = %{item | active: nil}
    state = put_in(state.sources[k], item)

    cond do
      item.watching == :checking ->
        checked(detach(state, k), item.source, asked_under(state, item), result)

      item.mark != state.mark.(item.source) ->
        verify(detach(state, k), item.source)

      true ->
        state.report.(item.source, result)
        :ok = covered(state, item, result)
        state |> schedule(k, progress(item, result)) |> written(result) |> settle(k, result)
    end
  end

  # An app that asked while a list was being read, or before a failure ended,
  # hears that it no longer is, though no row changed. A changed row says so
  # by itself (`announce/3`).
  defp covered(state, item, {:ok, %{changed: 0, coverage: now} = read}) do
    if now != item.status or read[:paged], do: signal(state, item.source), else: :ok
  end

  defp covered(_state, _item, _result), do: :ok

  # The mark a check's answer stands under, with its place in a run of them:
  # the mark taken before it, so a sign-in that changed meanwhile is checked
  # again. A CLI whose own check rewrites its sign-in file would be checked
  # without end: past the cap the file as the check left it stands, until it
  # next changes.
  defp asked_under(_state, %{rechecks: n, mark: mark}) when n < @rechecks, do: {mark, n}
  defp asked_under(state, item), do: {state.mark.(item.source), 0}

  # A failed job leaves the source incomplete, says why and tries a full
  # scan again later, a bounded number of times; a complete scan ends that.
  defp settle(state, k, {:error, reason}) do
    item = state.sources[k]
    word = reason_word(reason)

    Logger.warning(
      "Code could not list #{item.source.vendor} sessions (#{word}): #{inspect(reason)}"
    )

    case catalog(state, {:incomplete, item.source, word}) do
      {:ok, :updated} -> :ok = signal(state, item.source)
      {:error, why} -> Logger.warning("Code could not record an incomplete list: #{inspect(why)}")
    end

    retry_later(state, k, item)
  end

  defp settle(state, k, {:ok, %{coverage: :complete}}) do
    item = state.sources[k]
    cancel(item.retry)
    put_in(state.sources[k], %{item | retry: nil, retries: 0})
  end

  defp settle(state, _k, _result), do: state

  defp retry_later(state, k, item) do
    cancel(item.retry)

    case Enum.at(@retry_ms, item.retries) do
      nil ->
        put_in(state.sources[k], %{item | retry: nil})

      delay ->
        token = make_ref()
        retry = {token, Process.send_after(self(), {:retry, k, token}, delay)}
        put_in(state.sources[k], %{item | retry: retry, retries: item.retries + 1})
    end
  end

  defp cancel(nil), do: :ok
  defp cancel({_token, timer}), do: _ = Process.cancel_timer(timer)

  defp reason_word(:agent_unavailable), do: "agent_unavailable"
  defp reason_word(:scanner_stopped), do: "scan_stopped"
  defp reason_word(_failed_read), do: "list_failed"

  defp written(state, {:ok, %{changed: n}}) when n > 0, do: watch_writes(state)
  defp written(state, _), do: state

  # Work another app ended while no index ran, which no lapse was there for.
  # One the store cannot take is left to the next start.
  defp settle(state) do
    case catalog(state, {:settle, state.clock.()}) do
      {:ok, scopes} -> tell(state, scopes)
      {:error, reason} -> Logger.warning("Cannot end Code sessions' work: #{inspect(reason)}")
    end
  end

  defp tell(state, scopes),
    do: Enum.each(scopes, &state.report.(&1, {:ok, %{changed: &1.changed, outcomes: 0}}))

  # The next end is the first one after the last that was told, so one that
  # passed since, between two reads of the clock, is told at once. A clock set
  # back starts from where it is now.
  defp watch_writes(state) do
    case catalog(state, {:writes, min(state.lapsed_at, state.clock.())}) do
      {:ok, nil} ->
        state

      {:ok, due} ->
        lapse_at(state, due)

      {:error, reason} ->
        Logger.warning("Cannot follow Code sessions' outside writes: #{inspect(reason)}")
        state
    end
  end

  defp lapse_at(%{lapse: {_, timer}} = state, due) do
    Process.cancel_timer(timer)
    lapse_at(%{state | lapse: nil}, due)
  end

  defp lapse_at(state, due) do
    token = make_ref()
    wait = max(due - state.clock.(), 0) * 1_000
    %{state | lapse: {token, Process.send_after(self(), {:lapse, token}, wait)}}
  end

  defp progress(item, {:ok, data}) do
    pending = if data[:cursor] || data[:deleted], do: :full, else: item.pending

    %{
      item
      | pending: pending,
        cursor: Map.get(data, :after_file, item.cursor),
        status: Map.get(data, :coverage, item.status)
    }
  end

  defp progress(item, {:error, reason}), do: %{item | status: {:incomplete, reason}}

  defp removed(state, s) do
    :ok = signal(state, s)
    detach(state, key(s))
  end

  defp signal(state, s) do
    Activity.signal(
      [registry: state.registry],
      {:index, s.home, s.owner},
      {:coding_index, s.executor_id}
    )
  end

  defp detach(state, k) do
    case Map.pop(state.sources, k) do
      {nil, _} ->
        state

      {item, rest} ->
        release(item)
        tasks = if item.active, do: Map.delete(state.tasks, item.active.ref), else: state.tasks
        disarm(%{state | sources: rest, tasks: tasks, ports: Map.drop(state.ports, item.ports)})
    end
  end

  defp release(item) do
    Watcher.close(item.ports)
    cancel(item.retry)
    cancel(item.rewatch)
    if item.timer, do: Process.cancel_timer(elem(item.timer, 1))
    if item.active, do: Task.shutdown(item.active, :brutal_kill)
  end

  defp arm(%{timer: nil} = state),
    do: %{state | timer: Process.send_after(self(), :repair, @repair_ms)}

  defp arm(state), do: state

  defp disarm(%{sources: sources, timer: timer} = state)
       when map_size(sources) == 0 and is_reference(timer) do
    Process.cancel_timer(timer)
    %{state | timer: nil}
  end

  defp disarm(state), do: state

  defp catalog(state, operation),
    do: MachineStore.operation({:catalog, operation}, server: state.store)

  defp reconcile({:ok, data}, source, store, opts) do
    with {:ok, n} <- NativeOutcomes.refresh(source, store, opts),
         do: {:ok, Map.update(data, :changed, n, &(&1 + n)) |> Map.put(:outcomes, n)}
  end

  defp reconcile({:error, _} = failure, _, _, _), do: failure

  defp announce(source, {:ok, %{changed: n} = data}, opts) when n > 0 do
    if data[:outcomes] > 0, do: Follow.reconcile(opts)
    # A session another app left may take the message that waits for it.
    :ok = Activity.look(opts)

    Activity.signal(
      opts,
      {:index, source.home, source.owner},
      {:coding_index, source.executor_id}
    )
  end

  defp announce(_, _, _), do: :unchanged
end
