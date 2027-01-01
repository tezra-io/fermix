defmodule FermixChannels.Mobile.ManagementTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixChannels.Mobile.DeviceRegistry
  alias FermixChannels.Mobile.DeviceStore
  alias FermixChannels.Mobile.Discovery
  alias FermixChannels.Mobile.Management
  alias FermixChannels.Mobile.PairManager
  alias FermixChannels.Mobile.Supervisor, as: MobileSupervisor
  alias FermixChannels.Test.AppAttest
  alias FermixCore.Computers.Store, as: ComputerStore
  alias FermixTestSupport.SafeRm

  @endpoint_id "79b5562e8fe654f94078b112e8a98ba7901f853ae695bed7e0e3910bad049664"

  test "begin_pairing returns a canonical secret-bearing URI and terminal QR only" do
    identity = %{
      gateway_public_key: <<1::256>>,
      tls_fingerprint: <<2::256>>
    }

    opts = [
      config: [enabled: true],
      pair_manager: :pair,
      whereis: fn MobileSupervisor -> self() end,
      listener: :listener,
      open_pair: fn :pair ->
        {:ok,
         %{
           session_id: "session-id",
           secret: <<3::256>>,
           identity: identity,
           opened_at_ms: 1_000,
           expires_at_ms: 121_000
         }}
      end,
      listener_info: fn :listener -> {:ok, {{0, 0, 0, 0}, 40_321}} end,
      discover: fn ->
        {:ok, [%{address: "192.168.1.8", interface: "en0", scope: :lan}]}
      end,
      host_label: fn -> "workstation" end,
      profile: "fermix-macos"
    ]

    assert {:ok, result} = Management.begin_pairing(opts)
    assert result.session_id == "session-id"
    assert result.expires_in_s == 120
    assert String.starts_with?(result.uri, "fermix://pair?")
    assert String.contains?(result.qr, "██")
    refute Map.has_key?(result, :secret)

    query = result.uri |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    assert query["v"] == "2"
    assert query["port"] == "40321"
    assert query["name"] == "workstation"
    assert query["profile"] == "fermix-macos"
    # The platforms this engine pairs, so a phone of another kind says so
    # before it connects; an engine that paired Android alone sent none.
    assert query["phones"] == "android,ios"
    assert result.uri =~ "&phones=android%2Cios"
    assert Jason.decode!(query["candidates"]) == ["192.168.1.8"]
    assert Base.decode64!(query["gateway_pk"]) == <<1::256>>
    assert Base.decode64!(query["secret"]) == <<3::256>>
    assert query["tls_fp"] == Base.encode16(<<2::256>>, case: :lower)
  end

  # M62 §4.2: a ready rail adds its endpoint id, its relays in compact
  # `host:quic_port` form, and that list's revision; a rail that is not ready
  # adds nothing, and the phone learns the route at hello once it is.
  test "begin_pairing carries the rail's route only while it is ready" do
    candidate = %{
      "kind" => "iroh",
      "node_id" => @endpoint_id,
      "relays" => [
        %{"url" => "https://us1.relay.fermix.ai/", "quic_port" => 7842},
        %{"url" => "https://eu1.relay.fermix.ai/", "quic_port" => 7842}
      ],
      "relays_rev" => "0123456789abcdef"
    }

    ready = start_opts(iroh_helper: :rail, iroh_candidate: fn :rail -> {:ok, candidate} end)
    assert {:ok, %{uri: uri}} = Management.begin_pairing(ready)
    query = uri |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

    assert query["iroh"] == @endpoint_id
    assert query["relays"] == "us1.relay.fermix.ai:7842,eu1.relay.fermix.ai:7842"
    assert query["relays_rev"] == "0123456789abcdef"

    not_ready = start_opts(iroh_helper: :rail, iroh_candidate: fn :rail -> :none end)
    assert {:ok, %{uri: uri}} = Management.begin_pairing(not_ready)
    query = uri |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    refute Enum.any?(~w(iroh relays relays_rev), &Map.has_key?(query, &1))

    # Reach from anywhere off: the rail may be up, ready, for the home's
    # computers, and it is no route of a phone's. It is neither named nor
    # waited for.
    for_computers =
      start_opts(
        config: [enabled: true, iroh: false],
        iroh_helper: :rail,
        iroh_await_ready: fn :rail, _ms ->
          flunk("a rail that serves no phone is not waited for")
        end,
        iroh_candidate: fn :rail -> flunk("a rail that serves no phone names no route") end
      )

    assert {:ok, %{uri: uri}} = Management.begin_pairing(for_computers)
    query = uri |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    refute Enum.any?(~w(iroh relays relays_rev), &Map.has_key?(query, &1))
  end

  # D1(e): a host with many bridges counted as LAN put every one in the QR
  # link, which grew past what a phone scans, then past what the QR encoder
  # takes, and pairing could not start. hello_ack keeps 16, best first.
  test "begin_pairing puts at most 16 candidates in the link, best first" do
    candidates =
      for index <- 1..40,
          do: %{address: "172.17.0.#{index}", interface: "br#{index}", scope: :lan}

    opts = [
      config: [enabled: true],
      pair_manager: :pair,
      whereis: fn MobileSupervisor -> self() end,
      listener: :listener,
      open_pair: fn :pair ->
        {:ok,
         %{
           session_id: "session-id",
           secret: <<3::256>>,
           identity: %{gateway_public_key: <<1::256>>, tls_fingerprint: <<2::256>>},
           opened_at_ms: 1_000,
           expires_at_ms: 121_000
         }}
      end,
      listener_info: fn :listener -> {:ok, {{0, 0, 0, 0}, 40_321}} end,
      discover: fn -> {:ok, candidates} end,
      host_label: fn -> "workstation" end
    ]

    assert {:ok, result} = Management.begin_pairing(opts)
    query = result.uri |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

    assert Jason.decode!(query["candidates"]) ==
             candidates |> Enum.take(16) |> Enum.map(& &1.address)
  end

  test "begin_pairing closes its window when local QR setup fails" do
    test_pid = self()

    assert {:error, :listener_down} =
             Management.begin_pairing(
               config: [enabled: true],
               pair_manager: :pair,
               whereis: fn MobileSupervisor -> self() end,
               listener: :listener,
               open_pair: fn :pair ->
                 {:ok,
                  %{
                    session_id: "session-id",
                    secret: <<3::256>>,
                    identity: %{
                      gateway_public_key: <<1::256>>,
                      tls_fingerprint: <<2::256>>
                    },
                    opened_at_ms: 0,
                    expires_at_ms: 120_000
                  }}
               end,
               listener_info: fn :listener -> {:error, :listener_down} end,
               cancel_pair: fn :pair, "session-id" ->
                 send(test_pid, :cancelled)
                 :ok
               end
             )

    assert_receive :cancelled
  end

  test "approval, device listing, and revocation preserve facade boundaries" do
    device = %{
      device_id: "11111111-1111-4111-8111-111111111111",
      name: "Phone",
      model: "iPhone",
      created_at: ~U[2026-08-12 12:00:00Z],
      last_seen: nil
    }

    device_id = device.device_id

    assert {:ok, %{approved: true, device_id: ^device_id, name: "Phone"}} =
             Management.decide_pairing("session", true,
               config: [enabled: true],
               pair_manager: :pair,
               whereis: fn MobileSupervisor -> self() end,
               approve_pair: fn :pair, "session" -> {:ok, device} end
             )

    assert {:ok, %{devices: [listed]}} =
             Management.list_devices(
               config: [enabled: true],
               whereis: fn _manager -> self() end,
               device_store: :store,
               list_devices: fn :store -> {:ok, [device]} end
             )

    assert listed == %{
             device_id: device.device_id,
             name: "Phone",
             created_at: "2026-08-12T12:00:00Z",
             last_seen: nil
           }

    test_pid = self()

    assert {:ok, %{device_id: ^device_id}} =
             Management.revoke_device(device.device_id,
               config: [enabled: true],
               whereis: fn _manager -> self() end,
               device_registry: :registry,
               fetch_device: fn _store, ^device_id -> {:ok, Map.put(device, :kind, :phone)} end,
               revoke_device: fn :registry, id ->
                 send(test_pid, {:revoked, id})
                 :ok
               end
             )

    assert_received {:revoked, ^device_id}
  end

  test "revoking an unknown device yields the wire vocabulary, not a registry tuple" do
    # The raw {:device_not_found, id} tuple would reach the CLI as an
    # inspect() dump; the facade flattens it so `fermix devices revoke` can
    # render its typed message. The id is already in the caller's hands.
    assert {:error, :device_not_found} =
             Management.revoke_device("22222222-2222-4222-8222-222222222222",
               config: [enabled: true],
               whereis: fn _manager -> self() end,
               device_registry: :registry,
               fetch_device: fn _store, id -> {:error, {:device_not_found, id}} end,
               revoke_device: fn :registry, _id -> flunk("an unknown device is not revoked") end
             )
  end

  test "cancel_pairing closes the daemon-owned window" do
    test_pid = self()

    assert {:ok, %{cancelled: true}} =
             Management.cancel_pairing("session",
               config: [enabled: true],
               pair_manager: :pair,
               whereis: fn MobileSupervisor -> self() end,
               cancel_pair: fn :pair, "session" ->
                 send(test_pid, :cancelled)
                 :ok
               end
             )

    assert_received :cancelled
  end

  test "status reports configured lifecycle state without network probes" do
    opts = [
      config: [enabled: true, advertise_mdns: true, port: 4_031, push: [enabled: false]],
      pair_manager: :pair,
      listener: :listener,
      mdns_advertiser: :mdns,
      device_store: :store,
      refusal: fn :store -> :none end,
      whereis: fn MobileSupervisor -> self() end,
      listener_status: fn :listener -> {:listening, {{0, 0, 0, 0}, 4_031}} end,
      mdns_status: fn :mdns -> :advertising end,
      discover: fn ->
        {:ok,
         [
           %{address: "192.168.1.8", interface: "en0", scope: :lan},
           %{address: "100.64.1.2", interface: "utun4", scope: :tailnet}
         ]}
      end,
      list_devices: fn :store -> {:ok, [%{}]} end,
      latest_pair: fn :pair -> :none end,
      push_relay: fn DeviceRegistry -> :unknown end,
      load_identity: fn [] -> {:ok, %{gateway_public_key: <<7::256>>}} end
    ]

    assert {:ok, status} = Management.status(opts)
    assert status.enabled
    assert status.started
    assert status.listener.status == :ready
    assert status.mdns == :advertising
    assert status.tailnet.detected
    assert status.tailnet.candidates == ["100.64.1.2"]
    assert status.apns == %{enabled: false, credentials: :missing, delivery: :down, reason: nil}
    assert status.paired_devices == 1
  end

  test "health requires enabled listener, strict identity, and reports paired count" do
    opts = [
      config: [enabled: true],
      listener: :listener,
      device_store: :store,
      listener_status: fn :listener -> {:listening, {{127, 0, 0, 1}, 4_031}} end,
      load_identity: fn _opts -> {:ok, :identity} end,
      list_devices: fn :store -> {:ok, [%{}, %{}]} end
    ]

    assert {:ok, %{listener: :ready, identity: :ready, paired_devices: 2}} =
             Management.health(opts)
  end

  # A desktop's row lives in the same store, but the count is the channel's
  # phones, as the phone surfaces show it beside their list.
  test "the paired count is the phones', never a desktop" do
    rows = [%{kind: :phone}, %{kind: :desktop}, %{}]

    opts = [
      config: [enabled: true],
      listener: :listener,
      device_store: :store,
      listener_status: fn :listener -> {:listening, {{127, 0, 0, 1}, 4_031}} end,
      load_identity: fn _opts -> {:ok, :identity} end,
      list_devices: fn :store -> {:ok, rows} end
    ]

    assert {:ok, %{paired_devices: 2}} = Management.health(opts)
  end

  test "health fails closed while disabled or dormant" do
    assert {:error, :mobile_disabled} = Management.health(config: [enabled: false])

    assert {:error, :listener_down} =
             Management.health(
               config: [enabled: true],
               listener: :listener,
               listener_status: fn :listener -> :dormant end
             )
  end

  # The un-stubbed world every fresh install and upgrader lives in: the flag is
  # off, so no PairManager/DeviceStore/Listener process exists. Each pairing
  # entry point must refuse with :mobile_disabled BEFORE any process call —
  # without the gate these surfaced as raw `{:dependency_exit, _, {:noproc, _}}`
  # tuples, and the CLI's "mobile channel is off" copy was unreachable from a
  # real daemon. The paired devices are a file, and answer from it.
  test "every pairing entry point refuses :mobile_disabled with the flag off and no subtree" do
    root = SafeRm.make_tmp_dir!("mobile-management-off")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    off = [config: [enabled: false], root: root, whereis: fn _manager -> nil end]

    assert {:error, :mobile_disabled} = Management.begin_pairing(off)
    assert {:error, :mobile_disabled} = Management.await_pairing("session", 1_000, off)
    assert {:error, :mobile_disabled} = Management.decide_pairing("session", true, off)
    assert {:error, :mobile_disabled} = Management.decide_pairing("session", false, off)
    assert {:error, :mobile_disabled} = Management.cancel_pairing("session", off)
    assert {:ok, %{devices: []}} = Management.list_devices(off)

    assert {:error, :device_not_found} =
             Management.revoke_device("11111111-1111-4111-8111-111111111111", off)

    refute File.exists?(Path.join(root, "mobile"))
  end

  # M106 §8, D3: the Fermix app is the owner's first inbox while a phone is
  # paired: the phones' channel on, and a phone whose pairing completed (it
  # said hello). The home's computers are no phones. One answer for the
  # daemon (the running store) and a tree-less CLI (the file).
  describe "phone_paired?/1" do
    test "a phone that said hello counts; one still pairing, or a computer, does not" do
      phone = %{
        device_attrs("11111111-1111-4111-8111-111111111111")
        | last_seen: ~U[2026-09-02 08:00:00Z]
      }

      pairing = device_attrs("22222222-2222-4222-8222-222222222222")

      computer = %{
        computer_attrs("33333333-3333-4333-8333-333333333333", "studio", true)
        | last_seen: ~U[2026-09-02 08:00:00Z]
      }

      running = fn devices ->
        [
          config: [enabled: true],
          device_store: :store,
          whereis: fn _name -> self() end,
          list_devices: fn :store -> {:ok, devices} end
        ]
      end

      assert Management.phone_paired?(running.([phone, computer]))
      refute Management.phone_paired?(running.([pairing, computer]))
      refute Management.phone_paired?(running.([]))
    end

    test "the phones' channel off counts no phone, and the store is not read" do
      off = [
        config: [enabled: false],
        whereis: fn _name -> self() end,
        list_devices: fn _store -> flunk("the channel is off: nothing is read") end
      ]

      refute Management.phone_paired?(off)
    end

    test "a tree-less process reads the stored file, as the daemon reads its store" do
      phone = %{
        device_attrs("44444444-4444-4444-8444-444444444444")
        | last_seen: ~U[2026-09-03 07:00:00Z]
      }

      root = stored_root([phone])

      assert Management.phone_paired?(
               config: [enabled: true],
               root: root,
               whereis: fn _name -> nil end
             )

      refute Management.phone_paired?(
               config: [enabled: true],
               root: stored_root([]),
               whereis: fn _name -> nil end
             )
    end

    test "a store that cannot be read counts no phone, and says so" do
      unreadable = [
        config: [enabled: true],
        device_store: :store,
        whereis: fn _name -> self() end,
        list_devices: fn :store -> {:error, :disk_full} end
      ]

      log = capture_log(fn -> refute Management.phone_paired?(unreadable) end)
      assert log =~ "whether a phone is paired could not be read"
    end
  end

  # M106 §8, D9: on an Always On server the owner's Mac reaches the chat
  # through its computer's link, so a computer of the home makes the Mac chat
  # an inbox: a desktop row, connected or not, whatever the phone channel's
  # switch says, since a computer's link is none of a phone's settings.
  # One answer for the daemon (the running store) and a tree-less CLI (the
  # file), from the same rows.
  describe "computer_linked?/1" do
    test "a computer of the home counts, connected or not; a phone alone does not" do
      computer = computer_attrs("55555555-5555-4555-8555-555555555555", "studio", true)

      phone = %{
        device_attrs("66666666-6666-4666-8666-666666666666")
        | last_seen: ~U[2026-09-02 08:00:00Z]
      }

      running = fn devices ->
        [
          config: [enabled: true],
          device_store: :store,
          whereis: fn _name -> self() end,
          list_devices: fn :store -> {:ok, devices} end
        ]
      end

      assert Management.computer_linked?(running.([computer]))
      refute Management.computer_linked?(running.([phone]))
      refute Management.computer_linked?(running.([]))

      # The phone channel off: the computer is linked all the same.
      off = &Keyword.put(running.(&1), :config, enabled: false)
      assert Management.computer_linked?(off.([computer]))
      refute Management.computer_linked?(off.([phone]))
    end

    test "the daemon's running store and a tree-less read of the file agree" do
      computer = computer_attrs("77777777-7777-4777-8777-777777777777", "studio", true)
      {:ok, stored} = DeviceStore.list(root: stored_root([computer]))

      daemon = [
        config: [enabled: true],
        device_store: :store,
        whereis: fn _name -> self() end,
        list_devices: fn :store -> {:ok, stored} end
      ]

      treeless = [
        config: [enabled: true],
        root: stored_root([computer]),
        whereis: fn _ -> nil end
      ]

      assert Management.computer_linked?(daemon)
      assert Management.computer_linked?(treeless)

      refute Management.computer_linked?(
               config: [enabled: true],
               root: stored_root([]),
               whereis: fn _name -> nil end
             )
    end

    test "a store that cannot be read counts no computer, and says so" do
      unreadable = [
        config: [enabled: true],
        device_store: :store,
        whereis: fn _name -> self() end,
        list_devices: fn :store -> {:error, :disk_full} end
      ]

      log = capture_log(fn -> refute Management.computer_linked?(unreadable) end)
      assert log =~ "whether a computer is linked could not be read"
    end
  end

  test "health surfaces missing or invalid identity and device-store failures" do
    base = [
      config: [enabled: true],
      listener: :listener,
      device_store: :store,
      listener_status: fn :listener -> {:listening, {{127, 0, 0, 1}, 4_031}} end
    ]

    assert {:error, {:identity_unavailable, :missing}} =
             Management.health(base ++ [load_identity: fn _opts -> {:error, :missing} end])

    assert {:error, {:identity_unavailable, :unsafe_permissions}} =
             Management.health(
               base ++ [load_identity: fn _opts -> {:error, :unsafe_permissions} end]
             )

    assert {:error, {:device_store_unavailable, :disk_full}} =
             Management.health(
               base ++
                 [
                   load_identity: fn _opts -> {:ok, :identity} end,
                   list_devices: fn :store -> {:error, :disk_full} end
                 ]
             )
  end

  describe "v1 pairing sessions over a real PairManager" do
    setup do
      clock = start_supervised!({Agent, fn -> 50_000 end})

      manager =
        start_supervised!(
          {PairManager,
           name: nil,
           clock: fn -> Agent.get(clock, & &1) end,
           wall_clock: fn -> ~U[2026-09-26 12:00:00Z] end,
           schedule_timer: fn _message, _delay -> make_ref() end,
           cancel_timer: fn _ref -> :ok end,
           ensure_identity: fn ->
             {:ok, %{gateway_public_key: <<1::256>>, tls_fingerprint: <<2::256>>}}
           end,
           activate_listener: fn _identity -> :ok end,
           persist_device: fn device -> {:ok, device} end,
           emit_pair: fn _status, _duration_us, _facts -> :ok end,
           status_fetch: fn -> {:ok, %{serials: MapSet.new(), max_age_ms: 86_400_000}} end,
           session_id_generator: fn -> "pair-session" end,
           device_id_generator: fn -> "device-id" end,
           secret_generator: fn -> <<3::256>> end,
           salt_generator: fn -> <<4::256>> end}
        )

      opts = [
        config: [enabled: true],
        pair_manager: manager,
        whereis: fn MobileSupervisor -> self() end,
        listener: :listener,
        device_store: :store,
        refusal: fn :store -> :none end,
        listener_info: fn :listener -> {:ok, {{0, 0, 0, 0}, 40_321}} end,
        discover: fn -> {:ok, [%{address: "192.168.1.8", interface: "en0", scope: :lan}]} end,
        push_relay: fn DeviceRegistry -> :unknown end,
        host_label: fn -> "workstation" end
      ]

      %{clock: clock, manager: manager, opts: opts}
    end

    test "start answers the waiting view and the pairing link, never the secret alone", ctx do
      assert {:ok, result} = Management.pair_start(ctx.opts)
      assert Map.keys(result) |> Enum.sort() == [:session, :uri]

      assert result.session == %{
               session_id: "pair-session",
               state: :awaiting_scan,
               ttl_ms: 120_000,
               request: nil,
               outcome: nil,
               failure: nil
             }

      query = result.uri |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
      assert String.starts_with?(result.uri, "fermix://pair?")
      assert query["port"] == "40321"
      assert Base.decode64!(query["secret"]) == <<3::256>>

      assert {:error, :pairing_active} = Management.pair_start(ctx.opts)
    end

    # The app turns the phone on and opens its first window in one step, and
    # that window is what starts the remote rail: a link made before the rail
    # was ready carried no route, and a phone on another network had nothing
    # to dial. The link waits for a rail still starting, within a bound under
    # the 10 s a client gives the call, and reads the route after it.
    test "start waits for a rail still starting, so the link carries its route", ctx do
      opts =
        [
          iroh_helper: :rail,
          iroh_await_ready: fn :rail, wait_ms ->
            send(self(), {:rail_awaited, wait_ms})
            Process.put(:rail_ready, true)
            %{state: :ready}
          end,
          iroh_candidate: fn :rail ->
            if Process.get(:rail_ready), do: {:ok, iroh_candidate()}, else: :none
          end
        ] ++ ctx.opts

      assert {:ok, %{uri: uri}} = Management.pair_start(opts)
      query = uri |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      assert query["iroh"] == @endpoint_id
      assert query["relays"] == "us1.relay.fermix.ai:7842"
      assert_received {:rail_awaited, wait_ms}
      assert wait_ms in 1..5_000
    end

    test "a rail still starting past the wait leaves the link to this network, and says so",
         ctx do
      opts =
        [
          iroh_helper: :rail,
          iroh_await_ready: fn :rail, _wait_ms -> :timeout end,
          iroh_candidate: fn :rail -> :none end
        ] ++ ctx.opts

      {result, log} = with_log(fn -> Management.pair_start(opts) end)
      assert {:ok, %{uri: uri}} = result
      query = uri |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      assert Jason.decode!(query["candidates"]) == ["192.168.1.8"]
      refute Enum.any?(~w(iroh relays relays_rev), &Map.has_key?(query, &1))
      assert log =~ "remote reach was still starting"
    end

    test "get counts the window down and shows the phone that asked", ctx do
      assert {:ok, _started} = Management.pair_start(ctx.opts)
      Agent.update(ctx.clock, &(&1 + 2_000))

      assert {:ok, %{state: :awaiting_scan, ttl_ms: 118_000}} =
               Management.pair_get("pair-session", ctx.opts)

      submit_request(ctx)

      assert {:ok, view} = Management.pair_get("pair-session", ctx.opts)
      assert view.state == :awaiting_decision
      assert view.ttl_ms == 118_000
      assert view.outcome == nil
      assert view.failure == nil

      assert view.request == %{
               device_name: "Pixel 9 Pro",
               model: "Google Pixel 9 Pro",
               platform: "android",
               app_version: "1.0.0",
               sas: "481062",
               build_role: :development,
               boot_state: %{verified: true, locked: true},
               attestation: :verified
             }
    end

    # M19 §6.5: an iPhone's proof says which app and which Apple device, and
    # nothing of its boot. From iOS 27 it names its build; before, its role
    # rests on Apple's environment alone, so the owner is told that and no role.
    test "get shows an iPhone by what App Attest proved", ctx do
      for {category, role, environment, build_role, proof} <- [
            {4, :release, :production, :release, :app_attest},
            {3, :development, :development, :development, :app_attest},
            {nil, :release, :production, nil, {:app_attest, :production}},
            {nil, :development, :development, nil, {:app_attest, :development}}
          ] do
        assert {:ok, _started} = Management.pair_start(ctx.opts)

        assert {:ok, _request} =
                 PairManager.submit_request(ctx.manager, "pair-session", %{
                   name: "Maya's iPhone",
                   model: "iPhone17,5",
                   app_version: "1.0.0",
                   platform: "ios",
                   noise_pk: <<5::256>>,
                   sas: "481062",
                   attestation: %{
                     platform: "ios",
                     signer_role: role,
                     environment: environment,
                     app_id: "T3STT34M1D.io.tezra.fermix.test",
                     app_attest_pk: AppAttest.spki_der(<<4, 7::512>>),
                     validation_category: category,
                     bundle_version: if(category, do: "412")
                   },
                   socket_pid: self()
                 })

        assert {:ok, %{state: :awaiting_decision, request: request}} =
                 Management.pair_get("pair-session", ctx.opts)

        assert request == %{
                 device_name: "Maya's iPhone",
                 model: "iPhone17,5",
                 platform: "ios",
                 app_version: "1.0.0",
                 sas: "481062",
                 build_role: build_role,
                 boot_state: nil,
                 attestation: proof
               }

        assert {:ok, %{state: :denied}} = Management.pair_decide("pair-session", false, ctx.opts)
      end
    end

    # MILESTONE_51_MANAGEMENT_MOBILE_PAIRING §4: a refused proof never reaches
    # the owner; the session ends failed with the check that refused it, and
    # nothing was asked, so there is no request to show.
    test "a refused attestation ends the session failed, naming its check", ctx do
      for {reason, check, platform} <- [
            {:attestation, :root_of_trust, "android"},
            {:attestation_unavailable, :revocation, "android"},
            {:platform_unsupported, :platform, "android"},
            {:attestation, :platform, "ios"},
            {:attestation, :apple_nonce, "ios"}
          ] do
        assert {:ok, _started} = Management.pair_start(ctx.opts)
        refusal = %{reason: reason, check: check, platform: platform}
        assert :ok = PairManager.refuse(ctx.manager, "pair-session", refusal)

        assert {:ok, view} = Management.pair_get("pair-session", ctx.opts)
        assert view.state == :failed
        assert view.failure == %{reason: reason, check: check}
        assert view.request == nil
        assert view.outcome == nil
        assert view.ttl_ms == nil
      end
    end

    # The app reads a sentence for a refused proof, and core holds one per
    # check: a check with none would fail the view the owner is waiting on.
    test "every check that can refuse a proof has a sentence for the owner", ctx do
      alias FermixChannels.Mobile.Attestation
      alias FermixCore.Management.Mobile, as: Wire

      for check <- Attestation.checks() do
        assert {:ok, _started} = Management.pair_start(ctx.opts)
        refusal = %{reason: :attestation, check: check, platform: "ios"}
        assert :ok = PairManager.refuse(ctx.manager, "pair-session", refusal)

        assert {:ok, %{"state" => "failed", "failure" => failure}} =
                 Wire.pair_get("pair-session", [provider: Management] ++ ctx.opts)

        assert %{"code" => "refused", "sentence" => sentence} = failure
        assert sentence in Wire.sentences()
      end

      assert length(Attestation.checks()) == 14
    end

    test "approve ends approved with the new device id and keeps who was approved", ctx do
      assert {:ok, _started} = Management.pair_start(ctx.opts)
      submit_request(ctx)

      assert {:ok, view} = Management.pair_decide("pair-session", true, ctx.opts)
      assert view.state == :approved
      assert view.ttl_ms == nil
      assert view.outcome == %{device_id: "device-id"}
      assert view.failure == nil
      assert view.request.device_name == "Pixel 9 Pro"
      assert {:ok, ^view} = Management.pair_get("pair-session", ctx.opts)
    end

    test "deny ends denied", ctx do
      assert {:ok, _started} = Management.pair_start(ctx.opts)
      submit_request(ctx)

      assert {:ok, %{state: :denied, outcome: %{reason: :denied}, failure: nil, ttl_ms: nil}} =
               Management.pair_decide("pair-session", false, ctx.opts)
    end

    test "a decision with no phone waiting is refused and leaves the window open", ctx do
      assert {:ok, _started} = Management.pair_start(ctx.opts)

      assert {:error, :request_missing} = Management.pair_decide("pair-session", true, ctx.opts)
      assert {:error, :request_missing} = Management.pair_decide("pair-session", false, ctx.opts)
      assert {:ok, %{state: :awaiting_scan}} = Management.pair_get("pair-session", ctx.opts)
    end

    test "approving a phone that already disconnected fails the session", ctx do
      assert {:ok, _started} = Management.pair_start(ctx.opts)
      socket = spawn(fn -> receive do: (:stop -> :ok) end)
      submit_request(ctx, socket)
      monitor = Process.monitor(socket)
      send(socket, :stop)
      assert_receive {:DOWN, ^monitor, :process, ^socket, _reason}

      assert {:ok, view} = Management.pair_decide("pair-session", true, ctx.opts)
      assert view.state == :failed
      assert view.failure == %{reason: :device_disconnected}
      assert view.outcome == nil
      assert view.ttl_ms == nil
    end

    test "cancel ends cancelled, and cancelling a finished session changes nothing", ctx do
      assert {:ok, _started} = Management.pair_start(ctx.opts)

      assert {:ok, cancelled} = Management.pair_cancel("pair-session", ctx.opts)
      assert cancelled.state == :cancelled
      assert cancelled.outcome == %{reason: :cancelled}
      assert {:ok, ^cancelled} = Management.pair_cancel("pair-session", ctx.opts)
      assert {:ok, ^cancelled} = Management.pair_decide("pair-session", true, ctx.opts)
    end

    test "an approved session stays approved when cancelled afterwards", ctx do
      assert {:ok, _started} = Management.pair_start(ctx.opts)
      submit_request(ctx)
      assert {:ok, approved} = Management.pair_decide("pair-session", true, ctx.opts)

      assert {:ok, ^approved} = Management.pair_cancel("pair-session", ctx.opts)
    end

    test "the end of the window reads as expired with a timeout outcome", ctx do
      assert {:ok, _started} = Management.pair_start(ctx.opts)
      Agent.update(ctx.clock, &(&1 + PairManager.max_ttl_ms()))

      assert {:ok, %{state: :expired, outcome: %{reason: :timeout}, ttl_ms: nil}} =
               Management.pair_get("pair-session", ctx.opts)
    end

    # R1-5: failures refuse the addresses that made them and never end the
    # window, so the owner's phone can still scan it.
    test "failed handshakes from many addresses leave the session waiting for a scan", ctx do
      assert {:ok, _started} = Management.pair_start(ctx.opts)

      for host <- 1..10, _attempt <- 1..5 do
        PairManager.record_failure(ctx.manager, "pair-session", {192, 168, 1, host})
      end

      assert {:ok, %{state: :awaiting_scan, failure: nil, outcome: nil}} =
               Management.pair_get("pair-session", ctx.opts)
    end

    test "an id the daemon does not retain is unknown to every verb", ctx do
      assert {:error, :unknown_pairing_session} = Management.pair_get("other", ctx.opts)
      assert {:error, :unknown_pairing_session} = Management.pair_decide("other", true, ctx.opts)
      assert {:error, :unknown_pairing_session} = Management.pair_cancel("other", ctx.opts)
    end

    test "status names the open window, then the newest finished one", ctx do
      status_opts =
        ctx.opts ++
          [
            listener_status: fn :listener -> {:listening, {{0, 0, 0, 0}, 40_321}} end,
            mdns_status: fn _mdns -> :advertising end,
            list_devices: fn :store -> {:ok, []} end,
            load_identity: fn [] -> {:error, {:identity_artifact_missing, "gateway_key"}} end
          ]

      assert {:ok, %{pairing: nil}} = Management.status(status_opts)

      assert {:ok, _started} = Management.pair_start(ctx.opts)

      assert {:ok, %{pairing: %{session_id: "pair-session", state: :awaiting_scan}}} =
               Management.status(status_opts)

      assert {:ok, _cancelled} = Management.pair_cancel("pair-session", ctx.opts)

      assert {:ok, %{pairing: %{session_id: "pair-session", state: :cancelled}}} =
               Management.status(status_opts)
    end
  end

  describe "v1 refusals" do
    test "with the channel off every pairing verb refuses before any process call" do
      off = [config: [enabled: false]] ++ unreachable_processes()

      assert {:error, :mobile_disabled} = Management.pair_start(off)
      assert {:error, :mobile_disabled} = Management.pair_get("pair-session", off)
      assert {:error, :mobile_disabled} = Management.pair_decide("pair-session", true, off)
      assert {:error, :mobile_disabled} = Management.pair_cancel("pair-session", off)
    end

    test "a surface refused this boot is named, before any process call" do
      refused =
        [config: [enabled: true], device_store: :store] ++
          Keyword.put(unreachable_processes(), :refusal, fn :store -> {:error, :bad_store} end)

      assert {:error, :mobile_surface_refused} = Management.pair_start(refused)
      assert {:error, :mobile_surface_refused} = Management.pair_get("pair-session", refused)

      assert {:error, :mobile_surface_refused} =
               Management.pair_decide("pair-session", false, refused)

      assert {:error, :mobile_surface_refused} = Management.pair_cancel("pair-session", refused)
    end

    # The subtree this boot registered is not running: there is no process to
    # call, and a restart is what starts it.
    test "an enabled channel that has not started yet is named, before any process call" do
      not_started =
        [config: [enabled: true], pair_manager: :pair, device_store: :store] ++
          Keyword.merge(unreachable_processes(),
            refusal: fn :store -> :none end,
            whereis: fn MobileSupervisor -> nil end,
            held_at_boot: fn -> [] end,
            setup_ready: fn -> flunk("a channel this boot did not hold waits for no setup") end
          )

      assert {:error, :mobile_not_started} = Management.pair_start(not_started)
      assert {:error, :mobile_not_started} = Management.pair_get("pair-session", not_started)

      assert {:error, :mobile_not_started} =
               Management.pair_decide("pair-session", true, not_started)

      assert {:error, :mobile_not_started} = Management.pair_cancel("pair-session", not_started)
    end

    # A boot whose setup was not finished registers no transport, the phone
    # among them, so a restart starts nothing until setup is finished. Once it
    # is, a restart does, and the channel is named as not started.
    test "an enabled channel this boot held for setup waits for setup, then for a restart" do
      held = fn ready? ->
        [config: [enabled: true], pair_manager: :pair, device_store: :store] ++
          Keyword.merge(unreachable_processes(),
            refusal: fn :store -> :none end,
            whereis: fn MobileSupervisor -> nil end,
            held_at_boot: fn -> [MobileSupervisor] end,
            setup_ready: fn -> ready? end
          )
      end

      assert {:error, :mobile_waiting_for_setup} = Management.pair_start(held.(false))

      assert {:error, :mobile_waiting_for_setup} =
               Management.pair_get("pair-session", held.(false))

      assert {:error, :mobile_waiting_for_setup} =
               Management.pair_decide("pair-session", true, held.(false))

      assert {:error, :mobile_waiting_for_setup} =
               Management.pair_cancel("pair-session", held.(false))

      assert {:error, :mobile_not_started} = Management.pair_start(held.(true))
    end

    test "status names a hold for setup only while setup is not finished" do
      base = [
        config: [enabled: true, push: [enabled: false]],
        device_store: :store,
        refusal: fn :store -> :none end,
        whereis: fn MobileSupervisor -> nil end,
        held_at_boot: fn -> [MobileSupervisor] end,
        load_identity: fn [] -> {:error, :enoent} end,
        list_devices: fn :store -> {:ok, []} end
      ]

      assert {:ok, %{started: false, hold: :setup}} =
               Management.status(Keyword.put(base, :setup_ready, fn -> false end))

      assert {:ok, %{started: false, hold: nil}} =
               Management.status(Keyword.put(base, :setup_ready, fn -> true end))

      assert {:ok, %{enabled: false, hold: nil}} =
               Management.status(
                 Keyword.merge(base,
                   config: [enabled: false],
                   setup_ready: fn -> flunk("a channel turned off is not held") end
                 )
               )
    end

    # The switch thrown while the boot held the subtree has nothing to start:
    # the answer says whether setup or a restart is what it waits for.
    test "turning the channel on while the boot held it names what it waits for" do
      # No subtree is registered: there is nothing to align.
      not_ready = fn -> {:error, :not_ready} end
      held = [align: not_ready, held_at_boot: fn -> [MobileSupervisor] end]

      assert {:error, :waiting_for_setup} =
               Management.apply_enabled(true, [setup_ready: fn -> false end] ++ held)

      assert {:error, :not_ready} =
               Management.apply_enabled(true, [setup_ready: fn -> true end] ++ held)

      assert {:error, :not_ready} =
               Management.apply_enabled(true,
                 align: not_ready,
                 held_at_boot: fn -> [] end,
                 setup_ready: fn -> flunk("a boot that held nothing waits for no setup") end
               )
    end

    # A subtree that runs with the phone's switch off runs for the home's
    # computers. SEC-4 still holds of it: the running subtree, never the
    # switch, decides whether a device is listed and revoked, so none is
    # hidden or kept while it could still connect. What the switch decides is
    # the phone: none is paired while it is off.
    test "a subtree that runs with the phone's switch off revokes, and pairs no phone" do
      running_but_off =
        start_opts(
          config: [enabled: false],
          refusal: fn :store -> flunk("a running subtree refused nothing") end
        )

      assert {:error, :mobile_disabled} =
               Management.pair_start(
                 Keyword.put(running_but_off, :open_pair, fn :pair ->
                   flunk("no pairing window opens while phones are not served")
                 end)
               )

      test_pid = self()

      revoking =
        Keyword.put(running_but_off, :revoke_device, fn :registry, id ->
          send(test_pid, {:revoked, id})
          :ok
        end)
        |> Keyword.put(:device_registry, :registry)
        |> Keyword.put(:fetch_device, fn _store, _id -> {:ok, %{kind: :phone}} end)

      assert {:ok, %{device_id: "known"}} = Management.devices_revoke("known", revoking)
      assert_received {:revoked, "known"}
    end

    test "turning the switch off does not stop a live phone from being revoked" do
      registry =
        start_supervised!(
          {DeviceRegistry,
           name: :"revoke_off_registry_#{System.unique_integer([:positive])}",
           device_store: :store,
           authorize_device: fn :store, id -> {:ok, %{device_id: id}} end,
           delete_device: fn :store, _id -> :ok end}
        )

      socket = spawn_socket()
      assert :ok = DeviceRegistry.attach(registry, "live-phone", socket)

      opts = [
        config: [enabled: false],
        pair_manager: :pair,
        device_registry: registry,
        whereis: fn MobileSupervisor -> self() end,
        fetch_device: fn _store, "live-phone" -> {:ok, %{kind: :phone}} end
      ]

      assert {:ok, %{device_id: "live-phone"}} = Management.devices_revoke("live-phone", opts)
      assert_receive {:socket_message, ^socket, {:mobile_revoked, "live-phone"}}

      # The phone channel reads off and not started, though the subtree runs:
      # what runs then serves the home's computers.
      assert {:ok, status} =
               Management.status(
                 serving_opts(config: [enabled: false], list_devices: fn :store -> {:ok, []} end)
               )

      refute status.enabled
      refute status.started
      assert status.remote == %{state: :off}
    end

    test "an identity step failure is named and its reason logged" do
      reason = {:identity_incomplete, ["/home/o/.fermix/mobile/tls.crt"]}

      log =
        capture_log(fn ->
          assert {:error, :identity_unavailable} =
                   Management.pair_start(
                     start_opts(open_pair: fn :pair -> {:error, {:identity, reason}} end)
                   )
        end)

      assert log =~ "mobile pairing could not start"
      assert log =~ "identity_incomplete"
    end

    # The identity guard reads the trust store to tell a first pairing from a
    # lost identity; a store it cannot read says nothing about the identity.
    test "a trust store the identity guard cannot read is named for the store" do
      reason = {:identity, {:device_store_unavailable, {:devices_decode_failed, :bad}}}

      log =
        capture_log(fn ->
          assert {:error, :device_store_unavailable} =
                   Management.pair_start(start_opts(open_pair: fn :pair -> {:error, reason} end))
        end)

      assert log =~ "(device_store_unavailable)"
      assert log =~ "devices_decode_failed"
    end

    test "a listener that cannot start is named, whether at activation or afterwards" do
      eaddrinuse = {:shutdown, {:failed_to_start_child, :listener, :eaddrinuse}}

      log =
        capture_log(fn ->
          assert {:error, :listener_unavailable} =
                   Management.pair_start(
                     start_opts(open_pair: fn :pair -> {:error, {:listener, eaddrinuse}} end)
                   )
        end)

      assert log =~ "eaddrinuse"
      test_pid = self()

      capture_log(fn ->
        assert {:error, :listener_unavailable} =
                 Management.pair_start(
                   start_opts(
                     listener_info: fn :listener -> {:error, :not_listening} end,
                     cancel_pair: fn :pair, "pair-session" ->
                       send(test_pid, :window_closed)
                       :ok
                     end
                   )
                 )
      end)

      assert_received :window_closed
    end

    test "a second window and any failure outside the two steps pass through unchanged" do
      assert {:error, :pairing_active} =
               Management.pair_start(
                 start_opts(open_pair: fn :pair -> {:error, :pairing_active} end)
               )

      # The step decides, not the spelling: an untagged identity-shaped reason
      # is not an identity refusal.
      for reason <- [
            {:invalid_generated_id, ""},
            :invalid_random_bytes,
            {:unsafe_permissions, "/home/o/.fermix/mobile/gateway_key", 0o644, 0o600}
          ] do
        assert {:error, ^reason} =
                 Management.pair_start(start_opts(open_pair: fn :pair -> {:error, reason} end))
      end
    end
  end

  describe "devices_list/1" do
    test "rows are oldest first, carry the v1 fields, and never key or token material" do
      newer = device("22222222-2222-4222-8222-222222222222", ~U[2026-09-02 12:00:00Z], "token")
      older = device("11111111-1111-4111-8111-111111111111", ~U[2026-09-01 12:00:00Z], nil)

      assert {:ok, [first, second]} =
               Management.devices_list(
                 serving_opts(list_devices: fn :store -> {:ok, [newer, older]} end)
               )

      assert first == %{
               device_id: older.device_id,
               name: "Pixel",
               model: "Google Pixel 9 Pro",
               kind: :phone,
               platform: nil,
               signer_role: nil,
               boot_state: nil,
               push_registered: false,
               created_at: "2026-09-01T12:00:00Z",
               last_seen: nil
             }

      assert second.device_id == newer.device_id
      assert second.push_registered

      for row <- [first, second], key <- [:noise_pk, :push_token, :apns_key_salt] do
        refute Map.has_key?(row, key)
      end
    end

    test "a phone paired with a verified attestation shows what it proved" do
      attested =
        "33333333-3333-4333-8333-333333333333"
        |> device(~U[2026-10-11 08:00:00Z], nil)
        |> Map.merge(%{
          platform: "android",
          signer_role: :release,
          version_code: 7,
          boot_state: :verified,
          device_locked: true
        })

      assert {:ok, [row]} =
               Management.devices_list(
                 serving_opts(list_devices: fn :store -> {:ok, [attested]} end)
               )

      assert row.platform == "android"
      assert row.signer_role == :release
      assert row.boot_state == %{verified: true, locked: true}
    end

    test "a paired iPhone shows its platform and role, and no boot state or key" do
      iphone =
        "44444444-4444-4444-8444-444444444444"
        |> device(~U[2026-11-03 14:00:00Z], nil)
        |> Map.merge(%{
          platform: "ios",
          signer_role: :release,
          app_id: "T3STT34M1D.io.tezra.fermix.test",
          app_attest_pk: AppAttest.spki_der(<<4, 7::512>>),
          app_attest_env: :production,
          app_attest_counter: 12,
          app_validation_category: 4,
          app_bundle_version: "412"
        })

      assert {:ok, [row]} =
               Management.devices_list(
                 serving_opts(list_devices: fn :store -> {:ok, [iphone]} end)
               )

      assert {row.platform, row.signer_role, row.boot_state} == {"ios", :release, nil}
      refute Enum.any?(Map.keys(row), &String.starts_with?(Atom.to_string(&1), "app_"))

      # Its proof named no build: the list shows no role, as the request did.
      unnamed = %{iphone | app_validation_category: nil}

      assert {:ok, [row]} =
               Management.devices_list(
                 serving_opts(list_devices: fn :store -> {:ok, [unnamed]} end)
               )

      assert {row.platform, row.signer_role, row.boot_state} == {"ios", nil, nil}
    end

    test "at most 64 rows are listed" do
      devices =
        for index <- 1..65 do
          created_at = DateTime.add(~U[2026-09-01 00:00:00Z], index, :second)
          device("device-#{index}", created_at, nil)
        end

      assert {:ok, rows} =
               Management.devices_list(
                 serving_opts(list_devices: fn :store -> {:ok, devices} end)
               )

      assert length(rows) == 64
      assert List.first(rows).device_id == "device-1"
      assert List.last(rows).device_id == "device-64"
    end

    # D6: listing and revoking read the trust store itself while the subtree
    # is not running, the two configurations a paired-device file can be in.
    test "a channel that is not running lists the stored devices, without a process call" do
      root = stored_root([device_attrs("11111111-1111-4111-8111-111111111111")])

      for config <- [[enabled: false], [enabled: true]] do
        opts =
          serving_opts(
            config: config,
            root: root,
            whereis: fn MobileSupervisor -> nil end,
            list_devices: fn _store -> flunk("the device store is not running") end
          )

        assert {:ok, [%{device_id: "11111111-1111-4111-8111-111111111111"}]} =
                 Management.devices_list(opts)
      end
    end

    test "a channel that never ran lists nothing and creates nothing" do
      root = SafeRm.make_tmp_dir!("mobile-management-never-ran")
      on_exit(fn -> SafeRm.rm_rf!(root) end)
      opts = serving_opts(config: [enabled: false], root: root, whereis: fn _name -> nil end)

      assert {:ok, []} = Management.devices_list(opts)
      refute File.exists?(Path.join(root, "mobile"))
    end

    test "a failing device store is an error, not an empty list" do
      assert {:error, :disk_full} =
               Management.devices_list(
                 serving_opts(list_devices: fn :store -> {:error, :disk_full} end)
               )
    end
  end

  describe "devices_revoke/1" do
    test "revokes through the registry and names an unknown device" do
      test_pid = self()

      revoke = fn :registry, id ->
        send(test_pid, {:revoked, id})
        if id == "known", do: :ok, else: {:error, {:device_not_found, id}}
      end

      fetch = fn :store, id ->
        if id == "known", do: {:ok, %{kind: :phone}}, else: {:error, {:device_not_found, id}}
      end

      opts = serving_opts(device_registry: :registry, revoke_device: revoke, fetch_device: fetch)

      assert {:ok, %{device_id: "known"}} = Management.devices_revoke("known", opts)
      assert_received {:revoked, "known"}
      assert {:error, :device_not_found} = Management.devices_revoke("unknown", opts)
    end

    test "a channel that is not running revokes from the stored devices" do
      test_pid = self()
      kept = "11111111-1111-4111-8111-111111111111"
      revoked = "22222222-2222-4222-8222-222222222222"
      root = stored_root([device_attrs(kept), device_attrs(revoked)])

      opts =
        serving_opts(
          config: [enabled: false],
          root: root,
          whereis: fn MobileSupervisor -> nil end,
          revoke_device: fn _registry, _id -> flunk("the registry is not running") end,
          revoke_requests: fn id -> send(test_pid, {:requests_revoked, id}) && :ok end
        )

      assert {:ok, %{device_id: ^revoked}} = Management.devices_revoke(revoked, opts)
      # The same revocation as the registry's: what the device asked for stops too.
      assert_received {:requests_revoked, ^revoked}
      assert {:error, :device_not_found} = Management.devices_revoke(revoked, opts)
      refute_received {:requests_revoked, _id}
      assert {:ok, [%{device_id: ^kept}]} = DeviceStore.list(root: root)
    end

    # M97 §3.3: a computer can be removed, and joins again with a code. Its
    # record of what it offered goes with its row.
    test "a computer is removed, and its record with it" do
      desktop = "33333333-3333-4333-8333-333333333333"
      holder = "44444444-4444-4444-8444-444444444444"

      root =
        stored_root([
          computer_attrs(desktop, "Loft Linux", false),
          computer_attrs(holder, "Studio Mac", true)
        ])

      :ok = ComputerStore.record(root, desktop, %{engine_version: "0.31.0"})

      test_pid = self()

      stopped =
        serving_opts(
          config: [enabled: false],
          root: root,
          whereis: fn MobileSupervisor -> nil end,
          revoke_requests: fn _id -> :ok end,
          served_changed: fn -> send(test_pid, :served_changed) && :ok end
        )

      assert {:ok, %{device_id: ^desktop}} = Management.devices_revoke(desktop, stopped)
      assert {:ok, [%{device_id: ^holder}]} = DeviceStore.list(root: root)
      assert {:ok, records} = ComputerStore.read_all(root)
      refute Map.has_key?(records, desktop)

      # It may have been the last the transport served: the transport aligns.
      assert_received :served_changed
    end

    test "a removed phone asks nothing of the transport" do
      phone = "77777777-7777-4777-8777-777777777777"
      root = stored_root([device_attrs(phone)])

      stopped =
        serving_opts(
          config: [enabled: false],
          root: root,
          whereis: fn MobileSupervisor -> nil end,
          revoke_requests: fn _id -> :ok end,
          served_changed: fn -> flunk("a phone's removal moves nothing the transport serves") end
        )

      assert {:ok, %{device_id: ^phone}} = Management.devices_revoke(phone, stopped)
    end

    # The one computer that keeps the server's backup copies is named, and
    # removed only once the owner confirmed it, running or not.
    test "the only computer keeping backups is removed only once confirmed" do
      desktop = "33333333-3333-4333-8333-333333333333"
      root = stored_root([computer_attrs(desktop, "Studio Mac", true)])
      test_pid = self()

      stopped =
        serving_opts(
          config: [enabled: false],
          root: root,
          whereis: fn MobileSupervisor -> nil end,
          revoke_requests: fn id -> send(test_pid, {:requests_revoked, id}) && :ok end
        )

      assert {:error, {:only_backups, "Studio Mac"}} = Management.devices_revoke(desktop, stopped)
      refute_received {:requests_revoked, _id}

      running =
        serving_opts(
          root: root,
          device_registry: :registry,
          fetch_device: fn :store, ^desktop -> DeviceStore.fetch(desktop, root: root) end,
          list_devices: fn :store -> DeviceStore.list(root: root) end,
          revoke_device: fn _registry, _id -> flunk("an unconfirmed removal reaches nothing") end
        )

      assert {:error, {:only_backups, "Studio Mac"}} = Management.devices_revoke(desktop, running)
      assert {:ok, [%{device_id: ^desktop}]} = DeviceStore.list(root: root)

      confirmed =
        Keyword.merge(running,
          confirmed: true,
          revoke_device: fn :registry, ^desktop ->
            send(test_pid, {:registry_revoked, desktop})
            DeviceStore.delete(desktop, root: root)
          end
        )

      assert {:ok, %{device_id: ^desktop}} = Management.devices_revoke(desktop, confirmed)
      assert_received {:registry_revoked, ^desktop}
      assert {:ok, []} = DeviceStore.list(root: root)
    end
  end

  # Both switches are live (M51 §5.5, M62 D4): core calls these after it
  # writes one, and each answers what the transport's alignment did for
  # phones. The rail's own life is not theirs alone: it runs for the home's
  # computers too (`Mobile.Served`).
  describe "apply_iroh/2" do
    test "answers what the alignment did for the phone's reach" do
      aligned = fn alignment -> [align: fn -> alignment end] end

      assert {:ok, :started} =
               Management.apply_iroh(true, aligned.({:ok, %{transport: true, rail: true}}))

      # Its start came back empty: the bridge socket could not be opened.
      assert {:ok, :not_started} =
               Management.apply_iroh(true, aligned.({:ok, %{transport: true, rail: false}}))

      assert {:error, :not_ready} =
               Management.apply_iroh(true, aligned.({:ok, %{transport: false, rail: false}}))

      assert {:error, :not_ready} = Management.apply_iroh(true, aligned.({:error, :not_ready}))
      assert {:error, :restarting} = Management.apply_iroh(true, aligned.({:error, :restarting}))
    end

    # Off is off for phones whether the rail stopped or stays up for the
    # home's computers, and a subtree that is not running has none to stop.
    test "off is answered stopped whatever the rail does for a computer" do
      aligned = fn alignment -> [align: fn -> alignment end] end

      for alignment <- [
            {:ok, %{transport: true, rail: true}},
            {:ok, %{transport: true, rail: false}},
            {:ok, %{transport: false, rail: false}},
            {:error, :not_ready}
          ] do
        assert {:ok, :stopped} = Management.apply_iroh(false, aligned.(alignment))
      end
    end
  end

  describe "apply_enabled/2" do
    test "answers what the alignment did for phones" do
      aligned = fn alignment -> [align: fn -> alignment end] end

      assert {:ok, :started} =
               Management.apply_enabled(true, aligned.({:ok, %{transport: true, rail: false}}))

      # The admission check refused the subtree and recorded why.
      assert {:ok, :not_started} =
               Management.apply_enabled(true, aligned.({:ok, %{transport: false, rail: false}}))

      assert {:error, :restarting} =
               Management.apply_enabled(true, aligned.({:error, :restarting}))
    end

    test "off is answered stopped whether the subtree stopped or serves a computer" do
      aligned = fn alignment -> [align: fn -> alignment end] end

      for alignment <- [
            {:ok, %{transport: true, rail: true}},
            {:ok, %{transport: false, rail: false}},
            {:error, :not_ready}
          ] do
        assert {:ok, :stopped} = Management.apply_enabled(false, aligned.(alignment))
      end
    end
  end

  describe "status/1" do
    test "with the channel off it answers from config alone, without a process call" do
      opts =
        [
          config: [enabled: false, port: 4_040, bind: "100.64.1.2", advertise_mdns: true],
          device_store: :store,
          load_identity: fn [] -> {:error, {:identity_artifact_missing, "gateway_key"}} end
        ] ++ Keyword.put(unreachable_processes(), :refusal, fn :store -> :none end)

      assert {:ok, status} = Management.status(opts)

      assert status == %{
               enabled: false,
               started: false,
               refused: false,
               refusal: nil,
               hold: nil,
               listener: %{
                 status: :down,
                 reason: nil,
                 port: 4_040,
                 bind: "100.64.1.2",
                 candidates: []
               },
               mdns: :disabled,
               tailnet: %{detected: false, candidates: []},
               identity: %{present: false, fingerprint: nil},
               remote: %{state: :off},
               apns: %{enabled: false, credentials: :missing, delivery: :down, reason: nil},
               push_relay: :unknown,
               paired_devices: 0,
               protocol_version: FermixChannels.Mobile.Protocol.protocol_version(),
               pairing: nil
             }
    end

    # Reach from anywhere (M62) is read from the rail only while the subtree
    # runs, and reported as the rail reports it.
    test "a running channel reports its reach as the rail does" do
      ready = %{
        state: :ready,
        endpoint_id: @endpoint_id,
        relay: "https://us1.relay.fermix.ai/",
        connected: true,
        relay_error: nil,
        refused: %{busy: 0, alpn: 0, bridge_unreachable: 0}
      }

      opts =
        serving_opts(
          iroh_helper: :rail,
          iroh_status: fn :rail -> ready end,
          list_devices: fn :store -> {:ok, []} end
        )

      assert {:ok, %{started: true, remote: ^ready}} = Management.status(opts)
    end

    # `remote` is the phone's reach. With its switch off the rail may still
    # run, for the home's computers, and the phone's reach reads off: the
    # rail is not asked.
    test "a rail that runs for a computer reads off while the phone's reach is off" do
      opts =
        serving_opts(
          config: [enabled: true, iroh: false],
          iroh_helper: :rail,
          iroh_status: fn :rail -> flunk("the phone's reach is off: the rail is not asked") end,
          list_devices: fn :store -> {:ok, []} end
        )

      assert {:ok, %{started: true, remote: %{state: :off}}} = Management.status(opts)
    end

    test "a refused surface or a subtree not started yet answers without a process call" do
      identity = fn [] -> {:ok, %{gateway_public_key: <<7::256>>}} end
      base = [config: [enabled: true], device_store: :store, load_identity: identity]

      refused =
        base ++
          Keyword.put(unreachable_processes(), :refusal, fn :store ->
            {:error, {:devices_decode_failed, "/x", :bad}}
          end)

      not_started =
        base ++
          Keyword.merge(unreachable_processes(),
            refusal: fn :store -> :none end,
            whereis: fn _manager -> nil end
          )

      for {opts, refused?, refusal} <- [{refused, true, :trust_store}, {not_started, false, nil}] do
        assert {:ok, status} = Management.status(opts)
        assert status.enabled
        refute status.started
        assert status.refused == refused?
        assert status.refusal == refusal

        assert status.listener == %{
                 status: :down,
                 reason: nil,
                 port: 4_031,
                 bind: "0.0.0.0",
                 candidates: []
               }

        assert status.mdns == :disabled
        assert status.paired_devices == 0
        assert status.pairing == nil
        assert status.identity.present
      end
    end

    # The announcement ships off: a block that never turns it on reads it
    # disabled whether or not the channel runs, and never asks the advertiser.
    test "the local-network announcement is disabled unless the config turns it on" do
      not_started =
        [config: [enabled: true], device_store: :store, load_identity: fn [] -> {:error, :x} end] ++
          Keyword.merge(unreachable_processes(),
            refusal: fn :store -> :none end,
            whereis: fn _manager -> nil end
          )

      assert {:ok, %{mdns: :disabled}} = Management.status(not_started)

      announcing = Keyword.put(not_started, :config, enabled: true, advertise_mdns: true)
      assert {:ok, %{mdns: :down}} = Management.status(announcing)

      running =
        serving_opts(
          list_devices: fn :store -> {:ok, []} end,
          mdns_status: fn :mdns -> flunk("an announcement that is off is not asked") end
        )

      assert {:ok, %{mdns: :disabled}} = Management.status(running)
    end

    test "while running, a read that fails is an error, never an empty fact" do
      running = fn override ->
        serving_opts(Keyword.merge([list_devices: fn :store -> {:ok, []} end], override))
      end

      assert {:ok, _status} = Management.status(running.([]))

      assert {:error, :eperm} =
               Management.status(running.(discover: fn -> {:error, :eperm} end))

      assert {:error, {:device_store_unavailable, :disk_full}} =
               Management.status(running.(list_devices: fn :store -> {:error, :disk_full} end))

      timeout = fn :pair -> exit({:timeout, {GenServer, :call, [:pair, :latest, 5_000]}}) end

      assert {:error, {:dependency_exit, :latest_pair, {:timeout, _call}}} =
               Management.status(running.(latest_pair: timeout))

      gone = fn DeviceRegistry -> exit({:noproc, {GenServer, :call, [DeviceRegistry]}}) end

      assert {:error, {:dependency_exit, :push_relay, {:noproc, _call}}} =
               Management.status(running.(push_relay: gone))

      assert {:error, {:invalid_push_relay_reply, :maybe}} =
               Management.status(running.(push_relay: fn DeviceRegistry -> :maybe end))
    end

    # M99 §6: whether Fermix's push relay could be reached is the registry's
    # fact, read as it holds it while the channel runs.
    test "a running channel reports whether the push relay could be reached" do
      registry =
        start_supervised!(
          {DeviceRegistry,
           name: :"management_relay_registry_#{System.unique_integer([:positive])}",
           emit_relay: fn _status, _failures, _class -> :ok end}
        )

      opts =
        serving_opts(
          list_devices: fn :store -> {:ok, []} end,
          device_registry: registry,
          push_relay: &DeviceRegistry.push_relay/1
        )

      assert {:ok, %{push_relay: :unknown}} = Management.status(opts)

      capture_log(fn ->
        :ok = DeviceRegistry.relay_outcome(registry, {:unreachable, :gateway})
        assert {:ok, %{push_relay: :unreachable}} = Management.status(opts)

        :ok = DeviceRegistry.relay_outcome(registry, :reached)
        assert {:ok, %{push_relay: :reachable}} = Management.status(opts)
      end)
    end

    test "a running channel reports the listener, reachability, devices and window" do
      record = %{
        session_id: "pair-session",
        status: :device_disconnected,
        remaining_ms: nil,
        request: nil,
        device_id: nil,
        refusal: nil
      }

      opts =
        serving_opts(
          config: [enabled: true, advertise_mdns: false, push: [enabled: false]],
          listener_status: fn :listener -> {:listening, {{0, 0, 0, 0}, 40_321}} end,
          discover: fn ->
            {:ok,
             [
               %{address: "192.168.1.8", interface: "en0", scope: :lan},
               %{address: "100.64.1.2", interface: "utun4", scope: :tailnet}
             ]}
          end,
          list_devices: fn :store -> {:ok, [%{}, %{}]} end,
          latest_pair: fn :pair -> {:ok, record} end,
          load_identity: fn [] -> {:ok, %{gateway_public_key: <<7::256>>}} end
        )

      assert {:ok, status} = Management.status(opts)
      assert status.enabled
      assert status.started
      refute status.refused

      assert status.listener == %{
               status: :ready,
               reason: nil,
               port: 40_321,
               bind: "0.0.0.0",
               candidates: ["wss://192.168.1.8:40321/ws", "wss://100.64.1.2:40321/ws"]
             }

      assert status.mdns == :disabled
      assert status.tailnet == %{detected: true, candidates: ["100.64.1.2"]}
      assert status.paired_devices == 2
      assert status.pairing == %{session_id: "pair-session", state: :failed}
      assert status.identity == %{present: true, fingerprint: grouped_sha256(<<7::256>>)}
    end

    # R4-5: the phone subtree runs while its supervisor does. A child it is
    # restarting, or one still registered without it, changes nothing.
    test "the channel is started while its supervisor's name is registered, and only then" do
      supervisor_only = fn
        MobileSupervisor -> self()
        _child -> nil
      end

      children_only = fn
        MobileSupervisor -> nil
        _child -> self()
      end

      list = fn :store -> {:ok, []} end

      assert {:ok, %{started: true}} =
               Management.status(serving_opts(whereis: supervisor_only, list_devices: list))

      assert {:ok, %{started: false}} =
               Management.status(serving_opts(whereis: children_only, list_devices: list))
    end

    # R4-7: status and a pairing link read the running subtree's discovery
    # cache, the list its sockets send, so a burst of status calls and the QR
    # link cost one enumeration and name the same addresses.
    test "status and a pairing link read the discovery cache the sockets read" do
      test_pid = self()
      candidates = [%{address: "100.64.1.2", interface: "utun4", scope: :tailnet}]

      enumerate = fn ->
        send(test_pid, :enumerated)
        {:ok, candidates}
      end

      discovery = start_supervised!({Discovery, name: nil, discover: enumerate})

      opts =
        [discovery: discovery, list_devices: fn :store -> {:ok, []} end]
        |> serving_opts()
        |> Keyword.delete(:discover)

      pairing = [
        open_pair: fn :pair ->
          {:ok,
           %{
             session_id: "session-id",
             secret: <<3::256>>,
             identity: %{gateway_public_key: <<1::256>>, tls_fingerprint: <<2::256>>},
             opened_at_ms: 1_000,
             expires_at_ms: 121_000
           }}
        end,
        listener_info: fn :listener -> {:ok, {{0, 0, 0, 0}, 40_321}} end,
        host_label: fn -> "workstation" end
      ]

      assert {:ok, %{uri: uri}} = Management.begin_pairing(opts ++ pairing)
      query = uri |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
      assert Jason.decode!(query["candidates"]) == ["100.64.1.2"]

      for _call <- 1..2 do
        assert {:ok, %{tailnet: %{detected: true, candidates: ["100.64.1.2"]}}} =
                 Management.status(opts)
      end

      assert_received :enumerated
      refute_received :enumerated
    end

    # M51 §5.5: a listener bound to one address answers only there, so the
    # pairing link and status name that address and no other.
    test "a pairing link and status list only the address the listener binds" do
      getifaddrs = fn ->
        {:ok,
         [
           {~c"en0", [flags: [:up, :broadcast], addr: {192, 168, 1, 8}]},
           {~c"en1", [flags: [:up, :broadcast], addr: {10, 0, 0, 5}]},
           {~c"utun4", [flags: [:up, :pointtopoint], addr: {100, 64, 1, 2}]}
         ]}
      end

      discovery =
        start_supervised!(
          {Discovery,
           name: nil,
           bind: "192.168.1.8",
           getifaddrs: getifaddrs,
           reverse_lookup: fn _address, _timeout_ms -> {:error, :nxdomain} end}
        )

      opts =
        [
          config: [enabled: true, bind: "192.168.1.8"],
          discovery: discovery,
          list_devices: fn :store -> {:ok, []} end
        ]
        |> serving_opts()
        |> Keyword.delete(:discover)

      pairing = [
        open_pair: fn :pair ->
          {:ok,
           %{
             session_id: "session-id",
             secret: <<3::256>>,
             identity: %{gateway_public_key: <<1::256>>, tls_fingerprint: <<2::256>>},
             opened_at_ms: 1_000,
             expires_at_ms: 121_000
           }}
        end,
        listener_info: fn :listener -> {:ok, {{192, 168, 1, 8}, 40_321}} end,
        host_label: fn -> "workstation" end
      ]

      assert {:ok, %{uri: uri}} = Management.begin_pairing(opts ++ pairing)
      query = uri |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
      assert Jason.decode!(query["candidates"]) == ["192.168.1.8"]

      assert {:ok, status} = Management.status(opts)
      assert status.listener.candidates == ["wss://192.168.1.8:4031/ws"]
      assert status.tailnet == %{detected: false, candidates: []}
    end

    # STB-6: a listener that cannot bind stays up, unavailable, and says why.
    test "a listener that cannot bind is unavailable with its reason" do
      opts =
        serving_opts(
          config: [enabled: true, port: 4_031, bind: "100.64.1.2"],
          listener_status: fn :listener -> {:unavailable, :address_unavailable} end,
          list_devices: fn :store -> {:ok, []} end
        )

      assert {:ok, status} = Management.status(opts)

      assert %{status: :unavailable, reason: :address_unavailable, port: 4_031} =
               status.listener

      assert {:error, {:listener_unavailable, :address_unavailable}} =
               Management.health(
                 Keyword.merge(opts, load_identity: fn _opts -> {:ok, :identity} end)
               )
    end

    # STB-5: APNs unreachable degrades push instead of stopping the subtree.
    test "push delivery reads the dispatcher: ready, degraded with a reason, or down" do
      key = X509.PrivateKey.new_ec(:secp256r1) |> X509.PrivateKey.to_pem()

      push = [
        enabled: true,
        team_id: "ABCDE12345",
        key_id: "KEY123",
        key: key,
        topic: "io.tezra.fermix",
        environment: "development"
      ]

      for {reply, delivery, reason} <- [
            {:ready, :ready, nil},
            {{:degraded, :connecting}, :degraded, :connecting},
            {{:degraded, :connect_failed}, :degraded, :connect_failed},
            {{:error, :noproc}, :down, nil}
          ] do
        opts =
          serving_opts(
            config: [enabled: true, push: push],
            push_status: fn _dispatcher ->
              if match?({:error, _}, reply), do: exit(:noproc), else: reply
            end,
            list_devices: fn :store -> {:ok, []} end
          )

        assert {:ok, %{apns: apns}} = Management.status(opts)
        assert apns == %{enabled: true, credentials: :ready, delivery: delivery, reason: reason}
      end
    end

    # M51 §10: settings that do not resolve start no dispatcher, so the status
    # names them from configuration alone and asks no dispatcher.
    test "push settings that do not resolve read missing credentials and no delivery" do
      push = [
        enabled: true,
        team_id: "ABCDE12345",
        key_id: "KEY123",
        key: X509.PrivateKey.new_ec(:secp256r1) |> X509.PrivateKey.to_pem(),
        topic: "io.tezra.fermix",
        environment: "development"
      ]

      for broken <- [
            Keyword.delete(push, :team_id),
            Keyword.put(push, :key, "@keyring"),
            Keyword.put(
              push,
              :key,
              "-----BEGIN PRIVATE KEY-----\nnot a key\n-----END PRIVATE KEY-----"
            ),
            Keyword.put(push, :environment, "staging")
          ] do
        opts =
          serving_opts(
            config: [enabled: true, push: broken],
            push_status: fn _dispatcher -> flunk("no dispatcher runs for these settings") end,
            list_devices: fn :store -> {:ok, []} end
          )

        assert {:ok, %{apns: apns}} = Management.status(opts)
        assert apns == %{enabled: true, credentials: :missing, delivery: :down, reason: nil}
      end
    end

    test "the identity fingerprint is the grouped SHA-256 of the gateway key" do
      fingerprint = grouped_sha256(<<7::256>>)
      groups = String.split(fingerprint, " ")

      assert length(groups) == 16
      assert Enum.all?(groups, &Regex.match?(~r/\A[0-9a-f]{4}\z/, &1))
    end

    test "missing, incomplete or unreadable identity reads as absent" do
      for result <- [
            {:error, :missing},
            {:error, {:identity_incomplete, ["/home/o/.fermix/mobile/tls.crt"]}},
            {:error, {:identity_unreadable, "/home/o/.fermix/mobile", :eacces}}
          ] do
        opts = [
          config: [enabled: false],
          device_store: :store,
          refusal: fn :store -> :none end,
          load_identity: fn [] -> result end
        ]

        assert {:ok, %{identity: %{present: false, fingerprint: nil}}} = Management.status(opts)
      end
    end
  end

  defp submit_request(ctx, socket \\ self()) do
    assert {:ok, _request} =
             PairManager.submit_request(ctx.manager, "pair-session", %{
               name: "Pixel 9 Pro",
               model: "Google Pixel 9 Pro",
               app_version: "1.0.0",
               platform: "android",
               noise_pk: <<5::256>>,
               sas: "481062",
               attestation: %{
                 platform: "android",
                 security_level: :trusted_environment,
                 signer_role: :development,
                 version_code: 42,
                 boot_state: :verified,
                 device_locked: true
               },
               socket_pid: socket
             })
  end

  defp iroh_candidate do
    %{
      "kind" => "iroh",
      "node_id" => @endpoint_id,
      "relays" => [%{"url" => "https://us1.relay.fermix.ai/", "quic_port" => 7842}],
      "relays_rev" => "0123456789abcdef"
    }
  end

  defp start_opts(overrides) do
    window = %{
      session_id: "pair-session",
      secret: <<3::256>>,
      identity: %{gateway_public_key: <<1::256>>, tls_fingerprint: <<2::256>>},
      opened_at_ms: 0,
      expires_at_ms: 120_000
    }

    Keyword.merge(
      [
        config: [enabled: true],
        pair_manager: :pair,
        listener: :listener,
        device_store: :store,
        refusal: fn :store -> :none end,
        whereis: fn MobileSupervisor -> self() end,
        open_pair: fn :pair -> {:ok, window} end,
        listener_info: fn :listener -> {:ok, {{0, 0, 0, 0}, 40_321}} end,
        discover: fn -> {:ok, []} end,
        host_label: fn -> "workstation" end,
        cancel_pair: fn :pair, "pair-session" -> :ok end
      ],
      overrides
    )
  end

  defp serving_opts(overrides) do
    Keyword.merge(
      [
        config: [enabled: true],
        pair_manager: :pair,
        listener: :listener,
        mdns_advertiser: :mdns,
        device_store: :store,
        refusal: fn :store -> :none end,
        whereis: fn MobileSupervisor -> self() end,
        listener_status: fn :listener -> :dormant end,
        mdns_status: fn :mdns -> :disabled end,
        discover: fn -> {:ok, []} end,
        latest_pair: fn :pair -> :none end,
        push_relay: fn DeviceRegistry -> :unknown end,
        load_identity: fn [] -> {:error, :missing} end
      ],
      overrides
    )
  end

  # Every process-backed seam fails the test: a verb that must answer before
  # reaching the mobile subtree proves it by never calling one. The name lookup
  # sends no message; here it finds no subtree.
  defp unreachable_processes do
    unreachable = fn name -> fn _args -> flunk("#{name} must not be called") end end

    [
      refusal: unreachable.(:refusal),
      whereis: fn _manager -> nil end,
      open_pair: unreachable.(:open_pair),
      pair_session: fn _manager, _id -> flunk("pair_session must not be called") end,
      approve_pair: fn _manager, _id -> flunk("approve_pair must not be called") end,
      deny_pair: fn _manager, _id -> flunk("deny_pair must not be called") end,
      cancel_pair: fn _manager, _id -> flunk("cancel_pair must not be called") end,
      revoke_device: fn _registry, _id -> flunk("revoke_device must not be called") end,
      list_devices: unreachable.(:list_devices),
      listener_status: unreachable.(:listener_status),
      listener_info: unreachable.(:listener_info),
      mdns_status: unreachable.(:mdns_status),
      latest_pair: unreachable.(:latest_pair),
      push_relay: unreachable.(:push_relay),
      discover: fn -> flunk("discover must not be called") end
    ]
  end

  defp device(device_id, created_at, push_token) do
    %{
      device_id: device_id,
      name: "Pixel",
      model: "Google Pixel 9 Pro",
      noise_pk: <<5::256>>,
      push_token: push_token,
      created_at: created_at,
      last_seen: nil,
      apns_key_salt: <<6::256>>
    }
  end

  defp spawn_socket do
    test_pid = self()

    pid =
      spawn(fn ->
        receive do
          message -> send(test_pid, {:socket_message, self(), message})
        end
      end)

    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    pid
  end

  defp device_attrs(device_id) do
    %{
      device_id: device_id,
      name: "Pixel",
      model: "Google Pixel 9 Pro",
      noise_pk: :crypto.strong_rand_bytes(32),
      push_token: nil,
      created_at: ~U[2026-09-01 12:00:00Z],
      last_seen: nil,
      apns_key_salt: :crypto.strong_rand_bytes(32)
    }
  end

  defp computer_attrs(device_id, name, backups) do
    device_id
    |> device_attrs()
    |> Map.drop([:push_token, :apns_key_salt])
    |> Map.merge(%{name: name, kind: :desktop, platform: "linux", backups: backups})
  end

  defp stored_root(devices) do
    root = SafeRm.make_tmp_dir!("mobile-management-store")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    for attrs <- devices, do: {:ok, _device} = DeviceStore.add(attrs, root: root)
    root
  end

  defp grouped_sha256(key) do
    :sha256
    |> :crypto.hash(key)
    |> Base.encode16(case: :lower)
    |> String.graphemes()
    |> Enum.chunk_every(4)
    |> Enum.map_join(" ", &Enum.join/1)
  end
end
