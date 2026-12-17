defmodule FermixCore.Coding.Inventory do
  @moduledoc false
  alias FermixCore.Coding.BriefStore
  alias FermixCore.Coding.Native
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Segments
  alias FermixCore.Memory.Repo.KeptSql, as: DB

  @spec merge(term(), map(), list()) :: {:ok, non_neg_integer()} | {:error, term()}
  def merge(conn, s, rows) when is_map(s) and is_list(rows) and length(rows) <= 50 do
    Enum.reduce_while(rows, {:ok, 0}, fn row, {:ok, n} ->
      case merge_row(conn, s, row) do
        {:ok, count} -> {:cont, {:ok, n + count}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp merge_row(conn, s, row) do
    with {:ok, n} <- observe(conn, s, row), :ok <- mark(conn, s, row), do: {:ok, n}
  end

  @spec mark(term(), map(), map()) :: :ok | {:error, term()}
  def mark(conn, s, %{source_path: path, stamp: stamp})
      when is_binary(path) and is_binary(stamp) do
    sql = """
    INSERT INTO coding_file_marks(home,owner,vendor,account_id,file_path,stamp)
    VALUES(?,?,?,?,?,?) ON CONFLICT(home,owner,vendor,account_id,file_path)
    DO UPDATE SET stamp=excluded.stamp WHERE stamp!=excluded.stamp
    """

    DB.execute(conn, sql, [s.home, s.owner, s.vendor, s.account_id, path, stamp])
  end

  def mark(_conn, _s, _row), do: :ok

  defp observe(conn, s, %{native_id: id, updated_at: at, source: source} = row)
       when is_binary(id) and byte_size(id) in 1..256 and is_integer(at) and is_binary(source) do
    case status(conn, s, id) do
      {:ok, :suppressed} ->
        {:ok, 0}

      {:ok, :new} ->
        create(conn, s, row)

      {:ok, {:known, task, thread, fingerprint, role}} ->
        refresh(conn, row, task, thread, fingerprint, role)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp observe(_conn, _s, _row), do: {:error, :invalid_session}

  defp status(conn, s, id) do
    sql = """
    SELECT NULL,NULL,NULL,NULL FROM coding_suppressed
      WHERE home=?1 AND owner=?2 AND vendor=?3 AND account_id=?4 AND native_id=?5
    UNION ALL SELECT t.task_id,h.thread_id,h.fingerprint,h.role
      FROM coding_threads h JOIN coding_tasks t ON t.task_id=h.task_id
      WHERE t.home=?1 AND t.owner=?2 AND h.vendor=?3 AND h.account_id=?4 AND h.native_id=?5 LIMIT 1
    """

    case DB.query_all(conn, sql, [s.home, s.owner, s.vendor, s.account_id, id]) do
      {:ok, []} -> {:ok, :new}
      {:ok, [[nil | _]]} -> {:ok, :suppressed}
      {:ok, [[task, thread, stamp, role]]} -> {:ok, {:known, task, thread, stamp, role}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp create(conn, s, %{parent_id: parent} = row) when is_binary(parent) do
    case status(conn, s, parent) do
      {:ok, :suppressed} -> {:ok, 0}
      {:ok, :new} -> pending_helper(conn, s, row)
      {:ok, {:known, task, _, _, _}} -> add_helper(conn, s, row, task)
      {:error, reason} -> {:error, reason}
    end
  end

  defp create(conn, s, row) do
    task = Native.id()
    thread = Native.id()

    with :ok <- folder(conn, s, row),
         :ok <- insert_task(conn, s, row, task, thread),
         :ok <- insert_thread(conn, s, row, task, thread, "primary"),
         :ok <- Segments.observe(conn, task, thread, row),
         :ok <- attach_helpers(conn, s, row.native_id, task),
         :ok <- capture(conn, task, row) do
      {:ok, 1}
    end
  end

  defp folder(conn, s, row) do
    sql = """
    INSERT INTO coding_project_roots(home,owner,folder_id,project_id,root,revision)
    VALUES(?,?,?,?,?,1) ON CONFLICT(home,owner,folder_id) DO NOTHING
    """

    DB.execute(conn, sql, [s.home, s.owner, row.folder_id, row[:project_id], row.cwd])
  end

  defp insert_task(conn, s, row, task, thread) do
    sql = """
    INSERT INTO coding_tasks(task_id,home,owner,folder_id,worktree_root,title,primary_thread,
      project_id,membership,revision,archived,updated_at) VALUES(?,?,?,?,?,?,?,?,'discovered',1,?,?)
    """

    DB.execute(conn, sql, [
      task,
      s.home,
      s.owner,
      row.folder_id,
      row.root,
      title(row, s.vendor),
      thread,
      row[:project_id],
      bool(row[:archived]),
      row.updated_at
    ])
  end

  defp insert_thread(conn, s, row, task, thread, role) do
    sql = """
    INSERT INTO coding_threads(thread_id,task_id,vendor,account_id,native_id,role,model_provider,model,
      source,observed_at,holder,source_path,fingerprint)
    VALUES(?,?,?,?,?,?,?,?,CASE WHEN EXISTS (
      SELECT 1 FROM coding_runs WHERE vendor=? AND native_id=?
    ) THEN 'one_shot' ELSE ? END,?,?,?,?)
    """

    DB.execute(conn, sql, [
      thread,
      task,
      s.vendor,
      s.account_id,
      row.native_id,
      role,
      row[:model_provider],
      row[:model],
      s.vendor,
      row.native_id,
      row.source,
      row.updated_at,
      row[:holder] || "unknown",
      row[:source_path],
      Protocol.digest(row)
    ])
  end

  defp refresh(conn, row, task, thread, stamp, role) do
    if stamp == Protocol.digest(row) do
      {:ok, 0}
    else
      with {:ok, 0} <- own_observation(conn, row, thread),
           :ok <- update_thread(conn, row, thread),
           :ok <- Segments.observe(conn, task, thread, row) do
        update_task(conn, row, task, role)
      else
        {:ok, 1} -> released(conn, row, task, thread)
        {:error, why} -> {:error, why}
      end
    end
  end

  # The latest native turn is Fermix's own and the provider saw no process
  # holding the session, so a passive notice's doubt no longer applies.
  defp released(conn, %{holder: "idle"}, task, thread) do
    sql = "UPDATE coding_threads SET holder='idle' WHERE thread_id=? AND holder='unknown'"
    with {:ok, 1} <- DB.execute_changes(conn, sql, [thread]), do: bump(conn, task)
  end

  defp released(_conn, _row, _task, _thread), do: {:ok, 0}

  # A watcher can see a provider's file before or after the driver's
  # terminal event. Only the driver owns its turn, policy and model.
  # A late observation is correlated by native turn ID, never by time.
  defp own_observation(conn, row, thread) do
    sql = """
    UPDATE coding_threads SET source_path=COALESCE(?1,source_path),fingerprint=?2,
      observed_at=MAX(COALESCE(observed_at,0),?3)
    WHERE thread_id=?4 AND (holder='managed' OR
      (holder!='external' AND ?5!='external' AND ?6 IS NOT NULL AND
       ?6=(SELECT native_turn FROM coding_turns WHERE task_id=coding_threads.task_id AND thread_id=?4 AND intent!='external' ORDER BY seq DESC LIMIT 1)))
    """

    DB.execute_changes(conn, sql, [
      row[:source_path],
      Protocol.digest(row),
      row.updated_at,
      thread,
      row[:holder] || "unknown",
      row[:native_turn]
    ])
  end

  defp update_thread(conn, row, thread) do
    sql = """
    UPDATE coding_threads SET observed_at=?,holder=CASE
      WHEN holder='managed' OR (holder='external' AND ?2 IS NULL) THEN holder ELSE COALESCE(?2,'unknown') END,
      source_path=COALESCE(?,source_path),fingerprint=?,model=COALESCE(?,model)
      WHERE thread_id=?
    """

    DB.execute(conn, sql, [
      row.updated_at,
      row[:holder],
      row[:source_path],
      Protocol.digest(row),
      row[:model],
      thread
    ])
  end

  defp update_task(conn, row, task, "primary") do
    sql = """
    UPDATE coding_tasks SET title=CASE WHEN membership='manual' THEN title ELSE COALESCE(?,title) END,revision=revision+1,
      updated_at=MAX(updated_at,?),archived=CASE WHEN membership='discovered' THEN ? ELSE archived END
    WHERE task_id=?
    """

    with {:ok, n} <-
           DB.execute_changes(conn, sql, [row[:title], row.updated_at, bool(row[:archived]), task]),
         :ok <- capture(conn, task, row),
         do: {:ok, n}
  end

  defp update_task(conn, _row, task, _role), do: bump(conn, task)

  defp capture(conn, task, row) do
    event = %{observed: "The provider saved new session activity.", agent: row[:title]}
    BriefStore.observe(conn, task, row.updated_at, event)
  end

  defp pending_helper(conn, s, row) do
    sql = """
    INSERT OR IGNORE INTO coding_helpers(home,owner,vendor,account_id,native_id,parent_id,source,observed_at)
      VALUES(?,?,?,?,?,?,?,?)
    """

    with :ok <-
           DB.execute(conn, sql, [
             s.home,
             s.owner,
             s.vendor,
             s.account_id,
             row.native_id,
             row.parent_id,
             row.source,
             row.updated_at
           ]),
         do: {:ok, 0}
  end

  defp add_helper(conn, s, row, task) do
    with :ok <- insert_thread(conn, s, row, task, Native.id(), "helper"), do: bump(conn, task)
  end

  defp attach_helpers(conn, s, parent, task) do
    where = " WHERE home=? AND owner=? AND vendor=? AND account_id=? AND parent_id=?"
    params = [s.home, s.owner, s.vendor, s.account_id, parent]

    sql = """
    INSERT INTO coding_threads(thread_id,task_id,vendor,account_id,native_id,role,source,observed_at)
      SELECT lower(hex(randomblob(16))),?,vendor,account_id,native_id,'helper',source,observed_at
      FROM coding_helpers
    """

    with :ok <- DB.execute(conn, sql <> where, [task | params]),
         do: DB.execute(conn, "DELETE FROM coding_helpers" <> where, params)
  end

  defp bump(conn, id),
    do:
      DB.execute_changes(conn, "UPDATE coding_tasks SET revision=revision+1 WHERE task_id=?", [id])

  defp title(%{title: name}, _) when is_binary(name) and name != "",
    do: String.slice(name, 0, 160)

  defp title(_, "codex"), do: "Codex session"
  defp title(_, "claude"), do: "Claude Code session"
  defp bool(true), do: 1
  defp bool(_), do: 0
end
