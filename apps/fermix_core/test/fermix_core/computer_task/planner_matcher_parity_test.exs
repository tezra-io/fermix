defmodule FermixCore.ComputerTask.PlannerMatcherParityTest do
  @moduledoc """
  The planner model is never stricter than the matcher (M119 section 05):
  every command the matcher plans and the plan validator lets through,
  answered with the matcher's own plan and honest quotes of the owner's
  words, passes `Planner.check/4`. Pure: the windows are invented and nothing
  is sent.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias FermixCore.ComputerTask.Choice
  alias FermixCore.ComputerTask.Matcher
  alias FermixCore.ComputerTask.Operation
  alias FermixCore.ComputerTask.Plan
  alias FermixCore.ComputerTask.Planner

  # Invented windows: a section holding three checkboxes beside one of its own;
  # labels that hold one another; and two sections whose checkboxes share their
  # labels.
  defp layout do
    [
      choice(1, "Layout", :disclosure, []),
      choice(2, "Grid", :toggle, ["Layout"], 1),
      choice(3, "Guides", :toggle, ["Layout"], 1),
      choice(4, "Rulers", :toggle, ["Layout"], 1),
      choice(5, "Sidebar", :toggle, [])
    ]
  end

  defp long_labels do
    [
      choice(1, "Grid", :toggle, []),
      choice(2, "Grid lines", :toggle, []),
      choice(3, "Preview", :disclosure, []),
      choice(4, "Preview pane", :disclosure, []),
      choice(5, "Show hidden files", :toggle, []),
      choice(6, "No sound", :toggle, [])
    ]
  end

  defp shared do
    [
      choice(1, "Personal", :disclosure, []),
      choice(2, "Archive", :toggle, ["Personal"], 1),
      choice(3, "Shared", :disclosure, []),
      choice(4, "Archive", :toggle, ["Shared"], 3),
      choice(5, "Layout", :disclosure, []),
      choice(6, "Grid", :toggle, ["Layout"], 5),
      choice(7, "Grid", :toggle, ["Shared"], 3)
    ]
  end

  defp window(:layout), do: layout()
  defp window(:shared), do: shared()

  defp choice(id, label, operation, path, parent \\ nil) do
    %Choice{
      id: id,
      role: hd(Operation.roles(operation)),
      label: label,
      path: path,
      operation: operation,
      states: Operation.states(operation),
      parent: parent,
      evidence: :present
    }
  end

  # Whether some answer with the matcher's plan, each goal quoting a name the
  # matcher reads as its control and one state word said for its state,
  # passes the planner's checks. Nil when the matcher makes no plan, or one
  # `Plan.validate/2` refuses, as the executor does whoever made the plan.
  defp planner_passes_matcher(instruction, choices) do
    with {:ok, %Plan{goals: goals} = plan} <- Matcher.match(instruction, choices, []),
         :ok <- Plan.validate(plan, choices) do
      instruction
      |> honest_answers(choices, goals)
      |> Enum.any?(&match?({:ok, _plan}, Planner.check(instruction, choices, [], &1)))
    else
      _refused -> nil
    end
  end

  defp honest_answers(instruction, choices, goals) do
    tokens = Matcher.tokens(instruction)
    names = Matcher.names(tokens, choices, [])
    said = for {word, _at} <- Matcher.rest(tokens, names), is_binary(word), uniq: true, do: word

    goals
    |> Enum.map(&quotes(&1, Enum.find(choices, fn c -> c.id == &1.id end), tokens, names, said))
    |> combinations()
  end

  defp quotes(goal, choice, tokens, names, said) do
    controls =
      for name <- names, choice in name.choices, uniq: true do
        tokens |> Enum.slice(name.from, name.to - name.from) |> Enum.map_join(" ", &text/1)
      end

    states =
      for word <- said, Operation.state_for(choice.operation, word) == {:ok, goal.state}, do: word

    for control <- controls,
        state <- states,
        do: %{id: goal.id, state: goal.state, control_words: control, state_words: state}
  end

  defp text({:mark, mark}), do: mark
  defp text({:symbol, symbol}), do: symbol
  defp text(word), do: word

  defp combinations([]), do: [[]]

  defp combinations([options | rest]),
    do: for(option <- options, others <- combinations(rest), do: [option | others])

  describe "plain commands the matcher plans" do
    test "each passes the planner answered with the matcher's plan" do
      commands = [
        {layout(), "Turn on Grid."},
        {layout(), "Expand Layout, then hide Guides."},
        {layout(), "Grid on, Guides off."},
        {layout(), "Okay, can you turn on Grid please?"},
        {layout(), "Alright, turn on the Grid checkbox, thanks."},
        {layout(), "Turn on Grid and turn off Sidebar."},
        {layout(), "Could you please just turn the Grid back on now."},
        {long_labels(), "Turn on Grid lines and turn off Grid."},
        {long_labels(), "Open the Preview pane."},
        {long_labels(), "Switch Show hidden files off."},
        {long_labels(), "Turn on No sound."},
        {shared(), "Turn on Personal Archive."},
        {shared(), "Turn off Archive in the Shared."},
        {shared(), "Turn on Archive under Personal and hide Layout Grid."},
        {shared(), "Turn on Layout Grid."},
        {shared(), "Turn off Grid in the Shared, then expand Layout."}
      ]

      for {choices, command} <- commands do
        verdict = planner_passes_matcher(command, choices)
        assert verdict == true, "#{command}: #{inspect(verdict)} (nil: no plan to carry out)"
      end
    end
  end

  describe "every command the matcher plans" do
    # Every sequence of one to five words from each alphabet: the same reading
    # the matcher's own binding check sweeps, with the words lists and states
    # are said with. One test per alphabet: each is 20,000 to 37,000 commands.
    for {window, alphabet} <- [
          layout: ~w(Grid Guides on off the and turn),
          layout: ~w(Grid Layout show hide expand collapse , also),
          # One verb said for a list: names of both kinds joined by "and".
          layout: ~w(Grid Guides Layout and show on),
          shared: ~w(Archive Personal Shared in on the turn),
          shared: ~w(Grid Layout Shared under off hide the)
        ] do
      @window window
      @alphabet alphabet
      test "over #{Enum.join(alphabet, " ")}, exhaustively" do
        choices = window(@window)

        for words <- sequences(@alphabet, 5) do
          instruction = Enum.join(words, " ")
          assert planner_passes_matcher(instruction, choices) in [true, nil], instruction
        end
      end
    end

    property "over the windows' words, at random" do
      check all(
              {choices, vocabulary} <- member_of(boards()),
              words <- list_of(member_of(vocabulary), min_length: 1, max_length: 9),
              max_runs: 1_000
            ) do
        instruction = Enum.join(words, " ")
        assert planner_passes_matcher(instruction, choices) in [true, nil], instruction
      end
    end
  end

  @common ~w(turn switch set on off show hide open close expand collapse enable disable tick untick
             the and also too then please okay alright thanks option checkbox section can you) ++
            [",", "."]

  defp boards do
    [
      {layout(), @common ++ ~w(Layout Grid Guides Rulers Sidebar)},
      {long_labels(),
       @common ++
         ["Grid", "Grid lines", "Preview", "Preview pane"] ++
         ["Show hidden files", "No sound"]},
      {shared(), @common ++ ~w(Personal Shared Archive Layout Grid in under)}
    ]
  end

  # Every sequence of one to `longest` words drawn from the alphabet; the
  # recursion is bounded by `size`, which only falls.
  defp sequences(alphabet, longest), do: Enum.flat_map(1..longest, &sequences_of(alphabet, &1))

  defp sequences_of(_alphabet, 0), do: [[]]

  defp sequences_of(alphabet, size) when size > 0 do
    for words <- sequences_of(alphabet, size - 1), word <- alphabet, do: [word | words]
  end
end
