defmodule FermixCore.Coding.Store.Requests do
  @moduledoc """
  The primary claims one request before any effect can cross the link.
  Only stable, non-content receipt fields are kept. An uncertain send can
  be inspected on the original machine. It is never dispatched a second time.
  """
  alias FermixCore.Coding.Home.Stops
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Projects
  alias FermixCore.Memory.Repo
  alias FermixCore.StoreSql, as: DB

  @safe ~w(upload_id login_id cancelled executor_id revision task_id thread_id turn_id status accepted folder_id approved
    armed forgotten notice_id presented read_revision project_id spec_digest preview_id preview_digest decision_id source_revision spec_id review_id pinned archived)a

  @spec once(map(), map(), function()) :: {:ok, map()} | {:error, term()}
  # The consent row is itself a unique claim. Reopening it returns current
  # account evidence and never reads an earlier device's check.
  def once(s, %{"type" => "coding_continue"}, run) when is_function(run, 1), do: run.(s)

  # Reads and presentation are idempotent by notice revision. Even a
  # repeated request must see a correction or withdrawal since its reply.
  def once(s, %{"type" => op}, run)
      when op in ["coding_read", "coding_presented", "coding_rule_preview"] and
             is_function(run, 1),
      do: run.(s)

  # The original computer's receipt settles a route the home left claimed
  # or unknown, on a linked computer or this one.
  def once(s, %{"type" => "coding_status", "original_request_id" => id}, run)
      when is_map(s) and is_function(run, 1) do
    case home(s, {:stop, {:status, s, id}}) do
      {:ok, :other} ->
        if offline?(s), do: {:error, :executor_offline}, else: reconcile(s, id, run.(s))

      result ->
        result
    end
  end

  def once(s, %{"action_window" => _, "expected_rev" => _} = req, run)
      when is_map(s) and is_function(run, 1) do
    key = %{
      home: s.home,
      owner: s.owner,
      actor: s.actor,
      executor: s.executor_id,
      id: req["request_id"],
      digest: Protocol.digest(req),
      operation: req["type"],
      device: s.device,
      binding_revision: s.binding_revision,
      stop: Stops.intent(s, req),
      project: selection(req)
    }

    case home(s, {:claim, key}) do
      {:ok, {:new, _}} when is_map(key.stop) ->
        Stops.send_request(s, key)

      {:ok, {:new, grant}} ->
        complete(s, key, run.(Map.put(s, :project_grant, grant)))

      {:ok, {:existing, _}} when key.operation == "coding_dictation_finish" ->
        {:error, :already_consumed}

      {:ok, {:existing, receipt}} ->
        {:ok, receipt}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def once(s, req, run) when is_map(s) and is_map(req) and is_function(run, 1), do: run.(s)

  defp offline?(%{peer: peer}), do: not peer.connected
  defp offline?(_local), do: false

  # A linked computer's view arrives with string keys, this computer's own
  # (`Execution.status/2`) with atom keys; the receipt is read from either.
  defp reconcile(s, id, {:ok, %{} = view} = result) do
    receipt =
      view
      |> Map.new(fn {key, value} -> {to_string(key), value} end)
      |> Map.take(~w(executor_id task_id turn_id thread_id project_id revision review_id))

    case receipt do
      %{"executor_id" => executor, "task_id" => task, "turn_id" => turn}
      when executor == s.executor_id and is_binary(task) and is_binary(turn) ->
        with {:ok, :checked} <- home(s, {:reconcile, s, id, receipt}), do: result

      _ ->
        {:error, :invalid_receipt}
    end
  end

  defp reconcile(_, _, {:error, reason}), do: {:error, reason}
  defp reconcile(_, _, _), do: {:error, :invalid_receipt}

  defp selection(%{"type" => op} = req)
       when op in ["coding_turn", "coding_update", "coding_approve_spec"],
       do: Map.take(req, ~w(project_id project_revision folder_id))

  defp selection(_), do: nil

  defp complete(s, k, {:ok, receipt} = outcome) do
    safe = Map.take(receipt, @safe ++ Enum.map(@safe, &Atom.to_string/1))
    with {:ok, :recorded} <- home(s, {:finished, k, safe}), do: outcome
  end

  defp complete(s, k, {:error, reason} = outcome) do
    state = if Protocol.uncertain?(reason), do: "unknown", else: "rejected"

    with {:ok, :recorded} <- home(s, {:error, k, state}) do
      if k.operation == "coding_turn" and state == "unknown" and Map.has_key?(s, :peer),
        do: {:error, :outcome_unknown},
        else: outcome
    end
  end

  defp home(scope, op), do: Repo.coding({:route, op}, server: scope.repo)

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
