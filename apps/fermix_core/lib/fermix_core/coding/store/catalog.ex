defmodule FermixCore.Coding.Store.Catalog do
  @moduledoc """
  Durable provider inventory in the executor writer. A source generation
  qualifies every scan, so a late reply cannot resurrect a revoked profile.
  Only metadata is imported, a title taken from the first line of a
  session's first prompt included (`Executor.Title`). Native history stays
  on its original machine.
  """

  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.GitState
  alias FermixCore.Coding.Store.Inventory
  alias FermixCore.Coding.Store.LimitsReached
  alias FermixCore.Coding.Store.LoginStatus
  alias FermixCore.Coding.Store.Messages
  alias FermixCore.Coding.Store.ModelLabels
  alias FermixCore.Coding.Store.NativeOutcomes
  alias FermixCore.Coding.Store.Pages
  alias FermixCore.Coding.Store.ProgramOffers
  alias FermixCore.Coding.Store.Recaps
  alias FermixCore.Coding.Store.Segments
  alias FermixCore.Coding.Store.Spec
  alias FermixCore.StoreSql, as: DB

  @source "home=? AND owner=? AND vendor=?"
  @generation @source <> " AND generation=?"
  # A harness has sessions here, by a source's key.
  @has_sessions """
  EXISTS (SELECT 1 FROM coding_tasks t JOIN coding_threads h ON h.thread_id=t.primary_thread
    WHERE t.home=?1 AND t.owner=?2 AND h.vendor=?3)
  """
  # A session that only the agent wrote.
  @agents_own """
  (t.membership='discovered' AND NOT EXISTS(
    SELECT 1 FROM coding_turns WHERE task_id=t.task_id AND intent!='external'))
  """
  # The most transcripts one complete scan looks for.
  @transcripts 4096

  @doc """
  Runs `op` in the writer at `now`, the store's clock in Unix seconds
  (`Harness.MachineStore`'s `:clock`). A list, a change page, a session's
  details or helpers, an observation of the provider's rows and an outcome
  watch read whether another app wrote to a session in the last minute
  against `now`, and a CLI's model names are recorded as listed at `now`, as
  is what its program offered to choose from; every other operation reads no
  clock (`execute/2`).
  """
  @spec execute(term(), tuple() | atom(), integer()) :: {:ok, term()} | {:error, term()}
  def execute(conn, {:list, s, query}, now) when is_map(query) and is_integer(now),
    do: Pages.page(conn, s, query, now)

  def execute(conn, {:open, s, id}, now) when is_binary(id) and is_integer(now),
    do: Pages.details(conn, s, id, now)

  # Only for what tells how a session stands or stops its turn, and for the run that goes on in
  # it: in a folder that is not approved the answer has a form of its own (`Pages.look/4`).
  def execute(conn, {:look, s, id}, now) when is_binary(id) and is_integer(now),
    do: Pages.look(conn, s, id, now)

  def execute(conn, {:changes, s, cursor, limit}, now)
      when is_map(s) and is_binary(cursor) and is_integer(now),
      do: Pages.changes(conn, s, cursor, limit, now)

  def execute(conn, {:children, s, id, cursor, limit}, now)
      when is_map(s) and is_binary(id) and is_integer(now),
      do: Pages.children(conn, s, id, cursor, limit, now)

  def execute(conn, {:page, s, rows, next, status}, now)
      when is_list(rows) and length(rows) <= 50 and is_integer(now) do
    DB.in_transaction(conn, fn ->
      with {:ok, coverage, reason} <- coverage(status),
           {:ok, encoded} <- Jason.encode(next),
           {:ok, :updated} <-
             update_source(conn, s, "cursor=?,coverage=?,reason=?,observed_at=unixepoch()", [
               encoded,
               coverage,
               reason
             ]),
           {:ok, n} <- Inventory.merge(conn, s, rows, now) do
        {:ok, n}
      end
    end)
  end

  def execute(conn, {:delta, s, rows}, now)
      when is_list(rows) and length(rows) <= 50 and is_integer(now) do
    DB.in_transaction(conn, fn ->
      with {:ok, _} <- execute(conn, {:progress, s}), do: Inventory.merge(conn, s, rows, now)
    end)
  end

  def execute(conn, {:outcomes, op}, now) when is_integer(now),
    do: NativeOutcomes.execute(conn, op, now)

  def execute(conn, {:model_labels, agent, labels}, now) when is_integer(now),
    do: ModelLabels.save(conn, agent, labels, now)

  def execute(conn, {:offered, agent, account, offer}, now) when is_integer(now),
    do: ProgramOffers.save(conn, agent, account, offer, now)

  # A rename its CLI took (`Executor.Rename`), whatever moved the session
  # meanwhile: its revision and turns were checked before the CLI was asked,
  # and the CLI holds the name now.
  def execute(conn, {:renamed, s, %{"title" => title} = req}, now)
      when is_binary(title) and is_integer(now),
      do: DB.in_transaction(conn, fn -> update(conn, s, req, now) end)

  # For the next `seconds`, a write to the session is its CLI taking a name
  # Fermix gave it, not another app's (`Pages.written/0`): a rename's
  # deadline while its CLI runs, none once the CLI is done.
  def execute(conn, {:renaming, s, id, seconds}, now)
      when is_binary(id) and is_integer(seconds) and seconds >= 0 and is_integer(now) do
    sql =
      "UPDATE coding_tasks SET #{Pages.last_write()},renamed_at=? WHERE home=? AND owner=? AND task_id=?"

    case DB.execute_changes(conn, sql, [now + seconds, s.home, s.owner, id]) do
      {:ok, 1} -> :ok
      {:ok, 0} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  # Claude Code's list, or Codex's locks, of the source's vendor.
  def execute(conn, {:holders, %{vendor: _} = s, live, read_at}, now)
      when is_map(live) and is_integer(read_at) and is_integer(now) do
    DB.in_transaction(conn, fn -> Inventory.holders(conn, s, live, read_at, now) end)
  end

  def execute(conn, {:names, s, ids}, now)
      when is_list(ids) and length(ids) <= 50 and is_integer(now),
      do: Pages.names(conn, s, ids, now)

  def execute(_conn, {:names, _s, ids}, _now) when is_list(ids), do: {:error, :invalid_field}

  def execute(conn, op, now) when is_integer(now), do: execute(conn, op)

  @spec execute(term(), tuple() | :sources | :seal_key | :index_revision) ::
          {:ok, term()} | {:error, term()}
  def execute(conn, {:spec, op}), do: Spec.execute(conn, op)

  def execute(conn, {:git, s, id, git}) when is_map(s) and is_binary(id),
    do: GitState.save(conn, s, id, git)

  def execute(conn, {:limits_reached, s, turn, [_ | _] = limits}) when is_map(s) and is_map(turn),
    do: LimitsReached.save(conn, s, turn, limits)

  def execute(conn, {:offer, agent, account}), do: ProgramOffers.read(conn, agent, account)
  def execute(conn, {:drop_offer, agent}), do: ProgramOffers.drop(conn, agent)

  def execute(conn, :seal_key) do
    case DB.query_all(conn, "SELECT secret FROM coding_index", []) do
      {:ok, [[secret]]} when is_binary(secret) and byte_size(secret) == 64 ->
        case Base.decode16(secret, case: :lower) do
          {:ok, key} -> {:ok, key}
          :error -> {:error, :invalid_index}
        end

      {:ok, _} ->
        {:error, :invalid_index}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The list's revision, which moves with every row change: a linked
  # computer's standing watch compares it with the home's last answer.
  def execute(conn, :index_revision) do
    case DB.query_all(conn, "SELECT revision FROM coding_index", []) do
      {:ok, [[rev]]} when is_integer(rev) -> {:ok, rev}
      {:ok, _} -> {:error, :invalid_index}
      {:error, reason} -> {:error, reason}
    end
  end

  # An agent set up again brings back every session its removal hid, more than
  # row changes could name.
  def execute(conn, {:activate, s}) when is_map(s) do
    returning = """
    UPDATE coding_index SET revision=revision+1
    WHERE NOT EXISTS (SELECT 1 FROM coding_sources WHERE home=?1 AND owner=?2 AND vendor=?3)
      AND #{@has_sessions}
    """

    sql = """
    INSERT INTO coding_sources(home,owner,vendor,generation,coverage)
    VALUES(?,?,?,?,'indexing')
    ON CONFLICT(home,owner,vendor) DO UPDATE SET
      generation=excluded.generation,coverage='indexing',reason=NULL,
      cursor=CASE WHEN generation=excluded.generation THEN cursor END
    WHERE generation!=excluded.generation OR coverage='missing'
    """

    DB.in_transaction(conn, fn ->
      with :ok <- LoginStatus.accept(conn, s),
           :ok <- DB.execute(conn, returning, key(s)),
           :ok <- DB.execute(conn, sql, binding_key(s)),
           :ok <- DB.execute(conn, "UPDATE coding_executor SET adopted=1", []),
           do: {:ok, :active}
    end)
  end

  # A CLI that is gone: its sessions read as unavailable until it is back.
  def execute(conn, {:pause, s, :missing}) do
    sql = "UPDATE coding_sources SET coverage='missing',reason=NULL WHERE #{@generation}"

    DB.in_transaction(conn, fn ->
      with {:ok, 1} <- DB.execute_changes(conn, sql, binding_key(s)),
           :ok <- DB.execute(conn, "UPDATE coding_index SET revision=revision+1", []) do
        {:ok, :paused}
      else
        {:ok, _} -> {:error, :not_authorized}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  def execute(conn, {:revoke, s}) when is_map(s) do
    with :ok <-
           DB.execute(conn, "DELETE FROM coding_sources WHERE #{@generation}", binding_key(s)),
         do: {:ok, :revoked}
  end

  # What a check of the CLI's sign-in found, as the Index and every options
  # read and Send read it: the account it is signed in to now, or a
  # sign-out's alert. Nothing else of the source changes.
  def execute(conn, {:login, s, %{ready: true, account_id: id} = info}) when is_binary(id) do
    signed_in = Map.merge(s, Map.take(info, [:account_id, :expires_at, :checked_at]))

    DB.in_transaction(conn, fn ->
      with :ok <- LoginStatus.accept(conn, signed_in), do: {:ok, :recorded}
    end)
  end

  def execute(conn, {:login, s, %{state: reason}}) when reason in [:signed_out, :expired] do
    DB.in_transaction(conn, fn ->
      with :ok <- LoginStatus.problem(conn, s, reason), do: {:ok, :recorded}
    end)
  end

  def execute(_conn, {:login, s, info}) when is_map(s) and is_map(info), do: {:ok, :unchanged}

  def execute(conn, {:progress, s}) when is_map(s) do
    sql =
      "SELECT cursor,coverage,observed_at FROM coding_sources WHERE #{@generation} AND coverage!='missing'"

    case DB.query_all(conn, sql, binding_key(s)) do
      {:ok, [[cursor, status, at]]} ->
        with {:ok, value} <- decode_cursor(cursor),
             do: {:ok, %{cursor: value, coverage: status, observed_at: at}}

      {:ok, []} ->
        {:error, :not_authorized}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # What a harness's program says it can do is on every row of its sessions, so where it says
  # something else than before, an app reads the list again. Answers how much moved.
  def execute(conn, {:abilities, s, can}) when is_map(s) and is_list(can) do
    said = can |> Enum.sort() |> Jason.encode!()

    keep = """
    UPDATE coding_sources SET abilities=?1
    WHERE home=?2 AND owner=?3 AND vendor=?4 AND generation=?5 AND abilities IS NOT ?1
    """

    moved = "UPDATE coding_index SET revision=revision+1 WHERE #{@has_sessions}"

    DB.in_transaction(conn, fn ->
      with {:ok, _} <- execute(conn, {:progress, s}),
           {:ok, 1} <- DB.execute_changes(conn, keep, [said | binding_key(s)]),
           do: DB.execute_changes(conn, moved, key(s))
    end)
  end

  # An incomplete list names why, in the words an app reads.
  def execute(conn, {:incomplete, s, reason}) when is_map(s) and is_binary(reason) do
    if Protocol.coverage_reason?(reason),
      do: update_source(conn, s, "coverage='incomplete',reason=?", [reason]),
      else: {:error, :invalid_field}
  end

  def execute(conn, {:marks, s, paths}) when is_list(paths) and length(paths) <= 50 do
    placeholders = Enum.map_join(paths, ",", fn _ -> "?" end)

    sql =
      "SELECT file_path,stamp FROM coding_file_marks WHERE #{@source} AND file_path IN (#{placeholders})"

    with {:ok, rows} <- DB.query_all(conn, sql, key(s) ++ paths) do
      {:ok, Map.new(rows, fn [path, stamp] -> {path, stamp} end)}
    end
  end

  # The rollouts of the sessions among these threads, each with when another
  # app's work there was last seen to end (`Inventory.holders/5`). A run a program
  # started (`codex exec`) is one command, over as its process is, and holds no session:
  # Fermix's own runs are such, and the folder of one must be free as it ends.
  def execute(conn, {:rollouts, s, ids}) when is_list(ids) do
    sql = """
    SELECT h.native_id,h.source_path,h.rested_at FROM coding_threads h JOIN coding_tasks t ON t.task_id=h.task_id
    WHERE t.home=? AND t.owner=? AND h.vendor=? AND h.role='primary' AND NOT #{Pages.by_program()}
      AND h.source_path IS NOT NULL AND h.native_id IN (SELECT value FROM json_each(?))
    """

    with {:ok, rows} <- DB.query_all(conn, sql, key(s) ++ [Jason.encode!(ids)]),
         do: {:ok, Map.new(rows, fn [id, path, at] -> {id, %{path: path, rested_at: at}} end)}
  end

  # The marks of the transcripts a full scan need not read again: those of
  # sessions whose folder it found and that have a title. A session whose
  # folder it could not read or find is looked at again until it is found,
  # and one under a stand-in (`Inventory.untitled/1`) until it is titled.
  def execute(conn, {:settled, s, paths}) when is_list(paths) and length(paths) <= 50 do
    placeholders = Enum.map_join(paths, ",", fn _ -> "?" end)

    sql = """
    SELECT m.file_path,m.stamp,t.folder_id,t.worktree_root,t.title FROM coding_file_marks m
    LEFT JOIN coding_threads h ON h.source_path=m.file_path AND h.vendor=m.vendor
      AND h.role='primary'
    LEFT JOIN coding_tasks t ON t.task_id=h.task_id AND t.home=m.home AND t.owner=m.owner
    WHERE m.home=? AND m.owner=? AND m.vendor=? AND m.file_path IN (#{placeholders})
    """

    with {:ok, rows} <- DB.query_all(conn, sql, key(s) ++ paths) do
      stand_in = Inventory.untitled(s.vendor)

      {again, settled} =
        Enum.split_with(rows, fn [_, _, id, root, title] ->
          refused?(id, root) or title == stand_in
        end)

      marks = Map.new(settled, fn [path, stamp | _] -> {path, stamp} end)
      {:ok, Map.drop(marks, Enum.map(again, &hd/1))}
    end
  end

  def execute(conn, :sources) do
    sql =
      "SELECT home,owner,vendor,generation,executor_id FROM coding_sources CROSS JOIN coding_executor"

    with {:ok, rows} <- DB.query_all(conn, sql, []) do
      {:ok,
       for(
         [h, o, v, g, id] <- rows,
         do: %{home: h, owner: o, vendor: v, generation: g, executor_id: id}
       )}
    end
  end

  def execute(conn, {:writes, now}) when is_integer(now), do: Pages.writes(conn, now)

  def execute(conn, {:lapse, since, now}) when is_integer(since) and is_integer(now) do
    DB.in_transaction(conn, fn -> Pages.lapse(conn, since, now) end)
  end

  def execute(conn, {:settle, now}) when is_integer(now),
    do: DB.in_transaction(conn, fn -> Pages.settle(conn, now) end)

  def execute(conn, {:forget, scope, id, revision}) when is_binary(id) and is_integer(revision) do
    DB.in_transaction(conn, fn -> Inventory.forget(conn, scope, id, revision) end)
  end

  # The transcripts of the sessions a source lists that only the agent
  # wrote, the oldest observed first, for a complete scan to look for.
  def execute(conn, {:transcripts, s}) do
    sql = """
    SELECT t.task_id,t.revision,h.source_path FROM coding_tasks t
    JOIN coding_threads h ON h.thread_id=t.primary_thread
    WHERE t.home=? AND t.owner=? AND h.vendor=? AND #{@agents_own}
      AND h.source_path IS NOT NULL
    ORDER BY h.observed_at LIMIT #{@transcripts}
    """

    DB.query_all(conn, sql, key(s))
  end

  def execute(conn, {:vanished, s, gone}) when is_list(gone) and length(gone) <= @transcripts do
    DB.in_transaction(conn, fn -> Inventory.vanish(conn, s, gone) end)
  end

  # The same for a source whose sessions have no file: a complete look names them all. As
  # many leave at one look as a look for files takes, and the rest at the next.
  def execute(conn, {:listed, s, ids}) when is_list(ids) do
    sql = """
    SELECT t.task_id,t.revision FROM coding_tasks t
    JOIN coding_threads h ON h.thread_id=t.primary_thread
    WHERE t.home=?1 AND t.owner=?2 AND h.vendor=?3 AND #{@agents_own}
      AND h.source_path IS NULL AND h.native_id NOT IN (SELECT value FROM json_each(?4))
    ORDER BY h.observed_at LIMIT #{@transcripts}
    """

    DB.in_transaction(conn, fn ->
      with {:ok, gone} <- DB.query_all(conn, sql, key(s) ++ [Jason.encode!(ids)]),
           do: Inventory.vanish(conn, s, gone)
    end)
  end

  def execute(conn, {:preference, s, v}), do: known(v, fn -> preference(conn, s, v) end)

  def execute(conn, {:save_preference, s, v, rev, choice})
      when is_map(choice) and is_integer(rev),
      do: known(v, fn -> save_preference(conn, s, v, rev, choice) end)

  def execute(conn, {:profile, s, agent}), do: known(agent, fn -> profile(conn, s, agent) end)

  def execute(conn, {:folders, s, records}) when is_list(records) and length(records) <= 50 do
    DB.in_transaction(conn, fn -> folders(conn, s, records) end)
  end

  def execute(conn, {:ungrant, s, id, rev}) when is_binary(id) and is_integer(rev) do
    DB.in_transaction(conn, fn -> ungrant(conn, s, id, rev) end)
  end

  def execute(conn, {:folder, s, id}) when is_binary(id) do
    sql = """
    SELECT root,revision,approved,project_id FROM coding_project_roots
      WHERE home=? AND owner=? AND folder_id=?
    """

    case DB.query_all(conn, sql, [s.home, s.owner, id]) do
      {:ok, [[root, rev, approved, project]]} ->
        {:ok,
         %{folder_id: id, cwd: root, revision: rev, approved: approved == 1, project_id: project}}

      {:ok, []} ->
        {:error, :unknown_folder}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def execute(conn, {:grant, s, id, rev}) when is_binary(id) and is_integer(rev) do
    DB.in_transaction(conn, fn -> grant(conn, s, id, rev) end)
  end

  # Newest first, before the turn `before_seq` names, the newest of all
  # without one.
  def execute(conn, {:details, task, before_seq, limit})
      when is_map(task) and (is_nil(before_seq) or is_integer(before_seq)) and limit in 1..50 do
    sql = """
    SELECT v.seq,v.turn_id,v.intent,h.role,h.vendor,v.status,v.requested_model,
      #{ModelLabels.sql("h.vendor", "v.requested_model")},v.observed_model,
      #{ModelLabels.sql("h.vendor", "v.observed_model")},
      v.started_at,v.ended_at,v.failure,v.vendor_message,v.limits_reached,v.usage,
      CASE WHEN v.intent='external' THEN v.actor ELSE 'code' END,v.cursor_start,
      CASE WHEN v.native_turn IS NOT NULL THEN v.cursor_end END
      FROM coding_turns v JOIN coding_threads h ON h.thread_id=v.thread_id
    WHERE v.task_id=?1 AND (?2 IS NULL OR v.seq<?2) AND v.ended_at IS NOT NULL
    ORDER BY v.seq DESC LIMIT ?3
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [task.task_id, before_seq, min(limit, 25)]) do
      turns =
        for [
              seq,
              id,
              intent,
              role,
              vendor,
              status,
              asked,
              asked_label,
              model,
              model_label,
              began,
              ended,
              failure,
              said,
              limits,
              usage,
              source,
              previous,
              turn_ref
            ] <-
              rows do
          turn = %{
            seq: seq,
            turn_id: id,
            intent: intent,
            role: role,
            agent: vendor,
            status: Protocol.outcome(status),
            requested_model: asked,
            requested_model_label: asked_label,
            observed_model: model,
            observed_model_label: model_label,
            started_at: began,
            ended_at: ended,
            failure: failure,
            vendor_message: said,
            usage: counts(usage),
            source: source,
            previous_ref: previous,
            turn_ref: turn_ref
          }

          LimitsReached.put(turn, limits)
        end

      turns = for turn <- worded(turns), do: Map.put(turn, :failure_message, said(turn))
      {:ok, %{turns: turns, task_id: task.task_id, revision: task.revision}}
    end
  end

  # What a history page says of the turns its items ran in.
  def execute(conn, {:turns, task, turns})
      when is_map(task) and is_list(turns) and length(turns) <= 50 do
    with {:ok, found} <- Segments.turns(conn, task, turns), do: {:ok, worded(found)}
  end

  # A session's time is when it last did something. A pin, a name, an
  # archive or a project is the owner's: the revision tells clients. A name
  # makes the title the owner's (`named`); an archive or a project is
  # filing (`membership` manual), which leaves the title to the agent.
  def execute(conn, {:update, s, req}) when is_map(req),
    do: DB.in_transaction(conn, fn -> update(conn, s, req, nil) end)

  def execute(_conn, _op), do: {:error, :invalid_catalog_operation}

  # What is asked under a name on no list is asked of nothing.
  defp known(name, run),
    do: if(Harnesses.member?(name), do: run.(), else: {:error, :invalid_catalog_operation})

  defp preference(conn, s, v) do
    sql = "SELECT preference,revision FROM coding_permissions WHERE #{@source}"

    case DB.query_all(conn, sql, [s.home, s.owner, v]) do
      {:ok, []} ->
        {:ok, {%{}, 0}}

      {:ok, [[value, rev]]} ->
        with {:ok, fields} <- Jason.decode(value), do: {:ok, {fields, rev}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp save_preference(conn, s, v, rev, choice) do
    sql = """
    INSERT INTO coding_permissions(home,owner,vendor,preference,revision)
    SELECT ?1,?2,?3,?4,?5+1 WHERE ?5=0 OR EXISTS(
      SELECT 1 FROM coding_permissions WHERE home=?1 AND owner=?2 AND vendor=?3)
    ON CONFLICT(home,owner,vendor) DO UPDATE SET preference=excluded.preference,
      revision=excluded.revision WHERE revision=?5
    """

    with {:ok, encoded} <- Jason.encode(choice) do
      case DB.execute_changes(conn, sql, [s.home, s.owner, v, encoded, rev]) do
        {:ok, 1} -> {:ok, %{revision: rev + 1}}
        {:ok, _} -> {:error, :stale_options}
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, _} -> {:error, :invalid_permission}
    end
  end

  # The source a Send runs under: whatever account the CLI is signed in to.
  # With none, Code is not set up for the agent here, as opening says too.
  defp profile(conn, s, agent) do
    sql = "SELECT generation,coverage FROM coding_sources WHERE #{@source}"

    case DB.query_all(conn, sql, [s.home, s.owner, agent]) do
      {:ok, [[_, "missing"]]} -> {:error, :cli_unavailable}
      {:ok, [[generation, _]]} -> {:ok, generation}
      {:ok, []} -> {:error, :agent_not_set_up}
      {:error, reason} -> {:error, reason}
    end
  end

  defp update(conn, s, req, renamed) do
    sql = """
    UPDATE coding_tasks SET title=COALESCE(?1,title),named=CASE WHEN ?1 IS NOT NULL THEN 1 ELSE named END,
      pinned=COALESCE(?2,pinned),archived=COALESCE(?3,archived),
      membership=CASE WHEN ?4=1 OR ?3 IS NOT NULL THEN 'manual' ELSE membership END,
      project_id=CASE WHEN ?4=1 THEN ?5 ELSE project_id END,renamed_at=COALESCE(?10,renamed_at),
      revision=revision+1
      WHERE home=?6 AND owner=?7 AND task_id=?8 AND (?10 IS NOT NULL OR revision=?9
      AND NOT EXISTS(SELECT 1 FROM coding_turns WHERE task_id=?8 AND ended_at IS NULL))
      RETURNING task_id,project_id,revision
    """

    update = if req["project_id"] || req["ungrouped"], do: 1, else: 0

    args = [
      req["title"],
      flag(req["pinned"]),
      flag(req["archived"]),
      update,
      req["project_id"],
      s.home,
      s.owner,
      req["task_id"],
      req["expected_rev"],
      renamed
    ]

    if Enum.take(args, 3) == [nil, nil, nil] and update == 0,
      do: {:error, :empty_update},
      else: Messages.naming(conn, req["task_id"], fn -> updated(conn, sql, args, update) end)
  end

  defp updated(conn, sql, args, 0), do: update_task(conn, sql, args)

  defp updated(conn, sql, args, 1) do
    with {:ok, task} <- update_task(conn, sql, args),
         :ok <- Recaps.moved(conn, task.task_id),
         do: {:ok, task}
  end

  # Each stored word goes through the contract's one rule once a page: a
  # word it no longer has reads `operation_failed`, logged once however
  # many of the page's turns hold it.
  defp worded(turns) do
    words = turns |> Enum.map(& &1.failure) |> Enum.uniq() |> Map.new(&{&1, Protocol.failure(&1)})

    Enum.map(turns, &%{&1 | failure: Map.fetch!(words, &1.failure)})
  end

  # The sentence for such a word, as the harness of its turn has it.
  defp said(%{failure: failure, agent: agent}), do: Protocol.failure_message(failure, agent)

  defp counts(nil), do: nil

  defp counts(bytes) do
    case Jason.decode(bytes) do
      {:ok, data} when is_map(data) ->
        Map.take(data, ~w(scope input output total reasoning cached))

      _ ->
        nil
    end
  end

  defp flag(nil), do: nil
  defp flag(true), do: 1
  defp flag(false), do: 0

  defp update_task(conn, sql, args) do
    case DB.query_all(conn, sql, args) do
      {:ok, [[id, project, rev]]} -> {:ok, %{task_id: id, project_id: project, revision: rev}}
      {:ok, []} -> {:error, :stale_or_active}
      {:error, reason} -> {:error, reason}
    end
  end

  defp folders(conn, s, records) do
    Enum.reduce_while(records, {:ok, []}, fn row, {:ok, rows} ->
      with {:ok, handle, _moved} <- Inventory.folder(conn, s, row),
           {:ok, folder} <- execute(conn, {:folder, s, handle}) do
        view = folder |> Map.delete(:cwd) |> Map.put(:name, Path.basename(row.cwd))
        {:cont, {:ok, [view | rows]}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # A grant covers its folder and every folder inside it, found now or later.
  defp grant(conn, s, id, rev) do
    sql = """
    UPDATE coding_project_roots SET granted=1,approved=1,revision=revision+1
    WHERE home=? AND owner=? AND folder_id=? AND revision=? RETURNING root
    """

    cover = """
    UPDATE coding_project_roots SET approved=1,revision=revision+1
    WHERE home=?1 AND owner=?2 AND approved=0 AND substr(root,1,length(?3)+1)=?3||'/'
    """

    case DB.query_all(conn, sql, [s.home, s.owner, id, rev]) do
      {:ok, [[root]]} ->
        with :ok <- DB.execute(conn, cover, [s.home, s.owner, root]), do: {:ok, :approved}

      {:ok, []} ->
        {:error, :stale_folder}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Removing a grant takes back every folder no other grant still covers,
  # and names them so their running work stops. A folder covered by a grant
  # on a folder around it is revoked there.
  defp ungrant(conn, s, id, rev) do
    sql = """
    SELECT c.root,c.approved,EXISTS(SELECT 1 FROM coding_project_roots g
      WHERE g.home=c.home AND g.owner=c.owner AND g.granted=1 AND substr(c.root,1,length(g.root)+1)=g.root||'/')
    FROM coding_project_roots c WHERE c.home=? AND c.owner=? AND c.folder_id=? AND c.revision=?
    """

    case DB.query_all(conn, sql, [s.home, s.owner, id, rev]) do
      {:ok, [[_, _, 1]]} -> {:error, :access_inherited}
      {:ok, [[root, approved, 0]]} -> withdraw(conn, s, id, root, approved == 1)
      {:ok, []} -> {:error, :stale_folder}
      {:error, reason} -> {:error, reason}
    end
  end

  defp withdraw(conn, s, id, root, held) do
    own = """
    UPDATE coding_project_roots SET granted=0,approved=0,revision=revision+1
    WHERE home=? AND owner=? AND folder_id=?
    """

    inside = """
    UPDATE coding_project_roots SET approved=0,revision=revision+1
    WHERE home=?1 AND owner=?2 AND approved=1 AND granted=0 AND substr(root,1,length(?3)+1)=?3||'/'
      AND NOT EXISTS(SELECT 1 FROM coding_project_roots g WHERE g.home=?1 AND g.owner=?2 AND g.granted=1
        AND substr(coding_project_roots.root,1,length(g.root)+1)=g.root||'/')
    RETURNING folder_id
    """

    with :ok <- DB.execute(conn, own, [s.home, s.owner, id]),
         {:ok, rows} <- DB.query_all(conn, inside, [s.home, s.owner, root]) do
      lost = if held, do: [id | List.flatten(rows)], else: List.flatten(rows)
      with :ok <- Recaps.withdrawn(conn, s, lost), do: {:ok, {:revoked, lost}}
    end
  end

  defp update_source(conn, s, sets, args) do
    sql =
      "UPDATE coding_sources SET #{sets} WHERE #{@generation} AND coverage!='missing'"

    case DB.execute_changes(conn, sql, args ++ binding_key(s)) do
      {:ok, 1} -> {:ok, :updated}
      {:ok, 0} -> {:error, :not_authorized}
      {:error, reason} -> {:error, reason}
    end
  end

  defp coverage(status) when status in [:complete, :indexing],
    do: {:ok, Atom.to_string(status), nil}

  defp coverage({:incomplete, reason}) do
    if Protocol.coverage_reason?(reason),
      do: {:ok, "incomplete", reason},
      else: {:error, :invalid_field}
  end

  defp coverage(_status), do: {:error, :invalid_field}

  defp refused?(id, root) when is_binary(id) and is_binary(root), do: Inventory.refused?(id, root)
  defp refused?(_id, _root), do: false

  defp key(s), do: [s.home, s.owner, s.vendor]
  defp binding_key(s), do: key(s) ++ [s.generation]
  defp decode_cursor(nil), do: {:ok, nil}
  defp decode_cursor(json), do: Jason.decode(json)
end
