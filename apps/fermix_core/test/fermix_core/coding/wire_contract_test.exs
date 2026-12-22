defmodule FermixCore.Coding.WireContractTest do
  # What the apps receive is held to coding.schema.json, the file both apps
  # vendor: the golden replies, and the rows the engine itself lists.
  use ExUnit.Case, async: true

  alias FermixCoding.Claude
  alias FermixCoding.Codex
  alias FermixCoding.Items
  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Home.Stops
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
    "r6" => "coding_details_result",
    "r7" => "coding_status_result",
    "r8" => "coding_children_result",
    "r9" => "coding_options_result",
    "r10" => "coding_files_result",
    "r11" => "coding_preview_result",
    "r12" => "coding_blob_result",
    "r13" => "coding_findings_result",
    "r14" => "coding_projects_result",
    "r15" => "coding_folders_result",
    "r16" => "coding_inbox_result",
    "r17" => "coding_decision_card",
    "r18" => "coding_continue_result",
    "r19" => "coding_grant_result",
    "r20" => "coding_turn_result",
    "r21" => "coding_cancel_result",
    "r22" => "coding_presented_result",
    "r23" => "coding_read_result",
    "r24" => "coding_rule_preview_result",
    "r25" => "coding_review_options_result",
    "r26" => "coding_review_preview_result",
    "r27" => "coding_changed_files_result",
    "r28" => "coding_options_result"
  }
  @protocol @priv |> Path.join("PROTOCOL.md") |> File.read!()
  @companion @priv |> Path.join("protocol.schema.json") |> File.read!() |> Jason.decode!()
  # The server frames the contract names after their type, and the replies
  # whose schema is not named after their request.
  @frame_defs ~w(coding_hello coding_changed coding_error coding_rows coding_notice
                 coding_inbox_changed)
  @reply_defs %{
    "coding_decision" => "coding_decision_card",
    "coding_destination" => "coding_grant_result",
    "coding_notice" => "coding_notice_row"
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

  defp enum(name), do: get_in(@schema, ["$defs", name, "enum"]) || []

  defp reply(id), do: Enum.find(frames("coding_replies.jsonl"), &(&1["request_id"] == id))

  defp example_files do
    @priv
    |> Path.join("fixtures")
    |> File.ls!()
    |> Enum.filter(&(String.starts_with?(&1, "coding_") and String.ends_with?(&1, ".jsonl")))
    |> Enum.sort()
  end

  # The request type of each request id in one example exchange.
  defp requests(frames) do
    types = for %{"properties" => %{"type" => %{"const" => t}}} <- @schema["oneOf"], do: t
    for %{"request_id" => id, "type" => t} <- frames, t in types, into: %{}, do: {id, t}
  end

  # The schema a reply to a request of `type` holds to.
  defp reply_def(type), do: Map.get(@reply_defs, type, "#{type}_result")

  # What an example frame holds to: the value, its schema and the schema's
  # root. A reply holds its result to its request's; the golden replies
  # have no requests beside them, so their ids name their schemas. A frame
  # of a kind the contract does not describe fails.
  defp example_schema("coding_replies.jsonl", %{"type" => "coding_result"} = frame, _),
    do: {frame["result"], WireSchema.ref(@replies[frame["request_id"]]), @schema}

  defp example_schema(name, %{"type" => "coding_result", "request_id" => id} = frame, requests),
    do: {frame["result"], defined!(name, reply_def(requests[id])), @schema}

  defp example_schema(name, %{"type" => type} = frame, requests) do
    cond do
      requests[frame["request_id"]] == type -> {frame, @schema, @schema}
      type in ~w(client_hello server_hello) -> {frame, @companion["$defs"][type], @companion}
      type in @frame_defs -> {frame, defined!(name, type), @schema}
      true -> flunk("#{name}: the contract describes no #{type} frame")
    end
  end

  defp defined!(file, name) do
    assert Map.has_key?(@schema["$defs"], name), "#{file}: the contract has no #{name}"
    WireSchema.ref(name)
  end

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
    assert length(replies) == 32

    for frame <- replies do
      case frame do
        %{"request_id" => id, "result" => result} -> assert errors(result, @replies[id]) == [], id
        %{"type" => type} when type in @frame_defs -> assert errors(frame, type) == [], type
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

  # A reply is closed at its top as well as in its rows and items: a field
  # the contract does not name, a native handle or a path, is refused.
  test "every golden reply is closed at its top" do
    for frame <- frames("coding_replies.jsonl") do
      {value, name} =
        case frame do
          %{"request_id" => id, "result" => result} -> {result, @replies[id]}
          %{"type" => type} when type in @frame_defs -> {frame, type}
        end

      refute errors(Map.put(value, "native_id", "019a2b3c"), name) == [], name
    end
  end

  # The apps read the example exchanges as what the engine sends, so every
  # frame in them holds to the schema of its kind: a server frame to its
  # type's, a request to the root, a reply to its request's result, a hello
  # to the companion protocol's. A kind the contract does not describe
  # fails, so none can come in unchecked.
  test "every frame in the example exchanges holds to the schema of its kind" do
    checked =
      for name <- example_files(),
          exchange <- [frames(name)],
          requests = requests(exchange),
          frame <- exchange,
          do: {name, frame, example_schema(name, frame, requests)}

    for {name, frame, {value, schema, root}} <- checked do
      faults = WireSchema.errors(value, schema, root)
      assert faults == [], "#{name}: #{inspect(faults)} in #{inspect(frame)}"
    end

    held = for {name, %{"type" => type}, _} <- checked, uniq: true, do: {name, type}
    assert {"coding_session.jsonl", "coding_hello"} in held
    assert {"coding_session.jsonl", "coding_result"} in held
  end

  # A Stop for a linked computer that is asleep is kept by the home, whose
  # receipt names the turn it will deliver the Stop to.
  test "the receipt for a Stop the home keeps holds to the cancel reply's schema" do
    stop = %{"type" => "coding_cancel", "task_id" => "task_01", "turn_id" => "turn_01"}
    s = %{peer: %{connected: false}, device: "phone", generation: "g1", epoch: 3}
    %{receipt: receipt} = Stops.intent(Map.put(s, :executor_id, "studio_02"), stop)
    assert %{"status" => "stop_pending"} = kept = wire(receipt)
    assert errors(kept, "coding_cancel_result") == []
    refute errors(Map.delete(kept, "turn_id"), "coding_cancel_result") == []
    assert errors(%{"status" => "stopping"}, "coding_cancel_result") == []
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

  # The engine sends every model id of a row, an open and a turn, null when
  # unknown, so a label never stands without the id it names.
  test "each model id an app may show comes with its label, and each label with its id" do
    %{"result" => %{"rows" => [row | _]}} = reply("r1")
    %{"result" => opened} = reply("r2")
    %{"result" => %{"turns" => [turn | _]}} = reply("r6")

    shown = [
      {row, "coding_row", ~w(model selected_model effective_model)},
      {opened, "coding_open_result", ~w(model selected_model effective_model observed_model)},
      {turn, "coding_details_turn", ~w(requested_model observed_model)}
    ]

    for {value, name, ids} <- shown, id <- ids, field <- [id, id <> "_label"] do
      assert errors(value, name) == [], name
      refute errors(Map.delete(value, field), name) == [], "#{name} without #{field}"
    end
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

defmodule FermixCore.Coding.WireRepliesTest do
  # Each reply below is the engine's own on a real Code stream: a home, its
  # computer's store and a turn run by a scripted CLI. Each holds to its
  # closed schema in coding.schema.json and to its golden reply in
  # fixtures/coding_replies.jsonl, which is the engine's reply with its
  # handles renamed.
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor
  alias FermixCore.Coding.Executor.ClaudeHost
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.Provider
  alias FermixCore.Coding.Executor.ReviewSnapshot
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.ReviewStore
  alias FermixCore.CommandRunner
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.WireSchema
  import FermixTestSupport.CodingDriver, only: [request: 3]

  @priv Path.expand("../../../priv/companion", __DIR__)
  @schema @priv |> Path.join("coding.schema.json") |> File.read!() |> Jason.decode!()
  @golden @priv
          |> Path.join("fixtures/coding_replies.jsonl")
          |> File.read!()
          |> String.split("\n", trim: true)
          |> Enum.map(&Jason.decode!/1)

  # The schemas of the replies not named after their request. A folder's
  # destination is the reply its grant gave.
  @reply_defs %{
    "decision" => "coding_decision_card",
    "destination" => "coding_grant_result",
    "notice" => "coding_notice_row"
  }

  # The handles and clock readings the engine mints for each run. A golden
  # names them with fictitious values, so each is compared by where it
  # recurs, never by its value.
  @minted ~w(action_window blob_id choice_id confirmation_id decision_id digest executor_id
             expires_at field_id file_id folder_id id next_cursor notice_id permission_ids
             policy_revision preview_digest preview_id project_id selected_permission_id
             source_turn_id task_id thread_id turn_id)

  defmodule Transcriber do
    @moduledoc "A dictation backend the home finds configured."
    def configured?(_opts), do: :ok
  end

  # Each CLI's models as it lists them, each marked by Fermix's own rule for
  # its vendor: Claude Code puts its pinned older model under More models,
  # and Codex's older Orchard Small, a line it lists a newer version of.
  defp agent(%{agent: "claude"}, _opts) do
    row = fn value, label, overflow ->
      %{
        "value" => value,
        "displayName" => label,
        "resolvedModel" => if(value == "default", do: "meadow-5-2", else: value),
        "supportedEffortLevels" => ~w(medium high),
        "overflow" => overflow
      }
    end

    rows = [row.("default", "Default (recommended)", nil), row.("meadow-4-9", "Meadow 4.9", true)]

    {:ok,
     %{
       version: "2.1.353",
       binary: "/bin/cat",
       config: %{"mode" => "manual", "bash_sandbox" => nil},
       auto: false,
       ultracode: false,
       default_model: nil,
       models: ClaudeHost.models(rows)
     }}
  end

  defp agent(_task, _opts) do
    rows = [
      %{model: "orchard-large", label: "Orchard Large", efforts: ~w(medium high), default: true},
      %{model: "orchard-2-small", label: "Orchard 2 Small", efforts: ~w(medium), default: false},
      %{model: "orchard-1-small", label: "Orchard 1 Small", efforts: ~w(medium), default: false}
    ]

    {:ok,
     %{
       version: "0.177.4",
       binary: "/bin/cat",
       config: %{},
       default_model: "orchard-large",
       models: Provider.codex_overflow(rows)
     }}
  end

  setup do
    root = SafeRm.make_tmp_dir!("coding-wire-replies")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    project = Path.join(root, "orchard")
    File.mkdir_p!(project)
    private = Path.join(root, "private")
    File.mkdir_p!(private)
    ledger = SafeRm.make_tmp_dir!("coding-wire-replies-store")
    on_exit(fn -> SafeRm.rm_rf!(ledger) end)
    db = MachineStore.path(ledger)
    store = start_supervised!({MachineStore, name: nil, path: db, open?: true})
    database = Path.join(private, "home.db")

    repo =
      start_supervised!(
        {Repo, name: nil, enabled: true, coding_store: store, database_path: database}
      )

    runtime = CodingDriver.options()

    index =
      start_supervised!(
        {Index,
         name: nil,
         store: store,
         repo: repo,
         registry: runtime[:registry],
         watch: fn _ -> {:ok, []} end,
         profile_mark: fn _ -> :fixture end,
         scan: fn _, _, _ -> {:ok, %{changed: 0, cursor: nil}} end,
         enabled?: fn -> true end}
      )

    check = fn v, _ -> %{vendor: v, account_id: "userA", ready: true, state: :ready} end
    passive = fn v, _ -> %{vendor: v, ready: false, state: :login_found, recovery: :host} end

    opts =
      runtime ++
        [
          repo: repo,
          index: index,
          check: check,
          passive: passive,
          inspect_agent: &agent/2,
          transcription: [backend: Transcriber],
          computer_name: "Studio Mac",
          always_on?: false,
          enabled?: fn -> true end,
          computers: fn -> {:ok, []} end,
          os_home: root,
          home: private,
          protected: []
        ]

    # A paired phone, so a notice it presents has a delivery to mark.
    who = %{
      device: "phone",
      client: :phone,
      role: :primary,
      owner: "main",
      caller: :independent,
      pairing: "pairing-1"
    }

    assert {:ok, s, hello} = Service.open(who, opts)
    continued = send!(s, request(s, "continue", %{"expected_rev" => 0}))
    {:ok, _} = Registry.register(opts[:registry], {:index, s.home, s.owner}, s.device)
    checkout(project)
    %{s: s, hello: hello, continued: continued, project: project, db: db}
  end

  defp errors(value, name), do: WireSchema.errors(value, WireSchema.ref(name), @schema)

  defp golden(id), do: Enum.find(@golden, &(&1["request_id"] == id or &1["type"] == id))

  # The reply holds to its schema and is its golden, handles aside.
  defp held(reply, name, id) do
    assert errors(reply, name) == [], name
    golden = golden(id)
    expected = if golden["type"] == "coding_result", do: golden["result"], else: golden
    assert errors(expected, name) == [], id
    assert canonical(reply) == canonical(expected), name
    reply
  end

  defp canonical(value) do
    names =
      value
      |> minted([])
      |> Enum.reverse()
      |> Enum.uniq()
      |> Enum.with_index()
      |> Map.new()

    rename(value, names)
  end

  # A permission field's `id` is the contract's name for the setting; every
  # other `id` is a handle.
  defp minted(map, acc) when is_map(map) do
    handles = if Map.has_key?(map, "applicability"), do: @minted -- ["id"], else: @minted

    map
    |> Enum.sort()
    |> Enum.reduce(acc, fn {key, value}, acc ->
      if key in handles, do: Enum.reverse(List.wrap(value)) ++ acc, else: minted(value, acc)
    end)
  end

  defp minted(list, acc) when is_list(list), do: Enum.reduce(list, acc, &minted/2)
  defp minted(_scalar, acc), do: acc

  defp rename(map, names) when is_map(map),
    do: Map.new(map, fn {k, v} -> {k, rename(v, names)} end)

  defp rename(list, names) when is_list(list), do: Enum.map(list, &rename(&1, names))

  defp rename(scalar, names) do
    case Map.fetch(names, scalar) do
      {:ok, n} when not is_nil(scalar) -> {:minted, n}
      _ -> scalar
    end
  end

  # A checkout whose commit is the same on every run.
  defp checkout(dir) do
    File.mkdir_p!(Path.join(dir, "lib/notes"))
    File.write!(Path.join(dir, "lib/harvest.ex"), "defmodule Harvest do\nend\n")
    File.write!(Path.join(dir, "lib/rules.md"), "Pick ripe fruit first.\n")
    git(dir, ~w(init -q))
    git(dir, ~w(add lib))
    git(dir, ~w(commit -q -m init))

    File.write!(
      Path.join(dir, "lib/harvest.ex"),
      "defmodule Harvest do\n  # Retry three times.\nend\n"
    )
  end

  defp git(dir, args) do
    who = [{"GIT_AUTHOR_NAME", "Fixture"}, {"GIT_AUTHOR_EMAIL", "fixture@example.test"}]

    at = [
      {"GIT_AUTHOR_DATE", "2026-12-18T09:00:00Z"},
      {"GIT_COMMITTER_DATE", "2026-12-18T09:00:00Z"}
    ]

    by = [{"GIT_COMMITTER_NAME", "Fixture"}, {"GIT_COMMITTER_EMAIL", "fixture@example.test"}]
    base = [{"HOME", dir}, {"GIT_CONFIG_NOSYSTEM", "1"}, {"PATH", "/usr/bin:/bin"}]
    opts = [cwd: dir, env_mode: :replace, env: base ++ who ++ by ++ at, timeout_ms: 10_000]

    assert {:ok, %{exit: 0}} =
             CommandRunner.run(System.find_executable("git"), ["-C", dir | args], opts)
  end

  defp granted(s) do
    assert %{"folders" => [%{"folder_id" => folder, "revision" => rev}]} =
             page = call(s, "folders", %{})

    grant = %{"folder_id" => folder, "expected_rev" => rev}
    assert %{"approved" => true} = reply = call(s, "grant", grant)
    {folder, page, reply}
  end

  defp turn(folder) do
    %{
      "text" => "Check the harvest totals",
      "intent" => "start",
      "agent" => "codex",
      "folder_id" => folder,
      "expected_rev" => 0
    }
  end

  # A turn whose CLI waits on its one card.
  defp waiting(ctx) do
    {folder, _, _} = granted(ctx.s)
    sent = request(ctx.s, "turn", turn(folder))
    assert %{"task_id" => id} = receipt = send!(ctx.s, sent)
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    {sent, receipt}
  end

  # A turn that asked once and finished once the owner allowed it.
  defp settled(ctx) do
    {_sent, %{"task_id" => id, "turn_id" => turn}} = waiting(ctx)
    open = call(ctx.s, "open", %{"task_id" => id})
    [card] = open["pending"]
    choice = Enum.find(card["choices"], &(&1["kind"] == "allow_once"))

    answer = %{
      "task_id" => id,
      "turn_id" => turn,
      "expected_rev" => open["revision"],
      "decision_id" => card["decision_id"],
      "choice_id" => choice["id"],
      "digest" => card["digest"]
    }

    assert %{"accepted" => true} = call(ctx.s, "answer", answer)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    {id, turn}
  end

  defp call(s, op, attrs), do: send!(s, request(s, op, attrs))

  # Every reply a test here reads holds to the schema of its request's
  # result, so a request whose result the contract does not describe fails.
  defp send!(s, %{"type" => "coding_" <> op} = request) do
    assert {:ok, reply} = Service.call(s, request)
    name = Map.get(@reply_defs, op, "coding_#{op}_result")
    assert Map.has_key?(@schema["$defs"], name), "the contract has no #{name}"
    assert errors(reply, name) == [], name
    reply
  end

  # The scripted CLI, its card's detail that many bytes long.
  defp long_card(bytes) do
    fn task, request, opts ->
      {:ok, %{argv: ["-c", script]} = launch} = CodingDriver.prepare(task, request, opts)
      long = String.replace(script, ~s("detail":"make test"), ~s("detail":"#{fill(bytes)}"))
      assert long != script
      {:ok, %{launch | argv: ["-c", long]}}
    end
  end

  defp fill(bytes), do: String.duplicate("x", bytes)

  # The scripted CLI, its turn asking for `model` and its session bound to it.
  defp reporting(model) do
    fn task, request, opts ->
      {:ok, %{argv: ["-c", script]} = launch} = CodingDriver.prepare(task, request, opts)
      bound = ~s({"type":"bound","native_id":"session-A")
      named = String.replace(script, bound, bound <> ~s(,"model":"#{model}"))
      assert named != script
      {:ok, Map.merge(launch, %{argv: ["-c", named], model: model})}
    end
  end

  # The two replies that carry a session's waiting cards.
  defp carriers(s, id) do
    [
      {"coding_open_result", call(s, "open", %{"task_id" => id})},
      {"coding_live_result", call(s, "live", %{"task_id" => id, "after_seq" => 0})}
    ]
  end

  test "the Code hello holds to its schema and its golden", ctx do
    frame = Protocol.wire(Map.merge(ctx.hello, %{type: "coding_hello", primary_epoch: 3}))
    held(frame, "coding_hello", "coding_hello")
    refute errors(Map.put(frame, "title", "Studio"), "coding_hello") == []
    refute errors(put_in(frame, ["targets", Access.at(0), "source"], "cli"), "coding_hello") == []
    unheard = %{"available" => false, "reason" => "transcription_unavailable"}
    assert errors(%{frame | "dictation" => unheard}, "coding_hello") == []
  end

  # The replies every app decodes on the way to a running turn and its Stop.
  test "a Continue, a folder grant and its destination, a Send and its Stop hold to their schemas and goldens",
       ctx do
    held(ctx.continued, "coding_continue_result", "r18")
    refute errors(Map.put(ctx.continued, "profile", "/Users/a"), "coding_continue_result") == []
    {folder, _page, grant} = granted(ctx.s)
    held(grant, "coding_grant_result", "r19")

    # The destination of an approved folder is what its grant answered.
    assert call(ctx.s, "destination", %{"folder_id" => folder}) == grant
    sent = request(ctx.s, "turn", turn(folder))
    assert %{"task_id" => id, "turn_id" => turn} = receipt = send!(ctx.s, sent)
    held(receipt, "coding_turn_result", "r20")
    refute errors(Map.put(receipt, "native_id", "019a2b3c"), "coding_turn_result") == []
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    %{"revision" => rev} = call(ctx.s, "open", %{"task_id" => id})
    stop = %{"task_id" => id, "turn_id" => turn, "expected_rev" => rev}
    held(call(ctx.s, "cancel", stop), "coding_cancel_result", "r21")
    assert_receive {:coding_activity, _, ^id, :interrupted}, 15_000

    # A Stop after the turn ended answers with its outcome.
    assert %{"status" => "stopped"} = ended = call(ctx.s, "cancel", stop)
    assert errors(ended, "coding_cancel_result") == []
  end

  test "a folder page, the options for a draft there and its project hold to their schemas and goldens",
       ctx do
    {folder, page, _} = granted(ctx.s)
    held(page, "coding_folders_result", "r15")
    draft = %{"agent" => "codex", "folder_id" => folder}
    options = held(call(ctx.s, "options", draft), "coding_options_result", "r9")
    refute errors(Map.put(options, "argv", ["codex"]), "coding_options_result") == []
    assert Enum.map(options["models"], & &1["overflow"]) == [false, false, true]
    unmarked = update_in(options, ["models", Access.at(0)], &Map.delete(&1, "overflow"))
    refute errors(unmarked, "coding_options_result") == []
    claude = %{draft | "agent" => "claude"}
    claude = held(call(ctx.s, "options", claude), "coding_options_result", "r28")

    assert Enum.map(claude["models"], &{&1["label"], &1["overflow"]}) ==
             [{"Default (recommended)", false}, {"Meadow 4.9", true}]

    assert claude["ultracode"] == false
    refute Map.has_key?(options, "ultracode")
    refute errors(%{claude | "ultracode" => "off"}, "coding_options_result") == []
    # A draft runs no row yet; a session's options name its row and effort.
    refute Map.has_key?(claude, "effective_model_id")
    running = %{"effective_model_id" => "row", "effective_effort_id" => "effort"}
    assert errors(Map.merge(claude, running), "coding_options_result") == []
    refute errors(Map.put(claude, "effective_model_id", nil), "coding_options_result") == []

    projects = held(call(ctx.s, "projects", %{}), "coding_projects_result", "r14")

    refute errors(Map.put(projects, "projects", [%{"name" => "x"}]), "coding_projects_result") ==
             []
  end

  test "a waiting turn's status and card, and its inbox once it ends, hold to their schemas and goldens",
       ctx do
    {sent, receipt} = waiting(ctx)
    id = receipt["task_id"]
    status = call(ctx.s, "status", %{"original_request_id" => sent["request_id"]})
    held(status, "coding_status_result", "r7")
    open = call(ctx.s, "open", %{"task_id" => id})
    [%{"decision_id" => decision} = card] = open["pending"]
    shown = call(ctx.s, "decision", %{"task_id" => id, "decision_id" => decision})
    assert held(shown, "coding_decision_card", "r17") == card
    refute errors(Map.put(shown, "ref", "link-1"), "coding_decision_card") == []
    choice = Enum.find(card["choices"], &(&1["kind"] == "allow_once"))

    answer = %{
      "task_id" => id,
      "turn_id" => receipt["turn_id"],
      "expected_rev" => open["revision"],
      "decision_id" => decision,
      "choice_id" => choice["id"],
      "digest" => card["digest"]
    }

    assert %{"accepted" => true} = call(ctx.s, "answer", answer)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    inbox = held(call(ctx.s, "inbox", %{}), "coding_inbox_result", "r16")
    retyped = put_in(inbox, ["notices", Access.at(0), "kind"], "interrupted")
    refute errors(retyped, "coding_inbox_result") == []
    [%{"notice_id" => notice, "revision" => shown}] = inbox["notices"]
    seen = %{"notice_id" => notice, "expected_rev" => shown}
    held(call(ctx.s, "presented", seen), "coding_presented_result", "r22")
    held(call(ctx.s, "read", seen), "coding_read_result", "r23")
  end

  # A rule preview carries the words the driver gives the rule it offers:
  # here Claude Code's offer to always allow a command in this project.
  test "a rule preview holds to its schema and its golden", ctx do
    {folder, _, _} = granted(ctx.s)

    offer = %{
      "type" => "addRules",
      "behavior" => "allow",
      "destination" => "localSettings",
      "rules" => [%{"toolName" => "Bash", "ruleContent" => "mix test"}]
    }

    asked = %{
      "subtype" => "can_use_tool",
      "tool_name" => "Bash",
      "tool_use_id" => "call-1",
      "input" => %{"command" => "mix test"},
      "permission_suggestions" => [offer]
    }

    frame = %{"type" => "control_request", "request_id" => "ask-1", "request" => asked}
    steps = [:handshake, :started, {:frame, frame}, {:read, "answers"}]
    s = %{ctx.s | opts: Keyword.put(ctx.s.opts, :prepare, CodingDriver.provider("claude", steps))}
    sent = request(s, "turn", %{turn(folder) | "agent" => "claude"})
    assert %{"task_id" => id, "turn_id" => turn} = send!(s, sent)
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    %{"pending" => [card], "revision" => rev} = call(s, "open", %{"task_id" => id})
    choice = Enum.find(card["choices"], &(&1["kind"] == "save_rule"))

    preview = %{
      "task_id" => id,
      "turn_id" => turn,
      "expected_rev" => rev,
      "decision_id" => card["decision_id"],
      "choice_id" => choice["id"],
      "digest" => card["digest"]
    }

    shown = held(call(s, "rule_preview", preview), "coding_rule_preview_result", "r24")
    refute errors(Map.put(shown, "update", offer), "coding_rule_preview_result") == []
    scoped = put_in(shown, ["rule", "scope"], "localSettings")
    refute errors(scoped, "coding_rule_preview_result") == []
  end

  # A waiting card rides the open and live replies whole until the cards
  # pass 10,000 bytes; past that each rides as its header, which says to
  # fetch the card. Either way each entry of `pending` is one the contract
  # names, and nothing else is.
  test "a waiting card rides the open and live replies whole, as the card schema says", ctx do
    {_sent, %{"task_id" => id}} = waiting(ctx)

    for {name, reply} <- carriers(ctx.s, id) do
      assert errors(reply, name) == [], name
      assert [card] = reply["pending"]
      assert errors(card, "coding_decision_card") == [], name
      refute errors(%{reply | "pending" => [Map.put(card, "must_open", true)]}, name) == []
      refute errors(%{reply | "pending" => [Map.delete(card, "digest")]}, name) == []
    end
  end

  # Claude Code writes a new session's transcript once its first turn runs,
  # in a profile here of this test's own: until then the history is an
  # empty page with no cursor, and a page asked for after reads it.
  test "a new session's history is an empty page until its transcript is written", ctx do
    profile = SafeRm.make_tmp_dir!("coding-wire-history-profile")
    on_exit(fn -> SafeRm.rm_rf!(profile) end)
    steps = [:handshake, :started, {:read, "hold"}]

    opts =
      ctx.s.opts
      |> Keyword.put(:prepare, CodingDriver.provider("claude", steps))
      |> Keyword.put(:vendor_opts, home: profile, claude_config_dir: profile)

    s = %{ctx.s | opts: opts}
    {folder, _, _} = granted(s)
    sent = request(s, "turn", %{turn(folder) | "agent" => "claude"})
    assert %{"task_id" => id} = send!(s, sent)
    assert_receive {:coding_activity, _, ^id, :running}, 15_000

    assert %{"task_id" => ^id, "items" => [], "next_cursor" => nil} =
             call(s, "history", %{"task_id" => id})

    session = CodingDriver.claude_session()
    dir = Path.join([profile, "projects", "orchard"])
    File.mkdir_p!(dir)

    rows = [
      %{type: "user", uuid: "u-1", message: %{content: "Check the harvest totals"}},
      %{type: "assistant", uuid: "a-1", message: %{content: "They add up"}}
    ]

    line = &(Jason.encode!(Map.merge(&1, %{sessionId: session, cwd: ctx.project})) <> "\n")
    File.write!(Path.join(dir, session <> ".jsonl"), Enum.map_join(rows, line))

    assert %{"items" => [%{"kind" => "user", "text" => "Check the harvest totals"}, reply]} =
             call(s, "history", %{"task_id" => id})

    assert %{"kind" => "reply", "text" => "They add up"} = reply
  end

  # The app read the options, whose list names `orchard-large`, before its
  # Send, and the CLI bound the session to that model: the open reply names
  # it in the list's words, and keeps the id.
  test "an open reply names the session's models in the words the CLI listed", ctx do
    s = %{ctx.s | opts: Keyword.put(ctx.s.opts, :prepare, reporting("orchard-large"))}
    {folder, _, _} = granted(s)
    draft = %{"agent" => "codex", "folder_id" => folder}
    assert %{"models" => [%{"label" => "Orchard Large"} | _]} = call(s, "options", draft)
    assert %{"task_id" => id} = send!(s, request(s, "turn", turn(folder)))
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    open = call(s, "open", %{"task_id" => id})
    fields = ~w(model selected_model effective_model observed_model)
    assert Enum.map(fields, &open[&1]) == List.duplicate("orchard-large", 4)
    assert Enum.map(fields, &open[&1 <> "_label"]) == List.duplicate("Orchard Large", 4)
  end

  test "a card past 10,000 bytes rides the open and live replies as its header", ctx do
    s = %{ctx.s | opts: Keyword.put(ctx.s.opts, :prepare, long_card(12_000))}
    {_sent, %{"task_id" => id}} = waiting(%{ctx | s: s})

    for {name, reply} <- carriers(s, id) do
      assert errors(reply, name) == [], name
      assert [%{"must_open" => true, "decision_id" => decision} = header] = reply["pending"]
      assert errors(header, "coding_decision_header") == [], name
      refute errors(%{reply | "pending" => [Map.delete(header, "kind")]}, name) == []
      refute errors(%{reply | "pending" => [Map.put(header, "title", "Run")]}, name) == []
      card = call(s, "decision", %{"task_id" => id, "decision_id" => decision})
      assert errors(card, "coding_decision_card") == []
      assert card["detail"] == fill(12_000)
      assert Map.take(card, Map.keys(header)) == Map.delete(header, "must_open")
    end
  end

  # A folder's size is the filesystem's own, so it is left out of the
  # comparison; a file's is its bytes.
  test "a task's files, a file's diff preview and its one chunk hold to their schemas and goldens",
       ctx do
    {_sent, %{"task_id" => id}} = waiting(ctx)
    %{"files" => top} = call(ctx.s, "files", %{"task_id" => id})
    lib = Enum.find(top, &(&1["name"] == "lib"))
    listed = call(ctx.s, "files", %{"task_id" => id, "directory_id" => lib["file_id"]})
    assert errors(listed, "coding_files_result") == []

    sized =
      &update_in(&1, ["files", Access.filter(fn f -> f["directory"] end), "size"], fn _ -> 0 end)

    held(sized.(listed), "coding_files_result", "r10")
    file = Enum.find(listed["files"], &(&1["name"] == "harvest.ex"))
    asked = %{"task_id" => id, "file_id" => file["file_id"], "view" => "diff"}
    preview = held(call(ctx.s, "preview", asked), "coding_preview_result", "r11")
    fetch = %{"task_id" => id, "blob_id" => preview["blob_id"], "sha256" => preview["sha256"]}
    chunk = held(call(ctx.s, "blob", Map.put(fetch, "offset", 0)), "coding_blob_result", "r12")
    refute errors(Map.put(chunk, "path", "lib/harvest.ex"), "coding_blob_result") == []
  end

  # A deleted file, a staged one, an edit, an exact rename and two untracked
  # files, one of them binary, as the session's folder holds them.
  test "a session's changed files hold to their schema and golden", ctx do
    {_sent, %{"task_id" => id}} = waiting(ctx)
    lib = Path.join(ctx.project, "lib")
    File.write!(Path.join(lib, "baskets.md"), "Wicker baskets.\n")
    git(ctx.project, ~w(add lib/baskets.md))
    git(ctx.project, ~w(commit -q -m baskets))
    SafeRm.rm!(Path.join(lib, "baskets.md"))
    File.write!(Path.join(lib, "crates.ex"), "defmodule Crates do\nend\n")
    git(ctx.project, ~w(add lib/crates.ex))
    File.rename!(Path.join(lib, "rules.md"), Path.join(lib, "notes/rules.md"))
    File.write!(Path.join(lib, "notes/ladders.md"), "Two ladders.\nOne crate.\n")
    File.write!(Path.join(lib, "notes/label.png"), <<137, "PNG", 13, 10>>)
    # The scripted CLI counts its starts in a file of the folder; Git ignores it.
    File.write!(Path.join(ctx.project, ".gitignore"), "starts\n")

    listed = call(ctx.s, "changed_files", %{"task_id" => id})
    held(listed, "coding_changed_files_result", "r27")
    deleted = Enum.find(listed["files"], &(&1["change"] == "deleted"))
    refute errors(Map.put(deleted, "path", "lib/baskets.md"), "coding_changed_file") == []
    refute errors(%{deleted | "change" => "copied"}, "coding_changed_file") == []
  end

  # An open reads the session folder's Git state into its row and the turn's
  # end reads it again; the list shows the kept state and runs no Git.
  # Stop, an answer and a steer hold to the revision the app last read, so
  # nothing read while the turn runs moves it; the turn's end keeps the
  # folder's Git state.
  # Git state is shown, never acted on, so a read while Fermix runs a turn
  # changes the row and keeps the revision an answer carries.
  test "a Git state read while a turn runs keeps its revision, and the turn's end reads it again",
       ctx do
    {_sent, %{"task_id" => id, "turn_id" => turn}} = waiting(ctx)
    opened = call(ctx.s, "open", %{"task_id" => id})
    File.write!(Path.join(ctx.project, "lib/notes/crates.md"), "Four crates.\n")
    %{"total" => %{"files" => files}} = call(ctx.s, "changed_files", %{"task_id" => id})
    assert %{"git" => %{"changed" => ^files} = during, "revision" => rev} = row(ctx.s, id)
    assert rev == opened["revision"]
    [card] = opened["pending"]
    choice = Enum.find(card["choices"], &(&1["kind"] == "allow_once"))

    answer = %{
      "task_id" => id,
      "turn_id" => turn,
      "expected_rev" => opened["revision"],
      "decision_id" => card["decision_id"],
      "choice_id" => choice["id"],
      "digest" => card["digest"]
    }

    assert %{"accepted" => true} = call(ctx.s, "answer", answer)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    kept = listed(ctx.s, id, during, 20)
    %{"total" => %{"files" => now}} = call(ctx.s, "changed_files", %{"task_id" => id})
    assert now > files
    assert %{"branch" => branch, "commit" => short, "changed" => ^now} = kept
    assert is_binary(branch) and is_binary(short) and kept["worktree"] == nil
  end

  defp row(s, id), do: Enum.find(call(s, "list", %{})["rows"], &(&1["task_id"] == id))

  # The row's Git state once it is no longer `old`, read again after each
  # change the owner's apps are told of, at most `n` of them.
  defp listed(s, id, old, n) do
    case row(s, id)["git"] do
      ^old when n > 0 ->
        assert_receive {:coding_index, _}, 10_000
        listed(s, id, old, n - 1)

      other ->
        other
    end
  end

  test "a session's children and a review's findings hold to their schemas and goldens", ctx do
    {_sent, %{"task_id" => id, "turn_id" => turn}} = waiting(ctx)
    scope = Map.put(ctx.s, :authorized?, fn -> true end)
    lib = Enum.find(call(ctx.s, "files", %{"task_id" => id})["files"], &(&1["name"] == "lib"))
    listed = call(ctx.s, "files", %{"task_id" => id, "directory_id" => lib["file_id"]})
    file = Enum.find(listed["files"], &(&1["name"] == "harvest.ex"))
    assert {:ok, task} = Executor.task(scope, id)
    selected = %{"files" => [file["file_id"]], "text" => "Check the retry."}
    assert {:ok, snapshot} = ReviewSnapshot.capture(scope, task, selected)
    reviewed(ctx.db, id, turn, snapshot)
    children = held(call(ctx.s, "children", %{"task_id" => id}), "coding_children_result", "r8")

    refute errors(
             put_in(children, ["children", Access.at(0), "status"], "stopping"),
             "coding_children_result"
           ) == []

    asked = %{"task_id" => id, "review_id" => "review-1"}
    held(call(ctx.s, "findings", asked), "coding_findings_result", "r13")

    # A review that was stopped reads as every other stopped turn does.
    execute(ctx.db, "UPDATE coding_turns SET status='interrupted' WHERE turn_id='review-turn'")
    assert %{"status" => "stopped"} = stopped = call(ctx.s, "findings", asked)
    assert errors(stopped, "coding_findings_result") == []
  end

  # The computer's Codex reviews a settled turn, its profile an empty
  # folder of this test's own, outside the folders Code lists.
  test "a review's options and its preview hold to their schemas and goldens", ctx do
    profile = SafeRm.make_tmp_dir!("coding-wire-review-profile")
    on_exit(fn -> SafeRm.rm_rf!(profile) end)
    vendor = [home: profile, codex_home: profile, claude_config_dir: profile]
    s = %{ctx.s | opts: Keyword.put(ctx.s.opts, :vendor_opts, vendor)}
    {id, turn} = settled(%{ctx | s: s})
    lib = Enum.find(call(s, "files", %{"task_id" => id})["files"], &(&1["name"] == "lib"))
    listed = call(s, "files", %{"task_id" => id, "directory_id" => lib["file_id"]})
    file = Enum.find(listed["files"], &(&1["name"] == "harvest.ex"))
    asked = %{"task_id" => id, "agent" => "codex"}
    options = held(call(s, "review_options", asked), "coding_review_options_result", "r25")
    [%{"id" => model, "default" => true} | _] = options["models"]
    assert Enum.map(options["models"], & &1["overflow"]) == [false, false, true]
    unmarked = update_in(options, ["models", Access.at(2)], &Map.delete(&1, "overflow"))
    refute errors(unmarked, "coding_review_options_result") == []

    preview = %{
      "task_id" => id,
      "expected_rev" => call(s, "open", %{"task_id" => id})["revision"],
      "source_turn_id" => turn,
      "agent" => "codex",
      "model_id" => model,
      "policy_revision" => options["policy_revision"],
      "text" => "Check the retry.",
      "files" => [file["file_id"]]
    }

    shown = held(call(s, "review_preview", preview), "coding_review_preview_result", "r26")
    assert {shown["model"], shown["model_label"]} == {"orchard-large", "Orchard Large"}
  end

  # A helper the agent started and a finished review, as the store keeps
  # them, with the findings the store reads out of the reviewer's reply.
  defp reviewed(db, task, turn, snapshot) do
    execute(db, """
    INSERT INTO coding_threads(thread_id,task_id,vendor,native_id,role,model,source,
      parent_turn,observed_at,holder)
    VALUES('helper-1','#{task}','codex','helper-native','helper',NULL,'cli',NULL,1797400200,'idle'),
      ('review-1','#{task}','claude',NULL,'review','orchard-review','code','#{turn}',1797400100,'idle')
    """)

    execute(db, """
    INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,status,started_at,ended_at)
    VALUES('review-turn','#{task}',2,'review-1','code','review_once','completed',1797400100,1797400160)
    """)

    {:ok, conn} = Exqlite.Sqlite3.open(db)
    review = Map.take(snapshot, [:base, :files, :fingerprint])
    began = %{review: review, holder: "review-1", source_turn_id: turn}
    text = "- [P1] lib/harvest.ex:2 retries with no bound.\n- Add a test for the retry."
    finished = %{action: "review_once", finding: text, thread_id: "review-1"}

    try do
      assert :ok = ReviewStore.begin(conn, began)
      assert :ok = ReviewStore.finish(conn, finished, "completed")
    after
      :ok = Exqlite.Sqlite3.close(conn)
    end
  end

  defp execute(db, sql) do
    {:ok, conn} = Exqlite.Sqlite3.open(db)

    try do
      assert :ok = Exqlite.Sqlite3.execute(conn, sql)
    after
      :ok = Exqlite.Sqlite3.close(conn)
    end
  end
end
