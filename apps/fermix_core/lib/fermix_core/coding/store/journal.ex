defmodule FermixCore.Coding.Store.Journal do
  @moduledoc """
  Transactional change log for the execution computer. The primary commits
  each contiguous change before acknowledging it. Only the receipt and
  outcome cross this path. A dropped acknowledgement cannot relaunch a CLI.
  """
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.LoginStatus
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.Repo
  alias FermixCore.StoreSql, as: DB

  @page 100
  @spec append(term(), map()) :: {:ok, map()} | {:error, term()}
  def append(conn, %{home: home, kind: kind} = change)
      when is_binary(home) and kind in ~w(result request resolved forgotten login login_cleared) do
    sql = """
    INSERT INTO coding_offsets(home,last_seq) VALUES(?,1)
    ON CONFLICT(home) DO UPDATE SET last_seq=last_seq+1 RETURNING last_seq
    """

    with {:ok, [[seq]]} <- DB.query_all(conn, sql, [home]) do
      event = Map.merge(change, %{event_id: Protocol.digest(change), seq: seq})
      save(conn, event)
    end
  end

  @spec outcome(term(), map(), map()) :: {:ok, map()} | {:error, term()}
  def outcome(conn, change, receipt) when is_map(change) and is_map(receipt) do
    with {:ok, event} <- append(conn, change),
         :ok <- login(conn, change, receipt),
         do: {:ok, event}
  end

  defp login(conn, e, %{failure: reason, thread_id: thread})
       when reason in ["signed_out", "authentication_required"] do
    sql = "SELECT vendor,account_id FROM coding_threads WHERE thread_id=? AND task_id=?"

    with {:ok, [[vendor, account]]} when vendor in ~w(codex claude) <-
           DB.query_all(conn, sql, [thread, e.task_id]) do
      source = %{home: e.home, owner: e.owner, vendor: vendor, account_id: account}
      LoginStatus.issue(conn, source, e.task_id, e.turn_id)
    else
      {:ok, _} -> {:error, :invalid_thread}
      {:error, reason} -> {:error, reason}
    end
  end

  defp login(_, _, _), do: :ok

  defp save(conn, event) do
    sql = """
    INSERT INTO coding_changes(home,seq,event_id,owner,kind,task_id,turn_id,subject,revision,outcome,created_at)
    VALUES (?,?,?,?,?,?,?,?,?,?,unixepoch())
    """

    params = [
      event.home,
      event.seq,
      event.event_id,
      event.owner,
      event.kind,
      event.task_id,
      event.turn_id,
      event.subject,
      event.revision,
      event.outcome
    ]

    with :ok <- DB.execute(conn, sql, params), do: {:ok, event}
  end

  @spec execute(term(), tuple()) :: {:ok, term()} | {:error, term()}
  def execute(conn, {:pending, home}) when is_binary(home) do
    sql = """
    SELECT seq,event_id,owner,kind,task_id,turn_id,subject,revision,outcome
    FROM coding_changes WHERE home=? ORDER BY seq LIMIT ?
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [home, @page]) do
      changes =
        for [seq, id, owner, kind, task, turn, subject, rev, outcome] <- rows do
          %{
            home: home,
            seq: seq,
            event_id: id,
            owner: owner,
            kind: kind,
            task_id: task,
            turn_id: turn,
            subject: subject,
            revision: rev,
            outcome: outcome
          }
        end

      {:ok, changes}
    end
  end

  def execute(conn, {:ack, %{home: home, seq: seq, event_id: id}})
      when is_binary(home) and is_integer(seq) and seq > 0 and is_binary(id) do
    DB.in_transaction(conn, fn -> acknowledge(conn, home, seq, id) end)
  end

  def execute(conn, {:through, home, seq, event_id})
      when is_binary(home) and is_integer(seq) and seq > 0 and is_binary(event_id) do
    DB.in_transaction(conn, fn -> through(conn, home, seq, event_id) end)
  end

  def execute(_conn, _op), do: {:error, :invalid_change}

  # The primary advances only across a contiguous committed page. Its last
  # event id proves that it received this exact page on this link.
  defp through(conn, home, seq, id) do
    sql = """
    SELECT ack,(SELECT event_id FROM coding_changes WHERE home=?1 AND seq=?2),
      (SELECT COUNT(*) FROM coding_changes WHERE home=?1 AND seq>o.ack AND seq<=?2)
    FROM coding_offsets o WHERE home=?1
    """

    case DB.query_all(conn, sql, [home, seq]) do
      {:ok, [[ack, _, _]]} when ack >= seq ->
        {:ok, :acknowledged}

      {:ok, [[ack, ^id, n]]} when seq - ack == n and n <= @page ->
        with :ok <- DB.execute(conn, "UPDATE coding_offsets SET ack=? WHERE home=?", [seq, home]),
             :ok <-
               DB.execute(conn, "DELETE FROM coding_changes WHERE home=? AND seq<=?", [home, seq]),
             do: {:ok, :acknowledged}

      {:ok, _} ->
        {:error, :unconfirmed_change}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp acknowledge(conn, home, seq, id) do
    sql = """
    UPDATE coding_offsets SET ack=? WHERE home=? AND ack=? AND EXISTS (
      SELECT 1 FROM coding_changes WHERE home=? AND seq=? AND event_id=?)
    """

    case DB.execute_changes(conn, sql, [seq, home, seq - 1, home, seq, id]) do
      {:ok, 1} ->
        with :ok <-
               DB.execute(conn, "DELETE FROM coding_changes WHERE home=? AND seq=?", [home, seq]),
             do: {:ok, :acknowledged}

      {:ok, 0} ->
        {:error, :unconfirmed_change}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Drain at most one page. Schedule another page when there is more work."
  @spec flush(map(), keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def flush(%{store: store, home: home, executor_id: id}, opts \\ []) when is_list(opts) do
    with {:ok, pending} <- MachineStore.operation({:journal, {:pending, home}}, server: store) do
      Enum.reduce_while(pending, {:ok, 0}, fn event, {:ok, n} ->
        deliver(store, id, event, n, opts)
      end)
    end
  end

  defp deliver(store, id, event, n, opts) do
    with {:ok, status} when status in [:accepted, :duplicate] <-
           Repo.coding({:change, id, event}, opts),
         {:ok, :acknowledged} <- MachineStore.operation({:journal, {:ack, event}}, server: store) do
      {:cont, {:ok, n + 1}}
    else
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end
end
