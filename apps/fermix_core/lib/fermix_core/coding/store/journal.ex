defmodule FermixCore.Coding.Store.Journal do
  @moduledoc """
  Transactional change log for the execution computer. The primary commits
  each contiguous change before acknowledging it. Only the receipt, the
  outcome and a session's recap cross this path. A dropped acknowledgement cannot relaunch a CLI.
  The home drains it through `Coding.Home.Sync`.
  """
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.LoginStatus
  alias FermixCore.Coding.Store.OneShot
  alias FermixCore.StoreSql, as: DB

  # The most changes of one page, and the most bytes of their recaps but for a
  # single longer one: as JSON within JSON, twice as long, a page stays within
  # what a linked computer may answer (`Protocol.line_bytes/0`).
  @page 100
  @page_bytes 262_144
  @account Protocol.account_failures()
  @keys ~w(home seq event_id owner kind task_id turn_id subject revision outcome agent at recap)a
  @columns Enum.join(@keys, ",")

  @doc """
  Record `change` as the next one its home is told. `agent` and `at` are the
  session's agent and when its turn ended, its question was asked or its
  sign-in was found missing, and nil for a change that only withdraws.
  `recap` is JSON a `recap` change carries (`Store.Recaps`), and no other.
  """
  @spec append(term(), map()) :: {:ok, map()} | {:error, term()}
  def append(conn, %{home: home, kind: kind} = change)
      when is_binary(home) and
             kind in ~w(result request resolved forgotten login login_cleared recap) do
    change = Map.put_new(change, :recap, nil)

    sql = """
    INSERT INTO coding_offsets(home,last_seq) VALUES(?,1)
    ON CONFLICT(home) DO UPDATE SET last_seq=last_seq+1 RETURNING last_seq
    """

    with {:ok, [[seq]]} <- DB.query_all(conn, sql, [home]) do
      event = Map.merge(change, %{event_id: Protocol.digest(change), seq: seq})
      save(conn, event)
    end
  end

  @doc """
  Record `change`, how a turn ended, and a missing sign-in where that is what
  ended it (`receipt`). Nothing is recorded of a turn that is a run's work: how
  that ended is told where the run is from. This is asked as a turn ends, as
  one that got lost is settled, and as its outcome is learned later.
  """
  @spec outcome(term(), map(), map()) :: {:ok, map()} | {:error, term()}
  def outcome(conn, %{turn_id: turn} = change, receipt) when is_map(receipt) do
    case OneShot.of_turn(conn, turn) do
      {:ok, nil} -> tell(conn, change, receipt)
      {:ok, _run} -> {:ok, change}
      {:error, reason} -> {:error, reason}
    end
  end

  defp tell(conn, change, receipt) do
    with {:ok, event} <- append(conn, change),
         :ok <- login(conn, change, receipt),
         do: {:ok, event}
  end

  defp login(conn, e, %{failure: reason, thread_id: thread}) when reason in @account do
    sql = "SELECT vendor FROM coding_threads WHERE thread_id=? AND task_id=?"

    with {:ok, [[vendor]]} <- DB.query_all(conn, sql, [thread, e.task_id]),
         {:ok, _harness} <- Harnesses.fetch(vendor) do
      source = %{home: e.home, owner: e.owner, vendor: vendor}
      LoginStatus.issue(conn, source, e.task_id, e.turn_id)
    else
      {:ok, _} -> {:error, :invalid_thread}
      :error -> {:error, :invalid_thread}
      {:error, reason} -> {:error, reason}
    end
  end

  defp login(_, _, _), do: :ok

  defp save(conn, event) do
    sql = """
    INSERT INTO coding_changes(home,seq,event_id,owner,kind,task_id,turn_id,subject,revision,outcome,agent,at,recap,created_at)
    VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,unixepoch())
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
      event.outcome,
      event.agent,
      event.at,
      event.recap
    ]

    with :ok <- DB.execute(conn, sql, params), do: {:ok, event}
  end

  @spec execute(term(), tuple()) :: {:ok, term()} | {:error, term()}
  def execute(conn, {:pending, home}) when is_binary(home) do
    with {:ok, events} <- first(conn, home), do: {:ok, page(events)}
  end

  # The same page for a linked home that knows the harnesses `names` alone. It takes each
  # change in its number's turn and would refuse one of another harness, and with it every
  # change after. So such a change is kept from then on as the end of a session that home
  # has nothing of, which changes nothing there.
  def execute(conn, {:pending, home, names}) when is_binary(home) and is_list(names) do
    DB.in_transaction(conn, fn ->
      with {:ok, events} <- first(conn, home),
           {:ok, events} <- withheld(conn, events, names),
           do: {:ok, page(events)}
    end)
  end

  # Whether any change waits after `seq`, which is the end of a page or 0.
  def execute(conn, {:waiting, home, seq}) when is_binary(home) and is_integer(seq) do
    sql = "SELECT EXISTS(SELECT 1 FROM coding_changes WHERE home=? AND seq>?)"
    with {:ok, [[n]]} <- DB.query_all(conn, sql, [home, seq]), do: {:ok, n == 1}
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

  defp first(conn, home) do
    sql = "SELECT #{@columns} FROM coding_changes WHERE home=? ORDER BY seq LIMIT ?"

    with {:ok, rows} <- DB.query_all(conn, sql, [home, @page]),
         do: {:ok, Enum.map(rows, &event/1)}
  end

  defp withheld(conn, events, names) do
    events
    |> Enum.reduce_while({:ok, []}, fn event, {:ok, kept} ->
      case withhold(conn, event, names) do
        {:ok, event} -> {:cont, {:ok, [event | kept]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> then(fn result -> with {:ok, kept} <- result, do: {:ok, Enum.reverse(kept)} end)
  end

  defp withhold(conn, event, names) do
    if names?(event, names), do: {:ok, event}, else: blank(conn, event)
  end

  defp names?(%{kind: kind, subject: "login." <> name}, names)
       when kind in ~w(login login_cleared),
       do: name in names

  defp names?(%{agent: agent}, names), do: is_nil(agent) or agent in names

  # Its subject is the change it was, so that no two are one change.
  defp blank(conn, e) do
    blank = %{e | kind: "forgotten", subject: e.event_id, outcome: nil}
    blank = %{blank | agent: nil, at: nil, recap: nil}
    blank = %{blank | event_id: id(blank)}

    sql = """
    UPDATE coding_changes SET event_id=?,kind=?,subject=?,outcome=NULL,agent=NULL,at=NULL,
      recap=NULL WHERE home=? AND seq=?
    """

    params = [blank.event_id, blank.kind, blank.subject, e.home, e.seq]
    with :ok <- DB.execute(conn, sql, params), do: {:ok, blank}
  end

  defp page(events) do
    {page, _bytes} =
      Enum.reduce_while(events, {[], 0}, fn event, {page, bytes} ->
        bytes = bytes + byte_size(event.recap || "")

        if page != [] and bytes > @page_bytes,
          do: {:halt, {page, bytes}},
          else: {:cont, {[event | page], bytes}}
      end)

    Enum.reverse(page)
  end

  @doc """
  Give every waiting change the ID its fields have, once a migration added
  to them: the home checks a linked computer's change against them.
  """
  @spec identify(term()) :: :ok | {:error, term()}
  def identify(conn) do
    with {:ok, rows} <- DB.query_all(conn, "SELECT #{@columns} FROM coding_changes", []),
         do: Enum.reduce_while(rows, :ok, &identify(conn, event(&1), &2))
  end

  defp identify(conn, e, :ok) do
    sql = "UPDATE coding_changes SET event_id=? WHERE home=? AND seq=?"

    case DB.execute(conn, sql, [id(e), e.home, e.seq]) do
      :ok -> {:cont, :ok}
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  defp id(e), do: e |> Map.drop([:seq, :event_id]) |> Protocol.digest()
  defp event(row), do: Map.new(Enum.zip(@keys, row))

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
end
