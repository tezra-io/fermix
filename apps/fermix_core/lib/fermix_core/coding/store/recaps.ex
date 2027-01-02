defmodule FermixCore.Coding.Store.Recaps do
  @moduledoc """
  The recaps this computer owes its home, and what the home is told of the
  sessions they are of. A session is owed one once a turn of it ends, and is
  asked four quiet minutes later, so a session in use is never asked between
  two turns. What a session answered goes to the home as a change
  (`Store.Journal`), its settled lines only as they are new. Here stays what
  its next question carries: the last recap and the newest settled lines
  (`Coding.Recap.added/3`). It goes with the recaps it is of.

  Only a session with a turn since its project began keeping recaps, in a
  folder the owner approved, is owed one: the home names those projects
  (`{:projects, ...}`), each with how often it dropped this computer's recaps of
  it, and sessions from before are left alone. Another count says that it did so
  since, so what is here of them goes. Nothing here moves a session's own row.

  A session that is a run's is owed none until its owner writes in it
  (`OneShot.its_session/0`): the chat or the job it is from is told how it went.

  An ask is counted as it is handed out (`{:claim, ...}`), so one the engine
  never heard back from is a try like any other. The second is the last until
  the session's next turn, however it ended. While one is out the session is
  handed out to no other, though a turn of it ends meanwhile, and one that ran
  out of time leaves it alone for hours, whatever turns it has (`not_before`).
  Why it ran out of time is not known: a slow line, once, costs a session those
  hours just as an answer too long does.

  A CLI that can't give recaps is noted with its agent's sources, by what tells
  it from the CLI an update brings. A harness with no way to ask a copy of a session
  (`c:FermixCore.Coding.Harness.aside/2`) owes none: the home is told how its
  sessions stand, turn by turn, and nothing is asked for.
  """
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Recap
  alias FermixCore.Coding.Store.Journal
  alias FermixCore.Coding.Store.OneShot
  alias FermixCore.StoreSql, as: DB

  # Short of the five minutes for which a provider may hold a session: an ask
  # that comes after them pays for reading all of it again.
  @quiet_s 240
  @retry_s 300
  # How long an ask may take, its CLI's start and end with it. One that is not
  # heard back from by then is lost.
  @asking_s 900
  # A session that ran out of time, for whatever reason, may do so again, and each
  # ask is paid for: at most four a day.
  @rest_s 21_600
  # The furthest the time the home has of a session at work falls behind.
  @told_s 300
  @tries 2
  # The most projects one home keeps recaps of on one computer.
  @projects 500

  @type job :: %{
          task_id: String.t(),
          home: String.t(),
          owner: String.t(),
          agent: String.t(),
          native_id: String.t(),
          source_path: String.t() | nil,
          cwd: String.t(),
          root: String.t(),
          model: String.t() | nil,
          holder: String.t(),
          turn_at: integer(),
          outcome: String.t() | nil,
          attempts: pos_integer(),
          quiet_s: integer(),
          last: String.t() | nil
        }

  # Only one whose agent has a session of its own can be asked, and whose harness can ask
  # a copy of it.
  @asked_at """
  CASE WHEN h.native_id IS NOT NULL AND h.vendor IN (SELECT value FROM json_each(?4))
    THEN ?2+#{@quiet_s} END
  """

  @one "FROM coding_recaps WHERE task_id=?"

  # A session the home is told of: its folder approved, its project keeping
  # recaps, and none that is a run's.
  defp sessions do
    """
      FROM coding_tasks t JOIN coding_threads h ON h.thread_id=t.primary_thread
        AND NOT #{OneShot.its_session()}
      JOIN coding_project_roots r ON r.home=t.home AND r.owner=t.owner AND r.folder_id=t.folder_id
        AND r.approved=1
      JOIN coding_recap_projects p ON p.home=t.home AND p.owner=t.owner
        AND p.project_id=t.project_id
    """
  end

  @doc "How long an ask may take, in seconds, before its session can be handed out again."
  @spec asking_s() :: pos_integer()
  def asking_s, do: @asking_s

  @doc "The most projects one `{:projects, ...}` names."
  @spec max_projects() :: pos_integer()
  def max_projects, do: @projects

  @doc """
  A turn of session `id` ended at `at` with `outcome`, nil when only its
  session's file said so. Runs inside the caller's transaction.

  The home is told when nothing was owed before, and while one is, which is
  while the session works on, once in each five minutes of the clock, so the
  time it lists the session by is never further behind.
  """
  @spec ended(term(), String.t(), integer(), String.t() | nil) :: :ok | {:error, term()}
  def ended(conn, id, at, outcome)
      when is_binary(id) and is_integer(at) and (is_binary(outcome) or is_nil(outcome)) do
    sql = """
    INSERT INTO coding_recaps(task_id,turn_at,outcome,due)
      SELECT t.task_id,?2,?3,#{@asked_at} #{sessions()} WHERE t.task_id=?1 AND ?2>=p.since
    ON CONFLICT(task_id) DO UPDATE SET turn_at=MAX(turn_at,excluded.turn_at),
      outcome=excluded.outcome,due=excluded.due+MAX(turn_at-excluded.turn_at,0),attempts=0
    """

    with {:ok, before} <- owed(conn, id),
         {:ok, 1} <- DB.execute_changes(conn, sql, [id, at, outcome, can_be_asked()]),
         true <- is_nil(before) or div(at, @told_s) > div(before, @told_s) do
      tell(conn, id, %{})
    else
      {:ok, 0} -> :ok
      false -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp can_be_asked do
    Jason.encode!(for h <- Harnesses.all(), Harnesses.can?(h.name(), :aside), do: h.name())
  end

  @doc """
  A turn of session `id` began, so its recap waits for that turn's end. The
  home hears of it at once, with no outcome yet: a turn can run, or wait for
  the owner, for long before it ends.
  """
  @spec began(term(), String.t()) :: :ok | {:error, term()}
  def began(conn, id) when is_binary(id) do
    sql = """
    INSERT INTO coding_recaps(task_id,turn_at) SELECT t.task_id,MAX(v.started_at) #{sessions()}
      JOIN coding_turns v ON v.task_id=t.task_id AND v.ended_at IS NULL
      WHERE t.task_id=? AND v.started_at>=p.since GROUP BY t.task_id
    ON CONFLICT(task_id) DO UPDATE SET turn_at=MAX(turn_at,excluded.turn_at),outcome=NULL,due=NULL
    """

    case DB.execute_changes(conn, sql, [id]) do
      {:ok, 1} -> tell(conn, id, %{})
      {:ok, 0} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "How session `id`'s last turn ended became known after it was marked."
  @spec learned(term(), String.t(), String.t()) :: :ok | {:error, term()}
  def learned(conn, id, outcome) when is_binary(id) and is_binary(outcome) do
    sql = "UPDATE coding_recaps SET outcome=?2 WHERE task_id=?1 AND outcome IS NOT ?2"

    case DB.execute_changes(conn, sql, [id, outcome]) do
      {:ok, 1} -> tell(conn, id, %{})
      {:ok, 0} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "The owner filed session `id` under another project, or under none."
  @spec moved(term(), String.t()) :: :ok | {:error, term()}
  def moved(conn, id) when is_binary(id) do
    sql = """
    DELETE FROM coding_recaps WHERE task_id=?1 AND NOT EXISTS (SELECT 1 #{sessions()} WHERE t.task_id=?1)
    """

    with {:ok, true} <- kept?(conn, id),
         :ok <- tell(conn, id, %{}) do
      DB.execute(conn, sql, [id])
    else
      {:ok, false} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "The owner took back access to these folders: their sessions' recaps go, at the home too."
  @spec withdrawn(term(), map(), [String.t()]) :: :ok | {:error, term()}
  def withdrawn(conn, s, folders) when is_map(s) and is_list(folders) do
    sql = """
    SELECT c.task_id FROM coding_recaps c JOIN coding_tasks t USING(task_id)
    WHERE t.home=? AND t.owner=? AND t.folder_id IN (SELECT value FROM json_each(?))
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [s.home, s.owner, Jason.encode!(folders)]) do
      Enum.reduce_while(rows, :ok, fn [id], :ok -> step(withdraw(conn, id)) end)
    end
  end

  defp step(:ok), do: {:cont, :ok}
  defp step({:error, reason}), do: {:halt, {:error, reason}}

  defp withdraw(conn, id) do
    with :ok <- tell(conn, id, %{project_id: nil}),
         do: DB.execute(conn, "DELETE FROM coding_recaps WHERE task_id=?", [id])
  end

  @doc "Runs `op` at `now`, the store's clock."
  @spec execute(term(), tuple(), integer()) :: {:ok, term()} | {:error, term()}
  def execute(conn, {:projects, s, drops}, now)
      when is_map(s) and is_map(drops) and map_size(drops) <= @projects and is_integer(now) do
    DB.in_transaction(conn, fn -> projects(conn, s, Jason.encode!(drops), now) end)
  end

  def execute(conn, {:claim, limit}, now),
    do: execute(conn, {:claim, limit, %{agents: [], asked: []}}, now)

  # What stays as it is: the sessions of these `agents`, and those still `asked`.
  # Their hold is a time of day, which goes on while a computer sleeps, and an
  # ask's own time does not.
  def execute(conn, {:claim, limit, %{agents: agents, asked: asked}}, now)
      when limit in 1..10 and is_list(agents) and is_list(asked) and is_integer(now) do
    left = Enum.map([agents, asked], &Jason.encode!/1)
    DB.in_transaction(conn, fn -> claim(conn, limit, left, now) end)
  end

  # The agents whose CLI can't give a recap, each with that CLI.
  def execute(conn, :unable, _now) do
    sql = "SELECT DISTINCT vendor,no_recaps FROM coding_sources WHERE no_recaps IS NOT NULL"

    with {:ok, rows} <- DB.query_all(conn, sql, []), do: {:ok, Enum.map(rows, &List.to_tuple/1)}
  end

  def execute(conn, {:unable, agent, cli}, _now) when is_binary(cli),
    do: if(Harnesses.member?(agent), do: unable(conn, agent, cli), else: {:error, :invalid_recap})

  # The session was not asked, for a reason that says nothing of it, such as
  # its agent still at work in its own terminal: the try is given back.
  def execute(conn, {:later, job}, now) when is_map(job) and is_integer(now),
    do: over(conn, job, nil, fn -> later(conn, job, now + @retry_s) end)

  def execute(conn, {:failed, job}, now) when is_map(job) and is_integer(now),
    do: over(conn, job, nil, fn -> failed(conn, job, now + @retry_s) end)

  def execute(conn, {:timed_out, job}, now) when is_map(job) and is_integer(now),
    do: over(conn, job, now + @rest_s, fn -> failed(conn, job, now + @rest_s) end)

  def execute(conn, {:answered, job, %{text: text} = answer}, now)
      when is_map(job) and is_binary(text) and is_integer(now),
      do: over(conn, job, nil, fn -> answered(conn, job, answer, now) end)

  def execute(_conn, _op, _now), do: {:error, :invalid_recap}

  defp unable(conn, agent, cli) do
    sql = "UPDATE coding_sources SET no_recaps=?2 WHERE vendor=?1 AND no_recaps IS NOT ?2"

    with {:ok, n} <- DB.execute_changes(conn, sql, [agent, cli]),
         do: {:ok, if(n == 0, do: :known, else: :noted)}
  end

  # A project keeps the time it was first named, until the home stops naming
  # it or names it with another count. What its sessions were owed, and what
  # is here of their recaps, goes with it, and the home drops its own.
  defp projects(conn, s, drops, now) do
    key = [s.home, s.owner]

    gone = """
    DELETE FROM coding_recap_projects WHERE home=?1 AND owner=?2
      AND NOT EXISTS (SELECT 1 FROM json_each(?3) WHERE key=project_id AND value=drops)
    """

    owed = """
    DELETE FROM coding_recaps WHERE task_id IN (SELECT t.task_id FROM coding_tasks t
      WHERE t.home=?1 AND t.owner=?2 AND NOT EXISTS (SELECT 1 FROM coding_recap_projects p
        WHERE p.home=t.home AND p.owner=t.owner AND p.project_id=t.project_id))
    """

    named = """
    INSERT OR IGNORE INTO coding_recap_projects(home,owner,project_id,drops,since)
      SELECT ?1,?2,key,value,?4 FROM json_each(?3)
    """

    with :ok <- DB.execute(conn, gone, key ++ [drops]),
         :ok <- DB.execute(conn, owed, key),
         :ok <- DB.execute(conn, named, key ++ [drops, now]),
         do: {:ok, :kept}
  end

  # Those last used come first, and never one a turn of Fermix's runs in, nor one
  # held back. One whose last try nobody reported on is asked no more: it may have
  # been answered, and paid for, each time.
  defp claim(conn, limit, [_agents, asked] = left, now) do
    lost = """
    UPDATE coding_recaps SET due=NULL
    WHERE due<=?1 AND attempts>=#{@tries} AND COALESCE(not_before,0)<=?1
      AND task_id NOT IN (SELECT value FROM json_each(?2))
    """

    sql = """
    SELECT t.task_id,t.home,t.owner,h.vendor,h.native_id,h.source_path,r.root,t.worktree_root,
      COALESCE((SELECT v.observed_model FROM coding_turns v WHERE v.task_id=t.task_id
        AND v.thread_id=h.thread_id ORDER BY v.seq DESC LIMIT 1),h.model),
      h.holder,c.turn_at,c.outcome,c.attempts+1,?1-c.turn_at,c.last
    #{sessions()} JOIN coding_recaps c ON c.task_id=t.task_id
    WHERE c.due<=?1 AND COALESCE(c.not_before,0)<=?1
      AND h.vendor NOT IN (SELECT value FROM json_each(?3))
      AND c.task_id NOT IN (SELECT value FROM json_each(?4))
      AND NOT EXISTS (SELECT 1 FROM coding_turns v WHERE v.task_id=t.task_id AND v.ended_at IS NULL)
    ORDER BY c.turn_at DESC,t.task_id LIMIT ?2
    """

    with :ok <- DB.execute(conn, lost, [now, asked]),
         {:ok, rows} <- DB.query_all(conn, sql, [now, limit | left]),
         jobs = Enum.map(rows, &job/1),
         :ok <- count(conn, Enum.map(jobs, & &1.task_id), now),
         do: {:ok, jobs}
  end

  defp job(row) do
    keys =
      ~w(task_id home owner agent native_id source_path cwd root model holder turn_at outcome
         attempts quiet_s last)a

    Map.new(Enum.zip(keys, row))
  end

  defp count(conn, ids, now) do
    sql = """
    UPDATE coding_recaps SET attempts=attempts+1,not_before=?1
    WHERE task_id IN (SELECT value FROM json_each(?2))
    """

    DB.execute(conn, sql, [now + @asking_s, Jason.encode!(ids)])
  end

  # An ask came back, whatever turns its session had meanwhile: the session is
  # held back `until` then, or no more, and `fun` keeps what came of the ask.
  defp over(conn, job, until, fun) do
    sql = "UPDATE coding_recaps SET not_before=?2 WHERE task_id=?1"

    DB.in_transaction(conn, fn ->
      with :ok <- DB.execute(conn, sql, [job.task_id, until]), do: fun.()
    end)
  end

  defp later(conn, job, due) do
    sql = """
    UPDATE coding_recaps SET due=?3,attempts=attempts-1
    WHERE task_id=?1 AND turn_at=?2 AND due IS NOT NULL
    """

    with {:ok, n} <- DB.execute_changes(conn, sql, [job.task_id, job.turn_at, due]),
         do: {:ok, if(n == 1, do: :waiting, else: :moved)}
  end

  defp failed(conn, job, due) do
    sql = """
    UPDATE coding_recaps SET due=CASE WHEN attempts<#{@tries} THEN ?3 END
    WHERE task_id=?1 AND turn_at=?2 AND due IS NOT NULL RETURNING due
    """

    case DB.query_all(conn, sql, [job.task_id, job.turn_at, due]) do
      {:ok, [[nil]]} -> {:ok, :given_up}
      {:ok, [[_due]]} -> {:ok, :retry}
      {:ok, []} -> {:ok, :moved}
      {:error, reason} -> {:error, reason}
    end
  end

  defp answered(conn, job, answer, now) do
    with {:ok, [[kept]]} <- DB.query_all(conn, "SELECT last #{@one}", [job.task_id]),
         {:ok, last} <- Recap.from_kept(kept),
         {last, new} = Recap.added(last, answer, now),
         :ok <- keep(conn, job, answer.outcome, Recap.to_kept(last)),
         :ok <- tell(conn, job.task_id, told(job, answer, new, now)) do
      {:ok, :told}
    else
      {:ok, []} -> {:ok, :gone}
      {:error, reason} -> {:error, reason}
    end
  end

  defp keep(conn, job, outcome, last) do
    sql = """
    UPDATE coding_recaps SET due=CASE WHEN turn_at=?2 THEN NULL ELSE due END,
      attempts=CASE WHEN turn_at=?2 THEN 0 ELSE attempts END,
      outcome=CASE WHEN turn_at=?2 THEN ?3 ELSE outcome END,last=?4
    WHERE task_id=?1
    """

    DB.execute(conn, sql, [job.task_id, job.turn_at, outcome, last])
  end

  defp told(job, answer, new, now) do
    %{
      branch: answer.branch,
      text: answer.text,
      next_step: answer.next_step,
      made_at: now,
      covers: job.turn_at
    }
    |> Map.merge(if new == [], do: %{}, else: %{settled: new})
  end

  # The turn a recap is owed for, nil when none is.
  defp owed(conn, id) do
    case DB.query_all(conn, "SELECT turn_at #{@one} AND due IS NOT NULL", [id]) do
      {:ok, [[at]]} -> {:ok, at}
      {:ok, []} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  defp kept?(conn, id) do
    with {:ok, rows} <- DB.query_all(conn, "SELECT 1 #{@one}", [id]),
         do: {:ok, rows != []}
  end

  # What the home is told of a session: when it was last used, how that turn
  # ended, its title and project, how often the home had dropped this
  # computer's recaps of that project, and with an answer the recap and the
  # turn it covers. The home keeps the recap it has when a change brings none,
  # and takes none in from before it last dropped them.
  defp tell(conn, id, told) do
    sql = """
    SELECT t.home,t.owner,t.revision,h.vendor,c.turn_at,c.outcome,t.title,t.project_id,p.drops
    FROM coding_recaps c JOIN coding_tasks t USING(task_id)
    JOIN coding_threads h ON h.thread_id=t.primary_thread
    LEFT JOIN coding_recap_projects p
      ON p.home=t.home AND p.owner=t.owner AND p.project_id=t.project_id
    WHERE c.task_id=?
    """

    with {:ok, [[home, owner, revision, agent, at, outcome, title, project, drops]]} <-
           DB.query_all(conn, sql, [id]),
         facts = %{title: title, project_id: project, drops: drops},
         {:ok, recap} <- Jason.encode(Map.merge(facts, told)),
         {:ok, _event} <-
           Journal.append(conn, %{
             home: home,
             owner: owner,
             kind: "recap",
             task_id: id,
             turn_id: nil,
             subject: "recap",
             revision: revision,
             outcome: outcome,
             agent: agent,
             at: at,
             recap: recap
           }) do
      :ok
    else
      {:ok, []} -> {:error, :unknown_recap}
      {:error, reason} -> {:error, reason}
    end
  end
end
