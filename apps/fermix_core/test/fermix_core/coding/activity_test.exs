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

  test "a view names what can be stopped by itself, and nothing while the turn is being stopped" do
    s =
      Map.merge(row(initial(), "reply", %{"text" => "first"}), %{stopping: false, stoppable: []})

    refute is_map_key(Activity.snapshot(s, :phone, 0), :stoppable)
    s = Activity.moved(%{s | stoppable: ["b1", "b2"]})

    for client <- [:phone, :desktop] do
      assert %{seq: 2, items: [], stoppable: ["b1", "b2"]} = Activity.snapshot(s, client, 1)
      refute is_map_key(Activity.snapshot(%{s | stopping: true}, client, 1), :stoppable)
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

  # Reads the view as the app of connection `reader` does: what it holds of
  # the one reply, with what came after the position it last read, and the
  # bytes of text it was sent.
  defp read(s, client, {held, position}, reader \\ "conn-1") do
    {view, s} = Activity.serve(s, client, reader, position)

    {text, sent} =
      case view.items do
        [] ->
          {held, 0}

        [%{"text_offset" => at, "text" => rest}] when at == byte_size(held) ->
          {held <> rest, byte_size(rest)}

        [%{"text" => whole} = item] when not is_map_key(item, "text_offset") ->
          {whole, byte_size(whole)}
      end

    {s, {text, view.seq}, sent}
  end

  test "a reader of a streamed reply is sent only what came since it last read" do
    streamed = fn s, text -> row(s, "reply", %{"phase" => "delta", "text" => text}) end
    s = initial() |> streamed.("One é") |> streamed.(" two")

    for client <- [:phone, :desktop] do
      {s, first, 10} = read(s, client, {"", 0})
      assert first == {"One é two", 2}
      later = s |> streamed.(" three") |> streamed.(" ☀")

      assert [%{"text" => " three ☀", "text_offset" => 10, "phase" => "partial"} = part] =
               Activity.snapshot(later, client, 2).items

      assert Map.keys(part) == ~w(kind phase seq text text_offset)
      # A reader that has read nothing is sent the whole text.
      assert [%{"text" => "One é two three ☀"} = whole] =
               Activity.snapshot(later, client, 0).items

      refute Map.has_key?(whole, "text_offset")
      {later, {"One é two three ☀", 4} = second, 10} = read(later, client, first)

      done = %{"item_id" => "r1", "phase" => "final", "text" => "One é two three ☀!"}
      ended = row(later, "reply", done)

      assert [%{"text" => "!", "text_offset" => 20, "item_id" => "r1", "phase" => "final"}] =
               Activity.snapshot(ended, client, 4).items

      # The answer to its last read was lost, so it asks after the one before.
      assert {_, {"One é two three ☀!", 5}, 11} = read(ended, client, first)
      {ended, held, 1} = read(ended, client, second)
      # Said again as it is, it adds nothing to what the reader holds.
      assert {_, {"One é two three ☀!", 6}, 0} = ended |> row("reply", done) |> read(client, held)
    end
  end

  test "a long reply is sent to each reader once, however far behind it falls" do
    parts = for i <- 1..2_620, do: String.pad_leading("#{i}", 99) <> "\n"
    all = Enum.join(parts)
    none = {{"", 0}, 0}

    for client <- [:phone, :desktop] do
      {s, readers} =
        for {part, i} <- Enum.with_index(parts, 1),
            reduce: {initial(), %{"slow" => none, "quick" => none, "other" => none}} do
          {s, readers} ->
            s = row(s, "reply", %{"phase" => "delta", "text" => part})
            due = if rem(i, 70) == 0, do: ~w(quick slow), else: ~w(quick)
            Enum.reduce(due, {s, readers}, &pull(&2, client, &1))
        end

      done = %{"item_id" => "r1", "phase" => "final", "text" => all}
      s = row(s, "reply", done)
      {_, readers} = Enum.reduce(~w(quick slow other), {s, readers}, &pull(&2, client, &1))

      for {reader, {{held, _}, sent}} <- readers do
        assert held == all, reader
        assert sent == byte_size(all), "#{reader} was sent #{sent} of #{byte_size(all)} bytes"
      end
    end
  end

  defp pull({s, readers}, client, reader) do
    {held, bytes} = readers[reader]
    {s, held, sent} = read(s, client, held, reader)
    {s, %{readers | reader => {held, bytes + sent}}}
  end

  test "an app that came back on a new connection is sent the rest of a long reply" do
    delta = &row(&1, "reply", %{"phase" => "delta", "text" => &2})
    {s, held, _} = initial() |> delta.("One") |> read(:phone, {"", 0}, "conn-1")
    s = Enum.reduce(1..100, s, fn _, s -> delta.(s, "a") end)
    assert {_, {text, 101}, 100} = read(s, :phone, held, "conn-2")
    assert text == "One" <> String.duplicate("a", 100)
  end

  test "a reader past the ones a text has room to remember is sent it whole" do
    delta = &row(&1, "reply", %{"phase" => "delta", "text" => &2})
    {s, held, 3} = initial() |> delta.("One") |> read(:phone, {"", 0}, "conn-0")

    s =
      Enum.reduce(1..64, s, fn i, s ->
        {s, _, _} = s |> delta.("a") |> read(:phone, {"", 0}, "conn-#{i}")
        s
      end)

    assert {s, {text, 65}, 67} = read(s, :phone, held, "conn-0")
    assert text == "One" <> String.duplicate("a", 64)
    [reply] = s.phone.items
    assert length(reply["marks"]) == 64
  end

  test "a reader that asks again with nothing new keeps no more than its own place" do
    s = row(initial(), "reply", %{"phase" => "delta", "text" => "One"})
    {s, held, 3} = read(s, :phone, {"", 0}, "conn-1")
    {s, _, 3} = read(s, :phone, {"", 0}, "conn-2")

    s =
      Enum.reduce(1..100, s, fn _, s ->
        assert {s, ^held, 0} = read(s, :phone, held, "conn-2")
        s
      end)

    [reply] = s.phone.items
    assert Enum.sort(reply["marks"]) == [{"conn-1", 1, 3}, {"conn-2", 1, 3}]
  end

  test "a text cut to less than a reader holds is sent to it whole" do
    delta = &row(&1, "reply", %{"phase" => "delta", "text" => &2})
    # Each of these is six bytes of JSON, so the bound on it falls first.
    {s, held, 99_000} =
      initial() |> delta.(String.duplicate(<<1>>, 99_000)) |> read(:phone, {"", 0}, "early")

    {s, long, _} = s |> delta.(String.duplicate("a", 5_000)) |> read(:phone, {"", 0}, "late")
    s = delta.(s, String.duplicate(<<1>>, 2_000))
    cut = String.duplicate(<<1>>, 99_000) <> String.duplicate("a", 1_000)
    assert {s, {^cut, 3}, 100_000} = read(s, :phone, long, "late")
    assert {_, {^cut, 3}, 1_000} = read(s, :phone, held, "early")
  end

  test "an addition to a long reply measures itself, never the text before it" do
    part = String.duplicate("word ", 20)

    bytes =
      measured(fn ->
        Enum.reduce(1..2_600, initial(), fn _, s ->
          row(s, "reply", %{"phase" => "delta", "text" => part})
        end)
      end)

    assert bytes in (2 * 260_000)..(3 * 260_000)
  end

  test "a streamed text a view had no room for is sent whole once there is room" do
    long = String.duplicate("\u0001", 90_000)
    grow = &row(&1, "reply", %{"item_id" => &2, "phase" => "delta", "text" => &3})
    s = initial() |> grow.("w1", "One") |> grow.("w2", "Two")
    {_, s} = Activity.serve(s, :phone, "conn-1", 0)
    s = s |> grow.("w1", long) |> grow.("w2", long)

    {view, s} = Activity.serve(s, :phone, "conn-1", 2)
    assert %{resync: true, items: [%{"item_id" => "w2", "text_offset" => 3}]} = view
    {view, _} = s |> grow.("w1", "!") |> Activity.serve(:phone, "conn-1", 4)
    assert [%{"item_id" => "w1", "text" => whole} = item] = view.items
    assert whole == "One" <> long <> "!"
    refute Map.has_key?(item, "text_offset")
  end

  # The bytes this process hands over to be encoded or compared while `run`
  # runs, as a tracer of the test's own counts them.
  defp measured(run) do
    tracer = start_supervised!({Task, fn -> count(0) end})
    session = :trace.session_create(:activity_bytes, tracer, [])

    for {module, _, _} = call <- [{Jason, :encode!, 1}, {String, :starts_with?, 2}] do
      Code.ensure_loaded!(module)
      1 = :trace.function(session, call, true, [])
    end

    1 = :trace.process(session, self(), true, [:call])
    run.()
    delivered = :trace.delivered(session, self())
    assert_receive {:trace_delivered, _, ^delivered}
    true = :trace.session_destroy(session)
    send(tracer, {:total, self()})
    assert_receive {:total, bytes}
    bytes
  end

  defp count(bytes) do
    receive do
      {:trace, _, :call, {_, _, args}} -> count(bytes + :erlang.external_size(args))
      {:total, test} -> send(test, {:total, bytes})
    end
  end

  test "a final reply that is not the streamed one's text comes whole" do
    s = row(initial(), "reply", %{"phase" => "delta", "text" => "Draft"})
    s = row(s, "reply", %{"item_id" => "r1", "phase" => "final", "text" => "Another answer"})
    assert [%{"text" => "Another answer"} = whole] = Activity.snapshot(s, :phone, 1).items
    refute Map.has_key?(whole, "text_offset")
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
  defp follow(s, client, reader, {held, position}) do
    {view, s} = Activity.serve(s, client, reader, position)

    held =
      Enum.reduce(view.items, held, fn %{"kind" => kind, "text" => text} = item, held ->
        at = item["text_offset"] || 0
        before = held[kind] || ""
        assert at <= byte_size(before), "#{kind} goes on from text this reader was never sent"
        Map.put(held, kind, binary_part(before, 0, at) <> text)
      end)

    {s, {held, view.seq}}
  end

  test "a text still being written reaches every reader, however long what came after it is" do
    steer = String.duplicate("also ", 6_120)

    for kind <- ~w(reply plan), client <- [:phone, :desktop] do
      write = &row(&1, kind, %{"item_id" => "w1", "phase" => &2, "text" => &3})
      s = write.(initial(), "delta", "One")
      {s, slow} = follow(s, client, "slow", {%{}, 0})
      {s, reader} = follow(s, client, "quick", {%{}, 0})
      s = row(s, "user", %{"text" => steer})
      {s, reader} = follow(s, client, "quick", reader)
      s = write.(s, "delta", " two")

      # In its place before the message, for a reader that has read nothing too.
      assert %{items: [%{"kind" => ^kind, "text" => "One two"}, %{"kind" => "user"}]} =
               view = Activity.snapshot(s, client, 0)

      refute view.resync
      {s, reader} = follow(s, client, "quick", reader)
      s = write.(s, "delta", " three")
      {s, late} = follow(s, client, "late", {%{}, 0})
      s = write.(s, "final", "One two three.")

      for {id, held} <- [{"quick", reader}, {"late", late}, {"slow", slow}] do
        assert {_, {%{^kind => "One two three.", "user" => ^steer}, _}} =
                 follow(s, client, id, held)
      end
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

  test "a view names the owner's messages their CLI holds, and no other steer" do
    steers = [
      %{ref: "1", text: "And the lids", from: nil, message: nil},
      %{ref: "2", text: "From a session", from: nil, message: "msg_1"},
      %{ref: "3", text: "Not held yet", from: {self(), make_ref()}, message: nil},
      %{ref: "4", text: "Then stop", from: nil, message: nil}
    ]

    s = %{r: %{turn_id: "turn"}, cards: %{}, steers: steers}
    asked = Activity.moved(s)

    for client <- [:phone, :desktop] do
      assert %{seq: 1, items: [], queued: queued} = Activity.snapshot(asked, client, 0)
      assert queued == [%{text: "And the lids"}, %{text: "Then stop"}]
      refute Map.has_key?(Activity.snapshot(%{asked | steers: []}, client, 0), :queued)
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
