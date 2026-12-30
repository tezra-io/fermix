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
  # `Coding.RequestRoutesTest` holds each to the types it states.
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
  # or unknown, on a linked computer or this one. Its word that a request
  # never started is the home's too only once nothing with that ID can.
  def once(s, %{"type" => "coding_status", "original_request_id" => id}, run)
      when is_map(s) and is_function(run, 1) do
    case home(s, {:original, s, id}) do
      {:ok, kind} when is_atom(kind) -> original(s, id, kind, run)
      result -> result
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
      stopped: stopped(req),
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

  defp original(s, id, kind, run) do
    cond do
      offline?(s) -> {:error, :executor_offline}
      kind == :no_send -> {:error, :not_found}
      Map.get(s, :owed, false) -> {:error, :outcome_unknown}
      true -> reconcile(s, id, run.(s))
    end
  end

  defp offline?(%{peer: peer}), do: not peer.connected
  defp offline?(_local), do: false

  # The original computer's status view, in the wire shape on either
  # route (`Route.call/2`).
  defp reconcile(s, id, {:ok, %{} = view} = result) do
    receipt = Map.take(view, ~w(executor_id task_id turn_id thread_id project_id revision))

    case receipt do
      %{"executor_id" => executor, "task_id" => task, "turn_id" => turn}
      when executor == s.executor_id and is_binary(task) and is_binary(turn) ->
        with {:ok, :checked} <- home(s, {:reconcile, s, id, receipt}), do: result

      _ ->
        {:error, :invalid_receipt}
    end
  end

  defp reconcile(s, id, {:error, reason})
       when reason in [:never_started, {:linked, "never_started"}],
       do: home(s, {:void, s, id})

  defp reconcile(_, _, {:error, reason}), do: {:error, reason}
  defp reconcile(_, _, _), do: {:error, :invalid_receipt}

  # A computer answers a Stop with `status` alone; the claim names the turn.
  defp stopped(%{"type" => "coding_cancel"} = req), do: Map.take(req, ~w(task_id turn_id))
  defp stopped(_), do: nil

  defp selection(%{"type" => op} = req) when op in @selecting,
    do: Map.take(req, ~w(project_id project_revision folder_id))

  defp selection(_), do: nil

  defp complete(s, k, {:ok, receipt} = outcome) do
    safe = Map.take(receipt, Store.Requests.safe_fields())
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
