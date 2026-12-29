defmodule FermixCore.ComputerTask.PlanTest do
  @moduledoc """
  The one plan validator of M119 section 05: every plan is checked whole,
  before the first write and whoever made it, against the choices offered for
  the request. Pure.
  """

  use ExUnit.Case, async: true

  alias FermixCore.ComputerTask.Choice
  alias FermixCore.ComputerTask.Operation
  alias FermixCore.ComputerTask.Plan

  # Layout closed: its checkboxes are expected, not seen. Sidebar stands alone.
  defp closed_layout do
    [
      choice(1, "Layout", :disclosure),
      choice(2, "Grid", :toggle, parent: 1, evidence: :expected),
      choice(3, "Guides", :toggle, parent: 1, evidence: :expected),
      choice(4, "Rulers", :toggle, parent: 1, evidence: :expected),
      choice(5, "Sidebar", :toggle)
    ]
  end

  # Layout already open: its checkboxes were seen in the window.
  defp open_layout do
    Enum.map(closed_layout(), &%{&1 | evidence: :present})
  end

  defp choice(id, label, operation, opts \\ []) do
    %Choice{
      id: id,
      role: hd(Operation.roles(operation)),
      label: label,
      path: ["Sketch Board"],
      operation: operation,
      states: Operation.states(operation),
      parent: Keyword.get(opts, :parent),
      evidence: Keyword.get(opts, :evidence, :present)
    }
  end

  defp plan(pairs),
    do: %Plan{goals: Enum.map(pairs, fn {id, state} -> %{id: id, state: state} end)}

  defp validate(pairs, choices), do: Plan.validate(plan(pairs), choices)

  defp reject(rejection, detail \\ nil, about \\ []), do: {:error, rejection, detail, about}

  # Every choice here sits directly in the window: in no section.
  defp subject(label, operation), do: %{label: label, section: nil, operation: operation}

  defp grid_in_layout, do: [subject("Grid", :toggle), subject("Layout", :disclosure)]

  describe "plans that hold" do
    test "the worked plan: open the section, then the two checkboxes inside it" do
      assert validate([{1, :expanded}, {2, :on}, {3, :on}], closed_layout()) == :ok
    end

    test "a checkbox already in view needs no goal on its section" do
      assert validate([{2, :off}], open_layout()) == :ok
    end

    test "closing a section alone, or with a control outside it" do
      assert validate([{1, :collapsed}], open_layout()) == :ok
      assert validate([{1, :collapsed}, {5, :on}], open_layout()) == :ok
    end

    test "four goals" do
      assert validate([{1, :expanded}, {2, :on}, {3, :on}, {4, :off}], closed_layout()) == :ok
    end
  end

  describe "refused whole" do
    test "an empty plan" do
      assert validate([], closed_layout()) == reject(:empty_plan)
    end

    test "more than four goals" do
      assert validate([{1, :expanded}, {2, :on}, {3, :on}, {4, :off}, {5, :on}], closed_layout()) ==
               reject(:too_many_goals)
    end

    test "a control the request did not offer" do
      assert validate([{9, :on}], closed_layout()) == reject(:unoffered_choice)
      assert validate([{"2", :on}], closed_layout()) == reject(:unoffered_choice)
    end

    test "a state the control's operation does not have" do
      assert validate([{2, :expanded}], open_layout()) == reject(:incompatible_state)
      assert validate([{1, :on}], open_layout()) == reject(:incompatible_state)
      assert validate([{5, "on"}], open_layout()) == reject(:incompatible_state)
    end

    test "the same goal twice" do
      assert validate([{5, :on}, {5, :on}], open_layout()) == reject(:duplicate_goal)
    end

    test "two states for one control" do
      assert validate([{5, :on}, {5, :off}], open_layout()) == reject(:contradictory_goals)
    end

    test "closing a section that must stay open to prove a checkbox inside it" do
      assert validate([{1, :collapsed}, {2, :on}], open_layout()) ==
               reject(:unprovable_path, :closes_section, grid_in_layout())

      assert validate([{2, :on}, {1, :collapsed}], open_layout()) ==
               reject(:unprovable_path, :closes_section, grid_in_layout())
    end

    test "a checkbox only expected inside a closed section, with no goal to open it" do
      assert validate([{2, :on}], closed_layout()) ==
               reject(:unprovable_path, :section_closed, grid_in_layout())

      assert validate([{5, :on}, {3, :off}], closed_layout()) ==
               reject(:unprovable_path, :section_closed, [
                 subject("Guides", :toggle),
                 subject("Layout", :disclosure)
               ])
    end

    test "a checkbox before the goal that opens its section" do
      assert validate([{2, :on}, {1, :expanded}], closed_layout()) ==
               reject(:unprovable_path, :child_first, grid_in_layout())

      assert validate([{2, :on}, {1, :expanded}], open_layout()) ==
               reject(:unprovable_path, :child_first, grid_in_layout())
    end

    test "a control only expected, with no section to open it by" do
      orphan = choice(6, "Margins", :toggle, evidence: :expected)

      assert validate([{6, :on}], closed_layout() ++ [orphan]) ==
               reject(:unprovable_path, :no_section, [subject("Margins", :toggle)])
    end

    test "the first fault found decides, in the order the checks run" do
      assert validate([{9, :on}, {5, :on}, {5, :off}], open_layout()) ==
               reject(:unoffered_choice)

      assert validate([{2, :on}, {2, :on}], closed_layout()) == reject(:duplicate_goal)
    end

    test "every rejection, and the details the one about sections carries" do
      assert Plan.rejections() ==
               ~w(empty_plan too_many_goals unoffered_choice incompatible_state duplicate_goal
                  contradictory_goals unprovable_path)a

      assert Plan.details() == %{
               unprovable_path: [:closes_section, :child_first, :section_closed, :no_section]
             }
    end
  end

  test "a goal that is not an id and a state fails loud" do
    assert_raise KeyError, fn ->
      Plan.validate(%Plan{goals: [%{choice: 1, state: :on}]}, closed_layout())
    end
  end

  test "the limit of four goals is the contract's" do
    assert Plan.max_goals() == 4
  end
end
