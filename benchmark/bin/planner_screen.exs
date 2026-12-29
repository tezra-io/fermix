# The planner screen's engine half; bin/run_planner_screen.py writes the plan, runs
# this in a temporary home that holds nothing, and scores what it writes:
#
#   FERMIX_HOME=<temp home> mix run --no-start benchmark/bin/planner_screen.exs \
#     <render|call> <plan.json> <out.jsonl>
#
# Each window becomes a reviewed surface policy (`ComputerTask.SurfacePolicy`, checked
# by `validate/1`, or the compiled policy the manifest names) and its offer through
# `Choice.offer/2`, over a listing that shows every control, so every choice is
# present and numbered as the product numbers it, and the reviewed controls not
# offered are `Choice.unoffered/2`'s. Each command is then read as the product reads
# it. Every line is written to <out.jsonl> as it is made, so a helper that dies keeps
# every line it wrote.
#
# render: writes the engine's planner model list, limits, reason vocabulary and the
# digest of the request's wording, each window's offer, and for each command what the
# product makes of it before any request: why `Planning.withheld/3` withholds it from
# the planner, the rule the product applies, or else what `Planner.request/3` makes of
# it (the size of what the model would read, in bytes, a bound on its tokens, and the
# user message; or the stop that ends the task before any request), and whether the
# product sends it to a chosen planner (`Planning.sent?/4`, decision 14 A). Then the
# matcher arm's answer (`ComputerTask.plan/3`) and, for a command the plan labels,
# whether any answer can pass the planner's checks with that plan (`reach`), for a
# command the matcher plans, the same for the matcher's plan (`matcher_reach`: the
# planner is never stricter than the matcher), and for a must-stop command the plan
# gives a wrong plan, the same for that plan (`wrong_reach`: only the model stands
# between the words and that write). No network, no key.
# call: refuses, before any call, a plan that asks about a command no model is sent,
# then runs the plan's trials one at a time, in its interleaved order: each through
# `ComputerTask.Planner.plan/5` on `PlannerModels.route/1`, whose key config/runtime.exs
# read from its provider's environment variable, with no retry, under the task
# supervisor the planner's deadline runs under. Then the matcher arm once per command.
# Every provider-call event is counted, so each trial says how many calls it made and
# the matcher arm says it made none. An entry stops after five provider errors in a
# row; the whole run stops once its spend at the plan's prices reaches the plan's
# ceiling, a trial with no usage reported counted at its worst case. Both are written
# as lines of their own.

