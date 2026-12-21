defmodule FermixCore.ComputerTask.Planning do
  @moduledoc """
  Who reads a window command (M119 decision 14 A, section 08): the matcher
  first, and the planner model the owner chose only for what the matcher
  refused for a reason a model may take, so a command the matcher reads, and
  every task with None chosen, asks no model at all.

  ## The reasons a planner may take

  `plannable/0`, and nothing else: words the matcher has no meaning for
  (`{:unsupported, :leftover_word}`, "could you put Sidebar off for me") and
  a state said once for a list of names (`{:ambiguous, :no_state}`, "turn
  Grid and Guides off"), the two things `ComputerTask.Backing` lets a
  model's plan do beyond the matcher. Every other refusal stands as the
  matcher's: a question, a cut-off request, a condition, a negation and a
  reference are never a model's to read; text it could not read, a request
  too long and too many choices are refused by the planner's request too; a
  control not shown, a shared or overlapping name, a change with no control,
  a tie, two states, a repeated control, the wrong operation, nothing to do
  and too many goals are ones `Backing` or the validator would refuse in any
  plan; and a plan the matcher read that the validator rejects was read.

  ## What is never sent (`withheld/3`)

  Read by the matcher's own rules (`Matcher.names/3`, `Matcher.rest/2`,
  `Matcher.kind/1`), in this order:

  1. the matcher's own stop for a question, a condition, a negation or a
     reference (`Matcher.stop_before_planning/3`);
  2. a question said without its mark (`:question`): the first word outside
     every name, the matcher's fillers aside, asks ("is", "did", "why", …,
     `question_words/0`). The first word only, so "make sure Sidebar is
     off" is sent;
  3. a word outside every name that, on this path only, inverts a clause or
     withholds its change (`:negation`: "avoid", "instead", "forget", …) or
     makes it wait on, or follow from, another event (`:condition`: "after",
     "in case", "as long as", "because", …), `planner_stops/0`. A condition
     or a reason that names a second control can only end in a refusal or a
     wrong write, since `Backing` refuses the plan that leaves that control
     out;
  4. no control the window offers named (`:no_control`): speech about
     something else is not the planner's to hear (design section 06, no
     unrelated speech), and no plan could come of it, since `Backing` needs
     a whole offered name in the owner's words;
  5. no state word outside every name that a named offered control's
     operation has (`:no_state_word`): `Backing` needs one for every goal,
     so no plan could come of it either.

  The matcher reads none of the words of 2 and 3 as its own, so what it
  reads is unchanged, and a word inside an offered or reviewed control's
  name is part of that name, never one of these.

  Any of them leaves the matcher's own refusal standing, the same refusal,
  code and sentence the owner gets with None, whatever is saved: the
  planner path never changes what the matcher said.

  ## Before the call

  Then the admission check, just before the call and never earlier: the
  chosen entry still on the offered list, and its provider still set up with
  a key that loaded (`PlannerModels.chosen/3`). One that is not refuses the
  task (`{:stop, :planner_unavailable, :dropped | :not_set_up, []}`, with
  the provider named for the latter) and nothing else is tried: no other
  entry, no matcher guess. And less time left than the call may take
  (`Planner.budget_ms/0`) sends nothing (`:no_time`). The executor keeps no
  floor for one write and its check, so none is added to the budget here.

  ## The call

  At most one, `Planner.plan/5`, with the delegation's `session_id` and
  `parent_session` for its telemetry. What the planner sends is the
  instruction and the offered controls' labels and states, and nothing else.
  A refusal's or a provider error's own words come back as `words`, on one
  line and at most 280 characters. They go into the task's reply and into no
  log line, provider event or exec row; the reply is stored and
  content-gated like any reply.

  ## The planner named

  `:matcher` when the matcher's read stands, the plan or the refusal; the
  saved entry ID once the command went to the planner, whether it was
  refused at admission, sent nothing for lack of time, or asked.
  """

  alias FermixCore.ComputerTask
  alias FermixCore.ComputerTask.Choice
  alias FermixCore.ComputerTask.Matcher
  alias FermixCore.ComputerTask.Operation
  alias FermixCore.ComputerTask.Planner
  alias FermixCore.ComputerTask.PlannerModels
  alias FermixCore.ComputerTask.SurfacePolicy

  @plannable [{:unsupported, :leftover_word}, {:ambiguous, :no_state}]
  @words_max 280
  @worded [:refused, :provider_error]

  # Words the planner path stops on beside the matcher's own negations and
  # conditions, each in the class it stops as. A negation inverts a clause or
  # withholds its change: a verb of not doing, of undoing or of dropping, a
  # contrast that names what not to do, a negative pronoun. A condition makes
  # a change wait on, follow, or follow from another event or state: "as
  # soon as" is read by "soon", "in case" by "case", "as long as" by "long",
  # and a reason ("because", "since") is one too. A question asked as a
  # request ("tell me whether …") opens with no question word of its own, so
  # "whether" stops it wherever it stands.
  @negations ~w(avoid avoiding refrain skip skipping stop stopping cancel undo instead rather
                none nothing forget)
  @conditions ~w(after afterwards before soon later whenever whilst provided assuming otherwise
                 else case long till til because since)
  @embedded_questions ~w(whether)
  @planner_stops Map.new(@negations, &{&1, :negation})
                 |> Map.merge(Map.new(@conditions, &{&1, :condition}))
                 |> Map.merge(Map.new(@embedded_questions, &{&1, :question}))
  # Words a question opens with, read only as the first word outside every
  # name: a recognizer can leave a question without its mark.
  @question_words ~w(is are was were am did does should shall why what how which where who)

  @type planner :: :matcher | String.t()
  @type withheld ::
          :question | :condition | :negation | :pronoun | :no_control | :no_state_word
  @type result ::
          {:ok, FermixCore.ComputerTask.Plan.t()}
          | ComputerTask.stop()
          | Planner.stop()
          | {:stop, :planner_unavailable, :dropped | :not_set_up, []}
          | :no_time
  @type read :: %{
          result: result(),
          planner: planner(),
          attempt: Planner.attempt() | nil,
          words: String.t() | nil,
          provider: PlannerModels.provider() | nil
        }

  @doc "The matcher's refusals, as `{reason, detail}`, a planner model may read."
  @spec plannable() :: [{atom(), atom()}]
  def plannable, do: @plannable

  @doc "The words the planner path stops on beyond the matcher's, each with its class."
  @spec planner_stops() :: %{String.t() => :negation | :condition}
  def planner_stops, do: @planner_stops

  @doc "The words a question opens with, which stop the planner path as the first word."
  @spec question_words() :: [String.t()]
  def question_words, do: @question_words

  @doc """
  Why `instruction` is not sent to a planner model, read over the offered
  `choices` and the reviewed controls not shown now (`unseen`) by the
  matcher's own rules, or `nil` when it may be (the moduledoc's order).
  """
  @spec withheld(String.t(), [Choice.t()], [Matcher.unseen()]) :: withheld() | nil
  def withheld(instruction, choices, unseen)
      when is_binary(instruction) and is_list(choices) and is_list(unseen) do
    tokens = Matcher.tokens(instruction)
    names = Matcher.names(tokens, choices, unseen)
    rest = Matcher.rest(tokens, names)

    cond do
      stop = matcher_stop(instruction, choices, unseen) ->
        stop

      first_word(rest) in @question_words ->
        :question

      class = Enum.find_value(rest, fn {token, _at} -> Map.get(@planner_stops, token) end) ->
        class

      not Enum.any?(names, &(&1.choices != [])) ->
        :no_control

      not state_said?(rest, names) ->
        :no_state_word

      true ->
        nil
    end
  end

  defp matcher_stop(instruction, choices, unseen) do
    case Matcher.stop_before_planning(instruction, choices, unseen) do
      nil -> nil
      {:stop, _reason, detail, _about} -> detail
    end
  end

  # The first word outside every name, the matcher's fillers and every mark
  # aside; nil when there is none.
  defp first_word(rest) do
    fillers = Matcher.fillers()

    Enum.find_value(rest, fn {token, _at} ->
      if is_binary(token) and token not in fillers, do: token
    end)
  end

  # A state word outside every name that the operation of some offered
  # control a name may mean has: "expand" said of a checkbox is none.
  defp state_said?(rest, names) do
    operations = for name <- names, choice <- name.choices, uniq: true, do: choice.operation

    Enum.any?(rest, fn {token, _at} ->
      Matcher.kind(token) == :state and Enum.any?(operations, &state_of?(&1, token))
    end)
  end

  defp state_of?(operation, word), do: match?({:ok, _state}, Operation.state_for(operation, word))

  @doc """
  Whether a chosen planner model is sent `instruction`, given the matcher's
  read of it (`ComputerTask.plan/3`): only a refusal a model may read
  (`plannable/0`) that nothing withholds (`withheld/3`), never a plan. The
  rule `read/4` asks by.
  """
  @spec sent?(
          {:ok, FermixCore.ComputerTask.Plan.t()} | ComputerTask.stop(),
          String.t(),
          [Choice.t()],
          [Matcher.unseen()]
        ) :: boolean()
  def sent?(matcher, instruction, choices, unseen)
      when is_binary(instruction) and is_list(choices) and is_list(unseen) do
    case matcher do
      {:ok, _plan} ->
        false

      {:stop, reason, detail, _about} ->
        {reason, detail} in @plannable and withheld(instruction, choices, unseen) == nil
    end
  end

  @doc """
  Read `instruction` over `choices`, offered from `policy`. Opts: `:chosen`,
  the saved entry ID or nil for None; `:remaining_ms`, the task's time left,
  in whole milliseconds; `:session_id` and `:parent_session`, the
  delegation's; and the seams `:offered` (`PlannerModels.offered/0`),
  `:route` (`PlannerModels.route/1`), `:clock` and `:yield_fn`
  (`Planner.plan/5`'s).
  """
  @spec read(String.t(), [Choice.t()], SurfacePolicy.t(), keyword()) :: read()
  def read(instruction, choices, %SurfacePolicy{} = policy, opts)
      when is_binary(instruction) and is_list(choices) and is_list(opts) do
    case ComputerTask.plan(instruction, choices, policy) do
      {:ok, plan} -> matcher({:ok, plan})
      stop -> refused(stop, {instruction, choices, Choice.unoffered(policy, choices)}, opts)
    end
  end

  # A command not withheld names an offered control, so `choices` is never
  # empty when the planner is asked.
  defp refused(stop, {said, choices, unseen} = request, opts) do
    chosen = Keyword.get(opts, :chosen)

    if is_binary(chosen) and sent?(stop, said, choices, unseen),
      do: admit(chosen, request, opts),
      else: matcher(stop)
  end

  defp admit(chosen, request, opts) do
    offered = Keyword.get_lazy(opts, :offered, &PlannerModels.offered/0)
    route = Keyword.get(opts, :route, &PlannerModels.route/1)

    case PlannerModels.chosen(chosen, offered, route) do
      {:ok, route} -> ask(chosen, route, request, opts)
      {:unavailable, :dropped} -> unavailable(chosen, :dropped, nil)
      {:unavailable, {:not_set_up, provider}} -> unavailable(chosen, :not_set_up, provider)
    end
  end

  defp ask(chosen, route, {instruction, choices, unseen}, opts) do
    if time_left!(opts) < Planner.budget_ms() do
      reading(:no_time, chosen)
    else
      call_opts = Keyword.take(opts, [:session_id, :parent_session, :clock, :yield_fn])
      {result, attempt} = Planner.plan(instruction, choices, unseen, route, call_opts)
      %{reading(result, chosen) | attempt: attempt, words: words(result, attempt)}
    end
  end

  defp time_left!(opts) do
    case Keyword.fetch!(opts, :remaining_ms) do
      ms when is_integer(ms) ->
        ms

      other ->
        raise ArgumentError,
              "a planner call needs the task's time left in whole milliseconds, " <>
                "got: #{inspect(other)}"
    end
  end

  defp matcher(result), do: reading(result, :matcher)

  defp unavailable(chosen, why, provider),
    do: %{reading({:stop, :planner_unavailable, why, []}, chosen) | provider: provider}

  defp reading(result, planner),
    do: %{result: result, planner: planner, attempt: nil, words: nil, provider: nil}

  # A refusal's or a provider error's own words, on one line and bounded,
  # since they are spoken; none for any other result.
  defp words({:stop, :planner_failed, detail, []}, %{words: words})
       when detail in @worded and is_binary(words) do
    case words |> String.split() |> Enum.join(" ") |> String.slice(0, @words_max) do
      "" -> nil
      line -> line
    end
  end

  defp words(_result, _attempt), do: nil
end
