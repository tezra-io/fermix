defmodule FermixCore.Coding.ActivityTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Protocol

  defp initial, do: %{seq: 0, items: [], cards: %{}, r: %{turn_id: "turn"}}
  defp row(s, kind, attrs), do: Activity.append(s, Map.put(attrs, "kind", kind))

  test "a turn announces only a status the contract lists" do
    scope = %{executor_id: "studio_02", home: "home", owner: "owner", opts: [registry: nil]}

    for status <- Protocol.turn_status_atoms(),
        do: assert(Activity.publish(scope, %{task_id: "task_01"}, status) == :ok)

    assert_raise FunctionClauseError, fn ->
      Activity.publish(scope, %{task_id: "task_01"}, :paused)
    end
  end

  test "a kind the contract does not list never enters the view" do
    for kind <- ~w(attachment edit) do
      assert Activity.append(initial(), %{"kind" => kind, "item_id" => "a1"}) == initial()
    end
  end

  test "hidden events never consume a phone cursor or replace the public item" do
    s = row(initial(), "reply", %{"text" => "first", "item_id" => "r1"})
    assert %{seq: 1, items: [_]} = Activity.snapshot(s, :phone, 0)

    burst =
      Enum.reduce(1..250, s, fn i, a ->
        a
        |> row("summary", %{"text" => "summary-#{i}", "phase" => "delta", "item_id" => "summary"})
        |> row("usage", %{"output" => i, "reasoning" => 42, "scope" => "thread"})
        |> row("reasoning", %{"text" => "hidden", "signature" => "hidden"})
      end)

    assert %{seq: 1, items: [], resync: false} = Activity.snapshot(burst, :phone, 1)

    visible =
      row(burst, "command", %{
        "command" => "private command",
        "phase" => "started",
        "item_id" => "cmd"
      })

    phone = Activity.snapshot(visible, :phone, 1)
    assert %{seq: 2, items: [%{"kind" => "command", "seq" => 2}], resync: false} = phone
    for secret <- ~w(hidden summary private reasoning usage), do: refute(inspect(phone) =~ secret)
    desktop = Activity.snapshot(visible, :desktop, 0)
    assert inspect(desktop) =~ "private command"
    refute inspect(desktop) =~ "hidden"

    assert [%{"output" => 250, "scope" => "thread"}] =
             Enum.filter(desktop.items, &(&1["kind"] == "usage"))
  end

  test "the message that started the turn stays first however long the turn runs" do
    said = %{"kind" => "user", "text" => "Count the crates", "turn_ref" => "t1"}
    files = [%{kind: "picture"}, %{kind: "file", name: "crates.csv"}]
    s = Activity.opening(initial(), Map.put(said, "attachments", files))

    long =
      Enum.reduce(1..120, s, fn i, s ->
        row(s, "command", %{"item_id" => "c#{i}", "phase" => "final"})
      end)

    for client <- [:phone, :desktop] do
      assert %{seq: 1, items: [first], resync: false} = Activity.snapshot(s, client, 0)
      assert first == Map.merge(said, %{"seq" => 1, "attachments" => files})
      assert %{items: [^first | rest]} = Activity.snapshot(long, client, 0)
      assert length(rest) == 48 and Enum.all?(rest, &(&1["kind"] == "command"))
      # A reader that has it is not sent it again.
      assert %{items: [%{"item_id" => "c120"}]} = Activity.snapshot(long, client, 120)
    end
  end

  test "the longest message a turn can start with comes whole, with the turn's steps" do
    text = String.duplicate(<<1>>, 49_152)
    said = %{"kind" => "user", "text" => text, "turn_ref" => "t1"}
    s = initial() |> Activity.opening(said) |> row("reply", %{"text" => "Done", "item_id" => "r"})

    assert %{items: [%{"text" => ^text, "turn_ref" => "t1"}, %{"text" => "Done"}], resync: false} =
             Activity.snapshot(s, :phone, 0)
  end

  test "delta bursts become one replaceable item, and the settled item replaces its partial" do
    s =
      Enum.reduce(1..25, initial(), fn _, s ->
        row(s, "reply", %{"item_id" => "line", "phase" => "delta", "text" => "a"})
      end)

    assert [%{"text" => text, "phase" => "partial"}] = Activity.snapshot(s, :phone, 0).items
    assert text == String.duplicate("a", 25)
    final = row(s, "reply", %{"item_id" => "line", "phase" => "final", "text" => "done"})
    assert [%{"text" => "done", "phase" => "final"}] = Activity.snapshot(final, :desktop, 0).items
  end

  test "a streamed reply past its bound keeps its text cut there and says so until it ends" do
    # One byte first, so the bound falls inside a two-byte character.
    chunk = String.duplicate("é", 40_000)
    s = row(initial(), "reply", %{"phase" => "delta", "text" => "a"})

    s =
      Enum.reduce(1..4, s, fn _, s -> row(s, "reply", %{"phase" => "delta", "text" => chunk}) end)

    cut = "a" <> String.duplicate("é", 131_071)

    for client <- [:phone, :desktop] do
      assert [%{"text" => ^cut, "phase" => "partial", "truncated" => true}] =
               Activity.snapshot(s, client, 0).items
    end

    s = row(s, "reply", %{"phase" => "delta", "text" => "more"})

    assert [%{"text" => ^cut, "phase" => "partial", "truncated" => true}] =
             Activity.snapshot(s, :desktop, 0).items

    final = row(s, "reply", %{"item_id" => "r1", "phase" => "final", "text" => "done"})

    assert [%{"text" => "done", "phase" => "final"} = ended] =
             Activity.snapshot(final, :phone, 0).items

    refute Map.has_key?(ended, "truncated")
  end

  # Reads the view as an app does: what it holds of the one reply, with what
  # came after the position it last read.
  defp read(s, client, {held, position}) do
    view = Activity.snapshot(s, client, position)

    text =
      case view.items do
        [] -> held
        [%{"text_offset" => at, "text" => rest}] when at == byte_size(held) -> held <> rest
        [%{"text" => whole} = item] when not is_map_key(item, "text_offset") -> whole
      end

    {text, view.seq}
  end

  test "a reader of a streamed reply is sent only what came since it last read" do
    streamed = fn s, text -> row(s, "reply", %{"phase" => "delta", "text" => text}) end
    s = initial() |> streamed.("One é") |> streamed.(" two")

    for client <- [:phone, :desktop] do
      first = {_, position} = read(s, client, {"", 0})
      assert first == {"One é two", 2}
      later = s |> streamed.(" three") |> streamed.(" ☀")

      assert [%{"text" => " three ☀", "text_offset" => 10, "phase" => "partial"} = part] =
               Activity.snapshot(later, client, position).items

      assert Map.keys(part) == ~w(kind phase seq text text_offset)
      # A reader that has read nothing, or a later one, is sent its own part.
      assert [%{"text" => "One é two three ☀"} = whole] =
               Activity.snapshot(later, client, 0).items

      refute Map.has_key?(whole, "text_offset")
      assert [%{"text" => " ☀", "text_offset" => 16}] = Activity.snapshot(later, client, 3).items

      done = %{"item_id" => "r1", "phase" => "final", "text" => "One é two three ☀!"}
      ended = row(later, "reply", done)

      assert [%{"text" => "!", "text_offset" => 20, "item_id" => "r1", "phase" => "final"}] =
               Activity.snapshot(ended, client, 4).items

      assert {"One é two three ☀!", 5} = read(ended, client, first)
      # Said again as it is, it adds nothing to what the reader holds.
      assert {"One é two three ☀!", 6} =
               ended |> row("reply", done) |> read(client, read(ended, client, first))
    end
  end

  test "a final reply that is not the streamed one's text comes whole" do
    s = row(initial(), "reply", %{"phase" => "delta", "text" => "Draft"})
    s = row(s, "reply", %{"item_id" => "r1", "phase" => "final", "text" => "Another answer"})
    assert [%{"text" => "Another answer"} = whole] = Activity.snapshot(s, :phone, 1).items
    refute Map.has_key?(whole, "text_offset")
  end

  test "a reader too far behind a long stream is sent the whole text again" do
    s =
      Enum.reduce(1..100, initial(), fn _, s ->
        row(s, "reply", %{"phase" => "delta", "text" => "a"})
      end)

    all = String.duplicate("a", 100)
    assert [%{"text" => ^all} = whole] = Activity.snapshot(s, :phone, 36).items
    refute Map.has_key?(whole, "text_offset")
    assert {^all, 100} = read(s, :phone, {String.duplicate("a", 37), 37})
  end

  test "a long reply comes whole beside the step after it, and an older one asks for history" do
    long = String.duplicate("word ", 12_000)
    s = row(initial(), "reply", %{"item_id" => "r1", "phase" => "final", "text" => long})
    s = row(s, "command", %{"item_id" => "b1", "status" => "running", "phase" => "started"})

    assert %{items: [%{"text" => ^long}, %{"kind" => "command"}], resync: false} =
             Activity.snapshot(s, :phone, 0)

    s = row(s, "reply", %{"item_id" => "r2", "phase" => "final", "text" => long})

    assert %{items: [%{"item_id" => "r2", "text" => ^long}], resync: true} =
             Activity.snapshot(s, :phone, 0)
  end

  # Follows the view as an app does, pulling after every change, and gives what
  # it holds of each text it was sent, in the order it was placed.
  defp follow(s, client, {held, position}) do
    view = Activity.snapshot(s, client, position)

    held =
      Enum.reduce(view.items, held, fn %{"kind" => kind, "text" => text} = item, held ->
        at = item["text_offset"] || 0
        before = held[kind] || ""
        assert at <= byte_size(before), "#{kind} goes on from text this reader was never sent"
        Map.put(held, kind, binary_part(before, 0, at) <> text)
      end)

    {held, view.seq}
  end

  test "a text still being written reaches every reader, however long what came after it is" do
    steer = String.duplicate("also ", 6_120)

    for kind <- ~w(reply plan), client <- [:phone, :desktop] do
      write = &row(&1, kind, %{"item_id" => "w1", "phase" => &2, "text" => &3})
      s = write.(initial(), "delta", "One")
      slow = reader = follow(s, client, {%{}, 0})
      s = row(s, "user", %{"text" => steer})
      reader = follow(s, client, reader)
      s = write.(s, "delta", " two")

      # In its place before the message, for a reader that has read nothing too.
      assert %{items: [%{"kind" => ^kind, "text" => "One two"}, %{"kind" => "user"}]} =
               view = Activity.snapshot(s, client, 0)

      refute view.resync
      reader = follow(s, client, reader)
      s = write.(s, "delta", " three")
      late = follow(s, client, {%{}, 0})
      s = write.(s, "final", "One two three.")

      for reader <- [reader, late, slow],
          do:
            assert(
              {%{^kind => "One two three.", "user" => ^steer}, _} = follow(s, client, reader)
            )
    end
  end

  test "texts still being written fill no line past its room, and say what is missing" do
    long = String.duplicate("\u0001", 90_000)

    s =
      Enum.reduce(1..3, initial(), fn i, s ->
        row(s, "reply", %{"item_id" => "w#{i}", "phase" => "delta", "text" => long})
      end)

    view = Activity.snapshot(s, :phone, 0)
    assert view.resync and byte_size(Jason.encode!(view)) < Protocol.line_bytes()
    assert ["w3"] = Enum.map(view.items, & &1["item_id"])

    # A settled text beside one still being written has only the room it left.
    s = row(s, "reply", %{"item_id" => "r4", "phase" => "final", "text" => long})
    view = Activity.snapshot(s, :phone, 0)
    assert view.resync and byte_size(Jason.encode!(view)) < Protocol.line_bytes()
    assert ["w3"] = Enum.map(view.items, & &1["item_id"])
  end

  test "a text still being written keeps its place between the steps around it" do
    s = row(initial(), "command", %{"item_id" => "c1", "phase" => "final"})
    s = row(s, "reply", %{"item_id" => "w1", "phase" => "delta", "text" => "One"})
    s = row(s, "command", %{"item_id" => "c2", "phase" => "started"})

    for client <- [:phone, :desktop] do
      assert ~w(c1 w1 c2) ==
               Enum.map(Activity.snapshot(s, client, 0).items, & &1["item_id"])
    end
  end

  test "a steering message keeps its place on both streams and the next answer follows it" do
    s = row(initial(), "reply", %{"text" => "Looking", "phase" => "delta"})
    s = row(s, "user", %{"text" => "also test"})
    s = row(s, "reply", %{"text" => "Also testing", "phase" => "final", "item_id" => "a2"})

    for client <- [:phone, :desktop] do
      assert [{"reply", "Looking", 1}, {"user", "also test", 2}, {"reply", "Also testing", 3}] ==
               Enum.map(
                 Activity.snapshot(s, client, 0).items,
                 &{&1["kind"], &1["text"], &1["seq"]}
               )
    end
  end

  test "a step that finishes late keeps the place it started in, on a reload and after it" do
    s = row(initial(), "command", %{"item_id" => "c1", "phase" => "started"})
    s = row(s, "progress", %{"phase" => "thinking"})
    s = row(s, "reply", %{"item_id" => "r1", "text" => "Still testing", "phase" => "final"})
    s = row(s, "command", %{"item_id" => "c1", "phase" => "final", "status" => "completed"})
    s = row(s, "progress", %{"phase" => "thinking"})

    for client <- [:phone, :desktop] do
      shown = &{&1["kind"], &1["item_id"], &1["seq"]}
      reload = Activity.snapshot(s, client, 0)

      assert [{"command", "c1", 4}, {"reply", "r1", 3}, {"progress", nil, 5}] ==
               Enum.map(reload.items, shown)

      assert %{
               seq: 5,
               resync: false,
               items: [%{"status" => "completed"}, %{"kind" => "progress"}]
             } =
               Activity.snapshot(s, client, 3)
    end
  end

  test "a rewritten checklist replaces the turn's one checklist where it was first written" do
    first = [%{"text" => "Fix rounding", "state" => "running"}]
    done = [%{"text" => "Fix rounding", "state" => "completed"}]
    list = &%{"item_id" => "checklist", "steps" => &1, "count" => 1, "phase" => "final"}
    s = row(initial(), "checklist", list.(first))
    s = row(s, "command", %{"item_id" => "c1", "phase" => "started"})
    s = row(s, "checklist", list.(done))

    for client <- [:phone, :desktop] do
      assert [
               %{"kind" => "checklist", "steps" => ^done, "count" => 1, "seq" => 3},
               %{"kind" => "command"}
             ] =
               Activity.snapshot(s, client, 0).items
    end
  end

  test "a step's file names reach only the desktop, as its command does" do
    facts = %{"item_id" => "r1", "name" => "Read", "files" => ["notes.md"], "count" => 1}
    s = row(initial(), "tool", Map.put(facts, "phase", "started"))
    s = row(s, "tool", Map.merge(facts, %{"phase" => "final", "status" => "completed"}))

    assert [%{"name" => "Read", "files" => ["notes.md"], "phase" => "final"}] =
             Activity.snapshot(s, :desktop, 0).items

    assert [%{"name" => "Read", "phase" => "final"} = phone] =
             Activity.snapshot(s, :phone, 0).items

    refute inspect(phone) =~ "notes.md"
  end

  test "a call's words reach only the desktop, its category and server every app" do
    words = %{"category" => "mcp", "server" => "github", "summary" => "list_pulls"}
    facts = Map.merge(words, %{"item_id" => "m1", "name" => "mcp__github__list_pulls"})
    s = row(initial(), "tool", Map.put(facts, "phase", "started"))
    run = %{"item_id" => "b1", "category" => "run", "summary" => "Run the tests"}
    s = row(s, "command", Map.put(run, "phase", "started"))
    desktop = Activity.snapshot(s, :desktop, 0).items
    assert Enum.map(desktop, & &1["summary"]) |> Enum.sort() == ["Run the tests", "list_pulls"]
    phone = Activity.snapshot(s, :phone, 0).items
    assert Enum.map(phone, & &1["category"]) |> Enum.sort() == ["mcp", "run"]
    assert Enum.any?(phone, &(&1["server"] == "github"))
    refute Enum.any?(phone, &Map.has_key?(&1, "summary"))
  end

  test "a helper is one item on both apps, updated in place, and its words reach only the desktop" do
    facts = %{
      "item_id" => "a1",
      "category" => "subagent",
      "summary" => "Find the parser",
      "role" => "Explore",
      "status" => "running",
      "started_at" => 100,
      "phase" => "started"
    }

    s = row(initial(), "subagent", facts)
    s = row(s, "reply", %{"item_id" => "r1", "phase" => "final", "text" => "Waiting"})

    s =
      row(
        s,
        "subagent",
        Map.merge(facts, %{"status" => "completed", "ended_at" => 160, "calls" => 4})
      )

    for role <- [:phone, :desktop] do
      items = Activity.snapshot(s, role, 0).items
      assert [helper] = Enum.filter(items, &(&1["kind"] == "subagent"))
      assert length(items) == 2
      assert %{"kind" => "subagent", "role" => "Explore", "status" => "completed"} = helper
      assert %{"started_at" => 100, "ended_at" => 160, "calls" => 4} = helper
      assert Map.has_key?(helper, "summary") == (role == :desktop)
    end
  end

  test "a helper's end a tail read from history lays its fields over the start's" do
    start = %{
      kind: "subagent",
      item_id: "a1",
      category: "subagent",
      summary: "Find the parser",
      started_at: 100
    }

    stream = Activity.trail(%{seq: 0, floor: 0, items: []}, [start])
    stream = Activity.trail(stream, [%{kind: "subagent", item_id: "a1", status: "completed"}])

    assert %{seq: 2, items: [helper]} = stream

    assert %{"summary" => "Find the parser", "started_at" => 100, "status" => "completed"} =
             helper
  end

  test "a gap reaches a live app in its place, as history shows one, and keeps the item's ID" do
    s = row(initial(), "reply", %{"item_id" => "r1", "phase" => "final", "text" => "Looking"})
    s = row(s, "gap", %{"item_id" => "g1", "reason" => "item_too_large"})
    huge = String.duplicate("x", 700_001)
    s = row(s, "command", %{"item_id" => "p1", "turn_ref" => "turn-a", "name" => huge})

    for client <- [:phone, :desktop] do
      assert [
               %{"kind" => "reply"},
               %{"kind" => "gap", "item_id" => "g1", "reason" => "item_too_large", "seq" => 2},
               %{"kind" => "gap", "item_id" => "p1", "turn_ref" => "turn-a", "seq" => 3} = big
             ] = Activity.snapshot(s, client, 0).items

      assert big["reason"] == "item_too_large"
      refute Map.has_key?(big, "name")
    end
  end

  test "a tail keeps each turn's checklist, since every turn's list has the same ID" do
    list = &%{kind: "checklist", item_id: "checklist", turn_ref: &1, steps: [], count: &2}
    stream = Activity.trail(%{seq: 0, floor: 0, items: []}, [list.("turn-a", 1)])
    stream = Activity.trail(stream, [list.("turn-b", 2), list.("turn-b", 3)])

    assert [
             %{"turn_ref" => "turn-b", "count" => 3, "seq" => 3},
             %{"turn_ref" => "turn-a", "count" => 1, "seq" => 1}
           ] = stream.items
  end

  test "a result keeps its own place and its call's line takes its status, live or tailed" do
    s = row(initial(), "files", %{"item_id" => "e1", "status" => "running", "phase" => "started"})
    s = row(s, "command", %{"item_id" => "b1", "status" => "running", "phase" => "started"})
    s = row(s, "tool_result", %{"item_id" => "e1", "status" => "failed", "phase" => "final"})

    for client <- [:phone, :desktop] do
      assert [
               %{"kind" => "files", "item_id" => "e1", "status" => "failed", "seq" => 3},
               %{"kind" => "command", "status" => "running", "seq" => 2},
               %{"kind" => "tool_result", "item_id" => "e1", "status" => "failed", "seq" => 3}
             ] = Activity.snapshot(s, client, 0).items
    end

    tailed =
      Activity.trail(%{seq: 0, floor: 0, items: []}, [
        %{kind: "command", item_id: "b1", name: "Bash"},
        %{kind: "tool_result", item_id: "b1", status: "completed"}
      ])

    assert [%{"kind" => "tool_result"}, %{"kind" => "command", "status" => "completed"}] =
             tailed.items
  end

  test "slow subscribers resync at a bounded encoded size, with independent positions" do
    s =
      Enum.reduce(1..120, initial(), fn i, s ->
        row(s, "reply", %{
          "text" => String.duplicate("☀", 3100),
          "item_id" => Integer.to_string(i)
        })
      end)

    for client <- [:phone, :desktop] do
      page = Activity.snapshot(s, client, 0)
      assert page.resync and byte_size(Jason.encode!(page)) < 38_000
      assert %{items: [], resync: false} = Activity.snapshot(s, client, page.seq)
    end
  end
end
