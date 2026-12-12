defmodule FermixCore.Trips.PlacingTest do
  # M89 §04, R2#1: what a lookup's outcome does to the op that gave the place,
  # and what the store's transaction does with a model's write of a stop's
  # place, in any form, when the stop changed since the call read the trip.
  # Pure: a call as `Trips.Shape` makes it, and outcomes as `Trips.Lookup`
  # answers them.
  use ExUnit.Case, async: true

  alias FermixCore.Trips.Placing
  alias FermixCore.Trips.Shape

  # Every name and point here is invented.
  @record %{
    name: "Cais Velho",
    location: %{latitude: 41.1408, longitude: -8.6142},
    address: "2 Rua Inventada, Varonne"
  }

  @not_placed [
    {:none, :not_found},
    {:none, :no_location},
    {:none, :rate_limited},
    {:none, :deadline},
    {:none, {:failed, "network: unreachable"}},
    {:none, {:no_backend, "auth_failed: missing Brave API key"}},
    {:offered, %{@record | name: "Harbour Rooms"}},
    # A record too large to keep is not placed either.
    {:placed, Map.put(@record, :apple_place_id, String.duplicate("I", 300))}
  ]

  defp shaped(op) do
    {:ok, call} = Shape.call(%{"trip" => "Varonne", "ops" => [op]})
    call
  end

  defp shaped_ops(ops) do
    {:ok, call} = Shape.call(%{"trip" => "Varonne", "ops" => ops})
    call
  end

  test "an edit's lookup that does not place keeps the stop's place; the rest still lands" do
    call = shaped(%{"op" => "edit", "n" => 4, "time" => "11:00", "place" => "Cais Velho"})

    for outcome <- @not_placed do
      assert {%{ops: [op]}, [{1, _outcome}]} = Placing.placed_call(call, [{1, outcome}])
      assert match?(%{place: :keep, time: "11:00"}, op), inspect({outcome, op})
    end
  end

  test "an add's lookup that does not place saves the stop without one" do
    call = shaped(%{"op" => "add", "text" => "Quay", "day" => 1, "place" => "Cais Velho"})

    for outcome <- @not_placed do
      assert {%{ops: [%{place: nil}]}, [{1, _outcome}]} =
               Placing.placed_call(call, [{1, outcome}])
    end
  end

  test "a placed record is what the stop keeps, on an add or an edit" do
    for op <- [
          %{"op" => "add", "text" => "Quay", "day" => 1, "place" => "Cais Velho"},
          %{"op" => "edit", "n" => 4, "place" => "Cais Velho"}
        ] do
      assert {%{ops: [%{place: %{"name" => "Cais Velho"}}]}, [{1, {:placed, _place}}]} =
               Placing.placed_call(shaped(op), [{1, {:placed, @record}}])
    end
  end

  describe "a stop's place written while the trip changed" do
    @quay %{
      "name" => "Cais Velho",
      "location" => %{"latitude" => 41.1408, "longitude" => -8.6142}
    }
    @market %{"name" => "Mercado", "location" => %{"latitude" => 41.1421, "longitude" => -8.6102}}
    @since ~U[2031-06-02 14:00:00.000000Z]

    defp row(kind, n, place \\ nil),
      do: %{id: "ti_row#{n}", n: n, kind: kind, place: place, dirty: nil}

    # Day [1] with stops [2] (placed at the quay) and [3] (no place), and
    # the waits beside them, by row id.
    defp loaded(fields \\ %{}, waits \\ %{}) do
      stops = Map.merge(%{2 => @quay, 3 => nil}, fields)
      rows = [row(:day, 1) | for({n, place} <- Enum.sort(stops), do: row(:stop, n, place))]
      %{rows: rows, waits: waits}
    end

    # A wait as the store decodes it.
    defp wait(n, words, since \\ @since) do
      %{
        row_id: "ti_row#{n}",
        words: words,
        reason: :computer_away,
        since: since,
        tries: 0,
        outside: false
      }
    end

    # The call as given, as its lookups left it (every place given placed),
    # and the positions of the ops that gave a place.
    defp placed(ops) do
      call = shaped_ops(ops)
      given = for {%{place: {_kind, _value}}, index} <- Enum.with_index(call.ops, 1), do: index
      {placed, _outcomes} = Placing.placed_call(call, Enum.map(given, &{&1, {:placed, @record}}))
      {call, placed, given}
    end

    # Every way a call writes [2]'s place, each with its time: words whose
    # lookup placed a record, words that wait, words that placed nothing (the
    # last two keep the stop's place in the op), and a clear. Each is the call
    # as given, as its lookups left it, and the positions of the ops that gave
    # place words.
    defp forms do
      words =
        shaped_ops([%{"op" => "edit", "n" => 2, "time" => "09:00", "place" => "Cais Velho"}])

      clear = shaped_ops([%{"op" => "edit", "n" => 2, "time" => "09:00", "place" => ""}])

      looked_up =
        for outcome <- [{:placed, @record}, {:none, :computer_away}, {:none, :not_found}] do
          {placed, _outcomes} = Placing.placed_call(words, [{1, outcome}])
          {words, placed, [1]}
        end

      looked_up ++ [{clear, clear, []}]
    end

    @edits [
      %{"op" => "edit", "n" => 2, "time" => "09:00", "place" => "Cais Velho"},
      %{"op" => "edit", "n" => 3, "place" => "Cais Velho"}
    ]

    test "what the call read: what each stop an edit gives words, a link or a clear held" do
      ops =
        @edits ++
          [
            %{"op" => "edit", "n" => 3, "note" => "No place given"},
            %{"op" => "add", "text" => "New", "day" => 1, "place" => "Cais Velho"},
            # A stop the call makes is not in the rows read.
            %{"op" => "edit", "n" => 4, "place" => "Cais Velho"}
          ]

      waiting = loaded(%{}, %{"ti_row3" => wait(3, "Prado")})

      assert Placing.places_read(shaped_ops(ops), waiting) == %{
               "ti_row2" => %{place: @quay, wait: nil},
               "ti_row3" => %{place: nil, wait: {"Prado", @since}}
             }

      clear = shaped_ops([%{"op" => "edit", "n" => 2, "place" => ""}])
      assert Placing.places_read(clear, loaded()) == %{"ti_row2" => %{place: @quay, wait: nil}}

      timed = shaped_ops([%{"op" => "edit", "n" => 2, "time" => "10:00"}])
      assert Placing.places_read(timed, loaded()) == %{}
      assert Placing.clears?(clear) and not Placing.clears?(timed)
    end

    test "a stop that still holds what the call read takes the call's write, in every form" do
      for {call, placed, given} <- forms(), now <- [loaded(), loaded(%{3 => @market})] do
        read = Placing.places_read(call, loaded())
        assert Placing.leave_changed(placed, now, given, read) == {placed, []}
      end

      # A wait read, standing as it was read, is no change either.
      waiting = loaded(%{}, %{"ti_row2" => wait(2, "Prado")})

      for {call, placed, given} <- forms() do
        read = Placing.places_read(call, waiting)
        assert Placing.leave_changed(placed, waiting, given, read) == {placed, []}
      end
    end

    # Whoever wrote between the read and the commit: what the stop holds for
    # its place is its place and its wait together, so a wait ending without a
    # place (the placer finding nothing, or giving up) is a change as well.
    test "a stop whose place or wait changed since keeps it, in every form, and the rest lands" do
      read_waiting = loaded(%{}, %{"ti_row2" => wait(2, "Prado")})

      changes = [
        {loaded(), loaded(%{2 => @market})},
        {loaded(), loaded(%{2 => nil})},
        {loaded(), loaded(%{}, %{"ti_row2" => wait(2, "Prado")})},
        {read_waiting, loaded(%{}, %{"ti_row2" => wait(2, "Ribeira")})},
        {read_waiting, loaded(%{}, %{"ti_row2" => wait(2, "Prado", ~U[2031-06-02 14:00:01Z])})},
        {read_waiting, loaded()}
      ]

      for {call, placed, given} <- forms(), {then, now} <- changes do
        read = Placing.places_read(call, then)

        assert {%{ops: [%{place: :keep, time: "09:00"}]}, [1]} =
                 Placing.leave_changed(placed, now, given, read)
      end
    end

    test "only the op whose stop changed is left; the call's others stand" do
      {call, placed, given} = placed(@edits)
      read = Placing.places_read(call, loaded())

      for {now, index} <- [{loaded(%{2 => @market}), 1}, {loaded(%{3 => @market}), 2}] do
        assert {%{ops: ops}, [^index]} = Placing.leave_changed(placed, now, given, read)
        assert %{place: :keep} = Enum.at(ops, index - 1)
        assert List.delete_at(ops, index - 1) == List.delete_at(placed.ops, index - 1)
      end
    end

    test "a stop the call never read keeps its place; one the store does not hold is untouched" do
      for {_call, placed, given} <- forms() do
        # Nothing read: the stop holds nothing the call read.
        assert {%{ops: [%{place: :keep}]}, [1]} =
                 Placing.leave_changed(placed, loaded(), given, %{})

        # The transaction loaded no such stop: the call makes it, or the
        # store refuses the op as it does any row that is gone.
        no_stop = %{rows: [row(:day, 1)], waits: %{}}
        assert Placing.leave_changed(placed, no_stop, given, %{}) == {placed, []}
      end
    end

    test "an add, an edit that gives no place, and a whole place are never held back" do
      {_call, added, given} =
        placed([%{"op" => "add", "text" => "New", "day" => 1, "place" => "Cais Velho"}])

      assert Placing.leave_changed(added, loaded(%{2 => @market}), given, %{}) == {added, []}

      timed = shaped_ops([%{"op" => "edit", "n" => 2, "time" => "10:00"}])
      assert Placing.leave_changed(timed, loaded(%{2 => @market}), [], %{}) == {timed, []}

      # A whole place, as a device's edit carries one, names no lookup.
      whole = %{trip: "tr_x", ops: [%{op: :edit, n: {:id, "ti_row2"}, text: nil, place: @market}]}
      assert Placing.leave_changed(whole, loaded(), [], %{}) == {whole, []}
    end

    test "the answer's placements name every op left, a clear's included, in the call's order" do
      {_call, placed, _given} = placed(@edits)
      applied = %{rows: loaded(%{2 => @market}).rows, removed_rows: [], places_left: [1]}
      outcomes = [{1, {:placed, @quay}}, {2, {:placed, @quay}}]

      assert [
               %{row: %{n: 2}, outcome: {:none, :place_changed}, kept: false, ref: 1},
               %{row: %{n: 3}, outcome: {:placed, _place}, kept: false, ref: 2}
             ] = Placing.placements(placed, applied, outcomes)

      cleared =
        shaped_ops([
          %{"op" => "edit", "n" => 3, "place" => "Cais Velho"},
          %{"op" => "edit", "n" => 2, "place" => ""}
        ])

      {cleared, _outcomes} = Placing.placed_call(cleared, [{1, {:placed, @record}}])
      applied = %{applied | places_left: [2]}

      assert [
               %{row: %{n: 3}, outcome: {:placed, _place}, ref: 1},
               %{row: %{n: 2}, outcome: {:none, :place_changed}, kept: false, ref: 2}
             ] = Placing.placements(cleared, applied, [{1, {:placed, @quay}}])
    end
  end
end
