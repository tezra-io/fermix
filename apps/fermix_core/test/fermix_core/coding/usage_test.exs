defmodule FermixCore.Coding.UsageTest do
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Usage

  @at 1_801_000_000
  @every %{minutes: 10_080, model: nil, used: 41, opens_at: 1_801_300_000, mark: :ok}
  @one %{
    minutes: 300,
    model: %{label: "Meadow 5.2", names: ["meadow-5-2"]},
    used: 78,
    opens_at: nil,
    mark: :close
  }

  defp json(said), do: said |> Jason.encode!() |> Jason.decode!()

  describe "a limit" do
    test "is close from three quarters, where its harness has no mark of its own" do
      assert Enum.map([0, 74, 75, 100], &Usage.mark/1) == [:ok, :ok, :close, :close]
    end

    # A harness that answers anything else has a fault, and none of it is shown.
    test "has a length, a share, a mark and nothing but what the form has" do
      assert Usage.limit(@every) == @every
      assert Usage.limit(@one) == @one

      for wrong <- [
            %{minutes: 0},
            %{minutes: nil},
            %{used: 101},
            %{used: -1},
            %{used: 7.5},
            %{opens_at: "2027-03-04T09:00:00Z"},
            %{mark: :high},
            %{model: "Meadow 5.2"},
            %{model: %{label: "", names: []}},
            %{model: %{label: nil, names: []}},
            %{model: %{label: String.duplicate("m", 201), names: []}},
            %{plan: "invented"}
          ] do
        assert_raise FunctionClauseError, fn -> Usage.limit(Map.merge(@every, wrong)) end
      end
    end

    test "says its length in words that need no change for a new one" do
      for {minutes, words} <- [
            {10_080, "Week"},
            {20_160, "2 weeks"},
            {1_440, "Day"},
            {43_200, "30 days"},
            {300, "5 hours"},
            {60, "Hour"},
            {90, "90 minutes"},
            {1, "Minute"}
          ],
          do: assert(Usage.length_words(minutes) == words)
    end
  end

  describe "what a harness gives" do
    test "is a shown name of a few words, and no text of any length" do
      for words <- ["Meadow", String.duplicate("m", 200)],
          do: assert(Usage.label(words) == {:ok, words})

      for wrong <- ["", String.duplicate("m", 201), nil, 7, %{}],
          do: assert(Usage.label(wrong) == :error)
    end

    test "is a share of 100, and none that is no number" do
      assert Enum.map([0, 41, 99.9, 100, 130], &Usage.share/1) ==
               for(share <- [0, 41, 99, 100, 100], do: {:ok, share})

      for wrong <- [-1, nil, "41", %{}], do: assert(Usage.share(wrong) == :error)
    end

    test "is a time, or none" do
      assert Usage.time("2027-03-04T09:00:00Z") == {:ok, 1_804_150_800}
      assert Usage.time("2027-03-04T10:00:00+01:00") == {:ok, 1_804_150_800}
      assert Usage.time(1_804_150_800) == {:ok, 1_804_150_800}
      assert Usage.time(nil) == {:ok, nil}
      for wrong <- ["Thursday", "", -4, 4.5, %{}], do: assert(Usage.time(wrong) == :error)
    end

    # A list without the one row nobody could read would say that nothing else is close.
    test "is read whole, or not at all" do
      read = fn
        :limit -> {:ok, @every}
        :another_thing -> :none
        :unknown -> :error
      end

      assert Usage.each([:limit, :another_thing, :limit], read) == {:ok, [@every, @every]}
      assert Usage.each([], read) == {:ok, []}
      assert Usage.each([:limit, :unknown, :limit], read) == {:error, :unknown_form}
      assert {:ok, _} = Usage.each(List.duplicate(:limit, 32), read)
      assert Usage.each(List.duplicate(:limit, 33), read) == {:error, :unknown_form}
    end
  end

  describe "what an app is told" do
    test "is each limit, and of one model's which rows it counts for" do
      usage = Usage.read([@every, @one], @at)
      ids = fn ["meadow-5-2"] -> ["id_03"] end

      assert Usage.told(usage, ids) == %{
               state: :read,
               read_at: @at,
               limits: [
                 %{length: "Week", used: 41, opens_at: 1_801_300_000, mark: :ok},
                 %{
                   length: "5 hours",
                   model: "Meadow 5.2",
                   model_ids: ["id_03"],
                   used: 78,
                   mark: :close
                 }
               ]
             }

      # An entry of a harness has no rows, so it names none.
      assert %{limits: [every, one]} = Usage.told(usage)
      assert every == %{length: "Week", used: 41, opens_at: 1_801_300_000, mark: :ok}
      assert one == %{length: "5 hours", model: "Meadow 5.2", used: 78, mark: :close}
    end

    test "is no number where the answer could not be read" do
      for ids <- [nil, fn _ -> flunk("there is no limit to match") end],
          do:
            assert(Usage.told(Usage.unreadable(@at), ids) == %{state: :unreadable, read_at: @at})
    end

    # The time alone draws nothing new, so it is no reason to read a menu again.
    test "is the same where only the time it was read is another" do
      usage = Usage.read([@every], @at)
      assert Usage.same?(usage, Usage.read([@every], @at + 90))
      assert Usage.same?(Usage.unreadable(@at), Usage.unreadable(@at + 90))
      assert Usage.same?(nil, nil)
      refute Usage.same?(usage, Usage.read([%{@every | used: 42}], @at))
      refute Usage.same?(usage, Usage.unreadable(@at))
      refute Usage.same?(usage, nil)
      refute Usage.same?(nil, Usage.read([], @at))
    end

    test "is the same where an answer says that its labels cover every model" do
      limits = [@every, @one]
      plain = Usage.read(limits, @at)
      covering = Usage.read({:labels_cover_all, limits}, @at)
      assert covering == Map.put(plain, :labels_cover_all, true)

      for ids <- [nil, fn ["meadow-5-2"] -> ["id_03"] end],
          do: assert(Usage.told(covering, ids) == Usage.told(plain, ids))

      assert covering |> Usage.told() |> json() |> Usage.told?()

      refute covering
             |> Usage.told()
             |> Map.put(:labels_cover_all, true)
             |> json()
             |> Usage.told?()

      assert Usage.same?(plain, covering)
    end
  end

  describe "an answer" do
    test "has each of its limits held to the form, and nothing beside them but what it may say" do
      assert Usage.answer([@every, @one]) == [@every, @one]
      covering = {:labels_cover_all, [@every, @one]}
      assert Usage.answer(covering) == covering

      wrong = [%{@every | used: 101}]

      for answer <- [wrong, {:labels_cover_all, wrong}, {:another, [@every]}, nil],
          do: assert_raise(FunctionClauseError, fn -> Usage.answer(answer) end)
    end
  end

  # `reached/2` says which limits a turn that was refused ran into, of an answer read after it.
  describe "the limits a turn ran into" do
    @full %{@every | used: 100, mark: :used_up}
    @of_one %{@one | used: 100, mark: :used_up}

    # A harness that names families of models alone, and those cover every model it has.
    @marble %{@full | model: %{label: "Marble Models", names: []}}
    @pebble %{@full | model: %{label: "Pebble Models", names: []}}
    @pebble_left %{@pebble | used: 62, mark: :ok}

    defp reached(limits, model), do: limits |> Usage.read(@at) |> Usage.reached(model)
    defp covering(limits, model), do: reached({:labels_cover_all, limits}, model)

    test "are those used up that count for every model, each in its place" do
      day = %{@full | minutes: 1_440, used: 97}
      assert reached([day, @every, @full], "fern-2") == [day, @full]
      assert reached([@full, day], nil) == [@full, day]
      assert reached([@every, %{@full | mark: :close}, %{@full | mark: :ok}], "fern-2") == []
      assert reached([], "fern-2") == []
    end

    # A family's shown name is its harness's way of speaking, and proves no model.
    test "are of a model alone only where the program's own name for it is the turn's" do
      assert reached([@of_one], "meadow-5-2") == [@of_one]
      two = put_in(@of_one.model.names, ["meadow-5-2", "meadow-5-2-large"])
      assert reached([@full, two], "meadow-5-2-large") == [@full, two]

      for model <- ["meadow", "meadow-5", "meadow-5-2-20270104", "Meadow 5.2", "fern-2", nil],
          do: assert(reached([@of_one], model) == [])

      assert reached([put_in(@of_one.model.names, [])], "meadow-5-2") == []
    end

    # Whichever model the turn ran on, it is of a family with nothing left.
    test "are of a family too where every family there is has nothing left" do
      for model <- ["marble-2-high", nil] do
        assert covering([@marble], model) == [@marble]
        assert covering([@marble, @pebble], model) == [@marble, @pebble]
        assert covering([@every, @marble, @pebble], model) == [@marble, @pebble]
      end
    end

    test "are of no family where one of them has something left" do
      assert covering([@marble, @pebble_left], "marble-2-high") == []
      assert covering([@pebble_left, @marble], "marble-2-high") == []
      assert covering([@full, @marble, @pebble_left], "marble-2-high") == [@full]
      assert covering([@marble, %{@pebble | mark: :close}], "marble-2-high") == []
    end

    # A family with nothing left of its day goes no further, whatever is left of its week.
    test "are of a family by any of its lengths" do
      day = %{@marble | minutes: 1_440}
      week = %{@marble | used: 30, mark: :ok}
      assert covering([day, week], "marble-2-high") == [day]
      assert covering([week, day, @pebble], "marble-2-high") == [day, @pebble]
      assert covering([day, week, @pebble_left], "marble-2-high") == []
    end

    test "are of no family where the answer does not say that its families cover every model" do
      for limits <- [[@marble], [@marble, @pebble], [@marble, @pebble_left]],
          do: assert(reached(limits, "marble-2-high") == [])
    end

    test "are of a model with names by those alone, whatever the answer says of its labels" do
      assert covering([@of_one], "meadow-5-2") == [@of_one]
      assert covering([@of_one], "fern-2") == []
      assert covering([@of_one, @marble], "fern-2") == [@marble]
    end

    test "are none where no answer came, or none that could be read" do
      assert Usage.reached(Usage.unreadable(@at), "meadow-5-2") == []
      assert Usage.reached(nil, "meadow-5-2") == []
    end

    test "are told as an agent's are, with no row of a menu named" do
      assert Usage.lines([@full, @of_one]) == [
               %{length: "Week", used: 100, mark: :used_up, opens_at: 1_801_300_000},
               %{length: "5 hours", used: 100, mark: :used_up, model: "Meadow 5.2"}
             ]
    end

    test "are read back in that form and no other" do
      lines = [@full, @of_one] |> Usage.lines() |> json()
      assert Usage.lines?(lines)
      assert Usage.lines?(List.duplicate(hd(lines), 32))

      for wrong <- [
            nil,
            %{},
            [],
            List.duplicate(hd(lines), 33),
            [Map.put(hd(lines), "model_ids", [])],
            [Map.delete(hd(lines), "length")],
            [%{hd(lines) | "mark" => "high"}],
            [nil | lines]
          ],
          do: refute(Usage.lines?(wrong))
    end
  end
end
