defmodule FermixCore.Coding.Executor.CodexWatch do
  @moduledoc """
  Codex sessions other apps have open on this computer. Codex tells no other
  process which threads it has loaded or runs a turn in, and it writes to a file
  it keeps open, which a Mac tells no watcher of. So every few seconds this
  process looks at the threads Codex holds (`CodexHolds`), and asks Codex for
  the newest turn of each whose rollout changed since: one that began after the
  thread was taken and has no end is being worked on. Each session's hold
  follows (`Store.Inventory.holders/5`), an exclusive one, since Codex lets no
  other process write to a thread while one has it, and the index reads a
  thread again once its newest turn starts or ends. A look runs off this
  process.

  A thread Codex gives no answer for is not asked of again for a minute, and
  the next look goes on with the others: a missed answer takes ten seconds and
  ends the reader every history here is read through. Its hold stays until then,
  and work no second answer confirms is no longer shown. One no look has asked
  of yet is held all the same, at its prompt until its turn is known, and one
  whose lock could not be looked at keeps the hold it has.
  """
  use GenServer
  require Logger

  alias FermixCore.Coding.Executor.CodexHolds
  alias FermixCore.Coding.Executor.CodexReader
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.Shown
  alias FermixCore.Coding.Executor.Transcript
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.Vendors

  @every_ms 5_000
  @again_s 60
  @others "every Codex session other apps have open"

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @impl true
  def init(opts) do
    vendor = Keyword.get(opts, :vendor_opts, [])

    state = %{
      # What the last look found of each source's held threads.
      seen: %{},
      look: nil,
      tick: nil,
      # What the last look could not learn, each reason once.
      failures: [],
      store: Keyword.get(opts, :store, MachineStore),
      registry: Keyword.get(opts, :registry, FermixCore.Coding.Registry),
      task_supervisor: Keyword.get(opts, :task_supervisor, FermixCore.TaskSupervisor),
      sources: Keyword.get(opts, :sources, fn -> Index.watched("codex") end),
      held: Keyword.get(opts, :held, &CodexHolds.held/1),
      ask: Keyword.get(opts, :ask, &ask(&1, &2, vendor)),
      hint: Keyword.get(opts, :hint, &Index.hint(Index, &1, &2)),
      clock: Keyword.get(opts, :clock, fn -> System.os_time(:second) end),
      every_ms: Keyword.get(opts, :every_ms, @every_ms)
    }

    {:ok, arm(state)}
  end

  # The next look is due once this one is done, so there is never a second.
  @impl true
  def handle_info({:tick, token}, %{tick: token} = state) do
    deps = Map.take(state, [:store, :registry, :sources, :held, :ask, :hint, :clock])
    seen = state.seen
    task = Task.Supervisor.async_nolink(state.task_supervisor, fn -> look(seen, deps) end)
    {:noreply, %{state | tick: nil, look: task.ref}}
  end

  def handle_info({ref, result}, %{look: ref} = state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, finished(state, result)}
  end

  def handle_info({:DOWN, ref, :process, _, reason}, %{look: ref} = state),
    do: {:noreply, finished(state, {:error, {:look_stopped, reason}})}

  def handle_info(_stale, state), do: {:noreply, state}

  defp arm(state) do
    token = make_ref()
    Process.send_after(self(), {:tick, token}, state.every_ms)
    %{state | tick: token, look: nil}
  end

  # A look that failed as a whole says nothing of what the last one missed.
  defp finished(state, {:error, reason}), do: told(state, [reason | missed(state.seen)])
  defp finished(state, {:ok, seen}), do: told(%{state | seen: seen}, missed(seen))

  # What a look could not learn: a lock file, or a thread's newest turn.
  defp missed(seen) do
    Enum.flat_map(seen, fn {_source, %{unread: files, threads: threads}} ->
      Map.values(files) ++ for {_id, %{failed: why}} when why != nil <- threads, do: why
    end)
  end

  # Each failure is logged once when it starts and once when it ends, whatever
  # others last.
  defp told(state, reasons) do
    now = Enum.uniq(reasons)

    for reason <- now -- state.failures,
        do: Logger.warning("Code cannot follow #{@others}: #{inspect(reason)}")

    for reason <- state.failures -- now,
        do: Logger.info("Code can follow #{@others} again after #{inspect(reason)}")

    arm(%{state | failures: now})
  end

  defp look(seen, deps) do
    Enum.reduce_while(deps.sources.(), {:ok, %{}}, fn source, {:ok, all} ->
      key = {source.home, source.owner}

      case look(source, seen[key], deps) do
        {:ok, now} -> {:cont, {:ok, Map.put(all, key, now)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp look(source, before, deps) do
    read_at = deps.clock.()

    with {:ok, files, unread} <- deps.held.(source.dir),
         op = {:catalog, {:rollouts, source, Map.keys(files)}},
         {:ok, sessions} <- MachineStore.operation(op, server: deps.store),
         paths = Map.new(sessions, fn {id, session} -> {id, session.path} end),
         held = taken(files, before, sessions),
         known = if(before, do: before.threads, else: %{}),
         now = threads(paths, held, known, Map.put(deps, :now, read_at)),
         :ok <- Shown.take(source, {live(now, unread), read_at}, deps.store, deps.registry) do
      for {id, thread} <- now, news?(known[id], thread), do: :ok = deps.hint.(source, paths[id])
      kept = if(before, do: Map.take(before.taken, Map.keys(unread)), else: %{})
      {:ok, %{read_at: read_at, taken: Map.merge(kept, held), unread: unread, threads: now}}
    end
  end

  # When each thread was taken: with its lock file, or, where that file was
  # there before, since the last look, which found it held by none. The first
  # look has none before it, and goes by the end of work an earlier engine saw.
  defp taken(files, nil, sessions),
    do: Map.new(files, fn {id, at} -> {id, max(at, sessions[id][:rested_at] || at)} end)

  defp taken(files, last, _sessions),
    do: Map.new(files, fn {id, at} -> {id, max(at, since(last, id, at))} end)

  # A lock the last look could not read may have been held then, so its return
  # says nothing of when it was taken.
  defp since(%{taken: taken}, id, _at) when is_map_key(taken, id), do: taken[id]
  defp since(%{unread: unread}, id, at) when is_map_key(unread, id), do: at
  defp since(%{read_at: read_at}, _id, _at), do: read_at

  defp live(now, unread) do
    held = fn {id, t} -> {id, {:exclusive, if(t.working, do: :working, else: :quiet)}} end
    Map.merge(Map.new(unread, fn {id, _why} -> {id, :unsaid} end), Map.new(now, held))
  end

  defp news?(nil, _thread), do: true
  defp news?(before, now), do: {before.turn, before.working} != {now.turn, now.working}

  # The first thread Codex gives no answer for ends the asking of this look: the
  # others keep what the last one found, or wait to be asked of by the next.
  defp threads(paths, held, before, deps) do
    unasked = Map.new(paths, fn {id, _path} -> {id, before[id] || found(nil, nil, false)} end)

    Enum.reduce_while(paths, unasked, fn {id, path}, all ->
      mark = {held[id], stamp(path)}

      case thread(id, mark, all[id], deps) do
        {:ok, thread} -> {:cont, Map.put(all, id, thread)}
        {:error, why} -> {:halt, Map.put(all, id, unanswered(all[id], mark, why, deps.now))}
      end
    end)
  end

  # One missed answer leaves what was known of the thread while the same
  # process has it. A second leaves no work that nothing would ever end.
  defp unanswered(%{mark: {taken, _}, failed: nil} = known, {taken, _}, why, now),
    do: %{known | failed: why, again: now + @again_s}

  defp unanswered(_known, mark, why, now),
    do: %{found(mark, nil, false) | failed: why, again: now + @again_s}

  defp found(mark, turn, working),
    do: %{mark: mark, turn: turn, working: working, failed: nil, again: nil}

  defp stamp(path) do
    with {:ok, stat} <- File.lstat(path, time: :posix), do: Transcript.stamp(stat)
  end

  defp thread(_id, mark, %{mark: mark, again: nil} = same, _deps), do: {:ok, same}

  defp thread(_id, {taken, _}, %{mark: {taken, _}, again: again} = waits, %{now: now})
       when is_integer(again) and now < again,
       do: {:ok, waits}

  # A thread Codex refuses to read, as one with no turn written yet, is asked
  # of again once its rollout changes.
  defp thread(id, {taken, _stamp} = mark, _before, deps) do
    params = %{
      "threadId" => id,
      "limit" => 1,
      "sortDirection" => "desc",
      "itemsView" => "notLoaded"
    }

    case deps.ask.("thread/turns/list", params) do
      {:ok, %{"data" => [%{"id" => turn} = newest | _]}} ->
        {:ok, found(mark, turn, working?(newest, taken))}

      {:ok, %{"data" => []}} ->
        {:ok, found(mark, nil, false)}

      {:error, :rpc_rejected} ->
        {:ok, %{found(mark, nil, false) | failed: :rpc_rejected}}

      {:error, reason} ->
        {:error, reason}

      {:ok, _unknown} ->
        {:error, :invalid_vendor_frame}
    end
  end

  # Codex reads a turn another process runs as interrupted, without an end. So
  # does one whose process was killed, which began before the thread was taken
  # again.
  defp working?(%{"status" => status, "completedAt" => nil, "startedAt" => at}, taken)
       when status in ["interrupted", "inProgress"] and is_integer(at),
       do: at >= taken

  defp working?(_turn, _taken), do: false

  defp ask(method, params, opts) do
    with {:ok, exe} <- Vendors.binary("codex", opts),
         do: CodexReader.call(exe, method, params, opts)
  end
end
