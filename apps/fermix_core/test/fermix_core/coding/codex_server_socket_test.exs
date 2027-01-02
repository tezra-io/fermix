defmodule FermixCore.Coding.CodexServerSocketTest do
  @moduledoc "The WebSocket over a Unix socket that leads to Codex's shared server."
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.CodexServerSocket
  alias FermixTestSupport.CodexTerminals
  alias FermixTestSupport.SafeRm

  setup do
    %{home: CodexTerminals.home!()}
  end

  defp open!(path, opts \\ []) do
    assert {:ok, socket} = CodexServerSocket.open(path, opts)
    assert {:ok, socket, [:upgraded]} = next(socket)
    {socket, CodexTerminals.connection!()}
  end

  # What the next messages of the connection say, once one says something.
  defp next(socket) do
    port = Mint.HTTP.get_socket(socket.conn)
    assert_receive message when elem(message, 1) == port, 10_000

    case CodexServerSocket.stream(socket, message) do
      {:ok, socket, []} -> next(socket)
      said -> said
    end
  end

  describe "the way to the socket" do
    test "is the link in the Codex home, read each time", ctx do
      assert CodexServerSocket.find(ctx.home) == :none
      path = CodexTerminals.serve!(ctx.home)
      assert CodexServerSocket.find(ctx.home) == {:ok, path}

      # A link that Codex wrote from the folder it is in, and a socket with no link.
      CodexTerminals.link!(ctx.home, Path.join("..", Path.basename(path)))
      assert CodexServerSocket.find(ctx.home) == {:ok, path}
      link = Path.join(ctx.home, "app-server-control/app-server-control.sock")
      SafeRm.rm!(link)
      File.rename!(path, link)
      assert CodexServerSocket.find(ctx.home) == {:ok, link}
    end

    test "is none where the link leads nowhere, or nobody listens", ctx do
      CodexTerminals.link!(ctx.home, Path.join(ctx.home, "nowhere"))
      assert CodexServerSocket.find(ctx.home) == :none
      assert CodexServerSocket.open(Path.join(ctx.home, "nowhere")) == :none

      # A server that was killed leaves its socket behind.
      path = Path.join(ctx.home, "left")
      {:ok, listener} = :gen_tcp.listen(0, ip: {:local, path})
      :ok = :gen_tcp.close(listener)
      CodexTerminals.link!(ctx.home, path)
      assert CodexServerSocket.find(ctx.home) == {:ok, path}
      assert CodexServerSocket.open(path) == :none
    end

    test "is refused where the socket is another account's, or its path is too long", ctx do
      path = CodexTerminals.serve!(ctx.home)

      stat = fn
        ^path -> {:ok, %{uid: 2}}
        _home -> {:ok, %{uid: 1}}
      end

      assert CodexServerSocket.find(ctx.home, stat: stat) == {:error, :not_the_owners}
      long = Path.join(ctx.home, String.duplicate("s", 103))
      File.touch!(long)
      CodexTerminals.link!(ctx.home, long)
      assert CodexServerSocket.find(ctx.home) == {:error, :path_too_long}
    end
  end

  describe "the connection" do
    test "is a WebSocket at the root of localhost, with nothing compressed", ctx do
      {_socket, _connection} = ctx.home |> CodexTerminals.serve!() |> open!()
      assert_receive {:codex_door, _door, %{path: "/", headers: headers}}
      assert {"host", "localhost"} in headers
      assert List.keyfind(headers, "sec-websocket-extensions", 0) == nil
    end

    test "carries one message in each text, both ways, and answers a ping", ctx do
      {socket, connection} = ctx.home |> CodexTerminals.serve!() |> open!()
      assert {:ok, socket} = CodexServerSocket.send_json(socket, %{"method" => "initialized"})
      assert CodexTerminals.called!(connection, "initialized") == %{"method" => "initialized"}
      CodexTerminals.push(connection, [{:text, "one"}, {:ping, "still there?"}, {:text, "two"}])
      assert {socket, ["one", "two"]} = collected(socket, 2)
      assert_receive {:codex_control, ^connection, :pong, "still there?"}, 10_000
      assert CodexServerSocket.stream(socket, :another_message) == :unknown
      assert CodexServerSocket.close(socket) == :ok
      assert CodexTerminals.over!(connection) == :ok
    end

    defp collected(socket, count, said \\ []) do
      assert {:ok, socket, more} = next(socket)
      said = said ++ more
      if length(said) < count, do: collected(socket, count, said), else: {socket, said}
    end

    test "is over when the server ends it, says no text or says too much", ctx do
      path = CodexTerminals.serve!(ctx.home)
      {socket, connection} = open!(path)
      CodexTerminals.hang_up(connection)
      assert {:down, :closed, []} = next(socket)

      {socket, connection} = open!(path)
      CodexTerminals.push(connection, [{:binary, <<1, 2, 3>>}])
      assert {:down, :not_a_websocket, []} = next(socket)

      {socket, connection} = open!(path, most_bytes: 1_000)
      CodexTerminals.push(connection, [{:text, String.duplicate("a", 900)}])
      assert {:ok, socket, [_whole]} = next(socket)
      CodexTerminals.push(connection, [{:text, String.duplicate("a", 1_001)}])
      assert {:down, :too_large, []} = next(socket)
    end

    test "is none where the server refuses a WebSocket", ctx do
      path = CodexTerminals.serve!(ctx.home, answer: 403)
      assert {:ok, socket} = CodexServerSocket.open(path)
      assert {:down, {:upgrade_refused, 403}, []} = next(socket)
      assert CodexServerSocket.close(socket) == :ok
    end
  end
end
