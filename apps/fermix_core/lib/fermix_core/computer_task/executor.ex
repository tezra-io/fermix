defmodule FermixCore.ComputerTask.Executor do
  @moduledoc """
  Runs one window-control request on its scope's own session (M119 section
  05, "How one request runs"; section 06, Stop and the fence): the effectful
  half around `ComputerTask`'s pure core. A model is called only behind the
  matcher (step 3), and at most once.

  1. **Admit.** Computer Use on, access not look only, the owner's own
     top-level turn (`source_trust` operator, not a delegated worker), nothing
     waiting for the owner's approval, this machine's screen, and the owner at
     it (`Temporal.Access.owner_at_screen/1`: an attended turn whose call has
     not handed its tasks over), asked again here although the scope's
     session was opened behind the same checks; then the scope's session: its
     named turn is this request's and not closed, it is not paused, its target
     is the generation the owner bound, and the turn has requests left.
     Missing authorization ends the request before anything is read. Then the
     reviewed policy for the window's app (`SurfacePolicy.for_target/1` on
     what the helper said it bound).
  2. **Offer.** One `Choice.listing_request/0` read and `Choice.offer/2`.
  3. **Plan.** `ComputerTask.Planning.read/4`: the matcher reads first
     (`ComputerTask.plan/3`), and the planner model chosen in the config's
     `window_planner` is asked once only for what the matcher refused for a
     reason a model may take, and only for a command a plan could come of,
     after an admission check just before the call (decision 14 A); a
     command the matcher reads, and every task with None, asks no model. Then
     `Plan.validate/2` again here: a plan is not proof that it was checked.
     The result names the planner (`:matcher` or the entry ID; `nil` when
     the request ended before anything read it) and the call's latency, if
     one was made.
  4. **Resolve and act, goal by goal.** A fresh `elements` find of the goal's
     control, one exact role, label and path on a complete reply; a goal
     already met is skipped; otherwise the one verb (`Operation.verb/2`) on
     that reply's `observation_id` and `element_ref`, with the child it opens
     for waited on (`until`) when it opens a section the plan goes into.
  5. **Verify.** Each change needs its positive read-back (`element_after`
     in the requested state) and a surface report that shows nothing opened.
     A final fresh, complete view must show every goal still held.

  It stops, and never retries, on the first fault: a partial or unknown
  dispatch, a surface that opened, an incomplete view, a lost target, a
  read-back that disagrees, a Stop, the deadline or the budget. Every request
  goes through `ComputerUse.Primitive` on the scope's session, which admits
  only the named turn, counts the task's budgets, waits for the person, and
  checks the fence again on its dispatch path. A Stop is the session's: it
  sends the helper's barrier and holds the turn (`OperatorStop`), and the
  request under way is answered as stopped.

  **By its controls alone.** The scope's session binds its window semantic
  (compux protocol 13): every request here is an `elements` read or a verb
  on a control, names the binding's `target_id` (the session stamps it), and
  captures nothing. A window whose controls stop answering (the helper's
  `ax_binding_unavailable`: the Accessibility grant withdrawn, or the app not
  responding) ends the task `:controls_unreachable` and leaves control on:
  the same window works again once they answer.

  **One deadline.** 12 seconds from admission, or the parent's deadline when
  that comes first (`:deadline_ms` in the scope's handle, on the same clock).
  It is passed down with every request, with its clock
  (`ComputerUse.TaskDeadline`), and read again where the time is spent: no
  request is started, and none sent after the wait for the person, with less
  than `TaskDeadline.least_ms/0` left, which is above the helper's reply
  margin; what is left then is the request's budget, and the courtesy wait is
  held to it too. A budget that runs out at the helper is the task's limit,
  not a wedged helper (`:cu_task_budget`): the session asks for the barrier,
  closes the turn and keeps the scope, and the task ends `:timeout`, its
  write uncertain. Inside a task every wait for the helper is such a lapse:
  the budget is 12 seconds at most (`deadline_ms/0`) and the driver's own
  wait 30 (`Timeouts.cu_sidecar_action/0`). A helper that hangs therefore
  ends a scope through its unconfirmed barrier
  (`{:shutdown, :control_unconfirmed}`), never through the capture breaker.

  **One plan per revision.** A request that reached the scope's session
  closes its turn when it ends (`Session.close_turn/2`), whatever its
  outcome and a crash included, so nothing more is admitted under that turn.
  A session that ends under the request, whatever its exit, ends the task:
  a Stop, its owner's end or the scope's as `:stopped`, any other exit as
  `:helper_failed`.

  The scope's handle rides the context as `:computer_task_scope`: `%{scope:,
  generation:}` and an optional `:deadline_ms`. The result is the outcome,
  the plan and choices it renders with (`Outcome.render/3`), counts for the
  trace (requests read and written, refused, goals verified, Stops met, and
  the time spent reading and writing, on the injected clock), the scope
  session's `cua_…` lifecycle id, when the request reached it, and, for a
  task that ended `:helper_failed` on a helper's refusal, its code
  (`helper_code`, one `Compux.Protocol.refusals/0` names): a fixed word,
  never the refusal's detail, which can name the window.
  """

  require Logger

  alias Compux.Protocol
  alias FermixCore.Computers.Remote
  alias FermixCore.ComputerTask.Choice
  alias FermixCore.ComputerTask.Operation
  alias FermixCore.ComputerTask.Outcome
  alias FermixCore.ComputerTask.Plan
  alias FermixCore.ComputerTask.Planning
  alias FermixCore.ComputerTask.SurfacePolicy
  alias FermixCore.ComputerUse.Config
  alias FermixCore.ComputerUse.Primitive
  alias FermixCore.ComputerUse.Scope
  alias FermixCore.ComputerUse.Session
  alias FermixCore.ComputerUse.SessionManager
  alias FermixCore.ComputerUse.TaskDeadline
  alias FermixCore.Temporal.Access

  @deadline_ms 12_000
  @until_ms 2_000

  # The session's refusals of a seat or a permission (`Session`'s admission and
  # classification), and the detail each is not allowed under. Look only is
  # the admission's own detail: the same fact, found by the session.
  @not_allowed_by %{
    input_busy: :input_busy,
    input_unavailable: :input_unavailable,
    input_control_denied: :input_control_denied,
    strict_mode: :look_only
  }

  @type handle :: %{
          required(:scope) => term(),
          required(:generation) => pos_integer(),
          optional(:deadline_ms) => integer()
        }

  @type stats :: %{
          reads: non_neg_integer(),
          writes: non_neg_integer(),
          refusals: non_neg_integer(),
          verifications: non_neg_integer(),
          stops: non_neg_integer(),
          read_ms: non_neg_integer(),
          write_ms: non_neg_integer()
        }

  @type result :: %{
          outcome: Outcome.t(),
          plan: Plan.t() | nil,
          choices: [Choice.t()],
          stats: stats(),
          cu_session: String.t() | nil,
          planner: Planning.planner() | nil,
          planner_ms: integer() | nil,
          helper_code: String.t() | nil
        }

  @doc "The admission deadline, in milliseconds, when the parent's is later."
  @spec deadline_ms() :: pos_integer()
  def deadline_ms, do: @deadline_ms

  @doc """
  Run `instruction` on the scope the context's `:computer_task_scope` names.
  `opts`: `:config` (`Config.current/0` when absent), `:now_ms`, a
  monotonic clock in milliseconds (a test's own), and `:planner`, the
  planner's seams for a test (`Planning.read/4`'s `:offered`, `:route`,
  `:clock` and `:yield_fn`).
  """
  @spec run(String.t(), map(), keyword()) :: result()
  def run(instruction, context, opts \\ [])
      when is_binary(instruction) and is_map(context) and is_list(opts) do
    task = new(context, opts)

    case session_for(task) do
      {:ok, task, status} -> on_session(task, status, instruction)
      {:halt, task, outcome} -> result(task, outcome)
    end
  end

  # Once the session is known its turn is closed on every way out, a crash
  # included, so nothing more is admitted under it; the session is watched
  # until then, so a call it ended before is told apart from a Stop.
  defp on_session(task, status, instruction) do
    with {:ok, task} <- admit(task, status),
         {:ok, task} <- offer(task),
         {:ok, task} <- plan(task, instruction),
         {:ok, task} <- carry_out(task),
         {:ok, task} <- verify(task) do
      result(task, verified(task))
    else
      {:halt, task, outcome} -> result(task, outcome)
    end
  after
    close_turn(task)
    Process.demonitor(task.watch, [:flush])
  end

  defp new(context, opts) do
    now = Keyword.get(opts, :now_ms, &monotonic_ms/0)
    true = is_function(now, 0)
    handle = Map.get(context, :computer_task_scope)

    %{
      context: context,
      config: Keyword.get_lazy(opts, :config, &Config.current/0),
      planner_seams: Keyword.get(opts, :planner, []),
      planner: nil,
      planner_ms: nil,
      helper_code: nil,
      now: now,
      deadline: deadline(now.(), handle),
      handle: handle,
      session: nil,
      watch: nil,
      cu_session: nil,
      policy: nil,
      plan: nil,
      choices: [],
      goals: [],
      any_input: false,
      last_dispatch: :not_sent,
      goal_dispatch: :not_sent,
      stats: %{
        reads: 0,
        writes: 0,
        refusals: 0,
        verifications: 0,
        stops: 0,
        read_ms: 0,
        write_ms: 0
      }
    }
  end

  defp monotonic_ms, do: System.monotonic_time(:millisecond)

  defp deadline(now, %{deadline_ms: parent}) when is_integer(parent),
    do: min(now + @deadline_ms, parent)

  defp deadline(now, _handle), do: now + @deadline_ms

  defp result(task, outcome) do
    %{
      outcome: outcome,
      plan: task.plan,
      choices: task.choices,
      stats: task.stats,
      cu_session: task.cu_session,
      planner: task.planner,
      planner_ms: task.planner_ms,
      helper_code: task.helper_code
    }
  end

  # The request is over, so its turn admits nothing more. A session that has
  # ended admits nothing either, so its exit needs no answer; a session that
  # did not answer in time is logged, its turn left to the next one named. A
  # request that names no turn has none to close.
  defp close_turn(%{session: session, context: %{session_id: turn}})
       when is_pid(session) and is_binary(turn) and turn != "" do
    case session_call(fn -> Session.close_turn(session, turn) end) do
      :ok -> :ok
      {:exited, :timeout} -> Logger.warning("computer_task: the turn was not closed in time")
      {:exited, _ended} -> :ok
    end
  end

  defp close_turn(_task), do: :ok

  # --- admit ------------------------------------------------------------------

  # Who asks, and the scope's session: nothing is read before both.
  defp session_for(task) do
    with :ok <- allowed(task),
         {:ok, session, status} <- scope_session(task.handle) do
      {:ok, watched(task, session), status}
    else
      {:refuse, detail} -> {:halt, task, Outcome.refused(:not_allowed, detail)}
      {:halt, reason} -> {:halt, task, halted(task, reason)}
    end
  end

  defp watched(task, session) do
    %{
      task
      | session: session,
        watch: Process.monitor(session),
        cu_session: SessionManager.session_id(session)
    }
  end

  defp admit(task, status) do
    case admitted(status, task) do
      :ok -> surface(task, status.target)
      {:halt, reason, task} -> {:halt, task, halted(task, reason)}
    end
  end

  # What this request may not do here, decided before anything is read: who
  # asks, and whether the owner is at the screen for it, are read for this
  # request, never taken from the turn that opened the scope.
  defp allowed(%{config: %Config{} = config, context: context}) do
    cond do
      not config.enabled? -> {:refuse, :computer_use_off}
      config.access == :strict -> {:refuse, :look_only}
      Map.get(context, :source_trust) != :operator -> {:refuse, :not_owner}
      Access.worker?(context) -> {:refuse, :worker}
      Map.get(context, :access_waiting) == true -> {:refuse, :approval_pending}
      Remote.computer(context) != nil -> {:refuse, :other_computer}
      true -> owner_at_screen(context)
    end
  end

  defp owner_at_screen(context) do
    case Access.owner_at_screen(context) do
      :ok -> :ok
      {:error, why} when why in [:unattended, :handed_over] -> {:refuse, why}
    end
  end

  defp scope_session(%{scope: scope, generation: generation}) when is_integer(generation) do
    case SessionManager.scope_session(scope) do
      {:ok, session} -> status_of(session)
      :error -> {:halt, :stopped}
    end
  end

  defp scope_session(_no_handle), do: {:halt, :stopped}

  # A session found here that answers `:noproc` ended between the lookup and
  # this first call, and its own exit reason cannot be told: nothing watched
  # it yet, and a monitor set on an ended process reports only `:noproc`
  # (watching right after the lookup would narrow that window, not close
  # it). It may be a Stop or the scope's end whose teardown ran in between,
  # or a session killed before it could leave the registry, so it stays a
  # Stop, as it was.
  defp status_of(session) do
    case session_call(fn -> Session.scope_status(session) end) do
      {:ok, status} -> {:ok, session, status}
      {:exited, why} -> {:halt, ended_by(why)}
    end
  end

  defp admitted(status, %{context: context, handle: %{generation: generation}} = task) do
    cond do
      status.closed or status.turn != Map.get(context, :session_id) ->
        {:halt, :stopped, task}

      status.paused ->
        {:halt, :stopped, task}

      not match?(%{kind: :window, generation: ^generation}, status.target) ->
        {:halt, :target_lost, task}

      status.requests >= Scope.max_requests() ->
        {:halt, :budget_exhausted, task}

      true ->
        :ok
    end
  end

  defp surface(task, %{selected: selected}) do
    case SurfacePolicy.for_target(selected) do
      {:ok, policy} -> {:ok, %{task | policy: policy}}
      :none -> {:halt, task, Outcome.refused(:no_surface, nil)}
    end
  end

  # --- offer and plan -----------------------------------------------------------

  defp offer(task) do
    with {:ok, task, listing} <- request(task, Choice.listing_request(), :read, nil) do
      case Choice.offer(task.policy, listing) do
        {:ok, choices} -> {:ok, %{task | choices: choices}}
        {:error, reason} -> {:halt, task, Outcome.refused(reason, nil)}
      end
    end
  end

  defp plan(task, instruction) do
    read = Planning.read(instruction, task.choices, task.policy, planning_opts(task))
    task = %{task | planner: read.planner, planner_ms: latency(read.attempt)}

    with {:ok, plan} <- read.result,
         :ok <- Plan.validate(plan, task.choices) do
      {:ok, %{task | plan: plan}}
    else
      :no_time ->
        stop_at(task, :timeout, nil)

      {:stop, reason, detail, about} ->
        {:halt, task,
         Outcome.refused(reason, detail, about, words: read.words, provider: read.provider)}

      {:error, reason, detail, about} ->
        {:halt, task, Outcome.refused(reason, detail, about)}
    end
  end

  # The task's own choice and time, and the delegation the call is traced
  # under; the seams are a test's.
  defp planning_opts(task) do
    [
      chosen: task.config.window_planner,
      remaining_ms: remaining(task),
      session_id: Map.get(task.context, :session_id),
      parent_session: Map.get(task.context, :parent_session)
    ] ++ Keyword.take(task.planner_seams, [:offered, :route, :clock, :yield_fn])
  end

  defp latency(nil), do: nil
  defp latency(%{latency_ms: ms}), do: ms

  # --- resolve and act, goal by goal ---------------------------------------------

  # At most `Plan.max_goals/0` goals, each tried once, in plan order.
  defp carry_out(task) do
    task.plan.goals
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, task}, fn {goal, index}, {:ok, task} ->
      case carry_out_goal(%{task | goal_dispatch: :not_sent}, goal, index) do
        {:ok, task} -> {:cont, {:ok, task}}
        {:halt, _task, _outcome} = halt -> {:halt, halt}
      end
    end)
  end

  defp carry_out_goal(task, goal, index) do
    choice = chosen(task, goal)

    with {:ok, task, reply} <- request(task, find_request(choice), :read, index) do
      case resolve(reply, task.policy, choice, goal.state) do
        :already ->
          {:ok, done(task, :already)}

        {:act, element} ->
          act(task, choice, goal, index, {element, reply["observation_id"]})

        {:fault, reason, extra} ->
          {:halt, task, halted(task, reason, [unresolved: index] ++ extra)}
      end
    end
  end

  defp chosen(task, goal), do: Map.fetch!(Choice.by_id(task.choices), goal.id)

  defp find_request(choice) do
    query = %{"role" => choice.role, "name" => choice.label}
    Map.put(Choice.listing_request(), "query", query)
  end

  # One exact role, label and path on a complete reply, then everything that
  # refuses a control before input, then a goal already met.
  defp resolve(%{"truncated" => _cut}, _policy, _choice, _state),
    do: {:fault, :incomplete_view, []}

  defp resolve(reply, policy, choice, state) do
    case Enum.filter(elements(reply), &Choice.describes?(policy, choice, &1)) do
      [] -> {:fault, :not_found, []}
      [element] -> usable(element, choice, state)
      several -> {:fault, :ambiguous, detail: :same_name, matches: length(several)}
    end
  end

  defp usable(element, choice, state) do
    {verb, _args} = Operation.verb(choice.operation, state)
    observed = Operation.observed(choice.operation, element)

    cond do
      element["secure"] == true -> {:fault, :secure_field, []}
      element["enabled"] != true -> {:fault, :disabled, []}
      observed == :unknown -> {:fault, :state_unknown, []}
      not reachable?(element, verb) -> {:fault, :unsupported_verb, []}
      observed == state -> :already
      true -> {:act, element}
    end
  end

  defp reachable?(element, verb),
    do:
      is_binary(element["element_ref"]) and is_list(element["verbs"]) and verb in element["verbs"]

  defp elements(%{"elements" => elements}) when is_list(elements), do: elements
  defp elements(_reply), do: []

  defp act(task, choice, goal, index, {element, observation}) do
    {verb, args} = Operation.verb(choice.operation, goal.state)

    params =
      %{
        "action" => verb,
        "observation_id" => observation,
        "element_ref" => element["element_ref"]
      }
      |> Map.merge(args)
      |> put_until(opened_child(task, choice, goal, index), remaining(task))

    with {:ok, task, reply} <- request(task, params, :write, index) do
      confirmed(task, reply, choice, goal, index)
    end
  end

  # The transition an expand is known to make: the next goal's control inside
  # the section it opens appears. Waited on in the same request.
  defp opened_child(task, choice, %{state: :expanded}, index) do
    task.plan.goals
    |> Enum.drop(index)
    |> Enum.map(&chosen(task, &1))
    |> Enum.find(&(&1.parent == choice.id))
  end

  defp opened_child(_task, _choice, _goal, _index), do: nil

  defp put_until(params, nil, _remaining), do: params

  defp put_until(params, child, remaining) do
    wait = max(1, min(@until_ms, div(remaining, 2)))

    until = %{
      "kind" => "appears",
      "role" => child.role,
      "name" => child.label,
      "timeout_ms" => wait
    }

    Map.put(params, "until", until)
  end

  # --- verify one change ---------------------------------------------------------

  defp confirmed(task, reply, choice, goal, index) do
    receipt = Map.get(reply, "receipt", %{})

    case dispatch(receipt["dispatch"]) do
      :not_sent -> not_sent(task, receipt, index)
      :sent -> sent(input(task, :write, :sent), reply, choice, goal.state, index)
      :partial -> stop_at(input(task, :write, :partial), :partial_dispatch, index)
      :unknown -> stop_at(input(task, :write, :unknown), :not_verified, index)
    end
  end

  # The verb read the state first and it already held: nothing was sent.
  defp not_sent(task, %{"already" => true}, _index), do: {:ok, done(task, :already)}
  defp not_sent(task, _receipt, index), do: stop_at(task, :not_verified, index)

  # A change counts only with its read-back in the requested state, and a
  # surface report that was taken, complete, and shows nothing opened.
  defp sent(task, reply, choice, state, index) do
    receipt = reply["receipt"]
    held? = read_back?(reply, receipt, choice, state)
    task = if held?, do: done(task, :changed), else: task
    surfaces = receipt["surfaces"]
    at = if held?, do: nil, else: index

    cond do
      is_list(surfaces) and surfaces != [] ->
        stop_at(task, :dialog_opened, at)

      not is_list(surfaces) or receipt["surfaces_truncated"] ->
        stop_at(task, :incomplete_view, at)

      not held? ->
        stop_at(task, :not_verified, index)

      true ->
        {:ok, task}
    end
  end

  defp read_back?(reply, receipt, choice, state) do
    receipt["effect"] in ["changed", "verified"] and
      Operation.observed(choice.operation, Map.get(reply, "element_after") || %{}) == state
  end

  defp dispatch("not_sent"), do: :not_sent
  defp dispatch("sent"), do: :sent
  defp dispatch("partial"), do: :partial
  defp dispatch(_unknown), do: :unknown

  defp done(task, result) do
    goal = %{index: length(task.goals) + 1, result: result}
    %{task | goals: task.goals ++ [goal], stats: bump(task.stats, :verifications)}
  end

  defp stop_at(task, reason, at), do: {:halt, task, halted(task, reason, unresolved: at)}

  # --- verify the whole ----------------------------------------------------------

  defp verify(task) do
    with {:ok, task, listing} <- request(task, Choice.listing_request(), :read, nil) do
      case unheld(task, listing) do
        nil -> {:ok, task}
        :incomplete_view -> stop_at(task, :incomplete_view, nil)
        {:not_held, index} -> stop_at(task, :not_held, index)
      end
    end
  end

  defp unheld(task, listing) do
    if complete?(listing) do
      task.plan.goals
      |> Enum.with_index(1)
      |> Enum.find_value(&held(&1, task, elements(listing)))
    else
      :incomplete_view
    end
  end

  # A plain walk of the window that says it was not cut (`Choice.offer/2`'s rule).
  defp complete?(listing) do
    listing["scope"] == "window" and
      not Enum.any?(~w(truncated skeleton root), &Map.has_key?(listing, &1))
  end

  defp held({goal, index}, task, elements) do
    choice = chosen(task, goal)

    case Enum.filter(elements, &Choice.describes?(task.policy, choice, &1)) do
      [element] ->
        if Operation.observed(choice.operation, element) == goal.state,
          do: nil,
          else: {:not_held, index}

      _none_or_several ->
        :incomplete_view
    end
  end

  defp verified(task) do
    Outcome.new!(
      status: :verified,
      goals: task.goals,
      last_dispatch: task.last_dispatch,
      any_input: task.any_input
    )
  end

  # --- one request -----------------------------------------------------------------

  defp remaining(task), do: task.deadline - task.now.()

  # `at` is the goal the request works on (`nil` before the plan and for the
  # final view): what a fault names as unresolved.
  defp request(task, params, kind, at) do
    if remaining(task) < TaskDeadline.least_ms(),
      do: stop_at(task, :timeout, at),
      else: send_request(task, params, kind, at)
  end

  defp send_request(task, params, kind, at) do
    started = task.now.()
    deadline = {task.deadline, task.now}

    answer =
      session_call(fn ->
        Primitive.run(task.session, params, task.context, deadline: deadline)
      end)

    task = timed(task, kind, task.now.() - started)
    answered(task, answer, kind, at)
  end

  defp answered(task, {:executed, _request, {:ok, %{reply: reply}}}, kind, _at),
    do: {:ok, counted(task, kind), reply}

  defp answered(task, {:executed, _request, {:error, reason}}, kind, at),
    do: task |> counted(kind) |> refusal(reason) |> fault(reason, kind, at)

  # Classification refused it, so it never reached the helper: nothing was
  # sent, whatever the reason.
  defp answered(task, {:refused, reason}, _kind, at) do
    {cause, _dispatch} = cause(reason)
    task |> refusal({:refused, reason}) |> stop(cause) |> halt_at(cause, :not_sent, at, reason)
  end

  defp answered(task, {:exited, why}, kind, at),
    do: fault(task, {:exited, ended(task, why)}, kind, at)

  # A session that ended before the call reached it answers `:noproc`; why
  # it ended is its own exit reason, which the monitor set when it was found
  # has delivered by then (signals from one process arrive in order).
  defp ended(%{watch: ref}, :noproc) when is_reference(ref) do
    receive do
      {:DOWN, ^ref, :process, _session, why} -> {:before, why}
    after
      0 -> {:before, :noproc}
    end
  end

  defp ended(_task, why), do: why

  defp fault(task, failure, kind, at) do
    {cause, dispatch} = cause(failure)
    task |> stop(cause) |> input(kind, dispatch) |> halt_at(cause, dispatch, at, failure)
  end

  defp halt_at(task, cause, dispatch, at, failure) do
    reason = fitted(cause, dispatch, at)
    task = %{task | helper_code: helper_code(reason, failure)}
    {:halt, task, halted(task, reason, unresolved: at, detail: detail(reason, failure))}
  end

  # The helper's code behind a task that ended `:helper_failed`, for the trace
  # to count by: a word protocol 13 names, never its detail.
  defp helper_code(:helper_failed, {:action_failed, %{code: code}}) when is_binary(code) do
    if code in Protocol.refusals(), do: code
  end

  defp helper_code(_reason, _failure), do: nil

  # What a failed request means for the task, and whether its input may have
  # gone out. A refusal before the helper sent nothing; a request under way
  # when it was stopped, or that timed out, may have. Only a revocation is a
  # stop: the turn replaced or closed, a pause, Stop, the scope's end and its
  # owner's. A seat or a permission the session lacks is not allowed.
  defp cause({:refused, :task_budget}), do: {:budget_exhausted, :not_sent}
  defp cause({:refused, :task_deadline}), do: {:timeout, :not_sent}
  defp cause({:refused, why}) when why in [:stale_turn, :paused], do: {:stopped, :not_sent}
  defp cause({:refused, why}) when is_map_key(@not_allowed_by, why), do: {:not_allowed, :not_sent}

  defp cause({:refused, why}) do
    Logger.warning(
      "computer_task: a request was refused with no code of its own: #{kind_of(why)}"
    )

    {:helper_failed, :not_sent}
  end

  defp cause(:user_active), do: {:stopped, :not_sent}
  defp cause({:operator_stopped, _ack}), do: {:stopped, :unknown}
  defp cause(:scope_ended), do: {:stopped, :unknown}
  defp cause({:exited, {:before, why}}), do: {ended_by(why), :not_sent}
  defp cause({:exited, why}), do: {ended_by(why), :unknown}
  defp cause({:helper_fault, _reason}), do: {:helper_failed, :unknown}
  defp cause({:timeout, _name, _ms}), do: {:timeout, :unknown}
  defp cause({:not_dispatched, {:timeout, :cu_task_budget, _ms}}), do: {:timeout, :not_sent}
  defp cause({:not_dispatched, _reason}), do: {:helper_failed, :not_sent}
  defp cause(:busy), do: {:helper_failed, :not_sent}

  defp cause({:action_failed, %{code: code, dispatch: dispatch}}),
    do: {refused_by_helper(code), dispatch}

  defp cause(reason) do
    Logger.warning("computer_task: a request failed with no code of its own: #{kind_of(reason)}")
    {:helper_failed, :unknown}
  end

  defp detail(:not_allowed, {:refused, why}), do: Map.fetch!(@not_allowed_by, why)
  defp detail(_reason, _failure), do: nil

  defp refused_by_helper("element_disabled"), do: :disabled
  defp refused_by_helper("ax_action_unsupported"), do: :unsupported_verb
  defp refused_by_helper("state_unreadable"), do: :state_unknown
  defp refused_by_helper("stale_element"), do: :not_found
  defp refused_by_helper(code) when code in ["paused", "cancelled"], do: :stopped
  defp refused_by_helper("ax_timed_out"), do: :not_verified
  defp refused_by_helper("target_" <> _kind), do: :target_lost
  defp refused_by_helper("ax_binding_unavailable"), do: :controls_unreachable
  defp refused_by_helper(_code), do: :helper_failed

  # Once input may have gone out, a code that refuses a control before input
  # no longer says what happened to it: the change is unconfirmed. A goal's
  # fault needs a goal, so one found outside a goal is the helper's.
  defp fitted(_cause, :partial, at) when is_integer(at), do: :partial_dispatch

  defp fitted(cause, dispatch, at) do
    cond do
      dispatch in [:sent, :unknown] and Outcome.status_of(cause) in [:blocked, :needs_owner] ->
        :not_verified

      is_nil(at) and cause in Outcome.goal_reasons() ->
        :helper_failed

      true ->
        cause
    end
  end

  # Only the shape of a reason no code names reaches the log, never its content.
  defp kind_of(reason) when is_atom(reason), do: inspect(reason)

  defp kind_of(reason) when is_tuple(reason) and is_atom(elem(reason, 0)),
    do: inspect(elem(reason, 0))

  defp kind_of(_reason), do: "an unnamed reason"

  defp refusal(task, {:refused, _why}), do: %{task | stats: bump(task.stats, :refusals)}
  defp refusal(task, {:action_failed, _}), do: %{task | stats: bump(task.stats, :refusals)}
  defp refusal(task, _reason), do: task

  defp stop(task, :stopped), do: %{task | stats: bump(task.stats, :stops)}
  defp stop(task, _cause), do: task

  defp input(task, :write, dispatch) when dispatch in [:sent, :partial, :unknown],
    do: %{task | any_input: true, last_dispatch: dispatch, goal_dispatch: dispatch}

  defp input(task, _kind, _dispatch), do: task

  defp counted(task, :read), do: %{task | stats: bump(task.stats, :reads)}
  defp counted(task, :write), do: %{task | stats: bump(task.stats, :writes)}

  defp timed(task, :read, ms), do: %{task | stats: bump(task.stats, :read_ms, max(ms, 0))}
  defp timed(task, :write, ms), do: %{task | stats: bump(task.stats, :write_ms, max(ms, 0))}

  defp bump(stats, key, by \\ 1), do: Map.update!(stats, key, &(&1 + by))

  # A session that ended under a call, whatever the exit, or did not answer
  # it in time.
  defp session_call(fun) do
    fun.()
  catch
    :exit, {reason, {GenServer, :call, _args}} -> {:exited, reason}
  end

  # Why a session ended, as the task reports it. Its owner's Stop and its
  # owner's end stop it `:normal`, the badge's Stop `{:shutdown,
  # :operator_stopped}`, the scope's end `:shutdown`, and one already gone
  # before it was watched says no more: each is a revocation. Every other
  # reason is its helper's fault, a reset included.
  defp ended_by(why) when why in [:normal, :shutdown, :noproc], do: :stopped
  defp ended_by({:shutdown, :operator_stopped}), do: :stopped
  defp ended_by(_fault), do: :helper_failed

  # --- the outcome ------------------------------------------------------------------

  # The goal a fault names is the one in progress (the one after the last
  # done) or none; while it is in progress its own dispatch is the one that
  # matters, otherwise the request's last.
  defp halted(task, reason, extra \\ []) do
    unresolved = Keyword.get(extra, :unresolved)
    in_progress? = unresolved == length(task.goals) + 1

    Outcome.new!(
      status: status(task, reason),
      reason: reason,
      detail: Keyword.get(extra, :detail),
      matches: Keyword.get(extra, :matches),
      goals: task.goals,
      unresolved: unresolved,
      last_dispatch: if(in_progress?, do: task.goal_dispatch, else: task.last_dispatch),
      any_input: task.any_input
    )
  end

  defp status(%{goals: []}, reason), do: Outcome.status_of(reason)
  defp status(_task, _reason), do: :partial
end
