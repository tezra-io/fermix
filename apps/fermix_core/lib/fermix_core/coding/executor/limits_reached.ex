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

  Such a turn is recorded and told before any of this (`find/2`), and nobody waits for it: it is a
  task of its own, which ends within the limits that the account check and the keeper's question
  have. Where it finds limits they are kept with the turn and the session's row changes
  (`Coding.Store.LimitsReached`), so the apps read the turn again. Where no answer comes, or
  none that can be read, or nothing in it counts, the turn stays as it was told. So it does where
  the engine stops first: nothing is guessed, and nothing is asked again.

  A program can also end a turn as done when the plan stopped it, and then only what is left of the
  plan says that it did. The turn's owner asks for that before it records the turn (`used_up/2`), and
  keeps what it found with a turn that failed for it (`keep/3`).
  """
  require Logger

  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.Options
  alias FermixCore.Coding.Executor.UsageCheck
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Usage
  alias FermixCore.Harness.MachineStore

  @typedoc """
  The turn: its harness, the `account` it was started for, nil where its harness named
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
  def find(%{opts: opts} = scope, %{agent: _, account: _} = turn) when is_list(opts),
    do: if(asks?(turn), do: start(scope, turn), else: :ok)

  @doc "Whether that turn's plan can be asked about: its account is known, and its harness says."
  @spec asks?(turn()) :: boolean()
  def asks?(%{agent: agent, account: account}),
    do: is_binary(account) and Harnesses.can?(agent, :usage)

  defp start(%{opts: opts} = scope, turn) do
    tasks = Keyword.get(opts, :task_supervisor, FermixCore.TaskSupervisor)

    case Task.Supervisor.start_child(tasks, fn -> named(scope, turn) end) do
      {:ok, _task} -> :ok
      {:error, reason} -> unnamed(turn, reason)
    end
  end

  defp named(scope, turn) do
    case used_up(scope, turn) do
      {:ok, [_ | _] = limits} -> keep(scope, turn, limits)
      {:ok, []} -> :ok
      # Nothing of the turn's, and what the keeper has logged.
      {:error, reason} when reason in [:another_account, :unreadable] -> :ok
      {:error, reason} -> unnamed(turn, reason)
    end
  end

  @doc """
  The limits of the plan that are used up now and count for that turn, none where nothing stopped
  it. An error is no answer: another account is signed in by then, or none, or its harness did not
  say. It waits for that, so it is asked in a task (`asks?/1` first).
  """
  @spec used_up(map(), turn()) :: {:ok, [Usage.limit()]} | {:error, term()}
  def used_up(%{opts: opts} = scope, %{agent: agent, account: account} = turn)
      when is_list(opts) and is_binary(account) do
    with {:ok, found, vendor_opts} <- Options.account(scope, %{agent: agent}),
         {:ok, usage} <- left(scope, turn, found, vendor_opts),
         do: {:ok, Usage.reached(usage, turn.model)}
  end

  defp left(scope, turn, found, vendor_opts) do
    key = {scope.home, scope.owner, turn.agent}

    with true <- UsageCheck.account(found) == turn.account,
         {_found, %{state: :read} = usage} <-
           UsageCheck.again(key, vendor_opts, scope, fn -> found end) do
      {:ok, usage}
    else
      false -> {:error, :another_account}
      {_found, _none} -> {:error, :unreadable}
    end
  end

  @doc "Keeps those limits with that turn, which is recorded as failed, and tells the apps."
  @spec keep(map(), turn(), [Usage.limit(), ...]) :: :ok
  def keep(scope, turn, [_ | _] = limits) do
    ids = Map.take(turn, [:task_id, :turn_id])
    save = {:catalog, {:limits_reached, scope, ids, limits}}

    case MachineStore.operation(save, server: scope.store) do
      {:ok, :changed} -> Activity.announce(scope, {:coding_index, scope.executor_id})
      {:error, reason} -> unnamed(turn, reason)
    end
  end

  defp unnamed(turn, reason) do
    Logger.warning(
      "Coding turn #{turn.turn_id}: which limit refused it is not known: #{inspect(reason)}"
    )
  end
end
