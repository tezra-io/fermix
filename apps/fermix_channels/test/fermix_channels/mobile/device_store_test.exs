defmodule FermixChannels.Mobile.DeviceStoreTest do
  use ExUnit.Case, async: true

  alias FermixChannels.Mobile.DeviceStore
  alias FermixChannels.Mobile.DeviceStore.Device
  alias FermixChannels.Test.AppAttest

  setup do
    root = Path.join(System.tmp_dir!(), "fermix-mobile-devices-#{unique_id()}")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(root) end)
    %{root: root}
  end

  test "add persists an array-of-tables record and reads it back", %{root: root} do
    attrs = device_attrs()

    assert {:ok, %Device{} = added} = DeviceStore.add(attrs, root: root)
    assert {:ok, ^added} = DeviceStore.fetch(attrs.device_id, root: root)
    assert {:ok, [^added]} = DeviceStore.list(root: root)

    path = Path.join(root, "mobile/devices.toml")
    assert File.read!(path) =~ "[[devices]]"
    assert mode(Path.dirname(path)) == 0o700
    assert mode(path) == 0o600
    assert Path.wildcard(path <> ".tmp.*") == []
  end

  test "duplicate device id and Noise identity are rejected", %{root: root} do
    attrs = device_attrs()
    assert {:ok, _device} = DeviceStore.add(attrs, root: root)

    assert {:error, {:duplicate_device_id, attrs.device_id}} ==
             DeviceStore.add(%{attrs | noise_pk: :crypto.strong_rand_bytes(32)}, root: root)

    other = %{device_attrs() | noise_pk: attrs.noise_pk}

    assert {:error, {:duplicate_noise_identity, encoded}} =
             DeviceStore.add(other, root: root)

    assert encoded == Base.encode64(attrs.noise_pk)
    assert {:ok, [_only]} = DeviceStore.list(root: root)
  end

  test "update validates and atomically replaces mutable fields", %{root: root} do
    attrs = device_attrs()
    assert {:ok, original} = DeviceStore.add(attrs, root: root)
    seen_at = ~U[2026-08-12 18:30:00Z]

    assert {:ok, updated} =
             DeviceStore.update(
               original.device_id,
               %{name: "Sujeeth's iPhone", push_token: "0123abcd", last_seen: seen_at},
               root: root
             )

    assert updated.name == "Sujeeth's iPhone"
    assert updated.push_token == "0123abcd"
    assert updated.last_seen == seen_at
    assert updated.created_at == original.created_at
    assert {:ok, ^updated} = DeviceStore.fetch(original.device_id, root: root)
  end

  # A push token is bounded as every short text field is, as engine 0.16.0
  # kept it: an APNs token is 64 hex digits, well inside the bound.
  test "a push token up to 255 bytes is stored, and a longer or cleared one handled",
       %{root: root} do
    assert {:ok, original} = DeviceStore.add(device_attrs(), root: root)
    token = String.duplicate("f", 255)

    assert {:ok, %{push_token: ^token}} =
             DeviceStore.update(original.device_id, %{push_token: token}, root: root)

    assert {:error, {:invalid_device, :push_token, :invalid_text}} =
             DeviceStore.update(original.device_id, %{push_token: token <> "f"}, root: root)

    assert {:ok, %{push_token: nil}} =
             DeviceStore.update(original.device_id, %{push_token: nil}, root: root)

    assert {:ok, %{push_token: nil}} = DeviceStore.fetch(original.device_id, root: root)
  end

  # M99 §14: a phone's one registration is an APNs token, or a subscription
  # through the push relay whose address at Google sits in `push_token` beside
  # its service, its public key and its secret. The three are all set or all
  # nil.
  describe "a push subscription" do
    test "is stored as base64url, read back, and cleared whole", %{root: root} do
      assert {:ok, phone} = DeviceStore.add(device_attrs(), root: root)

      assert {:ok, subscribed} =
               DeviceStore.update(phone.device_id, subscription(), root: root)

      assert %Device{push_service: "fcm", push_token: "cQ4vT8pLmX2b_R7wZ-k1Ns"} = subscribed
      assert subscribed.push_p256dh == subscription().push_p256dh
      assert subscribed.push_auth == subscription().push_auth
      assert {:ok, ^subscribed} = DeviceStore.fetch(phone.device_id, root: root)

      toml = File.read!(Path.join(root, "mobile/devices.toml"))
      assert toml =~ ~s(push_service = "fcm")

      assert toml =~
               ~s(push_p256dh = "#{Base.url_encode64(subscribed.push_p256dh, padding: false)}")

      assert toml =~ ~s(push_auth = "#{Base.url_encode64(subscribed.push_auth, padding: false)}")

      cleared = %{push_token: nil, push_service: nil, push_p256dh: nil, push_auth: nil}

      assert {:ok, %Device{push_token: nil, push_service: nil, push_p256dh: nil, push_auth: nil}} =
               DeviceStore.update(phone.device_id, cleared, root: root)

      toml = File.read!(Path.join(root, "mobile/devices.toml"))
      refute toml =~ "push_service"
      refute toml =~ "push_p256dh"
      refute toml =~ "push_auth"
    end

    test "an address up to the relay's bound is kept, and one beyond it refused",
         %{root: root} do
      long = String.duplicate("a", 256)

      assert {:ok, phone} =
               DeviceStore.add(Map.merge(device_attrs(), %{subscription() | push_token: long}),
                 root: root
               )

      assert {:ok, %Device{push_token: ^long}} = DeviceStore.fetch(phone.device_id, root: root)

      assert {:error, {:invalid_device, :push_token, :invalid_subscription}} =
               DeviceStore.add(
                 Map.merge(device_attrs(), %{subscription() | push_token: long <> "a"}),
                 root: root
               )
    end

    test "a row written before the subscription fields reads with them nil", %{root: root} do
      path = write_rows(root, ~s(push_token = "0123abcd"\n))

      assert {:ok, [%Device{push_token: "0123abcd"} = legacy]} = DeviceStore.list(root: root)
      assert {legacy.push_service, legacy.push_p256dh, legacy.push_auth} == {nil, nil, nil}

      assert {:ok, _seen} =
               DeviceStore.update(legacy.device_id, %{last_seen: ~U[2026-10-11 08:00:00Z]},
                 root: root
               )

      refute File.read!(path) =~ "push_service"
    end

    test "a subscription on disk is read back, and a broken one fails loudly", %{root: root} do
      p256dh = Base.url_encode64(subscription().push_p256dh, padding: false)
      auth = Base.url_encode64(subscription().push_auth, padding: false)

      write_rows(root, """
      push_auth = "#{auth}"
      push_p256dh = "#{p256dh}"
      push_service = "fcm"
      push_token = "fcm-token"
      """)

      assert {:ok, [%Device{push_service: "fcm", push_token: "fcm-token"} = row]} =
               DeviceStore.list(root: root)

      assert row.push_p256dh == subscription().push_p256dh

      path = write_rows(root, ~s(push_service = "fcm"\npush_token = "fcm-token"\n))

      assert {:error, {:invalid_device_row, ^path, 0, {:invalid_device, :push_p256dh, _reason}}} =
               DeviceStore.list(root: root)

      path = write_rows(root, ~s(push_auth = "not base64url!"\n))

      assert {:error, {:invalid_device_row, ^path, 0, {:invalid_device, :push_auth, _reason}}} =
               DeviceStore.list(root: root)
    end

    test "every shape but all three or none is refused", %{root: root} do
      good = subscription()

      refused = [
        {%{good | push_service: nil}, :push_service, :incomplete_subscription},
        {%{good | push_p256dh: nil}, :push_p256dh, :incomplete_subscription},
        {%{good | push_auth: nil}, :push_auth, :incomplete_subscription},
        {%{good | push_token: nil}, :push_token, :invalid_subscription},
        {%{good | push_token: ""}, :push_token, :invalid_subscription},
        {%{good | push_token: "has a space"}, :push_token, :invalid_subscription},
        # A registration token's colon: the relay takes an installation id.
        {%{good | push_token: "dK3vQ8pLmX2:APA91bH7xZ"}, :push_token, :invalid_subscription},
        {%{good | push_service: "apns"}, :push_service, :invalid_subscription},
        {%{good | push_p256dh: :binary.copy(<<4>>, 64)}, :push_p256dh, :invalid_subscription},
        {%{good | push_p256dh: <<5>> <> :binary.copy(<<1>>, 64)}, :push_p256dh,
         :invalid_subscription},
        {%{good | push_auth: :binary.copy(<<1>>, 15)}, :push_auth, :invalid_subscription},
        {%{good | push_auth: :secret}, :push_auth, :invalid_subscription}
      ]

      for {fields, field, reason} <- refused do
        assert {:error, {:invalid_device, ^field, ^reason}} =
                 DeviceStore.add(Map.merge(device_attrs(), fields), root: root)
      end

      refute File.exists?(Path.join(root, "mobile"))
    end

    test "an update writes a registration whole", %{root: root} do
      assert {:ok, phone} = DeviceStore.add(device_attrs(), root: root)
      assert {:ok, _subscribed} = DeviceStore.update(phone.device_id, subscription(), root: root)

      for partial <- [
            %{push_token: "0123abcd"},
            %{push_token: nil},
            %{push_service: nil, push_p256dh: nil, push_auth: nil},
            Map.delete(subscription(), :push_auth)
          ] do
        assert {:error, {:invalid_device_update, :partial_push_registration}} =
                 DeviceStore.update(phone.device_id, partial, root: root)
      end

      assert {:ok, %Device{push_service: "fcm"}} = DeviceStore.fetch(phone.device_id, root: root)

      apns = %{push_token: "0123abcd", push_service: nil, push_p256dh: nil, push_auth: nil}

      assert {:ok, %Device{push_token: "0123abcd", push_service: nil}} =
               DeviceStore.update(phone.device_id, apns, root: root)

      assert {:ok, %Device{push_token: "cQ4vT8pLmX2b_R7wZ-k1Ns"}} =
               DeviceStore.update(phone.device_id, subscription(), root: root)
    end

    test "a desktop never holds one", %{root: root} do
      for {field, value} <- Map.delete(subscription(), :push_token) do
        assert {:error, {:invalid_device, ^field, :desktop_field}} =
                 DeviceStore.add(Map.put(desktop_attrs(), field, value), root: root)
      end

      desktop = desktop_attrs()
      assert {:ok, _desktop} = DeviceStore.add(desktop, root: root)

      assert {:error, {:invalid_device, :push_token, :desktop_field}} =
               DeviceStore.update(desktop.device_id, subscription(), root: root)
    end
  end

  test "the Code notice negotiation survives disconnects, resets on downgrade and is phone-only",
       %{root: root} do
    assert {:ok, phone} = DeviceStore.add(device_attrs(), root: root)
    assert {:ok, _} = DeviceStore.update(phone.device_id, %{code_notices: 1}, root: root)
    assert {:ok, %{code_notices: 1}} = DeviceStore.fetch(phone.device_id, root: root)
    assert {:error, _} = DeviceStore.update(phone.device_id, %{code_notices: 2}, root: root)
    assert {:ok, _} = DeviceStore.update(phone.device_id, %{code_notices: nil}, root: root)
    assert {:ok, %{code_notices: nil}} = DeviceStore.fetch(phone.device_id, root: root)

    bad =
      device_attrs()
      |> Map.drop([:apns_key_salt])
      |> Map.merge(%{kind: :desktop, code_notices: 1})

    assert {:error, _} = DeviceStore.add(bad, root: root)
  end

  test "a device's acknowledged relay list revision is stored, and a malformed one refused",
       %{root: root} do
    assert {:ok, device} = DeviceStore.add(device_attrs(), root: root)
    assert device.relay_list_rev == nil

    assert {:ok, %{relay_list_rev: "0123456789abcdef"}} =
             DeviceStore.update(device.device_id, %{relay_list_rev: "0123456789abcdef"},
               root: root
             )

    assert {:ok, %{relay_list_rev: "0123456789abcdef"}} =
             DeviceStore.fetch(device.device_id, root: root)

    assert {:error, {:invalid_device, :relay_list_rev, :invalid_relay_list_rev}} =
             DeviceStore.update(device.device_id, %{relay_list_rev: "NOT-HEX"}, root: root)
  end

  test "last_seen updates are monotonic and equal timestamps are idempotent", %{root: root} do
    attrs = device_attrs()
    assert {:ok, original} = DeviceStore.add(attrs, root: root)
    first_seen = ~U[2026-08-12 18:30:00Z]

    assert {:ok, seen} =
             DeviceStore.update(original.device_id, %{last_seen: first_seen}, root: root)

    assert {:ok, ^seen} =
             DeviceStore.update(original.device_id, %{last_seen: first_seen}, root: root)

    assert {:ok, ^seen} = DeviceStore.fetch(original.device_id, root: root)
  end

  # last_seen is informational: a wall clock that steps backwards must never
  # refuse the update, because the socket's hello would fail with it (SEC-9).
  test "a last_seen earlier than the stored one keeps the later time and never fails",
       %{root: root} do
    assert {:ok, original} = DeviceStore.add(device_attrs(), root: root)
    later = ~U[2026-08-12 18:30:00Z]
    assert {:ok, _seen} = DeviceStore.update(original.device_id, %{last_seen: later}, root: root)

    for stepped_back <- [~U[2026-08-12 18:29:59Z], ~U[2020-01-01 00:00:00Z], nil] do
      assert {:ok, %Device{last_seen: ^later}} =
               DeviceStore.update(original.device_id, %{last_seen: stepped_back}, root: root)
    end

    assert {:ok, %Device{name: "Renamed", last_seen: ^later}} =
             DeviceStore.update(
               original.device_id,
               %{name: "Renamed", last_seen: ~U[2026-08-12 18:00:00Z]},
               root: root
             )
  end

  # Every hello records last_seen; rewriting the trust store for each one is a
  # needless fsync'd write on every reconnect (STB-15).
  test "a last_seen within five minutes of the stored one does not rewrite the store",
       %{root: root} do
    assert {:ok, original} = DeviceStore.add(device_attrs(), root: root)
    first = ~U[2026-08-12 18:30:00Z]
    assert {:ok, _seen} = DeviceStore.update(original.device_id, %{last_seen: first}, root: root)
    path = DeviceStore.store_path(root)
    %File.Stat{inode: inode} = File.lstat!(path)

    assert {:ok, %Device{last_seen: ^first}} =
             DeviceStore.update(original.device_id, %{last_seen: DateTime.add(first, 299)},
               root: root
             )

    assert File.lstat!(path).inode == inode

    moved_on = DateTime.add(first, 300)

    assert {:ok, %Device{last_seen: ^moved_on}} =
             DeviceStore.update(original.device_id, %{last_seen: moved_on}, root: root)

    refute File.lstat!(path).inode == inode
  end

  # A power loss after an unsynced rename can leave a zero-length file, which
  # used to load as "no paired devices" and silently unpair every phone.
  test "a zero-length store is refused, never read as an empty one", %{root: root} do
    assert {:ok, _device} = DeviceStore.add(device_attrs(), root: root)
    path = DeviceStore.store_path(root)
    File.write!(path, "")

    assert {:error, {:devices_store_empty, ^path}} = DeviceStore.list(root: root)
    assert {:error, {:devices_store_empty, ^path}} = DeviceStore.list(root: root)
  end

  test "an empty device list round-trips as an empty store, not a refusal", %{root: root} do
    attrs = device_attrs()
    assert {:ok, _device} = DeviceStore.add(attrs, root: root)
    assert :ok = DeviceStore.delete(attrs.device_id, root: root)
    assert File.read!(DeviceStore.store_path(root)) != ""
    assert {:ok, []} = DeviceStore.list(root: root)
  end

  test "a read never creates the mobile directory", %{root: root} do
    assert {:ok, []} = DeviceStore.list(root: root)

    assert {:error, {:device_not_found, _id}} =
             DeviceStore.delete("11111111-1111-4111-8111-111111111111", root: root)

    refute File.exists?(Path.join(root, "mobile"))
  end

  describe "the supervised store caches the parsed file" do
    setup %{root: root} do
      name = Module.concat(__MODULE__, "Cached#{unique_id()}")
      start_supervised!({DeviceStore, root: root, name: name})
      %{store: name}
    end

    test "an unchanged file is not read again", %{root: root, store: store} do
      attrs = device_attrs()
      assert {:ok, _added} = DeviceStore.add(store, attrs)
      assert {:ok, _device} = DeviceStore.fetch(store, attrs.device_id)

      # Same size, same inode, same times: only the bytes changed. A cached
      # store answers from memory; a store that re-read would refuse this.
      path = DeviceStore.store_path(root)
      stat = File.lstat!(path, time: :posix)
      File.write!(path, String.duplicate(" ", stat.size))
      File.touch!(path, stat.mtime)
      File.touch!(path, stat.mtime)
      assert %File.Stat{size: size, inode: inode} = File.lstat!(path, time: :posix)
      assert {size, inode} == {stat.size, stat.inode}

      assert {:ok, %Device{}} = DeviceStore.fetch(store, attrs.device_id)
    end

    test "its own delete is seen by the next fetch", %{store: store} do
      attrs = device_attrs()
      assert {:ok, _added} = DeviceStore.add(store, attrs)
      assert {:ok, _device} = DeviceStore.fetch(store, attrs.device_id)
      assert :ok = DeviceStore.delete(store, attrs.device_id)

      assert {:error, {:device_not_found, _id}} = DeviceStore.fetch(store, attrs.device_id)
    end

    # The per-frame revocation check depends on this: an operator who edits or
    # replaces the file by hand must be seen on the very next frame.
    test "a file replaced outside the daemon is re-read", %{root: root, store: store} do
      first = device_attrs()
      second = device_attrs()
      assert {:ok, _added} = DeviceStore.add(store, first)
      assert {:ok, [_one]} = DeviceStore.list(store)

      assert {:ok, _added} = DeviceStore.add(second, root: root)
      assert {:ok, [_one, _two]} = DeviceStore.list(store)

      assert :ok = DeviceStore.delete(first.device_id, root: root)
      assert {:error, {:device_not_found, _id}} = DeviceStore.fetch(store, first.device_id)
    end

    test "a file whose permissions changed is validated again", %{root: root, store: store} do
      assert {:ok, _added} = DeviceStore.add(store, device_attrs())
      assert {:ok, [_one]} = DeviceStore.list(store)
      path = DeviceStore.store_path(root)
      File.chmod!(path, 0o644)

      assert {:error, {:unsafe_permissions, ^path, 0o644, 0o600}} = DeviceStore.list(store)
    end
  end

  describe "add_approved/2" do
    # A phone whose `pair_approved` was lost never sent a hello, so its row is
    # an orphan the duplicate-key guard would otherwise hold forever (STB-13).
    test "replaces an earlier approval of the same phone that never said hello",
         %{root: root} do
      orphan = device_attrs()
      assert {:ok, _orphan} = DeviceStore.add(orphan, root: root)
      again = %{device_attrs() | noise_pk: orphan.noise_pk}

      assert {:ok, %Device{device_id: id}} = DeviceStore.add_approved(again, root: root)
      assert id == again.device_id
      assert {:ok, [%Device{device_id: ^id}]} = DeviceStore.list(root: root)
    end

    test "never replaces a phone that has connected", %{root: root} do
      paired = device_attrs()
      assert {:ok, _paired} = DeviceStore.add(paired, root: root)

      assert {:ok, _seen} =
               DeviceStore.update(paired.device_id, %{last_seen: ~U[2026-08-12 19:00:00Z]},
                 root: root
               )

      again = %{device_attrs() | noise_pk: paired.noise_pk}

      assert {:error, {:duplicate_noise_identity, _key}} =
               DeviceStore.add_approved(again, root: root)

      assert {:ok, [%Device{device_id: id}]} = DeviceStore.list(root: root)
      assert id == paired.device_id
    end

    test "the supervised facade admits a new phone like add/2", %{root: root} do
      name = Module.concat(__MODULE__, "Approved#{unique_id()}")
      start_supervised!({DeviceStore, root: root, name: name})
      attrs = device_attrs()

      assert {:ok, %Device{}} = DeviceStore.add_approved(name, attrs)
      assert {:ok, [_one]} = DeviceStore.list(name)
    end
  end

  # M51 §6.3 / §11.2: an approval stores what the phone's attestation proved.
  test "an approved phone's attestation facts persist and read back", %{root: root} do
    attrs = Map.merge(device_attrs(), attested())

    assert {:ok, added} = DeviceStore.add(attrs, root: root)
    assert {:ok, [^added]} = DeviceStore.list(root: root)
    assert added.platform == "android"
    assert added.signer_role == :development
    assert added.version_code == 42
    assert added.boot_state == :verified
    assert added.device_locked == true

    toml = File.read!(Path.join(root, "mobile/devices.toml"))
    assert toml =~ ~s(signer_role = "development")
    assert toml =~ ~s(boot_state = "verified")
    assert toml =~ "device_locked = true"
    assert toml =~ "version_code = 42"
  end

  # A phone paired before attestation was verified keeps working exactly as it
  # did: its row loads with the facts empty and is never relabelled as
  # verified, not even when it is written again.
  test "a row from before attestation loads, updates and stays unlabelled", %{root: root} do
    device_id = uuid()
    noise_pk = :crypto.strong_rand_bytes(32)
    mobile_dir = Path.join(root, "mobile")
    path = Path.join(mobile_dir, "devices.toml")
    File.mkdir_p!(mobile_dir)
    File.chmod!(mobile_dir, 0o700)

    File.write!(path, """
    [[devices]]
    apns_key_salt = "#{Base.encode64(:crypto.strong_rand_bytes(32))}"
    created_at = "2026-10-01T09:00:00Z"
    device_id = "#{device_id}"
    model = "Google Pixel 9"
    name = "Old phone"
    noise_pk = "#{Base.encode64(noise_pk)}"
    """)

    File.chmod!(path, 0o600)

    assert {:ok, [legacy]} = DeviceStore.list(root: root)
    assert legacy.device_id == device_id
    assert {legacy.platform, legacy.signer_role, legacy.version_code} == {nil, nil, nil}
    assert {legacy.boot_state, legacy.device_locked} == {nil, nil}
    assert {:ok, ^legacy} = DeviceStore.find_by_noise_pk(noise_pk, root: root)

    assert {:ok, _seen} =
             DeviceStore.update(device_id, %{last_seen: ~U[2026-10-11 08:00:00Z]}, root: root)

    toml = File.read!(path)
    refute toml =~ "platform"
    refute toml =~ "signer_role"
    refute toml =~ "boot_state"
  end

  test "attestation facts outside what a verified phone can carry are refused", %{root: root} do
    for {field, value} <- [
          platform: "windows",
          signer_role: :stranger,
          version_code: -1,
          boot_state: :unverified,
          device_locked: false
        ] do
      attrs = device_attrs() |> Map.merge(attested()) |> Map.put(field, value)
      assert {:error, {:invalid_device, ^field, _reason}} = DeviceStore.add(attrs, root: root)
    end

    refute File.exists?(Path.join(root, "mobile"))
  end

  # M19 §6.5 and §7.4: an iPhone's row holds what its App Attest proved, never
  # what an Android phone's key attestation proves, and its App Attest key is
  # on no other row.
  describe "an iPhone's App Attest facts" do
    test "persist and read back", %{root: root} do
      facts = app_attested()
      attrs = Map.merge(device_attrs(), facts)

      assert {:ok, added} = DeviceStore.add(attrs, root: root)
      assert {:ok, [^added]} = DeviceStore.list(root: root)
      assert Map.take(added, Map.keys(facts)) == facts
      assert {added.version_code, added.boot_state, added.device_locked} == {nil, nil, nil}

      toml = File.read!(Path.join(root, "mobile/devices.toml"))
      assert toml =~ ~s(platform = "ios")
      assert toml =~ ~s(signer_role = "release")
      assert toml =~ ~s(app_id = "T3STT34M1D.io.tezra.fermix.test")
      assert toml =~ ~s(app_attest_pk = "#{Base.encode64(facts.app_attest_pk)}")
      assert toml =~ ~s(app_attest_env = "production")
      assert toml =~ "app_attest_counter = 0"
      assert toml =~ "app_validation_category = 4"
      assert toml =~ ~s(app_bundle_version = "412")
      refute toml =~ "boot_state"
      refute toml =~ "device_locked"
    end

    test "an iPhone before iOS 27 names no build, and the row says none", %{root: root} do
      facts = Map.drop(app_attested(), [:app_validation_category, :app_bundle_version])

      assert {:ok, added} = DeviceStore.add(Map.merge(device_attrs(), facts), root: root)
      assert {added.app_validation_category, added.app_bundle_version} == {nil, nil}

      toml = File.read!(Path.join(root, "mobile/devices.toml"))
      refute toml =~ "app_validation_category"
      refute toml =~ "app_bundle_version"
      assert {:ok, [^added]} = DeviceStore.list(root: root)
    end

    test "a key already on another row is refused, at add and at approval", %{root: root} do
      facts = app_attested()
      assert {:ok, first} = DeviceStore.add(Map.merge(device_attrs(), facts), root: root)
      second = Map.merge(device_attrs(), facts)

      assert {:error, {:duplicate_app_attest_key, second.device_id}} ==
               DeviceStore.add(second, root: root)

      assert {:error, {:duplicate_app_attest_key, second.device_id}} ==
               DeviceStore.add_approved(second, root: root)

      assert {:ok, [^first]} = DeviceStore.list(root: root)

      # Another key pairs beside it.
      other = Map.merge(device_attrs(), app_attested())
      assert {:ok, _added} = DeviceStore.add_approved(other, root: root)
    end

    test "two rows with one key on disk fail loudly", %{root: root} do
      facts = app_attested()
      assert {:ok, _first} = DeviceStore.add(Map.merge(device_attrs(), facts), root: root)
      path = Path.join(root, "mobile/devices.toml")
      toml = File.read!(path)

      copy =
        toml
        |> String.replace(~r/device_id = "[^"]+"/, ~s(device_id = "#{uuid()}"))
        |> String.replace(
          ~r/noise_pk = "[^"]+"/,
          ~s(noise_pk = "#{Base.encode64(:crypto.strong_rand_bytes(32))}")
        )

      File.write!(path, toml <> "\n" <> copy)

      assert {:error, {:duplicate_app_attest_keys_on_disk, ^path}} = DeviceStore.list(root: root)
    end

    test "the counter only grows, and an update that does not grow it changes nothing",
         %{root: root} do
      assert {:ok, device} =
               DeviceStore.add(Map.merge(device_attrs(), app_attested()), root: root)

      seen_at = ~U[2026-12-31 09:00:00Z]

      assert {:ok, %Device{app_attest_counter: 5, last_seen: ^seen_at}} =
               DeviceStore.update(
                 device.device_id,
                 %{app_attest_counter: 5, last_seen: seen_at},
                 root: root
               )

      later = ~U[2026-12-31 11:00:00Z]

      for counter <- [5, 4, 0, -1, nil, "6", 4_294_967_296] do
        assert {:error, reason} =
                 DeviceStore.update(
                   device.device_id,
                   %{app_attest_counter: counter, last_seen: later},
                   root: root
                 )

        assert reason in [
                 {:invalid_device_update, :app_attest_counter_not_greater},
                 {:invalid_device, :app_attest_counter, :invalid_attestation_fact}
               ]
      end

      assert {:ok, %Device{app_attest_counter: 5, last_seen: ^seen_at}} =
               DeviceStore.fetch(device.device_id, root: root)

      assert {:ok, %Device{app_attest_counter: 4_294_967_295}} =
               DeviceStore.update(device.device_id, %{app_attest_counter: 4_294_967_295},
                 root: root
               )
    end

    # Trap 7 of the pairing brief: two sockets of one phone at once. The store
    # is one process, so the two updates run one after the other, and exactly
    # one of two sessions that present the same counter is served.
    test "of two updates with one counter at once, one is refused", %{root: root} do
      name = :"device-store-#{unique_id()}"
      store = start_supervised!({DeviceStore, root: root, name: name})

      assert {:ok, device} = DeviceStore.add(store, Map.merge(device_attrs(), app_attested()))

      results =
        1..8
        |> Enum.map(fn _socket ->
          Task.async(fn ->
            DeviceStore.update(store, device.device_id, %{app_attest_counter: 1})
          end)
        end)
        |> Task.await_many()

      assert Enum.count(results, &match?({:ok, %Device{app_attest_counter: 1}}, &1)) == 1

      assert Enum.count(
               results,
               &(&1 == {:error, {:invalid_device_update, :app_attest_counter_not_greater}})
             ) == 7
    end

    test "a hello records the build the phone names", %{root: root} do
      facts = Map.drop(app_attested(), [:app_validation_category, :app_bundle_version])
      assert {:ok, device} = DeviceStore.add(Map.merge(device_attrs(), facts), root: root)

      assert {:ok, updated} =
               DeviceStore.update(
                 device.device_id,
                 %{app_attest_counter: 1, app_validation_category: 2, app_bundle_version: "413"},
                 root: root
               )

      assert {updated.app_validation_category, updated.app_bundle_version} == {2, "413"}
      assert {:ok, ^updated} = DeviceStore.fetch(device.device_id, root: root)
    end

    test "a row without an App Attest key takes no counter and no build", %{root: root} do
      assert {:ok, android} = DeviceStore.add(Map.merge(device_attrs(), attested()), root: root)
      assert {:ok, unlabelled} = DeviceStore.add(device_attrs(), root: root)

      for device <- [android, unlabelled] do
        assert {:error, {:invalid_device_update, :app_attest_counter_not_greater}} =
                 DeviceStore.update(device.device_id, %{app_attest_counter: 1}, root: root)

        assert {:error, {:invalid_device, :app_bundle_version, :invalid_attestation_fact}} =
                 DeviceStore.update(device.device_id, %{app_bundle_version: "413"}, root: root)
      end
    end

    test "the key is whole or absent, and is an iPhone's alone", %{root: root} do
      facts = app_attested()

      for {change, field} <- [
            {&Map.delete(&1, :app_attest_pk), :app_attest_pk},
            {&Map.delete(&1, :app_attest_counter), :app_attest_counter},
            {&Map.delete(&1, :app_attest_env), :app_attest_env},
            {&Map.delete(&1, :app_id), :app_id},
            {&Map.put(&1, :platform, "android"), :platform},
            {&Map.delete(&1, :platform), :platform},
            {&Map.delete(&1, :signer_role), :signer_role},
            {&Map.put(&1, :app_attest_pk, :crypto.strong_rand_bytes(91)), :app_attest_pk},
            {&Map.put(&1, :app_attest_pk, :crypto.strong_rand_bytes(65)), :app_attest_pk},
            {&Map.put(&1, :app_attest_env, :sandbox), :app_attest_env},
            {&Map.put(&1, :app_attest_counter, -1), :app_attest_counter},
            {&Map.put(&1, :app_validation_category, -1), :app_validation_category},
            {&Map.put(&1, :app_validation_category, "4"), :app_validation_category},
            {&Map.put(&1, :app_bundle_version, ""), :app_bundle_version},
            {&Map.put(&1, :app_id, ""), :app_id},
            {&Map.put(&1, :boot_state, :verified), :boot_state},
            {&Map.put(&1, :device_locked, true), :device_locked},
            {&Map.put(&1, :version_code, 42), :version_code}
          ] do
        attrs = Map.merge(device_attrs(), change.(facts))

        assert {:error, {:invalid_device, ^field, _reason}} = DeviceStore.add(attrs, root: root),
               inspect(field)
      end

      refute File.exists?(Path.join(root, "mobile"))
    end

    test "an iPhone row with no App Attest key loads: the session decides what it may do",
         %{root: root} do
      write_rows(root, ~s(platform = "ios"\n))

      assert {:ok, [%Device{platform: "ios", app_attest_pk: nil, app_attest_counter: nil}]} =
               DeviceStore.list(root: root)
    end

    test "a desktop holds none of them", %{root: root} do
      for {field, value} <- Map.drop(app_attested(), [:platform, :signer_role]) do
        attrs = Map.put(desktop_attrs(), field, value)

        assert {:error, {:invalid_device, ^field, :desktop_field}} =
                 DeviceStore.add(attrs, root: root)
      end
    end

    test "a broken environment or key on disk fails loudly", %{root: root} do
      for extra <- [~s(app_attest_env = "sandbox"\n), ~s(app_attest_pk = "not base64!"\n)] do
        path = write_rows(root, extra)
        assert {:error, {:invalid_device_row, ^path, 0, _reason}} = DeviceStore.list(root: root)
      end
    end
  end

  # M75 §3: a desktop is a device row of its own kind, with none of a phone's
  # push or attestation fields.
  describe "the desktop kind" do
    test "a desktop row persists its kind and reads it back", %{root: root} do
      attrs = desktop_attrs()

      assert {:ok, %Device{kind: :desktop} = added} = DeviceStore.add(attrs, root: root)

      assert {:ok, ^added} = DeviceStore.fetch(attrs.device_id, root: root)
      assert {:ok, ^added} = DeviceStore.find_by_noise_pk(attrs.noise_pk, root: root)
      assert added.apns_key_salt == nil

      toml = File.read!(Path.join(root, "mobile/devices.toml"))
      assert toml =~ ~s(kind = "desktop")
      refute toml =~ "apns_key_salt"
    end

    test "a desktop row refuses every phone field", %{root: root} do
      for {field, value} <- [
            apns_key_salt: :crypto.strong_rand_bytes(32),
            push_token: "token",
            signer_role: :release,
            version_code: 7,
            boot_state: :verified,
            device_locked: true
          ] do
        attrs = Map.put(desktop_attrs(), field, value)

        assert {:error, {:invalid_device, ^field, :desktop_field}} =
                 DeviceStore.add(attrs, root: root)
      end

      refute File.exists?(Path.join(root, "mobile"))
    end

    test "a phone row needs its push salt, and no other kind exists", %{root: root} do
      assert {:error, {:invalid_device, :apns_key_salt, :invalid_length}} =
               DeviceStore.add(Map.delete(device_attrs(), :apns_key_salt), root: root)

      assert {:error, {:invalid_device, :kind, :invalid_kind}} =
               DeviceStore.add(Map.put(device_attrs(), :kind, :tablet), root: root)

      assert {:ok, %Device{kind: :phone}} =
               DeviceStore.add(Map.put(device_attrs(), :kind, :phone), root: root)
    end

    test "an update gives a desktop no phone field", %{root: root} do
      desktop = desktop_attrs()
      assert {:ok, _desktop} = DeviceStore.add(desktop, root: root)

      assert {:error, {:invalid_device, :push_token, :desktop_field}} =
               DeviceStore.update(desktop.device_id, %{push_token: "token"}, root: root)
    end

    # M97 §3.2 and D7: a computer says its system, and whether it keeps the
    # home's backup copies.
    test "a desktop row keeps its platform and its backups flag", %{root: root} do
      for {platform, backups} <- [{"macos", true}, {"linux", false}, {nil, nil}] do
        attrs = Map.merge(desktop_attrs(), %{platform: platform, backups: backups})

        assert {:ok, %Device{platform: ^platform, backups: ^backups} = added} =
                 DeviceStore.add(attrs, root: root)

        assert {:ok, ^added} = DeviceStore.fetch(attrs.device_id, root: root)
      end

      toml = File.read!(Path.join(root, "mobile/devices.toml"))
      assert toml =~ ~s(platform = "linux")
      assert toml =~ "backups = false"
    end

    test "a desktop takes only a computer's system, and a phone only a phone's",
         %{root: root} do
      for platform <- ["ios", "android", "windows"] do
        assert {:error, {:invalid_device, :platform, :invalid_desktop_fact}} =
                 DeviceStore.add(Map.put(desktop_attrs(), :platform, platform), root: root)
      end

      assert {:error, {:invalid_device, :backups, :invalid_desktop_fact}} =
               DeviceStore.add(Map.put(desktop_attrs(), :backups, "yes"), root: root)

      assert {:error, {:invalid_device, :platform, :invalid_attestation_fact}} =
               DeviceStore.add(Map.put(device_attrs(), :platform, "macos"), root: root)

      assert {:error, {:invalid_device, :backups, :phone_field}} =
               DeviceStore.add(Map.put(device_attrs(), :backups, true), root: root)

      for platform <- ["android", "ios"] do
        assert {:ok, %Device{platform: ^platform}} =
                 DeviceStore.add(Map.put(device_attrs(), :platform, platform), root: root)
      end
    end

    test "an update names a desktop's platform once its hello says it", %{root: root} do
      desktop = desktop_attrs()
      assert {:ok, _desktop} = DeviceStore.add(desktop, root: root)

      assert {:ok, %Device{platform: "linux"}} =
               DeviceStore.update(desktop.device_id, %{platform: "linux"}, root: root)

      assert {:error, {:invalid_device, :platform, :invalid_desktop_fact}} =
               DeviceStore.update(desktop.device_id, %{platform: "ios"}, root: root)
    end

    test "the backfill names each computer's platform from the model the move wrote",
         %{root: root} do
      mac = Map.put(desktop_attrs(), :model, "macOS desktop")
      linux = Map.put(desktop_attrs(), :model, "Linux desktop")
      named = Map.merge(desktop_attrs(), %{model: "Linux desktop", platform: "macos"})
      unknown = desktop_attrs()
      phone = device_attrs()

      for attrs <- [mac, linux, named, unknown, phone],
          do: assert({:ok, _device} = DeviceStore.add(attrs, root: root))

      assert :ok = DeviceStore.backfill_platforms(root: root)
      {:ok, rows} = DeviceStore.list(root: root)
      platform = fn attrs -> Enum.find(rows, &(&1.device_id == attrs.device_id)).platform end

      assert platform.(mac) == "macos"
      assert platform.(linux) == "linux"
      assert platform.(named) == "macos"
      assert platform.(unknown) == nil
      assert platform.(phone) == nil

      before = File.stat!(Path.join(root, "mobile/devices.toml"))
      assert :ok = DeviceStore.backfill_platforms(root: root)
      assert File.stat!(Path.join(root, "mobile/devices.toml")).inode == before.inode
    end

    test "the store backfills as it starts", %{root: root} do
      mac = Map.put(desktop_attrs(), :model, "macOS desktop")
      assert {:ok, %Device{platform: nil}} = DeviceStore.add(mac, root: root)

      name = Module.concat(__MODULE__, "Store#{unique_id()}")
      start_supervised!({DeviceStore, root: root, name: name})

      assert {:ok, %Device{platform: "macos"}} = DeviceStore.fetch(name, mac.device_id)
    end

    test "a row naming a kind this daemon does not know fails loudly", %{root: root} do
      path = write_rows(root, ~s(kind = "tablet"\n))

      assert {:error, {:invalid_device_row, ^path, 0, {:invalid_device, :kind, _reason}}} =
               DeviceStore.list(root: root)
    end

    # Every row on disk before M75 names no kind: it reads as a phone and is
    # written back as it was, so no phone is relabelled by the upgrade.
    test "a row written before the desktop kind reads as a phone and round-trips unchanged",
         %{root: root} do
      path = write_rows(root, "")
      [before] = path |> File.read!() |> TomlElixir.decode!() |> Map.fetch!("devices")

      assert {:ok, [%Device{kind: :phone} = legacy]} = DeviceStore.list(root: root)

      assert {:ok, _desktop} = DeviceStore.add(desktop_attrs(), root: root)

      rows = path |> File.read!() |> TomlElixir.decode!() |> Map.fetch!("devices")
      assert Enum.find(rows, &(&1["device_id"] == legacy.device_id)) == before
    end
  end

  test "delete removes only the requested record", %{root: root} do
    first = device_attrs()
    second = device_attrs()
    assert {:ok, _device} = DeviceStore.add(first, root: root)
    assert {:ok, _device} = DeviceStore.add(second, root: root)

    assert :ok = DeviceStore.delete(first.device_id, root: root)

    assert {:error, {:device_not_found, first.device_id}} ==
             DeviceStore.fetch(first.device_id, root: root)

    assert {:ok, [%Device{device_id: id}]} = DeviceStore.list(root: root)
    assert id == second.device_id
  end

  test "find_by_noise_pk uses the authenticated raw public key", %{root: root} do
    attrs = device_attrs()
    assert {:ok, device} = DeviceStore.add(attrs, root: root)
    assert {:ok, ^device} = DeviceStore.find_by_noise_pk(attrs.noise_pk, root: root)

    unknown = :crypto.strong_rand_bytes(32)

    assert {:error, {:noise_identity_not_found, encoded}} =
             DeviceStore.find_by_noise_pk(unknown, root: root)

    assert encoded == Base.encode64(unknown)
  end

  test "malformed TOML and unsafe permissions fail loudly", %{root: root} do
    mobile_dir = Path.join(root, "mobile")
    path = Path.join(mobile_dir, "devices.toml")
    File.mkdir_p!(mobile_dir)
    File.chmod!(mobile_dir, 0o700)
    File.write!(path, "[[devices]\n")
    File.chmod!(path, 0o600)

    assert {:error, {:devices_decode_failed, ^path, _reason}} = DeviceStore.list(root: root)

    File.chmod!(path, 0o644)
    assert {:error, {:unsafe_permissions, ^path, 0o644, 0o600}} = DeviceStore.list(root: root)
  end

  test "invalid public input is rejected before any filesystem write", %{root: root} do
    attrs = %{device_attrs() | noise_pk: <<1, 2, 3>>}

    assert {:error, {:invalid_device, :noise_pk, :invalid_length}} =
             DeviceStore.add(attrs, root: root)

    refute File.exists?(Path.join(root, "mobile"))
  end

  test "the supervised facade serializes CRUD against its configured root", %{root: root} do
    name = Module.concat(__MODULE__, "Store#{unique_id()}")
    start_supervised!({DeviceStore, root: root, name: name})
    attrs = device_attrs()

    assert {:ok, added} = DeviceStore.add(name, attrs)
    assert {:ok, ^added} = DeviceStore.fetch(name, attrs.device_id)
    assert {:ok, [^added]} = DeviceStore.list(name)
    assert :ok = DeviceStore.delete(name, attrs.device_id)
    assert {:ok, []} = DeviceStore.list(name)
  end

  defp device_attrs do
    %{
      device_id: uuid(),
      name: "iPhone 16 Pro",
      model: "iPhone17,1",
      noise_pk: :crypto.strong_rand_bytes(32),
      push_token: nil,
      created_at: ~U[2026-08-12 18:00:00Z],
      last_seen: nil,
      apns_key_salt: :crypto.strong_rand_bytes(32)
    }
  end

  defp subscription do
    {public, _private} = :crypto.generate_key(:ecdh, :prime256v1, :binary.copy(<<7>>, 32))

    %{
      push_token: "cQ4vT8pLmX2b_R7wZ-k1Ns",
      push_service: "fcm",
      push_p256dh: public,
      push_auth: :binary.copy(<<9>>, 16)
    }
  end

  defp desktop_attrs do
    %{
      device_id: uuid(),
      name: "Studio Mac",
      model: "Mac15,8",
      noise_pk: :crypto.strong_rand_bytes(32),
      created_at: ~U[2026-10-20 07:15:00Z],
      kind: :desktop
    }
  end

  # A store holding one phone row in the shape every daemon before M75 wrote,
  # plus `extra` lines.
  defp write_rows(root, extra) do
    mobile_dir = Path.join(root, "mobile")
    path = Path.join(mobile_dir, "devices.toml")
    File.mkdir_p!(mobile_dir)
    File.chmod!(mobile_dir, 0o700)

    File.write!(path, """
    [[devices]]
    apns_key_salt = "#{Base.encode64(:crypto.strong_rand_bytes(32))}"
    created_at = "2026-09-14T06:40:00Z"
    device_id = "#{uuid()}"
    model = "Google Pixel 8a"
    name = "Kitchen phone"
    noise_pk = "#{Base.encode64(:crypto.strong_rand_bytes(32))}"
    #{extra}\
    """)

    File.chmod!(path, 0o600)
    path
  end

  defp attested do
    %{
      platform: "android",
      signer_role: :development,
      version_code: 42,
      boot_state: :verified,
      device_locked: true
    }
  end

  # What a verified App Attest attestation proves of an App Store build on
  # iOS 27, with a key of its own.
  defp app_attested do
    {point, _private} = :crypto.generate_key(:ecdh, :prime256v1)

    %{
      platform: "ios",
      signer_role: :release,
      app_id: "T3STT34M1D.io.tezra.fermix.test",
      app_attest_pk: AppAttest.spki_der(point),
      app_attest_env: :production,
      app_attest_counter: 0,
      app_validation_category: 4,
      app_bundle_version: "412"
    }
  end

  defp uuid do
    <<a::32, b::16, c::16, d::16, e::48>> = :crypto.strong_rand_bytes(16)

    [a, b, c, d, e]
    |> Enum.zip([8, 4, 4, 4, 12])
    |> Enum.map_join("-", fn {value, width} ->
      value |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(width, "0")
    end)
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)
  defp unique_id, do: System.unique_integer([:positive, :monotonic])
end
