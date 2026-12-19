defmodule FermixCore.Coding.Store.Segments do
  @moduledoc """
  References into native history. Only the executor stores native IDs.
  A header can identify a turn. A file stamp can mark an interval, never
  a turn outcome. Adjacent unlabelled observations share one segment.
  """
  alias FermixCore.Coding.Executor.Native
  alias FermixCore.Coding.Protocol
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
      Native.id(),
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

  @spec advance(term(), String.t(), String.t()) :: :ok | {:error, term()}
  def advance(conn, thread, cursor) when is_binary(thread) and is_binary(cursor),
    do: DB.execute(conn, "UPDATE coding_threads SET cursor=? WHERE thread_id=?", [cursor, thread])
end
