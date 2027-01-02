defmodule FermixCore.Coding.Executor.AtRest do
  @moduledoc """
  What is done to a session while no turn of it can start: a rename whose CLI opens the session
  (`Rename`), and a change of its goal (`Goal`).

  The task's owner is where every turn of the task starts. While this holds one that runs
  nothing, a Send finds it taken and is refused `turn_active`. A session kept loaded is asked to
  unload, since its process would go on from what it knew, and the work waits for that once, at
  most `@unload_ms`.
  """
  alias FermixCore.Coding.Executor.Execution
  alias FermixCore.Coding.Executor.Live

  # How long a kept session gets to unload: one at rest unloads at once, and a
  # Send's own wait (`Execution`) would not fit a request's deadline.
  @unload_ms 5_000

  @doc "What `work` answers, with the session of `task` held at rest for it."
  @spec held(map(), map(), (-> answer)) :: answer | {:error, :turn_active | :driver_unavailable}
        when answer: term()
  def held(scope, %{task_id: _} = task, work) when is_map(scope) and is_function(work, 0),
    do: held(scope, task, work, 1)

  defp held(scope, task, work, round) do
    sessions = Keyword.get(scope.opts, :sessions, FermixCore.Coding.Sessions)

    case DynamicSupervisor.start_child(sessions, {Live, {scope, task.task_id, self()}}) do
      {:ok, owner} ->
        try do
          work.()
        after
          :ok = DynamicSupervisor.terminate_child(sessions, owner)
        end

      {:error, {:already_started, owner}} ->
        occupied(scope, task, work, owner, round)

      {:error, _reason} ->
        {:error, :driver_unavailable}
    end
  end

  defp occupied(scope, task, work, owner, 1) do
    cond do
      Live.active?(scope, task.task_id) -> {:error, :turn_active}
      unloaded?(owner) -> held(scope, task, work, 2)
      true -> {:error, :turn_active}
    end
  end

  defp occupied(_scope, _task, _work, _owner, _round), do: {:error, :turn_active}

  defp unloaded?(owner) do
    send(owner, :release)
    Execution.unloaded?(owner, @unload_ms)
  end
end
