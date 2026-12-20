defmodule FermixCore.ComputerTask.BackingTest do
  @moduledoc """
  The one check a planner model's plan meets beyond the validator (M119
  section 05): each goal points at the owner's words that name its control and
  its state, read by the matcher's own rules, and the plan names every
  control the owner did. Pure: every window here is a list of choices built
  by hand.
  """

  use ExUnit.Case, async: true

  alias FermixCore.ComputerTask.Backing
  alias FermixCore.ComputerTask.Choice
  alias FermixCore.ComputerTask.Operation

  # Invented windows: a section holding three checkboxes beside labels that
  # hold one another, and two checkboxes that share a label and are told apart
  # by their sections.
  defp board do
    [
      choice(1, "Layout", :disclosure, []),
      choice(2, "Grid", :toggle, ["Layout"], 1),
      choice(3, "Guides", :toggle, ["Layout"], 1),
      choice(4, "Rulers", :toggle, ["Layout"], 1),
      choice(5, "Preview", :disclosure, []),
      choice(6, "Preview pane", :disclosure, []),
      choice(7, "Show hidden files", :toggle, []),
      choice(8, "No sound", :toggle, []),
      choice(9, "Grid lines", :toggle, [])
    ]
  end

  defp folders do
    [
      choice(1, "Shared", :disclosure, []),
      choice(2, "Archive", :toggle, ["Shared"], 1),
      choice(3, "Personal", :disclosure, []),
      choice(4, "Archive", :toggle, ["Personal"], 3)
    ]
  end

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

  defp unseen(label, operation, path),
    do: %{role: hd(Operation.roles(operation)), label: label, path: path, operation: operation}

  defp goal(id, state, control_words, state_words),
    do: %{id: id, state: state, control_words: control_words, state_words: state_words}

  defp check(instruction, goals, choices \\ board(), unseen \\ []),
    do: Backing.check(instruction, choices, unseen, goals)

  defp unbacked(detail, about), do: {:error, :unbacked_goal, detail, about}

  defp about(choices, id), do: [Choice.subject(Enum.find(choices, &(&1.id == id)))]

  describe "words that back the goal" do
    test "the control's label and a state word of its operation, from the instruction" do
      assert check("Turn on Grid.", [goal(2, :on, "Grid", "Turn on")]) == :ok

      assert check("Expand Layout, then hide Guides.", [
               goal(1, :expanded, "Layout", "Expand"),
               goal(3, :off, "Guides", "hide")
             ]) == :ok
    end

    test "words are read as the matcher reads them: case, apostrophes and marks aside" do
      assert check("turn ON the GRID, please", [goal(2, :on, "the grid,", "ON")]) == :ok
    end

    test "the rest of the sentence may be phrased freely" do
      assert check("Could you put the grid on for me?", [goal(2, :on, "grid", "on")]) == :ok
      assert check("I'd like Rulers switched off now", [goal(4, :off, "Rulers", "off")]) == :ok
    end

    test "a section said next to the control may be quoted with it, or left out" do
      assert check("Turn off Grid in Layout.", [goal(2, :off, "Grid in Layout", "Turn off")]) ==
               :ok

      assert check("Hide Grid in Layout.", [goal(2, :off, "Grid", "Hide")]) == :ok
    end

    test "a negation inside a label is part of the name, not of the instruction" do
      assert check("Turn on No sound.", [goal(8, :on, "No sound", "Turn on")]) == :ok
    end
  end

  describe "a label inside a longer label counts for the longer one only" do
    test "the longer label said backs the longer control" do
      assert check("Turn on Grid lines.", [goal(9, :on, "Grid lines", "Turn on")]) == :ok
      assert check("Open the Preview pane.", [goal(6, :expanded, "Preview pane", "Open")]) == :ok
    end

    test "the shorter label quoted out of the longer one backs nothing" do
      assert check("Turn on Grid lines.", [goal(2, :on, "Grid", "Turn on")]) ==
               unbacked(:control, about(board(), 2))

      assert check("Open the Preview pane.", [goal(5, :expanded, "Preview", "Open")]) ==
               unbacked(:control, about(board(), 5))

      assert check("Open the Preview pane.", [goal(5, :expanded, "Preview pane", "Open")]) ==
               unbacked(:control, about(board(), 5))
    end
  end

  describe "a state said once for a list of names" do
    test "reaches every name joined to the first by \"and\", commas or the matcher's joining words" do
      assert check("Turn on Grid and Guides.", [
               goal(2, :on, "Grid", "Turn on"),
               goal(3, :on, "Guides", "Turn on")
             ]) == :ok

      assert check("Turn off Grid, Guides and Rulers.", [
               goal(2, :off, "Grid", "Turn off"),
               goal(3, :off, "Guides", "Turn off"),
               goal(4, :off, "Rulers", "Turn off")
             ]) == :ok

      assert check("Turn off the Grid, the Guides and the Rulers.", [
               goal(2, :off, "Grid", "Turn off"),
               goal(3, :off, "Guides", "Turn off"),
               goal(4, :off, "Rulers", "Turn off")
             ]) == :ok

      assert check("Turn on Grid and also Guides.", [
               goal(2, :on, "Grid", "Turn on"),
               goal(3, :on, "Guides", "Turn on")
             ]) == :ok
    end

    test "said after the last name, reaches every name before it" do
      assert check("Turn Grid and Guides off.", [
               goal(2, :off, "Grid", "off"),
               goal(3, :off, "Guides", "off")
             ]) == :ok

      assert check("Grid and Guides on.", [
               goal(2, :on, "Grid", "on"),
               goal(3, :on, "Guides", "on")
             ]) == :ok
    end

    test "only when every control of the list is planned in that state" do
      assert check("Turn on Grid, Guides and Rulers off.", [
               goal(2, :on, "Grid", "Turn on"),
               goal(3, :on, "Guides", "Turn on"),
               goal(4, :off, "Rulers", "off")
             ]) == unbacked(:binding, about(board(), 3))

      assert check("Show Grid, Guides and Rulers off.", [
               goal(2, :on, "Grid", "Show"),
               goal(3, :off, "Guides", "off"),
               goal(4, :off, "Rulers", "off")
             ]) == unbacked(:binding, about(board(), 3))
    end

    test "only when no name of the list has a state word of its own" do
      assert check("Turn on Grid, Guides off.", [
               goal(2, :on, "Grid", "Turn on"),
               goal(3, :on, "Guides", "Turn on")
             ]) == unbacked(:binding, about(board(), 3))

      assert check("Turn on Grid and Guides, Rulers off.", [
               goal(2, :on, "Grid", "Turn on"),
               goal(3, :on, "Guides", "Turn on"),
               goal(4, :on, "Rulers", "Turn on")
             ]) == unbacked(:binding, about(board(), 3))

      assert check("Hide Grid, Guides on.", [
               goal(2, :off, "Grid", "Hide"),
               goal(3, :off, "Guides", "Hide")
             ]) == unbacked(:binding, about(board(), 3))

      assert check("Turn on Grid, Guides off.", [
               goal(2, :on, "Grid", "Turn on"),
               goal(3, :off, "Guides", "off")
             ]) == :ok
    end

    test "not past a word that is not a joiner" do
      assert check("Turn on Grid and turn off Guides.", [
               goal(2, :on, "Grid", "Turn on"),
               goal(3, :on, "Guides", "Turn on")
             ]) == unbacked(:binding, about(board(), 3))
    end

    test "not past a verb that begins a new command, though the matcher calls it a joining word" do
      assert check("Turn off Grid and turn Guides back", [
               goal(2, :off, "Grid", "Turn off"),
               goal(3, :off, "Guides", "Turn off")
             ]) == unbacked(:binding, about(board(), 3))

      assert check("Turn on Grid and switch Guides", [
               goal(2, :on, "Grid", "Turn on"),
               goal(3, :on, "Guides", "Turn on")
             ]) == unbacked(:binding, about(board(), 3))

      assert check("Turn on Grid, set Guides", [
               goal(2, :on, "Grid", "Turn on"),
               goal(3, :on, "Guides", "Turn on")
             ]) == unbacked(:binding, about(board(), 3))

      assert check("Turn on Grid and Guides.", [
               goal(2, :on, "Grid", "Turn on"),
               goal(3, :on, "Guides", "Turn on")
             ]) == :ok

      assert check("Turn off the Grid, the Guides and the Rulers.", [
               goal(2, :off, "Grid", "Turn off"),
               goal(3, :off, "Guides", "Turn off"),
               goal(4, :off, "Rulers", "Turn off")
             ]) == :ok
    end
  end

  describe "every state word said stands in a goal's words" do
    test "a state word no goal's words hold refuses the plan" do
      instruction = "Turn off Grid when Snap is on."

      assert check(instruction, [goal(2, :on, "Grid", "on")]) == unbacked(:untied_state, [])

      assert check(instruction, [goal(2, :off, "Grid", "Turn off")]) ==
               unbacked(:untied_state, [])
    end

    test "two states said for one control refuse either" do
      assert check("Turn on Grid off.", [goal(2, :on, "Grid", "Turn on")]) ==
               unbacked(:untied_state, [])

      assert check("Turn on Grid off.", [goal(2, :off, "Grid", "off")]) ==
               unbacked(:untied_state, [])
    end
  end

  describe "each state is tied to its own control" do
    test "a verb binds to the next name, so swapped states are refused" do
      instruction = "Turn on Grid turn off Guides"

      assert check(instruction, [
               goal(2, :on, "Grid", "Turn on"),
               goal(3, :off, "Guides", "turn off")
             ]) ==
               :ok

      assert check(instruction, [
               goal(2, :off, "Grid", "turn off"),
               goal(3, :on, "Guides", "Turn on")
             ]) ==
               unbacked(:binding, about(board(), 2))

      assert check(instruction, [
               goal(2, :off, "Grid", "turn off"),
               goal(3, :off, "Guides", "turn off")
             ]) ==
               unbacked(:binding, about(board(), 2))
    end

    test "a state word inside another control's label backs nothing" do
      assert check("Untick Grid Show hidden files", [goal(2, :on, "Grid", "Show")]) ==
               unbacked(:state, about(board(), 2))

      assert check("Turn on Show hidden files.", [goal(7, :on, "Show hidden files", "Show")]) ==
               unbacked(:state, about(board(), 7))

      assert check("Turn on Show hidden files.", [goal(7, :on, "Show hidden files", "Turn on")]) ==
               :ok
    end

    test "a section said as a qualifier is not the control the state names" do
      assert check("Hide Grid in Layout.", [goal(1, :collapsed, "Layout", "Hide")]) ==
               unbacked(:binding, about(board(), 1))
    end

    test "another state word between the state and the control" do
      assert check("Turn on show Grid.", [goal(2, :on, "Grid", "Turn on")]) ==
               unbacked(:binding, about(board(), 2))
    end

    test "a bare on or off halfway between two names binds to neither" do
      assert check("Grid on Guides.", [goal(2, :on, "Grid", "on"), goal(3, :on, "Guides", "on")]) ==
               unbacked(:binding, about(board(), 2))
    end

    test "state words from another clause" do
      assert check("Turn on Grid and turn off Guides.", [
               goal(2, :on, "Grid", "turn on"),
               goal(3, :on, "Guides", "turn on")
             ]) == unbacked(:binding, about(board(), 3))
    end
  end

  describe "the plan names every control the owner did" do
    test "a control said and not planned refuses the plan" do
      assert check("Turn on Grid, turn on Guides.", [goal(2, :on, "Grid", "Turn on")]) ==
               unbacked(:unplanned, about(board(), 3))

      assert check("Expand Layout and turn on Grid.", [goal(2, :on, "Grid", "turn on")]) ==
               unbacked(:unplanned, about(board(), 1))

      assert check("Untick Grid Show hidden files", [goal(2, :off, "Grid", "Untick")]) ==
               unbacked(:unplanned, about(board(), 7))
    end

    test "a name only a control not shown now answers is never planned" do
      offered = Enum.reject(board(), &(&1.id == 4))
      rulers = unseen("Rulers", :toggle, ["Layout"])

      assert check("Turn on Grid and Rulers.", [goal(2, :on, "Grid", "Turn on")], offered, [
               rulers
             ]) ==
               unbacked(:unplanned, [Choice.subject(rulers)])
    end
  end

  describe "no clause is left over" do
    test "a clause that holds none of the goals' words and asks for more refuses the plan" do
      assert check("Turn on Grid and send the file to Jo.", [goal(2, :on, "Grid", "Turn on")]) ==
               unbacked(:leftover_clause, [])

      assert check("Turn on Grid. Thank Jo for the file.", [goal(2, :on, "Grid", "Turn on")]) ==
               unbacked(:leftover_clause, [])
    end

    test "a clause of fillers, joining words, a clause's end or a polite opener carries nothing" do
      assert check("Hey, could you turn on Grid please.", [goal(2, :on, "Grid", "turn on")]) ==
               :ok

      assert check("Can we, um, turn on Grid?", [goal(2, :on, "Grid", "turn on")]) == :ok
      assert check("Turn on Grid. Thanks.", [goal(2, :on, "Grid", "Turn on")]) == :ok
    end

    test "a clause that holds only a name of a list the state was said for is that goal's" do
      assert check("Turn on Grid, and Guides.", [
               goal(2, :on, "Grid", "Turn on"),
               goal(3, :on, "Guides", "Turn on")
             ]) == :ok
    end

    test "a control said and not planned is named before the clause it leaves over" do
      assert check("Turn on Grid and Guides on.", [goal(2, :on, "Grid", "Turn on")]) ==
               unbacked(:unplanned, about(board(), 3))
    end
  end

  describe "a name a control not shown now shares" do
    test "is two controls, as the matcher reads it, until a section tells them apart" do
      offered = [
        choice(1, "Personal", :disclosure, []),
        choice(2, "Archive", :toggle, ["Personal"], 1)
      ]

      twin = unseen("Archive", :toggle, ["Shared"])

      assert check("Turn on Archive.", [goal(2, :on, "Archive", "Turn on")], offered, [twin]) ==
               unbacked(:same_name, [Choice.subject(Enum.at(offered, 1)), Choice.subject(twin)])

      assert check(
               "Turn on Archive under Personal.",
               [goal(2, :on, "Archive under Personal", "Turn on")],
               offered,
               [twin]
             ) == :ok
    end
  end

  describe "words that do not back the goal refuse the plan whole" do
    test "control words the instruction does not hold" do
      assert check("Turn on Grid.", [goal(2, :on, "Grids", "Turn on")]) ==
               unbacked(:control, about(board(), 2))
    end

    test "a word the recognizer got wrong, a plural or a word for several is not the label" do
      assert check("Turn on greed.", [goal(2, :on, "greed", "Turn on")]) ==
               unbacked(:control, about(board(), 2))

      assert check("Turn on both archives.", [goal(2, :on, "archives", "Turn on")], folders()) ==
               unbacked(:control, about(folders(), 2))
    end

    test "control words naming another control" do
      assert check("Turn on Guides.", [goal(2, :on, "Guides", "Turn on")]) ==
               unbacked(:control, about(board(), 2))
    end

    test "a shared label with no section to tell it apart" do
      assert check("Turn on Archive.", [goal(4, :on, "Archive", "Turn on")], folders()) ==
               unbacked(:same_name, about(folders(), 2) ++ about(folders(), 4))
    end

    test "a section names only the control whose own path holds it" do
      instruction = "Turn on Archive under Personal."

      assert check(instruction, [goal(4, :on, "Archive under Personal", "Turn on")], folders()) ==
               :ok

      assert check(instruction, [goal(2, :on, "Archive under Personal", "Turn on")], folders()) ==
               unbacked(:control, about(folders(), 2))
    end

    test "state words naming the other state" do
      assert check("Turn off Rulers.", [goal(4, :on, "Rulers", "Turn off")]) ==
               unbacked(:state, about(board(), 4))
    end

    test "state words with no state word of the control's operation" do
      assert check("Make Rulers visible.", [goal(4, :on, "Rulers", "visible")]) ==
               unbacked(:state, about(board(), 4))

      assert check("Expand Rulers.", [goal(4, :on, "Rulers", "Expand")]) ==
               unbacked(:state, about(board(), 4))
    end

    test "state words naming both states" do
      assert check("Turn Grid on off.", [goal(2, :on, "Grid", "on off")]) ==
               unbacked(:state, about(board(), 2))
    end

    test "control words holding a state word" do
      assert check("Turn on Grid.", [goal(2, :on, "on Grid", "Turn on")]) ==
               unbacked(:control, about(board(), 2))
    end

    test "empty words back nothing" do
      assert check("Turn on Grid.", [goal(2, :on, "", "Turn on")]) ==
               unbacked(:control, about(board(), 2))

      assert check("Turn on Grid.", [goal(2, :on, "Grid", " , ")]) ==
               unbacked(:state, about(board(), 2))
    end

    test "the first goal that is not backed is the one named" do
      assert check("Turn on Grid and Guides.", [
               goal(2, :on, "Grid", "Turn on"),
               goal(3, :on, "Guides", "Turn on"),
               goal(4, :on, "Rulers", "Turn on")
             ]) == unbacked(:control, about(board(), 4))
    end
  end
end
