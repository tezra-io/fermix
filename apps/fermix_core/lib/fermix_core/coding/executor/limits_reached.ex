defmodule FermixCore.Coding.Executor.LimitsReached do
  @moduledoc """
  Names the limits of the owner's plan that a turn ran into, once its harness refused it at one
  (`Protocol.limit_failures/0`). The word such a turn fails with says neither which limit it was
  nor when that opens, and a harness can have one word for a plan that is used up and for too
  many requests at once. So the harness is asked what is left, whatever is held of it
  (`UsageCheck.again/4`), and the turn keeps the limits of that answer that are used up and count
  for the model it ran on (`Usage.reached/2`).

  Only the account the turn was started for is asked about, where it is signed in still and has
  a plan. A harness that does not say what is left is asked nothing.

  The turn is recorded and told before any of this, and nobody waits for it: it is a task of its
  own, which ends within the limits that the account check and the keeper's question have.
  Where it finds limits they are kept with the turn and the session's row changes
  (`Coding.Store.LimitsReached`), so the apps read the turn again. Where no answer comes, or
  none that can be read, or nothing in it counts, the turn stays as it was told. So it does where
  the engine stops first: nothing is guessed, and nothing is asked again.
  """
  require Logger

  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.Options
  alias FermixCore.Coding.Executor.UsageCheck
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Usage
  alias FermixCore.Harness.MachineStore

  @typedoc """
  The refused turn: its harness, the `account` it was started for, nil where its harness named
  none, and the `model` it ran on by the program's own name, nil where that is not known.
  """
  @type turn :: %{
          task_id: String.t(),
          turn_id: String.t(),
          agent: String.t(),
          account: String.t() | nil,
          model: String.t() | nil
        }

  @doc "Starts to find out which limits that recorded turn ran into, and returns at once."
  @spec find(map(), turn()) :: :ok
  def find(%{opts: opts} = scope, %{agent: agent, account: account} = turn) when is_list(opts) do
    if is_binary(account) and Harnesses.can?(agent, :usage),
      do: start(scope, turn),
      else: :ok
  end

  defp start(%{opts: opts} = scope, turn) do
    tasks = Keyword.get(opts, :task_supervisor, FermixCore.TaskSupervisor)

    case Task.Supervisor.start_child(tasks, fn -> named(scope, turn) end) do
      {:ok, _task} -> :ok
      {:error, reason} -> unnamed(turn, reason)
    end
  end

  defp named(scope, turn) do
    key = {scope.home, scope.owner, turn.agent}

    with {:ok, found, vendor_opts} <- Options.account(scope, %{agent: turn.agent}),
         true <- UsageCheck.account(found) == turn.account,
         {_found, usage} = UsageCheck.again(key, vendor_opts, scope, fn -> found end),
         [_ | _] = limits <- Usage.reached(usage, turn.model),
         {:ok, :changed} <- keep(scope, turn, limits) do
      Activity.announce(scope, {:coding_index, scope.executor_id})
    else
      # Another account's plan, or none, and a plan with nothing used up that counts.
      nothing when nothing in [false, []] -> :ok
      {:error, reason} -> unnamed(turn, reason)
    end
  end

  defp keep(scope, turn, limits) do
    ids = Map.take(turn, [:task_id, :turn_id])
    MachineStore.operation({:catalog, {:limits_reached, scope, ids, limits}}, server: scope.store)
  end

  defp unnamed(turn, reason) do
    Logger.warning(
      "Coding turn #{turn.turn_id}: which limit refused it is not known: #{inspect(reason)}"
    )
  end
end
