defmodule FermixCore.Coding.TerminalDoorTest do
  @moduledoc """
  Where a CLI the owner runs in a terminal asks Fermix for an approval: who is
  heard, how what its source says goes back, and the life of the socket file.
  """
  # async: false: a test counts how often the whole log says a thing.
  use ExUnit.Case, async: false

  import Bitwise
  import ExUnit.CaptureLog

  alias FermixCore.Coding.Executor.TerminalDoor
  alias FermixCore.Coding.Executor.TerminalDoorRouter
  alias FermixCore.Coding.Executor.TerminalDoorTransport
  alias FermixCore.SocketPath
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.TelemetryCapture
  alias FermixTestSupport.TerminalSource
  alias FermixTestSupport.WatchedProcess

  @path "/permission-request"
  @body_bytes 4_194_304
  # The bound on one exchange with the door, on a busy runner.
  @answer_ms 10_000
  # The bound on a connection the door has no room for, which it holds for five seconds.
  @full_ms 30_000

  # A name as short as it can be: the socket's whole path has 103 bytes.
  setup do
    home = Path.join(System.tmp_dir!(), "td-#{System.unique_integer([:positive, :monotonic])}")
    SafeRm.mark!(home)
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    %{home: home, socket: TerminalDoor.socket_path(home)}
  end

  defp open(ctx, opts \\ []), do: start_supervised!({TerminalDoor, door(ctx.home) ++ opts})

  defp door(home, says \\ nil),
    do: [name: nil, fermix_home: home, source: TerminalSource.new(says)]

  defp connect(ctx),
    do: :gen_tcp.connect({:local, ctx.socket}, 0, [:binary, active: false], @answer_ms)

  # One request as its bytes, so a test chooses every header itself.
  defp ask(ctx, method, path, headers, body) do
    socket = send_request(ctx, method, path, headers, body)
    [head, body] = socket |> read("") |> String.split("\r\n\r\n", parts: 2)
    ["HTTP/1.1 " <> <<status::binary-size(3)>> <> _ | headers] = String.split(head, "\r\n")
    {String.to_integer(status), Enum.map(headers, &String.downcase/1), body}
  end

  defp ask(ctx, body), do: ask(ctx, "POST", @path, [], body)

  defp send_request(ctx, method, path, headers, body) do
    own = %{
      "host" => "localhost",
      "content-type" => "application/json",
      "content-length" => "#{byte_size(body)}",
      "connection" => "close"
    }

    lines = for {k, v} <- Map.merge(own, Map.new(headers)), v, do: "#{k}: #{v}\r\n"
    {:ok, socket} = connect(ctx)
    :ok = :gen_tcp.send(socket, ["#{method} #{path} HTTP/1.1\r\n", lines, "\r\n", body])
    socket
  end

  defp read(socket, read) do
    case :gen_tcp.recv(socket, 0, @answer_ms) do
      {:ok, more} -> read(socket, read <> more)
      {:error, :closed} -> read
    end
  end

  # A stand-in for time: the test hands the door its own message to try again.
  defp scheduled do
    test = self()
    [schedule: fn message, ms -> send(test, {:scheduled, message, ms}) end]
  end

  defp stop_listener(door), do: :ok = Supervisor.stop(:sys.get_state(door).listener)

  test "a request is its source's to answer, which has it whole", ctx do
    open(ctx)
    assert {200, headers, "{}"} = ask(ctx, ~s({"tool_name":"Bash"}))
    assert_received {:asked, _conn, %{"tool_name" => "Bash"}}
    assert "content-type: application/json; charset=utf-8" in headers
    # The largest request heard, whole.
    largest = ~s({"a":") <> String.duplicate("a", @body_bytes - 8) <> ~s("})
    assert byte_size(largest) == @body_bytes
    assert {200, _, "{}"} = ask(ctx, largest)
  end

  test "what is left to do is done once the answer is on its way, on its connection", ctx do
    test = self()
    left = fn how -> send(test, {:done, self(), how}) && :ok end
    start_supervised!({TerminalDoor, door(ctx.home, {:reply, %{"a" => 1}, left})})
    assert {200, _, ~s({"a":1})} = ask(ctx, "{}")
    assert_received {:asked, conn, %{}}
    assert_receive {:done, ^conn, :sent}
  end

  test "an answer that found nobody at the other end is known not to have been sent", ctx do
    test = self()
    left = fn how -> send(test, {:done, self(), how}) && :ok end
    start_supervised!({TerminalDoor, door(ctx.home, :when_told)})

    log =
      capture_log(fn ->
        socket = send_request(ctx, "POST", @path, [], "{}")
        assert_receive {:asked, conn, %{}}
        served = WatchedProcess.monitor!(conn)
        :ok = :gen_tcp.close(socket)
        send(conn, {:say, {:reply, %{"a" => 1}, left}})
        assert_receive {:done, ^conn, :unsent}
        assert_receive {:DOWN, ^served, :process, _, _}
      end)

    # A script that Claude Code ended is no fault of the door's.
    refute log =~ "[error]"
  end

  # The script prints only what comes with a 200.
  test "a source that has nothing to say is no answer", ctx do
    start_supervised!({TerminalDoor, door(ctx.home, :drop)})
    assert {503, _, answer} = ask(ctx, "{}")
    assert Jason.decode!(answer) == %{"error" => "Fermix has no answer."}
  end

  # The second is there to be read before the first has its answer.
  test "a connection asks once, and what comes behind its request is not read", ctx do
    start_supervised!({TerminalDoor, door(ctx.home, :when_told)})
    kept = [{"connection", "keep-alive"}]
    socket = send_request(ctx, "POST", @path, kept, "{}")
    assert_receive {:asked, conn, %{}}
    again = "POST #{@path} HTTP/1.1\r\nhost: localhost\r\ncontent-length: 2\r\n\r\n{}"
    :ok = :gen_tcp.send(socket, again)
    send(conn, {:say, {:reply, %{}, fn :sent -> :ok end}})
    assert [_, _] = String.split(read(socket, ""), "HTTP/1.1 200")
    refute_received {:asked, _, _}
  end

  test "it listens on a socket file that is the owner's alone, and nowhere else", ctx do
    assert ctx.socket == Path.join([ctx.home, "device", "terminal_door.sock"])
    # A folder that others could enter before is closed to them.
    File.mkdir_p!(Path.dirname(ctx.socket))
    File.chmod!(Path.dirname(ctx.socket), 0o755)
    door = open(ctx)

    assert {:ok, {:local, address}} = ThousandIsland.listener_info(:sys.get_state(door).listener)
    assert address == ctx.socket
    assert %{type: :other, mode: mode} = File.stat!(ctx.socket)
    assert (mode &&& 0o777) == 0o600
    assert (File.stat!(Path.dirname(ctx.socket)).mode &&& 0o777) == 0o700
    assert File.ls!(Path.dirname(ctx.socket)) == [Path.basename(ctx.socket)]
  end

  test "only a POST of its own size, of one JSON object, is heard", ctx do
    open(ctx)
    assert {404, _, _} = ask(ctx, "POST", "/", [], "{}")
    assert {404, _, _} = ask(ctx, "POST", @path <> "/more", [], "{}")

    for method <- ~w(GET DELETE OPTIONS) do
      assert {405, headers, _} = ask(ctx, method, @path, [], "")
      assert "allow: post" in headers
    end

    over = [{"content-length", "#{@body_bytes + 1}"}]
    assert {413, _, _} = ask(ctx, "POST", @path, over, "")
    assert_received {:refused, :too_large}
    unsaid = [{"content-length", nil}, {"transfer-encoding", "chunked"}]
    assert {411, _, _} = ask(ctx, "POST", @path, unsaid, "0\r\n\r\n")
    assert_received {:refused, :no_length}

    for body <- ["", "pears", "[]", ~s([{"a":1}]), ~s("{}"), "null", ~s({"a":), "{}{}"] do
      assert {400, _, answer} = ask(ctx, body)
      assert Jason.decode!(answer) == %{"error" => "Send one JSON object."}
      assert_received {:refused, :malformed}
    end

    # What asks at another address, or in another way, was no request.
    refute_received {:refused, _}
    refute_received {:asked, _, _}
  end

  test "a request whose body never all arrives is not one", ctx do
    open(ctx)
    socket = send_request(ctx, "POST", @path, [{"content-length", "3"}], "{}")
    :ok = :gen_tcp.shutdown(socket, :write)
    refute read(socket, "") =~ "200"
    assert {200, _, "{}"} = ask(ctx, "{}")

    # Nor is one that goes on past the size it said.
    long = Plug.Test.conn(:post, @path, String.duplicate(" ", @body_bytes) <> "{}")
    said = Plug.Conn.put_req_header(long, "content-length", "2")
    assert %{status: 408} = call_router(said)
    assert_received {:refused, :cut_short}
  end

  # In a process of its own: the router marks the one it runs in as sensitive.
  defp call_router(conn) do
    source = TerminalDoorRouter.init(source: TerminalSource.new())
    Task.await(Task.async(fn -> TerminalDoorRouter.call(conn, source) end), @answer_ms)
  end

  # A request may wait for hours once a person answers it, and one that is
  # still arriving waits here: neither the door nor another request does.
  test "a request that takes its time holds up neither the door nor another", ctx do
    door = open(ctx)
    socket = send_request(ctx, "POST", @path, [{"content-length", "2"}], "{")
    assert {200, _, "{}"} = ask(ctx, "{}")
    assert is_pid(:sys.get_state(door).listener)
    :ok = :gen_tcp.send(socket, "}")
    assert read(socket, "") =~ ~r{\AHTTP/1\.1 200 .*\r\n\r\n\{\}\z}s
  end

  # The gate itself is the kernel's to answer (`SocketPeerTest`), and a command
  # in the real sandbox asks at this door in `SocketReachTest`.
  # The server counts the connections of each of its acceptors by itself. One that comes
  # behind the last is held for a place, and is closed when none was free in five seconds.
  test "it has room for 64 connections at once, and for no more", ctx do
    start_supervised!({TerminalDoor, door(ctx.home, :when_told)})
    for _ <- 1..64, do: send_request(ctx, "POST", @path, [], "{}")
    conns = for _ <- 1..64, do: assert_receive({:asked, _conn, %{}})
    {:ok, late} = connect(ctx)
    assert {:error, :closed} = :gen_tcp.recv(late, 0, @full_ms)

    # A place is free again once one of them has its answer.
    [{:asked, conn, _} | others] = conns
    served = WatchedProcess.monitor!(conn)
    send(conn, {:say, :drop})
    assert_receive {:DOWN, ^served, :process, _, _}
    send_request(ctx, "POST", @path, [], "{}")
    assert_receive {:asked, last, %{}}, @answer_ms
    for {:asked, conn, _} <- [{:asked, last, %{}} | others], do: send(conn, {:say, :drop})
  end

  test "a peer that is not admitted is closed unanswered, and the log says why", ctx do
    TelemetryCapture.attach([[:thousand_island, :listener, :start]], local_port: ctx.socket)
    open(ctx)
    assert_receive {:telemetry, _event, _, %{transport_module: TerminalDoorTransport}}

    peers = Path.join(ctx.home, "peers.sock")
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {:local, peers}])
    {:ok, client} = connect(%{socket: peers})
    {:ok, server} = :gen_tcp.accept(listen, @answer_ms)

    assert {:ok, ^server} = TerminalDoorTransport.admitted(server, fn ^server -> :ok end)
    :ok = :gen_tcp.send(server, "heard")
    assert {:ok, "heard"} = :gen_tcp.recv(client, 0, @answer_ms)

    log =
      capture_log(fn ->
        refuse = fn ^server -> {:error, {:sandboxed, 4242}} end
        assert {:error, :closed} = TerminalDoorTransport.admitted(server, refuse)
      end)

    assert {:error, :closed} = :gen_tcp.recv(client, 0, @answer_ms)
    assert log =~ "The terminal door refused a connection: process 4242 runs sandboxed"

    # A peer the gate cannot judge is not answered either: on Linux its flag may
    # not be readable, or its process may be gone.
    for reason <- [{:no_new_privs_unreadable, 4242}, {:proc_status_unreadable, 4242, :enoent}] do
      {:ok, client} = connect(%{socket: peers})
      {:ok, server} = :gen_tcp.accept(listen, @answer_ms)

      log =
        capture_log(fn ->
          unsure = fn ^server -> {:error, reason} end
          assert {:error, :closed} = TerminalDoorTransport.admitted(server, unsure)
        end)

      assert {:error, :closed} = :gen_tcp.recv(client, 0, @answer_ms)
      assert log =~ "The terminal door refused a connection: its process could not be judged"
    end
  end

  test "a stopped door takes its file with it and hears nothing more", ctx do
    open(ctx)
    # One request is still arriving, and the stop does not wait for it.
    socket = send_request(ctx, "POST", @path, [{"content-length", "2"}], "{")
    :ok = stop_supervised(TerminalDoor)
    refute File.exists?(ctx.socket)
    assert {:error, :enoent} = connect(ctx)
    _ = :gen_tcp.close(socket)
  end

  test "a listener that dies takes the file with it, and comes back at the same one", ctx do
    door = open(ctx, scheduled())

    log =
      capture_log(fn ->
        stop_listener(door)
        assert_receive {:scheduled, retry, 1_000}
        refute File.exists?(ctx.socket)
        # Asked, it says why, and goes on as it was.
        assert {:error, _why} = TerminalDoor.ensure_listening(door)
        # Another's listener at the same place is not this door's.
        {:ok, other} = :gen_tcp.listen(0, ifaddr: {:local, ctx.socket})
        assert {:error, _why} = TerminalDoor.ensure_listening(door)
        :ok = :gen_tcp.close(other)
        refute_received {:scheduled, _, _}
        send(door, retry)
        assert :ok = TerminalDoor.ensure_listening(door)
      end)

    assert log =~ "no terminal can ask Fermix"
    assert {200, _, "{}"} = ask(ctx, "{}")
    assert (File.stat!(ctx.socket).mode &&& 0o777) == 0o600
  end

  # Its listener goes on, where no script can find it, and it hears of that only
  # when it is asked.
  test "a door whose file is taken away listens anew once it is asked", ctx do
    door = open(ctx, scheduled())
    listener = WatchedProcess.monitor!(:sys.get_state(door).listener)
    device = Path.dirname(ctx.socket)
    SafeRm.rm_rf!(device)
    assert :ok = TerminalDoor.ensure_listening(door)
    assert_receive {:DOWN, ^listener, :process, _, _}
    assert {200, _, "{}"} = ask(ctx, "{}")

    # Where it cannot, it says why and tries again by itself.
    SafeRm.rm_rf!(device)
    File.write!(device, "")

    capture_log(fn ->
      assert {:error, {:mkdir, _}} = TerminalDoor.ensure_listening(door)
      assert_receive {:scheduled, retry, 1_000}
      SafeRm.rm_rf!(device)
      send(door, retry)
      assert :ok = TerminalDoor.ensure_listening(door)
    end)
  end

  test "a door that gave up listens anew once it is asked", ctx do
    door = open(ctx, scheduled())
    :sys.replace_state(door, &%{&1 | left: 1})
    device = Path.dirname(ctx.socket)
    SafeRm.rm_rf!(device)
    File.write!(device, "")

    log =
      capture_log(fn ->
        stop_listener(door)
        assert_receive {:scheduled, last, 1_000}
        send(door, last)
        assert %{retry: nil, listener: nil} = :sys.get_state(door)
      end)

    assert log =~ "gave up"
    refute_received {:scheduled, _, _}
    SafeRm.rm_rf!(device)
    assert :ok = TerminalDoor.ensure_listening(door)
    assert {200, _, "{}"} = ask(ctx, "{}")
  end

  test "a door that cannot come back tries again ever more slowly, and says so once", ctx do
    door = open(ctx, scheduled())
    # A file where the folder was: nothing can listen there.
    SafeRm.rm_rf!(Path.dirname(ctx.socket))
    File.write!(Path.dirname(ctx.socket), "")

    log =
      capture_log(fn ->
        stop_listener(door)

        for ms <- [1_000, 2_000, 4_000, 8_000, 16_000, 32_000, 60_000, 60_000] do
          assert_receive {:scheduled, retry, ^ms}
          send(door, retry)
        end

        assert %{listener: nil} = :sys.get_state(door)
        assert {:error, {:mkdir, _}} = TerminalDoor.ensure_listening(door)
      end)

    assert [_, _] = String.split(log, "no terminal can ask Fermix")
  end

  test "a door that cannot listen does not start, and says why", ctx do
    Process.flag(:trap_exit, true)
    File.write!(Path.join(ctx.home, "device"), "")
    start = fn home -> TerminalDoor.start_link(door(home)) end
    assert {:error, {:mkdir, reason}} = start.(ctx.home)
    assert reason in [:eexist, :enotdir]

    deep = Path.join(ctx.home, String.duplicate("a", SocketPath.max_bytes()))
    assert {:error, {:path_too_long, bytes, limit}} = start.(deep)
    assert bytes == byte_size(TerminalDoor.socket_path(deep))
    assert limit == SocketPath.max_bytes()
    refute File.exists?(deep)
  end

  # A process killed outright removes nothing. Its listener is gone with it, so
  # nothing answers at the file, and the next door listens in its place.
  test "the file of a door that was killed leads nowhere, and the next replaces it", ctx do
    door =
      start_supervised!({TerminalDoor, door(ctx.home)}, restart: :temporary)

    listener = WatchedProcess.monitor!(:sys.get_state(door).listener)
    Process.exit(door, :kill)
    assert_receive {:DOWN, ^listener, :process, _, _}
    assert %{type: :other} = File.stat!(ctx.socket)
    assert {:error, :econnrefused} = connect(ctx)

    _ = stop_supervised(TerminalDoor)
    open(ctx)
    assert {200, _, "{}"} = ask(ctx, "{}")
  end

  test "what a killed door left is cleared, and what a door listens at is not", ctx do
    assert :ok = TerminalDoor.clear(ctx.home)

    door =
      start_supervised!({TerminalDoor, door(ctx.home)}, restart: :temporary)

    assert {:error, {:another_terminal_door_running, _}} = TerminalDoor.clear(ctx.home)
    listener = WatchedProcess.monitor!(:sys.get_state(door).listener)
    Process.exit(door, :kill)
    assert_receive {:DOWN, ^listener, :process, _, _}
    assert File.exists?(ctx.socket)
    assert :ok = TerminalDoor.clear(ctx.home)
    refute File.exists?(ctx.socket)
  end

  # A link there is not the door's, wherever it leads: a door that listened
  # through one would have its socket outside its own folder.
  test "a link at the file's place is replaced, and never gone through", ctx do
    File.mkdir_p!(Path.dirname(ctx.socket))
    away = Path.join(ctx.home, "away.sock")

    File.ln_s!(away, ctx.socket)
    open(ctx)
    assert %{type: :other} = File.lstat!(ctx.socket)
    assert {:error, :enoent} = File.lstat(away)
    assert {200, _, "{}"} = ask(ctx, "{}")
    :ok = stop_supervised(TerminalDoor)

    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {:local, away}])
    File.ln_s!(away, ctx.socket)
    open(ctx)
    assert %{type: :other} = File.lstat!(ctx.socket)
    assert {200, _, "{}"} = ask(ctx, "{}")
    assert {:error, :timeout} = :gen_tcp.accept(listen, 0)
    assert %{type: :other} = File.lstat!(away)
  end

  test "a plain file at the file's place is replaced", ctx do
    File.mkdir_p!(Path.dirname(ctx.socket))
    File.write!(ctx.socket, "pears")
    open(ctx)
    assert {200, _, "{}"} = ask(ctx, "{}")
  end

  # Two engines on one home, whichever of them came first.
  test "a door that another listens at is left alone, whatever becomes of this one", ctx do
    Process.flag(:trap_exit, true)
    waiting = open(ctx, scheduled())

    capture_log(fn ->
      stop_listener(waiting)
      assert_receive {:scheduled, retry, 1_000}
      send(self(), {:retry, retry})
    end)

    assert_received {:retry, retry}
    other = {TerminalDoor, door(ctx.home)}
    start_supervised!(Supervisor.child_spec(other, id: :other))
    socket = ctx.socket

    assert {:error, {:another_terminal_door_running, ^socket}} =
             TerminalDoor.start_link(door(ctx.home))

    # The one that lost its listener finds it taken, and stops with none.
    send(waiting, retry)
    assert_receive {:scheduled, _retry, 2_000}
    :ok = stop_supervised(TerminalDoor)
    assert {200, _, "{}"} = ask(ctx, "{}")
  end
end
