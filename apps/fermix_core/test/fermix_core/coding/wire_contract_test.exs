defmodule FermixCore.Coding.WireContractTest do
  # What the apps receive is held to coding.schema.json, the file both apps
  # vendor: the golden replies, and the rows the engine itself lists.
  use ExUnit.Case, async: true

  alias FermixCoding.Claude
  alias FermixCoding.Codex
  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Home.Stops
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Inventory
  alias FermixCore.Coding.Store.Requests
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
    "r27" => "coding_changed_files_result",
    "r28" => "coding_options_result",
    "r29" => "coding_changes_result",
    "r30" => "coding_close_result",
    "r31" => "coding_steer_result",
    "r32" => "coding_forget_result",
    "r33" => "coding_check_result",
    "r34" => "coding_refresh_result",
    "r35" => "coding_default_result",
    "r36" => "coding_ungrant_result",
    "r37" => "coding_permission_result",
    "r38" => "coding_login_begin_result",
    "r39" => "coding_login_status_result",
    "r40" => "coding_login_status_result",
    "r41" => "coding_login_cancel_result",
    "r42" => "coding_project_create_result",
    "r43" => "coding_project_rename_result",
    "r44" => "coding_project_attach_result",
    "r45" => "coding_project_detach_result",
    "r46" => "coding_project_remove_result",
    "r47" => "coding_update_result",
    "r48" => "coding_dictation_begin_result",
    "r49" => "coding_dictation_chunk_result",
    "r50" => "coding_dictation_finish_result",
    "r51" => "coding_dictation_cancel_result",
    "r52" => "coding_release_result",
    "r53" => "coding_spec_files_result",
    "r54" => "coding_spec_read_result",
    "r55" => "coding_approve_spec_result",
    "r58" => "coding_project_recaps_result",
    "r64" => "coding_inbox_result",
    "r65" => "coding_notify_result",
    "r66" => "coding_configuration_result",
    "r67" => "coding_acknowledge_result",
    "r68" => "coding_answer_result",
    "r69" => "coding_notice_row",
    "r70" => "coding_live_result",
    "r71" => "coding_open_result",
    "r72" => "coding_open_result",
    "r73" => "coding_open_result",
    "r74" => "coding_inbox_result",
    "r75" => "coding_login_begin_result",
    "r76" => "coding_login_status_result",
    "r77" => "coding_login_callback_result",
    "r78" => "coding_live_result",
    "r79" => "coding_history_result",
    "r80" => "coding_steer_result",
    "r81" => "coding_open_result",
    "r82" => "coding_changes_result",
    "r83" => "coding_open_result",
    "r84" => "coding_open_result",
    "r85" => "coding_history_result",
    "r86" => "coding_live_result",
    "r87" => "coding_options_result",
    "r88" => "coding_check_result",
    "r89" => "coding_options_result",
    "r90" => "coding_check_result",
    "r91" => "coding_open_result",
    "r92" => "coding_details_result",
    "r93" => "coding_history_result",
    "r94" => "coding_live_result",
    "r95" => "coding_options_result",
    "r96" => "coding_commands_result",
    "r97" => "coding_stop_step_result",
    "r98" => "coding_details_result",
    "r99" => "coding_rewind_result",
    "r100" => "coding_goal_result",
    "r101" => "coding_live_result",
    "r102" => "coding_list_result",
    "r103" => "coding_open_result",
    "r104" => "coding_details_result"
  }
  @protocol @priv |> Path.join("PROTOCOL.md") |> File.read!()
  @companion @priv |> Path.join("protocol.schema.json") |> File.read!() |> Jason.decode!()
  # The server frames the contract names after their type, and the replies
  # whose schema is not named after their request.
  @frame_defs ~w(coding_hello coding_changed coding_error coding_rows coding_notice
                 coding_inbox_changed coding_options_changed coding_usage_changed coding_targets
                 coding_commands_changed)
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
    assert length(replies) == 105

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

  # A request added to the contract without its reply's schema, or without a
  # golden of that reply, fails here by name.
  test "every request type has a schema for its reply and a golden that holds to it" do
    types =
      for %{"properties" => %{"type" => %{"const" => t}}} <- @schema["oneOf"], uniq: true, do: t

    assert Enum.sort(types) == Enum.sort(Protocol.types())
    assert for(t <- types, not is_map_key(@schema["$defs"], reply_def(t)), do: t) == []

    held =
      for %{"request_id" => id, "result" => result} <- frames("coding_replies.jsonl"),
          errors(result, @replies[id]) == [],
          do: @replies[id]

    assert for(t <- types, reply_def(t) not in held, do: t) == []
  end

  # The fields PROTOCOL.md says a repeated request's receipt keeps are the
  # ones the engine keeps.
  test "the notes name every field a receipt keeps" do
    [_, rest] = String.split(@protocol, "retrieves the recorded receipt", parts: 2)
    [list, _] = String.split(rest, "Any other is missing", parts: 2)
    named = Regex.scan(~r/`([a-z_]+)`/, list, capture: :all_but_first)
    assert named |> List.flatten() |> Enum.sort() == Enum.sort(Requests.safe_fields())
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

  # The engine offers no turn where another app keeps the session, and a watch
  # only where that app is at work (`Store.Pages.hold/1`): an app tells the two
  # by the word for each. One whose request waits offers its answer instead.
  test "every example of a session another app keeps offers what the engine does" do
    kept =
      for file <- ["coding_replies.jsonl", "coding_grant.jsonl", "coding_terminal.jsonl"],
          frame <- frames(file),
          result = frame["result"] || frame,
          row <- result["rows"] || [result],
          row["restriction"] in ~w(external_writer held_elsewhere),
          uniq: true,
          do: {row["activity"], row["restriction"], row["allowed_actions"]}

    assert Enum.sort(kept) == [
             {"idle", "held_elsewhere", ~w(open history fork update forget)},
             {"needs_answer", "external_writer", ~w(open history answer fork)},
             {"open_elsewhere", "external_writer", ~w(open history notify fork)}
           ]
  end

  # A session that a harness's program lists, and that nothing can say is closed there: what
  # an app is offered, what a Send there answers, and its history and its form.
  test "the examples of a session started outside are the engine's own" do
    frames = frames("coding_outside.jsonl")
    [%{"rows" => rows} | _] = frames

    assert Enum.map(rows, &{&1["activity"], &1["restriction"], &1["allowed_actions"]}) == [
             {"idle", "hold_unknown", ~w(open history fork update forget)},
             {"idle", "hold_unknown", ~w(open history update forget)}
           ]

    said = for %{"type" => "coding_error"} = error <- frames, do: Map.delete(error, "coding_v")

    assert said == [
             wire(Protocol.error("send", Protocol.held(:hold_unknown, "paper", true))),
             wire(Protocol.error("send2", Protocol.held(:hold_unknown, "paper", false))),
             wire(Protocol.error("past", :history_too_large))
           ]

    %{"result" => %{"fields" => [_fold, sheets]}} = List.last(frames)
    assert sheets["required"] == false
  end

  # An app that lets go of a session raises its revision, and the end of the
  # minute after another app's last write does not (`Store.Pages.lapse/3`), so
  # an app reads its open session again by more than the revision.
  test "the example rows show a session let go, and a minute that ended, at the engine's revisions" do
    rows =
      for %{"type" => "coding_rows", "rows" => rows} <- frames("coding_replies.jsonl"),
          row <- rows,
          do: {row["task_id"], row["revision"], row["activity"], row["restriction"]}

    assert [{"task_05", held, "idle", "held_elsewhere"}, {"task_05", free, "idle", nil}] =
             Enum.filter(rows, &(elem(&1, 0) == "task_05"))

    assert free == held + 1

    assert [{"task_07", kept, "open_elsewhere", nil}, {"task_07", kept, "idle", nil}] =
             Enum.filter(rows, &(elem(&1, 0) == "task_07"))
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
      frame = wire(Map.put(Protocol.error("r1", String.to_atom(code)), :coding_v, 2))
      assert errors(frame, "coding_error") == [], code
    end

    stale = wire(Map.put(Protocol.error(nil, {:stale_revision, 4}), :coding_v, 2))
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
        "coding_v" => 2,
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

    base = %{"type" => "coding_changed", "coding_v" => 2, "executor_id" => "studio_02"}
    assert errors(Map.put(base, "resync", true), "coding_changed") == []

    refute errors(Map.merge(base, %{"task_id" => "t", "status" => "busy"}), "coding_changed") ==
             []

    refute errors(Map.put(base, "status", "running"), "coding_changed") == []

    refute errors(Map.merge(base, %{"task_id" => "t", "status" => "progress"}), "coding_changed") ==
             []

    refute errors(Map.put(base, "title", "Check totals"), "coding_changed") == []
  end

  # What came of a card stands with the card's ID, on the one change that ends it, and
  # who decided stands wherever somebody did.
  test "the change that ends a terminal's request says what came of it, whole or not at all" do
    changes = for %{"type" => "coding_changed"} = f <- frames("coding_terminal.jsonl"), do: f
    assert length(changes) == 16
    [ended | others] = Enum.filter(changes, &Map.has_key?(&1, "outcome"))
    # Another waits while the first ends, and none does when each of the others ends.
    assert ended["status"] == "needs_input"
    assert Enum.map(others, & &1["status"]) == List.duplicate("resolved", 4)

    good = [
      ended,
      %{ended | "by" => "terminal"},
      %{ended | "outcome" => "denied", "status" => "resolved"},
      ended |> Map.put("outcome", "unanswered") |> Map.delete("by")
    ]

    for frame <- good, do: assert(errors(frame, "coding_changed") == [], inspect(frame))

    bad =
      for(field <- ~w(decision_id outcome by status task_id), do: Map.delete(ended, field)) ++
        [
          Map.drop(ended, ~w(outcome decision_id)),
          Map.drop(ended, ~w(outcome by)),
          %{ended | "outcome" => "unanswered"},
          %{ended | "outcome" => "expired"},
          %{ended | "by" => "phone"},
          %{ended | "status" => "running"},
          Map.merge(ended, %{"status" => "progress", "seq" => 3})
        ]

    for frame <- bad, do: refute(errors(frame, "coding_changed") == [], inspect(frame))
  end

  test "a terminal's cards are marked, and one with an answer not confirmed is told whole" do
    [open, both, waits, over] =
      for id <- ~w(open both waits over),
          do:
            Enum.find(frames("coding_terminal.jsonl"), &(&1["request_id"] == id and &1["result"]))

    turn = open["result"]["active_turn_id"]
    [first, second] = both["result"]["pending"]
    assert open["result"]["pending"] == [first]

    for card <- [first, second],
        do: assert({turn, "terminal"} == {card["turn_id"], card["asked_in"]})

    refute errors(%{first | "asked_in" => "phone"}, "coding_decision_card") == []
    # The step of the session that one gates is unknown while it waits. The key says so.
    cards = for %{"result" => %{"pending" => cards}} <- frames("coding_terminal.jsonl"), do: cards
    steps = for card <- List.flatten(cards), do: Map.fetch(card, "item_id")
    assert {length(steps), Enum.uniq(steps)} == {6, [{:ok, nil}]}
    assert errors(first, "coding_decision_card") == []
    refute errors(Map.delete(first, "item_id"), "coding_decision_card") == []
    header = Map.take(first, ~w(decision_id turn_id task_id kind asked_in))
    header = Map.put(header, "must_open", true)
    assert errors(header, "coding_decision_header") == []
    refute errors(%{header | "asked_in" => "phone"}, "coding_decision_header") == []

    assert %{"pending" => [], "turn_id" => nil, "unconfirmed" => [entry]} = waits["result"]
    assert entry["decision_id"] == second["decision_id"] and entry["turn_id"] == turn
    refute Map.has_key?(over["result"], "unconfirmed")

    for name <- ~w(coding_open_result coding_live_result) do
      reply = if name == "coding_open_result", do: open["result"], else: waits["result"]
      told = &Map.put(reply, "unconfirmed", &1)
      assert errors(told.([entry]), name) == []
      refute errors(told.([]), name) == []
      refute errors(told.([Map.put(entry, "actor", "phone")]), name) == []
      for {field, _} <- entry, do: refute(errors(told.([Map.delete(entry, field)]), name) == [])

      # Every answer that a terminal's card can offer, and none that only a turn of ours has.
      for kind <- ~w(allow_once allow_session save_rule submit deny),
          do: assert(errors(told.([%{entry | "answer" => kind}]), name) == [], kind)

      refute errors(told.([%{entry | "answer" => "cancel"}]), name) == []
    end
  end

  # What an app may build on for a terminal's question, plan and rule: none has a blank
  # text, none offers to stop the turn, and only a rule that is saved is looked at first.
  test "a terminal's question, plan and rule are told and answered as a card is anywhere" do
    all = frames("coding_terminal.jsonl")
    reply = fn id -> Enum.find(all, &(&1["request_id"] == id and &1["result"]))["result"] end

    sent = fn id ->
      Enum.find(all, &(&1["request_id"] == id and &1["type"] == "coding_answer"))
    end

    cards = for id <- ~w(question plan rule), card <- reply.(id)["pending"], do: card
    assert Enum.map(cards, & &1["kind"]) == ~w(question plan command)
    kinds = for card <- cards, do: Enum.map(card["choices"], & &1["kind"])
    assert kinds == [~w(submit deny), ~w(allow_once deny), ~w(allow_once save_rule deny)]

    for card <- cards,
        do: assert(String.trim(card["detail"]) != "" and card["blocked_reason"] == nil)

    looked = for card <- cards, %{"requires_confirmation" => true} = c <- card["choices"], do: c
    assert [%{"kind" => "save_rule", "id" => save}] = looked

    [question, _plan, rule] = cards
    asked = for field <- question["fields"], do: {field["field_id"], field["multiple"]}
    assert [{one, false}, {several, true}] = asked

    assert [%{"field_id" => ^one, "value" => <<_::binary>>}, %{"field_id" => ^several} = second] =
             sent.("chosen")["answers"]

    assert is_list(second["value"])

    # The look at a rule and its answer name the row at different times, and both are taken.
    look = Enum.find(all, &(&1["type"] == "coding_rule_preview"))
    saved = sent.("saved")
    assert {look["choice_id"], saved["choice_id"]} == {save, save}
    assert look["decision_id"] == rule["decision_id"]
    refute look["expected_rev"] == saved["expected_rev"]
    assert saved["confirmation_id"] == reply.("look")["confirmation_id"]
    assert reply.("saved") == %{"accepted" => true}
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

    warning = Map.merge(%{"kind" => "warning", "item_id" => "w1", "status" => "failed"}, said)
    assert errors(warning, "coding_item") == []
    assert errors(Map.put(warning, "seq", 1), "coding_live_item") == []
    refute errors(%{warning | "failure" => "busy"}, "coding_item") == []

    refute errors(Map.merge(warning, %{"failure" => "busy", "seq" => 1}), "coding_live_item") ==
             []

    warnings =
      for id <- ~w(r3 r78 r79),
          %{"kind" => "warning"} = item <- reply(id)["result"]["items"],
          do: item

    assert length(warnings) == 3

    for %{"failure" => word} = item <- warnings,
        do: assert(item["failure_message"] == Protocol.failure_message(word), word)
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
        "message" => %{"content" => [ran]},
        "tool_use_result" => %{
          "type" => "create",
          "filePath" => "/project/totals.py",
          "content" => "import csv\n",
          "structuredPatch" => []
        }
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
      "kind" => "tool",
      "item_id" => "p1",
      "name" => String.duplicate("x", 700_001)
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

      # An API error keeps Fermix's type, with its sentence, and Claude Code's
      # words, live as in history.
      assert [%{"failure" => "rate_limited", "vendor_message" => "Rate limited"} = limited] =
               Enum.filter(items.items, &(&1["kind"] == "warning"))

      assert limited["failure_message"] == Protocol.failure_message("rate_limited")
    end

    refute errors(%{"kind" => "edit", "seq" => 1}, "coding_live_item") == []
    refute errors(%{"kind" => "reply", "text" => "no place"}, "coding_live_item") == []
  end

  # The examples show an edit as the engine tells it: what a step carries of
  # its change is bounded, and only history says how to open the rest.
  test "the examples show what an edit changed, live and in history" do
    changes = fn id ->
      for %{"change" => change} <- reply(id)["result"]["items"], do: change
    end

    assert [%{"file_count" => 4, "files" => files} = change] = changes.("r85")
    assert Enum.map(files, & &1["change"]) == ~w(modified renamed deleted modified)
    assert for(f <- files, do: is_map_key(f, "file_id")) == for(f <- files, do: f["more"] == true)
    assert %{"name" => ".env", "withheld" => true} = secret = List.last(files)
    refute is_map_key(secret, "lines") or is_map_key(secret, "more")

    live = changes.("r86")

    assert [%{"lines" => apart}, %{"lines" => [_, cut], "more" => true}] =
             Enum.flat_map(live, & &1["files"])

    assert Enum.map(apart, & &1["k"]) == ~w(same added gap same added)
    assert %{"cut" => true} = cut
    refute inspect(live) =~ "file_id"

    [first | _] = files
    more = Map.update!(first, "lines", &(&1 ++ [%{"k" => "gap"}]))

    for bad <- [
          Map.put(change, "files", []),
          Map.put(change, "files", List.duplicate(secret, 9)),
          Map.put(change, "files", [more]),
          Map.put(change, "files", [Map.put(first, "path", "/project/lib/orders.ex")]),
          Map.put(change, "files", [%{first | "lines" => [%{"k" => "added", "text" => "x"}]}])
        ],
        do: refute(errors(bad, "coding_step_change") == [], inspect(bad))
  end

  # A step that asked and a message that answers say what was answered in one form, and
  # every item that nobody typed here says whose it is.
  test "the examples show what the owner answered, and a helper's report as the helper's" do
    items = &reply(&1)["result"]["items"]

    assert [%{"kind" => "tool_result", "question_count" => 2, "questions" => [told, open]}] =
             Enum.filter(items.("r93"), & &1["questions"])

    assert %{"answers" => ["Pine"], "note" => _} = told
    refute is_map_key(open, "answers")

    assert [%{"kind" => "user", "text" => words, "questions" => [%{"answers" => [words]}]}] =
             Enum.filter(items.("r94"), & &1["questions"])

    helper = Enum.find(items.("r93"), &(&1["kind"] == "subagent"))
    report = Enum.find(items.("r93"), &(&1["from"]["kind"] == "report"))
    assert report["from"]["title"] == helper["summary"]

    assert [%{"agent" => "codex", "kind" => "message"}] =
             for(%{"from" => f} <- items.("r94"), do: f)

    for bad <- [
          Map.put(told, "answers", []),
          Map.put(told, "answers", "Pine"),
          Map.put(told, "secret", true),
          Map.put(told, "text", String.duplicate("x", 2_049)),
          Map.put(told, "cut", false)
        ],
        do: refute(errors(bad, "coding_question") == [], inspect(bad))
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
        "changes" => [
          %{
            "path" => "/project/totals.py",
            "kind" => %{"type" => "update", "move_path" => "/project/sums.py"},
            "diff" => "@@ -4,2 +4,2 @@\n import csv\n-import re\n+#{String.duplicate("é", 90)}\n"
          },
          %{"path" => "/project/.env", "kind" => %{"type" => "add"}, "diff" => "A=1\n"},
          %{"path" => "/project/a.bin", "kind" => %{"type" => "delete"}, "diff" => <<0>>}
        ]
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
        shown <- Codex.items(item, audience, %{dir: "/project", copies: "/copies"}) do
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
    s = Codex.new(%{"cwd" => "/project", "permissions" => policy, "extra_folders" => []})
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
    assert {:ok, %{turns: [_]} = details} = catalog.({:details, task, nil, 10})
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
        send(self(), {:details, catalog.({:details, task, nil, 10})})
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
  # handles renamed. What an app that says less is told of a run's session has
  # its own in fixtures/coding_runs.jsonl.
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.ClaudeHost
  alias FermixCore.Coding.Executor.CodexHost
  alias FermixCore.Coding.Executor.Commands
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Host
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.Login
  alias FermixCore.Coding.Executor.Provider
  alias FermixCore.Coding.Executor.UsageCheck
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Home.Runs
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.OneShot
  alias FermixCore.Coding.Store.Requests
  alias FermixCore.CommandRunner
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig
  alias FermixCore.Harness.Workspace
  alias FermixCore.Memory.Repo
  alias FermixCore.Sandbox.PathPolicy
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.PaperHarness
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.ThirdHarness
  alias FermixTestSupport.WireSchema
  import FermixTestSupport.CodingDriver, only: [request: 3]

  @priv Path.expand("../../../priv/companion", __DIR__)
  @schema @priv |> Path.join("coding.schema.json") |> File.read!() |> Jason.decode!()
  @golden @priv
          |> Path.join("fixtures/coding_replies.jsonl")
          |> File.read!()
          |> String.split("\n", trim: true)
          |> Enum.map(&Jason.decode!/1)
  @silent @priv
          |> Path.join("fixtures/coding_runs.jsonl")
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
  @minted ~w(action_window active_turn_id blob_id change_cursor choice_id closed confirmation_id
             decision_id digest executor_id expires_at field_id file_id folder_id forgotten id item_id login_id
             next_cursor notice_id permission_ids policy_revision project_id projects_rev removed
             selected selected_permission_id spec_id task_id thread_id turn_id turn_ref
             upload_id)

  defmodule Transcriber do
    @moduledoc "A dictation backend the home finds configured, which hears one sentence."
    def name, do: :custom
    def configured?(_opts), do: :ok
    def transcribe(_path, _opts), do: {:ok, "Count the crates again."}
  end

  # Each CLI's models as it lists them, each marked by Fermix's own rule for
  # its vendor: Claude Code puts its pinned older model under More models,
  # and Codex's older Orchard Small, a line it lists a newer version of. A new
  # session starts on the row that runs the model the CLI's own settings run.
  defp agent(%{agent: "claude"}, _opts) do
    row = fn value, label, overflow ->
      %{
        "value" => value,
        "displayName" => label,
        "resolvedModel" => if(value == "meadow-4-9", do: value, else: "meadow-5-2"),
        "supportedEffortLevels" => ~w(medium high),
        "supportsFastMode" => value == "meadow",
        "overflow" => overflow
      }
    end

    rows = [
      row.("default", "Default (recommended)", nil),
      row.("meadow", "Meadow 5.2", nil),
      row.("meadow-4-9", "Meadow 4.9", true)
    ]

    {:ok,
     %{
       version: "2.1.353",
       binary: "/bin/cat",
       config: %{"mode" => "manual", "bash_sandbox" => nil},
       auto: false,
       ultracode: false,
       default_model: "meadow-5-2",
       models: rows |> ClaudeHost.models() |> Provider.mark_default("meadow-5-2"),
       commands: Commands.kept("claude", commands())
     }}
  end

  defp agent(_task, _opts) do
    large = %{model: "orchard-large", label: "Orchard Large", efforts: ~w(medium high)}

    rows = [
      Map.merge(large, %{default: true, fast: %{note: "1.5x speed, increased usage"}}),
      %{model: "orchard-2-small", label: "Orchard 2 Small", efforts: ~w(medium), default: false},
      %{model: "orchard-1-small", label: "Orchard 1 Small", efforts: ~w(medium), default: false}
    ]

    {:ok,
     %{
       version: "0.177.4",
       binary: "/bin/cat",
       config: %{},
       default_model: "orchard-large",
       models: CodexHost.overflow(rows)
     }}
  end

  # What it lists beside its models: one of its own, and a skill of a folder's.
  defp commands do
    own = %{name: "context", description: "Show what fills this session", kind: "command"}
    skill = %{name: "harvest:count", description: "Count the crates of a row.", kind: "skill"}

    for row <- [own, Map.merge(skill, %{hint: "[row]", source: "workflow"})],
        do: Map.put(row, :sign, "/")
  end

  # One worker for the file, as an engine has one.
  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  setup %{worker: worker} do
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

    runtime = CodingDriver.options(worker: worker)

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
          # The computer of the examples has these two.
          harnesses: [Harness.Codex, Harness.Claude],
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
    %{s: s, hello: hello, continued: continued, project: project, db: db, who: who, opts: opts}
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
      if key in handles and handle?(value),
        do: Enum.reverse(List.wrap(value)) ++ acc,
        else: minted(value, acc)
    end)
  end

  defp minted(list, acc) when is_list(list), do: Enum.reduce(list, acc, &minted/2)
  defp minted(_scalar, acc), do: acc

  # Two names are a handle in one reply and a plain value in another: an
  # options reply's `selected` choices and the `removed` rows of a list.
  defp handle?([first | _]), do: handle?(first)
  defp handle?(value), do: not is_map(value) and not is_boolean(value)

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
    assert %{"approved" => true} = reply = twice(s, "grant", grant)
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
    assert {:ok, _scope, view} = Service.targets(ctx.s)

    targets =
      Protocol.wire(Map.merge(view, %{type: "coding_targets", coding_v: Protocol.version()}))

    held(targets, "coding_targets", "coding_targets")
    unheard = %{"available" => false, "reason" => "transcription_unavailable"}
    assert errors(%{frame | "dictation" => unheard}, "coding_hello") == []
  end

  test "a hello that names a third harness holds to its schema and its golden", ctx do
    three = [Harness.Codex, Harness.Claude, PaperHarness]
    more = [harnesses: three, every_harness: true, default_agent: "paper"]
    who = Map.delete(ctx.who, :pairing)
    opts = Keyword.merge(ctx.opts, more)
    assert {:ok, _scope, hello} = Service.open(%{who | device: "tablet"}, opts)
    frame = Protocol.wire(Map.merge(hello, %{type: "coding_hello", primary_epoch: 3}))
    path = Path.join(@priv, "fixtures/coding_harnesses.jsonl")
    golden = path |> File.stream!() |> Enum.map(&Jason.decode!/1) |> List.last()
    for hello <- [frame, golden], do: assert(errors(hello, "coding_hello") == [])
    assert canonical(frame) == canonical(golden)

    # Which harnesses there are is the home's to say, and each has a name to show.
    agent = &put_in(frame, ["targets", Access.at(0), "agents", Access.at(2)], &1)
    [_, _, paper] = hd(frame["targets"])["agents"]
    assert errors(agent.(%{paper | "vendor" => "a_later_one"}), "coding_hello") == []
    refute errors(agent.(%{paper | "vendor" => "A later one"}), "coding_hello") == []
    refute errors(agent.(Map.delete(paper, "label")), "coding_hello") == []
    refute errors(agent.(%{paper | "label" => ""}), "coding_hello") == []

    # What it takes none of is said, here and once its computer has looked, and what it takes
    # is left out.
    assert %{"attachments" => false, "rename" => false} = paper
    words = Map.take(paper, ["attachments", "rename"])
    looked = Map.merge(words, %{"vendor" => "paper", "state" => "ready", "ready" => true})
    told = {paper, &errors(agent.(&1), "coding_hello")}

    for {entry, faults} <- [told, {looked, &errors(&1, "coding_agent_status")}],
        word <- Map.keys(words) do
      assert faults.(entry) == []
      assert faults.(Map.delete(entry, word)) == []
      for says <- [true, nil], do: refute(faults.(Map.put(entry, word, says)) == [])
    end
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

    assert Enum.map(claude["models"], &{&1["label"], &1["default"], &1["overflow"]}) ==
             [{"Meadow 5.2", true, false}, {"Meadow 4.9", false, true}]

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

  # The scope of a computer whose harnesses answer `answer` of the owner's plan, each at the
  # time the examples were read, for an app that draws that.
  defp planned(s, answer) do
    check = {UsageCheck, name: nil, now: fn -> 1_797_400_000 end}
    check = start_supervised!(Supervisor.child_spec(check, id: make_ref()))
    opts = [draws_usage: true, usage_check: check, ask_usage: fn _vendor, _opts -> answer end]
    %{s | opts: Keyword.merge(s.opts, opts)}
  end

  # A plan with a limit for every model, one for the models it names and one for a model that
  # its harness names in words alone.
  defp plan do
    limit = %{minutes: 10_080, model: nil, used: 81, opens_at: 1_797_800_000, mark: :close}

    [
      %{limit | minutes: 300, used: 22, opens_at: 1_797_412_000, mark: :ok},
      %{limit | model: %{label: "Meadow", names: ["meadow-5-2"]}},
      %{limit | model: %{label: "Fern", names: []}, used: 100, opens_at: nil, mark: :used_up}
    ]
  end

  test "what is left of a plan rides the options as their schema and golden say", ctx do
    {folder, _page, _grant} = granted(ctx.s)
    signed_in = %{account_id: "userA", ready: true, state: :ready, billing: :subscription}
    check = fn vendor, _opts -> Map.put(signed_in, :vendor, vendor) end
    s = planned(%{ctx.s | opts: Keyword.put(ctx.s.opts, :check, check)}, {:ok, plan()})
    draft = %{"agent" => "claude", "folder_id" => folder}
    before = held(call(s, "options", draft), "coding_options_result", "r28")
    assert_receive {:coding_usage, host, "claude", told}
    options = held(call(s, "options", draft), "coding_options_result", "r89")
    assert Map.delete(options, "usage") == before

    # The frame that says so has the same numbers, and no rows, which are of those choices.
    frame = %{type: "coding_usage_changed", executor_id: host, agent: "claude", coding_v: 2}
    frame = Protocol.wire(frame)
    assert [read, gone] = for(%{"type" => "coding_usage_changed"} = f <- @golden, do: f)
    assert canonical(Map.put(frame, "usage", Protocol.wire(told))) == canonical(read)
    assert canonical(frame) == canonical(gone)
    numbers = Enum.map(options["usage"]["limits"], &Map.delete(&1, "model_ids"))
    assert Protocol.wire(told) == %{options["usage"] | "limits" => numbers}
    for odd <- [nil, %{}], do: refute(errors(Map.put(read, "usage", odd), read["type"]) == [])

    assert %{"models" => [%{"id" => meadow} | _], "usage" => %{"limits" => limits}} = options
    assert Enum.map(limits, & &1["model_ids"]) == [nil, [meadow], []]
    strict(options["usage"], "coding_usage", ~w(model model_ids opens_at))

    # It has no number where it could not be read, and names rows only for a model it names.
    unreadable = %{"state" => "unreadable", "read_at" => 1_797_400_000}
    assert errors(unreadable, "coding_usage") == []
    refute errors(Map.put(unreadable, "limits", []), "coding_usage") == []
    refute errors(Map.delete(Enum.at(limits, 1), "model"), "coding_usage_limit") == []
  end

  # The goldens of an app that says nothing of fast mode are r9 and r28, of the same CLIs.
  test "fast mode rides the options of an app that draws it, as their schema and golden say",
       ctx do
    {folder, _page, _grant} = granted(ctx.s)
    draft = %{"agent" => "codex", "folder_id" => folder}
    plain = held(call(ctx.s, "options", draft), "coding_options_result", "r9")
    s = %{ctx.s | opts: Keyword.put(ctx.s.opts, :draws_fast, true)}
    options = held(call(s, "options", draft), "coding_options_result", "r95")
    assert [%{"fast" => %{"note" => line}} = large | others] = options["models"]
    refute Enum.any?(others, &is_map_key(&1, "fast"))
    assert options["policy_revision"] == plain["policy_revision"]

    # Its note is the harness's own line and can be left out; the position is on or off.
    row = &%{options | "models" => [%{large | "fast" => &1} | others]}
    assert errors(row.(%{}), "coding_options_result") == []

    for odd <- [%{"note" => ""}, %{"note" => String.duplicate("x", 201)}, %{"line" => line}, nil],
        do: refute(errors(row.(odd), "coding_options_result") == [])

    refute errors(%{options | "fast" => "on"}, "coding_options_result") == []
  end

  test "the commands and skills of a folder hold to their schema and golden", ctx do
    {folder, _page, _grant} = granted(ctx.s)
    draft = %{"agent" => "claude", "folder_id" => folder}
    listed = held(call(ctx.s, "commands", draft), "coding_commands_result", "r96")
    assert [own, skill] = listed["commands"]
    one = &%{"commands" => [&1]}
    strict(one.(skill), "coding_commands_result", ~w(hint source))

    for odd <- [
          %{own | "kind" => "prompt"},
          %{own | "name" => ""},
          %{own | "description" => String.duplicate("x", 241)},
          %{skill | "hint" => ""}
        ],
        do: refute(errors(one.(odd), "coding_commands_result") == [])

    many = %{"commands" => List.duplicate(own, 501)}
    refute errors(many, "coding_commands_result") == []
  end

  # Claude Code names a file outside the session's folder by its whole path, and Code by its
  # name alone.
  test "a look at what going back would take holds to its schema and golden", ctx do
    # It names one by where its folder is, and a runner can reach its temporary folder by a link.
    folder = PathPolicy.canonical_path(ctx.project)
    changed = [Path.join(folder, "rows/north.txt"), "/elsewhere/keys/labels.txt"]
    said = %{canRewind: true, filesChanged: changed, insertions: 12, deletions: 31}
    s = asked_of_files(ctx, said)
    id = spoken(ctx, s, ["Count the crates", "Stack them", "Label them"])
    asked = for %{"kind" => "user"} = item <- history(s, id), do: item["item_id"]
    look = %{"task_id" => id, "item_id" => Enum.at(asked, 1)}
    found = held(call(s, "rewind", look), "coding_rewind_result", "r99")
    strict(found, "coding_rewind_result", [])

    for shape <- [
          %{found | "files" => nil},
          %{found | "files" => %{"unavailable" => true}},
          %{found | "conversation" => "copy"},
          %{found | "conversation" => nil}
        ],
        do: assert(errors(shape, "coding_rewind_result") == [])

    for odd <- [
          %{found | "conversation" => "both"},
          %{found | "turns" => 0},
          %{found | "files" => %{"unavailable" => false}},
          %{found | "files" => Map.put(found["files"], "unavailable", true)},
          put_in(found, ["files", "changed"], List.duplicate("labels.txt", 201)),
          put_in(found, ["files", "changed"], [""])
        ],
        do: refute(errors(odd, "coding_rewind_result") == [], inspect(odd))
  end

  defp history(s, id), do: call(s, "history", %{"task_id" => id})["items"]

  # Claude Code as the computer finds it, a program of this test's own that answers whatever it
  # is asked with `said`.
  defp asked_of_files(ctx, said) do
    home = SafeRm.make_tmp_dir!("coding-wire-files")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    program = Path.join(home, "claude")
    File.write!(Path.join(home, "said"), Jason.encode!(said))

    File.write!(program, ~S"""
    #!/bin/sh
    while IFS= read -r line; do
      id=$(printf '%s' "$line" | sed -E 's/.*"request_id":"([^"]+)".*/\1/')
      printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":%s}}\n' "$id" "$(cat "$HOME/said")"
    done
    """)

    File.chmod!(program, 0o700)

    vendor = [
      home: home,
      user: "owner",
      path: "/bin:/usr/bin",
      find_executable: fn name -> if name == "claude", do: program end,
      claude_config_dir: home
    ]

    %{ctx.s | opts: Keyword.put(ctx.s.opts, :vendor_opts, vendor)}
  end

  # A session of a terminal's with these messages of its owner's, each answered.
  defp spoken(ctx, s, texts) do
    {folder, _page, _grant} = granted(s)
    session = CodingDriver.claude_session()
    dir = Path.join([s.opts[:vendor_opts][:home], "projects", "orchard"])
    File.mkdir_p!(dir)
    path = Path.join(dir, session <> ".jsonl")
    base = %{sessionId: session, cwd: ctx.project}

    for {text, n} <- Enum.with_index(texts, 1),
        row <- [
          %{type: "user", uuid: "prompt-#{n}", message: %{content: text}},
          %{type: "assistant", uuid: "reply-#{n}", message: %{content: "Done: #{text}"}}
        ],
        do: File.write!(path, Jason.encode!(Map.merge(base, row)) <> "\n", [:append])

    row = %{native_id: session, source_path: path, holder: "idle", title: "Label the crates"}
    row = Map.merge(row, %{native_turn: "prompt-3", updated_at: 1_797_400_100})
    assert {:ok, 1} = seen(ctx, folder, "claude", [row])
    assert [%{"task_id" => id}] = call(s, "list", %{})["rows"]
    id
  end

  test "the options of a harness with no menus hold to their schema and golden", ctx do
    {folder, _page, _grant} = granted(ctx.s)
    home = Path.join(ctx.opts[:home], "paper")
    File.mkdir_p!(home)
    opts = ctx.s.opts |> Keyword.delete(:inspect_agent) |> Keyword.put(:harnesses, [PaperHarness])
    s = ThirdHarness.computer(%{ctx.s | opts: opts}, home, "exit 1")
    draft = %{"agent" => "paper", "folder_id" => folder}
    options = held(call(s, "options", draft), "coding_options_result", "r87")
    assert %{"models" => [], "permissions" => [], "permission_fields" => []} = options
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

    exact(twice(ctx.s, "answer", answer), "coding_answer_result", "r68")
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    inbox = call(ctx.s, "inbox", %{})
    assert %{"entries" => [%{"at" => at, "notice_id" => notice} = entry]} = inbox
    assert is_integer(at)

    held(
      put_in(inbox, ["entries", Access.at(0), "at"], 1_797_400_100),
      "coding_inbox_result",
      "r16"
    )

    for {key, bad} <- [{"status", "interrupted"}, {"kind", "completed"}, {"title", ""}] do
      refute errors(%{inbox | "entries" => [%{entry | key => bad}]}, "coding_inbox_result") == []
    end

    strict(inbox, "coding_inbox_result", [])
    exact(call(ctx.s, "notice", %{"notice_id" => notice}), "coding_notice_row", "r69", ["title"])
    seen = %{"notice_id" => notice, "expected_rev" => entry["revision"]}
    held(call(ctx.s, "presented", seen), "coding_presented_result", "r22")
    cursor = inbox["notice_cursor"]

    held(
      call(ctx.s, "read", %{"through" => cursor, "task_id" => id}),
      "coding_read_result",
      "r23"
    )

    exact(call(ctx.s, "inbox", %{"after" => cursor}), "coding_inbox_result", "r64")
    exact(call(ctx.s, "inbox", %{"after" => cursor + 99}), "coding_inbox_result", "r74")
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

  # A session opened with its newest page after its turn ended, then with
  # its transcript gone. The clock and the folder's Git state, read off the
  # request, are left out of the comparison.
  test "a session opened with its newest page, or without one that cannot be read, holds to its golden",
       ctx do
    profile = SafeRm.make_tmp_dir!("coding-wire-open-profile")
    on_exit(fn -> SafeRm.rm_rf!(profile) end)
    said = %{model: "meadow-4-9", content: [%{type: "text", text: "They add up"}]}
    session = CodingDriver.claude_session()
    ended = %{type: "result", subtype: "success", is_error: false, session_id: session}
    scripted = CodingDriver.provider("claude", [:handshake, :started, {:frame, ended}])

    prepare = fn task, request, opts ->
      {:ok, %{argv: ["-c", script]} = launch} = scripted.(task, request, opts)
      {:ok, %{launch | argv: ["-c", String.replace(script, "fixture-model", "meadow-4-9")]}}
    end

    s = with_cli(ctx.s, prepare, home: profile, claude_config_dir: profile)
    {folder, _, _} = granted(s)
    # The list the owner picks a model from names it.
    assert %{"models" => _} = call(s, "options", %{"agent" => "claude", "folder_id" => folder})
    sent = request(s, "turn", %{turn(folder) | "agent" => "claude"})
    assert %{"task_id" => id} = send!(s, sent)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000

    assert %{"uuid" => prompt} =
             ctx.project |> Path.join("sent") |> File.read!() |> Jason.decode!()

    rows = [
      %{type: "user", uuid: prompt, message: %{content: "Check the harvest totals"}},
      %{type: "assistant", uuid: "a-1", message: said}
    ]

    transcript = Path.join([profile, "projects", "orchard", session <> ".jsonl"])
    File.mkdir_p!(Path.dirname(transcript))
    line = &(Jason.encode!(Map.merge(&1, %{sessionId: session, cwd: ctx.project})) <> "\n")
    File.write!(transcript, Enum.map_join(rows, line))
    asked = %{"task_id" => id, "history" => true}
    opened = held_timeless(call(s, "open", asked), "coding_open_result", "r71")
    refute errors(put_in(opened, ["history", "path"], "/orchard"), "coding_open_result") == []
    refute errors(%{opened | "history" => "none"}, "coding_open_result") == []

    assert %{"closed" => ^id} = call(s, "close", %{"task_id" => id})
    SafeRm.rm!(transcript)
    unread = held_timeless(call(s, "open", asked), "coding_open_result", "r72")
    refute errors(%{unread | "history_error" => "no_file"}, "coding_open_result") == []
  end

  # Codex's own policy names a rule for each kind of request.
  test "a session a terminal runs opens with what it runs with there, as its golden says", ctx do
    profile = SafeRm.make_tmp_dir!("coding-wire-observed")
    on_exit(fn -> SafeRm.rm_rf!(profile) end)
    rollout = Path.join(profile, "sessions/rollout-terminal-1.jsonl")
    File.mkdir_p!(Path.dirname(rollout))
    began = %{type: "task_started", turn_id: "native-turn"}

    runs_with = %{
      turn_id: "native-turn",
      sandbox_policy: %{type: "workspace-write", network_access: false},
      approval_policy: %{granular: %{rules: false}},
      approvals_reviewer: "auto_review"
    }

    lines =
      for {type, payload} <- [{"event_msg", began}, {"turn_context", runs_with}],
          do: ~s({"type":"#{type}","payload":#{Jason.encode!(payload)}}\n)

    File.write!(rollout, lines)
    s = %{ctx.s | opts: Keyword.put(ctx.s.opts, :vendor_opts, codex_home: profile)}
    {folder, _, _} = granted(s)

    found(ctx, folder, [
      %{
        native_id: "terminal-1",
        native_turn: "native-turn",
        source_path: rollout,
        holder: "external",
        model: "orchard-large",
        turn_model: "orchard-large",
        title: "Count the pears"
      }
    ])

    assert %{"rows" => [%{"task_id" => id}]} = call(s, "list", %{})
    opened = held_timeless(call(s, "open", %{"task_id" => id}), "coding_open_result", "r83")
    assert opened["effective"] == nil and opened["mode"] == nil
    live = call(s, "live", %{"task_id" => id})
    assert live["observed_policy"] == opened["observed_policy"]
    refute errors(put_in(opened, ["observed_policy", "path"], "/x"), "coding_open_result") == []

    # Its file is gone: the session opens, and says that they are not known.
    SafeRm.rm!(rollout)
    {unread, log} = ExUnit.CaptureLog.with_log(fn -> call(s, "open", %{"task_id" => id}) end)
    assert errors(unread, "coding_open_result") == []
    unknown = %{"label" => "Not known", "fields" => []}
    assert unread["observed_policy"] == unknown
    assert golden("r84")["result"]["observed_policy"] == unknown
    refute errors(%{unread | "observed_policy" => nil}, "coding_open_result") == []
    told = "[warning] Code cannot read what another app runs session #{id} with"
    assert log =~ told

    # An app that follows it asks each time something is new there.
    asked = fn ->
      assert %{"observed_policy" => ^unknown} = call(s, "live", %{"task_id" => id})
    end

    refute ExUnit.CaptureLog.capture_log(asked) =~ told
  end

  test "what a terminal runs a session with is told only while its newest turn is the terminal's",
       ctx do
    profile = SafeRm.make_tmp_dir!("coding-wire-observed-turns")
    on_exit(fn -> SafeRm.rm_rf!(profile) end)
    session = CodingDriver.claude_session()
    ended = %{type: "result", subtype: "success", is_error: false, session_id: session}
    scripted = CodingDriver.provider("claude", [:handshake, :started, {:frame, ended}])
    test = self()

    prepare = fn task, request, opts ->
      send(test, :launched)
      scripted.(task, request, opts)
    end

    s = with_cli(ctx.s, prepare, home: profile, claude_config_dir: profile)
    {folder, _, _} = granted(s)
    sent = request(s, "turn", %{turn(folder) | "agent" => "claude"})
    assert %{"task_id" => id} = send!(s, sent)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert_received :launched
    ours = call(s, "open", %{"task_id" => id})
    refute Map.has_key?(ours, "observed_policy")
    assert ours["mode"] == "manual"

    transcript = Path.join([profile, "projects", "orchard", session <> ".jsonl"])
    File.mkdir_p!(Path.dirname(transcript))
    said = %{type: "user", uuid: "prompt-2", permissionMode: "plan", message: %{content: "Again"}}
    row = Map.merge(said, %{sessionId: session, cwd: ctx.project})
    File.write!(transcript, Jason.encode!(row) <> "\n")

    theirs = %{
      native_id: session,
      native_turn: "prompt-2",
      source_path: transcript,
      holder: "idle",
      title: "Check the harvest totals"
    }

    later = Map.put(theirs, :updated_at, System.os_time(:second) + 60)
    assert {:ok, _moved} = seen(ctx, folder, "claude", [later])

    assert %{"mode" => "manual", "observed_policy" => %{"label" => "Plan"}} =
             outside = call(s, "open", %{"task_id" => id})

    assert outside["revision"] > ours["revision"]

    # An app that follows the session is told as the terminal's next turn runs,
    # without opening it again.
    next = %{row | uuid: "prompt-3", permissionMode: "acceptEdits"}
    File.write!(transcript, Jason.encode!(next) <> "\n", [:append])
    live = call(s, "live", %{"task_id" => id, "after_seq" => outside["seq"]})
    assert live["observed_policy"]["label"] == "Accept edits"
    assert [%{"id" => "mode", "label" => "Mode"}] = live["observed_policy"]["fields"]

    again = %{
      "task_id" => id,
      "intent" => "continue",
      "text" => "And the pears",
      "expected_rev" => outside["revision"]
    }

    assert %{"task_id" => ^id} = call(s, "turn", again)
    assert_receive :launched, 15_000
    refute Map.has_key?(call(s, "open", %{"task_id" => id}), "observed_policy")
    refute Map.has_key?(call(s, "live", %{"task_id" => id}), "observed_policy")
    assert_receive {:coding_activity, _, ^id, _ended}, 15_000
  end

  # Its CLI ended before it opened a session, so there is no history to offer.
  test "a session that never began opens with no page, as its golden says", ctx do
    prepare = CodingDriver.provider("claude", [{:read, "init"}, {:exit, 3}])
    s = with_cli(ctx.s, prepare, [])
    {folder, _, _} = granted(s)
    sent = request(s, "turn", %{turn(folder) | "agent" => "claude"})
    assert %{"task_id" => id} = send!(s, sent)
    assert_receive {:coding_activity, _, ^id, :failed}, 15_000
    opened = call(s, "open", %{"task_id" => id, "history" => true})
    refute "history" in opened["allowed_actions"]
    held_timeless(opened, "coding_open_result", "r73")
  end

  # A turn of Paper's that says `steps`, in the worker's own words.
  defp told_by(steps) do
    said = Enum.map_join(steps, "\n", &said/1)

    fn task, _request, _opts ->
      program = %{program: "/bin/sh", argv: ["-c", said], env: %{}, cwd: task.cwd}
      {:ok, Map.put(program, :launch, CodingDriver.stays_up())}
    end
  end

  defp said(:hears), do: "IFS= read -r heard"
  defp said(event), do: "printf '%s\\n' '#{Jason.encode!(event)}'"

  # A run of the home's own in `folder`, started as the run manager starts one: admitted, and
  # then asked of Code. Its session is what Code has of it.
  defp run!(s, id, folder, {from, text}, steps) do
    {:ok, [root]} = Workspace.physical_roots([folder])
    run = %{id: id, vendor: "paper", status: "starting", worktree_root: root, lock_roots: [root]}

    run =
      run |> Map.merge(from) |> Map.put(:vendor_config, VendorConfig.fingerprint([root], root))

    admitted = {:start, run, OneShot.claim(run, s.home, 4)}
    operation = {:one_shot, s.executor_id, admitted}
    assert {:ok, :reserved} = MachineStore.operation(operation, server: s.store)
    work = %{agent: "paper", folder: root, text: text, limit_ms: 600_000}
    opts = Keyword.put(s.opts, :prepare, told_by(steps))
    assert {:ok, %{task_id: task, turn_id: turn}} = Runs.start(run, work, opts)
    {task, turn}
  end

  # Two runs of the home's own, each a session in Code. A job's did its work in the folder Code
  # was given, and a chat's waits for its owner in one that it was not.
  test "what a run left, and one at work where Code was not given the folder, hold to their goldens",
       ctx do
    s = %{ctx.s | opts: Keyword.merge(ctx.s.opts, harnesses: [PaperHarness], draws_runs: true)}
    source = Map.take(s, [:home, :owner, :executor_id])
    source = Map.merge(source, %{vendor: "paper", account_id: "userA", generation: "paper"})

    assert {:ok, :active} =
             MachineStore.operation({:catalog, {:activate, source}}, server: s.store)

    {_folder, _, _} = granted(s)

    opened = [:hears, %{type: "bound", native_id: "sheet-1", model: "folder-2"}, :hears]
    done = opened ++ [%{type: "result", outcome: "completed", text: "Forty crates."}]
    job = {%{origin_kind: "scheduled", parent_job_id: "job-7"}, "Count the crates"}
    {counted, _turn} = run!(s, "hr_000000000001", ctx.project, job, done)
    assert_receive {:coding_activity, _, ^counted, :completed}, 15_000

    yes = %{id: "yes", kind: "allow_once", label: "Allow once"}
    no = %{id: "no", kind: "deny", label: "Deny"}
    asked = %{type: "decision", ref: "ask-1", kind: "command", title: "Run a command"}
    asked = Map.merge(asked, %{detail: "sort jars", choices: [yes, no]})
    again = [:hears, %{type: "bound", native_id: "sheet-2", model: "folder-2"}, :hears]
    pantry = Path.join(Path.dirname(ctx.project), "pantry")
    File.mkdir_p!(pantry)
    chat = {%{origin_kind: "chat", origin_session_id: "main-1"}, "Sort the jars"}
    {waits, turn} = run!(s, "hr_000000000002", pantry, chat, again ++ [asked, :hears])
    assert_receive {:coding_activity, _, ^waits, :needs_input}, 15_000

    # How far the other harnesses have been read by then is not these runs' to say.
    others = Map.take(golden("r102")["result"], ~w(coverage revision))
    held_timeless(Map.merge(call(s, "list", %{}), others), "coding_list_result", "r102")
    held_silent(%{s | opts: Keyword.delete(s.opts, :draws_runs)}, waits, others)
    asked = %{"task_id" => waits, "history" => true}
    view = held_timeless(call(s, "open", asked), "coding_open_result", "r103")
    stop = %{"task_id" => waits, "turn_id" => turn, "expected_rev" => view["revision"]}
    assert %{"status" => "stopping"} = call(s, "cancel", stop)
    assert_receive {:coding_activity, _, ^waits, :interrupted}, 15_000
    details = call(s, "details", %{"task_id" => waits})
    held_timeless(details, "coding_details_result", "r104")
  end

  test "the folders a session works in beside its own hold to their schema and golden", ctx do
    prepare = CodingDriver.provider("claude", [{:read, "init"}, {:exit, 3}])
    s = with_cli(ctx.s, prepare, [])
    s = %{s | opts: Keyword.put(s.opts, :draws_folders, true)}
    {folder, _, _} = granted(s)
    path = Path.join(Path.dirname(ctx.project), "shelves")
    File.mkdir_p!(path)
    {:ok, shelves} = Folders.folder(path, s, s.opts)
    machine = &MachineStore.operation({:catalog, &1}, server: s.store)
    {:ok, [%{revision: rev}]} = machine.({:folders, s, [shelves]})
    {:ok, :approved} = machine.({:grant, s, shelves.folder_id, rev})
    further = %{"agent" => "claude", "extra_folders" => [shelves.folder_id]}
    assert %{"task_id" => id} = send!(s, request(s, "turn", Map.merge(turn(folder), further)))
    assert_receive {:coding_activity, _, ^id, :failed}, 15_000
    details = call(s, "details", %{"task_id" => id})
    assert %{"extra_folders" => [row] = rows} = details
    assert row["folder_id"] == shelves.folder_id
    held_timeless(details, "coding_details_result", "r98")

    # The page and the options say the same, and each row is a handle and a name, no path.
    assert call(s, "open", %{"task_id" => id})["extra_folders"] == rows
    asked = %{"agent" => "claude", "folder_id" => folder, "task_id" => id}
    assert call(s, "options", asked)["extra_folders"] == rows
    strict(%{details | "turns" => []}, "coding_details_result", ~w(extra_folders folder_name))
    many = %{details | "extra_folders" => List.duplicate(row, 33)}
    refute errors(many, "coding_details_result") == []
  end

  # The harness says what is left of its plan only once the turn is over, so the session is read
  # again at each change of a row, as an app does.
  test "a turn refused at a limit names it wherever an app reads how it failed, as its goldens say",
       ctx do
    profile = SafeRm.make_tmp_dir!("coding-wire-refused")
    on_exit(fn -> SafeRm.rm_rf!(profile) end)
    tasks = start_supervised!(Task.Supervisor)
    signed_in = %{account_id: "userA", ready: true, state: :ready, billing: :subscription}
    check = fn vendor, _opts -> Map.put(signed_in, :vendor, vendor) end
    s = with_cli(ctx.s, refused("meadow-4-9"), home: profile, claude_config_dir: profile)
    s = planned(%{s | opts: Keyword.merge(s.opts, check: check, task_supervisor: tasks)}, spent())
    {folder, _, _} = granted(s)
    assert %{"models" => _} = call(s, "options", %{"agent" => "claude", "folder_id" => folder})
    assert_receive {:coding_usage, _, "claude", _held}
    sent = request(s, "turn", %{turn(folder) | "agent" => "claude"})
    assert %{"task_id" => id} = send!(s, sent)
    assert_receive {:coding_activity, _, ^id, :failed}, 15_000

    assert %{"uuid" => prompt} =
             ctx.project |> Path.join("sent") |> File.read!() |> Jason.decode!()

    asks = %{type: "user", uuid: prompt, message: %{content: "Check the harvest totals"}}
    row = Map.merge(asks, %{sessionId: CodingDriver.claude_session(), cwd: ctx.project})
    transcript = Path.join([profile, "projects", "orchard", row.sessionId <> ".jsonl"])
    File.mkdir_p!(Path.dirname(transcript))
    File.write!(transcript, Jason.encode!(row) <> "\n")

    opened = held_timeless(limited!(s, id), "coding_open_result", "r91")
    assert %{"failure" => "rate_limited", "limits_reached" => limits} = opened
    assert [%{"length" => "Week"}, %{"model" => "Meadow"}] = limits
    assert %{"history" => %{"turns" => [%{"limits_reached" => ^limits}]}} = opened
    details = call(s, "details", %{"task_id" => id})
    assert %{"turns" => [%{"limits_reached" => ^limits} = turn]} = details
    held_timeless(details, "coding_details_result", "r92")

    # Each is one that is used up, in an agent's own form, and there is no empty list of them.
    for {value, name} <- [{opened, "coding_open_result"}, {turn, "coding_details_turn"}],
        odd <- [nil, [], [%{hd(limits) | "mark" => "close"}], [Map.put(hd(limits), "ids", [])]] do
      refute errors(Map.put(value, "limits_reached", odd), name) == [], inspect(odd)
      assert errors(Map.delete(value, "limits_reached"), name) == []
    end

    rows = [Map.put(List.last(limits), "model_ids", ["meadow"])]
    refute errors(Map.put(opened, "limits_reached", rows), "coding_open_result") == []
  end

  # Claude Code on `model`, which its plan has nothing left for.
  defp refused(model) do
    words = "You have used all of this week's plan."
    said = %{content: [%{type: "text", text: words}]}
    of = &Map.merge(&1, %{session_id: CodingDriver.claude_session()})
    tagged = of.(%{type: "assistant", uuid: "a-1", error: "rate_limit", message: said})
    ended = of.(%{type: "result", subtype: "success", is_error: true, result: words})
    steps = [:handshake, :started, {:frame, tagged}, {:frame, ended}]
    scripted = CodingDriver.provider("claude", steps)

    fn task, request, opts ->
      {:ok, %{argv: ["-c", script]} = launch} = scripted.(task, request, opts)
      {:ok, %{launch | argv: ["-c", String.replace(script, "fixture-model", model)]}}
    end
  end

  # A week that is used up for every model, one of the turn's own model and one of another.
  defp spent do
    week = %{minutes: 10_080, model: nil, used: 100, opens_at: 1_797_800_000, mark: :used_up}

    {:ok,
     [
       %{week | minutes: 300, used: 22, opens_at: 1_797_412_000, mark: :ok},
       week,
       %{week | model: %{label: "Meadow", names: ["meadow-4-9"]}, opens_at: nil},
       %{week | model: %{label: "Fern", names: ["fern-2"]}}
     ]}
  end

  defp limited!(s, id) do
    case call(s, "open", %{"task_id" => id, "history" => true}) do
      %{"limits_reached" => _} = view ->
        view

      _not_yet ->
        assert_receive {:coding_index, _}, 15_000
        limited!(s, id)
    end
  end

  defp with_cli(s, prepare, vendor) do
    opts = Keyword.merge(s.opts, prepare: prepare, vendor_opts: vendor)
    %{s | opts: opts}
  end

  # The same list, and the answer to an open of `waits`, for an app that has not said `runs_v`.
  defp held_silent(s, waits, others) do
    told = &Enum.find(@silent, fn frame -> frame["type"] == &1 end)
    list = Map.merge(call(s, "list", %{}), others)
    assert canonical(timeless(list)) == canonical(timeless(told.("coding_result")["result"]))
    asked = request(s, "open", %{"task_id" => waits})
    assert {:error, reason} = Service.call(s, asked)
    error = Protocol.error("open", reason) |> Jason.encode!() |> Jason.decode!()
    assert Map.put(error, "coding_v", 2) == told.("coding_error")
  end

  @clocks ~w(started_at ended_at updated_at last_activity observed_at)

  # `reply` held to golden `id`, its times and its folder's Git state aside.
  defp held_timeless(reply, name, id) do
    assert errors(reply, name) == [], name
    expected = golden(id)["result"]
    assert canonical(timeless(reply)) == canonical(timeless(expected)), id
    reply
  end

  defp timeless(map) when is_map(map), do: Map.new(map, &timed/1)
  defp timeless(list) when is_list(list), do: Enum.map(list, &timeless/1)
  defp timeless(value), do: value

  defp timed({"git", _state}), do: {"git", nil}
  defp timed({key, at}) when key in @clocks and is_integer(at), do: {key, 0}
  defp timed({key, value}), do: {key, timeless(value)}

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

  test "a session's children hold to their schema and golden", ctx do
    {_sent, %{"task_id" => id}} = waiting(ctx)

    # A helper the agent started, as the store keeps it.
    execute(ctx.db, """
    INSERT INTO coding_threads(thread_id,task_id,vendor,native_id,role,source,observed_at,holder)
    VALUES('helper-1','#{id}','codex','helper-native','helper','cli',1797400200,'idle')
    """)

    children = held(call(ctx.s, "children", %{"task_id" => id}), "coding_children_result", "r8")
    primary = put_in(children, ["children", Access.at(0), "role"], "primary")
    refute errors(primary, "coding_children_result") == []
  end

  # The reply is its golden, and a drifted one does not hold.
  defp exact(reply, name, id, optional \\ []) do
    held(reply, name, id)
    strict(reply, name, optional)
  end

  # The schema refuses the reply with one thing wrong at a time: a field
  # the engine always sends left out, a field of another type or a field it
  # does not name, at every level. `optional` names the fields the engine
  # sends only when it has them.
  defp strict(reply, name, optional) do
    assert errors(reply, name) == [], name

    for wrong <- drifted(reply, optional),
        do: refute(errors(wrong, name) == [], "#{name} takes #{inspect(wrong)}")

    reply
  end

  defp drifted(map, optional) when is_map(map) do
    short = for {key, _} <- map, key not in optional, do: Map.delete(map, key)
    typed = for {key, _} <- map, do: Map.put(map, key, %{"x" => 1})

    deep =
      for {key, inner} <- map, wrong <- drifted(inner, optional), do: Map.put(map, key, wrong)

    [Map.put(map, "native_id", "019a2b3c") | short ++ typed ++ deep]
  end

  defp drifted(list, optional) when is_list(list) do
    for {item, at} <- Enum.with_index(list),
        wrong <- drifted(item, optional),
        do: List.replace_at(list, at, wrong)
  end

  defp drifted(_scalar, _optional), do: []

  # A request the home records answers its repeat from the receipt: the
  # first reply's fields that a receipt keeps, and no other.
  defp twice(s, op, attrs) do
    sent = request(s, op, attrs)
    reply = send!(s, sent)
    assert {:ok, receipt} = Service.call(s, sent)
    assert receipt == Map.take(reply, Requests.safe_fields()), op
    reply
  end

  # Claude Code as the computer finds it, a program of this test's own that
  # is signed in, checked for real. The computer has no Codex.
  defp checked(ctx) do
    home = SafeRm.make_tmp_dir!("coding-wire-agent")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    program = Path.join(home, "claude")

    File.write!(program, """
    #!/bin/sh
    case "$*" in
      --version) echo '2.1.353 (Claude Code)';;
      *) echo '{"loggedIn":true,"authMethod":"claude.ai","email":"pat@example.test","loginExpiresAt":"2027-02-20T09:00:00Z"}';;
    esac
    """)

    File.chmod!(program, 0o700)

    vendor = [
      worker: ctx.s.opts[:worker],
      home: home,
      user: "owner",
      path: "/bin:/usr/bin",
      find_executable: fn name -> if name == "claude", do: program end,
      codex_home: Path.join(home, "codex"),
      claude_config_dir: Path.join(home, "claude-state"),
      now: 1_797_400_000
    ]

    %{ctx.s | opts: Keyword.merge(ctx.s.opts, check: &Host.check/2, vendor_opts: vendor)}
  end

  # The clock stamps each check, so its golden and the reply are compared
  # at one time.
  test "an agent's check and a Refresh hold to their schemas and goldens", ctx do
    s = ctx |> checked() |> planned({:ok, plan()})
    known = ~w(account_label billing checked_at expires_at model opens_at recovery usage version)
    timed = &%{&1 | "checked_at" => 1_797_400_000}
    agent = timed.(call(s, "check", %{"agent" => "claude"}))
    exact(agent, "coding_check_result", "r33", known)
    limits = ~w(code_session_limit total_memory_bytes)
    refreshed = update_in(call(s, "refresh", %{}), ["agents", Access.all()], timed)
    exact(refreshed, "coding_refresh_result", "r34", known ++ limits)
    assert agent in refreshed["agents"]
    # A model's rows are named beside those rows alone.
    for limit <- agent["usage"]["limits"], do: refute(Map.has_key?(limit, "model_ids"))

    # A computer whose memory cannot be read says so in place of its limits.
    unread = %{"code_capacity_error" => "code_capacity_unavailable"}
    assert errors(Map.merge(Map.drop(refreshed, limits), unread), "coding_refresh_result") == []
  end

  @tag :capture_log
  test "a check that could not read what is left of the plan holds to its schema and golden",
       ctx do
    s = ctx |> checked() |> planned({:error, {"get_usage", :unknown_form}})
    agent = %{call(s, "check", %{"agent" => "claude"}) | "checked_at" => 1_797_400_000}
    known = ~w(account_label billing checked_at expires_at recovery usage version)
    exact(agent, "coding_check_result", "r90", known)
  end

  # A CLI that does not run until it is updated says so as it ends.
  test "a check of a CLI that refuses to run holds to its schema and golden, with its words",
       ctx do
    s = checked(ctx)
    program = Path.join(s.opts[:vendor_opts][:home], "claude")
    said = "This version is too old to run. Update it to continue."
    File.write!(program, "#!/bin/sh\necho '#{said}' >&2\nexit 1\n")

    agent = %{call(s, "check", %{"agent" => "claude"}) | "checked_at" => 1_797_400_000}
    exact(agent, "coding_check_result", "r88", ~w(checked_at recovery vendor_message))
    assert agent["vendor_message"] == said

    # Where the answer says every harness of the computer, the words are on that one alone.
    for {op, more} <- [{"refresh", %{}}, {"continue", %{"expected_rev" => 0}}] do
      answer = call(s, op, more)
      assert errors(answer, "coding_#{op}_result") == []
      words = Enum.map(answer["agents"], &{&1["vendor"], &1["vendor_message"]})
      assert words == [{"claude", said}, {"codex", nil}]
    end

    # The bound is that of a turn's, and a check with no words leaves the field out.
    says = &errors(Map.put(agent, "vendor_message", &1), "coding_agent_status")
    assert says.(String.duplicate("é", 250)) == []
    for none <- [String.duplicate("é", 251), "", nil], do: refute(says.(none) == [])
  end

  test "a default computer, a kept permission and a folder's withdrawal hold to their schemas and goldens",
       ctx do
    {folder, _, _} = granted(ctx.s)
    set = twice(ctx.s, "default", %{"clear" => false, "expected_rev" => 0})
    exact(set, "coding_default_result", "r35")
    clear = %{"clear" => true, "expected_rev" => set["revision"]}
    assert %{"executor_id" => nil} = twice(ctx.s, "default", clear)

    options = call(ctx.s, "options", %{"agent" => "codex", "folder_id" => folder})

    chosen = %{
      "agent" => "codex",
      "folder_id" => folder,
      "policy_revision" => options["policy_revision"],
      "permission_id" => hd(options["permissions"])["id"],
      "expected_rev" => options["preference_revision"]
    }

    exact(twice(ctx.s, "permission", chosen), "coding_permission_result", "r37")
    withdrawn = twice(ctx.s, "ungrant", %{"folder_id" => folder, "expected_rev" => 2})
    exact(withdrawn, "coding_ungrant_result", "r36")
  end

  test "each change to a project holds to its schema and golden", ctx do
    {folder, _, %{"project_id" => first}} = granted(ctx.s)
    theirs = %{"project_id" => first, "expected_rev" => 1, "label" => "Orchard"}
    assert %{"revision" => 2} = call(ctx.s, "project_rename", theirs)
    named = %{"label" => "Harvest", "folder_id" => folder, "expected_rev" => 0}
    made = twice(ctx.s, "project_create", named)
    exact(made, "coding_project_create_result", "r42")

    changes = [
      {"rename", %{"label" => "Late harvest"}, "r43"},
      {"attach", %{"folder_id" => folder, "default" => true}, "r44"},
      {"detach", %{"folder_id" => folder}, "r45"},
      {"remove", %{}, "r46"}
    ]

    for {{op, fields, id}, rev} <- Enum.with_index(changes, 1) do
      at = %{"project_id" => made["project_id"], "expected_rev" => rev}
      changed = twice(ctx.s, "project_" <> op, Map.merge(at, fields))
      exact(changed, "coding_project_#{op}_result", id)
      assert changed["revision"] == rev + 1
    end
  end

  # Terminal sessions of the folder, as the computer's own list finds them.
  defp found(ctx, folder, rows) do
    count = length(rows)
    listed = Enum.map(rows, &Map.put_new(&1, :updated_at, 1_797_400_100))
    assert {:ok, ^count} = seen(ctx, folder, "codex", listed)
  end

  defp seen(ctx, folder, vendor, rows) do
    assert {:ok, %{folder_id: ^folder} = place} = Folders.folder(ctx.project, ctx.s, ctx.s.opts)
    catalog = &MachineStore.operation({:catalog, &1}, server: ctx.s.store)
    assert {:ok, sources} = catalog.(:sources)
    source = Enum.find(sources, &(&1.vendor == vendor))
    place = Map.take(place, [:cwd, :root, :folder_id, :project_id])
    rows = Enum.map(rows, &(place |> Map.put(:source, "cli") |> Map.merge(&1)))
    catalog.({:delta, source, rows})
  end

  # The list's first page, one session pinned and the other forgotten after
  # it, and what changed since that page. The computer's clock stamps the
  # row, so its golden and the reply are compared at one time.
  test "a session's update, its removal and the changes since a list hold to their schemas and goldens",
       ctx do
    {folder, _, _} = granted(ctx.s)

    found(ctx, folder, [
      %{native_id: "terminal-1", title: "Count the crates"},
      %{native_id: "terminal-2", title: "Mend the ladder"}
    ])

    %{"rows" => rows, "change_cursor" => cursor} = call(ctx.s, "list", %{})
    [kept, gone] = Enum.sort_by(rows, & &1["title"])
    pin = %{"task_id" => kept["task_id"], "pinned" => true, "expected_rev" => kept["revision"]}
    exact(twice(ctx.s, "update", pin), "coding_update_result", "r47")
    forget = %{"task_id" => gone["task_id"], "expected_rev" => gone["revision"]}
    exact(twice(ctx.s, "forget", forget), "coding_forget_result", "r32")

    changes = call(ctx.s, "changes", %{"cursor" => cursor})
    assert [%{"observed_at" => at}] = changes["rows"]
    assert is_integer(at)
    timed = put_in(changes, ["rows", Access.at(0), "observed_at"], 1_797_400_100)
    held(timed, "coding_changes_result", "r29")
    strict(%{changes | "rows" => []}, "coding_changes_result", ~w(observed_at observation))
    leaked = put_in(changes, ["rows", Access.at(0), "native_id"], "terminal-1")
    refute errors(leaked, "coding_changes_result") == []
  end

  # A `coding_changes` reply is a `coding_rows` frame without its type, its
  # version and the cursor it starts from.
  test "a changes reply has the fields of a rows frame" do
    fields = &Enum.sort(Map.keys(@schema["$defs"][&1]["properties"]))
    frame = fields.("coding_rows") -- ~w(type coding_v from_cursor)
    assert fields.("coding_changes_result") == frame
  end

  test "a preview's release and a session's close hold to their schemas and goldens", ctx do
    {_sent, %{"task_id" => id}} = waiting(ctx)
    lib = Enum.find(call(ctx.s, "files", %{"task_id" => id})["files"], &(&1["name"] == "lib"))
    listed = call(ctx.s, "files", %{"task_id" => id, "directory_id" => lib["file_id"]})
    file = Enum.find(listed["files"], &(&1["name"] == "harvest.ex"))
    asked = %{"task_id" => id, "file_id" => file["file_id"], "view" => "diff"}
    %{"blob_id" => blob} = call(ctx.s, "preview", asked)
    released = call(ctx.s, "release", %{"task_id" => id, "blob_id" => blob})
    assert exact(released, "coding_release_result", "r52") == %{"closed" => blob}
    closed = call(ctx.s, "close", %{"task_id" => id})
    assert %{"closed" => ^id} = exact(closed, "coding_close_result", "r30")
  end

  # A turn whose CLI takes a message while it runs, then waits.
  defp steerable(task, _request, _opts), do: taking("steer", task)

  # One whose step left something running, which its CLI stops, then waits.
  defp stoppable(task, _request, _opts), do: taking("stop_step", task)

  defp taking(control, task) do
    script = ~S"""
    set -eu
    IFS= read -r open
    echo '{"type":"bound","native_id":"session-B"}'
    IFS= read -r prompt
    echo '{"type":"started","native_turn":"turn-B"}'
    echo '{"type":"stoppable","item_ids":["a1"]}'
    echo '{"type":"item","kind":"reply","item_id":"a1","phase":"final","text":"Counting"}'
    IFS= read -r asked
    ref=${asked#*'"ref":"'}
    echo '{"type":"accepted","control":"CONTROL","ref":"'"${ref%%'"'*}"'"}'
    IFS= read -r stop
    echo '{"type":"result","outcome":"interrupted"}'
    """

    script = String.replace(script, "CONTROL", control)
    launch = %{program: "/bin/sh", argv: ["-c", script], cwd: task.cwd, env: %{}}
    {:ok, Map.merge(launch, %{interrupt: true, steer: true, launch: CodingDriver.stays_up()})}
  end

  test "a message to a running turn holds to its schema and golden", ctx do
    s = %{ctx.s | opts: Keyword.put(ctx.s.opts, :prepare, &steerable/3)}
    {:ok, _} = Registry.register(s.opts[:registry], {:index, s.home, s.owner}, s.client)
    {folder, _, _} = granted(s)

    assert %{"task_id" => id, "turn_id" => turn} =
             sent = send!(s, request(s, "turn", turn(folder)))

    assert_receive {:coding_activity, _, ^id, :running}, 15_000
    assert_receive {:coding_progress, _, ^id, _}, 15_000
    more = %{"task_id" => id, "turn_id" => turn, "text" => "Count the pears too"}
    steer = Map.put(more, "expected_rev", sent["revision"])
    exact(twice(s, "steer", steer), "coding_steer_result", "r31")
  end

  test "the stop of what one step left running holds to its schema and golden", ctx do
    s = %{ctx.s | opts: Keyword.put(ctx.s.opts, :prepare, &stoppable/3)}
    {:ok, _} = Registry.register(s.opts[:registry], {:index, s.home, s.owner}, s.client)
    {folder, _, _} = granted(s)

    assert %{"task_id" => id, "turn_id" => turn} =
             sent = send!(s, request(s, "turn", turn(folder)))

    assert_receive {:coding_activity, _, ^id, :running}, 15_000
    assert_receive {:coding_progress, _, ^id, _}, 15_000
    stop = %{"task_id" => id, "turn_id" => turn, "item_id" => "a1"}
    stop = Map.put(stop, "expected_rev", sent["revision"])
    exact(twice(s, "stop_step", stop), "coding_stop_step_result", "r97")
  end

  # The device sign-in Codex runs, spoken by a program of this test's own:
  # it gives the code to show, then runs `rest`.
  @by_code ~s({"type":"chatgptDeviceCode","loginId":"native_login",) <>
             ~s("verificationUrl":"https://auth.openai.com/codex/device","userCode":"PEAR-2468"})

  defp signing_in(ctx, challenge \\ @by_code, rest) do
    home = SafeRm.make_tmp_dir!("coding-wire-login")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    program = Path.join(home, "codex")

    File.write!(program, """
    #!/bin/sh
    set -eu
    IFS= read -r init
    echo '{"id":1,"result":{}}'
    IFS= read -r initialized
    IFS= read -r start
    echo '{"id":2,"result":#{challenge}}'
    #{rest}
    """)

    File.chmod!(program, 0o700)
    tasks = start_supervised!(Task.Supervisor)

    vendor = [
      worker: ctx.s.opts[:worker],
      home: home,
      user: "owner",
      path: "/bin:/usr/bin",
      codex_home: home,
      find_executable: fn _ -> program end,
      req_options: [plug: &Plug.Conn.send_resp(&1, 200, "")],
      server: start_supervised!({Login, name: nil, task_supervisor: tasks})
    ]

    opts = Keyword.merge(ctx.s.opts, vendor_opts: vendor)
    {%{ctx.s | opts: opts}, home}
  end

  defp seen(test, {:in, message}, _state), do: tap(test, &send(&1, {:seen, message}))
  defp seen(test, _event, _state), do: test

  # A sign-in answers its code until the owner has finished it, then the
  # agent as this computer checked it.
  test "a device sign-in's begin and both its statuses hold to their schemas and goldens", ctx do
    {s, home} =
      signing_in(ctx, """
      IFS= read -r passed < "$HOME/gate"
      echo '{"method":"account/login/completed","params":{"loginId":"native_login","success":true}}'
      IFS= read -r account
      echo '{"id":4,"result":{"account":{"type":"chatgpt","email":"pat@example.test","workspaceName":"Orchard"},"userId":"user-1"}}'
      IFS= read -r unused
      """)

    gate = Path.join(home, "gate")
    {_out, 0} = System.cmd("mkfifo", [gate])
    began = twice(s, "login_begin", %{"agent" => "codex", "expected_rev" => 0})
    %{"login_id" => login} = exact(began, "coding_login_begin_result", "r38")
    read = %{"login_id" => login, "action_window" => s.window}
    code = call(s, "login_status", read)
    # The time the code has left, however long it already waited.
    assert code["expires_in_s"] in 590..600
    exact(%{code | "expires_in_s" => 600}, "coding_login_status_result", "r39")
    elsewhere = %{code | "url" => "https://example.test/device"}
    refute errors(elsewhere, "coding_login_status_result") == []

    [{owner, _}] = Registry.lookup(s.opts[:active], {:login, login})
    :ok = :sys.install(owner, {&seen/3, self()})
    opened = CodingDriver.open_gate(gate)
    assert_receive {:seen, {:coding_login, _, {:ok, _}}}, 15_000
    :ok = File.close(opened)
    ready = call(s, "login_status", read)
    exact(ready, "coding_login_status_result", "r40", ~w(account_label billing recovery))
  end

  test "a device sign-in's cancel holds to its schema and golden", ctx do
    {s, _home} =
      signing_in(ctx, """
      IFS= read -r cancel
      echo '{"id":3,"result":{"status":"canceled"}}'
      IFS= read -r unused
      """)

    %{"login_id" => login} = call(s, "login_begin", %{"agent" => "codex", "expected_rev" => 0})
    stop = %{"login_id" => login, "expected_rev" => 1}
    exact(twice(s, "login_cancel", stop), "coding_login_cancel_result", "r41")
  end

  @sign_in_state "invented_state_0123456789"
  @sign_in_page "https://auth.openai.com/oauth/authorize?response_type=code" <>
                  "&client_id=app_orchard" <>
                  "&redirect_uri=http%3A%2F%2F127.0.0.1%3A1455%2Fauth%2Fcallback" <>
                  "&state=" <> @sign_in_state
  @by_page ~s({"type":"chatgpt","loginId":"native_login","authUrl":"#{@sign_in_page}"})

  # A desktop's app with Code on, by the identity its connection has.
  defp desktop(ctx, device) do
    who = %{device: device, client: :desktop, role: :primary, owner: "main", caller: :independent}
    assert {:ok, desktop, hello} = Service.open(who, ctx.s.opts)
    _ = send!(desktop, request(desktop, "continue", %{"expected_rev" => 0}))
    {desktop, Protocol.wire(Map.merge(hello, %{type: "coding_hello", primary_epoch: 3}))}
  end

  # The app and Codex are on one computer, so Codex hears the browser itself.
  # The answer an app catches for a Codex elsewhere has the same reply.
  test "a browser sign-in's begin, status and callback hold to their schemas and goldens", ctx do
    {desktop, frame} = desktop(ctx, Service.local_desktop())
    assert [%{"this_computer" => true}] = frame["targets"]
    assert errors(frame, "coding_hello") == []
    said = put_in(frame, ["targets", Access.at(0), "this_computer"], false)
    refute errors(said, "coding_hello") == []
    {s, _home} = signing_in(%{ctx | s: desktop}, @by_page, "IFS= read -r unused")
    begin = %{"agent" => "codex", "expected_rev" => 0, "method" => "browser"}
    began = twice(s, "login_begin", begin)
    %{"login_id" => login} = exact(began, "coding_login_begin_result", "r75", ["callback"])
    page = call(s, "login_status", %{"login_id" => login, "action_window" => s.window})
    assert page["expires_in_s"] in 1..600
    exact(%{page | "expires_in_s" => 600}, "coding_login_status_result", "r76")
    elsewhere = String.replace(@sign_in_page, "openai.com", "openai.com.invalid")
    refute errors(%{page | "url" => elsewhere}, "coding_login_status_result") == []

    query = "code=invented_code_01&scope=openid&state=" <> @sign_in_state
    answer = %{"login_id" => login, "expected_rev" => 1, "query" => query}
    exact(twice(s, "login_callback", answer), "coding_login_callback_result", "r77")
  end

  # With Always On, Codex runs on the server and the browser does not.
  test "a linked computer's app catches the answer for the home's own Codex", ctx do
    {desktop, frame} = desktop(ctx, "laptop")
    assert [target] = frame["targets"]
    refute Map.has_key?(target, "this_computer")
    {s, _home} = signing_in(%{ctx | s: desktop}, @by_page, "IFS= read -r unused")
    begin = %{"agent" => "codex", "expected_rev" => 0, "method" => "browser"}
    assert %{"callback" => "app"} = call(s, "login_begin", begin)
  end

  defp sha256(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  defp clip do
    pcm = :binary.copy(<<1, 0>>, 4000)

    <<"RIFF", 8036::little-32, "WAVEfmt ", 16::little-32, 1::little-16, 1::little-16,
      16_000::little-32, 32_000::little-32, 2::little-16, 16::little-16, "data", 8000::little-32,
      pcm::binary>>
  end

  test "a dictation from its first byte to its text, and its cancel, hold to their schemas and goldens",
       ctx do
    recording = clip()

    begin = %{
      "draft_id" => "draft_01",
      "draft_revision" => 4,
      "expected_rev" => 0,
      "mime" => "audio/wav",
      "size" => byte_size(recording),
      "sha256" => sha256(recording)
    }

    began = twice(ctx.s, "dictation_begin", begin)
    exact(began, "coding_dictation_begin_result", "r48")
    at = %{"upload_id" => began["upload_id"], "action_window" => ctx.s.window}
    part = Map.merge(at, %{"offset" => 0, "data" => Base.encode64(recording)})
    exact(call(ctx.s, "dictation_chunk", part), "coding_dictation_chunk_result", "r49")
    said = call(ctx.s, "dictation_finish", Map.put(at, "expected_rev", 1))
    exact(said, "coding_dictation_finish_result", "r50")

    hears = &errors(%{said | "text" => fill(&1)}, "coding_dictation_finish_result")
    assert hears.(24_576) == []
    refute hears.(24_577) == []

    %{"upload_id" => upload} = call(ctx.s, "dictation_begin", %{begin | "draft_id" => "draft_02"})
    stop = %{"upload_id" => upload, "expected_rev" => 1}
    exact(twice(ctx.s, "dictation_cancel", stop), "coding_dictation_cancel_result", "r51")
  end

  # A folder's own size is the filesystem's, so each is compared at zero.
  test "a folder's files, a specification read there and its approval hold to their schemas and goldens",
       ctx do
    {folder, _, %{"project_id" => project}} = granted(ctx.s)
    File.write!(Path.join(ctx.project, "plan.md"), "Pick the pears before the first frost.\n")
    listed = call(ctx.s, "spec_files", %{"folder_id" => folder})
    folders = ["files", Access.filter(& &1["directory"]), "size"]
    exact(put_in(listed, folders, 0), "coding_spec_files_result", "r53", ["changed"])
    plan = Enum.find(listed["files"], &(&1["name"] == "plan.md"))
    file = %{"folder_id" => folder, "file_id" => plan["file_id"]}
    read = call(ctx.s, "spec_read", Map.put(file, "offset", 0))
    exact(read, "coding_spec_read_result", "r54")
    assert Base.decode64!(read["data"]) == "Pick the pears before the first frost.\n"

    approve =
      Map.merge(file, %{
        "expected_rev" => 2,
        "project_id" => project,
        "project_revision" => 1,
        "sha256" => read["sha256"]
      })

    exact(twice(ctx.s, "approve_spec", approve), "coding_approve_spec_result", "r55")
  end

  # Another device of the owner's reads the projects again when `projects_rev`
  # moves, so the switch has to move it.
  test "a project's switch holds to its schema and golden, and moves the projects' revision",
       %{s: s} do
    {_, _, %{"project_id" => project}} = granted(s)
    shown = call(s, "projects", %{})
    assert %{"projects" => [%{"project_id" => ^project, "recaps" => true}]} = shown

    off = %{"project_id" => project, "expected_rev" => 1, "on" => false}
    exact(twice(s, "project_recaps", off), "coding_project_recaps_result", "r58")

    assert %{"projects" => [%{"recaps" => false}]} = now = call(s, "projects", %{})
    refute now["projects_rev"] == shown["projects_rev"]
  end

  # A turn running in a terminal, in a profile of this test's own: Fermix
  # tells the owner when it ends once an app has asked for that.
  test "asking to be told when a terminal's turn ends holds to its schema and golden", ctx do
    profile = SafeRm.make_tmp_dir!("coding-wire-terminal")
    on_exit(fn -> SafeRm.rm_rf!(profile) end)
    transcript = Path.join(profile, "sessions/rollout-pears.jsonl")
    File.mkdir_p!(Path.dirname(transcript))

    lines = [
      %{type: "session_meta", payload: %{id: "terminal-1", cwd: ctx.project}},
      %{type: "event_msg", payload: %{type: "task_started", turn_id: "native-turn"}}
    ]

    File.write!(transcript, Enum.map(lines, &(Jason.encode!(&1) <> "\n")))
    s = %{ctx.s | opts: Keyword.put(ctx.s.opts, :vendor_opts, codex_home: profile)}
    {folder, _, _} = granted(s)

    found(ctx, folder, [
      %{
        native_id: "terminal-1",
        native_turn: "native-turn",
        source_path: transcript,
        holder: "external",
        title: "Count the pears"
      }
    ])

    assert %{"rows" => [%{"task_id" => id, "revision" => rev}]} = call(s, "list", %{})
    tell = %{"task_id" => id, "expected_rev" => rev, "notify_when_finished" => true}
    armed = exact(twice(s, "notify", tell), "coding_notify_result", "r65")
    hush = %{tell | "expected_rev" => armed["revision"], "notify_when_finished" => false}
    assert %{"armed" => false} = twice(s, "notify", hush)
  end

  # The turn's agent made a settings file its next launch would read: the
  # folder waits for the owner's answer to it.
  test "a folder's changed settings and the owner's answer hold to their schemas and goldens",
       ctx do
    {_sent, %{"task_id" => id, "turn_id" => turn}} = waiting(ctx)
    File.write!(Path.join(ctx.project, ".mcp.json"), ~s({"mcpServers":{}}))
    %{"revision" => rev, "folder_id" => folder} = row(ctx.s, id)
    stop = %{"task_id" => id, "turn_id" => turn, "expected_rev" => rev}
    assert %{"status" => "stopping"} = call(ctx.s, "cancel", stop)
    assert_receive {:coding_activity, _, ^id, :interrupted}, 15_000

    changed = call(ctx.s, "configuration", %{"folder_id" => folder})
    exact(changed, "coding_configuration_result", "r66")
    accept = %{"folder_id" => folder, "expected_rev" => 2, "digest" => changed["digest"]}
    exact(twice(ctx.s, "acknowledge", accept), "coding_acknowledge_result", "r67")

    assert %{"pending" => false, "changes" => []} =
             call(ctx.s, "configuration", %{"folder_id" => folder})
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
