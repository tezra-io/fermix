defmodule FermixCore.StoreSchemaTest do
  @moduledoc """
  A store's declared floors (`StoreFloor`) are checked to be true.

  Each store has a checked-in copy of the schema its migrations make (every
  table's columns, each with its type, NOT NULL, default and primary key) and
  of the floors they declare, as `test/fixtures/settings/registry.json` is for
  settings. An older engine reads past a new table, a new index and a new
  column it may leave out; it misreads a column it uses that is gone or
  changed, and its inserts break on a NOT NULL column with no default added to
  a table it writes. So a change of either kind with the floors unmoved fails
  here, saying to declare the migration's floor; any other change only asks
  for the copy to be written again.
  """

  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias FermixCore.ComputerHistory.Spool
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.MachineStore.Sql, as: MachineSql
  alias FermixCore.Memory.Repo
  alias FermixCore.StoreFloor
  alias FermixTestSupport.SafeRm

  @fixtures Path.expand("../fixtures/stores", __DIR__)

  setup do
    dir = SafeRm.make_tmp_dir!("store-schema")
    on_exit(fn -> SafeRm.rm_rf!(dir) end)
    %{dir: dir}
  end

  describe "the copy each store's schema was released with" do
    test "memory.db", %{dir: dir} do
      path = Path.join(dir, "memory.db")
      name = :"store_schema_repo_#{System.unique_integer([:positive])}"
      start_supervised!({Repo, name: name, enabled: true, database_path: path}, id: name)
      :ok = stop_supervised(name)

      live = with_conn(path, &schema/1)
      floors = StoreFloor.required(Repo.migration_floors())
      assert_released("memory.db", live, floors, "Memory.Repo's @migration_floors")
    end

    test "coding.db", %{dir: dir} do
      live = with_store(MachineStore.open(Path.join(dir, "coding.db")), &schema/1)
      floors = StoreFloor.required(MachineSql.migration_floors())
      assert_released("coding.db", live, floors, "Harness.MachineStore.Sql's @migrations")
    end

    test "history.db", %{dir: dir} do
      live = with_store(Spool.open(Path.join(dir, "history.db")), &schema/1)
      floors = StoreFloor.required(Spool.migration_floors())
      assert_released("history.db", live, floors, "ComputerHistory.Spool's @migration_floors")
    end
  end

  # A later migration under floor 0, applied to a store this build made, against
  # the copy this build was released with.
  describe "a change under unmoved floors" do
    setup %{dir: dir} do
      {:ok, conn} = MachineStore.open(Path.join(dir, "coding.db"))
      on_exit(fn -> Sqlite3.close(conn) end)
      floors = StoreFloor.required(MachineSql.migration_floors())
      %{conn: conn, copy: copy!("coding.db"), floors: floors}
    end

    test "a column renamed asks for the floor", ctx do
      :ok = Sqlite3.execute(ctx.conn, "ALTER TABLE coding_agent_marks RENAME run_id TO run_ref")

      assert verdict(ctx.copy, schema(ctx.conn), ctx.floors) ==
               {:raise_floor,
                [
                  "coding_agent_marks.run_id is gone",
                  "coding_agent_marks.run_ref is added NOT NULL with no default"
                ]}

      assert verdict(ctx.copy, schema(ctx.conn), ctx.floors ++ [21]) == :write_copy
    end

    test "a table dropped asks for the floor", ctx do
      :ok = Sqlite3.execute(ctx.conn, "DROP TABLE coding_agent_marks")
      assert {:raise_floor, gone} = verdict(ctx.copy, schema(ctx.conn), ctx.floors)
      assert "coding_agent_marks.run_id is gone" in gone
    end

    test "a new table or a nullable new column needs only a new copy", ctx do
      :ok = Sqlite3.execute(ctx.conn, "ALTER TABLE coding_agent_marks ADD COLUMN lantern TEXT")

      :ok =
        Sqlite3.execute(
          ctx.conn,
          "CREATE TABLE coding_lanterns (id INTEGER NOT NULL PRIMARY KEY)"
        )

      assert verdict(ctx.copy, schema(ctx.conn), ctx.floors) == :write_copy
    end

    # SQLite refuses that column through ALTER TABLE, so a migration adds it
    # by building the table again.
    test "a NOT NULL column with no default on an existing table asks for the floor", ctx do
      added = {"lantern", "TEXT", 1, nil, 0}
      live = Map.update!(schema(ctx.conn), "coding_agent_marks", &(&1 ++ [added]))

      assert verdict(ctx.copy, live, ctx.floors) ==
               {:raise_floor, ["coding_agent_marks.lantern is added NOT NULL with no default"]}
    end

    test "a column retyped asks for the floor" do
      copy = %{"floors" => [], "tables" => %{"marks" => %{"run_id" => "TEXT NOT NULL"}}}
      live = %{"marks" => [{"run_id", "INTEGER", 1, nil, 0}]}

      assert verdict(copy, live, []) ==
               {:raise_floor,
                ["marks.run_id changed from \"TEXT NOT NULL\" to \"INTEGER NOT NULL\""]}
    end
  end

  defp assert_released(store, live, floors, declared) do
    file = fixture(store)

    case verdict(copy!(store), live, floors) do
      :same ->
        :ok

      {:raise_floor, changes} ->
        flunk("""
        #{store} changed what an older engine reads, and its floors did not move:
        #{Enum.map_join(changes, "\n", &"  #{&1}")}
        Declare the migration that made these changes with its own version as its floor in
        #{declared}, then write #{file} again with:

        #{rendered(store, live, floors)}
        """)

      :write_copy ->
        flunk("""
        #{store}'s schema or floors changed in ways an older engine reads past. Write
        #{file} again with:

        #{rendered(store, live, floors)}
        """)
    end
  end

  # `:same`, `{:raise_floor, changes}` when the live schema changes what an
  # older engine reads while the floors stayed, or `:write_copy`.
  defp verdict(copy, live, floors) do
    breaking = breaking(copy["tables"], live)

    cond do
      copy == %{"floors" => floors, "tables" => described(live)} -> :same
      breaking != [] and floors == copy["floors"] -> {:raise_floor, breaking}
      true -> :write_copy
    end
  end

  defp breaking(copied, live) do
    Enum.flat_map(Enum.sort(copied), fn {table, columns} ->
      now = Map.get(live, table, [])
      described = Map.new(now, &{elem(&1, 0), describe(&1)})
      gone_or_changed(table, columns, described) ++ added_required(table, columns, now)
    end)
  end

  defp gone_or_changed(table, columns, described) do
    for {column, was} <- Enum.sort(columns), Map.get(described, column) != was do
      case Map.fetch(described, column) do
        :error -> "#{table}.#{column} is gone"
        {:ok, now} -> "#{table}.#{column} changed from #{inspect(was)} to #{inspect(now)}"
      end
    end
  end

  defp added_required(table, columns, now) do
    for {column, _type, 1, nil, _primary_key} <- now,
        not Map.has_key?(columns, column),
        do: "#{table}.#{column} is added NOT NULL with no default"
  end

  # Every table but SQLite's own, each with its columns in order as
  # `{name, type, not_null, default, primary_key}`.
  defp schema(conn) do
    tables =
      rows(
        conn,
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite~_%' " <>
          "ESCAPE '~' ORDER BY name",
        []
      )

    Map.new(tables, fn [table] ->
      sql =
        ~s{SELECT name, type, "notnull", dflt_value, pk FROM pragma_table_info(?1) ORDER BY cid}

      {table, conn |> rows(sql, [table]) |> Enum.map(&List.to_tuple/1)}
    end)
  end

  defp described(live),
    do: Map.new(live, fn {table, columns} -> {table, Map.new(columns, &column_pair/1)} end)

  defp column_pair(column), do: {elem(column, 0), describe(column)}

  defp describe({_name, type, not_null, default, primary_key}) do
    [
      type,
      if(not_null == 1, do: "NOT NULL"),
      if(default != nil, do: "DEFAULT #{default}"),
      if(primary_key > 0, do: "PRIMARY KEY #{primary_key}")
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" ")
  end

  defp rendered(store, live, floors) do
    tables =
      live
      |> Enum.sort()
      |> Enum.map(fn {table, columns} ->
        {table, Jason.OrderedObject.new(Enum.map(columns, &column_pair/1))}
      end)

    Jason.encode!(
      Jason.OrderedObject.new([
        {"store", store},
        {"floors", floors},
        {"tables", Jason.OrderedObject.new(tables)}
      ]),
      pretty: true
    )
  end

  defp fixture(store), do: Path.relative_to_cwd(Path.join(@fixtures, store <> ".json"))

  defp copy!(store) do
    path = Path.join(@fixtures, store <> ".json")

    case File.read(path) do
      {:ok, json} -> json |> Jason.decode!() |> Map.take(["floors", "tables"])
      {:error, :enoent} -> %{"floors" => nil, "tables" => %{}}
    end
  end

  defp with_conn(path, fun) do
    {:ok, conn} = Sqlite3.open(path, mode: :readonly)

    try do
      fun.(conn)
    after
      :ok = Sqlite3.close(conn)
    end
  end

  defp with_store({:ok, conn}, fun) do
    fun.(conn)
  after
    :ok = Sqlite3.close(conn)
  end

  defp rows(conn, sql, params) do
    {:ok, stmt} = Sqlite3.prepare(conn, sql)

    try do
      :ok = if params == [], do: :ok, else: Sqlite3.bind(stmt, params)
      {:ok, rows} = Sqlite3.fetch_all(conn, stmt)
      rows
    after
      :ok = Sqlite3.release(conn, stmt)
    end
  end
end
