defmodule FermixCore.Harness.MachineStore do
  @moduledoc """
  The execution computer’s coding ledger. It opens when a coding agent can
  run here or the machine has existing history, even if a CLI was removed.

  `device/` is device-local (`Home.DeviceLocal`): no archive, snapshot or move
  carries it, and the sandbox keeps file tools and commands out of it. The
  file is mode 0600 in a 0700 folder, in WAL mode with a 5 s `busy_timeout`,
  and each schema version is recorded in the transaction that applies it.

  The current schema stores the executor identity, one-shot execution state and Code
  session references. Both modes reserve their capacity and canonical write
  roots in one transaction. Only the primary stores delivery destinations.

  One GenServer holds the store's connection, first under
  `Coding.Executor.Supervisor` (the Manager reads it at boot), the
  `ComputerHistory.Spool` shape. It never raises on its input or its I/O
  (AGENTS.md "Cascade roots"): a store that does not open stays up, logs why
  once and answers every request `{:error, {:store_unavailable, reason}}`,
  and a request that raises anyway is answered
  `{:error, {:store_failed, kind}}`, logged once, with any transaction it
  left open rolled back. Where no agent can run there is no file (`status/1` is `:absent`): a read
  finds no mark, a delete has nothing to delete, and a mark answers
  `{:error, :no_coding_agent}`.

  It is not the only connection: `marks_at/1` reads on a read-only connection
  of its own (doctor, a page, an engine whose store process is not running),
  and `delete_marks_at/2` clears on a read-write one of its own, opened and
  closed for that one write; SQLite serializes it with the process's writes.
  Options: `:path` (the file), `:name` (nil for none, a test's seam),
  `:open?` (whether an agent can run here), `:group_check` (the process
  group probe, `FermixNif.check_pgid/1` unless a test passes its own),
  `:read_boot` (how this boot's identity is read, `Coding.Executor.BootIdentity.read/0`:
  read at start and recorded beside each group dispatched, and while it is
  unread, again by the fence check in a process of its own
  (`Coding.Store.Recovery`); under `mix test` a fixed one unless the test
  passes its own, so no test spawns a host command),
  `:clock` (this computer's time in Unix seconds, `System.os_time(:second)`
  unless a test passes its own: every catalog operation runs at it, so a
  list, a session's details and an observation read another app's writes in
  the last minute against it, never SQLite's own clock) and
  `:timer_enabled` (dark under `mix test`, where a test delivers the
  fence recheck by hand; see `Coding.Store.Recovery`). A caller passes `server:` and may
  pass `timeout:`. A sign-in mark is never worth a run: a store process that
  does not answer in time, or is not running, answers the call
  `{:error, {:store_unavailable, :timeout | :not_running | reason}}`, which
  the caller logs (`Harness.SignIn`), never an exit that would end the caller,
  the `Harness.Manager` and every run after it under `:rest_for_one`.
  """

  use GenServer

  require Logger

  alias Exqlite.Sqlite3
  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.Attachments
  alias FermixCore.Coding.Executor.BootIdentity
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Home.Follow
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Admission
  alias FermixCore.Coding.Store.Binding
  alias FermixCore.Coding.Store.Catalog
  alias FermixCore.Coding.Store.ConfigReview
  alias FermixCore.Coding.Store.Cutover
  alias FermixCore.Coding.Store.Journal
  alias FermixCore.Coding.Store.LoginStatus
  alias FermixCore.Coding.Store.Messages
  alias FermixCore.Coding.Store.OneShot
  alias FermixCore.Coding.Store.Recaps
  alias FermixCore.Coding.Store.Recovery
  alias FermixCore.Coding.Store.Restart
  alias FermixCore.Coding.Store.Turn
  alias FermixCore.Coding.Telemetry, as: CodingTelemetry
  alias FermixCore.Harness.Config, as: HarnessConfig
  alias FermixCore.Harness.MachineStore.Sql
  alias FermixCore.Harness.VendorConfig
  alias FermixCore.Harness.Vendors
  alias FermixCore.Harness.Workspace
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.StoreFloor
  alias FermixCore.StoreTemplate
  alias FermixCore.Timeouts

  @compiled_env Mix.env()
  @outcomes Protocol.outcome_statuses()
  @file_name "coding.db"

  @type mark :: %{
          vendor: String.t(),
          marked_at: String.t(),
          run_id: String.t(),
          sign_in_file: String.t() | nil,
          file_stat: map() | nil
        }
  @type status :: :absent | :open | {:unavailable, Path.t(), term()}
  @type unanswered :: {:error, {:store_unavailable, term()}}

  @doc "The coding store under `home`."
  @spec path(Path.t()) :: Path.t()
  def path(home) when is_binary(home) and home != "",
    do: Path.join([home, "device", @file_name])

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc """
  Whether this machine's store is in use: `:open`, `:absent` (no agent can
  run here, so there is no file), or `{:unavailable, file, reason}` when it
  did not open; a store process that does not answer is `unanswered()`.
  """
  @spec status(keyword()) :: status() | unanswered()
  def status(opts \\ []) when is_list(opts), do: call(:status, opts)

  @doc "Run a typed execution operation in the single machine writer."
  @spec operation(atom() | tuple(), keyword()) :: {:ok, term()} | {:error, term()}
  def operation(op, opts \\ [])

  def operation({:reserve, %{roots: paths} = claim}, opts) when is_list(opts) do
    with {:ok, roots} <- Workspace.physical_roots(paths),
         do: call({:sql, :operation, [{:reserve, %{claim | roots: roots}}]}, opts)
  end

  def operation({:turn, {:begin, %{vendor_config: before, roots: paths} = claim}}, opts)
      when is_list(opts) do
    with {:ok, roots} <- Workspace.physical_roots(paths),
         {:ok, entries} <- ConfigReview.physical(before) do
      canonical = %{claim | roots: roots, vendor_config: entries}
      call({:sql, :operation, [{:turn, {:begin, canonical}}]}, opts)
    end
  end

  def operation(
        {:turn, {:settle, %{run_end: %{changes: %{} = changes} = ending} = r, _, _} = op},
        opts
      )
      when is_list(opts) do
    with {:ok, entries} <- ConfigReview.physical(changes) do
      ended = put_elem(op, 1, %{r | run_end: %{ending | changes: entries}})
      call({:sql, :operation, [{:turn, ended}]}, opts)
    end
  end

  def operation(
        {:one_shot, executor, {:start, %{vendor_config: %{} = before} = run, claim}},
        opts
      )
      when is_list(opts) do
    with {:ok, entries} <- ConfigReview.physical(before) do
      start = {:start, %{run | vendor_config: entries}, claim}
      call({:sql, :operation, [{:one_shot, executor, start}]}, opts)
    end
  end

  def operation({:one_shot, executor, {:finish, id, status, result, changes}}, opts)
      when is_map(changes) and is_list(opts) do
    with {:ok, entries} <- ConfigReview.physical(changes),
         do:
           call(
             {:sql, :operation, [{:one_shot, executor, {:finish, id, status, result, entries}}]},
             opts
           )
  end

  def operation({:config_review, {under, root}}, opts)
      when under in [:lost, :checks] and is_binary(root) and is_list(opts) do
    with {:ok, place} <- place(root),
         do: call({:sql, :operation, [{:config_review, {under, place}}]}, opts)
  end

  def operation({:config_review, {:accept, s, root, rows, left, view}}, opts)
      when is_binary(root) and is_list(opts) do
    with {:ok, place} <- place(root) do
      accept = {:accept, s, place, rows, left, view}
      call({:sql, :operation, [{:config_review, accept}]}, opts)
    end
  end

  def operation({:config_review, {:confirm, dir, rule}}, opts)
      when is_binary(dir) and is_list(opts) do
    with {:ok, [physical]} <- Workspace.physical_roots([dir]),
         do: call({:sql, :operation, [{:config_review, {:confirm, physical, rule}}]}, opts)
  end

  def operation({:config_review, {:lists, dirs}}, opts) when is_list(dirs) and is_list(opts) do
    with {:ok, physical} <- physical_dirs(dirs),
         do: call({:sql, :operation, [{:config_review, {:lists, physical}}]}, opts)
  end

  def operation({:config_review, {:holds, turn, files}}, opts)
      when is_map(files) and is_list(opts) do
    with {:ok, entries} <- ConfigReview.physical(files),
         do: call({:sql, :operation, [{:config_review, {:holds, turn, entries}}]}, opts)
  end

  def operation(op, opts) when (is_atom(op) or is_tuple(op)) and is_list(opts),
    do: call({:sql, :operation, [op]}, opts)

  # A run names its directories as it was given them, and one review can move more of
  # them than are resolved at a time.
  defp physical_dirs(dirs) do
    dirs
    |> Enum.chunk_every(128)
    |> Enum.reduce_while({:ok, []}, fn lot, {:ok, done} ->
      case Workspace.physical_roots(lot) do
        {:ok, physical} -> {:cont, {:ok, physical ++ done}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # A folder and the main checkouts beside it, spelled as the checks there are.
  defp place(root) do
    with {:ok, [dir]} <- Workspace.physical_roots([root]),
         do: {:ok, {dir, VendorConfig.beside([dir])}}
  end

  @doc "A worker was lost: check the fences it may have left at the first wait."
  @spec recheck(GenServer.server()) :: :ok
  def recheck(server), do: GenServer.cast(server, :recheck_fences)

  @doc "Every sign-in mark, keyed by agent (`codex`, `claude`)."
  @spec marks(keyword()) :: {:ok, %{String.t() => mark()}} | {:error, term()}
  def marks(opts \\ []) when is_list(opts), do: call({:sql, :marks, []}, opts)

  @doc """
  Marks `vendor` signed out: `mark` carries `marked_at`, the `run_id` that
  failed, and the agent's `sign_in_file` with its `file_stat` (`size`,
  `mtime`, `inode`), each nil where the agent keeps no file.
  """
  @spec put_mark(String.t(), map(), keyword()) :: :ok | {:error, term()}
  def put_mark(vendor, %{marked_at: %DateTime{}, run_id: run_id} = mark, opts \\ [])
      when is_binary(run_id) and is_list(opts) do
    file = Map.get(mark, :sign_in_file)
    stat = Map.get(mark, :file_stat)
    true = (is_binary(file) or is_nil(file)) and stat_shape?(stat)
    call({:sql, :put_mark, [Harnesses.known!(vendor), mark]}, opts)
  end

  @doc "Deletes `vendor`'s mark."
  @spec delete_mark(String.t(), keyword()) :: :ok | {:error, term()}
  def delete_mark(vendor, opts \\ []) when is_list(opts),
    do: call({:sql, :delete_marks, [[Harnesses.known!(vendor)]]}, opts)

  @doc """
  The marks in the store at `file`, read on a read-only connection of its
  own, opened and closed here, for a reader with no store process (doctor, a
  page, an engine whose rail does not run). No file is no mark.
  """
  @spec marks_at(Path.t()) :: {:ok, %{String.t() => mark()}} | {:error, term()}
  def marks_at(file) when is_binary(file) do
    case File.stat(file) do
      {:ok, _stat} -> on_own_connection(file, :readonly, &Sql.marks/1)
      {:error, :enoent} -> {:ok, %{}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Deletes the marks of `vendors` in the store at `file`, on a connection of
  its own, opened and closed here: the owner's word that they signed in again
  (`coding_agents.check`), on any machine, its rail running or not. No file
  is nothing to clear, and none is made.
  """
  @spec delete_marks_at(Path.t(), [String.t()]) :: :ok | {:error, term()}
  def delete_marks_at(file, vendors) when is_binary(file) and is_list(vendors) do
    true = Enum.all?(vendors, &Harnesses.member?/1)

    case File.stat(file) do
      {:ok, _stat} -> on_own_connection(file, :readwrite, &Sql.delete_marks(&1, vendors))
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # --- the process ----------------------------------------------------------------

  @impl true
  def init(opts) do
    file = Keyword.get_lazy(opts, :path, fn -> path(ConfigStore.fermix_home()) end)
    read_boot = Keyword.get(opts, :read_boot, &boot/0)

    state = %{
      conn: nil,
      path: file,
      status: :absent,
      group_check: Keyword.get(opts, :group_check, &FermixNif.check_pgid/1),
      read_boot: read_boot,
      boot: read_boot.(),
      reading_boot: nil,
      clock: Keyword.get(opts, :clock, fn -> System.os_time(:second) end),
      timer_enabled: Keyword.get(opts, :timer_enabled, @compiled_env != :test),
      registry: Keyword.get(opts, :registry, FermixCore.Coding.Registry),
      fences: Recovery.idle()
    }

    cond do
      not Keyword.get_lazy(opts, :open?, fn -> File.exists?(file) or agent_can_run?() end) ->
        {:ok, state}

      opts[:recover] ->
        {:ok, state, {:continue, :recover}}

      true ->
        {:ok, opened(state)}
    end
  end

  @impl true
  def handle_continue(:recover, state) do
    state = opened(state)

    case guarded(state.conn, :recover, fn -> recover(state) end) do
      {:ok, recovered} ->
        {:noreply, recovered}

      {:error, reason} ->
        Logger.error("Coding recovery failed; admission is closed: #{inspect(reason)}")
        {:noreply, %{state | status: {:unavailable, state.path, {:recovery, reason}}}}
    end
  end

  defp recover(%{status: :open, conn: conn} = state) do
    with {:ok, _} <- Turn.execute(conn, :recover) do
      case Recovery.pass(state) do
        {{:ok, _counts}, checked} -> {:ok, untold(checked)}
        {{:error, reason}, _checked} -> {:error, reason}
      end
    end
  end

  defp recover(%{status: {:unavailable, _, _}} = state), do: {:ok, state}

  # A store that does not open (a full disk, a damaged file, a folder that
  # cannot be made) never stops the engine or the children after this one:
  # the process stays up holding the reason, logged once here.
  defp opened(%{path: file} = state) do
    case open(file) do
      {:ok, conn} ->
        %{state | conn: conn, status: :open}

      {:error, reason} ->
        Logger.error(unopened(file, reason))
        %{state | conn: nil, status: {:unavailable, file, reason}}
    end
  end

  defp unopened(file, {:store_too_new, _store, _floor} = refusal),
    do: "coding harnesses: Code is unavailable here. #{StoreFloor.sentence(refusal)} (#{file})"

  defp unopened(file, reason) do
    "coding harnesses: this machine's store #{file} did not open: #{inspect(reason)}; " <>
      "sign-in marks are not kept until Fermix starts again"
  end

  @impl true
  def handle_call(request, from, state) do
    case guarded(state.conn, request, fn -> serve(request, from, state) end) do
      {:error, {:store_failed, _}} = failed -> {:reply, failed, state}
      reply -> reply
    end
  end

  defp serve(:status, _from, state), do: {:reply, state.status, state}

  defp serve({:sql, :operation, [:restart_snapshot]}, _from, %{status: :absent} = state),
    do: {:reply, Restart.snapshot(nil), state}

  defp serve(
         {:sql, :operation, [{:restart, choice, revision, pid}]},
         _from,
         %{status: status} = state
       )
       when status in [:open, :absent] do
    {result, state} = Restart.decide(state, choice, revision, pid)
    {:reply, result, state}
  end

  defp serve({:sql, :operation, [:engine_stopping]}, _from, %{status: status} = state)
       when status in [:open, :absent],
       do: {:reply, {:ok, :held}, Restart.engine_stopping(state)}

  defp serve(
         {:sql, :operation, [:activate_store]},
         _from,
         %{status: :absent, drain: _} = state
       ),
       do: {:reply, {:error, :restart_pending}, state}

  defp serve({:sql, :operation, [:activate_store]}, _from, %{status: :absent} = state) do
    opened = opened(state)
    {:reply, activation(opened.status), opened}
  end

  defp serve({:sql, :operation, [:activate_store]}, _from, state),
    do: {:reply, activation(state.status), state}

  defp serve({:sql, :marks, []}, _from, %{status: :absent} = state),
    do: {:reply, {:ok, %{}}, state}

  defp serve({:sql, :delete_marks, _vendors}, _from, %{status: :absent} = state),
    do: {:reply, :ok, state}

  defp serve({:sql, _function, _args}, _from, %{status: :absent} = state),
    do: {:reply, {:error, :no_coding_agent}, state}

  defp serve(
         {:sql, _function, _args},
         _from,
         %{status: {:unavailable, _file, reason}} = state
       ),
       do: {:reply, {:error, {:store_unavailable, reason}}, state}

  defp serve({:sql, :operation, [:placement]}, _from, state) do
    # The executor's epoch belongs to the home containing device/coding.db.
    root = state.path |> Path.dirname() |> Path.dirname()

    result =
      with true <- path(root) == state.path,
           {:ok, id} <- Sql.executor_id(state.conn) do
        {:ok, %{executor_id: id, root: root}}
      else
        false -> {:error, :invalid_machine_path}
        {:error, reason} -> {:error, reason}
      end

    {:reply, result, state}
  end

  defp serve({:sql, :operation, [:recheck_fences]}, _from, state) do
    {result, checked} = Recovery.pass(state)
    {:reply, result, freed(checked)}
  end

  defp serve({:sql, :operation, [{:reaped, _, _, _, _} = op]}, _from, state) do
    {result, next} = reap(state, op)
    {:reply, result, next}
  end

  defp serve({:sql, :operation, [op]}, {pid, _}, state) do
    result =
      if Map.has_key?(state, :drain) and launching?(op),
        do: {:error, :restart_pending},
        else: execute(state.conn, stamped(op, state))

    tracked = observe(state, pid, op, result)
    {:reply, displaced(tracked, result), committed(tracked)}
  end

  defp serve({:sql, function, args}, _from, state),
    do: {:reply, apply(Sql, function, [state.conn | args]), state}

  @impl true
  def handle_cast(:recheck_fences, state) do
    case guarded(state.conn, :recheck_fences, fn -> Recovery.soon(state) end) do
      {:error, {:store_failed, _}} -> {:noreply, state}
      next -> {:noreply, next}
    end
  end

  # The manager waits for this answer, a failed one included.
  def handle_cast({:reaped, manager, ref, operation}, state)
      when is_pid(manager) and is_reference(ref) do
    case guarded(state.conn, operation, fn -> reap(state, operation) end) do
      {:error, {:store_failed, _}} = failed ->
        send(manager, {:reaped, ref, failed})
        {:noreply, state}

      {result, next} ->
        send(manager, {:reaped, ref, result})
        {:noreply, next}
    end
  end

  defp reap(%{status: :open} = state, {:reaped, holder, _, _, _} = operation) do
    result = Admission.execute(state.conn, operation)
    if result == {:ok, :freed}, do: tell_freed(state, holder)
    {result, committed(state)}
  end

  defp reap(state, _operation), do: {{:error, :store_unavailable}, state}

  # Register the monitor in the same serialized call as the receipt. Even
  # a caller killed before reading its reply is accounted for, and so is
  # one that ended normally without settling (a begin it gave up on that
  # committed after all); after its own settle the owner's exit finds the
  # turn settled and writes nothing.
  defp observe(state, pid, {:turn, {:begin, %{observe: scope}}}, {:ok, {:new, r}}) do
    ref = Process.monitor(pid)
    state = unwatch_loaded(state, {r.thread_id, r.generation})
    Map.update(state, :observers, %{ref => {scope, r}}, &Map.put(&1, ref, {scope, r}))
  end

  # A turn that leaves its session loaded is done with its copies. Its owner,
  # the process settling it, is watched on as the session's: an owner lost
  # before the worker confirms the unload leaves the session releasing, still
  # counted, for the fence check to prove gone. A run's session is never left
  # loaded (`Turn`), so there is none to watch.
  defp observe(state, pid, {:turn, {:settle, r, _, :idle}}, {:ok, _})
       when not is_map_key(r, :run_end) do
    case Enum.find(Map.get(state, :observers, %{}), fn {_, {_, seen}} ->
           seen.turn_id == r.turn_id
         end) do
      {ref, {scope, _}} ->
        :ok = Attachments.release(scope[:attached])
        kept = {r.thread_id, r.generation, pid}
        loaded = Map.put(Map.get(state, :loaded, %{}), ref, kept)
        %{Map.put(state, :loaded, loaded) | observers: Map.delete(state.observers, ref)}

      nil ->
        state
    end
  end

  defp observe(
         state,
         pid,
         {:reserve, %{action: "preset", source: :one_shot} = c},
         {:ok, {:new, id}}
       ) do
    ref = Process.monitor(pid)
    owners = Map.get(state, :presets, %{})
    Map.put(state, :presets, Map.put(owners, ref, {:finish_preset, id, c.generation}))
  end

  defp observe(%{presets: owners} = state, _, {:finish_preset, _, _} = op, {:ok, _}) do
    case Enum.find(owners, fn {_ref, entry} -> entry == op end) do
      {ref, _} ->
        Process.demonitor(ref, [:flush])
        %{state | presets: Map.delete(owners, ref)}

      nil ->
        state
    end
  end

  defp observe(state, _, _, _), do: state

  defp unwatch_loaded(%{loaded: loaded} = state, {holder, generation}) do
    case Enum.find(loaded, &match?({_, {^holder, ^generation, _}}, &1)) do
      {ref, _} ->
        Process.demonitor(ref, [:flush])
        %{state | loaded: Map.delete(loaded, ref)}

      nil ->
        state
    end
  end

  defp unwatch_loaded(state, _session), do: state

  # At the limit a begin marked the longest idle session releasing in this
  # same call (`Admission.displacing/2`); its owner is asked here, before any
  # other call, so a Send that never reads this answer still leaves the ask
  # delivered. An owner already unloading ignores it, and the Send waits on
  # the owner it is given either way.
  defp displaced(state, {:error, {:displace, holder, generation}}) do
    case Enum.find(Map.get(state, :loaded, %{}), &match?({_, {^holder, ^generation, _}}, &1)) do
      {_ref, {_, _, owner}} ->
        send(owner, {:unload, generation})
        {:error, {:displace, owner}}

      nil ->
        Logger.error(
          "coding harnesses: the kept session #{holder} had no owner to unload it; its slot stays counted until the fence check proves it gone"
        )

        {:error, :code_capacity_full}
    end
  end

  defp displaced(_state, result), do: result

  @impl true
  def handle_info(message, state) do
    case guarded(state.conn, message, fn -> notice(message, state) end) do
      {:error, {:store_failed, _}} -> {:noreply, state}
      reply -> reply
    end
  end

  defp notice({:recheck_fences, token}, state) when is_reference(token),
    do: {:noreply, state |> Recovery.due(token) |> freed()}

  defp notice({:boot_read, tag, boot}, state) when is_reference(tag),
    do: {:noreply, state |> Recovery.boot_answered(tag, boot) |> freed()}

  defp notice({:DOWN, ref, :process, _, reason}, %{reading_boot: {_tag, ref}} = state),
    do: {:noreply, Recovery.boot_lost(state, ref, reason)}

  defp notice({:DOWN, ref, :process, _, _}, %{drain: %{watch: ref}} = state),
    do: {:noreply, Map.delete(state, :drain)}

  defp notice({:DOWN, ref, :process, _, _}, %{presets: owners} = state)
       when is_map_key(owners, ref) do
    {finish, rest} = Map.pop(owners, ref)

    case Admission.execute(state.conn, finish) do
      {:ok, _} ->
        :settled

      {:error, reason} ->
        Logger.error("Could not settle interrupted coding preset: #{inspect(reason)}")
    end

    {:noreply, committed(%{state | presets: rest})}
  end

  defp notice({:DOWN, ref, :process, _, _}, %{loaded: loaded} = state)
       when is_map_key(loaded, ref) do
    {{holder, generation, _owner}, rest} = Map.pop(loaded, ref)

    case Admission.execute(state.conn, {:releasing, holder, generation}) do
      {:ok, :releasing} ->
        :releasing

      {:error, :stale_generation} ->
        :released

      {:error, reason} ->
        Logger.error("Could not mark a lost coding session releasing: #{inspect(reason)}")
    end

    {:noreply, committed(%{state | loaded: rest})}
  end

  defp notice({:DOWN, ref, :process, _, reason}, %{observers: observers} = state)
       when is_map_key(observers, ref) do
    {{scope, r}, rest} = Map.pop(observers, ref)
    :ok = Attachments.release(scope[:attached])
    :ok = abandoned(state.conn, scope, r, reason)
    {:noreply, committed(%{state | observers: rest})}
  end

  defp notice(_other, state), do: {:noreply, state}

  # An owner that ended normally closed its own run. One that did not may
  # have seen its settle fail after it committed (a call that timed out),
  # so the store closes the run and announces the recorded outcome for it.
  defp abandoned(conn, scope, r, reason) do
    case Turn.execute(conn, {:abandon, r}) do
      {:ok, {result, change}} ->
        CodingTelemetry.finish(scope.trace, result, "owner_lost")
        :ok = Activity.exchanged(scope, change[:messages] || [])
        announced(scope, r, result)

      {:error, :already_terminal} when reason != :normal ->
        recorded(conn, scope, r)

      {:error, :already_terminal} ->
        :ok

      {:error, failure} ->
        Logger.error("Could not record interrupted coding owner: #{inspect(failure)}")
    end
  end

  defp recorded(conn, scope, r) do
    case Turn.execute(conn, {:state, r}) do
      {:ok, status} when is_map_key(@outcomes, status) ->
        CodingTelemetry.finish(scope.trace, status, "owner_lost")
        announced(scope, r, status)

      other ->
        Logger.error("Could not read the outcome of a lost coding owner: #{inspect(other)}")
    end
  end

  # No owner is left to flush the journal to a home on this computer, so
  # the home is asked to pull it now, as for any outcome recorded here.
  # Both are signals, whatever the scope holds: this runs in the writer,
  # where draining the journal would call this process.
  defp announced(scope, r, status) do
    :ok = Activity.announce_status(scope, r, Map.fetch!(@outcomes, status))
    Follow.reconcile(scope.opts)
  end

  # After every commit: a deferred restart may be due, and a fence may
  # need checking or have ended.
  defp committed(state), do: state |> Restart.after_commit() |> Recovery.watch()

  # A session whose lost process is proven gone (`Admission.retire/4`, by the
  # fence check here or by the worker's own confirmation, `reap/2`) has no
  # owner left to tell the apps that its row offers a next turn again.
  defp freed(state) do
    {threads, told} = Recovery.take_freed(state)
    Enum.each(threads, &tell_freed(state, &1))
    told
  end

  # At a boot no app listens yet: each reads the rows as it connects.
  defp untold(state), do: state |> Recovery.take_freed() |> elem(1)

  defp tell_freed(state, thread) do
    case Turn.execute(state.conn, {:last, thread}) do
      {:ok, %{status: status} = last} when is_map_key(@outcomes, status) ->
        announced(Map.put(last, :opts, registry: state.registry), last, status)

      {:ok, _no_session} ->
        :untold

      {:error, reason} ->
        Logger.warning("Code could not tell the apps of a freed session: #{inspect(reason)}")
    end
  end

  defp activation(:open), do: {:ok, :open}
  defp activation({:unavailable, _file, reason}), do: {:error, {:store_unavailable, reason}}

  defp launching?({:turn, {:begin, _}}), do: true
  defp launching?({:reserve, _}), do: true
  defp launching?({:one_shot, _, {:start, _, _}}), do: true
  defp launching?(_), do: false

  defp execute(conn, {:binding, op}), do: Binding.execute(conn, op)

  defp execute(conn, {:login_due, source, now}), do: LoginStatus.due(conn, source, now)

  defp execute(conn, {:login_active, s, vendor, task, turn}),
    do: LoginStatus.active(conn, s, vendor, task, turn)

  defp execute(conn, {:config_review, op}), do: ConfigReview.execute(conn, op)
  defp execute(conn, {:catalog, op, now}), do: Catalog.execute(conn, op, now)
  defp execute(conn, {:message, op, now}), do: Messages.execute(conn, op, now)
  defp execute(conn, {:recaps, op, now}), do: Recaps.execute(conn, op, now)
  defp execute(conn, :restart_snapshot), do: Restart.snapshot(conn)
  defp execute(conn, {:turn, op}), do: Turn.execute(conn, op)
  defp execute(conn, {:journal, op}), do: Journal.execute(conn, op)
  defp execute(conn, :executor_id), do: Sql.executor_id(conn)

  defp execute(conn, {:import_ledger, plan}),
    do: Cutover.import_runs(conn, plan)

  defp execute(conn, :adopt), do: OneShot.execute(conn, :adopt)

  defp execute(conn, {:one_shot, executor, op}) when is_binary(executor) do
    case Sql.executor_id(conn) do
      {:ok, ^executor} -> OneShot.execute(conn, op)
      {:ok, _} -> {:error, :executor_changed}
      {:error, reason} -> {:error, reason}
    end
  end

  defp execute(conn, {:transfer, _, _} = op), do: OneShot.execute(conn, op)
  defp execute(conn, :fences), do: Admission.execute(conn, :fences)
  defp execute(conn, {:reserve, _} = op), do: Admission.execute(conn, op)
  defp execute(conn, {:dispatch, _, _, _, _, _} = op), do: Admission.execute(conn, op)

  defp execute(conn, {:closing, _, _} = op), do: Admission.execute(conn, op)
  defp execute(conn, {:finish_preset, _, _} = op), do: Admission.execute(conn, op)

  defp execute(_conn, _op), do: {:error, :unknown_operation}

  @impl true
  def terminate(_reason, %{conn: nil}), do: :ok

  def terminate(_reason, %{conn: conn, path: file}) do
    case Sqlite3.close(conn) do
      :ok -> :ok
      {:error, reason} -> Logger.warning("coding harnesses: closing #{file}: #{inspect(reason)}")
    end
  end

  # --- opening --------------------------------------------------------------------

  @doc """
  Opens (creating) the store at `file` with its schema, mode 0600 in a 0700
  folder. Public for tests that build a home with a store in it.
  """
  @spec open(Path.t()) :: {:ok, term()} | {:error, term()}
  def open(file) when is_binary(file) do
    dir = Path.dirname(file)

    with :ok <- File.mkdir_p(dir),
         :ok <- File.chmod(dir, 0o700),
         {:ok, copied?} <- StoreTemplate.copy(:machine_store_template, file),
         {:ok, conn} <- Sqlite3.open(file, mode: :readwrite) do
      close_unless_ready(conn, ready(conn, file, copied?))
    end
  end

  # Before anything is written, journal mode included, as `memory.db` is: a
  # store a newer engine left is refused by its floor (`StoreFloor`) as it is.
  # Migrations run with foreign keys off and check them before they commit
  # (`Sql.migrate/1`); every operation after runs with them on.
  defp ready(conn, file, copied?) do
    with :ok <- Sql.readable(conn),
         :ok <-
           Sqlite3.execute(
             conn,
             "PRAGMA journal_mode=WAL; PRAGMA busy_timeout=5000; PRAGMA foreign_keys=OFF;"
           ),
         :ok <- migrate(conn),
         :ok <- renew_copy(conn, copied?),
         :ok <- Sqlite3.execute(conn, "PRAGMA foreign_keys=ON;") do
      File.chmod(file, 0o600)
    end
  end

  # A copy (tests only, `StoreTemplate`) is another computer's store: it gets an
  # id and a key of its own, as `Schema.device/0` and `Schema.catalog/0` make them.
  defp renew_copy(_conn, false), do: :ok

  defp renew_copy(conn, true) do
    Sqlite3.execute(conn, """
    UPDATE coding_executor SET executor_id='ex_' || lower(hex(randomblob(16)));
    UPDATE coding_index SET secret=lower(hex(randomblob(32)));
    """)
  end

  defp close_unless_ready(conn, :ok), do: {:ok, conn}

  defp close_unless_ready(conn, {:error, reason}) do
    _closed = Sqlite3.close(conn)
    {:error, reason}
  end

  # Each statement is safe to run again, and the version is recorded in the
  # transaction that applies it.
  defp migrate(conn) do
    with :ok <-
           Sqlite3.execute(
             conn,
             "CREATE TABLE IF NOT EXISTS schema_migrations (version INTEGER PRIMARY KEY); BEGIN IMMEDIATE;"
           ) do
      conn |> upgrade() |> settle_migration(conn)
    end
  end

  defp upgrade(conn), do: Sql.migrate(conn)

  defp settle_migration(:ok, conn), do: Sqlite3.execute(conn, "COMMIT;")

  defp settle_migration({:error, reason}, conn) do
    _rolled_back = Sqlite3.execute(conn, "ROLLBACK;")
    {:error, reason}
  end

  defp on_own_connection(file, mode, run) do
    with {:ok, conn} <- Sqlite3.open(file, mode: mode) do
      result = with :ok <- busy_timeout(conn), :ok <- Sql.readable(conn), do: run.(conn)

      case Sqlite3.close(conn) do
        :ok -> result
        {:error, reason} -> {:error, {:store_close, reason}}
      end
    end
  end

  defp busy_timeout(conn), do: Sqlite3.execute(conn, "PRAGMA busy_timeout=5000;")

  # --- helpers --------------------------------------------------------------------

  defp boot do
    if @compiled_env == :test, do: {:ok, "test-boot"}, else: BootIdentity.read()
  end

  # A dispatched group is recorded with the boot it was started in, or none
  # when this boot could not be read (`Coding.Store.Recovery` then asks about the
  # group by its number alone, as it did before boots were recorded). A
  # catalog, a message or a recap operation runs at the store's clock.
  defp stamped({:dispatch, holder, generation, worker, pgid}, %{boot: {:ok, boot}}),
    do: {:dispatch, holder, generation, worker, pgid, boot}

  defp stamped({:dispatch, holder, generation, worker, pgid}, %{boot: {:error, _unread}}),
    do: {:dispatch, holder, generation, worker, pgid, nil}

  defp stamped({kind, op}, %{clock: clock}) when kind in [:catalog, :message, :recaps],
    do: {kind, op, clock.()}

  defp stamped(op, _state), do: op

  # The harness on and a vendor CLI found when this engine started: the same
  # detection a run's start reads (`Vendors.found/1`).
  defp agent_can_run?, do: HarnessConfig.enabled?() and Vendors.found() != []

  defp stat_shape?(nil), do: true

  defp stat_shape?(%{} = stat),
    do: Enum.all?(stat, fn {key, value} -> is_binary(key) and is_integer(value) end)

  defp stat_shape?(_other), do: false

  # One raise inside a request must not end this process, the first child of
  # `Coding.Executor.Supervisor`'s `:rest_for_one` tree, and with it every session
  # after it (AGENTS.md "Cascade roots"). The request is answered
  # `{:error, {:store_failed, kind}}` and logged once, a transaction it left
  # open is rolled back, and the process keeps the state it had before it.
  # The log names the request and where it raised, never a value it held.
  defp guarded(conn, request, serve) do
    serve.()
  catch
    kind, reason ->
      stack = __STACKTRACE__

      Logger.error(
        "coding store: #{label(request)} raised #{culprit(kind, reason, stack)}" <>
          "#{raised_at(stack)}; answered store_failed"
      )

      :ok = roll_back(conn)
      {:error, {:store_failed, kind}}
  end

  defp label({:sql, :operation, [op]}), do: label(op)
  defp label({:sql, function, _args}) when is_atom(function), do: function
  defp label({:DOWN, _ref, :process, _pid, _reason}), do: :owner_exit
  defp label(op) when is_atom(op), do: op

  defp label(op) when is_tuple(op) and tuple_size(op) > 0 and is_atom(elem(op, 0)) do
    inner = Enum.find(Tuple.to_list(op), &(is_tuple(&1) and tuple_size(&1) > 0))

    if inner && is_atom(elem(inner, 0)),
      do: "#{elem(op, 0)}.#{elem(inner, 0)}",
      else: elem(op, 0)
  end

  defp label(_request), do: :request

  defp culprit(:error, reason, stack),
    do: inspect(Exception.normalize(:error, reason, stack).__struct__)

  defp culprit(kind, _reason, _stack), do: "(#{kind})"

  defp raised_at([{module, function, arity, location} | _]) do
    arity = if is_list(arity), do: length(arity), else: arity
    file = location |> Keyword.get(:file, ~c"") |> to_string() |> Path.basename()
    " in #{Exception.format_mfa(module, function, arity)} (#{file}:#{location[:line]})"
  end

  defp raised_at(_stack), do: ""

  defp roll_back(nil), do: :ok

  # As `StoreSql.in_transaction/2` does, a failed ROLLBACK is logged.
  defp roll_back(conn) do
    case Sqlite3.transaction_status(conn) do
      {:ok, :idle} -> :ok
      {:ok, :transaction} -> rolled_back(Sqlite3.execute(conn, "ROLLBACK;"))
    end
  end

  defp rolled_back(:ok), do: :ok

  defp rolled_back({:error, reason}) do
    Logger.error("coding store: rolling back after a raise failed: #{inspect(reason)}")
    :ok
  end

  # Every call to the store process is made here: one that does not answer in
  # time, is not running, or stops during the call is answered unavailable,
  # never an exit (the moduledoc).
  defp call(request, opts) do
    server = Keyword.get(opts, :server, __MODULE__)
    GenServer.call(server, request, Keyword.get(opts, :timeout, Timeouts.repo_call()))
  catch
    :exit, {reason, {GenServer, :call, _args}} ->
      {:error, {:store_unavailable, unanswered(reason)}}
  end

  defp unanswered(:timeout), do: :timeout
  defp unanswered(:noproc), do: :not_running
  defp unanswered(reason), do: reason
end
