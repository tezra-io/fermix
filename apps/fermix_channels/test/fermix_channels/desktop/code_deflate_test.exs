defmodule FermixChannels.Desktop.CodeDeflateTest do
  @moduledoc """
  A Code channel's packed lines on the primary: a phone's peer or a linked
  computer's, its companion family, the pump and an ordinary
  `Companion.Connection`, with the test as the session, so every frame is
  seen as the wire's header and bytes. The last test joins a computer's own
  tunnel to it over the real link.
  """

  use ExUnit.Case, async: true

  @moduletag :capture_log

  alias FermixChannels.Companion.Connection
  alias FermixChannels.Companion.Endpoint
  alias FermixChannels.Desktop.Companion
  alias FermixChannels.Desktop.Peer
  alias FermixChannels.Desktop.Relay.Media
  alias FermixChannels.Desktop.Supervisor, as: DesktopSupervisor
  alias FermixChannels.Desktop.Tunnel
  alias FermixChannels.Mobile.Chunks
  alias FermixChannels.Test.DesktopRail
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  @arrival_ms 10_000
  @device "7c1d9e2a-4b3f-4d86-8a57-1f0e6b2c9d34"
  @hello ~s({"type":"client_hello","protocol_version":8,"scope":"code","coding_v":2})
  @too_long "A packed line from this phone was too long."
  @unreadable "A packed line from this phone could not be read."

  setup do
    suffix = System.unique_integer([:positive])
    # A short root: the channel's socket under it must fit a socket address.
    dir = Path.join(System.tmp_dir!(), "fx-cd-#{suffix}")
    SafeRm.mark!(dir)
    socket_dir = Path.join(dir, "mobile")
    File.mkdir_p!(socket_dir)
    File.chmod!(socket_dir, 0o700)
    on_exit(fn -> SafeRm.rm_rf!(dir) end)

    %{endpoint: endpoint!(dir, suffix), socket_dir: socket_dir, suffix: suffix}
  end

  test "a phone that asked is sent its long lines packed, each frame marked", ctx do
    code = open!(ctx, :phone, %{"channel" => 2, "scope" => "code", "deflate" => true})
    line = long_line()
    write(code, line)

    frames = frames(2)
    assert length(frames) > 1

    for {frame, index} <- Enum.with_index(frames) do
      assert Map.delete(frame, "bytes") == %{
               "t" => "companion_line",
               "channel" => 2,
               "z" => "deflate",
               "index" => index,
               "last" => index == length(frames) - 1
             }
    end

    packed = Enum.map_join(frames, & &1["bytes"])
    assert byte_size(packed) < byte_size(line)
    assert :zlib.unzip(packed) == line

    write(code, ~s({"type":"error"}))
    assert frames(2) == plain(2, ~s({"type":"error"}))
    stop!(code)
  end

  # What each was sent before there was packing, to the byte: a phone's
  # Code channel that did not ask, its list channel even if it did, and a
  # linked computer's channel until its line says that it reads packed ones.
  test "an app that did not ask is sent every line as it is", ctx do
    line = long_line()

    for {kind, header} <- [
          {:phone, %{"channel" => 2, "scope" => "code"}},
          {:phone, %{"channel" => 2, "scope" => "code", "deflate" => false}},
          {:phone, %{"channel" => 2, "deflate" => true}},
          {:desktop, %{"channel" => 2}},
          {:desktop, %{"channel" => 2, "scope" => "code"}}
        ] do
      channel = open!(ctx, kind, header)
      write(channel, line)
      assert frames(2) == plain(2, line)
      # The word is a linked computer's to say on a line; a phone's says nothing.
      if kind == :phone, do: deliver(channel, %{"deflate" => true}, "\n")
      write(channel, line)
      assert frames(2) == plain(2, line)
      stop!(channel)
    end
  end

  test "a phone that asked sends its own lines packed or not, and both are read", ctx do
    code = open!(ctx, :phone, %{"channel" => 2, "scope" => "code", "deflate" => true})
    deliver(code, %{"z" => "deflate"}, :zlib.zip(@hello))
    assert %{"type" => "coding_hello"} = answer(2)
    deliver(code, %{}, request("r1"))
    assert %{"request_id" => "r1"} = answer(2)
    stop!(code)
  end

  test "a line that cannot be unpacked ends its channel, which says why", ctx do
    asked = %{"channel" => 2, "scope" => "code", "deflate" => true}
    # 63 MiB of nothing in 64 KiB, which is one frame.
    bomb = :zlib.zip(:binary.copy(:binary.copy(<<0>>, 65_536), 63 * 16))

    for {open, bytes, sentence} <- [
          {asked, bomb, @too_long},
          {asked, "not deflate", @unreadable},
          {asked, :zlib.zip(@hello) <> @hello, @unreadable},
          # A phone that never said it packs its lines.
          {Map.delete(asked, "deflate"), :zlib.zip(@hello), @unreadable}
        ] do
      code = open!(ctx, :phone, open)
      ended = Process.monitor(code.connection)
      deliver(code, %{"z" => "deflate"}, bytes)

      assert_receive {:mobile_event, %{"t" => "companion_close", "channel" => 2} = close},
                     @arrival_ms

      assert close["reason"] == sentence
      assert_receive {:DOWN, ^ended, :process, _connection, _reason}, @arrival_ms
      stop!(code)
    end
  end

  # What tells its app which computer it runs on (`Coding.Home.Route`).
  test "a linked computer's channel goes by that computer's id, whichever way it opens", ctx do
    for header <- [%{"channel" => 3}, %{"channel" => 3, "scope" => "code"}] do
      code = open!(ctx, :desktop, header)
      assert %{code_device: {:desktop, @device}} = :sys.get_state(code.connection)
      stop!(code)
    end
  end

  test "a linked computer's long lines are packed from its first line that says it reads them",
       ctx do
    code = open!(ctx, :desktop, %{"channel" => 3})
    deliver(code, %{}, @hello)
    assert %{"type" => "coding_hello"} = answer(3)

    deliver(code, %{"deflate" => true, "z" => "deflate"}, :zlib.zip(request("r2")))
    assert %{"request_id" => "r2"} = answer(3)

    line = long_line()
    write(code, line)
    assert [%{"z" => "deflate"} | _rest] = frames = frames(3)
    assert :zlib.unzip(Enum.map_join(frames, & &1["bytes"])) == line
    stop!(code)
  end

  # Both ends of the real link: the app on a linked computer, its tunnel and
  # relay, and the primary. The app sees plain lines throughout.
  test "a linked computer's app and the primary agree by the Code hello alone", ctx do
    %{app: app, tunnel: tunnel, tunnels: tunnels} = linked_app!(ctx)
    session = :trace.session_create(__MODULE__, self(), [])
    on_exit(fn -> :trace.session_destroy(session) end)
    1 = :trace.process(session, tunnel, true, [:receive])

    :ok = :gen_tcp.send(app, [@hello, "\n"])
    assert %{"type" => "coding_hello"} = app |> recv() |> Jason.decode!()

    assert_receive {:trace, ^tunnel, :receive, {:relay_line, _channel, hello, _line}}, @arrival_ms
    refute Map.has_key?(hello, "z")

    :ok = :gen_tcp.send(app, [request("r3"), "\n"])
    assert %{"request_id" => "r3"} = app |> recv() |> Jason.decode!()
    assert_receive {:trace, ^tunnel, :receive, {:relay_line, _, _, _}}, @arrival_ms

    line = long_line()
    write(%{connection: connection!(tunnels)}, line)
    assert recv(app) == line <> "\n"

    assert_receive {:trace, ^tunnel, :receive, {:relay_line, _, header, bytes}}, @arrival_ms
    assert header["z"] == "deflate"
    assert :zlib.unzip(bytes) == line
  end

  # -- a channel ----------------------------------------------------------------------

  # Its own peer for each, so a test opens one after another.
  defp open!(ctx, kind, header) do
    id = System.unique_integer([:positive])
    [registry, peers, tunnels] = for n <- ~w(r p t), do: :"code_deflate_#{n}_#{id}"

    start_supervised!(
      {DesktopSupervisor,
       name: nil, registry: registry, peer_supervisor: peers, tunnel_supervisor: tunnels},
      id: {:desktops, id}
    )

    options = [
      kind: kind,
      coding?: true,
      endpoint: ctx.endpoint,
      supervisor: tunnels,
      socket_dir: ctx.socket_dir
    ]

    {:ok, peer} =
      Peer.start(peers,
        device_id: @device,
        session: self(),
        registry: registry,
        standing: :current,
        families: %{companion: {Companion, options}}
      )

    :ok = Peer.deliver(peer, %{type: "companion_open", payload: header, bytes: <<>>})
    %{id: id, peer: peer, channel: header["channel"], connection: connection!(tunnels)}
  end

  # Before the test ends, which its peer would take for the session's end.
  defp stop!(channel), do: :ok = stop_supervised({:desktops, channel.id})

  # The pump answers once its connection is started.
  defp connection!(tunnels) do
    children = DynamicSupervisor.which_children(tunnels)
    for {_, pump, _, [module]} <- children, module != Connection, do: :sys.get_state(pump)
    children = DynamicSupervisor.which_children(tunnels)
    [connection] = for {_, pid, _, [Connection]} <- children, do: pid
    connection
  end

  # A line of the server's, as the connection writes one.
  defp write(%{connection: connection}, line),
    do: :ok = :gen_tcp.send(:sys.get_state(connection).socket, [line, "\n"])

  defp deliver(%{peer: peer, channel: channel}, header, bytes) do
    fields = Map.merge(header, %{"channel" => channel, "index" => 0, "last" => true})
    :ok = Peer.deliver(peer, %{type: "companion_line", payload: fields, bytes: bytes})
  end

  defp frames(channel) do
    assert_receive {:mobile_event, %{"t" => "companion_line", "channel" => ^channel} = frame},
                   @arrival_ms

    if frame["last"], do: [frame], else: [frame | frames(channel)]
  end

  defp answer(channel) do
    assert [%{"bytes" => line} = frame] = frames(channel)
    refute Map.has_key?(frame, "z")
    Jason.decode!(line)
  end

  defp plain(channel, line) do
    for {index, last, bytes} <- Chunks.split(line),
        do: %{
          "t" => "companion_line",
          "channel" => channel,
          "index" => index,
          "last" => last,
          "bytes" => bytes
        }
  end

  # A list of a computer this home has none of, whose answer names the request.
  defp request(id) do
    Jason.encode!(%{
      "type" => "coding_list",
      "coding_v" => 2,
      "request_id" => id,
      "executor_id" => "ex_" <> String.duplicate("a", 32),
      "binding_revision" => 1
    })
  end

  # Two frames of it even packed.
  defp long_line,
    do: Jason.encode!(%{"type" => "coding_page", "text" => hex(90_000)})

  defp hex(bytes), do: bytes |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

  # -- the primary's companion ------------------------------------------------------------

  defp endpoint!(dir, suffix) do
    [repo, registry, connections, endpoint] =
      for n <- ~w(repo registry conns endpoint), do: :"code_deflate_#{n}_#{suffix}"

    start_supervised!(
      {Repo,
       name: repo,
       enabled: true,
       coding_store: CodingStore.start!(),
       database_path: Path.join(dir, "memory.db")}
    )

    start_supervised!({Registry, keys: :duplicate, name: registry}, id: registry)

    start_supervised!({DynamicSupervisor, name: connections, strategy: :one_for_one},
      id: connections
    )

    coding = [
      repo: repo,
      registry: registry,
      computer_name: "Garden VM",
      always_on?: true,
      enabled?: fn -> true end,
      passive: fn vendor, _ -> %{vendor: vendor, state: :missing, ready: false} end,
      computers: fn -> {:ok, []} end
    ]

    start_supervised!(
      {Endpoint,
       name: endpoint,
       socket_path: Path.join(dir, "p.sock"),
       connection_supervisor: connections,
       connection_opts: [
         registry: registry,
         request_opts: [engine_role: %{role: :primary, primary: nil}],
         move_in_progress: fn -> :none end,
         primary_epoch: fn -> {:ok, 4} end,
         status_watch: nil,
         coding: coding
       ]},
      id: endpoint
    )

    endpoint
  end

  # -- a linked computer --------------------------------------------------------------------

  defp linked_app!(ctx) do
    families = fn names ->
      options = [endpoint: ctx.endpoint, supervisor: names.tunnels, socket_dir: names.socket_dir]
      %{companion: {Companion, options}}
    end

    primary = DesktopRail.primary!(families: families)
    root = DesktopRail.desktop_home!(primary)
    relay = DesktopRail.start_relay!(root, primary)
    DesktopRail.await_connected(relay)
    staging = Media.staging_dir(root)
    :ok = Media.prepare(staging)
    connections = :"code_deflate_device_#{ctx.suffix}"
    socket = Path.join(root, "c.sock")

    start_supervised!({DynamicSupervisor, name: connections, strategy: :one_for_one},
      id: connections
    )

    start_supervised!(
      {Endpoint,
       name: :"code_deflate_device_endpoint_#{ctx.suffix}",
       socket_path: socket,
       connection_supervisor: connections,
       connection_module: Tunnel,
       connection_opts: [relay: relay, staging: staging, uploads: nil, status_watch: nil]},
      id: :device_endpoint
    )

    {:ok, app} =
      :gen_tcp.connect({:local, String.to_charlist(socket)}, 0, [
        :binary,
        active: false,
        packet: :line,
        buffer: 1_048_576
      ])

    %{app: app, tunnel: tunnel!(connections), tunnels: primary.tunnels}
  end

  # The endpoint starts the tunnel as it accepts, in a process of its own.
  defp tunnel!(connections, attempts \\ 1_000) do
    case DynamicSupervisor.which_children(connections) do
      [{_, tunnel, _, _}] when is_pid(tunnel) ->
        tunnel

      _none when attempts > 0 ->
        # sleep: polls an accept that tells nobody
        Process.sleep(10)
        tunnel!(connections, attempts - 1)
    end
  end

  defp recv(app) do
    {:ok, line} = :gen_tcp.recv(app, 0, @arrival_ms)
    line
  end
end
