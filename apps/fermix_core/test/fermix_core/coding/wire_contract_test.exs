defmodule FermixCore.Coding.WireContractTest do
  # What the apps receive is held to coding.schema.json, the file both apps
  # vendor: the golden replies, and the rows the engine itself lists.
  use ExUnit.Case, async: true

  alias FermixCoding.Claude
  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Store.Inventory
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.WireSchema

  @priv Path.expand("../../../priv/companion", __DIR__)
  @schema @priv |> Path.join("coding.schema.json") |> File.read!() |> Jason.decode!()
  @replies %{
    "r1" => "coding_list_result",
    "r2" => "coding_open_result",
    "r3" => "coding_history_result",
    "r4" => "coding_live_result",
    "r5" => "coding_live_result"
  }

  defp frames(name) do
    @priv
    |> Path.join(["fixtures/", name])
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  defp errors(value, name), do: WireSchema.errors(value, WireSchema.ref(name), @schema)

  # The value as an app decodes it.
  defp wire(value), do: value |> Jason.encode!() |> Jason.decode!()

  test "every golden reply holds to its schema, and a drifted one does not" do
    replies = frames("coding_replies.jsonl")
    assert length(replies) == 6

    for frame <- replies do
      case frame do
        %{"type" => "coding_rows"} -> assert errors(frame, "coding_rows") == []
        %{"request_id" => id, "result" => result} -> assert errors(result, @replies[id]) == [], id
      end
    end

    [%{"result" => list} | _] = replies
    drifted = update_in(list, ["rows", Access.at(0)], &Map.put(&1, "activity", "busy"))
    refute errors(drifted, "coding_list_result") == []
    renamed = update_in(list, ["rows", Access.at(0)], &Map.put(&1, "source", "cli"))
    refute errors(renamed, "coding_list_result") == []
    %{"result" => opened} = Enum.find(replies, &(&1["request_id"] == "r2"))
    said = &Map.put(opened, "vendor_message", String.duplicate("é", &1))
    assert errors(said.(250), "coding_open_result") == []
    refute errors(said.(251), "coding_open_result") == []
  end

  test "the items a live view keeps hold to the live item schema, and a retired kind does not" do
    session = "70000000-0000-4000-8000-000000000001"
    driver = %{Claude.new(%{"cwd" => "/project", "session_id" => session}) | stage: :running}
    say = &%{"type" => "assistant", "uuid" => &1, "session_id" => session, "message" => &2}

    bash = %{
      "type" => "tool_use",
      "id" => "b1",
      "name" => "Bash",
      "input" => %{"command" => "ls"}
    }

    ran = %{"type" => "tool_result", "tool_use_id" => "b1", "is_error" => false}

    delta = %{
      "type" => "content_block_delta",
      "delta" => %{"type" => "text_delta", "text" => "So"}
    }

    frames = [
      say.("a-1", %{"content" => [%{"type" => "text", "text" => "Looking"}]}),
      say.("a-2", %{"content" => [bash]}),
      %{
        "type" => "user",
        "uuid" => "u-1",
        "session_id" => session,
        "message" => %{"content" => [ran]}
      },
      Map.put(
        say.("a-3", %{"content" => [%{"type" => "text", "text" => "Rate limited"}]}),
        "error",
        "rate_limit"
      ),
      %{"type" => "system", "subtype" => "api_retry", "session_id" => session},
      %{"type" => "stream_event", "session_id" => session, "event" => delta}
    ]

    events =
      Enum.flat_map_reduce(frames, driver, fn frame, s ->
        {:ok, next, out} = Claude.native(s, frame)
        {out, next}
      end)
      |> elem(0)

    huge = %{
      "type" => "item",
      "kind" => "plan",
      "item_id" => "p1",
      "text" => String.duplicate("x", 17_000)
    }

    usage = %{"type" => "item", "kind" => "usage", "scope" => "turn", "input" => 3}

    view =
      Enum.reduce(
        for({:event, e} <- events, do: e) ++ [huge, usage],
        %{},
        &Activity.append(&2, &1)
      )

    for client <- [:phone, :desktop] do
      items =
        view
        |> Map.put(:cards, %{})
        |> Map.put(:r, %{turn_id: "t"})
        |> Activity.snapshot(client, 0)

      kinds = Enum.map(items.items, & &1["kind"])

      assert Enum.sort(Enum.uniq(kinds)) ==
               ~w(command gap progress reply tool_result usage warning) --
                 if(client == :phone, do: ["usage"], else: [])

      for item <- items.items,
          do: assert(errors(wire(item), "coding_live_item") == [], inspect(item))

      # An API error keeps Fermix's type and Claude Code's words, live as in history.
      assert [%{"failure" => "rate_limited", "vendor_message" => "Rate limited"}] =
               Enum.filter(items.items, &(&1["kind"] == "warning"))
    end

    refute errors(%{"kind" => "edit", "seq" => 1}, "coding_live_item") == []
    refute errors(%{"kind" => "reply", "text" => "no place"}, "coding_live_item") == []
  end

  test "the rows in the session fixture hold to the row schema" do
    rows =
      for %{"type" => "coding_result", "result" => %{"rows" => rows}} <-
            frames("coding_session.jsonl"),
          row <- rows,
          do: row

    assert rows != []
    for row <- rows, do: assert(errors(row, "coding_row") == [], inspect(row))
  end

  test "the rows and coverage the engine lists hold to the schema" do
    store = CodingStore.start!()
    {:ok, executor} = MachineStore.operation(:executor_id, server: store)
    folder = SafeRm.make_tmp_dir!("code-wire")
    on_exit(fn -> SafeRm.rm_rf!(folder) end)
    catalog = &MachineStore.operation({:catalog, &1}, server: store)

    s = %{
      home: "home1",
      owner: "owner",
      account_id: "account",
      vendor: "codex",
      generation: "binding1",
      executor_id: executor
    }

    inside = &Path.join(folder, &1)

    rows = [
      entry(1, folder, "folder", "unknown"),
      entry(2, folder, "folder", "external"),
      entry(3, inside.("gone"), Inventory.unavailable(inside.("gone")), "idle"),
      entry(4, inside.("locked"), Inventory.unreadable(inside.("locked")), "idle"),
      %{entry(5, folder, "folder", "idle") | archived: true}
    ]

    assert {:ok, :active} = catalog.({:activate, s})
    assert {:ok, 5} = catalog.({:page, s, rows, nil, :complete})
    assert {:ok, :approved} = catalog.({:grant, s, "folder", 1})
    assert {:ok, :updated} = catalog.({:incomplete, s, "list_failed"})
    assert {:ok, list} = catalog.({:list, s, %{}})
    assert errors(wire(list), "coding_list_result") == []

    words = for row <- list.rows, do: row.restriction
    assert "external_writer" in words and "folder_unavailable" in words
    assert "folder_unreadable" in words and "verification_required" in words
    assert [%{"reason" => "list_failed"}] = wire(list.coverage)
  end

  defp entry(n, cwd, folder, holder) do
    %{
      native_id: "native_#{n}",
      title: "Session #{n}",
      cwd: cwd,
      root: cwd,
      agent: "codex",
      source: "cli",
      model: "native_model",
      holder: holder,
      updated_at: n,
      project_id: if(folder == "folder", do: "checkout"),
      folder_id: folder,
      archived: false
    }
  end
end
