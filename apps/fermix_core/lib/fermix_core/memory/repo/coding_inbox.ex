defmodule FermixCore.Memory.Repo.CodingInbox do
  @moduledoc """
  "Since you left" on the home: one entry for each session of one computer
  that holds something the owner has not seen. Every read starts from the
  unseen notices, which have an index of their own, so its cost follows what
  is unseen and never how much was read before. `INDEXED BY` holds that: a
  statement its index cannot serve fails instead of scanning the history.

  A computer's inbox has a `head`, the number of its last change, which is
  the apps' `notice_cursor`, and a `floor`, the last change whose notice is
  deleted. Both only grow, so an app's place is either whole or answered
  `:reload`.
  """
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Telemetry
  alias FermixCore.StoreSql, as: DB

  # An unseen result leaves this long after the home recorded it.
  @unseen_s 7 * 86_400
  # A notice is deleted this long after it was read or withdrawn: an alert
  # tapped late still finds its session.
  @settled_s 14 * 86_400
  # The most notices one sweep withdraws, and the most it deletes.
  @step 500
  @largest 9_007_199_254_740_991
  @unseen "home=?1 AND owner=?2 AND executor_id=?3 AND withdrawn=0 AND read_revision<revision"

  # A question comes before a sign-in and both before a result, the newest of
  # each first; the notice's own number, which never changes, breaks ties.
  @entries """
  WITH placed AS (
    SELECT cursor,task_id,at,kind IN ('request','login') AS waits,
      ROW_NUMBER() OVER (PARTITION BY task_id
        ORDER BY CASE kind WHEN 'request' THEN 0 WHEN 'login' THEN 1 ELSE 2 END,at DESC,cursor DESC) AS place,
      SUM(kind NOT IN ('request','login')) OVER (PARTITION BY task_id) AS unread
    FROM coding_notices INDEXED BY coding_unseen WHERE #{@unseen}
  ), entries AS (SELECT cursor,task_id,at,waits,unread FROM placed WHERE place=1)
  """

  @shown """
  SELECT n.cursor,n.at,n.task_id,n.executor_id,n.agent,n.kind,n.notice_id,n.revision,n.turn_id,
    n.subject,e.unread,d.presented_at,d.error
  FROM entries e JOIN coding_notices n ON n.cursor=e.cursor
  LEFT JOIN coding_notice_delivery d ON d.notice_id=n.notice_id AND d.revision=n.revision
    AND d.device=?4
  """

  @doc "The entries after `before`, newest first, with the counts of the whole inbox."
  @spec page(term(), map(), String.t() | nil, 1..50) :: {:ok, map()} | {:error, term()}
  def page(conn, s, before, limit) when is_map(s) and limit in 1..50 do
    sql =
      @entries <>
        @shown <>
        "WHERE ?5 IS NULL OR (e.at,e.cursor)<(?5,?6) ORDER BY e.at DESC,e.cursor DESC LIMIT ?7"

    with {:ok, {at, cursor}} <- place(before),
         {:ok, rows} <- DB.query_all(conn, sql, device(s) ++ [at, cursor, limit + 1]),
         {:ok, view} <- counts(conn, s) do
      page = Enum.take(rows, limit)
      next = if length(rows) > limit, do: token(List.last(page))
      {:ok, Map.merge(view, %{entries: Enum.map(page, &entry/1), next_before: next})}
    end
  end

  @doc """
  What changed after the place `from`: the changed sessions' entries, and in
  `removed` each that holds nothing any more. `:reload` when more than
  `limit` sessions changed, or `from` is a place this inbox does not know.
  """
  @spec changes(term(), map(), non_neg_integer(), 1..50) ::
          {:ok, map() | :reload} | {:error, term()}
  def changes(conn, s, from, limit) when is_map(s) and is_integer(from) and limit in 1..50 do
    with {:ok, {head, floor}} <- marks(conn, s),
         true <- from in floor..head//1,
         {:ok, tasks} when length(tasks) <= limit <- changed(conn, s, from, head, limit + 1),
         {:ok, rows} <- entries(conn, s, tasks),
         {:ok, view} <- counts(conn, s) do
      entries = Enum.map(rows, &entry/1)
      removed = tasks -- Enum.map(entries, & &1.task_id)
      {:ok, Map.merge(view, %{from_cursor: from, entries: entries, removed: removed})}
    else
      {:error, reason} -> {:error, reason}
      _unknown_or_too_much -> {:ok, :reload}
    end
  end

  @doc """
  Mark every unseen result up to the place `through` read, one session's when
  `task` names it. A question and a sign-in stay until they are settled, and
  a place this inbox does not hold marks nothing.
  """
  @spec read(term(), map(), non_neg_integer(), String.t() | nil) ::
          {:ok, [map()]} | {:error, term()}
  def read(conn, s, through, task) when is_map(s) and is_integer(through) do
    sql = """
    UPDATE coding_notices INDEXED BY coding_unseen SET read_revision=revision,updated_at=unixepoch()
    WHERE #{@unseen} AND (?5 IS NULL OR task_id=?5) AND kind NOT IN ('request','login')
      AND (SELECT seq FROM coding_notice_heads h WHERE h.notice_id=coding_notices.notice_id)<=?4
    RETURNING notice_id,revision
    """

    with {:ok, {head, _floor}} when through <= head <- marks(conn, s),
         {:ok, rows} <- DB.query_all(conn, sql, scope(s) ++ [through, task]) do
      {:ok,
       for([id, rev] <- rows, do: %{notice_id: id, revision: rev, executor_id: s.executor_id})}
    else
      {:ok, {_head, _floor}} -> {:error, :invalid_cursor}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "The number of the inbox's last change; 0 before the first."
  @spec head(term(), map()) :: {:ok, non_neg_integer()} | {:error, term()}
  def head(conn, s) when is_map(s) do
    with {:ok, {head, _floor}} <- marks(conn, s), do: {:ok, head}
  end

  @doc """
  One bounded step of what age settles at `now`, in Unix seconds: unseen
  results are withdrawn, and notices already read or withdrawn are deleted
  with their deliveries. A question or a sign-in that still waits stays. It
  answers each inbox that changed.
  """
  @spec sweep(term(), integer()) :: {:ok, [map()]} | {:error, term()}
  def sweep(conn, now) when is_integer(now) do
    with {:ok, aged} <- DB.in_transaction(conn, fn -> settle(conn, now) end) do
      Enum.each(aged, fn n -> :ok = Telemetry.notice(n, :expired) end)
      {:ok, aged |> Enum.map(&Map.take(&1, [:home, :owner, :executor_id])) |> Enum.uniq()}
    end
  end

  defp settle(conn, now) do
    with {:ok, aged} <- withdraw_unseen(conn, now),
         :ok <- delete_settled(conn, now),
         do: {:ok, aged}
  end

  defp withdraw_unseen(conn, now) do
    old = """
    SELECT cursor,home,owner,executor_id,notice_id,revision
    FROM coding_notices INDEXED BY coding_unseen
    WHERE withdrawn=0 AND read_revision<revision AND kind NOT IN ('request','login')
      AND updated_at<=?1
    ORDER BY updated_at LIMIT #{@step}
    """

    withdraw = """
    UPDATE coding_notices SET withdrawn=1,updated_at=?2
    WHERE cursor IN (SELECT value FROM json_each(?1))
    """

    with {:ok, rows} <- DB.query_all(conn, old, [now - @unseen_s]),
         :ok <- DB.execute(conn, withdraw, [rows |> Enum.map(&hd/1) |> Jason.encode!(), now]),
         do: {:ok, Enum.map(rows, &aged/1)}
  end

  defp delete_settled(conn, now) do
    delete = """
    DELETE FROM coding_notices WHERE cursor IN (
      SELECT cursor FROM coding_notices INDEXED BY coding_notices_by_age
      WHERE updated_at<=?1 AND NOT (withdrawn=0 AND read_revision<revision)
      ORDER BY updated_at LIMIT #{@step})
    """

    DB.execute(conn, delete, [now - @settled_s])
  end

  defp aged([_cursor, home, owner, host, id, rev]),
    do: %{home: home, owner: owner, executor_id: host, notice_id: id, revision: rev}

  defp marks(conn, s) do
    sql = "SELECT head,floor FROM coding_inbox WHERE home=? AND owner=? AND executor_id=?"

    case DB.query_all(conn, sql, scope(s)) do
      {:ok, [[head, floor]]} -> {:ok, {head, floor}}
      {:ok, []} -> {:ok, {0, 0}}
      {:error, reason} -> {:error, reason}
    end
  end

  # CROSS JOIN keeps the walk on the changes after the place, in order, and
  # `head` keeps it off what only other computers changed since.
  defp changed(conn, s, from, head, limit) do
    sql = """
    SELECT DISTINCT n.task_id FROM coding_notice_heads h
    CROSS JOIN coding_notices n ON n.notice_id=h.notice_id
    WHERE h.seq>?4 AND h.seq<=?5 AND n.home=?1 AND n.owner=?2 AND n.executor_id=?3 LIMIT ?6
    """

    with {:ok, rows} <- DB.query_all(conn, sql, scope(s) ++ [from, head, limit]),
         do: {:ok, List.flatten(rows)}
  end

  defp entries(_conn, _s, []), do: {:ok, []}

  defp entries(conn, s, tasks) do
    sql =
      @entries <>
        @shown <>
        "WHERE e.task_id IN (SELECT value FROM json_each(?5)) ORDER BY e.at DESC,e.cursor DESC"

    DB.query_all(conn, sql, device(s) ++ [Jason.encode!(tasks)])
  end

  defp counts(conn, s) do
    sql = @entries <> "SELECT COUNT(*),COALESCE(SUM(waits),0) FROM entries"

    with {:ok, [[sessions, waiting]]} <- DB.query_all(conn, sql, scope(s)),
         {:ok, head} <- head(conn, s),
         do: {:ok, %{sessions: sessions, waiting: waiting, notice_cursor: head}}
  end

  defp entry([_, at, task, host, agent, kind, id, rev, turn, subject, unread, presented, alert]) do
    waits = kind in ~w(request login)

    %{
      task_id: task,
      executor_id: host,
      agent: agent,
      kind: if(waits, do: kind, else: "result"),
      status: if(waits, do: "needs_input", else: Protocol.outcome(kind)),
      at: at,
      unread: unread,
      notice_id: id,
      revision: rev,
      turn_id: turn,
      subject: subject,
      presented: presented != nil,
      alert: alert
    }
  end

  # A place in the order: the time and number of the last entry of a page.
  defp token([cursor, at | _]), do: Base.url_encode64("#{at}.#{cursor}", padding: false)

  defp place(nil), do: {:ok, {nil, nil}}

  defp place(token) do
    with {:ok, text} <- Base.url_decode64(token, padding: false),
         [at, cursor] <- String.split(text, "."),
         {at, ""} when at in 0..@largest <- Integer.parse(at),
         {cursor, ""} when cursor in 0..@largest <- Integer.parse(cursor) do
      {:ok, {at, cursor}}
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  defp scope(s), do: [s.home, s.owner, s.executor_id]
  defp device(s), do: scope(s) ++ [s.device]
end
