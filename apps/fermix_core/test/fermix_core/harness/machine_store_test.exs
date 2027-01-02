defmodule FermixCore.Harness.MachineStoreTest do
  # M98 G3a: this machine's coding store, `device/coding.db`. It opens only
  # where a coding agent can run, says why when it cannot open, and never stops
  # what starts after it (AGENTS.md "Cascade roots").
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Exqlite.Sqlite3
  alias FermixCore.Coding.Store.OneShot
  alias FermixCore.Coding.Store.Schema
  alias FermixCore.Harness.MachineStore
  alias FermixCore.StoreFloor
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  setup do
    home = SafeRm.make_tmp_dir!("harness-machine-store")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    %{home: home, path: MachineStore.path(home)}
  end

  defp mark(run_id) do
    %{
      marked_at: ~U[2026-03-14 09:26:53Z],
      run_id: run_id,
      sign_in_file: "/invented/codex-home/auth.json",
      file_stat: %{"size" => 412, "mtime" => 1_773_480_413, "inode" => 90_211}
    }
  end

  describe "where an agent can run" do
    test "the store is made 0600 in a 0700 device folder, with its schema", ctx do
      store = start_supervised!({MachineStore, name: nil, path: ctx.path, open?: true})

      assert MachineStore.status(server: store) == :open
      assert File.stat!(ctx.path).mode |> Bitwise.band(0o777) == 0o600
      assert File.stat!(Path.dirname(ctx.path)).mode |> Bitwise.band(0o777) == 0o700
      assert versions(ctx.path) == Enum.to_list(1..49)
    end

    test "opening it again runs the migrations again and changes nothing", ctx do
      store = start_supervised!({MachineStore, name: nil, path: ctx.path, open?: true})
      assert :ok = MachineStore.put_mark("codex", mark("hr_0a1b2c3d4e5f"), server: store)
      :ok = stop_supervised(MachineStore)

      again = start_supervised!({MachineStore, name: nil, path: ctx.path, open?: true})

      assert MachineStore.status(server: again) == :open
      assert versions(ctx.path) == Enum.to_list(1..49)
      assert {:ok, %{"codex" => %{run_id: "hr_0a1b2c3d4e5f"}}} = MachineStore.marks(server: again)
    end

    test "a grant made before folder grants covers the folders inside it, for its owner only" do
      {:ok, conn} = Sqlite3.open(":memory:")

      try do
        assert :ok =
                 Sqlite3.execute(conn, """
                 CREATE TABLE coding_project_roots(home TEXT,owner TEXT,folder_id TEXT,root TEXT,
                   revision INTEGER,approved INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(home,owner,folder_id));
                 INSERT INTO coding_project_roots VALUES('h','o','a','/w',2,1),('h','o','b','/w/app',1,0),
                   ('h','o','c','/w-b',1,0),('h','x','d','/w/app',1,0);
                 """)

        assert :ok = Sqlite3.execute(conn, Schema.folder_grants())

        sql =
          "SELECT folder_id,approved,granted,revision FROM coding_project_roots ORDER BY folder_id"

        {:ok, stmt} = Sqlite3.prepare(conn, sql)
        {:ok, rows} = Sqlite3.fetch_all(conn, stmt)
        :ok = Sqlite3.release(conn, stmt)
        assert rows == [["a", 1, 1, 2], ["b", 1, 0, 2], ["c", 0, 0, 1], ["d", 0, 0, 1]]
      after
        :ok = Sqlite3.close(conn)
      end
    end

    test "a session the owner filed before titles had their own mark keeps its title" do
      {:ok, conn} = Sqlite3.open(":memory:")

      try do
        assert :ok =
                 Sqlite3.execute(conn, """
                 CREATE TABLE coding_tasks(task_id TEXT PRIMARY KEY,membership TEXT NOT NULL);
                 INSERT INTO coding_tasks VALUES('a','manual'),('b','discovered'),('c','none'),
                   ('d','explicit');
                 """)

        assert :ok = Sqlite3.execute(conn, Schema.owner_titles())

        {:ok, stmt} = Sqlite3.prepare(conn, "SELECT task_id,named FROM coding_tasks ORDER BY 1")
        {:ok, rows} = Sqlite3.fetch_all(conn, stmt)
        :ok = Sqlite3.release(conn, stmt)
        assert rows == [["a", 1], ["b", 0], ["c", 0], ["d", 0]]
      after
        :ok = Sqlite3.close(conn)
      end
    end

    # The ledger move (migration 2) puts one-shot runs in this store, where
    # an engine from before it never looks: such an engine that checks a floor
    # knows only the marks (1) and the floor table (19), and must find Code
    # unavailable here rather than run from the ledger it left behind.
    test "the ledger move sets the floor an engine from before it refuses", ctx do
      assert {:ok, conn} = MachineStore.open(ctx.path)

      try do
        assert StoreFloor.read(conn) == {:ok, [2, 26, 29, 33, 37]}

        assert StoreFloor.check(conn, "coding.db", [1, 19]) ==
                 {:error, {:store_too_new, "coding.db", 2}}
      after
        :ok = Sqlite3.close(conn)
      end
    end

    # Migration 27 gives a turn the Ultracode switch it ran with. A turn from
    # before it says nothing of the switch, and an engine from before it
    # reads past the column.
    test "a store from before the Ultracode switch keeps its turns, with none said", ctx do
      assert {:ok, conn} = MachineStore.open(ctx.path)

      assert :ok =
               Sqlite3.execute(conn, """
               PRAGMA foreign_keys=OFF;
               #{CodingStore.before_recaps()}
               DROP INDEX coding_written;
               DROP INDEX coding_turn_ends;
               DROP TABLE coding_messages;
               DROP TABLE coding_turn_parts;
               DROP INDEX coding_turns_unread;
               ALTER TABLE coding_turns DROP COLUMN unread;
               ALTER TABLE coding_turns DROP COLUMN depth;
               ALTER TABLE coding_turns DROP COLUMN stopped;
               ALTER TABLE coding_turns DROP COLUMN ultracode;
               ALTER TABLE coding_threads DROP COLUMN closing_at;
               ALTER TABLE coding_threads DROP COLUMN closed_at;
               ALTER TABLE coding_changes DROP COLUMN agent;
               ALTER TABLE coding_changes DROP COLUMN at;
               #{Schema.reviews()}
               DELETE FROM schema_migrations WHERE version>=27;
               INSERT INTO coding_sources(home,owner,vendor,generation,coverage)
                 VALUES('h','o','claude','g','complete');
               INSERT INTO coding_tasks(task_id,home,owner,folder_id,worktree_root,title,
                   primary_thread,membership,revision,updated_at)
                 VALUES('task-1','h','o','folder','/w','Pears','thread-1','none',1,10);
               INSERT INTO coding_threads(thread_id,task_id,vendor,role,source)
                 VALUES('thread-1','task-1','claude','primary','code');
               INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,effort,status,
                   started_at)
                 VALUES('turn-1','task-1',1,'thread-1','a','start','low','completed',10);
               """)

      :ok = Sqlite3.close(conn)
      assert versions(ctx.path) == Enum.to_list(1..26)
      assert {:ok, conn} = MachineStore.open(ctx.path)

      try do
        assert StoreFloor.read(conn) == {:ok, [2, 26, 29, 33, 37]}
        {:ok, stmt} = Sqlite3.prepare(conn, "SELECT turn_id,effort,ultracode FROM coding_turns")
        {:ok, rows} = Sqlite3.fetch_all(conn, stmt)
        :ok = Sqlite3.release(conn, stmt)
        assert rows == [["turn-1", "low", nil]]
      after
        :ok = Sqlite3.close(conn)
      end

      assert versions(ctx.path) == Enum.to_list(1..49)
    end

    # Migration 36 says of a hold whether it lets no one else write, which every
    # hold on a Codex session does, and gives the list an index of its own order.
    test "a store from before the kinds of hold knows a Codex hold for an exclusive one", ctx do
      assert {:ok, conn} = MachineStore.open(ctx.path)

      assert :ok =
               Sqlite3.execute(conn, """
               ALTER TABLE coding_turns DROP COLUMN steer;
               ALTER TABLE coding_turns DROP COLUMN limits_reached;
               ALTER TABLE coding_turns DROP COLUMN fast;
               ALTER TABLE coding_tasks DROP COLUMN extra_folders;
               #{CodingStore.before_run_turns()}
               ALTER TABLE coding_sources DROP COLUMN listed_at;
               ALTER TABLE coding_sources DROP COLUMN abilities;
               ALTER TABLE coding_recaps DROP COLUMN not_before;
               DROP INDEX coding_denied;
               ALTER TABLE coding_questions DROP COLUMN denied_call;
               DROP INDEX coding_waiting;
               DROP INDEX coding_listed;
               ALTER TABLE coding_threads DROP COLUMN exclusive;
               ALTER TABLE coding_config_reviews DROP COLUMN confirmed;
               DROP TABLE coding_program_offers;
               DELETE FROM schema_migrations WHERE version>=36;
               INSERT INTO coding_tasks(task_id,home,owner,folder_id,worktree_root,title,
                   primary_thread,membership,revision,updated_at) VALUES
                 ('task-1','h','o','f','/w','Pears','held','none',1,10),
                 ('task-2','h','o','f','/w','Plums','free','none',1,10),
                 ('task-3','h','o','f','/w','Figs','claude','none',1,10);
               INSERT INTO coding_threads(thread_id,task_id,vendor,role,source,holder) VALUES
                 ('held','task-1','codex','primary','cli','external'),
                 ('free','task-2','codex','primary','cli','idle'),
                 ('claude','task-3','claude','primary','cli','external');
               """)

      :ok = Sqlite3.close(conn)
      assert {:ok, conn} = MachineStore.open(ctx.path)

      try do
        sql = "SELECT thread_id,exclusive FROM coding_threads ORDER BY 1"
        {:ok, stmt} = Sqlite3.prepare(conn, sql)
        {:ok, rows} = Sqlite3.fetch_all(conn, stmt)
        :ok = Sqlite3.release(conn, stmt)
        assert rows == [["claude", 0], ["free", 0], ["held", 1]]
      after
        :ok = Sqlite3.close(conn)
      end
    end

    # The words of a turn's failure (migration 20) keep the floor: an engine
    # from before them knows 1-19, reads the store, and starts and ends its
    # turns with the statements it shipped, which name their columns, so the
    # words stay NULL beside the failure it wrote. (Migrations 26, 29,
    # 33 and 37 later set floors of their own, which such an engine refuses.)
    test "the words of a turn's failure keep the floor an engine from before them reads past",
         ctx do
      assert {:ok, conn} = MachineStore.open(ctx.path)

      try do
        assert StoreFloor.read(conn) == {:ok, [2, 26, 29, 33, 37]}
        assert StoreFloor.check(conn, "coding.db", Enum.to_list(1..19) ++ [26, 29, 33, 37]) == :ok
        assert :ok = Sqlite3.execute(conn, "PRAGMA foreign_keys=OFF")

        assert :ok =
                 Sqlite3.execute(conn, """
                 INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,requested_model,
                   parent_turn,base,fingerprint,requested_policy,effort,status,started_at,cursor_start)
                 VALUES('turn-1','task-1',1,'thread-1','code','start',NULL,NULL,NULL,NULL,NULL,NULL,
                   'reserved',unixepoch(),NULL);
                 UPDATE coding_turns SET failure='signed_out',usage=NULL,last_activity=unixepoch()
                   WHERE turn_id='turn-1' AND ended_at IS NULL;
                 """)

        {:ok, stmt} = Sqlite3.prepare(conn, "SELECT failure,vendor_message FROM coding_turns")
        {:ok, rows} = Sqlite3.fetch_all(conn, stmt)
        :ok = Sqlite3.release(conn, stmt)
        assert rows == [["signed_out", nil]]
      after
        :ok = Sqlite3.close(conn)
      end
    end

    # Migration 45. An engine from before it names the columns it reads and writes, so it goes on
    # with a store that has the new one, and the turns it ended name no limit.
    test "a store from before a turn named its limits opens with none, and takes them", ctx do
      store = start_supervised!({MachineStore, name: nil, path: ctx.path, open?: true})
      s = %{home: "home", owner: "owner"}
      r = CodingStore.begin_turn!(store, s.home, ctx.home)
      failed = Map.merge(r, %{failure: "quota", vendor_message: "All used."})
      settle = {:turn, {:settle, failed, "failed", :release}}
      assert {:ok, _} = MachineStore.operation(settle, server: store)
      :ok = stop_supervised(MachineStore)

      assert :ok =
               raw(ctx.path, """
               ALTER TABLE coding_turns DROP COLUMN limits_reached;
               DELETE FROM schema_migrations WHERE version=45;
               """)

      again = start_supervised!({MachineStore, name: nil, path: ctx.path, open?: true})
      assert versions(ctx.path) == Enum.to_list(1..49)
      catalog = &MachineStore.operation({:catalog, &1}, server: again)

      turn = fn ->
        assert {:ok, %{turns: [turn]}} =
                 catalog.({:details, %{task_id: "task", revision: 1}, nil, 5})

        turn
      end

      assert %{failure: "quota", vendor_message: "All used."} = before = turn.()
      refute is_map_key(before, :limits_reached)
      week = %{minutes: 10_080, model: nil, used: 100, opens_at: 1_804_150_800, mark: :used_up}
      save = {:limits_reached, s, Map.take(r, [:task_id, :turn_id]), [week]}
      assert catalog.(save) == {:ok, :changed}

      told = %{
        "length" => "Week",
        "used" => 100,
        "mark" => "used_up",
        "opens_at" => 1_804_150_800
      }

      assert turn.() == Map.put(before, :limits_reached, [told])

      # It is kept once, and only with a failed turn of that owner's.
      assert catalog.(save) == {:error, :not_found}
      assert catalog.(put_elem(save, 1, %{s | owner: "another"})) == {:error, :not_found}
      assert turn.() == Map.put(before, :limits_reached, [told])
    end

    # Migration 46. An engine from before it never names the new table, so it goes on with a
    # store that has it, and what it kept stands beside.
    test "a store from before a program's offer was kept opens with none, and takes one", ctx do
      store = start_supervised!({MachineStore, name: nil, path: ctx.path, open?: true})
      assert :ok = MachineStore.put_mark("codex", mark("hr_0a1b2c3d4e5f"), server: store)
      :ok = stop_supervised(MachineStore)

      assert :ok =
               raw(ctx.path, """
               DROP TABLE coding_program_offers;
               DELETE FROM schema_migrations WHERE version=46;
               """)

      assert versions(ctx.path) == Enum.to_list(1..45) ++ [47, 48, 49]
      again = start_supervised!({MachineStore, name: nil, path: ctx.path, open?: true})
      assert versions(ctx.path) == Enum.to_list(1..49)
      assert {:ok, %{"codex" => %{run_id: "hr_0a1b2c3d4e5f"}}} = MachineStore.marks(server: again)
      catalog = &MachineStore.operation({:catalog, &1}, server: again)
      assert catalog.({:offer, "antigravity", "plum"}) == {:ok, nil}

      level = %{
        "kind" => "thought_level",
        "name" => "Thinking Level",
        "value" => "high",
        "choices" => [%{"value" => "high", "name" => "High"}]
      }

      assert catalog.({:offered, "antigravity", "plum", [level]}) == {:ok, :changed}
      assert catalog.({:offer, "antigravity", "plum"}) == {:ok, [level]}
    end

    # Migration 47. An engine from before it names the columns it reads and writes, so it goes on
    # with a store that has the new one, and what it runs says nothing of fast mode.
    test "a store from before fast mode keeps its turns, with none said", ctx do
      store = start_supervised!({MachineStore, name: nil, path: ctx.path, open?: true})
      _turn = CodingStore.begin_turn!(store, "home", ctx.home)
      :ok = stop_supervised(MachineStore)

      assert :ok =
               raw(ctx.path, """
               ALTER TABLE coding_turns DROP COLUMN fast;
               DELETE FROM schema_migrations WHERE version=47;
               """)

      sql = "SELECT turn_id,status FROM coding_turns"
      before = rows(ctx.path, sql)
      assert [_turn] = before
      assert {:ok, conn} = MachineStore.open(ctx.path)
      :ok = Sqlite3.close(conn)
      assert versions(ctx.path) == Enum.to_list(1..49)
      assert rows(ctx.path, sql) == before
      assert rows(ctx.path, "SELECT fast FROM coding_turns") == [[nil]]
    end

    # Migration 48. An engine from before it names the columns it reads and writes, so it goes on
    # with a store that has the new one, and runs a session in its own folder alone.
    test "a store from before a session's further folders keeps its sessions, with no list",
         ctx do
      store = start_supervised!({MachineStore, name: nil, path: ctx.path, open?: true})
      _turn = CodingStore.begin_turn!(store, "home", ctx.home)
      :ok = stop_supervised(MachineStore)

      assert :ok =
               raw(ctx.path, """
               ALTER TABLE coding_tasks DROP COLUMN extra_folders;
               DELETE FROM schema_migrations WHERE version=48;
               """)

      sql = "SELECT task_id,folder_id,revision FROM coding_tasks"
      before = rows(ctx.path, sql)
      assert [_session] = before
      assert {:ok, conn} = MachineStore.open(ctx.path)
      :ok = Sqlite3.close(conn)
      assert versions(ctx.path) == Enum.to_list(1..49)
      assert rows(ctx.path, sql) == before
      assert rows(ctx.path, "SELECT extra_folders FROM coding_tasks") == [[nil]]
    end

    # Migration 49. An engine from before it names the columns it reads and writes, so it goes on
    # with a store that has the new ones, and ends a run it finds there as it always did.
    test "a store from before a run could be a turn keeps its runs, with none said", ctx do
      store = start_supervised!({MachineStore, name: nil, path: ctx.path, open?: true})
      {:ok, executor} = MachineStore.operation(:executor_id, server: store)
      one_shot = &MachineStore.operation({:one_shot, executor, &1}, server: store)

      for {id, place} <- [{"hr_pear", "orchard"}, {"hr_plum", "cellar"}] do
        root = Path.join(ctx.home, place)
        run = %{id: id, vendor: "codex", status: "starting", worktree_root: root}

        run =
          Map.merge(run, %{lock_roots: [root], origin_kind: "chat", origin_session_id: "main"})

        assert {:ok, :reserved} = one_shot.({:start, run, OneShot.claim(run, "home", 2)})
      end

      assert {:ok, _} = one_shot.({:finish, "hr_pear", "completed", "done"})
      :ok = stop_supervised(MachineStore)

      assert :ok =
               raw(ctx.path, """
               #{CodingStore.before_run_turns()}
               DELETE FROM schema_migrations WHERE version=49;
               """)

      sql = "SELECT * FROM coding_runs ORDER BY run_id"

      assert [["hr_pear", "codex", "completed" | _], ["hr_plum" | _]] =
               before = rows(ctx.path, sql)

      again = start_supervised!({MachineStore, name: nil, path: ctx.path, open?: true})
      assert versions(ctx.path) == Enum.to_list(1..49)
      assert rows(ctx.path, sql) == for(row <- before, do: row ++ [nil, nil, nil, nil])
      assert MachineStore.Sql.migration_floors()[49] == 0

      # The run at work then ends as one without a turn.
      finish = {:one_shot, executor, {:finish, "hr_plum", "failed", "exit_status"}}
      assert {:ok, {:recorded, "failed"}} = MachineStore.operation(finish, server: again)
      assert rows(ctx.path, "SELECT holder FROM coding_reservations") == []
    end

    test "a newer engine's migration that keeps the floor is read past", ctx do
      store = start_supervised!({MachineStore, name: nil, path: ctx.path, open?: true})
      :ok = MachineStore.put_mark("codex", mark("hr_0a1b2c3d4e5f"), server: store)
      :ok = stop_supervised(MachineStore)
      :ok = raw(ctx.path, "INSERT INTO schema_migrations VALUES (999)")

      again = start_supervised!({MachineStore, name: nil, path: ctx.path, open?: true})

      assert MachineStore.status(server: again) == :open
      assert {:ok, %{"codex" => _}} = MachineStore.marks(server: again)
      assert {:ok, %{"codex" => _}} = MachineStore.marks_at(ctx.path)
      assert 999 in versions(ctx.path)
    end

    test "a floor this engine does not know makes the store unavailable and leaves it as it was",
         ctx do
      store = start_supervised!({MachineStore, name: nil, path: ctx.path, open?: true})
      :ok = MachineStore.put_mark("codex", mark("hr_0a1b2c3d4e5f"), server: store)
      :ok = stop_supervised(MachineStore)

      :ok = raw(ctx.path, "DELETE FROM schema_migrations WHERE version = 17")
      :ok = raw(ctx.path, "INSERT INTO store_floor (floor) VALUES (999)")
      before = versions(ctx.path)
      refusal = {:store_too_new, "coding.db", 999}
      path = ctx.path

      log =
        capture_log(fn ->
          again = start_supervised!({MachineStore, name: nil, path: ctx.path, open?: true})
          assert {:unavailable, ^path, ^refusal} = MachineStore.status(server: again)

          assert {:error, {:store_unavailable, ^refusal}} =
                   MachineStore.operation(:executor_id, server: again)
        end)

      assert log =~ "coding.db was last opened by a newer Fermix"
      assert {:error, ^refusal} = MachineStore.open(ctx.path)
      assert {:error, ^refusal} = MachineStore.marks_at(ctx.path)
      assert {:error, ^refusal} = MachineStore.delete_marks_at(ctx.path, ["codex"])
      assert versions(ctx.path) == before
    end

    # memory.db is checked before anything is written, journal mode
    # included, and so is this store: a store a newer engine left keeps the
    # journal it had and gains no table.
    test "a store a newer engine left is refused before anything is written to it", ctx do
      File.mkdir_p!(Path.dirname(ctx.path))
      :ok = raw(ctx.path, StoreFloor.schema() <> "INSERT INTO store_floor (floor) VALUES (999);")

      assert {:error, {:store_too_new, "coding.db", 999}} = MachineStore.open(ctx.path)
      assert rows(ctx.path, "PRAGMA journal_mode") == [["delete"]]
      assert rows(ctx.path, "SELECT name FROM sqlite_master ORDER BY name") == [["store_floor"]]
    end

    test "a mark is kept per agent, replaced by the next one, and deleted", ctx do
      store = start_supervised!({MachineStore, name: nil, path: ctx.path, open?: true})

      assert MachineStore.marks(server: store) == {:ok, %{}}
      assert :ok = MachineStore.put_mark("codex", mark("hr_0a1b2c3d4e5f"), server: store)
      assert :ok = MachineStore.put_mark("codex", mark("hr_99887766aabb"), server: store)

      claude = %{mark("hr_1234abcd5678") | sign_in_file: nil, file_stat: nil}
      assert :ok = MachineStore.put_mark("claude", claude, server: store)

      assert {:ok, marks} = MachineStore.marks(server: store)

      assert marks["codex"] == %{
               vendor: "codex",
               marked_at: "2026-03-14T09:26:53Z",
               run_id: "hr_99887766aabb",
               sign_in_file: "/invented/codex-home/auth.json",
               file_stat: %{"size" => 412, "mtime" => 1_773_480_413, "inode" => 90_211}
             }

      assert %{sign_in_file: nil, file_stat: nil} = marks["claude"]

      assert :ok = MachineStore.delete_mark("codex", server: store)
      assert {:ok, %{"claude" => _claude}} = MachineStore.marks(server: store)
      assert map_size(elem(MachineStore.marks(server: store), 1)) == 1
    end

    # Migration 43: the table had a list of its own of which harnesses there are.
    test "a store that took marks of two harnesses alone keeps them, and takes a third's", ctx do
      child = {MachineStore, name: nil, path: ctx.path, open?: true}
      store = start_supervised!(child)

      for v <- ~w(codex claude),
          do: :ok = MachineStore.put_mark(v, mark("hr_" <> v), server: store)

      assert {:ok, marked} = MachineStore.marks(server: store)
      :ok = stop_supervised(MachineStore)
      paper = "INSERT INTO coding_agent_marks(vendor,marked_at,run_id) VALUES('paper','t','r');"

      assert :ok =
               raw(ctx.path, """
               ALTER TABLE coding_agent_marks RENAME TO marks_now;
               CREATE TABLE coding_agent_marks (
                 vendor TEXT PRIMARY KEY CHECK (vendor IN ('codex','claude')),
                 marked_at TEXT NOT NULL, run_id TEXT NOT NULL, sign_in_file TEXT, file_stat TEXT);
               INSERT INTO coding_agent_marks SELECT * FROM marks_now;
               DROP TABLE marks_now;
               DELETE FROM schema_migrations WHERE version=43;
               """)

      assert {:error, "CHECK constraint failed" <> _} = raw(ctx.path, paper)

      store = start_supervised!(child)
      assert MachineStore.marks(server: store) == {:ok, marked}
      assert :ok = MachineStore.put_mark("paper", mark("hr_0c1d2e3f4a5b"), server: store)
      assert {:ok, marks} = MachineStore.marks(server: store)
      assert Map.delete(marks, "paper") == marked
      assert %{vendor: "paper", run_id: "hr_0c1d2e3f4a5b"} = marks["paper"]
      assert :ok = MachineStore.delete_marks_at(ctx.path, ["paper"])
      assert MachineStore.marks_at(ctx.path) == {:ok, marked}
    end

    # A newer engine that had the home can leave one.
    test "only a known harness is marked, and another's mark is read past", ctx do
      store = start_supervised!({MachineStore, name: nil, path: ctx.path, open?: true})
      assert :ok = MachineStore.put_mark("codex", mark("hr_0a1b2c3d4e5f"), server: store)
      cursor = mark("hr_1234abcd5678")
      assert_raise ArgumentError, fn -> MachineStore.put_mark("cursor", cursor, server: store) end

      left = "INSERT INTO coding_agent_marks(vendor,marked_at,run_id) VALUES('cursor','t','r')"
      assert :ok = raw(ctx.path, left)
      assert {:ok, %{"codex" => _} = marks} = MachineStore.marks(server: store)
      assert map_size(marks) == 1
      assert MachineStore.marks_at(ctx.path) == {:ok, marks}
    end

    test "another engine reads the marks on a read-only connection of its own", ctx do
      store = start_supervised!({MachineStore, name: nil, path: ctx.path, open?: true})
      :ok = MachineStore.put_mark("codex", mark("hr_0a1b2c3d4e5f"), server: store)

      assert {:ok, %{"codex" => %{run_id: "hr_0a1b2c3d4e5f"}}} = MachineStore.marks_at(ctx.path)
    end

    test "marks are cleared on a connection of its own, as a computer clears them", ctx do
      store = start_supervised!({MachineStore, name: nil, path: ctx.path, open?: true})
      :ok = MachineStore.put_mark("codex", mark("hr_0a1b2c3d4e5f"), server: store)
      :ok = MachineStore.put_mark("claude", mark("hr_1234abcd5678"), server: store)

      assert :ok = MachineStore.delete_marks_at(ctx.path, ["codex"])
      assert {:ok, marks} = MachineStore.marks(server: store)
      assert Map.keys(marks) == ["claude"]
    end
  end

  describe "where no agent can run" do
    test "no file is made; reads find no mark, nothing is deleted, a mark says why", ctx do
      store = start_supervised!({MachineStore, name: nil, path: ctx.path, open?: false})

      assert MachineStore.status(server: store) == :absent
      assert MachineStore.marks(server: store) == {:ok, %{}}

      assert MachineStore.put_mark("codex", mark("hr_0a1b2c3d4e5f"), server: store) ==
               {:error, :no_coding_agent}

      assert MachineStore.delete_mark("codex", server: store) == :ok
      assert MachineStore.marks_at(ctx.path) == {:ok, %{}}
      assert MachineStore.delete_marks_at(ctx.path, ["codex"]) == :ok
      refute File.exists?(ctx.path)
      refute File.exists?(Path.dirname(ctx.path))
    end
  end

  describe "a store that cannot open" do
    setup ctx do
      # A file where the device folder would be: nothing under it can be made.
      File.write!(Path.join(ctx.home, "device"), "")
      :ok
    end

    test "stays up, says why, and answers every request with it", ctx do
      store = start_supervised!({MachineStore, name: nil, path: ctx.path, open?: true})
      path = ctx.path

      assert {:unavailable, ^path, :enotdir} = MachineStore.status(server: store)
      assert {:error, {:store_unavailable, :enotdir}} = MachineStore.marks(server: store)

      assert {:error, {:store_unavailable, :enotdir}} =
               MachineStore.put_mark("codex", mark("hr_0a1b2c3d4e5f"), server: store)

      assert {:error, :enotdir} = MachineStore.marks_at(ctx.path)
      assert {:error, :enotdir} = MachineStore.delete_marks_at(ctx.path, ["codex"])
    end

    test "under a rest_for_one parent, the children after it start and stay up", ctx do
      children = [
        %{
          id: :store,
          start: {MachineStore, :start_link, [[name: nil, path: ctx.path, open?: true]]}
        },
        %{id: :after, start: {Agent, :start_link, [fn -> :after end]}}
      ]

      sup =
        start_supervised!(%{
          id: :parent,
          start: {Supervisor, :start_link, [children, [strategy: :rest_for_one]]},
          type: :supervisor
        })

      assert [{:after, after_pid, _, _}, {:store, store, _, _}] = Supervisor.which_children(sup)

      for _ <- 1..3 do
        assert {:error, {:store_unavailable, _reason}} = MachineStore.marks(server: store)

        assert {:error, {:store_unavailable, _reason}} =
                 MachineStore.put_mark("codex", mark("hr_0a1b2c3d4e5f"), server: store)
      end

      assert [{:after, ^after_pid, _, _}, {:store, ^store, _, _}] = Supervisor.which_children(sup)
    end
  end

  describe "an operation that raises" do
    test "is answered store_failed and rolled back, and nothing after the store stops", ctx do
      children = [
        %{
          id: :store,
          start: {MachineStore, :start_link, [[name: nil, path: ctx.path, open?: true]]}
        },
        %{id: :after, start: {Agent, :start_link, [fn -> :after end]}}
      ]

      sup =
        start_supervised!(%{
          id: :parent,
          start: {Supervisor, :start_link, [children, [strategy: :rest_for_one]]},
          type: :supervisor
        })

      assert [{:after, after_pid, _, _}, {:store, store, _, _}] = Supervisor.which_children(sup)
      assert {:ok, executor} = MachineStore.operation(:executor_id, server: store)

      run = %{
        id: "hr_0a1b2c3d4e5f",
        vendor: "codex",
        status: "starting",
        worktree_root: ctx.home,
        lock_roots: [ctx.home]
      }

      claim = OneShot.claim(run, "invented-home", 2)

      # A run without its vendor raises inside the admission transaction, after
      # the reservation and its receipt were written.
      broken = {:one_shot, executor, {:start, Map.delete(run, :vendor), claim}}

      log =
        capture_log(fn ->
          assert {:error, {:store_failed, :error}} =
                   MachineStore.operation(broken, server: store)
        end)

      assert length(String.split(log, "coding store: one_shot.start raised")) == 2
      assert [{:after, ^after_pid, _, _}, {:store, ^store, _, _}] = Supervisor.which_children(sup)

      # Nothing the raise interrupted was kept, and the writer is not left
      # inside the open transaction: the same run is admitted afresh.
      assert {:ok, %{count: 0}} = MachineStore.operation(:restart_snapshot, server: store)

      assert {:ok, :reserved} =
               MachineStore.operation({:one_shot, executor, {:start, run, claim}}, server: store)
    end
  end

  defp raw(path, sql) do
    {:ok, conn} = Sqlite3.open(path)

    try do
      Sqlite3.execute(conn, sql)
    after
      :ok = Sqlite3.close(conn)
    end
  end

  defp versions(path),
    do: path |> rows("SELECT version FROM schema_migrations ORDER BY version") |> List.flatten()

  defp rows(path, sql) do
    {:ok, conn} = Sqlite3.open(path, mode: :readonly)
    {:ok, stmt} = Sqlite3.prepare(conn, sql)
    {:ok, rows} = Sqlite3.fetch_all(conn, stmt)
    :ok = Sqlite3.release(conn, stmt)
    :ok = Sqlite3.close(conn)
    rows
  end

  # A sign-in mark is never worth a run: a store that does not answer in time,
  # or is not there, answers its caller (the Manager, after a hand-off and at
  # boot) as unavailable, and the caller goes on.
  describe "a store that does not answer" do
    test "every call answers unavailable, and the caller is not stopped" do
      mute = start_supervised!(%{id: :mute_store, start: {Task, :start_link, [&never_answer/0]}})
      opts = [server: mute, timeout: 0]

      assert MachineStore.status(opts) == {:error, {:store_unavailable, :timeout}}
      assert MachineStore.marks(opts) == {:error, {:store_unavailable, :timeout}}

      assert MachineStore.put_mark("codex", mark("hr_0a1b2c3d4e5f"), opts) ==
               {:error, {:store_unavailable, :timeout}}

      assert MachineStore.delete_mark("codex", opts) == {:error, {:store_unavailable, :timeout}}
      assert Process.alive?(mute)
    end

    test "a store that is not running answers unavailable too" do
      gone = :"harness_machine_store_gone_#{System.unique_integer([:positive])}"
      assert MachineStore.marks(server: gone) == {:error, {:store_unavailable, :not_running}}
    end
  end

  defp never_answer do
    receive do
      :never -> :ok
    end
  end
end
