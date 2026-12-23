defmodule FermixCore.Coding.HistoryPageTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Executor.HistoryPage
  alias FermixCore.Coding.Protocol

  defp item(id, bytes \\ 10),
    do: %{kind: "reply", item_id: id, text: String.duplicate("a", bytes)}

  defp ids({items, _turns}), do: Enum.map(items, & &1.item_id)

  test "a page takes a record's last items first and says how many of its first ones are left" do
    page = HistoryPage.new()
    assert {0, page} = HistoryPage.take(page, [item("d")], nil, 3)
    assert {1, full} = HistoryPage.take(page, [item("a"), item("b"), item("c")], nil, 3)
    assert ids(HistoryPage.shown(full)) == ~w(b c d)
    assert {1, ^full} = HistoryPage.take(full, [item("z")], nil, 3)
    assert {0, ^full} = HistoryPage.take(full, [], nil, 3)
  end

  test "a page holds 28,000 bytes, its items' turns counted, or one longer item alone" do
    near = item("a", 9_000)
    assert {0, page} = HistoryPage.take(HistoryPage.new(), [near, near, near], nil, 50)
    assert {1, ^page} = HistoryPage.take(page, [near], nil, 50)
    assert {0, page} = HistoryPage.take(page, [item("s", 200)], nil, 50)
    {items, _} = page |> HistoryPage.met(String.duplicate("r", 43)) |> HistoryPage.shown()
    assert byte_size(Jason.encode!(items)) in 27_000..28_000

    long = item("l", 100_000)
    assert {1, _} = HistoryPage.take(page, [long], nil, 50)
    assert {0, alone} = HistoryPage.take(HistoryPage.new(), [long], nil, 50)
    assert ids(HistoryPage.shown(alone)) == ["l"]
    assert {1, _} = HistoryPage.take(alone, [item("s")], nil, 50)
  end

  test "an item no line can carry is a gap in its place, under its ID and in its turn" do
    huge = Map.put(item("h", Protocol.item_bytes()), :turn_ref, "t1")
    assert {0, page} = HistoryPage.take(HistoryPage.new(), [huge, item("b")], nil, 50)
    gap = %{kind: "gap", reason: "item_too_large", item_id: "h", turn_ref: "t1"}
    assert {[^gap, %{item_id: "b"}], _} = HistoryPage.shown(page)
  end

  test "items take the turn met after them, each turn the model of its last reply" do
    take = fn page, id, model ->
      {0, page} = HistoryPage.take(page, [item(id)], model, 50)
      page
    end

    page =
      HistoryPage.new()
      |> take.("a4", "meadow-5-2")
      |> take.("a3", "meadow-4-9")
      |> HistoryPage.met("t2")
      |> take.("a2", nil)
      |> HistoryPage.met("t1")

    assert {items, turns} = HistoryPage.shown(page)

    assert Enum.map(items, &{&1.item_id, &1.turn_ref}) == [
             {"a2", "t1"},
             {"a3", "t2"},
             {"a4", "t2"}
           ]

    assert turns == [%{turn_ref: "t1", model: nil}, %{turn_ref: "t2", model: "meadow-5-2"}]

    # The place a page ends at can be in the turn met last on it.
    assert page |> take.("a1", nil) |> HistoryPage.met(nil) |> HistoryPage.shown() ==
             {[Map.delete(item("a1"), :turn_ref) | items], turns}

    met = HistoryPage.new() |> take.("a4", "meadow-5-2") |> HistoryPage.met("t2")
    assert met |> HistoryPage.met("t2") |> HistoryPage.shown() == HistoryPage.shown(met)
  end

  test "an item outside any turn keeps out of the one met after it" do
    outside = HistoryPage.outside([item("c")])
    {0, page} = HistoryPage.take(HistoryPage.new(), [item("a") | outside], nil, 50)
    {[asked, command], turns} = page |> HistoryPage.met("t1") |> HistoryPage.shown()
    assert asked.turn_ref == "t1" and command == item("c")
    assert turns == [%{turn_ref: "t1", model: nil}]
  end
end
