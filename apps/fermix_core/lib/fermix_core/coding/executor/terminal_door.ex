defmodule FermixCore.Coding.Executor.TerminalDoor do
  @moduledoc """
  Where a coding CLI that the owner runs by hand, in a terminal, asks Fermix for
  an approval: HTTP on the socket file `socket_path/1`, served by
  `TerminalDoorRouter` and nothing else.

  The file is the boundary, as `daemon.sock` is: `0600` in a folder only the
  owner enters, so whoever reaches it is the owner's, and nothing is left behind
  that another program could answer at. A command Fermix confines gets no answer
  (`TerminalDoorTransport`).

  The file is there while the door listens and is removed as it stops. A door
  that was killed leaves one nothing answers at, which the next door clears; one
  that something answers at is left alone. A script that finds no file, or no
  answer, says nothing, and the terminal asks as it always did.

  A door is only ever started inside a daemon's tree, as `daemon.sock` is: that
  engine has held its home's lock since before its first child started
  (`Fermix.CLI.Daemon.Lock`), so no other engine lives in the home. Without the
  lock the look at the file would not be enough: a door too busy to accept turns
  a connection away as a dead one does, and two doors that started together could
  each clear the other's.

  A listener that dies is started again from one second later, doubling to a
  minute, for a day. That is the door's own to do: whoever needs one that lives
  asks it (`ensure_listening/1`), and opens no other in its place. The door is no
  child of the engine's own: the switch that turns terminal requests on opens it
  and shuts it (`ClaudeTerminalSwitch`).
  """
  use GenServer
  require Logger

  alias FermixCore.Coding.Executor.TerminalDoorRouter
  alias FermixCore.Coding.Executor.TerminalDoorTransport
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.SocketPath

  # Each acceptor counts its own connections: with one, the door has room for this many.
  @num_acceptors 1
  @num_connections 64
  # How long a connection may say nothing while it is read.
  @read_timeout_ms 30_000
  # What a stop waits for open requests, inside the 5 s a supervisor gives it.
  @drain_ms 1_000
  # How long a socket file already there has to answer as another door's.
  @probe_ms 500
  # A connection is one question: it can wait for hours, and no second is read
  # behind it.
  @http_1_options [
    max_requests: 1,
    max_request_line_length: 2_048,
    max_header_length: 8_192,
    max_header_count: 64
  ]
  @first_retry_ms 1_000
  @most_retry_ms 60_000
  # A day of tries at one a minute.
  @tries 1_440

  @doc """
  Answers once the door listens, or with why it cannot. `:source` is who answers a
  request (`TerminalDoorRouter`), a module and its options, and is required. Others:
  `:fermix_home` (this engine's), `:schedule` (`(message, ms) -> term`) and `:name`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc "The socket file of the door of `home`."
  @spec socket_path(Path.t()) :: Path.t()
  def socket_path(home) when is_binary(home) and home != "",
    do: Path.expand(Path.join([home, "device", "terminal_door.sock"]))

  @doc """
  `:ok` when a script can reach the door now, or why none can. A door that is
  trying again by itself is not hurried, and says why it could not listen last.
  One that is not trying, as its socket file was taken away under it or as it
  gave up, listens anew before it answers.
  """
  @spec ensure_listening(pid()) :: :ok | {:error, term()}
  def ensure_listening(door) when is_pid(door), do: GenServer.call(door, :ensure_listening)

  @doc "Takes away the file a door of `home` left as it was killed. One that something answers at stays."
  @spec clear(Path.t()) :: :ok | {:error, term()}
  def clear(home) when is_binary(home) and home != "", do: home |> socket_path() |> clear_stale()

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    home = Keyword.get_lazy(opts, :fermix_home, &ConfigStore.fermix_home/0)

    state = %{
      path: socket_path(home),
      source: Keyword.fetch!(opts, :source),
      schedule: Keyword.get(opts, :schedule, &Process.send_after(self(), &1, &2)),
      listener: nil,
      retry: nil,
      failed: nil,
      delay_ms: @first_retry_ms,
      left: @tries
    }

    case listen(state) do
      {:ok, state} -> {:ok, state}
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call(:ensure_listening, _from, %{retry: nil} = state) do
    there? = match?({:ok, %File.Stat{type: :other}}, File.lstat(state.path))
    if state.listener != nil and there?, do: {:reply, :ok, state}, else: listen_anew(state)
  end

  def handle_call(:ensure_listening, _from, state), do: {:reply, {:error, state.failed}, state}

  @impl true
  def handle_info({:EXIT, listener, reason}, %{listener: listener} = state) do
    :ok = withdraw(state.path)
    {:noreply, retry(%{state | listener: nil}, reason)}
  end

  def handle_info({:listen, token}, %{retry: token} = state) do
    case listen(%{state | retry: nil}) do
      {:ok, state} ->
        Logger.info("A terminal can ask Fermix for an approval again")
        {:noreply, state}

      {:error, reason} ->
        {:noreply, retry(state, reason)}
    end
  end

  # A listener that was stopped here also sends its exit.
  def handle_info(_other, state), do: {:noreply, state}

  # With no listener the file, if there is one, is not this door's to remove.
  @impl true
  def terminate(_reason, %{listener: nil}), do: :ok

  def terminate(_reason, state) do
    :ok = withdraw(state.path)
    stop(state.listener)
  end

  defp listen_anew(state) do
    :ok = stop(state.listener)
    state = %{state | listener: nil}

    case listen(state) do
      {:ok, state} -> {:reply, :ok, state}
      {:error, reason} -> {:reply, {:error, reason}, retry(state, reason)}
    end
  end

  defp listen(%{path: path} = state) do
    with :ok <- SocketPath.check(path),
         :ok <- folder(Path.dirname(path)),
         :ok <- clear_stale(path),
         {:ok, listener} <- step(:listen, start_listener(path, state.source)),
         :ok <- private(path, listener) do
      {:ok, %{state | listener: listener, delay_ms: @first_retry_ms, left: @tries}}
    end
  end

  # Entered by the owner alone before the file is made, whose own mode is only
  # set once it is there.
  defp folder(dir) do
    with :ok <- step(:mkdir, File.mkdir_p(dir)), do: step(:chmod, File.chmod(dir, 0o700))
  end

  # A door that listens keeps its file: without it nothing could reach it. Only a
  # socket is asked: a link would be gone through, here and as the door listens,
  # to a place outside the folder.
  defp clear_stale(path) do
    case File.lstat(path) do
      {:error, gone} when gone in [:enoent, :enotdir] -> :ok
      {:ok, %File.Stat{type: :other}} -> clear_unanswered(path)
      {:ok, _link_or_file} -> remove(path)
      {:error, reason} -> {:error, {:lstat, reason}}
    end
  end

  defp clear_unanswered(path) do
    if answered?(path),
      do: {:error, {:another_terminal_door_running, path}},
      else: remove(path)
  end

  defp answered?(path) do
    case :gen_tcp.connect({:local, to_charlist(path)}, 0, [active: false], @probe_ms) do
      {:ok, socket} ->
        :ok = :gen_tcp.close(socket)
        true

      {:error, _reason} ->
        false
    end
  end

  defp private(path, listener) do
    with {:error, reason} <- step(:chmod, File.chmod(path, 0o600)) do
      :ok = withdraw(path)
      :ok = stop(listener)
      {:error, reason}
    end
  end

  defp step(_step, :ok), do: :ok
  defp step(_step, {:ok, value}), do: {:ok, value}
  defp step(step, {:error, reason}), do: {:error, {step, reason}}

  defp start_listener(path, source) do
    Bandit.start_link(
      scheme: :http,
      ip: {:local, path},
      port: 0,
      plug: {TerminalDoorRouter, source: source},
      startup_log: false,
      thousand_island_options: [
        transport_module: TerminalDoorTransport,
        num_acceptors: @num_acceptors,
        num_connections: @num_connections,
        read_timeout: @read_timeout_ms,
        shutdown_timeout: @drain_ms
      ],
      http_1_options: @http_1_options,
      http_2_options: [enabled: false],
      websocket_options: [enabled: false]
    )
  end

  defp stop(nil), do: :ok

  defp stop(listener) do
    if Process.alive?(listener), do: Supervisor.stop(listener, :shutdown)
    :ok
  end

  defp withdraw(path) do
    with {:error, reason} <- remove(path),
         do: Logger.error("The terminal door's socket file is still there: #{inspect(reason)}")

    :ok
  end

  defp remove(path) do
    case File.rm(path) do
      :ok -> :ok
      {:error, gone} when gone in [:enoent, :enotdir] -> :ok
      {:error, reason} -> {:error, {:remove, reason}}
    end
  end

  # Logged as it starts and as it is given up, not at each try between.
  defp retry(%{left: 0} = state, reason) do
    Logger.error(
      "The terminal door gave up (#{inspect(reason)}), so no terminal can ask Fermix for " <>
        "an approval until the door is asked for again or Fermix restarts"
    )

    %{state | retry: nil}
  end

  defp retry(state, reason) do
    if state.left == @tries do
      Logger.error(
        "The terminal door stopped (#{inspect(reason)}), so no terminal can ask Fermix " <>
          "for an approval; trying again"
      )
    end

    token = make_ref()
    _timer = state.schedule.({:listen, token}, state.delay_ms)
    delay = min(state.delay_ms * 2, @most_retry_ms)
    %{state | retry: token, failed: reason, delay_ms: delay, left: state.left - 1}
  end
end
