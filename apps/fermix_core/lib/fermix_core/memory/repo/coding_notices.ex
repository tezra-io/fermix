defmodule FermixCore.Memory.Repo.CodingNotices do
  @moduledoc """
  Primary-only projection of numbered execution changes. A notice and its
  executor cursor become visible together. Only after commit can the sender
  discard the change. Replay is independent of any app's push registration.
  """
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Telemetry
  alias FermixCore.Memory.Repo.CodingDelivery
  alias FermixCore.StoreSql, as: DB

  @spec accept(term(), String.t(), map()) :: {:ok, :accepted | :duplicate} | {:error, term()}
  def accept(conn, executor, %{seq: seq, home: home} = event)
      when is_binary(executor) and is_binary(home) and is_integer(seq) and seq > 0 do
    result = DB.in_transaction(conn, fn -> ingest(conn, executor, event) end)

    if result == {:ok, :accepted} and event.kind != "forgotten" do
      receipt = %{
        executor_id: executor,
        notice_id: notice_id(executor, event),
        revision: event.revision
      }

      :ok =
        Telemetry.notice(
          receipt,
          if(event.kind in ["resolved", "login_cleared"], do: :withdrawn, else: :committed)
        )
    end

    result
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

  defp apply_change(conn, id, %{kind: "login_cleared", subject: subject} = e)
       when subject in ~w(login.codex login.claude) do
    sql = """
    UPDATE coding_notices SET withdrawn=1,updated_at=unixepoch()
    WHERE home=? AND owner=? AND executor_id=? AND task_id=? AND turn_id=?
      AND subject=? AND kind='login' AND withdrawn=0
    """

    DB.execute(conn, sql, [e.home, e.owner, id, e.task_id, e.turn_id, e.subject])
  end

  defp apply_change(conn, id, %{kind: "login", subject: subject} = e)
       when subject in ~w(login.codex login.claude) do
    scope = %{home: e.home, owner: e.owner, executor_id: id}

    with {:ok, :withdrawn} <- CodingDelivery.execute(conn, {:withdraw, scope, subject}),
         do: insert(conn, id, e, "login")
  end

  defp apply_change(conn, id, %{kind: "forgotten"} = e) do
    sql = """
    UPDATE coding_notices SET withdrawn=1,task_id=notice_id,turn_id=notice_id,subject='forgotten',
      updated_at=unixepoch() WHERE home=? AND owner=? AND executor_id=? AND task_id=?
    """

    DB.execute(conn, sql, [e.home, e.owner, id, e.task_id])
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

  defp notice_id(id, e), do: Protocol.digest(%{identity: identity(id, e)})
  defp identity(id, e), do: [e.owner, e.home, id, e.task_id, e.turn_id, e.subject]

  defp insert(conn, id, e, outcome) do
    sql = """
    INSERT INTO coding_notices(notice_id,owner,home,executor_id,task_id,turn_id,subject,
      kind,revision,updated_at) VALUES(?,?,?,?,?,?,?,?,?,unixepoch())
    ON CONFLICT(owner,home,executor_id,task_id,turn_id,subject) DO UPDATE SET
      kind=excluded.kind,revision=excluded.revision,updated_at=unixepoch()
    WHERE coding_notices.kind='unknown' AND excluded.revision>coding_notices.revision
      AND coding_notices.withdrawn=0
    RETURNING notice_id
    """

    identity = identity(id, e)
    notice = notice_id(id, e)

    case DB.query_all(conn, sql, [notice | identity] ++ [outcome, e.revision]) do
      {:ok, [[current]]} -> CodingDelivery.enqueue(conn, current)
      {:ok, []} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @spec read(term(), map(), String.t(), pos_integer()) :: {:ok, map()} | {:error, term()}
  def read(conn, s, id, revision) when is_binary(id) and is_integer(revision) do
    sql = """
    UPDATE coding_notices SET read_revision=revision
      WHERE home=? AND owner=? AND executor_id=? AND notice_id=? AND revision=? AND withdrawn=0
    """

    case DB.execute_changes(conn, sql, scope(s) ++ [id, revision]) do
      {:ok, 1} -> {:ok, %{notice_id: id, read_revision: revision}}
      {:ok, 0} -> stale(conn, s, id)
      {:error, reason} -> {:error, reason}
    end
  end

  @spec stale(term(), map(), String.t()) :: {:error, term()}
  def stale(conn, s, id) when is_binary(id) do
    case fetch(conn, s, id) do
      {:ok, %{revision: rev, withdrawn: false}} -> {:error, {:stale_revision, rev}}
      {:ok, _} -> {:error, :stale_notice}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec head(term(), map()) :: {:ok, non_neg_integer()} | {:error, term()}
  def head(conn, s) when is_map(s) do
    sql = """
    SELECT COALESCE(MAX(h.seq),0) FROM coding_notice_heads h JOIN coding_notices n USING(notice_id)
    WHERE n.home=? AND n.owner=? AND n.executor_id=?
    """

    with {:ok, [[seq]]} <- DB.query_all(conn, sql, scope(s)), do: {:ok, seq}
  end

  @spec events(term(), map(), map()) :: {:ok, map()} | {:error, term()}
  def events(conn, s, req) when is_map(s) and is_map(req) do
    after_seq = Map.get(req, "after_seq", 0)
    limit = Map.get(req, "limit", 50)

    with {:ok, latest} <- head(conn, s),
         high = Map.get(req, "through_seq", latest),
         true <- after_seq <= high and high <= latest and limit in 1..50,
         clause = " AND h.seq>? AND h.seq<=? ORDER BY h.seq LIMIT ?",
         {:ok, rows} <- query(conn, s, clause, [after_seq, high, limit + 1]) do
      page = Enum.take(rows, limit)
      more = length(rows) > limit
      cursor = if more, do: List.last(page).cursor, else: high

      {:ok,
       %{changes: page, cursor: cursor, through_seq: high, more: more, notice_cursor: latest}}
    else
      false -> {:error, :invalid_cursor}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec fetch(term(), map(), String.t()) :: {:ok, map()} | {:error, term()}
  def fetch(conn, s, id) when is_binary(id) do
    case query(conn, s, " AND n.notice_id=?", [id]) do
      {:ok, [notice]} -> {:ok, notice}
      {:ok, []} -> {:error, :notice_unavailable}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec page(
          term(),
          String.t(),
          String.t(),
          non_neg_integer(),
          String.t() | nil,
          pos_integer(),
          String.t() | nil
        ) :: {:ok, list()} | {:error, term()}
  def page(conn, home, owner, cursor, executor \\ nil, limit \\ 100, device \\ nil)
      when is_binary(home) and is_binary(owner) and is_integer(cursor) and cursor >= 0 and
             limit in 1..100 do
    s = %{home: home, owner: owner, executor_id: executor, device: device}
    query(conn, s, " AND h.seq>? AND n.withdrawn=0 ORDER BY h.seq LIMIT ?", [cursor, limit])
  end

  defp scope(s), do: [s.home, s.owner, s.executor_id]

  defp query(conn, s, clause, params) do
    sql = """
    SELECT h.seq,n.notice_id,n.executor_id,n.task_id,n.turn_id,n.subject,n.kind,n.revision,
      n.read_revision,n.withdrawn,d.error,d.accepted_at,d.presented_at,
      (SELECT COUNT(*) FROM coding_notices u WHERE u.home=n.home AND u.owner=n.owner
        AND u.executor_id=n.executor_id AND u.task_id=n.task_id
        AND u.withdrawn=0 AND u.read_revision<u.revision)
    FROM coding_notices n JOIN coding_notice_heads h USING(notice_id)
    LEFT JOIN coding_notice_delivery d ON d.notice_id=n.notice_id AND d.revision=n.revision AND d.device=?1
    WHERE n.home=?2 AND n.owner=?3 AND (?4 IS NULL OR n.executor_id=?4)
    """

    with {:ok, rows} <- DB.query_all(conn, sql <> clause, [s.device | scope(s)] ++ params),
         do: {:ok, Enum.map(rows, &notice/1)}
  end

  defp notice([
         seq,
         id,
         host,
         task,
         turn,
         subject,
         kind,
         rev,
         read,
         withdrawn,
         err,
         accepted,
         presented,
         unread
       ]) do
    %{
      cursor: seq,
      notice_id: id,
      executor_id: host,
      task_id: task,
      turn_id: turn,
      subject: subject,
      kind: Protocol.outcome(kind),
      revision: rev,
      read_revision: read,
      withdrawn: withdrawn == 1,
      alert: err,
      accepted: accepted != nil,
      presented: presented != nil,
      unread_count: unread
    }
  end
end
