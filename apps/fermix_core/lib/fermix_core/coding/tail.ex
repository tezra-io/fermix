defmodule FermixCore.Coding.Tail do
  @moduledoc """
  New items of a Claude or Codex session, for one app that has it open in
  Code while Fermix runs no turn on it: what another app such as a
  terminal writes there. It starts at the end of the session's file (a
  Claude transcript, a Codex rollout) when the app opens the session, and
  each second the file has grown it reads on, shaping every item as that
  app's history page does, under the same item ID and turn. A Claude tail
  reads the lines added; a Codex tail reads the newest turns again and
  keeps the items that changed. `coding_live` serves them. While Fermix
  runs a turn there, that turn's own view serves the session; once it ends
  the tail starts again after the file's end. Close, or ten minutes
  without a read from that app, ends it.
  """
  use GenServer, restart: :temporary
  require Logger

  alias FermixCore.Coding.Activity
  alias FermixCore.Coding.History
  alias FermixCore.Coding.Live

  @every_ms 1_000
  @lease_ms 600_000
  @empty %{seq: 0, floor: 0, items: []}

  @doc """
  Start the app's tail on this session, or keep the one it has. `opts`
  are the history options: the vendor's, `reference` and `copies`.
  """
  @spec open(map(), map(), keyword()) :: :ok | {:error, term()}
  def open(scope, %{agent: agent, task_id: id} = task, opts)
      when agent in ["claude", "codex"] and is_binary(id) and is_list(opts) do
    case Registry.lookup(active(scope), key(scope, id)) do
      [{pid, _}] -> with :gone <- keep(pid), do: start(scope, task, opts)
      [] -> start(scope, task, opts)
    end
  end

  def open(scope, task, opts) when is_map(scope) and is_map(task) and is_list(opts),
    do: {:error, :unsupported}

  @doc "The app read the session again, which keeps its tail."
  @spec renew(map(), String.t()) :: :ok
  def renew(scope, id) when is_binary(id), do: cast(scope, id, :renew)

  @spec close(map(), String.t()) :: :ok
  def close(scope, id) when is_binary(id), do: cast(scope, id, :close)

  @doc "The app's tail view after `after_seq`; with no tail, an empty one."
  @spec view(map(), String.t(), non_neg_integer()) :: {:ok, map()}
  def view(scope, id, after_seq) when is_binary(id) and is_integer(after_seq) do
    case Registry.lookup(active(scope), key(scope, id)) do
      [{pid, _}] -> GenServer.call(pid, {:view, after_seq})
      [] -> {:ok, idle(after_seq)}
    end
  catch
    # The tail ended between the lookup and the call: there is none now.
    :exit, {_, {GenServer, :call, _}} -> {:ok, idle(after_seq)}
  end

  @spec start_link({map(), map(), keyword(), tuple(), String.t()}) :: GenServer.on_start()
  def start_link({scope, task, _opts, _position, _path} = args),
    do: GenServer.start_link(__MODULE__, args, name: via(scope, task.task_id))

  defp start(scope, task, opts) do
    with {:ok, position, path} <- History.anchor(task, scope.client, opts),
         {:error, {:already_started, pid}} <- child(scope, {scope, task, opts, position, path}),
         :gone <- keep(pid),
         do: {:error, :tail_ending}
  end

  defp child(scope, args) do
    case DynamicSupervisor.start_child(tails(scope), {__MODULE__, args}) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # A tail still listed can be on its way out, and then answers no renewal.
  defp keep(pid) do
    GenServer.call(pid, :renew)
  catch
    :exit, {_, {GenServer, :call, _}} -> :gone
  end

  defp cast(scope, id, message) do
    case Registry.lookup(active(scope), key(scope, id)) do
      [{pid, _}] -> GenServer.cast(pid, message)
      [] -> :ok
    end
  end

  defp idle(after_seq), do: %{pending: [], items: [], seq: 0, resync: after_seq > 0}

  @impl true
  def init({scope, task, opts, position, path}) do
    now = Keyword.get(opts, :now, fn -> System.monotonic_time(:millisecond) end)

    state = %{
      scope: scope,
      # The checked path is read from then on, never looked for again.
      task: Map.put(task, :source_path, path),
      path: path,
      opts: opts,
      position: position,
      stream: @empty,
      paused: false,
      now: now,
      until: now.() + @lease_ms,
      every_ms: Keyword.get(opts, :every_ms, @every_ms),
      tick: nil
    }

    {:ok, arm(state)}
  end

  @impl true
  def handle_cast(:renew, state), do: {:noreply, %{state | until: state.now.() + @lease_ms}}
  def handle_cast(:close, state), do: {:stop, :normal, state}

  @impl true
  def handle_call(:renew, _from, state),
    do: {:reply, :ok, %{state | until: state.now.() + @lease_ms}}

  def handle_call({:view, after_seq}, _from, state) do
    view = %{state.scope.client => state.stream, cards: %{}, r: %{turn_id: nil}}
    {:reply, {:ok, Activity.snapshot(view, state.scope.client, after_seq)}, state}
  end

  @impl true
  def handle_info({:tick, token}, %{tick: {token, _}} = state) do
    state = %{state | tick: nil}

    case step(state, state.now.()) do
      {:ok, next} -> {:noreply, arm(next)}
      :expired -> {:stop, :normal, state}
      {:error, reason} -> ended(state, reason)
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp step(state, now) do
    cond do
      now > state.until -> :expired
      Live.active?(state.scope, state.task.task_id) -> {:ok, %{state | paused: true}}
      state.paused -> resume(state)
      true -> grown(state)
    end
  end

  # A Fermix turn wrote the transcript meanwhile and the app reads its
  # history again: start after the end, and send any older position to it.
  defp resume(state) do
    with {:ok, position, _path} <- History.anchor(state.task, state.scope.client, state.opts) do
      stream = %{state.stream | floor: state.stream.seq, items: []}
      {:ok, %{state | position: position, stream: stream, paused: false}}
    end
  end

  defp grown(%{position: {offset, _}} = state) do
    case File.lstat(state.path) do
      {:ok, %{size: size}} when size == offset -> {:ok, state}
      {:ok, _} -> read(state)
      {:error, reason} -> {:error, reason}
    end
  end

  defp read(state) do
    %{scope: scope, task: task} = state

    case History.since(task, scope.client, state.position, state.opts) do
      {:ok, [], position} ->
        {:ok, %{state | position: position}}

      {:ok, items, position} ->
        stream = Activity.trail(state.stream, items)
        :ok = Activity.progress(scope, %{task_id: task.task_id}, %{scope.client => stream.seq})
        {:ok, %{state | position: position, stream: stream}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The app finds no tail and reads the session's history again.
  defp ended(state, reason) do
    Logger.warning("Code stopped following a session's new items: #{inspect(reason)}")
    {:stop, :normal, state}
  end

  defp arm(state) do
    token = make_ref()
    %{state | tick: {token, Process.send_after(self(), {:tick, token}, state.every_ms)}}
  end

  defp via(scope, id), do: {:via, Registry, {active(scope), key(scope, id)}}
  defp active(scope), do: Keyword.get(scope.opts, :active, FermixCore.Coding.Active)
  defp tails(scope), do: Keyword.get(scope.opts, :tails, FermixCore.Coding.Tails)

  defp key(%{home: h, executor_id: e, owner: o, actor: a}, id) when is_binary(id),
    do: {:tail, h, e, o, a, id}
end
