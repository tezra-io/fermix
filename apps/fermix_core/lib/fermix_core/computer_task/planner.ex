defmodule FermixCore.ComputerTask.Planner do
  @moduledoc """
  The planner model in the matcher's place (M119 section 05, "When the planner
  model is added"; decisions 5 and 16): the same instruction, offered choices
  and reviewed controls not shown now go in, and the same checked plan or
  stop comes out, so the validator, executor and result that follow do not
  change.

  ## Before any request

  `request/3` refuses intact, and sends nothing for, what the matcher would
  not read and more than 4 KiB of control data (`ComputerTask.PlannerRequest`),
  then a question, a condition ("if", "when"), a negation or a reference ("it",
  "the other one"), by the matcher's own rules
  (`Matcher.stop_before_planning/3`): the stop is the matcher's, and no model
  is asked to read any of them.

  ## The call

  `plan/5` makes exactly one call through the entry's own adapter
  (`PlannerModels.route/2`): no tools, no history, no retry and no other
  route. The request is sent once: Req's retry and redirects are off, and so
  is the shared client's stale-socket resend (`Net.HttpClient`,
  `stale_retry: false`). The answer is bound to the plan schema and capped at
  768 billed output tokens, and no reasoning setting is sent. The whole call,
  connect included, runs in a task under `FermixCore.TaskSupervisor` that the
  5-second deadline kills (`budget_ms/0`), and the task ends with its owner,
  so no request outlives the caller who asked for it.

  Each of these ends the task before input, as `{:stop, :planner_failed,
  detail, []}`: a malformed answer (`:malformed_answer`), a refusal
  (`:refused`), an unexpected tool call (`:tool_call`), no answer within the
  deadline (`:timeout`), an answer that spent the whole output budget
  (`:output_budget`, which may be cut short), a provider error
  (`:provider_error`) and an adapter that exited or raised before it answered
  (`:crashed`; of a raise only the exception's module is logged, never its
  message). A stop the model chose is `{:stop, :model_stop, :ambiguous |
  :unsupported, []}`.

  ## The checks

  A well-formed answer's goals are put in the matcher's order, a section's
  goal before the goals inside it (`Matcher.sections_first/2`), then meet
  `ComputerTask.Plan.validate/2`, the validator the matcher's plans meet, then
  `ComputerTask.Backing.check/4`: the owner's words must back each goal and
  name no control the plan leaves out, or the plan is refused whole
  (`{:stop, :unbacked_goal, detail, about}`). `check/4` is that step alone.

  ## What comes back, and what is kept

  `{result, attempt}`: the result has the shape of `ComputerTask.plan/3`'s,
  and `attempt` is what the call cost (the entry, the model asked and the
  model that answered, the latency, the usage the provider reported) with the
  vendor's own words for a refusal or a provider error, so the task can be
  refused with them; `nil` when nothing was sent. Those words
  (`attempt.words`) are vendor text, which can echo the owner's instruction
  and the window's controls: they go to the owner in the task's reply, and
  into no log line, no provider event and no exec row. They are part of that
  reply, which is stored and content-gated like any reply.

  The call's one telemetry event is the adapter's (`Providers.Telemetry.emit_call/3`),
  under `agent/0` and the delegation's `session_id` and `parent_session`,
  which the caller passes; a call the deadline killed or whose adapter exited
  never reached it, so the planner emits that call's event itself, as an
  error. Its content is withheld whatever `capture_content` says
  (`Providers.Telemetry.content_withheld/0`), and a failure is logged by its
  entry and code only: no instruction, label, id or plan reaches a trace or a
  log.
  """

  require Logger

  alias FermixCore.ComputerTask.Backing
  alias FermixCore.ComputerTask.Choice
  alias FermixCore.ComputerTask.Matcher
  alias FermixCore.ComputerTask.Operation
  alias FermixCore.ComputerTask.Plan
  alias FermixCore.ComputerTask.PlannerModels
  alias FermixCore.ComputerTask.PlannerRequest
  alias FermixCore.Providers.Adapter
  alias FermixCore.Providers.Anthropic.Messages
  alias FermixCore.Providers.Error, as: ProviderError
  alias FermixCore.Providers.OpenAI.ChatCompletions
  alias FermixCore.Providers.OpenAI.Responses
  alias FermixCore.Providers.Telemetry, as: ProviderTelemetry

  @agent "window_planner"
  @budget_ms 5_000
  # The request's own bounds: the budget for the read and for a pooled
  # connection, and nothing sent twice: Req's retry and redirects off, and the
  # shared client's stale-socket resend off.
  @req_options [
    receive_timeout: @budget_ms,
    pool_timeout: @budget_ms,
    retry: false,
    redirect: false,
    stale_retry: false
  ]
  @families %{
    Messages => :messages,
    Responses => :responses,
    ChatCompletions => :chat_completions
  }

  @max_output_tokens PlannerRequest.max_output_tokens()
  @failures [
    :malformed_answer,
    :refused,
    :tool_call,
    :timeout,
    :output_budget,
    :provider_error,
    :crashed
  ]
  @model_stops %{"ambiguous" => :ambiguous, "unsupported" => :unsupported}
  @details %{
    model_stop: Map.values(@model_stops),
    planner_failed: @failures,
    unbacked_goal: Backing.details()
  }

  @type stop_reason :: :model_stop | :planner_failed | :unbacked_goal | :too_much_control_data
  @type failure ::
          :malformed_answer
          | :refused
          | :tool_call
          | :timeout
          | :output_budget
          | :provider_error
          | :crashed
  @type stop ::
          FermixCore.ComputerTask.stop()
          | PlannerRequest.stop()
          | {:stop, :model_stop, :ambiguous | :unsupported, []}
          | {:stop, :planner_failed, failure(), []}
          | {:stop, :unbacked_goal, Backing.detail(), [Choice.subject()]}
  @type result :: {:ok, Plan.t()} | stop()
  @type attempt :: %{
          entry: PlannerModels.entry(),
          model: String.t(),
          answered_model: String.t() | nil,
          latency_ms: integer(),
          usage: Adapter.usage() | nil,
          words: String.t() | nil
        }

  @doc "The agent the planner call's telemetry names."
  @spec agent() :: String.t()
  def agent, do: @agent

  @doc "How long the one call may take, connect included, in milliseconds (decision 16)."
  @spec budget_ms() :: pos_integer()
  def budget_ms, do: @budget_ms

  @doc "The reasons the planner stops for beyond the matcher's and the validator's."
  @spec stop_reasons() :: [stop_reason()]
  def stop_reasons, do: [:too_much_control_data | Map.keys(@details)]

  @doc "The details each of those reasons may carry; `:too_much_control_data` carries `nil`."
  @spec details() :: %{stop_reason() => [atom()]}
  def details, do: @details

  @doc """
  The checked plan `instruction` asks for over `choices`, with `unseen` the
  reviewed controls not shown now (`ComputerTask.Choice.unoffered/2`), read by
  the entry `route` names, or a stop, with what the call cost (`nil` when
  nothing was sent). Opts: `:session_id` (required) and `:parent_session`,
  the delegation's, for the call's telemetry; the seams `:clock`, a
  zero-arity function answering monotonic milliseconds, and `:yield_fn`, the
  deadline's wait (`Task.yield/2`).
  """
  @spec plan(String.t(), [Choice.t(), ...], [Matcher.unseen()], PlannerModels.route(), keyword()) ::
          {result(), attempt() | nil}
  def plan(instruction, [_ | _] = choices, unseen, %{entry: _, adapter: adapter} = route, opts)
      when is_binary(instruction) and is_list(unseen) and is_atom(adapter) and is_list(opts) do
    correlation = correlation!(opts)

    case request(instruction, choices, unseen) do
      {:ok, messages} -> call(messages, {instruction, choices, unseen}, route, correlation, opts)
      stop -> {stop, nil}
    end
  end

  @doc """
  The messages the planner model would be sent, or the stop that ends the
  task before any request: what `PlannerRequest.build/2` refuses, then a
  question, a condition, a negation or a reference by the matcher's rules.
  """
  @spec request(String.t(), [Choice.t()], [Matcher.unseen()]) ::
          {:ok, [Adapter.message()]} | stop()
  def request(instruction, choices, unseen)
      when is_binary(instruction) and is_list(choices) and is_list(unseen) do
    with {:ok, messages} <- PlannerRequest.build(instruction, choices),
         nil <- Matcher.stop_before_planning(instruction, choices, unseen) do
      {:ok, messages}
    end
  end

  @doc """
  What the planner makes of a well-formed answer's goals (`Backing.goal/0`):
  the matcher's order, the validator, then the owner's words. Pure.
  """
  @spec check(String.t(), [Choice.t()], [Matcher.unseen()], [Backing.goal()]) :: result()
  def check(instruction, choices, unseen, goals)
      when is_binary(instruction) and is_list(choices) and is_list(unseen) and is_list(goals) do
    ordered = Matcher.sections_first(goals, choices)
    plan = %Plan{goals: Enum.map(ordered, &Map.take(&1, [:id, :state]))}

    with :ok <- Plan.validate(plan, choices),
         :ok <- Backing.check(instruction, choices, unseen, ordered) do
      {:ok, plan}
    else
      {:error, reason, detail, about} -> {:stop, reason, detail, about}
    end
  end

  defp correlation!(opts) do
    session = Keyword.get(opts, :session_id)
    parent = Keyword.get(opts, :parent_session)

    unless is_binary(session) and session != "" and (is_nil(parent) or is_binary(parent)) do
      raise ArgumentError,
            "a planner call needs its delegation's session_id (and parent_session, if any) " <>
              "as strings, got: #{inspect(session)}, #{inspect(parent)}"
    end

    [session_id: session, parent_session: parent]
  end

  defp call(messages, {instruction, choices, unseen}, route, correlation, opts) do
    clock = Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end)
    yield = Keyword.get(opts, :yield_fn, &Task.yield/2)
    adapter_opts = adapter_opts(route, correlation)

    started = clock.()
    reply = bounded(fn -> ask(route, messages, adapter_opts) end, yield)
    latency = clock.() - started
    trace_unanswered(reply, route, correlation, latency)

    result =
      case answer(reply) do
        {:goals, goals} -> check(instruction, choices, unseen, goals)
        stop -> stop
      end

    log_failure(result, route.entry)
    {result, attempt(route, reply, latency)}
  end

  # The route's own options, the request's schema and budget in the adapter's
  # names, the request's bounds over any the route carries, and the call's
  # telemetry correlation.
  defp adapter_opts(%{adapter: adapter, opts: opts}, correlation) do
    req_options = Keyword.merge(Keyword.get(opts, :req_options, []), @req_options)

    opts
    |> Keyword.merge(PlannerRequest.adapter_opts(adapter))
    |> Keyword.put(:req_options, req_options)
    |> Keyword.merge([agent: @agent] ++ correlation)
  end

  # --- the deadline ---------------------------------------------------------------

  # The whole call inside one deadline, as every bounded call here runs: a
  # task the deadline kills, under the shared task supervisor. The task also
  # ends with its owner (`owned_by/2`), so the request never outlives the one
  # who asked.
  defp bounded(fun, yield) do
    owner = self()
    task = Task.Supervisor.async_nolink(FermixCore.TaskSupervisor, fn -> owned_by(owner, fun) end)

    case yield.(task, @budget_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, reply} -> reply
      {:exit, _reason} -> :crashed
      nil -> :timeout
    end
  end

  # An adapter that raises answers nothing. Only the exception's module is
  # logged: its message, and the arguments a crash report would print, can
  # hold the owner's words or the vendor's.
  defp ask(route, messages, adapter_opts) do
    route.adapter.chat(messages, [], adapter_opts)
  rescue
    exception ->
      Logger.error(
        "Window planner #{route.entry}: the adapter raised #{inspect(exception.__struct__)}"
      )

      :crashed
  end

  # A watcher linked to the task exits when the owner does, which ends the
  # task; the task stops the watcher once it has its reply. The watcher waits
  # only as long as the task lives: either one's end ends the other.
  defp owned_by(owner, fun) do
    watcher = spawn_link(fn -> watch(owner) end)
    reply = fun.()
    Process.unlink(watcher)
    Process.exit(watcher, :kill)
    reply
  end

  defp watch(owner) do
    ref = Process.monitor(owner)

    receive do
      {:DOWN, ^ref, :process, _pid, _reason} -> exit(:owner_down)
    end
  end

  # A call the deadline killed, or whose adapter exited, never reached the
  # adapter's own event: this is that call's one event, so it is still traced.
  defp trace_unanswered(reply, route, correlation, latency) when reply in [:timeout, :crashed] do
    family = Map.fetch!(@families, route.adapter)

    metadata =
      %{
        provider: route.provider,
        adapter: family,
        model: route.model,
        status: :error,
        tokens: %{},
        agent: @agent
      }
      |> Map.merge(unanswered_error(reply, route.provider, family))

    ProviderTelemetry.emit_call(metadata, max(latency, 0), correlation)
  end

  defp trace_unanswered(_reply, _route, _correlation, _latency), do: :ok

  defp unanswered_error(:timeout, provider, family) do
    message = "no answer within #{@budget_ms} ms"

    ProviderError.telemetry_metadata(
      ProviderError.transport(provider, family, :timeout, message: message)
    )
  end

  defp unanswered_error(:crashed, _provider, _family),
    do: %{error_kind: :provider, error: "the adapter exited before it answered"}

  # --- the answer ---------------------------------------------------------------

  defp answer(:timeout), do: failed(:timeout)
  defp answer(:crashed), do: failed(:crashed)

  defp answer({:error, {:provider_transport_error, %{reason: :timeout}}}),
    do: failed(:timeout)

  defp answer({:error, _reason}), do: failed(:provider_error)
  defp answer({:ok, %{refusal: words}}) when is_binary(words), do: failed(:refused)
  defp answer({:ok, %{tool_calls: [_ | _]}}), do: failed(:tool_call)

  defp answer({:ok, %{usage: %{completion_tokens: used}}}) when used >= @max_output_tokens,
    do: failed(:output_budget)

  defp answer({:ok, %{content: content}}) when is_binary(content), do: parse(content)
  defp answer({:ok, %{content: [_ | _] = parts}}), do: parts |> text_parts() |> parse()
  defp answer(_unread), do: failed(:malformed_answer)

  # Content some providers send as a list of text parts: their text, joined.
  defp text_parts(parts) do
    texts = for %{"type" => "text", "text" => text} when is_binary(text) <- parts, do: text
    if length(texts) == length(parts), do: Enum.join(texts), else: nil
  end

  defp parse(content) when is_binary(content) do
    case Jason.decode(content) do
      {:ok, %{"goals" => goals, "stop" => stop} = answer}
      when map_size(answer) == 2 and is_list(goals) ->
        read_answer(goals, stop)

      _malformed ->
        failed(:malformed_answer)
    end
  end

  defp parse(nil), do: failed(:malformed_answer)

  defp read_answer([], stop) when is_map_key(@model_stops, stop),
    do: {:stop, :model_stop, Map.fetch!(@model_stops, stop), []}

  defp read_answer(goals, "none") do
    read = Enum.map(goals, &read_goal/1)
    if Enum.all?(read, &is_map/1), do: {:goals, read}, else: failed(:malformed_answer)
  end

  defp read_answer(_goals, _stop), do: failed(:malformed_answer)

  defp read_goal(
         %{"id" => id, "state" => state, "control_words" => control, "state_words" => said} = goal
       )
       when map_size(goal) == 4 and is_integer(id) and is_binary(state) and is_binary(control) and
              is_binary(said) do
    case Operation.decode_state(state) do
      {:ok, state} -> %{id: id, state: state, control_words: control, state_words: said}
      :error -> nil
    end
  end

  defp read_goal(_goal), do: nil

  defp failed(detail) when detail in @failures, do: {:stop, :planner_failed, detail, []}

  # --- what the call cost ---------------------------------------------------------

  defp attempt(route, reply, latency) do
    %{
      entry: route.entry,
      model: route.model,
      answered_model: answered_model(reply),
      latency_ms: latency,
      usage: usage(reply),
      words: words(reply)
    }
  end

  defp answered_model({:ok, %{model: model}}) when is_binary(model), do: model
  defp answered_model(_reply), do: nil

  defp usage({:ok, %{usage: usage}}), do: usage
  defp usage(_reply), do: nil

  defp words({:ok, %{refusal: words}}) when is_binary(words), do: words
  defp words({:error, reason}), do: ProviderError.telemetry_metadata(reason).error
  defp words(_reply), do: nil

  defp log_failure({:stop, :planner_failed, detail, []}, entry),
    do: Logger.warning("Window planner #{entry} stopped before input: #{detail}")

  defp log_failure(_result, _entry), do: :ok
end
