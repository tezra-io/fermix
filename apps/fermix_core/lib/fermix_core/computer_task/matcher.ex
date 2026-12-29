defmodule FermixCore.ComputerTask.Matcher do
  @moduledoc """
  Reads the owner's spoken instruction against the choices offered for one
  window, with no model (M119 decision 4, section 05 "How the matcher reads a
  command"). A pure function: it keeps nothing between requests, calls
  nothing, and returns a plan of one to four ordered goals or one stop.

  **Reading.** The instruction and every label are read the same way
  (`tokens/1`): Unicode NFC, case folded, apostrophes dropped so "don't" is
  one word, and every other character that is not a letter, a mark on one or
  a digit kept as a token of its own: `, ; . : !` and `?` as marks, anything
  else as a symbol. So "A.M. clock" is named by its own text, and a symbol is
  never silently dropped.

  The rules:

  - **Names.** A control is named when its label's tokens appear in the
    instruction, consecutive and exact. A label inside a longer label counts
    for the longer one only. The controls that can be named are the offered
    choices and the reviewed controls the window does not show now
    (`unseen`): a name only an unseen control has is `:not_shown`, and a name
    an offered control shares with an unseen one is still two controls.
  - **One name, two controls.** A section from a control's own ancestor
    path, said right before the name ("Shared Previews") or after it with
    "in", "under", "inside" or "within" and an optional "the" ("Previews in
    the Shared"), keeps the controls whose path holds it. One left is named;
    more than one is a question that lists them.
  - **States.** Each operation keeps a short fixed table of one-word state
    names (`ComputerTask.Operation`). A verb ("open", "show", "enable",
    "hide", …, and "on" or "off" right after "turn", "switch" or "set") binds
    to the next named control in its clause; a bare "on" or "off" binds to
    the nearest, counted in words, and halfway between two is a question. A
    clause ends at a mark and at "and", "then" and "but". Every control named
    takes exactly one state word.
  - **One verb for a list.** A clause that names one control and says no
    state word and no "turn", "switch" or "set" of its own, joined to the
    clause before it by "and" alone (a comma may come with it), takes the
    one verb that clause said, or took the same way, when that verb reached
    a control of the same kind (a checkbox, or a section), the words said for
    it hold no state word and no "turn", "switch" or "set" ("show hidden
    files" and "set alarm" may be the owner's own verb) and the clause after
    it holds no bare "on" or "off": "open Comments and Preview" opens both,
    and "turn off Guides and Rulers" turns both off. A bare "on" or "off",
    two state words before the "and", a verb that reached nothing, a "turn",
    "switch" or "set" in its clause that is not the verb's own, a list said
    before its verb ("turn Grid and Guides off"), two names after the "and",
    a control of the other kind and any other clause end carry nothing, and
    the control is asked about.
  - **Nothing left over.** Every token is part of a name, a state word, a
    clause end or a fixed joining word, filler or role noun ("checkbox",
    "section", …). Anything else stops the plan as `:unsupported` before any
    write, which refuses "enable Grid and send the file to Jo" whole. A word
    the recognizer got wrong fits nothing, so it stops the plan the same way.
  - **Only changes said outright.** A condition word ("if", "when", "unless",
    "until", "while", "once") stops the plan as `:unsupported`
    (`:condition`): "Turn on Grid if Guides is off" makes one change depend
    on another control, which nothing here checks, and read as two changes
    it would write the control the owner only named. "Once" may also mean
    one time ("Turn on Grid once"); either way it is not a change said
    outright.
  - **No guessing.** A question mark, speech that ends on a joining word, a
    negation (contracted or not), a pronoun or other reference ("it", "the
    other one", "both"), a name more than one control answers, two names run
    together, a state word with no control or halfway between two, two state
    words that would each reach over the other to its control ("Grid hide on
    the option Guides"), a control with no state word or two, and a control
    asked for twice each stop the plan as `:ambiguous`, and the owner is
    asked.
  - **Polite requests.** Transcripts punctuate a polite request as a
    question. A request whose first words, after any fillers ("okay",
    "please", …) and commas, are an opener from a short fixed table ("can
    you", "could you", "would you", "will you", "can we") is read as a
    command: the opener carries nothing and each question mark ends a clause
    like a full stop. Anywhere else ("Grid on, can you?") the question mark
    still stops the plan, and the opener's words are read as any others.

  The order of precedence: a question, then cut-off speech, then a condition,
  then anything left over (when part of a request cannot be done, asking
  which control was meant helps nobody), then a control not shown, a
  negation, a pronoun, a shared name, overlapping names, a state the
  control's operation lacks, and last the questions of binding. Goals come in the order their controls were
  named, except that a goal on a section goes before the goals inside it.

  **A stop** is `{:stop, reason, detail, about}`. `reason` is from a closed
  set (`stop_reasons/0`); `detail` sub-codes `:ambiguous` and `:unsupported`
  (`details/0`) and is `nil` for the rest. Both are codes, never words, so
  what the matcher refuses can be counted without keeping what was said.
  `about` lists the controls the stop concerns, as the reviewed policy names
  them (`ComputerTask.Choice.subject/1`), so the question asked back can name
  them; it is empty when no control is concerned.

  Beyond the design's two stop reasons: `:too_long` (over 512 bytes, refused
  intact), `:too_many_choices` (more than 24 offered), `:too_many_goals`
  (more than four: a limit of the contract, counted apart from the language
  it cannot read) and `:nothing_to_do` (no control named and no state asked).
  """

  alias FermixCore.ComputerTask.Choice
  alias FermixCore.ComputerTask.Operation
  alias FermixCore.ComputerTask.Plan

  @max_bytes 512
  @apostrophes ["'", "’", "ʼ", "`"]
  @marks [",", ";", ".", ":", "!", "?"]
  @token ~r/(?<word>[\p{L}\p{M}\p{N}]+)|(?<other>\S)/u

  # Words that end a clause, beside the marks.
  @separators ~w(and then but)
  # Words that carry neither a control nor a state.
  @joining ~w(also too the do turn switch set to can could would you just back again now)
  @fillers ~w(um uh erm okay ok alright hey thanks thank please)
  @role_nouns ~w(checkbox checkboxes box boxes option options setting settings section sections row rows)
  @negations ~w(not no never dont doesnt didnt cant cannot couldnt wont wouldnt shouldnt isnt arent
                wasnt werent hasnt havent hadnt mustnt neednt aint neither nor without except)
  @references ~w(it its them they their that this those these one ones other others another both
                 all every everything each either rest same former latter)
  # Words that make a change depend on something else: "Turn on Grid if Guides is off".
  @conditions ~w(if when unless until while once)
  # Words that put a section after a name: "Previews in Shared".
  @qualifiers ~w(in under inside within)
  # What a polite request opens with, after any fillers ("please" is one):
  # "Okay, can you turn on Grid?" is a command.
  @openers [~w(can you), ~w(could you), ~w(would you), ~w(will you), ~w(can we)]
  # Words a finished request never ends on.
  @dangling ~w(and then but the to turn switch set also)
  # State words that bind to the nearest control; every other one is a verb.
  @particles ~w(on off)
  # Words after which "on" or "off" is part of a verb: "turn on Grid".
  @phrasal ~w(turn switch set)
  @state_words Operation.state_words()
  @joining_words @joining ++ @fillers ++ @role_nouns
  @vocabulary Enum.uniq(
                @separators ++
                  @joining_words ++
                  @negations ++
                  @references ++
                  @conditions ++ @qualifiers ++ List.flatten(@openers) ++ @state_words
              )

  @stop_reasons [
    :ambiguous,
    :unsupported,
    :too_long,
    :too_many_choices,
    :too_many_goals,
    :nothing_to_do
  ]

  @details %{
    ambiguous: [
      :question,
      :truncated,
      :negation,
      :pronoun,
      :same_name,
      :overlapping_names,
      :no_control,
      :tie,
      :two_states,
      :no_state,
      :repeated_control
    ],
    unsupported: [:invalid_text, :condition, :leftover_word, :not_shown, :wrong_operation]
  }

  @type stop_reason ::
          :ambiguous
          | :unsupported
          | :too_long
          | :too_many_choices
          | :too_many_goals
          | :nothing_to_do

  @type detail ::
          :question
          | :truncated
          | :negation
          | :pronoun
          | :same_name
          | :overlapping_names
          | :no_control
          | :tie
          | :two_states
          | :no_state
          | :repeated_control
          | :invalid_text
          | :condition
          | :leftover_word
          | :not_shown
          | :wrong_operation

  @type stop :: {:stop, stop_reason(), detail() | nil, [Choice.subject()]}

  @typedoc "A reviewed control the window does not show now (a policy control)."
  @type unseen :: %{
          required(:label) => String.t(),
          required(:path) => [String.t()],
          required(:operation) => Operation.kind(),
          optional(atom()) => term()
        }

  @type token :: String.t() | {:mark, String.t()} | {:symbol, String.t()}

  @typedoc """
  A name said in an instruction (`names/3`): the tokens it covers, `from`
  inclusive and `to` exclusive, and every offered and unseen control it may
  mean.
  """
  @type name :: %{
          from: non_neg_integer(),
          to: pos_integer(),
          choices: [Choice.t()],
          unseen: [unseen()]
        }

  @typedoc "What a token is to the matcher when no name holds it (`kind/1`)."
  @type kind ::
          :question
          | :boundary
          | :leftover
          | :joining
          | :negation
          | :reference
          | :condition
          | :state

  @doc "The longest instruction read, in bytes; a longer one stops as `:too_long`."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc "Every reason the matcher may stop for."
  @spec stop_reasons() :: [stop_reason()]
  def stop_reasons, do: @stop_reasons

  @doc ~s(The words a request may hold that carry nothing: "okay", "please", ….)
  @spec fillers() :: [String.t()]
  def fillers, do: @fillers

  @doc "The details each stop reason that has them may carry; every other carries `nil`."
  @spec details() :: %{stop_reason() => [detail()]}
  def details, do: @details

  @doc """
  Every word the matcher gives a meaning of its own (state words, clause
  ends, joining words, fillers, role nouns, negations, references, condition
  words and section qualifiers). A reviewed label made only of these could never be
  told from an instruction (`ComputerTask.SurfacePolicy.validate/1`).
  """
  @spec vocabulary() :: [String.t()]
  def vocabulary, do: @vocabulary

  @doc """
  The tokens a text is read as, the same for an instruction and a label.
  Two marks are read as a label is said, not as it is printed: "&" is the
  word "and", and a colon the text ends on ("Comments:") is not read.
  Raises `ArgumentError` on text that is not UTF-8.
  """
  @spec tokens(String.t()) :: [token()]
  def tokens(text) when is_binary(text) do
    unless String.valid?(text), do: raise(ArgumentError, "tokens/1 needs UTF-8 text")

    folded =
      text
      |> String.replace(@apostrophes, "")
      |> :string.casefold()
      |> :unicode.characters_to_nfc_binary()

    @token |> Regex.scan(folded, capture: :all_names) |> Enum.map(&token/1) |> unprinted()
  end

  defp unprinted(tokens) do
    case List.last(tokens) do
      {:mark, ":"} -> Enum.drop(tokens, -1)
      _said -> tokens
    end
  end

  @doc """
  The plan `instruction` asks for over `choices`, or why there is none.
  `unseen` are the reviewed controls the window does not show now
  (`ComputerTask.Choice.unoffered/2`).
  """
  @spec match(String.t(), [Choice.t()], [unseen()]) :: {:ok, Plan.t()} | stop()
  def match(instruction, choices, unseen)
      when is_binary(instruction) and is_list(choices) and is_list(unseen) do
    cond do
      byte_size(instruction) > @max_bytes -> stop(:too_long)
      not String.valid?(instruction) -> stop(:unsupported, :invalid_text)
      length(choices) > Choice.max_choices() -> stop(:too_many_choices)
      true -> instruction |> tokens() |> read(choices, unseen)
    end
  end

  defp stop(reason, detail \\ nil, about \\ []), do: {:stop, reason, detail, about}

  # Named-capture order is alphabetical: "other", then "word".
  defp token(["", word]), do: word
  defp token(["&", ""]), do: "and"
  defp token([other, ""]) when other in @marks, do: {:mark, other}
  defp token([other, ""]), do: {:symbol, other}

  @doc """
  The stop no reader may plan past, whoever reads the words: a question
  (a question mark outside every name, unless a polite opener begins the
  request), then a condition ("if", "when", …), then a negation, then a
  pronoun or other reference ("it", "the other one", "everything"), each
  outside every name, by the rules `match/3` reads them by and in its order;
  `nil` when there is none. The planner model is never asked to read any of
  them.
  """
  @spec stop_before_planning(String.t(), [Choice.t()], [unseen()]) :: stop() | nil
  def stop_before_planning(instruction, choices, unseen)
      when is_binary(instruction) and is_list(choices) and is_list(unseen) do
    tokens = tokens(instruction)
    rest = rest(tokens, names(tokens, choices, unseen))
    kinds = MapSet.new(rest, fn {token, _at} -> kind(token) end)

    cond do
      :question in kinds -> stop(:ambiguous, :question)
      :condition in kinds -> stop(:unsupported, :condition)
      :negation in kinds -> stop(:ambiguous, :negation)
      :reference in kinds -> stop(:ambiguous, :pronoun)
      true -> nil
    end
  end

  defp read(tokens, choices, unseen) do
    names = names(tokens, choices, unseen)
    rest = rest(tokens, names)

    case refusal(tokens, names, rest) do
      nil -> names |> clauses(rest) |> read_clauses(choices, stated(tokens, names))
      refused -> refused
    end
  end

  # Where each name whose own words hold a state word or "turn", "switch" or
  # "set" starts: "show hidden files", "Set alarm", or "show options Borders"
  # with the section said before the box.
  defp stated(tokens, names) do
    for name <- names,
        tokens |> Enum.slice(name.from, name.to - name.from) |> Enum.any?(&verb_word?/1),
        into: MapSet.new(),
        do: name.from
  end

  defp verb_word?(token), do: token in @state_words or token in @phrasal

  # --- refusals before any binding ----------------------------------------------

  defp refusal(tokens, names, rest) do
    kinds = MapSet.new(rest, fn {token, _at} -> kind(token) end)

    cond do
      :question in kinds -> stop(:ambiguous, :question)
      dangling?(tokens, rest) -> stop(:ambiguous, :truncated)
      :condition in kinds -> stop(:unsupported, :condition)
      :leftover in kinds -> stop(:unsupported, :leftover_word)
      true -> unclear(kinds, names)
    end
  end

  defp unclear(kinds, names) do
    hidden = Enum.find(names, &(&1.choices == []))
    shared = Enum.find(names, &(length(&1.choices) + length(&1.unseen) > 1))

    cond do
      hidden -> stop(:unsupported, :not_shown, subjects(hidden.unseen))
      :negation in kinds -> stop(:ambiguous, :negation)
      :reference in kinds -> stop(:ambiguous, :pronoun)
      shared -> stop(:ambiguous, :same_name, subjects(shared.choices ++ shared.unseen))
      overlapping?(names) -> stop(:ambiguous, :overlapping_names)
      true -> nil
    end
  end

  # The last word, fillers aside, is no name's and needs another after it.
  defp dangling?(tokens, rest) do
    last =
      tokens
      |> Enum.with_index()
      |> Enum.reverse()
      |> Enum.find(fn {token, _at} -> is_binary(token) and token not in @fillers end)

    last != nil and last in rest and elem(last, 0) in @dangling
  end

  @doc """
  What `token` is to the matcher when no name holds it: a question mark, a
  clause end (`:boundary`: any other mark, "and", "then", "but"), a joining
  word, a negation, a reference, a condition word, a state word, or anything
  else (`:leftover`). The planner model's check reads clauses and negations by it.
  """
  @spec kind(token()) :: kind()
  def kind({:mark, "?"}), do: :question
  def kind({:mark, _mark}), do: :boundary
  def kind({:symbol, _symbol}), do: :leftover
  def kind(word) when word in @separators, do: :boundary
  def kind(word) when word in @joining_words, do: :joining
  def kind(word) when word in @negations, do: :negation
  def kind(word) when word in @references, do: :reference
  def kind(word) when word in @conditions, do: :condition
  def kind(word) when word in @state_words, do: :state
  def kind(word) when is_binary(word), do: :leftover

  # --- names --------------------------------------------------------------------

  @doc """
  The names said in `tokens` (an instruction's, `tokens/1`), by the rules
  `match/3` reads them by: each offered or unseen label said, consecutive and
  exact; a name more than one control answers narrowed by a section said next
  to it, whose words become part of the name; and a label inside a longer
  one counted for the longer one only. In no particular order.
  """
  @spec names([token()], [Choice.t()], [unseen()]) :: [name()]
  def names(tokens, choices, unseen)
      when is_list(tokens) and is_list(choices) and is_list(unseen) do
    (Enum.map(choices, &{:choice, &1}) ++ Enum.map(unseen, &{:unseen, &1}))
    |> Enum.group_by(fn {_kind, control} -> tokens(control.label) end)
    |> Enum.reject(fn {label, _members} -> label == [] end)
    |> Enum.flat_map(fn {label, members} -> occurrences(tokens, label, members) end)
    |> Enum.map(&qualified(&1, tokens))
    |> outermost()
  end

  defp occurrences(tokens, label, members) do
    size = length(label)
    choices = for {:choice, control} <- members, do: control
    unseen = for {:unseen, control} <- members, do: control

    tokens
    |> Enum.chunk_every(size, 1, :discard)
    |> Enum.with_index()
    |> Enum.filter(fn {chunk, _at} -> chunk == label end)
    |> Enum.map(fn {_chunk, at} ->
      %{from: at, to: at + size, choices: choices, unseen: unseen}
    end)
  end

  # A name more than one control answers, narrowed to the controls whose own
  # path holds a section said next to it. The section's words become part of
  # the name, so they are never left over.
  defp qualified(%{choices: choices, unseen: unseen} = name, tokens)
       when length(choices) + length(unseen) > 1 do
    members = Enum.map(choices, &{:choice, &1}) ++ Enum.map(unseen, &{:unseen, &1})

    found =
      for {_kind, control} = member <- members,
          section <- control.path,
          span <- qualifier_spans(name, tokens(section), tokens, member),
          do: span

    if found == [], do: name, else: narrowed(name, found)
  end

  defp qualified(name, _tokens), do: name

  defp qualifier_spans(name, section, tokens, member),
    do: for({from, to} <- qualified_spans(tokens, name, section), do: {member, from, to})

  @doc """
  Where a section (its tokens) is said next to the name at `name`, by the
  rule that tells two controls of one name apart: right before the name
  ("Shared Previews"), or after it with "in", "under", "inside" or "within"
  and an optional "the" ("Previews in the Shared"). Each is the span the name
  and the section cover together; `[]` when the section is said at neither.
  """
  @spec qualified_spans([token()], %{from: non_neg_integer(), to: pos_integer()}, [token()]) ::
          [{non_neg_integer(), pos_integer()}]
  def qualified_spans(_tokens, _name, []), do: []

  def qualified_spans(tokens, %{from: from, to: to}, section)
      when is_list(tokens) and is_list(section) do
    size = length(section)

    before =
      if from >= size and Enum.slice(tokens, from - size, size) == section,
        do: [{from - size, to}],
        else: []

    case after_qualifier(to, section, tokens) do
      nil -> before
      at -> before ++ [{from, at}]
    end
  end

  # Where a section said after the name ends: "in", "under", … then an
  # optional "the", then the section's words.
  defp after_qualifier(to, section, tokens) do
    size = length(section)

    cond do
      Enum.at(tokens, to) not in @qualifiers ->
        nil

      Enum.slice(tokens, to + 1, size) == section ->
        to + 1 + size

      Enum.at(tokens, to + 1) == "the" and Enum.slice(tokens, to + 2, size) == section ->
        to + 2 + size

      true ->
        nil
    end
  end

  defp narrowed(name, found) do
    %{
      name
      | from: found |> Enum.map(&elem(&1, 1)) |> Enum.min(),
        to: found |> Enum.map(&elem(&1, 2)) |> Enum.max(),
        choices: Enum.uniq(for {{:choice, control}, _from, _to} <- found, do: control),
        unseen: Enum.uniq(for {{:unseen, control}, _from, _to} <- found, do: control)
    }
  end

  # A label inside a longer one counts for the longer one only.
  defp outermost(names),
    do: Enum.reject(names, fn name -> Enum.any?(names, &holds?(&1, name)) end)

  defp holds?(outer, inner) do
    outer.from <= inner.from and inner.to <= outer.to and
      outer.to - outer.from > inner.to - inner.from
  end

  defp overlapping?(names) do
    names
    |> Enum.sort_by(& &1.from)
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.any?(fn [first, second] -> second.from < first.to end)
  end

  @doc """
  The tokens of `tokens` (an instruction's, `tokens/1`) that no name among
  `names` (`names/3`) holds, each with its position, as `match/3` reads them:
  a polite opener that begins the request is dropped, since it carries
  nothing, and each question mark after it reads as a full stop.
  """
  @spec rest([token()], [name()]) :: [{token(), non_neg_integer()}]
  def rest(tokens, names) when is_list(tokens) and is_list(names),
    do: tokens |> unnamed(names) |> polite()

  defp unnamed(tokens, names) do
    named = MapSet.new(for name <- names, at <- name.from..(name.to - 1)//1, do: at)
    tokens |> Enum.with_index() |> Enum.reject(fn {_token, at} -> MapSet.member?(named, at) end)
  end

  # A request whose first words, fillers and commas aside, are a polite opener,
  # none of them a name, is a command: the opener carries nothing, and each
  # question mark ends a clause as a full stop does. Positions are compared, so
  # a name anywhere before the opener keeps the request a question.
  defp polite(rest) do
    {lead, after_lead} = Enum.split_while(rest, &lead_in?/1)
    starts? = &(Enum.take(after_lead, length(&1)) == Enum.with_index(&1, length(lead)))

    case Enum.find(@openers, starts?) do
      nil ->
        rest

      opener ->
        lead ++ (after_lead |> Enum.drop(length(opener)) |> Enum.map(&question_as_full_stop/1))
    end
  end

  defp lead_in?({token, _at}), do: token in @fillers or token == {:mark, ","}

  defp question_as_full_stop({{:mark, "?"}, at}), do: {{:mark, "."}, at}
  defp question_as_full_stop(other), do: other

  # --- clauses and states -------------------------------------------------------

  # Names, state words and "turn", "switch" or "set" by position, split where
  # a clause ends, each clause with the clause ends said just before it.
  defp clauses(names, rest) do
    previous = Map.new(rest, fn {token, at} -> {at + 1, token} end)

    states =
      for {word, at} <- rest,
          kind(word) == :state,
          do: {at, {:state, word, binding(word, previous[at])}}

    phrasal = for {word, at} <- rest, word in @phrasal, do: {at, :phrasal}
    ends = for {token, at} <- rest, kind(token) == :boundary, do: {at, {:end, token}}
    named = for name <- names, do: {name.from, {:name, name}}

    (states ++ phrasal ++ ends ++ named)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.chunk_by(&match?({_at, {:end, _token}}, &1))
    |> Enum.map_reduce([], &joined/2)
    |> elem(0)
    |> Enum.reject(&is_nil/1)
  end

  defp joined([{_at, {:end, _token}} | _rest] = ends, _before),
    do: {nil, for({_at, {:end, token}} <- ends, do: token)}

  defp joined(clause, before), do: {{before, clause}, []}

  defp binding(word, previous) when word in @particles and previous not in @phrasal, do: :nearest
  defp binding(_word, _previous), do: :forward

  @doc """
  The name the state word `word`, at position `at`, binds to among `names`,
  the names of its clause, by the rule `match/3` binds by: a verb, or "on" or
  "off" right after `previous` "turn", "switch" or "set", binds to the next
  name; a bare "on" or "off" to the nearest, counted in words, and halfway
  between two is `:tie`. `:none` when no name is there. `previous` is the
  token before the word when no name holds it, else `nil`.
  """
  @spec bound_name([name()], non_neg_integer(), String.t(), token() | nil) ::
          name() | :none | :tie
  def bound_name(names, at, word, previous)
      when is_list(names) and is_integer(at) and is_binary(word) do
    names |> Enum.sort_by(& &1.from) |> target(at, binding(word, previous))
  end

  defp read_clauses(clauses, choices, stated) do
    nexts = Enum.drop(clauses, 1) ++ [nil]
    {bound, _carried} = clauses |> Enum.zip(nexts) |> Enum.map_reduce(nil, &bind(&1, &2, stated))

    goals =
      bound
      |> Enum.flat_map(& &1.pairs)
      |> Enum.sort_by(fn {name, _word} -> name.from end)
      |> Enum.map(&goal/1)

    case Enum.find(goals, &match?({:error, _choice}, &1)) do
      {:error, choice} -> stop(:unsupported, :wrong_operation, subjects([choice]))
      nil -> clause_issue(bound) || planned(goals, choices)
    end
  end

  # Each state word with its control, in the order the states were said, and
  # what the clause left unclear; and the verb the next clause may share.
  defp bind({{before, clause}, next}, carried, stated) do
    names = for {_at, {:name, name}} <- clause, do: name
    states = for {at, {:state, word, mode}} <- clause, do: {at, word, mode}
    shared = shared_verb(carried, {before, clause, names, states}, next, stated)

    targets =
      case shared do
        {word, _kinds} -> [{hd(names), word}]
        nil -> for {at, word, mode} <- states, do: {target(names, at, mode), word}
      end

    pairs = for {%{} = name, word} <- targets, do: {name, word}
    reached = for {name, _word} <- pairs, do: name.from
    counts = Enum.frequencies_by(pairs, fn {name, _word} -> name.from end)

    bound = %{
      pairs: pairs,
      no_control: Enum.any?(targets, &match?({:none, _word}, &1)),
      tie: Enum.any?(targets, &match?({:tie, _word}, &1)),
      crossed: reached != Enum.sort(reached),
      two_states: Enum.filter(names, &(Map.get(counts, &1.from, 0) > 1)),
      no_state: Enum.filter(names, &(Map.get(counts, &1.from, 0) == 0))
    }

    {bound, shared || carried_verb(states, targets, clause)}
  end

  # A clause that names one control and says no state word and no "turn",
  # "switch" or "set" of its own, joined to the clause before by "and" alone
  # (a comma may come with it), takes the verb that clause said or took, when
  # the control is of the kind the verb reached, the words said for it hold no
  # state word and no "turn", "switch" or "set" (which may be the owner's own
  # verb: "show hidden files", "set alarm") and the clause after holds no bare
  # "on" or "off": "open Comments and Preview" opens both.
  defp shared_verb(nil, _clause, _next, _stated), do: nil

  defp shared_verb({_word, kinds} = carried, {before, clause, [name], []}, next, stated) do
    joined? = Enum.reject(before, &(&1 == {:mark, ","})) == ["and"]
    own_verb? = Enum.any?(clause, &match?({_at, :phrasal}, &1))
    fits? = kinds(name) == kinds and name.from not in stated
    if joined? and fits? and not own_verb? and not reaches_back?(next), do: carried
  end

  defp shared_verb(_carried, _clause, _next, _stated), do: nil

  defp reaches_back?(nil), do: false

  defp reaches_back?({_before, clause}),
    do: Enum.any?(clause, &match?({_at, {:state, _word, :nearest}}, &1))

  # A clause's one state word with the kinds of control it reached, when it is
  # a verb that binds forward, reached a control, and any "turn", "switch" or
  # "set" in the clause is its own, right before it; a bare "on" or "off", two
  # state words, a verb that reached nothing or a stray "turn" carry nothing.
  defp carried_verb([{at, word, :forward}], [{%{} = name, word}], clause) do
    phrasal = for {p, :phrasal} <- clause, do: p
    if Enum.all?(phrasal, &(&1 == at - 1)), do: {word, kinds(name)}
  end

  defp carried_verb(_states, _targets, _clause), do: nil

  defp kinds(name),
    do: (name.choices ++ name.unseen) |> Enum.map(& &1.operation) |> Enum.uniq() |> Enum.sort()

  # Names come in the order they were said, so the first after a verb is the
  # one it opens, shows or turns on.
  defp target(names, at, :forward) do
    case Enum.find(names, &(&1.from > at)) do
      nil -> :none
      name -> name
    end
  end

  defp target([], _at, :nearest), do: :none

  defp target(names, at, :nearest) do
    {_distance, nearest} = names |> Enum.group_by(&distance(&1, at)) |> Enum.min_by(&elem(&1, 0))

    case nearest do
      [name] -> name
      _tied -> :tie
    end
  end

  defp distance(%{from: from}, at) when at < from, do: from - at
  defp distance(%{to: to}, at), do: at - to + 1

  defp clause_issue(bound) do
    two_states = Enum.flat_map(bound, & &1.two_states)
    no_state = Enum.flat_map(bound, & &1.no_state)

    cond do
      Enum.any?(bound, & &1.no_control) -> stop(:ambiguous, :no_control)
      Enum.any?(bound, & &1.tie) -> stop(:ambiguous, :tie)
      two_states != [] -> stop(:ambiguous, :two_states, name_subjects(two_states))
      no_state != [] -> stop(:ambiguous, :no_state, name_subjects(no_state))
      Enum.any?(bound, & &1.crossed) -> stop(:ambiguous, :tie)
      true -> nil
    end
  end

  defp goal({%{choices: [choice]}, word}) do
    case Operation.state_for(choice.operation, word) do
      {:ok, state} -> %{id: choice.id, state: state}
      :error -> {:error, choice}
    end
  end

  defp planned(goals, choices) do
    by_id = Choice.by_id(choices)
    repeated = for {id, count} <- Enum.frequencies_by(goals, & &1.id), count > 1, do: by_id[id]

    cond do
      goals == [] -> stop(:nothing_to_do)
      repeated != [] -> stop(:ambiguous, :repeated_control, subjects(repeated))
      length(goals) > Plan.max_goals() -> stop(:too_many_goals)
      true -> {:ok, %Plan{goals: sections_first(goals, choices)}}
    end
  end

  @doc """
  `goals` in the order the matcher plans them: a section's goal moves to just
  before the first goal inside it, and every other keeps its place. A goal
  whose id is not offered keeps its place, and so does a goal said twice, for
  the validator to refuse.
  """
  @spec sections_first([goal], [Choice.t()]) :: [goal]
        when goal: %{required(:id) => Choice.id(), optional(atom()) => term()}
  def sections_first(goals, choices) when is_list(goals) and is_list(choices) do
    by_id = Choice.by_id(choices)
    indexed = Enum.with_index(goals)
    first = indexed |> Enum.reverse() |> Map.new(fn {goal, _at} = item -> {goal.id, item} end)

    indexed
    |> Enum.flat_map(fn {goal, _at} = item ->
      List.wrap(first[parent(by_id[goal.id])]) ++ [item]
    end)
    |> Enum.uniq()
    |> Enum.map(&elem(&1, 0))
  end

  defp parent(%Choice{parent: parent}), do: parent
  defp parent(nil), do: nil

  defp name_subjects(names), do: names |> Enum.flat_map(& &1.choices) |> Enum.uniq() |> subjects()

  defp subjects(controls), do: Enum.map(controls, &Choice.subject/1)
end
