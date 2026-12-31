defmodule FermixCore.Coding.Store.NativeOutcomes do
  @moduledoc """
  Watches belong to the executor and are pinned to a single native turn.
  They never acquire an execution slot. A resumed observation corrects
  the matching receipt rather than creating a second task.

  A session whose harness keeps it in a file is read once for each state of that file, and
  not before the file is found. Of any other, nothing here says that something happened in
  it, so its harness is asked at each look, and no longer than a week after the session's time.
  """
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Store.Journal
  alias FermixCore.Coding.Store.Pages
  alias FermixCore.Coding.Store.Recaps
  alias FermixCore.Coding.Store.Segments
  alias FermixCore.StoreSql, as: DB

  # The work a harness can go on with alone is over long before.
  @asked_s 7 * 24 * 60 * 60

  # A session's time is the database's own where Fermix's turn gave it, so that clock is the
  # one it is held against.
  @pending """
  SELECT t.task_id,t.revision,t.home,t.owner,r.root,h.vendor,h.native_id,h.source_path,
         h.thread_id,h.fingerprint,h.notify_turn,v.turn_id,v.native_turn
    FROM coding_threads h JOIN coding_tasks t ON t.task_id=h.task_id
    JOIN coding_project_roots r ON r.folder_id=t.folder_id AND r.owner=t.owner AND r.home=t.home
    JOIN coding_sources s ON s.vendor=h.vendor AND s.home=t.home AND s.owner=t.owner
    LEFT JOIN coding_turns v ON v.thread_id=h.thread_id AND v.status='unknown' AND v.native_turn IS NOT NULL
    WHERE t.home=? AND t.owner=? AND h.vendor=? AND s.generation=? AND r.approved=1 AND s.coverage!='missing'
      AND h.native_id IS NOT NULL AND h.holder!='managed'
      AND (v.turn_id IS NOT NULL OR h.notify_turn IS NOT NULL)
      AND NOT EXISTS (SELECT 1 FROM coding_reservations g WHERE g.holder=h.thread_id)
      AND CASE WHEN ? THEN h.source_path IS NOT NULL
            AND (h.checked_stamp IS NULL OR h.checked_stamp IS NOT h.fingerprint)
          ELSE t.updated_at>unixepoch()-#{@asked_s} END
  """

  @doc "Runs `op` at `now`, the store's clock; a notify reads the session at it."
  @spec execute(term(), tuple(), integer()) :: {:ok, term()} | {:error, term()}
  def execute(conn, {:notify, s, task, turn}, now)
      when is_map(s) and is_map(task) and is_integer(now) do
    DB.in_transaction(conn, fn -> notify(conn, s, task, turn, now) end)
  end

  def execute(conn, {:pending, s}, _now) when is_map(s) do
    sql = @pending <> " ORDER BY t.updated_at DESC,t.task_id LIMIT 50"
    with {:ok, rows} <- DB.query_all(conn, sql, source(s)), do: {:ok, Enum.map(rows, &decode/1)}
  end

  def execute(conn, {:observed, s, row, outcome}, _now)
      when outcome in [nil, "completed", "interrupted", "failed"] do
    DB.in_transaction(conn, fn -> checked(conn, s, row, outcome) end)
  end

  defp source(s) do
    in_files = if Harnesses.can?(s.vendor, :files), do: 1, else: 0
    [s.home, s.owner, s.vendor, s.generation, in_files]
  end

  defp notify(conn, s, task, turn, now) do
    sql = "UPDATE coding_threads SET notify_turn=?,checked_stamp=NULL WHERE thread_id=?"

    with {:ok, ^task} <- Pages.details(conn, s, task.task_id, now),
         false <- task.holder == "managed",
         :ok <- DB.execute(conn, sql, [turn, task.thread_id]),
         {:ok, rev} <- advance(conn, task.task_id, "revision=revision+1") do
      {:ok, %{task_id: task.task_id, revision: rev, armed: is_binary(turn)}}
    else
      {:ok, current} -> {:error, {:stale_revision, current.revision}}
      true -> {:error, :turn_active}
      {:error, reason} -> {:error, reason}
    end
  end

  defp decode(values) do
    keys =
      ~w(task_id revision home owner cwd agent native_id source_path thread_id fingerprint notify_turn turn_id native_turn)a

    Map.new(Enum.zip(keys, values))
  end

  # Re-read the whole binding in the write transaction, including the
  # profile, task revision and file stamp seen before reading the log.
  defp checked(conn, s, row, outcome) do
    sql = @pending <> " AND h.thread_id=? AND v.turn_id IS ?"

    case DB.query_all(conn, sql, source(s) ++ [row.thread_id, row.turn_id]) do
      {:ok, [values]} -> if decode(values) == row, do: record(conn, row, outcome), else: {:ok, 0}
      {:ok, []} -> {:ok, 0}
      {:error, reason} -> {:error, reason}
    end
  end

  defp record(conn, r, nil) do
    with :ok <-
           DB.execute(
             conn,
             "UPDATE coding_threads SET checked_stamp=fingerprint WHERE thread_id=?",
             [r.thread_id]
           ),
         do: {:ok, 0}
  end

  defp record(conn, r, outcome) do
    sql = """
    UPDATE coding_threads SET checked_stamp=NULL,notify_turn=CASE WHEN ? THEN NULL ELSE notify_turn END,
      holder=CASE WHEN holder='external' THEN holder ELSE 'idle' END WHERE thread_id=?
    """

    with {:ok, turn} <- settle(conn, r, outcome),
         :ok <- DB.execute(conn, sql, [if(r.turn_id, do: 0, else: 1), r.thread_id]),
         {:ok, at} <- ended(conn, turn),
         {:ok, rev} <- advance(conn, r.task_id, "revision=revision+1,updated_at=unixepoch()"),
         :ok <- Recaps.learned(conn, r.task_id, outcome),
         {:ok, _} <-
           Journal.append(conn, %{
             kind: "result",
             home: r.home,
             owner: r.owner,
             task_id: r.task_id,
             turn_id: turn,
             revision: rev,
             subject: "result",
             outcome: outcome,
             agent: r.agent,
             at: at
           }),
         do: {:ok, 1}
  end

  defp settle(conn, %{turn_id: nil} = r, status) do
    sql = """
    UPDATE coding_turns SET status=?,outcome=?,ended_at=unixepoch(),last_activity=unixepoch()
    WHERE task_id=? AND thread_id=? AND native_turn=? AND intent='external' AND status='observed'
    RETURNING turn_id
    """

    with :ok <- Segments.observe(conn, r.task_id, r.thread_id, %{native_turn: r.notify_turn}),
         {:ok, [[turn]]} <-
           DB.query_all(conn, sql, [status, status, r.task_id, r.thread_id, r.notify_turn]) do
      {:ok, turn}
    else
      {:ok, _} -> {:error, :unverified_turn}
      {:error, reason} -> {:error, reason}
    end
  end

  # The agent's record says how the turn ended. What it recorded as
  # interrupted has no reason of its own there, so a loss of the worker, which
  # interrupted it, stays the reason. Any other reason was a doubt about the
  # end, which the record settles.
  defp settle(conn, r, status) do
    sql = """
    UPDATE coding_turns SET status=?1,outcome=?1,vendor_message=NULL,last_activity=unixepoch(),
      failure=CASE WHEN ?1='interrupted' AND failure IN ('worker_lost','transport_timeout') THEN failure END
    WHERE turn_id=?2 AND native_turn=?3 AND status='unknown'
    """

    with :ok <- DB.execute(conn, sql, [status, r.turn_id, r.native_turn]),
         do: {:ok, r.turn_id}
  end

  # A result settled again keeps the time its turn ended.
  defp ended(conn, turn) do
    with {:ok, [[at]]} <-
           DB.query_all(conn, "SELECT ended_at FROM coding_turns WHERE turn_id=?", [turn]),
         do: {:ok, at}
  end

  # A result ends work, which gives the row its time. A watch moves none: the
  # session keeps its place in the list.
  defp advance(conn, id, sets) do
    sql = "UPDATE coding_tasks SET #{sets} WHERE task_id=? RETURNING revision"

    case DB.query_all(conn, sql, [id]) do
      {:ok, [[rev]]} -> {:ok, rev}
      {:ok, []} -> {:error, :task_unavailable}
      {:error, reason} -> {:error, reason}
    end
  end
end
