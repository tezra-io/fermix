defmodule FermixChannels.Mobile.DeviceRegistryTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog, only: [with_log: 1]

  alias FermixChannels.Mobile.DeviceRegistry

  setup do
    registry =
      start_supervised!(
        {DeviceRegistry,
         name: :"mobile_registry_#{System.unique_integer([:positive])}",
         authorize_device: fn _store, device_id -> {:ok, %{device_id: device_id}} end,
         delete_device: fn _store, _device_id -> :ok end,
         revoke_requests: fn _device_id -> :ok end}
      )

    %{registry: registry}
  end

  test "attaches a Bandit-owned socket and exposes profile-scoped presence", %{registry: registry} do
    socket = socket_process()

    assert :ok = DeviceRegistry.attach(registry, "device-b", socket, profile_id: "work")
    assert {:ok, ^socket} = DeviceRegistry.lookup(registry, "device-b")

    assert [
             %{device_id: "device-b", pid: ^socket, profile_id: "work"}
           ] = DeviceRegistry.list(registry)

    assert [] = DeviceRegistry.connected(registry, "main")
    assert [{"device-b", ^socket}] = DeviceRegistry.connected(registry, "work")
  end

  test "a concurrent reconnect atomically wins and stale cleanup cannot remove it", %{
    registry: registry
  } do
    old_socket = socket_process()
    new_socket = socket_process()
    assert :ok = DeviceRegistry.attach(registry, "device-a", old_socket)

    old_ref = :sys.get_state(registry).by_device["device-a"].ref
    assert :ok = DeviceRegistry.attach(registry, "device-a", new_socket)
    assert_receive {:socket_message, ^old_socket, {:mobile_replaced, ^new_socket}}

    # Both forms of stale cleanup are possible in production: Bandit invokes
    # terminate/2 on the old socket, and a monitor DOWN may already be queued.
    assert :ok = DeviceRegistry.detach(registry, "device-a", old_socket)
    send(registry, {:DOWN, old_ref, :process, old_socket, :normal})
    assert {:ok, ^new_socket} = DeviceRegistry.lookup(registry, "device-a")
  end

  test "a socket DOWN removes only its current registration", %{registry: registry} do
    socket = socket_process()
    assert :ok = DeviceRegistry.attach(registry, "device-a", socket)

    Process.exit(socket, :kill)

    assert_eventually(fn ->
      DeviceRegistry.lookup(registry, "device-a") == {:error, :not_connected}
    end)
  end

  test "revocation and delivery use messages understood by SocketHandler", %{registry: registry} do
    first = socket_process()
    second = socket_process()
    assert :ok = DeviceRegistry.attach(registry, "a", first)
    assert :ok = DeviceRegistry.attach(registry, "b", second, profile_id: "other")

    event = %{"t" => "notice", "kind" => "info", "text" => "ready"}
    assert :ok = DeviceRegistry.send_device_event(registry, "a", event)
    assert_receive {:socket_message, ^first, {:mobile_event, ^event}}

    assert {:error, :not_connected} =
             DeviceRegistry.send_device_event(registry, "missing", event)

    assert :ok = DeviceRegistry.broadcast(registry, "main", event)
    assert_receive {:socket_message, ^first, {:mobile_event, ^event}}
    refute_receive {:socket_message, ^second, {:mobile_event, ^event}}

    event = %{type: "text_done", text: "done"}
    assert :ok = DeviceRegistry.send_device_event(registry, "a", event)
    assert_receive {:socket_message, ^first, {:mobile_event, ^event}}
    assert :ok = DeviceRegistry.broadcast(registry, "other", event)
    assert_receive {:socket_message, ^second, {:mobile_event, ^event}}

    assert :ok = DeviceRegistry.revoke(registry, "a")
    assert_receive {:socket_message, ^first, {:mobile_revoked, "a"}}
    assert {:error, :not_connected} = DeviceRegistry.lookup(registry, "a")
    assert :ok = DeviceRegistry.revoke(registry, "offline")
  end

  # The companion socket announces to every phone of a profile whether or not
  # the mobile subtree runs: with no registry, there is simply nobody to reach.
  # M75 §3: the kind comes from the trust store's row, and the phones'
  # audience leaves a desktop out.
  test "a desktop attaches with its row's kind and is no phone's audience" do
    registry =
      start_supervised!(
        {DeviceRegistry,
         name: :"mobile_registry_#{System.unique_integer([:positive])}",
         authorize_device: fn _store, device_id ->
           kind = if device_id == "desk", do: :desktop, else: :phone
           {:ok, %{device_id: device_id, kind: kind}}
         end,
         delete_device: fn _store, _device_id -> :ok end,
         revoke_requests: fn _device_id -> :ok end},
        id: :kinds
      )

    phone = socket_process()
    desktop = socket_process()
    assert :ok = DeviceRegistry.attach(registry, "phone", phone)
    assert :ok = DeviceRegistry.attach(registry, "desk", desktop)

    assert [
             %{device_id: "desk", pid: ^desktop, kind: :desktop},
             %{device_id: "phone", pid: ^phone, kind: :phone}
           ] = DeviceRegistry.list(registry)

    assert [{"phone", ^phone}] = DeviceRegistry.connected(registry, "main")

    event = %{"t" => "pong"}
    assert :ok = DeviceRegistry.broadcast(registry, "main", event)
    assert_receive {:socket_message, ^phone, {:mobile_event, ^event}}
    refute_receive {:socket_message, ^desktop, {:mobile_event, ^event}}

    # A desktop is still reached by its own id, revoked and authorized.
    assert :ok = DeviceRegistry.send_device_event(registry, "desk", event)
    assert_receive {:socket_message, ^desktop, {:mobile_event, ^event}}
    assert :ok = DeviceRegistry.authorized?(registry, "desk", desktop)
    assert :ok = DeviceRegistry.revoke(registry, "desk")
    assert_receive {:socket_message, ^desktop, {:mobile_revoked, "desk"}}
  end

  # NOTIFY_ON_ACKNOWLEDGEMENT §3.3: what a phone has acknowledged belongs to
  # the connection that said so, and only that connection's process moves it.
  describe "acknowledged rows" do
    test "an entry's number moves only forwards, and only for the process that owns it", %{
      registry: registry
    } do
      assert :ok = DeviceRegistry.attach(registry, "phone", self())
      assert [{"phone", 0}] = DeviceRegistry.acked(registry, "main")

      assert :ok = DeviceRegistry.ack(registry, "phone", 5)
      assert [{"phone", 5}] = DeviceRegistry.acked(registry, "main")

      assert :ok = DeviceRegistry.ack(registry, "phone", 3)
      assert [{"phone", 5}] = DeviceRegistry.acked(registry, "main")

      ack_from_another_process(registry, "phone", 9)
      assert [{"phone", 5}] = DeviceRegistry.acked(registry, "main")

      assert :ok = DeviceRegistry.ack(registry, "phone", 8)
      assert [{"phone", 8}] = DeviceRegistry.acked(registry, "main")
    end

    test "a replaced connection starts again at 0, whatever its old process says after", %{
      registry: registry
    } do
      old_socket = acking_process(registry)
      assert :ok = DeviceRegistry.attach(registry, "phone", old_socket)
      ack_as(old_socket, "phone", 5)
      assert [{"phone", 5}] = DeviceRegistry.acked(registry, "main")

      assert :ok = DeviceRegistry.attach(registry, "phone", self())
      assert [{"phone", 0}] = DeviceRegistry.acked(registry, "main")

      ack_as(old_socket, "phone", 9)
      assert [{"phone", 0}] = DeviceRegistry.acked(registry, "main")
    end

    test "attaching again under another profile starts again at 0", %{registry: registry} do
      assert :ok = DeviceRegistry.attach(registry, "phone", self())
      assert :ok = DeviceRegistry.ack(registry, "phone", 5)
      assert [{"phone", 5}] = DeviceRegistry.acked(registry, "main")

      assert :ok = DeviceRegistry.attach(registry, "phone", self(), profile_id: "work")
      assert [] = DeviceRegistry.acked(registry, "main")
      assert [{"phone", 0}] = DeviceRegistry.acked(registry, "work")

      assert :ok = DeviceRegistry.attach(registry, "phone", self(), profile_id: "work")
      assert :ok = DeviceRegistry.ack(registry, "phone", 2)
      assert :ok = DeviceRegistry.attach(registry, "phone", self(), profile_id: "work")
      assert [{"phone", 2}] = DeviceRegistry.acked(registry, "work")
    end

    test "a detach and the process's end take the number with the entry", %{registry: registry} do
      assert :ok = DeviceRegistry.attach(registry, "phone", self())
      assert :ok = DeviceRegistry.ack(registry, "phone", 5)
      assert :ok = DeviceRegistry.detach(registry, "phone", self())
      assert [] = DeviceRegistry.acked(registry, "main")
      assert :ok = DeviceRegistry.ack(registry, "phone", 6)
      assert [] = DeviceRegistry.acked(registry, "main")

      socket = acking_process(registry)
      assert :ok = DeviceRegistry.attach(registry, "phone", socket)
      ack_as(socket, "phone", 7)
      assert [{"phone", 7}] = DeviceRegistry.acked(registry, "main")

      Process.exit(socket, :kill)
      assert_eventually(fn -> DeviceRegistry.acked(registry, "main") == [] end)
    end

    test "a desktop's connection is never listed as a phone's" do
      registry =
        start_supervised!(
          {DeviceRegistry,
           name: :"mobile_registry_#{System.unique_integer([:positive])}",
           authorize_device: fn _store, device_id ->
             kind = if device_id == "desk", do: :desktop, else: :phone
             {:ok, %{device_id: device_id, kind: kind}}
           end,
           delete_device: fn _store, _device_id -> :ok end,
           revoke_requests: fn _device_id -> :ok end},
          id: :acked_kinds
        )

      desktop = acking_process(registry)
      assert :ok = DeviceRegistry.attach(registry, "desk", desktop)
      ack_as(desktop, "desk", 4)
      assert :ok = DeviceRegistry.attach(registry, "phone", self())

      assert [{"phone", 0}] = DeviceRegistry.acked(registry, "main")
    end
  end

  test "a broadcast to a registry that is not running reaches nobody and never fails" do
    assert :ok =
             DeviceRegistry.broadcast(:"absent_registry_#{System.unique_integer()}", "main", %{})
  end

  # Revocation stops what the device already asked for, after the trust store
  # no longer holds it, whether its socket is connected or not.
  test "revocation stops the requests the device already submitted" do
    test_pid = self()

    registry =
      start_supervised!(
        {DeviceRegistry,
         name: :"stopping_registry_#{System.unique_integer([:positive])}",
         device_store: :store,
         authorize_device: fn :store, id -> {:ok, %{device_id: id}} end,
         delete_device: fn :store, id ->
           send(test_pid, {:deleted, id})
           if id == "gone", do: {:error, {:device_not_found, id}}, else: :ok
         end,
         revoke_requests: fn id ->
           send(test_pid, {:requests_revoked, id})
           :ok
         end},
        id: make_ref()
      )

    assert :ok = DeviceRegistry.revoke(registry, "offline")
    assert_received {:deleted, "offline"}
    assert_received {:requests_revoked, "offline"}

    assert {:error, {:device_not_found, "gone"}} = DeviceRegistry.revoke(registry, "gone")
    assert_received {:requests_revoked, "gone"}
  end

  # M87: a phone's call outlives its socket, so revocation tells the call
  # itself, socket or none; a device whose row vanished ends its call too.
  test "revocation and a vanished device end the device's call, attached or not" do
    test_pid = self()

    registry =
      start_supervised!(
        {DeviceRegistry,
         name: :"call_registry_#{System.unique_integer([:positive])}",
         device_store: :store,
         authorize_device: fn :store, id ->
           if id == "vanished", do: {:error, :not_found}, else: {:ok, %{device_id: id}}
         end,
         delete_device: fn :store, _id -> :ok end,
         revoke_requests: fn _id -> :ok end,
         relays_changed: fn -> :ok end,
         end_call: fn device_id, message ->
           send(test_pid, {:end_call, device_id, message})
           :ok
         end},
        id: make_ref()
      )

    assert :ok = DeviceRegistry.revoke(registry, "away")
    assert_received {:end_call, "away", {:mobile_revoked, "away"}}

    socket = spawn(fn -> Process.sleep(:infinity) end)
    :ok = DeviceRegistry.attach(registry, "kept", socket)
    {:error, _reason} = DeviceRegistry.attach(registry, "vanished", socket)
    refute_received {:end_call, _id, _message}

    other = spawn(fn -> Process.sleep(:infinity) end)
    :ok = DeviceRegistry.attach(registry, "doomed", other)
    :sys.replace_state(registry, &%{&1 | authorize_device: fn :store, _id -> {:error, :gone} end})
    assert {:error, _reason} = DeviceRegistry.authorized?(registry, "doomed", other)
    assert_received {:end_call, "doomed", {:call_end, :unknown_device}}

    Enum.each([socket, other], &Process.exit(&1, :kill))
  end

  # M62 §5: the relays the daemon's endpoint uses are those every paired phone
  # acknowledged, so a phone that leaves may widen them.
  test "a revocation asks the remote rail to recompute its relays" do
    test_pid = self()

    registry =
      start_supervised!(
        {DeviceRegistry,
         name: :"relay_registry_#{System.unique_integer([:positive])}",
         device_store: :store,
         delete_device: fn :store, id ->
           if id == "gone", do: {:error, {:device_not_found, id}}, else: :ok
         end,
         revoke_requests: fn _id -> :ok end,
         relays_changed: fn ->
           send(test_pid, :relays_changed)
           :ok
         end},
        id: make_ref()
      )

    assert :ok = DeviceRegistry.revoke(registry, "offline")
    assert_received :relays_changed

    assert {:error, {:device_not_found, "gone"}} = DeviceRegistry.revoke(registry, "gone")
    refute_received :relays_changed
  end

  test "refuses a dead socket and one socket claiming two device identities", %{
    registry: registry
  } do
    dead = spawn(fn -> :ok end)
    ref = Process.monitor(dead)
    # :noproc when the process already exited before the monitor was set.
    assert_receive {:DOWN, ^ref, :process, ^dead, reason} when reason in [:normal, :noproc]

    assert {:error, :socket_not_alive} = DeviceRegistry.attach(registry, "dead", dead)

    socket = socket_process()
    assert :ok = DeviceRegistry.attach(registry, "first", socket)

    assert {:error, {:socket_already_attached, "first"}} =
             DeviceRegistry.attach(registry, "second", socket)
  end

  test "authorization is serialized at attach and rejects a deleted device" do
    test_pid = self()

    registry =
      start_supervised!(
        {DeviceRegistry,
         name: :"authorized_registry_#{System.unique_integer([:positive])}",
         device_store: :store,
         authorize_device: fn :store, "revoked" ->
           send(test_pid, :authorization_checked)
           {:error, {:device_not_found, "revoked"}}
         end},
        id: make_ref()
      )

    socket = socket_process()

    assert {:error, {:device_not_authorized, {:device_not_found, "revoked"}}} =
             DeviceRegistry.attach(registry, "revoked", socket)

    assert_receive :authorization_checked
    assert {:error, :not_connected} = DeviceRegistry.lookup(registry, "revoked")
  end

  test "revocation persists deletion before closing the current socket" do
    test_pid = self()

    registry =
      start_supervised!(
        {DeviceRegistry,
         name: :"revoking_registry_#{System.unique_integer([:positive])}",
         device_store: :store,
         authorize_device: fn :store, id -> {:ok, %{device_id: id}} end,
         delete_device: fn :store, "device" ->
           send(test_pid, :device_deleted)
           :ok
         end,
         revoke_requests: fn _id -> :ok end},
        id: make_ref()
      )

    socket = socket_process()
    assert :ok = DeviceRegistry.attach(registry, "device", socket)
    assert :ok = DeviceRegistry.revoke(registry, "device")
    assert_receive :device_deleted
    assert_receive {:socket_message, ^socket, {:mobile_revoked, "device"}}
    assert {:error, :not_connected} = DeviceRegistry.lookup(registry, "device")
  end

  test "a socket off its entry is told apart: its device removed, or only not connected" do
    rows = start_supervised!({Agent, fn -> ["removed", "kept"] end})

    registry =
      start_supervised!(
        {DeviceRegistry,
         name: :"told_apart_registry_#{System.unique_integer([:positive])}",
         device_store: :store,
         authorize_device: fn :store, id ->
           if id in Agent.get(rows, & &1),
             do: {:ok, %{device_id: id}},
             else: {:error, {:device_not_found, id}}
         end,
         delete_device: fn :store, id -> Agent.update(rows, &List.delete(&1, id)) end,
         revoke_requests: fn _id -> :ok end},
        id: make_ref()
      )

    [removed, old, new] = for _ <- 1..3, do: socket_process()
    :ok = DeviceRegistry.attach(registry, "removed", removed)
    :ok = DeviceRegistry.revoke(registry, "removed")
    :ok = DeviceRegistry.attach(registry, "kept", old)
    :ok = DeviceRegistry.attach(registry, "kept", new)

    assert {:error, {:device_not_authorized, {:device_not_found, "removed"}}} =
             DeviceRegistry.authorized?(registry, "removed", removed)

    assert {:error, :not_connected} = DeviceRegistry.authorized?(registry, "kept", old)
    assert :ok = DeviceRegistry.authorized?(registry, "kept", new)
  end

  test "a retry after durable deletion still closes stale presence and reports not found" do
    registry =
      start_supervised!(
        {DeviceRegistry,
         name: :"retry_registry_#{System.unique_integer([:positive])}",
         device_store: :store,
         authorize_device: fn :store, id -> {:ok, %{device_id: id}} end,
         delete_device: fn :store, id -> {:error, {:device_not_found, id}} end,
         revoke_requests: fn _id -> :ok end},
        id: make_ref()
      )

    socket = socket_process()
    assert :ok = DeviceRegistry.attach(registry, "device", socket)

    assert {:error, {:device_not_found, "device"}} =
             DeviceRegistry.revoke(registry, "device")

    assert_receive {:socket_message, ^socket, {:mobile_revoked, "device"}}
    assert {:error, :not_connected} = DeviceRegistry.lookup(registry, "device")

    assert {:error, {:device_not_found, "missing"}} =
             DeviceRegistry.revoke(registry, "missing")
  end

  test "ready-frame authorization is serialized with revocation" do
    calls = start_supervised!({Agent, fn -> 0 end})

    registry =
      start_supervised!(
        {DeviceRegistry,
         name: :"frame_auth_registry_#{System.unique_integer([:positive])}",
         device_store: :store,
         authorize_device: fn :store, id ->
           case Agent.get_and_update(calls, &{&1, &1 + 1}) do
             0 -> {:ok, %{device_id: id}}
             1 -> {:error, {:device_not_found, id}}
           end
         end,
         delete_device: fn :store, _id -> :ok end,
         revoke_requests: fn _id -> :ok end},
        id: make_ref()
      )

    socket = socket_process()
    assert :ok = DeviceRegistry.attach(registry, "device", socket)

    assert {:error, {:device_not_authorized, {:device_not_found, "device"}}} =
             DeviceRegistry.authorized?(registry, "device", socket)

    assert_receive {:socket_message, ^socket, {:mobile_revoked, "device"}}
    assert {:error, :not_connected} = DeviceRegistry.lookup(registry, "device")
  end

  # M99 §6: whether Fermix's push relay could be reached, held in memory for
  # the channel's status and Doctor; only the transitions are said and
  # emitted.
  describe "the push relay's reach" do
    setup do
      test_pid = self()

      registry =
        start_supervised!(
          {DeviceRegistry,
           name: :"mobile_relay_registry_#{System.unique_integer([:positive])}",
           emit_relay: fn status, failures, class ->
             send(test_pid, {:relay_transport, status, failures, class})
             :ok
           end},
          id: :relay_registry
        )

      %{relay_registry: registry}
    end

    test "is unknown until a push to an Android phone ends", %{relay_registry: registry} do
      assert DeviceRegistry.push_relay(registry) == :unknown
      refute_received {:relay_transport, _status, _failures, _class}
    end

    test "goes unreachable at the first push that could not reach it, and back at the next one",
         %{relay_registry: registry} do
      {_result, log} =
        with_log(fn ->
          :ok = DeviceRegistry.relay_outcome(registry, {:unreachable, :gateway})
          assert DeviceRegistry.push_relay(registry) == :unreachable
          assert_received {:relay_transport, :degraded, 1, :gateway}

          for class <- [:busy, :timeout] do
            :ok = DeviceRegistry.relay_outcome(registry, {:unreachable, class})
          end

          assert DeviceRegistry.push_relay(registry) == :unreachable
          refute_received {:relay_transport, _status, _failures, _class}

          :ok = DeviceRegistry.relay_outcome(registry, :reached)
          assert DeviceRegistry.push_relay(registry) == :reachable
          assert_received {:relay_transport, :recovered, 3, :none}
        end)

      # Presence only: this file runs async, and the transitions' count is the
      # emitted events' above. The recovery is logged at info, below the
      # suite's level.
      assert log =~ "mobile push relay cannot be reached (gateway)"
      assert log =~ "an Android phone shows new messages when its app is opened"
    end

    test "a relay reached while it was reachable says nothing", %{relay_registry: registry} do
      for _push <- 1..2, do: :ok = DeviceRegistry.relay_outcome(registry, :reached)
      assert DeviceRegistry.push_relay(registry) == :reachable
      refute_received {:relay_transport, _status, _failures, _class}
    end

    # The registry serves every phone's socket, so nothing a caller passes can
    # reach it unless it is an outcome it holds.
    test "an outcome it does not hold is refused at the caller", %{relay_registry: registry} do
      for outcome <- [:gone, {:unreachable, "gateway"}, {:reached, :now}] do
        assert_raise FunctionClauseError, fn ->
          DeviceRegistry.relay_outcome(registry, outcome)
        end
      end

      assert DeviceRegistry.push_relay(registry) == :unknown
    end
  end

  defp socket_process do
    test_pid = self()

    pid =
      spawn(fn ->
        receive_messages(test_pid)
      end)

    on_exit(fn ->
      if Process.alive?(pid), do: Process.exit(pid, :kill)
    end)

    pid
  end

  defp receive_messages(test_pid) do
    receive do
      :stop ->
        :ok

      message ->
        send(test_pid, {:socket_message, self(), message})
        receive_messages(test_pid)
    after
      5_000 -> :ok
    end
  end

  # Another process claims the phone's entry: its cast, then a call, so the
  # cast is handled before this returns.
  defp ack_from_another_process(registry, device_id, server_seq) do
    fn ->
      :ok = DeviceRegistry.ack(registry, device_id, server_seq)
      DeviceRegistry.list(registry)
    end
    |> Task.async()
    |> Task.await()
  end

  # A socket process that acknowledges when told, as a session does.
  defp acking_process(registry) do
    pid = spawn(fn -> acking_loop(registry) end)

    on_exit(fn ->
      if Process.alive?(pid), do: Process.exit(pid, :kill)
    end)

    pid
  end

  defp acking_loop(registry) do
    receive do
      {:ack, device_id, server_seq, from} ->
        :ok = DeviceRegistry.ack(registry, device_id, server_seq)
        _entries = DeviceRegistry.list(registry)
        send(from, {:acked, self()})
        acking_loop(registry)
    end
  end

  defp ack_as(socket, device_id, server_seq) do
    send(socket, {:ack, device_id, server_seq, self()})
    assert_receive {:acked, ^socket}
  end

  # Bounded: 400 looks, 5 ms apart, the suite's 2 s arrival bound.
  defp assert_eventually(fun, attempts \\ 400)
  defp assert_eventually(_fun, 0), do: flunk("condition did not become true")

  defp assert_eventually(fun, attempts) do
    if fun.() do
      :ok
    else
      Process.sleep(5)
      assert_eventually(fun, attempts - 1)
    end
  end
end
