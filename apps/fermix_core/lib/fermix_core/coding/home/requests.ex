defmodule FermixCore.Coding.Home.Requests do
  @moduledoc """
  The primary claims one request before any effect can cross the link.
  Only stable, non-content receipt fields are kept. An uncertain send can
  be inspected on the original machine. It is never dispatched a second time.
  The claims themselves are `Coding.Store.Requests`, run inside
  `Memory.Repo`.
  """
  alias FermixCore.Coding.Home.Stops
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store
  alias FermixCore.Memory.Repo

  # Picked out of the contract's request types (`Protocol.types/0`), which
  # `Protocol.subset!/1` checks as this module compiles: the requests a
  # repeat must run again, and the ones that name a project destination.
  @repeated Protocol.subset!(~w(coding_read coding_presented coding_rule_preview))
  @selecting Protocol.subset!(~w(coding_turn coding_update coding_approve_spec))

  @spec once(map(), map(), function()) :: {:ok, map()} | {:error, term()}
  # The consent row is itself a unique claim. Reopening it returns current
  # account evidence and never reads an earlier device's check.
  def once(s, %{"type" => "coding_continue"}, run) when is_function(run, 1), do: run.(s)

  # Reads and presentation are idempotent by notice revision. Even a
  # repeated request must see a correction or withdrawal since its reply.
  def once(s, %{"type" => op}, run)
      when op in @repeated and is_function(run, 1),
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

  defp selection(%{"type" => op} = req) when op in @selecting,
    do: Map.take(req, ~w(project_id project_revision folder_id))

  defp selection(_), do: nil

  defp complete(s, k, {:ok, receipt} = outcome) do
    safe_fields = Store.Requests.safe_fields()
    safe = Map.take(receipt, safe_fields ++ Enum.map(safe_fields, &Atom.to_string/1))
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
end
