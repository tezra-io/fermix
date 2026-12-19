defmodule FermixCore.Coding.WireContractTest do
  # What the apps receive is held to coding.schema.json, the file both apps
  # vendor: the golden replies, and the rows the engine itself lists.
  use ExUnit.Case, async: true

  alias FermixCoding.Claude
  alias FermixCoding.Codex
  alias FermixCoding.Items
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

  # Each kind's fields are its own: an item holds to the contract only with
  # fields its kind names, so a renamed or retired field fails here.
  test "each item kind has closed fields of its own, and a field the contract does not name is refused" do
    retired = %{
      "kind" => "command",
      "item_id" => "call_03",
      "status" => "completed",
      "text" => "Run the totals script"
    }

    refute errors(retired, "coding_item") == []
    refute errors(Map.put(retired, "seq", 1), "coding_live_item") == []
    items = reply("r3")["result"]["items"]

    assert ~w(user reply command tool_result files tool subagent checklist compaction warning gap) --
             Enum.map(items, & &1["kind"]) == []

    for %{"kind" => kind} = item <- items do
      assert errors(item, "coding_item") == [], kind
      refute errors(Map.put(item, "detail", "x"), "coding_item") == [], kind
      live = Map.put(item, "seq", 1)
      assert errors(live, "coding_live_item") == [], kind
      refute errors(Map.put(live, "detail", "x"), "coding_live_item") == [], kind
    end

    said = %{"kind" => "reply", "item_id" => "r", "text" => "Done"}
    refute errors(Map.put(said, "command", "ls"), "coding_item") == []
    refute errors(Map.put(said, "phase", "final"), "coding_item") == []
    gap = %{"kind" => "gap", "item_id" => "g", "reason" => "invalid_record"}
    assert errors(gap, "coding_item") == []
    refute errors(%{gap | "reason" => "unreadable"}, "coding_item") == []

    for phase <- ~w(thinking retry auth_recovery_started auth_recovery_completed),
        do:
          assert(
            errors(%{"kind" => "progress", "seq" => 1, "phase" => phase}, "coding_live_item") ==
              []
          )

    refute errors(%{"kind" => "progress", "seq" => 1, "phase" => "final"}, "coding_live_item") ==
             []

    refute errors(%{"kind" => "progress", "item_id" => "p", "phase" => "retry"}, "coding_item") ==
             []

    usage = %{"kind" => "usage", "seq" => 1, "scope" => "turn", "input" => 3, "cached" => nil}
    assert errors(usage, "coding_live_item") == []
    refute errors(Map.put(usage, "words", 3), "coding_live_item") == []

    refute errors(%{"kind" => "command", "seq" => 1, "category" => "run"}, "coding_live_item") ==
             []

    assert FermixCoding.Calls.categories() -- enum("coding_call_category") == []
    assert enum("coding_call_category") -- FermixCoding.Calls.categories() == []
  end

  test "the items Codex gives, in history and live, hold to the item schemas" do
    native = [
      %{
        "type" => "userMessage",
        "id" => "u1",
        "content" => [
          %{"type" => "text", "text" => "Check the totals"},
          %{"type" => "localImage", "path" => "/copies/p1.png"}
        ]
      },
      %{"type" => "agentMessage", "id" => "m1", "text" => "Checking."},
      %{"type" => "reasoning", "id" => "r1", "summary" => ["Reading", "Comparing sums"]},
      %{"type" => "plan", "id" => "p1", "text" => "Read, then fix"},
      %{
        "type" => "commandExecution",
        "id" => "c1",
        "command" => "python3 totals.py",
        "status" => "completed"
      },
      %{
        "type" => "fileChange",
        "id" => "f1",
        "status" => "completed",
        "changes" => [%{"path" => "/project/totals.py"}]
      },
      %{
        "type" => "mcpToolCall",
        "id" => "t1",
        "server" => "ledger",
        "tool" => "lookup",
        "status" => "completed"
      },
      %{"type" => "webSearch", "id" => "w1", "query" => "rounding rules"},
      helper("s1", "started", 1_797_000_000_000),
      helper("s2", "completed", 1_797_000_060_000),
      %{"type" => "contextCompaction", "id" => "k1"}
    ]

    for audience <- [:phone, :desktop],
        item <- native,
        shown <- Items.codex(item, audience, %{dir: "/project", copies: "/copies"}) do
      assert errors(wire(Map.put(shown, :turn_ref, "t1")), "coding_item") == [], inspect(shown)
    end

    on = &%{"method" => &1, "params" => Map.merge(%{"threadId" => "thread-A"}, &2)}
    done = &on.("item/completed", %{"item" => &1})

    notifications = [
      on.("item/started", %{"item" => %{"type" => "reasoning", "id" => "r1"}}),
      on.("item/reasoning/summaryTextDelta", %{"itemId" => "r1", "delta" => "Reading"}),
      on.("item/agentMessage/delta", %{"itemId" => "m1", "delta" => "Check"}),
      on.("item/plan/delta", %{"itemId" => "p1", "delta" => "Read"}),
      on.("turn/plan/updated", %{"plan" => [%{"step" => "Read", "status" => "inProgress"}]}),
      on.("item/started", %{"item" => %{Enum.at(native, 4) | "status" => "inProgress"}}),
      done.(Enum.at(native, 4)),
      done.(Enum.at(native, 5)),
      done.(Enum.at(native, 6)),
      on.("item/started", %{"item" => Enum.at(native, 8)}),
      %{
        "method" => "item/completed",
        "params" => %{"threadId" => "child-1", "item" => Enum.at(native, 4)}
      },
      on.("item/started", %{"item" => Enum.at(native, 9)}),
      done.(Enum.at(native, 10)),
      on.("error", %{"willRetry" => true, "error" => %{"message" => "Reconnecting"}}),
      on.("modelProvider/authRecoveryStarted", %{}),
      on.("modelProvider/authRecoveryCompleted", %{}),
      on.("thread/tokenUsage/updated", %{
        "tokenUsage" => %{"total" => %{"inputTokens" => 9, "outputTokens" => 2}}
      })
    ]

    {events, _} =
      Enum.flat_map_reduce(notifications, codex_turn(), fn frame, s ->
        assert {:ok, next, out} = Codex.native(s, frame)
        {for({:event, e} <- out, do: e), next}
      end)

    view = Enum.reduce(events, %{}, &Activity.append(&2, &1))

    for client <- [:phone, :desktop] do
      items = view |> Map.merge(%{cards: %{}, r: %{turn_id: "t"}}) |> Activity.snapshot(client, 0)

      for item <- items.items,
          do: assert(errors(wire(item), "coding_live_item") == [], inspect(item))
    end

    kinds = Activity.snapshot(Map.merge(view, %{cards: %{}, r: %{turn_id: "t"}}), :desktop, 0)

    assert ~w(progress summary reply plan checklist command files tool subagent compaction usage) --
             Enum.map(kinds.items, & &1["kind"]) == []
  end

  defp helper(id, kind, at) do
    %{
      "type" => "subAgentActivity",
      "id" => id,
      "kind" => kind,
      "agentThreadId" => "child-1",
      "agentPath" => "/root/auditor",
      "startedAtMs" => at
    }
  end

  # A Codex turn running on its thread, as the driver binds one.
  defp codex_turn do
    policy = %{"sandbox" => "workspace-write", "reviewer" => "user", "approval" => "on-request"}
    s = Codex.new(%{"cwd" => "/project", "permissions" => policy})
    {:ok, s, _} = Codex.control(s, %{"type" => "open", "native_id" => nil})
    {:ok, s, _} = Codex.native(s, %{"id" => 1, "result" => %{"userAgent" => "fermix/0.179.0"}})

    opened = %{
      "thread" => %{"id" => "thread-A", "status" => %{"type" => "idle"}},
      "cwd" => "/project",
      "model" => "gpt-test",
      "approvalPolicy" => "on-request",
      "approvalsReviewer" => "user",
      "sandbox" => %{"type" => "workspaceWrite", "networkAccess" => false, "writableRoots" => []}
    }

    {:ok, s, [{:event, %{"type" => "bound"}}]} = Codex.native(s, %{"id" => 2, "result" => opened})
    {:ok, s, _} = Codex.control(s, %{"type" => "send", "text" => "Check the totals"})
    {:ok, s, _} = Codex.native(s, %{"id" => 3, "result" => %{"turn" => %{"id" => "turn-1"}}})
    s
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

  test "a page of turns stored in a word the contract no longer has reads operation_failed, logged once" do
    ledger = SafeRm.make_tmp_dir!("code-wire-retired")
    on_exit(fn -> SafeRm.rm_rf!(ledger) end)
    path = MachineStore.path(ledger)
    store = start_supervised!({MachineStore, name: nil, path: path, open?: true})
    {:ok, executor} = MachineStore.operation(:executor_id, server: store)
    catalog = &MachineStore.operation({:catalog, &1}, server: store)

    s = %{
      home: "home1",
      owner: "owner",
      account_id: "account",
      vendor: "codex",
      generation: "binding1",
      executor_id: executor
    }

    assert {:ok, :active} = catalog.({:activate, s})
    assert {:ok, 1} = catalog.({:page, s, [entry(7, ledger, "folder", "idle")], nil, :complete})
    assert {:ok, :approved} = catalog.({:grant, s, "folder", 1})
    assert {:ok, %{rows: [task]}} = catalog.({:list, s, %{}})

    # Two turns an engine recorded before the contract closed its words.
    {:ok, db} = Exqlite.Sqlite3.open(path)

    for seq <- 1..2 do
      :ok =
        Exqlite.Sqlite3.execute(db, """
        INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,status,started_at,
          ended_at,failure)
        SELECT 'turn#{seq}',task_id,#{seq},thread_id,'code','start','failed',1,2,'queue_backpressure'
        FROM coding_threads WHERE task_id='#{task.task_id}'
        """)
    end

    :ok = Exqlite.Sqlite3.close(db)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        send(self(), {:details, catalog.({:details, task, 0, 10})})
      end)

    assert_received {:details, {:ok, %{turns: [_, _]} = details}}
    page = wire(details)
    assert errors(page, "coding_details_result") == []
    sentence = Protocol.failure_message("operation_failed")

    for turn <- page["turns"],
        do: assert(%{"failure" => "operation_failed", "failure_message" => ^sentence} = turn)

    assert length(String.split(log, "queue_backpressure")) == 2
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
