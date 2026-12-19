defmodule FermixCore.Coding.Store.LoginStatus do
  @moduledoc """
  One accepted native account per owner and provider on this executor.
  The grant survives a temporary sign-out. A different account requires a
  fresh explicit choice. The clock can compare a known issuer deadline,
  never infer one or run a credential probe.
  """
  alias FermixCore.Coding.Executor.Native
  alias FermixCore.Coding.Store.Journal
  alias FermixCore.StoreSql, as: DB

  @window 7 * 86_400
  @key "home=? AND owner=? AND vendor=?"

  @doc "Part of the source activation transaction, before starting a watcher."
  @spec accept(term(), map()) :: :ok | {:error, term()}
  def accept(conn, %{account_id: id} = s) when is_binary(id) do
    with {:ok, row} <- current(conn, s),
         {:ok, revision} <- consent(conn, s, row, s[:rebind]),
         :ok <- record(conn, s, row, revision) do
      alert_if_due(conn, s, s[:expires_at], s[:checked_at])
    end
  end

  defp consent(_, _, nil, nil), do: {:ok, 1}
  defp consent(_, _, nil, _), do: {:error, :account_changed}

  defp consent(_, s, %{account_id: id, revision: rev}, nil) when id == s.account_id,
    do: {:ok, rev}

  defp consent(_, _, row, nil), do: {:error, {:account_changed, row.revision}}

  defp consent(_, _, row, rev) when rev != row.revision,
    do: {:error, {:stale_revision, row.revision}}

  defp consent(_, s, row, _) when s.account_id == row.account_id, do: {:error, :account_changed}

  defp consent(conn, s, row, rev) do
    sql = """
    SELECT 1 FROM coding_turns t JOIN coding_threads h USING(thread_id)
    WHERE t.ended_at IS NULL AND h.vendor=? AND h.account_id=? LIMIT 1
    """

    case DB.query_all(conn, sql, [s.vendor, row.account_id]) do
      {:ok, []} -> {:ok, rev + 1}
      {:ok, [_]} -> {:error, :turn_active}
      {:error, why} -> {:error, why}
    end
  end

  defp current(conn, s) do
    sql =
      "SELECT account_id,revision,expires_at,alert_task,alert_turn FROM coding_login_status WHERE #{@key}"

    case DB.query_all(conn, sql, key(s)) do
      {:ok, []} ->
        {:ok, nil}

      {:ok, [[id, rev, deadline, task, turn]]} ->
        {:ok, %{account_id: id, revision: rev, expires_at: deadline, task: task, turn: turn}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp record(conn, s, row, rev) do
    keep =
      row && row.account_id == s.account_id && row.turn && row.expires_at == s[:expires_at] &&
        due?(s[:expires_at], s[:checked_at])

    if keep do
      :ok
    else
      replace(conn, s, row, rev)
    end
  end

  defp replace(conn, s, row, rev) do
    sql = """
    INSERT INTO coding_login_status(home,owner,vendor,account_id,revision,expires_at) VALUES(?,?,?,?,?,?)
    ON CONFLICT(home,owner,vendor) DO UPDATE SET account_id=excluded.account_id,
      revision=excluded.revision,expires_at=excluded.expires_at,alert_task=NULL,alert_turn=NULL
    """

    with :ok <- clear(conn, s, row),
         do: DB.execute(conn, sql, key(s) ++ [s.account_id, rev, s[:expires_at]])
  end

  defp clear(conn, s, %{task: task, turn: turn}) when is_binary(turn),
    do: append(conn, s, task, turn, "login_cleared")

  defp clear(_, _, _), do: :ok

  defp alert_if_due(conn, s, expiry, checked) do
    if due?(expiry, checked), do: warning(conn, s), else: :ok
  end

  defp due?(at, now), do: is_integer(at) and is_integer(now) and at <= now + @window

  @spec due(term(), map(), integer()) :: {:ok, :changed | :quiet} | {:error, term()}
  def due(conn, s, now) when is_map(s) and is_integer(now) do
    with {:ok, %{turn: nil, account_id: id} = row} when id == s.account_id <- current(conn, s),
         true <- due?(row.expires_at, now) do
      DB.in_transaction(conn, fn -> notify_due(conn, s) end)
    else
      {:error, why} -> {:error, why}
      _ -> {:ok, :quiet}
    end
  end

  defp notify_due(conn, s) do
    with :ok <- warning(conn, s), do: {:ok, :changed}
  end

  defp warning(conn, s), do: issue(conn, s, "login." <> s.vendor, Native.id())

  @doc "A run failure and its alert are committed together."
  @spec issue(term(), map(), String.t(), String.t()) :: :ok | {:error, term()}
  def issue(conn, s, task, turn) when is_map(s) and is_binary(task) and is_binary(turn) do
    sql = """
    UPDATE coding_login_status SET alert_task=?,alert_turn=?
    WHERE #{@key} AND account_id=? AND alert_turn IS NULL
    """

    case DB.execute_changes(conn, sql, [task, turn] ++ key(s) ++ [s.account_id]) do
      {:ok, 1} -> append(conn, s, task, turn, "login")
      {:ok, 0} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @spec problem(term(), map(), atom() | nil) :: :ok | {:error, term()}
  def problem(conn, s, reason) when reason in [:signed_out, :expired], do: warning(conn, s)
  def problem(_, _, _), do: :ok

  @spec active(term(), map(), String.t(), String.t(), String.t()) ::
          {:ok, boolean()} | {:error, term()}
  def active(conn, s, vendor, task, turn)
      when is_map(s) and is_binary(vendor) and is_binary(task) and is_binary(turn) do
    case current(conn, Map.put(s, :vendor, vendor)) do
      {:ok, %{task: ^task, turn: ^turn}} -> {:ok, true}
      {:ok, _} -> {:ok, false}
      {:error, reason} -> {:error, reason}
    end
  end

  defp append(conn, s, task, turn, kind) do
    change = %{
      home: s.home,
      owner: s.owner,
      subject: "login." <> s.vendor,
      task_id: task,
      turn_id: turn,
      kind: kind,
      outcome: nil,
      revision: 1
    }

    with {:ok, _} <- Journal.append(conn, change), do: :ok
  end

  defp key(s), do: [s.home, s.owner, s.vendor]
end
