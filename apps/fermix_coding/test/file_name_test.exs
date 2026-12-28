defmodule FermixCoding.FileNameTest do
  use ExUnit.Case, async: true
  alias FermixCoding.FileName

  @dir "/work/orders"

  test "a file is named from the session's folder, or by its own name alone outside it" do
    for {path, name} <- [
          {"/work/orders/lib/a.ex", "lib/a.ex"},
          {"/work/orders/lib/../b.ex", "b.ex"},
          {"lib/a.ex", "lib/a.ex"},
          {"/work/orders-2/a.ex", "a.ex"},
          {"/work/orders/../a.ex", "a.ex"},
          {"../a.ex", "a.ex"},
          {"~/a.ex", "a.ex"}
        ] do
      assert FileName.named(path, @dir) == name, path
      assert FileName.shown?(path, @dir), path
    end

    assert FileName.named("/work/orders/a.ex", nil) == "a.ex"
  end

  # The folder's own place is the owner's choice; a file outside it is judged
  # by every folder on the way to it.
  test "what a hidden file holds is not shown, inside the folder or out" do
    for path <- [
          "lib/.env",
          "/work/.claude/a.ex",
          "../.ssh/a.ex",
          "~/.config/a.ex",
          "/keys/a.pem"
        ],
        do: refute(FileName.shown?(path, @dir), path)

    assert FileName.shown?("/home/.trees/orders/a.ex", "/home/.trees/orders")
    refute FileName.shown?("../a.ex", nil)
  end

  test "Code never shows a dot name, a secret or an excluded folder, wherever it stands in a path" do
    for name <- ["a.ex", "lib/a.ex", "environment.txt", "keys/readme.md"],
        do: assert(FileName.visible?(name), name)

    for name <- [
          "",
          ".env",
          "lib/.env",
          "Node_Modules/a.js",
          "certs/a.PEM",
          "auth.json",
          "a\nb",
          String.duplicate("a", 256)
        ],
        do: refute(FileName.visible?(name), inspect(name))
  end
end
