defmodule FermixChannels.Mobile.PushTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog, only: [capture_log: 1, with_log: 1]

  require Logger

  alias FermixChannels.Mobile.DeviceStore.Device
  alias FermixChannels.Mobile.Push
  alias FermixChannels.Mobile.Push.Config
  alias FermixTestSupport.TelemetryCapture
  alias Pigeon.APNS.Notification

  @nonce <<0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11>>
  @push_vectors_path Application.app_dir(:fermix_core, "priv/mobile/push_vectors.json")

  setup_all do
    assert {:ok, _started} = Application.ensure_all_started(:telemetry)
    :ok
  end

  test "derives the same per-device key from either X25519 side" do
    {gateway_public, gateway_private} = keypair(1)
    {device_public, device_private} = keypair(2)
    salt = :binary.copy(<<3>>, 32)

    assert {:ok, gateway_key} = Push.derive_key(gateway_private, device_public, salt)
    assert {:ok, device_key} = Push.derive_key(device_private, gateway_public, salt)
    assert gateway_key == device_key
    assert byte_size(gateway_key) == 32

    refute gateway_key == :crypto.compute_key(:ecdh, device_public, gateway_private, :x25519)
  end

  # The Swift Notification Service Extension is written against the exported
  # vector and nothing else, so the derivation and the payload have to be pinned
  # by material this repository did not compute with the same code — otherwise
  # both ends agree only because they are the same implementation.
  test "the exported push vector pins the derivation and the payload byte for byte" do
    document = @push_vectors_path |> File.read!() |> Jason.decode!()
    vector = document["vector"]

    assert document["kdf"] =~ "fermix-push-v1"
    assert document["reference"] =~ "Independent"

    gateway_private = hex(vector["gateway_static_private"])
    gateway_public = hex(vector["gateway_static_public"])
    device_private = hex(vector["device_static_private"])
    device_public = hex(vector["device_static_public"])
    salt = hex(vector["apns_key_salt"])
    nonce = hex(vector["nonce"])
    push_key = hex(vector["push_key"])

    assert device_public(gateway_private) == gateway_public
    assert device_public(device_private) == device_public

    assert {:ok, ^push_key} = Push.derive_key(gateway_private, device_public, salt)
    assert {:ok, ^push_key} = Push.derive_key(device_private, gateway_public, salt)

    device = device("device-vector", device_public, salt, "vector-token")

    assert {:ok, notification} =
             Push.build_notification(
               device,
               gateway_private,
               vector["profile_id"],
               vector["preview_text"],
               "io.tezra.fermix",
               nonce_fun: fn 12 -> nonce end
             )

    assert notification.payload == vector["payload"]

    fx = vector["payload"]["fx"]
    assert Base.decode64!(fx["c"]) == hex(vector["sealed"])
    assert decrypt_raw(push_key, fx["n"], fx["c"]) == vector["inner_plaintext"]
  end

  test "push config inspection omits the APNs private key" do
    values = valid_config()
    private_key = Keyword.fetch!(values, :key)
    assert {:ok, config} = Config.new(values)

    inspected = inspect(config)

    assert inspected =~ "FermixChannels.Mobile.Push.Config"
    refute inspected =~ private_key
    refute inspected =~ "PRIVATE KEY"
  end

  # The reason a bad key is refused with reaches the log at boot and at every
  # push, and a DER decoder's own words quote the bytes it could not match.
  test "a key the decoder cannot read is refused by class, never quoting its bytes" do
    der = <<4, 3, 0xFE, 0xED, 0xFA>>

    pem =
      "-----BEGIN EC PRIVATE KEY-----\n#{Base.encode64(der)}\n-----END EC PRIVATE KEY-----\n"

    assert {:error, {:invalid_push_config, :key, :invalid_pem}} =
             Config.new(Keyword.put(valid_config(), :key, pem))
  end

  describe "Code notice delivery" do
    setup do
      {pub, secret} = keypair(4)
      {key, priv} = keypair(5)
      salt = :binary.copy(<<6>>, 32)
      ios = Map.put(device("ios", key, salt, "apple-token"), :code_notices, 1)
      android = Map.put(subscribed("android", key, salt), :code_notices, 1)

      %{
        gateway_public: pub,
        gateway_private: secret,
        phone_private: priv,
        salt: salt,
        ios: ios,
        android: android
      }
    end

    test "the published Code payload fixture matches both transports", c do
      file = Application.app_dir(:fermix_core, "priv/mobile/fixtures/coding_push.json")
      golden = file |> File.read!() |> Jason.decode!()
      d = delivery(c.android)
      assert :accepted = Push.notify_code(d, relay_opts(c, [c.android]))
      assert_received {:relay, _, plain, _, _}
      assert Jason.decode!(plain) == golden["decrypted"]

      assert {:ok, apns} =
               Push.build_notification(
                 c.ios,
                 c.gateway_private,
                 "main",
                 {:code, d.notice_id, d.revision},
                 "io.tezra.fermix",
                 nonce_fun: fn 12 -> @nonce end
               )

      assert apns.payload["aps"]["alert"] == golden["alert"]
      {:ok, key} = Push.derive_key(c.phone_private, c.gateway_public, c.salt)

      assert decrypt_preview(key, apns.payload["fx"]["n"], apns.payload["fx"]["c"]) ==
               golden["decrypted"]
    end

    test "iOS sees only a generic public alert and one encrypted notice reference", c do
      parent = self()

      dispatch = fn [item], _ ->
        send(parent, {:pushed, item})
        {:ok, [%{item | response: :success}]}
      end

      opts = Keyword.put(relay_opts(c, [c.android, c.ios]), :dispatcher, dispatch)
      d = delivery(c.ios)
      assert :accepted == Push.notify_code(d, opts)
      assert_received {:pushed, %Notification{payload: payload, device_token: "apple-token"}}
      refute_received {:relay, _, _, _, _}
      assert payload["aps"]["alert"] == %{"title" => "Fermix", "body" => "Code update"}
      refute Jason.encode!(payload) =~ d.notice_id
      {:ok, key} = Push.derive_key(c.phone_private, c.gateway_public, c.salt)
      inner = decrypt_preview(key, payload["fx"]["n"], payload["fx"]["c"])

      assert inner == %{
               "kind" => "code",
               "version" => 1,
               "notice_id" => d.notice_id,
               "revision" => 8
             }
    end

    test "the same pairing with an older phone client cannot receive Code pushes", c do
      opts = relay_opts(c, [Map.put(c.android, :code_notices, nil)])
      assert :revoked == Push.notify_code(delivery(c.android), opts)
      refute_received {:relay, _, _, _, _}
    end

    test "Android gets the same opaque reference and the relay can only spend the current attempt",
         c do
      opts = relay_opts(c, [c.android, c.ios])
      d = delivery(c.android)
      assert :accepted == Push.notify_code(d, opts)
      assert_received {:relay, sub, plain, ttl, []}
      assert sub.address == c.android.push_token and ttl in 1..86_400

      assert Jason.decode!(plain) == %{
               "kind" => "code",
               "version" => 1,
               "notice_id" => d.notice_id,
               "revision" => 8
             }

      refute_received {:apns, _}
      refute_received {:relay, _, _, _, _}
      retry = fn _, _, _, _ -> {:error, {:retry, 7_000}} end
      assert {:retry, 7_000} == Push.notify_code(d, Keyword.put(opts, :relay_send, retry))
    end

    test "re-pairing and disabling alerts fence a leased Code send, including a reused device ID",
         c do
      d = delivery(c.android)
      changed = %{c.android | noise_pk: elem(keypair(9), 0)}
      assert :revoked == Push.notify_code(d, relay_opts(c, [changed]))
      assert :revoked == Push.notify_code(d, relay_opts(c, []))
      opts = relay_opts(c, [%{c.android | push_token: nil}])
      assert :disabled == Push.notify_code(d, opts)

      assert :disabled ==
               Push.notify_code(
                 delivery(c.ios),
                 Keyword.put(relay_opts(c, [c.ios]), :config, enabled: false)
               )

      refute_received {:relay, _, _, _, _}
      refute_received {:apns, _}
    end

    test "a transport outage is retryable and rejection is final without switching routes", c do
      opts = relay_opts(c, [c.ios])
      d = delivery(c.ios)
      dispatch = fn response -> fn [note], _ -> {:ok, [%{note | response: response}]} end end

      assert {:retry, 0} ==
               Push.notify_code(
                 d,
                 Keyword.put(opts, :dispatcher, dispatch.(:service_unavailable))
               )

      assert :rejected ==
               Push.notify_code(d, Keyword.put(opts, :dispatcher, dispatch.(:bad_device_token)))

      refute_received {:relay, _, _, _, _}
    end

    defp delivery(phone) do
      %{
        device: phone.device_id,
        pairing: Push.pairing(phone),
        notice_id: String.duplicate("A", 43),
        revision: 8,
        attempts: 1
      }
    end
  end

  test "builds an encrypted mutable APNs preview with no plaintext content" do
    {gateway_public, gateway_private} = keypair(4)
    {device_public, device_private} = keypair(5)
    device = device("device-a", device_public, :binary.copy(<<6>>, 32), "push-token-a")
    preview = "the launch code is 8675309"

    assert {:ok, notification} =
             Push.build_notification(device, gateway_private, "main", preview, "io.tezra.fermix",
               nonce_fun: fn 12 -> @nonce end
             )

    assert %Notification{
             device_token: "push-token-a",
             topic: "io.tezra.fermix",
             payload: %{
               "aps" => %{
                 "alert" => %{"title" => "Fermix", "body" => "New message"},
                 "mutable-content" => 1
               },
               "fx" => %{"n" => nonce_b64, "c" => ciphertext_b64}
             }
           } = notification

    encoded = Jason.encode!(notification.payload)
    refute encoded =~ preview
    refute encoded =~ "main"
    assert byte_size(encoded) <= Push.max_payload_bytes()

    assert {:ok, key} = Push.derive_key(device_private, gateway_public, device.apns_key_salt)

    assert %{"profile_id" => "main", "preview_text" => ^preview} =
             decrypt_preview(key, nonce_b64, ciphertext_b64)
  end

  test "uses the deterministic title-only size rule when an encrypted preview exceeds 4 KiB" do
    {_gateway_public, gateway_private} = keypair(7)
    {device_public, device_private} = keypair(8)
    device = device("device-b", device_public, :binary.copy(<<9>>, 32), "push-token-b")

    assert {:ok, notification} =
             Push.build_notification(
               device,
               gateway_private,
               "main",
               String.duplicate("x", 8_000),
               "io.tezra.fermix",
               nonce_fun: fn 12 -> @nonce end
             )

    assert get_in(notification.payload, ["aps", "alert"]) == %{"title" => "Fermix"}
    refute get_in(notification.payload, ["aps", "alert"]) |> Map.has_key?("body")
    assert byte_size(Jason.encode!(notification.payload)) <= Push.max_payload_bytes()

    assert {:ok, key} =
             Push.derive_key(device_private, device_public(gateway_private), device.apns_key_salt)

    assert %{"profile_id" => "main", "preview_text" => nil} =
             decrypt_preview(
               key,
               get_in(notification.payload, ["fx", "n"]),
               get_in(notification.payload, ["fx", "c"])
             )
  end

  # NOTIFY_ON_ACKNOWLEDGEMENT §4: one pure decision for one phone, from the
  # read frontier, the row, and what the phone's connection acknowledged.
  test "one phone's decision is pure: read, acknowledged, held, or pushed" do
    assert {:ok, :read} = Push.phone_decision(10, 10, :none)
    assert {:ok, :read} = Push.phone_decision(11, 10, 3)
    assert {:ok, :acked} = Push.phone_decision(9, 10, 10)
    assert {:ok, :acked} = Push.phone_decision(9, 10, 11)
    assert {:ok, :hold} = Push.phone_decision(9, 10, 9)
    assert {:ok, :hold} = Push.phone_decision(0, 10, 0)
    assert {:ok, :push} = Push.phone_decision(9, 10, :none)
    assert {:error, {:invalid_server_seq, 0}} = Push.phone_decision(0, 0, :none)
    assert {:error, {:invalid_connection, -1}} = Push.phone_decision(0, 1, -1)
    assert {:error, {:invalid_connection, true}} = Push.phone_decision(0, 1, true)
  end

  test "sends exactly one notification per registered device when the profile is offline and unread" do
    {_gateway_public, gateway_private} = keypair(10)
    {first_public, _first_private} = keypair(11)
    {second_public, _second_private} = keypair(12)

    devices = [
      device("device-a", first_public, :binary.copy(<<13>>, 32), "token-a"),
      device("device-b", second_public, :binary.copy(<<14>>, 32), "token-b"),
      device("device-c", second_public, :binary.copy(<<15>>, 32), nil)
    ]

    test_pid = self()

    dispatcher = fn notifications, config ->
      send(test_pid, {:dispatched, notifications, config})
      {:ok, Enum.map(notifications, &%{&1 | response: :success})}
    end

    assert {:ok, %{status: :sent, sent: 2}} =
             Push.notify("main", 44, "hello from Fermix",
               config: valid_config(),
               acked_devices: fn "main" -> {:ok, []} end,
               read_frontier: fn "main" -> {:ok, 43} end,
               list_devices: fn -> {:ok, devices} end,
               load_identity: fn -> {:ok, %{gateway_private_key: gateway_private}} end,
               dispatcher: dispatcher,
               nonce_fun: fn 12 -> @nonce end
             )

    assert_receive {:dispatched, notifications, %Config{environment: :development}}
    assert Enum.map(notifications, & &1.device_token) == ["token-a", "token-b"]
    assert Enum.all?(notifications, &(&1.topic == "io.tezra.fermix"))
  end

  # Each phone is decided on evidence, so the registered phones are listed;
  # nothing that sends is touched.
  test "phones that acknowledged the row, and a row already read, push nobody before identity access" do
    {device_public, _device_private} = keypair(29)
    phone = device("device-a", device_public, :binary.copy(<<29>>, 32), "token-a")
    forbidden = fn -> flunk("suppressed delivery consulted a send-only dependency") end

    common = [
      config: valid_config(),
      list_devices: fn -> {:ok, [phone]} end,
      load_identity: forbidden,
      dispatcher: fn _, _ -> flunk("suppressed delivery dispatched") end
    ]

    assert {:ok, %{status: :suppressed, reason: :acked, sent: 0}} =
             Push.notify(
               "main",
               8,
               "preview",
               Keyword.merge(common,
                 acked_devices: fn "main" -> {:ok, [{"device-a", 8}]} end,
                 read_frontier: fn "main" -> {:ok, 7} end,
                 wait: fn _ms -> flunk("a phone that acknowledged the row was held") end
               )
             )

    assert {:ok, %{status: :suppressed, reason: :read, sent: 0}} =
             Push.notify(
               "main",
               8,
               "preview",
               Keyword.merge(common,
                 acked_devices: fn "main" -> {:ok, [{"device-a", 0}]} end,
                 read_frontier: fn "main" -> {:ok, 8} end,
                 wait: fn _ms -> flunk("a row already read held a phone") end
               )
             )
  end

  # FEAT-2: an approval waits for a phone that is not connected; the push that
  # says so carries no content, the way an oversized preview already does.
  test "an approval push holds its id and no content, and a connected phone is held for it" do
    {_gateway_public, gateway_private} = keypair(30)
    {device_public, device_private} = keypair(31)
    device = device("device-a", device_public, :binary.copy(<<32>>, 32), "token-a")
    test_pid = self()

    dispatcher = fn notifications, _config ->
      send(test_pid, {:dispatched, notifications})
      {:ok, Enum.map(notifications, &%{&1 | response: :success})}
    end

    assert {:ok, %{status: :sent, sent: 1}} =
             Push.notify_approval("main", "apr-1",
               config: valid_config(),
               acked_devices: fn "main" -> {:ok, []} end,
               read_frontier: fn _ -> flunk("an approval is no timeline row") end,
               list_devices: fn -> {:ok, [device]} end,
               load_identity: fn -> {:ok, %{gateway_private_key: gateway_private}} end,
               dispatcher: dispatcher,
               nonce_fun: fn 12 -> @nonce end
             )

    assert_receive {:dispatched, [notification]}

    assert get_in(notification.payload, ["aps", "alert"]) ==
             %{"title" => "Fermix", "body" => "Approval needed"}

    refute inspect(notification.payload["aps"]) =~ "apr-1"

    assert {:ok, key} =
             Push.derive_key(device_private, device_public(gateway_private), device.apns_key_salt)

    assert %{"approval_id" => "apr-1", "profile_id" => "main", "preview_text" => nil} ==
             decrypt_preview(
               key,
               get_in(notification.payload, ["fx", "n"]),
               get_in(notification.payload, ["fx", "c"])
             )

    assert {:ok, %{status: :suppressed, reason: :answered, sent: 0}} =
             Push.notify_approval("main", "apr-1",
               config: valid_config(),
               acked_devices: fn "main" -> {:ok, [{"device-a", 0}]} end,
               list_devices: fn -> {:ok, [device]} end,
               wait: fn _ms -> :ok end,
               approval_waiting: fn "main", "apr-1" -> {:ok, :ended} end,
               load_identity: fn -> flunk("an answered approval loaded the identity") end
             )

    assert {:ok, %{status: :disabled, sent: 0}} =
             Push.notify_approval("main", "apr-1",
               config: [enabled: false],
               acked_devices: fn _ -> {:ok, []} end,
               list_devices: fn -> {:ok, [device]} end,
               load_identity: fn -> flunk("an iPhone was sent with APNs off") end
             )
  end

  # The APNs config is the APNs route's alone: an away iPhone it cannot reach
  # fails with the config's own reason, before any credential is loaded.
  test "an invalid APNs config fails an away iPhone with the config's reason" do
    {device_public, _device_private} = keypair(34)
    iphone = device("device-a", device_public, :binary.copy(<<34>>, 32), "token-a")

    common = [
      acked_devices: fn _ -> {:ok, []} end,
      read_frontier: fn _ -> {:ok, 0} end,
      list_devices: fn -> {:ok, [iphone]} end,
      load_identity: fn -> flunk("an invalid config loaded the identity") end,
      dispatcher: fn _, _ -> flunk("an invalid config dispatched") end
    ]

    assert {:error, {:invalid_push_config, :topic, :missing}} =
             Push.notify(
               "main",
               1,
               "preview",
               Keyword.put(common, :config, Keyword.delete(valid_config(), :topic))
             )

    assert {:error, {:invalid_push_config, :environment, "staging"}} =
             Push.notify(
               "main",
               1,
               "preview",
               Keyword.put(common, :config, Keyword.put(valid_config(), :environment, "staging"))
             )
  end

  # APNs off switches off the APNs route alone: with no away phone holding a
  # subscription there is nothing to send, and nothing that sends is touched.
  test "with APNs off and no away phone subscribed, push is disabled and needs no credentials" do
    {device_public, _device_private} = keypair(33)
    iphone = device("device-a", device_public, :binary.copy(<<33>>, 32), "token-a")

    assert {:ok, %{status: :disabled, sent: 0}} =
             Push.notify("main", 1, "preview",
               config: [enabled: false],
               acked_devices: fn _ -> {:ok, []} end,
               read_frontier: fn _ -> {:ok, 0} end,
               list_devices: fn -> {:ok, [iphone]} end,
               load_identity: fn -> flunk("disabled push loaded identity") end,
               dispatcher: fn _, _ -> flunk("disabled push dispatched") end,
               relay_send: fn _, _, _, _ -> flunk("disabled push posted to the relay") end,
               report_relay: fn _outcome -> flunk("disabled push reported the relay") end
             )
  end

  test "returns per-device failures and emits content-free shared telemetry" do
    {_gateway_public, gateway_private} = keypair(16)
    {first_public, _} = keypair(17)
    {second_public, _} = keypair(18)

    devices = [
      device("device-a", first_public, :binary.copy(<<19>>, 32), "token-a"),
      device("device-b", second_public, :binary.copy(<<20>>, 32), "token-b")
    ]

    handler_id = "mobile-push-#{System.unique_integer([:positive])}"
    test_pid = self()

    :ok =
      :telemetry.attach(
        handler_id,
        [:fermix, :channel, :push],
        fn event, measurements, metadata, _ ->
          send(test_pid, {:telemetry, event, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    dispatcher = fn [first, second], _config ->
      {:ok, [%{first | response: :success}, %{second | response: :bad_device_token}]}
    end

    assert {:error, {:push_failed, [%{device_id: "device-b", reason: :bad_device_token}]}} =
             Push.notify("main", 51, "private preview",
               config: valid_config(),
               acked_devices: fn _ -> {:ok, []} end,
               read_frontier: fn _ -> {:ok, 50} end,
               list_devices: fn -> {:ok, devices} end,
               load_identity: fn -> {:ok, %{gateway_private_key: gateway_private}} end,
               dispatcher: dispatcher,
               nonce_fun: fn 12 -> @nonce end
             )

    assert_receive {:telemetry, [:fermix, :channel, :push], %{count: 1, duration_us: sent_us},
                    %{channel: :mobile, status: :sent}}

    assert_receive {:telemetry, [:fermix, :channel, :push], %{count: 1, duration_us: failed_us},
                    %{channel: :mobile, status: :failed}}

    assert sent_us >= 0
    assert failed_us >= 0
  end

  test "malformed dispatcher results expose neither APNs tokens nor response payloads" do
    {_gateway_public, gateway_private} = keypair(26)
    {device_public, _device_private} = keypair(27)
    token = "APNS-PLANTED-TOKEN-DO-NOT-LOG"
    payload_marker = "PLANTED-PUSH-PAYLOAD-DO-NOT-LOG"
    registered = device("device-a", device_public, :binary.copy(<<28>>, 32), token)

    extra = %Notification{
      device_token: token,
      payload: %{"private" => payload_marker},
      response: :success
    }

    count_mismatch =
      notify_with_dispatcher(registered, gateway_private, fn [sent], _config ->
        {:ok, [%{sent | response: :success}, extra]}
      end)

    invalid_result =
      notify_with_dispatcher(registered, gateway_private, fn _notifications, _config -> extra end)

    dispatcher_error =
      notify_with_dispatcher(registered, gateway_private, fn _notifications, _config ->
        {:error, {:apns_failure, extra}}
      end)

    invalid_response =
      notify_with_dispatcher(registered, gateway_private, fn [sent], _config ->
        {:ok, [%{sent | response: extra}]}
      end)

    results = [count_mismatch, invalid_result, dispatcher_error, invalid_response]

    log =
      capture_log(fn ->
        Enum.each(results, &Logger.error("mobile push failed: #{inspect(&1)}"))
      end)

    assert :nomatch == :binary.match(log, token)
    assert :nomatch == :binary.match(log, payload_marker)

    assert count_mismatch ==
             {:error, {:invalid_dispatch_response, :count_mismatch, 2, 1}}

    assert invalid_result == {:error, {:invalid_dispatch_result, :unexpected_shape}}
    assert dispatcher_error == {:error, {:push_dispatch_failed, :apns_failure}}

    assert invalid_response ==
             {:error, {:push_failed, [%{device_id: "device-a", reason: :invalid_response}]}}
  end

  test "caps the registered-device dispatch loop instead of silently dropping devices" do
    {_gateway_public, gateway_private} = keypair(21)
    {device_public, _} = keypair(22)

    devices =
      for index <- 1..(Push.max_devices() + 1) do
        device("device-#{index}", device_public, :binary.copy(<<index>>, 32), "token-#{index}")
      end

    assert {:error, {:push_undecided, {:too_many_registered_devices, count, max}}} =
             Push.notify("main", 1, "preview",
               config: valid_config(),
               acked_devices: fn _ -> {:ok, []} end,
               read_frontier: fn _ -> {:ok, 0} end,
               list_devices: fn -> {:ok, devices} end,
               load_identity: fn -> {:ok, %{gateway_private_key: gateway_private}} end,
               dispatcher: fn _, _ -> flunk("over-cap device set dispatched") end
             )

    assert count == Push.max_devices() + 1
    assert max == Push.max_devices()
  end

  test "derivation and notification validation fail loudly at the public boundary" do
    {_gateway_public, gateway_private} = keypair(23)
    {device_public, _device_private} = keypair(24)
    device = device("device-a", device_public, :binary.copy(<<25>>, 32), "token")

    assert {:error, {:invalid_push_field, :gateway_private_key, 32}} =
             Push.derive_key(<<1>>, device_public, device.apns_key_salt)

    assert {:error, {:invalid_push_field, :topic, nil}} =
             Push.build_notification(device, gateway_private, "main", "preview", nil)

    marker = "PRIVATE-PREVIEW-MUST-NOT-BE-LOGGED"
    oversized = marker <> :binary.copy(<<"x">>, 1_048_577)
    oversized_result = Push.notify("main", 1, oversized, config: [enabled: false])
    wrong_type_result = Push.notify("main", 1, %{private: marker}, config: [enabled: false])

    log =
      capture_log(fn ->
        Logger.error("mobile push failed: #{inspect(oversized_result)}")
        Logger.error("mobile push failed: #{inspect(wrong_type_result)}")
      end)

    assert :nomatch == :binary.match(log, marker)

    assert oversized_result ==
             {:error, {:invalid_preview_text, :too_large, byte_size(oversized), 1_048_576}}

    assert wrong_type_result == {:error, {:invalid_preview_text, :not_binary}}
  end

  test "a raising dependency is reported with its exception type and stacktrace" do
    {result, log} =
      with_log(fn ->
        Push.notify("main", 1, "preview",
          config: valid_config(),
          acked_devices: fn _ -> {:ok, []} end,
          read_frontier: fn _ -> {:ok, 0} end,
          list_devices: fn -> raise KeyError, key: :registered_devices, term: %{} end,
          load_identity: fn -> flunk("a raising dependency continued the delivery") end,
          dispatcher: fn _, _ -> flunk("a raising dependency dispatched") end
        )
      end)

    assert {:error,
            {:push_undecided, {:push_dependency_exception, :list_devices, KeyError, message}}} =
             result

    assert message =~ ":registered_devices"

    assert log =~ "mobile push dependency :list_devices raised"
    assert log =~ "KeyError"
    assert log =~ "push_test.exs"
  end

  # An Android phone is pushed through Fermix's push relay: one that
  # registered only a token (an older app's push_register) holds no
  # subscription, and is refused by name with a typed reason, never sent
  # through APNs.
  describe "Android phones" do
    setup do
      {_gateway_public, gateway_private} = keypair(40)
      {android_public, _android_private} = keypair(41)
      {iphone_public, _iphone_private} = keypair(42)
      salt = :binary.copy(<<43>>, 32)

      android = %{device("pixel", android_public, salt, "android-token") | platform: "android"}
      iphone = %{device("iphone", iphone_public, salt, "apns-token") | platform: "ios"}

      %{gateway_private: gateway_private, android: android, iphone: iphone}
    end

    test "an Android phone is refused by name and type while the iPhones are pushed", ctx do
      test_pid = self()

      apns = fn notifications, _config ->
        send(test_pid, {:apns, Enum.map(notifications, & &1.device_token)})
        {:ok, Enum.map(notifications, &%{&1 | response: :success})}
      end

      legacy = %{ctx.iphone | device_id: "old-iphone", push_token: "apns-legacy", platform: nil}

      {result, log} =
        with_log(fn ->
          notify_phones(ctx, [ctx.android, ctx.iphone, legacy], dispatcher: apns)
        end)

      assert {:ok, %{status: :sent, sent: 2}} = result
      assert_receive {:apns, ["apns-token", "apns-legacy"]}

      assert log =~ "[warning]"

      assert log =~
               "mobile push refused pixel {:no_push_subscription, :android}: " <>
                 "an Android phone is pushed through Fermix's push relay, and this one " <>
                 "holds no subscription; nothing was sent"

      refute log =~ "android-token"
    end

    test "with only Android phones registered nothing is sent, each refused", ctx do
      second = %{ctx.android | device_id: "pixel-2", push_token: "android-token-2"}

      {result, log} =
        with_log(fn ->
          notify_phones(ctx, [ctx.android, second],
            load_identity: fn -> flunk("nothing to send loaded the identity") end,
            dispatcher: fn _, _ -> flunk("an Android phone was sent to APNs") end
          )
        end)

      assert {:ok, %{status: :unconfigured_platform, sent: 0}} = result
      assert log =~ "mobile push refused pixel {:no_push_subscription, :android}"
      assert log =~ "mobile push refused pixel-2 {:no_push_subscription, :android}"
    end

    test "an approval reaches only the iPhones", ctx do
      test_pid = self()

      apns = fn notifications, _config ->
        send(test_pid, {:apns, Enum.map(notifications, & &1.device_token)})
        {:ok, Enum.map(notifications, &%{&1 | response: :success})}
      end

      {result, log} =
        with_log(fn ->
          Push.notify_approval("main", "apr-1",
            config: valid_config(),
            acked_devices: fn "main" -> {:ok, []} end,
            list_devices: fn -> {:ok, [ctx.android, ctx.iphone]} end,
            load_identity: fn -> {:ok, %{gateway_private_key: ctx.gateway_private}} end,
            dispatcher: apns
          )
        end)

      assert {:ok, %{status: :sent, sent: 1}} = result
      assert_receive {:apns, ["apns-token"]}
      assert log =~ "mobile push refused pixel {:no_push_subscription, :android}"
    end
  end

  # M99: a phone holding a subscription is pushed through Fermix's push relay,
  # each phone that is not connected at that moment is pushed on its own, and
  # APNs being off switches off the APNs route alone.
  describe "push through the relay" do
    setup do
      {_gateway_public, gateway_private} = keypair(50)
      {phone_public, _phone_private} = keypair(51)
      salt = :binary.copy(<<52>>, 32)

      iphone = %{device("iphone", phone_public, salt, "apns-iphone") | platform: "ios"}

      %{
        gateway_private: gateway_private,
        iphone: iphone,
        iphone_2: %{iphone | device_id: "iphone-2", push_token: "apns-iphone-2"},
        pixel: subscribed("pixel", phone_public, salt),
        pixel_2: subscribed("pixel-2", phone_public, salt),
        pixel_3: subscribed("pixel-3", phone_public, salt)
      }
    end

    # NOTIFY_ON_ACKNOWLEDGEMENT §3.1 and tests 5, 6 and 9: a phone with no
    # connection is pushed at once, one whose connection acknowledged the row
    # is skipped, and one whose connection has not is held and pushed after
    # the one wait, on both routes.
    test "a phone with no connection is pushed at once, a held one after the wait", ctx do
      phones = [ctx.iphone, ctx.iphone_2, ctx.pixel, ctx.pixel_2]

      assert {:ok, %{status: :sent, sent: 3}} =
               relay_notify(ctx, phones,
                 acked_devices: fn "main" -> {:ok, [{"iphone", 52}, {"pixel", 51}]} end
               )

      assert [
               {:apns, ["apns-iphone-2"]},
               {:relay, %{address: "fcm-pixel-2"}, _, 86_400, []},
               :waited,
               {:relay, %{address: "fcm-pixel"}, _, 86_400, []}
             ] = mailbox()

      relay_notify(ctx, [ctx.pixel_2], [])
      assert_receive {:relay, subscription, plaintext, 86_400, []}

      assert %{service: "fcm", address: "fcm-pixel-2", p256dh: p256dh, auth: auth} =
               subscription

      assert {p256dh, auth} == {ctx.pixel_2.push_p256dh, ctx.pixel_2.push_auth}

      assert Jason.decode!(plaintext) == %{
               "v" => 1,
               "kind" => "message",
               "profile_id" => "main",
               "server_seq" => 52,
               "approval_id" => nil,
               "preview_text" => "hi"
             }

      refute_received {:relay, _subscription, _plaintext, _ttl, _opts}
      refute_received {:apns, _tokens}
    end

    test "with every phone away nobody is held and the task never waits", ctx do
      assert {:ok, %{status: :sent, sent: 2}} =
               relay_notify(ctx, [ctx.iphone, ctx.pixel],
                 wait: fn _ms -> flunk("a phone with no connection was held") end
               )
    end

    # The one hold ends 5 s after the first decision: what the first step's
    # send to the away phone took is not waited again, and a first step
    # longer than the hold waits no more. The clock moves only in that send.
    test "a held phone is decided again 5 s after the first decision", ctx do
      test_pid = self()

      for {send_took, left} <- [{1_250, 3_750}, {7_000, 0}] do
        {:ok, clock} = Agent.start_link(fn -> 1_000 end)

        assert {:ok, %{status: :sent, sent: 2}} =
                 relay_notify(ctx, [ctx.pixel, ctx.pixel_2],
                   acked_devices: fn _ -> {:ok, [{"pixel", 0}]} end,
                   now_ms: fn -> Agent.get(clock, & &1) end,
                   relay_send: fn subscription, _plaintext, _ttl_s, _opts ->
                     Agent.update(clock, &(&1 + send_took))
                     send(test_pid, {:pushed, subscription.address})
                     :ok
                   end,
                   wait: fn ms ->
                     send(test_pid, {:waited_ms, ms})
                     :ok
                   end
                 )

        assert_received {:pushed, "fcm-pixel-2"}
        assert_received {:waited_ms, ^left}
        assert_received {:pushed, "fcm-pixel"}
        refute_received {:waited_ms, _ms}
      end
    end

    test "a held phone whose connection acknowledged the row in the wait is skipped", ctx do
      assert {:ok, %{status: :suppressed, reason: :acked, sent: 0}} =
               relay_notify(ctx, [ctx.pixel],
                 acked_devices: answers([{:ok, [{"pixel", 51}]}, {:ok, [{"pixel", 52}]}]),
                 relay_send: fn _, _, _, _ -> flunk("an acknowledged row was pushed") end
               )

      assert [:waited] = mailbox()
    end

    # Test 14: an acknowledgement goes with its connection, and a new
    # connection counts only with its own.
    test "a connection that ends or is replaced in the wait does not stop the push", ctx do
      for second <- [[], [{"pixel", 0}]] do
        assert {:ok, %{status: :sent, sent: 1}} =
                 relay_notify(ctx, [ctx.pixel],
                   acked_devices: answers([{:ok, [{"pixel", 51}]}, {:ok, second}])
                 )

        assert [:waited, {:relay, %{address: "fcm-pixel"}, _, 86_400, []}] = mailbox()
      end
    end

    # Test 9 (scenario 8): one phone held that acknowledges in the wait, one
    # away: only the second is pushed, once.
    test "a held phone that acknowledges in the wait is skipped, and the away one pushed once",
         ctx do
      assert {:ok, %{status: :sent, sent: 1}} =
               relay_notify(ctx, [ctx.pixel, ctx.pixel_2],
                 acked_devices: answers([{:ok, [{"pixel", 51}]}, {:ok, [{"pixel", 52}]}])
               )

      assert [{:relay, %{address: "fcm-pixel-2"}, _, 86_400, []}, :waited] = mailbox()
    end

    test "a row read in the wait is pushed to no held phone", ctx do
      assert {:ok, %{status: :sent, sent: 1}} =
               relay_notify(ctx, [ctx.pixel, ctx.pixel_2],
                 acked_devices: fn _ -> {:ok, [{"pixel", 0}]} end,
                 read_frontier: answers([{:ok, 51}, {:ok, 52}])
               )

      assert [{:relay, %{address: "fcm-pixel-2"}, _, 86_400, []}, :waited] = mailbox()
    end

    test "a phone pushed at once is not pushed again, though it connected in the wait", ctx do
      assert {:ok, %{status: :sent, sent: 2}} =
               relay_notify(ctx, [ctx.pixel, ctx.pixel_2],
                 acked_devices:
                   answers([{:ok, [{"pixel", 51}]}, {:ok, [{"pixel", 51}, {"pixel-2", 0}]}])
               )

      assert [
               {:relay, %{address: "fcm-pixel-2"}, _, 86_400, []},
               :waited,
               {:relay, %{address: "fcm-pixel"}, _, 86_400, []}
             ] = mailbox()
    end

    test "a read that fails decides nothing, and the answer says so", ctx do
      assert {:error, {:push_undecided, :registry_down}} =
               relay_notify(ctx, [ctx.pixel],
                 acked_devices: fn _ -> {:error, :registry_down} end,
                 relay_send: fn _, _, _, _ -> flunk("an undecided row was pushed") end
               )

      assert {:error, {:push_undecided, :repo_down}} =
               relay_notify(ctx, [ctx.pixel, ctx.pixel_2],
                 acked_devices: fn _ -> {:ok, [{"pixel", 0}]} end,
                 read_frontier: answers([{:ok, 51}, {:error, :repo_down}])
               )

      assert [{:relay, %{address: "fcm-pixel-2"}, _, 86_400, []}, :waited] = mailbox()
    end

    # A frontier that is no number would read as later than every row in
    # Erlang's term order, and push nobody: it decides nothing instead.
    test "a read frontier that is no number decides nothing, and the answer says so", ctx do
      for {answer, reason} <- [
            {{:ok, nil}, {:invalid_read_frontier, nil}},
            {{:ok, -1}, {:invalid_read_frontier, -1}},
            {:not_a_reply, {:invalid_read_frontier_result, :not_a_reply}}
          ] do
        assert {:error, {:push_undecided, ^reason}} =
                 relay_notify(ctx, [ctx.pixel],
                   read_frontier: fn _ -> answer end,
                   relay_send: fn _, _, _, _ -> flunk("an undecided row was pushed") end
                 )
      end
    end

    # Test 27: one line for each step that decides, and none of it private.
    test "each step's line names the row and counts its phones, never a text or an address",
         ctx do
      previous = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: previous) end)

      log =
        capture_log(fn ->
          Push.notify(
            "main",
            52,
            "a private preview",
            Keyword.merge(relay_opts(ctx, [ctx.iphone, ctx.pixel, ctx.pixel_2]),
              acked_devices: fn _ -> {:ok, [{"pixel", 0}, {"pixel-2", 52}]} end
            )
          )
        end)

      assert log =~
               "mobile push row 52, first step: pushed 1, held 1, acked 1, read 0, answered 0; " <>
                 "sent, sent 1"

      assert log =~
               "mobile push row 52, second step: pushed 1, held 0, acked 0, read 0, answered 0; " <>
                 "sent, sent 1"

      for private <- ["a private preview", "fcm-pixel", "apns-iphone"] do
        refute log =~ private
      end

      # A home that paired no phone says nothing of each reply.
      refute capture_log(fn -> relay_notify(ctx, []) end) =~ "mobile push"
    end

    # NOTIFY_ON_ACKNOWLEDGEMENT §3.2 and tests 21 to 23.
    test "an approval still waiting reaches every held phone after the wait, for what it has left",
         ctx do
      assert {:ok, %{status: :sent, sent: 2}} =
               Push.notify_approval(
                 "main",
                 "apr-1",
                 Keyword.merge(relay_opts(ctx, [ctx.pixel, ctx.pixel_2]),
                   ttl_s: 300,
                   acked_devices: fn _ -> {:ok, [{"pixel", 7}]} end,
                   approval_waiting: fn "main", "apr-1" -> {:ok, {:waiting, 290}} end
                 )
               )

      assert [
               {:relay, %{address: "fcm-pixel-2"}, _, 300, []},
               :waited,
               {:relay, %{address: "fcm-pixel"}, _, 290, []}
             ] = mailbox()
    end

    test "an approval answered or run out in the wait reaches no held phone", ctx do
      for answer <- [{:ok, :ended}, {:ok, {:waiting, 0}}] do
        assert {:ok, %{status: :suppressed, reason: :answered, sent: 0}} =
                 Push.notify_approval(
                   "main",
                   "apr-1",
                   Keyword.merge(relay_opts(ctx, [ctx.pixel]),
                     acked_devices: fn _ -> {:ok, [{"pixel", 7}]} end,
                     approval_waiting: fn _, _ -> answer end
                   )
                 )

        assert [:waited] = mailbox()
      end
    end

    test "a check that fails pushes the held phones for what was left, and says so", ctx do
      approval = fn ttl_s ->
        with_log(fn ->
          Push.notify_approval(
            "main",
            "apr-1",
            Keyword.merge(relay_opts(ctx, [ctx.pixel]),
              ttl_s: ttl_s,
              acked_devices: fn _ -> {:ok, [{"pixel", 0}]} end,
              approval_waiting: fn _, _ -> {:error, :repo_timeout} end
            )
          )
        end)
      end

      assert {{:ok, %{status: :sent, sent: 1}}, log} = approval.(60)
      assert [:waited, {:relay, %{address: "fcm-pixel"}, _, 55, []}] = mailbox()
      assert log =~ "could not tell whether approval apr-1 still waits (:repo_timeout)"

      assert {{:ok, %{status: :suppressed, reason: :answered, sent: 0}}, _log} = approval.(5)
      assert [:waited] = mailbox()
    end

    test "a subscribed phone is pushed with APNs off, and no iPhone is", ctx do
      assert {:ok, %{status: :sent, sent: 1}} =
               relay_notify(ctx, [ctx.iphone, ctx.pixel],
                 config: [enabled: false],
                 load_identity: fn -> flunk("an iPhone was sent with APNs off") end,
                 dispatcher: fn _, _ -> flunk("an iPhone was sent with APNs off") end
               )

      assert_receive {:relay, %{address: "fcm-pixel"}, _plaintext, 86_400, _opts}
      refute_received {:relay, _subscription, _plaintext, _ttl, _opts}
    end

    test "with APNs off and every subscribed phone having acknowledged it, nothing is sent",
         ctx do
      silent = [
        config: [enabled: false],
        acked_devices: fn _ -> {:ok, [{"pixel", 52}]} end,
        wait: fn _ms -> flunk("a phone that acknowledged the row was held") end,
        load_identity: fn -> flunk("an iPhone was sent with APNs off") end,
        relay_send: fn _, _, _, _ -> flunk("a phone that acknowledged the row was pushed") end,
        report_relay: fn _outcome -> flunk("nothing was sent, so nothing was learned") end
      ]

      assert {:ok, %{status: :disabled, sent: 0}} =
               relay_notify(ctx, [ctx.iphone, ctx.pixel], silent)

      assert {:ok, %{status: :suppressed, reason: :answered, sent: 0}} =
               Push.notify_approval(
                 "main",
                 "apr-1",
                 Keyword.merge(silent,
                   list_devices: fn -> {:ok, [ctx.iphone, ctx.pixel]} end,
                   wait: fn _ms -> :ok end,
                   approval_waiting: fn "main", "apr-1" -> {:ok, :ended} end
                 )
               )
    end

    test "each phone takes its own route once", ctx do
      assert {:ok, %{status: :sent, sent: 3}} =
               relay_notify(ctx, [ctx.pixel, ctx.iphone, ctx.pixel_2])

      assert_receive {:apns, ["apns-iphone"]}
      assert_receive {:relay, %{address: first}, _plaintext, 86_400, _opts}
      assert_receive {:relay, %{address: second}, _plaintext, 86_400, _opts}
      assert Enum.sort([first, second]) == ["fcm-pixel", "fcm-pixel-2"]
      refute_received {:relay, _subscription, _plaintext, _ttl, _opts}
      refute_received {:apns, _tokens}
    end

    test "a row already read is pushed to nobody", ctx do
      assert {:ok, %{status: :suppressed, reason: :read, sent: 0}} =
               relay_notify(ctx, [ctx.iphone, ctx.pixel],
                 read_frontier: fn _ -> {:ok, 52} end,
                 dispatcher: fn _, _ -> flunk("a read row reached APNs") end,
                 relay_send: fn _, _, _, _ -> flunk("a read row was pushed") end
               )
    end

    test "an approval carries its id and no content", ctx do
      assert {:ok, %{status: :sent, sent: 1}} =
               Push.notify_approval(
                 "main",
                 "apr-1",
                 Keyword.merge(relay_opts(ctx, [ctx.pixel]),
                   read_frontier: fn _ -> flunk("an approval is no timeline row") end
                 )
               )

      assert_receive {:relay, %{address: "fcm-pixel"}, plaintext, 300, _opts}

      assert Jason.decode!(plaintext) == %{
               "v" => 1,
               "kind" => "approval",
               "profile_id" => "main",
               "server_seq" => nil,
               "approval_id" => "apr-1",
               "preview_text" => nil
             }
    end

    # An alert that an approval waits is noise once the approval expired: it
    # lives as long as the caller says the approval waits, at most a day.
    test "an approval's push lives its own wait, capped at a day; a row's lives a day", ctx do
      approval = fn opts ->
        Push.notify_approval("main", "apr-1", Keyword.merge(relay_opts(ctx, [ctx.pixel]), opts))
      end

      assert {:ok, %{status: :sent, sent: 1}} = approval.(ttl_s: 60)
      assert_receive {:relay, %{address: "fcm-pixel"}, _plaintext, 60, _opts}

      assert {:ok, %{status: :sent, sent: 1}} = approval.(ttl_s: 200_000)
      assert_receive {:relay, %{address: "fcm-pixel"}, _plaintext, 86_400, _opts}

      for invalid <- [0, -5, 1.5, "60"] do
        assert {:error, {:invalid_ttl_s, ^invalid}} =
                 approval.(
                   ttl_s: invalid,
                   acked_devices: fn _ -> flunk("an invalid ttl reached a read") end
                 )
      end

      assert {:ok, %{status: :sent, sent: 1}} = relay_notify(ctx, [ctx.pixel], ttl_s: 60)
      assert_receive {:relay, %{address: "fcm-pixel"}, _plaintext, 86_400, _opts}
      refute_received {:relay, _subscription, _plaintext, _ttl, _opts}
    end

    test "a subscribed phone is pushed while the APNs config is invalid", ctx do
      assert {:ok, %{status: :sent, sent: 1}} =
               relay_notify(ctx, [ctx.pixel],
                 config: Keyword.delete(valid_config(), :topic),
                 load_identity: fn -> flunk("no iPhone needed the identity") end
               )

      assert_receive {:relay, %{address: "fcm-pixel"}, _plaintext, 86_400, _opts}
    end

    test "an invalid APNs config fails the iPhone and still sends the subscribed phone", ctx do
      {result, log} =
        with_log(fn ->
          relay_notify(ctx, [ctx.iphone, ctx.pixel],
            config: Keyword.delete(valid_config(), :topic),
            load_identity: fn -> flunk("an invalid config loaded the identity") end,
            dispatcher: fn _, _ -> flunk("an invalid config dispatched") end
          )
        end)

      assert {:error,
              {:push_failed,
               [%{device_id: "iphone", reason: {:invalid_push_config, :topic, :missing}}]}} =
               result

      assert_receive {:relay, %{address: "fcm-pixel"}, _plaintext, 86_400, _opts}
      assert [_once] = Regex.scan(~r/mobile push could not use its APNs config/, log)
    end

    test "an invalid APNs config with no registered phone is no push's business", ctx do
      assert {:ok, %{status: :no_registered_devices, sent: 0}} =
               relay_notify(ctx, [], config: Keyword.delete(valid_config(), :topic))

      assert {:ok, %{status: :suppressed, reason: :acked, sent: 0}} =
               relay_notify(ctx, [ctx.iphone],
                 config: Keyword.delete(valid_config(), :topic),
                 acked_devices: fn _ -> {:ok, [{"iphone", 52}]} end
               )
    end

    # M99 §6: only an address the relay says is gone is dropped; a bug the
    # relay names, an answer that is not the relay's and a relay that cannot
    # be reached all leave the registration as it is.
    test "a subscription whose address is gone is dropped, and nothing else is", ctx do
      answers = %{
        "fcm-pixel" => {:error, :gone},
        "fcm-pixel-2" => {:error, {:rejected, :address}},
        "fcm-pixel-3" => {:error, {:unavailable, {:relay, :busy}}},
        "fcm-pixel-4" => {:error, {:refused, 403}}
      }

      pixel_4 = %{ctx.pixel_3 | device_id: "pixel-4", push_token: "fcm-pixel-4"}
      test_pid = self()

      {result, log} =
        with_log(fn ->
          relay_notify(ctx, [ctx.pixel, ctx.pixel_2, ctx.pixel_3, pixel_4],
            relay_send: fn subscription, _plaintext, _ttl, _opts ->
              Map.fetch!(answers, subscription.address)
            end,
            update_device: fn device_id, attrs ->
              send(test_pid, {:update_device, device_id, attrs})
              {:ok, ctx.pixel}
            end
          )
        end)

      assert {:error,
              {:push_failed,
               [
                 %{device_id: "pixel", reason: :gone},
                 %{device_id: "pixel-2", reason: {:rejected, :address}},
                 %{device_id: "pixel-3", reason: {:unavailable, {:relay, :busy}}},
                 %{device_id: "pixel-4", reason: {:refused, 403}}
               ]}} = result

      cleared = %{push_token: nil, push_service: nil, push_p256dh: nil, push_auth: nil}
      assert_receive {:update_device, "pixel", ^cleared}
      refute_received {:update_device, _device_id, _attrs}

      assert log =~
               "mobile push dropped pixel's subscription: the relay says Google no longer " <>
                 "knows its address"

      refute log =~ "dropped pixel-"
      refute log =~ "fcm-pixel"
    end

    # M99 §6: the channel holds whether the relay could be reached; a leg
    # tells it what it learned, once, after every phone settled.
    test "a leg tells the channel the relay was reached, or could not be", ctx do
      phones = [ctx.pixel, ctx.pixel_2]

      for {answers, told} <- [
            {%{"fcm-pixel" => {:error, {:unavailable, {:relay, :busy}}}, "fcm-pixel-2" => :ok},
             :reached},
            {%{
               "fcm-pixel" => {:error, {:unavailable, {:http, 503}}},
               "fcm-pixel-2" => {:error, {:unavailable, {:transport, :timeout}}}
             }, {:unreachable, :gateway}},
            {%{
               "fcm-pixel" => {:error, {:refused, 400}},
               "fcm-pixel-2" => {:error, {:unavailable, {:transport, :nxdomain}}}
             }, {:unreachable, :nxdomain}},
            {%{
               "fcm-pixel" => {:error, {:unavailable, {:relay, :permission}}},
               "fcm-pixel-2" => {:error, {:rejected, :ttl}}
             }, {:unreachable, :permission}}
          ] do
        capture_log(fn ->
          relay_notify(ctx, phones,
            relay_send: fn subscription, _plaintext, _ttl, _opts ->
              Map.fetch!(answers, subscription.address)
            end
          )
        end)

        assert_receive {:relay_outcome, ^told}
        refute_received {:relay_outcome, _again}
      end
    end

    test "a leg in which the relay answered for every phone and accepted none tells nothing",
         ctx do
      capture_log(fn ->
        relay_notify(ctx, [ctx.pixel, ctx.pixel_2],
          relay_send: fn
            %{address: "fcm-pixel"}, _plaintext, _ttl, _opts -> {:error, :gone}
            _subscription, _plaintext, _ttl, _opts -> {:error, {:rejected, :malformed}}
          end,
          update_device: fn _id, _attrs -> {:ok, ctx.pixel} end
        )
      end)

      refute_received {:relay_outcome, _outcome}
    end

    test "one push telemetry event per phone, the APNs leg's own event", ctx do
      TelemetryCapture.attach([[:fermix, :channel, :push]], :emitter)

      assert {:error, {:push_failed, [%{device_id: "pixel-2", reason: :gone}]}} =
               relay_notify(ctx, [ctx.iphone, ctx.pixel, ctx.pixel_2],
                 relay_send: fn subscription, _plaintext, _ttl, _opts ->
                   if subscription.address == "fcm-pixel-2", do: {:error, :gone}, else: :ok
                 end,
                 update_device: fn _id, _attrs -> {:ok, ctx.pixel_2} end
               )

      for status <- [:sent, :sent, :failed] do
        assert_receive {:telemetry, [:fermix, :channel, :push], %{count: 1, duration_us: us},
                        %{channel: :mobile, status: ^status}}

        assert us >= 0
      end

      refute_received {:telemetry, _event, _measurements, _metadata}
    end

    test "a send that does not finish in time is killed and counted against its phone", ctx do
      TelemetryCapture.attach([[:fermix, :channel, :push]], :emitter)

      {result, log} =
        with_log(fn ->
          relay_notify(ctx, [ctx.iphone, ctx.pixel],
            relay_timeout_ms: 1,
            relay_send: fn _, _, _, _ ->
              receive do
                :never_sent -> :ok
              end
            end
          )
        end)

      assert {:error, {:push_failed, [%{device_id: "pixel", reason: :timeout}]}} = result
      assert_receive {:apns, ["apns-iphone"]}
      assert log =~ "mobile push to pixel did not finish"

      assert_receive {:telemetry, [:fermix, :channel, :push], _measurements, %{status: :sent}}
      assert_receive {:telemetry, [:fermix, :channel, :push], _measurements, %{status: :failed}}
    end

    test "a sender that raises is a typed failure, never a report that quotes the address",
         ctx do
      {result, log} =
        with_log(fn ->
          relay_notify(ctx, [ctx.pixel],
            relay_send: fn _, _, _, _ -> raise ArgumentError, "boom" end
          )
        end)

      assert {:error, {:push_failed, [%{device_id: "pixel", reason: :push_dependency_exception}]}} =
               result

      assert log =~ "mobile push dependency :relay_send raised"
      refute log =~ "fcm-pixel"
    end
  end

  defp relay_notify(ctx, devices, opts \\ []) do
    Push.notify("main", 52, "hi", Keyword.merge(relay_opts(ctx, devices), opts))
  end

  # Every seam a push reaches, the relay's sender a stub that reports to the
  # test: no network, no waiting.
  defp relay_opts(ctx, devices) do
    test_pid = self()

    [
      config: valid_config(),
      acked_devices: fn _ -> {:ok, []} end,
      read_frontier: fn _ -> {:ok, 51} end,
      list_devices: fn -> {:ok, devices} end,
      wait: fn _ms ->
        send(test_pid, :waited)
        :ok
      end,
      load_identity: fn -> {:ok, %{gateway_private_key: ctx.gateway_private}} end,
      dispatcher: fn notifications, _config ->
        send(test_pid, {:apns, Enum.map(notifications, & &1.device_token)})
        {:ok, Enum.map(notifications, &%{&1 | response: :success})}
      end,
      relay_send: fn subscription, plaintext, ttl_s, opts ->
        send(test_pid, {:relay, subscription, plaintext, ttl_s, opts})
        :ok
      end,
      report_relay: fn outcome ->
        send(test_pid, {:relay_outcome, outcome})
        :ok
      end,
      update_device: fn _id, _attrs -> flunk("a registration was cleared") end
    ]
  end

  # The pushes and the waits the test has been told of, in order.
  defp mailbox(received \\ []) do
    receive do
      :waited -> mailbox([:waited | received])
      {:apns, _tokens} = apns -> mailbox([apns | received])
      {:relay, _subscription, _plaintext, _ttl, _opts} = relay -> mailbox([relay | received])
    after
      0 -> Enum.reverse(received)
    end
  end

  # A read that answers each of `answers` in turn, one per step.
  defp answers(answers) do
    {:ok, agent} = Agent.start_link(fn -> answers end)

    fn _profile ->
      Agent.get_and_update(agent, fn [answer | rest] -> {answer, rest} end)
    end
  end

  defp subscribed(id, noise_pk, salt) do
    {p256dh, _private} = :crypto.generate_key(:ecdh, :prime256v1)

    %{
      device(id, noise_pk, salt, "fcm-#{id}")
      | platform: "android",
        push_service: "fcm",
        push_p256dh: p256dh,
        push_auth: :crypto.strong_rand_bytes(16)
    }
  end

  defp notify_phones(ctx, devices, opts) do
    Push.notify(
      "main",
      52,
      "hi",
      Keyword.merge(
        [
          config: valid_config(),
          acked_devices: fn _ -> {:ok, []} end,
          read_frontier: fn _ -> {:ok, 51} end,
          list_devices: fn -> {:ok, devices} end,
          load_identity: fn -> {:ok, %{gateway_private_key: ctx.gateway_private}} end
        ],
        opts
      )
    )
  end

  defp notify_with_dispatcher(device, gateway_private, dispatcher) do
    Push.notify("main", 52, "private preview",
      config: valid_config(),
      acked_devices: fn _ -> {:ok, []} end,
      read_frontier: fn _ -> {:ok, 51} end,
      list_devices: fn -> {:ok, [device]} end,
      load_identity: fn -> {:ok, %{gateway_private_key: gateway_private}} end,
      dispatcher: dispatcher,
      nonce_fun: fn 12 -> @nonce end
    )
  end

  defp valid_config do
    [
      enabled: true,
      team_id: "ABCDE12345",
      key_id: "XYZ987",
      key: X509.PrivateKey.new_ec(:secp256r1) |> X509.PrivateKey.to_pem(),
      topic: "io.tezra.fermix",
      environment: "development",
      timeout_ms: 500
    ]
  end

  defp device(id, noise_pk, salt, token) do
    %Device{
      device_id: id,
      name: id,
      model: "iPhone",
      noise_pk: noise_pk,
      push_token: token,
      created_at: ~U[2026-08-12 00:00:00Z],
      last_seen: nil,
      apns_key_salt: salt
    }
  end

  defp keypair(byte) do
    private = :binary.copy(<<byte>>, 32)
    {public, ^private} = :crypto.generate_key(:ecdh, :x25519, private)
    {public, private}
  end

  defp device_public(private) do
    {public, ^private} = :crypto.generate_key(:ecdh, :x25519, private)
    public
  end

  defp hex(value), do: Base.decode16!(value, case: :lower)

  defp decrypt_preview(key, nonce_b64, ciphertext_b64) do
    key |> decrypt_raw(nonce_b64, ciphertext_b64) |> Jason.decode!()
  end

  defp decrypt_raw(key, nonce_b64, ciphertext_b64) do
    nonce = Base.decode64!(nonce_b64)
    ciphertext_and_tag = Base.decode64!(ciphertext_b64)
    encrypted_size = byte_size(ciphertext_and_tag) - 16
    <<encrypted::binary-size(encrypted_size), tag::binary-size(16)>> = ciphertext_and_tag

    :crypto.crypto_one_time_aead(
      :chacha20_poly1305,
      key,
      nonce,
      encrypted,
      <<>>,
      tag,
      false
    )
  end
end
