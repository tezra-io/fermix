defmodule FermixCore.ComputerTask.MatcherTest do
  @moduledoc """
  The matcher of M119 section 05, "How the matcher reads a command": names by
  whole label, a short table of state words per operation (a verb binds to the
  next named control, "on" and "off" to the nearest), nothing left over, and
  no guessing. Pure: every window here is a list of choices built by hand.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias FermixCore.ComputerTask.Choice
  alias FermixCore.ComputerTask.Matcher
  alias FermixCore.ComputerTask.Operation
  alias FermixCore.ComputerTask.Plan

  @window "Sketch Board"

  # The worked request's window: Layout closed, so its three checkboxes are
  # offered as what should appear once it opens.
  defp window do
    [
      choice(1, "Layout", :disclosure),
      choice(2, "Grid", :toggle, parent: 1, evidence: :expected),
      choice(3, "Guides", :toggle, parent: 1, evidence: :expected),
      choice(4, "Rulers", :toggle, parent: 1, evidence: :expected),
      choice(5, "Sidebar", :toggle),
      choice(6, "Previews", :toggle, path: [@window, "Personal"]),
      choice(7, "Previews", :toggle, path: [@window, "Shared"])
    ]
  end

  defp choice(id, label, operation, opts \\ []) do
    %Choice{
      id: id,
      role: hd(Operation.roles(operation)),
      label: label,
      path: Keyword.get(opts, :path, [@window]),
      operation: operation,
      states: Operation.states(operation),
      parent: Keyword.get(opts, :parent),
      evidence: Keyword.get(opts, :evidence, :present)
    }
  end

  # A reviewed control the window does not show now.
  defp unseen(label, path, operation \\ :toggle),
    do: %{
      role: hd(Operation.roles(operation)),
      label: label,
      path: path,
      operation: operation,
      parent: nil
    }

  defp subject(label, section, operation \\ :toggle),
    do: %{label: label, section: section, operation: operation}

  defp goals(pairs),
    do: {:ok, %Plan{goals: Enum.map(pairs, fn {id, state} -> %{id: id, state: state} end)}}

  defp stop(reason, detail \\ nil, about \\ []), do: {:stop, reason, detail, about}

  defp match(instruction, choices \\ window(), unseen \\ []),
    do: Matcher.match(instruction, choices, unseen)

  describe "the worked request" do
    test "open Layout, turn on Grid and show Guides: three goals in the order said" do
      assert match("Open Layout, turn on Grid and show Guides.") ==
               goals([{1, :expanded}, {2, :on}, {3, :on}])
    end

    test "the same words without punctuation or capitals plan the same" do
      assert match("open layout turn on grid and show guides") ==
               goals([{1, :expanded}, {2, :on}, {3, :on}])
    end

    test "a state the window may already show is planned all the same: the matcher reads words" do
      assert match("Turn on Sidebar.") == goals([{5, :on}])
      assert match("Show Layout.") == goals([{1, :expanded}])
    end
  end

  describe "a verb binds to the next named control, on and off to the nearest" do
    test "on or off after its control" do
      assert match("Turn Grid on and Guides off") == goals([{2, :on}, {3, :off}])
      assert match("Grid on, Guides off.") == goals([{2, :on}, {3, :off}])
    end

    test "a verb, or on and off after turn or switch, before its control" do
      assert match("turn on Grid, turn off Guides") == goals([{2, :on}, {3, :off}])
      assert match("hide Rulers") == goals([{4, :off}])
      assert match("switch off Sidebar") == goals([{5, :off}])
    end

    test "verb-led commands with nothing between them" do
      assert match("open layout show grid") == goals([{1, :expanded}, {2, :on}])
      assert match("show Grid hide Guides") == goals([{2, :on}, {3, :off}])
      assert match("enable Grid disable Guides") == goals([{2, :on}, {3, :off}])
      assert match("open layout turn on grid") == goals([{1, :expanded}, {2, :on}])
    end

    test "show and hide read by the control they bind to" do
      assert match("hide Layout and show Sidebar") == goals([{1, :collapsed}, {5, :on}])
    end

    test "a parent's goal goes before its children's, whatever order it was said in" do
      assert match("turn on Grid and open Layout") == goals([{1, :expanded}, {2, :on}])

      assert match("show Guides, turn on Sidebar, then open Layout") ==
               goals([{1, :expanded}, {3, :on}, {5, :on}])
    end

    test "on or off halfway between two controls is not guessed" do
      assert match("Grid on Guides") == stop(:ambiguous, :tie)
      assert match("turn Grid on Guides off") == stop(:ambiguous, :tie)
    end

    test "a verb with no control after it in its clause has no control" do
      assert match("turn on, Grid") == stop(:ambiguous, :no_control)
      assert match("turn on Grid and off") == stop(:ambiguous, :no_control)
      assert match("Layout open") == stop(:ambiguous, :no_control)
    end

    test "a control named with no state of its own is asked for, not given the last state again" do
      assert match("turn on Grid and Guides") ==
               stop(:ambiguous, :no_state, [subject("Guides", @window)])

      assert match("Grid") == stop(:ambiguous, :no_state, [subject("Grid", @window)])
    end

    test "two states for one control in one clause" do
      assert match("show Grid on") == stop(:ambiguous, :two_states, [subject("Grid", @window)])
    end

    test "a state word the control's operation does not have is beyond the contract" do
      assert match("expand Grid") ==
               stop(:unsupported, :wrong_operation, [subject("Grid", @window)])

      assert match("turn Layout on") ==
               stop(:unsupported, :wrong_operation, [subject("Layout", @window, :disclosure)])
    end
  end

  describe "names are whole labels, read the way the policy's labels are" do
    test "a label inside a longer offered label counts for the longer one only" do
      choices = [choice(1, "Grid", :toggle), choice(2, "Snap to Grid", :toggle)]

      assert match("turn on Snap to Grid", choices) == goals([{2, :on}])
      assert match("turn on Grid", choices) == goals([{1, :on}])

      assert match("turn on Snap to Grid and turn off Grid", choices) ==
               goals([{2, :on}, {1, :off}])
    end

    test "case is folded and apostrophes join, in the label and in the words alike" do
      choices = [choice(1, "Owner's notes", :toggle), choice(2, "STRASSE", :toggle)]

      assert match("hide owners notes", choices) == goals([{1, :off}])
      assert match("hide OWNER’S NOTES", choices) == goals([{1, :off}])
      assert match("turn on Straße", choices) == goals([{2, :on}])
    end

    test "a label is named by its own text, marks and symbols included" do
      choices = [choice(1, "A.M. clock", :toggle), choice(2, "Auto-Save", :toggle)]

      assert match("turn on A.M. clock", choices) == goals([{1, :on}])
      assert match("turn on Auto-Save!!!", choices) == goals([{2, :on}])
      assert match("turn on auto save", choices) == stop(:unsupported, :leftover_word)
    end

    test "composed and decomposed letters are one text" do
      choices = [choice(1, "Caf\u00E9 mode", :toggle)]
      assert match("turn on cafe\u0301 mode", choices) == goals([{1, :on}])
    end

    test "a joining or negation word inside a label is part of the name" do
      choices = [choice(1, "No Margins", :toggle), choice(2, "Snap and Align", :toggle)]

      assert match("turn on No Margins", choices) == goals([{1, :on}])
      assert match("turn off snap and align", choices) == goals([{2, :off}])
    end

    test "two labels that overlap without one holding the other are not guessed apart" do
      choices = [choice(1, "Show Grid", :toggle), choice(2, "Grid Lines", :toggle)]

      assert match("turn on show grid lines", choices) == stop(:ambiguous, :overlapping_names)
    end

    test "role nouns and fillers carry nothing" do
      assert match("turn on the Grid checkbox") == goals([{2, :on}])
      assert match("okay open the Layout section") == goals([{1, :expanded}])
      assert match("um, hey, show Sidebar please, thanks") == goals([{5, :on}])
      assert match("turn off Sidebar, thank you") == goals([{5, :off}])
    end

    test "check is not a state word" do
      assert match("check Grid") == stop(:unsupported, :leftover_word)
    end
  end

  describe "one name, two controls" do
    test "a section from a control's own path, said next to its name, picks it" do
      assert match("turn on Shared Previews") == goals([{7, :on}])
      assert match("turn on Previews in Shared") == goals([{7, :on}])
      assert match("turn on Previews under Personal") == goals([{6, :on}])
      assert match("turn off the Previews in the Shared section") == goals([{7, :off}])
    end

    test "without a section that picks one, the owner is asked, and told the sections" do
      both = [subject("Previews", "Personal"), subject("Previews", "Shared")]

      assert match("turn on Previews") == stop(:ambiguous, :same_name, both)
      assert match("turn on Previews in Sketch Board") == stop(:ambiguous, :same_name, both)
    end

    test "a section no control of that name sits in is a word left over" do
      assert match("turn on Previews in Layout") == stop(:unsupported, :leftover_word)
    end

    test "a section after a name one control holds is a word left over" do
      assert match("turn on Grid in Layout") == stop(:unsupported, :leftover_word)
    end

    test "a twin the window does not show keeps the name a question" do
      choices = Enum.reject(window(), &(&1.id == 6))
      personal = unseen("Previews", [@window, "Personal"])

      assert match("turn on Previews", choices, [personal]) ==
               stop(:ambiguous, :same_name, [
                 subject("Previews", "Shared"),
                 subject("Previews", "Personal")
               ])

      assert match("turn on Shared Previews", choices, [personal]) == goals([{7, :on}])

      assert match("turn on Personal Previews", choices, [personal]) ==
               stop(:unsupported, :not_shown, [subject("Previews", "Personal")])
    end
  end

  describe "nothing left over" do
    test "a mixed request is refused whole, before any change" do
      assert match("Enable Grid and send the file to Jo.") == stop(:unsupported, :leftover_word)
    end

    test "a word the recognizer got wrong fits nothing" do
      assert match("Turn on greed.") == stop(:unsupported, :leftover_word)
      assert match("Open Lay out.") == stop(:unsupported, :leftover_word)
    end

    test "a singular or plural of a label is not the label" do
      assert match("turn off the ruler") == stop(:unsupported, :leftover_word)
      assert match("turn on Grids") == stop(:unsupported, :leftover_word)
    end

    test "a symbol is never dropped" do
      assert match("turn on Grid ≠") == stop(:unsupported, :leftover_word)
      assert match("turn on Grid & Guides") == stop(:unsupported, :leftover_word)
    end

    test "a reviewed control the window does not show now is named, and not shown" do
      choices = Enum.reject(window(), &(&1.id == 4))
      rulers = unseen("Rulers", [@window, "Layout"])

      assert match("turn on Rulers", choices, [rulers]) ==
               stop(:unsupported, :not_shown, [subject("Rulers", "Layout")])
    end

    test "joining and polite words are allowed" do
      assert match("Could you please just turn the Grid back on now.") == goals([{2, :on}])
      assert match("Do switch Sidebar off too.") == goals([{5, :off}])
    end

    test "a word left over outranks a question: no point asking which, when part cannot be done" do
      assert match("send it to Jo") == stop(:unsupported, :leftover_word)
      assert match("don't email the Grid") == stop(:unsupported, :leftover_word)
    end
  end

  describe "no guessing" do
    test "a pronoun, or the other one" do
      assert match("turn it on") == stop(:ambiguous, :pronoun)
      assert match("hide them") == stop(:ambiguous, :pronoun)
      assert match("turn on Grid and turn that off") == stop(:ambiguous, :pronoun)
      assert match("Turn off the other one.") == stop(:ambiguous, :pronoun)
      assert match("turn on both Previews") == stop(:ambiguous, :pronoun)
    end

    test "a negation, contracted or not" do
      assert match("Do not turn on Grid.") == stop(:ambiguous, :negation)
      assert match("don't show Guides") == stop(:ambiguous, :negation)
      assert match("don’t show Guides") == stop(:ambiguous, :negation)
      assert match("turn everything on except Grid") == stop(:ambiguous, :negation)

      for contracted <- ["couldn't", "isn't", "wouldn't", "shouldn't", "won't", "can't"] do
        assert match("you #{contracted} turn on Grid") == stop(:ambiguous, :negation), contracted
      end
    end

    test "the same control asked twice" do
      grid = [subject("Grid", @window)]
      assert match("turn on Grid, turn Grid on") == stop(:ambiguous, :repeated_control, grid)

      assert match("open Layout and close Layout") ==
               stop(:ambiguous, :repeated_control, [subject("Layout", @window, :disclosure)])
    end

    test "a question is not a command" do
      assert match("Grid on?") == stop(:ambiguous, :question)
      assert match("is Grid on?") == stop(:ambiguous, :question)
      assert match("Is the Sidebar off? Turn on Grid.") == stop(:ambiguous, :question)
    end

    test "a request that opens politely is a command, and its question mark ends a clause" do
      openers =
        ["Can you", "Could you", "Would you", "Will you", "Can we"] ++
          ["Please can you", "Please could you"]

      for opener <- openers do
        assert match("#{opener} turn on Grid?") == goals([{2, :on}]), opener
      end

      assert match("Could you open Layout?") == goals([{1, :expanded}])
      assert match("can you please turn on Grid") == goals([{2, :on}])
      assert match("Can you turn on Grid? And hide Sidebar?") == goals([{2, :on}, {5, :off}])
    end

    test "fillers may come before the opener, nothing else may" do
      assert match("Okay, can you turn on Grid?") == goals([{2, :on}])
      assert match("Hey, could you open Layout?") == goals([{1, :expanded}])
      assert match("Um, okay, would you turn on Grid?") == goals([{2, :on}])

      assert match("Grid on, can you?") == stop(:ambiguous, :question)
      assert match("Turn on Grid, will you") == stop(:unsupported, :leftover_word)
    end

    test "a polite opener changes nothing else: cut-off speech and leftover words still stop" do
      assert match("Can you turn on Grid and?") == stop(:ambiguous, :truncated)
      assert match("Can you tell me if Grid is on?") == stop(:unsupported, :leftover_word)
    end

    test "speech cut off after a joining word" do
      for cut <-
            ["Turn on Grid and", "Turn on Grid but", "Turn on Grid and then", "Turn on the"] ++
              ["turn on Grid and, um", "Set Grid to"] do
        assert match(cut) == stop(:ambiguous, :truncated), cut
      end

      assert match("turn on Grid too") == goals([{2, :on}])
    end
  end

  describe "limits, refused intact" do
    test "an instruction of 512 bytes is read; one byte more is not" do
      at_limit = "turn on Grid" <> String.duplicate(" please", 71) <> "   "
      assert byte_size(at_limit) == 512
      assert match(at_limit) == goals([{2, :on}])

      assert match(at_limit <> " ") == stop(:too_long)
    end

    test "the limit counts bytes, not characters" do
      long = String.duplicate("ü", 257)
      assert String.length(long) < 512 and byte_size(long) > 512
      assert match(long) == stop(:too_long)
    end

    test "text that is not UTF-8 is not read" do
      assert match(<<0xFF, 0xFE, "grid">>) == stop(:unsupported, :invalid_text)
    end

    test "24 choices are read; 25 are refused before a word is" do
      many = for id <- 1..25, do: choice(id, "Option #{id}", :toggle)

      assert match("turn on Option 3", Enum.take(many, 24)) == goals([{3, :on}])
      assert match("turn on Option 3", many) == stop(:too_many_choices)
    end

    test "four goals are a plan; five are not" do
      assert match("open Layout, turn on Grid, Guides on and Rulers off") ==
               goals([{1, :expanded}, {2, :on}, {3, :on}, {4, :off}])

      assert match("open Layout, turn on Grid, Guides on, Rulers off and hide Sidebar") ==
               stop(:too_many_goals)
    end

    test "nothing named and nothing asked is nothing to do" do
      assert match("") == stop(:nothing_to_do)
      assert match("  please, now.  ") == stop(:nothing_to_do)
    end
  end

  describe "the closed sets" do
    test "every stop reason, and the details two of them carry" do
      assert Matcher.stop_reasons() ==
               [
                 :ambiguous,
                 :unsupported,
                 :too_long,
                 :too_many_choices,
                 :too_many_goals,
                 :nothing_to_do
               ]

      assert Map.keys(Matcher.details()) |> Enum.sort() == [:ambiguous, :unsupported]

      assert Enum.sort(Matcher.details().ambiguous) ==
               Enum.sort(
                 ~w(question truncated negation pronoun same_name overlapping_names no_control tie
                    two_states no_state repeated_control)a
               )

      assert Enum.sort(Matcher.details().unsupported) ==
               Enum.sort(~w(invalid_text leftover_word not_shown wrong_operation)a)
    end

    test "the vocabulary holds every word the matcher gives a meaning of its own" do
      vocabulary = Matcher.vocabulary()

      for word <-
            Operation.state_words() ++
              ~w(and then the turn please um checkbox it other not dont in under will we) do
        assert word in vocabulary, word
      end

      refute "check" in vocabulary
      refute "grid" in vocabulary
    end

    test "tokens: words folded, clause marks and symbols kept apart, apostrophes joined" do
      assert Matcher.tokens("Don't TURN on A.M. clock? ≠") ==
               [
                 "dont",
                 "turn",
                 "on",
                 "a",
                 {:mark, "."},
                 "m",
                 {:mark, "."},
                 "clock",
                 {:mark, "?"},
                 {:symbol, "≠"}
               ]
    end
  end

  describe "properties" do
    @vocabulary ~w(open close show hide turn on off and then the please Layout Grid Guides Rulers Sidebar) ++
                  [","]

    property "an instruction with a word left over never yields a plan" do
      check all(
              words <- list_of(member_of(@vocabulary), max_length: 12),
              stray <- stray_word(),
              at <- integer(0..length(words))
            ) do
        instruction = words |> List.insert_at(at, stray) |> Enum.join(" ")

        assert match(instruction) in [
                 stop(:unsupported, :leftover_word),
                 stop(:ambiguous, :truncated)
               ],
               instruction
      end
    end

    property "a plan the matcher makes is only ever refused for a section still to open" do
      check all(words <- list_of(member_of(@vocabulary), min_length: 1, max_length: 12)) do
        instruction = Enum.join(words, " ")

        case match(instruction) do
          {:ok, plan} ->
            assert match?(:ok, Plan.validate(plan, window())) or
                     match?(
                       {:error, :unprovable_path, _detail, _about},
                       Plan.validate(plan, window())
                     )

          {:stop, reason, detail, _about} ->
            assert reason in Matcher.stop_reasons()
            assert detail == nil or detail in Map.get(Matcher.details(), reason, [])
        end
      end
    end

    # Every single clause of up to six words over two names, on, off and "the"
    # (the review's exhaustive check), and up to five over two names, the verbs
    # show and hide, on and "the": a plan always pairs the n-th named control
    # with the n-th state word, so no binding ever crosses.
    test "no plan crosses a binding, and none drops a name or a state word" do
      two = [choice(1, "Grid", :toggle), choice(2, "Guides", :toggle)]

      for {alphabet, longest} <- [
            {~w(Grid Guides on off the), 6},
            {~w(Grid Guides show hide on the), 5}
          ],
          words <- sequences(alphabet, longest),
          Enum.count(words, &(&1 == "Grid")) <= 1,
          Enum.count(words, &(&1 == "Guides")) <= 1,
          Enum.count(words, &(&1 == "the")) <= 2,
          instruction = Enum.join(words, " "),
          {:ok, %Plan{goals: goals}} <- [Matcher.match(instruction, two, [])] do
        names = for word <- words, word in ~w(Grid Guides), do: if(word == "Grid", do: 1, else: 2)

        states =
          for word <- words,
              word in ~w(on off show hide),
              do: if(word in ~w(on show), do: :on, else: :off)

        assert Enum.map(goals, &{&1.id, &1.state}) == Enum.zip(names, states), instruction
      end
    end
  end

  # Every sequence of one to `longest` words drawn from the alphabet; the
  # recursion is bounded by `size`, which only falls.
  defp sequences(alphabet, longest), do: Enum.flat_map(1..longest, &sequences_of(alphabet, &1))

  defp sequences_of(_alphabet, 0), do: [[]]

  defp sequences_of(alphabet, size) when size > 0 do
    for words <- sequences_of(alphabet, size - 1), word <- alphabet, do: [word | words]
  end

  # A word no list of the matcher holds and no label of the window spells (none
  # of them starts "zq"), so it can only be left over.
  defp stray_word, do: map(string(?a..?z, max_length: 6), &("zq" <> &1))
end
