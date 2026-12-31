defmodule FermixCore.StoreSchemaTest do
  @moduledoc """
  A store's declared floors (`StoreFloor`) are checked to be true.

  Each store has a checked-in copy of the schema its migrations make and of
  the floors they declare, as `test/fixtures/settings/registry.json` is for
  settings: every table's columns, each with its type, NOT NULL, default and
  primary key, and, for the two device stores, every table's `CREATE TABLE`
  with its indexes and triggers as `sqlite_master` holds them.

  An older engine reads past a new table with its own indexes and triggers, a
  plain new index, a new column it may leave out and a CHECK that is gone, which
  refused none of its writes. It misreads a column it
  uses that is gone or changed; its inserts break on a NOT NULL column with no
  default added to a table it writes; and on a table it already has, its
  writes can break on a narrower constraint, a new unique index or a new
  trigger, or mean something else once an index or trigger there changed. So
  a change of any of these kinds fails here, saying to declare the
  migration's floor, unless the same change raises a floor the copy lacks; a
  floor the copy holds that the code no longer declares fails too (floors are
  only added). Any other change only asks for the copy to be written again.
  A column added, by `ALTER TABLE ... ADD COLUMN` or written into a new
  store's `CREATE TABLE`, changes that SQL too; it is told from any other
  change by taking the added columns out again with SQLite's own
  `DROP COLUMN` and comparing what is left, whitespace aside.

  `memory.db`'s copy holds columns only: every `memory.db` migration is also
  decided by hand against the home format (`readable_test.exs`), a decision
  that names the constraints an older engine's writes break. It also holds
  the two tables Code's ledger move makes at run time, not by a migration
  (`coding_ledger_fence` and `coding_legacy_runs`), which every later engine
  reads as the move left them, so the test's store makes them through the same
  freeze before its schema is read.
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
  # The stores whose copy holds each table's definition as well as its columns.
  @defined ["coding.db", "history.db"]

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
      assert {:ok, %{phase: "copying"}} = Repo.coding({:prepare, "executor", 1}, server: name)
      :ok = stop_supervised(name)

      live = with_conn(path, &schema(&1, "memory.db"))
      floors = StoreFloor.required(Repo.migration_floors())
      assert_released("memory.db", live, floors, "Memory.Repo's @migration_floors")
    end

    test "coding.db", %{dir: dir} do
      live = with_store(MachineStore.open(Path.join(dir, "coding.db")), &schema(&1, "coding.db"))
      floors = StoreFloor.required(MachineSql.migration_floors())
      assert_released("coding.db", live, floors, "Harness.MachineStore.Sql's @migrations")
    end

    test "history.db", %{dir: dir} do
      live = with_store(Spool.open(Path.join(dir, "history.db")), &schema(&1, "history.db"))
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

    test "the store this build makes is its copy", ctx do
      assert verdict(ctx.copy, schema(ctx.conn), ctx.floors) == :same
    end

    test "a column renamed asks for the floor", ctx do
      :ok = Sqlite3.execute(ctx.conn, "ALTER TABLE coding_agent_marks RENAME run_id TO run_ref")

      assert verdict(ctx.copy, schema(ctx.conn), ctx.floors) ==
               {:raise_floor,
                [
                  "coding_agent_marks.run_id is gone",
                  "coding_agent_marks.run_ref is added NOT NULL with no default",
                  "coding_agent_marks's CREATE TABLE changed beyond the columns it adds"
                ]}

      assert verdict(ctx.copy, schema(ctx.conn), ctx.floors ++ [21]) == :write_copy
    end

    test "a table dropped asks for the floor", ctx do
      :ok = Sqlite3.execute(ctx.conn, "DROP TABLE coding_agent_marks")
      assert {:raise_floor, gone} = verdict(ctx.copy, schema(ctx.conn), ctx.floors)
      assert "coding_agent_marks.run_id is gone" in gone
    end

    # A new store's CREATE TABLE may hold a column an existing store gets by
    # ALTER TABLE, as ComputerHistory.Spool's does.
    test "a column written into a table's own CREATE TABLE needs only a new copy", ctx do
      :ok =
        Sqlite3.execute(ctx.conn, """
        DROP TABLE coding_agent_marks;
        CREATE TABLE coding_agent_marks (
          vendor TEXT PRIMARY KEY,
          marked_at TEXT NOT NULL,
          lantern TEXT,
          run_id TEXT NOT NULL,
          sign_in_file TEXT,
          file_stat TEXT,
          wick INTEGER NOT NULL DEFAULT 0
        );
        """)

      live = schema(ctx.conn)

      refute live["definitions"]["coding_agent_marks"] ==
               ctx.copy["definitions"]["coding_agent_marks"]

      assert verdict(ctx.copy, live, ctx.floors) == :write_copy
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
      :ok =
        Sqlite3.execute(ctx.conn, """
        CREATE TABLE coding_marks_again (
          vendor TEXT PRIMARY KEY, marked_at TEXT NOT NULL, run_id TEXT NOT NULL,
          sign_in_file TEXT, file_stat TEXT, lantern TEXT NOT NULL);
        INSERT INTO coding_marks_again SELECT *, 'lit' FROM coding_agent_marks;
        DROP TABLE coding_agent_marks;
        ALTER TABLE coding_marks_again RENAME TO coding_agent_marks;
        """)

      assert verdict(ctx.copy, schema(ctx.conn), ctx.floors) ==
               {:raise_floor,
                [
                  "coding_agent_marks.lantern is added NOT NULL with no default",
                  "coding_agent_marks's CREATE TABLE changed beyond the columns it adds"
                ]}
    end

    test "a narrower CHECK on an existing table asks for the floor", ctx do
      :ok =
        Sqlite3.execute(ctx.conn, """
        CREATE TABLE coding_marks_again (
          vendor TEXT PRIMARY KEY CHECK (vendor IN ('claude')), marked_at TEXT NOT NULL,
          run_id TEXT NOT NULL, sign_in_file TEXT, file_stat TEXT);
        INSERT INTO coding_marks_again SELECT * FROM coding_agent_marks;
        DROP TABLE coding_agent_marks;
        ALTER TABLE coding_marks_again RENAME TO coding_agent_marks;
        """)

      assert verdict(ctx.copy, schema(ctx.conn), ctx.floors) ==
               {:raise_floor,
                ["coding_agent_marks's CREATE TABLE changed beyond the columns it adds"]}
    end

    test "a unique index or a trigger on an existing table asks for the floor", ctx do
      :ok =
        Sqlite3.execute(ctx.conn, """
        CREATE UNIQUE INDEX coding_one_run ON coding_agent_marks(run_id);
        CREATE TRIGGER coding_keep_marks BEFORE DELETE ON coding_agent_marks
          BEGIN SELECT RAISE(ABORT, 'kept'); END;
        """)

      assert verdict(ctx.copy, schema(ctx.conn), ctx.floors) ==
               {:raise_floor,
                [
                  "coding_agent_marks gains index coding_one_run",
                  "coding_agent_marks gains trigger coding_keep_marks"
                ]}
    end

    test "an index or a trigger the copy holds, changed or gone, asks for the floor", ctx do
      :ok =
        Sqlite3.execute(ctx.conn, """
        DROP INDEX coding_capacity;
        CREATE INDEX coding_capacity ON coding_reservations(source, updated_at);
        DROP TRIGGER coding_trim_changes;
        """)

      assert verdict(ctx.copy, schema(ctx.conn), ctx.floors) ==
               {:raise_floor,
                [
                  "index coding_capacity on coding_reservations is changed",
                  "trigger coding_trim_changes on coding_row_changes is gone"
                ]}
    end

    test "a plain index on an existing table, or a new table with its own, needs only a new copy",
         ctx do
      :ok =
        Sqlite3.execute(ctx.conn, """
        CREATE INDEX coding_by_run ON coding_agent_marks(run_id);
        CREATE TABLE coding_lanterns (id INTEGER NOT NULL PRIMARY KEY, wick TEXT NOT NULL);
        CREATE UNIQUE INDEX coding_one_wick ON coding_lanterns(wick);
        CREATE TRIGGER coding_keep_lanterns BEFORE DELETE ON coding_lanterns
          BEGIN SELECT RAISE(ABORT, 'kept'); END;
        """)

      assert verdict(ctx.copy, schema(ctx.conn), ctx.floors) == :write_copy
    end

    # Floors are only added: only one the copy lacks covers what the change
    # breaks, and one the copy holds that the code no longer declares is
    # breaking itself.
    test "a breaking change is excused only by a floor the copy lacks", ctx do
      :ok = Sqlite3.execute(ctx.conn, "DROP TABLE coding_agent_marks")
      held = ctx.copy["floors"]

      gone =
        for f <- held, do: "floor #{f} is no longer declared (a store's floors are only added)"

      assert {:raise_floor, reasons} = verdict(ctx.copy, schema(ctx.conn), [])

      assert Enum.take(reasons, length(held) + 1) ==
               gone ++ ["coding_agent_marks.file_stat is gone"]

      assert {:raise_floor, reasons} = verdict(ctx.copy, schema(ctx.conn), [21])
      assert Enum.take(reasons, length(held)) == gone
      assert verdict(ctx.copy, schema(ctx.conn), held ++ [21]) == :write_copy
    end

    test "a floor the copy holds that the code no longer declares asks for it back", ctx do
      held = ctx.copy["floors"]

      gone =
        for f <- held, do: "floor #{f} is no longer declared (a store's floors are only added)"

      assert verdict(ctx.copy, schema(ctx.conn), []) == {:raise_floor, gone}
    end

    test "a CHECK taken away needs only a new copy, and one put in its place the floor" do
      floors = fn before, now -> verdict(copied(lanterns(before), []), lanterns(now), []) end
      both = "CHECK (kind IN ('lamp','wick')), size INTEGER CHECK (size > (0 + 1))"
      assert floors.(both, ", size INTEGER CHECK (size > (0 + 1))") == :write_copy
      assert floors.(both, ", size INTEGER") == :write_copy
      asks = {:raise_floor, ["lanterns's CREATE TABLE changed beyond the columns it adds"]}
      assert floors.(both, "CHECK (kind IN ('lamp')), size INTEGER") == asks
      assert floors.(both, "UNIQUE, size INTEGER") == asks
      assert floors.(", size INTEGER", both) == asks
    end

    test "a column retyped asks for the floor" do
      copy = %{"floors" => [], "tables" => %{"marks" => %{"run_id" => "TEXT NOT NULL"}}}
      live = %{"tables" => %{"marks" => [{"run_id", "INTEGER", 1, nil, 0}]}}

      assert verdict(copy, live, []) ==
               {:raise_floor,
                ["marks.run_id changed from \"TEXT NOT NULL\" to \"INTEGER NOT NULL\""]}
    end
  end

  # A store of one table, whose `kind` column goes on as `rest` says, as `schema/2` reads it.
  defp lanterns(rest) do
    {:ok, conn} = Sqlite3.open(":memory:")

    try do
      :ok = Sqlite3.execute(conn, "CREATE TABLE lanterns (kind TEXT #{rest})")
      schema(conn)
    after
      :ok = Sqlite3.close(conn)
    end
  end

  defp assert_released(store, live, floors, declared) do
    file = fixture(store)

    case verdict(copy!(store), live, floors) do
      :same ->
        :ok

      {:raise_floor, changes} ->
        flunk("""
        #{store} changed what an older engine reads or writes, and no floor it lacks covers it:
        #{Enum.map_join(changes, "\n", &"  #{&1}")}
        Declare the migration that made these changes with its own version as its floor in
        #{declared} (and keep every floor declared), then write #{file} again with:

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

  # `:same`; `{:raise_floor, changes}` when the live schema changes what an
  # older engine reads and the change raised no floor the copy lacks, or when
  # a floor the copy holds is no longer declared; otherwise `:write_copy`.
  defp verdict(copy, live, floors) do
    held = copy["floors"] || []
    breaking = breaking(copy["tables"], live["tables"]) ++ redefined(copy, live)

    gone =
      for floor <- held -- floors,
          do: "floor #{floor} is no longer declared (a store's floors are only added)"

    cond do
      copy == copied(live, floors) -> :same
      gone != [] -> {:raise_floor, gone ++ breaking}
      breaking != [] and floors -- held == [] -> {:raise_floor, breaking}
      true -> :write_copy
    end
  end

  defp copied(live, floors) do
    %{"floors" => floors, "tables" => described(live["tables"])}
    |> Map.merge(Map.take(live, ["definitions"]))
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

  # What changed in each table the copy defines that the store still has: its
  # CREATE TABLE beyond the columns added to it, an index or trigger on it the
  # copy holds that is gone or changed, and a unique index or a trigger added
  # to it.
  defp redefined(%{"definitions" => copied, "tables" => columns}, %{"definitions" => live} = now) do
    for {table, was} <- Enum.sort(copied),
        Map.has_key?(live, table),
        change <- table_changes(table, was, live[table], added(columns, now["tables"], table)),
        do: change
  end

  defp redefined(_copy, _live), do: []

  defp table_changes(table, was, now, added) do
    create_changes(table, was["sql"], now["sql"], added) ++
      object_changes(table, "index", was["indexes"], now["indexes"]) ++
      object_changes(table, "trigger", was["triggers"], now["triggers"])
  end

  # The columns the store's table has and the copy's has not, in order.
  defp added(copied, live, table) do
    held = Map.fetch!(copied, table)

    for {column, _type, _not_null, _default, _pk} <- live[table],
        not Map.has_key?(held, column),
        do: column
  end

  defp create_changes(_table, sql, sql, []), do: []

  defp create_changes(table, was, now, added) do
    if only_added?(table, unchecked(was, now), now, added),
      do: [],
      else: ["#{table}'s CREATE TABLE changed beyond the columns it adds"]
  end

  # `was` without each CHECK the store's table no longer has, brackets and all.
  defp unchecked(was, now) do
    Regex.replace(~r/ CHECK (\((?:[^()]|(?1))*\))/, was, fn check, _brackets ->
      if String.contains?(now, check), do: check, else: ""
    end)
  end

  # A DROP COLUMN SQLite refuses (a column a constraint names, say) is a change
  # beyond the columns added, as is any SQL left that is not the copy's.
  defp only_added?(table, was, now, added) do
    case without(table, now, added) do
      {:ok, left} -> squeezed(left) == squeezed(was)
      {:error, _refused} -> false
    end
  end

  # Runs of whitespace as one space, and none beside a parenthesis or comma:
  # DROP COLUMN leaves the text around a dropped column as SQLite finds it.
  defp squeezed(sql),
    do: sql |> String.replace(~r/\s+/, " ") |> String.replace(~r/ ?([(),]) ?/, "\\1")

  # The table's CREATE TABLE with `added` taken out again, last first, by
  # SQLite's own DROP COLUMN on a scratch copy of the table; for a change that
  # only added those columns, what is left is the SQL before it.
  defp without(table, sql, added) do
    {:ok, conn} = Sqlite3.open(":memory:")

    drops =
      Enum.map_join(Enum.reverse(added), fn column ->
        ~s{ALTER TABLE "#{table}" DROP COLUMN "#{column}";}
      end)

    try do
      with :ok <- Sqlite3.execute(conn, sql <> ";" <> drops) do
        sql = "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?1"
        [[left]] = rows(conn, sql, [table])
        {:ok, left}
      end
    after
      :ok = Sqlite3.close(conn)
    end
  end

  defp object_changes(table, kind, was, now) do
    gone_or_changed =
      for {name, sql} <- Enum.sort(was),
          Map.get(now, name) != sql,
          do: "#{kind} #{name} on #{table} is #{fate(now, name)}"

    added =
      for {name, sql} <- Enum.sort(now),
          not Map.has_key?(was, name),
          breaks_writes?(kind, sql),
          do: "#{table} gains #{kind} #{name}"

    gone_or_changed ++ added
  end

  defp fate(now, name), do: if(Map.has_key?(now, name), do: "changed", else: "gone")

  # An older engine's writes to a table it has can fail on a new unique index
  # or a new trigger, or do something else; a plain index it reads past.
  defp breaks_writes?("trigger", _sql), do: true
  defp breaks_writes?("index", sql), do: sql =~ ~r/^\s*CREATE\s+UNIQUE\s+INDEX\b/i

  # The schema `store`'s copy holds (coding.db, which the change tests above
  # use, unless named): every table but SQLite's own, each with its columns in
  # order as `{name, type, not_null, default, primary_key}`, and, for a store
  # in @defined, each table's definition.
  defp schema(conn, store \\ "coding.db") do
    tables = %{"tables" => columns(conn)}
    if store in @defined, do: Map.put(tables, "definitions", definitions(conn)), else: tables
  end

  defp columns(conn) do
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

  # Each table's CREATE TABLE with its indexes and triggers by name, as
  # `sqlite_master` holds them. SQLite's own objects are left out: the
  # autoindex a UNIQUE or PRIMARY KEY constraint makes is in its table's SQL.
  defp definitions(conn) do
    objects =
      rows(
        conn,
        "SELECT type, name, tbl_name, sql FROM sqlite_master WHERE name NOT LIKE 'sqlite~_%' " <>
          "ESCAPE '~' ORDER BY name",
        []
      )

    tables =
      for ["table", table, _table, sql] <- objects,
          into: %{},
          do: {table, %{"sql" => sql, "indexes" => %{}, "triggers" => %{}}}

    Enum.reduce(objects, tables, &defined_on/2)
  end

  defp defined_on(["table", _name, _table, _sql], tables), do: tables

  defp defined_on(["index", name, table, sql], tables),
    do: put_in(tables, [table, "indexes", name], sql)

  defp defined_on(["trigger", name, table, sql], tables),
    do: put_in(tables, [table, "triggers", name], sql)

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
      live["tables"]
      |> Enum.sort()
      |> Enum.map(fn {table, columns} ->
        {table, Jason.OrderedObject.new(Enum.map(columns, &column_pair/1))}
      end)

    Jason.encode!(
      Jason.OrderedObject.new(
        [{"store", store}, {"floors", floors}, {"tables", Jason.OrderedObject.new(tables)}] ++
          rendered_definitions(live)
      ),
      pretty: true
    )
  end

  defp rendered_definitions(%{"definitions" => definitions}) do
    tables =
      for {table, defined} <- Enum.sort(definitions) do
        {table,
         Jason.OrderedObject.new([
           {"sql", defined["sql"]},
           {"indexes", ordered(defined["indexes"])},
           {"triggers", ordered(defined["triggers"])}
         ])}
      end

    [{"definitions", Jason.OrderedObject.new(tables)}]
  end

  defp rendered_definitions(_live), do: []

  defp ordered(map), do: map |> Enum.sort() |> Jason.OrderedObject.new()

  defp fixture(store), do: Path.relative_to_cwd(Path.join(@fixtures, store <> ".json"))

  defp copy!(store) do
    path = Path.join(@fixtures, store <> ".json")

    case File.read(path) do
      {:ok, json} -> json |> Jason.decode!() |> Map.take(["floors", "tables", "definitions"])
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
