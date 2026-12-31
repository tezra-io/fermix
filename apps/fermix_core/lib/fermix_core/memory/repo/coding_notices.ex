defmodule FermixCore.Memory.Repo.CodingNotices do
  @moduledoc """
  Primary-only projection of numbered execution changes. A notice and its
  executor cursor become visible together. Only after commit can the sender
  discard the change. Replay is independent of any app's push registration.
  What an app reads of them is `Memory.Repo.CodingInbox`.
  """
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Telemetry
  alias FermixCore.Memory.Repo.CodingDelivery
  alias FermixCore.Memory.Repo.CodingRecaps
  alias FermixCore.StoreSql, as: DB

  @doc """
  Commit one change. `held` is the time in milliseconds its alerts start to
  wait at, because an app has the session open, and nil when none has.
  """
  @spec accept(term(), String.t(), map(), integer() | nil) ::
          {:ok, :accepted | :duplicate} | {:error, term()}
  def accept(conn, executor, %{seq: seq, home: home} = event, held)
      when is_binary(executor) and is_binary(home) and is_integer(seq) and seq > 0 and
             (is_integer(held) or is_nil(held)) do
    result = DB.in_transaction(conn, fn -> ingest(conn, executor, event, held) end)

    if result == {:ok, :accepted} and event.kind not in ["forgotten", "recap"] do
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

  defp ingest(conn, executor, event, held) do
    sql = """
    SELECT COALESCE((SELECT last_seq FROM coding_delivery_offsets WHERE home=? AND executor_id=?),0)
    """

    case DB.query_all(conn, sql, [event.home, executor]) do
      {:ok, [[current]]} when event.seq <= current -> {:ok, :duplicate}
      {:ok, [[current]]} when event.seq == current + 1 -> advance(conn, executor, event, held)
      {:ok, [[current]]} -> {:error, {:change_gap, current + 1}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp advance(conn, id, event, held) do
    sql = """
    INSERT INTO coding_delivery_offsets(home,executor_id,last_seq) VALUES(?,?,?)
    ON CONFLICT(home,executor_id) DO UPDATE SET last_seq=excluded.last_seq
    """

    with :ok <- apply_change(conn, id, event, held),
         :ok <- DB.execute(conn, sql, [event.home, id, event.seq]) do
      {:ok, :accepted}
    end
  end

  defp apply_change(conn, id, %{kind: "result", outcome: outcome} = e, held)
       when outcome in ~w(completed interrupted failed unknown) do
    with :ok <- withdraw(conn, id, e, nil), do: insert(conn, id, e, outcome, held)
  end

  defp apply_change(conn, id, %{kind: kind, subject: subject} = e, held)
       when kind in ["login", "login_cleared"] do
    if Protocol.login_subject?(subject),
      do: login(conn, id, e, held),
      else: {:error, :invalid_change}
  end

  # Its notices keep their session until they age out, which is how an app
  # that was away learns that the session holds nothing any more.
  defp apply_change(conn, id, %{kind: "forgotten"} = e, _held) do
    sql = """
    UPDATE coding_notices SET withdrawn=1,updated_at=unixepoch()
    WHERE home=? AND owner=? AND executor_id=? AND task_id=? AND withdrawn=0
    """

    with :ok <- DB.execute(conn, sql, [e.home, e.owner, id, e.task_id]),
         do: CodingRecaps.forget(conn, id, e)
  end

  # No notice: a recap waits until its project is asked for.
  defp apply_change(conn, id, %{kind: "recap"} = e, _held), do: CodingRecaps.accept(conn, id, e)

  defp apply_change(conn, id, %{kind: "request"} = e, held),
    do: insert(conn, id, e, "request", held)

  defp apply_change(conn, id, %{kind: "resolved"} = e, _held),
    do: withdraw(conn, id, e, e.subject)

  defp apply_change(_conn, _id, _event, _held), do: {:error, :invalid_change}

  defp login(conn, id, %{kind: "login_cleared"} = e, _held) do
    sql = """
    UPDATE coding_notices SET withdrawn=1,updated_at=unixepoch()
    WHERE home=? AND owner=? AND executor_id=? AND task_id=? AND turn_id=?
      AND subject=? AND kind='login' AND withdrawn=0
    """

    DB.execute(conn, sql, [e.home, e.owner, id, e.task_id, e.turn_id, e.subject])
  end

  defp login(conn, id, %{kind: "login"} = e, held) do
    scope = %{home: e.home, owner: e.owner, executor_id: id}

    with {:ok, :withdrawn} <- CodingDelivery.execute(conn, {:withdraw, scope, e.subject}),
         do: insert(conn, id, e, "login", held)
  end

  defp withdraw(conn, id, e, subject) do
    sql = """
    UPDATE coding_notices SET withdrawn=1,updated_at=unixepoch() WHERE home=?1 AND owner=?2
      AND executor_id=?3 AND task_id=?4 AND turn_id=?5 AND kind='request' AND withdrawn=0
      AND (?6 IS NULL OR subject=?6)
    """

    DB.execute(conn, sql, [e.home, e.owner, id, e.task_id, e.turn_id, subject])
  end

  defp notice_id(id, e), do: Protocol.digest(%{identity: identity(id, e)})
  defp identity(id, e), do: [e.owner, e.home, id, e.task_id, e.turn_id, e.subject]

  defp insert(conn, id, e, outcome, held) do
    sql = """
    INSERT INTO coding_notices(notice_id,owner,home,executor_id,task_id,turn_id,subject,
      kind,revision,agent,at,updated_at) VALUES(?,?,?,?,?,?,?,?,?,?,MIN(?,unixepoch()),unixepoch())
    ON CONFLICT(owner,home,executor_id,task_id,turn_id,subject) DO UPDATE SET
      kind=excluded.kind,revision=excluded.revision,updated_at=unixepoch()
    WHERE coding_notices.kind='unknown' AND excluded.revision>coding_notices.revision
      AND coding_notices.withdrawn=0
    RETURNING notice_id
    """

    identity = identity(id, e)
    notice = notice_id(id, e)

    case DB.query_all(conn, sql, [notice | identity] ++ [outcome, e.revision, e.agent, e.at]) do
      {:ok, [[current]]} -> CodingDelivery.enqueue(conn, current, held)
      {:ok, []} -> :ok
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

  @spec fetch(term(), map(), String.t()) :: {:ok, map()} | {:error, term()}
  def fetch(conn, s, id) when is_binary(id) do
    case query(conn, s, " AND n.notice_id=?", [id]) do
      {:ok, [notice]} -> {:ok, notice}
      {:ok, []} -> {:error, :notice_unavailable}
      {:error, reason} -> {:error, reason}
    end
  end

  defp scope(s), do: [s.home, s.owner, s.executor_id]

  defp query(conn, s, clause, params) do
    sql = """
    SELECT h.seq,n.notice_id,n.executor_id,n.task_id,n.turn_id,n.subject,n.kind,n.revision,
      n.read_revision,n.withdrawn,d.error,d.accepted_at,d.presented_at,
      (SELECT COUNT(*) FROM coding_notices u INDEXED BY coding_unseen WHERE u.home=n.home AND u.owner=n.owner
        AND u.executor_id=n.executor_id AND u.task_id=n.task_id
        AND u.kind NOT IN ('request','login') AND u.withdrawn=0 AND u.read_revision<u.revision)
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
