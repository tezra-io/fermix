defmodule FermixCore.Memory.StoreFloorTest do
  # WP5 store floors: a store says which engine is the oldest that may read it,
  # and an engine that does not know the migration its floor names refuses the
  # store before it writes a byte. memory.db refuses at boot, by name.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Exqlite.Sqlite3
  alias FermixCore.Memory.Repo
  alias FermixCore.Memory.StoreFloor
  alias FermixTestSupport.SafeRm

  setup do
    dir = SafeRm.make_tmp_dir!("store-floor")
    on_exit(fn -> SafeRm.rm_rf!(dir) end)
    %{db: Path.join(dir, "memory.db")}
  end

  describe "the floor itself" do
    test "a store with no floor table has floor 0, and a raise never lowers it" do
      with_conn(":memory:", fn conn ->
        assert StoreFloor.read(conn) == {:ok, 0}
        assert :ok = Sqlite3.execute(conn, StoreFloor.schema())
        assert StoreFloor.read(conn) == {:ok, 0}

        assert :ok = StoreFloor.raise_to(conn, 12)
        assert :ok = StoreFloor.raise_to(conn, 3)
        assert StoreFloor.read(conn) == {:ok, 12}
      end)
    end

    test "a store opens when its floor is 0 or names a migration the engine knows" do
      with_conn(":memory:", fn conn ->
        assert :ok = Sqlite3.execute(conn, StoreFloor.schema())
        assert :ok = StoreFloor.check(conn, "coding.db", [1, 19])

        assert :ok = StoreFloor.raise_to(conn, 2)
        assert :ok = StoreFloor.check(conn, "coding.db", [1, 2, 3])

        assert StoreFloor.check(conn, "coding.db", [1, 19]) ==
                 {:error, {:store_too_new, "coding.db", 2}}
      end)
    end

    test "the largest declared floor is the one a store gets" do
      assert StoreFloor.required(%{1 => 0, 2 => 2, 3 => 0}) == 2
      assert StoreFloor.required(%{}) == 0
    end
  end

  describe "memory.db" do
    test "a fresh store records its floor table and every migration it records declares a floor",
         ctx do
      name = :"store_floor_repo_#{System.unique_integer([:positive])}"
      start_supervised!({Repo, name: name, enabled: true, database_path: ctx.db})

      assert {:ok, versions} = Repo.migration_versions(server: name)
      declared = Repo.migration_floors() |> Map.keys() |> Enum.sort()

      assert versions == declared,
             "memory.db records #{numbers(versions -- declared)} with no floor declared and " <>
               "declares #{numbers(declared -- versions)} it never records: give each new " <>
               "migration its floor in Repo's @migration_floors"

      with_conn(ctx.db, fn conn -> assert StoreFloor.read(conn) == {:ok, 0} end)
    end

    test "a store whose floor this engine does not know is refused by name and left as it was",
         ctx do
      name = :"store_floor_repo_#{System.unique_integer([:positive])}"
      start_supervised!({Repo, name: name, enabled: true, database_path: ctx.db}, id: name)
      :ok = stop_supervised(name)

      with_conn(ctx.db, fn conn ->
        :ok = Sqlite3.execute(conn, "DELETE FROM schema_migrations WHERE version = 78")
        :ok = Sqlite3.execute(conn, "UPDATE store_floor SET floor = 9001")
      end)

      log =
        capture_log(fn ->
          assert {:error, {{:store_too_new, "memory.db", 9001}, _child}} =
                   start_supervised({Repo, name: name, enabled: true, database_path: ctx.db})
        end)

      assert log =~ "memory.db was last opened by a newer Fermix"
      assert log =~ "migration 9001"

      with_conn(ctx.db, fn conn ->
        assert rows(conn, "SELECT version FROM schema_migrations WHERE version = 78") == []
      end)
    end

    test "a store whose floor names a migration this engine knows opens", ctx do
      name = :"store_floor_repo_#{System.unique_integer([:positive])}"
      start_supervised!({Repo, name: name, enabled: true, database_path: ctx.db}, id: name)
      :ok = stop_supervised(name)

      with_conn(ctx.db, fn conn ->
        :ok = Sqlite3.execute(conn, "UPDATE store_floor SET floor = 1")
      end)

      start_supervised!({Repo, name: name, enabled: true, database_path: ctx.db}, id: name)
      assert {:ok, [_ | _]} = Repo.migration_versions(server: name)
    end
  end

  defp with_conn(path, fun) do
    {:ok, conn} = Sqlite3.open(path)

    try do
      fun.(conn)
    after
      :ok = Sqlite3.close(conn)
    end
  end

  defp numbers(list), do: inspect(list, charlists: :as_lists)

  defp rows(conn, sql) do
    {:ok, stmt} = Sqlite3.prepare(conn, sql)
    {:ok, rows} = Sqlite3.fetch_all(conn, stmt)
    :ok = Sqlite3.release(conn, stmt)
    rows
  end
end