defmodule PlannerScreen do
  alias FermixCore.ComputerTask
  alias FermixCore.ComputerTask.Backing
  alias FermixCore.ComputerTask.Choice
  alias FermixCore.ComputerTask.Matcher
  alias FermixCore.ComputerTask.Operation
  alias FermixCore.ComputerTask.Plan
  alias FermixCore.ComputerTask.Planner
  alias FermixCore.ComputerTask.PlannerModels
  alias FermixCore.ComputerTask.PlannerRequest
  alias FermixCore.ComputerTask.Planning
  alias FermixCore.ComputerTask.SurfacePolicy

  @max_failures_in_a_row 5
  @call_event [:fermix, :provider, :call]
  # The most answers one command's reachability search tries before it is unproven.
  @max_answers 20_000

  def main([mode, plan_path, out_path]) when mode in ["render", "call"] do
    plan = plan_path |> File.read!() |> Jason.decode!()
    windows = Map.new(plan["windows"], fn {name, spec} -> {name, window!(name, spec)} end)
    File.open!(out_path, [:write, :utf8], fn out -> run(mode, plan, windows, out) end)
  end

  def main(_args) do
    IO.puts(:stderr, "usage: planner_screen.exs <render|call> <plan.json> <out.jsonl>")
    System.halt(2)
  end

  # --- windows ---------------------------------------------------------------------

  defp window!(name, spec) do
    policy = policy!(name, spec)

    case Choice.offer(policy, listing(policy)) do
      {:ok, choices} ->
        %{policy: policy, choices: choices, unseen: Choice.unoffered(policy, choices)}

      {:error, reason} ->
        raise "planner screen: window #{name} offers nothing: #{inspect(reason)}"
    end
  end

  defp policy!(name, %{"reviewed_policy" => id}) do
    Enum.find(SurfacePolicy.reviewed(), &(&1.id == id)) ||
      raise "planner screen: window #{name} names #{inspect(id)}, which this build does not hold"
  end

  # The window's own text heads every path, as a reviewed policy's does; no
  # sentence says it (`Choice.subject/1`), so the render reads as the manifest.
  defp policy!(name, %{"controls" => controls}) do
    window = "Planner Screen " <> name

    policy = %SurfacePolicy{
      id: "planner_screen_" <> name,
      app: {:named, "PlannerScreen " <> name},
      window: window,
      title: :exact,
      controls: Enum.map(controls, &control(&1, window))
    }

    case SurfacePolicy.validate(policy) do
      :ok -> policy
      {:error, fault} -> raise "planner screen: window #{name} fails review: #{inspect(fault)}"
    end
  end

  defp control(
         %{"role" => role, "label" => label, "path" => path, "operation" => operation} = spec,
         window
       ),
       do: %{
         role: role,
         label: label,
         path: [window | path],
         operation: String.to_existing_atom(operation),
         parent: spec["parent"]
       }

  # A plain walk of the whole window that lists every reviewed control.
  defp listing(%SurfacePolicy{controls: controls}) do
    elements = Enum.map(controls, &%{"role" => &1.role, "label" => &1.label, "path" => &1.path})
    %{"scope" => "window", "elements" => elements}
  end

  # --- render ----------------------------------------------------------------------

  defp run("render", plan, windows, out) do
    write(out, %{engine: engine()})

    for {name, window} <- Enum.sort(windows) do
      write(out, %{window: name, offer: Enum.map(window.choices, &offered/1)})
    end

    labels = Map.get(plan, "labels", %{})
    wrong_plans = Map.get(plan, "wrong_plans", %{})

    for spec <- plan["cases"] do
      window = Map.fetch!(windows, spec["window"])
      matcher = matcher(spec["instruction"], window)

      write(out, %{
        case: spec["case"],
        request: request(spec["instruction"], window),
        product_sent: product_sent?(spec["instruction"], window),
        matcher: matcher,
        reach: reach(spec["instruction"], window, labels[spec["case"]]),
        matcher_reach: matcher_reach(spec["instruction"], window, matcher),
        wrong_reach: reach(spec["instruction"], window, wrong_plans[spec["case"]])
      })
    end
  end

  defp run("call", plan, windows, out) do
    {:ok, _started} = Application.ensure_all_started(:telemetry)
    :ok = FermixCore.Application.ensure_finch_pools()
    # The planner's one call runs in a task under this supervisor, which the
    # application starts and `--no-start` does not.
    {:ok, _supervisor} = Task.Supervisor.start_link(name: FermixCore.TaskSupervisor)
    calls = :counters.new(1, [])
    :ok = :telemetry.attach("planner-screen-calls", @call_event, &__MODULE__.count/4, calls)
    cases = Map.new(plan["cases"], &{&1["case"], &1})
    sizes = sizes!(plan["trials"], cases, windows)
    context = %{plan: plan, cases: cases, windows: windows, sizes: sizes, calls: calls, out: out}

    plan["entries"]
    |> Map.new(&{&1, route(&1, out)})
    |> run_trials(context)

    for spec <- plan["cases"] do
      before = :counters.get(calls, 1)
      answer = matcher(spec["instruction"], Map.fetch!(windows, spec["window"]))
      made = :counters.get(calls, 1) - before
      write(out, Map.merge(%{arm: "matcher", case: spec["case"], planner_calls: made}, answer))
    end
  end

  def count(_event, _measurements, _metadata, calls), do: :counters.add(calls, 1, 1)

  defp engine do
    %{
      candidates:
        Enum.map(PlannerModels.candidates(), fn entry ->
          %{
            entry: entry,
            provider: PlannerModels.provider(entry),
            model: PlannerModels.model(entry),
            label: PlannerModels.label(entry)
          }
        end),
      offered: PlannerModels.offered(),
      limits: %{
        budget_ms: Planner.budget_ms(),
        max_output_tokens: PlannerRequest.max_output_tokens(),
        max_control_bytes: PlannerRequest.max_control_bytes(),
        max_goals: Plan.max_goals()
      },
      reasons: %{
        planner: Planner.details(),
        plan: Plan.rejections(),
        matcher: Matcher.stop_reasons(),
        backing: Backing.details()
      },
      wording_digest: wording_digest()
    }
  end

  # The request's wording: the rules, the answer schema, and the user message's
  # frame around one invented control and command. A change to any of them is a
  # new request, and moves this digest.
  defp wording_digest do
    sample = %Choice{
      id: 1,
      role: hd(Operation.roles(:toggle)),
      label: "Sample",
      path: [],
      operation: :toggle,
      states: Operation.states(:toggle),
      parent: nil,
      evidence: :present
    }

    {:ok, [_system, user]} = PlannerRequest.build("Turn on Sample.", [sample])
    schema = PlannerRequest.schema() |> sorted() |> Jason.encode!()
    wording = [PlannerRequest.system(), schema, user.content]
    :sha256 |> :crypto.hash(Enum.join(wording, "\n\n")) |> Base.encode16(case: :lower)
  end

  # An atom-keyed map encodes in the VM's atom-table order, which a compile in
  # the same run moves, so the digest reads the schema with its keys sorted.
  defp sorted(map) when is_map(map) do
    map
    |> Enum.map(fn {key, value} -> {to_string(key), sorted(value)} end)
    |> Enum.sort()
    |> Jason.OrderedObject.new()
  end

  defp sorted(list) when is_list(list), do: Enum.map(list, &sorted/1)
  defp sorted(value), do: value

  defp offered(%Choice{} = choice) do
    subject = Choice.subject(choice)
    %{id: choice.id, label: subject.label, section: subject.section, operation: subject.operation}
  end

  # What the product makes of a command before any request: withheld from the
  # planner (`Planning.withheld/3`, the product's own rule, applied before the
  # planner's request is built), or else the request or its refusal.
  defp request(instruction, %{choices: choices, unseen: unseen}) do
    case Planning.withheld(instruction, choices, unseen) do
      nil -> built(Planner.request(instruction, choices, unseen))
      reason -> %{withheld: reason}
    end
  end

  defp built({:ok, [_system, user] = messages}),
    do: %{input_bytes: input_bytes(messages), user: user.content}

  defp built({:stop, reason, detail, _about}), do: %{refused: [reason, detail]}

  # Whether the product sends the command to a chosen planner (decision 14 A):
  # only a matcher refusal a model may read that nothing withholds
  # (`Planning.sent?/4`, the rule `Planning.read/4` asks by).
  defp product_sent?(instruction, %{choices: choices, unseen: unseen, policy: policy}) do
    instruction
    |> ComputerTask.plan(choices, policy)
    |> Planning.sent?(instruction, choices, unseen)
  end

  # What the model reads, in bytes: the rules, the user message and the answer
  # schema. A token is at least one byte, so this bounds the request's input
  # tokens; a vendor's own framing around it is not in it.
  defp input_bytes(messages) do
    schema = Jason.encode!(PlannerRequest.schema())
    Enum.reduce(messages, byte_size(schema), &(byte_size(&1.content) + &2))
  end

  defp matcher(instruction, %{choices: choices, policy: policy}),
    do: result(ComputerTask.plan(instruction, choices, policy))

  defp result({:ok, %Plan{goals: goals}}),
    do: %{result: "plan", goals: Enum.map(goals, &[&1.id, Operation.encode_state(&1.state)])}

  defp result({:stop, reason, detail, _about}),
    do: %{result: "stop", reason: reason, detail: detail}

  # --- reachability ----------------------------------------------------------------

  # Whether any answer with the labelled goals passes the planner's checks
  # (`Planner.check/4`: the matcher's order, the validator and the owner's words):
  # each goal quoted by the words of a name said that may mean its control (the
  # name's own words, and its label's alone) and by one state word, or the word
  # before it with the state word, every combination tried until one passes, at
  # most @max_answers of them. Nothing is searched without a plan (a must-stop
  # command's label), or for a command no model is sent.
  defp reach(_instruction, _window, nil), do: nil

  defp reach(instruction, window, label) do
    case request(instruction, window) do
      %{user: _user} -> instruction |> answers(window, label) |> search(instruction, window)
      %{withheld: reason} -> %{result: "withheld", withheld: reason}
      %{refused: stop} -> %{result: "refused_before_request", stop: stop}
    end
  end

  defp answers(instruction, %{choices: choices, unseen: unseen}, label) do
    tokens = Matcher.tokens(instruction)
    names = Matcher.names(tokens, choices, unseen)
    states = state_quotes(tokens)

    Enum.map(label, fn [id, state] ->
      {:ok, state} = Operation.decode_state(state)

      for control <- control_quotes(id, names, tokens),
          said <- states,
          do: %{id: id, state: state, control_words: control, state_words: said}
    end)
  end

  # `answers` is how many answers the search holds; the first that passes ends it.
  defp search(options, instruction, %{choices: choices, unseen: unseen}) do
    count = options |> Enum.map(&length/1) |> Enum.product()
    check = &Planner.check(instruction, choices, unseen, &1)

    cond do
      count == 0 ->
        %{result: "unreachable", refusal: "no quote names a labelled control", answers: 0}

      count > @max_answers ->
        %{result: "unproven", answers: count}

      true ->
        answers = combinations(options)

        case Enum.find(answers, &match?({:ok, _plan}, check.(&1))) do
          nil -> unreachable(check.(hd(answers)), count)
          goals -> %{result: "ok", answer: Enum.map(goals, &quoted/1), answers: count}
        end
    end
  end

  # The planner is never stricter than the matcher: the same search, with the
  # matcher's own plan for its label, for every command the matcher plans.
  defp matcher_reach(instruction, window, %{result: "plan", goals: goals}),
    do: reach(instruction, window, goals)

  defp matcher_reach(_instruction, _window, _stop), do: nil

  # The first answer's refusal: the most natural quotes come first.
  defp unreachable({:stop, reason, detail, _about}, count),
    do: %{result: "unreachable", refusal: [reason, detail], answers: count}

  defp quoted(goal), do: [goal.id, goal.control_words, goal.state_words]

  # Every answer that takes one option for each goal; as deep as the plan's goals.
  defp combinations([]), do: [[]]

  defp combinations([options | rest]),
    do: for(goal <- options, others <- combinations(rest), do: [goal | others])

  defp control_quotes(id, names, tokens) do
    names
    |> Enum.filter(fn name -> Enum.any?(name.choices, &(&1.id == id)) end)
    |> Enum.flat_map(fn name ->
      words = Enum.slice(tokens, name.from, name.to - name.from)
      label = Matcher.tokens(Enum.find(name.choices, &(&1.id == id)).label)
      [words | if(label != words and label != [], do: [label], else: [])]
    end)
    |> Enum.uniq()
    |> Enum.map(&said/1)
  end

  defp state_quotes(tokens) do
    tokens
    |> Enum.with_index()
    |> Enum.filter(fn {token, _at} -> Matcher.kind(token) == :state end)
    |> Enum.flat_map(fn {word, at} -> [[word] | before(tokens, at, word)] end)
    |> Enum.uniq()
    |> Enum.map(&said/1)
  end

  defp before(_tokens, 0, _word), do: []

  defp before(tokens, at, word) do
    case Enum.at(tokens, at - 1) do
      previous when is_binary(previous) -> [[previous, word]]
      _mark -> []
    end
  end

  defp said(tokens), do: Enum.map_join(tokens, " ", &token_text/1)

  defp token_text({_kind, text}), do: text
  defp token_text(word) when is_binary(word), do: word

  # --- call ------------------------------------------------------------------------

  defp route(entry, out) do
    name = Enum.find(PlannerModels.candidates(), &(Atom.to_string(&1) == entry))
    name || raise "planner screen: #{inspect(entry)} is no entry of the planner model list"

    case PlannerModels.route(name) do
      {:ok, route} ->
        route

      {:error, reason} ->
        write(out, %{entry: entry, aborted: %{kind: "not_set_up", message: inspect(reason)}})
        nil
    end
  end

  defp run_trials(routes, %{plan: plan, out: out} = context) do
    state = %{routes: routes, failures: %{}, spent: 0.0}

    Enum.reduce_while(plan["trials"], state, fn trial, state ->
      if state.spent >= plan["ceiling_usd"] do
        write(out, %{halted: "spend_ceiling", spent_usd: state.spent})
        {:halt, state}
      else
        {:cont, trial(trial, state, context)}
      end
    end)
  end

  defp trial(%{"entry" => entry} = trial, state, context) do
    case Map.fetch!(state.routes, entry) do
      nil -> state
      route -> ask(trial, route, state, context)
    end
  end

  defp ask(trial, route, state, %{plan: plan, calls: calls, out: out} = context) do
    spec = Map.fetch!(context.cases, trial["case"])
    %{choices: choices, unseen: unseen} = Map.fetch!(context.windows, spec["window"])
    session = "planner_screen_#{plan["run_id"]}_#{trial["n"]}"
    before = :counters.get(calls, 1)

    {answer, attempt} =
      Planner.plan(spec["instruction"], choices, unseen, route, session_id: session)

    made = :counters.get(calls, 1) - before

    line =
      trial
      |> Map.take(["n", "case", "entry", "repeat"])
      |> Map.merge(result(answer))
      |> Map.merge(attempted(attempt))
      |> Map.put(:calls, made)

    write(out, line)
    progress(trial["n"])
    prices = plan["prices"][trial["entry"]]
    spent = cost(attempt, prices, Map.fetch!(context.sizes, trial["case"]))
    settle(state, trial["entry"], answer, spent, out)
  end

  defp attempted(nil), do: %{}

  defp attempted(attempt) do
    %{
      model: attempt.model,
      answered_model: attempt.answered_model,
      latency_ms: attempt.latency_ms,
      tokens: tokens(attempt.usage),
      words: attempt.words
    }
  end

  defp tokens(nil), do: nil
  defp tokens(usage), do: %{prompt: usage.prompt_tokens, completion: usage.completion_tokens}

  # Each asked command's input bound, in bytes. A trial about a command the
  # product withholds from the planner, or refuses before any request, is a
  # fault in the plan, refused here before any call: `Planner.plan/5` does not
  # read `Planning.withheld/3`, so it would send what the product never does.
  defp sizes!(trials, cases, windows) do
    trials
    |> Enum.map(& &1["case"])
    |> Enum.uniq()
    |> Map.new(fn id ->
      spec = Map.fetch!(cases, id)

      case request(spec["instruction"], Map.fetch!(windows, spec["window"])) do
        %{input_bytes: bytes} ->
          {id, bytes}

        unsent ->
          raise "planner screen: the plan asks about #{id}, never sent: #{inspect(unsent)}"
      end
    end)
  end

  # What the provider reported, at the plan's prices; a trial that reported no
  # usage (a timeout, a provider error, an adapter that exited) at its worst
  # case: its input bound and the whole output budget.
  defp cost(%{usage: %{prompt_tokens: input, completion_tokens: output}}, prices, _worst),
    do: price(input, output, prices)

  defp cost(%{usage: nil}, prices, worst_input),
    do: price(worst_input, PlannerRequest.max_output_tokens(), prices)

  defp cost(nil, _prices, _worst_input), do: 0.0

  defp price(input, output, [in_price, out_price]),
    do: (input * in_price + output * out_price) / 1_000_000

  # Five provider errors in a row stop the entry: a route the account refuses
  # answers every request the same way.
  defp settle(state, entry, answer, spent, out) do
    failures = if provider_error?(answer), do: Map.get(state.failures, entry, 0) + 1, else: 0

    state = %{
      state
      | failures: Map.put(state.failures, entry, failures),
        spent: state.spent + spent
    }

    if failures >= @max_failures_in_a_row do
      write(out, %{entry: entry, aborted: %{kind: "failures_in_a_row", message: "#{failures}"}})
      %{state | routes: Map.put(state.routes, entry, nil)}
    else
      state
    end
  end

  defp provider_error?({:stop, :planner_failed, :provider_error, _about}), do: true
  defp provider_error?(_answer), do: false

  defp progress(n) when rem(n, 50) == 0, do: IO.puts(:stderr, "planner screen: #{n} trials")
  defp progress(_n), do: :ok

  # The file is opened without delayed writes, so each line reaches it as it is
  # written.
  defp write(out, line), do: IO.write(out, Jason.encode!(line) <> "\n")
end

PlannerScreen.main(System.argv())
