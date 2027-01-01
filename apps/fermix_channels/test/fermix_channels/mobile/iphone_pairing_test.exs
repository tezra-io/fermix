defmodule FermixChannels.Mobile.IphonePairingTest do
  # M19 §6.5 and §14.2, through the socket: an iPhone pairs with its App
  # Attest attestation and is served, from then on, only with an assertion its
  # key signed for that session. Noise runs for real on both sides, against a
  # real pairing manager and a real device store in a home of the test's own.
  # Only Apple is stood in for: the App Attest root is the test's
  # (`FermixChannels.Test.AppAttest`), since no test can make Apple sign.
  #
  # What each check of the proof refuses is `app_attest_test.exs`; here is
  # what the socket does with the answer.
  use ExUnit.Case, async: true

  alias FermixChannels.Mobile.AppAttest
  alias FermixChannels.Mobile.Attestation
  alias FermixChannels.Mobile.DeviceRegistry
  alias FermixChannels.Mobile.DeviceStore
  alias FermixChannels.Mobile.Noise
  alias FermixChannels.Mobile.PairManager
  alias FermixChannels.Mobile.Protocol
  alias FermixChannels.Mobile.SocketHandler
  alias FermixChannels.Test.AppAttest, as: Attest
  alias FermixChannels.Test.AttestationChain, as: Chain

  setup do
    home = Path.join(System.tmp_dir!(), "fermix-iphone-pairing-#{unique()}")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(home) end)

    gateway = Noise.generate_keypair()
    apple = Attest.root()
    store = start_supervised!({DeviceStore, root: home, name: name("Store")})

    registry =
      start_supervised!(
        {DeviceRegistry,
         name: name("Registry"),
         authorize_device: fn _store, device_id -> {:ok, %{device_id: device_id}} end,
         delete_device: fn _store, _device_id -> :ok end}
      )

    manager =
      start_supervised!(
        {PairManager,
         name: name("PairManager"),
         ensure_identity: fn -> {:ok, %{gateway_keypair: gateway}} end,
         activate_listener: fn _identity -> :ok end,
         persist_device: &DeviceStore.add_approved(store, &1),
         emit_pair: fn _status, _duration_us, _facts -> :ok end,
         status_fetch: fn -> {:ok, %{serials: MapSet.new(), max_age_ms: 86_400_000}} end}
      )

    %{
      gateway: gateway,
      apple: apple,
      trust: Attest.trust(%{root: apple}),
      store: store,
      registry: registry,
      manager: manager
    }
  end

  describe "an iPhone at an open window" do
    test "pairs with a genuine attestation, and its first hello is served on that socket",
         ctx do
      phone = iphone()
      {:ok, window} = PairManager.open(ctx.manager)

      {{:ok, socket}, client} = request_pairing(ctx, window, phone)
      assert socket.phase == :await_pair_decision

      assert {:ok, pending} = PairManager.await_request(ctx.manager, window.session_id, 100)
      assert pending.platform == "ios"
      assert pending.noise_pk == phone.noise.public
      assert pending.sas == Noise.sas(client)

      assert pending.attestation == %{
               platform: "ios",
               signer_role: :development,
               environment: :development,
               app_id: Attest.app_id(),
               app_attest_pk: Attest.spki_der(phone.key.point),
               validation_category: nil,
               bundle_version: nil
             }

      assert {:ok, approved} = PairManager.approve(ctx.manager, window.session_id)
      assert {:ok, [row]} = DeviceStore.list(ctx.store)
      assert row == approved
      assert {row.platform, row.signer_role, row.app_id} == {"ios", :development, Attest.app_id()}
      assert {row.app_attest_env, row.app_attest_counter} == {:development, 0}
      assert row.app_attest_pk == Attest.spki_der(phone.key.point)
      assert {row.boot_state, row.device_locked, row.version_code} == {nil, nil, nil}

      assert_receive {:mobile_pair_decision, _session_id, {:ok, ^approved}} = decision
      assert {:push, {:binary, sealed}, socket} = SocketHandler.handle_info(decision, socket)
      assert {:ok, plaintext, client} = Noise.decrypt(client, sealed)
      assert {%{"t" => "pair_approved", "device_id" => device_id}, <<>>} = decode(plaintext)
      assert device_id == row.device_id

      # The first hello rides the pairing socket, and its assertion is bound
      # to that handshake's hash.
      assertion = Attest.assertion(phone.key, session_hash(client))
      {answer, _client} = say_hello(client, socket, hello(device_id, assertion), 2)

      assert {:served, %{"t" => "hello_ack"}, ready} = answer
      assert ready.phase == :ready
      assert {:ok, %{app_attest_counter: 1, last_seen: %DateTime{}}} = fetch(ctx, device_id)
    end

    test "is not served on the pairing socket without its assertion, and stays paired", ctx do
      phone = iphone()
      {:ok, window} = PairManager.open(ctx.manager)
      {{:ok, socket}, client} = request_pairing(ctx, window, phone)
      assert {:ok, approved} = PairManager.approve(ctx.manager, window.session_id)
      assert_receive {:mobile_pair_decision, _session_id, {:ok, ^approved}} = decision
      assert {:push, {:binary, sealed}, socket} = SocketHandler.handle_info(decision, socket)
      assert {:ok, _plaintext, client} = Noise.decrypt(client, sealed)

      {answer, _client} = say_hello(client, socket, hello(approved.device_id, nil), 2)

      assert {:refused, %{"t" => "error", "code" => "attestation"}, _stopped} = answer
      assert {:ok, [^approved]} = DeviceStore.list(ctx.store)
    end

    # Google's status list is an Android phone's check. The manager is asked
    # for it by an Android phone's request, and never by an iPhone's.
    test "pairs without the manager being asked for Google's status list", ctx do
      :erlang.trace(ctx.manager, true, [:receive])

      {:ok, window} = PairManager.open(ctx.manager)

      assert {{:stop, :attestation, _close, _frames, _socket}, _client} =
               request_pairing(ctx, window, android(), request: keymint_request("not a chain"))

      assert asked_for_statuses?(ctx.manager)

      {:ok, window} = PairManager.open(ctx.manager)

      assert {{:ok, %{phase: :await_pair_decision}}, _client} =
               request_pairing(ctx, window, iphone())

      refute asked_for_statuses?(ctx.manager)
    end

    test "is refused when its attestation was made for another window or another Noise key",
         ctx do
      for binding <- [[secret: :crypto.strong_rand_bytes(32)], [noise_pk: <<7::256>>]] do
        {:ok, window} = PairManager.open(ctx.manager)

        {answer, client} = request_pairing(ctx, window, iphone(), binding)

        assert {:stop, :attestation, {4003, "pairing attestation"}, [binary: sealed], stopped} =
                 answer

        assert {%{"t" => "pair_denied", "reason" => "attestation"}, <<>>} = open(client, sealed)
        assert stopped.pair_failure_recorded?

        assert {:ok, %{status: :attestation, request: nil, refusal: %{check: :apple_nonce}}} =
                 PairManager.session(ctx.manager, window.session_id)
      end

      assert {:ok, []} = DeviceStore.list(ctx.store)
    end

    # The row's platform decides whether every session must show an assertion,
    # so it is the proof's own and never the phone's word (§6.5 check 8).
    test "is refused when the platform it names is not its proof's", ctx do
      {:ok, window} = PairManager.open(ctx.manager)

      assert {{:stop, :attestation, {4003, "pairing attestation"}, _frames, _socket}, _client} =
               request_pairing(ctx, window, iphone(), platform: "android")

      assert {:ok, %{status: :attestation, refusal: %{check: :platform}}} =
               PairManager.session(ctx.manager, window.session_id)

      {:ok, window} = PairManager.open(ctx.manager)
      phone = android()
      proof = %{noise_pk: phone.noise.public, challenge: Attestation.challenge(window.secret)}
      chain = Chain.chain(proof)
      request = keymint_request(chain.bytes, chain.lengths, "ios")

      assert {{:stop, :attestation, {4003, "pairing attestation"}, _frames, _socket}, _client} =
               request_pairing(ctx, window, phone, request: request)

      assert {:ok, %{status: :attestation, refusal: %{check: :platform}}} =
               PairManager.session(ctx.manager, window.session_id)

      assert {:ok, []} = DeviceStore.list(ctx.store)
    end

    test "is refused before the owner is asked when its key is on another row", ctx do
      phone = iphone()
      {:ok, first} = PairManager.open(ctx.manager)
      {{:ok, _socket}, _client} = request_pairing(ctx, first, phone)
      assert {:ok, row} = PairManager.approve(ctx.manager, first.session_id)

      # The same App Attest key, attested again for a new window and a new
      # Noise key: every check of the proof holds but the last.
      again = %{phone | noise: Noise.generate_keypair()}
      {:ok, second} = PairManager.open(ctx.manager)

      assert {{:stop, :attestation, {4003, "pairing attestation"}, [binary: sealed], _socket},
              client} = request_pairing(ctx, second, again)

      assert {%{"t" => "pair_denied", "reason" => "attestation"}, <<>>} = open(client, sealed)

      assert {:ok, %{status: :attestation, request: nil, refusal: %{check: :apple_key}}} =
               PairManager.session(ctx.manager, second.session_id)

      assert {:ok, [^row]} = DeviceStore.list(ctx.store)
    end

    test "is told the platform is unsupported by an engine that lists no app", ctx do
      {:ok, window} = PairManager.open(ctx.manager)
      listing_none = %{ctx | trust: %{ctx.trust | app_ids: []}}

      assert {{:stop, :platform_unsupported, {4003, "pairing platform_unsupported"},
               [binary: sealed], _socket}, client} =
               request_pairing(listing_none, window, iphone())

      assert {%{"t" => "pair_denied", "reason" => "platform_unsupported"}, <<>>} =
               open(client, sealed)
    end
  end

  # E10: one request waits for the owner at a time. Another phone key is told
  # so and closed; the waiting request goes on.
  describe "while one phone waits for the owner" do
    test "another phone is told the window is busy, whatever its proof", ctx do
      first = iphone()
      {:ok, window} = PairManager.open(ctx.manager)
      {{:ok, waiting}, _client} = request_pairing(ctx, window, first)

      for {phone, opts} <- [
            {iphone(), []},
            {android(), [request: keymint_request("not a chain")]}
          ] do
        {answer, client} = request_pairing(ctx, window, phone, opts)

        assert {:stop, :busy, {4003, "pairing busy"}, [binary: sealed], stopped} = answer
        assert {%{"t" => "pair_denied", "reason" => "busy"}, <<>>} = open(client, sealed)
        assert stopped.pair_failure_recorded?
      end

      assert {:ok, %{status: :awaiting_decision, request: %{noise_pk: key}}} =
               PairManager.session(ctx.manager, window.session_id)

      assert key == first.noise.public
      assert {:ok, approved} = PairManager.approve(ctx.manager, window.session_id)
      assert_receive {:mobile_pair_decision, _session_id, {:ok, ^approved}} = decision
      assert {:push, {:binary, _sealed}, _socket} = SocketHandler.handle_info(decision, waiting)
    end
  end

  describe "a paired iPhone's session" do
    test "is served with an assertion for it, and the row keeps the counter and the build",
         ctx do
      phone = iphone()
      row = pair(ctx, phone)

      {client, socket} = connect(ctx, phone)
      extensions = %{category: 3, bundle_version: "412"}
      assertion = Attest.assertion(phone.key, session_hash(client), extensions: extensions)

      assert {{:served, %{"t" => "hello_ack"}, ready}, _client} =
               say_hello(client, socket, hello(row.device_id, assertion))

      assert ready.phase == :ready
      assert ready.authenticated_device.app_attest_counter == 1

      assert {:ok, stored} = fetch(ctx, row.device_id)
      assert {stored.app_attest_counter, stored.app_validation_category} == {1, 3}
      assert stored.app_bundle_version == "412"
      assert %DateTime{} = stored.last_seen
    end

    test "is refused, told why and closed 4003, and its row is left as it was", ctx do
      phone = iphone()
      row = pair(ctx, phone)

      {client, socket} = connect(ctx, phone)
      {answer, _client} = say_hello(client, socket, hello(row.device_id, nil))

      assert {:refused, %{"t" => "error", "code" => "attestation", "message" => message}, stopped} =
               answer

      assert message =~ "pair this phone again"
      assert stopped.phase == :await_hello
      assert {:ok, ^row} = fetch(ctx, row.device_id)
      assert :ok = SocketHandler.terminate(:attestation_refused, stopped)
      assert {:ok, [^row]} = DeviceStore.list(ctx.store)
    end

    test "is refused for an assertion made in another session", ctx do
      phone = iphone()
      row = pair(ctx, phone)

      {client, socket} = connect(ctx, phone)
      assertion = Attest.assertion(phone.key, session_hash(client))

      assert {{:served, _ack, _ready}, _client} =
               say_hello(client, socket, hello(row.device_id, assertion))

      # Replayed on a new handshake, and made anew for it with a counter that
      # is the stored one or lower.
      for replayed <- [
            fn _client -> assertion end,
            &Attest.assertion(phone.key, session_hash(&1), counter: 1),
            &Attest.assertion(phone.key, session_hash(&1), counter: 0)
          ] do
        {client, socket} = connect(ctx, phone)

        assert {{:refused, %{"code" => "attestation"}, _stopped}, _client} =
                 say_hello(client, socket, hello(row.device_id, replayed.(client)))
      end

      assert {:ok, %{app_attest_counter: 1}} = fetch(ctx, row.device_id)

      {client, socket} = connect(ctx, phone)
      next = Attest.assertion(phone.key, session_hash(client), counter: 2)

      assert {{:served, _ack, _ready}, _client} =
               say_hello(client, socket, hello(row.device_id, next))
    end

    test "is refused for an assertion another key signed, and for one that is no assertion",
         ctx do
      phone = iphone()
      row = pair(ctx, phone)

      for forged <- [
            &Attest.assertion(phone.key, session_hash(&1), signer: Attest.key()),
            &Attest.assertion(phone.key, session_hash(&1), app_id: "T3STT34M1D.io.other.app"),
            &Attest.assertion(phone.key, session_hash(&1), signing: :nonce_as_digest),
            fn _client -> "not an assertion" end
          ] do
        {client, socket} = connect(ctx, phone)

        assert {{:refused, %{"code" => "attestation"}, _stopped}, _client} =
                 say_hello(client, socket, hello(row.device_id, forged.(client)))
      end

      assert {:ok, ^row} = fetch(ctx, row.device_id)
    end

    # Two sockets may both read the row before either says hello. The store
    # compares and stores the counter in one step, so one of them is served.
    test "is served once when two sessions show one counter", ctx do
      phone = iphone()
      row = pair(ctx, phone)

      {first_client, first} = connect(ctx, phone)
      {second_client, second} = connect(ctx, phone)

      assert {{:served, _ack, _ready}, _client} =
               say_hello(
                 first_client,
                 first,
                 hello(row.device_id, Attest.assertion(phone.key, session_hash(first_client)))
               )

      assert {{:refused, %{"code" => "attestation"}, _stopped}, _client} =
               say_hello(
                 second_client,
                 second,
                 hello(row.device_id, Attest.assertion(phone.key, session_hash(second_client)))
               )

      assert {:ok, %{app_attest_counter: 1}} = fetch(ctx, row.device_id)
    end

    # The category may change under one key: a TestFlight build is replaced by
    # the App Store's, and an iPhone that named none names one after iOS 27.
    # It must be one the row's own entry allows, and it is recorded.
    test "follows its build from TestFlight to the App Store, and never to a development build",
         ctx do
      phone = iphone()
      release = %{signer_role: :release, app_attest_env: :production}
      row = pair(ctx, phone, Map.put(release, :app_validation_category, 2))

      for {counter, category} <- [{1, 4}, {2, 2}] do
        {client, socket} = connect(ctx, phone)
        extensions = %{category: category, bundle_version: "#{410 + counter}"}

        assertion =
          Attest.assertion(phone.key, session_hash(client),
            counter: counter,
            extensions: extensions
          )

        assert {{:served, _ack, _ready}, _client} =
                 say_hello(client, socket, hello(row.device_id, assertion))

        assert {:ok, %{app_validation_category: ^category}} = fetch(ctx, row.device_id)
      end

      {client, socket} = connect(ctx, phone)
      signed_by_xcode = %{category: 3, bundle_version: "413"}

      assertion =
        Attest.assertion(phone.key, session_hash(client), counter: 3, extensions: signed_by_xcode)

      assert {{:refused, %{"code" => "attestation"}, _stopped}, _client} =
               say_hello(client, socket, hello(row.device_id, assertion))

      assert {:ok,
              %{app_attest_counter: 2, app_validation_category: 2, app_bundle_version: "412"}} =
               fetch(ctx, row.device_id)
    end

    test "names a build once its system does, and keeps it when a session names none", ctx do
      phone = iphone()
      row = pair(ctx, phone, %{signer_role: :release, app_attest_env: :production})
      assert row.app_validation_category == nil

      {client, socket} = connect(ctx, phone)
      extensions = %{category: 4, bundle_version: "412"}
      assertion = Attest.assertion(phone.key, session_hash(client), extensions: extensions)

      assert {{:served, _ack, _ready}, _client} =
               say_hello(client, socket, hello(row.device_id, assertion))

      {client, socket} = connect(ctx, phone)
      assertion = Attest.assertion(phone.key, session_hash(client), counter: 2)

      assert {{:served, _ack, _ready}, _client} =
               say_hello(client, socket, hello(row.device_id, assertion))

      assert {:ok,
              %{app_attest_counter: 2, app_validation_category: 4, app_bundle_version: "412"}} =
               fetch(ctx, row.device_id)
    end
  end

  describe "a row that is not an iPhone's own" do
    # An Android phone's key lives in its secure hardware and its row holds no
    # App Attest key: it is served as ever, and never with an assertion.
    test "an Android phone is served without an assertion and refused with one", ctx do
      phone = iphone()

      android = %{
        platform: "android",
        signer_role: :release,
        version_code: 42,
        boot_state: :verified,
        device_locked: true
      }

      {:ok, row} = DeviceStore.add_approved(ctx.store, Map.merge(row(phone), android))

      {client, socket} = connect(ctx, phone)
      assertion = Attest.assertion(phone.key, session_hash(client))

      assert {{:refused, %{"code" => "attestation"}, _stopped}, _client} =
               say_hello(client, socket, hello(row.device_id, assertion))

      {client, socket} = connect(ctx, phone)

      assert {{:served, %{"t" => "hello_ack"}, _ready}, _client} =
               say_hello(client, socket, hello(row.device_id, nil))
    end

    # A row paired before pairing asked a phone for any proof records no
    # platform and holds no App Attest key. It is served on its Noise key, as
    # it was before iPhones paired, and an assertion sent for it is refused as
    # for any row that is not an iPhone's own.
    test "a row that records no platform is served without an assertion and refused with one",
         ctx do
      phone = iphone()
      {:ok, row} = DeviceStore.add_approved(ctx.store, row(phone))
      assert {row.platform, row.app_attest_pk} == {nil, nil}

      {client, socket} = connect(ctx, phone)
      assertion = Attest.assertion(phone.key, session_hash(client))

      assert {{:refused, %{"code" => "attestation"}, _stopped}, _client} =
               say_hello(client, socket, hello(row.device_id, assertion))

      {client, socket} = connect(ctx, phone)

      assert {{:served, %{"t" => "hello_ack"}, _ready}, _client} =
               say_hello(client, socket, hello(row.device_id, nil))
    end

    # A row written by hand before iPhones paired says `ios` and holds no
    # key. No one can prove they are that phone, so no one is served as it.
    test "an iPhone's row that holds no App Attest key is served to no one", ctx do
      phone = iphone()
      {:ok, row} = DeviceStore.add_approved(ctx.store, Map.put(row(phone), :platform, "ios"))
      assert row.app_attest_pk == nil

      for assertion <- [nil, &Attest.assertion(phone.key, session_hash(&1))] do
        {client, socket} = connect(ctx, phone)
        sent = if assertion, do: assertion.(client)

        assert {{:refused, %{"code" => "attestation"}, _stopped}, _client} =
                 say_hello(client, socket, hello(row.device_id, sent))
      end
    end
  end

  defp iphone, do: %{noise: Noise.generate_keypair(), key: Attest.key()}
  defp android, do: %{noise: Noise.generate_keypair()}

  defp uuid do
    <<a::32, b::16, _::4, c::12, _::2, d::62>> = :crypto.strong_rand_bytes(16)

    <<a::32, b::16, 4::4, c::12, 2::2, d::62>>
    |> Base.encode16(case: :lower)
    |> String.replace(~r/^(.{8})(.{4})(.{4})(.{4})(.{12})$/, "\\1-\\2-\\3-\\4-\\5")
  end

  defp unique, do: System.unique_integer([:positive])
  defp name(role), do: Module.concat(__MODULE__, "#{role}#{unique()}")

  # A device row as an approval writes it, before what a proof adds.
  defp row(phone) do
    %{
      device_id: uuid(),
      name: "Maya's iPhone",
      model: "iPhone17,5",
      noise_pk: phone.noise.public,
      push_token: nil,
      created_at: ~U[2026-11-03 14:00:00Z],
      last_seen: nil,
      apns_key_salt: :crypto.strong_rand_bytes(32)
    }
  end

  # A row for `phone` as its pairing left it: a development build at counter
  # zero that named no build, unless `facts` say another.
  defp pair(ctx, phone, facts \\ %{}) do
    app_attested = %{
      platform: "ios",
      signer_role: :development,
      app_id: Attest.app_id(),
      app_attest_pk: Attest.spki_der(phone.key.point),
      app_attest_env: :development,
      app_attest_counter: 0,
      app_validation_category: nil,
      app_bundle_version: nil
    }

    attrs = phone |> row() |> Map.merge(app_attested) |> Map.merge(facts)
    {:ok, row} = DeviceStore.add_approved(ctx.store, attrs)
    row
  end

  defp fetch(ctx, device_id), do: DeviceStore.fetch(ctx.store, device_id)

  defp socket(ctx) do
    {:ok, socket} =
      %{
        peer: {127, 0, 0, 1},
        gateway_keypair: ctx.gateway,
        primary_epoch: 1,
        device_store: ctx.store,
        device_registry: ctx.registry,
        pair_manager: ctx.manager,
        app_attest_trust: ctx.trust,
        discover: fn -> {:ok, []} end,
        hello_ack_builder: fn _state -> {:ok, hello_ack_payload()} end
      }
      |> SocketHandler.init()

    socket
  end

  # A paired phone's handshake (`IK`), up to where its hello is due.
  defp connect(ctx, phone) do
    {:ok, client} =
      Noise.initialize(:initiator, :ik,
        static_keypair: phone.noise,
        remote_static: ctx.gateway.public
      )

    {client, socket} = handshake(client, socket(ctx))
    assert socket.phase == :await_hello
    {client, socket}
  end

  # A phone at `window`: its `IKpsk2` handshake, then its pair_request. An
  # iPhone sends the attestation its key made for this window's secret and
  # its own Noise key, unless `opts` bind it to another (`:secret`,
  # `:noise_pk`) or name another platform; `:request` is sent in its place.
  defp request_pairing(ctx, window, phone, opts \\ []) do
    {:ok, client} =
      Noise.initialize(:initiator, :ikpsk2,
        static_keypair: phone.noise,
        remote_static: ctx.gateway.public,
        psk: window.secret
      )

    {client, socket} = handshake(client, socket(ctx))
    assert socket.phase == :await_pair_request

    sent =
      Keyword.get_lazy(opts, :request, fn -> app_attest_request(ctx, window, phone, opts) end)

    plaintext = frame("pair_request", sent.header, 1, sent.tail)
    assert {:ok, %{type: "pair_request"}} = Protocol.decode_client_frame(plaintext)
    {:ok, sealed, client} = Noise.encrypt(client, plaintext)

    {SocketHandler.handle_in({sealed, opcode: :binary}, socket), client}
  end

  defp app_attest_request(ctx, window, phone, opts) do
    hash =
      AppAttest.pairing_client_data_hash(
        Keyword.get(opts, :secret, window.secret),
        Keyword.get(opts, :noise_pk, phone.noise.public)
      )

    attestation = Attest.attestation(%{client_data_hash: hash}, root: ctx.apple, key: phone.key)

    header = %{
      "device_name" => "Maya's iPhone",
      "model" => "iPhone17,5",
      "app_version" => "1.0.0",
      "platform" => Keyword.get(opts, :platform, "ios"),
      "attestation" => %{
        "kind" => "apple_app_attest",
        "key_id" => Base.encode64(phone.key.key_id)
      }
    }

    %{header: header, tail: attestation.object}
  end

  defp keymint_request(chain, lengths \\ nil, platform \\ "android") do
    header = %{
      "device_name" => "Pixel",
      "model" => "Google Pixel 9",
      "app_version" => "1.0.0",
      "platform" => platform,
      "attestation" => %{
        "kind" => "android_keymint",
        "cert_lengths" => lengths || [byte_size(chain)]
      }
    }

    %{header: header, tail: chain}
  end

  defp handshake(client, socket) do
    {:ok, first_wire, client} = Noise.write_handshake(client, <<>>)

    assert {:push, {:binary, second_wire}, socket} =
             SocketHandler.handle_in({first_wire, opcode: :binary}, socket)

    {:ok, <<>>, client} = Noise.read_handshake(client, second_wire)
    {client, socket}
  end

  defp session_hash(client),
    do: AppAttest.session_client_data_hash(Noise.handshake_hash(client))

  defp hello(device_id, assertion) do
    said = %{
      "device_id" => device_id,
      "app_version" => "1.0.0",
      "last_server_seq" => 0,
      "protocol_v" => Protocol.protocol_version()
    }

    if assertion, do: Map.put(said, "attest_assertion", Base.encode64(assertion)), else: said
  end

  # The phone's hello and what came of it: `{:served, hello_ack, socket}`,
  # `{:refused, error, socket}` for a session closed 4003 `attestation
  # refused`, or the socket's own answer.
  defp say_hello(client, socket, hello, seq \\ 1) do
    plaintext = frame("hello", hello, seq)
    assert {:ok, %{type: "hello"}} = Protocol.decode_client_frame(plaintext)
    {:ok, sealed, client} = Noise.encrypt(client, plaintext)

    case SocketHandler.handle_in({sealed, opcode: :binary}, socket) do
      {:push, {:binary, answer}, socket} ->
        {:ok, opened, client} = Noise.decrypt(client, answer)
        {header, <<>>} = decode(opened)
        {{:served, header, socket}, client}

      {:stop, :attestation_refused, {4003, "attestation refused"}, [binary: answer], stopped} ->
        {header, <<>>} = open(client, answer)
        {{:refused, header, stopped}, client}

      other ->
        {other, client}
    end
  end

  defp open(client, sealed) do
    {:ok, plaintext, _client} = Noise.decrypt(client, sealed)
    decode(plaintext)
  end

  # Whether the traced manager was called for Google's status list since the
  # last look.
  defp asked_for_statuses?(manager) do
    {:messages, messages} = Process.info(self(), :messages)
    flush_traces()

    Enum.any?(messages, fn message ->
      match?(
        {:trace, ^manager, :receive, {:"$gen_call", _from, {:attestation_statuses, _session}}},
        message
      )
    end)
  end

  defp flush_traces do
    receive do
      {:trace, _pid, :receive, _message} -> flush_traces()
    after
      0 -> :ok
    end
  end

  defp frame(type, payload, seq, bytes \\ <<>>) do
    header =
      payload
      |> Map.merge(%{"v" => Protocol.protocol_version(), "t" => type, "seq" => seq})
      |> Jason.encode!()

    <<byte_size(header)::unsigned-big-32, header::binary, bytes::binary>>
  end

  defp decode(<<header_size::unsigned-big-32, rest::binary>>) do
    <<header::binary-size(header_size), bytes::binary>> = rest
    {Jason.decode!(header), bytes}
  end

  defp hello_ack_payload do
    {min_version, max_version} = Protocol.supported_version_range()

    %{
      "session_id" => "iphone-session",
      "min_version" => min_version,
      "max_version" => max_version,
      "profiles" => [%{"id" => "main", "name" => "Fermix"}],
      "candidates" => [],
      "history_head_seq" => 0,
      "read_up_to_seq" => 0,
      "caps" => %{"commands" => [], "media" => true, "streaming" => true},
      "primary_epoch" => 1
    }
  end
end
