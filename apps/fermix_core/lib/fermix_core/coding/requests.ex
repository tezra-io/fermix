defmodule FermixCore.Coding.Requests do
  @moduledoc """
  The primary claims one request before any effect can cross the link.
  Only stable, non-content receipt fields are kept. An uncertain send can
  be inspected on the original machine. It is never dispatched a second time.
  """
  alias FermixCore.Coding.Protocol
  alias FermixCore.Memory.Repo
  alias FermixCore.Memory.Repo.KeptSql, as: DB

  @safe ~w(login_id cancelled executor_id revision task_id thread_id turn_id status accepted folder_id approved
    forgotten notice_id read_revision project_id decision_id source_revision spec_id review_id pinned archived)a

  @spec once(map(), map(), function()) :: {:ok, map()} | {:error, term()}
  # The consent row is itself a unique claim. Reopening it returns current
  # account evidence and never reads an earlier device's check.
  def once(_s, %{"type" => "coding_continue"}, run) when is_function(run, 0), do: run.()

  def once(s, %{"action_window" => _, "expected_rev" => _} = req, run)
      when is_map(s) and is_function(run, 0) do
    key = %{
      home: s.home,
      owner: s.owner,
      actor: s.actor,
      executor: s.executor_id,
      id: req["request_id"],
      digest: Protocol.digest(req),
      operation: req["type"],
      device: s.device
    }

    case home(s, {:claim, key}) do
      {:ok, :new} -> complete(s, key, run.())
      {:ok, {:existing, receipt}} -> {:ok, receipt}
      {:error, reason} -> {:error, reason}
    end
  end

  def once(s, req, run) when is_map(s) and is_map(req) and is_function(run, 0), do: run.()

  defp complete(s, k, {:ok, receipt} = outcome) do
    safe = Map.take(receipt, @safe ++ Enum.map(@safe, &Atom.to_string/1))
    with {:ok, :recorded} <- home(s, {:finished, k, safe}), do: outcome
  end

  defp complete(s, k, {:error, reason} = outcome) do
    state =
      if reason in [:outcome_unknown, :executor_offline, :executor_unavailable, :worker_lost],
        do: "unknown",
        else: "rejected"

    with {:ok, :recorded} <- home(s, {:error, k, state}), do: outcome
  end

  defp home(scope, op), do: Repo.coding({:route, op}, server: scope.repo)

  @spec execute(term(), tuple()) :: {:ok, term()} | {:error, term()}
  def execute(conn, {:claim, k}) do
    sql = """
    INSERT INTO coding_routes(home,owner,actor,request_id,executor_id,origin,digest,
      destination,state,created_at) VALUES(?,?,?,?,?,?,?,?,'claimed',unixepoch())
    ON CONFLICT(home,actor,request_id) DO NOTHING
    """

    args = [k.home, k.owner, k.actor, k.id, k.executor, k.operation, k.digest, k.device]

    case DB.execute_changes(conn, sql, args) do
      {:ok, 1} -> {:ok, :new}
      {:ok, 0} -> previous(conn, k)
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
      {:ok, [[_, "accepted", data]]} -> decode(data)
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
