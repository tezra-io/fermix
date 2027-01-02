defmodule FermixCore.Harness.LedgerTest do
  # async: false — establishes a known `[fermix_core.harness]` app-env baseline
  # (`max_active`) so the admission-capacity assertions do not read leaked global
  # env, and restores it on exit (hermetic-config discipline).
  use ExUnit.Case, async: false

  alias FermixCore.Coding.Executor.Preset
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Harness.Ledger
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.Workspace
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  setup do
    prev_harness = Application.get_env(:fermix_core, :harness)
    Application.put_env(:fermix_core, :harness, max_active: 2)

    unique = System.unique_integer([:positive])
    db_path = Path.join(System.tmp_dir!(), "fermix-harness-ledger-#{unique}.db")
    repo_name = :"harness_ledger_repo_#{unique}"
    store = FermixTestSupport.CodingStore.start!()

    start_supervised!(
      {Repo, name: repo_name, enabled: true, coding_store: store, database_path: db_path}
    )

    on_exit(fn ->
      case prev_harness do
        nil -> Application.delete_env(:fermix_core, :harness)
        value -> Application.put_env(:fermix_core, :harness, value)
      end

      Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], fn path ->
        FermixTestSupport.SafeRm.rm(path)
      end)
    end)

    %{repo: repo_name, db_path: db_path, store_path: :sys.get_state(store).path}
  end

  test "loss of the authority marker blocks admission but preserves the home history", ctx do
    assert {:ok, run} = Ledger.admit(base_attrs(), server: ctx.repo)
    assert {:ok, _} = Ledger.terminalize(run.id, "completed", %{}, server: ctx.repo)
    assert {:ok, db} = Exqlite.Sqlite3.open(ctx.db_path)

    try do
      assert :ok = Exqlite.Sqlite3.execute(db, "DELETE FROM coding_ledger_fence")
    after
      :ok = Exqlite.Sqlite3.close(db)
    end

    assert {:error, :missing_ledger_marker} = Ledger.admit(base_attrs(), server: ctx.repo)
    assert {:ok, %{status: "completed"}} = Ledger.get(run.id, server: ctx.repo)
  end

  test "generate_id yields the hr_ + 12-hex shape" do
    id = Ledger.generate_id()
    assert id =~ ~r/^hr_[0-9a-f]{12}$/
    refute Ledger.generate_id() == Ledger.generate_id()
  end

  test "admit inserts a starting run with a generated id", %{repo: repo} do
    assert {:ok, run} = Ledger.admit(base_attrs(), server: repo)

    assert run.id =~ ~r/^hr_[0-9a-f]{12}$/
    assert run.status == "starting"
    assert run.vendor == "codex"
    assert run.rail == "local"
    assert run.lock_roots == ["/repo"]
    assert run.resumable == true
    assert run.delivery_status == "pending"
    assert run.delivery_attempts == 0
    assert run.framing_errors == 0
    assert run.artifact_truncated == false
    assert %DateTime{} = run.created_at
    assert is_nil(run.completed_at)

    assert {:ok, ^run} = Ledger.get(run.id, server: repo)
  end

  # The table takes any name, so the next harness needs no migration. The test build knows
  # three harnesses more than ship.
  test "a run of each known harness is admitted under its name", %{repo: repo} do
    for harness <- Harnesses.all() do
      assert {:ok, run} = Ledger.admit(base_attrs(%{vendor: harness.name()}), server: repo)
      assert run.vendor == harness.name()
      assert {:ok, ^run} = Ledger.get(run.id, server: repo)
      assert {:ok, _ended} = Ledger.terminalize(run.id, "completed", %{}, server: repo)
    end
  end

  # A name a row may still hold is no harness to start either.
  test "a run that names no known harness is refused before it claims anything", ctx do
    for name <- ["paper-none", "codex_cloud", ""] do
      assert {:error, {:unknown_harness, ^name}} =
               Ledger.admit(base_attrs(%{vendor: name}), server: ctx.repo)
    end

    assert {:ok, []} = Ledger.list(%{}, server: ctx.repo)
    assert count(ctx.db_path, "coding_routes") == 0

    for table <- ~w(coding_runs coding_requests coding_reservations coding_writes),
        do: assert({table, count(ctx.store_path, table)} == {table, 0})
  end

  test "continuation_depth defaults to 0 and round-trips a launched chain depth", %{repo: repo} do
    assert {:ok, plain} = Ledger.admit(base_attrs(), server: repo)
    assert plain.continuation_depth == 0

    # A distinct lock root: the first row is still active and holds "/repo".
    attrs =
      base_attrs(%{
        continuation_depth: 2,
        worktree_root: "/repo-continued",
        lock_roots: ["/repo-continued"]
      })

    assert {:ok, continued} = Ledger.admit(attrs, server: repo)
    assert continued.continuation_depth == 2
    assert {:ok, %{continuation_depth: 2}} = Ledger.get(continued.id, server: repo)
  end

  # A run started by a finished run's follow-up turn names that run, so the
  # access gate lets each finished run continue as one run. The link lives in a
  # table of its own, never a `harness_runs` column: an older engine reads
  # those rows positionally, and must still read them after a rollback.
  test "an admitted child names the run it continued, beside its row", %{repo: repo} do
    assert {:ok, parent} = Ledger.admit(base_attrs(), server: repo)

    attrs = continued(parent.id, "/repo-continued")
    assert {:ok, child} = Ledger.admit(attrs, server: repo)

    assert {:ok, [child_id]} = Ledger.children(parent.id, server: repo)
    assert child_id == child.id
    assert {:ok, []} = Ledger.children(child.id, server: repo)
    refute Map.has_key?(child, :continued_from_run_id)
  end

  # The one-child check runs inside the admit, so two chained launches cannot
  # both pass it. A run not flagged as the chain's next (a blocked
  # row) is admitted whatever the parent already has.
  test "a sole continuation is refused once its run has a child", %{repo: repo} do
    assert {:ok, parent} = Ledger.admit(base_attrs(), server: repo)
    assert {:ok, _done} = Ledger.terminalize(parent.id, "completed", %{}, server: repo)
    assert {:ok, child} = Ledger.admit(continued(parent.id, "/repo-a"), server: repo)
    assert {:ok, _done} = Ledger.terminalize(child.id, "completed", %{}, server: repo)

    sole = Map.put(continued(parent.id, "/repo-b"), :sole_continuation, true)
    assert {:error, {:already_continued, parent_id}} = Ledger.admit(sole, server: repo)
    assert parent_id == parent.id
    assert {:ok, [_only]} = Ledger.children(parent.id, server: repo)

    assert {:ok, _other} = Ledger.admit(continued(parent.id, "/repo-c"), server: repo)
  end

  test "admit keeps a caller-pinned id", %{repo: repo} do
    attrs = Map.put(base_attrs(), :id, "hr_deadbeef0001")
    assert {:ok, run} = Ledger.admit(attrs, server: repo)
    assert run.id == "hr_deadbeef0001"
  end

  test "the nested-cwd race admits exactly one of two overlapping roots", %{repo: repo} do
    # ExUnit runs from the app dir; derive the umbrella worktree root, then two
    # sibling app dirs beneath it.
    assert {:ok, worktree_root} = Workspace.lock_root(File.cwd!(), supervised: false)
    cwd_a = Path.join(worktree_root, "apps/fermix_core")
    cwd_b = Path.join(worktree_root, "apps/fermix_web")

    assert {:ok, root_a} = Workspace.lock_root(cwd_a, supervised: false)
    assert {:ok, root_b} = Workspace.lock_root(cwd_b, supervised: false)

    # Two sibling app dirs of one worktree collapse onto the same lock root.
    assert root_a == root_b

    attrs_a = %{base_attrs() | worktree_root: root_a, lock_roots: [root_a], cwd: cwd_a}
    attrs_b = %{base_attrs() | worktree_root: root_b, lock_roots: [root_b], cwd: cwd_b}

    task_a = Task.async(fn -> Ledger.admit(attrs_a, server: repo) end)
    task_b = Task.async(fn -> Ledger.admit(attrs_b, server: repo) end)

    results = [Task.await(task_a, 5_000), Task.await(task_b, 5_000)]

    oks = for {:ok, run} <- results, do: run
    locked = for {:error, reason} <- results, do: reason

    assert length(oks) == 1
    assert locked == [{:workspace_locked, root_a}]
  end

  test "admission refuses a lock root already held by an active run", %{repo: repo} do
    assert {:ok, _a} = Ledger.admit(base_attrs(%{lock_roots: ["/repo"]}), server: repo)

    assert {:error, {:workspace_locked, "/repo"}} =
             Ledger.admit(base_attrs(%{lock_roots: ["/repo"]}), server: repo)
  end

  test "admission enforces max_active across distinct roots", %{repo: repo} do
    assert {:ok, _a} =
             Ledger.admit(base_attrs(%{lock_roots: ["/ra"], worktree_root: "/ra"}), server: repo)

    assert {:ok, _b} =
             Ledger.admit(base_attrs(%{lock_roots: ["/rb"], worktree_root: "/rb"}), server: repo)

    assert {:error, :max_active} =
             Ledger.admit(base_attrs(%{lock_roots: ["/rc"], worktree_root: "/rc"}), server: repo)
  end

  test "terminalize releases the lock and frees capacity", %{repo: repo} do
    assert {:ok, a} =
             Ledger.admit(base_attrs(%{lock_roots: ["/r1"], worktree_root: "/r1"}), server: repo)

    assert {:ok, _b} =
             Ledger.admit(base_attrs(%{lock_roots: ["/r2"], worktree_root: "/r2"}), server: repo)

    # At capacity (2) and /r1 is held.
    assert {:error, :max_active} =
             Ledger.admit(base_attrs(%{lock_roots: ["/r3"], worktree_root: "/r3"}), server: repo)

    assert {:ok, terminal} =
             Ledger.terminalize(a.id, "completed", %{exit_code: 0}, server: repo)

    assert terminal.status == "completed"
    assert terminal.exit_code == 0
    assert %DateTime{} = terminal.completed_at

    # Capacity freed AND the /r1 lock released.
    assert {:ok, _c} =
             Ledger.admit(base_attrs(%{lock_roots: ["/r1"], worktree_root: "/r1"}), server: repo)
  end

  test "a second terminalize returns already_terminal", %{repo: repo} do
    assert {:ok, run} = Ledger.admit(base_attrs(), server: repo)

    assert {:ok, _} =
             Ledger.terminalize(run.id, "failed", %{reason: "exit_2", exit_code: 2}, server: repo)

    assert {:error, :already_terminal} =
             Ledger.terminalize(run.id, "completed", %{}, server: repo)
  end

  test "terminalize of an unknown run returns not_found", %{repo: repo} do
    assert {:error, :not_found} =
             Ledger.terminalize("hr_000000000000", "completed", %{}, server: repo)
  end

  test "terminalize refuses a non-terminal target status", %{repo: repo} do
    assert {:ok, run} = Ledger.admit(base_attrs(), server: repo)

    # "polling" is an ACTIVE status: terminalizing to it would leave the run
    # active (still holding its lock + capacity) with completed_at set.
    assert {:error, {:invalid_terminal_status, "polling"}} =
             Ledger.terminalize(run.id, "polling", %{}, server: repo)

    # The row is untouched: still active, still holding its lock.
    assert {:ok, [only]} = Ledger.active_runs(server: repo)
    assert only.id == run.id
    assert only.status == "starting"
  end

  test "admit refuses a status other than starting", %{repo: repo} do
    assert {:error, {:invalid_admit_status, "completed"}} =
             Ledger.admit(base_attrs(%{status: "completed"}), server: repo)

    assert {:ok, none} = Ledger.active_runs(server: repo)
    assert none == []
  end

  test "record_progress cannot resurrect a terminal row to an active status", %{repo: repo} do
    assert {:ok, run} = Ledger.admit(base_attrs(), server: repo)
    assert {:ok, _} = Ledger.terminalize(run.id, "completed", %{exit_code: 0}, server: repo)

    # :status is refused on the generic update path — the only legitimate status
    # writer is terminalize. A resurrection attempt fails loud without silently
    # flipping the terminal row back to active (which would re-acquire its lock).
    assert {:error, :status_not_updatable} =
             Ledger.record_progress(run.id, %{status: "running"}, server: repo)

    assert {:ok, reloaded} = Ledger.get(run.id, server: repo)
    assert reloaded.status == "completed"
    assert {:ok, []} = Ledger.active_runs(server: repo)
  end

  test "records vendor session id and material progress", %{repo: repo} do
    assert {:ok, run} = Ledger.admit(base_attrs(), server: repo)

    assert {:ok, _} = Ledger.record_session(run.id, "codex-sess-abc", server: repo)

    at = ~U[2026-07-19 12:00:00Z]

    assert {:ok, _} =
             Ledger.record_progress(run.id, %{first_event_at: at, last_event_at: at},
               server: repo
             )

    assert {:ok, reloaded} = Ledger.get(run.id, server: repo)
    assert reloaded.vendor_session_id == "codex-sess-abc"
    assert DateTime.compare(reloaded.first_event_at, at) == :eq
    assert DateTime.compare(reloaded.last_event_at, at) == :eq
  end

  test "active_runs lists only active rows", %{repo: repo} do
    assert {:ok, a} =
             Ledger.admit(base_attrs(%{lock_roots: ["/ra"], worktree_root: "/ra"}), server: repo)

    assert {:ok, b} =
             Ledger.admit(base_attrs(%{lock_roots: ["/rb"], worktree_root: "/rb"}), server: repo)

    assert {:ok, active} = Ledger.active_runs(server: repo)
    assert Enum.map(active, & &1.id) |> Enum.sort() == Enum.sort([a.id, b.id])

    assert {:ok, _} = Ledger.terminalize(a.id, "completed", %{}, server: repo)

    assert {:ok, [only]} = Ledger.active_runs(server: repo)
    assert only.id == b.id
  end

  test "pending_deliveries excludes an admitted-but-active run", %{repo: repo} do
    now = ~U[2026-07-19 15:00:00Z]

    # An active run is born with delivery_status 'pending' but has produced no
    # result to deliver — only terminal rows are pending deliveries (§12.3). It
    # must not surface, or the DeliveryWorker would deliver an unfinished run.
    assert {:ok, run} = Ledger.admit(base_attrs(), server: repo)

    assert {:ok, pending} = Ledger.pending_deliveries(now, server: repo)
    refute run.id in Enum.map(pending, & &1.id)

    # Once terminal it becomes a pending delivery.
    assert {:ok, _} = Ledger.terminalize(run.id, "completed", %{}, server: repo)
    assert {:ok, after_term} = Ledger.pending_deliveries(now, server: repo)
    assert run.id in Enum.map(after_term, & &1.id)
  end

  test "pending_deliveries surfaces undelivered runs and mark_delivery clears them", %{repo: repo} do
    now = ~U[2026-07-19 15:00:00Z]

    assert {:ok, run} = Ledger.admit(base_attrs(), server: repo)
    assert {:ok, _} = Ledger.terminalize(run.id, "completed", %{}, server: repo)

    assert {:ok, pending} = Ledger.pending_deliveries(now, server: repo)
    assert run.id in Enum.map(pending, & &1.id)

    assert {:ok, delivered} =
             Ledger.mark_delivery(
               run.id,
               %{delivery_status: "delivered", delivery_attempts: 1, delivered_at: now},
               server: repo
             )

    assert delivered.delivery_status == "delivered"
    assert delivered.delivery_attempts == 1
    assert %DateTime{} = delivered.delivered_at

    assert {:ok, still_pending} = Ledger.pending_deliveries(now, server: repo)
    refute run.id in Enum.map(still_pending, & &1.id)
  end

  test "pending_deliveries honors next_delivery_at scheduling", %{repo: repo} do
    now = ~U[2026-07-19 15:00:00Z]
    future = ~U[2026-07-19 16:00:00Z]

    assert {:ok, run} = Ledger.admit(base_attrs(), server: repo)
    assert {:ok, _} = Ledger.terminalize(run.id, "failed", %{reason: "timeout"}, server: repo)

    assert {:ok, _} =
             Ledger.mark_delivery(run.id, %{delivery_attempts: 1, next_delivery_at: future},
               server: repo
             )

    # Backoff not yet due.
    assert {:ok, none} = Ledger.pending_deliveries(now, server: repo)
    refute run.id in Enum.map(none, & &1.id)

    # Due once the clock reaches the scheduled time.
    assert {:ok, due} = Ledger.pending_deliveries(future, server: repo)
    assert run.id in Enum.map(due, & &1.id)
  end

  # GAP3-1: the admission fingerprint rides the admitted row, the terminal write
  # records what changed, and an unresolved change stays listed until cleared.
  test "vendor config fingerprint, changes and clearance round-trip", %{repo: repo} do
    fingerprint = %{"/repo" => %{".mcp.json" => "sha256:aa"}}
    change = %{"before" => nil, "after" => "sha256:bb", "commit_clears" => true}
    changes = %{"/repo" => %{".claude/settings.local.json" => change}}

    assert {:ok, run} = Ledger.admit(base_attrs(%{vendor_config: fingerprint}), server: repo)
    assert run.vendor_config == fingerprint
    assert run.vendor_config_changes == nil
    assert {:ok, []} = Ledger.unresolved_vendor_config(server: repo)

    assert {:ok, done} =
             Ledger.terminalize(run.id, "completed", %{vendor_config_changes: changes},
               server: repo
             )

    assert done.vendor_config_changes == changes
    assert {:ok, [%{id: id}]} = Ledger.unresolved_vendor_config(server: repo)
    assert id == run.id

    assert {:ok, store} = Repo.coding(:store, server: repo)
    pending = {:config_review, {:checks, "/repo"}}
    assert {:ok, [%{"operation" => ^id}]} = MachineStore.operation(pending, server: store)
    assert {:ok, cleared} = Ledger.clear_vendor_config(run.id, server: repo)
    assert %DateTime{} = cleared.vendor_config_cleared_at
    assert {:ok, []} = Ledger.unresolved_vendor_config(server: repo)
    assert {:ok, []} = MachineStore.operation(pending, server: store)
  end

  describe "a change to the startup files moves the row of each session there" do
    setup ctx do
      assert {:ok, store} = Repo.coding(:store, server: ctx.repo)
      # Where the apps of an engine listen, which no test build starts.
      start_supervised!({Registry, keys: :duplicate, name: FermixCore.Coding.Registry})
      assert {:ok, executor} = MachineStore.operation(:executor_id, server: store)
      Map.merge(ctx, %{store: store, executor: executor})
    end

    test "which every app that lists one is told as it waits and as it stops, and no other",
         ctx do
      for {home, dir, told} <- [
            {"orchard", "/repo", 1},
            {"press", "/repo", 1},
            {"cellar", "/repo-2", 0}
          ] do
        app = listing!(ctx, home, dir)
        assert {home, heard(ctx)} == {home, 0}
        id = ended_with!(ctx, changes("/repo"))
        assert {home, heard(ctx), waits?(ctx, app)} == {home, told, told == 1}

        # The owner's confirm, and once more, which moves nothing.
        assert {:ok, _} = Ledger.clear_vendor_config(id, server: ctx.repo)
        assert {home, heard(ctx), waits?(ctx, app)} == {home, told, false}
        assert {:ok, _} = Ledger.clear_vendor_config(id, server: ctx.repo)
        assert {home, heard(ctx)} == {home, 0}
        :ok = Registry.unregister(FermixCore.Coding.Registry, {:index, home, "owner"})
      end
    end

    test "which nobody is told where nothing changed, or where the run's end was not kept",
         ctx do
      app = listing!(ctx, "orchard", "/repo")
      ended_with!(ctx, nil)
      assert {:ok, run} = Ledger.admit(base_attrs(), server: ctx.repo)
      # One folder by two names, each with a change of its own.
      two = Map.put(changes("/repo"), "/repo/../repo", %{".mcp.json" => %{}})
      fields = %{vendor_config_changes: two}

      assert {:error, :ambiguous_config} =
               Ledger.terminalize(run.id, "completed", fields, server: ctx.repo)

      assert {heard(ctx), waits?(ctx, app)} == {0, false}
    end

    # Nobody had looked at what it left. Its folder is inside the one that the run is to work
    # in, and the list has no session in that one.
    test "which they are told once as a run's admission finds what a lost Code turn left",
         ctx do
      {dir, app} = left_by_lost_turn!(ctx)
      attrs = base_attrs(%{cwd: dir, worktree_root: dir, lock_roots: [dir]})
      assert {heard(ctx), waits?(ctx, app)} == {0, false}
      assert {:error, :vendor_config_changed} = Ledger.admit(attrs, server: ctx.repo)
      assert {heard(ctx), waits?(ctx, app)} == {1, true}
      assert {:error, :vendor_config_changed} = Ledger.admit(attrs, server: ctx.repo)
      assert heard(ctx) == 0
    end

    test "which they are told as a preset's start finds that", ctx do
      {dir, app} = left_by_lost_turn!(ctx)
      Application.put_env(:fermix_core, :harness, approved: true, enabled: true)
      preset = %{name: "codex", timeout_ms: 30_000}
      asked = %{coding_repo: ctx.repo}

      assert {:error, :vendor_config_changed} =
               Preset.run(preset, "/bin/echo", ["hello"], dir, [], asked)

      assert {heard(ctx), waits?(ctx, app)} == {1, true}
    end
  end

  # A Code turn of another home got lost in `web`, where it changed what a harness starts from
  # and an app's list has a session. Gives the folder around it, and that app.
  defp left_by_lost_turn!(ctx) do
    dir = SafeRm.make_tmp_dir!("harness-ledger-lost")
    on_exit(fn -> SafeRm.rm_rf!(dir) end)
    File.mkdir_p!(Path.join(dir, "web"))
    {:ok, [dir, web]} = Workspace.physical_roots([dir, Path.join(dir, "web")])
    app = listing!(ctx, "press", web)
    :ok = CodingStore.lose_turn!(ctx.store, "orchard", web)
    File.write!(Path.join(web, ".mcp.json"), "{}")
    {dir, app}
  end

  defp changes(dir) do
    change = %{"before" => nil, "after" => "sha256:bb", "commit_clears" => true}
    %{dir => %{".claude/settings.local.json" => change}}
  end

  # A run in `/repo` to its end, which leaves `changes`.
  defp ended_with!(ctx, changes) do
    assert {:ok, run} = Ledger.admit(base_attrs(), server: ctx.repo)
    fields = %{vendor_config_changes: changes}
    assert {:ok, _} = Ledger.terminalize(run.id, "completed", fields, server: ctx.repo)
    run.id
  end

  # The app of another home that this computer works for, whose one session is in `dir`.
  defp listing!(ctx, home, dir) do
    source = %{home: home, owner: "owner", vendor: "codex", account_id: "a", generation: "p"}
    source = Map.put(source, :executor_id, ctx.executor)
    found = %{native_id: "native-" <> home, source: "cli", title: "Count the pears"}
    place = %{cwd: dir, root: dir, folder_id: "folder", project_id: "project"}
    row = found |> Map.merge(place) |> Map.put(:updated_at, 1_765_432_100)
    assert {:ok, :active} = catalog(ctx, {:activate, source})
    assert {:ok, 1} = catalog(ctx, {:delta, source, [row]})
    assert {:ok, :approved} = catalog(ctx, {:grant, source, "folder", 1})
    {:ok, _} = Registry.register(FermixCore.Coding.Registry, {:index, home, "owner"}, :phone)
    source
  end

  defp waits?(ctx, app) do
    assert {:ok, %{rows: [row]}} = catalog(ctx, {:list, app, %{}})
    row.restriction == "vendor_config_changed"
  end

  defp catalog(ctx, op), do: MachineStore.operation({:catalog, op}, server: ctx.store)

  # How often the list of the test's app was told to be read again.
  defp heard(%{executor: id} = ctx) do
    receive do
      {:coding_index, ^id} -> 1 + heard(ctx)
    after
      0 -> 0
    end
  end

  test "clearing an unknown run is not_found", %{repo: repo} do
    assert {:error, :not_found} = Ledger.clear_vendor_config("hr_000000000000", server: repo)
  end

  test "list filters by an allowlisted column", %{repo: repo} do
    assert {:ok, _a} =
             Ledger.admit(base_attrs(%{lock_roots: ["/ra"], worktree_root: "/ra"}), server: repo)

    assert {:ok, b} =
             Ledger.admit(
               base_attrs(%{lock_roots: ["/rb"], worktree_root: "/rb", vendor: "claude"}),
               server: repo
             )

    assert {:ok, [only]} = Ledger.list(%{vendor: "claude"}, server: repo)
    assert only.id == b.id
  end

  defp base_attrs(overrides \\ %{}) do
    Map.merge(
      %{
        vendor: "codex",
        rail: "local",
        status: "starting",
        cwd: "/repo/apps/core",
        worktree_root: "/repo",
        lock_roots: ["/repo"],
        artifacts_dir: "/repo/.fermix/artifacts/run",
        origin_kind: "chat",
        origin_session_id: "main-1",
        delivery_mode: "reply"
      },
      overrides
    )
  end

  defp continued(parent_id, root) do
    base_attrs(%{continued_from_run_id: parent_id, worktree_root: root, lock_roots: [root]})
  end

  defp count(path, table) do
    {:ok, db} = Exqlite.Sqlite3.open(path)

    try do
      {:ok, stmt} = Exqlite.Sqlite3.prepare(db, "SELECT COUNT(*) FROM #{table}")
      {:ok, [[count]]} = Exqlite.Sqlite3.fetch_all(db, stmt)
      :ok = Exqlite.Sqlite3.release(db, stmt)
      count
    after
      :ok = Exqlite.Sqlite3.close(db)
    end
  end
end
