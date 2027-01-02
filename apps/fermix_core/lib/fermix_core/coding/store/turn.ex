defmodule FermixCore.Coding.Store.Turn do
  @moduledoc """
  Machine transactions for an authenticated, resolved task. The request
  receipt, primary thread and first turn commit with the workspace claim.
  Subsequent turns use the same session identity. Prompts stay out of the
  ledger; only a message between sessions is kept, and only while it waits
  (`Store.Messages`).

  A turn is its owner's own Send, or the work of a chat's or a job's run, which
  ends with it (`Store.OneShot`).
  """
  require Logger

  import FermixCore.Coding.Protocol, only: [is_service: 1]

  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Admission
  alias FermixCore.Coding.Store.ConfigReview
  alias FermixCore.Coding.Store.Journal
  alias FermixCore.Coding.Store.Lifecycle
  alias FermixCore.Coding.Store.Messages
  alias FermixCore.Coding.Store.OneShot
  alias FermixCore.Coding.Store.Recaps
  alias FermixCore.Coding.Store.Segments
  alias FermixCore.Coding.Store.TerminalRequests
  alias FermixCore.Coding.Telemetry
  alias FermixCore.StoreSql, as: DB

  @outcomes Protocol.outcomes()

  @spec execute(term(), tuple() | :recover) :: {:ok, term()} | {:error, term()}
  def execute(conn, {:begin, %{source: :code, roots: [root | _], action: action} = claim})
      when (action in ~w(start build continue fork resume_goal) or is_service(action)) and
             is_binary(root) do
    with {:ok, claim} <- whole(claim) do
      conn
      |> DB.in_transaction(fn -> begin_turn(conn, claim) end)
      |> Admission.displacing(conn)
    end
  end

  # The turn that is a run's work, on the place the run was admitted on. It starts a session
  # or goes on in one, in the run's own folder alone, under a request ID of its own.
  def execute(conn, {:begin, %{source: :one_shot, run_id: run, roots: [root]} = claim})
      when is_binary(run) and is_binary(root) do
    with {:ok, claim} <- whole(claim),
         true <- claim.action in ~w(start continue) and claim[:extra_folders] in [nil, []],
         true <- claim.request_id == OneShot.turn_request(run) do
      DB.in_transaction(conn, fn -> begin_turn(conn, claim) end)
    else
      _invalid -> {:error, :invalid_claim}
    end
  end

  def execute(_, {:begin, _}), do: {:error, :invalid_claim}

  def execute(conn, {:settle, receipt, result, release})
      when is_map(receipt) and result in @outcomes and release in [:release, :idle, :fence] do
    transaction(conn, receipt, fn -> settle(conn, receipt, result, release) end)
  end

  def execute(conn, {:receipt, home, actor, id})
      when is_binary(home) and is_binary(actor) and is_binary(id),
      do: receipt(conn, home, actor, id)

  # A Send with no record is made void under the key its record would have,
  # so one that still comes starts nothing. One that has a record keeps it.
  def execute(conn, {:void, home, actor, id})
      when is_binary(home) and is_binary(actor) and is_binary(id) do
    looked = fn ->
      case receipt(conn, home, actor, id) do
        {:error, :not_found} -> void(conn, [home, actor, id])
        found_or_failed -> found_or_failed
      end
    end

    with {:ok, :void} <- DB.in_transaction(conn, looked), do: {:error, :never_started}
  end

  def execute(conn, {:state, %{task_id: task, turn_id: turn}})
      when is_binary(task) and is_binary(turn) do
    case DB.query_all(conn, "SELECT status FROM coding_turns WHERE task_id=? AND turn_id=?", [
           task,
           turn
         ]) do
      {:ok, [[state]]} -> {:ok, state}
      {:ok, []} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  # The session `thread` is the primary of, with the latest turn Fermix ran
  # there and its status: nil for a one-shot run's lease, a helper's thread or
  # a session Fermix ran no turn in.
  def execute(conn, {:last, thread}) when is_binary(thread) do
    sql = """
    SELECT t.home,t.owner,(SELECT executor_id FROM coding_executor),t.task_id,v.turn_id,v.status
    FROM coding_tasks t JOIN coding_turns v ON v.task_id=t.task_id AND v.thread_id=t.primary_thread
    WHERE t.primary_thread=? AND v.intent!='external' ORDER BY v.seq DESC LIMIT 1
    """

    keys = [:home, :owner, :executor_id, :task_id, :turn_id, :status]

    case DB.query_all(conn, sql, [thread]) do
      {:ok, [row]} -> {:ok, Map.new(Enum.zip(keys, row))}
      {:ok, []} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  def execute(conn, {:transition, r, event}) when is_map(r),
    do: transaction(conn, r, fn -> Lifecycle.transition(conn, r, event) end)

  def execute(conn, {:abandon, r}) when is_map(r),
    do: transaction(conn, r, fn -> abandon(conn, r) end)

  def execute(conn, {:terminal, op}), do: TerminalRequests.execute(conn, op)

  def execute(conn, :recover), do: recover(conn)

  def execute(_conn, _op), do: {:error, :invalid_turn}

  defp whole(claim) do
    fields = ~w(home owner actor request_id generation holder digest task_id turn_id
                folder_id cwd profile agent)a

    with true <- Enum.all?(fields, &is_binary(claim[&1])),
         true <- is_integer(claim[:expected_rev]) and is_integer(claim[:folder_revision]),
         {:ok, permissions} <- Jason.encode(claim[:permissions] || %{}) do
      {:ok, Map.put(claim, :requested_policy, permissions)}
    else
      _invalid -> {:error, :invalid_claim}
    end
  end

  defp transaction(conn, receipt, operation) do
    fields = ~w(home actor request_id task_id thread_id turn_id generation)a

    if Enum.all?(fields, &is_binary(receipt[&1])),
      do: DB.in_transaction(conn, operation),
      else: {:error, :invalid_turn}
  end

  # Only on a full executor boot, before driver admission. An OS pid
  # persisted by a previous boot is never sufficient proof of ownership.
  # Each turn settles in a transaction of its own: one that cannot is
  # logged and left for the next boot, and never holds back the others.
  defp recover(conn) do
    sql = """
    SELECT r.home,r.actor,r.request_id,r.phase FROM coding_requests r
    JOIN coding_turns t ON t.turn_id=r.turn_id
    WHERE t.ended_at IS NULL AND r.phase IN ('reserved','dispatching','running','needs_input','stopping')
    ORDER BY t.started_at, t.turn_id
    """

    with {:ok, _} <- DB.in_transaction(conn, fn -> presets(conn) end),
         {:ok, rows} <- DB.query_all(conn, sql, []),
         settled = Enum.count(rows, &recovered?(conn, &1)),
         {:ok, turns} <- Messages.unsettled(conn) do
      Enum.each(turns, &settle_messages(conn, &1))
      {:ok, settled}
    end
  end

  defp presets(conn) do
    with :ok <- Admission.recover_presets(conn),
         :ok <- Admission.recover_retained(conn),
         :ok <- Messages.orphaned(conn),
         :ok <- Segments.prune(conn),
         do: {:ok, :fenced}
  end

  defp recovered?(conn, [home, actor, id, phase]),
    do: settled?(conn, "request #{id}", fn -> recover_row(conn, home, actor, id, phase) end)

  # The messages a turn that is over left, as those of a turn whose worker went.
  defp settle_messages(conn, turn) do
    settled?(conn, "messages of turn #{turn.turn_id}", fn ->
      with {:ok, points} <-
             Messages.settled(conn, Map.put(turn, :failure, "worker_lost"), "unknown"),
           do: {:ok, %{messages: points}}
    end)
  end

  defp settled?(conn, what, settle) do
    case DB.in_transaction(conn, settle) do
      {:ok, change} ->
        Enum.each(change[:messages] || [], &Telemetry.message/1)
        true

      {:error, reason} ->
        Logger.error("coding: could not settle interrupted #{what}: #{inspect(reason)}")
        false
    end
  end

  defp recover_row(conn, home, actor, id, phase) do
    {result, release, why} = interruption(phase, "engine_stopped")

    with {:ok, r} <- receipt(conn, home, actor, id),
         do: settle(conn, Map.put(r, :failure, why), result, release)
  end

  # A turn whose owner is gone before it settled, at run time or at boot.
  # One that never left `reserved` was never dispatched, so no writer ever
  # touched its checkout: it is interrupted for the reason `unstarted` and
  # released. A dispatched one may still have a writer: its outcome is
  # unknown, the worker that ran it lost, and its roots fenced.
  defp interruption("reserved", unstarted), do: {"interrupted", :release, unstarted}
  defp interruption(_dispatched, _unstarted), do: {"unknown", :fence, "worker_lost"}

  defp abandon(conn, r) do
    sql =
      "SELECT phase FROM coding_requests WHERE home=? AND actor=? AND request_id=? AND turn_id=?"

    case DB.query_all(conn, sql, [r.home, r.actor, r.request_id, r.turn_id]) do
      {:ok, [["settled"]]} -> {:error, :already_terminal}
      {:ok, [[phase]]} -> abandon(conn, r, interruption(phase, "start_failed"))
      {:ok, []} -> {:error, :unknown_receipt}
      {:error, reason} -> {:error, reason}
    end
  end

  defp abandon(conn, r, {result, release, why}) do
    with {:ok, change} <- settle(conn, Map.put(r, :failure, why), result, release),
         do: {:ok, {result, change}}
  end

  defp begin_turn(conn, claim) do
    case receipt(conn, claim.home, claim.actor, claim.request_id) do
      {:ok, %{digest: digest} = row} when digest == claim.digest -> {:ok, {:duplicate, row}}
      {:ok, _other} -> {:error, :request_conflict}
      {:error, :not_found} -> new_turn(conn, claim)
      {:error, reason} -> {:error, reason}
    end
  end

  defp receipt(conn, home, actor, id) do
    sql = """
    SELECT r.digest,r.task_id,r.holder,r.turn_id,r.generation,r.expected_rev,r.project_id
    FROM coding_requests r WHERE home=? AND actor=? AND request_id=?
      AND (turn_id IS NOT NULL OR action='void')
    """

    case DB.query_all(conn, sql, [home, actor, id]) do
      {:ok, [["void" | _]]} ->
        {:error, :never_started}

      {:ok, [[digest, task, thread, turn, gen, rev, project]]} ->
        {:ok,
         %{
           home: home,
           actor: actor,
           request_id: id,
           digest: digest,
           task_id: task,
           thread_id: thread,
           turn_id: turn,
           generation: gen,
           project_id: project,
           revision: rev + 1
         }}

      {:ok, []} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp void(conn, key) do
    sql = """
    INSERT INTO coding_requests(home,actor,request_id,digest,action,expected_rev,holder,generation,
      phase,created_at) VALUES(?,?,?,'void','void',0,'','','settled',unixepoch())
    ON CONFLICT(home,actor,request_id) DO NOTHING
    """

    with :ok <- DB.execute(conn, sql, key), do: {:ok, :void}
  end

  # The run's own check of the startup files, open since its start, is the one check, and
  # nothing a recap would tell its owner of waits for it: the run tells its chat itself.
  defp new_turn(conn, %{source: :one_shot, run_id: run} = c) do
    with :ok <- Lifecycle.authority(conn, c),
         :ok <- check_task(conn, c),
         :ok <- OneShot.may_begin(conn, c),
         :ok <- Admission.hand_over(conn, c, run),
         :ok <- bind_task(conn, c),
         :ok <- add_turn(conn, c),
         :ok <- OneShot.begun(conn, c),
         {:ok, accepted} <- receipt(conn, c.home, c.actor, c.request_id) do
      {:ok, {:new, accepted}}
    end
  end

  defp new_turn(conn, c) do
    with :ok <- Lifecycle.authority(conn, c),
         :ok <- check_task(conn, c),
         {:ok, {:new, _}} <- Admission.reserve(conn, c),
         :ok <- bind_task(conn, c),
         :ok <- OneShot.taken_over(conn, c.holder),
         :ok <- add_turn(conn, c),
         :ok <- Messages.claimed(conn, c),
         :ok <- recap_waits(conn, c),
         :ok <- ConfigReview.watch(conn, :code, c.turn_id, c.vendor_config),
         {:ok, accepted} <- receipt(conn, c.home, c.actor, c.request_id) do
      {:ok, {:new, accepted}}
    end
  end

  defp recap_waits(_conn, %{action: action}) when is_service(action), do: :ok
  defp recap_waits(conn, c), do: Recaps.began(conn, c.task_id)

  defp check_task(_conn, %{action: action, expected_rev: 0})
       when action in ["start", "build", "fork"],
       do: :ok

  defp check_task(conn, %{roots: [root | _]} = c) do
    sql = """
    SELECT t.revision,t.primary_thread,h.vendor,t.worktree_root,t.folder_id
    FROM coding_tasks t JOIN coding_threads h ON h.thread_id=t.primary_thread
    WHERE t.home=? AND t.owner=? AND t.task_id=?
    """

    binding = [c.expected_rev, c.holder, c.agent, root, c.folder_id]

    case DB.query_all(conn, sql, [c.home, c.owner, c.task_id]) do
      {:ok, [[rev | _]]} when rev != c.expected_rev ->
        {:error, {:stale_revision, rev}}

      {:ok, [^binding]} ->
        :ok

      {:ok, []} ->
        {:error, :not_found}

      {:ok, _} ->
        {:error, :binding_mismatch}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp bind_task(conn, %{expected_rev: 0, roots: [root | _]} = c) do
    sql = """
    INSERT INTO coding_tasks(task_id,home,owner,folder_id,worktree_root,title,primary_thread,
      project_id,membership,revision,source_task,source_revision,artifact_id,purpose,
      extra_folders,updated_at)
    VALUES(?,?,?,?,?,?,?,?,?,1,?,?,?,?,?,unixepoch())
    """

    membership =
      cond do
        is_nil(c[:project_id]) -> "none"
        c[:inferred] -> "discovered"
        true -> "explicit"
      end

    params = [
      c.task_id,
      c.home,
      c.owner,
      c.folder_id,
      root,
      c[:title],
      c.holder,
      c[:project_id],
      membership,
      c[:source_task],
      c[:source_revision],
      c[:spec_id],
      c.action,
      folders(c)
    ]

    with :ok <- DB.execute(conn, sql, params), do: add_thread(conn, c)
  end

  defp bind_task(conn, c) do
    sql = """
    UPDATE coding_tasks SET revision=revision+1,extra_folders=?,updated_at=unixepoch()
    WHERE task_id=?
    """

    DB.execute(conn, sql, [folders(c), c.task_id])
  end

  # The session's further folders, which its next turn starts with (`Executor.ExtraFolders.take/3`).
  defp folders(c), do: c[:listed] && Jason.encode!(c.listed)

  defp add_thread(conn, c) do
    sql =
      "INSERT INTO coding_threads(thread_id,task_id,vendor,role,source) VALUES(?,?,?,'primary',?)"

    DB.execute(conn, sql, [c.holder, c.task_id, c.agent, Atom.to_string(c.source)])
  end

  defp add_turn(conn, c) do
    sql = """
    INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,requested_model,
      base,fingerprint,requested_policy,effort,ultracode,fast,steer,status,started_at,cursor_start)
    SELECT ?,?,COALESCE(MAX(seq),0)+1,?,?,?,?,?,?,?,?,?,?,?,'reserved',unixepoch(),
      (SELECT cursor FROM coding_threads WHERE thread_id=?)
    FROM coding_turns WHERE task_id=?
    """

    DB.execute(conn, sql, [
      c.turn_id,
      c.task_id,
      c.holder,
      c.actor,
      c.action,
      c[:model],
      c[:base],
      c[:fingerprint],
      c.requested_policy,
      c[:effort],
      flag(c[:ultracode]),
      flag(c[:fast_chosen]),
      flag(Map.get(c, :steer, true)),
      c.holder,
      c.task_id
    ])
  end

  defp flag(nil), do: nil
  defp flag(true), do: 1
  defp flag(false), do: 0

  defp settle(conn, r, result, release) do
    with {:ok, run} <- OneShot.of_turn(conn, r.turn_id),
         :ok <- end_work(conn, run, r),
         :ok <- Lifecycle.end_turn(conn, r),
         :ok <- finish(conn, r, result),
         {:ok, ending} <- Admission.retire(conn, kept(run, release), r.thread_id, r.generation),
         :ok <- Lifecycle.hold(conn, r, ending),
         :ok <- mark_receipt(conn, r),
         {:ok, change} <- change(conn, r, result),
         :ok <- recap_owed(conn, run, r, change.at, result),
         {:ok, messages} <- Messages.settled(conn, r, result),
         {:ok, event} <- Journal.outcome(conn, change, r),
         {:ok, dirs} <- ConfigReview.found(conn, run || r.turn_id) do
      {:ok, event |> beside(:messages, messages) |> beside(:config_found, dirs)}
    end
  end

  # A run's turn ends the run, and the run's check of the startup files is the one it has. An
  # outcome that is told withdraws what the turn still asks. None is told of this one
  # (`Journal.outcome/3`), so each question is withdrawn by itself.
  defp end_work(_conn, nil, %{run_end: %{}}), do: {:error, :invalid_run_end}
  defp end_work(conn, nil, r), do: ConfigReview.finish(conn, r)

  defp end_work(conn, run, r) do
    with :ok <- Lifecycle.expire_requests(conn, r),
         do: OneShot.end_run(conn, run, r[:run_end])
  end

  # A run's place is for its work alone, so it is never kept for a next turn.
  defp kept(run, :idle) when is_binary(run), do: :release
  defp kept(_run, release), do: release

  defp recap_owed(_conn, run, _r, _at, _result) when is_binary(run), do: :ok

  defp recap_owed(conn, nil, r, at, result) do
    case DB.query_all(conn, "SELECT intent FROM coding_turns WHERE turn_id=?", [r.turn_id]) do
      {:ok, [[intent]]} when is_service(intent) -> :ok
      {:ok, [_other]} -> Recaps.ended(conn, r.task_id, at, result)
      {:ok, []} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  # What the end did to messages between sessions, for the trace and the
  # delivery, and where it left a change of the startup files, for the apps:
  # no part of the change the home is told.
  defp beside(event, _key, []), do: event
  defp beside(event, key, done), do: Map.put(event, key, done)

  defp finish(conn, r, result) do
    sql = """
    UPDATE coding_turns SET status=?,outcome=?,ended_at=unixepoch()
    WHERE turn_id=? AND task_id=? AND thread_id=? AND ended_at IS NULL
    """

    case DB.execute_changes(conn, sql, [result, result, r.turn_id, r.task_id, r.thread_id]) do
      {:ok, 1} -> :ok
      {:ok, 0} -> {:error, :already_terminal}
      {:error, reason} -> {:error, reason}
    end
  end

  defp mark_receipt(conn, r) do
    sql =
      "UPDATE coding_requests SET phase='settled' WHERE home=? AND actor=? AND request_id=? AND turn_id=?"

    case DB.execute_changes(conn, sql, [r.home, r.actor, r.request_id, r.turn_id]) do
      {:ok, 1} -> :ok
      {:ok, _} -> {:error, :unknown_receipt}
      {:error, reason} -> {:error, reason}
    end
  end

  defp change(conn, r, result) do
    sql = """
    UPDATE coding_tasks SET revision=revision+1,updated_at=unixepoch()
    WHERE task_id=? AND home=? RETURNING owner,revision,
      (SELECT vendor FROM coding_threads WHERE thread_id=primary_thread),
      (SELECT ended_at FROM coding_turns WHERE turn_id=?)
    """

    case DB.query_all(conn, sql, [r.task_id, r.home, r.turn_id]) do
      {:ok, [[owner, rev, agent, at]]} ->
        {:ok,
         %{
           home: r.home,
           owner: owner,
           kind: "result",
           task_id: r.task_id,
           turn_id: r.turn_id,
           subject: "result",
           revision: rev,
           outcome: result,
           agent: agent,
           at: at
         }}

      {:ok, []} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
