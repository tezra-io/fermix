defmodule FermixCore.Memory.Repo.CodingRecaps do
  @moduledoc """
  The recaps the home keeps of its projects' sessions, one a session, taken
  in from the changes each computer sends (`Coding.Store.Recaps`). It keeps
  them while the project does: a project switched off, removed, or no longer
  on that computer keeps none, whatever is still on its way (the triggers of
  `Store.Schema.project_status/0`).
  """
  alias FermixCore.Coding.Recap
  alias FermixCore.StoreSql, as: DB

  @doc """
  Takes in one session's change. Runs inside the caller's transaction, in the
  order the computer recorded it. One that brings no answer leaves the recap
  before it, which `covers` then dates from before the last turn.
  """
  @spec accept(term(), String.t(), map()) :: :ok | {:error, term()}
  def accept(conn, executor, %{kind: "recap", outcome: outcome} = e)
      when is_binary(executor) and
             (is_nil(outcome) or outcome in ~w(completed interrupted failed unknown)) do
    with {:ok, recap} <- Recap.read(e.recap),
         {:ok, kept} <- kept?(conn, executor, e, recap.project_id) do
      if kept, do: save(conn, executor, e, recap), else: forget(conn, executor, e)
    end
  end

  def accept(_conn, _executor, _event), do: {:error, :invalid_change}

  @doc "The session is gone from its computer's list, or from a project that keeps recaps."
  @spec forget(term(), String.t(), map()) :: :ok | {:error, term()}
  def forget(conn, executor, e) when is_binary(executor) and is_map(e) do
    sql = "DELETE FROM coding_recaps WHERE home=? AND owner=? AND executor_id=? AND task_id=?"
    DB.execute(conn, sql, [e.home, e.owner, executor, e.task_id])
  end

  defp kept?(_conn, _executor, _e, nil), do: {:ok, false}

  defp kept?(conn, executor, e, project) do
    sql = """
    SELECT 1 FROM coding_projects p WHERE p.home=?1 AND p.owner=?2 AND p.project_id=?3 AND p.recaps=1
      AND EXISTS (SELECT 1 FROM json_each(p.destinations) WHERE json_extract(value,'$.executor_id')=?4)
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [e.home, e.owner, project, executor]),
         do: {:ok, rows != []}
  end

  defp save(conn, executor, e, recap) do
    sql = """
    INSERT INTO coding_recaps(home,owner,executor_id,task_id,project_id,title,agent,turn_at,outcome)
      VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9)
    ON CONFLICT(home,owner,executor_id,task_id) DO UPDATE SET project_id=excluded.project_id,
      title=excluded.title,agent=excluded.agent,turn_at=excluded.turn_at,outcome=excluded.outcome
    """

    key = [e.home, e.owner, executor, e.task_id]
    facts = [recap.project_id, recap.title, e.agent, e.at, e.outcome]
    with :ok <- DB.execute(conn, sql, key ++ facts), do: answered(conn, key, recap)
  end

  defp answered(conn, key, %{text: text} = recap) do
    sql = """
    UPDATE coding_recaps SET text=?5,next_step=?6,branch=?7,made_at=?8,covers=?9
    WHERE home=?1 AND owner=?2 AND executor_id=?3 AND task_id=?4
    """

    answer = [text, recap.next_step, recap.branch, recap.made_at, recap.covers]
    DB.execute(conn, sql, key ++ answer)
  end

  defp answered(_conn, _key, _no_answer), do: :ok

  @spec execute(term(), tuple()) :: {:ok, term()} | {:error, term()}
  def execute(conn, {:keeping, s, limit}) when is_map(s) and is_integer(limit) do
    sql = """
    SELECT project_id FROM coding_projects p WHERE p.home=? AND p.owner=? AND p.recaps=1
      AND EXISTS (SELECT 1 FROM json_each(p.destinations) WHERE json_extract(value,'$.executor_id')=?)
    ORDER BY project_id LIMIT ?
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [s.home, s.owner, s.executor_id, limit]),
         do: {:ok, List.flatten(rows)}
  end

  # Every project, the one worked on last first, each with how many sessions
  # it keeps and the one last used.
  def execute(conn, {:projects, who, limit}) when is_map(who) and limit in 1..100 do
    sql = """
    SELECT p.project_id,p.label,p.recaps,
      (SELECT COUNT(*) FROM coding_recaps n WHERE n.home=p.home AND n.owner=p.owner
        AND n.project_id=p.project_id),#{columns("c")}
    FROM coding_projects p LEFT JOIN coding_recaps c ON c.rowid=(
      SELECT l.rowid FROM coding_recaps l WHERE l.home=p.home AND l.owner=p.owner
        AND l.project_id=p.project_id ORDER BY l.turn_at DESC,l.task_id LIMIT 1)
    WHERE p.home=? AND p.owner=?
    ORDER BY c.turn_at IS NULL,c.turn_at DESC,p.label LIMIT ?
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [who.home, who.owner, limit + 1]) do
      {:ok,
       %{projects: rows |> Enum.take(limit) |> Enum.map(&project/1), more: length(rows) > limit}}
    end
  end

  # The ID and name of every project `owner` has in this home, the one worked on last first.
  def execute(conn, {:labels, owner}) when is_binary(owner) do
    sql = """
    SELECT p.project_id,p.label FROM coding_projects p LEFT JOIN coding_recaps c
      ON c.home=p.home AND c.owner=p.owner AND c.project_id=p.project_id
    WHERE p.home=(SELECT home FROM coding_home) AND p.owner=?
    GROUP BY p.project_id ORDER BY MAX(c.turn_at) IS NULL,MAX(c.turn_at) DESC,p.label,p.project_id
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [owner]),
         do: {:ok, Enum.map(rows, &List.to_tuple/1)}
  end

  # One project's sessions, the last used first, after the place `from`.
  def execute(conn, {:sessions, who, id, from, limit})
      when is_map(who) and is_binary(id) and limit in 1..50 do
    [at, executor, task] = from || [nil, nil, nil]

    sql = """
    SELECT #{columns("c")} FROM coding_recaps c
    WHERE c.home=?1 AND c.owner=?2 AND c.project_id=?3
      AND (?4 IS NULL OR c.turn_at<?4 OR (c.turn_at=?4 AND (c.executor_id,c.task_id)>(?5,?6)))
    ORDER BY c.turn_at DESC,c.executor_id,c.task_id LIMIT ?7
    """

    args = [who.home, who.owner, id, at, executor, task, limit + 1]

    with {:ok, rows} <- DB.query_all(conn, sql, args) do
      sessions = rows |> Enum.take(limit) |> Enum.map(&session/1)
      last = if length(rows) > limit, do: List.last(sessions)
      {:ok, %{sessions: sessions, next: last && [last.turn_at, last.executor_id, last.task_id]}}
    end
  end

  # Every project's sessions used since then, the last used first, each with its project.
  def execute(conn, {:since, who, at, limit})
      when is_map(who) and is_integer(at) and limit in 1..50 do
    sql = """
    SELECT c.project_id,#{columns("c")} FROM coding_recaps c
    WHERE c.home=? AND c.owner=? AND c.turn_at>=?
    ORDER BY c.turn_at DESC,c.executor_id,c.task_id LIMIT ?
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [who.home, who.owner, at, limit + 1]) do
      sessions =
        for [id | row] <- Enum.take(rows, limit), do: Map.put(session(row), :project_id, id)

      {:ok, %{sessions: sessions, more: length(rows) > limit}}
    end
  end

  @columns ~w(executor_id task_id title agent branch turn_at outcome text next_step made_at covers)a

  defp columns(table), do: Enum.map_join(@columns, ",", &"#{table}.#{&1}")

  defp project([id, label, recaps, sessions | last]) do
    %{
      project_id: id,
      label: label,
      recaps: recaps == 1,
      sessions: sessions,
      last: if(hd(last), do: session(last))
    }
  end

  # A recap is out of date while the last turn is newer than the one it covers.
  defp session(values) do
    row = Map.new(Enum.zip(@columns, values))
    {covers, row} = Map.pop!(row, :covers)
    Map.put(row, :outdated, is_binary(row.text) and covers < row.turn_at)
  end
end
