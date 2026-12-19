defmodule FermixCore.Coding.Store.Requests do
  @moduledoc """
  The request claims `Memory.Repo` runs in its own process: claim a route
  once, record its stable receipt or its failure, settle an uncertain
  route from the original computer's receipt, and answer a repeated
  request from the first one's receipt. The home's side, which decides
  when to claim, is `Coding.Home.Requests`.
  """
  alias FermixCore.Coding.Store.Projects
  alias FermixCore.Coding.Store.Stops
  alias FermixCore.StoreSql, as: DB

  @safe ~w(upload_id login_id cancelled executor_id revision task_id thread_id turn_id status accepted folder_id approved
    armed forgotten notice_id presented read_revision project_id spec_digest preview_id preview_digest decision_id source_revision spec_id review_id pinned archived)a

  @doc "The receipt fields a route keeps: stable, and never content."
  @spec safe_fields() :: [atom()]
  def safe_fields, do: @safe

  @spec execute(term(), tuple()) :: {:ok, term()} | {:error, term()}
  def execute(conn, {:stop, op}), do: Stops.execute(conn, op)

  def execute(conn, {:claim, k}) do
    DB.in_transaction(conn, fn -> claim(conn, k) end)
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

    save(
      conn,
      sql,
      [row[:task_id] || row["task_id"], row[:turn_id] || row["turn_id"], receipt],
      k
    )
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

  defp claim(conn, k) do
    sql = """
    INSERT INTO coding_routes(home,owner,actor,request_id,executor_id,origin,digest,
      destination,state,created_at) VALUES(?,?,?,?,?,?,?,?,'claimed',unixepoch())
    ON CONFLICT(home,actor,request_id) DO NOTHING
    """

    args = [k.home, k.owner, k.actor, k.id, k.executor, k.operation, k.digest, k.device]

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
      {:ok, _} -> {:error, :outcome_unknown}
      {:error, reason} -> {:error, reason}
    end
  end

  defp decode(data) when is_binary(data) do
    case Jason.decode(data) do
      {:ok, %{"receipt" => receipt}} when is_map(receipt) ->
        fields =
          for key <- @safe,
              Map.has_key?(receipt, Atom.to_string(key)),
              into: %{},
              do: {key, receipt[Atom.to_string(key)]}

        {:ok, {:existing, fields}}

      _ ->
        {:error, :invalid_receipt}
    end
  end

  defp decode(_), do: {:error, :invalid_receipt}
end
