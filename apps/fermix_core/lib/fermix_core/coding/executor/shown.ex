defmodule FermixCore.Coding.Executor.Shown do
  @moduledoc """
  Claude sessions the owner has open in Code on this computer. Claude Code
  lists every session a live process holds here, so while one is open the
  engine reads that list when it opens and every few seconds after, and
  each Claude session's hold follows it. A session Fermix keeps loaded that
  another process works in unloads, so the next read shows whose it is. Each app that has a session open
  holds a lease of its own, which its reads renew; the reads end when every
  app has closed the session or let its lease expire. Codex's sessions are
  followed by its locks (`CodexWatch`). The list is read off this process.
  """
  use GenServer
  require Logger

  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.ClaudeHost
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.Vendors

  @every_ms 5_000
  @lease_ms 600_000
  @most 64

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "The owner opened this Claude session: read the list now and while it stays open."
  @spec open(GenServer.server(), map(), String.t()) :: :ok
  def open(server, scope, id) when is_binary(id),
    do: GenServer.cast(server, {:lease, lease(scope, id), :read})

  @doc "The owner read this Claude session again, which keeps it open."
  @spec renew(GenServer.server(), map(), String.t()) :: :ok
  def renew(server, scope, id) when is_binary(id),
    do: GenServer.cast(server, {:lease, lease(scope, id), :keep})

  @doc "This app closed the session; another app that has it open keeps its reads."
  @spec close(GenServer.server(), map(), String.t()) :: :ok
  def close(server, scope, id) when is_binary(id),
    do: GenServer.cast(server, {:close, lease(scope, id)})

  # Each app holds its own lease, as each holds its own tail.
  defp lease(%{home: h, owner: o, executor_id: e, actor: a}, id)
       when is_binary(h) and is_binary(o) and is_binary(a),
       do: {{h, o, e}, a, id}

  @impl true
  def init(opts) do
    vendor = Keyword.get(opts, :vendor_opts, [])

    {:ok,
     %{
       leases: %{},
       read: nil,
       again: false,
       tick: nil,
       failure: nil,
       store: Keyword.get(opts, :store, MachineStore),
       registry: Keyword.get(opts, :registry, FermixCore.Coding.Registry),
       task_supervisor: Keyword.get(opts, :task_supervisor, FermixCore.TaskSupervisor),
       list: Keyword.get(opts, :list, fn -> held(vendor) end),
       now: Keyword.get(opts, :now, fn -> System.monotonic_time(:millisecond) end),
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

  @impl true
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
    %{state | tick: {token, Process.send_after(self(), {:tick, token}, state.every_ms)}}
  end

  defp arm(state), do: state

  defp read(%{leases: leases} = state) when map_size(leases) == 0, do: state
  defp read(%{read: %Task{}} = state), do: %{state | again: true}

  defp read(state) do
    scopes = state.leases |> Map.keys() |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    %{list: list, store: store, registry: registry} = state

    task =
      Task.Supervisor.async_nolink(state.task_supervisor, fn ->
        apply_list(scopes, list, store, registry)
      end)

    %{state | read: task, again: false}
  end

  defp finished(state, result) do
    state = %{state | read: nil} |> report(result)
    if state.again, do: read(state), else: state
  end

  # A failure is logged once when it starts and once when it ends.
  defp report(%{failure: failure} = state, {:error, failure}), do: state

  defp report(state, {:error, reason}) do
    Logger.warning("Code cannot read Claude Code's live sessions: #{inspect(reason)}")
    %{state | failure: reason}
  end

  defp report(%{failure: nil} = state, :ok), do: state

  defp report(state, :ok) do
    Logger.info("Code reads Claude Code's live sessions again")
    %{state | failure: nil}
  end

  defp apply_list(scopes, list, store, registry) do
    read_at = System.os_time(:second)

    with {:ok, entries} <- list.() do
      :ok = Live.yield(registry, ClaudeHost.working(entries))
      taken(scopes, {ClaudeHost.live(entries), read_at}, store, registry)
    end
  end

  defp taken([], _held, _store, _registry), do: :ok

  defp taken([{home, owner, executor} | rest], held, store, registry) do
    source = %{home: home, owner: owner, executor_id: executor, vendor: "claude"}
    with :ok <- take(source, held, store, registry), do: taken(rest, held, store, registry)
  end

  @doc """
  Takes in who holds the sessions of `source`, as `ClaudeHost.live/1` or
  Codex's locks (`CodexWatch`) had it at `read_at`. A moved hold reaches every
  list on this source as a row change.
  """
  @spec take(map(), {map(), integer()}, GenServer.server(), atom()) :: :ok | {:error, term()}
  def take(%{home: home, owner: owner, vendor: _} = source, {live, read_at}, store, registry)
      when is_map(live) and is_integer(read_at) do
    case MachineStore.operation({:catalog, {:holders, source, live, read_at}}, server: store) do
      {:ok, []} -> :ok
      {:ok, _moved} -> signal(registry, home, owner, source.executor_id)
      {:error, reason} -> {:error, reason}
    end
  end

  # A session another app closed may take the message that waits for it.
  defp signal(registry, home, owner, executor) do
    :ok = Activity.look(registry: registry)
    Activity.signal([registry: registry], {:index, home, owner}, {:coding_index, executor})
  end

  defp held(opts) do
    with {:ok, exe} <- Vendors.binary("claude", opts), do: ClaudeHost.agents(exe, opts)
  end
end
