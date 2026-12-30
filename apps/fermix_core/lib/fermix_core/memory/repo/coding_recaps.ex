defmodule FermixCore.Memory.Repo.CodingRecaps do
  @moduledoc """
  The recaps the home keeps of its projects' sessions, one a session, taken
  in from the changes each computer sends (`Coding.Store.Recaps`). It keeps
  them while the project does: a project switched off, removed, or no longer
  on that computer keeps none, whatever is still on its way (the triggers of
  `Store.Schema.project_status/0`).

  The next recap replaces what one says. The lines it settled stay beside it
  and are only added to (`Store.Schema.settled/0`), up to `@lines` of a session:
  past that the oldest go, which its count still tells of.
  """
  alias FermixCore.Coding.Recap
  alias FermixCore.StoreSql, as: DB

  # The most settled lines kept of one session. Only one that ran away has
  # more: a session worked on for weeks brings some hundreds.
  @lines 5_000
  # How many of them stand with its recap, the newest.
  @newest 5
  @one "home=?1 AND owner=?2 AND executor_id=?3 AND task_id=?4"
  # What a project `p` is asked for by: its name, or the start of its ID where
  # another has that name too.
  @called """
  CASE WHEN (SELECT COUNT(*) FROM coding_projects o WHERE o.home=p.home AND o.owner=p.owner
    AND o.label=p.label COLLATE NOCASE)=1 THEN p.label ELSE substr(p.project_id,1,8) END
  """
  # How often the recaps computer `?4` brought of a project `p` were dropped.
  @drops """
  COALESCE((SELECT d.drops FROM coding_recap_drops d WHERE d.home=p.home AND d.owner=p.owner
    AND d.project_id=p.project_id AND d.executor_id=?4),0)
  """
  @places 1..9_007_199_254_740_991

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
         {:ok, kept} <- kept?(conn, executor, e, recap) do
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

  # One from before the home last dropped that computer's recaps of the project
  # is not taken in, however late it comes.
  defp kept?(conn, executor, e, %{project_id: project, drops: drops}) do
    sql = """
    SELECT 1 FROM coding_projects p WHERE p.home=?1 AND p.owner=?2 AND p.project_id=?3 AND p.recaps=1
      AND #{@drops}=?5 AND EXISTS (SELECT 1 FROM json_each(p.destinations) WHERE json_extract(value,'$.executor_id')=?4)
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [e.home, e.owner, project, executor, drops]),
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
    UPDATE coding_recaps SET text=?5,next_step=?6,branch=?7,made_at=?8,covers=?9,settled=settled+?10
    WHERE #{@one}
    """

    new = length(recap.settled)
    answer = [text, recap.next_step, recap.branch, recap.made_at, recap.covers, new]
    with :ok <- DB.execute(conn, sql, key ++ answer), do: settled(conn, key, recap)
  end

  defp answered(_conn, _key, _no_answer), do: :ok

  defp settled(_conn, _key, %{settled: []}), do: :ok

  defp settled(conn, key, %{settled: lines, made_at: at}) do
    added = """
    INSERT INTO coding_settled(home,owner,executor_id,task_id,at,text)
      SELECT ?1,?2,?3,?4,?5,value FROM json_each(?6) ORDER BY key
    """

    over = """
    DELETE FROM coding_settled WHERE line<=(SELECT line FROM coding_settled WHERE #{@one}
      ORDER BY line DESC LIMIT 1 OFFSET #{@lines}) AND #{@one}
    """

    with :ok <- DB.execute(conn, added, key ++ [at, Jason.encode!(lines)]),
         do: DB.execute(conn, over, key)
  end

  @spec execute(term(), tuple()) :: {:ok, term()} | {:error, term()}
  def execute(conn, {:keeping, s, limit}) when is_map(s) and is_integer(limit) do
    sql = """
    SELECT project_id,#{@drops} FROM coding_projects p WHERE p.home=?1 AND p.owner=?2
      AND p.recaps=1
      AND EXISTS (SELECT 1 FROM json_each(p.destinations) WHERE json_extract(value,'$.executor_id')=?4)
    ORDER BY project_id LIMIT ?3
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [s.home, s.owner, limit, s.executor_id]),
         do: {:ok, Enum.map(rows, &List.to_tuple/1)}
  end

  # The projects after the place `from`, the one worked on last first, each
  # with how many sessions it keeps and the one last used.
  def execute(conn, {:projects, who, from, limit}) when is_map(who) and limit in 1..50 do
    [at, label, id] = from || [nil, nil, nil]
    worked = "COALESCE(c.turn_at,-1)"

    sql = """
    SELECT p.project_id,p.label,#{@called},p.recaps,
      (SELECT COUNT(*) FROM coding_recaps n WHERE n.home=p.home AND n.owner=p.owner
        AND n.project_id=p.project_id),#{columns()}
    FROM coding_projects p LEFT JOIN coding_recaps c ON c.rowid=(
      SELECT l.rowid FROM coding_recaps l WHERE l.home=p.home AND l.owner=p.owner
        AND l.project_id=p.project_id ORDER BY l.turn_at DESC,l.task_id LIMIT 1)
    WHERE p.home=?1 AND p.owner=?2
      AND (?3 IS NULL OR #{worked}<?3 OR (#{worked}=?3 AND (p.label,p.project_id)>(?4,?5)))
    ORDER BY #{worked} DESC,p.label,p.project_id LIMIT ?6
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [who.home, who.owner, at, label, id, limit + 1]) do
      {:ok,
       %{projects: rows |> Enum.take(limit) |> Enum.map(&project/1), more: length(rows) > limit}}
    end
  end

  # Every project `owner` has in this home by ID and name, the one worked on
  # last first, each with its place in `{:projects, …}`.
  def execute(conn, {:labels, owner}) when is_binary(owner) do
    sql = """
    SELECT COALESCE(MAX(c.turn_at),-1) worked,p.label,p.project_id,#{@called}
    FROM coding_projects p LEFT JOIN coding_recaps c
      ON c.home=p.home AND c.owner=p.owner AND c.project_id=p.project_id
    WHERE p.home=(SELECT home FROM coding_home) AND p.owner=?
    GROUP BY p.project_id ORDER BY worked DESC,p.label,p.project_id
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [owner]) do
      {:ok,
       for(
         [at, label, id, called] <- rows,
         do: %{project_id: id, label: label, called: called, place: [at, label, id]}
       )}
    end
  end

  # One project's sessions, the last used first, after the place `from`.
  def execute(conn, {:sessions, who, id, from, limit})
      when is_map(who) and is_binary(id) and limit in 1..50 do
    [at, executor, task] = from || [nil, nil, nil]

    sql = """
    SELECT #{columns()} FROM coding_recaps c
    WHERE c.home=?1 AND c.owner=?2 AND c.project_id=?3
      AND (?4 IS NULL OR c.turn_at<?4 OR (c.turn_at=?4 AND (c.executor_id,c.task_id)>(?5,?6)))
    ORDER BY c.turn_at DESC,c.executor_id,c.task_id LIMIT ?7
    """

    args = [who.home, who.owner, id, at, executor, task, limit + 1]

    with {:ok, rows} <- DB.query_all(conn, sql, args),
         do:
           {:ok,
            %{
              sessions: rows |> Enum.take(limit) |> Enum.map(&session/1),
              more: length(rows) > limit
            }}
  end

  # The sessions of these projects used since then, the last used first: up to
  # `each` of a project, every one with how many its project has.
  def execute(conn, {:since, who, ids, at, each})
      when is_map(who) and is_list(ids) and is_integer(at) and each in 1..50 do
    sql = """
    SELECT c.project_id,n.used,#{columns()} FROM (
      SELECT home,owner,executor_id,task_id,COUNT(*) OVER (PARTITION BY project_id) used,
        ROW_NUMBER() OVER (PARTITION BY project_id ORDER BY turn_at DESC,executor_id,task_id) place
      FROM coding_recaps WHERE home=?1 AND owner=?2 AND turn_at>=?3
        AND project_id IN (SELECT value FROM json_each(?4))) n
    JOIN coding_recaps c USING (home,owner,executor_id,task_id)
    WHERE n.place<=?5 ORDER BY c.turn_at DESC,c.executor_id,c.task_id
    """

    with {:ok, rows} <-
           DB.query_all(conn, sql, [who.home, who.owner, at, Jason.encode!(ids), each]) do
      {:ok,
       for([id, used | row] <- rows, do: Map.merge(session(row), %{project_id: id, used: used}))}
    end
  end

  # The sessions whose ID begins with `start`, each with its project.
  def execute(conn, {:starting, who, start, limit})
      when is_map(who) and is_binary(start) and limit in 1..50 do
    sql = """
    SELECT c.project_id,p.label,#{@called},#{columns()} FROM coding_recaps c JOIN coding_projects p
      ON p.home=c.home AND p.owner=c.owner AND p.project_id=c.project_id
    WHERE c.home=?1 AND c.owner=?2 AND substr(c.task_id,1,length(?3))=?3
    ORDER BY c.turn_at DESC,c.executor_id,c.task_id LIMIT ?4
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [who.home, who.owner, start, limit + 1]) do
      sessions =
        for [id, label, called | row] <- Enum.take(rows, limit),
            do: Map.merge(session(row), %{project_id: id, label: label, called: called})

      {:ok, %{sessions: sessions, more: length(rows) > limit}}
    end
  end

  # What came out of one session, the newest line first, before the line
  # `from`: how many lines its recaps brought in all, and how many of them are
  # kept no longer.
  def execute(conn, {:settled, who, executor, task, from, limit})
      when is_map(who) and is_binary(executor) and is_binary(task) and
             (is_nil(from) or from in @places) and limit in 1..200 do
    session = """
    SELECT settled,settled-(SELECT COUNT(*) FROM coding_settled WHERE #{@one})
    FROM coding_recaps WHERE #{@one}
    """

    lines = """
    SELECT line,at,text FROM coding_settled WHERE #{@one} AND (?5 IS NULL OR line<?5)
    ORDER BY line DESC LIMIT ?6
    """

    key = [who.home, who.owner, executor, task]

    with {:ok, [[total, gone]]} <- DB.query_all(conn, session, key),
         {:ok, rows} <- DB.query_all(conn, lines, key ++ [from, limit + 1]) do
      shown = rows |> Enum.take(limit) |> Enum.map(&line/1)
      {:ok, %{settled: shown, total: total, gone: gone, more: length(rows) > limit}}
    else
      {:ok, []} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  def execute(_conn, _op), do: {:error, :invalid_recap}

  @columns ~w(executor_id task_id title agent branch turn_at outcome text next_step made_at covers
              settled)a

  # A session's columns, and its newest settled lines as JSON.
  defp columns do
    newest = """
    (SELECT json_group_array(json_array(line,at,text)) FROM (SELECT line,at,text
      FROM coding_settled x WHERE x.home=c.home AND x.owner=c.owner
        AND x.executor_id=c.executor_id AND x.task_id=c.task_id
      ORDER BY line DESC LIMIT #{@newest}))
    """

    Enum.map_join(@columns, ",", &"c.#{&1}") <> "," <> newest
  end

  defp project([id, label, called, recaps, sessions | last]) do
    %{
      project_id: id,
      label: label,
      called: called,
      recaps: recaps == 1,
      sessions: sessions,
      last: if(hd(last), do: session(last))
    }
  end

  # A recap is out of date while the last turn is newer than the one it covers.
  defp session(values) do
    {columns, [newest]} = Enum.split(values, length(@columns))
    row = Map.new(Enum.zip(@columns, columns))
    {covers, row} = Map.pop!(row, :covers)
    {total, row} = Map.pop!(row, :settled)

    Map.merge(row, %{
      place: [row.turn_at, row.executor_id, row.task_id],
      outdated: is_binary(row.text) and covers < row.turn_at,
      settled: newest |> Jason.decode!() |> Enum.map(&line/1),
      settled_total: total
    })
  end

  defp line([line, at, text]), do: %{line: line, at: at, text: text}
end
