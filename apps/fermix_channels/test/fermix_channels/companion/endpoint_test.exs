defmodule FermixChannels.Companion.EndpointTest do
  @moduledoc """
  The companion socket's listener answers a call the moment it comes while it
  waits for a connection: a desktop's tunnel on the primary asks it for
  `connection_opts/1` on every channel it opens. Its connections are covered
  end to end in `Companion.ConnectionTest`; here one is stood in for.
  """

  # async: false, so the run of calls below is timed with the runner to itself.
  use ExUnit.Case, async: false

  alias FermixChannels.Companion.Endpoint
  alias FermixTestSupport.IdleServer
  alias FermixTestSupport.SafeRm

  # A connection that only tells the test it holds its socket.
  defmodule HeldConnection do
    @moduledoc false
    use GenServer, restart: :temporary

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init(opts), do: {:ok, opts}

    @impl true
    def handle_info(:socket_handover, opts) do
      send(Keyword.fetch!(opts, :test), {:held, self()})
      {:noreply, opts}
    end
  end

  setup do
    path =
      Path.join(
        System.tmp_dir!(),
        "fermix-companion-ep-#{System.unique_integer([:positive])}.sock"
      )

    on_exit(fn -> SafeRm.rm(path) end)
    connections = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    name = :"companion_endpoint_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Endpoint,
       name: name,
       socket_path: path,
       connection_supervisor: connections,
       connection_module: HeldConnection,
       connection_opts: [test: self()]}
    )

    %{endpoint: name, socket_path: path}
  end

  # The held connection is the endpoint's accept loop at work.
  test "waits for a connection where a call still reaches it", ctx do
    test = self()

    {:ok, _client} =
      :gen_tcp.connect({:local, to_charlist(ctx.socket_path)}, 0, [:binary, active: false])

    assert_receive {:held, _connection}
    assert {:ok, [test: ^test]} = Endpoint.connection_opts(ctx.endpoint)
    IdleServer.assert_idle!(ctx.endpoint)
  end
end
