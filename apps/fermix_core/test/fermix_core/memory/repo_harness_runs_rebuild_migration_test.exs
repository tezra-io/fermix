defmodule FermixCore.Memory.RepoHarnessRunsRebuildMigrationTest do
  # Migration 91 (M135 Stage 2): the table of the runs a chat or a job started
  # takes the name of any harness, where it listed those it was made for, and a
  # third rail, `code`. A list goes only by making the table again, so the test
  # lays down the table as the migrations before 91 left it, with its rows, and
  # opens the store.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Exqlite.Sqlite3
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.SafeRm

  @version 91

  # What migration 35 appended, which `Repo.harness_runs_schema_sql/0` stops before.
  @startup_file_columns """
  ALTER TABLE harness_runs ADD COLUMN vendor_config_json TEXT;
  ALTER TABLE harness_runs ADD COLUMN vendor_config_changes_json TEXT;
  ALTER TABLE harness_runs ADD COLUMN vendor_config_cleared_at TEXT;
  """

  @statuses ~w(starting submitting running polling completed failed blocked cancelled interrupted)
  @columns ~w(id vendor rail status reason cwd worktree_root lock_roots_json artifacts_dir
              resumable vendor_session_id exit_code framing_errors artifact_truncated usage_json
              diagnostics_tail origin_kind origin_session_id parent_job_id delivery_mode platform
              destination thread send_opts_json delivery_status delivery_attempts next_delivery_at
              last_delivery_error task_id task_url next_poll_at poll_deadline created_at started_at
              first_event_at last_event_at completed_at delivered_at continuation_depth
              client_origin_json vendor_config_json vendor_config_changes_json
              vendor_config_cleared_at)

  setup do
    dir = SafeRm.make_tmp_dir!("harness-runs-rebuild")
    on_exit(fn -> SafeRm.rm_rf!(dir) end)
    ctx = %{repo: :"harness_runs_rebuild_#{System.unique_integer([:positive])}"}
    ctx = Map.put(ctx, :db_path, Path.join(dir, "memory.db"))

    open(ctx, :first)
    stop_supervised!(:first)
    fresh = %{sql: table_sql(ctx.db_path), columns: table_columns(ctx.db_path)}
    before_91(ctx.db_path)
    Map.put(ctx, :fresh, fresh)
  end

  test "a run of any harness is stored, and one of Code's rail, and no fourth rail", ctx do
    assert {:error, refused} = insert(ctx.db_path, run("hr_paper", vendor: "paper"))
    assert refused =~ "CHECK constraint failed: vendor"

    open(ctx, :second)
    assert :ok = insert(ctx.db_path, run("hr_paper", vendor: "paper"))
    assert :ok = insert(ctx.db_path, run("hr_code", vendor: "paper", rail: "code"))

    assert {:ok, %{vendor: "paper", rail: "local"}} =
             Repo.get_harness_run("hr_paper", server: ctx.repo)

    assert {:ok, %{vendor: "paper", rail: "code"}} =
             Repo.get_harness_run("hr_code", server: ctx.repo)

    assert {:error, refused} = insert(ctx.db_path, run("hr_rail", rail: "ferry"))
    assert refused =~ "CHECK constraint failed: rail"
    assert {:error, refused} = insert(ctx.db_path, run("hr_none", vendor: nil))
    assert refused =~ "NOT NULL constraint failed: harness_runs.vendor"
  end

  test "every run is kept, value for value", ctx do
    runs = runs()
    for run <- runs, do: :ok = insert(ctx.db_path, run)
    before = rows(ctx.db_path)
    assert length(before) == length(runs)

    open(ctx, :second)
    assert rows(ctx.db_path) == before
    assert :ok = take_any_harness(ctx)
  end

  # An index and a trigger that no migration made say that what was on the table is read
  # from the store. The trigger notes each row deleted, and the rebuild deletes none.
  test "what was on the table is on it again, and the rest of the store is as it was", ctx do
    for run <- runs(), do: :ok = insert(ctx.db_path, run)

    raw(ctx.db_path, """
    CREATE INDEX invented_folders ON harness_runs(worktree_root) WHERE resumable = 1;
    CREATE TRIGGER invented_note AFTER DELETE ON harness_runs BEGIN
      INSERT INTO harness_run_continuations VALUES (old.id, 'deleted');
    END;
    """)

    before = objects(ctx.db_path)
    on_table = for [type, name, "harness_runs", sql] <- before, type != "table", do: {name, sql}

    assert Enum.map(on_table, &elem(&1, 0)) == [
             "idx_harness_runs_delivery_status",
             "idx_harness_runs_status",
             "invented_folders",
             "sqlite_autoindex_harness_runs_1",
             "invented_note"
           ]

    open(ctx, :second)
    after_91 = objects(ctx.db_path)
    assert others(after_91) == others(before)
    assert length(after_91) == length(before)
    assert query(ctx.db_path, "SELECT run_id FROM harness_run_continuations") == []
    assert :ok = take_any_harness(ctx)
  end

  test "the table is as it was but for the two lists, and as a new store's", ctx do
    before = table_sql(ctx.db_path)
    columns = table_columns(ctx.db_path)
    assert Enum.map(columns, &hd/1) == @columns

    open(ctx, :second)
    assert table_columns(ctx.db_path) == columns
    assert %{sql: table_sql(ctx.db_path), columns: columns} == ctx.fresh

    widened =
      before
      |> String.replace(~r/ CHECK \(vendor IN \([^)]*\)\)/, "")
      |> String.replace("rail IN ('local', 'cloud')", "rail IN ('local', 'cloud', 'code')")

    refute widened == before
    assert plain(table_sql(ctx.db_path)) == plain(widened)
  end

  # Where each object's pages begin says that the table was not made once more.
  test "a store that lost only the version row opens again with nothing changed", ctx do
    for run <- runs(), do: :ok = insert(ctx.db_path, run)
    open(ctx, :second)
    stop_supervised!(:second)
    assert :ok = take_any_harness(ctx)
    before = {pages(ctx.db_path), rows(ctx.db_path)}

    raw(ctx.db_path, "DELETE FROM schema_migrations WHERE version = #{@version};")
    open(ctx, :third)
    assert {pages(ctx.db_path), rows(ctx.db_path)} == before
    assert @version in versions(ctx)
  end

  # The version row is the last write, so refusing it cuts the migration short as late as
  # it can be.
  test "a store whose migration is cut short is as it was, and the next start runs it", ctx do
    for run <- runs(), do: :ok = insert(ctx.db_path, run)

    raw(ctx.db_path, """
    CREATE TRIGGER invented_stop BEFORE INSERT ON schema_migrations WHEN new.version = #{@version}
      BEGIN SELECT RAISE(ABORT, 'cut short'); END;
    """)

    before = {pages(ctx.db_path), rows(ctx.db_path)}

    capture_log(fn ->
      assert {:error, {"cut short", _child}} = start_supervised(child(ctx, :second))
    end)

    assert {pages(ctx.db_path), rows(ctx.db_path)} == before
    assert {:error, "CHECK constraint failed: vendor" <> _} = take_any_harness(ctx)

    raw(ctx.db_path, "DROP TRIGGER invented_stop;")
    open(ctx, :third)
    assert rows(ctx.db_path) == elem(before, 1)
    assert :ok = take_any_harness(ctx)
  end

  # --- the store as it stood before 91 --------------------------------------------------

  defp before_91(db_path) do
    raw(db_path, """
    BEGIN;
    DROP TABLE harness_runs;
    #{Repo.harness_runs_schema_sql()}
    #{@startup_file_columns}
    DELETE FROM schema_migrations WHERE version = #{@version};
    COMMIT;
    """)
  end

  # Runs of every kind: each status, each delivery state, one with only what a row must
  # have, one with every column filled, and one an earlier engine sent to Codex Cloud.
  defp runs do
    statuses = for status <- @statuses, do: run("hr_status_#{status}", status: status)

    deliveries =
      for state <- ~w(pending delivered dead_letter),
          do: run("hr_delivery_#{state}", status: "completed", delivery_status: state)

    statuses ++ deliveries ++ [run("hr_least", []), filled(), cloud()]
  end

  defp run(id, overrides) do
    Map.merge(
      %{
        id: id,
        vendor: "codex",
        rail: "local",
        status: "starting",
        cwd: "/invented/orchard",
        worktree_root: "/invented/orchard",
        lock_roots_json: ~s(["/invented/orchard"]),
        artifacts_dir: "/invented/runs/#{id}",
        origin_kind: "chat",
        origin_session_id: "main-1",
        delivery_mode: "origin",
        created_at: "2026-11-03T08:00:00.000000Z"
      },
      Map.new(overrides)
    )
  end

  defp filled do
    run("hr_filled",
      vendor: "claude",
      status: "failed",
      reason: "exit_3",
      resumable: 0,
      vendor_session_id: "5c1e-invented",
      exit_code: 3,
      framing_errors: 2,
      artifact_truncated: 1,
      usage_json: ~s({"input_tokens":41}),
      diagnostics_tail: "a last line\nand one more, it's quoted",
      origin_kind: "scheduled",
      origin_session_id: "job-run-7",
      parent_job_id: "job_orchard",
      delivery_mode: "channel",
      platform: "telegram",
      destination: "123",
      thread: "9",
      send_opts_json: ~s({"silent":true}),
      delivery_status: "dead_letter",
      delivery_attempts: 5,
      next_delivery_at: "2026-11-03T08:07:00.000000Z",
      last_delivery_error: ":timeout",
      started_at: "2026-11-03T08:01:00.000000Z",
      first_event_at: "2026-11-03T08:02:00.000000Z",
      last_event_at: "2026-11-03T08:03:00.000000Z",
      completed_at: "2026-11-03T08:04:00.000000Z",
      delivered_at: "2026-11-03T08:05:00.000000Z",
      continuation_depth: 2,
      client_origin_json: ~s({"identity":"invented","cwd":"/invented/orchard"}),
      vendor_config_json: ~s({"/invented/orchard":{".mcp.json":"sha256:aa"}}),
      vendor_config_changes_json: ~s({"/invented/orchard":{".mcp.json":{"before":null}}}),
      vendor_config_cleared_at: "2026-11-03T08:06:00.000000Z"
    )
  end

  defp cloud do
    run("hr_cloud",
      vendor: "codex_cloud",
      rail: "cloud",
      status: "polling",
      cwd: "cloud:proj-web",
      worktree_root: "cloud:proj-web",
      lock_roots_json: "[]",
      resumable: 0,
      task_id: "task_e_5b20c1",
      task_url: "https://chatgpt.com/codex/tasks/task_e_5b20c1",
      next_poll_at: "2026-11-03T08:10:00.000000Z",
      poll_deadline: "2026-11-04T08:00:00.000000Z"
    )
  end

  # --- what stands in the store ---------------------------------------------------------

  defp rows(db_path),
    do: query(db_path, "SELECT #{Enum.join(@columns, ", ")} FROM harness_runs ORDER BY id")

  defp objects(db_path),
    do: query(db_path, "SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY type, name")

  defp others(objects), do: Enum.reject(objects, &match?(["table", "harness_runs" | _], &1))

  defp pages(db_path),
    do: query(db_path, "SELECT name, rootpage, sql FROM sqlite_master ORDER BY type, name")

  defp table_sql(db_path) do
    [[sql]] = query(db_path, "SELECT sql FROM sqlite_master WHERE name = 'harness_runs'")
    sql
  end

  # Each column's name, type, NOT NULL, default and place in the key, in the table's order.
  defp table_columns(db_path) do
    query(db_path, """
    SELECT name, type, "notnull", dflt_value, pk FROM pragma_table_info('harness_runs')
    ORDER BY cid
    """)
  end

  # Whether the table takes a run of a harness it never listed, on Code's rail, or its own
  # words for why not. Inside a transaction taken back, so the store keeps nothing of it.
  defp take_any_harness(ctx) do
    with_conn(ctx.db_path, fn conn ->
      :ok = Sqlite3.execute(conn, "BEGIN;")
      answer = insert_row(conn, run("hr_question", vendor: "paper", rail: "code"))
      :ok = Sqlite3.execute(conn, "ROLLBACK;")
      answer
    end)
  end

  # A definition's words alone: how it was spaced, and that a renamed table's name is
  # quoted, says nothing of the table.
  defp plain(sql) do
    sql
    |> String.replace(~s("harness_runs"), "harness_runs")
    |> String.replace(~r/\s+/, " ")
    |> String.replace(~r/ ?([(),]) ?/, "\\1")
  end

  defp versions(ctx) do
    {:ok, versions} = Repo.migration_versions(server: ctx.repo)
    versions
  end

  # --- plumbing -------------------------------------------------------------------------

  defp open(ctx, id), do: start_supervised!(child(ctx, id))

  defp child(ctx, id) do
    Supervisor.child_spec({Repo, name: ctx.repo, enabled: true, database_path: ctx.db_path},
      id: id
    )
  end

  defp insert(db_path, run), do: with_conn(db_path, &insert_row(&1, run))

  defp insert_row(conn, run) do
    {columns, values} = Enum.unzip(run)
    places = Enum.map_join(columns, ", ", fn _column -> "?" end)

    {:ok, stmt} =
      Sqlite3.prepare(
        conn,
        "INSERT INTO harness_runs (#{Enum.join(columns, ", ")}) VALUES (#{places})"
      )

    :ok = Sqlite3.bind(stmt, values)
    answer = Sqlite3.step(conn, stmt)
    :ok = Sqlite3.release(conn, stmt)
    if answer == :done, do: :ok, else: answer
  end

  defp raw(db_path, sql), do: :ok = with_conn(db_path, &Sqlite3.execute(&1, sql))

  defp query(db_path, sql) do
    with_conn(db_path, fn conn ->
      {:ok, stmt} = Sqlite3.prepare(conn, sql)
      {:ok, rows} = Sqlite3.fetch_all(conn, stmt)
      :ok = Sqlite3.release(conn, stmt)
      rows
    end)
  end

  defp with_conn(db_path, fun) do
    {:ok, conn} = Sqlite3.open(db_path)

    try do
      fun.(conn)
    after
      Sqlite3.close(conn)
    end
  end
end
