defmodule FermixChannels.Mobile.SupervisorTest do
  # async: false — the APNs key tests assert what the log never says, and an
  # async module's captured log also holds other modules' lines.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixChannels.Mobile.DeviceStore
  alias FermixChannels.Mobile.Iroh
  alias FermixChannels.Mobile.Iroh.Helper
  alias FermixChannels.Mobile.Listener
  alias FermixChannels.Mobile.Management
  alias FermixChannels.Mobile.MdnsAdvertiser
  alias FermixChannels.Mobile.PushResume
  alias FermixChannels.Mobile.RequestCoordinator
  alias FermixChannels.Mobile.Supervisor, as: MobileSupervisor
  alias FermixChannels.Test.PhonesServed
  alias FermixCore.Home.Candidate
  alias FermixCore.Setup.SecretWriter
  alias FermixTestSupport.SafeRm

  # Stands in for one of the rail's connections: what it is cast, the test hears.
  defmodule CastProbe do
    use GenServer, restart: :temporary

    def start_link(test), do: GenServer.start_link(__MODULE__, test)

    @impl true
    def init(test), do: {:ok, test}

    @impl true
    def handle_cast(message, test) do
      send(test, {:cast, message})
      {:noreply, test}
    end
  end

  test "orders durable state and pairing before the TLS listener" do
    instance_names = names()

    assert {:ok, {flags, children}} =
             MobileSupervisor.init(
               root: "/tmp/fermix-mobile-supervisor-test",
               boot_epoch: "supervisor-test-epoch",
               listener: [port: 0],
               start_listener?: false,
               names: instance_names
             )

    assert flags.strategy == :rest_for_one

    ids = Enum.map(children, & &1.id)

    assert Enum.find_index(ids, &(&1 == FermixChannels.Mobile.DeviceStore)) <
             Enum.find_index(ids, &(&1 == FermixChannels.Mobile.DeviceRegistry))

    assert Enum.find_index(ids, &(&1 == FermixChannels.Mobile.DeviceRegistry)) <
             Enum.find_index(ids, &(&1 == FermixChannels.Mobile.PairManager))

    assert Enum.find_index(ids, &(&1 == instance_names.request_coordinator)) <
             Enum.find_index(ids, &(&1 == Listener))

    # A phone's session finds its call, or starts one, before any carrier
    # takes a phone (M87).
    for call_child <- [instance_names.calls, instance_names.call_supervisor] do
      assert Enum.find_index(ids, &(&1 == call_child)) <
               Enum.find_index(ids, &(&1 == Listener))
    end

    # Sockets read their candidates from the discovery cache.
    assert Enum.find_index(ids, &(&1 == FermixChannels.Mobile.Discovery)) <
             Enum.find_index(ids, &(&1 == Listener))

    # NOTIFY_ON_ACKNOWLEDGEMENT §3.4: the push tasks' own supervisor after the
    # registry, then the start-up check right after it, so it runs again
    # exactly when they do, and both before any turn runs or carrier takes a
    # phone.
    tasks = Enum.find_index(ids, &(&1 == instance_names.push_tasks))
    assert is_integer(tasks)
    assert Enum.find_index(ids, &(&1 == FermixChannels.Mobile.DeviceRegistry)) < tasks
    assert Enum.at(ids, tasks + 1) == PushResume
    assert tasks + 1 < Enum.find_index(ids, &(&1 == instance_names.request_coordinator))

    # The media store and the link previews are the timeline's, shared with
    # the Mac: the channels application runs them, whether or not a phone is
    # paired, so this subtree starts neither. Its one task supervisor is the
    # push tasks' own.
    refute Enum.any?(ids, &match?({FermixChannels.Mobile.MediaStore, _instance}, &1))

    assert [instance_names.push_tasks] ==
             for(%{start: {Task.Supervisor, _function, _args}, id: id} <- children, do: id)
  end

  test "the start-up check reads the phones' own switch and launches into the push tasks" do
    instance_names = names()
    phones = fn -> false end
    children = init_children(names: instance_names, switches: %{phones: phones})

    %{start: {PushResume, :start_link, [resume]}} = Enum.find(children, &(&1.id == PushResume))
    assert resume[:serving] == phones

    tasks = start_supervised!({Task.Supervisor, name: instance_names.push_tasks})
    test_pid = self()

    assert {:ok, _pid} =
             resume[:push_launcher].(fn ->
               send(test_pid, {:ran_under, Process.get(:"$ancestors")})
             end)

    assert_receive {:ran_under, ancestors}
    assert Enum.any?(ancestors, &(&1 in [instance_names.push_tasks, tasks]))
  end

  # M51 §5.5: the candidates a phone is given are the addresses the listener
  # answers on, so discovery is told the bind the listener is given.
  test "discovery enumerates for the bind the listener serves" do
    cases = [
      {[config: [bind: "192.168.1.8"]], "192.168.1.8"},
      {[config: [bind: "192.168.1.8"], listener: [bind: {127, 0, 0, 1}]], {127, 0, 0, 1}},
      {[config: []], "0.0.0.0"}
    ]

    for {opts, bind} <- cases do
      children = init_children(opts)
      assert child_opts(children, FermixChannels.Mobile.Discovery)[:bind] == bind
      assert child_opts(children, Listener)[:bind] == bind
    end
  end

  # A session loads the gateway identity from its subtree's home on either
  # carrier: the WebSocket's from the listener, the bridge's from here.
  test "the rail's sessions read the identity of the subtree's own home" do
    session = child_opts(init_children([]), Iroh)[:session_opts]
    assert session[:identity_root] == "/tmp/fermix-mobile-supervisor-children-test"
  end

  test "the local-network announcement starts only when the config turns it on" do
    for {config, enabled?} <- [
          {[], false},
          {[advertise_mdns: false], false},
          {[advertise_mdns: true], true}
        ] do
      children = init_children(config: config)
      assert child_opts(children, FermixChannels.Mobile.MdnsAdvertiser)[:enabled] == enabled?
    end
  end

  # EC2 test 2026-11-08: a server that took a Mac's home announced Fermix on
  # its VPC interface, since the Mac's settings turned the announcement on.
  # An Always On server is no LAN host. It knows it is one by the mark its
  # enrollment left, which stays on the machine through the move
  # (`Home.Candidate.server?/1`, as the fixed port 4033 reads it), so it
  # announces nothing whatever the settings say.
  test "an Always On server announces nothing, whatever its settings say" do
    root = SafeRm.make_tmp_dir!("mobile-server-mdns")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    File.mkdir_p!(Path.join(root, "device"))
    File.write!(Candidate.server_path(root), "{}")

    for config <- [[advertise_mdns: true], [advertise_mdns: false], []] do
      children = init_children(root: root, config: config)
      assert child_opts(children, FermixChannels.Mobile.MdnsAdvertiser)[:enabled] == false
    end
  end

  test "a fresh install starts a dormant listener until first pairing creates identity" do
    root =
      Path.join(
        System.tmp_dir!(),
        "fermix-mobile-no-identity-#{System.unique_integer([:positive, :monotonic])}"
      )

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(root) end)
    FermixTestSupport.PrimaryHome.booted!(root)

    instance_names = names()

    assert {:ok, supervisor} =
             MobileSupervisor.start_link(
               name: nil,
               root: root,
               boot_epoch: "fresh-install-test-epoch",
               start_listener?: true,
               listener: [bind: {127, 0, 0, 1}, port: 0],
               memory_enabled?: fn -> true end,
               names: instance_names
             )

    on_exit(fn -> if Process.alive?(supervisor), do: Process.exit(supervisor, :shutdown) end)
    assert Listener.status(instance_names.listener) == :dormant
  end

  # Whom the transport serves decides what runs (`Mobile.Served`), live (M51
  # §5.5, owner 2026-10-10): the subtree's spec stays with its parent for the
  # whole boot and starts nothing while nobody is served, so an alignment is a
  # child restart or termination that keeps the boot's epoch, and the daemon
  # never restarts for it.
  describe "aligning the subtree to whom it serves" do
    test "a subtree that serves nobody starts nothing and records no refusal" do
      instance_names = names()

      assert :ignore =
               MobileSupervisor.start_link(
                 switch_opts(instance_names, %{anyone: fn -> false end})
               )

      assert MobileSupervisor.refusal(instance_names.device_store) == :none
      refute Process.whereis(instance_names.request_coordinator)
    end

    test "serving phones, nobody and phones again keeps the boot's epoch" do
      instance_names = names()
      served = served!(phones: false)
      parent = start_parent!(instance_names, switches(served))

      align = [
        parent: parent,
        switches: switches(served),
        device_store: instance_names.device_store
      ]

      assert [{MobileSupervisor, :undefined, :supervisor, _}] = Supervisor.which_children(parent)
      assert {:ok, %{transport: false, rail: false}} = MobileSupervisor.align(align)

      serve(served, phones: true)
      assert {:ok, %{transport: true, rail: false}} = MobileSupervisor.align(align)
      assert RequestCoordinator.epoch(instance_names.request_coordinator) == "live-switch-epoch"
      assert {:ok, %{transport: true, rail: false}} = MobileSupervisor.align(align)

      serve(served, phones: false)
      assert {:ok, %{transport: false, rail: false}} = MobileSupervisor.align(align)
      refute Process.whereis(instance_names.request_coordinator)
      assert {:ok, %{transport: false, rail: false}} = MobileSupervisor.align(align)

      serve(served, phones: true)
      assert {:ok, %{transport: true, rail: false}} = MobileSupervisor.align(align)
      assert RequestCoordinator.epoch(instance_names.request_coordinator) == "live-switch-epoch"
    end

    # Setup was not ready at boot, so no transport was registered at all.
    test "with no subtree registered, serving someone is refused as not ready" do
      served = served!(phones: true)

      parent =
        start_supervised!(%{
          id: :empty_parent,
          start: {Supervisor, :start_link, [[], [strategy: :one_for_one]]},
          type: :supervisor
        })

      align = [parent: parent, switches: switches(served)]
      assert {:error, :not_ready} = MobileSupervisor.align(align)

      serve(served, phones: false)
      assert {:ok, %{transport: false, rail: false}} = MobileSupervisor.align(align)
    end

    # The bug this rule answers: a phone setting that stopped the rail under a
    # home's computers, with no way back from any of them.
    test "neither phone switch ends what a computer is served by" do
      instance_names = names()
      served = served!(phones: true, reach: true, computers: true)
      parent = start_rail_parent!(instance_names, served)
      align = [parent: parent, switches: switches(served)]

      subtree = child_pid(parent, MobileSupervisor)
      rail = child_pid(subtree, Iroh)
      coordinator = Process.whereis(instance_names.request_coordinator)
      desktops = Process.whereis(instance_names.desktop)
      assert Enum.all?([rail, coordinator, desktops, child_pid(subtree, Listener)], &is_pid/1)

      # Reach from anywhere off: the rail stays, for the computer.
      serve(served, reach: false)
      assert {:ok, %{transport: true, rail: true}} = MobileSupervisor.align(align)
      assert child_pid(subtree, Iroh) == rail
      assert is_pid(child_pid(subtree, Listener))

      # The phone channel off: its own carriers stop, and nothing else does.
      serve(served, phones: false)
      assert {:ok, %{transport: true, rail: true}} = MobileSupervisor.align(align)
      assert child_pid(parent, MobileSupervisor) == subtree
      assert child_pid(subtree, Iroh) == rail
      assert child_pid(subtree, Listener) == :undefined
      assert child_pid(subtree, MdnsAdvertiser) == :undefined
      assert Process.whereis(instance_names.request_coordinator) == coordinator
      assert Process.whereis(instance_names.desktop) == desktops
      refute Helper.status(instance_names.iroh_helper) == %{state: :off}

      # Both back on: the phone's carriers start again under the same rail.
      serve(served, phones: true, reach: true)
      assert {:ok, %{transport: true, rail: true}} = MobileSupervisor.align(align)
      assert is_pid(child_pid(subtree, Listener))
      assert is_pid(child_pid(subtree, MdnsAdvertiser))
      assert child_pid(subtree, Iroh) == rail
    end

    test "the rail runs only while it serves a phone from anywhere or a computer" do
      instance_names = names()
      served = served!(phones: true, reach: true)
      parent = start_rail_parent!(instance_names, served)
      align = [parent: parent, switches: switches(served)]

      subtree = child_pid(parent, MobileSupervisor)
      coordinator = Process.whereis(instance_names.request_coordinator)
      assert is_pid(child_pid(subtree, Iroh))
      refute Helper.status(instance_names.iroh_helper) == %{state: :off}

      # No computer to serve: reach off stops the rail, and nothing else.
      serve(served, reach: false)
      assert {:ok, %{transport: true, rail: false}} = MobileSupervisor.align(align)
      assert child_pid(subtree, Iroh) == :undefined
      assert Helper.status(instance_names.iroh_helper) == %{state: :off}
      assert Process.whereis(instance_names.request_coordinator) == coordinator

      # A computer to serve starts it with reach still off.
      serve(served, computers: true)
      assert {:ok, %{transport: true, rail: true}} = MobileSupervisor.align(align)
      rail = child_pid(subtree, Iroh)
      assert is_pid(rail)

      # The computer gone again: the rail goes with it.
      serve(served, computers: false)
      assert {:ok, %{transport: true, rail: false}} = MobileSupervisor.align(align)
      assert child_pid(subtree, Iroh) == :undefined

      serve(served, reach: true)
      assert {:ok, %{transport: true, rail: true}} = MobileSupervisor.align(align)
      assert Process.whereis(instance_names.request_coordinator) == coordinator
    end

    test "a computer alone starts the subtree, with no carrier of a phone's" do
      instance_names = names()
      served = served!(phones: false, computers: true)
      parent = start_rail_parent!(instance_names, served)

      subtree = child_pid(parent, MobileSupervisor)
      assert is_pid(subtree)
      assert is_pid(child_pid(subtree, Iroh))
      assert child_pid(subtree, Listener) == :undefined
      assert child_pid(subtree, MdnsAdvertiser) == :undefined

      # The last computer removed: the subtree serves nobody, and stops.
      serve(served, computers: false)

      assert {:ok, %{transport: false, rail: false}} =
               MobileSupervisor.align(parent: parent, switches: switches(served))

      assert child_pid(parent, MobileSupervisor) == :undefined
    end

    test "a rail that stays up for a computer is told to end its phones, and only then" do
      instance_names = names()
      served = served!(phones: true, reach: true, computers: true)
      parent = start_rail_parent!(instance_names, served)
      align = [parent: parent, switches: switches(served)]

      {:ok, _connection} =
        DynamicSupervisor.start_child(
          instance_names.bridge_connections,
          {CastProbe, self()}
        )

      # Phones are served on the rail: nothing is ended.
      assert {:ok, %{rail: true}} = MobileSupervisor.align(align)
      refute_receive {:cast, _any}, 50

      serve(served, reach: false)
      assert {:ok, %{rail: true}} = MobileSupervisor.align(align)
      assert_receive {:cast, :phones_not_served}
    end

    # What is sent, pushed or offered to a phone asks this, never whether the
    # subtree runs: it runs for a computer too, and then serves no phone.
    test "phones are served only while their switch is on and the subtree runs" do
      running = fn MobileSupervisor -> self() end
      stopped = fn MobileSupervisor -> nil end

      # The test config pins the phone's switch off.
      assert MobileSupervisor.running?(running)
      refute MobileSupervisor.serving_phones?(running)

      :ok = PhonesServed.switch_on!()
      assert MobileSupervisor.serving_phones?(running)
      refute MobileSupervisor.serving_phones?(stopped)
    end

    test "a carrier whose switch is off starts nothing" do
      assert :ignore = Iroh.start_link(switch: fn -> false end)
      assert :ignore = Listener.start_link(switch: fn -> false end)
      assert :ignore = MdnsAdvertiser.start_link(switch: fn -> false end)
    end

    # The rail starts a process of the host's, so a subtree given no switch of
    # the rail's, as most tests start one, still reads the running config,
    # which the test config pins off.
    test "a subtree given no rail switch starts no rail in a test" do
      instance_names = names()

      assert {:ok, subtree} =
               MobileSupervisor.start_link(switch_opts(instance_names, %{anyone: fn -> true end}))

      on_exit(fn -> if Process.alive?(subtree), do: Process.exit(subtree, :shutdown) end)

      assert child_pid(subtree, Iroh) == :undefined
      assert is_pid(child_pid(subtree, Listener))
    end
  end

  test "enabled push owns one validated dispatcher before the listener" do
    private_key = X509.PrivateKey.new_ec(:secp256r1) |> X509.PrivateKey.to_pem()
    instance_names = names()

    config = [
      advertise_mdns: false,
      push: [
        enabled: true,
        team_id: "ABCDE12345",
        key_id: "KEY123",
        key: private_key,
        topic: "io.tezra.fermix",
        environment: "development"
      ]
    ]

    assert {:ok, {_flags, children}} =
             MobileSupervisor.init(
               root: "/tmp/fermix-mobile-supervisor-push-test",
               boot_epoch: "push-test-epoch",
               config: config,
               start_listener?: false,
               names: instance_names
             )

    ids = Enum.map(children, & &1.id)

    assert Enum.find_index(ids, &(&1 == instance_names.push_dispatcher)) <
             Enum.find_index(ids, &(&1 == Listener))

    # A row the start-up check resumes may be an iPhone's, sent through it.
    tasks = Enum.find_index(ids, &(&1 == instance_names.push_tasks))
    assert is_integer(tasks)
    assert Enum.find_index(ids, &(&1 == instance_names.push_dispatcher)) < tasks

    # The sessions on either carrier tell a phone the services this daemon
    # has: APNs, and the relay's fcm, which every phone channel has (M99 §14).
    assert router_opts(children)[:push_services] == ["apns", "fcm"]
    assert iroh_session_opts(children)[:push_services] == ["apns", "fcm"]
  end

  # M99 §14: Android push through the relay needs no process, key or setting,
  # so APNs off leaves it the one service.
  test "with APNs off, sessions say this daemon pushes through the relay alone" do
    children =
      init_children(config: [advertise_mdns: false, push: [enabled: false]], names: names())

    assert router_opts(children)[:push_services] == ["fcm"]
    assert iroh_session_opts(children)[:push_services] == ["fcm"]
  end

  # A running subtree hands every session on either carrier the relay's fcm,
  # and its start writes nothing of push into the home: there is no key.
  test "a started channel tells every session fcm, and makes no key of the home's own" do
    opts = switch_opts(names(), %{anyone: fn -> true end})
    root = Keyword.fetch!(opts, :root)

    assert {:ok, supervisor} = MobileSupervisor.start_link(opts)
    on_exit(fn -> if Process.alive?(supervisor), do: Process.exit(supervisor, :shutdown) end)

    children =
      for id <- [Listener, Iroh] do
        {:ok, spec} = :supervisor.get_childspec(supervisor, id)
        spec
      end

    assert "fcm" in router_opts(children)[:push_services]
    assert router_opts(children)[:push_services] == iroh_session_opts(children)[:push_services]
    refute Keyword.has_key?(router_opts(children), :web_push_key)
    refute File.exists?(Path.join([root, "mobile", "webpush_key"]))
  end

  test "disabled push starts no dispatcher" do
    assert {:ok, {_flags, children}} =
             MobileSupervisor.init(
               root: "/tmp/fermix-mobile-supervisor-disabled-push-test",
               boot_epoch: "disabled-push-test-epoch",
               config: [advertise_mdns: false, push: [enabled: false]],
               start_listener?: false,
               names: names()
             )

    refute Enum.any?(children, &(&1.id == FermixChannels.Mobile.Push.PigeonDispatcher))
  end

  # M51 §10: a push setting that does not resolve starts the phone channel
  # without the dispatcher and says why; it never takes the channels down.
  test "an APNs table that does not parse starts mobile without push and names the fault" do
    key = X509.PrivateKey.new_ec(:secp256r1) |> X509.PrivateKey.to_pem()
    staging = push_config(key) |> Keyword.fetch!(:push) |> Keyword.put(:environment, "staging")

    for {push, reason} <- [
          {[enabled: true], "{:invalid_push_config, :team_id, :missing}"},
          {[enabled: "yes"], ~s({:invalid_push_enabled, "yes"})},
          {staging, ~s({:invalid_push_config, :environment, "staging"})}
        ] do
      instance_names = names()

      {children, log} =
        with_log(fn ->
          init_children(config: [advertise_mdns: false, push: push], names: instance_names)
        end)

      ids = Enum.map(children, & &1.id)
      refute instance_names.push_dispatcher in ids
      assert Listener in ids
      assert Iroh in ids
      assert router_opts(children)[:push_services] == ["fcm"]
      assert iroh_session_opts(children)[:push_services] == ["fcm"]
      assert log =~ "[error]"
      assert log =~ "Mobile started WITHOUT push to iPhones"
      assert log =~ reason
    end
  end

  test "an unresolved APNs credential starts mobile without push instead of crash-looping" do
    instance_names = names()

    {result, log} =
      with_log(fn ->
        MobileSupervisor.init(
          root: "/tmp/fermix-mobile-supervisor-sentinel-test",
          boot_epoch: "sentinel-test-epoch",
          config: push_config(SecretWriter.sentinel()),
          start_listener?: false,
          names: instance_names
        )
      end)

    assert {:ok, {_flags, children}} = result
    ids = Enum.map(children, & &1.id)

    refute instance_names.push_dispatcher in ids
    assert Listener in ids
    assert log =~ "APNs"
    assert log =~ SecretWriter.sentinel()
  end

  test "a structurally invalid APNs key starts mobile without push, never logging the key" do
    instance_names = names()
    key = "-----BEGIN PRIVATE KEY-----\nnot a key\n-----END PRIVATE KEY-----"

    {children, log} =
      with_log(fn -> init_children(config: push_config(key), names: instance_names) end)

    ids = Enum.map(children, & &1.id)
    refute instance_names.push_dispatcher in ids
    assert Listener in ids
    assert router_opts(children)[:push_services] == ["fcm"]
    assert log =~ "Mobile started WITHOUT push"
    assert log =~ "{:invalid_push_config, :key, :invalid_pem}"
    refute log =~ "not a key"
    refute log =~ "missing_padding"
  end

  # A raise here used to fail the subtree's start, and with it the channels
  # application, which a release runs :permanent: every channel went down.
  test "a bad APNs key never takes the channels down: the subtree starts beside them" do
    instance_names = names()
    key = "-----BEGIN PRIVATE KEY-----\nnot a key\n-----END PRIVATE KEY-----"
    opts = switch_opts(instance_names, %{anyone: fn -> true end}) ++ [config: push_config(key)]

    siblings = [
      Supervisor.child_spec({Agent, fn -> :other_channel end}, id: :sibling_channel),
      Supervisor.child_spec({MobileSupervisor, opts}, id: :mobile_subtree)
    ]

    {parent, log} =
      with_log(fn ->
        start_supervised!(%{
          id: :push_fault_parent,
          start: {Supervisor, :start_link, [siblings, [strategy: :one_for_one]]},
          type: :supervisor
        })
      end)

    started = Map.new(Supervisor.which_children(parent), fn {id, pid, _t, _m} -> {id, pid} end)
    assert is_pid(started[:sibling_channel])
    assert is_pid(started[:mobile_subtree])
    assert is_pid(Process.whereis(instance_names.device_store))
    assert is_pid(Process.whereis(instance_names.pair_manager))
    refute Process.whereis(instance_names.push_dispatcher)
    assert log =~ "Mobile started WITHOUT push"
  end

  test "defaults a cryptographically random epoch for the request coordinator" do
    instance_names = names()

    assert {:ok, {_flags, children}} =
             MobileSupervisor.init(
               root: "/tmp/fermix-mobile-supervisor-default-epoch-test",
               config: [advertise_mdns: false],
               start_listener?: false,
               names: instance_names
             )

    child = Enum.find(children, &(&1.id == instance_names.request_coordinator))
    {FermixChannels.Mobile.RequestCoordinator, :start_link, [opts]} = child.start
    epoch = Keyword.fetch!(opts, :boot_epoch)

    assert {:ok, <<_::256>>} = Base.url_decode64(epoch, padding: false)
  end

  test "a corrupt trust store refuses only the mobile surface, loudly and without rebuilding it" do
    root = SafeRm.make_tmp_dir!("mobile-corrupt-trust-store")
    on_exit(fn -> SafeRm.rm_rf!(root) end)

    path = DeviceStore.store_path(root)
    File.mkdir_p!(Path.dirname(path))
    File.chmod!(Path.dirname(path), 0o700)
    File.write!(path, "devices = [ this is not toml")
    File.chmod!(path, 0o600)

    instance_names = names()
    store = instance_names.device_store
    on_exit(fn -> MobileSupervisor.forget_refusal(store) end)

    siblings = [
      Supervisor.child_spec({Agent, fn -> :other_channel end}, id: :sibling_channel),
      Supervisor.child_spec(
        {MobileSupervisor,
         name: nil,
         root: root,
         boot_epoch: "refused-boot-epoch",
         start_listener?: false,
         names: instance_names},
        id: :mobile_subtree
      )
    ]

    log =
      capture_log(fn ->
        assert {:ok, parent} = Supervisor.start_link(siblings, strategy: :one_for_one)
        send(self(), {:parent, parent})
      end)

    assert_received {:parent, parent}
    on_exit(fn -> if Process.alive?(parent), do: Process.exit(parent, :shutdown) end)

    started = Map.new(Supervisor.which_children(parent), fn {id, pid, _t, _m} -> {id, pid} end)
    assert is_pid(started[:sibling_channel])
    assert started[:mobile_subtree] == :undefined

    assert log =~ "mobile surface refused this boot"
    assert log =~ path
    assert {:error, {:devices_decode_failed, ^path, _reason}} = MobileSupervisor.refusal(store)
    refute Process.whereis(store)
    refute Process.whereis(instance_names.listener)

    # The file is refused, never rebuilt: its bytes are exactly as written.
    assert File.read!(path) == "devices = [ this is not toml"

    assert {:error, {:mobile_surface_refused, {:devices_decode_failed, ^path, _}}} =
             Management.health(config: [enabled: true], device_store: store)

    # The management verbs name the refusal; status still answers, from
    # configuration alone, because nothing it could ask was meant to run. The
    # device list reads the file where it lies, and names what is wrong with it.
    refused = [config: [enabled: true], device_store: store, root: root]
    assert {:error, :mobile_surface_refused} = Management.pair_start(refused)
    assert {:error, {:devices_decode_failed, ^path, _}} = Management.devices_list(refused)

    assert {:ok, %{enabled: true, started: false, refused: true, paired_devices: 0, pairing: nil}} =
             Management.status(refused)
  end

  test "a repaired trust store clears the refusal on the next boot" do
    root =
      SafeRm.make_tmp_dir!("mobile-repaired-trust-store")
      |> FermixTestSupport.PrimaryHome.booted!()

    on_exit(fn -> SafeRm.rm_rf!(root) end)

    path = DeviceStore.store_path(root)
    File.mkdir_p!(Path.dirname(path))
    File.chmod!(Path.dirname(path), 0o700)
    File.write!(path, "not toml either")
    File.chmod!(path, 0o600)

    instance_names = names()
    store = instance_names.device_store
    on_exit(fn -> MobileSupervisor.forget_refusal(store) end)

    boot = fn ->
      MobileSupervisor.start_link(
        name: nil,
        root: root,
        boot_epoch: "repaired-boot-epoch",
        start_listener?: false,
        listener: [bind: {127, 0, 0, 1}, port: 0],
        memory_enabled?: fn -> true end,
        names: instance_names
      )
    end

    capture_log(fn -> assert :ignore == boot.() end)
    assert {:error, _reason} = MobileSupervisor.refusal(store)

    SafeRm.rm!(path)

    assert {:ok, supervisor} = boot.()
    on_exit(fn -> if Process.alive?(supervisor), do: Process.exit(supervisor, :shutdown) end)
    assert MobileSupervisor.refusal(store) == :none
    assert {:ok, []} = DeviceStore.list(store)
  end

  # A child init `{:stop, ...}` escalates through this supervisor into an
  # application crash-loop under the service manager. The two states below used
  # to do exactly that (Listener.init via Identity.ensure; MediaStore.init via
  # its manifest check); each must instead refuse only the mobile surface.
  test "partial identity material refuses the subtree instead of crashing the daemon" do
    root =
      SafeRm.make_tmp_dir!("mobile-partial-identity") |> FermixTestSupport.PrimaryHome.booted!()

    on_exit(fn -> SafeRm.rm_rf!(root) end)

    dir = Path.join(root, "mobile")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)

    for file <- ["gateway_key", "tls.key"] do
      path = Path.join(dir, file)
      File.write!(path, "stub")
      File.chmod!(path, 0o600)
    end

    instance_names = names()
    store = instance_names.device_store
    on_exit(fn -> MobileSupervisor.forget_refusal(store) end)

    log =
      capture_log(fn ->
        assert :ignore ==
                 MobileSupervisor.start_link(
                   name: nil,
                   root: root,
                   boot_epoch: "partial-identity-epoch",
                   start_listener?: false,
                   names: instance_names
                 )
      end)

    assert {:error, {:identity_incomplete, missing}} = MobileSupervisor.refusal(store)
    assert Enum.any?(missing, &String.ends_with?(&1, "tls.crt"))
    assert log =~ "identity material"
    refute Process.whereis(store)
  end

  test "an insecure attachment manifest refuses the subtree instead of crashing the daemon" do
    root =
      SafeRm.make_tmp_dir!("mobile-insecure-manifest") |> FermixTestSupport.PrimaryHome.booted!()

    on_exit(fn -> SafeRm.rm_rf!(root) end)

    dir = Path.join(root, "mobile")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    manifest = Path.join(dir, "attachments.json")
    File.write!(manifest, "{}")
    File.chmod!(manifest, 0o644)

    instance_names = names()
    store = instance_names.device_store
    on_exit(fn -> MobileSupervisor.forget_refusal(store) end)

    log =
      capture_log(fn ->
        assert :ignore ==
                 MobileSupervisor.start_link(
                   name: nil,
                   root: root,
                   boot_epoch: "insecure-manifest-epoch",
                   start_listener?: false,
                   names: instance_names
                 )
      end)

    assert {:error, {:insecure_attachment_manifest, ^manifest, 0o644}} =
             MobileSupervisor.refusal(store)

    assert log =~ "attachment manifest"
    refute Process.whereis(store)
  end

  # STB-16: the whole timeline lives in Memory.Repo, which answers
  # `{:error, :disabled}` to everything with memory off. A subtree started then
  # fails every hello while health reports ready; refuse it, named, instead.
  test "memory turned off refuses the subtree with a named reason" do
    root =
      SafeRm.make_tmp_dir!("mobile-memory-disabled") |> FermixTestSupport.PrimaryHome.booted!()

    on_exit(fn -> SafeRm.rm_rf!(root) end)

    instance_names = names()
    store = instance_names.device_store
    on_exit(fn -> MobileSupervisor.forget_refusal(store) end)

    log =
      capture_log(fn ->
        assert :ignore ==
                 MobileSupervisor.start_link(
                   name: nil,
                   root: root,
                   boot_epoch: "memory-disabled-epoch",
                   start_listener?: false,
                   memory_enabled?: fn -> false end,
                   names: instance_names
                 )
      end)

    assert {:error, :memory_disabled} = MobileSupervisor.refusal(store)
    assert log =~ "memory is turned off"
    refute Process.whereis(store)
    # The refused subtree wrote nothing: `mobile/` holds only the boot's epoch.
    assert File.ls!(Path.join(root, "mobile")) == ["primary_epoch"]

    assert {:ok, %{refused: true, refusal: :memory_disabled}} =
             Management.status(config: [enabled: true], device_store: store, root: root)
  end

  test "each refusal publishes the word for its fault class" do
    for {reason, word} <- [
          {:memory_disabled, :memory_disabled},
          {{:identity_incomplete, ["/x/tls.crt"]}, :identity},
          {{:identity_unreadable, "/x", :eacces}, :identity},
          {{:invalid_identity_transaction, "/x"}, :identity},
          {{:insecure_attachment_manifest, "/x", 0o644}, :attachment_manifest},
          {{:devices_decode_failed, "/x", :bad}, :trust_store},
          {{:devices_store_empty, "/x"}, :trust_store}
        ] do
      assert MobileSupervisor.refusal_word(reason) == word
    end
  end

  defp push_config(key) do
    [
      advertise_mdns: false,
      push: [
        enabled: true,
        team_id: "ABCDE12345",
        key_id: "KEY123",
        key: key,
        topic: "io.tezra.fermix",
        environment: "development"
      ]
    ]
  end

  # The child specs `init/1` returns for `opts`, nothing started.
  defp init_children(opts) do
    assert {:ok, {_flags, children}} =
             MobileSupervisor.init(
               Keyword.merge(
                 [
                   root: "/tmp/fermix-mobile-supervisor-children-test",
                   boot_epoch: "children-test-epoch",
                   start_listener?: false,
                   names: names()
                 ],
                 opts
               )
             )

    children
  end

  defp child_opts(children, id) do
    %{start: {_module, :start_link, [opts]}} = Enum.find(children, &(&1.id == id))
    opts
  end

  # What the listener's sessions and the rail's are started with.
  defp router_opts(children), do: child_opts(children, Listener)[:router_opts]
  defp iroh_session_opts(children), do: child_opts(children, Iroh)[:session_opts]

  defp switch_opts(instance_names, switches) do
    root =
      Path.join(
        System.tmp_dir!(),
        "fermix-mobile-switch-#{System.unique_integer([:positive, :monotonic])}"
      )

    on_exit(fn -> SafeRm.rm_rf!(root) end)
    FermixTestSupport.PrimaryHome.booted!(root)

    [
      name: nil,
      root: root,
      boot_epoch: "live-switch-epoch",
      start_listener?: false,
      listener: [bind: {127, 0, 0, 1}, port: 0],
      memory_enabled?: fn -> true end,
      names: instance_names,
      switches: switches
    ]
  end

  # Whom a test's home serves, as `Mobile.Served` answers it: the two phone
  # switches and whether the home has a computer, moved with `serve/2`.
  defp served!(served) do
    start_supervised!(
      {Agent,
       fn -> Map.merge(%{phones: false, reach: false, computers: false}, Map.new(served)) end},
      id: :served
    )
  end

  defp serve(served, changes), do: Agent.update(served, &Map.merge(&1, Map.new(changes)))

  # `Mobile.Served.switches/0` over the test's answers.
  defp switches(served) do
    read = fn -> Agent.get(served, & &1) end

    %{
      anyone: fn -> read.().phones or read.().computers end,
      phones: fn -> read.().phones end,
      remote_phones: fn -> read.().phones and read.().reach end,
      rail: fn -> (read.().phones and read.().reach) or read.().computers end
    }
  end

  # A parent whose subtree has a rail to start: its helper is one this host
  # does not have, so the rail runs and reports the helper missing.
  defp start_rail_parent!(instance_names, served) do
    start_parent!(instance_names, switches(served),
      iroh_helper_opts: [binary_path: "/nonexistent/fermix-iroh"]
    )
  end

  defp start_parent!(instance_names, switches, extra \\ []) do
    opts = switch_opts(instance_names, switches) ++ extra
    child = Supervisor.child_spec({MobileSupervisor, opts}, [])

    start_supervised!(%{
      id: :live_switch_parent,
      start: {Supervisor, :start_link, [[child], [strategy: :one_for_one]]},
      type: :supervisor
    })
  end

  defp names do
    suffix = System.unique_integer([:positive, :monotonic])

    %{
      device_store: Module.concat(__MODULE__, "Store#{suffix}"),
      device_registry: Module.concat(__MODULE__, "Registry#{suffix}"),
      pair_manager: Module.concat(__MODULE__, "Pair#{suffix}"),
      media_store: Module.concat(__MODULE__, "Media#{suffix}"),
      discovery: Module.concat(__MODULE__, "Discovery#{suffix}"),
      request_coordinator: Module.concat(__MODULE__, "Coordinator#{suffix}"),
      listener: Module.concat(__MODULE__, "Listener#{suffix}"),
      mdns_advertiser: Module.concat(__MODULE__, "Mdns#{suffix}"),
      push_dispatcher: Module.concat(__MODULE__, "Push#{suffix}"),
      push_tasks: Module.concat(__MODULE__, "PushTasks#{suffix}"),
      iroh_helper: Module.concat(__MODULE__, "IrohHelper#{suffix}"),
      bridge: Module.concat(__MODULE__, "Bridge#{suffix}"),
      bridge_connections: Module.concat(__MODULE__, "BridgeConnections#{suffix}"),
      desktop: Module.concat(__MODULE__, "Desktop#{suffix}"),
      desktop_peers: Module.concat(__MODULE__, "DesktopPeers#{suffix}"),
      desktop_peer_supervisor: Module.concat(__MODULE__, "DesktopPeerSupervisor#{suffix}"),
      calls: Module.concat(__MODULE__, "Calls#{suffix}"),
      call_supervisor: Module.concat(__MODULE__, "CallSupervisor#{suffix}")
    }
  end

  defp child_pid(supervisor, id) do
    {^id, pid, _type, _modules} = List.keyfind(Supervisor.which_children(supervisor), id, 0)
    pid
  end
end
