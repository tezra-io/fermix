defmodule FermixCore.Memory.Repo.CodingSql do
  @moduledoc """
  Home-side coding records. These operations run only on the Repo connection.
  A frozen inventory and the rollback fence commit together. The machine can
  read the inventory again after a crash without changing delivery ownership.
  """
  alias Exqlite.Sqlite3
  alias FermixCore.Coding.Store.Projects
  alias FermixCore.Coding.Store.Requests
  alias FermixCore.Coding.Store.Schema
  alias FermixCore.Coding.Store.Stops
  alias FermixCore.Memory.Repo.CodingDelivery
  alias FermixCore.Memory.Repo.CodingInbox
  alias FermixCore.Memory.Repo.CodingNotices
  alias FermixCore.Memory.Repo.CodingRecaps
  alias FermixCore.StoreSql, as: DB

  @freeze """
  CREATE TABLE coding_ledger_fence (
    singleton INTEGER PRIMARY KEY CHECK(singleton=1), executor_id TEXT NOT NULL,
    epoch INTEGER NOT NULL, source_id TEXT NOT NULL, phase TEXT NOT NULL, rows INTEGER NOT NULL
  );
  CREATE TABLE coding_legacy_runs AS
    SELECT id, vendor, status, worktree_root, lock_roots_json, vendor_session_id, created_at,
      CASE WHEN vendor_config_cleared_at IS NULL THEN vendor_config_changes_json END AS pending_config,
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

  @spec install_routing(Sqlite3.db()) :: :ok | {:error, term()}
  def install_routing(conn) when is_reference(conn) do
    sql = """
    SELECT name FROM sqlite_master WHERE type='table' AND name IN ('coding_home','coding_defaults')
    ORDER BY name
    """

    case DB.query_all(conn, sql, []) do
      {:ok, []} -> create_routing(conn)
      {:ok, [["coding_defaults"], ["coding_home"]]} -> with {:ok, _} <- home_id(conn), do: :ok
      {:ok, _partial} -> {:error, :incomplete_coding_routes}
      {:error, reason} -> {:error, reason}
    end
  end

  defp create_routing(conn) do
    with :ok <- Sqlite3.execute(conn, Schema.routing()),
         {:ok, rows} <-
           DB.query_all(conn, "SELECT 1 FROM sqlite_master WHERE name='coding_ledger_fence'", []) do
      adopt_home(conn, rows)
    end
  end

  defp adopt_home(_conn, []), do: :ok

  defp adopt_home(conn, [[1]]),
    do:
      DB.execute(
        conn,
        "UPDATE coding_home SET home=(SELECT source_id FROM coding_ledger_fence)",
        []
      )

  defp home_id(conn) do
    case DB.query_all(conn, "SELECT home FROM coding_home WHERE singleton=1", []) do
      {:ok, [[home]]} when is_binary(home) and home != "" -> {:ok, home}
      {:ok, _} -> {:error, :missing_home}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec execute(term(), atom() | tuple(), String.t()) :: {:ok, term()} | {:error, term()}
  def execute(conn, {:projects, op}, _file), do: Projects.execute(conn, op)

  def execute(conn, {:recaps, op}, _file), do: CodingRecaps.execute(conn, op)

  def execute(conn, {:route, op}, _file), do: Requests.execute(conn, op)

  def execute(conn, :home_id, _file), do: home_id(conn)

  def execute(conn, {:row_info, scope, pairs}, _file)
      when is_list(pairs) and length(pairs) in 1..50 do
    # Join only opaque identifiers. The routing database never receives
    # the executor's session titles, workspace paths or native IDs.
    sql = """
    WITH page AS (
      SELECT json_extract(value,'$[0]') AS id, json_extract(value,'$[1]') AS project
      FROM json_each(?1)
    )
    SELECT page.id,p.label,p.revision,COUNT(n.notice_id)
      FROM page
      LEFT JOIN coding_projects p ON p.home=?2 AND p.owner=?3 AND p.project_id=page.project
        AND EXISTS(SELECT 1 FROM json_each(p.destinations) WHERE json_extract(value,'$.executor_id')=?4)
      LEFT JOIN coding_notices n INDEXED BY coding_unseen ON n.home=?2 AND n.owner=?3 AND n.executor_id=?4 AND n.task_id=page.id
        AND n.kind NOT IN ('request','login') AND n.withdrawn=0 AND n.read_revision<n.revision
      GROUP BY page.id
    """

    with {:ok, ids} <- Jason.encode(pairs),
         {:ok, rows} <- DB.query_all(conn, sql, [ids, scope.home, scope.owner, scope.executor_id]) do
      {:ok,
       Map.new(rows, fn [task, label, revision, n] ->
         {task, %{project_label: label, project_revision: revision, unread_count: n}}
       end)}
    end
  end

  def execute(conn, {:preference, scope}, _file), do: preference(conn, scope)

  def execute(conn, {:default, scope, rev, clear}, _file)
      when is_integer(rev) and is_boolean(clear) do
    DB.in_transaction(conn, fn ->
      with {:ok, %{revision: current}} <- preference(conn, scope) do
        save_default(conn, scope, current, rev, clear)
      end
    end)
  end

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
      run_id,state,created_at) VALUES(?,'main',?,?,?,'one_shot',?,?,'pending',unixepoch())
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

  # The session that run `id` is worked on in, and its turn there.
  def execute(conn, {:run_turn, id, task, turn}, _file)
      when is_binary(id) and is_binary(task) and is_binary(turn) do
    sql = "UPDATE coding_routes SET task_id=?,turn_id=? WHERE origin='one_shot' AND run_id=?"

    case DB.execute_changes(conn, sql, [task, turn, id]) do
      {:ok, 1} -> {:ok, :recorded}
      {:ok, 0} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  def execute(conn, :pending_run_count, _file) do
    sql = "SELECT COUNT(*) FROM coding_routes WHERE origin='one_shot' AND state='pending'"
    with {:ok, [[n]]} <- DB.query_all(conn, sql, []), do: {:ok, n}
  end

  def execute(conn, {:pending_runs, executor, limit}, _file)
      when is_binary(executor) and limit in 1..128 do
    sql = """
    SELECT run_id FROM coding_routes
    WHERE origin='one_shot' AND state='pending' AND executor_id=?
    ORDER BY created_at,run_id LIMIT ?
    """

    DB.query_all(conn, sql, [executor, limit])
  end

  def execute(conn, {:sync_cursor, s}, _file) do
    sql =
      "SELECT COALESCE((SELECT last_seq FROM coding_delivery_offsets WHERE home=? AND executor_id=?),0)"

    with {:ok, [[seq]]} <- DB.query_all(conn, sql, [s.home, s.executor_id]), do: {:ok, seq}
  end

  def execute(conn, :watch_bindings, _file) do
    sql = """
    SELECT home,owner,executor_id,device,client,epoch,binding_revision,generation,pairing
    FROM coding_devices d WHERE d.rowid IN (
      SELECT MAX(rowid) FROM coding_devices WHERE client IS NOT NULL AND owner='main'
      GROUP BY home,owner,executor_id)
    ORDER BY executor_id
    """

    with {:ok, rows} <- DB.query_all(conn, sql, []) do
      {:ok,
       for(
         [h, o, id, d, c, e, r, g, p] <- rows,
         do: %{
           home: h,
           owner: o,
           executor_id: id,
           device: d,
           client: if(c == "phone", do: :phone, else: :desktop),
           epoch: e,
           binding_revision: r,
           generation: g,
           pairing: p
         }
       )}
    end
  end

  def execute(conn, {:delivery, op}, _file), do: CodingDelivery.execute(conn, op)
  def execute(conn, {:notice, s, id}, _file), do: CodingNotices.fetch(conn, s, id)

  def execute(conn, {:change, id, change, held}, _file),
    do: CodingNotices.accept(conn, id, change, held)

  def execute(conn, {:head, s}, _file), do: CodingInbox.head(conn, s)

  def execute(conn, {:inbox, s, before, limit}, _file),
    do: CodingInbox.page(conn, s, before, limit)

  def execute(conn, {:inbox_changes, s, from, limit}, _file),
    do: CodingInbox.changes(conn, s, from, limit)

  def execute(conn, {:read, s, through, task}, _file),
    do: CodingInbox.read(conn, s, through, task)

  def execute(conn, {:sweep, now}, _file), do: CodingInbox.sweep(conn, now)

  # A pending check must not appear in device grants or subscriptions. Each has
  # a ticket of its own, so two of one device at once both stand: the grant or the
  # check's end takes it, and revocation or a Repo restart takes them all.
  def execute(conn, {:begin_continue, s, token}, _file) when is_binary(token) do
    sql = "INSERT INTO temp.code_checks(device,executor,token) VALUES(?,?,?)"

    with :ok <- checks(conn),
         :ok <- DB.execute(conn, sql, [s.device, s.executor_id, token]),
         do: {:ok, :pending}
  end

  def execute(conn, {:end_continue, s, token}, _file) when is_binary(token) do
    sql = "DELETE FROM temp.code_checks WHERE device=? AND executor=? AND token=?"

    with :ok <- checks(conn),
         :ok <- DB.execute(conn, sql, [s.device, s.executor_id, token]),
         do: {:ok, :ended}
  end

  def execute(conn, {:continuing, s, token}, _file) when is_binary(token) do
    sql = "SELECT 1 FROM temp.code_checks WHERE device=? AND executor=? AND token=?"

    with :ok <- checks(conn),
         {:ok, rows} <- DB.query_all(conn, sql, [s.device, s.executor_id, token]),
         do: {:ok, rows == [[1]]}
  end

  # A new pairing withdraws the device's queued Stops; the warning of one
  # not delivered closes once the grant commits.
  def execute(conn, {:grant_device, scope, token}, _file) when is_binary(token) do
    granted =
      DB.in_transaction(conn, fn ->
        sql = "DELETE FROM temp.code_checks WHERE device=? AND executor=? AND token=?"

        with :ok <- checks(conn),
             {:ok, 1} <- DB.execute_changes(conn, sql, [scope.device, scope.executor_id, token]),
             {:ok, marked} <- Stops.marked(conn, scope.device),
             {:ok, :granted} <- grant(conn, scope) do
          Stops.withdrawn(conn, marked)
        else
          {:ok, 0} -> {:error, :not_authorized}
          {:error, reason} -> {:error, reason}
        end
      end)

    with {:ok, withdrawn} <- granted do
      :ok = Stops.closed(withdrawn)
      {:ok, :granted}
    end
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

  # Another app of this device has that computer, over the same link: the same
  # device and binding, under another grant.
  def execute(conn, {:held_by_another, s}, _file) do
    sql = """
    SELECT 1 FROM coding_devices WHERE home=? AND owner=? AND device=? AND executor_id=?
      AND generation!=? AND epoch=? AND binding_revision=?
    """

    with {:ok, rows} <- DB.query_all(conn, sql, device(s) ++ [s.epoch, s.binding_revision]),
         do: {:ok, rows == [[1]]}
  end

  # Unpairing withdraws the device's queued Stops; the warning of one not
  # delivered closes once the revocation commits.
  def execute(conn, {:revoke_all, device}, _file) when is_binary(device) do
    revoked =
      DB.in_transaction(conn, fn ->
        with :ok <- checks(conn),
             {:ok, marked} <- Stops.marked(conn, device),
             :ok <- DB.execute(conn, "DELETE FROM temp.code_checks WHERE device=?", [device]),
             :ok <- DB.execute(conn, "DELETE FROM coding_devices WHERE device=?", [device]),
             :ok <-
               DB.execute(conn, "DELETE FROM coding_notice_delivery WHERE device=?", [device]),
             do: Stops.withdrawn(conn, marked)
      end)

    with {:ok, withdrawn} <- revoked do
      :ok = Stops.closed(withdrawn)
      {:ok, :revoked}
    end
  end

  def execute(_conn, _operation, _file), do: {:error, :unknown_operation}

  defp checks(conn) do
    DB.execute(
      conn,
      """
      CREATE TEMP TABLE IF NOT EXISTS code_checks(
        device TEXT NOT NULL, executor TEXT NOT NULL, token TEXT NOT NULL,
        PRIMARY KEY(device,executor,token)
      )
      """,
      []
    )
  end

  defp grant(conn, scope) do
    sql = """
    INSERT INTO coding_devices(home,owner,device,executor_id,generation,continued_at,client,epoch,binding_revision,pairing)
    VALUES(?,?,?,?,?,unixepoch(),?,?,?,?)
    ON CONFLICT(home,owner,device,executor_id) DO UPDATE SET generation=excluded.generation,
      continued_at=excluded.continued_at,client=excluded.client,epoch=excluded.epoch,
      binding_revision=excluded.binding_revision,pairing=excluded.pairing
    WHERE generation!=excluded.generation OR epoch IS NOT excluded.epoch OR binding_revision IS NOT excluded.binding_revision OR pairing IS NOT excluded.pairing
    """

    data =
      device(scope) ++
        [Atom.to_string(scope.client), scope.epoch, scope.binding_revision, scope[:pairing]]

    with :ok <- DB.execute(conn, sql, data), do: {:ok, :granted}
  end

  defp preference(conn, scope) do
    sql = "SELECT executor_id,revision FROM coding_defaults WHERE home=? AND owner=?"

    case DB.query_all(conn, sql, [scope.home, scope.owner]) do
      {:ok, []} -> {:ok, %{executor_id: nil, revision: 0}}
      {:ok, [[id, rev]]} -> {:ok, %{executor_id: id, revision: rev}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp save_default(_conn, _s, current, rev, _clear) when current != rev,
    do: {:error, {:stale_revision, current}}

  defp save_default(conn, s, rev, rev, clear) do
    sql = """
    INSERT INTO coding_defaults(home,owner,executor_id,revision) VALUES(?,?,?,?)
    ON CONFLICT(home,owner) DO UPDATE SET executor_id=excluded.executor_id,revision=excluded.revision
    """

    id = if clear, do: nil, else: s.executor_id
    with :ok <- DB.execute(conn, sql, [s.home, s.owner, id, rev + 1]), do: preference(conn, s)
  end

  defp device(scope),
    do: [scope.home, scope.owner, scope.device, scope.executor_id, scope.generation]

  @doc "Look up a published one-shot route without re-opening the import on every event."
  @spec run_route(term(), String.t(), GenServer.server()) ::
          {:ok, :import_required | map()} | {:error, term()}
  def run_route(conn, id, store) when is_binary(id) do
    marker = "SELECT 1 FROM sqlite_master WHERE name='coding_ledger_fence'"

    case DB.query_all(conn, marker, []) do
      {:ok, []} -> {:ok, :import_required}
      {:ok, [[1]]} -> published_run(conn, id, store)
      {:error, reason} -> {:error, reason}
    end
  end

  defp published_run(conn, id, store) do
    sql = """
    SELECT f.phase,r.home,r.executor_id FROM coding_ledger_fence f
    LEFT JOIN coding_routes r ON r.run_id=? AND r.origin='one_shot' AND r.state!='pending'
    WHERE f.singleton=1 LIMIT 2
    """

    case DB.query_all(conn, sql, [id]) do
      {:ok, [["copying", _, _]]} ->
        {:ok, :import_required}

      {:ok, [["committed", nil, nil]]} ->
        {:error, :not_found}

      {:ok, [["committed", home, executor]]} when is_binary(executor) ->
        {:ok, %{home: home, executor_id: executor, store: store}}

      {:ok, []} ->
        {:error, :missing_ledger_marker}

      {:ok, _} ->
        {:error, :ledger_inventory_mismatch}

      {:error, reason} ->
        {:error, reason}
    end
  end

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
      SELECT 1,?,?,(SELECT home FROM coding_home),'copying',COUNT(*) FROM coding_legacy_runs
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
      SELECT source_id,'main',lineage,id,executor_id,'one_shot','legacy',id,status,unixepoch()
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
