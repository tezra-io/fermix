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

  defp apply_change(_conn, _id, _event), do: {:error, :invalid_change}

  @spec page(term(), String.t(), String.t(), non_neg_integer()) ::
          {:ok, [map()]} | {:error, term()}
  def page(conn, home, owner, cursor)
      when is_binary(home) and is_binary(owner) and is_integer(cursor) and cursor >= 0 do
    sql = """
    SELECT cursor,notice_id,executor_id,task_id,turn_id,kind,revision,read_revision
    FROM coding_notices WHERE home=? AND owner=? AND cursor>? AND withdrawn=0
    ORDER BY cursor LIMIT 100
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [home, owner, cursor]) do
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
