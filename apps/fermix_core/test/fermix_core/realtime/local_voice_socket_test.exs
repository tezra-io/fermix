defmodule FermixCore.Realtime.LocalVoiceSocketTest do
  use ExUnit.Case, async: false

  alias FermixCore.Realtime.CallRegistry
  alias FermixCore.Realtime.Config
  alias FermixCore.Realtime.LiveSessionServer
  alias FermixCore.Realtime.LocalVoiceSocket
  alias FermixCore.Realtime.Protocol
  alias FermixCore.Realtime.SessionGuard
  alias FermixCore.Realtime.SessionSupervisor
  alias FermixCore.SocketPath
  alias FermixTestSupport.CallLeases
  alias FermixTestSupport.WatchedProcess

  # Once it has taken a connection, a server that waits in a 50 ms accept takes
  # each call only when that accept times out, so these calls in a row would
  # need over 5 s; answered at once they take a few milliseconds.
  @calls_in_a_row 101
  @still <<0xFF, 0xD8, 0xFF, 0xE0, "a shared screen">>
  @calls_bound_ms 2_500
  # A call ended at a 200 ms send bound, with room for a busy runner.
  @call_end_bound_ms 10_000

  # A provider socket that takes `session.start` and never answers: enough for a
  # real Live session to hold its call open, and to claim it.
  defmodule QuietLiveClient do
    def start_link(_opts), do: Agent.start(fn -> :quiet end)
    def send_event(_pid, _event), do: :ok
    def close(pid), do: Agent.stop(pid)
  end

  # Never reached: a call whose provider never starts opens no bridge call.
  defmodule QuietBridge do
    @behaviour FermixCore.Realtime.VoiceBridge

    @impl true
    def conversation_window(_bounds), do: {:ok, %{messages: [], gists: []}}
    @impl true
    def call_active?, do: false
    @impl true
    def chat_call(_key, _channel), do: :none
    @impl true
    def show(_call, _text), do: {:error, :not_in_this_test}
    @impl true
    def open_call(_call), do: {:error, :not_in_this_test}
    @impl true
    def submit(_handle, _request, _callbacks), do: {:error, :not_in_this_test}
    @impl true
    def cancel(_handle, _ref), do: :ok
    @impl true
    def close_call(_handle), do: :ok

    @impl true
    def detach(_handle, _task_ref, _task), do: {:error, :no_owner}
  end

  defmodule FakeSession do
    def call_start(pid) do
      companion = Agent.get(pid, & &1.opts[:companion])
      send(companion, {:realtime, %{type: "state", state: "listening"}})
      Agent.update(pid, &Map.put(&1, :call_started?, true))
    end

    def audio_chunk(pid, audio), do: Agent.update(pid, &Map.put(&1, :audio, audio))

    def interrupt(pid, audio_end_ms),
      do: Agent.update(pid, &Map.merge(&1, %{interrupted?: true, audio_end_ms: audio_end_ms}))

    def mute(pid, enabled?), do: Agent.update(pid, &Map.put(&1, :muted?, enabled?))

    def cancel_task(pid, delegation_id) do
      Agent.update(pid, &Map.put(&1, :cancelled_task, delegation_id))
      tell_observer(pid, {:cancelled_task, delegation_id})
    end

    # Refuses the one id it never sent, as a Grok session does.
    def playback_progress(_pid, "p404", _played_ms, _drained?), do: {:error, :unknown_playback}

    def playback_progress(pid, playback_id, played_ms, drained?),
      do: tell_observer(pid, {:playback_progress, playback_id, played_ms, drained?})

    def sharing(pid, source), do: tell_observer(pid, {:sharing, source})
    def frame(pid, frame), do: tell_observer(pid, {:frame, frame})
    def window_control(pid, ask), do: tell_observer(pid, {:window_control, ask})

    def call_stop(pid), do: Agent.stop(pid)

    # A test that waits on what this double was told puts itself in the
    # session's state as `observer`.
    defp tell_observer(pid, message) do
      case Agent.get(pid, &Map.get(&1, :observer)) do
        nil ->
          :ok

        observer ->
          send(observer, message)
          :ok
      end
    end
  end

  defmodule SilentSession do
    def call_start(pid), do: Agent.update(pid, &Map.put(&1, :call_started?, true))
    def audio_chunk(_pid, _audio), do: :ok
    def interrupt(_pid, _audio_end_ms), do: :ok
    def mute(_pid, _enabled?), do: :ok
    def cancel_task(_pid, _delegation_id), do: :ok
    def call_stop(pid), do: Agent.stop(pid)
  end

  # A session whose provider refused the handshake: `call_start` answers with
  # the typed refusal instead of opening a call.
  defmodule RefusedSession do
    def call_start(pid) do
      Agent.update(pid, &Map.put(&1, :call_started?, true))
      {:error, :provider_refused}
    end

    def audio_chunk(_pid, _audio), do: :ok
    def interrupt(_pid, _audio_end_ms), do: :ok
    def mute(_pid, _enabled?), do: :ok
    def cancel_task(_pid, _delegation_id), do: :ok
    def call_stop(pid), do: Agent.stop(pid)
  end

  # The live ordering of a refused handshake: the session pushes its own rich
  # `error` to the companion — which IS the handler, blocked in `call_start` —
  # and only then answers the refusal.
  defmodule RichRefusedSession do
    @refusal %{
      type: "error",
      reason: "provider_refused",
      kind: "provider_refused",
      detail: "401 Unauthorized"
    }

    def call_start(pid) do
      send(Agent.get(pid, & &1.opts[:companion]), {:realtime, @refusal})
      {:error, :provider_refused}
    end

    def audio_chunk(_pid, _audio), do: :ok
    def interrupt(_pid, _audio_end_ms), do: :ok
    def mute(_pid, _enabled?), do: :ok
    def cancel_task(_pid, _delegation_id), do: :ok
    def call_stop(pid), do: Agent.stop(pid)
  end

  # The same race with a non-terminal frame queued: it still has to reach the
  # wire, and the refusal still has to be rendered after it.
  defmodule StateThenRefusedSession do
    def call_start(pid) do
      send(
        Agent.get(pid, & &1.opts[:companion]),
        {:realtime, %{type: "state", state: "listening"}}
      )

      {:error, :provider_refused}
    end

    def audio_chunk(_pid, _audio), do: :ok
    def interrupt(_pid, _audio_end_ms), do: :ok
    def mute(_pid, _enabled?), do: :ok
    def cancel_task(_pid, _delegation_id), do: :ok
    def call_stop(pid), do: Agent.stop(pid)
  end

  # The handler snapshots `Config.current()` per connection, so the engine is
  # global state: establish it for every test in this module and restore it,
  # or a Live test leaks into the next module's "default engine" assertion.
  setup do
    put_realtime_env(engine: "openai_realtime")

    socket_path =
      Path.join(System.tmp_dir!(), "fermix-realtime-#{System.unique_integer([:positive])}.sock")

    {:ok, task_sup} =
      Task.Supervisor.start_link(name: :"rt_socket_tasks_#{System.unique_integer([:positive])}")

    test_pid = self()

    session_starter = fn opts ->
      {:ok, pid} = Agent.start_link(fn -> %{opts: opts} end)
      send(test_pid, {:session_started, pid, opts})
      {:ok, pid}
    end

    {:ok, socket} =
      LocalVoiceSocket.start_link(
        socket_path: socket_path,
        task_supervisor: task_sup,
        session_guard: start_guard!(task_sup),
        session_starter: session_starter,
        session_module: FakeSession,
        name: :"rt_socket_#{System.unique_integer([:positive])}"
      )

    on_exit(fn ->
      stop_socket(socket)
      FermixTestSupport.SafeRm.rm(socket_path)
    end)

    %{socket: socket, socket_path: socket_path}
  end

  # The `server_hello` is the socket's accept loop at work.
  test "answers a call at once while it waits for a connection", %{
    socket: socket,
    socket_path: socket_path
  } do
    {:ok, conn} = connect(socket_path)
    :ok = :gen_tcp.send(conn, ~s({"type":"client_hello","protocol_version":1}\n))
    assert {:ok, line} = recv_line(conn)
    assert %{"type" => "server_hello"} = Jason.decode!(String.trim(line))
    started = System.monotonic_time(:millisecond)

    for _call <- 1..@calls_in_a_row,
        do: assert(LocalVoiceSocket.active_clients(socket) == {:ok, 1})

    took_ms = System.monotonic_time(:millisecond) - started
    assert took_ms < @calls_bound_ms, "#{@calls_in_a_row} calls took #{took_ms} ms"
  end

  # M38 §4.4.6, the same pre-flight the control socket runs: an over-long address
  # fails the bind with a bare `:einval`, which reads as a Fermix bug rather than
  # as "your FERMIX_HOME is too long".
  test "an over-long voice socket path refuses before bind and names the fix" do
    path = Path.join([System.tmp_dir!(), String.duplicate("v", 160), "realtime.sock"])
    limit = SocketPath.max_bytes()
    # A refused `init/1` exits with its reason, and this process is its link.
    Process.flag(:trap_exit, true)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, {:socket_path_too_long, bytes, ^limit, ^path}} =
                 LocalVoiceSocket.start_link(
                   socket_path: path,
                   name: :"rt_long_path_#{System.unique_integer([:positive])}"
                 )

        assert bytes == byte_size(path)
      end)

    assert log =~ "the realtime.sock path is #{byte_size(path)} bytes"
    assert log =~ "set a shorter FERMIX_HOME and restart"
    refute File.exists?(Path.dirname(path))
  end

  # A command Fermix confines gets no answer here (`SocketPeer.admit/2`; the real
  # kernel check runs in `SocketReachTest`): no handler, so no session and no bill.
  test "a peer the socket does not answer is closed before any handler exists", %{
    socket: socket
  } do
    path = Path.join(System.tmp_dir!(), "fermix-rt-gate-#{System.unique_integer([:positive])}")
    on_exit(fn -> FermixTestSupport.SafeRm.rm(path) end)

    gated =
      start_supervised!(
        {LocalVoiceSocket,
         socket_path: path,
         task_supervisor: :sys.get_state(socket).task_supervisor,
         peer_gate: fn _conn -> {:error, {:sandboxed, 4242}} end,
         name: :"rt_gated_#{System.unique_integer([:positive])}"}
      )

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        {:ok, conn} = connect(path)
        _ = :gen_tcp.send(conn, ~s({"type":"client_hello","protocol_version":1}\n))
        assert :gen_tcp.recv(conn, 0, 2_000) == {:error, :closed}
      end)

    assert log =~ "#{path} refused a connection: process 4242 runs sandboxed"
    assert LocalVoiceSocket.active_clients(gated) == {:ok, 0}
  end

  test "binds the Unix socket with 0600 permissions", %{socket_path: socket_path} do
    stat = File.stat!(socket_path)
    assert Bitwise.band(stat.mode, 0o777) == 0o600
  end

  test "client_hello replies with the supported version range and tracks active clients", %{
    socket: socket,
    socket_path: socket_path
  } do
    {:ok, conn} = connect(socket_path)

    wait_until(fn -> LocalVoiceSocket.active_clients(socket) == {:ok, 1} end)
    :ok = :gen_tcp.send(conn, ~s({"type":"client_hello","protocol_version":1}\n))

    assert {:ok, line} = recv_line(conn)

    assert Jason.decode!(String.trim(line)) == %{
             "type" => "server_hello",
             "min_version" => 1,
             "max_version" => 7
           }

    :gen_tcp.close(conn)
  end

  test "events before the handshake are rejected and close the client", %{
    socket_path: socket_path
  } do
    {:ok, conn} = connect(socket_path)
    :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))

    assert {:ok, line} = recv_line(conn)

    assert %{"type" => "error", "reason" => "handshake_required"} =
             Jason.decode!(String.trim(line))

    assert {:error, :closed} = :gen_tcp.recv(conn, 0, 1_000)
  end

  test "a client_hello whose version the daemon cannot serve is refused", %{
    socket_path: socket_path
  } do
    {:ok, conn} = connect(socket_path)
    :ok = :gen_tcp.send(conn, ~s({"type":"client_hello","protocol_version":99}\n))

    assert {:ok, line} = recv_line(conn)

    assert %{
             "type" => "error",
             "reason" => "unsupported_protocol_version",
             "direction" => "client_too_new",
             "client_version" => 99,
             "min_version" => 1,
             "max_version" => 7
           } = Jason.decode!(String.trim(line))

    assert {:error, :closed} = :gen_tcp.recv(conn, 0, 1_000)
  end

  test "a client_hello without a protocol_version is refused", %{socket_path: socket_path} do
    {:ok, conn} = connect(socket_path)
    :ok = :gen_tcp.send(conn, ~s({"type":"client_hello"}\n))

    assert {:ok, line} = recv_line(conn)

    assert %{"type" => "error", "reason" => "missing_protocol_version"} =
             Jason.decode!(String.trim(line))

    assert {:error, :closed} = :gen_tcp.recv(conn, 0, 1_000)
  end

  test "applies the handshake before a pipelined event in the same buffer", %{
    socket_path: socket_path
  } do
    {:ok, conn} = connect(socket_path)

    # The pre-change pet sets connected=true and fires the next event without
    # waiting to read server_hello, so client_hello and call_start can land in
    # one recv buffer. The daemon must apply the handshake before dispatching
    # the buffered call_start — the daemon-first rollout's backward-compat with
    # the already-shipped pet rests on this.
    :ok =
      :gen_tcp.send(
        conn,
        ~s({"type":"client_hello","protocol_version":1}\n{"type":"call_start"}\n)
      )

    # call_start dispatched (not rejected by the hello gate) → session started.
    assert_receive {:session_started, _session, _opts}
    # The first server frame is the handshake reply, not a handshake_required error.
    assert {:ok, line} = recv_line(conn)
    assert %{"type" => "server_hello"} = Jason.decode!(String.trim(line))

    :gen_tcp.close(conn)
  end

  test "a repeated client_hello is refused after the handshake completes", %{
    socket_path: socket_path
  } do
    {:ok, conn} = connect(socket_path)
    :ok = handshake(conn)
    :ok = :gen_tcp.send(conn, ~s({"type":"client_hello","protocol_version":1}\n))

    assert {:ok, line} = recv_line(conn)

    assert %{"type" => "error", "reason" => "unexpected_client_hello"} =
             Jason.decode!(String.trim(line))

    assert {:error, :closed} = :gen_tcp.recv(conn, 0, 1_000)
  end

  test "call_start waits for the session to publish listening state" do
    socket_path =
      Path.join(
        System.tmp_dir!(),
        "fermix-realtime-silent-#{System.unique_integer([:positive])}.sock"
      )

    {:ok, task_sup} =
      Task.Supervisor.start_link(
        name: :"rt_socket_silent_tasks_#{System.unique_integer([:positive])}"
      )

    test_pid = self()

    session_starter = fn opts ->
      {:ok, pid} = Agent.start_link(fn -> %{opts: opts} end)
      send(test_pid, {:silent_session_started, pid})
      {:ok, pid}
    end

    {:ok, socket} =
      LocalVoiceSocket.start_link(
        socket_path: socket_path,
        task_supervisor: task_sup,
        session_guard: start_guard!(task_sup),
        session_starter: session_starter,
        session_module: SilentSession,
        name: :"rt_socket_silent_#{System.unique_integer([:positive])}"
      )

    on_exit(fn ->
      stop_socket(socket)
      FermixTestSupport.SafeRm.rm(socket_path)
    end)

    {:ok, conn} = connect(socket_path)
    :ok = handshake(conn)
    :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))

    assert_receive {:silent_session_started, _session}
    assert {:error, :timeout} = recv_line(conn, 50)

    :gen_tcp.close(conn)
  end

  # The companion has to be TOLD the provider refused; a connection that just
  # closes looks like the daemon died and there is nothing to show the operator.
  test "a session that refuses call_start puts the reason on the wire before closing" do
    socket_path = start_socket_with(RefusedSession, "refused")

    {:ok, conn} = connect(socket_path)
    :ok = handshake(conn)
    :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))

    assert_receive {:session_started, _session, _opts}
    assert {:ok, line} = recv_line(conn)

    assert %{"type" => "error", "reason" => "provider_refused"} =
             Jason.decode!(String.trim(line))

    assert {:error, :closed} = :gen_tcp.recv(conn, 0, 1_000)
  end

  # The key resolver names the provider whose key is missing (M70); the wire
  # keeps the one word it always carried for it, never an inspected term.
  test "a missing voice key refuses call_start with the stable not_configured word" do
    unique = System.unique_integer([:positive])
    socket_path = Path.join(System.tmp_dir!(), "fermix-realtime-nokey-#{unique}.sock")
    {:ok, task_sup} = Task.Supervisor.start_link(name: :"rt_socket_nokey_tasks_#{unique}")

    {:ok, socket} =
      LocalVoiceSocket.start_link(
        socket_path: socket_path,
        task_supervisor: task_sup,
        session_guard: start_guard!(task_sup),
        session_starter: fn _opts -> {:error, {:missing_api_key, "xai"}} end,
        session_module: FakeSession,
        name: :"rt_socket_nokey_#{unique}"
      )

    on_exit(fn ->
      stop_socket(socket)
      FermixTestSupport.SafeRm.rm(socket_path)
    end)

    {:ok, conn} = connect(socket_path)
    :ok = handshake(conn, 3)
    :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))

    assert {:ok, line} = recv_line(conn)
    assert %{"type" => "error", "reason" => "not_configured"} = Jason.decode!(String.trim(line))
    assert {:error, :closed} = :gen_tcp.recv(conn, 0, 2_000)
  end

  # The defect this pins: the session's rich error was queued in the handler's
  # mailbox while the handler sat inside `call_start`, and the handler used to
  # stop on the refusal without ever writing it — so the companion got a bare
  # `provider_refused` with no kind and no vendor sentence, or nothing at all.
  test "a queued error frame reaches the wire and suppresses the listener's bare one" do
    socket_path = start_socket_with(RichRefusedSession, "rich")

    {:ok, conn} = connect(socket_path)
    :ok = handshake(conn)
    :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))

    assert_receive {:session_started, _session, _opts}
    assert {:ok, line} = recv_line(conn)

    assert Jason.decode!(String.trim(line)) == %{
             "type" => "error",
             "reason" => "provider_refused",
             "kind" => "provider_refused",
             "detail" => "401 Unauthorized"
           }

    # Exactly one error frame: the companion treats the first as terminal, so a
    # second, poorer one would be the one it actually read.
    assert {:error, :closed} = :gen_tcp.recv(conn, 0, 1_000)
  end

  test "a queued non-error frame is flushed before the listener's refusal" do
    socket_path = start_socket_with(StateThenRefusedSession, "noisy")

    {:ok, conn} = connect(socket_path)
    :ok = handshake(conn)
    :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))

    assert_receive {:session_started, _session, _opts}

    # Both frames leave the handler in one burst, so they can share one TCP
    # read: take them as one two-line read rather than two single-line ones.
    assert {:ok, [first, second]} = recv_lines(conn, 2)
    assert %{"type" => "state", "state" => "listening"} = Jason.decode!(String.trim(first))

    assert %{"type" => "error", "reason" => "provider_refused"} =
             Jason.decode!(String.trim(second))

    assert {:error, :closed} = :gen_tcp.recv(conn, 0, 1_000)
  end

  test "malformed event returns error and closes that client", %{socket_path: socket_path} do
    {:ok, conn} = connect(socket_path)
    :ok = :gen_tcp.send(conn, "{\n")

    assert {:ok, line} = recv_line(conn)
    assert %{"type" => "error", "reason" => "invalid_json"} = Jason.decode!(String.trim(line))
    assert {:error, :closed} = :gen_tcp.recv(conn, 0, 1_000)
  end

  test "call and audio events dispatch to a session", %{socket_path: socket_path} do
    {:ok, conn} = connect(socket_path)
    :ok = handshake(conn)
    :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))

    assert_receive {:session_started, session, _opts}
    assert {:ok, line} = recv_line(conn)
    assert %{"type" => "state", "state" => "listening"} = Jason.decode!(String.trim(line))
    assert {:error, :timeout} = recv_line(conn, 50)

    audio = Base.encode64("1234")
    :ok = :gen_tcp.send(conn, ~s({"type":"audio_chunk","audio":"#{audio}"}\n))
    wait_until(fn -> Agent.get(session, &Map.get(&1, :audio)) == "1234" end)

    :ok = :gen_tcp.send(conn, ~s({"type":"interrupt"}\n))
    wait_until(fn -> Agent.get(session, &Map.get(&1, :interrupted?)) == true end)
    assert Agent.get(session, &Map.get(&1, :audio_end_ms)) == nil

    :gen_tcp.close(conn)
  end

  test "interrupt with audio_end_ms forwards the value to the session module", %{
    socket_path: socket_path
  } do
    {:ok, conn} = connect(socket_path)
    :ok = handshake(conn)
    :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))

    assert_receive {:session_started, session, _opts}
    assert {:ok, _line} = recv_line(conn)

    :ok = :gen_tcp.send(conn, ~s({"type":"interrupt","audio_end_ms":1750}\n))
    wait_until(fn -> Agent.get(session, &Map.get(&1, :interrupted?)) == true end)
    assert Agent.get(session, &Map.get(&1, :audio_end_ms)) == 1_750

    :gen_tcp.close(conn)
  end

  test "interrupt with non-integer audio_end_ms returns an error and closes", %{
    socket_path: socket_path
  } do
    {:ok, conn} = connect(socket_path)
    :ok = :gen_tcp.send(conn, ~s({"type":"interrupt","audio_end_ms":"oops"}\n))

    assert {:ok, line} = recv_line(conn)

    assert %{"type" => "error", "reason" => "invalid_audio_end_ms"} =
             Jason.decode!(String.trim(line))

    assert {:error, :closed} = :gen_tcp.recv(conn, 0, 1_000)
  end

  test "accepts a pet-sized audio chunk over the socket", %{socket_path: socket_path} do
    {:ok, conn} = connect(socket_path)
    :ok = handshake(conn)
    :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))

    assert_receive {:session_started, session, _opts}
    assert {:ok, _line} = recv_line(conn)

    audio = :binary.copy(<<1>>, 12_000)
    encoded = Base.encode64(audio)

    :ok = :gen_tcp.send(conn, ~s({"type":"audio_chunk","audio":"#{encoded}"}\n))

    case :gen_tcp.recv(conn, 0, 100) do
      {:ok, line} -> flunk("unexpected server response: #{inspect(line)}")
      {:error, :timeout} -> :ok
      {:error, reason} -> flunk("socket closed while sending pet-sized chunk: #{inspect(reason)}")
    end

    wait_until(fn -> Agent.get(session, &Map.get(&1, :audio)) == audio end)

    :gen_tcp.close(conn)
  end

  test "audio chunks require an active call", %{socket_path: socket_path} do
    {:ok, conn} = connect(socket_path)
    :ok = handshake(conn)

    audio = Base.encode64("before-start")
    :ok = :gen_tcp.send(conn, ~s({"type":"audio_chunk","audio":"#{audio}"}\n))

    assert {:ok, line} = recv_line(conn)
    assert %{"type" => "error", "reason" => "not_connected"} = Jason.decode!(String.trim(line))
    assert {:error, :closed} = :gen_tcp.recv(conn, 0, 1_000)
  end

  test "call_stop closes the active session", %{
    socket_path: socket_path
  } do
    {:ok, conn} = connect(socket_path)
    :ok = handshake(conn)
    :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))

    assert_receive {:session_started, session, _opts}
    assert {:ok, _line} = recv_line(conn)
    session_ref = Process.monitor(session)

    :ok = :gen_tcp.send(conn, ~s({"type":"call_stop"}\n))
    assert_receive {:DOWN, ^session_ref, :process, ^session, :normal}
    assert {:ok, line} = recv_line(conn)
    assert %{"type" => "state", "state" => "idle"} = Jason.decode!(String.trim(line))

    :gen_tcp.close(conn)
  end

  test "client disconnect closes the active realtime session", %{socket_path: socket_path} do
    {:ok, conn} = connect(socket_path)
    :ok = handshake(conn)
    :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))

    assert_receive {:session_started, session, _opts}
    assert {:ok, _line} = recv_line(conn)
    session_ref = Process.monitor(session)

    :gen_tcp.close(conn)
    assert_receive {:DOWN, ^session_ref, :process, ^session, :normal}
  end

  test "refuses to start when a live socket already owns the path", %{
    socket_path: socket_path
  } do
    # start_link links the failed starter to the test; trap so the
    # {:stop, reason} exit arrives as a message instead of killing us.
    Process.flag(:trap_exit, true)

    assert {:error, {:another_voice_socket_running, ^socket_path}} =
             LocalVoiceSocket.start_link(
               socket_path: socket_path,
               name: :"rt_socket_second_#{System.unique_integer([:positive])}"
             )

    # the original listener keeps the path and still serves clients
    assert {:ok, conn} = connect(socket_path)
    :gen_tcp.close(conn)
  end

  test "unlinks a stale socket file with no listener behind it" do
    socket_path =
      Path.join(
        System.tmp_dir!(),
        "fermix-realtime-stale-#{System.unique_integer([:positive])}.sock"
      )

    # Bind and close without unlinking — leaves a dead socket file behind,
    # like a crashed daemon would.
    {:ok, dead} =
      :gen_tcp.listen(0, [:binary, {:ifaddr, {:local, to_charlist(socket_path)}}])

    :ok = :gen_tcp.close(dead)
    assert File.exists?(socket_path)

    {:ok, socket} =
      LocalVoiceSocket.start_link(
        socket_path: socket_path,
        name: :"rt_socket_stale_#{System.unique_integer([:positive])}"
      )

    on_exit(fn ->
      stop_socket(socket)
      FermixTestSupport.SafeRm.rm(socket_path)
    end)

    assert {:ok, conn} = connect(socket_path)
    :gen_tcp.close(conn)
  end

  test "rejects a connection once max_clients is reached" do
    socket_path =
      Path.join(
        System.tmp_dir!(),
        "fermix-realtime-cap-#{System.unique_integer([:positive])}.sock"
      )

    {:ok, task_sup} =
      Task.Supervisor.start_link(name: :"rt_cap_tasks_#{System.unique_integer([:positive])}")

    test_pid = self()

    session_starter = fn opts ->
      {:ok, pid} = Agent.start_link(fn -> %{opts: opts} end)
      send(test_pid, {:session_started, pid, opts})
      {:ok, pid}
    end

    {:ok, socket} =
      LocalVoiceSocket.start_link(
        socket_path: socket_path,
        task_supervisor: task_sup,
        session_starter: session_starter,
        session_module: FakeSession,
        max_clients: 1,
        name: :"rt_cap_socket_#{System.unique_integer([:positive])}"
      )

    on_exit(fn ->
      stop_socket(socket)
      FermixTestSupport.SafeRm.rm(socket_path)
    end)

    {:ok, conn1} = connect(socket_path)
    wait_until(fn -> LocalVoiceSocket.active_clients(socket) == {:ok, 1} end)

    {:ok, conn2} = connect(socket_path)

    assert {:ok, line} = recv_line(conn2, 2_000)

    assert %{"type" => "error", "reason" => "max_clients_reached"} =
             Jason.decode!(String.trim(line))

    assert {:error, :closed} = :gen_tcp.recv(conn2, 0, 1_000)
    assert LocalVoiceSocket.active_clients(socket) == {:ok, 1}

    :gen_tcp.close(conn1)
  end

  test "rejects non-positive max_clients" do
    Process.flag(:trap_exit, true)

    bad_path =
      Path.join(
        System.tmp_dir!(),
        "fermix-realtime-bad-#{System.unique_integer([:positive])}.sock"
      )

    name = :"rt_bad_socket_#{System.unique_integer([:positive])}"

    assert {:error, {%ArgumentError{message: msg}, _stack}} =
             LocalVoiceSocket.start_link(
               socket_path: bad_path,
               task_supervisor: FermixCore.TaskSupervisor,
               max_clients: 0,
               name: name
             )

    assert msg =~ "max_clients"
  end

  test "active_clients surfaces an error tuple when the server is gone" do
    name = :"rt_gone_#{System.unique_integer([:positive])}"
    assert {:error, _reason} = LocalVoiceSocket.active_clients(name)
  end

  test "a client handler crash decrements active_clients via the monitor (F-12 follow-up)" do
    socket_path =
      Path.join(
        System.tmp_dir!(),
        "fermix-realtime-crash-#{System.unique_integer([:positive])}.sock"
      )

    {:ok, task_sup} =
      Task.Supervisor.start_link(name: :"rt_crash_tasks_#{System.unique_integer([:positive])}")

    crashing_starter = fn _opts ->
      # Simulate a handler that raises after the parent has already
      # incremented active_clients. Returning {:error, _} from the
      # starter is not enough — the bug requires the *task* to crash,
      # not just the session_starter, so we raise inside an Agent.
      {:ok, pid} = Agent.start_link(fn -> :ready end)
      ref = make_ref()
      send(pid, {:raise_after, ref, 10})
      {:ok, pid}
    end

    {:ok, socket} =
      LocalVoiceSocket.start_link(
        socket_path: socket_path,
        task_supervisor: task_sup,
        session_starter: crashing_starter,
        session_module: FakeSession,
        max_clients: 4,
        name: :"rt_crash_socket_#{System.unique_integer([:positive])}"
      )

    on_exit(fn ->
      stop_socket(socket)
      FermixTestSupport.SafeRm.rm(socket_path)
    end)

    {:ok, conn} = connect(socket_path)

    wait_until(fn -> LocalVoiceSocket.active_clients(socket) == {:ok, 1} end)

    # Force the handler task to crash by closing the conn from our side
    # AND telling the handler to send raw bytes that make
    # `process_one_line/2`'s `:ok = send_event(...)` assertion fail. The
    # simplest path: send a giant unterminated line so the wire-line cap
    # trips, then close before the response lands — but the cleanest
    # crash is `Process.exit/2` on the task. We can't reach it directly,
    # so we send malformed data and immediately close so write fails.
    :ok = :gen_tcp.send(conn, "{\n")
    :gen_tcp.close(conn)

    wait_until(fn -> LocalVoiceSocket.active_clients(socket) == {:ok, 0} end)
  end

  test "a session dying mid-call notifies the peer, closes the socket, and decrements" do
    %{socket: socket, socket_path: socket_path} = start_unlinked_session_socket()

    {:ok, conn} = connect(socket_path)
    :ok = handshake(conn)
    :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))

    assert_receive {:session_started, session, _opts}
    # Reading the listening frame proves the handler is past bind (the session is
    # monitored) and back in its loop.
    assert {:ok, line} = recv_line(conn)
    assert %{"type" => "state", "state" => "listening"} = Jason.decode!(String.trim(line))
    wait_until(fn -> LocalVoiceSocket.active_clients(socket) == {:ok, 1} end)

    Process.exit(session, :kill)

    # The handler's session monitor fires: it sends a final error to the peer,
    # then the handler exits and its owned socket closes — the peer reads the
    # error, then EOF, promptly (no silently dead pipe).
    assert {:ok, err_line} = recv_line(conn, 2_000)
    assert %{"type" => "error"} = Jason.decode!(String.trim(err_line))
    assert {:error, :closed} = :gen_tcp.recv(conn, 0, 2_000)

    wait_until(fn -> LocalVoiceSocket.active_clients(socket) == {:ok, 0} end)
  end

  # M96 §6.2: a session that ends the call on the owner's goodbye has said
  # `call_ended`; its exit is the button's end, so the connection stays for a
  # fresh call and the peer reads no error and no EOF.
  test "a session ending the call on a goodbye keeps the connection for a fresh call" do
    %{socket: socket, socket_path: socket_path} = start_unlinked_session_socket()

    {:ok, conn} = connect(socket_path)
    :ok = handshake(conn, 5)
    :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))
    assert_receive {:session_started, session, opts}
    assert Keyword.fetch!(opts, :ends_on_goodbye)
    assert {:ok, _listening} = recv_line(conn)

    send(Keyword.fetch!(opts, :companion), {:realtime, %{type: "call_ended", reason: "goodbye"}})
    :ok = Agent.stop(session, {:shutdown, :goodbye})

    assert {:ok, line} = recv_line(conn, 2_000)
    assert Jason.decode!(String.trim(line)) == %{"type" => "call_ended", "reason" => "goodbye"}

    # The same connection carries the next call.
    :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))
    assert_receive {:session_started, fresh, _opts}
    assert fresh != session
    assert {:ok, line} = recv_line(conn)
    assert %{"type" => "state", "state" => "listening"} = Jason.decode!(String.trim(line))
    assert LocalVoiceSocket.active_clients(socket) == {:ok, 1}

    :gen_tcp.close(conn)
  end

  test "killing the connection handler closes the client socket and tears the session down" do
    %{socket: socket, socket_path: socket_path} = start_unlinked_session_socket()

    {:ok, conn} = connect(socket_path)
    :ok = handshake(conn)
    :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))

    assert_receive {:session_started, session, opts}
    handler = Keyword.fetch!(opts, :companion)
    # Listening frame → the handler is past bind and looping.
    assert {:ok, _line} = recv_line(conn)
    wait_until(fn -> LocalVoiceSocket.active_clients(socket) == {:ok, 1} end)
    session_ref = WatchedProcess.monitor!(session)

    # The root-cause scenario: the reader handler dies mid-call.
    Process.exit(handler, :kill)

    # Socket ownership was transferred to the handler (controlling_process), so
    # its death closes the fd and the peer reads EOF promptly — the exact leak
    # that used to wedge the pet on a silent dead pipe.
    assert {:error, :closed} = :gen_tcp.recv(conn, 0, 2_000)

    # The listener's monitor decrements the count AND tears down the session that
    # was still bound to the dead handler.
    wait_until(fn -> LocalVoiceSocket.active_clients(socket) == {:ok, 0} end)
    assert_receive {:DOWN, ^session_ref, :process, ^session, :normal}
  end

  # A client that reads nothing while its call writes to it: the handler's write
  # waits out the send bound, fails, and the handler ends the call, instead of
  # blocking in that write for good with its reads stopped and the session open.
  test "a client that stops reading ends its call at the send bound" do
    %{socket: socket, socket_path: socket_path} =
      start_unlinked_session_socket(send_timeout_ms: 200)

    {:ok, conn} = connect(socket_path)
    :ok = handshake(conn)
    :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))
    assert_receive {:session_started, session, opts}
    handler = Keyword.fetch!(opts, :companion)
    assert {:ok, _listening} = recv_line(conn)
    session_ref = WatchedProcess.monitor!(session)
    # Far past any socket buffer, and the client reads none of it.
    caption = %{type: "caption", speaker: "assistant", delta: String.duplicate("a", 64_000)}

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        for _ <- 1..100, do: send(handler, {:realtime, caption})
        assert_receive {:DOWN, ^session_ref, :process, ^session, :normal}, @call_end_bound_ms
        wait_until(fn -> LocalVoiceSocket.active_clients(socket) == {:ok, 0} end)
      end)

    assert log =~ "its client read nothing for the send bound"
    :gen_tcp.close(conn)
  end

  test "a v1 companion on a Live-configured daemon is refused before any session starts", %{
    socket_path: socket_path
  } do
    put_realtime_env(engine: "openai_live")

    {:ok, conn} = connect(socket_path)
    :ok = handshake(conn, 1)
    :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))

    assert {:ok, line} = recv_line(conn)

    # The exact frame the pet decodes: `min_version` here is the version the
    # ENGINE requires (2), not the handshake floor the daemon advertises (1).
    assert Jason.decode!(String.trim(line)) == %{
             "type" => "error",
             "reason" => "unsupported_protocol_version",
             "kind" => "update_required",
             "direction" => "client_too_old",
             "client_version" => 1,
             "min_version" => 2,
             "max_version" => 7,
             "required_for" => "openai_live"
           }

    # Refused BEFORE the session starts — a Live call must never begin (and bill)
    # for a companion that cannot render it.
    refute_receive {:session_started, _session, _opts}, 100
    assert {:error, :closed} = :gen_tcp.recv(conn, 0, 1_000)
  end

  test "a v2 companion runs a Live call", %{socket_path: socket_path} do
    put_realtime_env(engine: "openai_live")

    {:ok, conn} = connect(socket_path)
    :ok = handshake(conn, 2)
    :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))

    assert_receive {:session_started, _session, _opts}
    assert {:ok, line} = recv_line(conn)
    assert %{"type" => "state", "state" => "listening"} = Jason.decode!(String.trim(line))

    :gen_tcp.close(conn)
  end

  test "a v1 companion still runs the Realtime engine", %{socket_path: socket_path} do
    put_realtime_env(engine: "openai_realtime")

    {:ok, conn} = connect(socket_path)
    :ok = handshake(conn, 1)
    :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))

    assert_receive {:session_started, _session, _opts}
    assert {:ok, line} = recv_line(conn)
    assert %{"type" => "state", "state" => "listening"} = Jason.decode!(String.trim(line))

    :gen_tcp.close(conn)
  end

  test "a v2 companion runs the Realtime engine", %{socket_path: socket_path} do
    put_realtime_env(engine: "openai_realtime")

    {:ok, conn} = connect(socket_path)
    :ok = handshake(conn, 2)
    :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))

    assert_receive {:session_started, _session, _opts}
    assert {:ok, line} = recv_line(conn)
    assert %{"type" => "state", "state" => "listening"} = Jason.decode!(String.trim(line))

    :gen_tcp.close(conn)
  end

  test "task_cancel is refused under the Realtime engine", %{socket_path: socket_path} do
    put_realtime_env(engine: "openai_realtime")

    {:ok, conn} = connect(socket_path)
    :ok = handshake(conn, 2)
    :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))

    assert_receive {:session_started, session, _opts}
    assert {:ok, _line} = recv_line(conn)
    :ok = observe(session)

    :ok = :gen_tcp.send(conn, ~s({"type":"task_cancel","delegation_id":"dg_1"}\n))

    assert {:ok, line} = recv_line(conn)

    assert %{"type" => "error", "reason" => "unsupported_by_engine"} =
             Jason.decode!(String.trim(line))

    assert {:error, :closed} = :gen_tcp.recv(conn, 0, 1_000)
    # The Realtime session never sees a cancel it has no vocabulary for.
    refute_received {:cancelled_task, "dg_1"}
  end

  test "task_cancel reaches the session under the live engine", %{socket_path: socket_path} do
    put_realtime_env(engine: "openai_live")

    {:ok, conn} = connect(socket_path)
    :ok = handshake(conn, 2)
    :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))

    assert_receive {:session_started, session, _opts}
    assert {:ok, _line} = recv_line(conn)

    :ok = :gen_tcp.send(conn, ~s({"type":"task_cancel","delegation_id":"dg_1"}\n))
    wait_until(fn -> Agent.get(session, &Map.get(&1, :cancelled_task)) == "dg_1" end)

    # The connection stays open: cancelling a task does not end the call.
    assert {:error, :timeout} = recv_line(conn, 50)

    :gen_tcp.close(conn)
  end

  # M70: Grok is a task engine, so its delegations are cancellable the same way.
  test "task_cancel reaches the session under the Grok engine", %{socket_path: socket_path} do
    put_realtime_env(engine: "xai_realtime")
    {conn, session} = start_grok_call(socket_path)
    :ok = observe(session)

    :ok = :gen_tcp.send(conn, ~s({"type":"task_cancel","delegation_id":"dg_1"}\n))
    assert_receive {:cancelled_task, "dg_1"}

    # Cancelling a task does not end the call: the next frame still lands.
    :ok = :gen_tcp.send(conn, progress_frame("p1", 0, true))
    assert_receive {:playback_progress, "p1", 0, true}

    :gen_tcp.close(conn)
  end

  # M70, wire v3: Grok's playback feedback is v3, so an older companion is
  # refused at call_start with the GROK minimum, before a paid session opens.
  test "a v1 or v2 companion on a Grok-configured daemon is refused before any session starts",
       %{socket_path: socket_path} do
    put_realtime_env(engine: "xai_realtime")

    for version <- [1, 2] do
      {:ok, conn} = connect(socket_path)
      :ok = handshake(conn, version)
      :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))

      assert {:ok, line} = recv_line(conn)

      assert Jason.decode!(String.trim(line)) == %{
               "type" => "error",
               "reason" => "unsupported_protocol_version",
               "kind" => "update_required",
               "direction" => "client_too_old",
               "client_version" => version,
               "min_version" => 3,
               "max_version" => 7,
               "required_for" => "xai_realtime"
             }

      assert {:error, :closed} = :gen_tcp.recv(conn, 0, 1_000)
    end

    # A started session announces itself before the handler writes anything,
    # so by the refusal it would already be here.
    refute_received {:session_started, _session, _opts}
  end

  test "a v3 companion runs a Grok call", %{socket_path: socket_path} do
    put_realtime_env(engine: "xai_realtime")
    {conn, _session} = start_grok_call(socket_path)

    :gen_tcp.close(conn)
  end

  # M87 Phase 2, wire v4: the Mac's socket may speak v4, the hello's camera flag
  # included, but the Mac's camera came with v6 (M117). A `camera` from an
  # older Mac is the client's bug: refused with unsupported_by_endpoint, and
  # the connection closes.
  test "a v4 companion runs a Live call, and its camera is refused", %{
    socket_path: socket_path
  } do
    put_realtime_env(engine: "openai_live")

    {:ok, conn} = connect(socket_path)
    :ok = :gen_tcp.send(conn, ~s({"type":"client_hello","protocol_version":4,"camera":true}\n))
    assert {:ok, line} = recv_line(conn)
    assert %{"type" => "server_hello", "max_version" => 7} = Jason.decode!(String.trim(line))

    :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))
    assert_receive {:session_started, _session, _opts}
    assert {:ok, line} = recv_line(conn)
    assert %{"type" => "state", "state" => "listening"} = Jason.decode!(String.trim(line))

    :ok = :gen_tcp.send(conn, ~s({"type":"camera","on":true}\n))
    assert {:ok, line} = recv_line(conn)

    assert %{"type" => "error", "reason" => "unsupported_by_endpoint"} =
             Jason.decode!(String.trim(line))

    assert {:error, :closed} = :gen_tcp.recv(conn, 0, 1_000)
  end

  # M117, wire v6: the Mac shows its camera or a screen on a task engine when
  # its hello said it has them, and its stills ride the wire as `frame`.
  test "a v6 Mac shows its screen, and its stills reach the session", %{
    socket_path: socket_path
  } do
    put_realtime_env(engine: "openai_live")
    {conn, session} = start_mac_call(socket_path)
    observe(session)

    :ok = :gen_tcp.send(conn, ~s({"type":"screen","on":true}\n))
    assert_receive {:sharing, :screen}

    :ok = :gen_tcp.send(conn, frame_line("screen", @still) <> "\n")
    assert_receive {:frame, %{source: :screen, mime_type: "image/jpeg", data: @still}}

    :ok = :gen_tcp.send(conn, ~s({"type":"camera","on":true}\n))
    assert_receive {:sharing, :camera}

    :gen_tcp.close(conn)
  end

  # The line cap is sized from the frame's bound: a JPEG at 60 KiB whose
  # base64 has every `/` escaped, as Apple's JSON encoder writes it, is read
  # whole; a line past the cap is still refused.
  test "a frame line at its bound is read whole; a longer line is refused", %{
    socket_path: socket_path
  } do
    put_realtime_env(engine: "openai_live")
    {conn, session} = start_mac_call(socket_path)
    observe(session)
    :ok = :gen_tcp.send(conn, ~s({"type":"camera","on":true}\n))
    assert_receive {:sharing, :camera}

    # `0xFF` bytes are `/` in base64, the worst case for an escaping encoder.
    largest = <<0xFF, 0xD8, 0xFF>> <> :binary.copy(<<0xFF>>, Protocol.frame_max_jpeg_bytes() - 3)
    line = String.replace(frame_line("camera", largest), "/", "\\/")
    assert byte_size(line) > 2 * Protocol.frame_max_jpeg_bytes()

    :ok = :gen_tcp.send(conn, line <> "\n")
    assert_receive {:frame, %{source: :camera, data: ^largest}}

    :ok = :gen_tcp.send(conn, :binary.copy("x", Protocol.max_line_bytes() + 1))
    assert {:ok, error} = recv_line(conn)
    assert %{"type" => "error", "reason" => "line_too_large"} = Jason.decode!(error)
  end

  # M119, wire v7: a Mac whose hello says it has the window picker asks for
  # the list and a window on a task engine; the session is told the call
  # asked for it, and the asks reach it.
  test "a v7 Mac with the picker asks for windows, and its asks reach the session", %{
    socket_path: socket_path
  } do
    put_realtime_env(engine: "openai_live")
    {conn, session, opts} = start_picker_call(socket_path, true)
    assert Keyword.fetch!(opts, :window_control)
    observe(session)

    :ok = :gen_tcp.send(conn, ~s({"type":"window_list"}\n))
    assert_receive {:window_control, :list}

    :ok = :gen_tcp.send(conn, ~s({"type":"window_control","on":true,"window_id":"3-2"}\n))
    assert_receive {:window_control, {:on, "3-2"}}

    :ok = :gen_tcp.send(conn, ~s({"type":"window_control","on":false}\n))
    assert_receive {:window_control, :off}

    :gen_tcp.close(conn)
  end

  # A v7 hello without the flag is a Mac without the picker: the session is
  # told so, and an ask is the client's bug, refused and closed.
  test "a v7 Mac without the picker is never offered it, and its ask is refused", %{
    socket_path: socket_path
  } do
    put_realtime_env(engine: "openai_live")
    {conn, _session, opts} = start_picker_call(socket_path, nil)
    refute Keyword.fetch!(opts, :window_control)

    :ok = :gen_tcp.send(conn, ~s({"type":"window_list"}\n))
    assert {:ok, line} = recv_line(conn)

    assert %{"type" => "error", "reason" => "unsupported_by_endpoint"} =
             Jason.decode!(String.trim(line))

    assert {:error, :closed} = :gen_tcp.recv(conn, 0, 1_000)
  end

  test "a hello whose window_control flag is not a boolean is refused", %{
    socket_path: socket_path
  } do
    {:ok, conn} = connect(socket_path)

    :ok =
      :gen_tcp.send(conn, ~s({"type":"client_hello","protocol_version":7,"window_control":1}\n))

    assert {:ok, line} = recv_line(conn)

    assert %{"type" => "error", "reason" => "invalid_window_control"} =
             Jason.decode!(String.trim(line))

    assert {:error, :closed} = :gen_tcp.recv(conn, 0, 1_000)
  end

  test "a hello whose camera flag is not a boolean is refused", %{socket_path: socket_path} do
    {:ok, conn} = connect(socket_path)
    :ok = :gen_tcp.send(conn, ~s({"type":"client_hello","protocol_version":4,"camera":"yes"}\n))

    assert {:ok, line} = recv_line(conn)
    assert %{"type" => "error", "reason" => "invalid_camera"} = Jason.decode!(String.trim(line))
    assert {:error, :closed} = :gen_tcp.recv(conn, 0, 1_000)
  end

  test "a v3 companion still runs both OpenAI engines", %{socket_path: socket_path} do
    for engine <- ~w(openai_realtime openai_live) do
      put_realtime_env(engine: engine)

      {:ok, conn} = connect(socket_path)
      :ok = handshake(conn, 3)
      :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))

      assert_receive {:session_started, _session, _opts}
      assert {:ok, line} = recv_line(conn)
      assert %{"type" => "state", "state" => "listening"} = Jason.decode!(String.trim(line))

      :gen_tcp.close(conn)
    end
  end

  test "playback_progress reaches the session under the Grok engine", %{
    socket_path: socket_path
  } do
    put_realtime_env(engine: "xai_realtime")
    {conn, session} = start_grok_call(socket_path)
    :ok = observe(session)

    :ok = :gen_tcp.send(conn, progress_frame("p1", 420, false))
    assert_receive {:playback_progress, "p1", 420, false}

    # Reporting progress does not end the call: the next report still lands.
    :ok = :gen_tcp.send(conn, progress_frame("p1", 870, true))
    assert_receive {:playback_progress, "p1", 870, true}

    :gen_tcp.close(conn)
  end

  test "a playback_progress the session refuses closes the connection with its reason", %{
    socket_path: socket_path
  } do
    put_realtime_env(engine: "xai_realtime")
    {conn, _session} = start_grok_call(socket_path)

    :ok = :gen_tcp.send(conn, progress_frame("p404", 10, false))

    assert {:ok, line} = recv_line(conn)

    assert Jason.decode!(String.trim(line)) == %{
             "type" => "error",
             "reason" => "unknown_playback"
           }

    assert {:error, :closed} = :gen_tcp.recv(conn, 0, 1_000)
  end

  test "playback_progress is refused under both OpenAI engines", %{socket_path: socket_path} do
    for engine <- ~w(openai_realtime openai_live) do
      put_realtime_env(engine: engine)

      {:ok, conn} = connect(socket_path)
      :ok = handshake(conn, 3)
      :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))

      assert_receive {:session_started, session, _opts}
      assert {:ok, _listening} = recv_line(conn)
      :ok = observe(session)

      :ok = :gen_tcp.send(conn, progress_frame("p1", 420, false))

      assert {:ok, line} = recv_line(conn)

      assert Jason.decode!(String.trim(line)) == %{
               "type" => "error",
               "reason" => "unsupported_by_engine"
             }

      assert {:error, :closed} = :gen_tcp.recv(conn, 0, 1_000)
      # The OpenAI sessions have no playback ids to report against.
      refute_received {:playback_progress, _id, _played_ms, _drained?}
    end
  end

  # One call per home (`CallLease`): the second connection's session is refused
  # before it exists, the refusal names the endpoint holding the call, and it is
  # terminal like every error on this wire.
  @tag :capture_log
  test "a second call_start while a Live call is up is refused with call_in_progress" do
    put_realtime_env(engine: "openai_live")
    registry = :"rt_calls_#{System.unique_integer([:positive])}"
    start_supervised!({CallRegistry, name: registry})
    socket_path = start_live_socket(registry)

    {:ok, first} = connect(socket_path)
    :ok = handshake(first, 2)
    :ok = :gen_tcp.send(first, ~s({"type":"call_start"}\n))
    wait_until(fn -> CallRegistry.active(registry) != :none end)
    {:ok, %{session: session}} = CallRegistry.active(registry)

    # The first call listens from the moment it is accepted.
    assert {:ok, listening} = recv_line(first)
    assert Jason.decode!(String.trim(listening)) == %{"type" => "state", "state" => "listening"}

    {:ok, second} = connect(socket_path)
    :ok = handshake(second, 2)
    :ok = :gen_tcp.send(second, ~s({"type":"call_start"}\n))

    assert {:ok, line} = recv_line(second)

    assert Jason.decode!(String.trim(line)) == %{
             "type" => "error",
             "reason" => Protocol.call_in_progress(),
             "held_by" => "desktop"
           }

    assert {:error, :closed} = :gen_tcp.recv(second, 0, 1_000)

    # The call that was up is untouched, and its connection still open.
    assert {:ok, %{session: ^session}} = CallRegistry.active(registry)
    assert Process.alive?(session)
    assert {:error, :timeout} = recv_line(first, 50)

    # Hanging up settles the call and frees the daemon for the next one.
    :gen_tcp.close(first)
    wait_until(fn -> CallRegistry.active(registry) == :none end)
  end

  # Starts a socket whose sessions are UNLINKED from their handler (Agent.start,
  # not start_link), matching production where the DynamicSupervisor owns the
  # session. A link would let a kill on one side cascade to the other and mask
  # the very monitor/teardown paths these tests exercise.
  defp start_unlinked_session_socket(extra_opts \\ []) do
    socket_path =
      Path.join(
        System.tmp_dir!(),
        "fermix-realtime-down-#{System.unique_integer([:positive])}.sock"
      )

    {:ok, task_sup} =
      Task.Supervisor.start_link(name: :"rt_down_tasks_#{System.unique_integer([:positive])}")

    test_pid = self()

    session_starter = fn opts ->
      {:ok, pid} = Agent.start(fn -> %{opts: opts} end)
      send(test_pid, {:session_started, pid, opts})
      {:ok, pid}
    end

    {:ok, socket} =
      LocalVoiceSocket.start_link(
        [
          socket_path: socket_path,
          task_supervisor: task_sup,
          session_guard: start_guard!(task_sup),
          session_starter: session_starter,
          session_module: FakeSession,
          name: :"rt_down_socket_#{System.unique_integer([:positive])}"
        ] ++ extra_opts
      )

    on_exit(fn ->
      stop_socket(socket)
      FermixTestSupport.SafeRm.rm(socket_path)
    end)

    %{socket: socket, socket_path: socket_path}
  end

  # A listener of its own, so a test can bind a session double other than the
  # module-wide `FakeSession`. Returns the socket path; the session pid and its
  # opts arrive as `{:session_started, pid, opts}`.
  defp start_socket_with(session_module, label) do
    unique = System.unique_integer([:positive])
    socket_path = Path.join(System.tmp_dir!(), "fermix-realtime-#{label}-#{unique}.sock")
    {:ok, task_sup} = Task.Supervisor.start_link(name: :"rt_socket_#{label}_tasks_#{unique}")
    test_pid = self()

    session_starter = fn opts ->
      {:ok, pid} = Agent.start_link(fn -> %{opts: opts} end)
      send(test_pid, {:session_started, pid, opts})
      {:ok, pid}
    end

    {:ok, socket} =
      LocalVoiceSocket.start_link(
        socket_path: socket_path,
        task_supervisor: task_sup,
        session_guard: start_guard!(task_sup),
        session_starter: session_starter,
        session_module: session_module,
        name: :"rt_socket_#{label}_#{unique}"
      )

    on_exit(fn ->
      stop_socket(socket)
      FermixTestSupport.SafeRm.rm(socket_path)
    end)

    socket_path
  end

  # A listener whose sessions are real Live sessions under a `SessionSupervisor`,
  # as the default starter starts them, with a provider that never answers.
  defp start_live_socket(registry) do
    unique = System.unique_integer([:positive])
    socket_path = Path.join(System.tmp_dir!(), "fermix-realtime-live-#{unique}.sock")
    sessions = start_supervised!({SessionSupervisor, name: :"rt_live_sessions_#{unique}"})

    live_opts = [
      engine_module: LiveSessionServer,
      config: Config.normalize(enabled: true, engine: "openai_live", model: "gpt-live-1"),
      api_key: "sk-test",
      live_client: QuietLiveClient,
      voice_bridge: QuietBridge,
      prompt: "# LIVE.md",
      call_registry: registry,
      call_lease: CallLeases.own!(),
      close_deadline_ms: 10
    ]

    starter = fn opts ->
      SessionSupervisor.start_session(
        sessions,
        opts
        |> Keyword.drop([:session_supervisor])
        |> Keyword.merge(live_opts)
        |> Keyword.put(:session_scope, "voice_live:#{System.unique_integer([:positive])}")
      )
    end

    task_sup = start_supervised!({Task.Supervisor, []}, id: :"rt_live_tasks_#{unique}")

    {:ok, socket} =
      LocalVoiceSocket.start_link(
        socket_path: socket_path,
        task_supervisor: task_sup,
        session_guard: start_guard!(task_sup),
        session_starter: starter,
        name: :"rt_live_socket_#{unique}"
      )

    on_exit(fn ->
      stop_socket(socket)
      FermixTestSupport.SafeRm.rm(socket_path)
    end)

    socket_path
  end

  # The session guard a listener binds its calls' sessions to, named for this
  # test alone.
  defp start_guard!(task_sup) do
    name = :"rt_guard_#{System.unique_integer([:positive])}"
    start_supervised!({SessionGuard, name: name, task_supervisor: task_sup}, id: name)
    name
  end

  defp connect(socket_path) do
    :gen_tcp.connect(
      {:local, String.to_charlist(socket_path)},
      0,
      [:binary, {:active, false}],
      1_000
    )
  end

  # Completes the mandatory handshake and consumes the daemon's server_hello
  # reply so the following events dispatch instead of tripping the hello gate.
  defp handshake(conn, version \\ 1) do
    :ok = :gen_tcp.send(conn, ~s({"type":"client_hello","protocol_version":#{version}}\n))
    assert {:ok, line} = recv_line(conn)

    assert %{"type" => "server_hello", "min_version" => 1, "max_version" => 7} =
             Jason.decode!(String.trim(line))

    :ok
  end

  # A v3 companion's call on the module-wide listener, up to its `listening`.
  defp start_grok_call(socket_path) do
    {:ok, conn} = connect(socket_path)
    :ok = handshake(conn, 3)
    :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))

    assert_receive {:session_started, session, _opts}
    assert {:ok, line} = recv_line(conn)
    assert %{"type" => "state", "state" => "listening"} = Jason.decode!(String.trim(line))

    {conn, session}
  end

  # The Mac's call at v6, its hello saying it has a camera and shares a
  # screen, up to its `listening`.
  defp start_mac_call(socket_path) do
    {:ok, conn} = connect(socket_path)

    :ok =
      :gen_tcp.send(
        conn,
        ~s({"type":"client_hello","protocol_version":6,"camera":true,"screen":true}\n)
      )

    assert {:ok, line} = recv_line(conn)
    assert %{"type" => "server_hello", "max_version" => 7} = Jason.decode!(String.trim(line))
    :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))

    assert_receive {:session_started, session, _opts}
    assert {:ok, line} = recv_line(conn)
    assert %{"type" => "state", "state" => "listening"} = Jason.decode!(String.trim(line))

    {conn, session}
  end

  # The Mac's call at v7, its hello carrying the picker flag as given (`nil`
  # leaves it out), up to its `listening`; returns the session's start opts.
  defp start_picker_call(socket_path, picker) do
    {:ok, conn} = connect(socket_path)

    hello =
      %{"type" => "client_hello", "protocol_version" => 7, "window_control" => picker}
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    :ok = :gen_tcp.send(conn, Jason.encode!(hello) <> "\n")
    assert {:ok, line} = recv_line(conn)
    assert %{"type" => "server_hello", "max_version" => 7} = Jason.decode!(String.trim(line))
    :ok = :gen_tcp.send(conn, ~s({"type":"call_start"}\n))

    assert_receive {:session_started, session, opts}
    assert {:ok, line} = recv_line(conn)
    assert %{"type" => "state", "state" => "listening"} = Jason.decode!(String.trim(line))

    {conn, session, opts}
  end

  defp frame_line(source, jpeg) do
    Jason.encode!(%{
      type: "frame",
      source: source,
      jpeg: Base.encode64(jpeg),
      width: 1_280,
      height: 800
    })
  end

  # Puts this test in the session double's state, so what the double is told
  # arrives here as a message.
  defp observe(session) do
    test_pid = self()
    Agent.update(session, &Map.put(&1, :observer, test_pid))
  end

  defp progress_frame(playback_id, played_ms, drained?) do
    Jason.encode!(%{
      type: "playback_progress",
      playback_id: playback_id,
      played_ms: played_ms,
      drained: drained?
    }) <> "\n"
  end

  defp put_realtime_env(config) do
    previous = Application.get_env(:fermix_core, :realtime, [])
    Application.put_env(:fermix_core, :realtime, config)
    on_exit(fn -> Application.put_env(:fermix_core, :realtime, previous) end)
    :ok
  end

  # `count` newline-delimited frames, however the peer's writes were coalesced.
  defp recv_lines(conn, count, timeout \\ 1_000, acc \\ "") do
    lines = String.split(acc, "\n")

    if length(lines) > count do
      {:ok, Enum.take(lines, count)}
    else
      case :gen_tcp.recv(conn, 0, timeout) do
        {:ok, bytes} -> recv_lines(conn, count, timeout, acc <> bytes)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp recv_line(conn, timeout \\ 1_000, acc \\ "") do
    case :binary.match(acc, "\n") do
      {newline, 1} ->
        <<line::binary-size(newline), _newline::binary-size(1), _rest::binary>> = acc
        {:ok, line}

      :nomatch ->
        case :gen_tcp.recv(conn, 0, timeout) do
          {:ok, bytes} -> recv_line(conn, timeout, acc <> bytes)
          {:error, reason} -> {:error, reason}
        end
    end
  end

  # A bounded eventually for an arrival: 10 s, so a busy runner's slow
  # scheduling is never read as the condition failing.
  @wait_until_ms 10_000
  @wait_until_step_ms 10

  defp wait_until(fun), do: wait_until(fun, div(@wait_until_ms, @wait_until_step_ms))

  defp wait_until(fun, attempts) when attempts > 0 do
    if fun.() do
      :ok
    else
      Process.sleep(@wait_until_step_ms)
      wait_until(fun, attempts - 1)
    end
  end

  defp wait_until(_fun, 0), do: flunk("condition did not become true within #{@wait_until_ms} ms")

  defp stop_socket(socket) do
    if Process.alive?(socket) do
      GenServer.stop(socket)
    end
  catch
    :exit, _reason -> :ok
  end
end
