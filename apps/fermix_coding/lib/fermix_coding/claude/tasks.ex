defmodule FermixCoding.Claude.Tasks do
  @moduledoc """
  What Claude Code has running beside its agent, as it says: a helper, a command left in the
  background, and any other task of its own. The session does not rest before each has ended.

  A task that a step of the turn left running can be stopped by itself, and the turn goes on.
  The engine is told which steps these are (`FermixCoding.Driver.stoppable/1`) and names one
  by its ID; Claude Code is asked by the task's own.
  """
  alias FermixCoding.Driver

  # The most tasks kept, and the most stops that wait for Claude Code's answer.
  @most 64

  @doc "Keeps a task that Claude Code says it has started."
  @spec started(map(), map()) :: Driver.reply()
  def started(%{tasks: tasks} = s, %{"task_id" => task} = m) when is_binary(task) do
    # One past the bound is never seen to end, so the session never rests.
    if map_size(tasks) < @most,
      do: now(s, Map.put(tasks, task, step(s, m))),
      else: now(s, Map.put(tasks, :untracked, nil))
  end

  @doc "Forgets a task that Claude Code says has ended."
  @spec ended(map(), term()) :: Driver.reply()
  def ended(%{tasks: tasks} = s, task), do: now(s, Map.delete(tasks, task))

  defp now(s, tasks) do
    steps = steps(tasks)
    told = if steps == steps(s.tasks), do: [], else: [Driver.stoppable(steps)]
    {:ok, %{s | tasks: tasks}, told}
  end

  defp steps(tasks), do: tasks |> Map.values() |> Enum.filter(&is_binary/1) |> Enum.sort()

  # The step a task belongs to, as the turn shows it, or nil. A task the agent waits for ends
  # with its step, and the steps of a helper are none of the turn's.
  defp step(_s, %{"is_backgrounded" => false}), do: nil

  defp step(s, %{"tool_use_id" => id})
       when is_binary(id) and byte_size(id) in 1..128 and not is_map_key(s.helper_calls, id),
       do: id

  defp step(_s, _m), do: nil

  @doc """
  Asks Claude Code to stop the task of `step`, and nothing else. `ref` names the stop in what
  comes of it. A step with no task that runs is refused here.
  """
  @spec stop(map(), String.t(), String.t()) :: Driver.reply()
  def stop(%{stops: stops} = s, ref, step)
      when is_binary(ref) and is_binary(step) and map_size(stops) < @most do
    case Enum.find(s.tasks, fn {_task, of} -> of == step end) do
      {task, ^step} ->
        key = Driver.token()
        {:ok, %{s | stops: Map.put(stops, key, ref)}, [{:write, request(key, task)}]}

      nil ->
        Driver.rejected(s, "stop_step", ref)
    end
  end

  def stop(s, ref, step) when is_binary(ref) and is_binary(step),
    do: Driver.rejected(s, "stop_step", ref)

  defp request(key, task) do
    %{
      "type" => "control_request",
      "request_id" => key,
      "request" => %{"subtype" => "stop_task", "task_id" => task}
    }
  end

  @doc """
  Claude Code's answer to the stop it was asked for as `key`. The task has ended only once it
  says that too (`ended/2`).
  """
  @spec answered(map(), String.t(), map()) :: Driver.reply()
  def answered(s, key, answer) when is_map_key(s.stops, key) and is_map(answer) do
    {ref, stops} = Map.pop!(s.stops, key)
    next = %{s | stops: stops}

    if answer["subtype"] == "success",
      do: Driver.accepted(next, "stop_step", ref),
      else: Driver.rejected(next, "stop_step", ref, answer["error"])
  end
end
