defmodule FermixCore.ComputerTask.SurfacePolicyTest do
  @moduledoc """
  The reviewed surface policy of M119 section 06, as a test build compiles it:
  the M119 fixture window is its only surface. That a release build admits
  none is `surface_policy_build_test.exs`'s, which compiles the policy for
  `:prod`.
  """

  use ExUnit.Case, async: true

  alias FermixCore.ComputerTask.SurfacePolicy
  alias FermixTestSupport.TestSourceScan

  @app "WindowControlFixture"
  @title "Window Control Fixture"
  @fixture_source "benchmark/fixtures/window_control/WindowControlFixture.swift"

  defp fixture do
    assert {:ok, policy} = SurfacePolicy.for_target(%{"app" => @app})
    policy
  end

  defp control(label, path \\ [@title], operation \\ :toggle, parent \\ nil),
    do: %{role: role(operation), label: label, path: path, operation: operation, parent: parent}

  defp role(:toggle), do: "checkbox"
  defp role(:disclosure), do: "disclosure"

  defp validate_with(policy, controls), do: SurfacePolicy.validate(%{policy | controls: controls})

  describe "a test build" do
    test "admits the fixture window and nothing else" do
      assert SurfacePolicy.admits_any?()

      assert [%SurfacePolicy{id: "m119_window_control_fixture", app: @app}] =
               SurfacePolicy.reviewed()
    end

    test "finds the policy by the application the helper reported for the bound window" do
      target = %{
        "ok" => true,
        "target_id" => "t1",
        "target_generation" => 1,
        "window_id" => 4242,
        "app" => @app,
        "title" => "Any title at all",
        "identity" => nil,
        "target_mode" => "semantic",
        "methods" => ["ax"],
        "ax_binding" => "bound",
        "children" => []
      }

      assert {:ok, %SurfacePolicy{app: @app}} = SurfacePolicy.for_target(target)
    end

    test "no other application, a near miss of the name, or a target naming none" do
      assert SurfacePolicy.for_target(%{"app" => "Finder"}) == :none
      assert SurfacePolicy.for_target(%{"app" => "windowcontrolfixture"}) == :none
      assert SurfacePolicy.for_target(%{"app" => @app <> " "}) == :none
      assert SurfacePolicy.for_target(%{"title" => @title}) == :none
      assert SurfacePolicy.for_target(%{"app" => nil}) == :none
    end
  end

  describe "the fixture policy" do
    test "describes the fixture window's reviewed controls, and only those" do
      view = [@title, "View"]
      layout = view ++ ["Layout"]

      assert fixture().controls == [
               control("Layout", view, :disclosure),
               control("Grid", layout, :toggle, "Layout"),
               control("Guides", layout, :toggle, "Layout"),
               control("Rulers", layout, :toggle, "Layout"),
               control("Sidebar", view, :toggle),
               control("Snapping", view, :toggle),
               control("Previews", [@title, "Personal"], :toggle),
               control("Previews", [@title, "Shared"], :toggle)
             ]
    end

    test "is well formed, as every reviewed policy must be" do
      for policy <- SurfacePolicy.reviewed(),
          do: assert(SurfacePolicy.validate(policy) == :ok, policy.id)

      assert is_integer(SurfacePolicy.version()) and SurfacePolicy.version() > 0
    end

    test "names what the fixture's source builds: its binary, its window and every label" do
      source = TestSourceScan.read!(Path.join(TestSourceScan.umbrella_root(), @fixture_source))

      for text <- [@app, @title, "View", "Personal", "Shared"] do
        assert source =~ ~s("#{text}"), text
      end

      for control <- fixture().controls,
          do: assert(source =~ ~s("#{control.label}"), control.label)

      for never <- ["Passcode", "Publish"], do: assert(source =~ ~s("#{never}"), never)
    end
  end

  test "a section is a top-level control that opens and closes" do
    assert SurfacePolicy.section?(control("Layout", [@title], :disclosure))
    refute SurfacePolicy.section?(control("Layout", [@title], :disclosure, "View"))
    refute SurfacePolicy.section?(control("Sidebar"))
  end

  describe "validate/1 refuses a policy no review could have passed" do
    setup do
      %{policy: fixture()}
    end

    test "no application, no id or no controls", %{policy: policy} do
      assert SurfacePolicy.validate(%{policy | app: ""}) == {:error, :malformed_policy}
      assert SurfacePolicy.validate(%{policy | id: nil}) == {:error, :malformed_policy}
      assert SurfacePolicy.validate(%{policy | controls: []}) == {:error, :malformed_policy}
    end

    test "a control that is not one, never raising", %{policy: policy} do
      assert validate_with(policy, [:not_a_control]) == {:error, {:malformed_control, 0}}

      assert validate_with(policy, [control("Grid"), %{label: "Guides"}]) ==
               {:error, {:malformed_control, 1}}
    end

    test "a role its operation does not allow, or no operation at all", %{policy: policy} do
      switch = %{control("Dark") | role: "switch"}
      typed = %{control("Name") | operation: :type}

      assert validate_with(policy, [switch]) == {:error, {:malformed_control, 0}}
      assert validate_with(policy, [typed]) == {:error, {:malformed_control, 0}}
    end

    test "a blank or whitespace-only label, or text that is not UTF-8", %{policy: policy} do
      for label <- ["", "   ", <<0xFF, 0xFE>>] do
        assert validate_with(policy, [control(label)]) == {:error, {:malformed_control, 0}},
               inspect(label)
      end

      assert validate_with(policy, [control("Grid", [<<0xFF>>])]) ==
               {:error, {:malformed_control, 0}}
    end

    test "a label or path the helper could never report", %{policy: policy} do
      eighty = String.duplicate("g", 80)
      sixty = String.duplicate("p", 60)

      assert validate_with(policy, [control(eighty), control("Grid", [sixty])]) == :ok

      for beyond <- [
            # longer than the helper's 80 characters: it would be cut and marked
            control(eighty <> "g"),
            # not one line as the helper flattens it
            control(" Grid"),
            control("Grid "),
            control("Grid  lines"),
            control("Grid\nlines"),
            control("Grid\u00A0lines"),
            # more than three ancestors, or more than 60 characters in all
            control("Grid", ~w(a b c d)),
            control("Grid", [sixty <> "p"]),
            control("Grid", [String.duplicate("p", 31), String.duplicate("q", 30)]),
            control("Grid", [@title, "View ", "Layout"]),
            control("Grid", [@title, ""])
          ] do
        assert validate_with(policy, [beyond]) == {:error, {:beyond_helper_bounds, 0}},
               inspect(beyond)
      end
    end

    test "a label made only of words the matcher reads as its own", %{policy: policy} do
      for label <-
            ["Other", "All", "Both", "It", "No", "On", "Show", "Turn", "Back", "And", "In"] ++
              ["Turn on", "Show all", "Hide it", "Not now", "The option", "—", "Ready?"] do
        assert validate_with(policy, [control(label)]) == {:error, {:unnameable_label, 0}},
               label
      end

      assert validate_with(policy, [control("No Margins"), control("A.M. clock")]) == :ok
    end

    test "a label that starts by turning something off, so showing it would hide", %{
      policy: policy
    } do
      for label <- ["Hide extensions", "Disable sync", "Close tabs on quit", "Off peak"] do
        assert validate_with(policy, [control(label)]) == {:error, {:off_sense_label, 0}},
               label
      end

      assert validate_with(policy, [control("Show extensions")]) == :ok
    end

    test "a label another one becomes after normalising, or a state word before another label",
         %{policy: policy} do
      assert validate_with(policy, [control("Grid"), control("grid", [@title, "Other"])]) ==
               {:error, {:clashing_label, 0}}

      assert validate_with(policy, [control("Grid"), control("Show grid")]) ==
               {:error, {:clashing_label, 1}}

      assert validate_with(policy, [control("Grid"), control("Grid", [@title, "Other"])]) == :ok
    end

    test "a control listed twice", %{policy: policy} do
      [first | _rest] = policy.controls

      assert validate_with(policy, policy.controls ++ [first]) ==
               {:error, {:duplicate_control, 8}}
    end

    test "a parent that is not a top-level section of the policy", %{policy: policy} do
      orphan = control("Margins", [@title], :toggle, "Spacing")
      grandchild = control("Dots", [@title], :toggle, "Grid")
      under_checkbox = control("Ticks", [@title], :toggle, "Sidebar")

      for bad <- [orphan, grandchild, under_checkbox] do
        assert validate_with(policy, policy.controls ++ [bad]) ==
                 {:error, {:unknown_parent, 8}},
               bad.label
      end
    end
  end
end
