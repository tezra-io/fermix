defmodule FermixChannels.Desktop.TunnelDeflateTest do
  @moduledoc """
  A linked computer's side of packed Code lines: an app on this computer's
  own `companion.sock` and its `Desktop.Tunnel`, with a stand-in relay that
  shows what would go to the server, header and bytes, and plays the
  server's lines. Both ends over the real link are `Desktop.CodeDeflateTest`'s.
  """

  use ExUnit.Case, async: true

  @moduletag :capture_log

  alias FermixChannels.Companion.Endpoint
  alias FermixChannels.Desktop.Tunnel
  alias FermixTestSupport.SafeRm

  @arrival_ms 10_000
  @code %{"type" => "client_hello", "scope" => "code", "coding_v" => 2, "protocol_version" => 8}
  @code_hello ~s({"type":"coding_hello","coding_v":2,"targets":[]})
  @packed %{"channel" => 1, "z" => "deflate"}

  defmodule FakeRelay do
    @moduledoc false
    use GenServer

    def start_link(test), do: GenServer.start_link(__MODULE__, test)

    @impl true
    def init(test), do: {:ok, test}

    @impl true
    def handle_call(:open_channel, {tunnel, _tag}, test) do
      send(test, {:tunnel, tunnel})
      {:reply, {:ok, 1, self()}, test}
    end

    @impl true
    def handle_cast({:line, 1, _tunnel, header, bytes}, test) do
      send(test, {:to_server, header, bytes})
      {:noreply, test}
    end

    def handle_cast({:close_channel, 1, _tunnel}, test), do: {:noreply, test}
  end

  setup do
    suffix = System.unique_integer([:positive])
    socket = Path.join(System.tmp_dir!(), "fx-td-#{suffix}.sock")
    connections = :"tunnel_deflate_conns_#{suffix}"
    on_exit(fn -> SafeRm.rm(socket) end)
    relay = start_supervised!({FakeRelay, self()})
    start_supervised!({DynamicSupervisor, name: connections, strategy: :one_for_one})

    start_supervised!(
      {Endpoint,
       name: :"tunnel_deflate_endpoint_#{suffix}",
       socket_path: socket,
       connection_supervisor: connections,
       connection_module: Tunnel,
       connection_opts: [relay: relay, staging: "", uploads: nil, status_watch: nil]}
    )

    %{socket: socket}
  end

  test "an app's lines go packed, and say it reads them, once the server's Code hello came",
       ctx do
    {app, tunnel} = connect(ctx, @code)
    long = long_line()
    assert sent(app, long) == {%{}, long}

    from_server(tunnel, @code_hello)
    assert recv(app) == @code_hello

    {header, bytes} = sent(app, long)
    assert header == %{"deflate" => true, "z" => "deflate"}
    assert byte_size(bytes) < byte_size(long)
    assert :zlib.unzip(bytes) == long
    assert sent(app, "{}") == {%{"deflate" => true}, "{}"}
  end

  # A server that has no Code, or another Code version, and a chat: what each
  # was sent before there was packing, with no header key it does not know.
  test "a server that did not answer so is sent each line as it is, with no word of packing",
       ctx do
    refusal = ~s({"type":"error","reason":"protocol_error"})
    other = &~s({"type":"coding_hello","coding_v":#{&1},"targets":[]})
    chat = Map.delete(@code, "scope")
    long = long_line()

    for {hello, answer} <- [
          {@code, refusal},
          {@code, other.(1)},
          {@code, other.(3)},
          {@code, ~s({"type":"coding_error","coding_v":2,"message":"coding_hello"})},
          {chat, ~s({"type":"server_hello","min_version":1,"max_version":8})},
          {chat, @code_hello}
        ] do
      {app, tunnel} = connect(ctx, hello)
      from_server(tunnel, answer)
      assert recv(app) == answer
      assert sent(app, long) == {%{}, long}
      :ok = :gen_tcp.close(app)
    end
  end

  # More than the 64 KiB an app's own line may have.
  test "the server's packed line reaches the app as it was written", ctx do
    {app, tunnel} = connect(ctx, @code)
    from_server(tunnel, @code_hello)
    assert recv(app) == @code_hello

    long = long_line(1_000_000)
    from_server(tunnel, :zlib.zip(long), @packed)
    assert recv(app) == long
  end

  test "a line of the server's that cannot be unpacked ends the connection, which says so",
       ctx do
    for bytes <- ["not deflate", :zlib.zip(long_line(1_048_577))] do
      {app, tunnel} = connect(ctx, @code)
      ended = Process.monitor(tunnel)
      from_server(tunnel, bytes, @packed)

      assert %{"type" => "error", "reason" => "primary_unreachable", "message" => message} =
               app |> recv() |> Jason.decode!()

      assert message == "Fermix could not read what the server sent. Try again."
      assert_receive {:DOWN, ^ended, :process, ^tunnel, _reason}, @arrival_ms
    end
  end

  # -- the app and the server ---------------------------------------------------------

  # The app's hello goes to the server as every line before its answer does.
  defp connect(ctx, hello) do
    {:ok, app} =
      :gen_tcp.connect({:local, String.to_charlist(ctx.socket)}, 0, [
        :binary,
        active: false,
        packet: :line,
        buffer: 1_100_000
      ])

    line = Jason.encode!(hello)
    assert sent(app, line) == {%{}, line}
    assert_received {:tunnel, tunnel}
    {app, tunnel}
  end

  defp sent(app, line) do
    :ok = :gen_tcp.send(app, [line, "\n"])
    assert_receive {:to_server, header, bytes}, @arrival_ms
    {header, bytes}
  end

  defp from_server(tunnel, bytes, header \\ %{"channel" => 1}),
    do: send(tunnel, {:relay_line, 1, header, bytes})

  defp recv(app) do
    {:ok, line} = :gen_tcp.recv(app, 0, @arrival_ms)
    String.trim_trailing(line, "\n")
  end

  defp long_line(bytes \\ 20_000) do
    frame = byte_size(~s({"text":""}))
    ~s({"text":"#{binary_part(:binary.copy("lantern ", bytes), 0, bytes - frame)}"})
  end
end
