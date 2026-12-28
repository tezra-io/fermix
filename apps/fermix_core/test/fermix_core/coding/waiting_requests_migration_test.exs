defmodule FermixCore.Coding.WaitingRequestsMigrationTest do
  # Migrations 38 and 39 of coding.db: the requests that still wait have an index of
  # their own, so a start looks through none of those that were answered, and one that
  # an app denied says which call it was for.
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias FermixCore.Harness.MachineStore
  alias FermixCore.StoreSql, as: DB
  alias FermixTestSupport.SafeRm

  # `pears` has one request that waits and one that was answered.
  @asked """
  INSERT INTO coding_tasks(task_id,home,owner,folder_id,worktree_root,title,primary_thread,
    membership,revision,updated_at)
    VALUES('pears','h','main','f','/pears','Pear ledger','pears-main','manual',7,400);
  INSERT INTO coding_threads(thread_id,task_id,vendor,role,source)
    VALUES('pears-main','pears','claude','primary','cli');
  INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,status,started_at,ended_at)
    VALUES('turn-1','pears',1,'pears-main','cli','external','observed',100,110);
  INSERT INTO coding_questions(decision_id,task_id,turn_id,worker,digest,state,opened_at)
    VALUES('waits','pears','turn-1','r1','d','pending',305),
      ('done','pears','turn-1','r2','d','resolved',205);
  """

  # A store as it was before a migration, `undone`, opened by this engine again.
  defp upgraded(undone) do
    home = SafeRm.make_tmp_dir!("coding-waiting-requests")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    path = MachineStore.path(home)
    child = {MachineStore, name: nil, path: path, open?: true}
    start_supervised!(child)
    :ok = stop_supervised(MachineStore)
    raw(path, fn conn -> :ok = Sqlite3.execute(conn, undone <> @asked) end)
    start_supervised!(child)
    :ok = stop_supervised(MachineStore)
    path
  end

  test "a store from before it keeps its requests, and finds the waiting ones in place" do
    undone = "DROP INDEX coding_waiting; DELETE FROM schema_migrations WHERE version=38;"

    raw(upgraded(undone), fn conn ->
      assert {:ok, [[38]]} =
               DB.query_all(conn, "SELECT version FROM schema_migrations WHERE version=38", [])

      # `INDEXED BY` fails where the index does not hold what is asked for.
      waiting = """
      SELECT decision_id FROM coding_questions INDEXED BY coding_waiting
      WHERE state IN ('pending','answering')
      """

      assert DB.query_all(conn, waiting, []) == {:ok, [["waits"]]}
      assert DB.query_all(conn, "PRAGMA foreign_key_check", []) == {:ok, []}
    end)
  end

  test "a request from before a denied call was kept names none" do
    undone = """
    DROP INDEX coding_denied; ALTER TABLE coding_questions DROP COLUMN denied_call;
    DELETE FROM schema_migrations WHERE version=39;
    """

    raw(upgraded(undone), fn conn ->
      sql = "SELECT decision_id,state,denied_call FROM coding_questions ORDER BY opened_at"
      kept = [["done", "resolved", nil], ["waits", "pending", nil]]
      assert DB.query_all(conn, sql, []) == {:ok, kept}

      denied = """
      SELECT denied_call FROM coding_questions INDEXED BY coding_denied
      WHERE task_id='pears' AND denied_call IN ('call-1')
      """

      assert DB.query_all(conn, denied, []) == {:ok, []}
    end)
  end

  defp raw(path, fun) do
    {:ok, conn} = Sqlite3.open(path)

    try do
      fun.(conn)
    after
      :ok = Sqlite3.close(conn)
    end
  end
end
