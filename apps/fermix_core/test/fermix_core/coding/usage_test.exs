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
  end
end
