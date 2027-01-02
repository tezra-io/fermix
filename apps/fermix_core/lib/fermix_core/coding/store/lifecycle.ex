defmodule FermixCore.Coding.Store.Lifecycle do
  @moduledoc """
  Machine writer transitions. A card is a reference to a live worker request.
  Only its digest, generation and resolution are durable. Restart never
  reconstructs a handle or sends an answer from saved history.
  """
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Store.Journal
  alias FermixCore.Coding.Store.OneShot
  alias FermixCore.Coding.Store.Pages
  alias FermixCore.Coding.Store.Segments
  alias FermixCore.StoreSql, as: DB

  @doc """
  Whether a turn may begin in the folder of claim `c` as that is now. Its owner approved it for
  Code, but for the turn of a run, which is asked beside this whether the folder is the one it
  was admitted on (`OneShot.may_begin/2`).
  """
  @spec authority(term(), map()) :: :ok | {:error, term()}
  def authority(conn, %{folder_revision: rev} = c) when is_integer(rev) do
    sql = """
    SELECT r.approved,r.revision,r.root,s.generation
    FROM coding_project_roots r JOIN coding_sources s ON r.home=s.home AND r.owner=s.owner
    WHERE r.home=? AND r.owner=? AND r.folder_id=? AND s.vendor=? AND s.coverage!='missing'
    """

    case DB.query_all(conn, sql, [c.home, c.owner, c.folder_id, c.agent]) do
      {:ok, [[approved, ^rev, dir, profile]]}
      when dir == c.cwd and profile == c.profile and (approved == 1 or c.source == :one_shot) ->
        :ok

      {:ok, _} ->
        {:error, :access_required}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def authority(_conn, _claim), do: {:error, :access_required}

  defguardp optional_text(value) when is_binary(value) or is_nil(value)

  # What a driver reports of its turn's permissions: each part has one value, which an app
  # shows and a later turn may be started with.
  defp values?(nil), do: true

  defp values?(policy) when is_map(policy),
    do: Enum.all?(policy, fn {_, is} -> is_binary(is) or is_boolean(is) or is_nil(is) end)

  @thread_agent "SELECT vendor FROM coding_threads WHERE thread_id=?"

  @spec transition(term(), map(), tuple() | atom()) :: {:ok, term()} | {:error, term()}
  def transition(conn, r, {:bound, native, model, origin, policy})
      when is_binary(native) and byte_size(native) in 1..256 and
             optional_text(model) and optional_text(origin) and (is_map(policy) or is_nil(policy)) do
    sql = """
    UPDATE coding_threads SET native_id=?,model=COALESCE(?,model),model_provider=COALESCE(?,model_provider),
      effective=?,mode=COALESCE(?,mode),holder='managed',observed_at=unixepoch() WHERE thread_id=? AND task_id=?
      AND (native_id IS NULL OR native_id=?) AND (model_provider IS NULL OR ? IS NULL OR model_provider=?)
    """

    with true <- values?(policy),
         {:ok, effective} <- metadata(policy),
         {:ok, [[agent]]} <- DB.query_all(conn, @thread_agent, [r.thread_id]),
         mode when optional_text(mode) <- Harnesses.mode(agent, policy),
         args = [
           native,
           model,
           origin,
           effective,
           mode,
           r.thread_id,
           r.task_id,
           native,
           origin,
           origin
         ],
         :ok <- one(conn, sql, args, :binding_mismatch),
         :ok <-
           DB.execute(
             conn,
             "UPDATE coding_turns SET effective_policy=?,observed_model=? WHERE turn_id=?",
             [effective, model, r.turn_id]
           ),
         :ok <- phase(conn, r, ["dispatching"], "running", "running"),
         :ok <- same_row(conn, r),
         :ok <- OneShot.bound(conn, r.turn_id, native) do
      {:ok, :running}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_transition}
    end
  end

  # The program opens the session with these folders beside its own, which it has from then on.
  def transition(conn, r, {:opened_in, folders}) when is_list(folders) do
    sql = "UPDATE coding_tasks SET extra_folders=? WHERE task_id=?"

    with true <- Enum.all?(folders, &is_binary/1),
         :ok <- one(conn, sql, [Jason.encode!(folders), r.task_id], :binding_mismatch),
         :ok <- same_row(conn, r) do
      {:ok, :opened_in}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_transition}
    end
  end

  # What the turn goes on with since its owner answered a card that changes it.
  def transition(conn, r, {:permitted, policy}) when is_map(policy) do
    session = "UPDATE coding_threads SET effective=?,mode=? WHERE thread_id=? AND task_id=?"
    turn = "UPDATE coding_turns SET effective_policy=? WHERE turn_id=? AND ended_at IS NULL"

    with true <- values?(policy),
         {:ok, effective} <- metadata(policy),
         {:ok, [[agent]]} <- DB.query_all(conn, @thread_agent, [r.thread_id]),
         mode when optional_text(mode) <- Harnesses.mode(agent, policy),
         :ok <- one(conn, turn, [effective, r.turn_id], :wrong_turn),
         :ok <- one(conn, session, [effective, mode, r.thread_id, r.task_id], :binding_mismatch),
         :ok <- same_row(conn, r) do
      {:ok, :permitted}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_transition}
    end
  end

  def transition(conn, r, {:observed, turn, model})
      when is_binary(turn) and byte_size(turn) in 1..256 and optional_text(model) do
    cursor = Segments.reference(r.task_id, turn)

    sql =
      "UPDATE coding_turns SET native_turn=?,cursor_end=?,observed_model=COALESCE(?,observed_model),last_activity=unixepoch() WHERE turn_id=? AND ended_at IS NULL"

    with :ok <- Segments.part(conn, r.turn_id, turn),
         :ok <- one(conn, sql, [turn, cursor, model, r.turn_id], :wrong_turn),
         :ok <- Segments.advance(conn, r.thread_id, cursor),
         :ok <- running_on(conn, r, model),
         do: {:ok, :observed}
  end

  # A turn that the session's history has no name for.
  def transition(conn, r, {:observed, nil, model}) when optional_text(model) do
    sql =
      "UPDATE coding_turns SET observed_model=COALESCE(?,observed_model),last_activity=unixepoch() WHERE turn_id=? AND ended_at IS NULL"

    with :ok <- one(conn, sql, [model, r.turn_id], :wrong_turn),
         :ok <- running_on(conn, r, model),
         do: {:ok, :observed}
  end

  def transition(conn, r, {:question, id, digest, worker})
      when is_binary(id) and is_binary(digest) and is_binary(worker) do
    sql = """
    INSERT INTO coding_questions(decision_id,task_id,turn_id,worker,digest,state,opened_at)
    SELECT ?,?,?,?,?,'pending',unixepoch() FROM coding_reservations
    WHERE holder=? AND generation=? AND worker_generation=?
    """

    args = [id, r.task_id, r.turn_id, worker, digest, r.thread_id, r.generation, worker]

    with :ok <- one(conn, sql, args, :stale_generation),
         :ok <- phase(conn, r, ["running", "needs_input"], "needs_input", "waiting") do
      change(conn, r, id, "request")
    end
  end

  # What nobody is there to answer is recorded with the no that the run of `actor` gave it. It
  # waits for nobody, so the turn runs on, and no list and no app has it.
  def transition(conn, r, {:refused, id, digest, worker, actor})
      when is_binary(id) and is_binary(digest) and is_binary(worker) and is_binary(actor) do
    sql = """
    INSERT INTO coding_questions(decision_id,task_id,turn_id,worker,digest,state,actor,answer_id,opened_at)
    SELECT ?,?,?,?,?,'resolved',?,?,unixepoch() FROM coding_reservations
    WHERE holder=? AND generation=? AND worker_generation=?
    """

    question = [id, r.task_id, r.turn_id, worker, digest, actor, id]

    with :ok <- one(conn, sql, question ++ [r.thread_id, r.generation, worker], :stale_generation),
         do: {:ok, :refused}
  end

  def transition(conn, r, {:claim, id, digest, worker, actor, req}) when is_map(req) do
    sql = """
    UPDATE coding_questions SET state='answering',actor=?,answer_id=? WHERE decision_id=?
      AND turn_id=? AND digest=? AND worker=? AND state='pending'
    """

    args = [actor, req["request_id"], id, r.turn_id, digest, worker]

    with :ok <- current(conn, r, req["expected_rev"]),
         :ok <- one(conn, sql, args, :already_resolved),
         do: {:ok, :claimed}
  end

  def transition(conn, r, {:resolve, id}) when is_binary(id) do
    sql =
      "UPDATE coding_questions SET state='resolved' WHERE decision_id=? AND turn_id=? AND state IN ('pending','answering')"

    with :ok <- one(conn, sql, [id, r.turn_id], :already_resolved),
         :ok <- resume(conn, r) do
      change(conn, r, id, "resolved")
    end
  end

  def transition(conn, r, {op, rev})
      when op in [:steer, :stop_step, :rule_preview, :goal] and is_integer(rev) do
    with :ok <- current(conn, r, rev), do: {:ok, :current}
  end

  # The owner's Stop. It stays on the turn, whatever comes of it, so that no
  # message of another session starts this one (`Messages`).
  def transition(conn, r, {:stopping, rev}),
    do: with(:ok <- current(conn, r, rev), do: stopping(conn, r))

  # The time of a run's turn is over, or it asked what nobody is there to answer, which
  # stops it as its owner would. Nobody saw a revision to name.
  def transition(conn, r, why) when why in [:time_over, :unanswerable], do: stopping(conn, r)
  def transition(_conn, _, _), do: {:error, :invalid_transition}

  defp stopping(conn, r) do
    stopped = "UPDATE coding_turns SET stopped=1 WHERE turn_id=?"
    from = ["reserved", "dispatching", "running", "needs_input"]

    with :ok <- phase(conn, r, from, "stopping", "stopping"),
         :ok <- DB.execute(conn, stopped, [r.turn_id]),
         :ok <- same_row(conn, r),
         :ok <- expire_requests(conn, r),
         do: {:ok, :stopping}
  end

  @doc """
  Withdraw every question the turn still asks. Stop ends all decision handles
  at once. Its own outcome is still unknown until the provider and its process
  group have both settled.
  """
  @spec expire_requests(term(), map()) :: :ok | {:error, term()}
  def expire_requests(conn, r) when is_map(r) do
    sql = """
    UPDATE coding_questions SET state='expired'
      WHERE turn_id=? AND state IN ('pending','answering') RETURNING decision_id
    """

    with {:ok, ids} <- DB.query_all(conn, sql, [r.turn_id]) do
      Enum.reduce_while(ids, :ok, fn [id], :ok -> withdraw(conn, r, id) end)
    end
  end

  defp withdraw(conn, r, id) do
    case change(conn, r, id, "resolved") do
      {:ok, _} -> {:cont, :ok}
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  defp current(conn, r, expected) do
    case DB.query_all(conn, "SELECT revision FROM coding_tasks WHERE task_id=?", [r.task_id]) do
      {:ok, [[^expected]]} -> :ok
      {:ok, [[rev]]} -> {:error, {:stale_revision, rev}}
      {:ok, []} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp resume(conn, r) do
    sql =
      "SELECT 1 FROM coding_questions WHERE turn_id=? AND state IN ('pending','answering') LIMIT 1"

    case DB.query_all(conn, sql, [r.turn_id]) do
      {:ok, []} -> phase(conn, r, ["needs_input"], "running", "running")
      {:ok, [_]} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp phase(conn, r, from, status, lease) do
    slots = Enum.map_join(from, ",", fn _ -> "?" end)

    turn = """
    UPDATE coding_turns SET status=?,last_activity=unixepoch() WHERE turn_id=? AND task_id=? AND thread_id=?
      AND status IN (#{slots}) AND ended_at IS NULL
    """

    claim = "UPDATE coding_requests SET phase=? WHERE turn_id=? AND generation=? AND request_id=?"

    group =
      "UPDATE coding_reservations SET state=?,updated_at=unixepoch() WHERE holder=? AND generation=?"

    with :ok <-
           one(conn, turn, [status, r.turn_id, r.task_id, r.thread_id] ++ from, :out_of_order),
         :ok <-
           one(conn, claim, [status, r.turn_id, r.generation, r.request_id], :stale_generation) do
      one(conn, group, [lease, r.thread_id, r.generation], :stale_generation)
    end
  end

  # A list learns that a turn runs, or stops, from the row change this write
  # records. The revision stays: Stop and Steer name the revision of the
  # row or receipt the owner saw, and neither changes it.
  defp same_row(conn, r) do
    case Pages.touch(conn, [r.task_id]) do
      {:ok, 1} -> :ok
      {:ok, 0} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  # The session is at work, on `model` where its CLI named one.
  defp running_on(conn, r, model) do
    sql =
      "UPDATE coding_threads SET model=COALESCE(?,model),observed_at=unixepoch() WHERE thread_id=? AND task_id=?"

    with :ok <- one(conn, sql, [model, r.thread_id, r.task_id], :binding_mismatch),
         do: named_row(conn, r, model)
  end

  # A list names the model a turn runs from the moment its CLI says so.
  defp named_row(_conn, _r, nil), do: :ok
  defp named_row(conn, r, _model), do: same_row(conn, r)

  @doc """
  Moves the session's revision for card `id`, which opened (`request`) or ended
  (`resolved`), and records it for the home, which tells the owner's phones.
  """
  @spec change(term(), map(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def change(conn, r, id, kind)
      when is_map(r) and is_binary(id) and kind in ~w(request resolved) do
    sql = """
    UPDATE coding_tasks SET revision=revision+1 WHERE task_id=?1 RETURNING owner,revision,
      CASE WHEN ?2 THEN (SELECT vendor FROM coding_threads WHERE thread_id=primary_thread) END,
      CASE WHEN ?2 THEN (SELECT opened_at FROM coding_questions WHERE decision_id=?3) END
    """

    asked = if kind == "request", do: 1, else: 0

    with {:ok, [[owner, rev, agent, at]]} <- DB.query_all(conn, sql, [r.task_id, asked, id]) do
      Journal.append(conn, %{
        home: r.home,
        owner: owner,
        kind: kind,
        task_id: r.task_id,
        turn_id: r.turn_id,
        subject: id,
        revision: rev,
        outcome: nil,
        agent: agent,
        at: at
      })
    else
      {:ok, _} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec end_turn(term(), map()) :: :ok | {:error, term()}
  def end_turn(conn, r) when is_map(r) do
    expire =
      "UPDATE coding_questions SET state='expired' WHERE turn_id=? AND state IN ('pending','answering')"

    fail =
      "UPDATE coding_turns SET failure=?,vendor_message=?,usage=?,last_activity=unixepoch() WHERE turn_id=? AND ended_at IS NULL"

    with {:ok, usage} <- metadata(r[:usage]),
         :ok <- DB.execute(conn, expire, [r.turn_id]),
         :ok <- DB.execute(conn, fail, [r[:failure], r[:vendor_message], usage, r.turn_id]),
         do: Segments.unread(conn, r.turn_id, r[:unread] || [])
  end

  @doc """
  Who may hold the session once its turn settled. `ending` is what the
  settle did with the session's row: a fenced row's process may still hold
  the session, whatever the turn's outcome, until the fence check proves its
  group gone. That holds before the CLI bound the session too, so a fenced
  ending marks any holder but another app's `unknown`; an unfenced one frees
  only Fermix's own hold. A turn refused as `held_elsewhere` says that another
  app has the session open, at work in it or not, so the hold it marks is a quiet
  one, unless that app was already found at work there (`Inventory.holders/5`).
  """
  @spec hold(term(), map(), :released | :idle | :fenced) :: :ok | {:error, term()}
  def hold(conn, r, ending) when is_map(r) and ending in [:released, :idle, :fenced] do
    sql = """
    UPDATE coding_threads SET holder=?1,
      quiet=(?3 AND NOT (holder='external' AND quiet=0)) WHERE thread_id=?2
      AND (holder='managed' OR ?1='external' OR (?1='unknown' AND holder<>'external'))
    """

    holder =
      cond do
        r[:failure] in ~w(external_writer held_elsewhere) -> "external"
        ending == :fenced -> "unknown"
        true -> "idle"
      end

    quiet = if r[:failure] == "held_elsewhere", do: 1, else: 0
    DB.execute(conn, sql, [holder, r.thread_id, quiet])
  end

  defp metadata(nil), do: {:ok, nil}

  defp metadata(value) when is_map(value) do
    case Jason.encode(value) do
      {:ok, encoded} -> {:ok, encoded}
      {:error, _} -> {:error, :invalid_transition}
    end
  end

  defp metadata(_), do: {:error, :invalid_transition}

  defp one(conn, sql, args, error) do
    case DB.execute_changes(conn, sql, args) do
      {:ok, 1} -> :ok
      {:ok, _} -> {:error, error}
      {:error, reason} -> {:error, reason}
    end
  end
end
