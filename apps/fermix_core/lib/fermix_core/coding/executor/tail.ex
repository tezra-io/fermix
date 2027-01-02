defmodule FermixCore.Coding.Executor.Tail do
  @moduledoc """
  New items of a session, for one connection of an app that
  has it open in Code while Fermix runs no turn on it: what another app such as a
  terminal writes there. It starts at the end of the file its harness names
  (`c:FermixCore.Coding.Harness.anchor/2`) when the app opens the session, and
  each second the file has grown it asks the harness for what came since, every
  item shaped as that app's history page has it, under the same item ID and
  turn. `coding_live` serves them. While Fermix
  runs a turn there, that turn's own view serves the session; once it ends
  the tail starts again after the file's end. Close, or ten minutes
  without a read from that app, ends it. A read runs in a process of its
  own, one at a time, so the tail answers its app while a vendor read
  takes its time. A tail that ends on its lease or on a read it cannot
  make leaves the registry and then tells the app with a row change
  (`tail_ended`), so the app's next `coding_live` finds no tail and the app
  opens the session again. Close ends a tail without one. Each connection
  (`stream`) has a tail of its own, and only it hears where its tail
  stands or that it ended. A session that goes on in another file, as a Codex
  thread taken back to an earlier message does, has no tail once the computer
  knows that file: the app that reads the live view is told so, and opens the
  session again.
  """
  use GenServer, restart: :temporary
  require Logger

  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.History
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Executor.TerminalCards

  @every_ms 1_000
  @lease_ms 600_000
  @empty %{seq: 0, floor: 0, items: []}

  @doc """
  Start the app's tail on this session, or keep the one it has. `opts` are
  the history options: the harness's, `reference` and `copies`. What was read
  to find where the tail starts (`t:History.read/0`) is for the history page
  read after it, nil when nothing was.
  """
  @spec open(map(), map(), keyword()) :: {:ok, History.read() | nil} | {:error, term()}
  def open(scope, %{task_id: id} = task, opts) when is_binary(id) and is_list(opts) do
    with :none <- resume(scope, task, opts), do: start(scope, task, opts)
  end

  @doc """
  The app reads the session's newest page, which keeps its tail. A tail that
  waited on a Fermix turn now over starts again here, before the page is
  read, so what is written after the page reaches the app. `:none` without
  a tail, else as `open/3`.
  """
  @spec resume(map(), map(), keyword()) :: {:ok, History.read() | nil} | {:error, term()} | :none
  def resume(scope, %{task_id: id} = task, opts) when is_binary(id) and is_list(opts) do
    with [{pid, _}] <- Registry.lookup(active(scope), key(scope, id)),
         :waited <- keep(pid, task),
         {:ok, position, _path, read} <- History.anchor(task, scope.client, opts),
         :ok <- call(pid, {:start, position}) do
      {:ok, read}
    else
      :ok -> {:ok, nil}
      {:error, reason} -> {:error, reason}
      gone when gone in [[], :gone] -> :none
    end
  end

  @doc "The app read the session again, which keeps its tail."
  @spec renew(map(), String.t()) :: :ok
  def renew(scope, id) when is_binary(id), do: cast(scope, id, :renew)

  @doc "The app read the live view of `task`: keep its tail, and say whether one runs."
  @spec kept?(map(), map()) :: boolean()
  def kept?(scope, %{task_id: id} = task) when is_binary(id) do
    case Registry.lookup(active(scope), key(scope, id)) do
      [{pid, _}] -> keep(pid, task) != :gone
      [] -> false
    end
  end

  @spec close(map(), String.t()) :: :ok
  def close(scope, id) when is_binary(id), do: cast(scope, id, :close)

  @doc """
  A turn goes on from before an earlier message of session `id`. What a tail read can be of
  what that takes back, so each app's tail there ends and tells its app.
  """
  @spec taken_back(map(), String.t()) :: :ok
  def taken_back(%{home: h, executor_id: e, owner: o} = scope, id) when is_binary(id) do
    every = {{:tail, h, e, o, :_, :_, id}, :"$1", :_}
    tails = Registry.select(active(scope), [{every, [], [:"$1"]}])
    Enum.each(tails, &GenServer.cast(&1, :taken_back))
    :ok
  end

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
    with {:ok, position, path, read} <- History.anchor(task, scope.client, opts) do
      case child(scope, {scope, task, opts, position, path}) do
        :ok -> {:ok, read}
        {:error, {:already_started, pid}} -> kept(pid, task)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # A tail another request started meanwhile can start after this read.
  defp kept(pid, task),
    do: if(keep(pid, task) == :gone, do: {:error, :tail_ending}, else: {:ok, nil})

  defp child(scope, args) do
    case DynamicSupervisor.start_child(tails(scope), {__MODULE__, args}) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # `:waited` from a tail that has yet to start again after a Fermix turn.
  defp keep(pid, task), do: call(pid, {:renew, task.source_path})

  # A tail still listed can be on its way out, and then answers nothing. So does one
  # that reads another file than the session's.
  defp call(pid, message) do
    GenServer.call(pid, message)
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
      # What the session's file was called as the tail began.
      named: task.source_path,
      opts: opts,
      position: position,
      stream: @empty,
      paused: false,
      now: now,
      until: now.() + @lease_ms,
      every_ms: Keyword.get(opts, :every_ms, @every_ms),
      tick: nil,
      reading: nil
    }

    {:ok, arm(state)}
  end

  @impl true
  def handle_cast(:renew, state), do: {:noreply, %{state | until: state.now.() + @lease_ms}}
  def handle_cast(:close, state), do: {:stop, :normal, state}
  def handle_cast(:taken_back, state), do: {:stop, :normal, gone(state)}

  @impl true
  def handle_call({:renew, path}, _from, %{named: named} = state)
      when is_binary(path) and is_binary(named) and path != named,
      do: {:stop, :normal, :gone, unlisted(state)}

  def handle_call({:renew, _path}, _from, state) do
    waited? = state.paused and not Live.active?(state.scope, state.task.task_id)
    reply = if waited?, do: :waited, else: :ok
    {:reply, reply, %{state | until: state.now.() + @lease_ms}}
  end

  def handle_call({:start, position}, _from, state) do
    {:ok, next} = took(state, :resume, {:ok, position})
    {:reply, :ok, next}
  end

  def handle_call({:view, after_seq}, _from, state) do
    view = %{state.scope.client => state.stream, cards: %{}, r: %{turn_id: nil}}
    {:reply, {:ok, Activity.snapshot(view, state.scope.client, after_seq)}, state}
  end

  # The reader hands its result over and waits for it to be taken, so a
  # read is over only once the tail holds what it found.
  def handle_call({:read, kind, result}, {pid, _}, %{reading: {pid, monitor, kind}} = state) do
    Process.demonitor(monitor, [:flush])

    case took(%{state | reading: nil}, kind, result) do
      {:ok, next} -> {:reply, :ok, next}
      {:error, reason} -> ended(state, reason, :ok)
    end
  end

  @impl true
  def handle_info({:tick, token}, %{tick: {token, _}} = state) do
    state = %{state | tick: nil}

    case step(state, state.now.()) do
      {:ok, next} -> {:noreply, arm(next)}
      :expired -> {:stop, :normal, gone(state)}
      {:error, reason} -> ended(state, reason)
    end
  end

  def handle_info({:DOWN, monitor, :process, _, reason}, %{reading: {_, monitor, _}} = state),
    do: ended(state, {:reader_down, reason})

  def handle_info(_other, state), do: {:noreply, state}

  defp step(state, now) do
    cond do
      now > state.until -> :expired
      state.reading -> {:ok, state}
      Live.active?(state.scope, state.task.task_id) -> {:ok, %{state | paused: true}}
      state.paused -> {:ok, reading(state, :resume)}
      true -> grown(state)
    end
  end

  defp grown(%{position: {offset, _}} = state) do
    case File.lstat(state.path) do
      {:ok, %{size: size}} when size == offset -> {:ok, state}
      {:ok, _} -> {:ok, reading(state, :read)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp reading(state, kind) do
    read = Map.take(state, [:task, :scope, :position, :opts, :stream])
    tail = self()
    {pid, monitor} = spawn_monitor(fn -> hand(tail, kind, fetch(kind, read)) end)
    %{state | reading: {pid, monitor, kind}}
  end

  defp fetch(:resume, %{task: task, scope: scope, opts: opts}) do
    with {:ok, position, _path, _read} <- History.anchor(task, scope.client, opts),
         do: {:ok, position}
  end

  defp fetch(:read, %{task: task, scope: scope} = read) do
    failed = failed(read.stream)
    steps = Enum.map(failed, &%{kind: "tool_result", status: "failed", item_id: &1["item_id"]})

    with {:ok, items, position} <- History.since(task, scope.client, read.position, read.opts),
         {:ok, items} <- TerminalCards.denied(scope, task, steps ++ items) do
      {steps, items} = Enum.split(items, length(steps))
      {:ok, declined(failed, steps) ++ items, position}
    end
  end

  # Steps read before that can have been an app's to deny: which were is stored a moment
  # after the harness has written them (`TerminalCards.denied/3`), and what the harness does
  # next is written after both. Those that were are sent again.
  defp failed(stream) do
    for %{"kind" => "tool_result", "status" => "failed", "item_id" => _} = item <- stream.items,
        do: item
  end

  defp declined(failed, steps) do
    for {item, %{status: "declined"}} <- Enum.zip(failed, steps),
        do: %{item | "status" => "declined"}
  end

  defp hand(tail, kind, result) do
    GenServer.call(tail, {:read, kind, result}, :infinity)
  catch
    # The tail ended meanwhile, and nothing waits for this read.
    :exit, {_, {GenServer, :call, _}} -> :ok
  end

  # Started again already, before the page its app then read: a place found
  # since can be past what that page holds.
  defp took(%{paused: false} = state, :resume, _found), do: {:ok, state}

  # A Fermix turn wrote the session meanwhile and the app reads its
  # history again: start after the end, and send any older position to it.
  defp took(state, :resume, {:ok, position}) do
    stream = %{state.stream | floor: state.stream.seq, items: []}
    {:ok, %{state | position: position, stream: stream, paused: false}}
  end

  defp took(state, :read, {:ok, [], position}), do: {:ok, %{state | position: position}}

  defp took(%{scope: scope, task: task} = state, :read, {:ok, items, position}) do
    stream = Activity.trail(state.stream, items)
    :ok = Activity.tail(scope, task.task_id, scope.stream, stream.seq)
    {:ok, %{state | position: position, stream: stream}}
  end

  defp took(_state, _kind, {:error, reason}), do: {:error, reason}

  defp ended(state, reason) do
    log_end(reason)
    {:stop, :normal, gone(state)}
  end

  defp ended(state, reason, reply) do
    log_end(reason)
    {:stop, :normal, reply, gone(state)}
  end

  # Out of the registry first, so the app that hears of the end finds no
  # tail, reads its history again and opens a new one.
  defp gone(%{scope: scope, task: %{task_id: id}} = state) do
    state = unlisted(state)
    :ok = Activity.tail(scope, id, scope.stream, :ended)
    state
  end

  defp unlisted(%{scope: scope, task: %{task_id: id}} = state) do
    :ok = Registry.unregister(active(scope), key(scope, id))
    state
  end

  defp log_end(reason),
    do: Logger.warning("Code stopped following a session's new items: #{inspect(reason)}")

  defp arm(state) do
    token = make_ref()
    %{state | tick: {token, Process.send_after(self(), {:tick, token}, state.every_ms)}}
  end

  defp via(scope, id), do: {:via, Registry, {active(scope), key(scope, id)}}
  defp active(scope), do: Keyword.get(scope.opts, :active, FermixCore.Coding.Active)
  defp tails(scope), do: Keyword.get(scope.opts, :tails, FermixCore.Coding.Tails)

  defp key(%{home: h, executor_id: e, owner: o, actor: a, stream: c}, id)
       when is_binary(c) and is_binary(id),
       do: {:tail, h, e, o, a, c, id}
end
