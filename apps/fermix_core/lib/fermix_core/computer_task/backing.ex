defmodule FermixCore.ComputerTask.Backing do
  @moduledoc """
  The one check a planner model's plan needs that the matcher's never does
  (M119 section 05, "When the planner model is added"): a model can name a
  control the owner did not, so every goal points at the owner's words that
  back it, and a plan the words do not back is refused whole. It runs after
  `ComputerTask.Plan.validate/2`, so every goal is already an offered choice
  in a state its operation has, and after `Matcher.stop_before_planning/3`
  let the instruction be asked at all.

  Each goal carries two quotes from the instruction: the words that name its
  control and the words that name its state. Everything is read the way the
  matcher reads it, with the matcher's own rules (`ComputerTask.Matcher`):
  its tokens, its names (`Matcher.names/3`: a label inside a longer one counts
  for the longer one only, and a section said next to a shared name narrows
  it), its clauses, its binding of a state word to a name
  (`Matcher.bound_name/4`) and the operation's own state table
  (`ComputerTask.Operation`). A goal is backed when:

  - **the control words name exactly this control**: they stand in one
    clause and hold a whole name that means this control and no other
    control, offered or not shown now (`:same_name` when the name is
    shared); any other name they hold is a section of this control's own
    path said as a section next to it ("Grid in Layout"); and no state word
    sits among them. A label quoted out of a longer one names nothing
    ("Grid" out of "Grid lines");
  - **the state words name this state**: they stand in one clause, touch no
    name, and every state word among them, at least one, names this goal's
    state in the control's operation;
  - **the state is this control's** (`:binding`): each state word binds, by
    the matcher's rule, to this control's name, with no other state word
    between them; or is said for a list this control's name is in, names
    joined only by "and", commas and the matcher's joining words ("Turn off
    the Grid, the Guides and the Rulers") other than "turn", "switch" and
    "set", which begin a new command: said before the list and bound to
    its first name, or after it and bound to its last ("Turn Grid and Guides
    off"), when every control of the list is planned in this state and no
    name of it has a state word of its own.

  And the plan as a whole names every control the owner did (`:unplanned`):
  each name said is a goal's control, or a section of a goal's own path said
  as a section next to that goal's name ("Hide Grid in Layout" plans Grid
  alone). A name only a control not shown now answers is never planned, so
  it refuses every plan. Every state word said outside a name stands in a
  goal's state words where they back it (`:untied_state`), so a state the
  plan leaves unread ("Turn on Grid off", "Turn off Grid when Snap is on")
  refuses it. And it leaves no clause over (`:leftover_clause`):
  each clause of the instruction holds a goal's control words or state words
  where they back it, or only words that carry nothing to the matcher, its
  joining words, fillers and role nouns (`Matcher.kind/1`), a clause's end,
  and a polite opener that begins the request (`Matcher.rest/2`). So "Hey,
  could you turn on Grid please." is backed with Grid on, and "Turn on Grid
  and send the file to Jo." is refused whole.

  **How loose this is, and why.** The matcher's rules set it. Names and state
  words are exact, so a word the recognizer got wrong ("greed" for Grid), a
  plural ("archives") or a word naming several controls ("both") backs
  nothing: the matcher never guesses, and neither does this check. What the
  model may do beyond the matcher is read the words around them in a clause
  that holds a goal's words: words the matcher has no meaning for ("could
  you put the grid on for me"), and a state said once for a list of names.

  A refusal is `{:error, :unbacked_goal, detail, about}`, as the validator's
  is: `detail` is from `details/0`, and `about` names the controls concerned
  (`ComputerTask.Choice.subject/1`), the goal's, or for `:same_name` and
  `:unplanned` every control the name may mean; it is empty for
  `:untied_state` and `:leftover_clause`, which concern no control.
  """

  alias FermixCore.ComputerTask.Choice
  alias FermixCore.ComputerTask.Matcher
  alias FermixCore.ComputerTask.Operation

  @details [:control, :same_name, :state, :binding, :unplanned, :untied_state, :leftover_clause]
  # What may stand between two names of one list, beside the matcher's joining
  # words: "Grid, Guides and the Rulers".
  @list_joiners ["and", {:mark, ","}]
  # Joining words to the matcher that begin a new command, so they end a list:
  # "Turn on Grid and switch Guides" says no state for Guides.
  @command_verbs ["turn", "switch", "set"]

  @type detail ::
          :control
          | :same_name
          | :state
          | :binding
          | :unplanned
          | :untied_state
          | :leftover_clause

  @type goal :: %{
          required(:id) => Choice.id(),
          required(:state) => Operation.state(),
          required(:control_words) => String.t(),
          required(:state_words) => String.t(),
          optional(atom()) => term()
        }

  @type error :: {:error, :unbacked_goal, detail(), [Choice.subject()]}

  @doc "The details a refusal may carry."
  @spec details() :: [detail()]
  def details, do: @details

  @doc """
  Whether the owner's words back every goal of a plan the validator passed,
  over the offered `choices` and the reviewed controls not shown now
  (`unseen`, `ComputerTask.Choice.unoffered/2`): `:ok`, or the first goal
  they do not back, in plan order, then the first control said and not
  planned, then a state word no goal's words hold, then a clause left over.
  """
  @spec check(String.t(), [Choice.t()], [Matcher.unseen()], [goal()]) :: :ok | error()
  def check(instruction, choices, unseen, goals)
      when is_binary(instruction) and is_list(choices) and is_list(unseen) and is_list(goals) do
    words = read(instruction, choices, unseen, goals)
    readings = Enum.map(goals, &reading(&1, words))

    case Enum.find(readings, &match?({:error, _reason, _detail, _about}, &1)) do
      nil -> plan_issue(readings, words)
      refused -> refused
    end
  end

  # Everything a goal is checked against, read once per plan.
  defp read(instruction, choices, unseen, goals) do
    tokens = Matcher.tokens(instruction)
    names = tokens |> Matcher.names(choices, unseen) |> Enum.sort_by(& &1.from)
    named = MapSet.new(for name <- names, at <- name.from..(name.to - 1)//1, do: at)
    clauses = clauses(tokens, named)

    %{
      tokens: tokens,
      names: names,
      named: named,
      idle: idle(tokens, named, Matcher.rest(tokens, names)),
      clauses: clauses,
      bindings: bindings(tokens, names, named, clauses),
      lists: lists(tokens, names),
      by_id: Choice.by_id(choices),
      planned: Map.new(goals, &{&1.id, &1.state})
    }
  end

  # Each token's clause, as a tuple by position: a clause end outside a name
  # closes the clause it is in.
  defp clauses(tokens, named) do
    {ids, _next} =
      tokens
      |> Enum.with_index()
      |> Enum.map_reduce(0, fn {token, at}, clause ->
        ends? = not MapSet.member?(named, at) and Matcher.kind(token) in [:boundary, :question]
        {clause, if(ends?, do: clause + 1, else: clause)}
      end)

    List.to_tuple(ids)
  end

  # Where a word carries nothing to the matcher: a joining word, filler or role
  # noun, a clause's end, or a polite opener `Matcher.rest/2` drops. A name is
  # never idle.
  defp idle(tokens, named, rest) do
    read = Map.new(rest, fn {token, at} -> {at, token} end)

    for at <- 0..(length(tokens) - 1)//1,
        not MapSet.member?(named, at),
        idle_word?(Map.fetch(read, at)),
        into: MapSet.new(),
        do: at
  end

  defp idle_word?(:error), do: true
  defp idle_word?({:ok, token}), do: Matcher.kind(token) in [:joining, :boundary]

  # Every state word said outside a name, by position, with the name it binds
  # to among the names of its clause by the matcher's rule (`:none` or `:tie`
  # when it binds to none). The token before it counts only when no name holds
  # it, as the matcher reads it.
  defp bindings(tokens, names, named, clauses) do
    unnamed =
      for {token, at} <- Enum.with_index(tokens), not MapSet.member?(named, at), do: {at, token}

    word_at = Map.new(unnamed)

    for {at, token} <- unnamed, Matcher.kind(token) == :state, into: %{} do
      clause = elem(clauses, at)
      in_clause = Enum.filter(names, &(elem(clauses, &1.from) == clause))
      {at, Matcher.bound_name(in_clause, at, token, Map.get(word_at, at - 1))}
    end
  end

  # Each name's list, by where the name starts: the names around it joined
  # only by "and", commas and joining words, in the order said. A name alone
  # is its own list.
  defp lists(tokens, names) do
    names
    |> Enum.reduce([], fn
      name, [[last | _] = list | lists] ->
        if joined?(tokens, last, name), do: [[name | list] | lists], else: [[name], list | lists]

      name, [] ->
        [[name]]
    end)
    |> Enum.flat_map(fn list ->
      members = Enum.reverse(list)
      Enum.map(members, &{&1.from, members})
    end)
    |> Map.new()
  end

  defp joined?(tokens, left, right) do
    right.from > left.to and
      tokens |> Enum.slice(left.to, right.from - left.to) |> Enum.all?(&joiner?/1)
  end

  defp joiner?(token) do
    token in @list_joiners or (Matcher.kind(token) == :joining and token not in @command_verbs)
  end

  # --- one goal -------------------------------------------------------------------

  defp reading(goal, words) do
    # The validator ran first, so every goal's id is an offered choice's.
    choice = Map.fetch!(words.by_id, goal.id)

    with {:ok, named} <- control(goal, choice, words),
         {:ok, spans} <- state(goal, choice, words),
         [_ | _] = ties <- ties(named, spans, goal.state, words) do
      {:ok, choice, ties}
    else
      [] -> unbacked(:binding, [Choice.subject(choice)])
      {:error, detail, about} -> unbacked(detail, about)
    end
  end

  defp unbacked(detail, about), do: {:error, :unbacked_goal, detail, about}

  # Where the control words name this control, each as {quote, name}.
  defp control(goal, choice, words) do
    targets =
      for span <- places(words, said(goal.control_words)),
          target = target(span, choice, words),
          target != nil,
          do: target

    named = for {:named, span, name} <- targets, do: {span, name}
    shared = for {:shared, _span, name} <- targets, do: name

    cond do
      named != [] -> {:ok, named}
      shared != [] -> {:error, :same_name, subjects(hd(shared))}
      true -> {:error, :control, [Choice.subject(choice)]}
    end
  end

  # The one name in the quote that means this control, if the rest of the
  # quote is only sections of its path and words that are neither names nor
  # states.
  defp target({from, to} = span, choice, words) do
    inside = Enum.filter(words.names, &(&1.from >= from and &1.to <= to))
    {mine, others} = Enum.split_with(inside, &(choice in &1.choices))

    with [name] <- mine,
         true <- Enum.all?(others, &qualifier?(&1, name, choice, words)),
         false <- Enum.any?(from..(to - 1)//1, &state_word?(&1, words)) do
      if name.choices == [choice] and name.unseen == [],
        do: {:named, span, name},
        else: {:shared, span, name}
    else
      _not_this_control -> nil
    end
  end

  # A name said next to this control's name as a section of its own path, by
  # the matcher's rule for telling two controls of one name apart.
  defp qualifier?(other, name, choice, words) do
    label = label_tokens(other)

    label in Enum.map(choice.path, &Matcher.tokens/1) and
      Enum.any?(Matcher.qualified_spans(words.tokens, name, label), fn {from, to} ->
        other.from >= from and other.to <= to
      end)
  end

  defp label_tokens(%{choices: [control | _]}), do: Matcher.tokens(control.label)
  defp label_tokens(%{unseen: [control | _]}), do: Matcher.tokens(control.label)

  # Where the state words stand, if they name this goal's state and no other.
  defp state(goal, choice, words) do
    said = said(goal.state_words)
    spans = Enum.reject(places(words, said), &touches_name?(&1, words))

    if spans != [] and names_state?(said, choice.operation, goal.state),
      do: {:ok, spans},
      else: {:error, :state, [Choice.subject(choice)]}
  end

  defp names_state?(said, operation, state) do
    named =
      for word <- said, Matcher.kind(word) == :state, do: Operation.state_for(operation, word)

    named != [] and Enum.all?(named, &(&1 == {:ok, state}))
  end

  # Each place the control words name this goal's control with a place of the
  # state words tied to it, as {control quote, name, state quote}.
  defp ties(named, spans, state, words) do
    for {quote, name} <- named,
        span <- spans,
        tied?(span, quote, name, state, words),
        do: {quote, name, span}
  end

  # A state quote is tied to a control quote it does not overlap, by binding
  # to its name or by a state said for the list its name is in.
  defp tied?(span, quote, name, state, words),
    do: not overlap?(span, quote) and reaches?(binds_to(span, words), span, name, state, words)

  defp reaches?(name, span, name, _state, words), do: clear?(span, name, words)

  defp reaches?(%{} = bound, span, name, state, words),
    do: carried?(bound, span, name, state, words) and clear?(span, bound, words)

  defp reaches?(nil, _span, _name, _state, _words), do: false

  # The one name every state word of the quote binds to, or nil.
  defp binds_to({from, to}, words) do
    targets =
      for at <- from..(to - 1)//1, state_word?(at, words), uniq: true, do: words.bindings[at]

    case targets do
      [%{} = name] -> name
      _none_or_several -> nil
    end
  end

  # A state said before a list and bound to its first name, or after it and
  # bound to its last, reaches each name of it when every control of the list
  # is planned in that state and no name of it has a state word of its own.
  defp carried?(bound, {from, to} = span, name, state, words) do
    members = Map.get(words.lists, name.from, [name])

    bound != name and outside_end?(bound, from, to, members) and
      Enum.all?(members, &planned_as?(&1, state, words)) and
      not own_state?(members, span, words)
  end

  defp outside_end?(bound, from, to, members) do
    (bound == hd(members) and to <= bound.from) or
      (bound == List.last(members) and from >= bound.to)
  end

  defp own_state?(members, {from, to}, words) do
    Enum.any?(words.bindings, fn {at, bound} -> (at < from or at >= to) and bound in members end)
  end

  defp planned_as?(%{choices: [choice], unseen: []}, state, words),
    do: Map.get(words.planned, choice.id) == state

  defp planned_as?(_shared, _state, _words), do: false

  # No state word between a state quote and the name it is tied to.
  defp clear?({from, to}, name, words) do
    between = if to <= name.from, do: to..(name.from - 1)//1, else: name.to..(from - 1)//1
    not Enum.any?(between, &state_word?(&1, words))
  end

  # --- the plan -------------------------------------------------------------------

  # What the plan as a whole leaves out of the owner's words, in order: a
  # control said, a state word said, a clause.
  defp plan_issue(readings, words) do
    with :ok <- coverage(readings, words),
         :ok <- untied(readings, words),
         do: leftover(readings, words)
  end

  # Every name said is a goal's control, or a section said next to one.
  defp coverage(readings, words) do
    bound = for {:ok, choice, ties} <- readings, {_quote, name, _span} <- ties, do: {choice, name}

    case Enum.find(words.names, &(not covered?(&1, bound, words))) do
      nil -> :ok
      name -> unbacked(:unplanned, subjects(name))
    end
  end

  defp covered?(name, bound, words) do
    Enum.any?(bound, fn {choice, goal_name} ->
      goal_name == name or qualifier?(name, goal_name, choice, words)
    end)
  end

  # Every clause holds a goal's words where they back it, or carries nothing.
  defp leftover(readings, words) do
    held =
      for {:ok, _choice, ties} <- readings,
          {quote, _name, span} <- ties,
          {from, _to} <- [quote, span],
          into: MapSet.new(),
          do: elem(words.clauses, from)

    left? =
      words.clauses
      |> Tuple.to_list()
      |> Enum.with_index()
      |> Enum.any?(fn {clause, at} ->
        not MapSet.member?(held, clause) and not MapSet.member?(words.idle, at)
      end)

    if left?, do: unbacked(:leftover_clause, []), else: :ok
  end

  # Every state word said outside a name stands in a goal's state words where
  # they back it.
  defp untied(readings, words) do
    tied =
      for {:ok, _choice, ties} <- readings,
          {_quote, _name, {from, to}} <- ties,
          at <- from..(to - 1)//1,
          into: MapSet.new(),
          do: at

    if Enum.all?(Map.keys(words.bindings), &MapSet.member?(tied, &1)),
      do: :ok,
      else: unbacked(:untied_state, [])
  end

  # --- words ----------------------------------------------------------------------

  # The tokens of a quote, without the marks at either end: "Grid." quotes
  # Grid.
  defp said(text) when is_binary(text) do
    text
    |> Matcher.tokens()
    |> Enum.drop_while(&mark?/1)
    |> Enum.reverse()
    |> Enum.drop_while(&mark?/1)
    |> Enum.reverse()
  end

  defp mark?({:mark, _mark}), do: true
  defp mark?(_token), do: false

  # Where the quoted tokens stand in the instruction, as {from, to}, each
  # inside one clause.
  defp places(_words, []), do: []

  defp places(words, said) do
    size = length(said)

    words.tokens
    |> Enum.chunk_every(size, 1, :discard)
    |> Enum.with_index()
    |> Enum.filter(fn {chunk, from} ->
      chunk == said and elem(words.clauses, from) == elem(words.clauses, from + size - 1)
    end)
    |> Enum.map(fn {_chunk, from} -> {from, from + size} end)
  end

  defp state_word?(at, words), do: Map.has_key?(words.bindings, at)

  defp touches_name?({from, to}, words),
    do: Enum.any?(from..(to - 1)//1, &MapSet.member?(words.named, &1))

  defp overlap?({a_from, a_to}, {b_from, b_to}), do: a_from < b_to and b_from < a_to

  defp subjects(name), do: Enum.map(name.choices ++ name.unseen, &Choice.subject/1)
end
