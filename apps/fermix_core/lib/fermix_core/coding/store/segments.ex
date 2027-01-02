defmodule FermixCore.Coding.Store.Segments do
  @moduledoc """
  References into native history. Only the executor stores native IDs.
  A header can identify a turn. A file stamp can mark an interval, never
  a turn outcome. Adjacent unlabelled observations share one segment.
  """
  require Logger

  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.LimitsReached
  alias FermixCore.Coding.Store.ModelLabels
  alias FermixCore.Coding.Store.OneShot
  alias FermixCore.StoreSql, as: DB

  # How long the words of a steer no agent read are kept for the owner.
  @unread_s 30 * 86_400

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
        model: row[:turn_model],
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

  # A session that is a run's has turns Fermix drives, as one of Code's own.
  defp locate(conn, seg) do
    sql = """
    SELECT h.vendor,CASE WHEN #{OneShot.its_session()} THEN 'code' ELSE h.source END,h.cursor,v.turn_id,v.intent,v.native_turn FROM coding_threads h
    LEFT JOIN coding_turns v ON v.task_id=h.task_id AND v.seq=(
      SELECT max(seq) FROM coding_turns WHERE task_id=h.task_id)
    WHERE h.task_id=?1 AND h.thread_id=?2 AND h.role='primary' AND h.holder!='managed'
      AND NOT EXISTS (SELECT 1 FROM coding_turns t WHERE t.task_id=?1 AND t.thread_id=?2 AND t.native_turn=?3)
      AND NOT EXISTS (SELECT 1 FROM coding_turn_parts p WHERE p.task_id=?1 AND p.ref=?4)
      AND (v.turn_id IS NULL OR v.ended_at IS NOT NULL)
    """

    case DB.query_all(conn, sql, [seg.task, seg.thread, seg.native, seg.cursor]) do
      {:ok, []} -> named(conn, seg)
      {:ok, [[vendor | last]]} -> record(conn, Map.put(seg, :vendor, vendor), last)
      {:error, why} -> {:error, why}
    end
  end

  # A turn recorded before a model answered it, or by its ID alone, takes the model
  # of the first look that says one.
  defp named(_conn, %{native: native, model: model}) when is_nil(native) or is_nil(model),
    do: :ok

  defp named(conn, seg) do
    sql = """
    UPDATE coding_turns SET observed_model=? WHERE task_id=? AND thread_id=? AND native_turn=?
      AND intent='external' AND observed_model IS NULL
    """

    DB.execute(conn, sql, [seg.model, seg.task, seg.thread, seg.native])
  end

  # A late file write can still belong to the last driven turn.
  defp record(_, %{native: nil, holder: holder}, ["code", _, _, _, _]) when holder != "external",
    do: :ok

  defp record(_, %{native: nil}, [_, _, _, "external", id]) when is_binary(id), do: :ok

  # The model known so far is not that of a turn first named here.
  defp record(conn, seg, [_, _, id, "external", nil]) do
    sql = """
    UPDATE coding_turns SET native_turn=?1,cursor_end=?2,
      observed_model=CASE WHEN ?1 IS NULL THEN coalesce(?3,observed_model) ELSE ?3 END,
      ended_at=unixepoch(),last_activity=unixepoch() WHERE turn_id=?4 AND status='observed'
    """

    with :ok <- DB.execute(conn, sql, [seg.native, seg.cursor, seg.model, id]),
         do: advance(conn, seg.thread, seg.cursor)
  end

  defp record(conn, seg, [origin, prior, last, _, _]) do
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
      actor(origin, seg),
      seg.native,
      prior,
      seg.cursor,
      seg.model,
      seg.task
    ]

    with :ok <- DB.execute(conn, sql, args),
         :ok <- taken_over(conn, seg, last),
         do: advance(conn, seg.thread, seg.cursor)
  end

  # A turn that Fermix did not drive makes a run's session its owner's, as their Send from Code
  # does, unless it can be the run's own. It can: a run's turn whose worker went before it was
  # named is found here by its ID, late, and a program that outlived its worker can have begun
  # another by itself. Such a program is another app's to the harness's own list, so what that
  # list says of who has the session tells nothing here.
  # So the turn before it, `last`, has to be a run's that has its name and whose end is known:
  # this is another turn then, and began after the run's program was done. Else the session
  # stays the run's, of which an app is told no more than how it stands, and in which no run
  # goes on once a turn that is not a run's is its newest (`OneShot.may_begin/2`).
  defp taken_over(conn, %{thread: thread}, last) do
    sql = """
    SELECT 1 FROM coding_turns v JOIN coding_runs b ON b.turn_id=v.turn_id
    WHERE v.turn_id=? AND v.native_turn IS NOT NULL AND v.status!='unknown'
    """

    case DB.query_all(conn, sql, [last]) do
      {:ok, [_run]} -> OneShot.taken_over(conn, thread)
      {:ok, []} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # Who ran it, by what its harness says of where the session came from.
  defp actor("one_shot", _seg), do: "one_shot"

  defp actor(origin, %{vendor: vendor, source: word}) do
    case Harnesses.origin(vendor, word || origin) do
      :editor -> "ide"
      :program -> "automation"
      :terminal -> "cli"
      _no_one_known -> "unknown"
    end
  end

  @doc """
  Keep the native turn that `turn_id` ran until now, as native turn `next`
  takes its place: a steer its agent read only once its turn was over opened
  one, or the session went on with its goal. Both stay the one turn Fermix ran.
  """
  @spec part(term(), String.t(), String.t()) :: :ok | {:error, term()}
  def part(conn, turn_id, next) when is_binary(turn_id) and is_binary(next) do
    sql = """
    INSERT INTO coding_turn_parts(task_id,ref,turn_id,observed_model,started_at,ended_at)
    SELECT v.task_id,v.cursor_end,v.turn_id,v.observed_model,#{began("v")},unixepoch()
    FROM coding_turns v WHERE v.turn_id=?1 AND v.ended_at IS NULL
      AND v.native_turn IS NOT NULL AND v.native_turn!=?2
    ON CONFLICT(task_id,ref) DO NOTHING
    """

    DB.execute(conn, sql, [turn_id, next])
  end

  # When the native turn a turn row names last began: as the part before it ended.
  defp began(row) do
    """
    COALESCE((SELECT MAX(p.ended_at) FROM coding_turn_parts p WHERE p.turn_id=#{row}.turn_id),
      #{row}.started_at)
    """
  end

  @doc """
  Keep the owner's steers that turn `turn_id` ended without reading, for
  history to show. The words are nowhere else, and stay thirty days (`prune/1`).
  """
  @spec unread(term(), String.t(), [String.t()]) :: :ok | {:error, term()}
  def unread(_conn, turn_id, []) when is_binary(turn_id), do: :ok

  def unread(conn, turn_id, texts) when is_binary(turn_id) and is_list(texts) do
    with {:ok, words} <- Jason.encode(texts),
         :ok <- prune(conn),
         do:
           DB.execute(conn, "UPDATE coding_turns SET unread=? WHERE turn_id=?", [words, turn_id])
  end

  @doc "Drop the steers kept longer than their thirty days, which history shows no more."
  @spec prune(term()) :: :ok | {:error, term()}
  def prune(conn) do
    sql =
      "UPDATE coding_turns SET unread=NULL WHERE unread IS NOT NULL AND ended_at<unixepoch()-?"

    DB.execute(conn, sql, [@unread_s])
  end

  @doc """
  What this computer knows of the turns `turns` names by `turn_ref`, in that
  order. A turn that runs has no outcome and no end yet. A session's turns
  outside Fermix are recorded only as a scan finds one the latest, so an
  earlier one can be unknown here; `model`, what the transcript itself names,
  then says its model. `unread`, only where there are any and for thirty days,
  is the items of the owner's steers the turn ended without reading
  (`Protocol.unread_steer/3`).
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
      SELECT v.cursor_end AS ref,max(v.seq),v.observed_model,v.requested_model,v.status,v.failure,
        #{began("v")} AS started_at,v.ended_at,v.turn_id,
        CASE WHEN v.ended_at>=unixepoch()-#{@unread_s} THEN v.unread END AS unread,
        v.limits_reached
      FROM coding_turns v INDEXED BY coding_turn_ends WHERE v.task_id=?1 AND v.native_turn IS NOT NULL
        AND v.cursor_end IN (SELECT ref FROM asked) GROUP BY v.cursor_end
      UNION ALL
      SELECT p.ref,0,p.observed_model,v.requested_model,'completed',NULL,p.started_at,p.ended_at,
        p.turn_id,NULL,NULL
      FROM coding_turn_parts p JOIN coding_turns v ON v.turn_id=p.turn_id
      WHERE p.task_id=?1 AND p.ref IN (SELECT ref FROM asked)),
    named AS (
      SELECT a.n,a.ref,COALESCE(h.observed_model,a.model,h.requested_model) AS model,
        h.status,h.failure,h.started_at,h.ended_at,h.turn_id,h.unread,h.limits_reached
      FROM asked a LEFT JOIN held h ON h.ref=a.ref)
    SELECT ref,#{ModelLabels.sql("?3", "named.model")},
      CASE WHEN ended_at IS NOT NULL THEN status END,failure,started_at,ended_at,turn_id,unread,
      limits_reached
    FROM named ORDER BY n
    """

    with {:ok, asked} <- Jason.encode(turns),
         {:ok, rows} <- DB.query_all(conn, sql, [task, asked, agent]),
         do: {:ok, Enum.map(rows, &turn/1)}
  end

  defp turn([ref, model, status, failure, started, ended, id, unread, limits]) do
    %{
      turn_ref: ref,
      model_label: model,
      status: Protocol.outcome(status),
      failure: failure,
      started_at: started,
      ended_at: ended
    }
    |> LimitsReached.put(limits)
    |> steers(id, unread)
  end

  defp steers(turn, _id, nil), do: turn

  defp steers(turn, id, words) do
    case Jason.decode(words) do
      {:ok, texts} when is_list(texts) ->
        items = for {text, n} <- Enum.with_index(texts, 1), do: Protocol.unread_steer(id, n, text)
        Map.put(turn, :unread, items)

      _unreadable ->
        Logger.error("coding: the unread steers of turn #{id} are not readable")
        turn
    end
  end

  @spec advance(term(), String.t(), String.t()) :: :ok | {:error, term()}
  def advance(conn, thread, cursor) when is_binary(thread) and is_binary(cursor),
    do: DB.execute(conn, "UPDATE coding_threads SET cursor=? WHERE thread_id=?", [cursor, thread])
end
