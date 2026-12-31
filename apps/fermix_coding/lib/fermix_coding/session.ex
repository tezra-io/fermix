defmodule FermixCoding.Session do
  @moduledoc """
  Owns one CLI process group. Output credit is per operation so a stopped
  reader cannot pin the worker's other sessions. Interactive work has no
  wall-clock or silence timer. The engine records the group before dispatch.
  A CLI runs each command in a process group of its own and is asked to end
  before it is killed, so it can end the command and record that it did. One
  killed takes with it every group it started (`FermixNif.kill_tree/1`).
  """
  use GenServer, restart: :temporary
  alias FermixCoding.Driver
  alias FermixCoding.Stream, as: NativeStream
  alias FermixCoding.Wire

  @chunk 16_384
  @window 32
  # What a CLI may write ahead of its reader, where its launch names no `max_backlog_bytes`.
  @backlog 2_097_152
  @gate ~S(IFS= read -r gate && [ "$gate" = run ] || exit 125; exec "$@")
  # An interactive CLI's stderr goes to a private file named by the first
  # argument, so a CLI that fails says why.
  @kept_gate ~S(f=$1; shift; IFS= read -r gate && [ "$gate" = run ] || exit 125; exec "$@" 2>>"$f")
  @stderr_tail 4_096
  @stderr_cap 1_048_576
  @stderr_check_ms 10_000
  # A session that ends before its CLI gives it half a second to end when
  # asked, as a stop does, well inside the supervisor's own limit.
  @asked_check_ms 20
  @asked_checks 25
  @modes Wire.modes()

  @spec start_link({pid(), String.t(), map()}) :: GenServer.on_start()
  def start_link({owner, id, spec}) when is_pid(owner) and is_binary(id) and is_map(spec) do
    name = {:via, Registry, {FermixCoding.Registry, id}}
    GenServer.start_link(__MODULE__, {owner, id, spec}, name: name)
  end

  @impl true
  def init({bridge, id, spec}) do
    Process.flag(:trap_exit, true)
    Process.flag(:sensitive, true)

    state = %{
      bridge: bridge,
      id: id,
      port: nil,
      pgid: nil,
      driver: nil,
      pending: :queue.new(),
      bytes: 0,
      outstanding: 0,
      total: 0,
      limit: spec["max_output_bytes"],
      backlog: spec["max_backlog_bytes"] || @backlog,
      result: nil,
      timeout: spec["timeout_ms"],
      timer: nil,
      stopping: nil,
      ask: &FermixNif.kill_pgid(&1, :sigterm),
      kill: &FermixNif.kill_tree/1,
      probe: &FermixNif.check_pgid/1,
      check: nil,
      checks_left: 3,
      stderr: nil,
      stderr_error: nil
    }

    {:ok, state, {:continue, {:prepare, spec}}}
  end

  @impl true
  def handle_continue({:prepare, spec}, state) do
    with {:ok, driver} <- NativeStream.new(spec),
         {:ok, port, pgid, stderr} <- launch(spec) do
      if stderr, do: Process.send_after(self(), :trim_stderr, @stderr_check_ms)
      emit(state, %{"type" => "prepared", "pgid" => pgid})
      {:noreply, %{state | driver: driver, port: port, pgid: pgid, stderr: stderr}}
    else
      {:error, reason} -> finish(state, %{"error" => reason})
    end
  end

  defp launch(
         %{
           "program" => "/" <> _ = executable,
           "argv" => args,
           "cwd" => dir,
           "env" => env,
           "mode" => mode
         } = spec
       )
       when is_list(args) and is_binary(dir) and is_map(env) and
              mode in @modes do
    if File.regular?(executable) and File.dir?(dir),
      do: spawn_group(executable, args, dir, env, mode, spec["launch"]["runs"]),
      else: {:error, "cli_unavailable"}
  end

  defp launch(_spec), do: {:error, "invalid_launch"}

  # The shell executes only a constant gate. No text, arg or path is
  # interpolated. The gate keeps even a fast command behind the group receipt.
  # Providers can print account names and machine paths to stderr. The end of an
  # interactive CLI's goes to the engine with its exit, and the engine hides what must
  # not be shown (`Wire.last_words/2`). A probe's and an account read's are dropped.
  defp spawn_group(program, args, dir, env, "interactive" = mode, runs) do
    with {:ok, path} <- stderr_file() do
      case open_shell(["-c", kept(runs), "coding", path, program | args], dir, env, mode) do
        {:ok, port, pgid} -> {:ok, port, pgid, path}
        {:error, reason} -> discard(path, reason)
      end
    end
  end

  defp spawn_group(program, args, dir, env, mode, _runs) do
    gate =
      case mode do
        "one_shot" -> @gate <> " </dev/null"
        "probe" -> @gate <> " </dev/null 2>/dev/null"
        "account" -> @gate <> " 2>/dev/null"
      end

    with {:ok, port, pgid} <- open_shell(["-c", gate, "coding", program | args], dir, env, mode),
         do: {:ok, port, pgid, nil}
  end

  # A program that runs its one turn and ends is told nothing more, and one that finds
  # its input open can wait for the rest of its message there.
  defp kept("once"), do: @kept_gate <> " </dev/null"
  defp kept(_on), do: @kept_gate

  defp open_shell(argv, dir, env, mode) do
    case Wire.command("/bin/sh", argv) do
      {:ok, executable, argv} -> open_group(executable, argv, dir, env, mode)
      {:error, :unsupported_platform} -> {:error, "unsupported_platform"}
    end
  end

  # A file only this account reads, created new so no other file is reused.
  defp stderr_file do
    case System.tmp_dir() do
      nil -> {:error, "launch_failed"}
      dir -> create(Path.join(dir, "fermix-coding-" <> Driver.token()))
    end
  end

  defp create(path) do
    with {:ok, fd} <- :file.open(path, [:write, :exclusive, :raw]),
         :ok <- :file.close(fd),
         :ok <- :file.change_mode(path, 0o600) do
      {:ok, path}
    else
      {:error, _posix} -> discard(path, "launch_failed")
    end
  end

  # A launch that fails takes its file with it; one it cannot remove is a
  # failed launch whatever the first reason was.
  defp discard(path, reason) do
    case remove(path) do
      :ok -> {:error, reason}
      {:error, _posix} -> {:error, "launch_failed"}
    end
  end

  defp remove(nil), do: :ok

  defp remove(path) do
    case :file.delete(path, [:raw]) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, posix} -> {:error, posix}
    end
  end

  defp open_group(executable, argv, dir, env, mode) do
    opts = [
      :binary,
      :exit_status,
      :use_stdio,
      :hide,
      cd: dir,
      args: argv,
      env: Wire.environment(env)
    ]

    opts = if mode == "one_shot", do: [:stderr_to_stdout | opts], else: opts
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
      {:ok, data} -> control(state, data)
      :error -> stop_group(state, "invalid_input")
    end
  end

  # The engine still takes that the agent had read a steer, which it would
  # otherwise give back or send again.
  def handle_info({:control, %{"type" => "cancel"}}, state),
    do: stop_group(told(state), "cancelled")

  def handle_info({:control, %{"type" => "ack"}}, %{outstanding: n} = state) when n > 0,
    do: drain(%{state | outstanding: n - 1})

  def handle_info({port, {:data, data}}, %{port: port, stopping: nil} = state),
    do: received(state, data)

  def handle_info({port, {:exit_status, code}}, %{port: port} = state) do
    result = if state.stopping, do: %{"error" => state.stopping}, else: %{"exit" => code}
    sweep(told(state), result)
  end

  # A CLI that closed its input and runs on: the port goes with the write it
  # refused, and no exit status follows. An exit status already swept the port.
  # What it said before that is still handed over.
  def handle_info({:EXIT, port, _reason}, %{port: port} = state) when is_port(port) do
    said = told(state)
    {:noreply, asked} = stop_group(said, "port_closed")
    {:noreply, %{asked | pending: said.pending}}
  end

  def handle_info({:confirm_exit, ref}, %{check: ref} = state) when is_reference(ref) do
    case state.probe.(state.pgid) do
      {:error, :esrch} -> drained(state)
      _still_present_or_denied -> verify_exit(state)
    end
  end

  def handle_info({:driver_after, control}, %{stopping: nil, driver: driver} = state)
      when is_map(driver),
      do: forward(state, NativeStream.expired(driver, control))

  def handle_info(:trim_stderr, %{stderr: path, stderr_error: nil, port: port} = state)
      when is_binary(path) and is_port(port) do
    case trim(path) do
      :ok ->
        Process.send_after(self(), :trim_stderr, @stderr_check_ms)
        {:noreply, state}

      {:error, reason} ->
        {:noreply, %{state | stderr_error: reason}}
    end
  end

  def handle_info(:timeout, state), do: stop_group(state, "timeout")
  def handle_info(:kill, %{check: nil} = state), do: sweep(state, %{"error" => state.stopping})
  def handle_info(_other, state), do: {:noreply, state}

  # The group ends before its input is closed: closing can wait on a flush
  # the CLI never reads, and a supervisor kill would skip the signals.
  @impl true
  def terminate(_reason, state) do
    if state.pgid && is_nil(state.check) do
      result = end_group(state)
      close(state.port)

      case result do
        :ok -> :ok
        {:error, :esrch} -> :gone
        {:error, reason} -> exit({:worker_cleanup, reason})
      end
    end

    case remove(state.stderr) do
      :ok -> :ok
      {:error, posix} -> exit({:worker_cleanup, {:stderr, posix}})
    end
  end

  # A CLI no stop has asked yet to end is asked here, and killed when it stays.
  defp end_group(%{stopping: nil} = state) do
    case state.ask.(state.pgid) do
      :ok -> if gone?(state, @asked_checks), do: {:error, :esrch}, else: kill(state)
      {:error, _reason} -> kill(state)
    end
  end

  defp end_group(state), do: kill(state)

  defp kill(state), do: state.kill.(state.pgid)

  defp gone?(_state, 0), do: false

  defp gone?(state, left) do
    case state.probe.(state.pgid) do
      {:error, :esrch} ->
        true

      _present_or_denied ->
        Process.sleep(@asked_check_ms)
        gone?(state, left - 1)
    end
  end

  defp control(%{driver: nil} = s, data), do: input(s, data)
  defp control(s, data), do: forward(s, NativeStream.control(s.driver, data))

  # What the driver still had to say of the turn goes out before the exit, and
  # before the engine's own cancel. One asked to stop already has said it, or
  # the engine waits for no more.
  defp told(%{driver: driver, stopping: nil} = s) when is_map(driver) do
    {:noreply, said} = forward(s, NativeStream.exited(driver))
    said
  end

  defp told(s), do: s

  defp received(%{driver: nil} = s, data), do: output(s, data)
  defp received(s, data), do: forward(s, NativeStream.output(s.driver, data))

  # Frames that follow one another go to the CLI in one write. In two, a CLI
  # that ends after it read the first refuses the second, and the port goes
  # with what it said still unread.
  defp forward(s, {:ok, driver, actions}) do
    actions
    |> Enum.chunk_by(&match?({:write, _}, &1))
    |> Enum.flat_map(&one_write/1)
    |> Enum.reduce_while({:noreply, %{s | driver: driver}}, &apply_action/2)
  end

  # Only a frame or control the driver cannot take reaches here, and it
  # ends the turn. A control the provider no longer takes is an event. A
  # refused frame names the check it failed, for the engine's log, and a line
  # of the program's that is no frame goes with the turn's end.
  defp forward(s, {:error, {:unreadable, said}}), do: output(s, line(Wire.unreadable(said)))

  defp forward(s, {:error, {code, detail}}) when is_atom(code) and is_binary(detail),
    do: output(s, line(Wire.failure(code, nil, detail)))

  defp forward(s, {:error, reason}), do: output(s, line(Wire.failure(reason)))

  defp one_write([{:write, _} | _] = writes),
    do: [{:write, Enum.map_join(writes, fn {:write, packet} -> line(packet) end)}]

  defp one_write(others), do: others

  defp line(packet), do: Jason.encode!(packet) <> "\n"

  defp apply_action({:after, ms, control}, {:noreply, _state} = acc) do
    Process.send_after(self(), {:driver_after, control}, ms)
    {:cont, acc}
  end

  defp apply_action({kind, said}, {:noreply, state}) do
    result =
      case kind do
        :write -> input(state, said)
        :event -> output(state, line(said))
      end

    case result do
      {:noreply, %{stopping: nil}} -> {:cont, result}
      _ -> {:halt, result}
    end
  end

  # A closed port has said so in the mailbox, as an exit status or the port's
  # own exit, behind all the CLI said before it: the session ends there, never
  # here, where the reason the CLI gave would be lost.
  defp input(state, data) do
    if :erlang.port_command(state.port, data, [:nosuspend]),
      do: {:noreply, state},
      else: stop_group(state, "input_stalled")
  rescue
    ArgumentError -> {:noreply, state}
  end

  defp output(state, data) do
    total = state.total + byte_size(data)

    cond do
      state.limit && total > state.limit ->
        stop_group(state, "output_limit")

      state.bytes + byte_size(data) > state.backlog ->
        stop_group(%{state | bytes: state.bytes + byte_size(data)}, "subscriber_stalled")

      true ->
        queue = enqueue(state.pending, data)
        drain(%{state | pending: queue, bytes: state.bytes + byte_size(data), total: total})
    end
  end

  # The backlog bound limits this to 128 pieces for each 2 MB of it.
  defp enqueue(queue, <<chunk::binary-size(@chunk), more::binary>>) when byte_size(more) > 0,
    do: enqueue(:queue.in(chunk, queue), more)

  defp enqueue(queue, chunk), do: :queue.in(chunk, queue)

  defp drain(%{check: ref} = state) when is_reference(ref), do: {:noreply, state}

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

  defp stop_group(%{check: ref} = state, _) when is_reference(ref), do: {:noreply, state}
  defp stop_group(%{stopping: reason} = state, _new) when is_binary(reason), do: {:noreply, state}
  defp stop_group(%{pgid: nil} = state, reason), do: finish(state, %{"error" => reason})

  defp stop_group(state, reason) do
    # A failed graceful stop still requires the same final sweep.
    case state.ask.(state.pgid) do
      :ok -> Process.send_after(self(), :kill, 500)
      {:error, _reason} -> send(self(), :kill)
    end

    {:noreply, %{state | stopping: reason, pending: :queue.new()}}
  end

  defp finish(state, result) do
    message =
      result
      |> Map.merge(%{"timeout_ms" => state.timeout, "bytes" => state.bytes})
      |> Map.merge(last_words(state))
      |> Wire.exit_frame()

    emit(state, message)
    {:stop, :normal, state}
  end

  defp emit(state, msg), do: send(state.bridge, {:out, state.id, msg})

  defp last_words(%{stderr: nil}), do: %{}

  defp last_words(%{stderr_error: reason}) when is_atom(reason) and not is_nil(reason),
    do: %{"stderr_error" => Atom.to_string(reason)}

  defp last_words(%{stderr: path}) do
    case tail(path) do
      {:ok, ""} -> %{}
      {:ok, text} -> %{"stderr" => text}
      {:error, reason} -> %{"stderr_error" => Atom.to_string(reason)}
    end
  end

  # Bytes the CLI writes between the read and the rewrite are lost, which a
  # diagnostic tail can afford; it appends, so it writes on at the new end.
  defp trim(path) do
    case :file.read_file_info(path, [:raw]) do
      {:ok, info} ->
        if File.Stat.from_record(info).size > @stderr_cap, do: keep_tail(path), else: :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp keep_tail(path) do
    with {:ok, text} <- tail(path), do: :file.write_file(path, text, [:raw])
  end

  defp tail(path) do
    with {:ok, fd} <- :file.open(path, [:read, :raw, :binary]) do
      try do
        read_tail(fd)
      after
        :file.close(fd)
      end
    end
  end

  defp read_tail(fd) do
    case :file.position(fd, :eof) do
      {:ok, 0} -> {:ok, ""}
      {:ok, size} -> pread(fd, max(size - @stderr_tail, 0), min(size, @stderr_tail))
      {:error, reason} -> {:error, reason}
    end
  end

  defp pread(fd, at, bytes) do
    case :file.pread(fd, at, bytes) do
      {:ok, data} -> {:ok, String.replace_invalid(data)}
      :eof -> {:ok, ""}
      {:error, reason} -> {:error, reason}
    end
  end

  defp sweep(state, result) do
    outcome = kill(state)
    close(state.port)
    if is_reference(state.timer), do: Process.cancel_timer(state.timer)
    state = %{state | port: nil, result: result}

    case outcome do
      :ok -> drained(state)
      {:error, :esrch} -> drained(state)
      {:error, :eperm} -> verify_exit(state)
      {:error, _reason} -> unconfirmed(state)
    end
  end

  # Darwin can return EPERM as a dying group is reaped. Check for
  # disappearance without ever sending another signal to a recycled ID.
  defp verify_exit(%{checks_left: 0} = state), do: unconfirmed(state)

  defp verify_exit(state) do
    token = make_ref()
    Process.send_after(self(), {:confirm_exit, token}, 20)
    {:noreply, %{state | check: token, checks_left: state.checks_left - 1}}
  end

  defp drained(state), do: drain(%{state | pgid: nil, check: nil})
  defp unconfirmed(state), do: finish(%{state | pgid: nil}, %{"error" => "cleanup_unconfirmed"})

  defp close(nil), do: :closed

  defp close(port) do
    if Port.info(port), do: Port.close(port)
  rescue
    ArgumentError -> :already_closed
  end
end
