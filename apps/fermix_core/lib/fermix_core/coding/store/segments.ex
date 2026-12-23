defmodule FermixCore.Coding.Store.Segments do
  @moduledoc """
  References into native history. Only the executor stores native IDs.
  A header can identify a turn. A file stamp can mark an interval, never
  a turn outcome. Adjacent unlabelled observations share one segment.
  """
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.ModelLabels
  alias FermixCore.StoreSql, as: DB

  @spec reference(String.t(), term()) :: String.t() | nil
  def reference(task, id) when is_binary(task) and is_binary(id) and byte_size(id) in 1..256,
    do: Protocol.digest(%{task: task, native_turn: id})

  def reference(_, _), do: nil

  @spec observe(term(), String.t(), String.t(), map()) :: :ok | {:error, term()}
  def observe(conn, task, thread, row)
      when is_binary(task) and is_binary(thread) and is_map(row) do
    ref = reference(task, row[:native_turn])
    cursor = ref || file_position(task, row)

    if cursor do
      segment = %{
        task: task,
        thread: thread,
        native: if(ref, do: row.native_turn),
        cursor: cursor,
        model: row[:model],
        source: row[:source],
        holder: row[:holder]
      }

      locate(conn, segment)
    else
      :ok
    end
  end

  defp file_position(task, %{stamp: stamp, source_path: path})
       when is_binary(stamp) and is_binary(path),
       do: Protocol.digest(%{task: task, position: stamp})

  defp file_position(_, _), do: nil

  defp locate(conn, seg) do
    sql = """
    SELECT h.source,h.cursor,v.turn_id,v.intent,v.native_turn FROM coding_threads h
    LEFT JOIN coding_turns v ON v.task_id=h.task_id AND v.seq=(
      SELECT max(seq) FROM coding_turns WHERE task_id=h.task_id)
    WHERE h.task_id=?1 AND h.thread_id=?2 AND h.role='primary' AND h.holder!='managed'
      AND NOT EXISTS (SELECT 1 FROM coding_turns t WHERE t.task_id=?1 AND t.thread_id=?2 AND t.native_turn=?3)
      AND (v.turn_id IS NULL OR v.ended_at IS NOT NULL)
    """

    case DB.query_all(conn, sql, [seg.task, seg.thread, seg.native]) do
      {:ok, []} -> :ok
      {:ok, [last]} -> record(conn, seg, last)
      {:error, why} -> {:error, why}
    end
  end

  # A late file write can still belong to the last driven turn.
  defp record(_, %{native: nil, holder: holder}, ["code", _, _, _, _]) when holder != "external",
    do: :ok

  defp record(_, %{native: nil}, [_, _, _, "external", id]) when is_binary(id), do: :ok

  defp record(conn, seg, [_, _, id, "external", nil]) do
    sql = """
    UPDATE coding_turns SET native_turn=?,cursor_end=?,observed_model=coalesce(?,observed_model),
      ended_at=unixepoch(),last_activity=unixepoch() WHERE turn_id=? AND status='observed'
    """

    with :ok <- DB.execute(conn, sql, [seg.native, seg.cursor, seg.model, id]),
         do: advance(conn, seg.thread, seg.cursor)
  end

  defp record(conn, seg, [origin, prior, _, _, _]) do
    sql = """
    INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,native_turn,
      cursor_start,cursor_end,observed_model,status,started_at,ended_at,last_activity)
    SELECT ?,?,COALESCE(MAX(seq),0)+1,?,?,'external',?,?,?,?,'observed',unixepoch(),unixepoch(),unixepoch()
    FROM coding_turns WHERE task_id=?
    """

    args = [
      Protocol.id(),
      seg.task,
      seg.thread,
      source(origin, seg.source),
      seg.native,
      prior,
      seg.cursor,
      seg.model,
      seg.task
    ]

    with :ok <- DB.execute(conn, sql, args), do: advance(conn, seg.thread, seg.cursor)
  end

  defp source("one_shot", _), do: "one_shot"
  defp source(origin, nil), do: source(nil, origin || "unknown")
  defp source(_, kind) when kind in ~w(ide vscode jetbrains), do: "ide"
  defp source(_, kind) when kind in ~w(automation exec), do: "automation"
  defp source(_, "cli"), do: "cli"
  defp source(_, _), do: "unknown"

  @doc """
  What this computer knows of the turns `turns` names by `turn_ref`, in that
  order. A turn that runs has no outcome and no end yet. A session's turns
  outside Fermix are recorded only as a scan finds one the latest, so an
  earlier one can be unknown here; `model`, what the transcript itself names,
  then says its model.
  """
  @spec turns(term(), map(), [map()]) :: {:ok, [map()]} | {:error, term()}
  def turns(_conn, _task, []), do: {:ok, []}

  def turns(conn, %{task_id: task, agent: agent}, turns)
      when is_binary(task) and is_binary(agent) and is_list(turns) do
    sql = """
    WITH asked AS (
      SELECT key AS n,json_extract(value,'$.turn_ref') AS ref,json_extract(value,'$.model') AS model
      FROM json_each(?2)),
    held AS MATERIALIZED (
      SELECT cursor_end AS ref,max(seq),observed_model,requested_model,status,failure,started_at,ended_at
      FROM coding_turns INDEXED BY coding_turn_ends WHERE task_id=?1 AND native_turn IS NOT NULL
        AND cursor_end IN (SELECT ref FROM asked) GROUP BY cursor_end),
    named AS (
      SELECT a.n,a.ref,COALESCE(h.observed_model,a.model,h.requested_model) AS model,
        h.status,h.failure,h.started_at,h.ended_at
      FROM asked a LEFT JOIN held h ON h.ref=a.ref)
    SELECT ref,#{ModelLabels.sql("?3", "named.model")},
      CASE WHEN ended_at IS NOT NULL THEN status END,failure,started_at,ended_at
    FROM named ORDER BY n
    """

    with {:ok, asked} <- Jason.encode(turns),
         {:ok, rows} <- DB.query_all(conn, sql, [task, asked, agent]),
         do: {:ok, Enum.map(rows, &turn/1)}
  end

  defp turn([ref, model, status, failure, started, ended]) do
    %{
      turn_ref: ref,
      model_label: model,
      status: Protocol.outcome(status),
      failure: failure,
      started_at: started,
      ended_at: ended
    }
  end

  @spec advance(term(), String.t(), String.t()) :: :ok | {:error, term()}
  def advance(conn, thread, cursor) when is_binary(thread) and is_binary(cursor),
    do: DB.execute(conn, "UPDATE coding_threads SET cursor=? WHERE thread_id=?", [cursor, thread])
end
