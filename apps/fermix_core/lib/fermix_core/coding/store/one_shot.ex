defmodule FermixCore.Coding.Store.OneShot do
  @moduledoc """
  Machine half of a chat or scheduled run. The home owns the delivery
  projection. An execution claim exists before any CLI can be dispatched.
  The only transferable handle is a completed native thread in its lineage.
  """

  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Admission
  alias FermixCore.Coding.Store.ConfigReview
  alias FermixCore.StoreSql, as: DB

  @active ~w(starting running submitting polling)

  @spec lineage(map()) :: String.t()
  def lineage(%{origin_kind: "scheduled", parent_job_id: id}) when is_binary(id) and id != "",
    do: "job:" <> id

  def lineage(%{origin_kind: "chat", origin_session_id: id}) when is_binary(id),
    do: "chat:" <> id

  def lineage(%{id: id}) when is_binary(id), do: "run:" <> id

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

  def execute(conn, {:progress, id, status})
      when is_binary(id) and status in ["running", "polling"] do
    sql = "UPDATE coding_runs SET status=? WHERE run_id=? AND status IN ('starting','submitting')"
    with :ok <- DB.execute(conn, sql, [status, id]), do: {:ok, :recorded}
  end

  def execute(conn, {:cloud_idle, run_id}) when is_binary(run_id) do
    DB.in_transaction(conn, fn -> rearm_cloud(conn, run_id) end)
  end

  def execute(_conn, _op), do: {:error, :unknown_operation}

  # Polling owns the existing tracking slot between invocations. Clear the
  # finished CLI's group only once, never a new holder or a cancelled run.
  defp rearm_cloud(conn, id) do
    sql = """
    UPDATE coding_reservations SET process_group=NULL,worker_generation=NULL,state='starting'
    WHERE holder=? AND source='one_shot' AND state='running'
    AND EXISTS (SELECT 1 FROM coding_runs WHERE run_id=? AND vendor='codex_cloud')
    """

    with {:ok, 1} <- DB.execute_changes(conn, sql, [id, id]),
         :ok <-
           DB.execute(
             conn,
             "UPDATE coding_requests SET phase='reserved' WHERE holder=? AND action='run'",
             [id]
           ) do
      {:ok, :pollable}
    else
      {:ok, _} -> {:error, :stale_generation}
      {:error, reason} -> {:error, reason}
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
    case DB.query_all(conn, "SELECT status FROM coding_runs WHERE run_id=?", [id]) do
      {:ok, [[previous]]} when previous in @active ->
        with :ok <- ConfigReview.one_shot(conn, id, changes),
             do: settle(conn, id, status, outcome)

      {:ok, [[previous]]} ->
        {:ok, {:recorded, previous}}

      {:ok, []} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp settle(conn, id, status, outcome) do
    sql = "UPDATE coding_runs SET status=?,outcome=? WHERE run_id=?"
    receipt = "UPDATE coding_requests SET phase='settled' WHERE holder=? AND action='run'"

    with :ok <- DB.execute(conn, sql, [status, outcome, id]),
         :ok <- DB.execute(conn, receipt, [id]),
         {:ok, ending} when ending in [:released, :fenced] <-
           Admission.retire(conn, :release, id, id) do
      {:ok, {:recorded, status}}
    end
  end
end
