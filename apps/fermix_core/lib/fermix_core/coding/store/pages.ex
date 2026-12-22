defmodule FermixCore.Coding.Store.Pages do
  @moduledoc "Owner and profile scoped list pages. A change invalidates an old cursor explicitly."
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.GitState
  alias FermixCore.Coding.Store.Inventory
  alias FermixCore.Coding.Store.ModelLabels
  alias FermixCore.StoreSql, as: DB

  # Another app worked in a session in the last minute: the newest record of
  # its native file (`observed_at`: the newest dated one of a Claude session)
  # is more than a few seconds past the end of Fermix's own last write there,
  # a turn, a name its CLI took from Fermix or made for it (`renamed_at`), or
  # the records its process left as it ended, where only its end was seen
  # (`closed_at`; the records of a close recorded from its start never count
  # as a write, `Inventory`), since the agent itself writes a few rows after
  # its result. `?1` is the time it is read at, the first parameter of every
  # query that holds it.
  @written_s 60
  @own_tail_s 5
  @written """
    h.observed_at>?1-#{@written_s} AND h.observed_at>MAX(COALESCE((SELECT MAX(x.ended_at) FROM coding_turns x
      WHERE x.task_id=t.task_id AND x.intent!='external'),0),COALESCE(t.renamed_at,0),
      CASE WHEN h.closing_at IS NULL THEN COALESCE(h.closed_at,0) ELSE 0 END)+#{@own_tail_s}
  """

  # The last turn may be a review. Never present its model as the one
  # selected on the primary thread or let a nested review replace its owner.
  @attributes """
    r.revision,h.observed_at,vp.requested_model,COALESCE(vp.observed_model,h.model),
    CASE WHEN vp.observed_model IS NOT NULL THEN 'confirmed'
         WHEN vp.ended_at IS NULL AND vp.turn_id IS NOT NULL THEN 'pending'
         WHEN vp.turn_id IS NULL AND h.model IS NOT NULL THEN 'confirmed' ELSE 'unknown' END,
    (SELECT x.status FROM coding_turns x WHERE x.task_id=t.task_id AND x.ended_at IS NOT NULL AND x.status!='observed'
     ORDER BY x.seq DESC LIMIT 1),
    (SELECT x.thread_id FROM coding_turns x WHERE x.task_id=t.task_id AND x.intent='review_once'
     ORDER BY x.seq DESC LIMIT 1),
    CASE WHEN v.ended_at IS NULL THEN v.turn_id END,
    CASE WHEN v.ended_at IS NULL THEN a.vendor END, h.native_id IS NOT NULL,
    (SELECT COUNT(*) FROM coding_threads x WHERE x.task_id=t.task_id AND x.role!='primary'),
    EXISTS (SELECT 1 FROM coding_config_reviews g WHERE g.state='pending' AND
      (g.directory=t.worktree_root OR substr(g.directory,1,length(t.worktree_root)+1)=t.worktree_root||'/')),
    #{@written},#{ModelLabels.sql("h.vendor", "h.model")},
    #{ModelLabels.sql("h.vendor", "COALESCE(vp.observed_model,h.model)")},
    #{ModelLabels.sql("h.vendor", "vp.requested_model")},h.quiet,t.git,
    v.ended_at IS NULL AND v.intent='review_once',
    EXISTS (SELECT 1 FROM coding_reservations g WHERE g.holder=h.thread_id AND g.state='fenced')
  """
  @attribute_keys ~w(folder_revision observed_at selected_model effective_model model_state last_result review_id
    active_turn_id active_agent resumable children configuration_pending written model_label
    effective_model_label selected_model_label quiet git reviewing fenced)a

  @tables """
  FROM coding_tasks t JOIN coding_threads h ON h.thread_id=t.primary_thread
  JOIN coding_sources s ON s.home=t.home AND s.owner=t.owner AND s.vendor=h.vendor
  LEFT JOIN coding_project_roots r ON r.home=t.home AND r.owner=t.owner AND r.folder_id=t.folder_id
  LEFT JOIN coding_turns v ON v.task_id=t.task_id AND v.seq=(
    SELECT MAX(seq) FROM coding_turns WHERE task_id=t.task_id)
  LEFT JOIN coding_threads a ON a.thread_id=v.thread_id
  LEFT JOIN coding_turns vp ON vp.task_id=t.task_id AND vp.seq=(
    SELECT MAX(seq) FROM coding_turns WHERE task_id=t.task_id AND thread_id=h.thread_id)
  """

  # The session's own latest Fermix turn, whose model, effort and Ultracode
  # position the next one keeps. A review of it runs apart, and a turn
  # another app ran says nothing of them.
  @latest """
    FROM coding_turns x WHERE x.task_id=t.task_id AND x.thread_id=h.thread_id
    AND x.intent!='external' ORDER BY x.seq DESC LIMIT 1
  """
  @sent "(SELECT x.requested_model #{@latest}),(SELECT x.effort #{@latest}),(SELECT x.ultracode #{@latest})"

  # The list's order: a session waiting on the owner first, then pinned,
  # then by last activity, the task ID breaking ties.
  @attention "CASE WHEN v.status='needs_input' THEN 0 ELSE 1 END"

  @select """
    SELECT t.task_id,t.revision,t.title,t.folder_id,r.root,t.project_id,t.updated_at,t.pinned,t.archived,
      h.vendor,h.model,h.source,h.holder,CASE WHEN s.coverage='missing' THEN 0 ELSE r.approved END,
      CASE WHEN s.coverage='missing' THEN 'unavailable' WHEN v.status='observed' THEN h.holder ELSE v.status END,#{@attributes}
    #{@tables}
  """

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
    filters = Map.take(query, [:project_id, :archived, :filter, :search])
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

      cursor = token(0, rev, secret, change_key(scope))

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
         {:ok, seq} <- offset(cursor, 0, secret, key),
         :ok <- contiguous(conn, seq, rev),
         {:ok, sources} <- coverage(conn, s),
         {:ok, events} <- latest(conn, s, seq, limit),
         {:ok, entries} <- changed_rows(conn, s, events, now),
         {:ok, page} <- pack(entries, limit, & &1) do
      more = length(events) > length(page)
      through = if more, do: hd(Enum.at(events, length(page) - 1)), else: rev
      {removed, rows} = Enum.split_with(page, &Map.has_key?(&1, :removed))

      {:ok,
       %{
         rows: rows,
         removed: removed,
         more: more,
         revision: rev,
         coverage: sources,
         change_cursor: token(0, through, secret, key)
       }}
    else
      {:ok, _} -> {:error, :invalid_index}
      {:error, why} -> {:error, why}
    end
  end

  defp change_key(s) do
    s
    |> Map.take([:home, :owner, :executor_id, :binding_revision, :actor, :generation])
    |> Map.put(:scope, "row_changes")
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

  defp changed_rows(_conn, _s, [], _now), do: {:ok, []}

  defp changed_rows(conn, s, events, now) do
    ids = for [_, id, _, 0] <- events, do: id

    sql = """
    #{@select}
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

  @doc "The titles the owner's list shows for these tasks. A task the list hides has none."
  @spec titles(term(), map(), [String.t()]) ::
          {:ok, %{String.t() => String.t()}} | {:error, term()}
  def titles(conn, s, ids) when is_map(s) and is_list(ids) and length(ids) <= 100 do
    sql = """
    SELECT t.task_id,t.title #{@tables}
    WHERE t.home=? AND t.owner=? AND t.title IS NOT NULL
      AND t.task_id IN (SELECT value FROM json_each(?))
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [s.home, s.owner, Jason.encode!(ids)]) do
      {:ok, Map.new(rows, fn [id, title] -> {id, title} end)}
    end
  end

  defp rows(conn, scope, query, after_place, limit, now) do
    sql = """
    #{String.replace_prefix(@select, "  SELECT ", "  SELECT #{@attention},")}
    WHERE t.home=?2 AND t.owner=?3 AND (?4 IS NULL OR t.project_id=?4) AND t.archived=?5
      AND (?6 IS NULL OR instr(lower(t.title),lower(?6))>0)
      AND (?7 IS NULL OR (?7='ungrouped' AND t.project_id IS NULL) OR (?7='pinned' AND t.pinned=1) OR (?7='attention' AND v.status='needs_input') OR
        (?7='active' AND ((h.holder='external' AND h.quiet=0) OR v.status IN ('reserved','dispatching','running','needs_input','stopping'))))
      AND (?9 IS NULL OR (#{@attention},-t.pinned,-t.updated_at,t.task_id)>(?9,?10,?11,?12))
    ORDER BY #{@attention},t.pinned DESC,t.updated_at DESC,t.task_id
    LIMIT ?8
    """

    archived = if query[:archived], do: 1, else: 0
    [attention, pinned, updated, id] = after_place || [nil, nil, nil, nil]

    DB.query_all(conn, sql, [
      now,
      scope.home,
      scope.owner,
      query[:project_id],
      archived,
      query[:search],
      query[:filter],
      limit + 1,
      attention,
      pinned && -pinned,
      updated && -updated,
      id
    ])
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

  # Reserve room for the home to add the largest project label and
  # unread count to each row, plus the Code envelope. Continue after the
  # last row actually returned, even for multi-byte names and models.
  defp pack(rows, limit, convert) do
    budget = 28_000

    {page, _} =
      Enum.reduce_while(Enum.take(rows, limit), {[], 0}, fn data, {acc, size} = state ->
        row = convert.(data)
        reserve = if row[:project_id], do: 640, else: 96
        n = size + byte_size(Jason.encode!(row)) + reserve
        if n > budget, do: {:halt, state}, else: {:cont, {[row | acc], n}}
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
    # apps read `activity` and `last_result`, never it, and read a quiet
    # hold from `activity` and `allowed_actions`. The vendor's own word for
    # where a session came from stays on its helpers' rows.
    |> Map.drop([:status, :source, :quiet, :reviewing, :fenced])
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
    do: %{row | allowed_actions: ~w(forget)}

  defp gate(row, _name, nil), do: row

  defp folder_name("/" <> _ = cwd) do
    name = Path.basename(cwd)

    if byte_size(name) in 1..255 and String.valid?(name) and
         String.trim(name) not in ["", ".", "..", "/"] and
         not Regex.match?(~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u, name),
       do: name
  end

  defp folder_name(_cwd), do: nil

  defp annotate(fields, attrs) do
    {resumable, data} = Map.pop(Map.new(Enum.zip(@attribute_keys, attrs)), :resumable)
    {written, data} = Map.pop(data, :written)

    data = %{
      data
      | configuration_pending: data.configuration_pending == 1,
        quiet: data.quiet == 1,
        reviewing: data.reviewing == 1,
        fenced: data.fenced == 1,
        git: GitState.read(data.git)
    }

    merged = Map.merge(fields, data)
    {reason, actions} = actions(merged, resumable)

    Map.merge(merged, %{
      last_result: Protocol.outcome(merged.last_result),
      restriction: reason,
      allowed_actions: actions,
      needs_input: merged.status == "needs_input",
      activity: activity(Map.put(merged, :written, written == 1))
    })
  end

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
    if elsewhere?(row) or row[:written] == true, do: "open_elsewhere", else: "idle"
  end

  @doc """
  Whether another app works in the session now: it holds it and does not
  sit at its prompt. A session another app holds quietly takes a turn from
  Fermix (`Executor.ClaudeHost.live/1` decides which).
  """
  @spec elsewhere?(map()) :: boolean()
  def elsewhere?(%{holder: "external", quiet: false}), do: true

  def elsewhere?(%{holder: holder, quiet: quiet}) when is_binary(holder) and is_boolean(quiet),
    do: false

  @doc "When the earliest minute of another app's writes now open ends, nil when none is open."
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

  @doc "How long after Fermix's own write to a session the agent's rows are still Fermix's, in seconds."
  @spec own_tail_s() :: pos_integer()
  def own_tail_s, do: @own_tail_s

  @doc """
  End the minutes that closed after `since` and by `now` with a row change
  that brings the row's time to the last write, never on a session Fermix
  is running a turn on, whose row that turn moves. Runs inside the caller's
  transaction.
  """
  @spec lapse(term(), integer(), integer()) :: {:ok, [map()]} | {:error, term()}
  def lapse(conn, since, now) when is_integer(since) and is_integer(now) do
    sql = """
    UPDATE coding_tasks SET revision=revision+1,updated_at=MAX(updated_at,COALESCE((SELECT observed_at
      FROM coding_threads WHERE thread_id=coding_tasks.primary_thread),0)) WHERE task_id IN (
      SELECT t.task_id FROM coding_tasks t JOIN coding_threads h ON h.thread_id=t.primary_thread
      WHERE #{@written} AND h.observed_at<=?-#{@written_s}
        AND NOT EXISTS (SELECT 1 FROM coding_turns v WHERE v.task_id=t.task_id AND v.ended_at IS NULL))
    RETURNING home,owner
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [since, now]),
         {:ok, [[executor]]} <- DB.query_all(conn, "SELECT executor_id FROM coding_executor", []) do
      scopes =
        for {[home, owner], n} <- Enum.frequencies(rows),
            do: %{home: home, owner: owner, executor_id: executor, changed: n}

      {:ok, scopes}
    end
  end

  defp actions(%{status: "unavailable"}, _), do: {"missing_cli", ~w(forget)}
  defp actions(%{restricted: true}, _), do: {"access_required", ~w(grant forget)}

  # The history of a session at work holds what the owner asked and all that
  # came before, which the turn's live view does not.
  defp actions(%{status: "stopping"}, _), do: {"stopping", ~w(open history)}
  defp actions(%{status: "needs_input"}, _), do: {nil, ~w(open history answer cancel)}

  # A review runs on the exact instruction the owner confirmed.
  defp actions(%{status: "running", active_agent: "codex", reviewing: false}, _),
    do: {nil, ~w(open history cancel steer)}

  defp actions(%{active_turn_id: id}, _) when is_binary(id), do: {nil, ~w(open history cancel)}

  # Only while the process of the turn that got lost may still be at work,
  # which its fence says. Once it is proven gone the session is free, its last
  # result still unknown, and the owner's next message continues it. A review
  # its settings wait for cannot be read or approved before that either.
  defp actions(%{last_result: "unknown", holder: "unknown", fenced: true}, _),
    do: {"outcome_unknown", ~w(open history)}

  # A pending review refuses every launch; reading the history launches nothing.
  defp actions(%{configuration_pending: true}, _),
    do: {"vendor_config_changed", ~w(open history configuration)}

  # Codex reports no hold by another app, only a refused resume, so a
  # Codex session it marked can still try a turn. Claude's list is exact,
  # and a Claude session another app holds at its prompt takes a turn.
  defp actions(%{holder: "external", quiet: false, agent: "codex"}, _),
    do: {"external_writer", ~w(open history notify turn fork)}

  defp actions(%{holder: "external", quiet: false}, _),
    do: {"external_writer", ~w(open history notify fork)}

  defp actions(_, 0), do: {"missing_native_session", ~w(open update forget)}

  defp actions(%{holder: "unknown"}, _),
    do: {"verification_required", ~w(open history options update forget)}

  defp actions(_, _), do: {nil, ~w(open history options turn fork update forget)}

  @spec children(term(), map(), String.t(), String.t() | nil, pos_integer(), integer()) ::
          {:ok, map()} | {:error, term()}
  # One row per helper, with its latest turn's status, in thread order;
  # `next_cursor` names the last helper, so a change to the session since
  # does not end the paging.
  def children(conn, s, id, cursor, limit, now)
      when is_map(s) and is_binary(id) and limit in 1..50 and is_integer(now) do
    key = Protocol.digest(%{home: s.home, owner: s.owner, task: id, children: true})

    sql = """
    SELECT h.thread_id,h.role,h.vendor,h.source,h.holder,h.observed_at,h.model,
      #{ModelLabels.sql("h.vendor", "h.model")},h.parent_turn,v.status
    FROM coding_threads h LEFT JOIN coding_turns v ON v.turn_id=(
      SELECT x.turn_id FROM coding_turns x WHERE x.thread_id=h.thread_id ORDER BY x.seq DESC LIMIT 1)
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
    keys =
      ~w(thread_id role agent source holder observed_at model model_label source_turn_id status)a

    fields = Map.new(Enum.zip(keys, row))

    case child_status(fields.status) do
      nil -> Map.delete(fields, :status)
      status -> %{fields | status: status}
    end
  end

  @child_status %{
    "reserved" => "running",
    "dispatching" => "running",
    "running" => "running",
    "needs_input" => "running",
    "stopping" => "running",
    "completed" => "completed",
    "failed" => "failed",
    "interrupted" => "stopped"
  }

  @doc """
  A child thread's status, read as a step's: its turn while it goes is
  running, and a turn with no known end, or no turn, has none.
  """
  @spec child_status(String.t() | nil) :: String.t() | nil
  def child_status(status) when is_binary(status) or is_nil(status),
    do: Map.get(@child_status, status)

  @doc "Local lookup only. Native IDs, paths and handles never form the companion response."
  @spec details(term(), map(), String.t(), integer()) :: {:ok, map()} | {:error, term()}
  def details(conn, scope, id, now) when is_map(scope) and is_binary(id) and is_integer(now) do
    sql = """
    SELECT s.coverage,r.approved,t.task_id,t.revision,t.title,t.folder_id,t.project_id,t.worktree_root,r.root,
      h.thread_id,h.vendor,h.native_id,h.model_provider,h.model,h.mode,h.source,h.holder,
      h.source_path,CASE WHEN v.status='observed' THEN h.holder ELSE v.status END,s.generation,h.effective,v.failure,v.vendor_message,v.observed_model,
      #{ModelLabels.sql("a.vendor", "v.observed_model")},v.started_at,v.last_activity,v.ended_at,t.source_task,t.source_revision,t.artifact_id,t.purpose,h.notify_turn,t.updated_at,#{@sent},#{@attributes}
    #{@tables}
    WHERE t.home=? AND t.owner=? AND t.task_id=?
    """

    case DB.query_all(conn, sql, [now, scope.home, scope.owner, id]) do
      {:ok, [["missing" | _]]} -> {:error, :cli_unavailable}
      {:ok, [[_, approved | row]]} -> opened(details_map(row), approved)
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

  defp details_map(row) do
    keys =
      ~w(task_id revision title folder_id project_id root cwd thread_id agent native_id
       model_provider model mode source holder source_path status generation effective failure vendor_message observed_model
       observed_model_label started_at last_activity ended_at source_task source_revision spec_id purpose notify_turn updated_at sent_model sent_effort ultracode)a

    {values, attrs} = Enum.split(row, length(keys))
    fields = annotate(Map.new(Enum.zip(keys, values)), attrs)
    fields = place(fields, fields.folder_id, fields.cwd)
    fields = Map.put(fields, :notify_when_finished, is_binary(fields.notify_turn))
    fields = Map.update!(fields, :ultracode, &(&1 && &1 == 1))

    case fields.effective && Jason.decode(fields.effective) do
      {:ok, policy} when is_map(policy) -> %{fields | effective: policy}
      _ -> %{fields | effective: nil}
    end
  end

  defp token(rev, offset, secret, scope) do
    page = <<rev::64, offset::64>>
    mac = :crypto.mac(:hmac, :sha256, secret, [scope, page])
    Base.url_encode64(page <> mac, padding: false)
  end

  defp offset(nil, _, _, _), do: {:ok, 0}

  defp offset(encoded, rev, secret, scope)
       when is_binary(encoded) and byte_size(encoded) <= 128 do
    with {:ok, <<^rev::64, n::64, _mac::binary-size(32)>>} <-
           Base.url_decode64(encoded, padding: false),
         true <- :crypto.hash_equals(encoded, token(rev, n, secret, scope)) do
      {:ok, n}
    else
      _ -> {:error, :stale_page}
    end
  end

  defp offset(_bad, _, _, _), do: {:error, :stale_page}
end
