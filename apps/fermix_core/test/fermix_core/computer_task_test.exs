defmodule FermixCore.ComputerTaskTest do
  @moduledoc """
  The pure half of one window-control request, end to end on the M119
  fixture's policy: offer the choices, read the words, check the plan, and
  speak the result. No helper, no session, no model.
  """

  use ExUnit.Case, async: true

  alias FermixCore.ComputerTask
  alias FermixCore.ComputerTask.Choice
  alias FermixCore.ComputerTask.Outcome
  alias FermixCore.ComputerTask.Plan
  alias FermixCore.ComputerTask.SurfacePolicy

  @title "Window Control Fixture"

  defp policy do
    assert {:ok, policy} = SurfacePolicy.for_target(%{"app" => "WindowControlFixture"})
    policy
  end

  defp element(role, label, section, fields) do
    Map.merge(
      %{
        "element_ref" => "e#{System.unique_integer([:positive])}",
        "role" => role,
        "label" => label,
        "path" => [@title | section],
        "enabled" => true
      },
      fields
    )
  end

  # The fixture window listed the way the helper lists a bound window: Layout
  # closed or open, Sidebar on, and the Previews under Shared but not the one
  # under Personal (scrolled away, say: the helper drops it without a mark).
  defp listing(layout_expanded?) do
    layout = element("disclosure", "Layout", ["View"], %{"expanded" => layout_expanded?})
    sidebar = element("checkbox", "Sidebar", ["View"], %{"checked" => true})
    shared = element("checkbox", "Previews", ["Shared"], %{"checked" => false})
    grid = element("checkbox", "Grid", ["View", "Layout"], %{"checked" => false})
    elements = [layout, sidebar, shared] ++ if(layout_expanded?, do: [grid], else: [])

    %{"observation_id" => "o-1", "scope" => "window", "elements" => elements}
  end

  defp offered(layout_expanded? \\ false) do
    assert {:ok, choices} = Choice.offer(policy(), listing(layout_expanded?))
    choices
  end

  defp plan(instruction, choices \\ offered()),
    do: ComputerTask.plan(instruction, choices, policy())

  test "the worked request: offered, read, checked and spoken" do
    choices = offered()

    assert {:ok, %Plan{goals: goals} = plan} =
             plan("Open Layout, turn on Grid and show Guides.", choices)

    assert goals == [%{id: 1, state: :expanded}, %{id: 2, state: :on}, %{id: 3, state: :on}]

    outcome =
      Outcome.new!(
        status: :verified,
        goals: [
          %{index: 1, result: :changed},
          %{index: 2, result: :already},
          %{index: 3, result: :changed}
        ],
        last_dispatch: :sent,
        any_input: true
      )

    assert Outcome.render(outcome, plan, choices) ==
             "Layout is open. Grid was already on. I turned on Guides."
  end

  test "a stop from the words comes back with its detail and what it is about, ready to speak" do
    assert plan("Enable Grid and send the file to Jo.") ==
             {:stop, :unsupported, :leftover_word, []}

    assert plan("Turn off the other one.") == {:stop, :ambiguous, :pronoun, []}

    assert {:stop, reason, detail, about} = plan("turn on Previews")
    assert {reason, detail} == {:ambiguous, :same_name}

    assert Outcome.render(Outcome.refused(reason, detail, about), nil, offered()) ==
             "I found Previews under Shared and under Personal. Which one? I didn't change anything."
  end

  test "a reviewed control the window does not show is named as not shown, never guessed" do
    assert {:ok, %Plan{goals: [%{state: :on}]}} = plan("turn on Shared Previews")

    assert plan("turn on Personal Previews") ==
             {:stop, :unsupported, :not_shown,
              [%{label: "Previews", section: "Personal", operation: :toggle}]}
  end

  test "the matcher's plan meets the validator: a checkbox inside a closed section is refused before input" do
    grid = %{label: "Grid", section: "Layout", operation: :toggle}
    layout = %{label: "Layout", section: "View", operation: :disclosure}

    assert plan("Turn on Grid.") == {:stop, :unprovable_path, :section_closed, [grid, layout]}

    assert {:ok, %Plan{goals: [%{id: 2, state: :on}]}} = plan("Turn on Grid.", offered(true))
  end
end
