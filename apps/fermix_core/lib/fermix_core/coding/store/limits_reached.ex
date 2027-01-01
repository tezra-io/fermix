defmodule FermixCore.Coding.Store.LimitsReached do
  @moduledoc """
  The limits of the owner's plan that a failed turn ran into, kept with the turn as its harness
  answered after it (`Coding.Executor.LimitsReached`). It is a record of that moment: it is
  written once, and no later answer moves it. Every read of the turn has it as the apps draw a
  limit (`limits_reached`), and a turn with none has no such key.

  Keeping it is a row change (`Pages.touch/2`) at the revision the session has: it changes what
  an app shows of a turn that is over and nothing that a request of the owner's rests on.
  """
  require Logger
  alias FermixCore.Coding.Store.Pages
  alias FermixCore.Coding.Usage
  alias FermixCore.StoreSql, as: DB

  @save """
  UPDATE coding_turns SET limits_reached=?1
  WHERE turn_id=?2 AND task_id=?3 AND status='failed' AND limits_reached IS NULL
    AND EXISTS(SELECT 1 FROM coding_tasks WHERE task_id=?3 AND home=?4 AND owner=?5)
  """

  @doc "Keep `limits`, one or more, with that failed turn of the owner's, which has none yet."
  @spec save(term(), map(), map(), [Usage.limit(), ...]) :: {:ok, :changed} | {:error, term()}
  def save(conn, %{home: home, owner: owner}, %{turn_id: turn, task_id: task}, [_ | _] = limits)
      when is_binary(turn) and is_binary(task) do
    DB.in_transaction(conn, fn ->
      with {:ok, json} <- Jason.encode(Usage.lines(limits)),
           {:ok, 1} <- DB.execute_changes(conn, @save, [json, turn, task, home, owner]),
           {:ok, _row} <- Pages.touch(conn, [task]) do
        {:ok, :changed}
      else
        {:ok, 0} -> {:error, :not_found}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  @doc "`turn` with the limits kept of it (`coding_turns.limits_reached`), where there are any."
  @spec put(map(), String.t() | nil) :: map()
  def put(turn, nil) when is_map(turn), do: turn

  # Only `save/4` writes the column: a value it could not have written reads as none, and the log
  # says so.
  def put(turn, json) when is_map(turn) and is_binary(json) do
    with {:ok, limits} <- Jason.decode(json),
         true <- Usage.lines?(limits) do
      Map.put(turn, :limits_reached, limits)
    else
      _unreadable ->
        Logger.warning("The limits kept with a Code turn could not be read")
        turn
    end
  end
end
