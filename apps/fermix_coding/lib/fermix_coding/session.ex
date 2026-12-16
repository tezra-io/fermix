defmodule FermixCoding.Session do
  @moduledoc """
  Owns one CLI process group. Output credit is per operation so a stopped
  reader cannot pin the worker's other sessions. Interactive work has no
  wall-clock or silence timer. The engine records the group before dispatch.
  """
  use GenServer, restart: :temporary
  alias FermixCoding.Wire

  @chunk 16_384
  @window 32
  @backlog 2_097_152
  @gate ~S(IFS= read -r gate && [ "$gate" = run ] || exit 125; exec "$@")

  @spec start_link({pid(), String.t(), map()}) :: GenServer.on_start()
  def start_link({owner, id, spec}) when is_pid(owner) and is_binary(id) and is_map(spec) do
    name = {:via, Registry, {FermixCoding.Registry, id}}
    GenServer.start_link(__MODULE__, {owner, id, spec}, name: name)
  end

  @impl true
  def init({bridge, id, spec}) do
    Process.flag(:trap_exit, true)

    state = %{
      bridge: bridge,
      id: id,
      port: nil,
      pgid: nil,
      pending: :queue.new(),
      bytes: 0,
      outstanding: 0,
      total: 0,
      limit: spec["max_output_bytes"],
      result: nil,
      timeout: spec["timeout_ms"],
      timer: nil,
      stopping: nil
    }

    {:ok, state, {:continue, {:prepare, spec}}}
  end

  @impl true
  def handle_continue({:prepare, spec}, state) do
    case launch(spec) do
      {:ok, port, pgid} ->
        emit(state, %{"type" => "prepared", "pgid" => pgid})
        {:noreply, %{state | port: port, pgid: pgid}}

      {:error, reason} ->
        finish(state, %{"error" => reason})
    end
  end

  defp launch(%{
         "program" => "/" <> _ = executable,
         "argv" => args,
         "cwd" => dir,
         "env" => env,
         "mode" => mode
       })
       when is_list(args) and is_binary(dir) and is_map(env) and
              mode in ["interactive", "one_shot", "probe", "account"] do
    if File.regular?(executable) and File.dir?(dir),
      do: spawn_group(executable, args, dir, env, mode),
      else: {:error, "cli_unavailable"}
  end

  defp launch(_spec), do: {:error, "invalid_launch"}

  defp spawn_group(program, args, dir, env, mode) do
    # The shell executes only this constant gate. No text, arg or path is
    # interpolated. The gate keeps even a fast command behind the group receipt.
    gate = if mode in ["interactive", "account"], do: @gate, else: @gate <> " </dev/null"
    {executable, argv} = Wire.command("/bin/sh", ["-c", gate, "coding", program | args])

    opts = [
      :binary,
      :exit_status,
      :use_stdio,
      :hide,
      cd: dir,
      args: argv,
      env: Wire.environment(env)
    ]

    opts = if mode in ["interactive", "account"], do: opts, else: [:stderr_to_stdout | opts]
    port = Port.open({:spawn_executable, executable}, opts)

    case Port.info(port, :os_pid) do
      {:os_pid, pgid} when pgid > 0 ->
        {:ok, port, pgid}

      _ ->
        close(port)
        {:error, "launch_failed"}
    end
  rescue
    e in [ArgumentError, ErlangError] -> {:error, launch_error(e)}
  end

  defp launch_error(%ErlangError{original: :enoent}), do: "cli_unavailable"
  defp launch_error(_error), do: "launch_failed"

  @impl true
  def handle_info({:control, %{"type" => "dispatch"}}, %{timer: nil} = state) do
    timer =
      if state.timeout, do: Process.send_after(self(), :timeout, state.timeout), else: :unlimited

    input(%{state | timer: timer}, "run\n")
  end

  def handle_info({:control, %{"type" => "input", "data" => encoded}}, state) do
    case Base.decode64(encoded) do
      {:ok, data} -> input(state, data)
      :error -> stop_group(state, "invalid_input")
    end
  end

  def handle_info({:control, %{"type" => "cancel"}}, state), do: stop_group(state, "cancelled")

  def handle_info({:control, %{"type" => "ack"}}, %{outstanding: n} = state) when n > 0,
    do: drain(%{state | outstanding: n - 1})

  def handle_info({port, {:data, data}}, %{port: port, stopping: nil} = state),
    do: output(state, data)

  def handle_info({port, {:exit_status, code}}, %{port: port} = state) do
    result = if state.stopping, do: %{"error" => state.stopping}, else: %{"exit" => code}
    drain(%{reap(state) | result: result})
  end

  def handle_info(:timeout, state), do: stop_group(state, "timeout")
  def handle_info(:kill, state), do: finish(state, %{"error" => state.stopping})
  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    reap(state)
    :ok
  end

  defp input(state, data) do
    if :erlang.port_command(state.port, data, [:nosuspend]),
      do: {:noreply, state},
      else: stop_group(state, "input_stalled")
  rescue
    ArgumentError -> stop_group(state, "port_closed")
  end

  defp output(state, data) do
    total = state.total + byte_size(data)

    cond do
      state.limit && total > state.limit ->
        stop_group(state, "output_limit")

      state.bytes + byte_size(data) > @backlog ->
        stop_group(%{state | bytes: state.bytes + byte_size(data)}, "subscriber_stalled")

      true ->
        queue = enqueue(state.pending, data)
        drain(%{state | pending: queue, bytes: state.bytes + byte_size(data), total: total})
    end
  end

  # The backlog bound limits this to at most 128 pieces.
  defp enqueue(queue, <<chunk::binary-size(@chunk), more::binary>>) when byte_size(more) > 0,
    do: enqueue(:queue.in(chunk, queue), more)

  defp enqueue(queue, chunk), do: :queue.in(chunk, queue)

  defp drain(%{stopping: stop, result: result} = state) when is_binary(stop) and is_map(result),
    do: finish(state, result)

  defp drain(%{bytes: 0, result: result} = state) when is_map(result), do: finish(state, result)
  defp drain(%{outstanding: n} = state) when n >= @window, do: {:noreply, state}

  defp drain(state) do
    case :queue.out(state.pending) do
      {:empty, _} ->
        {:noreply, state}

      {{:value, data}, pending} ->
        emit(state, %{"type" => "data", "data" => Base.encode64(data)})

        drain(%{
          state
          | pending: pending,
            bytes: state.bytes - byte_size(data),
            outstanding: state.outstanding + 1
        })
    end
  end

  defp stop_group(%{stopping: reason} = state, _new) when is_binary(reason), do: {:noreply, state}
  defp stop_group(%{pgid: nil} = state, reason), do: finish(state, %{"error" => reason})

  defp stop_group(state, reason) do
    signal(state.pgid, :sigterm)
    Process.send_after(self(), :kill, 500)
    {:noreply, %{state | stopping: reason, pending: :queue.new()}}
  end

  defp finish(state, result) do
    done = reap(state)

    message =
      Map.merge(result, %{"type" => "exit", "timeout_ms" => state.timeout, "bytes" => state.bytes})

    emit(state, message)
    {:stop, :normal, done}
  end

  defp emit(state, msg), do: send(state.bridge, {:out, state.id, msg})
  defp reap(%{pgid: nil} = state), do: state

  defp reap(state) do
    signal(state.pgid, :sigkill)
    close(state.port)
    if is_reference(state.timer), do: Process.cancel_timer(state.timer)
    %{state | pgid: nil, port: nil}
  end

  defp signal(pgid, sig) do
    case FermixNif.kill_pgid(pgid, sig) do
      :ok -> :ok
      {:error, :esrch} -> :ok
      {:error, reason} -> exit({:worker_cleanup, reason})
    end
  end

  defp close(port) do
    if Port.info(port), do: Port.close(port)
  rescue
    ArgumentError -> :already_closed
  end
end
