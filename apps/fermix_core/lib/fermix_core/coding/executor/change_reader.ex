defmodule FermixCore.Coding.Executor.ChangeReader do
  @moduledoc """
  The one process that reads a session folder's changes (`Changes.read/4`),
  so neither a turn's owner nor an open waits on Git, and two reads of one
  folder never run at once. Each read runs in a process of its own, linked
  to this one: it stops at its deadline (`deadline/1`), ten seconds after
  it starts, and one still running two seconds later is killed and answers
  `executor_timeout`. A request that arrives while one runs is served by
  the next, which starts once it ends, so no read answers for a folder as
  it was before the request, and any number of requests meanwhile make one
  read. A refresh is answered at once; a list waits for its read, at most
  for the one running and its own, and a request whose reader ends while
  it waits asks a new one within what is left of the same wait.

  Between reads it keeps each file's blob ID by its stamp and each listed
  file's line counts by what they compare, at most `Changes`' file limit
  of each, until ten minutes pass without a request. Every read keeps the
  folder's Git state in the store and tells the owner's apps when it moved.
  """
  use GenServer, restart: :temporary
  require Logger

  alias FermixCore.Coding.Executor.Changes

  @bound_ms 10_000
  @grace_ms 2_000
  @idle_ms 600_000
  # A reader leaving after its idle time can take one request with it.
  @tries 2
  # What a folder is, not a fault: outside Git or with no commit, past the
  # list's limits, not approved, or not where its session's harness works.
  @expected [:no_commit, :directory_too_large, :access_required, :unsupported_operation]

  @doc "Ask for a read of the task's folder, which keeps its Git state; answered at once."
  @spec refresh(map(), map()) :: :ok | {:error, term()}
  def refresh(s, task) when is_map(s) and is_map(task), do: request(s, task, :refresh, 5_000)

  @doc """
  The task folder's changed files from a read that starts after this
  request, with the line counts kept for them.
  """
  @spec list(map(), map()) :: {:ok, [Changes.entry()], map()} | {:error, term()}
  def list(s, task) when is_map(s) and is_map(task),
    do: request(s, task, :list, 2 * (bound(s.opts) + @grace_ms) + 1_000)

  @doc "Keep `counts`, a page's line counts by their blob IDs, for later pages."
  @spec counted(map(), map(), map()) :: :ok
  def counted(s, task, counts) when is_map(s) and is_map(task) and is_map(counts) do
    case Registry.lookup(active(s), key(s, task)) do
      [{pid, _}] when map_size(counts) > 0 -> GenServer.cast(pid, {:counted, counts})
      _none -> :ok
    end
  end

  @doc "When a read, or a page's counting, that starts now must end (monotonic milliseconds)."
  @spec deadline(keyword()) :: integer()
  def deadline(opts) when is_list(opts), do: System.monotonic_time(:millisecond) + bound(opts)

  @spec start_link({map(), map()}) :: GenServer.on_start()
  def start_link({s, task}), do: GenServer.start_link(__MODULE__, {s, task}, name: via(s, task))

  defp request(s, task, message, wait),
    do: attempt(s, task, message, now_ms(s.opts) + wait, @tries)

  defp attempt(_s, _task, _message, _ends, 0), do: {:error, :executor_busy}

  defp attempt(s, task, message, ends, tries) do
    with {:ok, left} <- left(s.opts, ends),
         {:ok, pid} <- reader(s, task),
         do: GenServer.call(pid, {message, scope(s), fields(task)}, left)
  catch
    :exit, {:timeout, {GenServer, :call, _}} -> {:error, :executor_timeout}
    :exit, {_gone, {GenServer, :call, _}} -> attempt(s, task, message, ends, tries - 1)
  end

  defp left(opts, ends) do
    case ends - now_ms(opts) do
      left when left > 0 -> {:ok, left}
      _spent -> {:error, :executor_timeout}
    end
  end

  defp now_ms(opts) do
    case Keyword.get(opts, :change_now_ms) do
      nil -> System.monotonic_time(:millisecond)
      now when is_function(now, 0) -> now.()
    end
  end

  # A reader that has ended is never found, though the registry may still
  # list it a moment, so a request it took asks a new one.
  defp reader(s, task) do
    case GenServer.whereis(via(s, task)) do
      pid when is_pid(pid) -> {:ok, pid}
      nil -> start(s, task)
    end
  end

  defp start(s, task) do
    case DynamicSupervisor.start_child(sessions(s), {__MODULE__, {s, task}}) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      {:error, reason} -> not_started(reason)
    end
  end

  defp not_started(reason) do
    Logger.warning("Code could not start reading a session folder's changes: #{inspect(reason)}")
    {:error, :operation_failed}
  end

  @impl true
  def init({s, task}) do
    Process.flag(:trap_exit, true)
    state = %{hashes: %{}, counts: %{}, read: nil, next: nil, idle: nil}
    {:ok, Map.merge(state, %{s: scope(s), task: fields(task)})}
  end

  # A read takes the scope and folder of the newest request.
  @impl true
  def handle_call({:refresh, s, task}, _from, state),
    do: {:reply, :ok, ask(%{state | s: s, task: task}, [])}

  def handle_call({:list, s, task}, from, state),
    do: {:noreply, ask(%{state | s: s, task: task}, [from])}

  @impl true
  def handle_cast({:counted, counts}, state),
    do: {:noreply, %{state | counts: bounded(Map.merge(state.counts, counts))}}

  @impl true
  def handle_info({:read, pid, result}, %{read: %{pid: pid}} = state),
    do: {:noreply, state |> done(result) |> after_read()}

  def handle_info({:EXIT, pid, reason}, %{read: %{pid: pid}} = state) do
    Logger.error("Code's read of a session folder's changes failed: #{inspect(reason)}")
    {:noreply, state |> done({{:error, :operation_failed}, state.hashes}) |> after_read()}
  end

  def handle_info({:overdue, pid}, %{read: %{pid: pid}} = state) do
    true = Process.exit(pid, :kill)
    Logger.warning("Code stopped a read of a session folder's changes past its time")
    {:noreply, state |> done({{:error, :executor_timeout}, state.hashes}) |> after_read()}
  end

  # A read that answered ends after it, and one killed past its time has
  # been answered for, even when its answer arrives.
  def handle_info({:EXIT, pid, _reason}, state) when is_pid(pid), do: {:noreply, state}
  def handle_info({:overdue, _answered}, state), do: {:noreply, state}
  def handle_info({:read, _answered, _result}, state), do: {:noreply, state}

  def handle_info({:idle, token}, %{idle: token, read: nil, next: nil} = state) do
    :ok = Registry.unregister(active(state.s), key(state.s, state.task))
    {:stop, :normal, state}
  end

  def handle_info({:idle, _stale}, state), do: {:noreply, state}

  def handle_info(other, state) do
    Logger.warning("Code's change reader got a message it does not know: #{inspect(other)}")
    {:noreply, state}
  end

  # A request waits for a read that starts after it: the running one began
  # before, so it joins the next.
  defp ask(%{read: nil} = state, waiters), do: begin(%{state | idle: nil}, waiters)

  defp ask(%{next: next} = state, waiters),
    do: %{state | next: (next || []) ++ waiters, idle: nil}

  defp begin(state, waiters) do
    parent = self()
    %{s: s, task: task, hashes: hashes} = state
    opts = Keyword.put(s.opts, :deadline, deadline(s.opts))
    pid = spawn_link(fn -> send(parent, {:read, self(), Changes.read(s, task, hashes, opts)}) end)
    _timer = Process.send_after(parent, {:overdue, pid}, bound(s.opts) + @grace_ms)
    %{state | read: %{pid: pid, waiters: waiters}, next: nil}
  end

  defp done(%{read: read} = state, {listed, hashes}) do
    :ok = unanswered(read.waiters, listed)
    for from <- read.waiters, do: GenServer.reply(from, answer(listed, state.counts))
    %{state | read: nil, hashes: hashes, counts: kept_counts(state.counts, listed)}
  end

  defp after_read(%{next: nil} = state) do
    token = make_ref()
    Process.send_after(self(), {:idle, token}, @idle_ms)
    %{state | idle: token}
  end

  defp after_read(%{next: waiters} = state), do: begin(state, waiters)

  # A read no page waits for still names its fault.
  defp unanswered([], {:error, reason}) when reason not in @expected,
    do: Logger.warning("Code could not list a session folder's changes: #{inspect(reason)}")

  defp unanswered(_waiters, _listed), do: :ok

  defp answer({:ok, list}, counts), do: {:ok, list, counts}
  defp answer({:error, reason}, _counts), do: {:error, reason}

  # Only the counts of files the read still lists are kept.
  defp kept_counts(counts, {:ok, list}) do
    names = MapSet.new(list, & &1.name)
    Map.filter(counts, fn {{name, _old, _new}, _} -> MapSet.member?(names, name) end)
  end

  defp kept_counts(counts, {:error, _}), do: counts

  defp bounded(counts),
    do: if(map_size(counts) > Changes.file_limit(), do: %{}, else: counts)

  defp bound(opts), do: Keyword.get(opts, :change_bound_ms, @bound_ms)

  defp scope(s), do: Map.take(s, [:store, :opts, :home, :owner, :executor_id])
  defp fields(task), do: Map.take(task, [:task_id, :folder_id, :root, :cwd, :agent])

  defp via(s, task), do: {:via, Registry, {active(s), key(s, task)}}
  defp active(s), do: Keyword.get(s.opts, :active, FermixCore.Coding.Active)
  defp sessions(s), do: Keyword.get(s.opts, :sessions, FermixCore.Coding.Sessions)

  defp key(%{home: h, executor_id: e, owner: o}, %{task_id: id}) when is_binary(id),
    do: {:change_reader, h, e, o, id}
end
