defmodule FermixCore.Coding.Store.Admission do
  @moduledoc """
  The machine's only admission decision. Call from Harness.MachineStore.
  The holder identifies a resident thread or a one-shot run, whose place its
  session's thread takes over where the run is a turn in Code (`hand_over/3`).
  Request IDs identify individual actions, so reusing a resident never reuses
  a receipt.

  Code sessions share a folder freely, with each other, with a chat's or a
  job's run and with a terminal, as Claude Code and Codex let them. Only one
  chat or job run at a time writes in a folder: the caller resolves its
  physical roots before the transaction, and a conflict is also an ancestor or
  descendant of an extra writable root. Reservations survive lost connections.
  Only proof of exit releases a fenced writer.
  """

  alias FermixCore.Coding.Store.ConfigReview
  alias FermixCore.Coding.Store.Pages
  alias FermixCore.StoreSql, as: DB

  @type claim :: %{
          optional(:task_id) => String.t(),
          optional(:turn_id) => String.t(),
          optional(atom()) => term(),
          holder: String.t(),
          generation: String.t(),
          home: String.t(),
          actor: String.t(),
          request_id: String.t(),
          digest: String.t(),
          action: String.t(),
          source: :code | :one_shot,
          expected_rev: non_neg_integer(),
          roots: [String.t()],
          limit: pos_integer()
        }

  # Every releasing or fenced row's turns have settled. A row is marked
  # releasing only once idle, and fenced only in the transaction that
  # settles its turn, run or preset (`Turn.settle`, `OneShot`, `:finish_preset`,
  # `recover_presets/1`).
  @spec execute(term(), tuple() | :fences) :: {:ok, term()} | {:error, term()}
  def execute(conn, :fences) do
    sql = """
    SELECT g.holder,g.generation,g.worker_generation,g.process_group,g.boot_id
    FROM coding_reservations g WHERE g.state IN ('releasing','fenced')
    ORDER BY g.updated_at,g.holder
    """

    DB.query_all(conn, sql, [])
  end

  # `boot` is the boot of this computer the group was started in, nil when it
  # could not be read (`Coding.Executor.BootIdentity`).
  def execute(conn, {:dispatch, holder, generation, worker, pgid, boot})
      when is_binary(holder) and is_binary(generation) and is_binary(worker) and
             is_integer(pgid) and pgid > 1 and (is_binary(boot) or is_nil(boot)) do
    DB.in_transaction(conn, fn ->
      record_dispatch(conn, holder, generation, worker, pgid, boot)
    end)
  end

  def execute(conn, {:reaped, holder, token, worker, pgid})
      when is_binary(holder) and is_binary(token) and is_binary(worker) and is_integer(pgid) and
             pgid > 1 do
    DB.in_transaction(conn, fn -> reaped(conn, holder, token, worker, pgid) end)
  end

  def execute(conn, {:reserve, claim}) when is_map(claim),
    do: conn |> DB.in_transaction(fn -> reserve(conn, claim) end) |> displacing(conn)

  def execute(conn, {:releasing, holder, generation})
      when is_binary(holder) and is_binary(generation),
      do: DB.in_transaction(conn, fn -> releasing(conn, holder, generation) end)

  # Fermix is about to close the process it kept a session loaded in. What
  # its CLI writes there from now is Fermix's, whenever a look reads it.
  def execute(conn, {:closing, holder, generation})
      when is_binary(holder) and is_binary(generation) do
    lease = "SELECT 1 FROM coding_reservations WHERE holder=?1 AND generation=?2"

    sql = """
    UPDATE coding_threads SET closing_at=unixepoch(),closed_at=NULL
    WHERE thread_id=?1 AND EXISTS (#{lease})
    """

    case DB.execute_changes(conn, sql, [holder, generation]) do
      {:ok, 1} -> {:ok, :closing}
      {:ok, 0} -> {:error, :stale_generation}
      {:error, reason} -> {:error, reason}
    end
  end

  def execute(conn, {:finish_preset, holder, generation})
      when is_binary(holder) and is_binary(generation) do
    DB.in_transaction(conn, fn ->
      sql = """
      UPDATE coding_requests SET phase='settled'
      WHERE action='preset' AND holder=? AND generation=? AND phase!='settled'
      """

      with {:ok, 1} <- DB.execute_changes(conn, sql, [holder, generation]) do
        retire(conn, :release, holder, generation)
      else
        {:ok, 0} -> {:error, :stale_generation}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  # The fence check's proof for a row whose group was never recorded.
  def execute(conn, {:release, holder, generation})
      when is_binary(holder) and is_binary(generation) do
    DB.in_transaction(conn, fn -> retire(conn, :release, holder, generation) end)
  end

  def execute(_conn, _operation), do: {:error, :unknown_operation}

  @doc """
  After an admission at the limit has rolled back, in the same call of the
  store: the idle session it named is marked releasing, still counted, and
  the store asks the owner it watches to unload it (`Harness.MachineStore`).
  Its slot frees only once the worker confirms the exit of that session's
  own process group.
  """
  @spec displacing({:ok, term()} | {:error, term()}, term()) :: {:ok, term()} | {:error, term()}
  def displacing({:error, {:displace, holder, generation}}, conn) do
    case DB.in_transaction(conn, fn -> releasing(conn, holder, generation) end) do
      {:ok, :releasing} -> {:error, {:displace, holder, generation}}
      {:error, reason} -> {:error, reason}
    end
  end

  def displacing(result, _conn), do: result

  @doc "After a full executor boot no session stays loaded: each one left is released by proof."
  @spec recover_retained(term()) :: :ok | {:error, term()}
  def recover_retained(conn),
    do:
      DB.execute(conn, "UPDATE coding_reservations SET state='releasing' WHERE state='idle'", [])

  defp releasing(conn, holder, generation) do
    sql = """
    UPDATE coding_reservations SET state='releasing',updated_at=unixepoch()
    WHERE holder=? AND generation=? AND state IN ('idle','releasing')
    """

    case DB.execute_changes(conn, sql, [holder, generation]) do
      {:ok, 1} -> {:ok, :releasing}
      {:ok, 0} -> {:error, :stale_generation}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Include presets left by a previous process in the boot-time group presence check."
  @spec recover_presets(term()) :: :ok | {:error, term()}
  def recover_presets(conn) do
    fence = """
    UPDATE coding_reservations AS g SET state='fenced'
    WHERE g.source='one_shot' AND EXISTS (
      SELECT 1 FROM coding_requests r WHERE r.holder=g.holder
        AND r.generation=g.generation AND r.action='preset')
    """

    settle =
      "UPDATE coding_requests SET phase='settled' WHERE action='preset' AND phase!='settled'"

    with :ok <- DB.execute(conn, fence, []), do: DB.execute(conn, settle, [])
  end

  defp reaped(conn, holder, token, worker, pgid) do
    sql = """
    UPDATE coding_reservations SET process_group=NULL,worker_generation=NULL
    WHERE holder=? AND generation=? AND worker_generation=? AND process_group=?
    RETURNING state
    """

    case DB.query_all(conn, sql, [holder, token, worker, pgid]) do
      {:ok, [[state]]} when state in ["fenced", "idle", "releasing"] ->
        retire(conn, :release, holder, token)

      {:ok, [[_state]]} ->
        {:ok, :reaped}

      {:ok, []} ->
        gone(conn, holder, token)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # An exit for a lease whose row is gone (the fence check proved its group
  # gone first) is confirmed: nothing of it counts. A row of that lease
  # recording another worker or group refuses it.
  defp gone(conn, holder, token) do
    sql = "SELECT 1 FROM coding_reservations WHERE holder=? AND generation=?"

    case DB.query_all(conn, sql, [holder, token]) do
      {:ok, []} -> {:ok, :released}
      {:ok, _row} -> {:error, :stale_generation}
      {:error, reason} -> {:error, reason}
    end
  end

  # A retained session's next turn runs on the process group its lease
  # already recorded, from the same worker generation.
  defp record_dispatch(conn, holder, generation, worker, pgid, boot) do
    sql = """
    UPDATE coding_reservations SET process_group=?1,worker_generation=?2,boot_id=?3,state='running'
    WHERE holder=?4 AND generation=?5 AND state='starting'
      AND (process_group IS NULL OR (process_group=?1 AND worker_generation=?2))
    """

    case DB.execute_changes(conn, sql, [pgid, worker, boot, holder, generation]) do
      {:ok, 1} -> dispatch_receipt(conn, holder, generation)
      {:ok, _} -> {:error, :stale_generation}
      {:error, reason} -> {:error, reason}
    end
  end

  defp dispatch_receipt(conn, holder, generation) do
    sql = """
    UPDATE coding_requests SET phase='dispatching'
      WHERE holder=? AND generation=? AND phase='reserved'
      RETURNING turn_id
    """

    case DB.query_all(conn, sql, [holder, generation]) do
      {:ok, [[nil]]} -> {:ok, :dispatching}
      {:ok, [[turn]]} -> mark_turn(conn, turn)
      {:ok, _other} -> {:error, :stale_generation}
      {:error, reason} -> {:error, reason}
    end
  end

  defp mark_turn(conn, turn) do
    sql = "UPDATE coding_turns SET status='dispatching' WHERE turn_id=? AND status='reserved'"

    case DB.execute_changes(conn, sql, [turn]) do
      {:ok, 1} -> {:ok, :dispatching}
      {:ok, _} -> {:error, :stale_generation}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Runs inside the same transaction as the run or task insert."
  @spec reserve(term(), claim()) :: {:ok, term()} | {:error, term()}
  def reserve(conn, claim) when is_map(claim) do
    with :ok <- valid(claim),
         :new <- receipt(conn, claim),
         :ok <- unlocked(conn, claim),
         :ok <- ConfigReview.eligible(conn, claim),
         :ok <- capacity(conn, claim),
         :ok <- occupy(conn, claim),
         :ok <- write_roots(conn, claim),
         :ok <- remember(conn, claim) do
      {:ok, {:new, claim.holder}}
    end
  end

  @doc """
  Inside the transaction that begins the turn of run `run`: the place the run
  was admitted on becomes the session's, with the folders it locked, under the
  turn's own generation and request. The count of runs stays as it was, so
  nothing is weighed again and nobody gives up a place. A place a process was
  started on changes hands no more.
  """
  @spec hand_over(term(), claim(), String.t()) :: :ok | {:error, term()}
  def hand_over(conn, claim, run) when is_map(claim) and is_binary(run) do
    locks = "UPDATE coding_writes SET holder=? WHERE holder=?"

    with :ok <- valid(claim),
         :ok <- unheld(conn, claim.holder),
         :ok <- take_place(conn, claim, run),
         :ok <- DB.execute(conn, locks, [claim.holder, run]),
         :ok <- DB.execute(conn, "DELETE FROM coding_reservations WHERE holder=?", [run]),
         do: remember(conn, claim)
  end

  defp unheld(conn, holder) do
    case DB.query_all(conn, "SELECT 1 FROM coding_reservations WHERE holder=?", [holder]) do
      {:ok, []} -> :ok
      {:ok, [_row]} -> {:error, :holder_busy}
      {:error, reason} -> {:error, reason}
    end
  end

  defp take_place(conn, claim, run) do
    sql = """
    INSERT INTO coding_reservations(holder,source,generation,request_id,state,updated_at)
    SELECT ?,source,?,?,state,unixepoch() FROM coding_reservations
    WHERE holder=? AND source='one_shot' AND state='starting' AND process_group IS NULL
    """

    case DB.execute_changes(conn, sql, [claim.holder, claim.generation, claim.request_id, run]) do
      {:ok, 1} -> :ok
      {:ok, 0} -> {:error, :stale_generation}
      {:error, reason} -> {:error, reason}
    end
  end

  defp valid(%{source: source, roots: roots, expected_rev: rev, limit: limit} = claim)
       when source in [:one_shot, :code] and is_integer(limit) and limit > 0 and
              is_integer(rev) and rev >= 0 and is_list(roots) and length(roots) <= 128 do
    names = ~w(holder generation home actor request_id digest action)a

    if Enum.all?(names, &identifier?(claim[&1])) and Enum.all?(roots, &root?/1),
      do: :ok,
      else: {:error, :invalid_claim}
  end

  defp valid(_claim), do: {:error, :invalid_claim}

  defp identifier?(value), do: is_binary(value) and byte_size(value) in 1..512

  defp root?(value),
    do: is_binary(value) and Path.type(value) == :absolute and Path.expand(value) == value

  defp receipt(conn, claim) do
    sql = """
    SELECT digest, holder FROM coding_requests
    WHERE home=? AND actor=? AND request_id=?
    """

    case DB.query_all(conn, sql, [claim.home, claim.actor, claim.request_id]) do
      {:ok, []} -> :new
      {:ok, [[digest, id]]} when digest == claim.digest -> {:ok, {:duplicate, id}}
      {:ok, [_other]} -> {:error, :request_conflict}
      {:error, reason} -> {:error, reason}
    end
  end

  defp unlocked(_conn, %{source: :code}), do: :ok

  defp unlocked(conn, %{roots: roots}) do
    with {:ok, rows} <- DB.query_all(conn, "SELECT root FROM coding_writes", []) do
      case Enum.find(roots, &conflict?(&1, rows)) do
        nil -> :ok
        root -> {:error, {:workspace_locked, root}}
      end
    end
  end

  defp conflict?(root, rows) do
    Enum.any?(rows, fn [held] ->
      held == "/" or root == "/" or String.starts_with?(root <> "/", held <> "/") or
        String.starts_with?(held <> "/", root <> "/")
    end)
  end

  defp capacity(conn, claim) do
    sql = "SELECT source,state,generation FROM coding_reservations WHERE holder=?"

    case DB.query_all(conn, sql, [claim.holder]) do
      {:ok, []} -> count(conn, claim)
      {:ok, [["code", "idle", gen]]} when claim.source == :code and gen == claim.generation -> :ok
      {:ok, [_row]} -> {:error, :holder_busy}
      {:error, reason} -> {:error, reason}
    end
  end

  # Every row counts, a fenced one too: its group may outlive the worker
  # that lost it, so its slot frees only once the fence check proves it gone.
  defp count(conn, claim) do
    sql = "SELECT COUNT(*) FROM coding_reservations WHERE source=?"

    case DB.query_all(conn, sql, [Atom.to_string(claim.source)]) do
      {:ok, [[n]]} when n < claim.limit -> :ok
      {:ok, _rows} when claim.source == :one_shot -> {:error, :max_active}
      {:ok, _rows} -> displace(conn, claim)
      {:error, reason} -> {:error, reason}
    end
  end

  # At the limit the longest idle Code session can give up its slot, once
  # per Send; a starting, running, waiting, stopping or releasing one never
  # does. The caller marks it releasing after this transaction rolls back.
  defp displace(_conn, %{displace: false}), do: {:error, :code_capacity_full}

  defp displace(conn, _claim) do
    sql = """
    SELECT holder,generation FROM coding_reservations WHERE source='code' AND state='idle'
    ORDER BY updated_at,holder LIMIT 1
    """

    case DB.query_all(conn, sql, []) do
      {:ok, [[holder, generation]]} -> {:error, {:displace, holder, generation}}
      {:ok, []} -> {:error, :code_capacity_full}
      {:error, reason} -> {:error, reason}
    end
  end

  defp occupy(conn, claim) do
    sql = """
    INSERT INTO coding_reservations(holder,source,generation,request_id,state,updated_at)
    VALUES(?,?,?,?,'starting',unixepoch())
    ON CONFLICT(holder) DO UPDATE SET state='starting', request_id=excluded.request_id,
      updated_at=excluded.updated_at
    """

    DB.execute(conn, sql, [
      claim.holder,
      Atom.to_string(claim.source),
      claim.generation,
      claim.request_id
    ])
  end

  defp write_roots(_conn, %{source: :code}), do: :ok

  defp write_roots(conn, %{holder: holder, roots: roots}) do
    Enum.reduce_while(Enum.uniq(roots), :ok, fn root, :ok ->
      case DB.execute(conn, "INSERT INTO coding_writes(root,holder) VALUES(?,?)", [root, holder]) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp remember(conn, claim) do
    sql = """
    INSERT INTO coding_requests(home,actor,request_id,digest,action,expected_rev,holder,task_id,
      turn_id,generation,project_id,phase,created_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,'reserved',unixepoch())
    """

    DB.execute(conn, sql, [
      claim.home,
      claim.actor,
      claim.request_id,
      claim.digest,
      claim.action,
      claim.expected_rev,
      claim.holder,
      claim[:task_id],
      claim[:turn_id],
      claim.generation,
      claim[:project_id]
    ])
  end

  @doc """
  Release only the original generation. Idle keeps its slot and its loaded
  process group; a turn whose CLI already exited leaves nothing loaded and is
  released. A release whose proof gave a
  session its next turn back answers `:freed`, for the store to tell the
  apps; any other answers `:released`.
  """
  @spec retire(term(), :release | :idle | :fence, String.t(), String.t()) ::
          {:ok, atom()} | {:error, term()}
  def retire(conn, op, holder, generation)
      when op in [:release, :idle, :fence] and is_binary(holder) and is_binary(generation) do
    # A caller can die before its CLI. Preserve the roots until the worker
    # confirms cleanup of this generation and this exact process group.
    sql = "SELECT process_group FROM coding_reservations WHERE holder=? AND generation=?"

    case DB.query_all(conn, sql, [holder, generation]) do
      {:ok, [[nil]]} when op == :idle -> retire_owned(conn, :release, holder, generation)
      {:ok, [[nil]]} -> retire_owned(conn, op, holder, generation)
      {:ok, [[_group]]} when op == :idle -> retire_owned(conn, :idle, holder, generation)
      {:ok, [[_group]]} -> retire_owned(conn, :fence, holder, generation)
      {:ok, []} -> {:error, :stale_generation}
      {:error, reason} -> {:error, reason}
    end
  end

  defp retire_owned(conn, :release, holder, generation) do
    sql = "DELETE FROM coding_reservations WHERE holder=? AND generation=? RETURNING state"

    case DB.query_all(conn, sql, [holder, generation]) do
      {:ok, [["fenced"]]} ->
        with {:ok, ending} <- unfenced(conn, holder), do: closed(conn, holder, ending)

      {:ok, [[_state]]} ->
        closed(conn, holder, :released)

      {:ok, []} ->
        {:error, :stale_generation}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp retire_owned(conn, op, holder, generation) do
    {statement, result} = retirement(op)
    sql = statement <> " WHERE holder=? AND generation=?"

    case DB.execute_changes(conn, sql, [holder, generation]) do
      {:ok, 0} -> {:error, :stale_generation}
      {:ok, 1} -> {:ok, result}
      {:error, reason} -> {:error, reason}
    end
  end

  # Only its own process's doubtful end made a fenced session's holder
  # `unknown` (`Lifecycle.hold/3`), so the proof that it is gone frees the
  # session: its row changes, and offers a next turn whatever its last one's
  # outcome was. A hold another app took meanwhile stays, and so does the row.
  defp unfenced(conn, holder) do
    free = "UPDATE coding_threads SET holder='idle' WHERE thread_id=? AND holder='unknown'"
    bump = "UPDATE coding_tasks SET revision=revision+1 WHERE primary_thread=?"

    case DB.execute_changes(conn, free, [holder]) do
      {:ok, 1} -> with :ok <- DB.execute(conn, bump, [holder]), do: {:ok, :freed}
      {:ok, 0} -> {:ok, :released}
      {:error, reason} -> {:error, reason}
    end
  end

  defp retirement(:idle),
    do: {"UPDATE coding_reservations SET state='idle', updated_at=unixepoch()", :idle}

  defp retirement(:fence), do: {"UPDATE coding_reservations SET state='fenced'", :fenced}

  # The end of a close its owner recorded (`:closing`), or of a process that
  # ended by itself or with the engine. When that one ended nobody knows, so
  # all that was written so far is its own, unless the last turn known is
  # another app's: the close then begins only here, and a minute of that
  # app's writes ends as any does (`Pages.lapse/3`). What was so far another
  # app's write can be its own now, which the row shows. A lease that is no
  # session's marks none.
  defp closed(conn, holder, ending) do
    sql = """
    UPDATE coding_threads SET closed_at=unixepoch(),closing_at=CASE
      WHEN closed_at IS NULL AND closing_at IS NOT NULL THEN closing_at
      WHEN (SELECT v.intent FROM coding_turns v WHERE v.task_id=coding_threads.task_id
        AND v.thread_id=coding_threads.thread_id ORDER BY v.seq DESC LIMIT 1)='external' THEN unixepoch() END
    WHERE thread_id=?
    """

    close = fn -> with :ok <- DB.execute(conn, sql, [holder]), do: {:ok, ending} end
    Pages.owning(conn, holder, close)
  end
end
