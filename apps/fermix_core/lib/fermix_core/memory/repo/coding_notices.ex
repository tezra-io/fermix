defmodule FermixCore.Memory.Repo.CodingNotices do
  @moduledoc """
  Primary-only projection of numbered execution changes. A notice and its
  executor cursor become visible together. Only after commit can the sender
  discard the change. Replay is independent of any app's push registration.
  """
  alias FermixCore.Memory.Repo.KeptSql, as: DB

  @spec accept(term(), String.t(), map()) :: {:ok, :accepted | :duplicate} | {:error, term()}
  def accept(conn, executor, %{seq: seq, home: home} = event)
      when is_binary(executor) and is_binary(home) and is_integer(seq) and seq > 0 do
    DB.in_transaction(conn, fn -> ingest(conn, executor, event) end)
  end

  defp ingest(conn, executor, event) do
    sql = """
    SELECT COALESCE((SELECT last_seq FROM coding_delivery_offsets WHERE home=? AND executor_id=?),0)
    """

    case DB.query_all(conn, sql, [event.home, executor]) do
      {:ok, [[current]]} when event.seq <= current -> {:ok, :duplicate}
      {:ok, [[current]]} when event.seq == current + 1 -> advance(conn, executor, event)
      {:ok, [[current]]} -> {:error, {:change_gap, current + 1}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp advance(conn, id, event) do
    sql = """
    INSERT INTO coding_delivery_offsets(home,executor_id,last_seq) VALUES(?,?,?)
    ON CONFLICT(home,executor_id) DO UPDATE SET last_seq=excluded.last_seq
    """

    with :ok <- apply_change(conn, id, event),
         :ok <- DB.execute(conn, sql, [event.home, id, event.seq]) do
      {:ok, :accepted}
    end
  end

  defp apply_change(conn, id, %{kind: "result", outcome: outcome} = e)
       when outcome in ~w(completed interrupted failed unknown) do
    with :ok <- withdraw(conn, id, e, nil), do: insert(conn, id, e, outcome)
  end

  defp apply_change(conn, id, %{kind: "request"} = e), do: insert(conn, id, e, "request")
  defp apply_change(conn, id, %{kind: "resolved"} = e), do: withdraw(conn, id, e, e.subject)
  defp apply_change(_conn, _id, _event), do: {:error, :invalid_change}

  defp withdraw(conn, id, e, subject) do
    sql = """
    UPDATE coding_notices SET withdrawn=1,updated_at=unixepoch() WHERE home=?1 AND owner=?2
      AND executor_id=?3 AND task_id=?4 AND turn_id=?5 AND kind='request'
      AND (?6 IS NULL OR subject=?6)
    """

    DB.execute(conn, sql, [e.home, e.owner, id, e.task_id, e.turn_id, subject])
  end

  defp insert(conn, id, e, outcome) do
    sql = """
    INSERT INTO coding_notices(notice_id,owner,home,executor_id,task_id,turn_id,subject,
      kind,revision,updated_at) VALUES(?,?,?,?,?,?,?,?,?,unixepoch())
    """

    DB.execute(conn, sql, [
      e.event_id,
      e.owner,
      e.home,
      id,
      e.task_id,
      e.turn_id,
      e.subject,
      outcome,
      e.revision
    ])
  end

  @spec read(term(), map(), String.t(), pos_integer()) :: {:ok, map()} | {:error, term()}
  def read(conn, s, id, revision) when is_binary(id) and is_integer(revision) do
    sql = """
    UPDATE coding_notices SET read_revision=revision
      WHERE home=? AND owner=? AND executor_id=? AND notice_id=? AND revision=? AND withdrawn=0
    """

    case DB.execute_changes(conn, sql, [s.home, s.owner, s.executor_id, id, revision]) do
      {:ok, 1} -> {:ok, %{notice_id: id, read_revision: revision}}
      {:ok, 0} -> {:error, :stale_notice}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec page(term(), String.t(), String.t(), non_neg_integer()) ::
          {:ok, [map()]} | {:error, term()}
  def page(conn, home, owner, cursor)
      when is_binary(home) and is_binary(owner) and is_integer(cursor) and cursor >= 0 do
    page(conn, home, owner, cursor, nil, 100)
  end

  @spec page(term(), String.t(), String.t(), non_neg_integer(), String.t() | nil, pos_integer()) ::
          {:ok, list()} | {:error, term()}
  def page(conn, home, owner, cursor, executor, limit)
      when limit in 1..100 and is_integer(cursor) do
    sql = """
    SELECT cursor,notice_id,executor_id,task_id,turn_id,kind,revision,read_revision
    FROM coding_notices WHERE home=? AND owner=? AND cursor>? AND withdrawn=0
    AND (?4 IS NULL OR executor_id=?4) ORDER BY cursor LIMIT ?5
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [home, owner, cursor, executor, limit]) do
      notices =
        for [seq, id, computer, task, turn, kind, revision, read] <- rows do
          %{
            cursor: seq,
            notice_id: id,
            executor_id: computer,
            task_id: task,
            turn_id: turn,
            kind: kind,
            revision: revision,
            read_revision: read
          }
        end

      {:ok, notices}
    end
  end
end
