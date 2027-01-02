defmodule FermixCore.Coding.Store.Inventory do
  @moduledoc false
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Journal
  alias FermixCore.Coding.Store.Messages
  alias FermixCore.Coding.Store.Pages
  alias FermixCore.Coding.Store.Recaps
  alias FermixCore.Coding.Store.Segments
  alias FermixCore.StoreSql, as: DB

  # A folder that is gone, not a path, or one Code never opens (the home
  # folder, Fermix's own) has no grant. Any other refusal, such as a
  # permission error or a damaged repository, is the computer failing to
  # read it, and the next look tries again.
  @gone [:folder_unavailable, :protected_root, :invalid_folder]
  # The longest Fermix waits for a process it closes to end (`Execution`).
  @close_s 30
  # A session Fermix keeps loaded after its turn is Fermix's until it
  # unloads, its next turn's start included, and one whose writer is fenced
  # until the fence check proves its process gone: its own process is what
  # another app's list or a read sees.
  @held """
  SELECT 1 FROM coding_reservations g WHERE g.holder=coding_threads.thread_id
    AND (g.state IN ('idle','releasing','fenced') OR g.process_group IS NOT NULL)
  """
  # The latest native turn Fermix is known to have run on a thread. A turn
  # has none until its CLI answers.
  @own_turn """
  SELECT native_turn FROM coding_turns WHERE task_id=coding_threads.task_id
    AND thread_id=coding_threads.thread_id AND intent!='external' AND native_turn IS NOT NULL
    ORDER BY seq DESC LIMIT 1
  """
  # The latest native turn known on a thread, whoever ran it.
  @last_turn """
  SELECT native_turn FROM coding_turns WHERE task_id=coding_threads.task_id
    AND thread_id=coding_threads.thread_id AND native_turn IS NOT NULL ORDER BY seq DESC LIMIT 1
  """
  @at_rest "NOT EXISTS (SELECT 1 FROM coding_turns r WHERE r.task_id=t.task_id AND r.ended_at IS NULL)"
  @title "CASE WHEN named=1 THEN title ELSE COALESCE(?1,title) END"
  @archived "CASE WHEN membership='discovered' THEN ?3 ELSE archived END"

  @doc "The handle of a working directory no grant can cover: gone, or one Code never opens."
  @spec unavailable(String.t()) :: String.t()
  def unavailable(cwd) when is_binary(cwd), do: Protocol.digest(%{missing: cwd})

  @doc "The handle of a working directory the computer could not read when it last looked."
  @spec unreadable(String.t()) :: String.t()
  def unreadable(cwd) when is_binary(cwd), do: Protocol.digest(%{unreadable: cwd})

  @doc "The handle a session takes for its working directory when `Executor.Folders.folder/3` refuses it."
  @spec refused(String.t(), term()) :: String.t()
  def refused(cwd, reason) when is_binary(cwd) and reason in @gone, do: unavailable(cwd)
  def refused(cwd, _reason) when is_binary(cwd), do: unreadable(cwd)

  @doc "Whether a handle is one `refused/2` gave for this working directory."
  @spec refused?(String.t(), String.t()) :: boolean()
  def refused?(id, cwd) when is_binary(id) and is_binary(cwd),
    do: id in [unavailable(cwd), unreadable(cwd)]

  @doc """
  Records provider rows observed at `now`, the store's clock, which a row's
  minute of another app's writes is read against.
  """
  @spec merge(term(), map(), list(), integer()) :: {:ok, non_neg_integer()} | {:error, term()}
  def merge(conn, s, rows, now)
      when is_map(s) and is_list(rows) and length(rows) <= 50 and is_integer(now) do
    Enum.reduce_while(rows, {:ok, 0}, fn row, {:ok, n} ->
      case merge_row(conn, s, row, now) do
        {:ok, count} -> {:cont, {:ok, n + count}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp merge_row(conn, s, row, now) do
    with {:ok, n} <- observe(conn, s, row, now),
         :ok <- mark(conn, s, row),
         :ok <- earlier(conn, s, Map.get(row, :earlier, [])),
         do: {:ok, n}
  end

  # The files a session went on from, which its agent never writes again.
  defp earlier(conn, s, files) do
    Enum.reduce_while(files, :ok, fn {path, stamp}, :ok ->
      case mark(conn, s, %{source_path: path, stamp: stamp}) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @spec mark(term(), map(), map()) :: :ok | {:error, term()}
  def mark(conn, s, %{source_path: path, stamp: stamp})
      when is_binary(path) and is_binary(stamp) do
    sql = """
    INSERT INTO coding_file_marks(home,owner,vendor,file_path,stamp)
    VALUES(?,?,?,?,?) ON CONFLICT(home,owner,vendor,file_path)
    DO UPDATE SET stamp=excluded.stamp WHERE stamp!=excluded.stamp
    """

    DB.execute(conn, sql, [s.home, s.owner, s.vendor, path, stamp])
  end

  def mark(_conn, _s, _row), do: :ok

  defp observe(conn, s, %{native_id: id, updated_at: at, source: source} = row, now)
       when is_binary(id) and byte_size(id) in 1..256 and is_integer(at) and is_binary(source) do
    if is_nil(row[:parent_id]) and Harnesses.origin(s.vendor, source) == :helper,
      do: withdraw(conn, s, id),
      else: record(conn, s, row, now)
  end

  defp observe(_conn, _s, _row, _now), do: {:error, :invalid_session}

  defp record(conn, s, %{native_id: id, updated_at: at} = row, now) do
    case status(conn, s, id) do
      {:ok, :suppressed} ->
        {:ok, 0}

      # A time that is only a hint still places a session in the list as it is found,
      # for want of a better one, though never after now.
      {:ok, :new} ->
        row = dated(s, row, nil)
        create(conn, s, row, row.updated_at || min(at, now))

      {:ok, {:known, task, thread, fingerprint, role, last}} ->
        refresh(conn, s, dated(s, row, last), task, thread, fingerprint, role, now)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Where the time a harness lists is only a hint (`t:FermixCore.Coding.Harness.source/0`),
  # a look is as old as the `last` one, nil for a session first seen. So it moves no row,
  # opens no minute of another app's writes and ends no work a recap is owed for.
  defp dated(s, row, last) do
    case Harnesses.source(s.vendor) do
      %{time_trusted: false} -> row |> Map.delete(:written_at) |> Map.put(:updated_at, last)
      _trusted -> row
    end
  end

  defp status(conn, s, id) do
    sql = """
    SELECT NULL,NULL,NULL,NULL,NULL FROM coding_suppressed
      WHERE home=?1 AND owner=?2 AND vendor=?3 AND native_id=?4
    UNION ALL SELECT t.task_id,h.thread_id,h.fingerprint,h.role,h.observed_at
      FROM coding_threads h JOIN coding_tasks t ON t.task_id=h.task_id
      WHERE t.home=?1 AND t.owner=?2 AND h.vendor=?3 AND h.native_id=?4 LIMIT 1
    """

    case DB.query_all(conn, sql, [s.home, s.owner, s.vendor, id]) do
      {:ok, []} -> {:ok, :new}
      {:ok, [[nil | _]]} -> {:ok, :suppressed}
      {:ok, [[task | known]]} -> {:ok, List.to_tuple([:known, task | known])}
      {:error, reason} -> {:error, reason}
    end
  end

  # A thread the vendor ran for a session, such as Codex's approval
  # reviewer, with no parent to sit under is not a session of its own.
  # Withdraw one listed before; never one Fermix has run a turn on.
  defp withdraw(conn, s, id) do
    sql = """
    SELECT t.task_id,t.revision FROM coding_tasks t JOIN coding_threads h ON h.thread_id=t.primary_thread
    WHERE t.home=? AND t.owner=? AND h.vendor=? AND h.native_id=?
      AND NOT EXISTS(SELECT 1 FROM coding_turns WHERE task_id=t.task_id AND intent!='external')
    """

    case DB.query_all(conn, sql, [s.home, s.owner, s.vendor, id]) do
      {:ok, []} ->
        {:ok, 0}

      {:ok, [[task, revision]]} ->
        with {:ok, :forgotten} <- forget(conn, s, task, revision), do: {:ok, 1}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp create(conn, s, %{parent_id: parent} = row, placed) when is_binary(parent) do
    case status(conn, s, parent) do
      {:ok, :suppressed} -> {:ok, 0}
      {:ok, :new} -> pending_helper(conn, s, row, placed)
      {:ok, {:known, task, _, _, _, _}} -> add_helper(conn, s, row, task)
      {:error, reason} -> {:error, reason}
    end
  end

  defp create(conn, s, row, placed) do
    task = Protocol.id()
    thread = Protocol.id()

    with {:ok, handle, moved} <- folder(conn, s, row),
         :ok <- insert_task(conn, s, %{row | folder_id: handle}, {task, thread, placed}),
         :ok <- insert_thread(conn, s, row, task, thread, "primary"),
         :ok <- Segments.observe(conn, task, thread, row),
         :ok <- attach_helpers(conn, s, row.native_id, task),
         :ok <- worked(conn, row, task, "primary", nil) do
      {:ok, 1 + moved}
    end
  end

  @doc """
  Record a working folder once and answer the handle a session there takes,
  with how many sessions moved to it. A grant on a folder that contains it
  covers it at once. One path holds one handle: a folder found where a
  session's folder was refused (`refused/2`) takes that handle's
  place, with every session that had it, and a later refusal replaces an
  earlier one. A refusal never displaces a folder found before: an open
  checks the folder again.
  """
  @spec folder(term(), map(), map()) ::
          {:ok, String.t(), non_neg_integer()} | {:error, term()}
  def folder(conn, s, %{folder_id: id, cwd: cwd} = row) when is_binary(id) and is_binary(cwd) do
    sql = "SELECT folder_id FROM coding_project_roots WHERE home=? AND owner=? AND root=?"

    case DB.query_all(conn, sql, [s.home, s.owner, cwd]) do
      {:ok, []} -> with :ok <- insert_folder(conn, s, row), do: {:ok, id, 0}
      {:ok, [[^id]]} -> {:ok, id, 0}
      {:ok, [[held]]} -> settle_folder(conn, s, row, held)
      {:error, reason} -> {:error, reason}
    end
  end

  defp insert_folder(conn, s, %{folder_id: id, cwd: cwd} = row) do
    sql = """
    INSERT INTO coding_project_roots(home,owner,folder_id,project_id,root,revision,approved)
    SELECT ?1,?2,?3,?4,?5,1,EXISTS(SELECT 1 FROM coding_project_roots g
      WHERE g.home=?1 AND g.owner=?2 AND g.granted=1 AND substr(?5,1,length(g.root)+1)=g.root||'/')
    WHERE true ON CONFLICT(home,owner,folder_id) DO NOTHING
    """

    DB.execute(conn, sql, [s.home, s.owner, id, row[:project_id], cwd])
  end

  defp settle_folder(conn, s, %{folder_id: id, cwd: cwd} = row, held) do
    cond do
      refused?(held, cwd) -> replace_folder(conn, s, row, held)
      refused?(id, cwd) -> {:ok, held, 0}
      true -> {:error, :folder_conflict}
    end
  end

  defp replace_folder(conn, s, row, held) do
    roots = """
    UPDATE coding_project_roots SET folder_id=?4,project_id=?5,
      revision=CASE WHEN revision=1 AND approved=0 THEN 1 ELSE revision+1 END
    WHERE home=?1 AND owner=?2 AND folder_id=?3
    """

    tasks = """
    UPDATE coding_tasks SET folder_id=?4,project_id=?5,worktree_root=?6,revision=revision+1
    WHERE home=?1 AND owner=?2 AND folder_id=?3
    """

    key = [s.home, s.owner, held, row.folder_id, row[:project_id]]

    with :ok <- DB.execute(conn, roots, key),
         {:ok, moved} <- DB.execute_changes(conn, tasks, key ++ [row.root]),
         do: {:ok, row.folder_id, moved}
  end

  defp insert_task(conn, s, row, {task, thread, placed}) do
    sql = """
    INSERT INTO coding_tasks(task_id,home,owner,folder_id,worktree_root,title,primary_thread,
      project_id,membership,revision,archived,updated_at) VALUES(?,?,?,?,?,?,?,?,'discovered',1,?,?)
    """

    DB.execute(conn, sql, [
      task,
      s.home,
      s.owner,
      row.folder_id,
      row.root,
      title(row, s.vendor),
      thread,
      row[:project_id],
      bool(row[:archived]),
      placed
    ])
  end

  defp insert_thread(conn, s, row, task, thread, role) do
    sql = """
    INSERT INTO coding_threads(thread_id,task_id,vendor,native_id,role,model_provider,model,
      source,observed_at,holder,quiet,source_path,fingerprint)
    VALUES(?,?,?,?,?,?,?,CASE WHEN EXISTS (
      SELECT 1 FROM coding_runs WHERE vendor=? AND native_id=?
    ) THEN 'one_shot' ELSE ? END,?,?,?,?,?)
    """

    DB.execute(conn, sql, [
      thread,
      task,
      s.vendor,
      row.native_id,
      role,
      row[:model_provider],
      row[:model],
      s.vendor,
      row.native_id,
      row.source,
      row.updated_at,
      row[:holder] || "unknown",
      bool(row[:quiet]),
      row[:source_path],
      fingerprint(row)
    ])
  end

  # A session that waits for this one names it by its title.
  defp refresh(conn, s, row, task, thread, stamp, role, now) do
    Messages.naming(conn, task, fn ->
      with {:ok, prompted} <- prompt_title(conn, s, row, task, role),
           {:ok, n} <- changed(conn, s, row, task, thread, stamp, role, now),
           do: {:ok, prompted + n}
    end)
  end

  # A session listed before its first prompt was read, or before it had one,
  # takes that prompt's title in place of the stand-in, its file changed or
  # not.
  defp prompt_title(conn, s, %{prompt_title: title}, task, "primary") when is_binary(title) do
    sql = "UPDATE coding_tasks SET title=? WHERE task_id=? AND named=0 AND title=?"
    DB.execute_changes(conn, sql, [title, task, untitled(s.vendor)])
  end

  defp prompt_title(_conn, _s, _row, _task, _role), do: {:ok, 0}

  defp changed(conn, s, row, task, thread, stamp, role, now) do
    if stamp == fingerprint(row) do
      {:ok, 0}
    else
      with {:ok, homed} <- rehome(conn, s, row, task, role),
           {:ok, titled} <- own_title(conn, row, task, thread, role),
           {:ok, n} <- observed(conn, s, row, task, thread, role, now),
           do: {:ok, homed + titled + n}
    end
  end

  # What makes a row news of its session: where its title came from, when the
  # list that names its holder was read and its earlier files do not.
  defp fingerprint(row),
    do: Protocol.digest(Map.drop(row, [:prompt_title, :generated, :listed_at, :earlier]))

  defp observed(conn, s, row, task, thread, role, now) do
    with {:ok, before} <- shown(conn, task, thread, now),
         {:ok, own} <- own_observation(conn, row, thread) do
      if own == 1,
        do: ours(conn, row, {task, thread, role}, before, now),
        else: theirs(conn, s, row, {task, thread, role}, before, now)
    end
  end

  # Fermix's own write changes nothing its turn did not, but for one long
  # after the turn, which reads as another app's.
  defp ours(conn, row, {task, thread, role}, before, now) do
    with {:ok, freed} <- released(conn, row, task, thread),
         {:ok, current} <- shown(conn, task, thread, now) do
      if freed == 0 and role == "primary" and shows?(before, current),
        do: Pages.touch(conn, [task]),
        else: {:ok, freed}
    end
  end

  defp theirs(conn, s, row, {task, thread, role}, before, now) do
    with :ok <- update_thread(conn, s, row, thread),
         :ok <- Segments.observe(conn, task, thread, row),
         {:ok, current} <- shown(conn, task, thread, now),
         change = {moved?(before, current, row), time(before, current, row, now)},
         {:ok, n} <- update_task(conn, row, task, role, change),
         :ok <- worked(conn, row, task, role, before.at),
         do: {:ok, n}
  end

  # The time a look gives the row, and which rule gave it: none while work
  # goes on. Work only the agent's own list tells of starts as it is `found`,
  # since what the session's file last says can be from long before; any other
  # look, the last write.
  defp time(%{working: true}, %{working: true}, _row, _now), do: nil
  defp time(_before, %{working: true, written: false}, _row, now), do: {:found, now}
  defp time(_before, _current, row, _now), do: {:written, row.updated_at}

  # Another app's write first seen once its minute is over is the end of work
  # no one saw: the row takes its time.
  defp moved?(_before, %{outside: true, working: false, time: time}, %{updated_at: at})
       when at > time,
       do: true

  defp moved?(before, current, _row), do: shows?(before, current)

  # A row that read open elsewhere can outlive its minute until the lapse is
  # told (`Pages.lapse/3`), so a write that is no longer another app's moves it
  # whether or not its minute is over.
  defp shows?(before, current),
    do: before.values != current.values or (before.outside and not current.outside)

  # A session first seen where its folder was refused, such as on a volume
  # not mounted yet or behind a permission error, takes the folder a later
  # observation finds, or the later refusal. A folder once found is kept:
  # an open checks it again.
  defp rehome(conn, s, row, task, "primary") do
    sql = "SELECT folder_id,worktree_root FROM coding_tasks WHERE task_id=?"

    case DB.query_all(conn, sql, [task]) do
      {:ok, [[id, root]]} ->
        if refused?(id, root), do: move(conn, s, row, task), else: {:ok, 0}

      {:ok, []} ->
        {:error, :invalid_session}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp rehome(_conn, _s, _row, _task, _role), do: {:ok, 0}

  defp move(conn, s, row, task) do
    sql = """
    UPDATE coding_tasks SET folder_id=?2,worktree_root=?3,project_id=?4,revision=revision+1
    WHERE task_id=?1 AND folder_id!=?2
    """

    with {:ok, handle, moved} <- folder(conn, s, row),
         {:ok, n} <- DB.execute_changes(conn, sql, [task, handle, row.root, row[:project_id]]),
         do: {:ok, moved + n}
  end

  # The latest native turn is Fermix's own and the provider saw no process
  # holding the session, so a passive notice's doubt no longer applies; a
  # fenced writer's doubt stays until the fence check ends it.
  defp released(conn, %{holder: "idle"}, task, thread) do
    sql = """
    UPDATE coding_threads SET holder='idle'
    WHERE thread_id=? AND holder='unknown' AND NOT EXISTS (#{@held})
    """

    with {:ok, 1} <- DB.execute_changes(conn, sql, [thread]), do: bump(conn, task)
  end

  defp released(_conn, _row, _task, _thread), do: {:ok, 0}

  # The title the agent gave a session whose newest turn is Fermix's, which
  # it may write long after that turn. Only what the row shows changed, so
  # the session keeps its revision. One Claude Code made (`generated`) is the
  # agent answering Fermix, so its write, the first time one is seen or
  # whenever it says something new, is Fermix's own (`renamed_at`). In a
  # session another app holds, the title is that app's write (`own_write/3`).
  defp own_title(conn, %{title: title} = row, task, thread, "primary") when is_binary(title) do
    sql = """
    UPDATE coding_tasks SET title=?1,
      renamed_at=CASE WHEN ?2 THEN MAX(COALESCE(renamed_at,0),?3) ELSE renamed_at END
    WHERE task_id=?4 AND named=0 AND (title!=?1 OR (?2 AND renamed_at IS NULL))
      AND EXISTS (SELECT 1 FROM coding_threads WHERE thread_id=?5 AND #{own_write("?6", "?7", "?3", "?8")})
    """

    DB.execute_changes(conn, sql, [
      title,
      bool(row[:generated]),
      written_at(row),
      task,
      thread,
      row[:native_turn],
      row[:holder] || "unknown",
      row[:listed_at]
    ])
  end

  defp own_title(_conn, _row, _task, _thread, _role), do: {:ok, 0}

  # A watcher can see a provider's file before or after the driver's
  # terminal event. Only the driver owns its turn, policy and model. What a
  # close wrote leaves the time of the last write before it, so a minute of
  # another app's writes the row shows ends as any does.
  defp own_observation(conn, row, thread) do
    sql = """
    UPDATE coding_threads SET source_path=COALESCE(?1,source_path),fingerprint=?2,
      observed_at=CASE WHEN #{closing("?3")} THEN observed_at ELSE MAX(COALESCE(observed_at,0),?8) END
    WHERE thread_id=?4 AND #{own_write("?6", "?5", "?3", "?7")}
    """

    DB.execute_changes(conn, sql, [
      row[:source_path],
      fingerprint(row),
      written_at(row),
      thread,
      row[:holder] || "unknown",
      row[:native_turn],
      row[:listed_at],
      row.updated_at
    ])
  end

  # When the file was last written, which says whose write a look saw. A
  # Claude Code session's own time (`updated_at`) is that of the last record
  # a turn wrote: Claude Code writes others too, as it opens and closes one.
  defp written_at(row), do: Map.get(row, :written_at, row.updated_at)

  # Whether a look at a thread saw what Fermix's own turn or process wrote,
  # as SQL over the parameters that hold the look's latest native turn, its
  # holder, the file's time and when the list naming the holder was read.
  # The turn says so, however late the write. A look that names none, the end
  # of a long turn, says nothing of a new one: where the newest turn known is
  # Fermix's, the write is Fermix's as that turn ends. As Fermix closes its
  # process, a look that names no turn or only the last one known, whoever's,
  # saw no one ask for more, so the write is that close's. A look that names
  # a holder where Fermix's own process has or had the session saw that
  # process, as `update_thread/3` reads it too.
  defp own_write(turn, holder, at, listed) do
    tail = """
    SELECT 1 FROM coding_turns v WHERE v.task_id=coding_threads.task_id
      AND v.thread_id=coding_threads.thread_id AND v.intent!='external'
      AND v.seq=(SELECT MAX(seq) FROM coding_turns WHERE task_id=v.task_id AND thread_id=v.thread_id)
      AND (v.ended_at IS NULL OR #{at}<=v.ended_at+#{Pages.own_tail_s()})
    """

    """
    (holder='managed' OR (holder!='external' AND (#{holder}!='external' OR #{own_process(listed)})
      AND (#{turn}=(#{@own_turn}) OR (#{turn} IS NULL AND EXISTS (#{tail}))
        OR (#{closing(at)} AND (#{turn} IS NULL OR #{turn}=(#{@last_turn}))))))
    """
  end

  # Whether Fermix's own process is the holder a list read at `listed`
  # names: it has the session, or had it when the list was read, a rename's
  # CLI included (`renamed_at`).
  defp own_process(listed) do
    """
    (EXISTS (#{@held}) OR coding_threads.closed_at>=#{listed} OR EXISTS (SELECT 1 FROM coding_tasks n
      WHERE n.task_id=coding_threads.task_id AND n.renamed_at>=#{listed}))
    """
  end

  defp older_list(listed) do
    """
    EXISTS (SELECT 1 FROM coding_tasks n JOIN coding_sources o ON o.home=n.home AND o.owner=n.owner
      WHERE n.task_id=coding_threads.task_id AND o.vendor=coding_threads.vendor AND o.listed_at>#{listed})
    """
  end

  # Whether a file's time falls in the last close Fermix recorded, from its
  # start to a few seconds after the process was seen gone. That can be much
  # later than it went, at the next start or once a lost worker's group is
  # checked, so a close ends by itself.
  defp closing(at) do
    gone = "MIN(COALESCE(coding_threads.closed_at,#{at}),coding_threads.closing_at+#{@close_s})"
    "(#{at}>=coding_threads.closing_at AND #{at}<=#{gone}+#{Pages.own_tail_s()})"
  end

  # A read that names who holds the session moves the hold and whether the
  # other app works in it together; one that cannot tell keeps both, and
  # leaves a free session free where the write it saw is its CLI taking a name
  # Fermix gave it (`renamed_at`). Where a harness lists a session another process
  # has as free, as Codex does, its list ends no hold (`free_trusted` of
  # `t:FermixCore.Coding.Harness.source/0`): only the answer to who has it does
  # (`holders/5`). And a list older than the newest one taken in moves none.
  defp update_thread(conn, s, row, thread) do
    free? = match?(%{free_trusted: true}, Harnesses.source(s.vendor))

    named = """
    SELECT 1 FROM coding_tasks n WHERE n.task_id=coding_threads.task_id
      AND ?9<=n.renamed_at+#{Pages.own_tail_s()}
    """

    unsaid = "?2 IS NULL AND (holder='external' OR (holder='idle' AND EXISTS (#{named})))"
    unseen = "?2='idle' AND holder='external' AND NOT ?10"

    kept =
      "holder='managed' OR (#{unsaid}) OR (#{unseen}) OR #{own_process("?8")} OR #{older_list("?8")}"

    sql = """
    UPDATE coding_threads SET observed_at=?1,
      holder=CASE WHEN #{kept} THEN holder ELSE COALESCE(?2,'unknown') END,
      quiet=CASE WHEN #{kept} THEN quiet ELSE ?3 END,
      source_path=COALESCE(?4,source_path),fingerprint=?5,model=COALESCE(?6,model)
      WHERE thread_id=?7
    """

    DB.execute(conn, sql, [
      row.updated_at,
      row[:holder],
      bool(row[:quiet]),
      row[:source_path],
      fingerprint(row),
      row[:model],
      thread,
      row[:listed_at],
      written_at(row),
      bool(free?)
    ])
  end

  # When a session was last worked in, as the last look had it, its row's time
  # and what that row shows besides its title and archive (`values`): its hold,
  # model, the minute of another app's writes, unless a turn Fermix runs stands
  # before it, and its turns. A growth that changes none of these keeps the
  # thread current and no revision. `working` is whether another app is at work
  # there.
  defp shown(conn, task, thread, now) do
    sql = """
    SELECT h.observed_at,t.updated_at,#{@at_rest} AND (#{Pages.outside()}),#{Pages.working()},#{Pages.written()},
      #{@at_rest} AND (#{Pages.written()}),h.holder,h.quiet,h.model,
      (SELECT MAX(seq) FROM coding_turns WHERE task_id=t.task_id),
      (SELECT native_turn IS NOT NULL FROM coding_turns WHERE task_id=t.task_id ORDER BY seq DESC LIMIT 1),
      (SELECT observed_model FROM coding_turns WHERE task_id=t.task_id ORDER BY seq DESC LIMIT 1)
    FROM coding_tasks t JOIN coding_threads h ON h.thread_id=?3 WHERE t.task_id=?2
    """

    case DB.query_all(conn, sql, [now, task, thread]) do
      {:ok, [[at, time, outside, working, written | values]]} ->
        view = %{at: at, time: time, outside: outside == 1, working: working == 1}
        {:ok, Map.merge(view, %{written: written == 1, values: values})}

      {:ok, []} ->
        {:error, :invalid_session}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The row moves when what it shows does, its title or archive included.
  # Its time is when the work there last started or ended: `at` is nil for a
  # session that was at work and still is, which keeps it however much it
  # grows, and the end of that work (`Pages.lapse/3`, `Pages.held/3`) brings it
  # to the last write. The CLI's own write of a name Fermix gave it, or of a
  # title it made for a session Fermix runs (`renamed_at`), moves no time.
  defp update_task(conn, row, task, "primary", {moved, time}) do
    {rule, at} = time || {nil, nil}

    kept =
      "(?2 IS NULL OR (?7 AND renamed_at IS NOT NULL AND ?6<=renamed_at+#{Pages.own_tail_s()}))"

    sql = """
    UPDATE coding_tasks SET title=#{@title},revision=revision+1,
      updated_at=CASE WHEN #{kept} THEN updated_at ELSE MAX(updated_at,?2) END,
      archived=#{@archived}
    WHERE task_id=?4 AND (?5 OR title IS NOT #{@title} OR archived IS NOT #{@archived})
    """

    params = [
      row[:title],
      at,
      bool(row[:archived]),
      task,
      bool(moved),
      written_at(row),
      bool(rule == :written)
    ]

    DB.execute_changes(conn, sql, params)
  end

  defp update_task(conn, _row, task, _role, {true, _at}), do: bump(conn, task)
  defp update_task(_conn, _row, _task, _role, {false, _at}), do: {:ok, 0}

  # Another app's new work is owed a recap. A look that found the session no
  # later than the last one, such as after a terminal only opened it, saw none, and
  # neither did one with no time to tell.
  defp worked(conn, %{updated_at: at}, task, "primary", last)
       when is_integer(at) and (is_nil(last) or at > last),
       do: Recaps.ended(conn, task, at, nil)

  defp worked(_conn, _row, _task, _role, _last), do: :ok

  defp pending_helper(conn, s, row, at) do
    sql = """
    INSERT OR IGNORE INTO coding_helpers(home,owner,vendor,native_id,parent_id,source,observed_at)
      VALUES(?,?,?,?,?,?,?)
    """

    with :ok <-
           DB.execute(conn, sql, [
             s.home,
             s.owner,
             s.vendor,
             row.native_id,
             row.parent_id,
             row.source,
             at
           ]),
         do: {:ok, 0}
  end

  defp add_helper(conn, s, row, task) do
    with :ok <- insert_thread(conn, s, row, task, Protocol.id(), "helper"), do: bump(conn, task)
  end

  defp attach_helpers(conn, s, parent, task) do
    where = " WHERE home=? AND owner=? AND vendor=? AND parent_id=?"
    params = [s.home, s.owner, s.vendor, parent]

    sql = """
    INSERT INTO coding_threads(thread_id,task_id,vendor,native_id,role,source,observed_at)
      SELECT lower(hex(randomblob(16))),?,vendor,native_id,'helper',source,observed_at
      FROM coding_helpers
    """

    with :ok <- DB.execute(conn, sql <> where, [task | params]),
         do: DB.execute(conn, "DELETE FROM coding_helpers" <> where, params)
  end

  @typedoc """
  How another app holds a session: at work in it, or at its prompt. `:unsaid` is
  one the read could not tell of.
  """
  @type held :: :working | :quiet | :unsaid

  @doc """
  Who holds each session of a source that Fermix is not running, as its harness
  answers it (`c:FermixCore.Coding.Harness.holds/1`) or a process of its own found it
  (`c:FermixCore.Coding.Harness.watches/0`): a listed one is open in another app,
  `:working` or, when every process holding it sits at its prompt, `:quiet`, and any
  other is free, including one another app wrote to since the last read. Neither hold
  lets a turn in (`Store.Pages.hold/1`). An `:unsaid` one keeps the hold it has, free
  or not.
  The end of another app's work is kept (`rested_at`): its last write, read
  later, opens no minute of another app's writes, and a minute open for a write
  the list is newer than ends once the list says `:quiet`, which is all that
  tells of a turn shorter than the time between two reads. A session with a turn of
  Fermix's or a rename at its CLI in flight, or one that ended or that Fermix
  closed since the list was read, keeps its hold until the next read: the list is
  older than what Fermix knows of it. Another app's turn makes no list too old.
  The list was read at `read_at` and is taken in at `now`. Several can ask one
  harness at once, so an answer older than the newest taken in moves nothing and is
  `:older_list`. Returns the tasks it moved.
  """
  @spec holders(term(), map(), %{String.t() => held()}, integer(), integer()) ::
          {:ok, [String.t()]} | {:error, :older_list | term()}
  def holders(conn, s, live, read_at, now)
      when is_map(s) and is_map(live) and is_integer(read_at) and is_integer(now) do
    with :ok <- newest(conn, s, read_at, now), do: held(conn, s, live, read_at, now)
  end

  # Where the harness cannot be asked, a process of its own is the one reader, so its
  # looks come in order.
  defp newest(conn, s, read_at, now),
    do: if(Harnesses.can?(s.vendor, :holds), do: in_order(conn, s, read_at, now), else: :ok)

  # A list from after `now` was taken in before the clock was set back.
  defp in_order(conn, s, read_at, now) do
    key = "home=?1 AND owner=?2 AND vendor=?3"
    newer = "SELECT 1 FROM coding_sources WHERE #{key} AND listed_at>?4 AND listed_at<=?5"

    case DB.query_all(conn, newer, [s.home, s.owner, s.vendor, read_at, now]) do
      {:ok, []} ->
        sql = "UPDATE coding_sources SET listed_at=?4 WHERE #{key}"
        DB.execute(conn, sql, [s.home, s.owner, s.vendor, read_at])

      {:ok, [_]} ->
        {:error, :older_list}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp held(conn, s, live, read_at, now) do
    held =
      "CASE WHEN native_id IN (SELECT value FROM json_each(?3)) THEN 'external' ELSE 'idle' END"

    quiet = "(native_id IN (SELECT value FROM json_each(?5)))"

    sql = """
    UPDATE coding_threads SET holder=#{held},quiet=#{quiet},
      rested_at=CASE WHEN #{quiet} OR (holder='external' AND quiet=0) THEN ?7 ELSE rested_at END
    WHERE vendor=?6 AND role='primary' AND native_id IS NOT NULL
      AND holder IN ('idle','external','unknown')
      AND (holder!=#{held} OR quiet!=#{quiet} OR (#{quiet} AND observed_at<=?4
        AND observed_at>MAX(?7-#{Pages.written_s()},COALESCE(rested_at,0)+#{Pages.own_tail_s()})))
      AND native_id NOT IN (SELECT value FROM json_each(?8))
      AND (closed_at IS NULL OR closed_at<?4)
      AND task_id IN (SELECT task_id FROM coding_tasks WHERE home=?1 AND owner=?2
        AND (renamed_at IS NULL OR renamed_at<?4))
      AND NOT EXISTS (SELECT 1 FROM coding_turns v WHERE v.task_id=coding_threads.task_id
        AND v.intent!='external' AND (v.ended_at IS NULL OR v.ended_at>=?4))
      AND NOT EXISTS (#{@held})
    RETURNING task_id
    """

    quiet = for {id, :quiet} <- live, do: id
    unsaid = for {id, :unsaid} <- live, do: id
    [held, quiet, unsaid] = Enum.map([Map.keys(live), quiet, unsaid], &Jason.encode!/1)
    lists = [held, read_at, quiet, s.vendor, now, unsaid]

    with {:ok, rows} <- DB.query_all(conn, sql, [s.home, s.owner | lists]),
         ids = Enum.map(rows, &hd/1),
         :ok <- Pages.held(conn, ids, now) do
      {:ok, ids}
    end
  end

  @doc "Remove a session and keep it from coming back. Runs inside the caller's transaction."
  @spec forget(term(), map(), String.t(), integer()) :: {:ok, :forgotten} | {:error, term()}
  def forget(conn, s, id, revision) when is_map(s) and is_binary(id) and is_integer(revision) do
    sql = """
    INSERT OR IGNORE INTO coding_suppressed(home,owner,vendor,native_id)
    SELECT t.home,t.owner,h.vendor,h.native_id FROM coding_tasks t
    JOIN coding_threads h ON h.task_id=t.task_id
    WHERE t.home=? AND t.owner=? AND t.task_id=? AND t.revision=? AND h.native_id IS NOT NULL
    """

    with :ok <- DB.execute(conn, sql, [s.home, s.owner, id, revision]),
         do: remove(conn, s, id, revision, false)
  end

  @doc """
  Remove sessions whose transcripts the agent deleted, as forgetting does
  but without keeping them out: a transcript put back is listed again. A
  session Fermix ran a turn on, or one that changed since, stays.
  """
  @spec vanish(term(), map(), [[term()]]) :: {:ok, non_neg_integer()} | {:error, term()}
  def vanish(conn, s, gone) when is_map(s) and is_list(gone) do
    Enum.reduce_while(gone, {:ok, 0}, fn [id, revision], {:ok, n} ->
      case remove(conn, s, id, revision, true) do
        {:ok, :forgotten} -> {:cont, {:ok, n + 1}}
        {:error, :stale_or_active} -> {:cont, {:ok, n}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp remove(conn, s, id, revision, only_discovered) do
    Messages.removing(conn, id, fn -> delete(conn, s, id, revision, only_discovered) end)
  end

  defp delete(conn, s, id, revision, only_discovered) do
    delete = """
    DELETE FROM coding_tasks WHERE home=?1 AND owner=?2 AND task_id=?3 AND revision=?4
      AND NOT EXISTS(SELECT 1 FROM coding_turns WHERE task_id=?3
        AND (ended_at IS NULL OR (?5 AND intent!='external')))
    """

    with {:ok, 1} <-
           DB.execute_changes(conn, delete, [s.home, s.owner, id, revision, bool(only_discovered)]),
         {:ok, _} <-
           Journal.append(conn, %{
             home: s.home,
             owner: s.owner,
             task_id: id,
             turn_id: nil,
             subject: "forgotten",
             kind: "forgotten",
             outcome: nil,
             revision: revision + 1,
             agent: nil,
             at: nil
           }) do
      {:ok, :forgotten}
    else
      {:ok, 0} -> {:error, :stale_or_active}
      {:error, reason} -> {:error, reason}
    end
  end

  defp bump(conn, id),
    do:
      DB.execute_changes(conn, "UPDATE coding_tasks SET revision=revision+1 WHERE task_id=?", [id])

  defp title(%{title: name}, _) when is_binary(name) and name != "",
    do: String.slice(name, 0, 160)

  defp title(%{prompt_title: prompt}, _) when is_binary(prompt), do: prompt
  defp title(_, vendor), do: untitled(vendor)

  @doc """
  The title of a listed session its CLI named none and whose first prompt
  holds nothing to show, which stands in for a name.
  """
  @spec untitled(String.t()) :: String.t()
  def untitled(vendor), do: Harnesses.label(vendor) <> " session"

  defp bool(true), do: 1
  defp bool(_), do: 0
end
