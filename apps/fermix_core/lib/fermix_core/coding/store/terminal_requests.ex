defmodule FermixCore.Coding.Store.TerminalRequests do
  @moduledoc """
  What the store keeps of a request for approval that a session makes in the
  owner's terminal: which session it is and the turn it is under, that its card
  opened and ended, once each, and whose answer was taken. `Lifecycle` keeps the
  same for a turn Fermix runs, whose worker it can check; this turn is outside
  Fermix (`Segments`), and has no worker and no lease.

  An app can answer a card once. So the claim of an answer is where the home hears that
  the card is over, and where the row stops saying that it needs an answer: what came of
  the answer is said by the card's ending, which can be minutes later.

  A card here is a reference to a live connection, as one there is to a live
  worker. What it asks is nowhere in the store. A row outlives its connection only
  until `{:expire, held}`, which the holder runs as it starts.
  """
  alias FermixCore.Coding.Store.Lifecycle
  alias FermixCore.Coding.Store.Segments
  alias FermixCore.StoreSql, as: DB

  @standing """
  SELECT s.coverage,r.approved,t.archived,h.holder='managed' OR EXISTS(
      SELECT 1 FROM coding_turns v WHERE v.task_id=t.task_id AND v.ended_at IS NULL),
    t.home,t.owner,(SELECT executor_id FROM coding_executor),t.task_id,h.thread_id,
    t.worktree_root,r.root,h.source_path,h.vendor,h.native_id
  FROM coding_threads h JOIN coding_tasks t ON t.primary_thread=h.thread_id
  LEFT JOIN coding_sources s ON s.home=t.home AND s.owner=t.owner AND s.vendor=h.vendor
  LEFT JOIN coding_project_roots r ON r.home=t.home AND r.owner=t.owner AND r.folder_id=t.folder_id
  WHERE h.vendor=? AND h.native_id=?
  """
  # `root` is the checkout that `cwd` is in, or `cwd` itself, as `Pages.details/4` has them.
  @session ~w(home owner executor_id task_id thread_id root cwd source_path vendor native_id)a
  @lost ~w(decision_id request_id task_id turn_id waited_s)a

  @spec execute(term(), tuple()) :: {:ok, term()} | {:error, term()}
  def execute(conn, {:session, vendor, native}) when is_binary(vendor) and is_binary(native),
    do: standing(conn, vendor, native)

  # The turn its record is in now, under the ID history has for it.
  def execute(conn, {:turn, session, native}) when is_map(session) and is_binary(native) do
    DB.in_transaction(conn, fn ->
      with {:error, :no_turn} <- outside(conn, session, native),
           do: recorded(conn, session, native)
    end)
  end

  # The session is looked at again: the folder's approval or the session's
  # standing can have changed since the request was matched to its call.
  def execute(conn, {:ask, session, card}) when is_map(session) and is_map(card) do
    DB.in_transaction(conn, fn ->
      with {:ok, _} <- standing(conn, session.vendor, session.native_id),
           :ok <- opened(conn, session, card),
           {:ok, change} <- changed(conn, session, card, "request"),
           do: {:ok, change.at}
    end)
  end

  # `denied` of a card is the harness's ID of the call, where the answer denies it. It is
  # stored with the claim, before the answer goes out: the harness's record has the refused
  # call only after it, and history then says of that call who refused it
  # (`{:denied, task, calls}`).
  def execute(conn, {:claim, session, card, actor, answer})
      when is_map(session) and is_map(card) and is_binary(actor) and is_binary(answer) do
    DB.in_transaction(conn, fn ->
      with :ok <- answerable(conn, session),
           :ok <- claimed(conn, session, card, [actor, answer, card[:denied]]),
           {:ok, _} <- changed(conn, session, card, "resolved"),
           do: {:ok, :claimed}
    end)
  end

  # Nothing says yet that the answer was taken, which the owner's apps show.
  def execute(conn, {:unconfirmed, session, card}) when is_map(session) and is_map(card) do
    sql = """
    UPDATE coding_tasks SET revision=revision+1 WHERE task_id=? AND EXISTS (
      SELECT 1 FROM coding_questions q WHERE q.decision_id=? AND q.task_id=coding_tasks.task_id
        AND q.state='answering')
    """

    case DB.execute_changes(conn, sql, [session.task_id, card.decision_id]) do
      {:ok, moved} -> {:ok, if(moved == 1, do: :moved, else: :gone)}
      {:error, reason} -> {:error, reason}
    end
  end

  # `overruled` says that another decision than the app's counted, or that the harness never
  # had the app's, so the call that a claim named was not denied by it. Any other ending
  # leaves the call: nothing contradicts the answer.
  def execute(conn, {:end, session, card, state})
      when is_map(session) and is_map(card) and state in ~w(resolved expired) do
    DB.in_transaction(conn, fn ->
      with {:ok, 0} <- over(conn, session, card, {"pending", state}),
           {:ok, 0} <- over(conn, session, card, {"answering", state}) do
        {:ok, :gone}
      else
        {:ok, _one} -> {:ok, :ended}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  def execute(conn, {:denied, task, calls}) when is_binary(task) and is_list(calls) do
    sql = """
    SELECT denied_call FROM coding_questions INDEXED BY coding_denied
    WHERE task_id=? AND denied_call IN (SELECT value FROM json_each(?))
    """

    with {:ok, asked} <- Jason.encode(calls),
         {:ok, rows} <- DB.query_all(conn, sql, [task, asked]),
         do: {:ok, List.flatten(rows)}
  end

  def execute(conn, {:asked, {home, owner, task}, id})
      when is_binary(home) and is_binary(owner) and is_binary(task) and is_binary(id) do
    sql = """
    SELECT EXISTS(SELECT 1 FROM coding_questions q JOIN coding_turns v ON v.turn_id=q.turn_id
      JOIN coding_tasks t ON t.task_id=q.task_id
      WHERE q.decision_id=? AND q.task_id=? AND t.home=? AND t.owner=? AND v.intent='external')
    """

    with {:ok, [[found]]} <- DB.query_all(conn, sql, [id, task, home, owner]),
         do: {:ok, found == 1}
  end

  def execute(conn, {:expire, held}) when is_list(held) do
    with {:ok, kept} <- Jason.encode(held),
         do: DB.in_transaction(conn, fn -> expire(conn, kept) end)
  end

  def execute(_conn, _op), do: {:error, :invalid_request}

  defp standing(conn, vendor, native) do
    case DB.query_all(conn, @standing, [vendor, native]) do
      {:ok, [[coverage | _]]} when coverage in [nil, "missing"] -> {:error, :agent_unavailable}
      {:ok, [[_, 1, 0, 0 | row]]} -> {:ok, Map.new(Enum.zip(@session, row))}
      {:ok, [[_, 1, 0, 1 | _]]} -> {:error, :fermix_turn}
      {:ok, [[_, 1, _, _ | _]]} -> {:error, :archived}
      {:ok, [_not_approved]} -> {:error, :not_approved}
      {:ok, []} -> {:error, :unknown_session}
      {:error, reason} -> {:error, reason}
    end
  end

  # What the owner may no longer see, they may not answer. A turn Fermix began
  # meanwhile takes nothing from a request that still waits.
  defp answerable(conn, session) do
    case standing(conn, session.vendor, session.native_id) do
      {:ok, _} -> :ok
      {:error, :fermix_turn} -> :ok
      {:error, reason} when is_atom(reason) -> {:error, :access_required}
      {:error, reason} -> {:error, reason}
    end
  end

  defp outside(conn, session, native) do
    sql = """
    SELECT turn_id FROM coding_turns WHERE task_id=? AND thread_id=? AND native_turn=?
      AND intent='external' ORDER BY seq DESC LIMIT 1
    """

    case DB.query_all(conn, sql, [session.task_id, session.thread_id, native]) do
      {:ok, [[turn]]} -> {:ok, turn}
      {:ok, []} -> {:error, :no_turn}
      {:error, reason} -> {:error, reason}
    end
  end

  # The row moves here and not with the card, which may yet be refused: the list's next
  # look finds the turn there already, and so has nothing to tell.
  defp recorded(conn, session, native) do
    seen = %{native_turn: native}

    with :ok <- Segments.observe(conn, session.task_id, session.thread_id, seen),
         {:ok, turn} <- outside(conn, session, native),
         {:ok, _} <- moved(conn, session),
         do: {:ok, turn}
  end

  defp opened(conn, session, card) do
    sql = """
    INSERT INTO coding_questions(decision_id,task_id,turn_id,worker,digest,state,opened_at)
    SELECT ?,task_id,turn_id,?,?,'pending',unixepoch() FROM coding_turns
    WHERE turn_id=? AND task_id=? AND intent='external'
    """

    args = [card.decision_id, card.request_id, card.digest, card.turn_id, session.task_id]
    one(conn, sql, args, :no_turn)
  end

  defp claimed(conn, session, card, by) do
    sql = """
    UPDATE coding_questions SET state='answering',actor=?,answer_id=?,denied_call=?
    WHERE decision_id=? AND task_id=? AND digest=? AND worker=? AND state='pending'
    """

    args = by ++ [card.decision_id, session.task_id, card.digest, card.request_id]
    one(conn, sql, args, :already_resolved)
  end

  # The home heard of an answered card as the answer was claimed.
  defp over(conn, session, card, {was, state}) do
    sql = """
    UPDATE coding_questions SET state=?,denied_call=CASE WHEN ? THEN NULL ELSE denied_call END
    WHERE decision_id=? AND task_id=? AND state=?
    """

    overruled = if card[:overruled], do: 1, else: 0
    args = [state, overruled, card.decision_id, session.task_id, was]

    with {:ok, 1} <- DB.execute_changes(conn, sql, args),
         {:ok, _} <-
           if(was == "pending",
             do: changed(conn, session, card, "resolved"),
             else: moved(conn, session)
           ),
         do: {:ok, 1}
  end

  defp moved(conn, session) do
    sql = "UPDATE coding_tasks SET revision=revision+1 WHERE task_id=?"
    DB.execute_changes(conn, sql, [session.task_id])
  end

  defp changed(conn, session, card, kind) do
    receipt = %{home: session.home, task_id: session.task_id, turn_id: card.turn_id}
    Lifecycle.change(conn, receipt, card.decision_id, kind)
  end

  # Nothing contradicts an answer that the last engine took, so the call it denied stays
  # known, as in `{:end}`.
  defp expire(conn, kept) do
    sql = """
    UPDATE coding_questions INDEXED BY coding_waiting SET state='expired'
    WHERE state IN ('pending','answering')
      AND decision_id NOT IN (SELECT value FROM json_each(?))
      AND turn_id IN (SELECT turn_id FROM coding_turns WHERE intent='external')
    RETURNING decision_id,worker,task_id,turn_id,max(0,unixepoch()-opened_at)
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [kept]), do: lost_rows(conn, rows, [])
  end

  defp lost_rows(_conn, [], told), do: {:ok, told}

  defp lost_rows(conn, [row | rows], told) do
    with {:ok, one} <- lost(conn, Map.new(Enum.zip(@lost, row))),
         do: lost_rows(conn, rows, [one | told])
  end

  defp lost(conn, card) do
    sql = """
    SELECT t.home,t.owner,(SELECT executor_id FROM coding_executor),h.vendor
    FROM coding_tasks t JOIN coding_threads h ON h.thread_id=t.primary_thread WHERE t.task_id=?
    """

    with {:ok, [row]} <- DB.query_all(conn, sql, [card.task_id]),
         card = Map.merge(card, Map.new(Enum.zip(~w(home owner executor_id vendor)a, row))),
         {:ok, _} <- changed(conn, card, card, "resolved") do
      {:ok, card}
    else
      {:ok, _no_session} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp one(conn, sql, args, error) do
    case DB.execute_changes(conn, sql, args) do
      {:ok, 1} -> :ok
      {:ok, _} -> {:error, error}
      {:error, reason} -> {:error, reason}
    end
  end
end
