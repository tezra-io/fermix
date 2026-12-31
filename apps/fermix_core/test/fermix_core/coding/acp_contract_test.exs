defmodule FermixCore.Coding.AcpContractTest do
  @moduledoc """
  Every kind of item the ACP driver makes, against the schema the apps read Code by. No
  app reads an item that breaks it, and nothing checks one while Fermix runs.
  """
  use ExUnit.Case, async: true

  alias FermixCoding.Acp
  alias FermixCore.Coding.Executor.Activity
  alias FermixTestSupport.FakeAgy
  alias FermixTestSupport.WireSchema

  @schema "priv/companion/coding.schema.json"
          |> then(&Application.app_dir(:fermix_core, &1))
          |> File.read!()
          |> Jason.decode!()

  @session "11111111-aaaa-4aaa-8aaa-000000000001"
  # What only the live view says: where its stream stands, and how a step came to be.
  @live_only ["seq", "phase"]

  # One of each thing the driver knows, with the values an item could break its bounds by.
  defp session do
    long = String.duplicate("é", 3_000)

    diff = fn path, old, new ->
      %{"type" => "diff", "path" => path, "oldText" => old, "newText" => new}
    end

    edits = [
      diff.("/garden/beds.txt", "sage\nmint\n", "sage\ndill\n"),
      diff.("/garden/#{long}.txt", nil, long)
    ]

    calls = [
      FakeAgy.command("run", "water\n" <> long, FakeAgy.printed("completed", "wet")),
      FakeAgy.command(String.duplicate("i", 400), "dig", FakeAgy.printed("failed", "stone")),
      call("edit", "edit", %{"content" => edits, "status" => "completed", "title" => long}),
      call("drop", "delete", %{"content" => [diff.("/garden/weeds.txt", "nettle", "")]}),
      call("move", "move", %{
        "locations" => [%{"path" => "/shed/rake.txt"}],
        "status" => "completed"
      }),
      call("bare", "edit", %{"status" => "failed"}),
      call("read", "read", %{"locations" => [%{"path" => "/garden/beds.txt", "line" => 3}]}),
      call("look", "search", %{"title" => "Look for mint", "name" => long}),
      call("page", "fetch", %{"title" => "Frost dates"}),
      call("mull", "think", %{}),
      call("else", "other", %{"title" => ""}),
      %{"toolCallId" => "none"}
    ]

    steps = [
      %{"content" => long, "status" => "in_progress"},
      %{"content" => "Sow", "status" => "pending"}
    ]

    [
      FakeAgy.thought(@session, "step-0", "Hm"),
      FakeAgy.reply(@session, "step-1", "Soil "),
      FakeAgy.reply(@session, "step-1", "first."),
      FakeAgy.update(@session, "plan", %{"entries" => steps})
    ] ++
      Enum.map(calls, &FakeAgy.update(@session, "tool_call", &1)) ++
      [FakeAgy.reply(@session, "step-9", String.duplicate("word ", 60_000))]
  end

  defp call(id, kind, fields),
    do: Map.merge(%{"toolCallId" => id, "kind" => kind, "title" => "#{kind} it"}, fields)

  defp connection(mode, control, id) do
    told = %{"reopen" => "resume", "denied" => "goes_on"}
    launch = Map.merge(told, %{"cwd" => "/garden", "env" => %{}, "mode" => mode})
    {:ok, state, _asked} = Acp.control(Acp.new(launch), control)
    greeting = %{"jsonrpc" => "2.0", "id" => id, "result" => FakeAgy.greeting()}
    {:ok, state, _asked} = Acp.native(state, greeting)
    state
  end

  defp hear(state, steps) do
    Enum.reduce(steps, {state, []}, fn {:say, message}, {state, said} ->
      {:ok, state, actions} = Acp.native(state, message)
      {state, said ++ for({:event, event} <- actions, do: event)}
    end)
  end

  defp answer(id, result), do: {:say, %{"jsonrpc" => "2.0", "id" => id, "result" => result}}

  defp live do
    state = connection("interactive", %{"type" => "open", "native_id" => nil}, 1)
    {state, _bound} = hear(state, [answer(2, FakeAgy.opened(@session))])
    {:ok, state, _prompt} = Acp.control(state, %{"type" => "send", "text" => "Go"})
    {state, said} = hear(state, session())
    {:ok, state, [{:event, gap}]} = Acp.oversized(state)
    {_state, last} = hear(state, [answer(3, %{"stopReason" => "end_turn"})])
    for %{"type" => "item"} = item <- said ++ [gap | last], do: Map.delete(item, "type")
  end

  defp records do
    replay = %{"type" => "replay", "native_id" => @session, "cwd" => "/garden"}

    {state, said} =
      "account" |> connection(replay, 1) |> hear([FakeAgy.asked(@session, "Plan it") | session()])

    {:ok, state, [{:event, gap}]} = Acp.oversized(state)
    {_state, last} = hear(state, [answer(2, %{})])
    for %{"type" => "record", "record" => record} <- said ++ [gap | last], do: record
  end

  defp problems(item, name),
    do: item |> wire() |> WireSchema.errors(WireSchema.ref(name), @schema)

  defp wire(item), do: item |> Jason.encode!() |> Jason.decode!()

  # As the live view has them: each item as it came, and as the next change left it.
  defp seen(item, view) do
    view = Activity.append(view, Map.put(item, "turn_ref", "turn"))
    shown = Map.merge(view, %{cards: %{}, r: %{turn_id: "t"}})
    items = for client <- [:phone, :desktop], do: Activity.snapshot(shown, client, 0).items
    {List.flatten(items), view}
  end

  test "each item a turn makes is one the apps read, as it comes and as it stands" do
    {seen, _view} = Enum.flat_map_reduce(live(), %{}, &seen/2)

    assert seen |> Enum.map(& &1["kind"]) |> Enum.uniq() |> Enum.sort() ==
             ~w(checklist command files gap progress reply tool)

    for item <- seen,
        do: assert(problems(item, "coding_live_item") == [], inspect(item, limit: 5))

    assert Enum.any?(seen, &match?(%{"kind" => "files", "change" => %{}}, &1))
    assert Enum.any?(seen, &match?(%{"kind" => "reply", "truncated" => true}, &1))
  end

  test "each item of a session read back is one the apps read, and the one that was live" do
    records = records()
    place = %{dir: "/garden", copies: nil}

    for record <- records, audience <- [:phone, :desktop] do
      # The engine keeps a record as the worker wrote it. A thought alone shows nothing.
      items = Acp.items(wire(record), audience, place)
      assert items == [] == (record["type"] == "thought"), inspect(record, limit: 5)
      for item <- items, do: assert(problems(item, "coding_item") == [], inspect(item, limit: 5))
    end

    read =
      for record <- Enum.sort_by(records, & &1["at"]),
          item <- Acp.items(record, :desktop, place),
          item.kind not in ["user", "gap"],
          do: wire(item)

    final = for %{"phase" => "final"} = item <- live(), item["kind"] != "gap", do: wire(item)

    assert Enum.sort_by(read, & &1["item_id"]) ==
             final
             |> Enum.map(&Map.drop(&1, @live_only))
             |> Enum.uniq_by(&{&1["kind"], &1["item_id"]})
             |> Enum.sort_by(& &1["item_id"])
  end
end
