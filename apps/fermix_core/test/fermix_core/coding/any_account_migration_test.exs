defmodule FermixCore.Coding.AnyAccountMigrationTest do
  # Migration 26 of coding.db: Code follows whatever account the CLI is
  # signed in to, so the rows one native session had under two accounts
  # become one. Each test seeds a store as migrations 1-25 left it, opens it
  # and reads what 26 made of it.
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Schema
  alias FermixCore.Harness.MachineStore
  alias FermixCore.StoreFloor
  alias FermixTestSupport.SafeRm

  # The migrations a store had run before Code followed the CLI's account
  # (2-25 of `Harness.MachineStore.Sql`), as they ran then.
  @before_any_account [
    &Schema.device/0,
    &Schema.catalog/0,
    &Schema.link/0,
    &Schema.execution/0,
    &Schema.permissions/0,
    &Schema.project_receipts/0,
    &Schema.details/0,
    &Schema.handoffs/0,
    &Schema.reviews/0,
    &Schema.briefs/0,
    &Schema.native_outcomes/0,
    &Schema.row_changes/0,
    &Schema.login_status/0,
    &Schema.config_reviews/0,
    &Schema.folder_grants/0,
    &Schema.coverage_reason/0,
    &Schema.boot_identity/0,
    &StoreFloor.schema/0,
    &Schema.vendor_message/0,
    &Schema.model_labels/0,
    &Schema.quiet_hold/0,
    &Schema.owner_titles/0,
    &Schema.rename_marks/0,
    &Schema.git_state/0
  ]

  # Both accounts' sources, B the one the CLI is signed in to now, and one
  # native session listed once under each: the owner's named copy under A,
  # a newer discovered one under B.
  @pair """
  INSERT INTO coding_sources(home,owner,vendor,account_id,generation,observed_at,coverage)
    VALUES('h','o','claude','A','gen-a',10,'complete'),('h','o','claude','B','gen-b',20,'complete');
  INSERT INTO coding_login_status(home,owner,vendor,account_id,revision)
    VALUES('h','o','claude','B',2);
  INSERT INTO coding_tasks(task_id,home,owner,folder_id,worktree_root,title,primary_thread,
    membership,revision,updated_at,named)
    VALUES('ta','h','o','f','/w','Plum ledger','ha','manual',3,100,1),
      ('tb','h','o','f','/w','plum ledger draft','hb','discovered',1,200,0);
  INSERT INTO coding_threads(thread_id,task_id,vendor,account_id,native_id,role,source)
    VALUES('ha','ta','claude','A','native-1','primary','cli'),
      ('hb','tb','claude','B','native-1','primary','cli');
  """

  setup do
    home = SafeRm.make_tmp_dir!("coding-any-account")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    path = MachineStore.path(home)
    File.mkdir_p!(Path.dirname(path))
    ddl = Enum.map_join(@before_any_account, "\n", & &1.())

    :ok =
      raw(path, """
      CREATE TABLE schema_migrations (version INTEGER PRIMARY KEY);
      #{ddl}
      WITH RECURSIVE v(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM v WHERE n<25)
        INSERT INTO schema_migrations SELECT n FROM v;
      INSERT INTO coding_project_roots(home,owner,folder_id,root,revision,approved,granted)
        VALUES('h','o','f','/w',1,1,1);
      """)

    %{path: path}
  end

  test "a session listed once per account becomes one, keeping the owner's row and every turn",
       ctx do
    :ok =
      raw(ctx.path, """
      #{@pair}
      UPDATE coding_sources SET coverage='checking' WHERE account_id='B';
      INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,status,started_at,ended_at)
        VALUES('ua','ta',1,'ha','code','start','completed',50,60),
          ('ub','tb',1,'hb','code','continue','completed',150,160);
      INSERT INTO coding_permissions(home,owner,vendor,account_id,preference,revision)
        VALUES('h','o','claude','A','{"mode":"plan"}',4),('h','o','claude','B','{"mode":"default"}',1);
      INSERT INTO coding_suppressed VALUES('h','o','claude','A','gone'),('h','o','claude','B','gone');
      INSERT INTO coding_helpers VALUES('h','o','claude','A','helper-1','native-1','cli',5),
        ('h','o','claude','B','helper-1','native-1','cli',9);
      INSERT INTO coding_file_marks VALUES('h','o','claude','A','/p/native-1.jsonl','stamp');
      """)

    migrate!(ctx.path)
    assert MachineStore.Sql.migration_floors()[26] == 26

    assert rows(ctx.path, "SELECT task_id,title,revision,updated_at FROM coding_tasks") ==
             [["ta", "Plum ledger", 4, 200]]

    assert rows(ctx.path, "SELECT thread_id,task_id,native_id FROM coding_threads") ==
             [["ha", "ta", "native-1"]]

    assert rows(ctx.path, "SELECT turn_id,task_id,seq,thread_id FROM coding_turns ORDER BY seq") ==
             [["ua", "ta", 1, "ha"], ["ub", "ta", 2, "ha"]]

    # The signed-in account's source, which no check holds back any more.
    assert rows(ctx.path, "SELECT home,owner,vendor,generation,coverage FROM coding_sources") ==
             [["h", "o", "claude", "gen-b", "indexing"]]

    assert rows(ctx.path, "SELECT preference,revision FROM coding_permissions") ==
             [[~s({"mode":"default"}), 1]]

    assert rows(ctx.path, "SELECT native_id FROM coding_suppressed") == [["gone"]]
    assert rows(ctx.path, "SELECT observed_at FROM coding_helpers") == [[9]]
    assert rows(ctx.path, "SELECT count(*) FROM coding_file_marks") == [[0]]
    assert rows(ctx.path, "SELECT account_id FROM coding_login_status") == [["B"]]
    assert rows(ctx.path, "PRAGMA foreign_key_check") == []
  end

  # The home recomputes an event's id from its fields and stops the batch
  # on a mismatch, so an event waiting to be read keeps naming the task it
  # was written for, gone or not.
  test "an event the home has not read yet keeps the id its fields hash to", ctx do
    change = %{
      home: "h",
      owner: "o",
      kind: "result",
      task_id: "tb",
      turn_id: "ub",
      subject: "ub",
      revision: 1,
      outcome: "completed"
    }

    :ok =
      raw(ctx.path, """
      #{@pair}
      INSERT INTO coding_changes(home,seq,event_id,owner,kind,task_id,turn_id,subject,revision,
        outcome,created_at)
        VALUES('h',1,'#{Protocol.digest(change)}','o','result','tb','ub','ub',1,'completed',1);
      """)

    migrate!(ctx.path)

    sql = """
    SELECT home,owner,kind,task_id,turn_id,subject,revision,outcome,agent,at,recap,event_id
    FROM coding_changes
    """

    assert [[h, o, kind, task, turn, subject, rev, outcome, agent, at, recap, id]] =
             rows(ctx.path, sql)

    fields = %{
      home: h,
      owner: o,
      kind: kind,
      task_id: task,
      turn_id: turn,
      subject: subject,
      revision: rev,
      outcome: outcome,
      agent: agent,
      at: at,
      recap: recap
    }

    assert task == "tb"
    assert Protocol.digest(fields) == id
  end

  test "a session forgotten under one account and listed under the other stays listed", ctx do
    :ok =
      raw(ctx.path, """
      INSERT INTO coding_sources(home,owner,vendor,account_id,generation,observed_at,coverage)
        VALUES('h','o','claude','A','gen-a',10,'complete'),('h','o','claude','B','gen-b',20,'complete');
      INSERT INTO coding_tasks(task_id,home,owner,folder_id,worktree_root,title,primary_thread,
        membership,revision,updated_at)
        VALUES('tb','h','o','f','/w','Quince notes','hb','discovered',1,200);
      INSERT INTO coding_threads(thread_id,task_id,vendor,account_id,native_id,role,source)
        VALUES('hb','tb','claude','B','native-2','primary','cli');
      INSERT INTO coding_suppressed VALUES('h','o','claude','A','native-2'),
        ('h','o','claude','A','forgotten');
      """)

    migrate!(ctx.path)

    assert rows(ctx.path, "SELECT native_id FROM coding_suppressed") == [["forgotten"]]
    assert rows(ctx.path, "SELECT task_id,native_id FROM coding_threads") == [["tb", "native-2"]]
  end

  test "the copy a session drops gives the kept row its filing and its watch, and no summary is left",
       ctx do
    :ok =
      raw(ctx.path, """
      #{@pair}
      UPDATE coding_tasks SET membership='discovered',archived=1 WHERE task_id='ta';
      UPDATE coding_tasks SET project_id='p1',pinned=1 WHERE task_id='tb';
      INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,status,started_at,ended_at)
        VALUES('ub','tb',1,'hb','code','continue','completed',150,160);
      UPDATE coding_threads SET notify_turn='ub' WHERE thread_id='hb';
      INSERT INTO coding_brief_jobs(task_id,home,owner,project_id,revision,stamp,sources,changed)
        VALUES('tb','h','o','p1',2,'stamp-b','[]',150);
      INSERT INTO coding_briefs VALUES('o','p1','tb',2,'[]','{"goal":"Count the plums."}',150,900);
      """)

    migrate!(ctx.path)

    # Nobody filed either copy: the kept row takes the project it lacks and
    # is archived only if both were.
    assert rows(ctx.path, "SELECT task_id,project_id,pinned,archived FROM coding_tasks") ==
             [["ta", "p1", 1, 0]]

    assert rows(ctx.path, "SELECT thread_id,notify_turn FROM coding_threads") == [["ha", "ub"]]

    # The summaries a model wrote are gone since 33 (M125).
    assert rows(ctx.path, "SELECT name FROM sqlite_master WHERE name LIKE 'coding_brief%'") == []

    assert rows(ctx.path, "PRAGMA foreign_key_check") == []
  end

  # Filing is the owner's only on a copy they filed (`membership` manual);
  # a discovered copy's project is a guess and the CLI sets its archive at
  # each refresh. So a filed copy gives the kept row its filing whole, an
  # ungrouped project included, and copies nobody filed keep any project
  # and are archived only when every copy is.
  test "a copy the owner filed gives the kept row its filing", ctx do
    :ok =
      raw(ctx.path, """
      #{@pair}
      UPDATE coding_tasks SET membership='discovered',project_id='p0' WHERE task_id='ta';
      UPDATE coding_tasks SET membership='manual',project_id='p1',pinned=1,archived=1
        WHERE task_id='tb';
      INSERT INTO coding_tasks(task_id,home,owner,folder_id,worktree_root,title,primary_thread,
        membership,revision,updated_at,archived,project_id,named)
        VALUES('tx','h','o','f','/w','Pear count','hx','discovered',1,100,1,'p2',0),
          ('ty','h','o','f','/w','pear count','hy','discovered',1,200,0,NULL,0),
          ('tm','h','o','f','/w','Fig crate','hm','discovered',1,100,0,'p0',1),
          ('tn','h','o','f','/w','fig crate','hn','manual',1,200,0,NULL,0);
      INSERT INTO coding_threads(thread_id,task_id,vendor,account_id,native_id,role,source)
        VALUES('hx','tx','claude','A','native-7','primary','cli'),
          ('hy','ty','claude','B','native-7','primary','cli'),
          ('hm','tm','claude','A','native-8','primary','cli'),
          ('hn','tn','claude','B','native-8','primary','cli');
      """)

    migrate!(ctx.path)

    assert rows(
             ctx.path,
             "SELECT task_id,membership,project_id,pinned,archived FROM coding_tasks ORDER BY task_id"
           ) == [
             ["ta", "manual", "p1", 1, 1],
             ["tm", "manual", nil, 0, 0],
             ["ty", "discovered", "p2", 0, 0]
           ]

    assert rows(ctx.path, "PRAGMA foreign_key_check") == []
  end

  # A third copy: the store holds one slot per session, so the kept row
  # takes the best-ranked copy's and the others are released with their
  # write marks.
  test "of three copies with a slot each but the kept one, the next-ranked keeps its slot",
       ctx do
    :ok =
      raw(ctx.path, """
      #{@pair}
      INSERT INTO coding_sources(home,owner,vendor,account_id,generation,observed_at,coverage)
        VALUES('h','o','claude','C','gen-c',30,'complete');
      INSERT INTO coding_tasks(task_id,home,owner,folder_id,worktree_root,title,primary_thread,
        membership,revision,updated_at)
        VALUES('tc','h','o','f','/w','plum ledger copy','hc','discovered',1,300);
      INSERT INTO coding_threads(thread_id,task_id,vendor,account_id,native_id,role,source)
        VALUES('hc','tc','claude','C','native-1','primary','cli');
      INSERT INTO coding_reservations(holder,source,generation,request_id,state,updated_at)
        VALUES('hb','code','lease-b','r-b','releasing',160),('hc','code','lease-c','r-c','idle',260);
      INSERT INTO coding_writes(root,holder) VALUES('/w','hb'),('/x','hc');
      """)

    migrate!(ctx.path)

    assert rows(ctx.path, "SELECT task_id FROM coding_tasks") == [["ta"]]

    assert rows(ctx.path, "SELECT holder,request_id,state FROM coding_reservations") ==
             [["ha", "r-c", "idle"]]

    assert rows(ctx.path, "SELECT root,holder FROM coding_writes") == [["/x", "ha"]]
    assert rows(ctx.path, "PRAGMA foreign_key_check") == []
  end

  # The store goes on to the newest migration, which drops the review child
  # the copy also had.
  test "the dropped copy's helpers, questions and slot move to the kept row", ctx do
    :ok =
      raw(ctx.path, """
      #{@pair}
      INSERT INTO coding_threads(thread_id,task_id,vendor,account_id,native_id,role,source)
        VALUES('hh','tb','claude','B','helper-n','helper','cli'),
          ('hr','tb','claude','B',NULL,'review','code');
      INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,status,started_at,ended_at)
        VALUES('ub','tb',1,'hb','code','continue','completed',150,160),
          ('ur','tb',2,'hr','code','review_once','completed',170,180);
      INSERT INTO coding_reviews(review_id,source_turn,base,manifest,fingerprint)
        VALUES('hr','ub','base','[]','print');
      INSERT INTO coding_questions(decision_id,task_id,turn_id,worker,digest,state,opened_at)
        VALUES('q1','tb','ub','worker','digest','resolved',155);
      INSERT INTO coding_reservations(holder,source,generation,request_id,state,updated_at)
        VALUES('hb','code','lease','send','idle',160);
      INSERT INTO coding_writes(root,holder) VALUES('/w','hb');
      """)

    migrate!(ctx.path)

    assert rows(ctx.path, "SELECT thread_id,task_id,role FROM coding_threads ORDER BY thread_id") ==
             [["ha", "ta", "primary"], ["hh", "ta", "helper"]]

    assert rows(ctx.path, "SELECT turn_id,task_id,thread_id FROM coding_turns ORDER BY seq") ==
             [["ub", "ta", "ha"]]

    assert rows(ctx.path, "SELECT decision_id,task_id FROM coding_questions") == [["q1", "ta"]]
    assert rows(ctx.path, "SELECT holder,state FROM coding_reservations") == [["ha", "idle"]]
    assert rows(ctx.path, "SELECT root,holder FROM coding_writes") == [["/w", "ha"]]
    assert rows(ctx.path, "PRAGMA foreign_key_check") == []
  end

  # A session holds one live turn, so the dropped copy's ends as the store
  # ends a turn whose end nobody saw: unknown, its questions expired and
  # its receipt settled.
  test "a live turn in each copy: the dropped copy's ends unknown", ctx do
    :ok =
      raw(ctx.path, """
      #{@pair}
      INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,status,started_at)
        VALUES('ua','ta',1,'ha','code','continue','running',50),
          ('ub','tb',1,'hb','code','continue','running',150);
      INSERT INTO coding_questions(decision_id,task_id,turn_id,worker,digest,state,opened_at)
        VALUES('qa','ta','ua','worker','digest','pending',55),
          ('qb','tb','ub','worker','digest','pending',155);
      INSERT INTO coding_requests(home,actor,request_id,digest,action,expected_rev,holder,task_id,
        turn_id,generation,phase,created_at)
        VALUES('h','phone','send-a','d','continue',2,'ha','ta','ua','lease-a','running',50),
          ('h','phone','send-b','d','continue',0,'hb','tb','ub','lease-b','running',150);
      INSERT INTO coding_reservations(holder,source,generation,request_id,state,updated_at)
        VALUES('ha','code','lease-a','send-a','running',50),
          ('hb','code','lease-b','send-b','running',150);
      INSERT INTO coding_writes(root,holder) VALUES('/w','ha'),('/x','hb');
      """)

    migrate!(ctx.path)

    assert rows(ctx.path, """
           SELECT turn_id,task_id,status,outcome,ended_at IS NOT NULL FROM coding_turns
           ORDER BY turn_id
           """) == [["ua", "ta", "running", nil, 0], ["ub", "ta", "unknown", "unknown", 1]]

    assert rows(ctx.path, "SELECT decision_id,state FROM coding_questions ORDER BY decision_id") ==
             [["qa", "pending"], ["qb", "expired"]]

    assert rows(ctx.path, "SELECT request_id,phase FROM coding_requests ORDER BY request_id") ==
             [["send-a", "running"], ["send-b", "settled"]]

    assert rows(ctx.path, "SELECT holder,request_id FROM coding_reservations") ==
             [["ha", "send-a"]]

    assert rows(ctx.path, "SELECT root,holder FROM coding_writes") == [["/w", "ha"]]
    assert rows(ctx.path, "PRAGMA foreign_key_check") == []
  end

  # A helper another session started can be listed as a session of its own
  # under the other account; the session whose own CLI session it is keeps it.
  test "a session keeps its native session over a newer helper thread that shares it", ctx do
    :ok =
      raw(ctx.path, """
      INSERT INTO coding_sources(home,owner,vendor,account_id,generation,observed_at,coverage)
        VALUES('h','o','claude','A','gen-a',10,'complete'),('h','o','claude','B','gen-b',20,'complete');
      INSERT INTO coding_tasks(task_id,home,owner,folder_id,worktree_root,title,primary_thread,
        membership,revision,updated_at,named)
        VALUES('ta','h','o','f','/w','Plum ledger','ha','manual',3,100,1),
          ('tc','h','o','f','/w','Pear audit','hc','discovered',1,300,0);
      INSERT INTO coding_threads(thread_id,task_id,vendor,account_id,native_id,role,source,source_path)
        VALUES('ha','ta','claude','A','native-1','primary','cli','/p/native-1.jsonl'),
          ('hc','tc','claude','B','native-9','primary','cli','/p/native-9.jsonl'),
          ('hx','tc','claude','B','native-1','helper','cli','/p/native-1.jsonl');
      """)

    migrate!(ctx.path)

    assert rows(ctx.path, "SELECT thread_id,native_id,source_path FROM coding_threads ORDER BY 1") ==
             [
               ["ha", "native-1", "/p/native-1.jsonl"],
               ["hc", "native-9", "/p/native-9.jsonl"],
               ["hx", nil, nil]
             ]
  end

  test "a store whose sessions each have one row keeps every row and revision", ctx do
    :ok =
      raw(ctx.path, """
      INSERT INTO coding_sources(home,owner,vendor,account_id,generation,observed_at,coverage)
        VALUES('h','o','claude','A','gen-a',10,'complete'),('h','o','codex','A','gen-c',10,'complete');
      INSERT INTO coding_tasks(task_id,home,owner,folder_id,worktree_root,title,primary_thread,
        membership,revision,updated_at,named,project_id,pinned)
        VALUES('ta','h','o','f','/w','Plum ledger','ha','manual',3,100,1,'p1',1),
          ('tb','h','o','f','/w','Pear audit','hb','discovered',5,200,0,NULL,0);
      INSERT INTO coding_threads(thread_id,task_id,vendor,account_id,native_id,role,source,notify_turn)
        VALUES('ha','ta','claude','A','native-1','primary','cli','ua'),
          ('hb','tb','codex','A','native-1','primary','cli',NULL),
          ('hh','ta','claude','A','helper-1','helper','cli',NULL);
      INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,status,started_at,ended_at)
        VALUES('ua','ta',1,'ha','code','start','completed',50,60),
          ('ub','tb',1,'hb','code','continue','running',150,NULL);
      """)

    tasks = "SELECT * FROM coding_tasks ORDER BY task_id"
    turns = "SELECT * FROM coding_turns ORDER BY turn_id"

    threads =
      "SELECT thread_id,task_id,vendor,native_id,role,source,notify_turn FROM coding_threads ORDER BY 1"

    index = "SELECT revision,(SELECT count(*) FROM coding_row_changes) FROM coding_index"
    before = Enum.map([threads, index], &rows(ctx.path, &1))
    listed = rows(ctx.path, tasks)
    turned = rows(ctx.path, turns)

    migrate!(ctx.path)

    assert Enum.map([threads, index], &rows(ctx.path, &1)) == before
    # 48 adds the folders a session works in beside its own, and none were sent.
    assert rows(ctx.path, tasks) == Enum.map(listed, &(&1 ++ [nil]))
    # 27 adds one column to a turn and 32 three: nothing in them, and none. 42 adds
    # that it takes a steer, as each did. 45 adds the limits it ran into, and none, and 47
    # its fast mode, which none was sent.
    assert rows(ctx.path, turns) == Enum.map(turned, &(&1 ++ [nil, 0, 0, nil, 1, nil, nil]))
  end

  # Migrations run with foreign keys off and check them before they
  # commit: a row that names nothing leaves the store at 25, as it was.
  test "a row that names nothing leaves the store as it was", ctx do
    :ok =
      raw(ctx.path, """
      #{@pair}
      INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,status,started_at,ended_at)
        VALUES('ux','gone','1','hx','code','start','completed',50,60);
      """)

    assert {:error, {:foreign_key_check, _}} = MachineStore.open(ctx.path)
    assert versions(ctx.path) == Enum.to_list(1..25)

    assert rows(ctx.path, "SELECT task_id FROM coding_tasks ORDER BY 1") == [["ta"], ["tb"]]

    assert rows(ctx.path, "SELECT account_id FROM coding_sources ORDER BY 1") ==
             [["A"], ["B"]]
  end

  defp migrate!(path) do
    assert {:ok, conn} = MachineStore.open(path)
    :ok = Sqlite3.close(conn)
    assert versions(path) == Enum.to_list(1..49)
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
end
