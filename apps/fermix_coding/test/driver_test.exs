defmodule FermixCoding.DriverTest do
  use ExUnit.Case, async: true
  alias FermixCoding.Driver
  alias FermixCoding.Wire

  @dir "/work/bookshelf"
  @home "/Users/reader"

  test "the engine reads a steer the provider holds, and one it took, each by its own event" do
    steer = {:ok, "steer", "s1"}
    assert {:ok, %{}, [{:event, held}]} = Driver.queued(%{}, "steer", "s1")
    assert held == %{"type" => "queued", "control" => "steer", "ref" => "s1"}
    assert {:ok, %{}, [{:event, taken}]} = Driver.accepted(%{}, "steer", "s1")
    assert {Wire.queued_control(held), Wire.accepted(held)} == {steer, :error}
    assert {Wire.queued_control(taken), Wire.accepted(taken)} == {:error, steer}

    # Several can be on their way at once, so one that names none is no steer's.
    for odd <- [%{held | "control" => "answer"}, Map.delete(held, "ref"), %{held | "ref" => 1}],
        do: assert(Wire.queued_control(odd) == :error)

    assert Wire.accepted(Map.delete(taken, "ref")) == :error
  end

  test "a control the provider no longer takes says why, and a steer which one it is" do
    assert {:ok, %{}, [{:event, refused}]} = Driver.rejected(%{}, "steer", "s1")
    assert Wire.rejected(refused) == {:ok, "steer", "not_steerable", "s1"}
    assert Wire.rejected(Map.delete(refused, "ref")) == :error
    assert {:ok, %{}, [{:event, stop}]} = Driver.rejected(%{}, "interrupt")
    assert Wire.rejected(stop) == {:ok, "interrupt", "not_running", nil}
  end

  test "the stop of one step is taken or refused under its own name, a refusal in words" do
    assert {:ok, %{}, [{:event, taken}]} = Driver.accepted(%{}, "stop_step", "p1")
    assert Wire.accepted(taken) == {:ok, "stop_step", "p1"}
    assert Wire.accepted(Map.delete(taken, "ref")) == :error
    assert Wire.queued_control(%{taken | "type" => "queued"}) == :error

    for {words, line} <- [{"No task\n shed", "No task shed"}, {nil, nil}, {%{"a" => 1}, nil}] do
      assert {:ok, %{}, [{:event, refused}]} = Driver.rejected(%{}, "stop_step", "p1", words)
      assert Wire.rejected(refused) == {:ok, "stop_step", "not_stopped", "p1"}
      assert Wire.rejection_words(refused) == line
      assert Wire.rejected(Map.delete(refused, "ref")) == :error
    end
  end

  # The bound is of the note as JSON.
  test "a harness's note on its plan goes to the engine as it is, and one too long to nobody" do
    note = %{"shelf" => %{"used" => 0.4, "rows" => [nil, "a word"]}}
    assert Driver.usage_note(note) == [{:event, %{"type" => "usage_note", "note" => note}}]

    around = byte_size(Jason.encode!(%{"a" => ""}))
    full = %{"a" => String.duplicate("n", 8_192 - around)}
    assert [{:event, %{"note" => ^full}}] = Driver.usage_note(full)
    assert Driver.usage_note(%{"a" => full["a"] <> "n"}) == []
  end

  # The bound is of the event as JSON, which goes to the engine as one line.
  test "a list its program said goes with the word that it changed, 500 entries and one line of it" do
    entry = fn name, text -> %{"name" => name, "description" => text} end
    listed = fn {:event, %{"type" => "commands_changed", "listed" => listed}} -> listed end
    many = for n <- 1..600, do: entry.("crate-#{n}", "Count the crates")
    assert many |> Driver.commands_changed() |> listed.() == Enum.take(many, 500)

    around = %{"type" => "commands_changed", "listed" => [entry.("a", ""), entry.("b", "")]}
    room = 262_144 - byte_size(Jason.encode!(around))
    full = [entry.("a", "row"), entry.("b", String.duplicate("n", room - 3))]
    assert {:event, event} = Driver.commands_changed(full)
    assert {event["listed"], byte_size(Jason.encode!(event))} == {full, 262_144}

    # One that does not fit costs those behind it nothing.
    [first, last] = full
    {long, short} = {%{last | "description" => last["description"] <> "n"}, entry.("c", "")}
    assert [first, long, short] |> Driver.commands_changed() |> listed.() == [first, short]
  end

  test "the engine reads that word with a list and without one" do
    listed = [%{"name" => "prune", "description" => ""}]
    assert {:event, alone} = Driver.commands_changed()
    assert {:event, with_it} = Driver.commands_changed(listed)
    assert {Wire.listed(alone), Wire.listed(with_it)} == {{:ok, nil}, {:ok, listed}}
    assert Wire.listed(%{with_it | "listed" => []}) == {:ok, []}

    for odd <- [nil, "prune", ["prune"], [%{"name" => "prune"}], [%{hd(listed) | "name" => 7}]],
        do: assert(Wire.listed(%{with_it | "listed" => odd}) == :error)

    assert Wire.listed(%{with_it | "type" => "usage_note"}) == :error
  end

  # A card names a path inside the session's folder from it, and any other
  # path in full, the owner's home written as `~`.
  test "a path inside the session's folder is shown from it, the folder itself as ." do
    assert Driver.shown_path(@dir <> "/.claude/settings.local.json", @dir, @home) ==
             ".claude/settings.local.json"

    assert Driver.shown_path(@dir, @dir, @home) == "."
    assert Driver.shown_path(@dir <> "/", @dir <> "/", @home) == "."
    assert Driver.shown_path(@dir <> "/lib/shelf.ex", @dir <> "/", @home) == "lib/shelf.ex"
    assert Driver.shown_path(@dir <> "/lib/../README.md", @dir, @home) == "README.md"
    assert Driver.shown_path("lib/shelf.ex", @dir, @home) == "lib/shelf.ex"
    assert Driver.shown_path("/lib/shelf.ex", "/", @home) == "lib/shelf.ex"
  end

  test "a path outside the folder stays whole, with the owner's home as ~" do
    assert Driver.shown_path("/etc/hosts", @dir, @home) == "/etc/hosts"
    assert Driver.shown_path(@home <> "/.zshrc", @dir, @home) == "~/.zshrc"
    assert Driver.shown_path(@home, @dir, @home) == "~"
    assert Driver.shown_path(@home <> "/", @dir, @home <> "/") == "~"

    assert Driver.shown_path("/Users/readers/notes.txt", @dir, @home) ==
             "/Users/readers/notes.txt"

    assert Driver.shown_path(@home <> "/.zshrc", @dir, nil) == @home <> "/.zshrc"
    assert Driver.shown_path(@dir <> "/../ledger/a.txt", @dir, @home) == "/work/ledger/a.txt"
    assert Driver.shown_path("../ledger/a.txt", @dir, @home) == "/work/ledger/a.txt"
    assert Driver.shown_path("~/notes.txt", @dir, @home) == "~/notes.txt"
  end

  test "a sibling folder whose name starts with the folder's is outside it" do
    assert Driver.shown_path("/work/bookshelf2/a.txt", @dir, @home) == "/work/bookshelf2/a.txt"
    assert Driver.shown_path("/work/bookshelf.bak", @dir, @home) == "/work/bookshelf.bak"
  end

  test "a folder under the home names its own paths from itself, and others from ~" do
    dir = @home <> "/bookshelf"
    assert Driver.shown_path(dir <> "/a.txt", dir, @home) == "a.txt"
    assert Driver.shown_path(@home <> "/ledger/b.txt", dir, @home) == "~/ledger/b.txt"
  end
end
