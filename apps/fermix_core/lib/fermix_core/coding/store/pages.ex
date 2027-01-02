defmodule FermixCore.Coding.Store.Pages do
  @moduledoc """
  Owner and profile scoped list pages, and the row changes since one. A
  change cursor holds the place in the journal of row changes and the time it
  was read at: every write that moves what a row shows records a row change
  (`touch/2` where the session's revision stays), and the end of a minute of
  another app's writes, which no write marks, is told from that time. A change
  the journal cannot name leaves a gap in it, which is `stale_page`.
  """
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.ConfigReview
  alias FermixCore.Coding.Store.GitState
  alias FermixCore.Coding.Store.Inventory
  alias FermixCore.Coding.Store.LimitsReached
  alias FermixCore.Coding.Store.ModelLabels
  alias FermixCore.Coding.Store.OneShot
  alias FermixCore.StoreSql, as: DB

  # The most bytes a page's rows take of a Code line (`Protocol.line_bytes/0`).
  # The rest is the envelope's and what the home adds to each of fifty rows:
  # a project's label, its revision and an unread count.
  @page_bytes 900_000

  # Another app worked in a session in the last minute: the newest record of
  # its native file (`observed_at`: the last one a Claude session's turn wrote)
  # is more than a few seconds past the end of Fermix's own last write there,
  # a turn, a name its CLI took from Fermix or made for it (`renamed_at`), or
  # the records its process left as it ended, where only its end was seen
  # (`closed_at`; the records of a close recorded from its start never count
  # as a write, `Inventory`), since the agent itself writes a few rows after
  # its result. What Codex wrote by the time another app's turn there was seen
  # to end (`rested_at`, `Inventory.holders/5`) is no work either: the write is
  # that app's, and the turn is over. `?1` is the time it is read at, the first
  # parameter of every query that holds it.
  @written_s 60
  @own_tail_s 5
  @outside """
    h.observed_at>MAX(COALESCE((SELECT MAX(x.ended_at) FROM coding_turns x
      WHERE x.task_id=t.task_id AND x.intent!='external'),0),COALESCE(t.renamed_at,0),
      CASE WHEN h.closing_at IS NULL THEN COALESCE(h.closed_at,0) ELSE 0 END)+#{@own_tail_s}
  """
  @written """
    h.observed_at>?1-#{@written_s} AND h.observed_at>COALESCE(h.rested_at,0)+#{@own_tail_s} AND #{@outside}
  """
  # A minute of another app's writes open at `?1` and over by `?2`.
  # Read from the sessions last written to in that time, whatever their number.
  @lapsed "#{@written} AND h.observed_at<=?2-#{@written_s}"
  # Another app's process is at work in the session, however long it writes
  # nothing: Claude Code's live list names it, or Codex's lock and its thread's
  # newest turn.
  @busy "h.holder='external' AND h.quiet=0"
  # Past every time a row can hold.
  @latest_time 9_223_372_036_854_775_807
  # No turn of Fermix's runs on the session, whose row that turn would move.
  @at_rest "NOT EXISTS (SELECT 1 FROM coding_turns v WHERE v.task_id=t.task_id AND v.ended_at IS NULL)"
  @lately """
  FROM coding_threads h INDEXED BY coding_written
  CROSS JOIN coding_tasks t ON t.task_id=h.task_id AND t.primary_thread=h.thread_id
  """

  # Whether another app ran the newest turn. One of Fermix's that never reached
  # the agent, since that app has the session or it could not be opened, is none.
  @run_outside """
  (SELECT x.intent='external' FROM coding_turns x
    WHERE x.task_id=t.task_id AND COALESCE(x.failure,'') NOT IN
      ('external_writer','held_elsewhere','resume_unconfirmed') ORDER BY x.seq DESC LIMIT 1)
  """

  # The sessions whose answer this one waits for, each once, by its title now
  # (`Store.Messages.naming/3` tells the row when one is renamed).
  @waiting_for """
  (SELECT json_group_array(json_object('task_id',w.task_id,'title',w.title)) FROM (
    SELECT x.task_id,x.title FROM coding_messages m JOIN coding_tasks x ON x.task_id=m.to_task
    WHERE m.from_task=t.task_id AND m.kind='message' AND m.reply=1
      AND m.state IN ('waiting','reading','read')
    GROUP BY x.task_id ORDER BY MIN(m.rowid) LIMIT 20) w)
  """

  # The requests for approval that sessions in the owner's terminals wait with
  # (`Store.TerminalRequests`), found by their session: the turn a card is under
  # need not be the session's newest. A question of a turn Fermix runs is that
  # turn's own matter (`Lifecycle`). `INDEXED BY` holds this to the few that wait: where
  # the index cannot serve the read, the read fails and does not walk the table. The cards
  # that wait in one session share a turn, and the newest names it in the row
  # (`@attributes`): one of an earlier turn, whose ending the store has yet to take, is a
  # card nobody holds.
  @terminal_cards """
  FROM coding_questions q INDEXED BY coding_waiting CROSS JOIN coding_turns x ON x.turn_id=q.turn_id
    WHERE q.state IN ('pending','answering') AND x.intent='external'
  """
  # One that can still be answered decides what the row says, and one that was
  # answered, of which nothing says yet what came, leaves it the terminal's.
  @asks "t.task_id IN (SELECT q.task_id #{@terminal_cards} AND q.state='pending')"
  # The harness waits in either, so it is at work there, whatever hold is stored:
  # the last look at who holds the session can be from before it.
  @carded "t.task_id IN (SELECT q.task_id #{@terminal_cards})"
  @holder "CASE WHEN #{@carded} THEN 'external' ELSE h.holder END"
  # The sessions the list has first. What this says of one, the row says
  # (`@status`), and no session is in two parts of the list or in none.
  @needs_answer "(v.status IS 'needs_input' OR #{@asks})"
  @status "CASE WHEN #{@asks} THEN 'needs_input' WHEN v.status='observed' THEN #{@holder} ELSE v.status END"

  @attributes """
    r.revision,h.observed_at,v.requested_model,COALESCE(v.observed_model,h.model),
    CASE WHEN v.observed_model IS NOT NULL THEN 'confirmed'
         WHEN v.ended_at IS NULL AND v.turn_id IS NOT NULL THEN 'pending'
         WHEN v.turn_id IS NULL AND h.model IS NOT NULL THEN 'confirmed' ELSE 'unknown' END,
    (SELECT x.status FROM coding_turns x WHERE x.task_id=t.task_id AND x.ended_at IS NOT NULL AND x.status!='observed'
     ORDER BY x.seq DESC LIMIT 1),
    COALESCE((SELECT q.turn_id #{@terminal_cards} AND q.state='pending' AND q.task_id=t.task_id
      ORDER BY q.rowid DESC LIMIT 1),
      CASE WHEN v.ended_at IS NULL THEN v.turn_id END),
    CASE WHEN v.ended_at IS NULL AND v.turn_id IS NOT NULL THEN h.vendor END, h.native_id IS NOT NULL,
    (SELECT COUNT(*) FROM coding_threads x WHERE x.task_id=t.task_id AND x.role!='primary'),
    EXISTS (SELECT 1 FROM coding_config_reviews g WHERE g.state='pending'
      AND NOT #{ConfigReview.uncompared("g")} AND
      (g.directory=t.worktree_root OR substr(g.directory,1,length(t.worktree_root)+1)=t.worktree_root||'/'
       OR (json_extract(g.baseline,'$.only') IS NOT NULL
         AND EXISTS (SELECT 1 FROM coding_turns x JOIN coding_tasks y ON y.task_id=x.task_id
           WHERE x.turn_id=g.operation AND y.worktree_root=t.worktree_root)))),
    #{@written},#{ModelLabels.sql("h.vendor", "h.model")},
    #{ModelLabels.sql("h.vendor", "COALESCE(v.observed_model,h.model)")},
    #{ModelLabels.sql("h.vendor", "v.requested_model")},CASE WHEN #{@carded} THEN 0 ELSE h.quiet END,t.git,
    EXISTS (SELECT 1 FROM coding_reservations g WHERE g.holder=h.thread_id AND g.state='fenced'),
    #{@waiting_for},#{@carded},v.steer,s.abilities
  """
  @attribute_keys ~w(folder_revision observed_at selected_model effective_model model_state last_result
    active_turn_id active_agent resumable children configuration_pending written model_label
    effective_model_label selected_model_label quiet git fenced waiting_for
    terminal_cards steer abilities of_run started_by automated)a

  @joined """
  JOIN coding_threads h ON h.thread_id=t.primary_thread
  JOIN coding_sources s ON s.home=t.home AND s.owner=t.owner AND s.vendor=h.vendor
  LEFT JOIN coding_project_roots r ON r.home=t.home AND r.owner=t.owner AND r.folder_id=t.folder_id
  LEFT JOIN coding_turns v ON v.task_id=t.task_id AND v.seq=(
    SELECT MAX(seq) FROM coding_turns WHERE task_id=t.task_id)
  """
  @tables "FROM coding_tasks t " <> @joined

  # Where a session Fermix started came from, as its row keeps it (`source`): Code, or a run
  # that was started once.
  @ours ~w(code one_shot)

  # The session's latest Fermix turn, whose model, effort, Ultracode position
  # and choice of fast mode the next one keeps. A turn another app ran says
  # nothing of them.
  @latest """
    FROM coding_turns x WHERE x.task_id=t.task_id AND x.intent!='external'
    ORDER BY x.seq DESC LIMIT 1
  """
  @sent "(SELECT x.requested_model #{@latest}),(SELECT x.effort #{@latest}),(SELECT x.ultracode #{@latest}),(SELECT x.fast #{@latest})"

  @columns """
    t.task_id,t.revision,t.title,t.folder_id,r.root,t.project_id,t.updated_at,t.pinned,t.archived,
      h.vendor,h.model,h.source,#{@holder},CASE WHEN s.coverage='missing' THEN 0 ELSE r.approved END,
      CASE WHEN s.coverage='missing' THEN 'unavailable' ELSE #{@status} END,#{@attributes}
  """

  # Whose it is comes last (`@attribute_keys`).
  defp columns, do: @columns <> "," <> whose()
  defp select, do: "  SELECT " <> columns() <> @tables

  # Whether it is a run's (`OneShot.its_session/0`), whether a chat or a job started it, and
  # whether it is automated.
  defp whose, do: Enum.join([OneShot.its_session(), OneShot.started_by(), automated()], ",")

  # A session a program started that the owner has not taken up: they ran nothing
  # in it from Fermix, and neither pinned nor named it. One that asks them something
  # is never left out of a list for it.
  defp automated do
    """
    (#{by_program()} AND t.pinned=0 AND t.named=0 AND NOT #{@asks} AND NOT EXISTS (
      SELECT 1 FROM coding_turns x WHERE x.task_id=t.task_id AND x.intent!='external')
      OR #{by_job()})
    """
  end

  # The same for one that a job's run started, whose turns Fermix ran: it is a run's still, so the
  # owner ran nothing in it, here or in another app. This is the whole of the rule for a job's.
  defp by_job do
    """
    (#{OneShot.its_session()} AND #{OneShot.started_by()} IS 'job' AND t.pinned=0 AND t.named=0
      AND NOT #{@needs_answer})
    """
  end

  @doc """
  Whether a program started a session by itself (`claude -p`, the SDK, `codex exec`), by
  the word its own harness has for that (`t:FermixCore.Coding.Harness.source/0`), as SQL
  over `h`.
  """
  @spec by_program() :: String.t()
  def by_program do
    words =
      for harness <- Harnesses.all(),
          %{origins: origins} <- [Harnesses.source(harness.name())],
          {word, :program} <- origins,
          do: "(h.vendor='#{harness.name()}' AND h.source='#{word}')"

    "(" <> Enum.join(words, " OR ") <> ")"
  end

  @doc """
  One page of the list. `next_cursor` names the last row's place in the
  list's order, not a revision, so paging goes on while sessions change:
  a row that moves above the place since comes in the changes from the
  first page's `change_cursor`.
  """
  @spec page(term(), map(), map(), integer()) :: {:ok, map()} | {:error, term()}
  def page(conn, %{home: home, owner: owner} = scope, query, now)
      when is_map(query) and is_integer(now) do
    limit = Map.get(query, :limit, 50)
    filters = Map.take(query, [:project_id, :archived, :filter, :search, :automated])
    key = Protocol.digest(%{home: home, owner: owner, filters: filters, list: true})

    with true <- limit in 1..50,
         {:ok, [[rev, secret]]} <-
           DB.query_all(conn, "SELECT revision,secret FROM coding_index", []),
         {:ok, after_place} <- place_of(query[:cursor], secret, key),
         {:ok, sources} <- coverage(conn, scope),
         {:ok, rows} <- rows(conn, scope, filters, after_place, limit, now),
         {:ok, page} <- pack(rows, limit, fn [_attention | row] -> view(row) end) do
      next =
        if length(rows) > length(page),
          do: place_token(Enum.at(rows, length(page) - 1), secret, key)

      cursor = change_cursor({rev, now}, secret, change_key(scope))

      {:ok,
       %{revision: rev, rows: page, next_cursor: next, coverage: sources, change_cursor: cursor}}
    else
      false -> {:error, :invalid_limit}
      {:error, reason} -> {:error, reason}
      {:ok, _} -> {:error, :invalid_index}
    end
  end

  @spec changes(term(), map(), String.t(), pos_integer(), integer()) ::
          {:ok, map()} | {:error, term()}
  def changes(conn, s, cursor, limit, now)
      when is_binary(cursor) and limit in 1..50 and is_integer(now) do
    key = change_key(s)

    with {:ok, [[rev, secret]]} <-
           DB.query_all(conn, "SELECT revision,secret FROM coding_index", []),
         {:ok, {seq, at}} <- change_place(cursor, secret, key),
         :ok <- contiguous(conn, seq, rev),
         {:ok, sources} <- coverage(conn, s),
         {:ok, events} <- latest(conn, s, seq, limit),
         {:ok, lapsed} <- lapsed(conn, s, {at, now}, events, limit),
         {:ok, entries} <- changed_rows(conn, s, events ++ lapsed, now),
         {:ok, page} <- pack(entries, limit, & &1),
         {:ok, next} <- through(events, lapsed, length(page), {rev, at, now}) do
      {removed, rows} = Enum.split_with(page, &Map.has_key?(&1, :removed))

      {:ok,
       %{
         rows: rows,
         removed: removed,
         more: length(entries) > length(page),
         revision: rev,
         coverage: sources,
         change_cursor: change_cursor(next, secret, key)
       }}
    else
      {:ok, _} -> {:error, :invalid_index}
      {:error, why} -> {:error, why}
    end
  end

  # Sealed to the fields a row has too: an app that kept rows from before one was
  # added reads the list again, since no change would tell the rows it holds.
  defp change_key(s) do
    s
    |> Map.take([:home, :owner, :executor_id, :binding_revision, :actor, :generation])
    |> Map.merge(%{scope: "row_changes", fields: Protocol.row_fields()})
    |> Protocol.digest()
  end

  # Only a contiguous range can be repaired incrementally. Another
  # permission generation, or a gap older than the journal, requires a page.
  defp contiguous(conn, seq, revision) when revision >= seq and revision - seq <= 1024 do
    expected = revision - seq

    case DB.query_all(conn, "SELECT COUNT(*) FROM coding_row_changes WHERE seq>?", [seq]) do
      {:ok, [[^expected]]} -> :ok
      {:ok, _} -> {:error, :stale_page}
      {:error, why} -> {:error, why}
    end
  end

  defp contiguous(_, _, _), do: {:error, :stale_page}

  defp latest(conn, s, seq, limit) do
    sql = """
    SELECT seq,task_id,revision,removed FROM coding_row_changes WHERE seq IN (
      SELECT MAX(seq) FROM coding_row_changes WHERE home=? AND owner=? AND seq>? GROUP BY task_id
    ) ORDER BY seq LIMIT ?
    """

    DB.query_all(conn, sql, [s.home, s.owner, seq, limit + 1])
  end

  # The rows whose minute of another app's writes ended since the cursor's
  # time with no row change of its own yet, such as while the engine was off.
  # They follow the last recorded change. A clock set back since the cursor
  # was read says nothing of what a row shows now.
  defp lapsed(_conn, _s, {at, now}, _events, _limit) when now < at, do: {:error, :stale_page}
  defp lapsed(_conn, _s, _time, events, limit) when length(events) > limit, do: {:ok, []}

  defp lapsed(conn, s, {at, now}, events, limit) do
    sql = """
    SELECT 0,t.task_id,t.revision,0 #{@lately}
    JOIN coding_sources s ON s.home=t.home AND s.owner=t.owner AND s.vendor=h.vendor
    WHERE #{@lapsed} AND t.home=?3 AND t.owner=?4
      AND t.task_id NOT IN (SELECT value FROM json_each(?5)) ORDER BY t.task_id LIMIT ?6
    """

    ids = for [_, id | _] <- events, do: id
    DB.query_all(conn, sql, [at, now, s.home, s.owner, Jason.encode!(ids), limit + 1])
  end

  # Where the next read goes on. A page that holds no row leaves its reader's
  # time. The rows of ended minutes come whole after the recorded changes, or
  # with none left before them; more of them than one page holds is a new list.
  defp through([], [], 0, {rev, at, _now}), do: {:ok, {rev, at}}

  defp through(events, lapsed, read, {rev, at, now}) do
    cond do
      read == length(events) + length(lapsed) -> {:ok, {rev, now}}
      read < length(events) -> {:ok, {hd(Enum.at(events, read - 1)), at}}
      events != [] -> {:ok, {rev, at}}
      true -> {:error, :stale_page}
    end
  end

  defp changed_rows(_conn, _s, [], _now), do: {:ok, []}

  defp changed_rows(conn, s, events, now) do
    ids = for [_, id, _, 0] <- events, do: id

    sql = """
    #{select()}
    WHERE t.home=? AND t.owner=? AND t.task_id IN (SELECT value FROM json_each(?))
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [now, s.home, s.owner, Jason.encode!(ids)]),
         true <- length(ids) == length(rows) do
      by_id = Map.new(rows, &{hd(&1), view(&1)})

      {:ok,
       Enum.map(events, fn
         [_, id, _, 0] -> Map.fetch!(by_id, id)
         [_, id, rev, 1] -> %{task_id: id, revision: rev, removed: true}
       end)}
    else
      false -> {:error, :stale_page}
      {:error, why} -> {:error, why}
    end
  end

  # What a session does, for the home: an agent is at work in it, for Fermix or
  # in another app, a question of its waits for the owner, or neither.
  @states ~w(working needs_answer idle)

  @doc "The states `names/4` gives."
  @spec states() :: [String.t()]
  def states, do: @states

  @doc """
  What the owner's list calls these tasks at `now`: each one's title, folder
  name and project, and its state. A task the list hides is not in the answer.
  """
  @spec names(term(), map(), [String.t()], integer()) ::
          {:ok, %{String.t() => map()}} | {:error, term()}
  def names(conn, s, ids, now)
      when is_map(s) and is_list(ids) and length(ids) <= 50 and is_integer(now) do
    sql = """
    SELECT t.task_id,t.title,r.root,t.project_id,CASE WHEN #{@needs_answer} THEN 'needs_answer'
      WHEN #{working()} OR NOT (#{@at_rest}) THEN 'working' ELSE 'idle' END #{@tables}
    WHERE t.home=?2 AND t.owner=?3 AND t.task_id IN (SELECT value FROM json_each(?4))
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [now, s.home, s.owner, Jason.encode!(ids)]) do
      {:ok,
       Map.new(rows, fn [id, title, cwd, project, state] ->
         {id, %{title: title, folder_name: folder_name(cwd), project_id: project, state: state}}
       end)}
    end
  end

  @doc """
  The sessions a turn of session `own` can send a message to: every other one
  in a folder Code may use, never an archived one nor one that is a run's
  (`OneShot.its_session/0`), newest first, with how many more match. `query` is searched word by word in what an agent knows a session
  by: its title, folder, branch and project, whose names (`labels`) are the
  home's.
  """
  @spec others(term(), map(), String.t(), map(), integer()) :: {:ok, map()} | {:error, term()}
  def others(conn, s, own, %{limit: limit} = ask, now)
      when is_map(s) and is_binary(own) and limit in 1..50 and is_integer(now) do
    sql = """
    #{String.replace_prefix(select(), "  SELECT ", "  SELECT COUNT(*) OVER (),")}
    WHERE t.home=?2 AND t.owner=?3 AND t.task_id!=?4 AND t.archived=0
      AND r.approved=1 AND s.coverage!='missing' AND NOT #{OneShot.its_session()}
      AND NOT EXISTS (SELECT 1 FROM json_each(?5) w WHERE instr(lower(t.title||' '||
        substr(r.root,length(rtrim(r.root,replace(r.root,'/','')))+1)||' '||
        COALESCE(json_extract(t.git,'$.branch'),'')||' '||
        COALESCE((SELECT l.value FROM json_each(?6) l WHERE l.key=t.project_id),'')),lower(w.value))=0)
    ORDER BY t.updated_at DESC,t.task_id LIMIT ?7
    """

    words = Jason.encode!(String.split(ask[:query] || ""))
    labels = Jason.encode!(ask[:labels] || %{})

    with {:ok, rows} <-
           DB.query_all(conn, sql, [now, s.home, s.owner, own, words, labels, limit]) do
      total = with [[n | _] | _] <- rows, do: n, else: ([] -> 0)
      {:ok, %{rows: Enum.map(rows, &view(tl(&1))), more: total - length(rows)}}
    end
  end

  # The list's order: a session waiting on the owner first, then pinned, then
  # by the time its work last started or ended (`updated_at`), the task ID
  # breaking ties. A session keeps its place while the work goes on, so two at
  # work do not swap with each write. It is read part by part, each in the order
  # of an index, so a page costs the rows it shows and those among them it was
  # asked to leave out, whatever the list's length.
  defp rows(conn, scope, query, after_place, limit, now) do
    parts = query[:filter] |> parts() |> places(after_place)

    Enum.reduce_while(parts, {:ok, []}, fn part, {:ok, found} ->
      case part(conn, scope, query, part, limit + 1 - length(found), now) do
        {:ok, rows} when length(found) + length(rows) > limit -> {:halt, {:ok, found ++ rows}}
        {:ok, rows} -> {:cont, {:ok, found ++ rows}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp parts("attention"), do: [:waiting]
  defp parts("pinned"), do: [:waiting, :pinned]
  defp parts(_filter), do: [:waiting, :pinned, :rest]

  # The rows after a place are the rest of its part, and the parts that follow.
  defp places(parts, nil), do: Enum.map(parts, &{&1, [nil, nil, nil]})

  defp places(parts, [attention, pinned, updated, id]) do
    [part | rest] = Enum.drop_while(parts, &(&1 != part_of(attention, pinned)))
    [{part, [pinned, updated, id]} | places(rest, nil)]
  end

  defp part_of(0, _pinned), do: :waiting
  defp part_of(1, 1), do: :pinned
  defp part_of(1, 0), do: :rest

  defp part(conn, scope, query, {part, place}, most, now) do
    attention = if part == :waiting, do: 0, else: 1

    sql = """
    SELECT #{attention},#{columns()} FROM coding_tasks t #{by(part)} #{@joined}
    WHERE #{among(part)} AND (?4 IS NULL OR t.project_id=?4)
      AND (?6 IS NULL OR instr(lower(t.title),lower(?6))>0)
      AND (?7 IS NULL OR ?7='attention' OR (?7='ungrouped' AND t.project_id IS NULL) OR (?7='pinned' AND t.pinned=1) OR
        (?7='active' AND (v.status IN ('reserved','dispatching','running','needs_input','stopping') OR #{working()})))
      AND (?12 IS NULL OR #{automated()}=?12)
      AND (?9 IS NULL OR (-t.pinned,-t.updated_at,t.task_id)>(-?9,-?10,?11))
    ORDER BY t.pinned DESC,t.updated_at DESC,t.task_id LIMIT ?8
    """

    archived = flag(query[:archived] || false)
    asked = [query[:project_id], archived, query[:search], query[:filter], most]
    args = [now, scope.home, scope.owner] ++ asked ++ place ++ [flag(query[:automated])]
    DB.query_all(conn, sql, args)
  end

  defp flag(nil), do: nil
  defp flag(asked) when is_boolean(asked), do: if(asked, do: 1, else: 0)

  # `INDEXED BY` holds each part to its index: without it the read fails instead
  # of walking every session. The few that wait are found by the turns that run
  # and by the requests of terminals, and `+` keeps SQLite from walking the list for them.
  defp by(:waiting), do: ""
  defp by(_part), do: "INDEXED BY coding_listed"

  defp among(:waiting) do
    """
    #{@needs_answer} AND +t.home=?2 AND +t.owner=?3 AND +t.archived=?5 AND t.task_id IN (
      SELECT w.task_id FROM coding_turns w INDEXED BY coding_live WHERE w.ended_at IS NULL AND w.intent!='external'
      UNION ALL SELECT q.task_id #{@terminal_cards})
    """
  end

  defp among(:pinned), do: listed(1)
  defp among(:rest), do: listed(0)

  # From the place on.
  defp listed(pinned) do
    """
    NOT #{@needs_answer} AND t.home=?2 AND t.owner=?3 AND t.archived=?5 AND t.pinned=#{pinned}
      AND t.updated_at<=COALESCE(?10,#{@latest_time})
    """
  end

  # A list place is the last row's sort key, sealed to the filters.
  defp place_token(
         [attention, id, _rev, _title, _folder, _cwd, _project, updated, pinned | _],
         secret,
         key
       )
       when is_binary(id) and is_integer(updated),
       do: seal(<<attention::8, pinned::8, updated::signed-64, id::binary>>, secret, key)

  defp place_of(nil, _secret, _key), do: {:ok, nil}

  defp place_of(encoded, secret, key) do
    with {:ok, <<attention::8, pinned::8, updated::signed-64, id::binary>>} when id != "" <-
           unseal(encoded, secret, key) do
      {:ok, [attention, pinned, updated, id]}
    else
      _ -> {:error, :stale_page}
    end
  end

  # A place in a list, sealed to the list it came from: a place another
  # list, filter or index secret sealed is `stale_page`.
  defp seal(place, secret, key) when is_binary(place) do
    mac = :crypto.mac(:hmac, :sha256, secret, [key, place])
    Base.url_encode64(place <> mac, padding: false)
  end

  defp unseal(encoded, secret, key) when is_binary(encoded) and byte_size(encoded) <= 1024 do
    with {:ok, raw} when byte_size(raw) > 32 <- Base.url_decode64(encoded, padding: false),
         size = byte_size(raw) - 32,
         <<place::binary-size(size), mac::binary-size(32)>> = raw,
         true <- :crypto.hash_equals(mac, :crypto.mac(:hmac, :sha256, secret, [key, place])) do
      {:ok, place}
    else
      _ -> {:error, :stale_page}
    end
  end

  defp unseal(_bad, _secret, _key), do: {:error, :stale_page}

  # A page goes on after the last row it returned, so a row that does not
  # fit opens the next one.
  defp pack(rows, limit, convert) do
    {page, _} =
      Enum.reduce_while(Enum.take(rows, limit), {[], 0}, fn data, {acc, size} = state ->
        row = convert.(data)
        n = size + byte_size(Jason.encode!(row)) + 1
        if n > @page_bytes, do: {:halt, state}, else: {:cont, {[row | acc], n}}
      end)

    if rows != [] and page == [],
      do: {:error, :metadata_too_large},
      else: {:ok, Enum.reverse(page)}
  end

  # An incomplete source says why, in the words of coding.schema.json.
  defp coverage(conn, s) do
    sql =
      "SELECT vendor,coverage,observed_at,reason FROM coding_sources WHERE home=? AND owner=? ORDER BY vendor"

    with {:ok, rows} <- DB.query_all(conn, sql, [s.home, s.owner]) do
      {:ok, for([agent, state, at, why] <- rows, do: covered(agent, state, at, why))}
    end
  end

  defp covered(agent, "incomplete", at, why) when is_binary(why),
    do: %{agent: agent, state: "incomplete", observed_at: at, reason: why}

  defp covered(agent, state, at, _why), do: %{agent: agent, state: state, observed_at: at}

  defp view([
         id,
         rev,
         title,
         folder,
         cwd,
         project,
         updated,
         pinned,
         archived,
         agent,
         model,
         source,
         holder,
         allowed,
         status | attrs
       ]) do
    annotate(
      %{
        task_id: id,
        revision: rev,
        title: title,
        folder_id: folder,
        project_id: project,
        updated_at: updated,
        pinned: pinned == 1,
        archived: archived == 1,
        agent: agent,
        model: model,
        source: source,
        holder: holder,
        restricted: allowed != 1,
        status: status || holder
      },
      attrs
    )
    |> place(folder, cwd)
    # The store's own word decides the actions and the state above; the
    # apps read `activity` and `last_result`, never it, and read the kind of
    # a hold from `restriction` and `allowed_actions`. The vendor's own word
    # for where a session came from stays on its helpers' rows.
    |> Map.drop([:status, :source, :quiet, :fenced, :terminal_cards, :abilities, :of_run])
  end

  # Every row names its working folder, which can be below the project
  # root: the app shows it where no project label applies, and an access
  # question names the folder it covers. Neither the path nor a project or
  # title supplied by the agent is a label. No grant can cover a folder
  # that is gone or one Code never opens, even a grant on a folder around
  # it, nor one without a safe name.
  defp place(row, folder, cwd) do
    name = folder_name(cwd)
    row = if name, do: Map.put(row, :folder_name, name), else: row
    gate(row, name, refusal(folder, cwd))
  end

  defp refusal(folder, "/" <> _ = cwd) do
    cond do
      folder == Inventory.unavailable(cwd) -> "folder_unavailable"
      folder == Inventory.unreadable(cwd) -> "folder_unreadable"
      true -> nil
    end
  end

  defp refusal(_folder, _cwd), do: nil

  defp gate(row, _name, refusal) when is_binary(refusal),
    do: %{row | restriction: refusal, allowed_actions: ~w(forget)}

  defp gate(%{restriction: "access_required"} = row, nil, _),
    do: %{row | allowed_actions: row.allowed_actions -- ~w(grant)}

  defp gate(row, _name, nil), do: row

  @doc "What an app calls the folder at `cwd`: its last part, nil for one that is no safe name."
  @spec folder_name(term()) :: String.t() | nil
  def folder_name("/" <> _ = cwd) do
    name = Path.basename(cwd)

    if byte_size(name) in 1..255 and String.valid?(name) and
         String.trim(name) not in ["", ".", "..", "/"] and
         not Regex.match?(~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u, name),
       do: name
  end

  def folder_name(_cwd), do: nil

  defp annotate(fields, attrs) do
    {resumable, data} = Map.pop(Map.new(Enum.zip(@attribute_keys, attrs)), :resumable)
    {written, data} = Map.pop(data, :written)
    {waits, data} = Map.pop(data, :waiting_for)
    {steer, data} = Map.pop(data, :steer)
    {started_by, data} = Map.pop(data, :started_by)

    data = %{
      data
      | configuration_pending: data.configuration_pending == 1,
        quiet: data.quiet == 1,
        fenced: data.fenced == 1,
        terminal_cards: data.terminal_cards == 1,
        of_run: data.of_run == 1,
        automated: data.automated == 1,
        abilities: data.abilities && Jason.decode!(data.abilities),
        git: GitState.read(data.git)
    }

    merged = Map.merge(fields, data)
    stands = Map.merge(merged, %{steer: steer == 1, hold: hold(merged)})
    {reason, actions} = actions(stands, resumable)

    Map.merge(merged, %{
      last_result: Protocol.outcome(merged.last_result),
      restriction: reason,
      # The states above say what a session can take now, and its harness and that one's
      # program what it can take at all.
      allowed_actions:
        Enum.filter(actions, &Harnesses.offers?(merged.agent, &1, merged.abilities)),
      needs_input: merged.status == "needs_input",
      activity: activity(Map.put(merged, :written, written == 1))
    })
    |> waiting(Jason.decode!(waits, keys: :atoms!))
    |> started(started_by)
  end

  # Nothing is said of who started it where that was neither a chat nor a job.
  defp started(row, nil), do: row
  defp started(row, by) when by in ~w(chat job), do: Map.put(row, :started_by, by)

  # Only while it waits: a session that waits for none says nothing of it.
  defp waiting(row, []), do: row
  defp waiting(row, [_ | _] = sessions), do: Map.put(row, :waiting_for, sessions)

  @turn_activity %{
    "reserved" => "running",
    "dispatching" => "running",
    "running" => "running",
    "stopping" => "stopping",
    "needs_input" => "needs_answer"
  }

  @doc """
  The one state a session is in. A turn Fermix runs comes first, then
  another app working in it or its write in the last minute, then idle, so
  no two apply. An outcome is a result, never a state.
  """
  @spec activity(map()) :: String.t()
  def activity(%{active_turn_id: id, status: status})
      when is_binary(id) and is_map_key(@turn_activity, status),
      do: Map.fetch!(@turn_activity, status)

  def activity(row) when is_map(row) do
    if external(row) == :external_writer or row[:written] == true,
      do: "open_elsewhere",
      else: "idle"
  end

  @doc """
  Why another app's hold keeps a turn of Fermix's out of the session:
  `external_writer` while that app works in it, `held_elsewhere` while it has
  the session open at its prompt, nil where none has it. Codex lets no one else
  write to such a session, and a terminal's Claude Code never shows what another
  process sent there, so neither takes a turn until that app closes it.
  `hold_unknown` is a session another app started, whose harness has no way to say
  that it is closed there (`free_known` of `t:FermixCore.Coding.Harness.source/0`).
  """
  @spec hold(map()) :: :external_writer | :held_elsewhere | :hold_unknown | nil
  def hold(row) when is_map(row), do: external(row) || unknown(row)

  defp external(%{holder: "external", quiet: false}), do: :external_writer
  defp external(%{holder: "external", quiet: true}), do: :held_elsewhere
  defp external(%{holder: h, quiet: q}) when is_binary(h) and is_boolean(q), do: nil

  defp unknown(%{source: source}) when source in @ours, do: nil

  defp unknown(%{agent: agent}) do
    case Harnesses.source(agent) do
      %{free_known: false} -> :hold_unknown
      _known_or_none -> nil
    end
  end

  @doc "When the earliest minute of another app's writes open at `now` ends, nil when none is open."
  @spec writes(term(), integer()) :: {:ok, integer() | nil} | {:error, term()}
  def writes(conn, now) when is_integer(now) do
    sql = """
    SELECT MIN(h.observed_at)+#{@written_s} FROM coding_tasks t
      JOIN coding_threads h ON h.thread_id=t.primary_thread WHERE #{@written}
    """

    with {:ok, [[due]]} <- DB.query_all(conn, sql, [now]), do: {:ok, due}
  end

  @doc """
  Whether another app wrote to a session in the last minute, as SQL over
  `t` and `h`, read at the query's first parameter, `?1`.
  """
  @spec written() :: String.t()
  def written, do: @written

  @doc """
  Whether a session's last write is another app's, whenever it was, as SQL
  over `t` and `h`: what a time says of `written/0` can end by itself, this
  only with a write to the store.
  """
  @spec outside() :: String.t()
  def outside, do: @outside

  @doc """
  Whether another app is at work in a session, as SQL over `t` and `h`, read
  at the query's first parameter, `?1`: a session it is at work in keeps its
  place in the list. A session whose request waits in a terminal counts as one.
  """
  @spec working() :: String.t()
  def working, do: "(#{@carded} OR (#{@busy}) OR (#{@written}))"

  @doc """
  Record the word on who works in these sessions, taken in at `now`, as a
  row change. One that work starts in takes that time, and one it
  ended in the time of its last write, as `lapse/3` gives it.
  """
  @spec held(term(), [String.t()], integer()) :: :ok | {:error, term()}
  def held(conn, ids, now) when is_list(ids) and is_integer(now) do
    sql = """
    UPDATE coding_tasks AS t SET revision=revision+1,updated_at=CASE
        WHEN #{@written} THEN updated_at
        WHEN #{@busy} THEN MAX(updated_at,?1)
        WHEN #{@outside} THEN MAX(updated_at,h.observed_at) ELSE updated_at END
      FROM coding_threads h WHERE h.thread_id=t.primary_thread
        AND t.task_id IN (SELECT value FROM json_each(?2))
    """

    DB.execute(conn, sql, [now, Jason.encode!(ids)])
  end

  @doc """
  Give each session no one works in, whose last write is another app's, that
  write's time, with a row change where its row had an earlier one: the end
  of work no lapse was there to tell, such as while the engine was off. Never
  on a session Fermix is running a turn on. Walks every session, so it runs
  once as an engine starts, inside the caller's transaction.
  """
  @spec settle(term(), integer()) :: {:ok, [map()]} | {:error, term()}
  def settle(conn, now) when is_integer(now) do
    sql = """
    UPDATE coding_tasks SET revision=revision,
      updated_at=(SELECT observed_at FROM coding_threads WHERE thread_id=coding_tasks.primary_thread)
    WHERE task_id IN (
      SELECT t.task_id FROM coding_tasks t JOIN coding_threads h ON h.thread_id=t.primary_thread
      WHERE h.observed_at>t.updated_at AND h.observed_at<=?1-#{@written_s} AND NOT (#{@busy}) AND #{@outside}
        AND #{@at_rest})
    RETURNING home,owner
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [now]), do: ended(conn, rows)
  end

  @doc """
  Keep the end of another app's work in a session Fermix is about to name:
  what is written next is no longer told from the CLI taking that name, so
  the row's time is brought to the last write now, unless Claude Code still
  works there or Fermix runs a turn, which moves the row itself. A SET term
  over `coding_tasks`.
  """
  @spec last_write() :: String.t()
  def last_write do
    """
    updated_at=MAX(updated_at,COALESCE((SELECT h.observed_at FROM coding_tasks t
      JOIN coding_threads h ON h.thread_id=t.primary_thread
      WHERE t.task_id=coding_tasks.task_id AND NOT (#{@busy}) AND #{@outside} AND #{@at_rest}),0))
    """
  end

  @doc """
  Record a row change of these tasks at the revision each has, for a write
  that moves what their rows show and nothing an owner's request names.
  SQLite runs the `coding_tasks` update trigger for each row an UPDATE
  matches, changed or not.
  """
  @spec touch(term(), [String.t()]) :: {:ok, non_neg_integer()} | {:error, term()}
  def touch(_conn, []), do: {:ok, 0}

  def touch(conn, ids) when is_list(ids) do
    sql =
      "UPDATE coding_tasks SET revision=revision WHERE task_id IN (SELECT value FROM json_each(?))"

    DB.execute_changes(conn, sql, [Jason.encode!(ids)])
  end

  @doc """
  Run `change`, which can make a session's last write Fermix's own, and record
  a row change of the session `thread` leads where it did.
  """
  @spec owning(term(), String.t(), (-> {:ok, term()} | {:error, term()})) ::
          {:ok, term()} | {:error, term()}
  def owning(conn, thread, change) when is_binary(thread) and is_function(change, 0) do
    sql = """
    SELECT t.task_id FROM coding_tasks t JOIN coding_threads h ON h.thread_id=t.primary_thread
    WHERE h.thread_id=? AND #{@outside}
    """

    with {:ok, before} <- DB.query_all(conn, sql, [thread]),
         {:ok, result} <- change.(),
         {:ok, left} <- DB.query_all(conn, sql, [thread]),
         {:ok, _} <- touch(conn, List.flatten(before -- left)),
         do: {:ok, result}
  end

  @doc "How long another app's write keeps a session at work, in seconds."
  @spec written_s() :: pos_integer()
  def written_s, do: @written_s

  @doc "How long after Fermix's own write to a session the agent's rows are still Fermix's, in seconds."
  @spec own_tail_s() :: pos_integer()
  def own_tail_s, do: @own_tail_s

  @doc """
  End the minutes that closed after `since` and by `now` with a row change
  that brings the row's time to the last write, unless Claude Code still
  works there, and never on a session Fermix is running a turn on, whose row
  that turn moves. Runs inside the caller's transaction.
  """
  @spec lapse(term(), integer(), integer()) :: {:ok, [map()]} | {:error, term()}
  def lapse(conn, since, now) when is_integer(since) and is_integer(now) do
    sql = """
    UPDATE coding_tasks SET revision=revision,updated_at=MAX(updated_at,COALESCE((SELECT observed_at
      FROM coding_threads h WHERE thread_id=coding_tasks.primary_thread AND NOT (#{@busy})),0)) WHERE task_id IN (
      SELECT t.task_id #{@lately} WHERE #{@lapsed}
        AND #{@at_rest})
    RETURNING home,owner
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [since, now]), do: ended(conn, rows)
  end

  # How many rows moved in each home, as the index signal names it.
  defp ended(conn, rows) do
    with {:ok, [[executor]]} <- DB.query_all(conn, "SELECT executor_id FROM coding_executor", []) do
      scopes =
        for {[home, owner], n} <- Enum.frequencies(rows),
            do: %{home: home, owner: owner, executor_id: executor, changed: n}

      {:ok, scopes}
    end
  end

  @looks ~w(open cancel)

  @doc """
  What the owner can do with a run's session before they approve its folder (`look/4`). Its
  row offers them, and `FermixCore.Coding.Executor` leaves them out for an app that has not said
  it can show such a session.
  """
  @spec looks() :: [String.t(), ...]
  def looks, do: @looks

  defp actions(%{status: "unavailable"}, _), do: {"missing_cli", ~w(forget)}

  # In a folder that waits for the owner's yes, they can see how a run's session stands and stop
  # the turn it has now. With any other session there they can do neither.
  defp actions(%{restricted: true, of_run: true} = row, resumable) do
    {_reason, actions} = actions(%{row | restricted: false}, resumable)
    {"access_required", Enum.filter(actions, &(&1 in @looks)) ++ ~w(grant forget)}
  end

  defp actions(%{restricted: true}, _), do: {"access_required", ~w(grant forget)}

  # The history of a session at work holds what the owner asked and all that
  # came before, which the turn's live view does not.
  defp actions(%{status: "stopping"}, _), do: {"stopping", ~w(open history)}

  # The turn is the terminal's: nothing of Fermix's can stop it or add to it.
  defp actions(%{status: "needs_input", terminal_cards: true}, _),
    do: {"external_writer", ~w(open history answer fork)}

  defp actions(%{status: "needs_input"}, _), do: {nil, ~w(open history answer cancel)}

  # A program that runs once takes no more of the owner's words, which its launch said.
  defp actions(%{status: "running", active_turn_id: id, steer: true}, _) when is_binary(id),
    do: {nil, ~w(open history cancel steer)}

  defp actions(%{active_turn_id: id}, _) when is_binary(id), do: {nil, ~w(open history cancel)}

  # Only while the process of the turn that got lost may still be at work,
  # which its fence says. Once it is proven gone the session is free, its last
  # result still unknown, and the owner's next message continues it.
  defp actions(%{last_result: "unknown", holder: "unknown", fenced: true}, _),
    do: {"outcome_unknown", ~w(open history)}

  # A pending settings review refuses every launch. Reading the history
  # launches nothing, save for a harness whose program says it, which is
  # refused then as it asks (`Executor.ReplayHistory`).
  defp actions(%{configuration_pending: true}, _),
    do: {"vendor_config_changed", ~w(open history configuration)}

  # A session another app works in takes no turn, and neither does one it has
  # open at its prompt, or may have (`hold/1`). Those have no turn there to follow,
  # and Code's own list still changes them.
  defp actions(%{hold: :external_writer}, _),
    do: {"external_writer", ~w(open history notify fork)}

  defp actions(%{hold: hold}, _) when hold in [:held_elsewhere, :hold_unknown],
    do: {Atom.to_string(hold), ~w(open history fork update forget)}

  defp actions(_, 0), do: {"missing_native_session", ~w(open update forget)}

  defp actions(%{holder: "unknown"}, _),
    do: {"verification_required", ~w(open history options update forget)}

  defp actions(_, _),
    do: {nil, ~w(open history options turn fork compact restore_files goal update forget)}

  @spec children(term(), map(), String.t(), String.t() | nil, pos_integer(), integer()) ::
          {:ok, map()} | {:error, term()}
  # One row per helper, in thread order; `next_cursor` names the last
  # helper, so a change to the session since does not end the paging.
  def children(conn, s, id, cursor, limit, now)
      when is_map(s) and is_binary(id) and limit in 1..50 and is_integer(now) do
    key = Protocol.digest(%{home: s.home, owner: s.owner, task: id, children: true})

    sql = """
    SELECT h.thread_id,h.role,h.vendor,h.source,h.holder,h.observed_at,h.model,
      #{ModelLabels.sql("h.vendor", "h.model")}
    FROM coding_threads h
    WHERE h.task_id=?1 AND h.role!='primary' AND (?2 IS NULL OR h.thread_id>?2)
    ORDER BY h.thread_id LIMIT ?3
    """

    with {:ok, t} <- details(conn, s, id, now),
         {:ok, [[secret]]} <- DB.query_all(conn, "SELECT secret FROM coding_index", []),
         {:ok, last} <- helper_of(cursor, secret, key),
         {:ok, rows} <- DB.query_all(conn, sql, [id, last, limit + 1]),
         {:ok, children} <- pack(rows, limit, &child/1) do
      next =
        if length(rows) > length(children),
          do: seal(List.last(children).thread_id, secret, key)

      {:ok, %{task_id: id, revision: t.revision, children: children, next_cursor: next}}
    end
  end

  defp helper_of(nil, _secret, _key), do: {:ok, nil}

  defp helper_of(encoded, secret, key) do
    case unseal(encoded, secret, key) do
      {:ok, thread} when thread != "" -> {:ok, thread}
      _ -> {:error, :stale_page}
    end
  end

  defp child(row) do
    keys = ~w(thread_id role agent source holder observed_at model model_label)a
    Map.new(Enum.zip(keys, row))
  end

  @doc """
  Session `id` in a folder its owner approved. Local lookup only. Native IDs, paths and handles
  never form the companion response.
  """
  @spec details(term(), map(), String.t(), integer()) :: {:ok, map()} | {:error, term()}
  def details(conn, scope, id, now) when is_map(scope) and is_binary(id) and is_integer(now),
    do: with({:ok, fields, approved} <- found(conn, scope, id, now), do: opened(fields, approved))

  @doc """
  Session `id` as `details/4` answers it, and one that is a run's (`OneShot.its_session/0`) also
  where its folder is not approved: there as `{:unapproved, session}`, which is no session to
  anything that was written for one in an approved folder. What tells an app how the session
  stands (`Executor.Unapproved`), what stops its turn and the run that goes on in it
  (`Executor.Execution`) ask this way and take both forms by name. Nothing else asks it.
  """
  @spec look(term(), map(), String.t(), integer()) ::
          {:ok, map() | {:unapproved, map()}} | {:error, term()}
  def look(conn, scope, id, now) when is_map(scope) and is_binary(id) and is_integer(now) do
    with {:ok, fields, approved} <- found(conn, scope, id, now) do
      if approved == 0 and fields.of_run,
        do: {:ok, {:unapproved, fields}},
        else: opened(fields, approved)
    end
  end

  defp found(conn, scope, id, now) do
    sql = """
    SELECT s.coverage,r.approved,t.task_id,t.revision,t.title,t.folder_id,t.project_id,t.worktree_root,r.root,
      h.thread_id,h.vendor,h.native_id,h.model_provider,h.model,h.mode,h.source,#{@holder},
      h.source_path,#{@status},s.generation,h.effective,v.failure,v.vendor_message,v.limits_reached,v.observed_model,
      #{ModelLabels.sql("h.vendor", "v.observed_model")},v.started_at,v.last_activity,v.ended_at,v.native_turn,
      t.source_task,t.source_revision,t.artifact_id,t.purpose,h.notify_turn,t.updated_at,#{@run_outside},#{@sent},t.extra_folders,#{@attributes},#{whose()}
    #{@tables}
    WHERE t.home=? AND t.owner=? AND t.task_id=?
    """

    case DB.query_all(conn, sql, [now, scope.home, scope.owner, id]) do
      {:ok, [["missing" | _]]} -> {:error, :cli_unavailable}
      {:ok, [[_, approved | row]]} -> {:ok, details_map(row, approved), approved}
      {:ok, []} -> unlisted(conn, scope, id)
      {:error, reason} -> {:error, reason}
    end
  end

  # A task the lookup does not find is this one task's matter, never the
  # device's access: Code is not set up for its agent on this computer (a
  # source never activated here, or taken away because the agent may not
  # run here), as a Send answers too, or it is not there.
  defp unlisted(conn, scope, id) do
    sql = """
    SELECT 1 FROM coding_tasks t JOIN coding_threads h ON h.thread_id=t.primary_thread
    WHERE t.home=? AND t.owner=? AND t.task_id=?
    """

    case DB.query_all(conn, sql, [scope.home, scope.owner, id]) do
      {:ok, [_]} -> {:error, :agent_not_set_up}
      {:ok, []} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp opened(%{restriction: "folder_unavailable"}, _approved), do: {:error, :folder_unavailable}
  defp opened(%{restriction: "folder_unreadable"}, _approved), do: {:error, :folder_unreadable}
  defp opened(fields, 1), do: {:ok, fields}
  defp opened(_fields, _approved), do: {:error, :access_required}

  defp details_map(row, approved) do
    keys =
      ~w(task_id revision title folder_id project_id root cwd thread_id agent native_id
       model_provider model mode source holder source_path status generation effective failure vendor_message limits_reached observed_model
       observed_model_label started_at last_activity ended_at native_turn source_task source_revision spec_id purpose notify_turn updated_at outside sent_model sent_effort ultracode fast extra_folders)a

    {values, attrs} = Enum.split(row, length(keys))
    fields = keys |> Enum.zip(values) |> Map.new() |> Map.put(:restricted, approved != 1)
    fields = annotate(fields, attrs)
    {limits, fields} = Map.pop!(fields, :limits_reached)
    fields = LimitsReached.put(fields, limits)
    fields = place(fields, fields.folder_id, fields.cwd)
    fields = Map.put(fields, :notify_when_finished, is_binary(fields.notify_turn))
    fields = Map.update!(fields, :ultracode, &(&1 && &1 == 1))
    fields = Map.update!(fields, :fast, &(&1 && &1 == 1))
    fields = Map.update!(fields, :outside, &(&1 == 1))
    fields = Map.update!(fields, :extra_folders, &(&1 && Jason.decode!(&1)))

    case fields.effective && Jason.decode(fields.effective) do
      {:ok, policy} when is_map(policy) -> %{fields | effective: policy}
      _ -> %{fields | effective: nil}
    end
  end

  defp change_cursor({seq, at}, secret, key),
    do: seal(<<seq::64, at::signed-64>>, secret, key)

  defp change_place(cursor, secret, key) do
    case unseal(cursor, secret, key) do
      {:ok, <<seq::64, at::signed-64>>} -> {:ok, {seq, at}}
      _ -> {:error, :stale_page}
    end
  end
end
