defmodule FermixCore.Coding.Executor.Listener do
  @moduledoc """
  What this computer has to tell a linked home beside its journal: that the
  list changed, a turn's words, where a view or a tail stands, that a tail
  ended, that choices or a list of commands changed, what is left of a plan. The
  home asks with one standing watch after another (`Executor.Sync`), and a watch
  that listened for itself would miss what is said between two of them. This
  process listens from the home's first watch on, keeps the newest signal of each
  kind and subject, and gives them to the watch that asks.

  A watch carries the list revision of the answer before it, which says that the
  home took that answer in. One without a revision is told again what the last
  answer held, also when that went to a watch whose link was gone.

  It ends once no watch has asked for two minutes: the home is away by then,
  what its apps had open here is closed, and its next watch, without a revision,
  is told that the list changed.
  """
  use GenServer, restart: :temporary
  require Logger

  @idle_ms 120_000
  # The most signals one answer carries. The rest are the next watch's.
  @most 33
  # What is held for a home between two watches, one for each kind and subject.
  @held 512
  # An answer that is due comes at once.
  @answer_ms 5_000

  @type signal :: %{required(:kind) => String.t(), optional(atom()) => term()}

  @doc "The most signals one answer carries."
  @spec most() :: pos_integer()
  def most, do: @most

  @doc "The one that listens for the scope's home, started if there is none yet."
  @spec open(map()) :: {:ok, pid()} | {:error, term()}
  def open(%{home: _, owner: _, executor_id: _, opts: opts} = scope) do
    listeners = Keyword.get(opts, :listeners, FermixCore.Coding.Listeners)
    scope = Map.take(scope, [:home, :owner, :executor_id, :opts])

    case DynamicSupervisor.start_child(listeners, {__MODULE__, scope}) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  What there is to tell, oldest first, waiting up to `wait_ms` for something.
  `known` is what the watch found out for itself, told with the rest. With
  `again?` the home did not take in the last answer.
  """
  @spec take(pid(), [signal()], boolean(), non_neg_integer()) ::
          {:ok, [signal()]} | {:error, :newer_watch | :listener_ended}
  def take(pid, known, again?, wait_ms)
      when is_pid(pid) and is_list(known) and is_boolean(again?) and is_integer(wait_ms) do
    GenServer.call(pid, {:take, known, again?, wait_ms}, wait_ms + @answer_ms)
  catch
    # It ended between its start and this call.
    :exit, {_, {GenServer, :call, _}} -> {:error, :listener_ended}
  end

  @spec start_link(map()) :: GenServer.on_start()
  def start_link(%{home: home, owner: owner, executor_id: id, opts: opts} = scope) do
    active = Keyword.get(opts, :active, FermixCore.Coding.Active)
    name = {:via, Registry, {active, {:listener, home, owner, id}}}
    GenServer.start_link(__MODULE__, scope, name: name)
  end

  @impl true
  def init(%{home: home, owner: owner, executor_id: id, opts: opts}) do
    registry = Keyword.get(opts, :registry, FermixCore.Coding.Registry)
    {:ok, _} = Registry.register(registry, {:index, home, owner}, :watch)
    # `held` and `told`, the last answer, are newest first.
    {:ok, idle(%{id: id, held: [], told: [], watch: nil, idle: nil})}
  end

  @impl true
  def handle_call({:take, known, again?, wait_ms}, from, state) do
    state = state |> dismissed() |> untold(again?)
    _ = Process.cancel_timer(state.idle)
    state = %{state | held: Enum.reduce(known, state.held, &hold/2)}

    if state.held != [] or wait_ms == 0 do
      {signals, state} = given(state)
      {:reply, {:ok, signals}, idle(state)}
    else
      timer = :erlang.start_timer(wait_ms, self(), :answer)
      {:noreply, %{state | watch: %{from: from, timer: timer}}}
    end
  end

  @impl true
  def handle_info({:timeout, timer, :answer}, %{watch: %{timer: timer}} = state) do
    {signals, state} = given(state)
    {:noreply, reply(state, {:ok, signals})}
  end

  def handle_info({:timeout, timer, :idle}, %{watch: nil, idle: timer} = state),
    do: {:stop, :normal, state}

  def handle_info(message, state) do
    case signal(message, state.id) do
      nil -> {:noreply, state}
      signal -> heard(%{state | held: hold(signal, state.held)})
    end
  end

  # The answer stands behind what came with this signal, which goes with it.
  defp heard(%{watch: %{timer: timer}} = state) do
    send(self(), {:timeout, timer, :answer})
    {:noreply, state}
  end

  defp heard(%{held: held} = state) when length(held) <= @held, do: {:noreply, state}

  defp heard(state) do
    Logger.warning("Code held too much for a linked home that does not ask, and lets it go")
    {:stop, :normal, state}
  end

  defp signal({:coding_index, id}, id), do: %{kind: "index"}

  defp signal({:coding_activity, id, task, status}, id),
    do: %{kind: "activity", task: task, status: status}

  defp signal({:coding_feed, id, task, positions}, id),
    do: %{kind: "progress", task: task, positions: positions}

  defp signal({:coding_tail, id, task, stream, :ended}, id),
    do: %{kind: "tail", task: task, stream: stream, status: "tail_ended"}

  defp signal({:coding_tail, id, task, stream, seq}, id),
    do: %{kind: "tail", task: task, stream: stream, seq: seq}

  defp signal({:coding_options, id, agent, folder}, id),
    do: %{kind: "options", agent: agent, folder: folder}

  defp signal({:coding_commands, id, agent, folder}, id),
    do: %{kind: "commands", agent: agent, folder: folder}

  defp signal({:coding_usage, id, agent, nil}, id), do: %{kind: "usage", agent: agent}

  defp signal({:coding_usage, id, agent, usage}, id),
    do: %{kind: "usage", agent: agent, usage: usage}

  defp signal(_other, _id), do: nil

  # A signal that comes again is told once, where it came last.
  defp hold(signal, held) do
    {before, others} = Enum.split_with(held, &(subject(&1) == subject(signal)))
    [Enum.reduce(before, signal, &positions/2) | others]
  end

  # A position is of its session, or of its tail, wherever that stands now. What is left of a
  # plan is its harness's, however much that is now.
  defp subject(signal), do: Map.drop(signal, [:positions, :seq, :usage])

  defp positions(%{positions: before}, %{positions: now} = signal),
    do: %{signal | positions: Map.merge(before, now)}

  defp positions(_before, signal), do: signal

  defp untold(state, false), do: %{state | told: []}

  defp untold(state, true),
    do: %{state | held: List.foldr(state.held, state.told, &hold/2), told: []}

  defp given(state) do
    {signals, rest} = state.held |> Enum.reverse() |> Enum.split(@most)
    {signals, %{state | held: Enum.reverse(rest), told: Enum.reverse(signals)}}
  end

  # A home asks one watch at a time, so one that still waits lost its link.
  defp dismissed(%{watch: nil} = state), do: state
  defp dismissed(state), do: reply(state, {:error, :newer_watch})

  defp reply(%{watch: watch} = state, answer) do
    :ok = GenServer.reply(watch.from, answer)
    _ = Process.cancel_timer(watch.timer)
    idle(%{state | watch: nil})
  end

  defp idle(state), do: %{state | idle: :erlang.start_timer(@idle_ms, self(), :idle)}
end
