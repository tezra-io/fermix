defmodule FermixCore.Coding.DropReviewsMigrationTest do
  # Migration 29 of coding.db drops the review children and their table.
  # Each test seeds a store as migrations 1-28 left it, opens it and compares
  # every table with what it held before.
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Schema
  alias FermixCore.Harness.MachineStore
  alias FermixCore.StoreFloor
  alias FermixTestSupport.SafeRm

  # Migrations 2-28 of `Harness.MachineStore.Sql`, as they ran.
  @before_drop [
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
    &Schema.git_state/0,
    &Schema.any_account/0,
    &Schema.ultracode/0,
    &Schema.closing_marks/0
  ]

  # Session `pears` with a helper, two turns of its own, a finished review
  # between them and an external turn its owner asked to hear about. Session
  # `figs` continued from one of that review's findings.
  @finished """
  INSERT INTO coding_tasks(task_id,home,owner,folder_id,worktree_root,title,primary_thread,
    project_id,membership,revision,updated_at,named)
    VALUES('pears','h','o','f','/pears','Pear ledger','pears-main','p1','manual',7,400,1),
      ('figs','h','o','f','/figs','Fig crate','figs-main',NULL,'discovered',3,500,0);
  INSERT INTO coding_threads(thread_id,task_id,vendor,native_id,role,source,parent_turn,notify_turn)
    VALUES('pears-main','pears','claude','n-1','primary','code',NULL,'pears-3'),
      ('pears-helper','pears','claude','n-2','helper','cli',NULL,NULL),
      ('pears-review','pears','codex',NULL,'review','code','pears-1',NULL),
      ('figs-main','figs','codex','n-3','primary','code',NULL,NULL);
  INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,parent_turn,status,
    started_at,ended_at,outcome)
    VALUES('pears-1','pears',1,'pears-main','phone','start',NULL,'completed',100,110,'completed'),
      ('looked','pears',2,'pears-review','phone','review_once','pears-1','completed',200,210,'completed'),
      ('pears-2','pears',3,'pears-main','phone','continue',NULL,'completed',300,310,'completed'),
      ('pears-3','pears',4,'pears-main','cli','external',NULL,'observed',390,400,NULL),
      ('figs-1','figs',1,'figs-main','phone','continue',NULL,'completed',490,500,'completed');
  INSERT INTO coding_reviews(review_id,source_turn,base,manifest,fingerprint,findings)
    VALUES('pears-review','pears-1','base','[{"name":"ledger.ex"}]','print',
      '[{"id":"finding-1","text":"The pears are counted twice.","anchor":null,"severity":null}]');
  INSERT INTO coding_requests(home,actor,request_id,digest,action,expected_rev,holder,task_id,
    turn_id,generation,phase,created_at)
    VALUES('h','phone','ask-1','d','start',0,'pears-main','pears','pears-1','g-1','settled',100),
      ('h','phone','ask-look','d','review_once',4,'pears-review','pears','looked','g-2','settled',200),
      ('h','phone','ask-2','d','continue',5,'pears-main','pears','pears-2','g-3','settled',300),
      ('h','phone','ask-3','d','continue',2,'figs-main','figs','figs-1','g-4','settled',490);
  INSERT INTO coding_questions(decision_id,task_id,turn_id,worker,digest,state,opened_at)
    VALUES('own','pears','pears-2','w','d','resolved',305),
      ('review-card','pears','looked','w','d','expired',205);
  INSERT INTO coding_config_reviews(source,operation,directory,baseline,state,observed)
    VALUES('code','pears-1','/pears',NULL,'accepted',NULL),
      ('code','looked','/pears',NULL,'reverted',NULL),
      ('code','looked','/pears/kept','{}','pending','seen'),
      ('one_shot','looked','/pears',NULL,'accepted',NULL);
  INSERT INTO coding_helpers VALUES('h','o','claude','n-2','n-1','cli',5);
  """

  # Session `plums` with a review whose process group 4242 may still run, and
  # session `limes` with one that was reserved and never started.
  @unfinished """
  INSERT INTO coding_tasks(task_id,home,owner,folder_id,worktree_root,title,primary_thread,
    membership,revision,updated_at)
    VALUES('plums','h','o','f','/plums','Plum tart','plums-main','manual',5,600),
      ('limes','h','o','f','/limes','Lime cordial','limes-main','manual',2,700);
  INSERT INTO coding_threads(thread_id,task_id,vendor,role,source,parent_turn)
    VALUES('plums-main','plums','claude','primary','code',NULL),
      ('plums-review','plums','codex','review','code','plums-1'),
      ('limes-main','limes','claude','primary','code',NULL),
      ('limes-review','limes','claude','review','code','limes-1');
  INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,status,started_at,ended_at)
    VALUES('plums-1','plums',1,'plums-main','phone','start','completed',500,510),
      ('running','plums',2,'plums-review','phone','review_once','running',600,NULL),
      ('limes-1','limes',1,'limes-main','phone','start','completed',520,530),
      ('waiting','limes',2,'limes-review','phone','review_once','reserved',700,NULL);
  INSERT INTO coding_reviews(review_id,source_turn,base,manifest,fingerprint)
    VALUES('plums-review','plums-1','base','[]','print'),
      ('limes-review','limes-1','base','[]','print');
  INSERT INTO coding_requests(home,actor,request_id,digest,action,expected_rev,holder,task_id,
    turn_id,generation,phase,created_at)
    VALUES('h','phone','ask-run','d','review_once',4,'plums-review','plums','running','g-5','running',600),
      ('h','phone','ask-wait','d','review_once',1,'limes-review','limes','waiting','g-6','reserved',700);
  INSERT INTO coding_reservations(holder,source,generation,request_id,state,process_group,
    worker_generation,updated_at,boot_id)
    VALUES('plums-review','code','g-5','ask-run','running',4242,'w-1',600,'test-boot'),
      ('limes-review','code','g-6','ask-wait','starting',NULL,NULL,700,NULL);
  INSERT INTO coding_writes(root,holder) VALUES('/plums','plums-review'),('/limes','limes-review');
  INSERT INTO coding_config_reviews(source,operation,directory,baseline,state)
    VALUES('code','running','/plums','{}','watching'),('code','waiting','/limes','{}','watching');
  """

  @review_ids ~w(pears-review looked ask-look plums-review running ask-run limes-review waiting
                 ask-wait)

  setup do
    home = SafeRm.make_tmp_dir!("coding-drop-reviews")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    path = MachineStore.path(home)
    File.mkdir_p!(Path.dirname(path))
    ddl = Enum.map_join(@before_drop, "\n", & &1.())

    :ok =
      raw(path, """
      CREATE TABLE schema_migrations (version INTEGER PRIMARY KEY);
      #{ddl}
      WITH RECURSIVE v(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM v WHERE n<28)
        INSERT INTO schema_migrations SELECT n FROM v;
      INSERT INTO coding_project_roots(home,owner,folder_id,root,revision,approved,granted)
        VALUES('h','o','f','/',1,1,1);
      INSERT INTO coding_sources(home,owner,vendor,generation,coverage)
        VALUES('h','o','claude','gen-a','complete'),('h','o','codex','gen-b','complete');
      """)

    %{path: path}
  end

  test "only the review's rows go; its session and the one a finding went to stay", ctx do
    :ok = raw(ctx.path, @finished)
    before = dump(ctx.path)
    migrate!(ctx.path)
    now = dump(ctx.path)

    refute Map.has_key?(now, "coding_reviews")

    assert gone(before, now) == %{
             "coding_config_reviews" => [["code", "looked", "/pears", nil, "reverted"]],
             "coding_questions" => [["review-card", "pears", "looked", "w", "d"]],
             "coding_requests" => [["h", "phone", "ask-look", "d", "review_once"]],
             "coding_threads" => [["pears-review", "pears", "codex", nil, "review"]],
             "coding_turns" => [["looked", "pears", 2, "pears-review", "phone"]]
           }

    # The reviewed session is as it was, at its revision, and its row is the
    # one row change.
    assert rows(ctx.path, "SELECT task_id,revision,updated_at FROM coding_tasks ORDER BY 1") ==
             [["figs", 3, 500], ["pears", 7, 400]]

    assert Enum.drop(now["coding_row_changes"], length(before["coding_row_changes"])) ==
             [[index(before) + 1, "h", "o", "pears", 7, 0]]

    assert index(now) == index(before) + 1

    # Changed startup settings found during the review still wait for the owner.
    assert rows(ctx.path, "SELECT source,operation,directory,state FROM coding_config_reviews") ==
             [
               ["code", "pears-1", "/pears", "accepted"],
               ["code", "looked", "/pears/kept", "pending"],
               ["one_shot", "looked", "/pears", "accepted"]
             ]
  end

  # The process of an unfinished review keeps its slot and its folder until
  # it is proven gone; one that never started keeps nothing.
  test "an unfinished review frees its session, and its slot once its process is gone", ctx do
    :ok = raw(ctx.path, @unfinished)
    migrate!(ctx.path)

    assert rows(ctx.path, "SELECT thread_id,role FROM coding_threads ORDER BY 1") ==
             [["limes-main", "primary"], ["plums-main", "primary"]]

    assert rows(ctx.path, "SELECT turn_id FROM coding_turns ORDER BY 1") ==
             [["limes-1"], ["plums-1"]]

    assert rows(ctx.path, "SELECT task_id,revision FROM coding_tasks ORDER BY 1") ==
             [["limes", 2], ["plums", 5]]

    for table <- ~w(coding_requests coding_config_reviews),
        do: assert(rows(ctx.path, "SELECT * FROM #{table}") == [])

    assert rows(ctx.path, "SELECT holder,state,process_group FROM coding_reservations ORDER BY 1") ==
             [["limes-review", "fenced", nil], ["plums-review", "fenced", 4242]]

    proof = start_supervised!({Agent, fn -> :ok end})
    check = fn 4242 -> Agent.get(proof, & &1) end

    store =
      start_supervised!(
        {MachineStore, name: nil, path: ctx.path, open?: true, group_check: check}
      )

    assert {:ok, %{held: 1}} = MachineStore.operation(:recheck_fences, server: store)
    assert rows(ctx.path, "SELECT root,holder FROM coding_writes") == [["/plums", "plums-review"]]

    Agent.update(proof, fn _present -> {:error, :esrch} end)

    assert {:ok, %{held: 0, released: 1}} =
             MachineStore.operation(:recheck_fences, server: store)

    for table <- ~w(coding_reservations coding_writes),
        do: assert(rows(ctx.path, "SELECT * FROM #{table}") == [])
  end

  test "nothing in the store names a dropped review any more", ctx do
    :ok = raw(ctx.path, @finished <> @unfinished)
    migrate!(ctx.path)

    named =
      for {table, rows} <- dump(ctx.path),
          row <- rows,
          id <- @review_ids,
          id in row,
          do: {table, id}

    # The changed settings still waiting, another run's own row and the two
    # slots the fence check releases.
    assert Enum.sort(named) == [
             {"coding_config_reviews", "looked"},
             {"coding_config_reviews", "looked"},
             {"coding_reservations", "ask-run"},
             {"coding_reservations", "ask-wait"},
             {"coding_reservations", "limes-review"},
             {"coding_reservations", "plums-review"},
             {"coding_writes", "limes-review"},
             {"coding_writes", "plums-review"}
           ]
  end

  # The home checks an event's id against its fields and reads events with no
  # gap, so one it has yet to read stays, and says the same of the review.
  test "an event of a review the home has not read yet stays", ctx do
    change = %{
      home: "h",
      owner: "o",
      kind: "result",
      task_id: "pears",
      turn_id: "looked",
      subject: "looked",
      revision: 5,
      outcome: "completed"
    }

    :ok =
      raw(ctx.path, """
      #{@finished}
      INSERT INTO coding_changes(home,seq,event_id,owner,kind,task_id,turn_id,subject,revision,
        outcome,created_at)
        VALUES('h',1,'#{Protocol.digest(change)}','o','result','pears','looked','looked',5,
          'completed',210);
      """)

    said = "SELECT home,seq,owner,kind,task_id,turn_id,subject,revision,outcome,created_at"
    before = rows(ctx.path, said <> " FROM coding_changes")
    migrate!(ctx.path)
    assert rows(ctx.path, said <> " FROM coding_changes") == before

    now = Map.merge(change, %{agent: "claude", at: 210, recap: nil})
    assert rows(ctx.path, "SELECT event_id FROM coding_changes") == [[Protocol.digest(now)]]
  end

  # An engine from before 29 reads `coding_reviews`, so it must not open the
  # store.
  test "the store refuses an engine from before it", ctx do
    migrate!(ctx.path)
    {:ok, conn} = Sqlite3.open(ctx.path)

    try do
      assert StoreFloor.check(conn, "coding.db", Enum.to_list(1..28)) ==
               {:error, {:store_too_new, "coding.db", 29}}
    after
      :ok = Sqlite3.close(conn)
    end
  end

  # What each table lost, a changed row named by its first five columns. A
  # later step adds columns to a turn, which its row had none of then.
  defp gone(before, now) do
    for {table, [first | _] = was} <-
          Map.drop(before, ~w(coding_reviews coding_tasks coding_index)),
        kept = Enum.map(Map.fetch!(now, table), &Enum.take(&1, length(first))),
        lost = was -- kept,
        lost != [],
        into: %{},
        do: {table, Enum.map(lost, &Enum.take(&1, 5))}
  end

  defp index(%{"coding_index" => [[1, revision, _secret]]}), do: revision

  defp dump(path) do
    names = "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'"
    for [table] <- rows(path, names), into: %{}, do: {table, rows(path, "SELECT * FROM #{table}")}
  end

  defp migrate!(path) do
    assert {:ok, conn} = MachineStore.open(path)
    :ok = Sqlite3.close(conn)

    assert rows(path, "SELECT version FROM schema_migrations ORDER BY version") ==
             Enum.map(1..35, &[&1])

    assert rows(path, "PRAGMA foreign_key_check") == []
  end

  defp raw(path, sql) do
    {:ok, conn} = Sqlite3.open(path)

    try do
      Sqlite3.execute(conn, sql)
    after
      :ok = Sqlite3.close(conn)
    end
  end

  defp rows(path, sql) do
    {:ok, conn} = Sqlite3.open(path, mode: :readonly)
    {:ok, stmt} = Sqlite3.prepare(conn, sql)
    {:ok, rows} = Sqlite3.fetch_all(conn, stmt)
    :ok = Sqlite3.release(conn, stmt)
    :ok = Sqlite3.close(conn)
    rows
  end
end
