defmodule FermixCore.Memory.RepoMobilePushCursorMigrationTest do
  # NOTIFY_ON_ACKNOWLEDGEMENT §3.4 and test 20: each phone profile's push
  # cursor is a column of `mobile_profile_state`, added under one version
  # after 77, and at that migration it starts at the profile's newest row, so
  # nothing written before the update is decided again. A store with no phone
  # profile migrates too. Membership, never list equality: the versions
  # before stay reserved.
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias FermixCore.Companion.Timeline
  alias FermixCore.Memory.Repo

  @version 78
  @state_columns ~w(agent_id owner_id profile_id next_server_seq read_up_to_seq created_at
                    updated_at push_attempted_seq)

  setup do
    unique = System.unique_integer([:positive])
    db_path = Path.join(System.tmp_dir!(), "fermix-push-cursor-migration-#{unique}.db")
    repo = :"push_cursor_migration_repo_#{unique}"

    start_supervised!({Repo, name: repo, enabled: true, database_path: db_path}, id: :first)

    on_exit(fn ->
      Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], &FermixTestSupport.SafeRm.rm/1)
    end)

    %{repo: repo, db_path: db_path}
  end

  test "a fresh store has the cursor, and a new profile's starts at 0", %{
    repo: repo,
    db_path: db_path
  } do
    assert {:ok, versions} = Repo.migration_versions(server: repo)
    assert @version in versions
    assert columns(db_path, "mobile_profile_state") == @state_columns

    append(repo, "main", 2)
    assert {:ok, 0} = Timeline.push_cursor("main", opts(repo))
  end

  test "the cursor's own check holds", %{repo: repo, db_path: db_path} do
    append(repo, "main", 1)

    assert {:error, _reason} =
             try_raw(db_path, "UPDATE mobile_profile_state SET push_attempted_seq = -1;")
  end

  test "a store at 77 migrates each profile's cursor to its newest row, once", %{
    repo: repo,
    db_path: db_path
  } do
    append(repo, "main", 3)
    append(repo, "work", 1)
    assert {:ok, 0} = Timeline.advance_read_frontier("quiet", 0, opts(repo))
    stop_supervised!(:first)
    rewind(db_path)

    reopen(repo, db_path, :second)
    assert columns(db_path, "mobile_profile_state") == @state_columns
    assert cursors(db_path) == [["main", 3], ["quiet", 0], ["work", 1]]

    assert {:ok, 3} = Timeline.advance_push_cursor("main", 3, opts(repo))
    append(repo, "main", 1)
    assert {:ok, 4} = Timeline.push_resume_row("main", opts(repo))

    stop_supervised!(:second)
    raw(db_path, "DELETE FROM schema_migrations WHERE version = #{@version};")
    reopen(repo, db_path, :third)

    assert :ok = Repo.migrate(server: repo)
    assert {:ok, versions} = Repo.migration_versions(server: repo)
    assert Enum.count(versions, &(&1 == @version)) == 1
    assert cursors(db_path) == [["main", 3], ["quiet", 0], ["work", 1]]
  end

  test "a store at 77 with no phone profile migrates", %{repo: repo, db_path: db_path} do
    stop_supervised!(:first)
    rewind(db_path)

    reopen(repo, db_path, :second)
    assert {:ok, versions} = Repo.migration_versions(server: repo)
    assert @version in versions
    assert cursors(db_path) == []
  end

  defp rewind(db_path) do
    raw(db_path, """
    ALTER TABLE mobile_profile_state DROP COLUMN push_attempted_seq;
    DELETE FROM schema_migrations WHERE version = #{@version};
    """)

    assert "push_attempted_seq" not in columns(db_path, "mobile_profile_state")
  end

  defp opts(repo), do: [repo: repo, agent_id: "agent-a", owner_id: "owner-a"]

  defp append(repo, profile, count) do
    Enum.each(1..count, fn index ->
      assert {:ok, _row} =
               Timeline.append(profile, %{role: "assistant", content: "row #{index}"}, opts(repo))
    end)
  end

  defp reopen(repo, db_path, id) do
    start_supervised!({Repo, name: repo, enabled: true, database_path: db_path}, id: id)
  end

  defp cursors(db_path) do
    rows(
      db_path,
      "SELECT profile_id, push_attempted_seq FROM mobile_profile_state ORDER BY profile_id"
    )
  end

  defp columns(db_path, table),
    do: db_path |> rows("SELECT name FROM pragma_table_info('#{table}')") |> List.flatten()

  defp raw(db_path, sql), do: :ok = try_raw(db_path, sql)

  defp try_raw(db_path, sql) do
    {:ok, conn} = Sqlite3.open(db_path, mode: :readwrite)

    try do
      :ok = Sqlite3.execute(conn, "PRAGMA busy_timeout = 2000; PRAGMA foreign_keys = ON;")
      Sqlite3.execute(conn, sql)
    after
      Sqlite3.close(conn)
    end
  end

  defp rows(db_path, sql) do
    {:ok, conn} = Sqlite3.open(db_path, mode: :readwrite)

    try do
      :ok = Sqlite3.execute(conn, "PRAGMA busy_timeout = 2000;")
      {:ok, stmt} = Sqlite3.prepare(conn, sql)
      {:ok, rows} = Sqlite3.fetch_all(conn, stmt)
      :ok = Sqlite3.release(conn, stmt)
      rows
    after
      Sqlite3.close(conn)
    end
  end
end
