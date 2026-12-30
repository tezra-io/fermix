defmodule FermixChannels.Channels.Discord.Gateway.SocketTest do
  use ExUnit.Case, async: false

  alias FermixChannels.Channels.Discord.Gateway
  alias FermixChannels.Channels.Discord.Gateway.Socket
  alias FermixCore.Net.Egress

  defmodule CapturingAgent do
    def handle_message(message, test_pid) do
      send(test_pid, {:agent_message, message})
      :ok
    end
  end

  setup {FermixTestSupport.AppSettings, :restore_on_exit}

  setup do
    Application.put_env(:fermix_channels, :discord,
      enabled: true,
      mode: :gateway,
      bot_token: "discord-bot-token",
      bot_user_id: "999",
      # F-02: empty allowlist now denies.
      allowed_user_ids: ["111"]
    )

    on_exit(fn -> Application.delete_env(:fermix_channels, :discord) end)

    :ok
  end

  test "identifies after hello and schedules heartbeats" do
    state = socket_state(self())
    hello = Jason.encode!(%{op: 10, d: %{heartbeat_interval: 30_000}})

    assert {:reply, {:text, identify}, state} = Socket.handle_frame({:text, hello}, state)

    assert Jason.decode!(identify) == %{
             "op" => 2,
             "d" => %{
               "token" => "discord-bot-token",
               "intents" => 37_377,
               "properties" => %{"os" => "linux", "browser" => "fermix", "device" => "fermix"}
             }
           }

    assert is_reference(state.heartbeat_ref)
    Process.cancel_timer(state.heartbeat_ref)
  end

  test "dispatches MESSAGE_CREATE frames through the gateway process" do
    {:ok, gateway} =
      start_supervised(
        {Gateway,
         [
           name: :"discord_gateway_#{System.unique_integer([:positive])}",
           agent: CapturingAgent,
           agent_server: self(),
           connect?: false
         ]}
      )

    state = socket_state(gateway)
    event = Jason.encode!(dm_event("hello socket"))

    assert {:ok, _state} = Socket.handle_frame({:text, event}, state)

    assert_receive {:agent_message, message}
    assert message.channel == "discord"
    assert message.content == "hello socket"
  end

  test "routes INTERACTION_CREATE frames to the gateway process" do
    # Point the socket's gateway at the test process so the raw dispatch is
    # observable as a plain cast, without standing up the full ack/confirm path.
    state = socket_state(self())

    event =
      Jason.encode!(%{
        op: 0,
        s: 43,
        t: "INTERACTION_CREATE",
        d: %{
          id: "interaction-1",
          token: "interaction-token-1",
          type: 3,
          channel_id: "dm-channel-1",
          data: %{custom_id: "grant:TOK12345"},
          user: %{id: "111", username: "alice"}
        }
      })

    assert {:ok, _state} = Socket.handle_frame({:text, event}, state)

    assert_receive {:"$gen_cast", {:gateway_event, %{"t" => "INTERACTION_CREATE"}}}
  end

  test "resumes an invalidated session when Discord marks it resumable" do
    state = %{socket_state(self()) | session_id: "session-1", sequence: 42}
    invalid_session = Jason.encode!(%{op: 9, d: true})

    assert {:close, state} = Socket.handle_frame({:text, invalid_session}, state)
    assert state.session_id == "session-1"
    assert state.sequence == 42

    hello = Jason.encode!(%{op: 10, d: %{heartbeat_interval: 30_000}})

    assert {:reply, {:text, resume}, state} = Socket.handle_frame({:text, hello}, state)

    assert Jason.decode!(resume) == %{
             "op" => 6,
             "d" => %{
               "token" => "discord-bot-token",
               "session_id" => "session-1",
               "seq" => 42
             }
           }

    assert is_reference(state.heartbeat_ref)
    Process.cancel_timer(state.heartbeat_ref)
  end

  test "clears invalidated sessions that Discord does not allow resuming" do
    state = %{socket_state(self()) | session_id: "session-1", sequence: 42}
    invalid_session = Jason.encode!(%{op: 9, d: false})

    assert {:close, state} = Socket.handle_frame({:text, invalid_session}, state)
    assert state.session_id == nil
    assert state.sequence == nil

    hello = Jason.encode!(%{op: 10, d: %{heartbeat_interval: 30_000}})

    assert {:reply, {:text, identify}, state} = Socket.handle_frame({:text, hello}, state)

    assert Jason.decode!(identify) == %{
             "op" => 2,
             "d" => %{
               "token" => "discord-bot-token",
               "intents" => 37_377,
               "properties" => %{"os" => "linux", "browser" => "fermix", "device" => "fermix"}
             }
           }

    assert is_reference(state.heartbeat_ref)
    Process.cancel_timer(state.heartbeat_ref)
  end

  test "sends heartbeat frames with the latest sequence" do
    state = %{socket_state(self()) | sequence: 42, heartbeat_interval_ms: 30_000}

    assert {:reply, {:text, heartbeat}, state} = Socket.handle_info(:heartbeat, state)
    assert Jason.decode!(heartbeat) == %{"op" => 1, "d" => 42}

    assert is_reference(state.heartbeat_ref)
    Process.cancel_timer(state.heartbeat_ref)
  end

  # The gateway socket cannot tunnel. Behind a proxy it refuses, so the channel
  # reports why it is down instead of dialing around the proxy.
  describe "start_link/3 behind a proxy" do
    test "refuses a proxied gateway before dialing" do
      egress = Egress.new(proxy: "http://proxy.test:3128")

      assert Socket.start_link("wss://gateway.discord.gg/?v=10&encoding=json", %{},
               egress: egress
             ) == {:error, :proxy_unsupported_transport}
    end
  end

  describe "start_options/2" do
    test "verifies the gateway peer instead of taking WebSockex's insecure default" do
      assert {:ok, opts} =
               Socket.start_options("wss://gateway.discord.gg/?v=10&encoding=json",
                 handshake_timeout: 5_000
               )

      # Without :ssl_options WebSockex connects with verify: :verify_none, and
      # the Identify frame hands the bot token to whoever answered.
      ssl_options = Keyword.fetch!(opts, :ssl_options)

      assert ssl_options[:verify] == :verify_peer
      assert ssl_options[:server_name_indication] == ~c"gateway.discord.gg"

      assert opts[:handshake_timeout] == 5_000
    end

    test "the caller cannot weaken the TLS options it passes through" do
      assert {:ok, opts} =
               Socket.start_options("wss://gateway.discord.gg/",
                 ssl_options: [verify: :verify_none]
               )

      assert opts[:ssl_options][:verify] == :verify_peer
    end

    test "refuses a URL with no host rather than dialing a peer it cannot verify" do
      # The gateway URL is whatever Discord's REST API answered, not a constant.
      assert Socket.start_options("gateway.discord.gg", []) == {:error, :ws_url_without_host}
      assert Socket.start_options("wss:///?v=10", []) == {:error, :ws_url_without_host}
    end

    test "start_link/3 refuses a hostless URL without opening a socket" do
      assert Socket.start_link("wss:///?v=10", socket_state(self())) ==
               {:error, :ws_url_without_host}
    end
  end

  defp socket_state(gateway) do
    %{
      gateway: gateway,
      token: "discord-bot-token",
      sequence: nil,
      heartbeat_interval_ms: nil,
      heartbeat_ref: nil,
      session_id: nil
    }
  end

  defp dm_event(content) do
    %{
      op: 0,
      s: 42,
      t: "MESSAGE_CREATE",
      d: %{
        id: "message-1",
        channel_id: "dm-channel-1",
        content: content,
        guild_id: nil,
        author: %{id: "111", username: "alice", bot: false},
        attachments: []
      }
    }
  end
end
