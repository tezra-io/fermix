defmodule FermixCore.Coding.AdmissionTest do
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.SafeRm

  setup do
    home = SafeRm.make_tmp_dir!("code-admission")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    file = MachineStore.path(home)
    store = start_supervised!({MachineStore, name: nil, path: file, open?: true})
    %{db_path: file, store: store}
  end

  defp exec(store, op), do: MachineStore.operation(op, server: store)

  defp run(id, source, root, overrides \\ %{}) do
    Map.merge(
      %{
        holder: id,
        source: source,
        roots: [root],
        generation: "boot_1",
        actor: "phone_a",
        home: "home",
        request_id: "request_" <> id,
        digest: "digest_" <> id,
        action: "start",
        expected_rev: 0,
        limit: 1
      },
      overrides
    )
  end

  test "the executor is created once, stays local and survives a driver disappearing", ctx do
    assert {:ok, id} = exec(ctx.store, :executor_id)
    assert "ex_" <> suffix = id
    assert byte_size(suffix) >= 20
    :ok = stop_supervised(MachineStore)
    again = start_supervised!({MachineStore, name: nil, path: ctx.db_path})
    assert {:ok, ^id} = exec(again, :executor_id)
    assert {:ok, conn} = Sqlite3.open(ctx.db_path, mode: :readonly)

    try do
      for table <-
            ~w(coding_tasks coding_threads coding_sources coding_turns coding_reservations coding_changes coding_requests coding_runs coding_project_roots coding_briefs) do
        assert :ok = Sqlite3.execute(conn, "SELECT * FROM #{table} LIMIT 0")
      end

      assert {:error, _} = Sqlite3.execute(conn, "SELECT * FROM coding_routes LIMIT 0")
    after
      :ok = Sqlite3.close(conn)
    end
  end

  test "chat, Code and jobs share canonical roots but have independent capacity", %{store: s} do
    a = run("a", :code, "/repo", %{roots: ["/repo", "/extra"]})
    b = run("b", :one_shot, "/extra/lib")
    assert {:ok, {:new, "a"}} = exec(s, {:reserve, a})
    assert {:error, {:workspace_locked, "/extra/lib"}} = exec(s, {:reserve, b})
    assert {:ok, {:new, "b"}} = exec(s, {:reserve, %{b | roots: ["/repo2"]}})
    assert {:error, :max_active} = exec(s, {:reserve, run("c", :one_shot, "/c")})
    assert {:error, :code_capacity_full} = exec(s, {:reserve, run("d", :code, "/d")})
    assert {:ok, {:duplicate, "a"}} = exec(s, {:reserve, %{a | holder: "other"}})
    assert {:error, :request_conflict} = exec(s, {:reserve, %{a | digest: "changed"}})
  end

  test "a single racing claim wins a workspace in either order", %{store: s} do
    race = [run("a", :code, "/repo"), run("b", :one_shot, "/repo")]

    results =
      race |> Task.async_stream(&exec(s, {:reserve, &1}), timeout: 15_000) |> Enum.to_list()

    assert Enum.count(results, &match?({:ok, {:ok, {:new, _}}}, &1)) == 1
    assert {:ok, {:error, {:workspace_locked, "/repo"}}} in results
  end

  test "an uncertain outcome keeps the writer fenced across restart", ctx do
    a = run("a", :one_shot, "/repo/app")
    b = run("b", :code, "/repo")
    assert {:ok, {:new, _}} = exec(ctx.store, {:reserve, a})
    assert {:error, :stale_generation} = exec(ctx.store, {:release, "a", "prior"})
    assert {:ok, :fenced} = exec(ctx.store, {:fence, "a", "boot_1"})
    :ok = stop_supervised(MachineStore)
    again = start_supervised!({MachineStore, name: nil, path: ctx.db_path, open?: true})
    assert {:error, {:workspace_locked, "/repo"}} = exec(again, {:reserve, b})
    assert {:ok, :released} = exec(again, {:release, "a", "boot_1"})
    assert {:ok, {:new, "b"}} = exec(again, {:reserve, b})
  end

  test "planned restarts recheck writers, pause only new launches and notify on the last exit", %{
    store: s
  } do
    a = run("a", :code, "/repo")
    b = run("b", :one_shot, "/second")
    assert {:ok, first} = exec(s, :restart_snapshot)
    assert first.count == 0
    assert {:ok, {:new, _}} = exec(s, {:reserve, a})
    assert {:error, :writers_changed} = exec(s, {:restart, :defer, first.revision, self()})
    assert {:ok, %{count: 1} = active} = exec(s, :restart_snapshot)
    assert {:ok, :deferred} = exec(s, {:restart, :defer, active.revision, self()})
    assert {:error, :restart_pending} = exec(s, {:reserve, b})
    assert {:ok, :cancelled} = exec(s, {:restart, :cancel, active.revision, self()})
    assert {:ok, {:new, _}} = exec(s, {:reserve, b})
    assert {:ok, %{count: 2} = both} = exec(s, :restart_snapshot)
    assert {:ok, :deferred} = exec(s, {:restart, :defer, both.revision, self()})
    assert {:ok, :released} = exec(s, {:release, "b", "boot_1"})
    refute_received {:coding_drained, _}
    assert {:ok, :idle} = exec(s, {:idle, "a", "boot_1"})
    assert_receive {:coding_drained, revision}
    assert revision == both.revision
    assert {:error, :restart_pending} = exec(s, {:reserve, b})
  end

  test "dispatch binds the actual process group once, independently of the app and task token", %{
    store: s
  } do
    a = run("a", :code, "/repo")
    assert {:ok, {:new, _}} = exec(s, {:reserve, a})
    assert {:error, :stale_generation} = exec(s, {:dispatch, "a", "bad", "worker_1", 321})
    assert {:ok, :dispatching} = exec(s, {:dispatch, "a", "boot_1", "worker_1", 321})
    assert {:error, :stale_generation} = exec(s, {:dispatch, "a", "boot_1", "worker_2", 324})
    assert {:ok, %{count: 1} = active} = exec(s, :restart_snapshot)
    assert {:ok, :stopping} = exec(s, {:restart, :now, active.revision, self()})
    assert {:error, :restart_pending} = exec(s, {:reserve, run("b", :one_shot, "/other")})
  end

  test "a caller crash cannot release an active CLI before the exact process group exits", %{
    store: s
  } do
    claim = run("old", :one_shot, "/a")
    assert {:ok, {:new, _}} = exec(s, {:reserve, claim})
    assert {:ok, :dispatching} = exec(s, {:dispatch, "old", "boot_1", "worker_1", 321})
    assert {:ok, :fenced} = exec(s, {:release, "old", "boot_1"})
    other = run("other", :code, "/a")
    assert {:error, {:workspace_locked, "/a"}} = exec(s, {:reserve, other})
    assert {:error, :stale_generation} = exec(s, {:reaped, "old", "boot_1", "wrong", 321})
    assert {:error, :stale_generation} = exec(s, {:reaped, "old", "boot_1", "worker_1", 322})
    assert {:ok, :released} = exec(s, {:reaped, "old", "boot_1", "worker_1", 321})
    assert {:ok, {:new, "other"}} = exec(s, {:reserve, other})
  end

  test "idle frees roots only, release requires the matching generation", %{store: s} do
    a = run("a", :code, "/repo")
    b = run("b", :code, "/new")
    assert {:ok, {:new, _}} = exec(s, {:reserve, a})
    assert {:ok, :idle} = exec(s, {:idle, "a", "boot_1"})
    assert {:ok, {:new, _}} = exec(s, {:reserve, run("x", :one_shot, "/repo")})
    assert {:error, {:workspace_locked, "/repo"}} = exec(s, {:reserve, %{b | roots: ["/repo"]}})
    assert {:ok, {:unload, "a", "boot_1"}} = exec(s, {:reserve, b})
    assert {:error, :code_capacity_full} = exec(s, {:reserve, b})
    assert {:error, :stale_generation} = exec(s, {:release, "a", "old"})
    assert {:ok, :released} = exec(s, {:release, "a", "boot_1"})
    assert {:ok, {:new, "b"}} = exec(s, {:reserve, b})
  end
end
