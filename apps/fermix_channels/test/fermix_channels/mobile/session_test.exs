defmodule FermixChannels.Mobile.SessionTest do
  # The seam between a phone's session and whatever carries it. The behaviour
  # itself is pinned through the WebSocket carrier in SocketHandlerTest; these
  # pin only what any carrier relies on.
  use ExUnit.Case, async: true

  alias FermixChannels.Mobile.DeviceRegistry
  alias FermixChannels.Mobile.Identity
  alias FermixChannels.Mobile.Protocol
  alias FermixChannels.Mobile.Session
  alias FermixCore.Home.Epoch
  alias FermixTestSupport.SafeRm

  @peer {10, 0, 0, 7}
  @stale_sentence "This engine is at epoch 3; you have seen epoch 4: " <>
                    "the primary moved, reconnect to the current one"

  test "a session that ends before hello or a pair request closes its iroh peer, and only then" do
    test_pid = self()

    close = fn id ->
      send(test_pid, {:close_iroh_peer, id})
      :ok
    end

    id = String.duplicate("ab", 32)
    iroh = {:iroh, id}

    ended = fn peer, phase ->
      {:ok, state} = Session.init(device_registry: :registry, peer: peer, close_iroh_peer: close)
      :ok = Session.terminate(:handshake_timeout, %{state | phase: phase})
    end

    for phase <- [:prelude, :await_hello, :await_pair_request] do
      ended.(iroh, phase)
      assert_received {:close_iroh_peer, ^id}
    end

    # A phone the owner is deciding on, or a paired phone's session, ends with
    # its own close; a WebSocket peer has no iroh connection.
    ended.(iroh, :await_pair_decision)
    ended.(iroh, :ready)
    ended.(@peer, :prelude)
    refute_received {:close_iroh_peer, _id}
  end

  test "a session needs its carrier's peer, and fails loud without one" do
    assert_raise ArgumentError, ~r/:peer/, fn -> Session.init(device_registry: :registry) end
    assert {:ok, %{peer: @peer}} = Session.init(device_registry: :registry, peer: @peer)
  end

  test "frames come back as a list of whole messages, in no carrier's shape" do
    device = %{device_id: "paired-device"}

    state = %{
      phase: :prelude,
      device_store: :store,
      pair_manager: :pair,
      gateway_keypair: :gateway,
      noise_initialize: fn :responder, :ik, static_keypair: :gateway -> {:ok, :noise0} end,
      noise_read: fn :noise0, <<"FXM1", 1, "handshake">> -> {:ok, <<>>, :noise1} end,
      noise_write: fn :noise1, <<>> -> {:ok, "response", :noise2} end,
      noise_remote_static: fn :noise2 -> {:ok, <<7::256>>} end,
      find_device: fn :store, <<7::256>> -> {:ok, device} end
    }

    assert {:push, ["response"], next} =
             Session.handle_frame(<<"FXM1", 1, "handshake">>, state)

    assert next.phase == :await_hello
  end

  # A carrier short of room may close only a connection a stranger could hold.
  # IK's first message proves a paired phone's key; IKpsk2's carries no proof of
  # the pairing secret (the psk is mixed in the daemon's reply), so a peer
  # awaiting its pair request has proved nothing but that it knows the gateway
  # key, which every pairing QR shows.
  test "a peer is past its handshake once IK proved its key or its request waits for the owner" do
    {:ok, fresh} = Session.init(handshake_stubs())
    refute Session.past_handshake?(fresh)

    assert {:push, ["response"], paired} =
             Session.handle_frame(<<"FXM1", 1, "handshake">>, fresh)

    assert paired.phase == :await_hello
    assert Session.past_handshake?(paired)
    assert Session.past_handshake?(%{paired | phase: :ready})

    assert {:push, ["response"], pairing} = Session.handle_frame(<<"FXM1", 2, "pairing">>, fresh)
    assert pairing.phase == :await_pair_request
    refute Session.past_handshake?(pairing)
    assert Session.past_handshake?(%{pairing | phase: :await_pair_decision})
  end

  test "the session's own bounds close the same way on every carrier" do
    {:ok, state} = Session.init(device_registry: :registry, peer: @peer)

    assert {:stop, :frame_too_large, {1009, "mobile frame too large"}, ^state} =
             Session.handle_frame(:binary.copy(<<0>>, 65_536), state)

    assert {:stop, :invalid_prelude, {1002, "invalid mobile prelude"}, ^state} =
             Session.handle_frame(<<"NOPE", 1, 0, 1>>, state)
  end

  test "pairing calls carry the session's peer, so failures count against it alone" do
    test_pid = self()

    {:ok, state} =
      Session.init(%{
        peer: @peer,
        gateway_keypair: %{private: <<1::256>>, public: <<2::256>>},
        pair_manager: :pair,
        current_pair: fn :pair, peer ->
          send(test_pid, {:current_pair, peer})
          {:ok, %{session_id: "pair-session", secret: <<1::256>>}}
        end,
        noise_initialize: fn :responder, :ikpsk2, _opts -> {:ok, :noise} end,
        noise_read: fn :noise, _wire -> {:error, :authentication_failed} end,
        record_pair_failure: fn :pair, "pair-session", peer ->
          send(test_pid, {:failure_recorded, peer})
          {:ok, 1}
        end
      })

    assert {:stop, {:pairing_failed, :authentication_failed}, {1002, _text}, _stopped} =
             Session.handle_frame(<<"FXM1", 2, "bad">>, state)

    assert_receive {:current_pair, @peer}
    assert_receive {:failure_recorded, @peer}
  end

  # M75 D14: the epoch a session announces is the one in the identity bundle
  # whose gateway key the handshake used, read once with that key.
  test "the handshake takes the primary epoch from the identity it loaded" do
    root = SafeRm.make_tmp_dir!("mobile_session_epoch") |> FermixTestSupport.PrimaryHome.booted!()
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    {:ok, identity} = Identity.ensure(root: root)
    {:ok, 2} = Epoch.bump(root)
    keypair = %{private: identity.gateway_private_key, public: identity.gateway_public_key}

    stubs =
      handshake_stubs()
      |> Map.delete(:gateway_keypair)
      |> Map.merge(%{
        identity_root: root,
        noise_initialize: fn :responder, :ik, static_keypair: ^keypair -> {:ok, {:ik, 0}} end
      })

    {:ok, fresh} = Session.init(stubs)
    assert fresh.primary_epoch == nil

    assert {:push, ["response"], paired} = Session.handle_frame(<<"FXM1", 1, "hs">>, fresh)
    assert paired.primary_epoch == 2
    refute Map.has_key?(paired, :load_gateway_keypair)
  end

  test "hello_ack announces the session's primary epoch; a lower or absent one is served" do
    for seen <- [nil, 1, 3] do
      fields = if seen, do: %{"primary_epoch" => seen}, else: %{}

      assert {:push, [ack], ready} =
               Session.handle_frame(hello_frame(fields), hello_state(primary_epoch: 3))

      assert %{"t" => "hello_ack", "primary_epoch" => 3} = header(ack)
      assert ready.phase == :ready
      assert_received {:device_updated, _attrs}
      assert_received :socket_attached
    end
  end

  test "a hello that has seen a higher epoch is refused stale_primary and served nothing" do
    state = hello_state(primary_epoch: 3)

    assert {:stop, :stale_primary, {1002, "stale primary"}, [refusal], stopped} =
             Session.handle_frame(hello_frame(%{"primary_epoch" => 4}), state)

    assert header(refusal) == %{
             "v" => 2,
             "t" => "error",
             "seq" => 1,
             "code" => "stale_primary",
             "message" => @stale_sentence
           }

    assert stopped.phase == :await_hello
    assert stopped.device_id == nil
    refute_received {:device_updated, _attrs}
    refute_received :socket_attached
  end

  test "a session without a primary epoch fails loud at hello and serves nothing" do
    for fields <- [%{}, %{"primary_epoch" => 1}] do
      assert {:stop, {:primary_epoch_unavailable, nil}, {1002, "mobile protocol error"}, _state} =
               Session.handle_frame(hello_frame(fields), hello_state(primary_epoch: nil))
    end

    refute_received {:device_updated, _attrs}
    refute_received :socket_attached
  end

  # M87: a phone's hello_ack says whether this primary serves its calls; a
  # desktop's voice is its own computer's, so its hello_ack says nothing.
  # M97 §9.2: a computer calls its server on the phone's channel, so its
  # hello_ack says whether the server serves its call, for its endpoint, and
  # that it takes the call channel and the upload from a computer.
  test "a phone's hello_ack and a desktop's carry caps.call, each for its endpoint" do
    served = %{"available" => true, "min_version" => 2, "max_version" => 3, "camera" => false}
    computer = Map.put(served, "camera", false)

    caps = fn
      {:phone, "paired-device"} -> served
      {:computer, "paired-device"} -> computer
    end

    assert {:push, [ack], _ready} =
             Session.handle_frame(
               hello_frame(%{}),
               hello_state(primary_epoch: 3, call_caps: caps)
             )

    assert header(ack)["caps"]["call"] == served

    desktop =
      hello_state(
        primary_epoch: 3,
        call_caps: caps,
        peer_kind: :desktop,
        start_desktop_peer: fn _opts -> {:ok, spawn(fn -> :ok end)} end,
        record_engine_version: fn _id, _version, _at -> :ok end
      )

    assert {:push, [ack], _ready} = Session.handle_frame(hello_frame(%{}), desktop)
    assert header(ack)["caps"]["call"] == computer
    assert %{"call" => true, "attach" => true} = header(ack)["caps"]["computer"]
  end

  # NOTIFY_ON_ACKNOWLEDGEMENT §3.3: a phone's ack is evidence a push reads,
  # so it reaches the registry as this session's own, for its own phone.
  test "an ack reaches the registry as the session's own, for its own phone" do
    test_pid = self()
    {_oldest, newest} = Protocol.supported_version_range()

    state =
      hello_state(
        primary_epoch: 3,
        record_ack: fn :registry, device_id, server_seq ->
          send(test_pid, {:ack_recorded, device_id, server_seq, self()})
          :ok
        end
      )

    assert {:push, [_ack], ready} =
             Session.handle_frame(
               hello_frame(%{"v" => newest, "protocol_v" => newest}),
               ready_socket(state)
             )

    assert {:ok, ready} =
             Session.handle_frame(frame_with(newest, "ack", 2, %{"server_seq" => 7}), ready)

    assert_received {:ack_recorded, "paired-device", 7, ^test_pid}
    refute Map.has_key?(ready, :last_ack_seq)
  end

  # M97 §3.4: the hello's window runs both ways. A hello that names the oldest
  # version its sender speaks is served the newest version both windows hold:
  # its hello_ack's `v` says which, and every later frame carries it.
  test "a hello naming its oldest is served the newest both windows hold, from then on" do
    {_oldest, newest} = Protocol.supported_version_range()
    ahead = newest + 1

    for state <- [desktop_hello_state(), hello_state(primary_epoch: 3)] do
      hello = hello_frame(%{"v" => ahead, "protocol_v" => ahead, "min_protocol_v" => newest})

      assert {:push, [ack], ready} = Session.handle_frame(hello, ready_socket(state))
      assert %{"t" => "hello_ack", "v" => ^newest} = header(ack)
      assert ready.negotiated_version == newest

      assert {:ok, ready} = Session.handle_frame(frame(newest, "ping", 2), ready)
      assert_received {:device_event_sent, %{"t" => "pong"} = pong}
      assert {:push, [pong], ready} = Session.handle_info({:mobile_event, pong}, ready)
      assert %{"t" => "pong", "v" => ^newest, "seq" => 2} = header(pong)

      assert {:stop, {:unsupported_protocol_version, :client_too_new, ^ahead},
              {1002, "mobile protocol error"}, _stopped} =
               Session.handle_frame(frame(ahead, "ping", 3), ready)
    end
  end

  # An engine whose hello names no oldest version (one from before the rule)
  # reads its hello_ack's window as its own window: a computer is told the
  # versions both engines speak, so such an engine is told its own alone. A
  # phone reads the window as the versions it may speak, and is told this
  # server's whatever its hello names.
  test "a computer's hello_ack names the versions both engines speak; a phone's this server's" do
    {oldest, newest} = Protocol.supported_version_range()

    for {fields, served, shared} <- [
          {%{"v" => oldest, "protocol_v" => oldest}, oldest, {oldest, oldest}},
          {%{"v" => newest, "protocol_v" => newest}, newest, {newest, newest}},
          {%{"v" => newest, "protocol_v" => newest, "min_protocol_v" => oldest}, newest,
           {oldest, newest}},
          {%{"v" => newest + 1, "protocol_v" => newest + 1, "min_protocol_v" => newest}, newest,
           {newest, newest}}
        ] do
      assert {:push, [ack], _ready} =
               Session.handle_frame(hello_frame(fields), desktop_hello_state())

      assert %{"v" => ^served} = header(ack)
      assert {header(ack)["min_version"], header(ack)["max_version"]} == shared, inspect(fields)

      assert {:push, [ack], _ready} =
               Session.handle_frame(hello_frame(fields), hello_state(primary_epoch: 3))

      assert %{"v" => ^served, "min_version" => ^oldest, "max_version" => ^newest} = header(ack)
    end
  end

  # A copy of the home the phone has seen move on holds a call it cannot
  # resume: it ends at once.
  test "a stale primary ends the phone's call here" do
    test_pid = self()

    end_call = fn device_id, message ->
      send(test_pid, {:call_ended, device_id, message})
      :ok
    end

    state = hello_state(primary_epoch: 3, end_call: end_call)

    assert {:stop, :stale_primary, _close, _frames, _state} =
             Session.handle_frame(hello_frame(%{"primary_epoch" => 4}), state)

    assert_received {:call_ended, "paired-device", {:call_end, :stale_primary}}
  end

  # The media a phone in a call is pushed waits, bounded: a run past the bound
  # is dropped whole (the phone fetches it by its ref after the call), and the
  # rest goes after the call's close.
  @tag :capture_log
  test "media pushed during a call waits for its close, a run past the bound dropped whole" do
    {:push, _ack, ready} = Session.handle_frame(hello_frame(%{}), hello_state(primary_epoch: 3))
    call = spawn(fn -> Process.sleep(:infinity) end)

    attached = %{
      "t" => "call_attached",
      "call_id" => "c1",
      "resumed" => false,
      "muted" => false,
      "camera" => false,
      "control_seq" => 0
    }

    assert {:push, [frame], ready} =
             Session.handle_info({:mobile_call, call, :control, attached}, ready)

    assert header(frame)["t"] == "call_attached"
    chunk = :binary.copy(<<7>>, 61_440)

    ready =
      Enum.reduce(media_run("big", 560, chunk) ++ media_run("small", 1, "x"), ready, fn event,
                                                                                        ready ->
        assert {:ok, ready} = Session.handle_info({:mobile_event, event}, ready)
        ready
      end)

    assert {:push, [text], ready} =
             Session.handle_info(
               {:mobile_event, %{"t" => "notice", "kind" => "k", "text" => "t"}},
               ready
             )

    assert header(text)["t"] == "notice"
    close = %{"t" => "call_close", "call_id" => "c1", "reason" => "ended"}

    assert {:push, frames, _ready} =
             Session.handle_info({:mobile_call, call, :control, close}, ready)

    assert Enum.map(frames, &{header(&1)["t"], header(&1)["ref"]}) == [
             {"call_close", nil},
             {"media_begin", "small"},
             {"media_chunk", "small"},
             {"media_end", "small"}
           ]

    Process.exit(call, :kill)
  end

  test "a call that ends without its close is closed ended, then the media it held goes" do
    {:push, _ack, ready} = Session.handle_frame(hello_frame(%{}), hello_state(primary_epoch: 3))
    call = spawn(fn -> Process.sleep(:infinity) end)

    attached = %{
      "t" => "call_attached",
      "call_id" => "c1",
      "resumed" => false,
      "muted" => false,
      "camera" => false,
      "control_seq" => 0
    }

    {:push, _frames, ready} = Session.handle_info({:mobile_call, call, :control, attached}, ready)
    [begin | _rest] = media_run("small", 1, "x")
    assert {:ok, ready} = Session.handle_info({:mobile_event, begin}, ready)

    ref = Process.monitor(call)
    Process.exit(call, :kill)
    assert_receive {:DOWN, ^ref, :process, ^call, :killed}
    assert_receive {:DOWN, hold, :process, ^call, :killed}
    assert hold == ready.call_hold.ref

    assert {:push, [close, frame], _ready} =
             Session.handle_info({:DOWN, hold, :process, call, :killed}, ready)

    assert Map.take(header(close), ~w(t call_id reason)) ==
             %{"t" => "call_close", "call_id" => "c1", "reason" => "ended"}

    assert header(frame)["t"] == "media_begin"
  end

  defp media_run(ref, chunks, bytes) do
    begin = %{
      "t" => "media_begin",
      "ref" => ref,
      "server_seq" => 9,
      "kind" => "file",
      "mime" => "application/octet-stream",
      "size_bytes" => 1,
      "sha256" => String.duplicate("a", 64)
    }

    chunk_events =
      for index <- 0..(chunks - 1),
          do: %{"t" => "media_chunk", "ref" => ref, "index" => index, "bytes" => bytes}

    [begin] ++
      chunk_events ++ [%{"t" => "media_end", "ref" => ref, "sha256" => String.duplicate("a", 64)}]
  end

  test "pair_approved gives a newly paired phone the daemon's primary epoch" do
    {:ok, state} =
      Session.init(%{
        peer: @peer,
        phase: :await_pair_decision,
        pairing_session_id: "pair-session",
        primary_epoch: 5,
        negotiated_version: 2,
        noise: :noise,
        encrypt: fn :noise, plaintext -> {:ok, plaintext, :noise} end,
        discover: fn -> {:ok, []} end,
        iroh_candidate: fn -> :none end,
        profile_name: "Fermix",
        schedule_handshake_deadline: fn _message, _delay_ms -> make_ref() end,
        cancel_handshake_deadline: fn _ref -> false end
      })

    device = %{device_id: "new-device", apns_key_salt: <<3::256>>}
    decision = {:mobile_pair_decision, "pair-session", {:ok, device}}

    assert {:push, [approved], _state} = Session.handle_info(decision, state)
    assert %{"t" => "pair_approved", "primary_epoch" => 5} = header(approved)
  end

  # The rail carries the home's computers, which have no other carrier, so it
  # may run while the phone channel, or its reach from anywhere, is off
  # (`Mobile.Served`). It then serves a computer and no phone.
  describe "the line a phone's session leaves as it ends" do
    setup do
      # The suite logs warnings and up; this line is info.
      Logger.put_module_level(Session, :info)
      on_exit(fn -> Logger.delete_module_level(Session) end)

      clock = start_supervised!({Agent, fn -> 1_000 end})
      %{clock: clock, now: fn -> Agent.get(clock, & &1) end}
    end

    test "says how it came, how long until its hello and why it ended, and no address", ctx do
      id = "phone-#{System.unique_integer([:positive])}"
      registry = start_supervised!({DeviceRegistry, name: nil})

      state =
        hello_state(
          primary_epoch: 3,
          clock: ctx.now,
          device_registry: registry,
          authenticated_device: %{device_id: id},
          update_device: fn :store, ^id, _attrs -> {:ok, %{device_id: id}} end,
          attach_socket: fn ^registry, ^id, _pid, _opts -> :ok end
        )

      Agent.update(ctx.clock, &(&1 + 240))

      assert {:push, _ack, ready} =
               Session.handle_frame(hello_frame(%{"device_id" => id}), state)

      Agent.update(ctx.clock, &(&1 + 60_000))
      line = ended_line(id, {:error, {:decrypt_failed, "what the phone sent"}}, ready)

      assert line =~
               "phone session ended: device #{id} over WebSocket, hello after 240 ms, " <>
                 "open 60240 ms, reason decrypt_failed"

      refute line =~ "10.0.0.7"
      refute line =~ "what the phone sent"
    end

    test "says a phone that came over iroh and never said hello did not, without its key", ctx do
      id = "phone-#{System.unique_integer([:positive])}"
      endpoint = String.duplicate("ab", 32)

      state =
        hello_state(
          clock: ctx.now,
          peer: {:iroh, endpoint},
          authenticated_device: %{device_id: id},
          close_iroh_peer: fn ^endpoint -> :ok end
        )

      Agent.update(ctx.clock, &(&1 + 10_000))
      line = ended_line(id, :handshake_timeout, state)

      assert line =~
               "phone session ended: device #{id} over iroh, no hello, " <>
                 "open 10000 ms, reason handshake_timeout"

      refute line =~ endpoint
    end

    test "is not written for a computer, nor for a stream that never said whose it is", ctx do
      id = "computer-#{System.unique_integer([:positive])}"
      device = %{device_id: id}

      computer = hello_state(clock: ctx.now, peer_kind: :desktop, authenticated_device: device)
      stranger = hello_state(clock: ctx.now, phase: :prelude, authenticated_device: device)

      assert ended_line(id, :remote, computer) == nil
      assert ended_line(id, :remote, stranger) == nil
    end
  end

  describe "a rail that serves no phone" do
    @rail_peer {:iroh, String.duplicate("ab", 32)}
    @route %{
      "kind" => "iroh",
      "node_id" => String.duplicate("cd", 32),
      "relays" => [%{"url" => "https://us1.relay.fermix.ai/", "quic_port" => 7842}],
      "relays_rev" => "0123456789abcdef"
    }

    test "closes a paired phone at its handshake, and a pairing before it reads a window" do
      {:ok, fresh} =
        Session.init(
          rail_stubs(
            current_pair: fn :pair, _peer -> flunk("no pairing window is read") end,
            record_pair_failure: fn :pair, _id, _peer -> flunk("no failed pairing is counted") end
          )
        )

      assert Session.not_served_close() == {1008, "phones not served"}

      assert {:stop, :phones_not_served, {1008, "phones not served"}, paired} =
               Session.handle_frame(<<"FXM1", 1, "handshake">>, fresh)

      # Nothing of the phone's was taken up: it is no session of a device.
      assert paired.authenticated_device == nil

      assert {:stop, :phones_not_served, {1008, "phones not served"}, _pairing} =
               Session.handle_frame(<<"FXM1", 2, "pairing">>, fresh)
    end

    test "serves a computer all the same" do
      {:ok, fresh} =
        Session.init(
          rail_stubs(
            find_device: fn :store, <<7::256>> ->
              {:ok, %{device_id: "paired-device", kind: :desktop}}
            end
          )
        )

      assert {:push, ["response"], computer} =
               Session.handle_frame(<<"FXM1", 1, "handshake">>, fresh)

      assert computer.phase == :await_hello
      assert computer.peer_kind == :desktop
      refute Session.phone?(computer)
    end

    test "is the only carrier that asks: the phone's own serves it, and so does a rail that serves phones" do
      {:ok, own_carrier} = Session.init(%{rail_stubs() | peer: @peer})

      assert {:push, ["response"], %{phase: :await_hello}} =
               Session.handle_frame(<<"FXM1", 1, "handshake">>, own_carrier)

      {:ok, serving_rail} = Session.init(rail_stubs(rail_serves_phones: fn -> true end))

      assert {:push, ["response"], %{phase: :await_hello} = phone} =
               Session.handle_frame(<<"FXM1", 1, "handshake">>, serving_rail)

      assert Session.phone?(phone)
    end

    test "tells a phone of no route on it, and a computer of its one route" do
      candidates = fn state ->
        assert {:push, [ack], _ready} = Session.handle_frame(hello_frame(%{}), state)
        header(ack)["candidates"]
      end

      route = [primary_epoch: 3, iroh_candidate: fn -> {:ok, @route} end]

      # A phone on its own carrier, while the rail runs for a computer.
      assert candidates.(hello_state(route ++ [rail_serves_phones: fn -> false end])) == []
      assert candidates.(hello_state(route ++ [rail_serves_phones: fn -> true end])) == [@route]

      computer =
        hello_state(
          route ++
            [
              rail_serves_phones: fn -> false end,
              iroh_hints: fn -> [] end,
              peer_kind: :desktop,
              start_desktop_peer: fn _opts -> {:ok, spawn(fn -> :ok end)} end,
              record_engine_version: fn _id, _version, _at -> :ok end
            ]
        )

      assert candidates.(computer) == [@route]
    end

    test "a session is a phone's once a phone's key or a pairing says so, and never a computer's" do
      {:ok, fresh} = Session.init(handshake_stubs())
      refute Session.phone?(fresh)

      assert {:push, ["response"], paired} =
               Session.handle_frame(<<"FXM1", 1, "handshake">>, fresh)

      assert Session.phone?(paired)
      assert Session.phone?(%{paired | phase: :ready})

      assert {:push, ["response"], pairing} =
               Session.handle_frame(<<"FXM1", 2, "pairing">>, fresh)

      assert Session.phone?(pairing)
      assert Session.phone?(%{pairing | phase: :await_pair_decision})

      refute Session.phone?(%{paired | peer_kind: :desktop})
      refute Session.phone?(%{fresh | phase: :delegated})
    end
  end

  # Both handshakes on the rail, which serves no phone unless a test says so.
  defp rail_stubs(overrides \\ []) do
    handshake_stubs()
    |> Map.merge(%{
      peer: @rail_peer,
      rail_serves_phones: fn -> false end,
      current_pair: fn :pair, @rail_peer -> {:ok, %{session_id: "pair", secret: <<3::256>>}} end
    })
    |> Map.merge(Map.new(overrides))
  end

  # A paired phone's session at `hello`, with stubbed crypto that passes
  # plaintext through, and its device-store and registry calls reported.
  # The line of `id`'s own session, whatever else logs meanwhile.
  defp ended_line(id, reason, state) do
    log =
      ExUnit.CaptureLog.capture_log([level: :info], fn ->
        :ok = Session.terminate(reason, state)
      end)

    log |> String.split("\n") |> Enum.find(&(&1 =~ id))
  end

  defp hello_state(overrides) do
    test_pid = self()

    {:ok, state} =
      %{
        peer: @peer,
        phase: :await_hello,
        authenticated_device: %{device_id: "paired-device"},
        device_registry: :registry,
        device_store: :store,
        profile_name: "Fermix",
        noise: :noise,
        decrypt: fn :noise, frame -> {:ok, frame, :noise} end,
        encrypt: fn :noise, plaintext -> {:ok, plaintext, :noise} end,
        update_device: fn :store, "paired-device", attrs ->
          send(test_pid, {:device_updated, attrs})
          {:ok, %{device_id: "paired-device"}}
        end,
        attach_socket: fn :registry, "paired-device", _pid, profile_id: "main" ->
          send(test_pid, :socket_attached)
          :ok
        end,
        history_head: fn "main" -> {:ok, 0} end,
        read_frontier: fn "main" -> {:ok, 0} end,
        discover: fn -> {:ok, []} end,
        iroh_candidate: fn -> :none end,
        pending_approvals: fn "main" -> [] end,
        schedule_handshake_deadline: fn _message, _delay_ms -> make_ref() end,
        cancel_handshake_deadline: fn _ref -> false end
      }
      |> Map.merge(Map.new(overrides))
      |> Session.init()

    state
  end

  defp hello_frame(fields) do
    json =
      %{
        "v" => 2,
        "t" => "hello",
        "seq" => 1,
        "device_id" => "paired-device",
        "app_version" => "1.0.0",
        "last_server_seq" => 0,
        "protocol_v" => 2
      }
      |> Map.merge(fields)
      |> Jason.encode!()

    <<byte_size(json)::32, json::binary>>
  end

  # A desktop's session at `hello`, its peer stood in for.
  defp desktop_hello_state do
    hello_state(
      primary_epoch: 3,
      peer_kind: :desktop,
      start_desktop_peer: fn _opts -> {:ok, spawn(fn -> :ok end)} end,
      record_engine_version: fn _id, _version, _at -> :ok end
    )
  end

  # A ready session's socket stays the device's own, and what the registry
  # would push to it is reported.
  defp ready_socket(state) do
    test_pid = self()

    %{
      state
      | authorize_socket: fn :registry, "paired-device", _pid -> :ok end,
        send_device_event: fn :registry, "paired-device", event ->
          send(test_pid, {:device_event_sent, event})
          :ok
        end
    }
  end

  defp frame(version, type, seq) do
    json = Jason.encode!(%{"v" => version, "t" => type, "seq" => seq})
    <<byte_size(json)::32, json::binary>>
  end

  defp frame_with(version, type, seq, fields) do
    json = Jason.encode!(Map.merge(fields, %{"v" => version, "t" => type, "seq" => seq}))
    <<byte_size(json)::32, json::binary>>
  end

  defp header(<<size::32, json::binary-size(size), _bytes::binary>>), do: Jason.decode!(json)

  # Both Noise modes with stubbed crypto, no timer left running.
  defp handshake_stubs do
    %{
      peer: @peer,
      device_registry: :registry,
      device_store: :store,
      pair_manager: :pair,
      gateway_keypair: %{private: <<1::256>>, public: <<2::256>>},
      schedule_handshake_deadline: fn _message, _delay_ms -> make_ref() end,
      cancel_handshake_deadline: fn _ref -> false end,
      schedule_session_timer: fn _message, _delay_ms -> make_ref() end,
      current_pair: fn :pair, @peer -> {:ok, %{session_id: "pair", secret: <<3::256>>}} end,
      noise_initialize: fn :responder, pattern, _opts -> {:ok, {pattern, 0}} end,
      noise_read: fn {pattern, 0}, _wire -> {:ok, <<>>, {pattern, 1}} end,
      noise_write: fn {pattern, 1}, <<>> -> {:ok, "response", {pattern, 2}} end,
      noise_remote_static: fn {_pattern, 2} -> {:ok, <<7::256>>} end,
      noise_sas: fn {:ikpsk2, 2} -> "123456" end,
      find_device: fn :store, <<7::256>> -> {:ok, %{device_id: "paired-device"}} end
    }
  end
end
