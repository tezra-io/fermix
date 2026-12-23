defmodule FermixCore.Memory.Repo.CodingDelivery do
  @moduledoc """
  Per-device Code delivery on the primary. The owner read revision, app
  presentation and transport acceptance are independent. A lease bounds
  a delivery attempt only. It never changes provider execution.
  """
  alias FermixCore.Coding.Protocol
  alias FermixCore.Memory.Repo.CodingNotices
  alias FermixCore.StoreSql, as: DB

  @lease_ms 45_000
  @present_ms 5_000
  @attempts 3
  @deferrals 3
  @claim """
  SELECT n.home,n.owner,n.executor_id,n.task_id,n.turn_id,n.kind,n.subject,n.notice_id,
    n.revision,d.device,d.generation,d.pairing,d.attempts,d.live_at,a.client,a.epoch,a.binding_revision,d.deferrals
  FROM coding_notice_delivery d JOIN coding_notices n ON n.notice_id=d.notice_id AND n.revision=d.revision
  JOIN coding_devices a ON a.device=d.device AND a.owner=n.owner AND a.home=n.home
    AND a.executor_id=n.executor_id AND a.pairing=d.pairing AND a.generation=d.generation
  WHERE d.next_attempt<=?1 AND (d.lease_until IS NULL OR d.lease_until<=?1) AND d.attempts<?2
    AND n.withdrawn=0 AND n.read_revision<n.revision AND d.presented_at IS NULL AND d.accepted_at IS NULL
  ORDER BY d.next_attempt,d.rowid LIMIT ?3
  """
  @held """
  notice_id=? AND revision=? AND device=? AND generation=? AND pairing=?
    AND lease=? AND lease_until>? AND attempts=? AND next_attempt IS NOT NULL AND presented_at IS NULL
    AND accepted_at IS NULL
  """

  @doc """
  Queue a notice for every paired device, at once, or a presentation time
  after `held`, when an app had its session open: a read, an answer or a
  withdrawal in that time ends it. The wait is a row, so it outlives the
  engine.
  """
  @spec enqueue(term(), String.t(), integer() | nil) :: :ok | {:error, term()}
  def enqueue(conn, id, held) when is_binary(id) and (is_integer(held) or is_nil(held)) do
    {due, state} = if held, do: {held + @present_ms, "held"}, else: {0, nil}

    sql = """
    INSERT INTO coding_notice_delivery(notice_id,revision,device,pairing,generation,next_attempt,error)
    SELECT n.notice_id,n.revision,d.device,d.pairing,d.generation,?,?
    FROM coding_notices n JOIN coding_devices d USING(home,owner,executor_id)
    WHERE n.notice_id=? AND d.pairing IS NOT NULL AND n.read_revision<n.revision AND n.withdrawn=0
    """

    DB.execute(conn, sql, [due, state, id])
  end

  @spec execute(term(), tuple()) :: {:ok, term()} | {:error, term()}
  def execute(conn, {:withdraw_exact, s, %{notice_id: id, revision: rev}})
      when is_binary(id) and is_integer(rev) do
    sql = """
    UPDATE coding_notices SET withdrawn=1,updated_at=unixepoch()
    WHERE home=? AND owner=? AND executor_id=? AND notice_id=? AND revision=?
      AND kind IN ('login','request') AND withdrawn=0
    """

    with :ok <- DB.execute(conn, sql, [s.home, s.owner, s.executor_id, id, rev]),
         do: {:ok, :withdrawn}
  end

  def execute(conn, {:withdraw, s, subject}) when is_binary(subject) do
    sql = """
    UPDATE coding_notices INDEXED BY coding_unseen SET withdrawn=1,updated_at=unixepoch()
    WHERE home=? AND owner=? AND executor_id=? AND subject=? AND kind IN ('login','request')
      AND withdrawn=0 AND read_revision<revision
    """

    with :ok <- DB.execute(conn, sql, [s.home, s.owner, s.executor_id, subject]),
         do: {:ok, :withdrawn}
  end

  def execute(conn, {:verify, d, now}) when is_map(d) and is_integer(now) do
    case DB.query_all(conn, "SELECT 1 FROM coding_notice_delivery WHERE " <> @held, key(d, now)) do
      {:ok, [[1]]} -> {:ok, :current}
      {:ok, []} -> {:error, :stale_delivery}
      {:error, reason} -> {:error, reason}
    end
  end

  def execute(conn, :next) do
    sql = """
    SELECT MIN(MAX(d.next_attempt,COALESCE(d.lease_until,0))) FROM coding_notice_delivery d
    WHERE d.next_attempt IS NOT NULL AND d.pairing IS NOT NULL
    """

    with {:ok, [[next]]} <- DB.query_all(conn, sql, []), do: {:ok, next}
  end

  def execute(conn, {:claim, now, count}) when is_integer(now) and count in 1..32 do
    DB.in_transaction(conn, fn -> claim(conn, now, count) end)
  end

  def execute(conn, {:attempt, %{client: :phone} = d, now})
      when is_integer(now) and d.attempts < @attempts do
    sql =
      "UPDATE coding_notice_delivery SET attempts=attempts+1,lease_until=?,error='sending' WHERE " <>
        @held

    update(conn, sql, [now + @lease_ms] ++ key(d, now), %{d | attempts: d.attempts + 1})
  end

  def execute(conn, {:finish, d, outcome, now}) when is_map(d) and is_integer(now) do
    {next, live, accepted, reason} = receipt(outcome, d, now)

    sql = """
    UPDATE coding_notice_delivery SET next_attempt=?,live_at=?,accepted_at=?,error=?,
      deferrals=deferrals+?,lease=NULL,lease_until=NULL WHERE #{@held}
    """

    deferred = if outcome == :deferred, do: 1, else: 0
    update(conn, sql, [next, live, accepted, reason, deferred] ++ key(d, now), :recorded)
  end

  def execute(conn, {:presented, s, id, rev, now})
      when is_binary(id) and is_integer(rev) and rev > 0 and is_integer(now) do
    sql = """
    INSERT INTO coding_notice_delivery(notice_id,revision,device,generation,pairing,presented_at)
    SELECT n.notice_id,n.revision,d.device,d.generation,d.pairing,? FROM coding_notices n
    JOIN coding_devices d USING(home,owner,executor_id)
    WHERE n.home=? AND n.owner=? AND n.executor_id=? AND n.notice_id=? AND n.revision=?
      AND d.device=? AND d.generation=? AND d.pairing IS NOT NULL AND n.withdrawn=0
    ON CONFLICT(notice_id,revision,device) DO UPDATE SET next_attempt=NULL,lease=NULL,lease_until=NULL,
      presented_at=COALESCE(presented_at,excluded.presented_at),error=NULL
    WHERE generation=excluded.generation AND pairing=excluded.pairing
    """

    args = [now, s.home, s.owner, s.executor_id, id, rev, s.device, s.generation]

    case DB.execute_changes(conn, sql, args) do
      {:ok, 1} -> {:ok, %{presented: true, notice_id: id, revision: rev}}
      {:ok, 0} -> CodingNotices.stale(conn, s, id)
      {:error, reason} -> {:error, reason}
    end
  end

  def execute(_conn, _), do: {:error, :invalid_delivery}

  defp claim(conn, now, count) do
    expired = """
    UPDATE coding_notice_delivery SET next_attempt=NULL,lease=NULL,lease_until=NULL,error='exhausted'
      WHERE attempts>=? AND lease_until<=? AND next_attempt IS NOT NULL
    """

    with :ok <- DB.execute(conn, expired, [@attempts, now]),
         {:ok, rows} <- DB.query_all(conn, @claim, [now, @attempts, count]) do
      Enum.reduce_while(rows, {:ok, []}, &lease(conn, &1, now, &2))
    end
  end

  defp lease(conn, row, now, {:ok, claimed}) do
    d = decode(row)

    # From here an app that reads the inbox alerts by itself: this delivery
    # may already have looked for its connection.
    sql = """
    UPDATE coding_notice_delivery SET lease=?,lease_until=?,error=NULLIF(error,'held')
    WHERE notice_id=? AND revision=? AND device=?
    """

    args = [d.lease, now + @lease_ms, d.notice_id, d.revision, d.device]

    case update(conn, sql, args, d) do
      {:ok, current} -> {:cont, {:ok, claimed ++ [current]}}
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  defp decode([
         home,
         owner,
         host,
         task,
         turn,
         kind,
         subject,
         id,
         rev,
         device,
         gen,
         pair,
         attempts,
         live,
         client,
         epoch,
         binding,
         deferrals
       ]) do
    %{
      home: home,
      owner: owner,
      executor_id: host,
      task_id: task,
      turn_id: turn,
      kind: kind,
      subject: subject,
      notice_id: id,
      revision: rev,
      device: device,
      generation: gen,
      pairing: pair,
      attempts: attempts,
      deferrals: deferrals,
      live_at: live,
      client: if(client == "phone", do: :phone, else: :desktop),
      epoch: epoch,
      binding_revision: binding,
      lease: Protocol.id()
    }
  end

  defp key(d, now),
    do: [d.notice_id, d.revision, d.device, d.generation, d.pairing, d.lease, now, d.attempts]

  defp update(conn, sql, args, result) do
    case DB.execute_changes(conn, sql, args) do
      {:ok, 1} -> {:ok, result}
      {:ok, _} -> {:error, :stale_delivery}
      {:error, reason} -> {:error, reason}
    end
  end

  defp receipt(:live, %{client: :desktop}, now), do: {nil, now, nil, nil}
  defp receipt(:live, %{client: :phone}, now), do: {now + @present_ms, now, nil, nil}
  defp receipt(:accepted, d, now), do: {nil, d.live_at, now, nil}

  defp receipt({:retry, _}, %{attempts: @attempts} = d, _now),
    do: {nil, d.live_at, nil, "exhausted"}

  defp receipt({:retry, ms}, d, now) when is_integer(ms) and ms >= 0 do
    backoff = if d.attempts <= 1, do: 2_000, else: 10_000
    {now + max(ms, backoff), d.live_at, nil, "retrying"}
  end

  # An unreachable executor cannot be queried indefinitely. These are
  # verification failures, separate from actual transport attempts.
  defp receipt(:deferred, d, _now) when d.deferrals + 1 >= @deferrals,
    do: {nil, d.live_at, nil, "exhausted"}

  defp receipt(:deferred, d, now), do: {now + 30_000, d.live_at, nil, "delayed"}

  defp receipt(reason, d, _)
       when reason in [:disabled, :offline, :revoked, :rejected, :unavailable, :withdrawn],
       do: {nil, d.live_at, nil, Atom.to_string(reason)}
end
