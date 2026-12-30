defmodule FermixCore.Home.RoleChildrenTest do
  # async: false: the core child list reads application environment that other
  # suites set (the daemon socket, open loops, memory), and the gated-children
  # case below sets two of those keys itself.
  use ExUnit.Case, async: false

  alias FermixCore.Agents.MainAgent
  alias FermixCore.Application, as: CoreApplication
  alias FermixCore.ComputerHistory.Controller, as: ComputerHistoryController
  alias FermixCore.ComputerHistory.Supervisor, as: ComputerHistorySupervisor
  alias FermixCore.Home.Role
  alias FermixCore.Memory.ConversationStore
  alias FermixCore.Net.Egress
  alias FermixTestSupport.TelemetryCapture

  # Started in every boot, so present in this environment's list too.
  @primary_only_here [
    FermixCore.Jobs.RunnerSupervisor,
    FermixCore.Jobs.Scheduler,
    FermixCore.Temporal.Scheduler,
    FermixCore.Temporal.DeliverySupervisor,
    FermixCore.Harness.Supervisor,
    FermixCore.PhoneCalls.Supervisor,
    FermixCore.Meetings.Supervisor,
    FermixCore.Auth.TokenSupervisor,
    FermixCore.Home.Snapshot.Scheduler,
    FermixCore.Plugins.Dist.Reinstall,
    FermixCore.Companion.OriginBackfill,
    FermixCore.Memory.Repo,
    FermixCore.Prompt.TemplateReconciler,
    FermixCore.Trips.Placer,
    FermixCore.Trips.DayTurn
  ]

  @kept_here [
    FermixCore.CommandHost.Supervisor,
    Finch,
    FermixCore.Trace,
    FermixCore.Browser.Supervisor,
    FermixCore.Capabilities.Registry,
    FermixCore.Capabilities.MCP.Supervisor,
    FermixCore.Memory.HistoryWriter,
    FermixCore.Memory.ConversationStore,
    FermixCore.Memory.Store,
    FermixCore.Setup.BootReport,
    FermixCore.Setup.RestartState,
    FermixCore.Sandbox.EnvHealth,
    FermixCore.Agents.AgentSupervisor,
    FermixCore.Agents.MainAgent
  ]

  # Present only in a daemon boot or behind a switch, so named by module.
  @kept_elsewhere [
    FermixCore.Management.Lifecycle,
    FermixCore.Management.Doctor,
    FermixCore.Management.Jobs,
    FermixCore.Management.Plugins.Discovery,
    FermixCore.Management.McpServers.DraftValues,
    Fermix.CLI.Daemon,
    FermixCore.NativeHost.Supervisor,
    FermixCore.ComputerUse.Supervisor,
    FermixCore.ComputerHistory.Supervisor
  ]

  defp modules(children), do: Enum.map(children, &module/1)

  defp module(%{start: {module, _function, _args}}), do: module
  defp module({module, _arg}), do: module
  defp module(module) when is_atom(module), do: module

  defp ids(children), do: Enum.map(children, &Supervisor.child_spec(&1, []).id)

  # The tree the home's daemon starts, and the one any other boot starts.
  defp full_tree(role), do: CoreApplication.supervision_children(Egress.new([]), role, true)
  defp command_tree(role), do: CoreApplication.supervision_children(Egress.new([]), role, false)

  # The tree less the history rail, whose presence this host decides (where a
  # recorder runs), so the trees compare alike on any host, and less a linked
  # computer's screen seat, the one child only a device starts (each asserted
  # below).
  @compared_apart [ComputerHistorySupervisor, FermixCore.ComputerUse.Seat]

  defp tree(role), do: Enum.reject(full_tree(role), &(module(&1) in @compared_apart))

  test "only a primary daemon follows other executors, independently of personal turn restarts" do
    follow = FermixCore.Coding.Home.Follow
    assert follow in modules(full_tree(:primary))
    refute follow in modules(full_tree(:device))
    refute follow in modules(full_tree(:candidate))
    refute follow in modules(command_tree(:primary))
  end

  test "only serving daemons own the local execution subtree, outside the personal restart chain" do
    executor = FermixCore.Coding.Executor.Supervisor

    for role <- [:primary, :device] do
      children = modules(full_tree(role))
      assert executor in children

      assert Enum.find_index(children, &(&1 == executor)) <
               Enum.find_index(children, &(&1 == MainAgent))

      refute executor in modules(command_tree(role))
    end

    refute executor in modules(full_tree(:candidate))
    assert {:ok, {_flags, children}} = FermixCore.Harness.Supervisor.init([])
    refute Enum.any?(children, &(&1.id == FermixCore.Harness.MachineStore))
  end

  test "the primary starts the primary-only children this boot declares" do
    primary = modules(tree(:primary))

    for module <- @primary_only_here ++ @kept_here do
      assert module in primary, "the primary tree lost #{inspect(module)}"
    end
  end

  test "a device starts the same tree without one primary-only child, in the same order" do
    primary = tree(:primary)
    device = tree(:device)

    for module <- Role.primary_only() do
      refute module in modules(device), "a device tree starts #{inspect(module)}"
    end

    for module <- @kept_here do
      assert module in modules(device), "a device tree lost #{inspect(module)}"
    end

    # The store's own options differ: a device's has no Repo (below).
    assert Enum.reject(device, &store?/1) ==
             Enum.reject(primary, &(module(&1) in Role.primary_only() or store?(&1)))

    assert modules(device) == modules(Enum.reject(primary, &(module(&1) in Role.primary_only())))
  end

  # BOOT-1 (`tla/specs/engine_boot`): every child after `MainAgent` reconciles
  # rows at its start, ticks, or serves, which only the home's daemon may do. A
  # boot that is not it (`fermix memory`, a supervised `fermix setup`, a source
  # run, this suite) ends its tree at `MainAgent`, which a memory review tells
  # that the runtime context changed.
  test "a boot that is not the home's daemon starts no child after MainAgent" do
    order = modules(full_tree(:primary))
    last = Enum.find_index(order, &(&1 == MainAgent))

    for role <- [:primary, :device, :candidate], module <- modules(command_tree(role)) do
      assert Enum.find_index(order, &(&1 == module)) <= last,
             "a #{role} boot that is not the daemon starts #{inspect(module)} after MainAgent"
    end

    assert MainAgent in modules(command_tree(:primary))
    assert MainAgent in modules(command_tree(:device))
  end

  # The tree this suite's boot really started, which no daemon boot started,
  # not only the list it was built from.
  test "this suite's own tree runs none of the daemon's children" do
    daemon_only = ids(full_tree(:primary)) -- ids(command_tree(:primary))

    started =
      for {id, _pid, _type, _mods} <- Supervisor.which_children(FermixCore.Supervisor), do: id

    assert FermixCore.Jobs.Scheduler in daemon_only

    for id <- started do
      refute id in daemon_only, "this suite's tree runs the daemon's #{inspect(id)}"
    end
  end

  # The conversation store's durable steps outlive the store and the Repo: its
  # writer starts after the task supervisor and before both, in every boot
  # and role the store runs in, so `:rest_for_one` restarts neither under it.
  test "the history writer starts before the Repo and the store, wherever the store runs" do
    for role <- [:primary, :device], tree <- [full_tree(role), command_tree(role)] do
      order = ids(tree)
      writer = Enum.find_index(order, &(&1 == FermixCore.Memory.HistoryWriter))

      assert writer, "a #{role} tree starts the store without its history writer"
      assert Enum.find_index(order, &(&1 == FermixCore.TaskSupervisor)) < writer
      assert writer < Enum.find_index(order, &(&1 == FermixCore.Memory.ConversationStore))

      if role == :primary do
        assert writer < Enum.find_index(order, &(&1 == FermixCore.Memory.Repo))
      end
    end

    refute FermixCore.Memory.HistoryWriter in modules(full_tree(:candidate))
  end

  # The store's durable steps wait for a Repo that is not running as long as
  # this tree may take to start it again, which the tree tells its store.
  test "the conversation store is told how long the tree may take to bring the Repo back" do
    set_memory_enabled(true)

    for tree <- [full_tree(:primary), command_tree(:primary)] do
      assert {FermixCore.Memory.ConversationStore, opts} = store_child(tree)
      assert Keyword.fetch!(opts, :durable_repo_wait_ms) == FermixCore.Timeouts.repo_return()
      refute Keyword.has_key?(opts, :repo)
    end
  end

  # Whether the store keeps its history in a database is decided where the
  # tree builds its children, once for the engine's life: not with memory
  # turned off, and not in a tree that starts no Repo (a device's, whose
  # database is its primary's). The store then has no Repo, so it keeps its
  # conversations in memory alone and hands its writer nothing.
  test "with memory turned off, or in a device's tree, the conversation store has no Repo" do
    set_memory_enabled(true)

    for tree <- [full_tree(:device), command_tree(:device)] do
      refute FermixCore.Memory.Repo in modules(tree)
      assert store_child(tree) == {FermixCore.Memory.ConversationStore, repo: nil}
    end

    set_memory_enabled(false)

    for role <- [:primary, :device], tree <- [full_tree(role), command_tree(role)] do
      assert store_child(tree) == {FermixCore.Memory.ConversationStore, repo: nil}
    end
  end

  # What such a store does: every change is in memory alone, its telemetry
  # says so, and its writer is handed nothing, a load included.
  test "a store with no Repo hands its writer nothing and says its changes are not durable" do
    set_memory_enabled(true)
    {store_module, opts} = store_child(command_tree(:device))
    unique = System.unique_integer([:positive])
    store = :"role_children_device_store_#{unique}"
    key = {"telegram", "role-children-#{unique}", :root}
    writer = :"role_children_writer_#{unique}"

    start_supervised!(
      {FermixCore.Memory.HistoryWriter, name: writer, task_supervisor: :"#{writer}_tasks"}
    )

    start_supervised!({store_module, [name: store, writer: writer] ++ opts}, id: store)

    TelemetryCapture.attach([[:fermix, :memory, :message]], chat_id: elem(key, 1))
    session = :trace.session_create(:role_children_writer_casts, self(), [])
    on_exit(fn -> :trace.session_destroy(session) end)
    1 = :trace.process(session, Process.whereis(writer), true, [:receive])

    assert [] = ConversationStore.get_history(key, server: store)
    :ok = ConversationStore.add_message(key, "user", "Which pier for the 07:40?", server: store)

    assert [%{content: "Which pier for the 07:40?"}] =
             ConversationStore.get_history(key, server: store)

    :ok = ConversationStore.clear(key, server: store)

    assert_received {:telemetry, [:fermix, :memory, :message], _measurements, %{durable?: false}}
    _state = :sys.get_state(writer)
    refute_received {:trace, _writer, :receive, {:"$gen_cast", _step}}
    assert :sys.get_state(store).writer == nil
  end

  defp store_child(tree), do: Enum.find(tree, &store?/1)
  defp store?(child), do: module(child) == FermixCore.Memory.ConversationStore

  # This test's own setting, put back when it ends.
  defp set_memory_enabled(enabled?) do
    memory = Application.get_env(:fermix_core, :memory, [])
    on_exit(fn -> Application.put_env(:fermix_core, :memory, memory) end)
    Application.put_env(:fermix_core, :memory, Keyword.put(memory, :enabled, enabled?))
  end

  test "every daemon-only and switched child a device keeps is kept" do
    assert Role.children(@kept_elsewhere, :device) == @kept_elsewhere
  end

  # M97 §8.1, §8.3: the history rail is offered on every home, and on a computer
  # only where its system has a recorder (a Mac): a Linux computer records
  # nothing and starts none of it.
  test "the history rail runs on every home, and on a computer only where it records" do
    rail = [ComputerHistorySupervisor]
    assert ComputerHistorySupervisor in modules(full_tree(:primary))

    for recorder? <- [true, false] do
      assert modules(CoreApplication.maybe_computer_history_supervisor(:primary, recorder?)) ==
               rail
    end

    assert modules(CoreApplication.maybe_computer_history_supervisor(:device, true)) == rail
    assert CoreApplication.maybe_computer_history_supervisor(:device, false) == []
  end

  # M97 §6.4: the primary may drive its computers' screens, so it starts the
  # computer-use rail on any host, and its own screen is never driven, so it
  # seats nothing.
  test "the primary starts the computer-use rail and no screen seat" do
    primary = modules(full_tree(:primary))

    assert FermixCore.ComputerUse.Supervisor in primary
    refute FermixCore.ComputerUse.Seat in primary
  end

  # A linked computer starts both whether its helper is installed or not: the
  # helper can come after the boot, and nothing restarts then. A candidate
  # drives nothing and is driven by nothing.
  test "a linked computer starts the rail and its seat without waiting for the helper" do
    rail = [FermixCore.ComputerUse.Supervisor, FermixCore.ComputerUse.Seat]

    assert Enum.filter(modules(full_tree(:device)), &(&1 in rail)) == rail
    refute Enum.any?(modules(full_tree(:candidate)), &(&1 in rail))
  end

  # The fetch tells the holder of what a helper offers, so it starts after it,
  # and only the home's daemon fetches: a candidate is a fresh host waiting for
  # a move.
  test "only a serving daemon fetches a missing helper, after what it tells" do
    fetch = FermixCore.ComputerUse.HelperFetch

    for role <- [:primary, :device] do
      order = modules(full_tree(role))
      told = Enum.find_index(order, &(&1 == FermixCore.ComputerUse.Supervisor))

      assert told < Enum.find_index(order, &(&1 == fetch))
      refute fetch in modules(command_tree(role))
    end

    refute fetch in modules(full_tree(:candidate))
  end

  # A device's database is a retired copy, which a return replaces in place
  # while the device engine runs (Always On's move back): a device opens it
  # never, so nothing it starts migrates it or fills in its timeline. Computer
  # history records into the machine's own store on every engine with a
  # recorder (M97 §8.1, D9), so on a Mac its recorder, retention and scheduler
  # run on a device too, with no home store: a computer keeps no notes and rolls
  # nothing up. A Linux computer has no recorder, so none of it starts there.
  test "a device opens no database, and records history into its own store" do
    database = [
      FermixCore.Memory.Repo,
      FermixCore.Prompt.TemplateReconciler,
      FermixCore.Companion.OriginBackfill
    ]

    history = [
      FermixCore.ComputerHistory.Capturer,
      FermixCore.ComputerHistory.Retention,
      FermixCore.ComputerHistory.Summarizer.Scheduler
    ]

    assert Role.children(database, :primary) == database
    assert Role.children(database, :device) == []
    refute Enum.any?(modules(tree(:device)), &(&1 in database))
    assert Role.children(history, :device) == history

    names = &Enum.map(ComputerHistoryController.default_children(&1), fn child -> child.name end)
    assert names.(:device) == history -- [FermixCore.ComputerHistory.Retention]
    assert names.(:primary) == history -- [FermixCore.ComputerHistory.Retention]

    [_capturer, %{spec: {_scheduler, device_opts}}] =
      ComputerHistoryController.default_children(:device)

    assert Keyword.fetch!(device_opts, :repo) == nil

    expected = [
      FermixCore.ComputerHistory.Spool,
      DynamicSupervisor,
      ComputerHistoryController,
      FermixCore.ComputerHistory.Retention
    ]

    assert history_children(:device) == expected
    assert history_children(:primary) == expected
    assert ComputerHistorySupervisor.init(engine_role: :device, recorder?: false) == :ignore
  end

  # The rail's children on a system with a recorder (a Mac).
  defp history_children(role) do
    {:ok, {_flags, children}} = ComputerHistorySupervisor.init(engine_role: role, recorder?: true)
    Enum.map(children, fn %{start: {module, _function, _args}} -> module end)
  end

  # M94 §04: only the primary dials, and a call's rows live in memory.db, which a
  # device does not open; a candidate starts only what it keeps.
  test "a device and a candidate start no phone-call subtree" do
    assert FermixCore.PhoneCalls.Supervisor in modules(tree(:primary))
    refute FermixCore.PhoneCalls.Supervisor in modules(tree(:device))
    refute FermixCore.PhoneCalls.Supervisor in modules(full_tree(:candidate))
  end

  # M75 D5: the token file here is a retired copy and a realtime session calls a
  # provider with it, so a device starts neither.
  test "a device starts no realtime subtree and no token supervisor" do
    switched = [FermixCore.Realtime.Supervisor, FermixCore.Auth.TokenSupervisor]

    assert Role.children(switched, :primary) == switched
    assert Role.children(switched, :device) == []
  end

  describe "the children a switch gates" do
    setup do
      saved =
        for key <- [:open_loops, :memory, :skill_curation],
            do: {key, Application.fetch_env(:fermix_core, key)}

      on_exit(fn ->
        for {key, value} <- saved do
          case value do
            {:ok, value} -> Application.put_env(:fermix_core, key, value)
            :error -> Application.delete_env(:fermix_core, key)
          end
        end
      end)

      Application.put_env(:fermix_core, :open_loops, enabled: true)
      Application.put_env(:fermix_core, :memory, enabled: true)
      Application.put_env(:fermix_core, :skill_curation, enabled: true)
      :ok
    end

    test "are started for the primary and left out for a device" do
      gated =
        CoreApplication.maybe_open_loops_children() ++
          CoreApplication.maybe_skill_curation_scheduler() ++
          [FermixCore.Cues.Supervisor]

      assert modules(gated) == [
               FermixCore.OpenLoops.Scheduler,
               FermixCore.OpenLoops.CheckInSupervisor,
               FermixCore.SkillCuration.Scheduler,
               FermixCore.Cues.Supervisor
             ]

      assert Role.children(gated, :primary) == gated
      assert Role.children(gated, :device) == []
    end
  end
end
