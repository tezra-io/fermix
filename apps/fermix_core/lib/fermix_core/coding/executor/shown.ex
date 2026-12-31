defmodule FermixCore.Coding.Executor.Shown do
  @moduledoc """
  Who has the sessions of one harness open, on this computer and besides Fermix. One
  of these runs for each harness that can be asked (`c:FermixCore.Coding.Harness.holds/1`),
  and the hold of each of its sessions follows the answer. That can take the harness a
  second, as Claude Code's list of its live processes does, which starts its CLI. So it
  is asked:

  - when the owner opens a session in Code and every few seconds while it stays
    open. Each app that has one open holds a lease of its own, which its reads
    renew; these reads end when every app has closed the session or let its
    lease expire.
  - when a process came or went, with no session open in Code (`changed/2`). A
    harness can keep a small file for each of its live processes, and a change
    there asks for a look at those files. The harness is asked when they are not
    what they were before its last answer: at most every five seconds where a
    process came, went or took another session, and at most every thirty where
    only what a file says of one changed, as it does at every turn. Files that
    say what they said, and a directory nothing changes in, ask nothing.
  - once before a turn or a message is refused for a hold (`fresh/3`).

  The files are a sign only: who has what is the harness's to say. A session
  Fermix keeps loaded that another app has open too unloads. The sessions of a harness
  that cannot be asked are followed by processes of its own
  (`c:FermixCore.Coding.Harness.watches/0`), and what those find is taken in here too
  (`take/4`). The harness is asked off this process.
  """
  use GenServer
  require Logger

  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Harness.MachineStore
  alias FermixCore.RawFile

  @every_ms 5_000
  @status_ms 30_000
  # A burst of signs is one look. The harness is then asked in a later second than
  # whatever ended a turn or a process: the store takes nothing from an answer that
  # may be as old as that (`Store.Inventory.holders/5`).
  @settle_ms 1_000
  # A failed read is tried again as often, then waits for the next sign.
  @retries 3
  # A harness keeps one file of a few hundred bytes for each live process.
  @files 256
  @file_bytes 65_536
  @lease_ms 600_000
  @most 64

  @doc "Asks the harness that `opts` name as `:harness`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    name = Keyword.get_lazy(opts, :name, fn -> server(Keyword.fetch!(opts, :harness)) end)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "The process that asks the harness of that name. Any other name raises."
  @spec server(String.t()) :: atom()
  def server(harness), do: Module.concat(__MODULE__, Harnesses.fetch!(harness).name())

  @doc "The owner opened this session: ask who has it now and while it stays open."
  @spec open(GenServer.server(), map(), String.t()) :: :ok
  def open(server, scope, id) when is_binary(id),
    do: GenServer.cast(server, {:lease, lease(scope, id), :read})

  @doc "The owner read this session again, which keeps it open."
  @spec renew(GenServer.server(), map(), String.t()) :: :ok
  def renew(server, scope, id) when is_binary(id),
    do: GenServer.cast(server, {:lease, lease(scope, id), :keep})

  @doc "This app closed the session; another app that has it open keeps its reads."
  @spec close(GenServer.server(), map(), String.t()) :: :ok
  def close(server, scope, id) when is_binary(id),
    do: GenServer.cast(server, {:close, lease(scope, id)})

  @doc """
  A process of the harness came, went or wrote its file in `source`'s directory
  of live ones: look at that directory, and ask the harness if it calls for that.
  """
  @spec changed(GenServer.server(), map()) :: :ok
  def changed(server, %{home: h, owner: o, executor_id: e, live_dir: dir})
      when is_binary(h) and is_binary(o) and is_binary(dir),
      do: GenServer.cast(server, {:changed, {h, o, e}, dir})

  @doc """
  Asks the harness once, now and in the caller, for the sessions of `sources`:
  what is about to be refused for a hold the store keeps may go in, since the app
  that had the session can have closed it since. `opts` name the store and what
  a CLI of Fermix's runs with. The hold stays as it was where the harness gives no
  answer, and where it cannot be asked (`:unasked`), since nothing newer than what is
  kept is to be had then.
  """
  @spec fresh(String.t(), [map()], keyword()) :: :ok | :unasked | {:error, term()}
  def fresh(harness, sources, opts) when is_list(sources) and is_list(opts),
    do: if(Harnesses.can?(harness, :holds), do: anew(harness, sources, opts), else: :unasked)

  defp anew(harness, sources, opts) do
    worker = Keyword.take(opts, [:worker])
    scopes = for %{home: h, owner: o, executor_id: e} <- sources, uniq: true, do: {h, o, e}

    deps = %{
      harness: harness,
      holds: Keyword.get(opts, :holds, &asked/2),
      vendor_opts: opts |> Keyword.get(:vendor_opts, []) |> Keyword.merge(worker),
      store: Keyword.get(opts, :store, MachineStore),
      registry: Keyword.get(opts, :registry, FermixCore.Coding.Registry)
    }

    with {:error, reason} <- ask(scopes, deps) do
      Logger.warning("Code refuses on a hold it could not look at anew: #{inspect(reason)}")
      {:error, reason}
    end
  end

  # Each app holds its own lease, as each holds its own tail.
  defp lease(%{home: h, owner: o, executor_id: e, actor: a}, id)
       when is_binary(h) and is_binary(o) and is_binary(a),
       do: {{h, o, e}, a, id}

  @impl true
  def init(opts) do
    {:ok,
     %{
       harness: Keyword.fetch!(opts, :harness),
       leases: %{},
       # The directory of live processes of each source a sign came from, what
       # was there before the last answer, and before the one that is awaited.
       watched: %{},
       seen: nil,
       reading: nil,
       read_from: nil,
       fails: 0,
       look: nil,
       read: nil,
       again: false,
       tick: nil,
       failure: nil,
       store: Keyword.get(opts, :store, MachineStore),
       registry: Keyword.get(opts, :registry, FermixCore.Coding.Registry),
       task_supervisor: Keyword.get(opts, :task_supervisor, FermixCore.TaskSupervisor),
       holds: Keyword.get(opts, :holds, &asked/2),
       vendor_opts: Keyword.get(opts, :vendor_opts, []),
       now: Keyword.get(opts, :now, fn -> System.monotonic_time(:millisecond) end),
       send_after: Keyword.get(opts, :send_after, &Process.send_after/3),
       every_ms: Keyword.get(opts, :every_ms, @every_ms)
     }}
  end

  @impl true
  def handle_cast({:lease, key, mode}, state) do
    leases = Map.put(bounded(state.leases, key), key, state.now.() + @lease_ms)
    state = arm(%{state | leases: leases})
    {:noreply, if(mode == :read, do: read(state), else: state)}
  end

  def handle_cast({:close, key}, state),
    do: {:noreply, %{state | leases: Map.delete(state.leases, key)}}

  def handle_cast({:changed, scope, dir}, state),
    do: {:noreply, look_in(put_in(state.watched[scope], dir), @settle_ms)}

  @impl true
  def handle_info({:look, token}, %{look: {token, _, _}} = state) do
    state = %{state | look: nil}

    case wait(state, files(state)) do
      nil -> {:noreply, state}
      0 -> {:noreply, read(state)}
      ms -> {:noreply, look_in(state, ms)}
    end
  end

  def handle_info({:tick, token}, %{tick: {token, _}} = state) do
    now = state.now.()
    leases = Map.filter(state.leases, fn {_, until} -> until > now end)
    {:noreply, %{state | leases: leases, tick: nil} |> arm() |> read()}
  end

  def handle_info({ref, result}, %{read: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, finished(state, result)}
  end

  def handle_info({:DOWN, ref, :process, _, reason}, %{read: %Task{ref: ref}} = state),
    do: {:noreply, finished(state, {:error, {:reader_stopped, reason}})}

  def handle_info(_other, state), do: {:noreply, state}

  # The fullest case is eight open sessions on each of a few apps. Past
  # the cap, the session read longest ago stops being read.
  defp bounded(leases, key) when map_size(leases) < @most or is_map_key(leases, key), do: leases

  defp bounded(leases, _key) do
    {oldest, _} = Enum.min_by(leases, fn {_, until} -> until end)
    Map.delete(leases, oldest)
  end

  defp arm(%{tick: nil, leases: leases} = state) when map_size(leases) > 0 do
    token = make_ref()
    %{state | tick: {token, state.send_after.(self(), {:tick, token}, state.every_ms)}}
  end

  defp arm(state), do: state

  # One look waits at a time, the soonest asked for.
  defp look_in(%{look: {_token, timer, due}} = state, ms) do
    if due <= state.now.() + ms do
      state
    else
      Process.cancel_timer(timer)
      look_in(%{state | look: nil}, ms)
    end
  end

  defp look_in(state, ms) do
    token = make_ref()
    timer = state.send_after.(self(), {:look, token}, ms)
    %{state | look: {token, timer, state.now.() + ms}}
  end

  # How long the read these files ask for must still wait, nil where they ask
  # for none.
  defp wait(%{seen: seen}, seen), do: nil

  defp wait(state, now) do
    came_or_went? = is_nil(state.seen) or sessions(now) != sessions(state.seen)
    every = if came_or_went? and state.fails == 0, do: @every_ms, else: @status_ms
    if state.read_from, do: max(state.read_from + every - state.now.(), 0), else: 0
  end

  defp sessions(files), do: Map.new(files, fn {path, {session, _said}} -> {path, session} end)

  defp files(state) do
    for {_scope, dir} <- state.watched,
        {:ok, names} <- [RawFile.ls(dir)],
        name <- names |> Enum.filter(&String.ends_with?(&1, ".json")) |> Enum.take(@files),
        path = Path.join(dir, name),
        into: %{},
        do: {path, said(path, Harnesses.fetch!(state.harness))}
  end

  # Which session a process has, and a mark of all its file says, of which
  # nothing else is kept. One that cannot be read says why, which is a change too.
  defp said(path, harness) do
    with {:ok, %{type: :regular}} <- RawFile.lstat(path),
         {:ok, {:ok, data}} <-
           File.open(path, [:read, :raw], &:file.read(&1, @file_bytes)) do
      {harness.live_session(data), :erlang.phash2(data)}
    else
      other -> {nil, :erlang.phash2(other)}
    end
  end

  defp scopes(state) do
    leased = for {scope, _actor, _id} <- Map.keys(state.leases), do: scope
    Enum.uniq(leased ++ Map.keys(state.watched))
  end

  defp read(%{leases: leases, watched: watched} = state)
       when map_size(leases) == 0 and map_size(watched) == 0,
       do: state

  defp read(%{read: %Task{}} = state), do: %{state | again: true}

  defp read(state) do
    scopes = scopes(state)
    deps = Map.take(state, [:harness, :holds, :vendor_opts, :store, :registry])
    task = Task.Supervisor.async_nolink(state.task_supervisor, fn -> ask(scopes, deps) end)

    %{state | read: task, again: false, reading: files(state), read_from: state.now.()}
  end

  defp finished(state, result) do
    state = %{state | read: nil} |> report(result) |> settled(result)
    if state.again, do: read(state), else: state
  end

  # What changed while the harness was asked is told by a sign of its own.
  defp settled(state, :ok), do: %{state | seen: state.reading, reading: nil, fails: 0}

  # A session that is open is read again by its own tick, and the others by
  # this, a few times.
  defp settled(state, {:error, _reason}) do
    state = %{state | reading: nil, fails: state.fails + 1}
    again? = map_size(state.watched) > 0 and state.fails <= @retries
    if again?, do: look_in(state, @status_ms), else: state
  end

  # A failure is logged once when it starts and once when it ends.
  defp report(%{failure: failure} = state, {:error, failure}), do: state

  defp report(state, {:error, reason}) do
    Logger.warning("Code cannot read #{whose(state)} live sessions: #{inspect(reason)}")
    %{state | failure: reason}
  end

  defp report(%{failure: nil} = state, :ok), do: state

  defp report(state, :ok) do
    Logger.info("Code reads #{whose(state)} live sessions again")
    %{state | failure: nil}
  end

  defp whose(state), do: Harnesses.label(state.harness) <> "'s"

  defp asked(harness, opts), do: Harnesses.fetch!(harness).holds(opts)

  # The answer unloads what Fermix keeps of a session another app has too, and is kept.
  defp ask(scopes, %{harness: harness, store: store, registry: registry} = deps) do
    read_at = System.os_time(:second)

    with {:ok, %{held: held, processes: processes}} <- deps.holds.(harness, deps.vendor_opts) do
      :ok = Live.yield(registry, harness, processes)
      taken(scopes, harness, {held, read_at}, store, registry)
    end
  end

  defp taken([], _harness, _held, _store, _registry), do: :ok

  defp taken([{home, owner, executor} | rest], harness, held, store, registry) do
    source = %{home: home, owner: owner, executor_id: executor, vendor: harness}

    with :ok <- take(source, held, store, registry),
         do: taken(rest, harness, held, store, registry)
  end

  @doc """
  Takes in who has the sessions of `source` open, as its harness or a process that
  watches for it had that at `read_at` (`t:FermixCore.Coding.Harness.holds/0`). A moved
  hold reaches every list on this source as a row change. One a newer answer overtook has
  nothing to say, as that one has said it.
  """
  @spec take(map(), {map(), integer()}, GenServer.server(), atom()) :: :ok | {:error, term()}
  def take(%{home: home, owner: owner, vendor: _} = source, {live, read_at}, store, registry)
      when is_map(live) and is_integer(read_at) do
    case MachineStore.operation({:catalog, {:holders, source, live, read_at}}, server: store) do
      {:ok, []} -> :ok
      {:ok, _moved} -> signal(registry, home, owner, source.executor_id)
      {:error, :older_list} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # A session another app closed may take the message that waits for it.
  defp signal(registry, home, owner, executor) do
    :ok = Activity.look(registry: registry)
    Activity.signal([registry: registry], {:index, home, owner}, {:coding_index, executor})
  end
end
