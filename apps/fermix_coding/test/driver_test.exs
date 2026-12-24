defmodule FermixCoding.DriverTest do
  use ExUnit.Case, async: true
  alias FermixCoding.Driver
  alias FermixCoding.Wire

  @dir "/work/bookshelf"
  @home "/Users/reader"

  test "the engine reads a steer the provider holds, and one it took, each by its own event" do
    assert {:ok, %{}, [{:event, held}]} = Driver.queued(%{}, "steer")
    assert held == %{"type" => "queued", "control" => "steer"}
    assert {:ok, %{}, [{:event, taken}]} = Driver.accepted(%{}, "steer")
    assert {Wire.queued_control(held), Wire.accepted(held)} == {{:ok, "steer"}, :error}
    assert {Wire.queued_control(taken), Wire.accepted(taken)} == {:error, {:ok, "steer"}}
    assert Wire.queued_control(%{held | "control" => "answer"}) == :error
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
