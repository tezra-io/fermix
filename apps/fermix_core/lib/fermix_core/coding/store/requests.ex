defmodule FermixCore.Coding.Store.Requests do
  @moduledoc """
  The request claims `Memory.Repo` runs in its own process: claim a route
  once, record its stable receipt or its failure, settle an uncertain
  route from the original computer's receipt, answer a repeated request
  from the first one's receipt, and make void one that never arrived.
  The home's side, which decides when to claim, is `Coding.Home.Requests`.
  """
  alias FermixCore.Coding.Store.Projects
  alias FermixCore.Coding.Store.Stops
  alias FermixCore.StoreSql, as: DB

  @safe ~w(upload_id login_id callback received cancelled executor_id revision task_id thread_id turn_id status accepted folder_id approved
    armed forgotten notice_id presented project_id spec_digest decision_id source_revision spec_id pinned archived
    backend processing)

  @doc "The receipt fields a route keeps, by their wire names: stable, and never content."
  @spec safe_fields() :: [String.t()]
  def safe_fields, do: @safe

  @spec execute(term(), tuple()) :: {:ok, term()} | {:error, term()}
  def execute(conn, {:stop, op}), do: Stops.execute(conn, op)

  def execute(conn, {:claim, k}) do
    DB.in_transaction(conn, fn -> claim(conn, k) end)
  end

  # What the home knows of the request a `coding_status` names: a Stop's
  # outcome, or which other request it is.
  def execute(conn, {:original, s, id}) do
    case Stops.execute(conn, {:status, s, id}) do
      {:ok, :other} -> known(conn, s, id)
      stop -> stop
    end
  end

  # The computer has no record of this request. One the home never had
  # either is made void here for every app of the home, so that whatever
  # still comes with its ID is refused at the claim.
  def execute(conn, {:void, s, id}) do
    looked = fn ->
      case known(conn, s, id) do
        {:ok, :unclaimed} -> void(conn, s, id)
        {:ok, :send} -> {:ok, :void}
        {:ok, _started_or_no_send} -> {:error, :not_found}
        {:error, reason} -> {:error, reason}
      end
    end

    with {:ok, :void} <- DB.in_transaction(conn, looked), do: {:error, :never_started}
  end

  def execute(conn, {:reconcile, s, id, receipt}) do
    sql = """
    UPDATE coding_routes SET state='accepted',task_id=?,turn_id=?,destination=?
      WHERE home=? AND actor=? AND request_id=? AND executor_id=? AND owner=?
      AND origin='coding_turn' AND state IN ('claimed','unknown')
    """

    data = Jason.encode!(%{device: s.device, receipt: receipt})

    args = [
      receipt["task_id"],
      receipt["turn_id"],
      data,
      s.home,
      s.actor,
      id,
      s.executor_id,
      s.owner
    ]

    case DB.execute_changes(conn, sql, args) do
      {:ok, 1} -> {:ok, :checked}
      {:ok, 0} -> check_accepted(conn, s, id, receipt)
      {:error, reason} -> {:error, reason}
    end
  end

  def execute(conn, {:finished, k, row}) do
    sql = """
    UPDATE coding_routes SET state='accepted',task_id=?,turn_id=?,destination=?
    WHERE home=? AND actor=? AND request_id=? AND digest=? AND state='claimed'
    """

    receipt = Jason.encode!(%{device: k.device, receipt: row})
    turn = k.stopped || row

    save(conn, sql, [turn["task_id"], turn["turn_id"], receipt], k)
  end

  def execute(conn, {:error, k, state}) do
    sql = """
    UPDATE coding_routes SET state=? WHERE home=? AND actor=? AND request_id=? AND digest=? AND state='claimed'
    """

    save(conn, sql, [state], k)
  end

  # A second client or the original request can have confirmed it first.
  # Never turn a missing, rejected or differently bound route into success.
  defp check_accepted(conn, s, id, receipt) do
    sql = """
    SELECT 1 FROM coding_routes
    WHERE home=? AND actor=? AND request_id=? AND executor_id=? AND owner=?
      AND origin='coding_turn' AND state='accepted' AND task_id=? AND turn_id=?
      AND json_extract(destination,'$.receipt.thread_id') IS ?
    """

    args = [
      s.home,
      s.actor,
      id,
      s.executor_id,
      s.owner,
      receipt["task_id"],
      receipt["turn_id"],
      receipt["thread_id"]
    ]

    case DB.query_all(conn, sql, args) do
      {:ok, [[1]]} -> {:ok, :checked}
      {:ok, []} -> {:error, :invalid_receipt}
      {:error, reason} -> {:error, reason}
    end
  end

  # The actor is the app's pairing, which can change between a request and
  # the question about it, so the ID is looked for under every actor. Only
  # the computer a Send went to can say what became of it.
  defp known(conn, s, id) do
    sql =
      "SELECT origin,actor,executor_id,state FROM coding_routes WHERE home=? AND request_id=?"

    {actor, host} = {s.actor, s.executor_id}

    case DB.query_all(conn, sql, [s.home, id]) do
      {:ok, []} -> {:ok, :unclaimed}
      {:ok, [["void" | _]]} -> {:error, :never_started}
      {:ok, [["coding_turn", ^actor, ^host, "accepted"]]} -> {:ok, :started}
      {:ok, [["coding_turn", ^actor, ^host, _]]} -> {:ok, :send}
      {:ok, _other} -> {:ok, :no_send}
      {:error, reason} -> {:error, reason}
    end
  end

  defp void(conn, s, id) do
    sql = """
    INSERT INTO coding_routes(home,owner,actor,request_id,executor_id,origin,digest,state,created_at)
    VALUES(?,?,'void',?,?,'void','void','rejected',unixepoch())
    """

    with :ok <- DB.execute(conn, sql, [s.home, s.owner, id, s.executor_id]), do: {:ok, :void}
  end

  defp claim(conn, k) do
    sql = """
    INSERT INTO coding_routes(home,owner,actor,request_id,executor_id,origin,digest,
      destination,state,created_at)
    SELECT ?,?,?,?,?,?,?,?,'claimed',unixepoch() WHERE NOT EXISTS
      (SELECT 1 FROM coding_routes WHERE home=? AND actor='void' AND request_id=?)
    ON CONFLICT(home,actor,request_id) DO NOTHING
    """

    row = [k.home, k.owner, k.actor, k.id, k.executor, k.operation, k.digest, k.device]
    args = row ++ [k.home, k.id]

    case DB.execute_changes(conn, sql, args) do
      {:ok, 1} -> authorize(conn, k)
      {:ok, 0} -> previous(conn, k)
      {:error, reason} -> {:error, reason}
    end
  end

  defp authorize(conn, %{stop: stop} = k) when is_map(stop), do: Stops.queue(conn, k)

  defp authorize(conn, k) do
    with {:ok, grant} <- Projects.check(conn, k), do: {:ok, {:new, grant}}
  end

  defp save(conn, sql, fields, k) do
    case DB.execute_changes(conn, sql, fields ++ [k.home, k.actor, k.id, k.digest]) do
      {:ok, 1} -> {:ok, :recorded}
      {:ok, _} -> {:error, :outcome_unknown}
      {:error, reason} -> {:error, reason}
    end
  end

  defp previous(conn, k) do
    sql =
      "SELECT digest,state,destination FROM coding_routes WHERE home=? AND actor=? AND request_id=?"

    case DB.query_all(conn, sql, [k.home, k.actor, k.id]) do
      {:ok, [[digest, _, _]]} when k.digest != digest -> {:error, :request_conflict}
      {:ok, [[_, state, data]]} when state in ["accepted", "stop_pending"] -> decode(data)
      {:ok, [[_, "rejected", _]]} -> {:error, :previously_rejected}
      {:ok, [_claimed_or_unknown]} -> {:error, :outcome_unknown}
      {:ok, []} -> {:error, :never_started}
      {:error, reason} -> {:error, reason}
    end
  end

  # A repeated request is answered with the first answer's receipt in the
  # wire shape the first answer had.
  defp decode(data) when is_binary(data) do
    case Jason.decode(data) do
      {:ok, %{"receipt" => receipt}} when is_map(receipt) ->
        {:ok, {:existing, Map.take(receipt, @safe)}}

      _ ->
        {:error, :invalid_receipt}
    end
  end

  defp decode(_), do: {:error, :invalid_receipt}
end
