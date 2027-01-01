defmodule FermixChannels.Mobile.WssRefusalTest do
  @moduledoc """
  A phone the session refuses ends its connection in the ordinary way.

  The session closes the socket with a code and a reason of its own. To the
  runtime that must not be a crash of the connection's process: a crash report
  is written at error level and prints the process's state, which holds the
  session, for what is an everyday answer to a phone.
  """

  # It asserts what the log does not hold, so nothing else may write to it.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixChannels.Mobile.Identity
  alias FermixChannels.Mobile.Listener
  alias FermixChannels.Mobile.Noise
  alias FermixTestSupport.PrimaryHome
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.WatchedProcess

  # A loopback TLS socket and each event after it, on a busy runner.
  @arrival_ms 10_000

  defmodule Client do
    @moduledoc false

    use WebSockex

    @spec start_link({WebSockex.Conn.t(), pid()}) :: {:ok, pid()} | {:error, term()}
    def start_link({%WebSockex.Conn{} = conn, test}) when is_pid(test),
      do: WebSockex.start_link(conn, __MODULE__, test)

    @impl true
    def handle_connect(conn, test) do
      {:ok, {_address, port}} = :ssl.sockname(conn.socket)
      send(test, {:client_connected, self(), port})
      {:ok, test}
    end

    @impl true
    def handle_frame(frame, test) do
      send(test, {:client_frame, self(), frame})
      {:ok, test}
    end

    @impl true
    def handle_disconnect(%{reason: reason}, test) do
      send(test, {:client_closed, self(), reason})
      {:ok, test}
    end
  end

  test "a key no row holds is told so, and its connection ends without a crash report" do
    unknown = fn :device_store, key ->
      {:error, {:noise_identity_not_found, Base.encode64(key)}}
    end

    ended = dial_with_unknown_key(unknown)

    assert ended.client == {:remote, 4003, "device unknown"}

    assert match?({:shutdown, _why}, ended.connection),
           "the connection's process ended as a crash: #{inspect(ended.connection)}"

    refute ended.log =~ "#{inspect(ended.pid)} terminating"
  end

  # The quiet end is for what the session decides, never for a fault in it.
  test "a session that raises is still reported as a crash" do
    ended = dial_with_unknown_key(fn :device_store, _key -> raise "the trust store broke" end)

    assert {%RuntimeError{message: "the trust store broke"}, _stacktrace} = ended.connection
    assert ended.log =~ "#{inspect(ended.pid)} terminating"
    assert ended.log =~ "the trust store broke"
  end

  # A phone with a key of its own dials the listener and sends its first
  # handshake message; `find_device` is what the listener's trust store answers.
  defp dial_with_unknown_key(find_device) do
    root = "mobile-wss-refusal" |> SafeRm.make_tmp_dir!() |> PrimaryHome.booted!()
    on_exit(fn -> SafeRm.rm_rf!(root) end)

    assert {:ok, identity} = Identity.ensure(root: root)
    listener = start_listener(root, find_device)
    assert {:ok, {{127, 0, 0, 1}, port}} = Listener.listener_info(listener)
    report_connections()

    log =
      capture_log(fn ->
        client = start_client(port)
        assert_receive {:client_connected, ^client, client_port}, @arrival_ms
        assert_receive {:phone_connection, ^client_port, connection}, @arrival_ms
        watching = WatchedProcess.monitor!(connection)

        :ok = WebSockex.send_frame(client, {:binary, first_handshake_message(identity)})

        assert_receive {:client_closed, ^client, client_reason}, @arrival_ms
        assert_receive {:DOWN, ^watching, :process, ^connection, reason}, @arrival_ms
        send(self(), {:ended, %{client: client_reason, pid: connection, connection: reason}})
      end)

    assert_received {:ended, ended}
    Map.put(ended, :log, log)
  end

  @doc false
  @spec report_connection(:telemetry.event_name(), map(), map(), pid()) :: :ok
  def report_connection(_event, _measurements, %{remote_port: port}, test) do
    send(test, {:phone_connection, port, self()})
    :ok
  end

  # Thousand Island starts a connection's span in the connection's own process,
  # so the handler can say which process serves the port the client dialled from.
  defp report_connections do
    id = {__MODULE__, make_ref()}
    event = [:thousand_island, :connection, :start]
    :ok = :telemetry.attach(id, event, &__MODULE__.report_connection/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp start_listener(root, find_device) do
    name = Module.concat(__MODULE__, "Listener#{System.unique_integer([:positive])}")
    router_opts = [device_store: :device_store, find_device: find_device]

    start_supervised!(
      {Listener, name: name, root: root, bind: {127, 0, 0, 1}, port: 0, router_opts: router_opts}
    )
  end

  # The client ends when the listener closes it, which is what the test waits for.
  defp start_client(port) do
    conn =
      WebSockex.Conn.new("wss://127.0.0.1:#{port}/ws",
        ssl_options: [verify: :verify_none],
        socket_connect_timeout: @arrival_ms,
        socket_recv_timeout: @arrival_ms
      )

    start_supervised!(Supervisor.child_spec({Client, {conn, self()}}, restart: :temporary))
  end

  defp first_handshake_message(identity) do
    {:ok, noise} =
      Noise.initialize(:initiator, :ik,
        static_keypair: Noise.generate_keypair(),
        remote_static: identity.gateway_public_key
      )

    {:ok, wire, _noise} = Noise.write_handshake(noise, <<>>)
    wire
  end
end
