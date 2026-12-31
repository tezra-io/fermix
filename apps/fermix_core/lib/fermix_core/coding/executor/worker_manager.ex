defmodule FermixCore.Coding.Executor.WorkerManager do
  @moduledoc """
  Single owner of the execution VM and short-lived transport state. Never
  waits for a provider in a callback. Each launch monitors its caller (a
  host run or a driven task, never the subscriber's socket). The manager
  drops launch arguments immediately after dispatching the frame.

  Starting the VM takes longer than most reads it is started for, so one with
  nothing left to do waits `@idle_ms` for the next operation before it ends.
  """
  use GenServer
  require Logger

  alias FermixCoding.Wire
  alias FermixCoding.Writer
  alias FermixCore.BuildInfo
  alias FermixCore.Coding.Executor.WorkerBoot
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Harness.MachineStore
  alias FermixCore.ProcessGroup

  # Every wait on the worker has its own bound. A worker that misses one
  # is lost: each operation gets a definite answer and the process is killed.
  # `config/test.exs` gives the first more: a machine that runs the tests can take
  # longer to start a program. Set at compile time, so no setting reaches it.
  @boot_ms Application.compile_env(:fermix_core, :coding_worker_boot_ms, 15_000)
  @prepare_ms 10_000
  @cancel_ms 10_000
  @exit_ms 5_000
  # How long a CLI asked to end has to end the commands it runs and record that
  # it did, before it and every group it started are killed.
  @grace_ms 500
  @grace_check_ms 20
  # How long a store may take to acknowledge a reaped process group.
  @reap_ms 15_000
  # Client bounds on the manager itself, which never blocks in a callback.
  @call_ms 5_000
  @launch_ms @boot_ms + @prepare_ms + @call_ms
  @budget_window_ms 60_000
  # Long enough to read one session and open the next. An idle worker takes
  # memory and no processor time.
  @idle_ms 300_000
  @setup_modes Wire.setup_modes()
  @type stream :: %{host: pid(), ref: reference(), generation: String.t(), pgid: pos_integer()}
  @type server :: GenServer.server()
  @type launch :: %{request: :gen_server.request_id(), lease: map() | nil, mode: String.t()}

  @doc "Without proof that the execution group is gone, its admission must remain fenced."
  @spec unconfirmed?(term()) :: boolean()
  def unconfirmed?({:error, {:cleanup_unconfirmed, _}}), do: true
  def unconfirmed?({:error, reason}) when reason in [:worker_lost, :transport_timeout], do: true
  def unconfirmed?(_result), do: false

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @spec start(map(), server()) :: {:ok, stream()} | {:error, term()}
  def start(spec, server \\ __MODULE__) when is_map(spec) do
    launch = request(spec, server)
    launch.request |> :gen_server.receive_response(@launch_ms) |> prepared(launch)
  end

  @doc """
  Asks for a launch without waiting for it. The caller owns the operation
  and passes each message it receives to `launched/2` until one answers.
  """
  @spec request(map(), server()) :: launch()
  def request(%{mode: mode} = spec, server \\ __MODULE__) when is_binary(mode) do
    {lease, launch} = Map.pop(spec, :lease)

    %{
      request: :gen_server.send_request(server, {:launch, launch, lease}),
      lease: lease,
      mode: mode
    }
  end

  @doc "The outcome of a requested launch if `message` answers it, else `:no_reply`."
  @spec launched(term(), launch()) :: {:ok, stream()} | {:error, term()} | :no_reply
  def launched(message, %{request: request} = launch) do
    case :gen_server.check_response(message, request) do
      :no_reply -> :no_reply
      response -> prepared(response, launch)
    end
  end

  defp prepared({:reply, {:prepared, stream, pgid}}, launch), do: authorize(stream, pgid, launch)
  defp prepared({:reply, {:error, _} = error}, _launch), do: error
  defp prepared({:error, {_reason, _server}}, _launch), do: {:error, :worker_unavailable}
  defp prepared(:timeout, _launch), do: {:error, :transport_timeout}

  # This call happens in the operation owner. The manager continues routing
  # other sessions while the machine transaction records the process group.
  defp authorize(stream, pgid, launch) do
    with :ok <- record_group(launch.lease || launch.mode, stream.generation, pgid),
         :ok <- call(stream.host, {:dispatch, stream.ref}) do
      {:ok, stream}
    else
      {:error, reason} -> abort_prepared(stream, reason)
    end
  end

  defp abort_prepared(stream, reason) do
    case cancel(stream) do
      :ok -> {:error, reason}
      {:error, :stale_operation} -> {:error, reason}
      {:error, other} -> {:error, {:abort_launch, reason, other}}
    end
  end

  defp record_group(mode, _, _) when mode in @setup_modes, do: :ok

  defp record_group(%{holder: id, generation: token, store: store}, worker, group) do
    with {:ok, :dispatching} <-
           MachineStore.operation({:dispatch, id, token, worker, group}, server: store),
         do: :ok
  end

  defp record_group(_lease, _, _), do: {:error, :missing_reservation}

  @spec status(server()) :: map() | {:error, atom()}
  def status(server \\ __MODULE__), do: call(server, :status)

  @doc """
  The processes Fermix has open in a harness's sessions for itself: a turn's, a
  kept session's, and those of what it asks on the side, such as a rename or a
  recap. Each CLI leads its own group, so the group's number is its process's. A
  chat's or a job's run is not among them: it is at work in its session, as
  another app would be.
  """
  @spec own(server()) :: {:ok, [pos_integer()]} | {:error, atom()}
  def own(server \\ __MODULE__), do: call(server, :own)

  @spec input(stream(), binary()) :: :ok | {:error, term()}
  def input(%{host: host, ref: ref}, data) when is_binary(data) and is_reference(ref),
    do: call(host, {:input, ref, data})

  @spec cancel(stream()) :: :ok | {:error, term()}
  def cancel(%{host: host, ref: ref}) when is_reference(ref), do: call(host, {:cancel, ref})

  @spec ack(stream()) :: :ok
  def ack(%{host: host, ref: ref}) when is_reference(ref),
    do: GenServer.cast(host, {:ack, ref, 1})

  defp call(server, message) do
    GenServer.call(server, message, @call_ms)
  catch
    :exit, {:timeout, {GenServer, :call, _}} -> {:error, :transport_timeout}
    :exit, {_reason, {GenServer, :call, _}} -> {:error, :worker_unavailable}
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    # A formatted failure must never include a prompt or the child environment.
    Process.flag(:sensitive, true)

    {:ok,
     %{
       port: nil,
       writer: nil,
       queued: 0,
       stage: :stopped,
       generation: nil,
       pid: nil,
       apps: [],
       budget: Keyword.get(opts, :restart_budget, 3),
       budget_max: Keyword.get(opts, :restart_budget, 3),
       budget_timer: nil,
       timer: nil,
       idle: nil,
       build: Keyword.get(opts, :expected_build, BuildInfo.identity().build_id),
       operations: %{},
       refs: %{},
       exiting: %{}
     }}
  end

  # A launch and an input carry a prompt, a CLI's environment or a session's
  # key, which a crash report would print with the message and the state.
  @impl true
  def format_status(status) when is_map(status),
    do: status |> Map.replace_lazy(:state, &printable/1) |> Map.replace(:message, :private)

  defp printable(state) do
    state
    |> Map.take([:stage, :generation, :pid, :budget])
    |> Map.put(:operations, Map.keys(state.operations))
  end

  @impl true
  def handle_call(:status, _from, state) do
    reply = %{
      status: state.stage,
      active: map_size(state.operations),
      generation: state.generation,
      pid: state.pid,
      applications: state.apps
    }

    {:reply, reply, state}
  end

  def handle_call(:own, _from, state) do
    held = for {_id, %{pgid: pid, own: true}} <- state.operations, pid, do: pid
    {:reply, {:ok, held ++ Map.values(state.exiting)}, state}
  end

  def handle_call({:launch, _spec, _lease}, _from, %{stage: :suspended} = state),
    do: {:reply, {:error, :worker_unavailable}, state}

  def handle_call({:launch, spec, lease}, from, state) do
    with :ok <- valid_launch(spec),
         :ok <- unique(state, spec.id),
         {:ok, booted} <- ensure_worker(state) do
      {:noreply, track(booted, spec, lease, from)}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:dispatch, ref}, from, state),
    do: control(state, from, ref, %{"type" => "dispatch"})

  def handle_call({:input, ref, data}, from, state),
    do: control(state, from, ref, %{"type" => "input", "data" => Base.encode64(data)})

  def handle_call({:cancel, ref}, from, state),
    do: control(state, from, ref, %{"type" => "cancel"})

  @impl true
  def handle_cast({:ack, ref, 1}, state) do
    id = state.refs[ref]

    case state.operations[id] do
      %{outstanding: n} when n > 0 ->
        next = put_in(state.operations[id].outstanding, n - 1)
        {:noreply, enqueue_control(next, id, "ack")}

      _ ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:written, writer, n}, %{writer: writer} = state)
      when is_pid(writer) and is_integer(n) and n > 0 and n <= state.queued,
      do: {:noreply, %{state | queued: state.queued - n}}

  def handle_info({:EXIT, pid, _}, %{writer: pid} = state) when is_pid(pid),
    do: {:noreply, lost(state, :worker_lost)}

  def handle_info({:renew_budget, token}, %{budget_timer: {timer, token}} = state) do
    Process.cancel_timer(timer)
    stage = if state.stage == :suspended, do: :stopped, else: state.stage
    {:noreply, %{state | budget: state.budget_max, budget_timer: nil, stage: stage}}
  end

  def handle_info({port, {:data, data}}, %{port: port} = state) when is_port(port) do
    case Wire.decode(data) do
      {:ok, message} -> {:noreply, incoming(state, message)}
      {:error, _reason} -> {:noreply, lost(state, :worker_lost)}
    end
  end

  def handle_info({port, {:exit_status, _}}, %{port: port} = state),
    do: {:noreply, lost(state, :worker_lost)}

  def handle_info({:EXIT, port, _}, %{port: port} = state),
    do: {:noreply, lost(state, :worker_lost)}

  def handle_info({:boot_deadline, port}, %{port: port, stage: :booting} = state),
    do: {:noreply, lost(state, :worker_unavailable)}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.fetch(state.refs, ref) do
      {:ok, id} -> {:noreply, owner_lost(state, id)}
      :error -> {:noreply, state}
    end
  end

  def handle_info({:reaped, ref, ack}, state), do: {:noreply, after_exit(state, ref, ack)}

  def handle_info({:deadline, id, token}, state) do
    case state.operations[id] do
      %{deadline: {_timer, ^token}} -> {:noreply, lost(state, :transport_timeout)}
      _ -> {:noreply, state}
    end
  end

  def handle_info({:idle, token}, %{idle: {_timer, token}} = state),
    do: {:noreply, shutdown(state)}

  def handle_info({:group_exit, token}, state) do
    {group, exiting} = Map.pop(state.exiting, token)
    if group, do: ProcessGroup.kill_tree(group)
    {:noreply, %{state | exiting: exiting}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # No timer runs after this, so what was asked to end is waited for here and
  # then killed, the worker with it: nothing is left to read its end of input.
  @impl true
  def terminate(_reason, state) do
    groups = running(state.operations)
    Enum.each(groups, &ProcessGroup.signal(&1, :sigterm))
    ending = groups ++ Map.values(state.exiting)
    await_gone(ending, div(@grace_ms, @grace_check_ms))
    if is_port(state.port), do: kill_worker(state.port)
    Enum.each(ending, &ProcessGroup.kill_tree/1)
    shutdown(state)
    :ok
  end

  defp await_gone(_groups, 0), do: :ok

  defp await_gone(groups, checks) do
    case Enum.reject(groups, &(FermixNif.check_pgid(&1) == {:error, :esrch})) do
      [] ->
        :ok

      left ->
        Process.sleep(@grace_check_ms)
        await_gone(left, checks - 1)
    end
  end

  defp valid_launch(
         %{
           id: id,
           vendor: v,
           mode: mode,
           source: source,
           program: "/" <> _,
           argv: args,
           env: env,
           cwd: "/" <> _
         } = spec
       )
       when is_binary(id) and byte_size(id) in 1..128 and is_list(args) and is_map(env) do
    if Harnesses.member?(v),
      do: validate_scope(mode, source, spec),
      else: {:error, :invalid_launch}
  end

  defp valid_launch(_spec), do: {:error, :invalid_launch}

  defp validate_scope("interactive", "code", spec), do: interactive(spec)

  defp validate_scope("one_shot", origin, _) when origin in ["chat", "job", "preset", "cloud"],
    do: :ok

  defp validate_scope(mode, "setup", _) when mode in @setup_modes, do: :ok
  defp validate_scope(_, _, _), do: {:error, :invalid_execution_scope}

  defp interactive(%{task_id: task, turn_id: turn} = spec)
       when is_binary(task) and is_binary(turn) do
    if Map.has_key?(spec, :timeout_ms), do: {:error, :interactive_timeout}, else: :ok
  end

  defp interactive(_), do: {:error, :invalid_execution_scope}

  defp unique(state, id) do
    if Map.has_key?(state.operations, id), do: {:error, :duplicate_operation}, else: :ok
  end

  defp ensure_worker(%{port: nil} = state) do
    with {:ok, port} <- WorkerBoot.open() do
      case Writer.start_link(port) do
        {:ok, writer} ->
          timer = Process.send_after(self(), {:boot_deadline, port}, @boot_ms)
          {:ok, %{state | port: port, writer: writer, stage: :booting, timer: timer}}

        {:error, reason} ->
          Port.close(port)
          {:error, {:writer_failed, reason}}
      end
    end
  end

  defp ensure_worker(state), do: {:ok, state}

  defp track(state, spec, lease, {owner, _} = from) do
    ref = Process.monitor(owner)

    entry = %{
      ref: ref,
      owner: owner,
      from: from,
      pgid: nil,
      own: spec.mode != "one_shot",
      spec: spec,
      lease: lease,
      pending_exit: nil,
      deadline: nil,
      limit: spec[:timeout_ms],
      cancelled: false,
      outstanding: 0
    }

    state = %{
      used(state)
      | operations: Map.put(state.operations, spec.id, entry),
        refs: Map.put(state.refs, ref, spec.id)
    }

    if state.stage == :ready, do: dispatch(state, spec.id), else: state
  end

  defp dispatch(state, id) do
    op = state.operations[id]

    case transmit(state, id, %{"type" => "start", "spec" => op.spec}) do
      {:ok, next} -> next |> put_in([:operations, id, :spec], nil) |> arm(id, @prepare_ms)
      {:error, reason} -> complete(state, id, {:error, reason})
    end
  end

  # One deadline per operation, for the phase it is in now. It ends in loss.
  defp arm(state, id, ms) do
    case state.operations[id] do
      nil ->
        state

      op ->
        state = disarm(state, id)
        token = make_ref()
        timer = Process.send_after(self(), {:deadline, id, token}, ms)
        put_in(state.operations[id], %{op | deadline: {timer, token}})
    end
  end

  defp disarm(state, id) do
    case state.operations[id] do
      %{deadline: {timer, _token}} = op ->
        Process.cancel_timer(timer)
        put_in(state.operations[id], %{op | deadline: nil})

      _ ->
        state
    end
  end

  defp control(state, {owner, _}, ref, msg) do
    id = Map.get(state.refs, ref)

    case state.operations[id] do
      %{owner: ^owner, from: nil} when msg == %{"type" => "cancel"} ->
        {:reply, :ok, cancel_once(state, id)}

      %{owner: ^owner, from: nil, cancelled: false} ->
        case transmit(state, id, msg) do
          {:ok, next} -> {:reply, :ok, dispatched(next, id, msg)}
          {:error, _} = error -> {:reply, error, state}
        end

      _ ->
        {:reply, {:error, :stale_operation}, state}
    end
  end

  # The worker bounds a one-shot command. The engine waits one cancel's
  # bound beyond that for its exit.
  defp dispatched(state, id, %{"type" => "dispatch"}) do
    case state.operations[id] do
      %{limit: ms} when is_integer(ms) -> arm(state, id, ms + @cancel_ms)
      _ -> state
    end
  end

  defp dispatched(state, _id, _msg), do: state

  defp incoming(%{stage: :booting} = state, msg) do
    case WorkerBoot.verify(msg, state.build) do
      :ok ->
        Process.cancel_timer(state.timer)

        ready = %{
          state
          | generation: msg["generation"],
            pid: msg["pid"],
            stage: :ready,
            apps: msg["applications"],
            timer: nil
        }

        waiting = for {id, %{spec: spec}} <- state.operations, is_map(spec), do: id
        Enum.reduce(waiting, ready, &dispatch(&2, &1))

      {:error, reason} ->
        lost(state, reason)
    end
  end

  defp incoming(%{generation: gen} = state, %{"generation" => gen, "id" => id} = msg) do
    case Map.fetch(state.operations, id) do
      {:ok, op} -> event(state, id, op, msg)
      :error -> lost(state, :worker_lost)
    end
  end

  defp incoming(state, _msg), do: lost(state, :worker_lost)

  defp event(state, id, %{pgid: nil} = op, %{"type" => "prepared", "pgid" => pgid})
       when is_integer(pgid) and pgid > 1 do
    stream = %{host: self(), ref: op.ref, generation: state.generation, pgid: pgid}
    GenServer.reply(op.from, {:prepared, stream, pgid})
    state |> put_in([:operations, id], %{op | pgid: pgid, from: nil}) |> disarm(id)
  end

  defp event(state, id, %{from: nil} = op, %{"type" => "data", "data" => encoded})
       when is_binary(encoded) do
    case Base.decode64(encoded) do
      {:ok, bytes} ->
        send(op.owner, {:command_host_data, op.ref, bytes})
        put_in(state.operations[id].outstanding, op.outstanding + 1)

      :error ->
        lost(state, :worker_lost)
    end
  end

  defp event(state, id, op, %{"type" => "exit"} = msg) do
    case Wire.exit_result(msg) do
      {:error, {:cleanup_unconfirmed, _}} = uncertain -> complete(state, id, uncertain)
      result -> record_exit(state, id, op, result)
    end
  end

  defp event(state, _id, _op, _msg), do: lost(state, :worker_lost)

  defp record_exit(
         state,
         id,
         %{lease: %{holder: holder, generation: token, store: store}, pgid: pgid, ref: ref},
         result
       )
       when is_integer(pgid) do
    operation = {:reaped, holder, token, state.generation, pgid}
    GenServer.cast(store, {:reaped, self(), ref, operation})
    timer = Process.send_after(self(), {:reaped, ref, {:error, :missing_ack}}, @reap_ms)
    state |> disarm(id) |> put_in([:operations, id, :pending_exit], {timer, result})
  end

  defp record_exit(state, id, _op, result), do: complete(state, id, result)

  defp after_exit(state, ref, ack) do
    id = state.refs[ref]

    case state.operations[id] do
      %{pending_exit: {timer, result}} ->
        Process.cancel_timer(timer)
        complete(state, id, acknowledged(ack, result))

      _ ->
        state
    end
  end

  defp acknowledged({:ok, _}, result), do: result
  defp acknowledged({:error, reason}, _), do: {:error, {:cleanup_unconfirmed, reason}}

  defp complete(state, id, result) do
    {op, rest} = Map.pop(disarm(state, id).operations, id)
    Process.demonitor(op.ref, [:flush])
    state = %{state | operations: rest, refs: Map.delete(state.refs, op.ref)}
    deliver(op, result)
    if rest == %{}, do: idle(state), else: state
  end

  # A worker with nothing left to do waits here; the next operation ends the wait.
  defp idle(%{port: nil} = state), do: state

  defp idle(state) do
    token = make_ref()
    %{state | idle: {Process.send_after(self(), {:idle, token}, @idle_ms), token}}
  end

  defp used(%{idle: nil} = state), do: state

  defp used(%{idle: {timer, _token}} = state) do
    Process.cancel_timer(timer)
    %{state | idle: nil}
  end

  defp deliver(%{from: nil} = op, result),
    do: send(op.owner, {:command_host_exit, op.ref, result})

  defp deliver(op, result), do: GenServer.reply(op.from, result)

  defp owner_lost(state, id) do
    cond do
      reported?({id, state.operations[id]}) -> state
      state.stage == :booting -> complete(state, id, {:error, :cancelled})
      true -> cancel_once(state, id)
    end
  end

  defp reported?({_id, op}), do: match?(%{pending_exit: {_, _}}, op)

  defp cancel_once(state, id) do
    if state.operations[id].cancelled do
      state
    else
      state
      |> put_in([:operations, id, :cancelled], true)
      |> enqueue_control(id, "cancel")
      |> arm(id, @cancel_ms)
    end
  end

  # Only one cancel per operation and one credit per delivered chunk. These
  # bounded control frames must still drain a saturated data window.
  defp enqueue_control(state, id, type) do
    case transmit(state, id, %{"type" => type}) do
      {:ok, next} -> next
      {:error, reason} -> lost(state, reason)
    end
  end

  defp transmit(state, id, msg) do
    frame = Map.merge(msg, %{"generation" => state.generation, "id" => id})

    with {:ok, bytes} <- Wire.encode(frame) do
      total = state.queued + byte_size(bytes)

      if msg["type"] in ["start", "input"] and total > 2 * Wire.max_frame() do
        {:error, :backpressure}
      else
        GenServer.cast(state.writer, {:write, self(), bytes})
        {:ok, %{state | queued: total}}
      end
    end
  end

  # An operation whose exit the worker already reported keeps waiting for
  # its store's reap acknowledgement: the worker has no part in that.
  defp lost(state, reason) do
    {reported, interrupted} = Map.split_with(state.operations, &reported?/1)

    for {_id, op} <- interrupted do
      Process.demonitor(op.ref, [:flush])
      if op.deadline, do: Process.cancel_timer(elem(op.deadline, 0))
      deliver(op, {:error, reason})
    end

    groups = running(interrupted)
    Enum.each(groups, &ProcessGroup.signal(&1, :sigterm))
    exiting = Enum.reduce(groups, state.exiting, &expire(&2, &1, @grace_ms))

    # No worker is left to report these groups reaped: each store checks
    # the fences they leave at its first wait.
    stores = for {_id, %{lease: %{store: store}}} <- interrupted, uniq: true, do: store
    Enum.each(stores, &MachineStore.recheck/1)

    refs = Map.filter(state.refs, fn {_ref, id} -> is_map_key(reported, id) end)
    stopped = shutdown(%{state | operations: reported, refs: refs, exiting: exiting})
    budget = state.budget - 1
    timer = state.budget_timer || renew_budget()
    stage = if budget <= 0, do: :suspended, else: :stopped

    Logger.warning(
      "Coding worker #{stage}: #{inspect(reason)}; #{map_size(interrupted)} operations interrupted"
    )

    %{stopped | stage: stage, budget: budget, budget_timer: timer}
  end

  defp renew_budget do
    token = make_ref()
    {Process.send_after(self(), {:renew_budget, token}, @budget_window_ms), token}
  end

  defp shutdown(state) do
    state = used(state)
    if state.timer, do: Process.cancel_timer(state.timer)
    if is_pid(state.writer), do: Process.exit(state.writer, :shutdown)
    exiting = close_worker(state.port, state.exiting)

    %{
      state
      | port: nil,
        exiting: exiting,
        writer: nil,
        queued: 0,
        stage: :stopped,
        generation: nil,
        pid: nil,
        timer: nil,
        apps: []
    }
  end

  # The worker ends when it reads the end of its input. One that has not
  # within the bound is killed: a stopped or wedged VM reads nothing.
  defp close_worker(port, exiting) when is_port(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} ->
        Port.close(port)
        expire(exiting, pid, @exit_ms)

      nil ->
        exiting
    end
  end

  defp close_worker(_port, exiting), do: exiting

  # `group` is killed `ms` from now, whatever it was asked before.
  defp expire(exiting, group, ms) do
    token = make_ref()
    Process.send_after(self(), {:group_exit, token}, ms)
    Map.put(exiting, token, group)
  end

  defp kill_worker(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} -> ProcessGroup.signal(pid, :sigkill)
      nil -> :ok
    end
  end

  # The groups of the operations whose exit no worker has reported.
  defp running(operations),
    do: for({_id, %{pgid: group, pending_exit: nil}} <- operations, group, do: group)
end
