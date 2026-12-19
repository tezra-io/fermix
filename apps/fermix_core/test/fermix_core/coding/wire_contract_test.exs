defmodule FermixCore.Coding.WireContractTest do
  # What the apps receive is held to coding.schema.json, the file both apps
  # vendor: the golden replies, and the rows the engine itself lists.
  use ExUnit.Case, async: true

  alias FermixCoding.Claude
  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Protocol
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
    "r5" => "coding_live_result",
    "r6" => "coding_details_result"
  }
  @protocol @priv |> Path.join("PROTOCOL.md") |> File.read!()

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

  defp enum(name), do: get_in(@schema, ["$defs", name, "enum"]) || []

  defp reply(id), do: Enum.find(frames("coding_replies.jsonl"), &(&1["request_id"] == id))

  # PROTOCOL.md's table of turn failures: each word with its sentence, and
  # whether it is an account issue.
  defp failure_table do
    [_, section] = String.split(@protocol, "\n### How a turn failed\n", parts: 2)
    [section | _] = String.split(section, "\n### ", parts: 2)

    for [_, word, sentence, account] <-
          Regex.scan(~r/^\| `([a-z_]+)` \| (.+?) \| (yes|) \|$/m, section),
        into: %{},
        do: {word, {sentence, account == "yes"}}
  end

  test "every golden reply holds to its schema, and a drifted one does not" do
    replies = frames("coding_replies.jsonl")
    assert length(replies) == 7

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

  # The words the apps branch on are the code's own: a word the engine can
  # send that the contract does not list fails here, and so does a listed
  # word the engine never sends.
  test "every word a turn's failure can be is in the contract, with its sentence and its kind" do
    assert Protocol.failures() -- enum("coding_failure") == []
    assert enum("coding_failure") -- Protocol.failures() == []

    table = failure_table()
    assert Enum.sort(Map.keys(table)) == Enum.sort(Protocol.failures())

    for {word, {sentence, _}} <- table,
        do: assert(sentence == Protocol.failure_message(word), word)

    account = for {word, {_, true}} <- table, do: word
    assert Enum.sort(account) == Enum.sort(Protocol.account_failures())
  end

  test "every code a coding_error can carry is in the contract, and the error is closed" do
    assert Protocol.error_codes() -- enum("coding_error_code") == []
    assert enum("coding_error_code") -- Protocol.error_codes() == []

    for code <- Protocol.error_codes() do
      frame = wire(Map.put(Protocol.error("r1", String.to_atom(code)), :coding_v, 1))
      assert errors(frame, "coding_error") == [], code
    end

    stale = wire(Map.put(Protocol.error(nil, {:stale_revision, 4}), :coding_v, 1))
    assert errors(stale, "coding_error") == []
    refute errors(%{stale | "code" => "busy_elsewhere"}, "coding_error") == []
    refute errors(Map.put(stale, "detail", "/Users/a"), "coding_error") == []
    refute errors(Map.delete(stale, "message"), "coding_error") == []

    for %{"type" => "coding_error"} = frame <- frames("coding_session.jsonl"),
        do: assert(errors(frame, "coding_error") == [], frame["code"])
  end

  test "every status a coding_changed can carry is in the contract, and the notice is closed" do
    assert Protocol.changed_statuses() -- enum("coding_changed_status") == []
    assert enum("coding_changed_status") -- Protocol.changed_statuses() == []
    refute "interrupted" in Protocol.changed_statuses()

    for status <- Protocol.turn_statuses() do
      said = %{
        "type" => "coding_changed",
        "coding_v" => 1,
        "executor_id" => "studio_02",
        "task_id" => "task_01",
        "status" => Protocol.changed_status(status)
      }

      assert errors(said, "coding_changed") == [], status
      assert Protocol.changed_status(String.to_existing_atom(status)) == said["status"]
    end

    assert Protocol.changed_status("interrupted") == "stopped"
    assert Protocol.changed_status(:tail_ended) == "tail_ended"

    for %{"type" => "coding_changed"} = frame <- frames("coding_session.jsonl"),
        do: assert(errors(frame, "coding_changed") == [])

    base = %{"type" => "coding_changed", "coding_v" => 1, "executor_id" => "studio_02"}
    assert errors(Map.put(base, "resync", true), "coding_changed") == []

    refute errors(Map.merge(base, %{"task_id" => "t", "status" => "busy"}), "coding_changed") ==
             []

    refute errors(Map.put(base, "status", "running"), "coding_changed") == []

    refute errors(Map.merge(base, %{"task_id" => "t", "status" => "progress"}), "coding_changed") ==
             []

    refute errors(Map.put(base, "title", "Check totals"), "coding_changed") == []
  end

  test "a turn's failure is one of the contract's words wherever an app reads it" do
    word = "model_unavailable"
    %{"result" => opened} = reply("r2")
    said = %{"failure" => word, "failure_message" => Protocol.failure_message(word)}
    assert errors(Map.merge(opened, said), "coding_open_result") == []
    refute errors(Map.put(opened, "failure", "busy"), "coding_open_result") == []

    %{"result" => details} = reply("r6")
    assert Enum.any?(details["turns"], &(&1["failure"] in Protocol.account_failures()))
    retyped = put_in(details, ["turns", Access.at(0), "failure"], "busy")
    refute errors(retyped, "coding_details_result") == []

    warning = %{"kind" => "warning", "item_id" => "w1", "status" => "failed", "failure" => word}
    assert errors(warning, "coding_item") == []
    assert errors(Map.put(warning, "seq", 1), "coding_live_item") == []
    refute errors(%{warning | "failure" => "busy"}, "coding_item") == []

    refute errors(Map.merge(warning, %{"failure" => "busy", "seq" => 1}), "coding_live_item") ==
             []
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

    # A terminal's turn, as the session's details give it.
    observed = Map.put(entry(6, folder, "folder", "external"), :native_turn, "prompt-6")
    assert {:ok, 1} = catalog.({:delta, s, [observed]})
    assert {:ok, %{rows: rows}} = catalog.({:list, s, %{}})
    task = Enum.find(rows, &(&1.title == "Session 6"))
    assert {:ok, %{turns: [_]} = details} = catalog.({:details, task, 0, 10})
    assert errors(wire(details), "coding_details_result") == []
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
