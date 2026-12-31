defmodule FermixChannels.Desktop.UnlinkedTest do
  @moduledoc """
  What the Fermix app is told on `companion.sock` by an engine in the device
  role with no link to a server: while this computer joins a home, while its
  own home moves away, and on a retired copy.

  Each case starts the companion tree the daemon's own boot plan gives that
  home (`Application.boot_plan/4`), under the test's names, and speaks to its
  socket as the app does.
  """
  # async: false: the boot plan and each connection read the home from
  # FERMIX_HOME.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixChannels.Application, as: ChannelsApplication
  alias FermixChannels.Companion.Supervisor, as: CompanionSupervisor
  alias FermixChannels.Desktop.Unlinked
  alias FermixCore.Home.DesktopLink
  alias FermixCore.Home.Join
  alias FermixCore.Home.Move

  @ready %{status: :ready, failures: []}
  @now ~U[2031-05-04 10:00:00Z]
  @arrival_ms 10_000

  setup do
    # A socket address is short: the home lives directly under the temp root.
    home = FermixTestSupport.SafeRm.make_tmp_dir!("fx-unl")
    saved = System.get_env("FERMIX_HOME")
    System.put_env("FERMIX_HOME", home)

    on_exit(fn ->
      if saved, do: System.put_env("FERMIX_HOME", saved), else: System.delete_env("FERMIX_HOME")
      FermixTestSupport.SafeRm.rm_rf!(home)
    end)

    %{home: home}
  end

  describe "whose home the socket serves" do
    test "the primary's own, a linked device's server's, and an unlinked device's none", ctx do
      assert companion_opts(:primary)[:serves] == :home
      assert companion_opts(:device)[:serves] == :none

      write!(Join.path(ctx.home), "{}")
      assert companion_opts(:device)[:serves] == :none

      write!(DesktopLink.path(ctx.home), "{}")
      assert {:server, tunnel} = companion_opts(:device)[:serves]
      assert tunnel[:relay] == FermixChannels.Desktop.Relay
      # The primary's home is its own whatever a device before it left there.
      assert companion_opts(:primary)[:serves] == :home
    end

    test "an engine that serves none starts no inbox", ctx do
      {:ok, {_flags, children}} =
        :device |> companion_opts() |> Keyword.put(:settle?, true) |> CompanionSupervisor.init()

      modules = for %{start: {module, _fun, _args}} <- children, do: module
      refute FermixChannels.Companion.Inbox in modules
      refute FermixChannels.Desktop.Uploads in modules
      refute File.exists?(Path.join(ctx.home, "companion"))
    end
  end

  describe "the app's hello" do
    # A join may wait half an hour for its approval, and the app connects
    # through all of it.
    test "while this computer joins a home it is told where the join stands, and closed", ctx do
      join!(ctx.home, "dialing")
      path = serve!(ctx)

      assert told(path) == unreachable("Connecting to your Fermix on studio-mac.")

      join!(ctx.home, "awaiting_approval")

      assert told(path) ==
               unreachable(
                 "Waiting for you to add this computer in Always On on a computer already in " <>
                   "your Fermix."
               )

      join!(ctx.home, "denied", %{"sentence" => "The code was already used."})
      assert told(path) == unreachable("The code was already used.")
    end

    test "while its home moves away it is told to keep its message until the move is done", ctx do
      File.mkdir_p!(Move.dir(ctx.home))
      :ok = Move.put_phase(ctx.home, "streaming", %{"candidate" => "north-box"}, @now)
      path = serve!(ctx)

      assert told(path) ==
               unreachable(
                 "Fermix is moving this home to north-box; your message is kept until it is done."
               )
    end

    # Nothing of the home is read, whatever the client says first.
    test "no connection crashes, one that asks for Code or says nonsense included", ctx do
      join!(ctx.home, "awaiting_approval")
      path = serve!(ctx)

      hellos = [
        hello(10),
        hello(7),
        Map.merge(hello(10), %{"scope" => "code", "coding_v" => 1}),
        %{"type" => "not_an_event"}
      ]

      log =
        capture_log(fn ->
          for first <- hellos do
            client = connect(path)
            send_line(client, first)
            assert %{"reason" => "primary_unreachable"} = recv(client)
            assert closed?(client)
          end
        end)

      refute log =~ "terminating"
      refute log =~ "waiting cards"
    end
  end

  describe "one connection" do
    test "on a retired copy that nothing links it says where the primary is", ctx do
      {client, _connection} = connection!(ctx)
      send_line(client, hello(10))

      assert recv(client) ==
               unreachable("This engine runs in the device role; the primary is vm.example.test.")

      assert closed?(client)
    end

    test "ends quietly when its client leaves without a word", ctx do
      {client, connection} = connection!(ctx)
      monitor = Process.monitor(connection)
      :ok = :gen_tcp.close(client)
      assert_receive {:DOWN, ^monitor, :process, _pid, :normal}, @arrival_ms
    end

    # The wait's end, delivered by hand.
    test "closes on a client that says nothing", ctx do
      {client, connection} = connection!(ctx)
      monitor = Process.monitor(connection)
      send(connection, :timeout)
      assert closed?(client)
      assert_receive {:DOWN, ^monitor, :process, _pid, :normal}, @arrival_ms
    end
  end

  test "the contract documents every error reason it sends" do
    protocol = File.read!(Application.app_dir(:fermix_core, "priv/companion/PROTOCOL.md"))
    for reason <- Unlinked.error_reasons(), do: assert(protocol =~ "`#{reason}`")
  end

  # The options the daemon's boot in `role` gives its companion tree.
  defp companion_opts(role) do
    %{children: children} = ChannelsApplication.boot_plan(@ready, "boot-unlinked", role, true)
    {CompanionSupervisor, opts} = List.keyfind(children, CompanionSupervisor, 0)
    opts
  end

  # The device boot's companion tree for this home, under the test's names.
  defp serve!(ctx) do
    unique = System.unique_integer([:positive])
    path = Path.join(ctx.home, "companion.sock")

    named = [
      name: nil,
      settle?: true,
      approvals_durable: nil,
      registry: :"unlinked_registry_#{unique}",
      approvals: :"unlinked_approvals_#{unique}",
      request_coordinator: :"unlinked_coordinator_#{unique}",
      connection_supervisor: :"unlinked_connections_#{unique}",
      socket_path: path,
      media_grants_opts: [name: :"unlinked_media_#{unique}", root: Path.join(ctx.home, "media")],
      status_watch_opts: [
        name: :"unlinked_watch_#{unique}",
        read: fn -> %{key: :off, off: true, next_change_ms: nil} end,
        clock_monitor: false
      ]
    ]

    start_supervised!({CompanionSupervisor, Keyword.merge(companion_opts(:device), named)})
    path
  end

  # One connection over a socket of the test's own, handed over as the
  # endpoint hands it.
  defp connection!(ctx) do
    path = Path.join(ctx.home, "one.sock")
    listen_opts = [:binary, active: false, ifaddr: {:local, path}]
    {:ok, listener} = :gen_tcp.listen(0, listen_opts)
    client = connect(path)
    {:ok, socket} = :gen_tcp.accept(listener, @arrival_ms)
    role = fn -> %{role: :device, primary: "vm.example.test"} end
    {:ok, connection} = Unlinked.start_link(socket: socket, role: role)
    :ok = :gen_tcp.controlling_process(socket, connection)
    send(connection, :socket_handover)
    {client, connection}
  end

  defp join!(home, phase, fields \\ %{}) do
    join = %{"v" => 1, "phase" => phase, "server" => %{"name" => "studio-mac"}}
    write!(Join.path(home), Jason.encode!(Map.merge(join, fields)))
  end

  defp write!(path, text) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  defp unreachable(sentence),
    do: %{"type" => "error", "reason" => "primary_unreachable", "message" => sentence}

  defp hello(version), do: %{"type" => "client_hello", "protocol_version" => version}

  # What the app is told on a fresh connection, which then closes.
  defp told(path) do
    client = connect(path)
    send_line(client, hello(10))
    answer = recv(client)
    assert closed?(client)
    answer
  end

  defp connect(path) do
    opts = [:binary, active: false, packet: :line, buffer: 128 * 1_024]
    {:ok, socket} = :gen_tcp.connect({:local, String.to_charlist(path)}, 0, opts)
    socket
  end

  defp send_line(socket, map), do: :ok = :gen_tcp.send(socket, Jason.encode!(map) <> "\n")

  defp recv(socket) do
    {:ok, line} = :gen_tcp.recv(socket, 0, @arrival_ms)
    Jason.decode!(line)
  end

  defp closed?(socket), do: :gen_tcp.recv(socket, 0, @arrival_ms) == {:error, :closed}
end
