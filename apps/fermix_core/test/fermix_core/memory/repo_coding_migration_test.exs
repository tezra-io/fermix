defmodule FermixCore.Memory.RepoCodingMigrationTest do
  use ExUnit.Case, async: true
  alias Exqlite.Sqlite3
  alias FermixCore.Coding.Store.Schema
  alias FermixCore.Memory.Repo
  alias FermixCore.Memory.Repo.CodingInbox
  alias FermixCore.StoreSql, as: DB
  import FermixTestSupport.CodeNotices

  setup do
    c = start!()
    p = client(c, :phone, "phone", "paired-key")
    publish(p, 1)
    assert {:ok, [claim]} = delivery(p, {:claim, 1_000, 20})
    assert {:ok, attempted} = delivery(p, {:attempt, claim, 1_001})
    %{c: c, p: p, attempted: attempted}
  end

  test "losing any or all Code migration records preserves the home, pair, cursor and open receipt",
       %{c: c, p: p, attempted: d} do
    assert {:ok, all} = Repo.migration_versions(server: c.repo)
    assert {:ok, home_id} = Repo.coding(:home_id, server: c.repo)

    with_db(c.path, fn conn ->
      receipt = receipt(conn)

      assert 85 in all

      for key <- Enum.to_list(79..85) ++ [87, 88, 89, :all] do
        filter = if key == :all, do: "IN (79,80,81,82,83,84,85,87,88,89)", else: "=#{key}"
        :ok = Sqlite3.execute(conn, "DELETE FROM schema_migrations WHERE version #{filter}")
        assert :ok = Repo.migrate(server: c.repo)
        assert {:ok, ^all} = Repo.migration_versions(server: c.repo)
        assert {:ok, ^home_id} = Repo.coding(:home_id, server: c.repo)
        assert {:ok, true} = home(p, {:device, p})
        assert receipt(conn) == receipt
        assert {:ok, []} = DB.query_all(conn, "PRAGMA foreign_key_check", [])
      end
    end)

    assert {:ok, :recorded} = delivery(p, {:finish, d, :accepted, 1_002})
  end

  test "a prior delivery lease upgrades in place and counts deferrals independently", %{
    c: c,
    p: p,
    attempted: d
  } do
    with_db(c.path, fn conn ->
      prior = receipt(conn)

      assert :ok =
               Sqlite3.execute(conn, """
               ALTER TABLE coding_notice_delivery DROP COLUMN deferrals;
               DELETE FROM schema_migrations WHERE version=85;
               """)

      assert :ok = Repo.migrate(server: c.repo)
      assert receipt(conn) == prior
      assert {:ok, [[0]]} = DB.query_all(conn, "SELECT deferrals FROM coding_notice_delivery", [])
      assert {:ok, :recorded} = delivery(p, {:finish, d, :deferred, 1_002})

      assert {:ok, [[1, 1]]} =
               DB.query_all(conn, "SELECT attempts,deferrals FROM coding_notice_delivery", [])
    end)
  end

  # The notices from before name no agent and no time. They go, and an app
  # that holds a place among them is told to read its inbox anew.
  test "the inbox migration drops the notices it cannot show and ends every older place" do
    with_db(":memory:", fn conn ->
      deferrals = Schema.deferral_columns().sql

      before = [
        "PRAGMA foreign_keys=ON",
        Schema.home(),
        Schema.routing(),
        Schema.sharing(),
        Schema.recall(),
        Schema.notifications(),
        Schema.stop_routes(),
        deferrals,
        """
        INSERT INTO coding_notices(notice_id,owner,home,executor_id,task_id,turn_id,subject,kind,revision,updated_at)
          VALUES('n1','main','h','lab','orchard','t1','result','completed',1,1),
            ('n2','main','h','lab','cellar','t2','result','failed',1,1);
        INSERT INTO coding_notice_delivery(notice_id,revision,device) VALUES('n1',1,'phone')
        """
      ]

      :ok = Sqlite3.execute(conn, Enum.join(before, ";\n"))
      assert :ok = Sqlite3.execute(conn, Schema.inbox())

      for table <- ~w(coding_notices coding_notice_heads coding_notice_delivery),
          do: assert({:ok, []} = DB.query_all(conn, "SELECT * FROM #{table}", []))

      s = %{home: "h", owner: "main", executor_id: "lab", device: "phone"}
      for place <- 0..2, do: assert({:ok, :reload} = CodingInbox.changes(conn, s, place, 50))
      assert {:ok, %{entries: [], notice_cursor: 3}} = CodingInbox.page(conn, s, nil, 50)
      assert {:ok, %{entries: [], removed: []}} = CodingInbox.changes(conn, s, 3, 50)
    end)
  end

  test "an invalid deferral counter cannot be certified by column name alone", %{c: c} do
    with_db(c.path, fn conn ->
      prior = receipt(conn)

      assert :ok =
               Sqlite3.execute(conn, """
               ALTER TABLE coding_notice_delivery DROP COLUMN deferrals;
               ALTER TABLE coding_notice_delivery ADD COLUMN deferrals TEXT;
               DELETE FROM schema_migrations WHERE version=85;
               """)

      assert {:error, :invalid_deferral_counter} = Repo.migrate(server: c.repo)
      assert {:ok, vs} = Repo.migration_versions(server: c.repo)
      refute 85 in vs
      assert receipt(conn) == prior
    end)
  end

  test "the receipt migration refuses an unfamiliar shape without stamping it or losing data", %{
    c: c
  } do
    with_db(c.path, fn conn ->
      before = receipt(conn)

      :ok =
        Sqlite3.execute(conn, """
        ALTER TABLE coding_notice_delivery ADD COLUMN foreign_shape TEXT;
        DELETE FROM schema_migrations WHERE version=83;
        """)

      assert {:error, {:unexpected_columns, "coding_notice_delivery", _}} =
               Repo.migrate(server: c.repo)

      assert {:ok, vs} = Repo.migration_versions(server: c.repo)
      refute 83 in vs
      assert receipt(conn) == before
    end)
  end

  test "a missing singleton never assigns a fresh identity to an existing home", %{c: c} do
    with_db(c.path, fn conn ->
      :ok =
        Sqlite3.execute(conn, """
        DELETE FROM schema_migrations WHERE version=80;
        DELETE FROM coding_home;
        """)

      assert {:error, :missing_home} = Repo.migrate(server: c.repo)
      assert {:ok, vs} = Repo.migration_versions(server: c.repo)
      refute 80 in vs
      assert {:ok, []} = DB.query_all(conn, "SELECT * FROM coding_home", [])
    end)
  end

  test "a partial routing installation cannot replace or reassign earlier grants", %{c: c, p: p} do
    with_db(c.path, fn conn ->
      :ok =
        Sqlite3.execute(conn, """
        DELETE FROM schema_migrations WHERE version=80;
        DROP TABLE coding_defaults;
        """)

      assert {:error, :incomplete_coding_routes} = Repo.migrate(server: c.repo)
      assert {:ok, true} = home(p, {:device, p})
      assert {:ok, vs} = Repo.migration_versions(server: c.repo)
      refute 80 in vs
    end)
  end

  test "a delivery migration without its change cursor cannot be certified", %{c: c} do
    with_db(c.path, fn conn ->
      :ok =
        Sqlite3.execute(conn, """
        DELETE FROM schema_migrations WHERE version=83;
        DROP TABLE coding_notice_heads;
        """)

      assert {:error, {:missing_table, "coding_notice_heads"}} = Repo.migrate(server: c.repo)
      assert {:ok, vs} = Repo.migration_versions(server: c.repo)
      refute 83 in vs
    end)
  end

  defp receipt(conn) do
    sql = """
    SELECT h.seq,d.notice_id,d.pairing,d.generation,d.attempts,d.next_attempt,d.lease,d.lease_until
    FROM coding_notice_delivery AS d JOIN coding_notice_heads AS h USING(notice_id)
    """

    assert {:ok, [[_, _, "paired-key", _, 1, _, lease, _] = info]} = DB.query_all(conn, sql, [])
    assert is_binary(lease)
    info
  end

  defp with_db(path, fun) do
    {:ok, conn} = Sqlite3.open(path)

    try do
      fun.(conn)
    after
      :ok = Sqlite3.close(conn)
    end
  end
end
