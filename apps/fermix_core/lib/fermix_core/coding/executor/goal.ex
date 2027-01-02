defmodule FermixCore.Coding.Executor.Goal do
  @moduledoc """
  The goal of a session, in a harness whose sessions can have one
  (`c:FermixCore.Coding.Harness.goal/0`).

  The harness keeps the goal with the session, so its program alone says how it stands. While a
  turn of Fermix's runs, the turn's owner has the program's last word (`Live.goal/2`) and passes on
  what its owner does with it. At rest the program is asked as an app opens the session, and
  changes the goal without opening it. What it said is not kept.

  The sentence is its owner's text, as a message is: no log and no trace has it.
  """
  require Logger

  alias FermixCore.Coding.AppWords
  alias FermixCore.Coding.Executor.AtRest
  alias FermixCore.Coding.Executor.Execution
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Executor.Options
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Harness.Vendors

  # A goal in one of these goes on no more. One that used the tokens it may have is stopped
  # again at once, so its owner sets a new one with more.
  @over ~w(complete budget_limited)

  # How long a session's opening waits for its goal. The program may be reading a long history
  # first, or start, and the opening has all else by then.
  @open_ms 3_000

  @doc """
  The session `task`, where its next turn can have the goal that `req` sets (`goal`) or go on
  with the one there is (`resume_goal`). Any other request passes.
  """
  @spec take(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def take(s, task, %{"goal" => _} = req) when is_map(s) do
    cond do
      not Harnesses.can?(task.agent, :goal) -> {:error, :unsupported_operation}
      is_map_key(req, "attach_ids") -> {:error, :attachments_unsupported}
      true -> {:ok, task}
    end
  end

  def take(s, task, %{"intent" => "resume_goal"}) when is_map(s) do
    with {:ok, goal} <- at_rest(s, task, :now) do
      if resumable?(goal), do: {:ok, task}, else: {:error, :goal_unavailable}
    end
  end

  def take(s, task, req) when is_map(s) and is_map(req), do: {:ok, task}

  @doc """
  The launch plan `program` of such a turn, with what its driver is told beside the message. One
  whose permissions leave a goal alone is refused.
  """
  @spec plan(map(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def plan(program, agent, %{"goal" => %{"token_limit" => limit}}) when is_map(program) do
    with :ok <- permitted(program, agent) do
      beside = Map.put(Map.get(program, :beside, %{}), :goal, %{token_limit: limit})
      {:ok, Map.put(program, :beside, beside)}
    end
  end

  def plan(program, agent, %{"intent" => "resume_goal"}) when is_map(program),
    do: with(:ok <- permitted(program, agent), do: {:ok, program})

  def plan(program, _agent, req) when is_map(program) and is_map(req), do: {:ok, program}

  @doc """
  Whether the session's goal waits in the turn `c`, and none is set in it: one that another
  session's message began, or that is the work of a chat's or a job's run. A goal is its
  owner's. The program is told so as it opens the session
  (`c:FermixCore.Coding.Harness.goal/0`), so no program that is there already runs such a turn.
  """
  @spec waits?(map()) :: boolean()
  def waits?(%{agent: agent} = c),
    do: (is_binary(c[:message_id]) or is_binary(c[:run_id])) and Harnesses.can?(agent, :goal)

  defp permitted(program, agent) do
    %{not_with: alone} = Harnesses.goal(agent)
    chosen = program[:permissions] || %{}

    if Map.take(chosen, Map.keys(alone)) == alone,
      do: {:error, :invalid_permission},
      else: :ok
  end

  @doc """
  `view`, a session's as an app opens it, with its goal and with what can be done with that now.
  Both are left out for an app that draws none, for a harness without them, and where its
  program did not say.
  """
  @spec put(map(), map(), map()) :: map()
  def put(view, s, %{agent: agent} = task) when is_map(view) do
    with true <- AppWords.draws?(s, :goal) and Harnesses.can?(agent, :goal),
         {:ok, goal} <- now(s, task) do
      acting(Map.put(view, :goal, goal), goal)
    else
      _unsaid -> view
    end
  end

  defp acting(%{allowed_actions: actions} = view, goal),
    do: %{view | allowed_actions: actions ++ takes(goal, actions)}

  defp acting(view, _goal), do: view

  # A goal goes on in a turn of its own, where the session can have one. What pauses or clears
  # it can be asked beside a turn of Fermix's too.
  defp takes(nil, _actions), do: []

  defp takes(goal, actions) do
    rest? = "turn" in actions
    open? = rest? or "cancel" in actions

    for {action, true} <- [
          {"resume_goal", rest? and resumable?(goal)},
          {"pause_goal", open? and takes?(goal, "pause")},
          {"clear_goal", open? and takes?(goal, "clear")}
        ],
        do: action
  end

  defp resumable?(%{"state" => state}), do: state not in @over
  defp resumable?(_none), do: false

  @doc "Whether `action` can be done with `goal` as it is known, nil for none."
  @spec takes?(Harness.goal() | nil | :unknown, String.t()) :: boolean()
  def takes?(%{"state" => state}, "pause"), do: state == "active"
  def takes?(%{"state" => _}, "clear"), do: true
  def takes?(goal, action) when goal in [nil, :unknown] and is_binary(action), do: false

  defp now(s, task) do
    wait = Keyword.get(s.opts, :goal_ms, @open_ms)

    with {:error, :inactive} <- Live.goal(s, task.task_id),
         do: at_rest(s, task, :now, call_ms: wait)
  end

  @doc """
  Pause the goal of session `task` or clear it, and what the session has of it then. A turn that
  runs for it goes on to its own end, and none follows.
  """
  @spec change(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def change(s, %{agent: agent, task_id: id}, %{"action" => action, "expected_rev" => rev})
      when is_map(s) do
    if Harnesses.can?(agent, :goal) do
      case Live.change_goal(s, id, action, rev) do
        {:error, :inactive} -> resting(s, id, action, rev)
        # The turn had taken it for this session as its owner saw it, and its end moved that on.
        {:error, :turn_over} -> resting(s, id, action, :taken)
        answered -> answered
      end
    else
      {:error, :unsupported_operation}
    end
  end

  defp resting(s, id, action, rev) do
    with {:ok, task} <- Execution.standing(s, id),
         :ok <- as_shown(task, rev),
         do: AtRest.held(s, task, fn -> changed(s, task, action, rev) end)
  end

  # The look at who has the session open can have moved it since the owner was shown it.
  defp as_shown(_task, :taken), do: :ok
  defp as_shown(%{revision: rev}, rev), do: :ok
  defp as_shown(%{shown_as: rev}, rev), do: :ok
  defp as_shown(%{revision: now}, _rev), do: {:error, {:stale_revision, now}}

  defp changed(s, task, action, rev) do
    with {:ok, goal} <- at_rest(s, task, :now) do
      cond do
        takes?(goal, action) -> asked_for(s, task, action)
        # The turn that it was asked of can have ended before the program's answer was in.
        rev == :taken and done?(goal, action) -> {:ok, %{accepted: true, goal: goal}}
        true -> {:error, :goal_unavailable}
      end
    end
  end

  defp asked_for(s, task, action) do
    with {:ok, goal} <- at_rest(s, task, action), do: {:ok, %{accepted: true, goal: goal}}
  end

  defp done?(%{"state" => "paused"}, "pause"), do: true
  defp done?(nil, "clear"), do: true
  defp done?(_goal, _action), do: false

  defp at_rest(s, task, step, wait \\ [])
  defp at_rest(_s, %{native_id: nil}, :now, _wait), do: {:ok, nil}

  defp at_rest(s, %{agent: agent} = task, step, wait) do
    opts = s |> Options.vendor_opts() |> Keyword.merge(wait)

    with {:ok, program} <- Vendors.binary(agent, opts),
         {:error, reason} <- asked(Harnesses.fetch!(agent), task, program, step, opts) do
      # Reasons are Fermix's own words, never the program's. An older program has no goals, and
      # says so each time a session is opened.
      level = if step == :now, do: :info, else: :warning
      said = "#{Harnesses.label(agent)} did not answer for a session's goal"
      Logger.log(level, "#{said}: #{inspect(reason)}")
      {:error, :request_failed}
    end
  end

  defp asked(harness, task, program, :now, opts), do: harness.goal_now(task, program, opts)

  defp asked(harness, task, program, action, opts),
    do: harness.change_goal(task, program, action, opts)
end
