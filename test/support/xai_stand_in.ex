defmodule FermixTestSupport.XAIStandIn do
  @moduledoc """
  A stand-in for xAI's realtime voice endpoint, for tests of the real
  `Realtime.XAIRealtimeClient` under a phone call's bridge: Bandit on
  127.0.0.1 with a WebSocket the test drives, as the GPT-Live wire tests
  stand in for OpenAI. Nothing reaches xAI.

  `start!/1`, called in a test, starts it under the test's supervisor and
  answers its origin (`ws://127.0.0.1:<port>`). An upgrade to
  `/v1/realtime` is answered with `refuse:`'s status when one is given, else
  accepted: the socket sends `session.created` at once and answers each
  `session.update` with a `session.updated` echoing its voice and turn
  detection. The test hears:

    * `{:voice_upgrade, query_string, headers}` for each upgrade request;
    * `{:voice_socket, socket}` once a socket is up;
    * `{:voice_got, event}`, each event the client sent, decoded;
    * `:voice_socket_closed` when the socket ends.

  It speaks for xAI by sending the socket `{:push, events}` (maps, sent as
  text frames in order) or `:drop` (a normal close).
  """

  import ExUnit.Callbacks, only: [start_supervised!: 2]

  defmodule Endpoint do
    @moduledoc false
    @behaviour Plug

    import Plug.Conn

    @impl true
    def init(opts), do: opts

    @impl true
    def call(%{request_path: "/v1/realtime"} = conn, %{test: test, refuse: refuse}) do
      send(test, {:voice_upgrade, conn.query_string, conn.req_headers})

      case refuse do
        nil ->
          upgrade_adapter(
            conn,
            :websocket,
            {FermixTestSupport.XAIStandIn.Socket, %{test: test}, []}
          )

        status ->
          send_resp(conn, status, "")
      end
    end
  end

  defmodule Socket do
    @moduledoc false
    @behaviour WebSock

    @impl true
    def init(%{test: test} = state) do
      send(test, {:voice_socket, self()})
      created = %{"type" => "session.created", "session" => %{"id" => "sess_stand_in_1"}}
      {:push, {:text, Jason.encode!(created)}, state}
    end

    @impl true
    def handle_in({text, opcode: :text}, state) do
      event = Jason.decode!(text)
      send(state.test, {:voice_got, event})
      answer(event, state)
    end

    @impl true
    def handle_info({:push, events}, state),
      do: {:push, Enum.map(events, &{:text, Jason.encode!(&1)}), state}

    def handle_info(:drop, state), do: {:stop, :normal, state}

    @impl true
    def terminate(_reason, state) do
      send(state.test, :voice_socket_closed)
      :ok
    end

    defp answer(%{"type" => "session.update", "session" => session}, state) do
      updated = %{
        "type" => "session.updated",
        "session" => %{"voice" => session["voice"], "turn_detection" => session["turn_detection"]}
      }

      {:push, {:text, Jason.encode!(updated)}, state}
    end

    defp answer(_event, state), do: {:ok, state}
  end

  @doc "Starts the stand-in for the calling test and answers its origin."
  @spec start!(keyword()) :: String.t()
  def start!(opts \\ []) when is_list(opts) do
    plug = {Endpoint, %{test: self(), refuse: Keyword.get(opts, :refuse)}}

    server =
      start_supervised!(
        {Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
        id: make_ref()
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    "ws://127.0.0.1:#{port}"
  end
end
