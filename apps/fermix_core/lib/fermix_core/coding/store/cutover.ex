defmodule FermixCore.Coding.Store.Cutover do
  @moduledoc """
  The machine's half of moving the old ledger once: copy its runs, their
  pending startup-file checks and their live writers into
  `device/coding.db` in one transaction, and mark the copy so a lost reply
  resumes instead of copying twice. Runs inside `Harness.MachineStore`;
  the home's half is `Coding.Home.Cutover`.
  """

  alias Exqlite.Sqlite3
  alias FermixCore.Harness.MachineStore.Sql
  alias FermixCore.StoreSql, as: DB

  @doc false
  @spec import_runs(term(), map()) :: {:ok, :imported} | {:error, term()}
  def import_runs(conn, %{source: key, executor_id: id, rows: n, phase: phase} = plan)
      when is_binary(key) and is_binary(id) and is_integer(n) and n >= 0 do
    sql = "SELECT rows FROM coding_ledger_imports WHERE source_id=?"

    with {:ok, ^id} <- Sql.executor_id(conn),
         {:ok, rows} <- DB.query_all(conn, sql, [key]) do
      case rows do
        [[^n]] -> {:ok, :imported}
        [] when phase == "copying" -> copy(conn, plan)
        [] -> {:error, :missing_committed_ledger}
        _ -> {:error, :ledger_inventory_mismatch}
      end
    else
      {:ok, _} -> {:error, :executor_changed}
      {:error, reason} -> {:error, reason}
    end
  end

  # The sole cross-store read is the immutable snapshot. No destination
  # credential or delivery address appears in it. No multi-file commit.
  defp copy(conn, plan) do
    with :ok <- DB.execute(conn, "ATTACH DATABASE ? AS old", [plan.file]) do
      result = DB.in_transaction(conn, fn -> copy_rows(conn, plan) end)

      case Sqlite3.execute(conn, "DETACH DATABASE old") do
        :ok -> result
        {:error, reason} -> {:error, {:detach_ledger, reason}}
      end
    end
  end

  defp copy_rows(conn, plan) do
    marker = "SELECT source_id,executor_id,rows FROM old.coding_ledger_fence WHERE singleton=1"

    copy = """
    INSERT INTO coding_runs(run_id,vendor,status,worktree_root,lock_roots_json,lineage,native_id,created_at)
    SELECT id,vendor,status,worktree_root,lock_roots_json,lineage,vendor_session_id,created_at
    FROM old.coding_legacy_runs
    """

    save = "INSERT INTO coding_ledger_imports VALUES (?,?,unixepoch())"

    with {:ok, [[source, id, count]]}
         when source == plan.source and id == plan.executor_id and count == plan.rows <-
           DB.query_all(conn, marker, []),
         {:ok, n} when n == plan.rows <- DB.execute_changes(conn, copy, []),
         :ok <- migrate_writers(conn),
         :ok <- verify(conn),
         :ok <- DB.execute(conn, save, [source, count]) do
      {:ok, :imported}
    else
      {:ok, _} -> {:error, :ledger_inventory_mismatch}
      {:error, reason} -> {:error, reason}
    end
  end

  defp migrate_writers(conn) do
    Sqlite3.execute(conn, """
    INSERT INTO coding_config_reviews(source,operation,directory,baseline,state)
      SELECT 'one_shot',r.id,j.key,j.value,'pending' FROM old.coding_legacy_runs r,json_each(r.pending_config) j
      WHERE r.pending_config IS NOT NULL;
    INSERT INTO coding_reservations(holder,source,generation,request_id,state,updated_at)
      SELECT id,'one_shot',id,id,'running',unixepoch() FROM old.coding_legacy_runs
      WHERE status IN ('starting','running','submitting','polling');
    INSERT INTO coding_writes(root,holder)
      SELECT DISTINCT j.value, r.id FROM old.coding_legacy_runs r, json_each(r.lock_roots_json) j
      WHERE r.status IN ('starting','running','submitting','polling');
    """)
  end

  defp verify(conn) do
    sql = """
    SELECT id,status,worktree_root,lock_roots_json,vendor_session_id FROM old.coding_legacy_runs
    EXCEPT SELECT run_id,status,worktree_root,lock_roots_json,native_id FROM coding_runs
    LIMIT 1
    """

    case DB.query_all(conn, sql, []) do
      {:ok, []} -> :ok
      {:ok, _} -> {:error, :ledger_inventory_mismatch}
      {:error, reason} -> {:error, reason}
    end
  end
end
