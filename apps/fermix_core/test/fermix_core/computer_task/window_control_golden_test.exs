defmodule FermixCore.ComputerTask.WindowControlGoldenTest do
  @moduledoc """
  The window-control fixture's first whole-window listing
  (`fixtures/window_control_listing_closed.json`), Layout closed: the shape the
  executor and its double rest on, held in one file.

  The golden is built by hand from the fixture's source
  (`benchmark/fixtures/window_control/WindowControlFixture.swift`), not
  captured: protocol 12's `elements` reads only a bound window, and binding is
  `select_target`, which no read-only check may send. It carries only what the
  executor reads (role, native role, label, path, enabled, verbs, state,
  secure) and no geometry or observation id, which it never reads. Replace it
  with a real capture once one can be taken, and the first test below then
  holds the double to the helper.
  """

  use ExUnit.Case, async: true

  alias FermixCore.ComputerTask.Choice
  alias FermixCore.ComputerTask.SurfacePolicy
  alias FermixTestSupport.WindowControlDouble, as: Double

  @golden Path.join(__DIR__, "fixtures/window_control_listing_closed.json")
  @unread ~w(observation_id bounds x y)

  defp golden, do: @golden |> File.read!() |> Jason.decode!()

  # What the executor reads of a listing: the walk's own fields and each
  # element's, geometry and the observation's id aside.
  defp read_fields(listing) do
    elements = Enum.map(listing["elements"], &Map.drop(&1, @unread))
    listing |> Map.drop(@unread) |> Map.put("elements", elements)
  end

  test "the double's first listing is the golden, geometry and ids aside" do
    world = start_supervised!(Double.child_spec(self()))
    assert read_fields(Double.listing(world)) == golden()
  end

  test "the fixture's policy offers from it what the worked example needs" do
    {:ok, policy} =
      SurfacePolicy.for_target(%{"app" => "WindowControlFixture", "identity" => nil})

    {:ok, choices} = Choice.offer(policy, golden())

    offered = Enum.map(choices, &{&1.label, List.last(&1.path), &1.evidence})

    assert offered == [
             {"Layout", "View", :present},
             {"Grid", "Layout", :expected},
             {"Guides", "Layout", :expected},
             {"Rulers", "Layout", :expected},
             {"Sidebar", "View", :present},
             {"Snapping", "View", :present},
             {"Previews", "Personal", :present},
             {"Previews", "Shared", :present}
           ]

    [layout | _rest] = choices

    for choice <- choices, choice.label in ~w(Grid Guides Rulers) do
      assert choice.parent == layout.id
    end
  end
end
