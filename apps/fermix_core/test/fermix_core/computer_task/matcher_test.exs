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
      # The window's own text heads every path: a control directly in the
      # window is in no section (`Choice.subject/1`).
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

    # "Hide" would reach over "on" to the second name, and "on" back over
    # "hide" to the first.
    test "two states that would each reach over the other are not guessed" do
      assert match("Grid hide on the option Sidebar") == stop(:ambiguous, :tie)
      assert match("Rulers untick on also checkbox Sidebar") == stop(:ambiguous, :tie)
      assert match("Grid hide off set alright turn Sidebar") == stop(:ambiguous, :tie)
    end

    test "a verb with no control after it in its clause has no control" do
      assert match("turn on, Grid") == stop(:ambiguous, :no_control)
      assert match("turn on Grid and off") == stop(:ambiguous, :no_control)
      assert match("Layout open") == stop(:ambiguous, :no_control)
    end

    test "one verb covers each name joined to its clause by and" do
      assert match("turn on Grid and Guides") == goals([{2, :on}, {3, :on}])
      assert match("Turn off Guides and Rulers.") == goals([{3, :off}, {4, :off}])
      assert match("hide Grid, and Guides and Rulers") == goals([{2, :off}, {3, :off}, {4, :off}])

      assert match("open Layout and show Grid and Guides") ==
               goals([{1, :expanded}, {2, :on}, {3, :on}])
    end

    # No verb to share, a bare on or off, a list said before its verb, two
    # verbs before the and, a clause end other than and, a clause that says
    # turn, switch or set itself, two names after the and, a control of
    # another kind than the one the verb reached, and a bare on or off after
    # the list that may reach back over it.
    test "a control named with no state of its own is asked for otherwise" do
      layout = subject("Layout", nil, :disclosure)

      for {said, about} <- [
            {"Grid", ["Grid"]},
            {"Grid on and Guides", ["Guides"]},
            {"turn Grid and Guides off", ["Grid"]},
            {"show Grid hide Guides and Rulers", ["Rulers"]},
            {"turn on Grid, Guides", ["Guides"]},
            {"turn on Grid and then Guides", ["Guides"]},
            {"turn on Grid. And Guides", ["Guides"]},
            {"turn on Grid and turn Guides", ["Guides"]},
            {"turn on Grid and switch Guides", ["Guides"]},
            {"hide Grid and Guides Rulers", ["Guides", "Rulers"]},
            {"open Layout and Grid", ["Grid"]},
            {"hide Sidebar and Layout", [layout]},
            {"turn on Grid and Guides and Rulers off", ["Guides"]},
            {"turn on Grid turn and Guides", ["Guides"]}
          ] do
        subjects = Enum.map(about, &if(is_binary(&1), do: subject(&1, nil), else: &1))
        assert match(said) == stop(:ambiguous, :no_state, subjects), said
      end
    end

    test "a verb that reached no control carries nothing to the next clause" do
      assert match("open Layout and Grid, Guides on Rulers") == stop(:ambiguous, :tie)
      assert match("open and Grid") == stop(:ambiguous, :no_control)
    end

    # A state word in the name may be the owner's own verb: "show hidden
    # files" may mean turn it on, and "open with" may be speech cut off.
    test "a verb is not carried into a name that holds a state word" do
      files = [choice(1, "Grid", :toggle), choice(2, "Show hidden files", :toggle)]
      sections = [choice(1, "General:", :disclosure), choice(2, "Open with:", :disclosure)]

      assert match("hide Grid and show hidden files", files) ==
               stop(:ambiguous, :no_state, [subject("Show hidden files", nil)])

      assert match("Close General and open with.", sections) ==
               stop(:ambiguous, :no_state, [subject("Open with", nil, :disclosure)])

      # The words said for the name count, a section said before it included.
      options = [
        choice(1, "Grid", :toggle),
        choice(2, "Show options", :disclosure),
        choice(3, "Borders", :toggle, path: [@window, "Show options"], parent: 2),
        choice(4, "Layout", :disclosure),
        choice(5, "Borders", :toggle, path: [@window, "Layout"], parent: 4)
      ]

      assert match("hide Grid and show options Borders", options) ==
               stop(:ambiguous, :no_state, [subject("Borders", "Show options")])

      # So do "turn", "switch" and "set": "and set alarm" may mean switch it on.
      alarm = [choice(1, "Grid", :toggle), choice(2, "Set alarm", :toggle)]

      assert match("turn off Grid and set alarm", alarm) ==
               stop(:ambiguous, :no_state, [subject("Set alarm", nil)])
    end

    test "two states for one control in one clause" do
      assert match("show Grid on") == stop(:ambiguous, :two_states, [subject("Grid", nil)])
    end

    test "a state word the control's operation does not have is beyond the contract" do
      assert match("expand Grid") ==
               stop(:unsupported, :wrong_operation, [subject("Grid", nil)])

      assert match("turn Layout on") ==
               stop(:unsupported, :wrong_operation, [subject("Layout", nil, :disclosure)])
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
      assert match("Alright, turn on Grid.") == goals([{2, :on}])
      assert match("OK, hide Sidebar, thanks.") == goals([{5, :off}])
      assert match("Turn on Grid, that would be great.") == stop(:unsupported, :leftover_word)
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
      assert match("turn on Grid + Guides") == stop(:unsupported, :leftover_word)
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

  describe "a change that depends on something else" do
    test "a condition word outside every name stops the plan, before a word left over" do
      for instruction <- [
            "Turn on Grid if Guides is off.",
            "Turn off Grid when Snapping is on.",
            "Show Sidebar unless Grid is on.",
            "Keep Grid on until I say so.",
            "Hide Guides while Rulers is off.",
            "Once Layout is open, turn on Grid.",
            "If Grid is on, turn it off."
          ] do
        assert match(instruction) == stop(:unsupported, :condition), instruction
      end
    end

    test "condition words alone, around names and states the matcher reads, still stop" do
      assert match("Turn on Grid when Guides on.") == stop(:unsupported, :condition)
      assert match("Turn on Grid once.") == stop(:unsupported, :condition)
    end

    test "a condition word inside a label is part of its name" do
      remind = [choice(8, "Remind me once", :toggle) | window()]

      assert match("Turn on Remind me once.", remind) == goals([{8, :on}])
      assert Matcher.stop_before_planning("Turn on Remind me once.", remind, []) == nil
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
      grid = [subject("Grid", nil)]
      assert match("turn on Grid, turn Grid on") == stop(:ambiguous, :repeated_control, grid)

      assert match("open Layout and close Layout") ==
               stop(:ambiguous, :repeated_control, [subject("Layout", nil, :disclosure)])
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
      assert match("Alright, could you show Sidebar?") == goals([{5, :on}])

      assert match("Grid on, can you?") == stop(:ambiguous, :question)
      assert match("Turn on Grid, will you") == stop(:unsupported, :leftover_word)
    end

    test "a polite opener changes nothing else: cut-off speech and leftover words still stop" do
      assert match("Can you turn on Grid and?") == stop(:ambiguous, :truncated)
      assert match("Can you tell me whether Grid is on?") == stop(:unsupported, :leftover_word)
      assert match("Can you tell me if Grid is on?") == stop(:unsupported, :condition)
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
               Enum.sort(~w(invalid_text condition leftover_word not_shown wrong_operation)a)
    end

    test "the vocabulary holds every word the matcher gives a meaning of its own" do
      vocabulary = Matcher.vocabulary()

      for word <-
            Operation.state_words() ++
              ~w(and then the turn please um alright okay ok thanks thank checkbox it other not dont
                 in under will we if when unless until while once) do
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

    test "tokens: a label's printed colon is not read, and & is read as and" do
      assert Matcher.tokens("Sharing & Permissions:") == ["sharing", "and", "permissions"]
      assert Matcher.tokens("Open with: ") == ["open", "with"]
      # Only the colon a text ends on: one inside it still ends a clause.
      assert Matcher.tokens("Sort by: Name") == ["sort", "by", {:mark, ":"}, "name"]
      assert Matcher.tokens("Grid::") == ["grid", {:mark, ":"}]
      assert Matcher.tokens(":") == []
    end

    test "a printed label is named as it is said: without its colon, and with and for &" do
      info =
        for {label, id} <-
              Enum.with_index(
                ["General:", "Name & Extension:", "Open with:", "Sharing & Permissions:"],
                1
              ),
            do: choice(id, label, :disclosure)

      assert Matcher.match("Open Sharing and Permissions", info, []) == goals([{4, :expanded}])

      assert Matcher.match("open general and open name & extension", info, []) ==
               goals([{1, :expanded}, {2, :expanded}])

      assert Matcher.match("Can you open General and Name and Extension?", info, []) ==
               goals([{1, :expanded}, {2, :expanded}])

      # The changelog's own example.
      assert Matcher.match("open Name and Extension and Sharing and Permissions", info, []) ==
               goals([{2, :expanded}, {4, :expanded}])

      assert Matcher.match("close the open with section", info, []) == goals([{3, :collapsed}])
      assert Matcher.match("open open with", info, []) == goals([{3, :expanded}])
    end

    test "the byte limit, and what each token is when no name holds it" do
      assert Matcher.max_bytes() == 512

      assert Enum.map(Matcher.tokens("Grid, and then dont hide it? ≠ please zq"), &Matcher.kind/1) ==
               [
                 :leftover,
                 :boundary,
                 :boundary,
                 :boundary,
                 :negation,
                 :state,
                 :reference,
                 :question,
                 :leftover,
                 :joining,
                 :leftover
               ]

      for word <- ~w(if when unless until while once) do
        assert Matcher.kind(word) == :condition, word
      end
    end
  end

  # The rules the planner model's checks read words by, so the two readers
  # never disagree on what was said.
  describe "the rules other readers share" do
    test "stop_before_planning/3: a question, a condition, a negation, then a reference, as match/3 stops for them" do
      for instruction <- ["Is Grid on?", "Is Grid on and is Guides off?", "Why not turn on Grid?"] do
        assert Matcher.stop_before_planning(instruction, window(), []) ==
                 stop(:ambiguous, :question),
               instruction
      end

      for instruction <- [
            "Turn on Grid if Guides is off.",
            "Turn on Grid when Guides on.",
            "Don't turn on Grid unless Guides is off.",
            "Once it is open, show Guides."
          ] do
        assert Matcher.stop_before_planning(instruction, window(), []) ==
                 stop(:unsupported, :condition),
               instruction

        assert match(instruction) == stop(:unsupported, :condition), instruction
      end

      for instruction <- ["Don't turn on Grid.", "Do not show Guides.", "Never hide Sidebar."] do
        assert Matcher.stop_before_planning(instruction, window(), []) ==
                 stop(:ambiguous, :negation),
               instruction

        assert match(instruction) == stop(:ambiguous, :negation), instruction
      end

      for instruction <- ["Turn it on.", "Turn on both.", "Show Grid and the other one."] do
        assert Matcher.stop_before_planning(instruction, window(), []) ==
                 stop(:ambiguous, :pronoun),
               instruction

        assert match(instruction) == stop(:ambiguous, :pronoun), instruction
      end

      assert Matcher.stop_before_planning("Turn on everything other than Grid.", window(), []) ==
               stop(:ambiguous, :pronoun)

      assert match("Is Grid on?") == stop(:ambiguous, :question)
    end

    test "stop_before_planning/3: a command, a polite opener and words inside a name pass" do
      dnd = [choice(8, "Do not disturb", :toggle) | window()]
      other = [choice(8, "Other apps", :toggle) | window()]

      assert Matcher.stop_before_planning("Turn on Grid.", window(), []) == nil
      assert Matcher.stop_before_planning("Could you turn on Grid?", window(), []) == nil
      assert Matcher.stop_before_planning("Turn on Do not disturb.", dnd, []) == nil
      assert Matcher.stop_before_planning("Turn on Other apps.", other, []) == nil
      assert match("Turn on Do not disturb.", dnd) == goals([{8, :on}])
    end

    test "names/3: a label inside a longer one counts for the longer one only" do
      choices = [choice(8, "Grid lines", :toggle) | window()]
      tokens = Matcher.tokens("Turn on Grid lines and Grid.")

      names =
        tokens
        |> Matcher.names(choices, [])
        |> Enum.sort_by(& &1.from)
        |> Enum.map(&{&1.from, &1.to, Enum.map(&1.choices, fn choice -> choice.id end)})

      assert names == [{2, 4, [8]}, {5, 6, [2]}]
    end

    test "names/3: a shared label carries every control it may mean, offered or not" do
      unseen = [unseen("Sidebar", [@window, "Panels"])]
      [name] = Matcher.names(Matcher.tokens("Hide Sidebar."), window(), unseen)

      assert {name.from, name.to} == {1, 2}
      assert Enum.map(name.choices, & &1.id) == [5]
      assert name.unseen == unseen
    end

    test "rest/2: the words no name holds, a polite opener that begins the request dropped" do
      rest = fn instruction ->
        tokens = Matcher.tokens(instruction)
        Matcher.rest(tokens, Matcher.names(tokens, window(), []))
      end

      assert rest.("Can we, um, turn on Grid?") == [
               {{:mark, ","}, 2},
               {"um", 3},
               {{:mark, ","}, 4},
               {"turn", 5},
               {"on", 6},
               {{:mark, "."}, 8}
             ]

      assert rest.("Grid on, can we?") == [
               {"on", 1},
               {{:mark, ","}, 2},
               {"can", 3},
               {"we", 4},
               {{:mark, "?"}, 5}
             ]
    end

    test "qualified_spans/3: a section right before the name, or after it with in, under, inside, within" do
      tokens = Matcher.tokens("Turn on Shared Previews and Previews in the Personal.")

      assert Matcher.qualified_spans(tokens, %{from: 3, to: 4}, ["shared"]) == [{2, 4}]
      assert Matcher.qualified_spans(tokens, %{from: 5, to: 6}, ["personal"]) == [{5, 9}]
      assert Matcher.qualified_spans(tokens, %{from: 5, to: 6}, ["shared"]) == []
      assert Matcher.qualified_spans(tokens, %{from: 3, to: 4}, []) == []
    end

    test "bound_name/4: a verb binds to the next name, a bare on or off to the nearest" do
      bound = fn instruction, at, previous ->
        tokens = Matcher.tokens(instruction)
        names = Matcher.names(tokens, window(), [])

        case Matcher.bound_name(names, at, Enum.at(tokens, at), previous) do
          %{choices: [choice]} -> choice.label
          other -> other
        end
      end

      assert bound.("Turn on Grid", 1, "turn") == "Grid"
      assert bound.("Show Guides and Grid", 0, nil) == "Guides"
      assert bound.("Grid and Guides off", 3, nil) == "Guides"
      assert bound.("Grid on Guides", 1, nil) == :tie
      assert bound.("Expand it", 0, nil) == :none
    end

    test "sections_first/2: a section's goal before the first goal inside it, every other in place" do
      ids = fn ids ->
        ids
        |> Enum.map(&%{id: &1, state: :on})
        |> Matcher.sections_first(window())
        |> Enum.map(& &1.id)
      end

      assert ids.([2, 1]) == [1, 2]
      assert ids.([5, 3, 1]) == [5, 1, 3]
      assert ids.([2, 1, 1]) == [1, 2, 1]
      assert ids.([2, 2, 1]) == [1, 2, 2]
      assert ids.([99, 2, 1]) == [99, 1, 2]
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
    # (the review's exhaustive check), and the same over two names, the verbs
    # show and hide, on and "the": a plan always pairs the n-th named control
    # with the n-th state word, so no binding ever crosses.
    test "no plan crosses a binding, and none drops a name or a state word" do
      two = [choice(1, "Grid", :toggle), choice(2, "Guides", :toggle)]

      for alphabet <- [~w(Grid Guides on off the), ~w(Grid Guides show hide on the)],
          words <- sequences(alphabet, 6),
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
