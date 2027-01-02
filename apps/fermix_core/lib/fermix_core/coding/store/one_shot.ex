defmodule FermixCore.Coding.Store.OneShot do
  @moduledoc """
  Machine half of a chat or scheduled run. The home owns the delivery
  projection. An execution claim exists before any CLI can be dispatched.
  The only transferable handle is a completed native thread in its lineage.

  A run's work is done by an adapter, and then the home ends the run
  (`:finish`), or it is a turn of a session in Code (`Store.Turn`). Such a turn
  takes over the run's place (`Admission.hand_over/3`), the run ends with it
  (`end_run/3`) and in no other way, and the home reads how (`:read`).
  """

  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Admission
  alias FermixCore.Coding.Store.ConfigReview
  alias FermixCore.Harness.VendorConfig
  alias FermixCore.StoreSql, as: DB

  # The last two are those of a row an earlier engine wrote for a Codex Cloud task.
  @active ~w(starting running submitting polling)
  @ended ~w(completed failed blocked cancelled interrupted)
  # How much a run may leave for the home, as JSON, in bytes.
  @report_limit 131_072
  # How many runs with a report nobody took are named at once.
  @untaken 128

  @spec lineage(map()) :: String.t()
  def lineage(%{origin_kind: "scheduled", parent_job_id: id}) when is_binary(id) and id != "",
    do: "job:" <> id

  def lineage(%{origin_kind: "chat", origin_session_id: id}) when is_binary(id),
    do: "chat:" <> id

  def lineage(%{id: id}) when is_binary(id), do: "run:" <> id

  @doc "Whether somebody is there to answer what a run of `lineage` is asked: its chat alone is."
  @spec attended?(String.t()) :: boolean()
  def attended?("chat:" <> _session), do: true
  def attended?(lineage) when is_binary(lineage), do: false

  @spec claim(map(), String.t(), pos_integer()) :: map()
  def claim(%{id: id} = run, home, limit)
      when is_binary(id) and is_binary(home) and is_integer(limit) do
    %{
      actor: lineage(run),
      request_id: id,
      home: home,
      source: :one_shot,
      holder: id,
      action: "run",
      digest: Protocol.digest(run),
      expected_rev: 0,
      generation: id,
      roots: Map.fetch!(run, :lock_roots),
      limit: limit
    }
  end

  @spec execute(term(), :adopt | tuple()) :: {:ok, term()} | {:error, term()}
  def execute(conn, :adopt) do
    with :ok <- DB.execute(conn, "UPDATE coding_executor SET adopted=1 WHERE singleton=1", []),
         do: {:ok, :adopted}
  end

  def execute(conn, {:resume, run, ref}) when is_map(run), do: resolve(conn, run, ref)

  # The session in which the last run of `run`'s lineage was completed there, or the one by the
  # harness's own ID `ref`. Whether a run may go on in it is asked as it starts (`:may_go_on`).
  def execute(conn, {:session_of, run, ref})
      when is_map(run) and (is_binary(ref) or ref == :latest) do
    sql = """
    SELECT task_id,native_id FROM coding_runs
    WHERE lineage=? AND vendor=? AND worktree_root=? AND status='completed'
      AND task_id IS NOT NULL AND (? IS NULL OR native_id=?)
    ORDER BY created_at DESC,run_id DESC LIMIT 1
    """

    exact = if ref != :latest, do: ref

    case DB.query_all(conn, sql, [lineage(run), run.vendor, run.worktree_root, exact, exact]) do
      {:ok, [[task, native]]} -> {:ok, %{task_id: task, native_id: native}}
      {:ok, []} -> {:error, :resume_not_owned}
      {:error, reason} -> {:error, reason}
    end
  end

  def execute(conn, {:transfer, vendor, native}) when is_binary(vendor) and is_binary(native) do
    sql = "UPDATE coding_runs SET transferred=1 WHERE vendor=? AND native_id=?"
    with :ok <- DB.execute(conn, sql, [vendor, native]), do: {:ok, :transferred}
  end

  def execute(conn, {:start, run, claim}) when is_map(run) and is_map(claim) do
    DB.in_transaction(conn, fn -> start(conn, run, claim) end)
  end

  def execute(conn, {:finish, id, status, outcome}) when is_binary(id) and is_binary(status),
    do: execute(conn, {:finish, id, status, outcome, nil})

  def execute(conn, {:finish, id, status, outcome, changes})
      when is_binary(id) and is_binary(status) do
    DB.in_transaction(conn, fn -> finish(conn, id, status, outcome, changes) end)
  end

  def execute(conn, {:session, id, native}) when is_binary(id) and is_binary(native) do
    sql =
      "UPDATE coding_runs SET native_id=? WHERE run_id=? AND (native_id IS NULL OR native_id=?)"

    case DB.execute_changes(conn, sql, [native, id, native]) do
      {:ok, 1} -> {:ok, :recorded}
      {:ok, 0} -> {:error, :unknown_thread}
      {:error, reason} -> {:error, reason}
    end
  end

  def execute(conn, {:running, id}) when is_binary(id) do
    sql = "UPDATE coding_runs SET status='running' WHERE run_id=? AND status='starting'"
    with :ok <- DB.execute(conn, sql, [id]), do: {:ok, :recorded}
  end

  # How run `id` stands or ended, and the session its work is in, if it is a turn's.
  def execute(conn, {:read, id}) when is_binary(id) do
    sql = """
    SELECT status,outcome,native_id,task_id,thread_id,turn_id,report FROM coding_runs WHERE run_id=?
    """

    case DB.query_all(conn, sql, [id]) do
      {:ok, [[status, outcome, native, task, thread, turn, report]]} ->
        {:ok,
         %{
           run_id: id,
           status: status,
           outcome: outcome,
           native_id: native,
           task_id: task,
           thread_id: thread,
           turn_id: turn,
           report: report && Jason.decode!(report)
         }}

      {:ok, []} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The runs that ended and left something the home has not taken, the oldest first.
  def execute(conn, :untaken) do
    sql = """
    SELECT run_id FROM coding_runs WHERE report IS NOT NULL ORDER BY created_at,run_id LIMIT ?
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [@untaken]), do: {:ok, List.flatten(rows)}
  end

  # The home has what the run left for it, so this computer keeps it no longer.
  def execute(conn, {:report_taken, id}) when is_binary(id) do
    case DB.execute_changes(conn, "UPDATE coding_runs SET report=NULL WHERE run_id=?", [id]) do
      {:ok, 1} -> {:ok, :taken}
      {:ok, 0} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  # Whether a run may go on in session `task`, as its begin asks once more (`may_begin/2`).
  # Each session it may not go on in answers alike, one that is not there among them.
  def execute(conn, {:may_go_on, %{run_id: id, home: home, owner: owner, task_id: task}})
      when is_binary(id) and is_binary(task) do
    sql = "SELECT primary_thread FROM coding_tasks WHERE home=? AND owner=? AND task_id=?"

    with {:ok, [[thread]]} <- DB.query_all(conn, sql, [home, owner, task]),
         :ok <- follows(conn, %{run_id: id, action: "continue", holder: thread}) do
      {:ok, :its_own}
    else
      {:ok, []} -> {:error, :resume_not_owned}
      {:error, reason} -> {:error, reason}
    end
  end

  # Whether a run may start in the folder `cwd` of the checkout `roots` names, as its begin asks
  # once more (`may_begin/2`). It is the one it was admitted on, whether its owner approved that
  # for Code or not.
  def execute(conn, {:may_work_in, %{run_id: id, roots: [root], cwd: cwd} = place})
      when is_binary(id) and is_binary(root) and is_binary(cwd),
      do: with(:ok <- admitted(conn, place), do: {:ok, :its_own})

  def execute(_conn, _op), do: {:error, :unknown_operation}

  @doc "The request ID of the turn that is run `id`'s work. The run's own receipt is under `id`."
  @spec turn_request(String.t()) :: String.t()
  def turn_request(id) when is_binary(id), do: "turn." <> id

  @doc """
  Whether a run's turn may begin as `claim` asks: the run was admitted for that
  harness and folder, is at work and has had no turn. To go on in a session it
  needs one that is still a run's: the last turn there is that of a completed
  run of its own lineage, whatever `{:resume, …}` said as the run started.
  """
  @spec may_begin(term(), map()) :: :ok | {:error, term()}
  def may_begin(conn, %{run_id: id} = claim) when is_binary(id),
    do: with(:ok <- admitted(conn, claim), do: follows(conn, claim))

  defp admitted(conn, %{run_id: id} = claim) do
    sql = """
    SELECT status,turn_id,lineage,vendor,json_extract(lock_roots_json,'$[0]') FROM coding_runs
    WHERE run_id=?
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [id]), do: ready(rows, claim)
  end

  defp ready([], _claim), do: {:error, :unknown_run}

  defp ready([[status | _]], _claim) when status not in ~w(starting running),
    do: {:error, :run_ended}

  defp ready([[_, turn | _]], _claim) when is_binary(turn), do: {:error, :run_has_turn}

  defp ready([[_, _, lineage | _]], %{actor: actor}) when lineage != actor,
    do: {:error, :invalid_claim}

  # It works in the checkout it was admitted on, or in a folder of that.
  defp ready([[_, _, _, vendor, root]], %{agent: vendor, roots: [root], cwd: cwd}),
    do: if(VendorConfig.inside?(cwd, root), do: :ok, else: {:error, :binding_mismatch})

  defp ready(_row, _claim), do: {:error, :binding_mismatch}

  defp follows(_conn, %{action: "start"}), do: :ok

  defp follows(conn, %{action: "continue"} = claim) do
    sql = """
    SELECT 1 FROM coding_threads h
    JOIN coding_runs last ON last.turn_id=(
      SELECT v.turn_id FROM coding_turns v WHERE v.task_id=h.task_id ORDER BY v.seq DESC LIMIT 1)
    JOIN coding_runs r ON r.run_id=? AND r.lineage=last.lineage
      AND (r.native_id IS NULL OR r.native_id=h.native_id)
    WHERE h.thread_id=? AND h.source='one_shot' AND last.status='completed' AND last.transferred=0
    """

    case DB.query_all(conn, sql, [claim.run_id, claim.holder]) do
      {:ok, [_row]} -> :ok
      {:ok, []} -> {:error, :resume_not_owned}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "The turn of `claim` is its run's work from now on."
  @spec begun(term(), map()) :: :ok | {:error, term()}
  def begun(conn, %{run_id: id} = claim) when is_binary(id) do
    sql = "UPDATE coding_runs SET task_id=?,thread_id=?,turn_id=? WHERE run_id=?"
    DB.execute(conn, sql, [claim.task_id, claim.holder, claim.turn_id, id])
  end

  @doc "The run that `turn` is the work of, nil for a turn of the owner's own."
  @spec of_turn(term(), String.t()) :: {:ok, String.t() | nil} | {:error, term()}
  def of_turn(conn, turn) when is_binary(turn) do
    case DB.query_all(conn, "SELECT run_id FROM coding_runs WHERE turn_id=?", [turn]) do
      {:ok, [[id]]} -> {:ok, id}
      {:ok, []} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "The session a run's turn opened is the run's, which a follow-up finds it by."
  @spec bound(term(), String.t(), String.t()) :: :ok | {:error, term()}
  def bound(conn, turn, native) when is_binary(turn) and is_binary(native) do
    with {:ok, id} when is_binary(id) <- of_turn(conn, turn),
         {:ok, :recorded} <- execute(conn, {:session, id, native}) do
      :ok
    else
      {:ok, nil} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Inside the transaction that settles run `id`'s turn. `ending` is how the run
  ended, what it changed of the startup files it watched (nil for nothing) and
  its report. Without one the turn got lost, and the run is interrupted, as any
  run that got lost. Nobody has looked yet at what it changed: its check stays
  open for the home's own end of it, which says so (`:finish`).
  """
  @spec end_run(term(), String.t(), map() | nil) :: :ok | {:error, term()}
  def end_run(conn, id, nil) when is_binary(id), do: record(conn, id, "interrupted", nil)

  def end_run(conn, id, %{
        status: status,
        outcome: outcome,
        changes: changes,
        report: %{} = report
      })
      when is_binary(id) and status in @ended and (is_binary(outcome) or is_nil(outcome)) and
             (is_map(changes) or is_nil(changes)) do
    with {:ok, report} <- kept(report),
         :ok <- ConfigReview.one_shot(conn, id, changes),
         :ok <- record(conn, id, status, outcome),
         do: DB.execute(conn, "UPDATE coding_runs SET report=? WHERE run_id=?", [report, id])
  end

  def end_run(_conn, _id, _ending), do: {:error, :invalid_run_end}

  defp kept(report) do
    case Jason.encode(report) do
      {:ok, json} when byte_size(json) <= @report_limit -> {:ok, json}
      {:ok, _long} -> {:error, :report_too_large}
      {:error, _reason} -> {:error, :invalid_run_end}
    end
  end

  @doc """
  Whether session `h` is a run's, as SQL: a run's turn worked in it, and nobody else is known to
  have gone on in it since, in Code or outside (`taken_over/2`). One that an adapter's run left
  is none.
  """
  @spec its_session() :: String.t()
  def its_session do
    """
    (h.source='one_shot' AND EXISTS (SELECT 1 FROM coding_turns x
      JOIN coding_runs b ON b.turn_id=x.turn_id WHERE x.task_id=h.task_id))
    """
  end

  @doc """
  Whether a chat or a job started session `t`, as SQL: `chat` or `job` by the lineage of the run
  whose turn is the first there (`lineage/1`), and NULL for a session that neither started. It is
  how the session came to be, so it stays as it is when the owner goes on there (`taken_over/2`).
  """
  @spec started_by() :: String.t()
  def started_by do
    """
    (SELECT CASE WHEN b.lineage LIKE 'chat:%' THEN 'chat' WHEN b.lineage LIKE 'job:%' THEN 'job' END
      FROM coding_turns x JOIN coding_runs b ON b.turn_id=x.turn_id WHERE x.task_id=t.task_id
        AND x.seq=(SELECT MIN(y.seq) FROM coding_turns y WHERE y.task_id=t.task_id))
    """
  end

  @doc """
  The owner goes on in session `thread`, by a message from Code, or by a turn outside it that
  cannot be a run's own (`Segments.observe/4`). One that a run's turn worked in is theirs from
  then on, and no run goes on in it. A session an adapter's run left stays as it is.
  """
  @spec taken_over(term(), String.t()) :: :ok | {:error, term()}
  def taken_over(conn, thread) when is_binary(thread) do
    session = """
    UPDATE coding_threads AS h SET source='code' WHERE h.thread_id=? AND #{its_session()}
    """

    case DB.execute_changes(conn, session, [thread]) do
      {:ok, 1} ->
        DB.execute(conn, "UPDATE coding_runs SET transferred=1 WHERE thread_id=?", [thread])

      {:ok, 0} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Its settings are the ones it was admitted on (`ConfigReview.eligible/2`).
  defp start(conn, run, claim) do
    claim = Map.put(claim, :vendor_config, run[:vendor_config])

    with :ok <- recheck(conn, run),
         {:ok, {:new, _}} <- Admission.reserve(conn, claim),
         :ok <- insert(conn, run, claim),
         :ok <- watch(conn, run) do
      {:ok, :reserved}
    else
      {:ok, {:duplicate, _}} -> {:error, :duplicate_run}
      {:error, reason} -> {:error, reason}
    end
  end

  # A run on another computer, and one refused before it starts, watch nothing here.
  defp watch(conn, %{id: id, vendor_config: %{} = files}),
    do: ConfigReview.watch(conn, :one_shot, id, files)

  defp watch(_conn, _run), do: :ok

  defp insert(conn, run, claim) do
    sql = """
    INSERT INTO coding_runs(run_id,vendor,status,worktree_root,lock_roots_json,
      lineage,native_id,account_id,created_at)
    VALUES (?,?,?,?,?,?,?,?,?)
    """

    native = if is_binary(run[:resume]), do: run.resume
    created = DateTime.to_iso8601(Map.get(run, :created_at, DateTime.utc_now()))

    with {:ok, roots} <- Jason.encode(claim.roots) do
      DB.execute(conn, sql, [
        run.id,
        run.vendor,
        run.status,
        run.worktree_root,
        roots,
        claim.actor,
        native,
        run[:account_id],
        created
      ])
    end
  end

  defp recheck(conn, %{resume: ref} = run) when not is_nil(ref) do
    case resolve(conn, run, ref) do
      {:ok, ^ref} -> :ok
      {:ok, _changed} -> {:error, :resume_not_owned}
      {:error, reason} -> {:error, reason}
    end
  end

  defp recheck(_conn, _run), do: :ok

  defp resolve(conn, run, ref) do
    case DB.query_all(conn, "SELECT adopted FROM coding_executor WHERE singleton=1", []) do
      {:ok, [[0]]} -> {:ok, ref}
      {:ok, [[1]]} -> owned(conn, run, ref)
      {:ok, _} -> {:error, :invalid_executor_identity}
      {:error, reason} -> {:error, reason}
    end
  end

  defp owned(conn, run, ref) do
    sql = """
    SELECT native_id FROM coding_runs
    WHERE lineage=? AND vendor=? AND worktree_root=? AND account_id IS ?
      AND status='completed' AND transferred=0 AND native_id IS NOT NULL
      AND (? IS NULL OR native_id=?)
    ORDER BY created_at DESC,run_id DESC LIMIT 1
    """

    exact = if ref != :latest, do: ref
    args = [lineage(run), run.vendor, run.worktree_root, run[:account_id], exact, exact]

    case DB.query_all(conn, sql, args) do
      {:ok, [[id]]} -> {:ok, id}
      {:ok, []} -> {:error, :resume_not_owned}
      {:error, reason} -> {:error, reason}
    end
  end

  defp finish(conn, id, status, outcome, changes) do
    sql = """
    SELECT r.status,CASE WHEN r.turn_id IS NULL THEN 'none'
      WHEN EXISTS (SELECT 1 FROM coding_turns t WHERE t.turn_id=r.turn_id AND t.ended_at IS NULL)
      THEN 'open' ELSE 'over' END FROM coding_runs r WHERE r.run_id=?
    """

    case DB.query_all(conn, sql, [id]) do
      {:ok, [[_status, "open"]]} ->
        {:error, :turn_open}

      {:ok, [[previous, turn]]} when previous in @active ->
        with :ok <- ConfigReview.one_shot(conn, id, changes),
             :ok <- record(conn, id, status, outcome),
             :ok <- leave(conn, id, turn),
             do: {:ok, {:recorded, status}}

      {:ok, [[previous, "over"]]} ->
        with :ok <- compared(conn, id, changes), do: {:ok, {:recorded, previous}}

      {:ok, [[previous, "none"]]} ->
        {:ok, {:recorded, previous}}

      {:ok, []} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp record(conn, id, status, outcome) do
    sql = "UPDATE coding_runs SET status=?,outcome=? WHERE run_id=?"
    receipt = "UPDATE coding_requests SET phase='settled' WHERE holder=? AND action='run'"

    with :ok <- DB.execute(conn, sql, [status, outcome, id]),
         do: DB.execute(conn, receipt, [id])
  end

  # A run whose turn is over holds no place. That it is at work all the same is what an
  # engine leaves that knows of no such turns and settled this one as any other.
  defp leave(_conn, _id, "over"), do: :ok

  defp leave(conn, id, "none") do
    with {:ok, ending} when ending in [:released, :fenced] <-
           Admission.retire(conn, :release, id, id),
         do: :ok
  end

  # A run that got lost with its turn has its check open until the home says what changed.
  defp compared(conn, id, changes) do
    case ConfigReview.execute(conn, {:held, id}) do
      {:ok, held} when map_size(held) > 0 -> ConfigReview.one_shot(conn, id, changes)
      {:ok, _compared} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
