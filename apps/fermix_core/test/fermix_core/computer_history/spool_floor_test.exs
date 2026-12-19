defmodule FermixCore.ComputerHistory.SpoolFloorTest do
  # A machine's history store (`device/history.db`) follows the rule memory.db
  # and coding.db follow (`StoreFloor`): each migration declares its floor, and
  # an engine that does not know a floor the store holds refuses it by name
  # before anything is written, journal mode included, and leaves it as it was.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Exqlite.Sqlite3
  alias FermixCore.ComputerHistory.Spool
  alias FermixCore.StoreFloor
  alias FermixTestSupport.SafeRm

  @now ~U[2031-05-04 09:00:00.000Z]

  setup do
    dir = SafeRm.make_tmp_dir!("ch-spool-floor")
    on_exit(fn -> SafeRm.rm_rf(dir) end)
    %{dir: dir, path: Spool.path(dir)}
  end

  test "a fresh store makes its floor table and records only the migrations it declares", ctx do
    assert {:ok, conn} = Spool.open(ctx.path)
    :ok = Sqlite3.close(conn)

    declared = Spool.migration_floors() |> Map.keys() |> Enum.sort()

    assert List.flatten(rows(ctx.path, "SELECT version FROM schema_migrations ORDER BY 1")) ==
             declared

    with_conn(ctx.path, fn conn -> assert StoreFloor.read(conn) == {:ok, []} end)
  end

  test "a store holding a floor this engine does not know is refused by name and left as it was",
       ctx do
    File.mkdir_p!(Path.dirname(ctx.path))

    with_conn(ctx.path, fn conn ->
      :ok = Sqlite3.execute(conn, StoreFloor.schema())
      :ok = Sqlite3.execute(conn, "INSERT INTO store_floor (floor) VALUES (999)")
    end)

    refusal = {:store_too_new, "history.db", 999}
    path = ctx.path
    assert {:error, ^refusal} = Spool.open(ctx.path)
    assert {:error, ^refusal} = Spool.apply_at(ctx.path, "4f2a9c1e7b3d5a60.1", [], @now)
    assert {:error, ^refusal} = Spool.forget_home(ctx.dir)

    log =
      capture_log(fn ->
        spool = start_supervised!({Spool, name: nil, path: ctx.path})
        assert {:unavailable, ^path, ^refusal} = Spool.status(server: spool)
        assert {:error, {:store_unavailable, ^refusal}} = Spool.count_events(server: spool)
      end)

    assert log =~ "history.db was last opened by a newer Fermix"
    assert rows(ctx.path, "PRAGMA journal_mode") == [["delete"]]
    assert rows(ctx.path, "SELECT name FROM sqlite_master ORDER BY name") == [["store_floor"]]
  end

  defp with_conn(path, fun) do
    {:ok, conn} = Sqlite3.open(path)

    try do
      fun.(conn)
    after
      :ok = Sqlite3.close(conn)
    end
  end

  defp rows(path, sql) do
    {:ok, conn} = Sqlite3.open(path, mode: :readonly)

    try do
      {:ok, stmt} = Sqlite3.prepare(conn, sql)
      {:ok, rows} = Sqlite3.fetch_all(conn, stmt)
      :ok = Sqlite3.release(conn, stmt)
      rows
    after
      :ok = Sqlite3.close(conn)
    end
  end
end
