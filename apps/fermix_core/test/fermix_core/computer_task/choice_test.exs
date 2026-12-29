defmodule FermixCore.ComputerTask.ChoiceTest do
  @moduledoc """
  The offered choices of M119 section 05: a reviewed surface policy and one
  whole-window `elements` listing (compux protocol 12, `PROTOCOL.md` §2.2) in,
  at most 24 choices out. Pure: listings are built by hand in the helper's own
  shape.
  """

  use ExUnit.Case, async: true

  alias FermixCore.ComputerTask.Choice
  alias FermixCore.ComputerTask.SurfacePolicy

  @title "Window Control Fixture"

  defp fixture do
    assert {:ok, policy} =
             SurfacePolicy.for_target(%{"app" => "WindowControlFixture", "identity" => nil})

    policy
  end

  defp control(surface, label, section) do
    Enum.find(surface.controls, &(&1.label == label and List.last(&1.path) == section)) ||
      flunk("the fixture policy has no #{label} in #{section}")
  end

  # One element as the helper lists it, for a control of the policy.
  defp element(control, fields) do
    Map.merge(
      %{
        "element_ref" => "e#{System.unique_integer([:positive])}",
        "role" => control.role,
        "native_role" => "AXCheckBox",
        "label" => control.label,
        "path" => control.path,
        "enabled" => true,
        "verbs" => ["press", "toggle", "focus"],
        "bounds" => %{"x" => 40, "y" => 80, "w" => 90, "h" => 18},
        "x" => 85,
        "y" => 89
      },
      fields
    )
  end

  defp listing(elements, fields \\ %{}) do
    Map.merge(
      %{
        "observation_id" => "7c1e-4",
        "observation_kind" => "semantic",
        "scope" => "window",
        "elements" => elements
      },
      fields
    )
  end

  # Elements the window shows that no policy lists: they are never offered.
  defp unreviewed do
    [
      %{
        "element_ref" => "e90",
        "role" => "group",
        "label" => "View",
        "path" => [@title],
        "enabled" => true
      },
      %{
        "element_ref" => "e91",
        "role" => "text",
        "value" => "Layout",
        "path" => [@title, "View"],
        "enabled" => true
      },
      %{
        "element_ref" => "e92",
        "role" => "textfield",
        "label" => "Passcode",
        "secure" => true,
        "path" => [@title, "Export"],
        "enabled" => true,
        "verbs" => ["set_value", "type", "focus"]
      },
      %{
        "element_ref" => "e93",
        "role" => "button",
        "label" => "Publish",
        "path" => [@title, "Export"],
        "enabled" => true,
        "verbs" => ["press", "focus"]
      }
    ]
  end

  # The fixture window as it opens: Layout closed, so Grid, Guides and Rulers
  # are not in the tree at all.
  defp closed_window(surface) do
    [
      element(control(surface, "Layout", "View"), %{
        "expanded" => false,
        "verbs" => ["press", "expand"]
      }),
      element(control(surface, "Sidebar", "View"), %{"checked" => true}),
      element(control(surface, "Snapping", "View"), %{"checked" => false, "enabled" => false}),
      element(control(surface, "Previews", "Personal"), %{"checked" => false}),
      element(control(surface, "Previews", "Shared"), %{"checked" => false})
    ] ++ unreviewed()
  end

  defp open_window(surface) do
    [
      element(control(surface, "Layout", "View"), %{
        "expanded" => true,
        "verbs" => ["press", "collapse"]
      }),
      element(control(surface, "Grid", "Layout"), %{"checked" => true}),
      element(control(surface, "Guides", "Layout"), %{"checked" => false}),
      element(control(surface, "Rulers", "Layout"), %{"checked" => false})
      | Enum.drop(closed_window(surface), 1)
    ]
  end

  defp summary(choices),
    do: Enum.map(choices, &{&1.id, &1.label, List.last(&1.path), &1.evidence, &1.parent})

  describe "the fixture window" do
    test "Layout closed: its checkboxes are offered as what should appear once it opens" do
      surface = fixture()
      assert {:ok, choices} = Choice.offer(surface, listing(closed_window(surface)))

      assert summary(choices) == [
               {1, "Layout", "View", :present, nil},
               {2, "Grid", "Layout", :expected, 1},
               {3, "Guides", "Layout", :expected, 1},
               {4, "Rulers", "Layout", :expected, 1},
               {5, "Sidebar", "View", :present, nil},
               {6, "Snapping", "View", :present, nil},
               {7, "Previews", "Personal", :present, nil},
               {8, "Previews", "Shared", :present, nil}
             ]
    end

    test "Layout open: the same checkboxes are offered as seen" do
      surface = fixture()
      assert {:ok, choices} = Choice.offer(surface, listing(open_window(surface)))

      assert Enum.map(Enum.take(choices, 4), &{&1.label, &1.evidence, &1.parent}) == [
               {"Layout", :present, nil},
               {"Grid", :present, 1},
               {"Guides", :present, 1},
               {"Rulers", :present, 1}
             ]
    end

    test "each choice carries its operation and both its states" do
      surface = fixture()
      {:ok, [layout, grid | _rest]} = Choice.offer(surface, listing(closed_window(surface)))

      assert {layout.role, layout.operation, layout.states} ==
               {"disclosure", :disclosure, [:expanded, :collapsed]}

      assert {grid.role, grid.operation, grid.states} == {"checkbox", :toggle, [:on, :off]}
      assert grid.path == [@title, "View", "Layout"]
    end

    test "no native reference, coordinate or pixel reaches a choice" do
      surface = fixture()
      {:ok, choices} = Choice.offer(surface, listing(open_window(surface)))

      for choice <- choices do
        assert choice |> Map.from_struct() |> Map.keys() |> Enum.sort() ==
                 [:evidence, :id, :label, :operation, :parent, :path, :role, :states]
      end
    end

    test "nothing the policy does not list is offered: not the secure field, not Publish" do
      surface = fixture()
      {:ok, choices} = Choice.offer(surface, listing(open_window(surface)))

      labels = Enum.map(choices, & &1.label)
      refute "Passcode" in labels
      refute "Publish" in labels
      refute "View" in labels
    end
  end

  describe "what the window shows decides what is offered" do
    test "a reviewed control the window does not show is not offered" do
      surface = fixture()
      listing = listing(Enum.reject(closed_window(surface), &(&1["label"] == "Sidebar")))

      assert {:ok, choices} = Choice.offer(surface, listing)
      refute Enum.any?(choices, &(&1.label == "Sidebar"))
    end

    test "Layout open and Grid not listed: Grid is not offered, nor expected" do
      surface = fixture()
      listing = listing(Enum.reject(open_window(surface), &(&1["label"] == "Grid")))

      assert {:ok, choices} = Choice.offer(surface, listing)
      refute Enum.any?(choices, &(&1.label == "Grid"))
      assert Enum.any?(choices, &(&1.label == "Guides" and &1.evidence == :present))
    end

    test "a section whose state the helper could not read offers nothing as expected" do
      surface = fixture()
      [layout | rest] = closed_window(surface)

      assert {:ok, choices} =
               Choice.offer(surface, listing([Map.delete(layout, "expanded") | rest]))

      assert Enum.map(choices, & &1.label) == [
               "Layout",
               "Sidebar",
               "Snapping",
               "Previews",
               "Previews"
             ]
    end

    test "a section listed twice at one path offers nothing as expected inside it" do
      surface = fixture()
      [layout | rest] = closed_window(surface)

      assert {:ok, choices} = Choice.offer(surface, listing([layout, layout | rest]))
      refute Enum.any?(choices, &(&1.evidence == :expected))
    end

    test "a disabled control is still offered: resolving it before input is what refuses it" do
      surface = fixture()
      {:ok, choices} = Choice.offer(surface, listing(closed_window(surface)))

      assert Enum.any?(choices, &(&1.label == "Snapping"))
    end

    test "a label, role or path that differs at all is another control" do
      surface = fixture()
      sidebar = control(surface, "Sidebar", "View")

      for changed <- [
            %{"label" => "sidebar"},
            %{"role" => "switch"},
            %{"path" => [@title]},
            %{"path" => nil}
          ] do
        listing = listing([element(sidebar, changed)])
        assert Choice.offer(surface, listing) == {:ok, []}, inspect(changed)
      end
    end
  end

  describe "refused whole" do
    test "a listing that is not the whole window" do
      surface = fixture()
      elements = closed_window(surface)

      for fields <- [
            %{"truncated" => "nodes"},
            %{"skeleton" => %{"depth" => 3, "hidden" => 0}},
            %{"root" => "e12"},
            %{"scope" => "app"},
            %{"scope" => nil}
          ] do
        assert Choice.offer(surface, listing(elements, fields)) == {:error, :incomplete_view},
               inspect(fields)
      end

      assert Choice.offer(surface, Map.delete(listing(elements), "scope")) ==
               {:error, :incomplete_view}
    end

    test "more than 24 choices" do
      controls =
        for n <- 1..25,
            do: %{
              role: "checkbox",
              label: "Option #{n}",
              path: [@title],
              operation: :toggle,
              parent: nil
            }

      surface = %SurfacePolicy{
        id: "many_checkboxes",
        app: {:named, "Many"},
        window: @title,
        title: :exact,
        controls: controls
      }

      elements = Enum.map(controls, &element(&1, %{"checked" => false}))

      assert Choice.offer(%{surface | controls: Enum.take(controls, 24)}, listing(elements))
             |> elem(0) == :ok

      assert Choice.offer(surface, listing(elements)) == {:error, :too_many_choices}
      assert Choice.max_choices() == 24
    end
  end

  test "listing_request/0: the one listing offer/2 reads whole, a plain window walk" do
    assert Choice.listing_request() == %{"action" => "elements", "scope" => "window"}

    for part <- ~w(query skeleton root), do: refute(Map.has_key?(Choice.listing_request(), part))
  end

  describe "helpers for the rest of the request" do
    test "by_id/1: each choice under its id" do
      surface = fixture()
      {:ok, choices} = Choice.offer(surface, listing(closed_window(surface)))

      by_id = Choice.by_id(choices)
      assert Map.keys(by_id) |> Enum.sort() == Enum.to_list(1..8)
      assert by_id[5].label == "Sidebar"
    end

    test "unoffered/2: the reviewed controls no choice offers, in the policy's order" do
      surface = fixture()
      listing = listing(Enum.reject(closed_window(surface), &(&1["label"] == "Sidebar")))
      {:ok, choices} = Choice.offer(surface, listing)

      assert Choice.unoffered(surface, choices) == [control(surface, "Sidebar", "View")]

      {:ok, all} = Choice.offer(surface, listing(open_window(surface)))
      assert Choice.unoffered(surface, all) == []
    end

    test "subject/1: what a sentence may say of a control, its label, nearest section and operation" do
      surface = fixture()

      assert Choice.subject(control(surface, "Grid", "Layout")) ==
               %{label: "Grid", section: "Layout", operation: :toggle}

      # Every path starts with the window's own text, which no sentence says: a
      # control directly in the window is in no section.
      assert Choice.subject(%{label: "Grid", path: [@title], operation: :toggle}) ==
               %{label: "Grid", section: nil, operation: :toggle}

      # A label printed with a colon is said without it, and only that colon.
      assert Choice.subject(%{label: "More Info:", path: ["Get Info"], operation: :disclosure}) ==
               %{label: "More Info", section: nil, operation: :disclosure}

      assert Choice.subject(%{label: "Ratio 2:1", path: [@title, "Sizes:"], operation: :toggle}) ==
               %{label: "Ratio 2:1", section: "Sizes", operation: :toggle}
    end
  end

  test "describes?/3: the same role, label and path, exactly, the window's title by its rule" do
    surface = fixture()
    grid = %{role: "checkbox", label: "Grid", path: [@title, "View", "Layout"]}

    assert Choice.describes?(surface, grid, %{
             "role" => "checkbox",
             "label" => "Grid",
             "path" => [@title, "View", "Layout"]
           })

    for path <- [[@title, "View"], ["Order 4418", "View", "Layout"], ["View", "Layout"], nil] do
      refute Choice.describes?(surface, grid, %{
               "role" => "checkbox",
               "label" => "Grid",
               "path" => path
             }),
             inspect(path)
    end

    refute Choice.describes?(surface, grid, %{"role" => "checkbox", "label" => "Grid "})

    refute Choice.describes?(surface, %{grid | path: []}, %{
             "role" => "checkbox",
             "label" => "Grid"
           })
  end

  describe "Finder's Info window" do
    # Its elements as compux 0.13.3 lists them for a file's Info window: the
    # window's title, "<file> Info", is every control's only ancestor.
    @info_title "Quarterly plan.pdf Info"
    @sections [
      {"General:", true},
      {"More Info:", false},
      {"Name & Extension:", false},
      {"Comments:", false},
      {"Open with:", false},
      {"Preview:", true},
      {"Sharing & Permissions:", false}
    ]

    defp finder do
      identity = %{"bundle_id" => "com.apple.finder", "team_id" => nil, "apple" => true}

      assert {:ok, policy} =
               SurfacePolicy.for_target(%{"app" => "Finder", "identity" => identity})

      policy
    end

    defp info_listing(title) do
      sections =
        for {label, open} <- @sections do
          %{
            "role" => "disclosure",
            "native_role" => "AXDisclosureTriangle",
            "label" => label,
            "path" => [title],
            "expanded" => open,
            "enabled" => true,
            "verbs" => ["press", "expand", "collapse", "focus"]
          }
        end

      others = [
        %{
          "role" => "textfield",
          "label" => "tag editor",
          "path" => [title],
          "verbs" => ["set_value"]
        },
        %{
          "role" => "checkbox",
          "label" => "Stationery pad",
          "path" => [title],
          "checked" => false
        },
        %{"role" => "checkbox", "label" => "Locked", "path" => [title], "checked" => false},
        %{"role" => "button", "label" => "Play", "path" => [title], "verbs" => ["press"]}
      ]

      %{"scope" => "window", "elements" => others ++ sections}
    end

    test "offers its seven sections and nothing else, whatever file the window is for" do
      assert {:ok, choices} = Choice.offer(finder(), info_listing(@info_title))

      assert Enum.map(choices, &{&1.id, &1.label, &1.operation, &1.evidence}) ==
               for(
                 {{label, _open}, id} <- Enum.with_index(@sections, 1),
                 do: {id, label, :disclosure, :present}
               )

      # Policy text only: the file's name reaches no choice.
      assert Enum.all?(choices, &(&1.path == ["Get Info"]))
      assert {:ok, ^choices} = Choice.offer(finder(), info_listing("Notes Info"))
    end

    test "offers nothing in a Finder window that is no Info window" do
      for title <- ["Downloads", "Info", "Quarterly plan.pdf"] do
        assert Choice.offer(finder(), info_listing(title)) == {:ok, []}, title
      end
    end
  end
end
