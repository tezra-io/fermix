defmodule FermixCoding.ChangeTest do
  @moduledoc "What a step changed, in one form from both agents' own records."
  use ExUnit.Case, async: true
  alias FermixCoding.Change
  alias FermixCoding.Claude
  alias FermixCoding.Codex

  @dir "/work/orders"

  test "Claude Code and Codex tell one edit the same way" do
    lines = [
      " def total(order) do",
      "-  sum(order.lines)",
      "+  order.lines",
      "+  |> Enum.reject(& &1.void)",
      "+  |> sum()",
      " end"
    ]

    patch = [
      %{"oldStart" => 41, "oldLines" => 3, "newStart" => 41, "newLines" => 5} |> with_lines(lines)
    ]

    diff = Enum.join(["@@ -41,3 +41,5 @@" | lines], "\n") <> "\n"

    told = %{
      file_count: 1,
      files: [
        %{
          name: "lib/orders.ex",
          change: "modified",
          added: 3,
          removed: 1,
          lines: [
            %{k: "same", old: 41, new: 41, text: "def total(order) do"},
            %{k: "removed", old: 42, text: "  sum(order.lines)"},
            %{k: "added", new: 42, text: "  order.lines"},
            %{k: "added", new: 43, text: "  |> Enum.reject(& &1.void)"},
            %{k: "added", new: 44, text: "  |> sum()"}
          ]
        }
      ]
    }

    for files <- [claude("lib/orders.ex", patch), codex([update("lib/orders.ex", diff)])] do
      assert Change.shown(files) == told

      assert files |> hd() |> Change.diff() ==
               "--- a/lib/orders.ex\n+++ b/lib/orders.ex\n" <> diff
    end
  end

  test "five lines come first, from every place the edit reached, and the rest is said" do
    patch = [
      hunk(10, 10, [" a", " b", "-c", "+C", " d", " e", " f"]),
      hunk(90, 90, [" x", " y", "+Y", "+Z", " z"])
    ]

    assert %{files: [file]} = Change.shown(claude("lib/orders.ex", patch))

    assert file.lines == [
             %{k: "same", old: 11, new: 11, text: "b"},
             %{k: "removed", old: 12, text: "c"},
             %{k: "added", new: 12, text: "C"}
           ]

    assert %{added: 3, removed: 1, more: true} = file

    # With room for both places, the lines between them are one gap.
    near = [hunk(10, 10, [" a", "+b", " c"]), hunk(90, 91, [" x", "+y", " z"])]
    assert %{files: [file]} = Change.shown(claude("lib/orders.ex", near))

    assert file.lines == [
             %{k: "same", old: 10, new: 10, text: "a"},
             %{k: "added", new: 11, text: "b"},
             %{k: "gap"},
             %{k: "same", old: 90, new: 91, text: "x"},
             %{k: "added", new: 92, text: "y"}
           ]

    refute is_map_key(file, :more)
  end

  test "a line past 120 bytes is cut at a whole character, and says there is more" do
    long = "+" <> String.duplicate("a", 119) <> "é and more"
    assert %{files: [file]} = Change.shown(claude("lib/orders.ex", [hunk(1, 1, [long])]))
    cut = String.duplicate("a", 119)
    assert [%{k: "added", new: 1, text: ^cut, cut: true}] = file.lines
    assert file.more == true
  end

  test "a new file's every line is added, whichever agent wrote it" do
    text = "one\ntwo\n"
    created = %{"type" => "create", "content" => text, "structuredPatch" => []}
    whole = "--- a/notes.txt\n+++ b/notes.txt\n@@ -0,0 +1,2 @@\n+one\n+two\n"

    for files <- [claude("notes.txt", created), codex([change("notes.txt", "add", text)])] do
      assert %{files: [%{change: "added", added: 2, removed: 0, lines: lines}]} =
               Change.shown(files)

      assert lines == [%{k: "added", new: 1, text: "one"}, %{k: "added", new: 2, text: "two"}]
      assert files |> hd() |> Change.diff() == whole
    end

    # An empty one has no line to show, and is still said.
    assert Change.shown(codex([change("notes.txt", "add", "")])) == %{
             file_count: 1,
             files: [%{name: "notes.txt", change: "added", added: 0, removed: 0}]
           }
  end

  test "a file with no last line ending says so, as a diff does, and counts no line for it" do
    [file] = codex([change("notes.txt", "add", "one\ntwo")])
    assert Change.diff(file) =~ "+two\n\\ No newline at end of file\n"
    assert %{files: [%{added: 2, lines: [_, %{text: "two"}]}]} = Change.shown([file])

    marked = [
      hunk(1, 1, ["-a", "\\ No newline at end of file", "+b", "\\ No newline at end of file"])
    ]

    assert %{files: [file]} = Change.shown(claude("notes.txt", marked))
    assert %{added: 1, removed: 1} = file
    assert Enum.map(file.lines, & &1.text) == ["a", "b"]
    refute is_map_key(file, :more)
  end

  test "a deleted file's every line is removed, and a moved one names what it was" do
    [gone] = codex([change("old.txt", "delete", "one\n")])
    assert Change.diff(gone) == "--- a/old.txt\n+++ b/old.txt\n@@ -1,1 +0,0 @@\n-one\n"

    assert Change.shown([gone]).files == [
             %{
               name: "old.txt",
               change: "deleted",
               added: 0,
               removed: 1,
               lines: [%{k: "removed", old: 1, text: "one"}]
             }
           ]

    # Codex writes where a file went after its diff; that is no line of it.
    diff = "@@ -1,2 +1,2 @@\n a\n-b\n+c\n\n\nMoved to: #{@dir}/lib/new.ex"
    kind = %{"type" => "update", "move_path" => @dir <> "/lib/new.ex"}
    [moved] = codex([%{"path" => @dir <> "/lib/old.ex", "kind" => kind, "diff" => diff}])

    assert %{files: [%{name: "lib/new.ex", from: "lib/old.ex", change: "renamed"} = shown]} =
             Change.shown([moved])

    assert %{added: 1, removed: 1} = shown

    assert Change.diff(moved) ==
             "--- a/lib/old.ex\n+++ b/lib/new.ex\n@@ -1,2 +1,2 @@\n a\n-b\n+c\n"
  end

  # A harness that records a file's text before and after an edit, and no diff.
  test "two texts of a file differ by the lines a diff of them has" do
    old = Enum.map_join(1..20, "", &"bed #{&1}\n")
    new = old |> String.replace("bed 5\n", "bed 5a\nbed 5b\n") |> String.replace("bed 18\n", "")

    assert Change.between(old, new) == [
             %{
               old: 2,
               new: 2,
               lines: [
                 " bed 2",
                 " bed 3",
                 " bed 4",
                 "-bed 5",
                 "+bed 5a",
                 "+bed 5b",
                 " bed 6",
                 " bed 7",
                 " bed 8"
               ]
             },
             %{
               old: 15,
               new: 16,
               lines: [" bed 15", " bed 16", " bed 17", "-bed 18", " bed 19", " bed 20"]
             }
           ]

    assert old |> Change.between(new) |> Change.written() |> Change.unified() ==
             Change.between(old, new)

    # Two changes whose lines meet are one place.
    near = old |> String.replace("bed 5\n", "") |> String.replace("bed 11\n", "")
    assert [%{old: 2, lines: lines}] = Change.between(old, near)
    assert length(lines) == 13

    assert Change.between("sage\n", "sage\n") == []
    assert Change.between("", "sage\n") == Change.added("sage\n")
    assert Change.between("sage\n", "") == Change.removed("sage\n")
    assert [%{old: 1, new: 1, lines: ["-sage", "+dill"]}] = Change.between("sage\n", "dill\n")

    assert [%{lines: ["-sage", "\\ No newline at end of file", "+sage"]}] =
             Change.between("sage", "sage\n")
  end

  test "two texts too far apart to compare are all removed and all added" do
    text = fn word, lines -> Enum.map_join(1..lines, "", &"#{word} #{&1}\n") end
    bed = fn word -> "first\n" <> text.(word, 300) <> "path\n" <> text.(word, 300) <> "last\n" end
    assert [%{old: 1, new: 1, lines: lines}] = Change.between(bed.("sage"), bed.("dill"))
    assert length(lines) == 1_204
    assert Enum.take(lines, 2) == [" first", "-sage 1"]
    assert Enum.at(lines, 602) == "+dill 1"
    # The line both have in the middle is among those of each.
    assert Enum.filter(lines, &String.contains?(&1, "path")) == ["-path", "+path"]
  end

  test "a step of several files names eight, counts them all and draws the first with lines" do
    files =
      codex([
        change("empty.txt", "add", ""),
        update("lib/a.ex", "@@ -1,1 +1,1 @@\n-a\n+b\n")
        | for(n <- 1..8, do: update("lib/f#{n}.ex", "@@ -1,1 +1,1 @@\n-a\n+b\n"))
      ])

    assert %{file_count: 10, files: [empty, first | rest]} = Change.shown(files)
    assert length(rest) == 6
    refute is_map_key(empty, :lines)
    refute is_map_key(empty, :more)
    assert [%{k: "removed"}, %{k: "added"}] = first.lines
    refute is_map_key(first, :more)

    for file <- rest do
      refute is_map_key(file, :lines)
      assert %{added: 1, removed: 1, more: true} = file
    end
  end

  # The lines leave here or nowhere: no reader of a change can send them.
  test "a file Code never lists keeps every line on the computer, wherever it lies" do
    secret = "TOKEN=invented-value"
    diff = "@@ -1,1 +1,1 @@\n-#{secret}\n+#{secret}-2\n"

    kept = [
      {".env", ".env"},
      {"config/.env.local", "config/.env.local"},
      {".git/config", ".git/config"},
      {"node_modules/pad/index.js", "node_modules/pad/index.js"},
      {"keys/server.pem", "keys/server.pem"},
      {"Credentials.json", "Credentials.json"},
      {"/work/other/.env", ".env"},
      {"/work/.claude/memory/notes.txt", "notes.txt"},
      {@dir <> "/../.aws/notes.txt", "notes.txt"},
      {"../.ssh/notes.txt", "notes.txt"},
      {"~/.config/notes.txt", "notes.txt"}
    ]

    for {path, name} <- kept,
        files <- [
          claude(path, [hunk(1, 1, ["-" <> secret, "+#{secret}-2"])]),
          codex([update(path, diff)])
        ] do
      assert Change.shown(files) == %{
               file_count: 1,
               files: [%{name: name, change: "modified", added: 1, removed: 1, withheld: true}]
             }

      assert Change.diff(hd(files)) == nil
      refute inspect(files) =~ secret
    end

    # What a secret file was before a move is as secret after it.
    kind = %{"type" => "update", "move_path" => @dir <> "/plain.txt"}
    files = codex([%{"path" => @dir <> "/.env", "kind" => kind, "diff" => diff}])

    assert %{files: [%{name: "plain.txt", from: ".env", withheld: true}]} = Change.shown(files)
    refute inspect(files) =~ secret
  end

  # An agent often works in a checkout beside its session's own.
  test "a file outside the folder shows its lines under its own name, never its path" do
    diff = "@@ -1,1 +1,1 @@\n-a\n+b\n"

    for path <- [
          "/work/other/notes.txt",
          @dir <> "/../other/notes.txt",
          "../other/notes.txt",
          "~/other/notes.txt"
        ],
        files <- [claude(path, [hunk(1, 1, ["-a", "+b"])]), codex([update(path, diff)])] do
      assert %{files: [%{name: "notes.txt", lines: [_, _]} = file]} = Change.shown(files)
      refute is_map_key(file, :withheld)
      assert Change.diff(hd(files)) == "--- a/notes.txt\n+++ b/notes.txt\n" <> diff
      refute inspect(files) =~ "other"
    end
  end

  test "a file with no text is named with what happened to it and no totals" do
    files = codex([change("blob.bin", "add", "a" <> <<0>> <> "b\n")])

    assert Change.shown(files) == %{
             file_count: 1,
             files: [%{name: "blob.bin", change: "added"}]
           }

    assert Change.diff(hd(files)) == nil
  end

  # A turn runs on whatever its CLI writes of an edit.
  test "a record in a form Fermix does not know names its file and shows nothing of it" do
    named = %{file_count: 1, files: [%{name: "a.txt", change: "modified"}]}

    for patch <- [
          [%{"oldStart" => 1, "newStart" => 1}],
          [hunk("1", 1, ["+a"])],
          [hunk(1, 1, "+a")],
          [hunk(1, 1, ["+a", nil])],
          [hunk(1, 1, ["+a", "no mark"])],
          ["@@ -1,1 +1,1 @@"]
        ] do
      assert Change.shown(claude("a.txt", patch)) == named, inspect(patch)
    end

    assert Change.shown(claude("a.txt", %{"type" => "create", "content" => nil})) ==
             put_in(named, [:files, Access.at(0), :change], "added")

    assert codex([%{"path" => nil, "kind" => %{"type" => "add"}, "diff" => "a"}]) == []

    assert codex([%{"path" => @dir <> "/a.txt", "kind" => %{"type" => "add"}, "diff" => nil}]) ==
             []
  end

  test "a step that did not end well, or is no edit, changed nothing" do
    for status <- ["inProgress", "failed", "declined"] do
      item = %{
        "type" => "fileChange",
        "status" => status,
        "changes" => [change("a.txt", "add", "a\n")]
      }

      assert Codex.Items.changes(item, @dir) == []
    end

    failed = row("a.txt", [hunk(1, 1, ["+a"])])

    assert Claude.Items.changes(
             put_in(failed, ["message", "content", Access.at(0), "is_error"], true),
             @dir
           ) == []

    assert Claude.Items.changes(%{failed | "toolUseResult" => "Error: no such file"}, @dir) == []
    assert Claude.Items.changes(%{failed | "toolUseResult" => %{"stdout" => "ok"}}, @dir) == []
    assert Claude.Items.changes(%{"type" => "assistant"}, @dir) == []
    assert Codex.Items.changes(%{"type" => "commandExecution"}, @dir) == []
    assert Change.shown([]) == nil
  end

  defp claude(name, patch) when is_list(patch),
    do: Claude.Items.changes(row(name, patch), @dir)

  defp claude(name, %{} = result),
    do:
      Claude.Items.changes(
        row(name, []) |> Map.update!("toolUseResult", &Map.merge(&1, result)),
        @dir
      )

  defp row(name, patch) do
    %{
      "type" => "user",
      "toolUseResult" => %{"filePath" => path(name), "structuredPatch" => patch},
      "message" => %{
        "content" => [%{"type" => "tool_result", "tool_use_id" => "e1", "content" => "Done"}]
      }
    }
  end

  defp codex(changes),
    do:
      Codex.Items.changes(
        %{"type" => "fileChange", "status" => "completed", "changes" => changes},
        @dir
      )

  defp update(name, diff),
    do: change(name, "update", diff) |> put_in(["kind", "move_path"], nil)

  defp change(name, type, diff),
    do: %{"path" => path(name), "kind" => %{"type" => type}, "diff" => diff}

  defp path("/" <> _ = path), do: path
  defp path("~" <> _ = path), do: path
  defp path(".." <> _ = path), do: path
  defp path(name), do: @dir <> "/" <> name

  defp hunk(old, new, lines), do: with_lines(%{"oldStart" => old, "newStart" => new}, lines)
  defp with_lines(hunk, lines), do: Map.put(hunk, "lines", lines)
end
