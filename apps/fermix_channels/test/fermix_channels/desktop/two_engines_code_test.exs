defmodule FermixChannels.Desktop.TwoEnginesCodeTest do
  # TwoEngines uses the VM-wide relay dial names.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixChannels.Desktop.Peer
  alias FermixChannels.Test.TwoEngines
  alias FermixCore.Coding.Executor
  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.Recaps
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Home.Cutover
  alias FermixCore.Coding.Home.Follow
  alias FermixCore.Coding.Home.Route
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Home.Sync
  alias FermixCore.Computers
  alias FermixCore.Computers.Capabilities.Coding
  alias FermixCore.Computers.Switches
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodeNotices
  alias FermixTestSupport.CodeProjects
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.PaperHarness
  alias FermixTestSupport.SafeRm

  setup context do
    root = SafeRm.make_tmp_dir!("code-linked")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    local = if context[:broken_store], do: :unavailable_vm_test_store, else: CodingStore.start!()
    moment = start_supervised!({Agent, fn -> 1_800_000_000 end}, id: :time)
    now = fn -> Agent.get(moment, & &1) end
    target = CodingStore.start!(if context[:recaps], do: [clock: now], else: [])
    old = if context[:move], do: old_home(root, target)

    repo =
      start_supervised!(
        {Repo,
         name: nil, enabled: true, database_path: Path.join(root, "home.db"), coding_store: local}
      )

    driver = if context[:execution], do: CodingDriver.options(), else: CodingDriver.usage()
    index = observer(target, driver)

    check = fn vendor, _ ->
      %{vendor: vendor, ready: vendor == "claude", state: :ready, account_id: "local_binding"}
    end

    passive = fn vendor, _ -> %{vendor: vendor, ready: false, state: :missing} end

    common = [
      enabled?: fn -> true end,
      passive: passive,
      profile_mark: fn _ -> :fixture end,
      os_home: root,
      home: Path.join(root, "private"),
      protected: [],
      total_memory_bytes: 8_589_934_592
    ]

    parent = self()
    watching = fn cursor -> send(parent, {:following, cursor, self()}) end

    linked =
      [watching: watching, check: check, index: index, store: target] ++
        Map.get(context, :there, []) ++ common ++ driver

    e = TwoEngines.start!(switches: [:coding], coding: linked)

    # The home's own connections, which a watch passes the computer's signals to.
    home = :"code_home_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: home}, id: :home_registry)

    opts =
      [
        epoch: 3,
        repo: repo,
        registry: home,
        computer_name: "Garden VM",
        always_on?: true,
        computers: fn -> {:ok, [TwoEngines.computer(e)]} end,
        call_opts: TwoEngines.call_opts(e),
        check: fn _, _ -> flunk("the VM tried to run a linked CLI") end
      ] ++ common

    actor = %{
      client: :phone,
      device: "phone",
      caller: :independent,
      role: :primary,
      owner: "main"
    }

    {:ok, id} = MachineStore.operation(:executor_id, server: target)

    %{
      moment: moment,
      local: local,
      target: target,
      id: id,
      root: root,
      opts: opts,
      identity: actor,
      e: e,
      old: old,
      index: index,
      driver: driver
    }
  end

  defp old_home(root, store) do
    database = Path.join(root, "home.db")

    repo =
      start_supervised!(
        {Repo, name: nil, enabled: true, database_path: database, coding_store: store},
        id: :old_home
      )

    assert {:ok, s} = Cutover.ensure(server: repo, epoch: 2)

    source =
      Map.merge(s, %{
        owner: "main",
        vendor: "claude",
        generation: "old",
        account_id: "local_binding"
      })

    opts = [os_home: root, home: Path.join(root, "private"), protected: []]
    path = Path.join(root, "original")
    File.mkdir_p!(Path.join(path, ".git"))
    {:ok, folder} = Folders.folder(path, source, opts)

    row =
      Map.merge(folder, %{
        agent: "claude",
        native_id: "local_id",
        title: "Before move",
        updated_at: 20,
        source: "cli",
        holder: "unknown"
      })

    assert {:ok, :active} = catalog(store, {:activate, source})
    assert {:ok, 1} = catalog(store, {:page, source, [row], nil, :complete})
    assert {:ok, :approved} = catalog(store, {:grant, source, folder.folder_id, 1})
    assert {:ok, %{rows: [%{restricted: false} = task]}} = catalog(store, {:list, source, %{}})
    :ok = stop_supervised(:old_home)
    %{task: task, home: s.home, executor_id: s.executor_id, row: row}
  end

  defp catalog(store, op), do: MachineStore.operation({:catalog, op}, server: store)

  @tag broken_store: true
  test "an unavailable local machine store leaves the independent Mac reachable", ctx do
    assert {:ok, scope, %{targets: [mac]} = hello} = Service.open(ctx.identity, ctx.opts)
    assert mac.executor_id == ctx.id
    assert is_nil(scope.local_id)
    refute Map.has_key?(hello, :always_on_executor_id)
    assert Enum.any?(hello.unavailable, &(&1.name == "Garden VM"))

    first = %{
      "coding_v" => 2,
      "type" => "coding_continue",
      "binding_revision" => mac.binding_revision,
      "executor_id" => mac.executor_id,
      "expected_rev" => 0,
      "action_window" => scope.window,
      "request_id" => "hello"
    }

    assert {:ok, %{"continued" => true}} = Service.call(scope, first)
    assert_receive {:native, _}, 10_000
  end

  @tag move: true
  test "a home move keeps the Mac's durable task ID and requires renewed folder access", ctx do
    {scope, read, source} = paired(ctx)
    assert scope.home == ctx.old.home
    assert source.executor_id == ctx.old.executor_id and source.executor_id != scope.local_id

    assert {:ok, %{"rows" => [%{"title" => "Before move", "restricted" => true} = task]}} =
             Service.call(scope, read)

    assert task["task_id"] == ctx.old.task.task_id
    assert {:ok, 0} = catalog(ctx.target, {:page, source, [ctx.old.row], nil, :complete})
    assert {:ok, %{"rows" => [^task]}} = Service.call(scope, read)
  end

  test "two computers with the same executor id and an older peer cannot be selected", ctx do
    c = TwoEngines.computer(ctx.e)
    peers = [c, %{c | device_id: "collision"}, %{c | standing: :settings_only, device_id: "old"}]
    opts = Keyword.put(ctx.opts, :computers, fn -> {:ok, peers} end)
    assert {:ok, _, %{targets: [_vm], unavailable: misses}} = Service.open(ctx.identity, opts)

    assert Enum.map(misses, & &1.reason) == [
             :ambiguous_binding,
             :ambiguous_binding,
             :update_required
           ]

    refute_received {:native, _}
  end

  test "a computer that offers another Code version is no target, so it is never asked", ctx do
    %{offers: offers} = c = TwoEngines.computer(ctx.e)

    offers =
      for offer <- offers,
          do: if(offer.id == "coding", do: %{offer | detail: older(offer.detail)}, else: offer)

    opts = Keyword.put(ctx.opts, :computers, fn -> {:ok, [%{c | offers: offers}]} end)
    assert {:ok, _, %{targets: [_vm], unavailable: [miss]}} = Service.open(ctx.identity, opts)
    assert miss.reason == :unsupported
    refute_received {:native, _}
  end

  defp older("2." <> rest), do: "1." <> rest

  @tag there: [harnesses: [Harness.Codex, Harness.Claude, PaperHarness]]
  test "a harness beside the first two crosses the link, and is asked for by its name", ctx do
    opts = Keyword.put(ctx.opts, :every_harness, true)
    assert {:ok, scope, %{targets: [vm, mac]}} = Service.open(ctx.identity, opts)
    assert Enum.map(vm.agents, & &1.vendor) == ~w(codex claude antigravity)

    assert Enum.map(mac.agents, &{&1.vendor, &1.label, &1.state}) == [
             {"codex", "Codex", :missing},
             {"claude", "Claude Code", :missing},
             {"paper", "Paper Harness", :missing}
           ]

    place = %{
      "coding_v" => 2,
      "binding_revision" => mac.binding_revision,
      "executor_id" => mac.executor_id
    }

    consent = %{"expected_rev" => 0, "action_window" => scope.window, "request_id" => "first"}
    first = place |> Map.merge(consent) |> Map.put("type", "coding_continue")
    assert {:ok, %{"agents" => agents}} = Service.call(scope, first)
    assert Enum.map(agents, & &1["vendor"]) == ~w(claude codex paper)
    ask = Map.merge(place, %{"type" => "coding_check", "agent" => "paper", "request_id" => "c"})
    assert {:ok, %{"vendor" => "paper", "state" => "ready"}} = Service.call(scope, ask)
  end

  test "a long Code answer crosses the link packed, and is read whole", ctx do
    {scope, read, _source} = paired(ctx)

    names = for n <- 1..20, do: "Lantern notes #{n}"
    for name <- names, do: File.mkdir_p!(Path.join([ctx.root, name, ".git"]))

    {:ok, peer, _value} = Peer.lookup(ctx.e.primary.peers, ctx.e.device_id)
    session = :trace.session_create(__MODULE__, self(), [])
    on_exit(fn -> :trace.session_destroy(session) end)
    1 = :trace.process(session, peer, true, [:receive])

    assert {:ok, %{"folders" => rows}} = Service.call(scope, %{read | "type" => "coding_folders"})
    assert names -- Enum.map(rows, & &1["name"]) == []

    assert_receive {:trace, ^peer, :receive,
                    {:"$gen_call", _from, {:deliver, %{type: "invoke_result"} = answer}}},
                   10_000

    assert answer.payload["z"] == "deflate"
    assert %{"result" => %{"folders" => ^rows}} = answer.bytes |> :zlib.unzip() |> Jason.decode!()
  end

  test "a normal tool or job invocation cannot enter the dedicated coding capability", ctx do
    for origin <- [:chat, :voice, :background, :worker, :scheduled, :computer] do
      assert {:refused, :off, _} = Coding.admit("read", %{}, %{origin: origin, turn: nil})
    end

    {scope, read, _} = paired(ctx)

    args = %{
      "project_grant" => nil,
      "request" => read,
      "home" => scope.home,
      "actor" => scope.actor,
      "stream" => scope.stream,
      "client" => "phone",
      "device" => "phone",
      "peer_id" => ctx.e.device_id
    }

    task = TwoEngines.call(ctx.e, Coding, "read", args)
    assert {:error, %{status: :refused}} = Task.await(task, 15_000)
  end

  test "revocation drops observation and invalidates even an unchanged computer's old binding",
       ctx do
    {_scope, _read, source} = paired(ctx)
    Agent.update(ctx.e.switch_agent, fn _ -> Switches.only([]) end)
    GenServer.cast(ctx.index, {:linked_access, false})
    assert Index.status(ctx.index) == %{}
    assert {:error, :not_authorized} = catalog(ctx.target, {:progress, source})
    assert {:ok, []} = MachineStore.operation({:binding, :current}, server: ctx.target)
  end

  defp observer(store, driver) do
    test = self()

    scan = fn s, _, _ ->
      send(test, {:native, s})
      {:ok, %{cursor: nil, changed: 0}}
    end

    start_supervised!(
      {Index,
       name: nil,
       linked?: true,
       registry: driver[:registry],
       store: store,
       profile_mark: fn _ -> :fixture end,
       scan: scan,
       watch: fn _ -> {:ok, []} end,
       enabled?: fn -> true end}
    )
  end

  test "a lost Continue cannot grant the phone access to a linked executor", ctx do
    assert {:ok, scope, hello} = Service.open(ctx.identity, ctx.opts)
    target = Enum.find(hello.targets, &(&1.executor_id == ctx.id))
    lost = fn _, _, _, _, _, _ -> {:error, :connection_lost} end
    disconnected = %{scope | opts: Keyword.put(scope.opts, :invoke, lost)}

    read = %{
      "coding_v" => 2,
      "executor_id" => ctx.id,
      "binding_revision" => target.binding_revision,
      "type" => "coding_list",
      "request_id" => "read"
    }

    operation =
      Map.merge(read, %{
        "type" => "coding_continue",
        "request_id" => "first",
        "action_window" => scope.window,
        "expected_rev" => 0
      })

    assert {:error, :executor_unavailable} = Service.call(disconnected, operation)
    assert {:error, :continue_required} = Service.call(scope, read)
    assert {:ok, _, reopened} = Service.open(ctx.identity, ctx.opts)
    refute Enum.find(reopened.targets, &(&1.executor_id == ctx.id)).continued
  end

  # The owner's desktop app on any of their computers.
  defp desktop(ctx), do: %{ctx.identity | client: :desktop, device: "other-mac"}

  defp linked_target(targets, ctx), do: Enum.find(targets, &(&1.executor_id == ctx.id))

  test "the home continues a linked computer for a desktop app, whose switch was the yes", ctx do
    assert {:ok, scope, hello} = Service.open(desktop(ctx), ctx.opts)
    target = linked_target(hello.targets, ctx)

    read = %{
      "type" => "coding_list",
      "request_id" => "list",
      "executor_id" => ctx.id,
      "binding_revision" => target.binding_revision,
      "coding_v" => 2
    }

    assert {:error, :continue_required} = Service.call(scope, read)

    # However long ago the app connected.
    assert {:ok, %{"continued" => true}} = Service.continue(%{scope | expires_at: 0}, ctx.id)
    assert_receive {:native, source}, 10_000
    assert source.executor_id == ctx.id and source.home == scope.home
    assert {:ok, %{"rows" => []}} = Service.call(scope, read)

    # The home's own computer has no such switch, so it is still asked about once.
    assert {:ok, _, now} = Service.targets(scope)
    assert linked_target(now.targets, ctx).continued
    refute Enum.find(now.targets, &(&1.executor_id == scope.local_id)).continued
  end

  test "the home's own Continue takes no computer from another app of the same device", ctx do
    first = Keyword.put(ctx.opts, :notice_pairing, "with-alerts")
    assert {:ok, app, hello} = Service.open(desktop(ctx), first)
    target = linked_target(hello.targets, ctx)
    assert {:ok, %{"continued" => true}} = Service.continue(app, ctx.id)

    # Another program on that computer, which takes no alerts, only connects.
    assert {:ok, other, _} = Service.open(desktop(ctx), ctx.opts)
    assert {:error, :continued_by_another_app} = Service.continue(other, ctx.id)

    read = %{
      "type" => "coding_list",
      "request_id" => "list",
      "executor_id" => ctx.id,
      "binding_revision" => target.binding_revision,
      "coding_v" => 2
    }

    assert {:ok, %{"rows" => []}} = Service.call(app, read)
    assert {:error, :continue_required} = Service.call(other, read)
  end

  test "two Continues of one app at the same time both stand", ctx do
    test = self()

    # The home's own waits for the computer while the app's comes and goes.
    held = fn peer, capability, op, args, scope, opts ->
      send(test, {:asking, self()})

      receive do
        :go -> Computers.call(peer, capability, op, args, scope, opts)
      after
        10_000 -> raise "the test never let the home ask"
      end
    end

    assert {:ok, scope, hello} = Service.open(desktop(ctx), ctx.opts)
    target = linked_target(hello.targets, ctx)
    slow = %{scope | opts: Keyword.put(scope.opts, :invoke, held)}
    own = Task.async(fn -> Service.continue(slow, ctx.id) end)
    assert_receive {:asking, asking}, 10_000

    pressed = %{
      "type" => "coding_continue",
      "request_id" => "pressed",
      "executor_id" => ctx.id,
      "binding_revision" => target.binding_revision,
      "coding_v" => 2,
      "action_window" => scope.window,
      "expected_rev" => 0
    }

    assert {:ok, %{"continued" => true}} = Service.call(scope, pressed)
    send(asking, :go)
    assert {:ok, %{"continued" => true}} = Task.await(own, 30_000)
  end

  test "without the switch nothing is continued for a desktop app", ctx do
    assert {:ok, scope, _} = Service.open(desktop(ctx), ctx.opts)
    Agent.update(ctx.e.switch_agent, fn _ -> Switches.only([]) end)
    assert {:error, :link_denied} = Service.continue(scope, ctx.id)
    assert {:ok, []} = Repo.coding(:watch_bindings, server: ctx.opts[:repo])
  end

  defp paired(ctx) do
    assert {:ok, scope, hello} = Service.open(ctx.identity, ctx.opts)
    assert hello.always_on_executor_id == scope.local_id
    assert length(hello.targets) == 2
    assert target = Enum.find(hello.targets, &(&1.executor_id == ctx.id))
    assert target.name == "studio Mac" and target.online

    read = %{
      "type" => "coding_list",
      "request_id" => "list",
      "executor_id" => ctx.id,
      "binding_revision" => target.binding_revision,
      "coding_v" => 2
    }

    first =
      Map.merge(read, %{
        "type" => "coding_continue",
        "request_id" => "first",
        "action_window" => scope.window,
        "expected_rev" => 0
      })

    assert {:error, :continue_required} = Service.call(scope, read)
    assert {:ok, %{"continued" => true}} = Service.call(scope, first)
    assert_receive {:native, source}, 10_000
    assert source.executor_id == ctx.id and source.home == scope.home
    {scope, read, source}
  end

  @tag execution: true, recaps: true
  test "a linked Mac's session is asked there, and its recap reaches the home over the watch",
       ctx do
    c = follow_project(ctx)
    host = ctx.id
    test = self()

    ask = fn _s, job, _opts ->
      send(test, {:asked, job.native_id})

      {:ok,
       %{
         text: "The pears are counted.",
         next_step: nil,
         settled: ["The pears weigh 12 kilos."],
         branch: "main",
         outcome: "completed"
       }}
    end

    start_supervised!({Task.Supervisor, name: :"#{c.registry}_tasks"})

    start_supervised!(
      {Recaps,
       name: nil,
       store: ctx.target,
       registry: ctx.driver[:registry],
       task_supervisor: :"#{c.registry}_tasks",
       every_ms: 20,
       enabled?: fn -> true end,
       ask: ask}
    )

    # The Mac has been told which projects to keep recaps for, and waits with
    # nothing more to give.
    assert_receive {:following, before, _}, 10_000
    :ok = CodeProjects.observe(c, 10, "Count the pears")
    :ok = CodeProjects.at(c, 311)
    assert_receive {:asked, "cli-10"}, 10_000
    # The home asks again from past the recap once it has taken it.
    assert_receive {:following, at, _} when at > before, 10_000

    assert {:ok, %{sessions: [session]}} = CodeProjects.sessions(c)
    assert session.executor_id == host and session.title == "Count the pears"
    assert session.text == "The pears are counted." and session.settled_total == 1
    assert [%{text: "The pears weigh 12 kilos."}] = session.settled

    # Switched off, the home keeps nothing of the project's.
    assert {:ok, %{"projects" => rows}} =
             Service.call(c.s, %{c.read | "type" => "coding_projects"})

    row = Enum.find(rows, &(&1["project_id"] == c.project))
    off = %{"on" => false, "expected_rev" => row["revision"]}
    assert {:ok, _} = CodeProjects.call(c, "recaps", off)
    assert {:ok, %{recaps: false, sessions: []}} = CodeProjects.sessions(c)
  end

  # The Mac's folder Checkout, approved from the phone, and the home's watch
  # over the Mac, as `CodeProjects` takes a project.
  defp follow_project(ctx) do
    {scope, read, source} = paired(ctx)
    path = Path.join(ctx.root, "Checkout")
    File.mkdir_p!(Path.join(path, ".git"))
    assert {:ok, %{"folders" => rows}} = Service.call(scope, %{read | "type" => "coding_folders"})

    assert %{"folder_id" => folder, "revision" => rev} =
             Enum.find(rows, &(&1["name"] == "Checkout"))

    grant =
      Map.merge(read, %{
        "type" => "coding_grant",
        "request_id" => "allow",
        "expected_rev" => rev,
        "action_window" => scope.window,
        "folder_id" => folder
      })

    assert {:ok, %{"project_id" => project}} = Service.call(scope, grant)
    registry = :"code_project_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    {:ok, _} = Registry.register(registry, {:index, scope.home, scope.owner}, :desktop)
    opts = Keyword.put(ctx.opts, :registry, registry)
    start_supervised!({Follow, Keyword.put(opts, :name, nil)})

    %{
      s: %{scope | opts: opts, executor_id: ctx.id, binding_revision: read["binding_revision"]},
      read: read,
      opts: opts,
      registry: registry,
      store: ctx.target,
      source: source,
      project: project,
      folder: folder,
      dir: path,
      now: 1_800_000_000,
      clock: ctx.moment
    }
  end

  test "an offline linked computer still has its committed result at home, with no reroute",
       ctx do
    {scope, req, _source} = paired(ctx)
    s = %{scope | executor_id: ctx.id, binding_revision: req["binding_revision"]}
    :ok = CodeNotices.publish(s, 1)
    peer = TwoEngines.computer(ctx.e)
    opts = Keyword.put(ctx.opts, :computers, fn -> {:ok, [%{peer | connected: false}]} end)
    offline = %{scope | opts: opts}
    assert {:error, :executor_offline} = Service.call(offline, req)

    inbox = %{req | "type" => "coding_inbox"}

    assert {:ok, %{"delayed" => true, "entries" => [row], "notice_cursor" => cursor}} =
             Service.call(offline, inbox)

    assert row["executor_id"] == ctx.id and row["agent"] == "codex" and row["title"] == nil

    read =
      Map.merge(req, %{
        "type" => "coding_read",
        "request_id" => "seen",
        "through" => cursor,
        "task_id" => row["task_id"],
        "action_window" => scope.window
      })

    assert {:ok, %{"read" => 1}} = Service.call(offline, read)

    assert {:ok, %{"removed" => [gone], "entries" => []}} =
             Service.call(offline, Map.put(inbox, "after", cursor))

    assert gone == row["task_id"]
  end

  test "the VM routes only the named link, on the original executor and without a CLI", ctx do
    {scope, read, source} = paired(ctx)
    project = Path.join(ctx.root, "checkout")
    File.mkdir_p!(Path.join(project, ".git"))
    {:ok, folder} = Folders.folder(project, source, ctx.opts)

    row =
      Map.merge(folder, %{
        native_id: "thread1",
        agent: "claude",
        title: "Original",
        updated_at: 3,
        source: "cli",
        holder: "external"
      })

    store = [server: ctx.target]

    assert {:ok, 1} =
             MachineStore.operation({:catalog, {:page, source, [row], nil, :complete}}, store)

    assert {:ok, %{"rows" => [%{"title" => "Original", "restricted" => true} = task]}} =
             Service.call(scope, read)

    assert {:ok, 0} =
             MachineStore.operation({:catalog, {:page, source, [row], nil, :complete}}, store)

    assert {:ok, %{"rows" => [^task]}} = Service.call(scope, read)
    assert task["folder_name"] == "checkout"
    refute inspect(task) =~ project
    assert {:ok, %{rows: []}} = Executor.call(scope, Map.put(read, "executor_id", scope.local_id))
    assert {:error, :stale_binding} = Service.call(scope, Map.put(read, "binding_revision", 1))

    assert {:error, :wrong_executor} =
             Service.call(scope, Map.put(read, "executor_id", "ex_other"))
  end

  # A linked computer's rows reach the VM as that computer projects them,
  # so they name their models in the words its own CLI last listed.
  test "a linked computer's row names its model in the words that computer's CLI listed", ctx do
    {scope, read, source} = paired(ctx)
    project = Path.join(ctx.root, "orchard")
    File.mkdir_p!(Path.join(project, ".git"))
    {:ok, folder} = Folders.folder(project, source, ctx.opts)

    row =
      Map.merge(folder, %{
        native_id: "thread1",
        agent: "claude",
        title: "Check totals",
        model: "claude-opus-5-5",
        updated_at: 3,
        source: "cli",
        holder: "idle"
      })

    store = [server: ctx.target]

    assert {:ok, 1} =
             MachineStore.operation({:catalog, {:page, source, [row], nil, :complete}}, store)

    assert {:ok, %{"rows" => [unnamed]}} = Service.call(scope, read)
    assert unnamed["model_label"] == "claude-opus-5-5"
    labels = %{"claude-opus-5-5" => "Opus 5.5"}
    assert {:ok, 1} = MachineStore.operation({:catalog, {:model_labels, "claude", labels}}, store)
    assert {:ok, %{"rows" => [named]}} = Service.call(scope, read)
    assert {named["model_label"], named["effective_model_label"]} == {"Opus 5.5", "Opus 5.5"}

    # The VM keeps no words of its own for a linked computer's models, and
    # no session of its own names this one, so no row of its own changes.
    assert {:ok, local} = Repo.coding(:store, server: scope.repo)

    assert {:ok, 0} =
             MachineStore.operation(
               {:catalog, {:model_labels, "claude", %{"claude-opus-5-5" => "Elsewhere"}}},
               server: local
             )

    assert {:ok, %{"rows" => [^named]}} = Service.call(scope, read)
  end

  # A Git state is shown, never acted on: the linked computer records it as
  # a row change at the session's revision, and the home's list takes it
  # from that computer's change cursor like any other.
  test "a linked computer's Git state reaches the home's list at the session's revision", ctx do
    {scope, read, source} = paired(ctx)
    project = Path.join(ctx.root, "orchard")
    File.mkdir_p!(Path.join(project, ".git"))
    {:ok, folder} = Folders.folder(project, source, ctx.opts)

    row =
      Map.merge(folder, %{
        native_id: "thread1",
        agent: "codex",
        title: "Check totals",
        model: "orchard-large",
        updated_at: 3,
        source: "cli",
        holder: "idle"
      })

    store = [server: ctx.target]

    assert {:ok, 1} =
             MachineStore.operation({:catalog, {:page, source, [row], nil, :complete}}, store)

    assert {:ok, %{"rows" => [listed], "change_cursor" => cursor, "revision" => before}} =
             Service.call(scope, read)

    git = %{branch: "main", commit: "4e0deb1", changed: 2, worktree: nil}
    op = {:catalog, {:git, source, listed["task_id"], git}}
    assert {:ok, :changed} = MachineStore.operation(op, store)

    changes = Map.merge(read, %{"type" => "coding_changes", "cursor" => cursor})
    assert {:ok, %{"rows" => [changed], "revision" => moved}} = Service.call(scope, changes)
    assert changed["revision"] == listed["revision"] and moved > before

    assert changed["git"] ==
             %{"branch" => "main", "commit" => "4e0deb1", "changed" => 2, "worktree" => nil}
  end

  test "a reconnected computer without current offers cannot receive an invocation", ctx do
    {scope, read, _} = paired(ctx)
    peer = TwoEngines.computer(ctx.e)
    assert peer.connected
    opts = Keyword.put(ctx.opts, :computers, fn -> {:ok, [%{peer | offers: []}]} end)
    waiting = track_calls(%{scope | opts: opts})

    assert {:error, :executor_unavailable} = Service.call(waiting, read)

    # It is still told by the executor its last offer named, under any name.
    id = ctx.id
    assert peer.executor_id == id

    assert {:ok, _, %{unavailable: [%{reason: :executor_unavailable, executor_id: ^id}]}} =
             Service.open(ctx.identity, opts)

    # A connection opened meanwhile has no way to it, and is told why. That its
    # sessions are another computer's is said only when the home has heard the
    # executor of every computer, and none is the one asked for.
    off = %{id: "coding", state: :off, detail: nil}
    linked = &Keyword.put(ctx.opts, :computers, fn -> {:ok, &1} end)
    earlier = %{peer | device_id: "earlier", name: "earlier", offers: [off]}
    unheard = %{peer | offers: [], executor_id: nil}

    for {computers, why} <- [
          {[%{peer | offers: []}], :executor_unavailable},
          {[%{peer | offers: [off]}], :link_denied},
          {[%{peer | standing: :settings_only}], :update_required},
          {[unheard], :executor_unavailable},
          {[%{peer | offers: []}, earlier], :executor_unavailable},
          {[earlier, %{peer | offers: []}], :executor_unavailable},
          {[peer, %{peer | device_id: "twin", name: "twin"}], :executor_unavailable},
          {[%{peer | executor_id: "another", offers: []}], :wrong_executor}
        ] do
      assert {:ok, blind, _} = Service.open(ctx.identity, linked.(computers))
      assert {:error, ^why} = Service.call(blind, read)
      # A home that could not read its own store does not know its own executor.
      assert {:error, own} = Service.call(%{blind | local_id: nil}, read)
      assert own == if(why == :wrong_executor, do: :executor_unavailable, else: why)
    end

    assert {:ok, _, %{unavailable: [entry]}} = Service.open(ctx.identity, linked.([unheard]))
    refute is_map_key(entry, :executor_id)

    # An older pairing of that computer, and one that claims the home's own.
    old = %{peer | device_id: "old", name: "old", offers: [off]}
    claim = %{old | device_id: "claim", name: "claim", executor_id: scope.local_id}
    claimed = Keyword.put(ctx.opts, :computers, fn -> {:ok, [peer, old, claim]} end)
    assert {:ok, _, %{targets: targets, unavailable: told}} = Service.open(ctx.identity, claimed)
    assert id in Enum.map(targets, & &1.executor_id)

    assert told ==
             for(name <- ~w(old claim), do: %{name: name, online: true, reason: :link_denied})

    refute_received {:sent_to_link, _, _}

    assert {:ok, %{"rows" => []}} = Service.call(scope, read)
    old = %{peer | offers: Enum.reject(peer.offers, &(&1.id == "coding"))}
    assert old.offers != []
    legacy = %{scope | opts: Keyword.put(ctx.opts, :computers, fn -> {:ok, [old]} end)}
    assert {:error, :unsupported} = Service.call(legacy, read)
  end

  test "the computer checks its own live grant even before an updated offer reaches the VM",
       ctx do
    {scope, read, _} = paired(ctx)
    Agent.update(ctx.e.switch_agent, fn _ -> Switches.only([]) end)
    assert {:error, :link_denied} = Service.call(scope, read)
  end

  test "capacity is measured by the Mac and its explicit default survives disconnect", ctx do
    {scope, read, _} = paired(ctx)
    refresh = %{read | "type" => "coding_refresh", "request_id" => "refresh"}

    assert {:ok, %{"code_session_limit" => 4, "total_memory_bytes" => 8_589_934_592}} =
             Service.call(scope, refresh)

    pick =
      Map.merge(read, %{
        "type" => "coding_default",
        "request_id" => "save",
        "expected_rev" => 0,
        "action_window" => scope.window,
        "clear" => false
      })

    assert {:ok, %{"revision" => 1, "executor_id" => id}} = Service.call(scope, pick)
    assert id == ctx.id
    :ok = TwoEngines.drop_session!(ctx.e)
    assert {:ok, _, hello} = Service.open(ctx.identity, ctx.opts)
    assert hello.preference.executor_id == id and hello.always_on_executor_id != id
    assert {:error, :executor_offline} = Service.call(scope, refresh)
  end

  defp start_linked(ctx) do
    {scope, read, _} = paired(ctx)
    project = Path.join(ctx.root, "project")
    File.mkdir_p!(Path.join(project, ".git"))

    {:ok, _} =
      Registry.register(ctx.driver[:registry], {:index, scope.home, scope.owner}, scope.device)

    folders = %{read | "type" => "coding_folders", "request_id" => "f1"}
    assert {:ok, %{"folders" => folders}} = Service.call(scope, folders)

    assert %{"folder_id" => folder, "revision" => rev} =
             Enum.find(folders, &(&1["name"] == "project"))

    grant =
      Map.merge(read, %{
        "type" => "coding_grant",
        "request_id" => "grant",
        "folder_id" => folder,
        "expected_rev" => rev,
        "action_window" => scope.window
      })

    assert {:ok, %{"approved" => true}} = Service.call(scope, grant)

    send_op =
      Map.merge(grant, %{
        "intent" => "start",
        "agent" => "claude",
        "expected_rev" => 0,
        "request_id" => "send",
        "type" => "coding_turn",
        "text" => "Please check it"
      })

    assert {:ok, %{"task_id" => id} = receipt} =
             start_request(scope, read, send_op, ctx[:lose_start])

    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    {scope, read, receipt, project}
  end

  defp start_request(scope, _read, send_op, nil), do: Service.call(scope, send_op)

  defp start_request(scope, read, send_op, mode) when mode in [true, :reported] do
    drop = fn peer, cap, "start", args, actor, opts ->
      assert {:ok, response} = Computers.call(peer, cap, "start", args, actor, opts)

      if mode == :reported,
        do: {:ok, %{response | result: %{"error" => "outcome_unknown"}}},
        else: {:error, :lost_after_accept}
    end

    lost = %{scope | opts: Keyword.put(scope.opts, :invoke, drop)}
    assert {:error, :outcome_unknown} = Service.call(lost, send_op)
    assert {:error, :outcome_unknown} = Service.call(scope, send_op)

    assert {:error, :request_conflict} =
             Service.call(scope, %{send_op | "text" => "a different request"})

    status = Map.merge(read, %{"type" => "coding_status", "original_request_id" => "send"})
    assert {:ok, %{"turn_id" => turn} = view} = Service.call(scope, status)
    assert {:ok, %{"turn_id" => ^turn}} = Service.call(scope, status)
    never_start_again = fn _, _, _, _, _, _ -> flunk("duplicate dispatch") end
    duplicate = %{scope | opts: Keyword.put(scope.opts, :invoke, never_start_again)}
    assert {:ok, %{"turn_id" => ^turn} = saved} = Service.call(duplicate, send_op)
    refute Map.has_key?(saved, "status")
    {:ok, view}
  end

  @tag execution: true, lose_start: true
  test "checking a lost start reply restores the durable receipt without resending the instruction",
       ctx do
    {s, stop, _, _, project} = stop_linked(ctx)
    assert {:ok, _} = Service.call(s, stop)
    assert_receive {:coding_activity, _, _, :interrupted}, 15_000
    assert File.read!(Path.join(project, "starts")) == "opened\n"
  end

  @tag execution: true, lose_start: :reported
  test "a linked unknown result stays reconcilable without a second launch", ctx do
    {s, stop, _, _, project} = stop_linked(ctx)
    assert {:ok, _} = Service.call(s, stop)
    assert_receive {:coding_activity, _, _, :interrupted}, 15_000
    assert File.read!(Path.join(project, "starts")) == "opened\n"
  end

  # The Send is on the link when its status overtakes it.
  @tag execution: true
  test "a linked Send its status overtook starts nothing when it arrives", ctx do
    {scope, read, _} = paired(ctx)
    status = Map.merge(read, %{"type" => "coding_status", "original_request_id" => "late"})

    overtaken = fn peer, cap, "start", args, actor, opts ->
      assert {:error, :never_started} = Service.call(scope, status)
      Computers.call(peer, cap, "start", args, actor, opts)
    end

    send_op =
      Map.merge(read, %{
        "type" => "coding_turn",
        "intent" => "start",
        "agent" => "claude",
        "folder_id" => "sample",
        "expected_rev" => 0,
        "action_window" => scope.window,
        "request_id" => "late",
        "text" => "Please check it"
      })

    late = %{scope | opts: Keyword.put(scope.opts, :invoke, overtaken)}
    assert {:error, {:linked, "never_started"}} = Service.call(late, send_op)
    assert {:error, :never_started} = Service.call(scope, status)

    never = Map.put(status, "original_request_id", "never")
    assert {:error, :never_started} = Service.call(scope, never)
    assert {:error, :never_started} = Service.call(scope, %{send_op | "request_id" => "never"})
  end

  @tag execution: true
  test "the primary validates an explicit linked project, then the Mac checks the folder again",
       ctx do
    {scope, read, _} = paired(ctx)
    File.mkdir_p!(Path.join(ctx.root, "sample"))
    opts = %{"action_window" => scope.window, "expected_rev" => 0}
    assert {:ok, %{"folders" => rows}} = Service.call(scope, %{read | "type" => "coding_folders"})
    %{"folder_id" => folder, "revision" => rev} = Enum.find(rows, &(&1["name"] == "sample"))
    base = read |> Map.merge(opts) |> Map.put("folder_id", folder)

    grant =
      Map.merge(base, %{"type" => "coding_grant", "expected_rev" => rev, "request_id" => "folder"})

    assert {:ok, _} = Service.call(scope, grant)

    create =
      Map.merge(base, %{
        "type" => "coding_project_create",
        "label" => "Linked",
        "request_id" => "project"
      })

    assert {:ok, %{"project_id" => id}} = Service.call(scope, create)

    turn =
      Map.merge(base, %{
        "type" => "coding_turn",
        "intent" => "start",
        "request_id" => "project-send",
        "project_id" => id,
        "project_revision" => 1,
        "agent" => "claude",
        "text" => "test"
      })

    assert {:ok, %{"project_id" => ^id, "task_id" => task}} = Service.call(scope, turn)

    assert {:ok, %{"rows" => [%{"task_id" => ^task}]}} =
             Service.call(scope, Map.put(read, "project_id", id))

    assert {:ok, other, _} = Service.open(ctx.identity, ctx.opts)

    assert {:ok, %{"project_id" => ^id}} =
             Service.call(
               other,
               Map.merge(read, %{
                 "type" => "coding_status",
                 "original_request_id" => "project-send"
               })
             )

    assert {:error, :continue_required} =
             Service.call(scope, %{
               read
               | "type" => "coding_projects",
                 "executor_id" => scope.local_id,
                 "binding_revision" => scope.binding_revision
             })

    GenServer.cast(ctx.index, {:linked_access, false})
  end

  @tag execution: true
  test "a linked accepted turn survives a dropped connection and an answer resolves the VM inbox once",
       ctx do
    {scope, read, r, project} = start_linked(ctx)
    inbox = %{read | "type" => "coding_inbox", "request_id" => "inbox"}

    assert %{"entries" => [%{"kind" => "request", "agent" => "claude"} = asked]} =
             caught_up(scope, inbox)

    assert asked["title"] == "Please check it" and asked["folder_name"] == "project"
    :ok = TwoEngines.drop_session!(ctx.e)
    :ok = reconnect_executor(ctx.e)

    lookup =
      Map.merge(read, %{
        "type" => "coding_status",
        "request_id" => "recover",
        "original_request_id" => "send"
      })

    assert {:ok, %{"status" => "needs_input", "task_id" => id}} = Service.call(scope, lookup)
    assert id == r["task_id"]
    open = Map.merge(read, %{"type" => "coding_open", "task_id" => id})
    assert {:ok, %{"pending" => [card], "revision" => rev}} = Service.call(scope, open)

    answer =
      Map.merge(open, %{
        "type" => "coding_answer",
        "turn_id" => r["turn_id"],
        "decision_id" => card["decision_id"],
        "digest" => card["digest"],
        "choice_id" => hd(card["choices"])["id"],
        "action_window" => scope.window,
        "expected_rev" => rev
      })

    assert {:ok, %{"accepted" => true}} = Service.call(scope, answer)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert %{"entries" => [%{"status" => "completed"}]} = caught_up(scope, inbox)
    assert %{"entries" => [%{"status" => "completed"}]} = caught_up(scope, inbox)
    assert File.read!(Path.join(project, "starts")) == "opened\n"

    assert {:ok, []} =
             MachineStore.operation({:journal, {:pending, scope.home}}, server: ctx.target)
  end

  # The inbox once the home's standing watch has brought what the computer
  # holds, the watch taken here by hand: an inbox itself never waits for it.
  defp caught_up(scope, inbox) do
    assert {:ok, target} = Route.select(scope, inbox["executor_id"])
    assert {:ok, _, _, _} = Sync.follow(target, nil)
    assert {:ok, page} = Service.call(scope, inbox)
    page
  end

  defp stop_linked(ctx) do
    {s, read, r, project} = start_linked(ctx)
    open = Map.merge(read, %{"type" => "coding_open", "task_id" => r["task_id"]})
    assert {:ok, %{"revision" => rev}} = Service.call(s, open)

    stop =
      Map.merge(open, %{
        "type" => "coding_cancel",
        "request_id" => "stop",
        "turn_id" => r["turn_id"],
        "expected_rev" => rev,
        "action_window" => s.window
      })

    lookup =
      Map.merge(read, %{
        "type" => "coding_status",
        "request_id" => "stop_lookup",
        "original_request_id" => "stop"
      })

    {s, stop, lookup, %{read | "type" => "coding_inbox"}, project}
  end

  # The authenticated connection is up before the primary has the
  # execution computer's current permissions.
  defp reconnect_executor(engines) do
    :ok = TwoEngines.reconnect!(engines)
    offers = TwoEngines.await_offers(engines)
    assert Enum.any?(offers, &(&1.id == "coding" and &1.state == :on))
    :ok
  end

  defp unplug(ctx, s) do
    # The production Computers view keeps the last advertised offers on disk.
    peer = %{TwoEngines.computer(ctx.e) | connected: false}
    :ok = TwoEngines.drop_session!(ctx.e)
    %{s | opts: Keyword.put(s.opts, :computers, fn -> {:ok, [peer]} end)}
  end

  defp track_calls(s) do
    owner = self()

    invoke = fn peer, cap, op, args, actor, opts ->
      send(owner, {:sent_to_link, op, args["actor"]})
      Computers.call(peer, cap, op, args, actor, opts)
    end

    %{s | opts: Keyword.put(s.opts, :invoke, invoke)}
  end

  @tag execution: true
  test "Stop survives a lost link and reaches the exact turn before the first catch-up", ctx do
    {s, stop, lookup, inbox, project} = stop_linked(ctx)
    offline = unplug(ctx, s)
    task = stop["task_id"]
    turn = stop["turn_id"]

    assert {:ok, %{"status" => "stop_pending", "task_id" => ^task, "turn_id" => ^turn} = pending} =
             Service.call(offline, stop)

    assert {:ok, ^pending} = Service.call(offline, stop)
    assert {:ok, ^pending} = Service.call(offline, lookup)
    assert {:error, :request_conflict} = Service.call(offline, %{stop | "turn_id" => "other"})

    assert {:error, :executor_offline} =
             Service.call(offline, %{lookup | "original_request_id" => "send"})

    :ok = reconnect_executor(ctx.e)
    assert {:ok, next, _} = Service.open(ctx.identity, ctx.opts)
    assert next.window != s.window
    watched = track_calls(next)
    _ = caught_up(watched, inbox)
    assert_receive {:sent_to_link, first, actor}
    assert first == "cancel" and actor == s.actor
    assert_receive {:coding_activity, _, ^task, :interrupted}, 15_000

    assert %{"entries" => [%{"status" => "stopped", "turn_id" => ^turn}]} =
             caught_up(watched, inbox)

    assert {:ok, %{"status" => "stopped", "turn_id" => ^turn}} = Service.call(watched, lookup)
    refute_received {:sent_to_link, "cancel", _}
    assert File.read!(Path.join(project, "starts")) == "opened\n"
  end

  @tag execution: true
  test "a catch-up racing a Stop reply shares the same decision", ctx do
    {s, stop, _, inbox, _} = stop_linked(ctx)
    owner = self()

    delayed = fn peer, cap, "cancel", args, actor, opts ->
      result = Computers.call(peer, cap, "cancel", args, actor, opts)
      send(owner, {:stop_sent, self()})

      receive do
        :release_stop_reply -> result
      after
        15_000 -> flunk("the catch-up never ran")
      end
    end

    slow =
      Task.async(fn ->
        Service.call(%{s | opts: Keyword.put(s.opts, :invoke, delayed)}, stop)
      end)

    assert_receive {:stop_sent, sender}, 10_000
    assert_receive {:coding_activity, _, _, :interrupted}, 15_000
    assert %{"entries" => [%{"status" => "stopped"}]} = caught_up(s, inbox)
    send(sender, :release_stop_reply)
    assert {:ok, %{"status" => "stopped"} = receipt} = Task.await(slow, 10_000)
    assert {:ok, ^receipt} = Service.call(s, stop)
  end

  @tag execution: true
  test "a fresh offer arriving before the old watch fails drains one pending Stop first", ctx do
    {scope, stop, _, _, _} = stop_linked(ctx)
    owner = self()
    registry = :"code_reconnecting_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})

    invoke = fn
      _peer, _cap, "watch", _args, _actor, _opts ->
        send(owner, {:pending_watch, self()})

        receive do
          :lost_connection -> {:error, :connection_lost}
        after
          15_000 -> flunk("the simulated connection never dropped")
        end

      peer, cap, op, args, actor, opts ->
        send(owner, {:during_reconnect, op})
        Computers.call(peer, cap, op, args, actor, opts)
    end

    opts = Keyword.merge(ctx.opts, name: nil, registry: registry, invoke: invoke)
    follower = start_supervised!({Follow, opts})
    assert_receive {:pending_watch, first}, 10_000
    offline = unplug(ctx, scope)
    assert {:ok, %{"status" => "stop_pending"}} = Service.call(offline, stop)
    :ok = reconnect_executor(ctx.e)

    # The new offer is visible before the old transport reports its loss.
    for _ <- 1..3, do: :ok = Follow.reconcile(registry: registry)
    assert map_size(:sys.get_state(follower).jobs) == 1
    send(first, :lost_connection)
    assert_receive {:during_reconnect, "cancel"}, 10_000
    assert_receive {:pending_watch, second}, 10_000
    refute first == second
    assert_receive {:coding_activity, _, _, :interrupted}, 15_000
    assert map_size(:sys.get_state(follower).jobs) == 1
    refute_received {:during_reconnect, _}
  end

  @tag execution: true
  test "a restarted VM sends the original phone's pending Stop before restoring the desktop watch",
       ctx do
    {phone, stop, _, _, _} = stop_linked(ctx)
    identity = %{ctx.identity | device: "desktop", client: :desktop}
    assert {:ok, desktop, _} = Service.open(identity, ctx.opts)

    consent =
      Map.merge(Map.take(stop, ~w(coding_v executor_id binding_revision)), %{
        "type" => "coding_continue",
        "request_id" => "other",
        "expected_rev" => 0,
        "action_window" => desktop.window
      })

    assert {:ok, _} = Service.call(desktop, consent)
    offline = unplug(ctx, phone)
    assert {:ok, %{"status" => "stop_pending"}} = Service.call(offline, stop)
    assert :ok = stop_supervised(Repo)

    repo =
      start_supervised!(
        {Repo,
         name: nil,
         enabled: true,
         coding_store: ctx.local,
         database_path: Path.join(ctx.root, "home.db")}
      )

    assert {:ok, [%{device: "desktop"}]} = Repo.coding(:watch_bindings, server: repo)
    :ok = reconnect_executor(ctx.e)
    observed = track_calls(desktop)
    registry = :"code_restarted_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})

    start_supervised!(
      {Follow, Keyword.merge(observed.opts, name: nil, repo: repo, registry: registry)}
    )

    assert_receive {:sent_to_link, op, actor}, 10_000
    assert op == "cancel" and actor == phone.actor
    # The turn's result is the third change. The facts of its session's recap come
    # with it as a fourth, unless the turn ended the second before this home first
    # named the project.
    assert_receive {:following, at, _} when at in 3..4, 15_000

    s = %{phone | executor_id: ctx.id}
    assert {:ok, %{entries: [shown]}} = Repo.coding({:inbox, s, nil, 50}, server: repo)
    assert shown.status == "stopped" and shown.turn_id == stop["turn_id"]
    refute_received {:sent_to_link, "cancel", _}
  end

  @tag execution: true
  test "losing the Stop reply reconciles the terminal result without restarting the turn", ctx do
    {s, stop, lookup, inbox, project} = stop_linked(ctx)

    invoke = fn peer, cap, "cancel", args, actor, opts ->
      assert {:ok, _} = Computers.call(peer, cap, "cancel", args, actor, opts)
      {:error, :connection_lost}
    end

    drop_reply = %{s | opts: Keyword.put(s.opts, :invoke, invoke)}
    assert {:ok, %{"status" => "stop_pending"}} = Service.call(drop_reply, stop)
    assert_receive {:coding_activity, _, _, :interrupted}, 15_000
    assert %{"entries" => [%{"status" => "stopped"}]} = caught_up(s, inbox)
    assert {:ok, %{"status" => "stopped"}} = Service.call(s, lookup)
    assert File.read!(Path.join(project, "starts")) == "opened\n"
  end

  @tag execution: true
  test "a Stop the linked computer never answers does not hold back its journal", ctx do
    {s, stop, _, inbox, _} = stop_linked(ctx)
    task = stop["task_id"]
    offline = unplug(ctx, s)
    assert {:ok, %{"status" => "stop_pending"}} = Service.call(offline, stop)
    :ok = reconnect_executor(ctx.e)
    assert {:ok, next, _} = Service.open(ctx.identity, ctx.opts)
    owner = self()

    unanswered = fn
      _peer, _cap, "cancel", _args, _actor, _opts ->
        send(owner, :stop_unanswered)
        {:error, :connection_lost}

      peer, cap, op, args, actor, opts ->
        Computers.call(peer, cap, op, args, actor, opts)
    end

    stuck = %{next | opts: Keyword.put(next.opts, :invoke, unanswered)}

    open =
      Map.merge(inbox, %{"type" => "coding_open", "request_id" => "reopen", "task_id" => task})

    assert {:ok, %{"pending" => [card], "revision" => rev}} = Service.call(stuck, open)

    answer =
      Map.merge(open, %{
        "type" => "coding_answer",
        "request_id" => "answer",
        "turn_id" => stop["turn_id"],
        "decision_id" => card["decision_id"],
        "digest" => card["digest"],
        "choice_id" => hd(card["choices"])["id"],
        "action_window" => next.window,
        "expected_rev" => rev
      })

    assert {:ok, %{"accepted" => true}} = Service.call(stuck, answer)
    assert_receive {:coding_activity, _, ^task, :completed}, 15_000

    log =
      capture_log(fn ->
        assert %{"entries" => [%{"status" => "completed"}]} = caught_up(stuck, inbox)
      end)

    assert_received :stop_unanswered
    assert log =~ "a queued Stop for #{inbox["executor_id"]} is not delivered yet"

    # Logged when it starts failing and when it ends, not at every exchange.
    again = capture_log(fn -> caught_up(stuck, inbox) end)
    assert_received :stop_unanswered
    refute again =~ "queued Stop"
    ended = capture_log(fn -> caught_up(next, inbox) end)

    assert ended =~
             "the queued Stop for #{inbox["executor_id"]} that was not delivered is answered"
  end

  @tag execution: true
  test "an offline stop cannot be revived by pairing the same device again", ctx do
    {s, stop, lookup, inbox, _} = stop_linked(ctx)
    offline = unplug(ctx, s)
    assert {:ok, %{"status" => "stop_pending"}} = Service.call(offline, stop)
    assert {:ok, :revoked} = Repo.coding({:revoke_all, s.device}, server: s.repo)
    :ok = reconnect_executor(ctx.e)

    consent =
      Map.merge(inbox, %{
        "type" => "coding_continue",
        "request_id" => "again",
        "action_window" => s.window,
        "expected_rev" => 0
      })

    assert {:ok, _} = Service.call(s, consent)
    monitored = track_calls(s)
    assert %{"entries" => [%{"kind" => "request"}]} = caught_up(monitored, inbox)
    assert {:error, :previously_rejected} = Service.call(monitored, lookup)
    refute_received {:sent_to_link, "cancel", _}
  end

  @tag execution: true
  test "a stale Stop cannot cancel work after its revision changes", ctx do
    {s, stop, lookup, inbox, _} = stop_linked(ctx)
    offline = unplug(ctx, s)
    stale = %{stop | "expected_rev" => stop["expected_rev"] - 1}
    assert {:ok, %{"status" => "stop_pending"}} = Service.call(offline, stale)
    :ok = reconnect_executor(ctx.e)
    assert %{"entries" => [%{"kind" => "request"}]} = caught_up(s, inbox)
    assert {:error, :previously_rejected} = Service.call(s, lookup)
    assert {:ok, _} = Service.call(s, %{stop | "request_id" => "verified_stop"})
    assert_receive {:coding_activity, _, _, :interrupted}, 15_000
  end

  @tag execution: true
  test "a linked owner can inspect and acknowledge changed startup files on the executor", ctx do
    {scope, req, r, project} = start_linked(ctx)
    task = r["task_id"]

    assert {:ok, %{"folder_id" => folder, "revision" => rev}} =
             Service.call(scope, Map.merge(req, %{"type" => "coding_open", "task_id" => task}))

    File.mkdir_p!(Path.join(project, ".claude"))
    File.write!(Path.join(project, ".claude/settings.local.json"), ~s({"permissions":{}}))

    stop =
      Map.merge(req, %{
        "type" => "coding_cancel",
        "request_id" => "cancel",
        "expected_rev" => rev,
        "action_window" => scope.window,
        "task_id" => task,
        "turn_id" => r["turn_id"]
      })

    assert {:ok, _} = Service.call(scope, stop)
    assert_receive {:coding_activity, _, ^task, :interrupted}, 15_000
    inspect_cfg = Map.merge(req, %{"type" => "coding_configuration", "folder_id" => folder})

    assert {:ok,
            %{
              "pending" => true,
              "changes" => [%{"name" => ".claude/settings.local.json"}],
              "revision" => current,
              "digest" => hash
            }} =
             Service.call(scope, inspect_cfg)

    confirm =
      Map.merge(inspect_cfg, %{
        "type" => "coding_acknowledge",
        "request_id" => "ack",
        "action_window" => scope.window,
        "expected_rev" => current,
        "digest" => hash
      })

    assert {:ok, %{"accepted" => true}} = Service.call(scope, confirm)
    assert {:ok, %{"pending" => false}} = Service.call(scope, inspect_cfg)
  end

  @tag execution: true
  test "one standing watch delivers a linked question and result with both apps closed", ctx do
    {scope, req, r, _} = start_linked(ctx)
    task = r["task_id"]
    registry = :"code_follow_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    key = {:index, scope.home, scope.owner}
    {:ok, _} = Registry.register(registry, key, :desktop)
    follow = start_supervised!({Follow, Keyword.merge(ctx.opts, name: nil, registry: registry)})
    assert_receive {:coding_cursor, host, 1}, 15_000
    assert host == ctx.id
    assert_receive {:following, 1, _}, 10_000
    # Its last answer held all it had, so an inbox is not told to wait for it.
    linked = %{scope | executor_id: host, opts: Keyword.put(ctx.opts, :registry, registry)}
    assert_receive {:coding_delayed, ^host}, 10_000
    assert Follow.caught_up?(linked)

    inbox = fn ->
      Repo.coding({:inbox, %{scope | executor_id: host}, nil, 50}, server: scope.repo)
    end

    assert {:ok, %{entries: [question]}} = inbox.()
    assert question.kind == "request" and question.task_id == task

    assert length(
             Registry.lookup(ctx.driver[:registry], key)
             |> Enum.filter(&(elem(&1, 1) == :watch))
           ) == 1

    :ok =
      Activity.progress(%{scope | executor_id: host, opts: ctx.driver}, %{task_id: task}, %{
        desktop: 77
      })

    assert_receive {:coding_progress, ^host, ^task, 77}, 10_000
    assert_receive {:following, 1, _}, 10_000

    assert {:ok, %{"revision" => rev}} =
             Service.call(scope, Map.merge(req, %{"type" => "coding_open", "task_id" => task}))

    cancel =
      Map.merge(req, %{
        "type" => "coding_cancel",
        "request_id" => "stop",
        "task_id" => task,
        "turn_id" => r["turn_id"],
        "expected_rev" => rev,
        "action_window" => scope.window
      })

    assert {:ok, _} = Service.call(scope, cancel)
    assert_receive {:coding_cursor, ^host, 3}, 15_000
    assert {:ok, %{entries: [result]}} = inbox.()
    assert result.status == "stopped" and result.turn_id == r["turn_id"]
    # The third change is the turn's result; its facts are a fourth, as above.
    assert_receive {:following, at, _} when at in 3..4, 10_000

    assert {:ok, []} =
             MachineStore.operation({:journal, {:pending, scope.home}}, server: ctx.target)

    refute_received {:coding_delayed, _}
    assert Process.alive?(follow)
  end

  @tag execution: true
  test "withdrawing permission at the execution computer stops its remote work", ctx do
    {_scope, _read, receipt, project} = start_linked(ctx)
    Agent.update(ctx.e.switch_agent, fn _ -> Switches.only([]) end)
    GenServer.cast(ctx.index, {:linked_access, false})
    assert_receive {:coding_activity, _, task, :interrupted}, 15_000
    assert task == receipt["task_id"]
    refute File.exists?(Path.join(project, "answers"))
  end

  test "a lost target is never substituted and a stale reply cannot be published", ctx do
    {scope, read, _} = paired(ctx)
    :ok = TwoEngines.drop_session!(ctx.e)
    assert %{connected: false, offers: []} = TwoEngines.computer(ctx.e)
    assert {:error, :executor_offline} = Service.call(scope, read)
    refute Service.permitted?(scope, ctx.id)
  end
end
