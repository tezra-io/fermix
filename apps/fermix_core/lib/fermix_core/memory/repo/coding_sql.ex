defmodule FermixCore.Memory.Repo.CodingSql do
  @moduledoc """
  Home-side coding records. These operations run only on the Repo connection.
  A frozen inventory and the rollback fence commit together. The machine can
  read the inventory again after a crash without changing delivery ownership.
  """
  alias Exqlite.Sqlite3
  alias FermixCore.Memory.Repo.CodingNotices
  alias FermixCore.Memory.Repo.KeptSql, as: DB

  @freeze """
  CREATE TABLE coding_ledger_fence (
    singleton INTEGER PRIMARY KEY CHECK(singleton=1), executor_id TEXT NOT NULL,
    epoch INTEGER NOT NULL, source_id TEXT NOT NULL, phase TEXT NOT NULL, rows INTEGER NOT NULL
  );
  CREATE TABLE coding_legacy_runs AS
    SELECT id, vendor, status, worktree_root, lock_roots_json, vendor_session_id, created_at,
      CASE WHEN origin_kind='scheduled' THEN 'job:' || COALESCE(parent_job_id,id)
           ELSE 'chat:' || origin_session_id END AS lineage
    FROM harness_runs;
  CREATE UNIQUE INDEX coding_legacy_id ON coding_legacy_runs(id);
  CREATE TRIGGER coding_keep_rows BEFORE DELETE ON coding_legacy_runs
    BEGIN SELECT RAISE(ABORT, 'immutable ledger snapshot'); END;
  CREATE TRIGGER coding_keep_fields BEFORE UPDATE ON coding_legacy_runs
    BEGIN SELECT RAISE(ABORT, 'immutable ledger snapshot'); END;
  CREATE TRIGGER coding_keep_inventory BEFORE INSERT ON coding_legacy_runs
    BEGIN SELECT RAISE(ABORT, 'immutable ledger snapshot'); END;
  """

  @spec execute(term(), atom() | tuple(), String.t()) :: {:ok, term()} | {:error, term()}
  def execute(conn, {:prepare, id, epoch}, file)
      when is_binary(id) and is_integer(epoch) and epoch >= 0 do
    case DB.query_all(conn, "SELECT 1 FROM sqlite_master WHERE name='coding_ledger_fence'", []) do
      {:ok, []} -> freeze(conn, id, epoch, file)
      {:ok, [[1]]} -> plan(conn, id, epoch, file)
      {:error, reason} -> {:error, reason}
    end
  end

  def execute(conn, {:commit_import, source_id, executor_id}, _file)
      when is_binary(source_id) and is_binary(executor_id) do
    sql = "UPDATE coding_ledger_fence SET phase='committed' WHERE source_id=? AND executor_id=?"

    case DB.execute_changes(conn, sql, [source_id, executor_id]) do
      {:ok, 1} -> {:ok, :committed}
      {:ok, _} -> {:error, :executor_changed}
      {:error, reason} -> {:error, reason}
    end
  end

  def execute(conn, {:claim_run, context, claim}, _file) do
    sql = """
    INSERT INTO coding_routes(home,owner,actor,request_id,executor_id,origin,digest,
      run_id,state,created_at) VALUES(?,'owner',?,?,?,'one_shot',?,?,'pending',unixepoch())
    ON CONFLICT(home,actor,request_id) DO NOTHING
    """

    args = [
      context.home,
      claim.actor,
      claim.request_id,
      context.executor_id,
      claim.digest,
      claim.holder
    ]

    case DB.execute_changes(conn, sql, args) do
      {:ok, 1} -> {:ok, :claimed}
      {:ok, 0} -> {:error, :duplicate_run}
      {:error, reason} -> {:error, reason}
    end
  end

  def execute(conn, {:reject_run, id}, _file) when is_binary(id) do
    sql = "DELETE FROM coding_routes WHERE origin='one_shot' AND run_id=? AND state='pending'"
    with :ok <- DB.execute(conn, sql, [id]), do: {:ok, :rejected}
  end

  def execute(conn, :pending_runs, _file) do
    DB.query_all(
      conn,
      """
      SELECT run_id,executor_id FROM coding_routes
      WHERE origin='one_shot' AND state='pending' ORDER BY created_at,run_id LIMIT 129
      """,
      []
    )
  end

  def execute(conn, {:change, id, change}, _file), do: CodingNotices.accept(conn, id, change)

  def execute(conn, {:notices, home, owner, after_seq}, _file),
    do: CodingNotices.page(conn, home, owner, after_seq)

  def execute(conn, {:grant_device, scope}, _file) do
    sql = """
    INSERT INTO coding_devices(home,owner,device,executor_id,generation,continued_at)
    VALUES(?,?,?,?,?,unixepoch())
    ON CONFLICT(home,owner,device,executor_id) DO UPDATE SET generation=excluded.generation,
      continued_at=excluded.continued_at WHERE generation!=excluded.generation
    """

    with :ok <- DB.execute(conn, sql, device(scope)), do: {:ok, :granted}
  end

  def execute(conn, {:device, scope}, _file) do
    sql =
      "SELECT 1 FROM coding_devices WHERE home=? AND owner=? AND device=? AND executor_id=? AND generation=?"

    case DB.query_all(conn, sql, device(scope)) do
      {:ok, [[1]]} -> {:ok, true}
      {:ok, []} -> {:ok, false}
      {:error, reason} -> {:error, reason}
    end
  end

  def execute(conn, {:revoke_device, scope}, _file) do
    sql =
      "DELETE FROM coding_devices WHERE home=? AND owner=? AND device=? AND executor_id=? AND generation=?"

    with :ok <- DB.execute(conn, sql, device(scope)), do: {:ok, :revoked}
  end

  def execute(_conn, _operation, _file), do: {:error, :unknown_operation}

  defp device(scope),
    do: [scope.home, scope.owner, scope.device, scope.executor_id, scope.generation]

  @spec project_run(term(), String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def project_run(conn, id, executor, status)
      when is_binary(id) and is_binary(executor) and is_binary(status) do
    sql = """
    UPDATE coding_routes SET state=? WHERE run_id=? AND executor_id=? AND
      origin='one_shot' AND state='pending'
    """

    case DB.execute_changes(conn, sql, [status, id, executor]) do
      {:ok, 1} -> :ok
      {:ok, _} -> {:error, :machine_ledger_required}
      {:error, reason} -> {:error, reason}
    end
  end

  defp freeze(conn, id, epoch, file) do
    DB.in_transaction(conn, fn ->
      sql = """
      INSERT INTO coding_ledger_fence
      SELECT 1,?,?,lower(hex(randomblob(16))),'copying',COUNT(*) FROM coding_legacy_runs
      """

      with :ok <- Sqlite3.execute(conn, @freeze),
           :ok <- DB.execute(conn, sql, [id, epoch]),
           :ok <- import_routes(conn) do
        plan(conn, id, epoch, file)
      end
    end)
  end

  defp import_routes(conn) do
    DB.execute(
      conn,
      """
      INSERT INTO coding_routes(home,owner,actor,request_id,executor_id,origin,digest,
        run_id,state,created_at)
      SELECT source_id,'owner',lineage,id,executor_id,'one_shot','legacy',id,status,unixepoch()
      FROM coding_legacy_runs CROSS JOIN coding_ledger_fence
      """,
      []
    )
  end

  defp plan(conn, id, epoch, file) do
    sql =
      "SELECT executor_id,epoch,source_id,phase,rows FROM coding_ledger_fence WHERE singleton=1"

    case DB.query_all(conn, sql, []) do
      {:ok, [[^id, _, source, phase, count]]} when phase in ["copying", "committed"] ->
        {:ok, %{phase: phase, source: source, rows: count, executor_id: id, file: file}}

      {:ok, [[_, prior, source, "committed", _]]} when epoch > prior ->
        {:ok, %{phase: "moved", source: source, executor_id: id}}

      {:ok, [[_, _, _, _, _]]} ->
        {:error, :executor_changed}

      {:ok, []} ->
        {:error, :missing_ledger_marker}

      {:error, reason} ->
        {:error, {:ledger_marker, reason}}
    end
  end
end
