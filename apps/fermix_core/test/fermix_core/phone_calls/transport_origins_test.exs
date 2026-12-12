defmodule FermixCore.PhoneCalls.TransportOriginsTest do
  @moduledoc """
  Where a build's phone calls go, decided once at the composition root
  (`FermixCore.Application.phone_call_transport_opts/2`) and handed to every
  call's worker and to the Manager's cleanup, through the transport a call's
  profile names (`PhoneCalls.CallTransport`; GPT-Live's `OpenAILive.Transport`,
  Grok's `Grok.Transport`): only a development build reads
  `FERMIX_EVAL_FIXTURE_ORIGIN`, and there every GPT-Live create, hangup and
  attach goes to that loopback origin, the eval runners' simulated GPT-Live
  endpoint, or is refused, and every Grok call opens its voice there too and
  has the eval harness's simulated phone helper, found in the engine's own
  checkout, place it with that origin as the carrier (or is refused when the
  checkout has no such helper); a release always gets the vendors' origins; a
  test build is handed a wiring that refuses every call on either engine. No
  build sends a phone call's request to a vendor while the variable is set,
  and neither adapter reads anything from the environment.

  The build is the decision's own argument, so each build's answer is proved
  in this one. The development build's reading is the real one
  (`Tools.WebFetch.EvalFixture.origin/1`, which honours the variable in a
  development and a test build alike). Every stand-in binds loopback only;
  every key, password and number is invented; every manifest is in a temp home
  of the test's own.

  Sets and clears the variable, one for the whole VM, so it runs alone.
  """

  use ExUnit.Case, async: false

  alias FermixCore.Application, as: CoreApplication
  alias FermixCore.Meetings.Caffeinate
  alias FermixCore.Net.Egress
  alias FermixCore.PhoneCalls.CallTransport
  alias FermixCore.PhoneCalls.Grok
  alias FermixCore.PhoneCalls.OpenAILive.Transport
  alias FermixTestSupport.SafeRm

  @flag "FERMIX_EVAL_FIXTURE_ORIGIN"
  @manifest Path.join("eval-fixtures", "fixture_server.json")
  @arrival_ms 10_000
  @api_key "sk-invented-key-0094"
  @session "live_u0_eval94"
  @credentials %{api_key: @api_key, sip_password: "pw-Invented-0094"}
  @direct Egress.new([])
  @vendor [
    base_url: "https://api.openai.com",
    ws_base_url: "wss://api.openai.com",
    xai_ws_base_url: "wss://api.x.ai"
  ]
  @grok_session "grok_invented0094"
  # The simulated phone helper in this checkout, which a development build's
  # wiring names (`FermixCore.Application.phone_call_transport_opts/2`).
  @sip_simulator Path.expand("../../../../../benchmark/bin/fermix-sip-sim", __DIR__)
  @adapter_sources [
    Path.expand("../../../lib/fermix_core/phone_calls/openai_live.ex", __DIR__),
    Path.expand("../../../lib/fermix_core/phone_calls/openai_live/sideband.ex", __DIR__),
    Path.expand("../../../lib/fermix_core/phone_calls/grok/transport.ex", __DIR__),
    Path.expand("../../../lib/fermix_core/phone_calls/grok/session.ex", __DIR__)
  ]

  # xAI's voice endpoint and nothing else: an upgrade to `/v1/realtime` is
  # xAI's stand-in socket (`FermixTestSupport.XAIStandIn.Socket`), and any other
  # request, a carrier connection the simulated helper asks for among them, is
  # told to the test and refused.
  defmodule GrokStand do
    @moduledoc false
    @behaviour Plug

    import Plug.Conn

    @impl true
    def init(opts), do: opts

    @impl true
    def call(%{request_path: "/v1/realtime"} = conn, %{test: test}) do
      send(test, {:voice_upgrade, conn.host, conn.port, conn.query_string})
      upgrade_adapter(conn, :websocket, {FermixTestSupport.XAIStandIn.Socket, %{test: test}, []})
    end

    def call(conn, %{test: test}) do
      send(test, {:stand_saw, conn.method, conn.request_path, get_req_header(conn, "upgrade")})
      send_resp(conn, 404, "")
    end
  end

  # Answers as the vendor documents and tells the test where each request
  # arrived: a create gets a session, a hangup an empty 200, an attach the
  # WebSocket upgrade.
  defmodule Stand do
    @moduledoc false
    @behaviour Plug

    import Plug.Conn

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, %{test: test}) do
      send(test, {:stand_saw, conn.method, conn.host, conn.port, conn.request_path})
      answer(conn, conn.method, String.ends_with?(conn.request_path, "/attach"), test)
    end

    defp answer(conn, "GET", true, test),
      do: upgrade_adapter(conn, :websocket, {Stand.Socket, %{test: test}, []})

    defp answer(conn, "POST", false, _test) do
      {:ok, _raw, conn} = read_body(conn)

      if String.ends_with?(conn.request_path, "/hangup"),
        do: send_resp(conn, 200, ""),
        else:
          send_resp(conn, 201, ~s({"session":{"id":"live_u0_eval94"},"transport":{"type":"sip"}}))
    end
  end

  defmodule Stand.Socket do
    @moduledoc false
    @behaviour WebSock

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_in(_frame, state), do: {:ok, state}

    @impl true
    def handle_info(_message, state), do: {:ok, state}
  end

  setup do
    Process.flag(:trap_exit, true)
    previous = System.get_env(@flag)
    System.delete_env(@flag)
    on_exit(fn -> restore_flag(previous) end)

    home = SafeRm.make_tmp_dir!("phone-eval-origin-home")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    %{home: home}
  end

  describe "the adapters" do
    test "read nothing from the environment: their origins are their caller's or the vendor's" do
      for path <- @adapter_sources, read <- environment_reads() do
        refute File.read!(path) =~ read, "#{Path.basename(path)} reads #{inspect(read)}"
      end
    end
  end

  describe "a release build" do
    test "gets the vendor's origins, whatever the variable and the manifest say", %{home: home} do
      record_port!(home, 4194)

      for flag <- [nil, "http://127.0.0.1:4194", "http://127.0.0.1:4194/", "https://api.invalid"],
          at <- [home, Path.join(home, "no-manifest-home")] do
        put_flag(flag)
        assert CoreApplication.phone_call_transport_opts(:prod, home: at) == @vendor, "#{flag}"
      end
    end
  end

  describe "a test build" do
    test "is handed a transport that refuses every call, whatever the variable says",
         %{home: home} do
      port = stand!()
      record_port!(home, port)

      for flag <- [nil, "http://127.0.0.1:#{port}"] do
        put_flag(flag)
        opts = CoreApplication.phone_call_transport_opts(:test, home: home)
        assert opts == [refused: :test_build]
        refused_everywhere!(opts, :test_build)
        grok_refused_everywhere!(opts, :test_build)
      end

      # The app tree's own wiring is that one.
      call_args = Keyword.fetch!(CoreApplication.phone_calls_opts(), :call_args)
      assert call_args.transport_opts == [refused: :test_build]
      refute_received {:stand_saw, _method, _host, _port, _path}
    end
  end

  describe "a development build" do
    test "with the variable unset, the vendor's origins", %{home: home} do
      record_port!(home, 4194)

      assert CoreApplication.phone_call_transport_opts(:dev, home: home) == @vendor
    end

    test "honours the exact origin its home records, for HTTP, the sideband and Grok alike",
         %{home: home} do
      # A phone-calls seed records the simulator beside the port.
      write_manifest!(home, Jason.encode!(%{"port" => 4194, "phone_calls" => true}))
      System.put_env(@flag, "http://127.0.0.1:4194")

      opts = CoreApplication.phone_call_transport_opts(:dev, home: home)

      # Grok's voice goes to the same origin, its phone helper is the simulated
      # one in this checkout, the carrier it dials is the fixture, and it asks
      # no address-discovery server: neither real address is named.
      assert opts == [
               base_url: "http://127.0.0.1:4194",
               ws_base_url: "ws://127.0.0.1:4194",
               xai_ws_base_url: "ws://127.0.0.1:4194",
               sip_helper_path: @sip_simulator,
               carrier_address: %{host: "127.0.0.1", port: 4194},
               stun_address: nil
             ]

      for url <- [opts[:base_url], opts[:ws_base_url], opts[:xai_ws_base_url]] do
        assert %URI{host: "127.0.0.1", port: 4194} = URI.parse(url)
      end

      refute Keyword.has_key?(opts, :grok_refused)
    end

    # Without the simulated helper in the checkout, a Grok call there is refused
    # before anything starts: the real helper is never spawned, and xAI's own
    # origin never reached.
    test "a checkout without the simulated helper refuses every Grok call", %{home: home} do
      record_port!(home, 4194)
      System.put_env(@flag, "http://127.0.0.1:4194")
      checkout = SafeRm.make_tmp_dir!("phone-eval-origin-checkout")
      on_exit(fn -> SafeRm.rm_rf!(checkout) end)
      helper = Path.join(checkout, "benchmark/bin/fermix-sip-sim")

      opts =
        CoreApplication.phone_call_transport_opts(:dev, home: home, source_checkout: checkout) ++
          [egress: @direct]

      missing = {:eval_fixture_origin, {:sip_simulator_unusable, helper, :enoent}}
      assert opts[:grok_refused] == missing
      refute Keyword.has_key?(opts, :xai_ws_base_url)
      refute Keyword.has_key?(opts, :sip_helper_path)
      grok_refused_everywhere!(opts, missing)

      # A file that is there and cannot be run is refused in its own words.
      File.mkdir_p!(Path.dirname(helper))
      File.write!(helper, "#!/usr/bin/python3\n")
      File.chmod!(helper, 0o644)

      assert CoreApplication.phone_call_transport_opts(:dev,
               home: home,
               source_checkout: checkout
             )[
               :grok_refused
             ] == {:eval_fixture_origin, {:sip_simulator_unusable, helper, :not_executable}}
    end

    # The whole posture over the real parts: the voice socket opens at the
    # fixture's origin, the engine spawns the simulated helper (through the
    # disclaim shim on macOS, with an empty environment), and the helper dials
    # the carrier at that same origin, which here answers nothing, so the
    # call is unplaced, in the helper's words. Nothing reaches xAI or a carrier.
    test "a Grok create over its wiring reaches only the fixture's origin and the simulated helper",
         %{home: home} do
      port = grok_stand!()
      record_port!(home, port)
      System.put_env(@flag, "http://127.0.0.1:#{port}")
      names = grok_subtree!()

      opts =
        CoreApplication.phone_call_transport_opts(:dev, home: home) ++
          [
            egress: @direct,
            xai_connect_ms: @arrival_ms,
            xai_handshake_read_ms: @arrival_ms,
            grok_names: names,
            grok_session: [
              sleep_guard: {Caffeinate, [os_type: {:unix, :linux}]},
              schedule: fn _message, _ms -> make_ref() end
            ]
          ]

      request = %{
        grok_request()
        | destination: "+12125550147",
          caller_number: "+16465550108"
      }

      assert {:error, {:not_sent, {:carrier, :unreachable}}} =
               Grok.Transport.create_session(request, opts)

      assert_receive {:voice_upgrade, "127.0.0.1", ^port, "model=grok-voice-3.0"}, @arrival_ms

      assert_receive {:stand_saw, "GET", "/v1/sim/carrier", ["fermix-sim-carrier"]},
                     @arrival_ms
    end

    test "refuses a variable it does not honour, never naming the vendor", %{home: home} do
      path = Path.join(home, @manifest)

      System.put_env(@flag, "http://127.0.0.1:4194/")

      assert CoreApplication.phone_call_transport_opts(:dev, home: home) ==
               [
                 refused:
                   {:eval_fixture_origin,
                    {:invalid_eval_fixture_origin, "http://127.0.0.1:4194/"}}
               ]

      System.put_env(@flag, "http://127.0.0.1:4194")

      assert CoreApplication.phone_call_transport_opts(:dev, home: home) ==
               [
                 refused:
                   {:eval_fixture_origin,
                    {:eval_fixture_manifest_missing, "http://127.0.0.1:4194", path}}
               ]

      record_port!(home, 4195)

      assert CoreApplication.phone_call_transport_opts(:dev, home: home) ==
               [
                 refused:
                   {:eval_fixture_origin,
                    {:eval_fixture_port_mismatch, "http://127.0.0.1:4194", path, 4195}}
               ]
    end

    test "a create and a hangup over its wiring reach the loopback stand-in", %{home: home} do
      port = stand!()
      record_port!(home, port)
      System.put_env(@flag, "http://127.0.0.1:#{port}")
      opts = CoreApplication.phone_call_transport_opts(:dev, home: home) ++ [egress: @direct]

      assert {:ok, %{session_id: @session, http_status: 201}} =
               Transport.create_session(request(), opts)

      assert_receive {:stand_saw, "POST", "127.0.0.1", ^port, "/v1/live/sessions"}, @arrival_ms

      assert {:ok, :accepted} = Transport.hangup(@session, @credentials, opts)

      assert_receive {:stand_saw, "POST", "127.0.0.1", ^port, "/v1/live/sessions/" <> hangup},
                     @arrival_ms

      assert hangup == @session <> "/hangup"
    end

    test "a refused variable refuses the create, the hangup and the attach; nothing is sent",
         %{home: home} do
      port = stand!()
      record_port!(home, port)
      System.put_env(@flag, "http://127.0.0.1:#{port}/")
      opts = CoreApplication.phone_call_transport_opts(:dev, home: home)

      assert [refused: {:eval_fixture_origin, {:invalid_eval_fixture_origin, _value}} = reason] =
               opts

      refused_everywhere!(opts ++ [egress: @direct], reason)
      refute_received {:stand_saw, _method, _host, _port, _path}
    end

    test "the sideband over its wiring attaches to the loopback stand-in", %{home: home} do
      port = stand!()
      record_port!(home, port)
      System.put_env(@flag, "http://127.0.0.1:#{port}")

      # The sideband's step limits are real timers: at the arrival bound,
      # neither runs out while this test still waits for the stand-in.
      opts =
        CoreApplication.phone_call_transport_opts(:dev, home: home) ++
          [
            egress: @direct,
            sideband_connect_ms: @arrival_ms,
            sideband_handshake_read_ms: @arrival_ms
          ]

      assert {:ok, pid} = Transport.attach(@session, @credentials, opts)

      assert_receive {:stand_saw, "GET", "127.0.0.1", ^port, path}, @arrival_ms
      assert path == "/v1/live/sessions/#{@session}/attach"
      assert_receive {:phone_call_transport, ^pid, :attached}, @arrival_ms
      Transport.stop(pid)
    end

    test "the sideband refuses a variable it does not honour", %{home: home} do
      System.put_env(@flag, "http://127.0.0.1:4194")
      opts = CoreApplication.phone_call_transport_opts(:dev, home: home) ++ [egress: @direct]

      assert {:error, {:eval_fixture_origin, {:eval_fixture_manifest_missing, _value, _path}}} =
               Transport.attach(@session, @credentials, opts)
    end

    test "the Manager's cleanup goes over the same wiring", %{home: home} do
      port = stand!()
      record_port!(home, port)
      System.put_env(@flag, "http://127.0.0.1:#{port}/")
      opts = CoreApplication.phone_call_transport_opts(:dev, home: home)

      row = %{carrier_profile: "telnyx_credential_v1", provider_session_id: @session}

      assert {:error, {:not_sent, {:eval_fixture_origin, _refusal}}} =
               CallTransport.cleanup_hangup(row, opts)

      refute_received {:stand_saw, _method, _host, _port, _path}
    end
  end

  # Every Grok create, hangup, attach and cleanup over `opts` is refused for
  # `reason`, before any bridge starts: no Grok subtree runs here at all.
  defp grok_refused_everywhere!(opts, reason) do
    assert {:error, {:not_sent, ^reason}} = Grok.Transport.create_session(grok_request(), opts)

    assert {:error, {:not_sent, ^reason}} =
             Grok.Transport.hangup(@grok_session, @credentials, opts)

    assert {:error, ^reason} = Grok.Transport.attach(@grok_session, @credentials, opts)
    assert {:error, {:not_sent, ^reason}} = Grok.Transport.cleanup_hangup(@grok_session, opts)
  end

  # Every create, hangup and attach over `opts` is refused for `reason`.
  defp refused_everywhere!(opts, reason) do
    assert {:error, {:not_sent, ^reason}} = Transport.create_session(request(), opts)
    assert {:error, {:not_sent, ^reason}} = Transport.hangup(@session, @credentials, opts)
    assert {:error, ^reason} = Transport.attach(@session, @credentials, opts)
  end

  defp environment_reads do
    [
      "System.get_env",
      "System.fetch_env",
      "Application.get_env",
      "Application.fetch_env",
      "Mix.env",
      "EvalFixture",
      @flag
    ]
  end

  defp request do
    %{
      api_key: @api_key,
      model: "gpt-live-1",
      voice: "marin",
      instructions: "Ask whether a table for two is free at seven on 2026-12-04.",
      context: [],
      destination: "+12125550147",
      caller_number: "+16465550108",
      sip_username: "invented-user-94",
      sip_password: "pw-Invented-0094"
    }
  end

  defp grok_request do
    Map.merge(%{request() | model: "grok-voice-3.0", voice: "eve"}, %{
      session_id: "phone_call_invented0094",
      parent_session: "main_invented0094"
    })
  end

  defp grok_stand! do
    server =
      start_supervised!(
        {Bandit,
         plug: {GrokStand, %{test: self()}}, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
        id: make_ref()
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    port
  end

  # A Grok subtree of the test's own, so no bridge it starts meets another test's.
  defp grok_subtree! do
    unique = System.unique_integer([:positive])

    names = %{
      supervisor: :"origins_grok_sup_#{unique}",
      registry: :"origins_grok_registry_#{unique}",
      sessions: :"origins_grok_sessions_#{unique}"
    }

    start_supervised!(Grok.Supervisor.child_spec(names))
    names
  end

  defp stand! do
    server =
      start_supervised!(
        {Bandit, plug: {Stand, %{test: self()}}, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
        id: make_ref()
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    port
  end

  defp record_port!(home, port), do: write_manifest!(home, Jason.encode!(%{"port" => port}))

  defp write_manifest!(home, text) do
    path = Path.join(home, @manifest)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  defp put_flag(nil), do: System.delete_env(@flag)
  defp put_flag(value), do: System.put_env(@flag, value)

  defp restore_flag(nil), do: System.delete_env(@flag)
  defp restore_flag(value), do: System.put_env(@flag, value)
end
