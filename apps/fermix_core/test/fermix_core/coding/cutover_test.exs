defmodule FermixCore.Coding.CutoverTest do
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias FermixCore.Coding.Home.Cutover
  alias FermixCore.Coding.Store.OneShot
  alias FermixCore.Harness.Ledger
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Home.Epoch
  alias FermixCore.Memory.Repo
  alias FermixCore.StoreSql, as: DB
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  setup do
    home = SafeRm.make_tmp_dir!("ledger-cutover")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    file = MachineStore.path(home)
    db = Path.join(home, "memory.db")
    store = start_supervised!({MachineStore, name: nil, path: file, open?: true})

    repo =
      start_supervised!({Repo, name: nil, enabled: true, database_path: db, coding_store: store})

    %{repo: repo, db: db, store: store, local: file}
  end

  defp with_conn(file, fun) do
    {:ok, conn} = Sqlite3.open(file, mode: :readwrite)

    try do
      fun.(conn)
    after
      :ok = Sqlite3.close(conn)
    end
  end

  defp seed(ctx) do
    with_conn(ctx.db, fn conn ->
      sql = """
      INSERT INTO harness_runs(id,vendor,rail,status,cwd,worktree_root,lock_roots_json,artifacts_dir,
        origin_kind,origin_session_id,delivery_mode,vendor_session_id)
      VALUES('old','claude','local','completed','/a','/a','["/a"]','/tmp/a','chat','s1','reply','native1'),
        ('busy','codex','local','running','/b','/b','["/b"]','/tmp/b','chat','s2','reply','native2');
      """

      assert :ok = Sqlite3.execute(conn, sql)
    end)

    assert :ok =
             MachineStore.put_mark(
               "claude",
               %{run_id: "old", marked_at: ~U[2026-01-01 00:00:00Z]},
               server: ctx.store
             )
  end

  defp attrs(id) do
    %{
      id: id,
      vendor: "codex",
      rail: "local",
      status: "starting",
      cwd: "/checkout",
      worktree_root: "/checkout",
      lock_roots: ["/checkout"],
      artifacts_dir: "/artifacts",
      origin_kind: "chat",
      origin_session_id: "main",
      delivery_mode: "reply"
    }
  end

  defp code_claim(home) do
    %{
      actor: "phone",
      home: home,
      source: :code,
      roots: ["/checkout/web"],
      generation: "gen",
      holder: "thread",
      request_id: "req1",
      action: "start",
      digest: "digest",
      expected_rev: 0,
      limit: 1
    }
  end

  test "a chat's run and a preset cannot reserve the same root in either order", ctx do
    opts = [server: ctx.repo]
    assert {:ok, %{home: home}} = Cutover.ensure(opts)
    # A writer the product frees by name: a preset's, finished below.
    claim = %{code_claim(home) | action: "preset", source: :one_shot}

    assert {:ok, _} = Ledger.admit(attrs("chat1"), opts)

    assert {:error, {:workspace_locked, _}} =
             MachineStore.operation({:reserve, claim}, server: ctx.store)

    assert {:ok, _} = Ledger.terminalize("chat1", "completed", %{}, opts)
    assert {:ok, {:new, "thread"}} = MachineStore.operation({:reserve, claim}, server: ctx.store)
    assert {:error, {:workspace_locked, _}} = Ledger.admit(attrs("chat2"), opts)
    assert {:error, :not_found} = Ledger.get("chat2", opts)

    assert {:ok, :released} =
             MachineStore.operation({:finish_preset, "thread", "gen"}, server: ctx.store)

    assert {:ok, _} = Ledger.admit(attrs("chat3"), opts)
  end

  test "aliases and extra writable folders cannot claim another run's root", ctx do
    root = Path.dirname(ctx.db)
    real = Path.join(root, "checkout")
    link = Path.join(root, "alias")
    File.mkdir!(real)
    File.ln_s!(real, link)
    assert {:ok, %{home: home}} = Cutover.ensure(server: ctx.repo)
    assert {:ok, _} = Ledger.admit(%{attrs("alias") | lock_roots: [link]}, server: ctx.repo)
    claim = %{code_claim(home) | roots: [real], source: :one_shot}

    assert {:error, {:workspace_locked, _}} =
             MachineStore.operation({:reserve, claim}, server: ctx.store)
  end

  test "cutover reads the repository's own epoch and a claimed run keeps its executor", ctx do
    home = Path.dirname(ctx.db)
    assert :ok = Epoch.write(home, 17)
    opts = [server: ctx.repo]
    assert {:ok, _} = Ledger.admit(attrs("held"), opts)

    with_conn(ctx.db, fn conn ->
      assert {:ok, [[17]]} = DB.query_all(conn, "SELECT epoch FROM coding_ledger_fence", [])

      assert {:ok, [["main"]]} =
               DB.query_all(conn, "SELECT owner FROM coding_routes WHERE run_id='held'", [])
    end)

    File.write!(Epoch.path(home), "broken")
    assert {:error, {:invalid_epoch, _, _}} = Ledger.admit(attrs("other"), opts)
    assert {:ok, _} = Ledger.record_session("held", "original", opts)
    assert {:ok, _} = Ledger.mark_running("held", opts)
    assert {:ok, _} = Ledger.terminalize("held", "completed", %{}, opts)
  end

  test "a foreign receipt cannot redirect a live one-shot operation to this computer", ctx do
    opts = [server: ctx.repo]
    assert {:ok, _} = Ledger.admit(attrs("held"), opts)

    with_conn(ctx.db, fn conn ->
      assert :ok =
               DB.execute(
                 conn,
                 "UPDATE coding_routes SET executor_id='other' WHERE run_id='held'",
                 []
               )
    end)

    assert {:error, :executor_changed} = Ledger.record_session("held", "misdirected", opts)
    assert {:error, :executor_changed} = Ledger.terminalize("held", "completed", %{}, opts)
    assert {:ok, %{vendor_session_id: nil, status: "starting"}} = Ledger.get("held", opts)
  end

  test "only the originating chat can resume a completed one-shot thread after adoption", ctx do
    opts = [server: ctx.repo]
    assert {:ok, _} = Ledger.admit(attrs("chat1"), opts)
    assert {:ok, _} = Ledger.record_session("chat1", "native1", opts)
    assert {:ok, _} = Ledger.terminalize("chat1", "completed", %{}, opts)
    assert {:ok, :adopted} = MachineStore.operation(:adopt, server: ctx.store)
    assert {:ok, "native1"} = Ledger.resolve_resume(attrs("other"), :latest, opts)
    assert {:ok, "native1"} = Ledger.resolve_resume(attrs("other"), "native1", opts)
    other = %{attrs("other") | origin_session_id: "guest"}
    assert {:error, :resume_not_owned} = Ledger.resolve_resume(other, "native1", opts)
    assert {:error, :resume_not_owned} = Ledger.resolve_resume(attrs("other"), "absent", opts)

    assert {:ok, :transferred} =
             MachineStore.operation({:transfer, "codex", "native1"}, server: ctx.store)

    assert {:error, :resume_not_owned} = Ledger.resolve_resume(attrs("other"), :latest, opts)

    assert {:error, :resume_not_owned} =
             Ledger.admit(Map.put(attrs("other"), :resume, "native1"), opts)
  end

  test "an unresolved change from a pre-Code job remains blocked after handoff", ctx do
    seed(ctx)

    prior = %{
      "/checkout" => %{
        ".mcp.json" => %{"before" => nil, "after" => "sha256:new", "commit_clears" => false}
      }
    }

    with_conn(ctx.db, fn conn ->
      assert :ok =
               DB.execute(
                 conn,
                 "UPDATE harness_runs SET vendor_config_changes_json=? WHERE id='old'",
                 [Jason.encode!(prior)]
               )
    end)

    assert {:ok, %{home: home}} = Cutover.ensure(server: ctx.repo)

    assert {:error, :vendor_config_changed} =
             MachineStore.operation({:reserve, %{code_claim(home) | roots: ["/checkout"]}},
               server: ctx.store
             )
  end

  test "a changed one-shot startup file cannot be loaded by a later Code session", ctx do
    opts = [server: ctx.repo]
    assert {:ok, %{home: home}} = Cutover.ensure(opts)
    assert {:ok, _} = Ledger.admit(attrs("origin"), opts)

    files = %{
      "/checkout" => %{
        ".mcp.json" => %{"before" => nil, "after" => "sha256:new", "commit_clears" => false}
      }
    }

    assert {:ok, _} =
             Ledger.terminalize("origin", "completed", %{vendor_config_changes: files}, opts)

    assert {:error, :vendor_config_changed} =
             MachineStore.operation({:reserve, %{code_claim(home) | roots: ["/checkout"]}},
               server: ctx.store
             )
  end

  for {how, file, answer} <- [
        {"left the settings alone", nil, :admitted},
        {"changed the settings", ".mcp.json", :refused}
      ] do
    test "a chat's run after a lost Code turn that #{how} is #{answer}", ctx do
      opts = [server: ctx.repo]
      assert {:ok, %{home: home}} = Cutover.ensure(opts)
      root = SafeRm.make_tmp_dir!("lost-turn")
      on_exit(fn -> SafeRm.rm_rf!(root) end)
      :ok = CodingStore.lose_turn!(ctx.store, home, root)
      if unquote(file), do: File.write!(Path.join(root, unquote(file)), "{}")

      run = %{attrs("chat") | cwd: root, worktree_root: root, lock_roots: [root]}

      case unquote(answer) do
        :admitted -> assert {:ok, %{status: "starting"}} = Ledger.admit(run, opts)
        :refused -> assert {:error, :vendor_config_changed} = Ledger.admit(run, opts)
      end
    end
  end

  test "the home keeps delivery and the machine alone holds active roots and native identities",
       ctx do
    seed(ctx)
    assert {:ok, %{store: store, executor_id: id}} = Cutover.ensure(server: ctx.repo)
    assert store == ctx.store
    assert {:ok, %{executor_id: ^id}} = Cutover.ensure(server: ctx.repo)
    assert {:ok, %{"claude" => %{run_id: "old"}}} = MachineStore.marks(server: store)
    assert {:ok, [%{id: "old"}]} = Ledger.pending_deliveries(DateTime.utc_now(), server: ctx.repo)
    assert {:ok, [%{id: "busy"}]} = Ledger.active_runs(server: ctx.repo)

    with_conn(ctx.local, fn conn ->
      assert {:ok, [["busy", "native2"], ["old", "native1"]]} =
               DB.query_all(conn, "SELECT run_id,native_id FROM coding_runs ORDER BY run_id", [])

      assert {:ok, [["/b", "busy"]]} =
               DB.query_all(conn, "SELECT root,holder FROM coding_writes", [])

      assert {:ok, [[2]]} = DB.query_all(conn, "SELECT rows FROM coding_ledger_imports", [])
    end)

    with_conn(ctx.db, fn conn ->
      assert {:ok, [[2]]} = DB.query_all(conn, "SELECT count(*) FROM coding_routes", [])
      assert {:error, _} = Sqlite3.execute(conn, "SELECT * FROM coding_reservations")
      assert {:error, _} = Sqlite3.execute(conn, "DELETE FROM coding_legacy_runs")
    end)
  end

  test "a stop before and after the owner commit resumes the handoff without duplicating a writer",
       ctx do
    seed(ctx)
    assert {:ok, id} = MachineStore.operation(:executor_id, server: ctx.store)
    assert {:ok, plan} = Repo.coding({:prepare, id, 1}, server: ctx.repo)
    assert plan.phase == "copying"
    assert {:ok, ^plan} = Repo.coding({:prepare, id, 1}, server: ctx.repo)
    assert {:ok, :imported} = MachineStore.operation({:import_ledger, plan}, server: ctx.store)
    assert {:ok, %{executor_id: ^id}} = Cutover.ensure(server: ctx.repo)
    assert {:ok, %{phase: "committed"}} = Repo.coding({:prepare, id, 1}, server: ctx.repo)
    assert {:error, :executor_changed} = Repo.coding({:prepare, "another", 1}, server: ctx.repo)
    assert {:ok, %{phase: "moved"}} = Repo.coding({:prepare, "another", 2}, server: ctx.repo)
    assert {:ok, [%{id: "busy"}]} = Ledger.active_runs(server: ctx.repo)
  end

  test "pending recovery pages past 128 claims without taking another executor's claims", ctx do
    opts = [server: ctx.repo, epoch: 1]
    assert {:ok, context} = Cutover.ensure(opts)
    other = %{context | executor_id: "foreign"}

    for n <- 0..138 do
      key = "pending-#{n}"
      source = if n == 0, do: other, else: context
      claim = OneShot.claim(attrs(key), context.home, 1)
      assert {:ok, :claimed} = Repo.coding({:claim_run, source, claim}, opts)
    end

    assert :ok = Ledger.recover_pending(opts)
    assert :ok = Ledger.recover_pending(opts)

    with_conn(ctx.db, fn conn ->
      assert {:ok, [["pending-0", "foreign"]]} =
               DB.query_all(
                 conn,
                 "SELECT run_id,executor_id FROM coding_routes WHERE state='pending'",
                 []
               )
    end)
  end

  test "restart settles an undispatched reservation and leaves no stale writer", ctx do
    opts = [server: ctx.repo]
    assert {:ok, context} = Cutover.ensure(opts)
    a = attrs("not_dispatched")
    claim = OneShot.claim(a, context.home, 1)
    assert {:ok, :claimed} = Repo.coding({:claim_run, context, claim}, opts)

    assert {:ok, :reserved} =
             MachineStore.operation({:one_shot, context.executor_id, {:start, a, claim}},
               server: ctx.store
             )

    assert {:error, {:workspace_locked, _}} = Ledger.admit(attrs("before"), opts)
    assert :ok = Ledger.recover_pending(opts)
    assert :ok = Ledger.recover_pending(opts)
    assert {:ok, _} = Ledger.admit(attrs("after"), opts)
    assert {:error, :not_found} = Ledger.get(a.id, opts)
  end

  test "a missing committed destination never creates a fresh authority", ctx do
    assert {:ok, _} = Cutover.ensure(server: ctx.repo)

    with_conn(ctx.local, fn conn ->
      assert :ok = Sqlite3.execute(conn, "DELETE FROM coding_ledger_imports")
    end)

    assert {:error, :missing_committed_ledger} = Cutover.ensure(server: ctx.repo)
  end

  test "root, receipt, delivery and origin are not double written when the machine is unavailable",
       ctx do
    assert {:ok, _} = Cutover.ensure(server: ctx.repo)
    :ok = stop_supervised(MachineStore)
    assert {:error, {:store_unavailable, :not_running}} = Cutover.ensure(server: ctx.repo)
    assert {:ok, []} = Ledger.list(%{}, server: ctx.repo)
  end
end
