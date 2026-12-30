defmodule FermixCore.Coding.ChangeFactsMigrationTest do
  # Migration 30 of coding.db gives each change its session's agent and its
  # time. A change that still waits for its home when it runs gets both, and
  # the ID its fields have, since the home checks a linked computer's.
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.MachineStore
  alias FermixCore.StoreSql, as: DB
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  # `pears` had a question open and a finished turn, `figs` was forgotten
  # after its result, and Claude's sign-in was found missing.
  @waiting """
  INSERT INTO coding_tasks(task_id,home,owner,folder_id,worktree_root,title,primary_thread,
    membership,revision,updated_at)
    VALUES('pears','h','main','f','/pears','Pear ledger','pears-main','manual',7,400);
  INSERT INTO coding_threads(thread_id,task_id,vendor,role,source)
    VALUES('pears-main','pears','claude','primary','code');
  INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,status,started_at,ended_at)
    VALUES('turn-1','pears',1,'pears-main','phone','start','completed',100,110),
      ('turn-2','pears',2,'pears-main','phone','continue','needs_input',300,NULL);
  INSERT INTO coding_questions(decision_id,task_id,turn_id,worker,digest,state,opened_at)
    VALUES('pick','pears','turn-2','w','d','pending',305);
  INSERT INTO coding_changes(home,seq,event_id,owner,kind,task_id,turn_id,subject,revision,outcome,created_at)
    VALUES('h',1,'old-1','main','result','pears','turn-1','result',3,'completed',111),
      ('h',2,'old-2','main','request','pears','turn-2','pick',5,NULL,306),
      ('h',3,'old-3','main','resolved','pears','turn-2','pick',6,NULL,307),
      ('h',4,'old-4','main','login','login.claude','incident','login.claude',1,NULL,200),
      ('h',5,'old-5','main','result','figs','turn-9','result',2,'failed',150),
      ('h',6,'old-6','main','forgotten','figs','figs','forgotten',3,NULL,160);
  """

  test "a waiting change gets its agent, its time and its ID" do
    home = SafeRm.make_tmp_dir!("coding-change-facts")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    path = MachineStore.path(home)
    child = {MachineStore, name: nil, path: path, open?: true}
    start_supervised!(child)
    :ok = stop_supervised(MachineStore)

    raw(path, fn conn ->
      :ok =
        Sqlite3.execute(conn, """
        #{CodingStore.before_recaps()}
        ALTER TABLE coding_changes DROP COLUMN agent;
        ALTER TABLE coding_changes DROP COLUMN at;
        DROP INDEX coding_written;
        DROP INDEX coding_turn_ends;
        DROP TABLE coding_messages;
        DROP TABLE coding_turn_parts;
        DROP INDEX coding_turns_unread;
        ALTER TABLE coding_turns DROP COLUMN unread;
        ALTER TABLE coding_turns DROP COLUMN depth;
        ALTER TABLE coding_turns DROP COLUMN stopped;
        DELETE FROM schema_migrations WHERE version>=30;
        #{@waiting}
        """)
    end)

    store = start_supervised!(child)
    assert {:ok, changes} = MachineStore.operation({:journal, {:pending, "h"}}, server: store)

    assert Enum.map(changes, &{&1.kind, &1.agent, &1.at}) == [
             {"result", "claude", 110},
             {"request", "claude", 305},
             {"resolved", nil, nil},
             {"login", "claude", 200},
             {"result", "codex", 150},
             {"forgotten", nil, nil}
           ]

    for change <- changes,
        do: assert(change.event_id == Protocol.digest(Map.drop(change, [:seq, :event_id])))
  end

  defp raw(path, fun) do
    {:ok, conn} = Sqlite3.open(path)

    try do
      fun.(conn)
      assert {:ok, _} = DB.query_all(conn, "PRAGMA wal_checkpoint(TRUNCATE)", [])
    after
      :ok = Sqlite3.close(conn)
    end
  end
end
