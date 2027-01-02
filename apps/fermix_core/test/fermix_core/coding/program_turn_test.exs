defmodule FermixCore.Coding.ProgramTurnTest do
  @moduledoc """
  Turns of a harness whose sessions are in no file Fermix reads, and that cannot say that one
  of them is closed elsewhere, through the real store, the real live owner, the real worker
  and the real driver (`FermixTestSupport.ProgramTurns`). The one Fermix ships runs here
  beside one that nothing else in the tree names (`FermixTestSupport.ChalkHarness`), so what
  holds for the first is no answer to its name. That one has models to choose and no permissions,
  though its program offers a mode too.
  """
  use ExUnit.Case,
    async: true,
    parameterize: [
      %{agent: "antigravity", stop_ms: 10_000, no: "Deny and stop", kind: "cancel"},
      %{agent: "chalk", stop_ms: 7_000, no: "Deny", kind: "deny"}
    ]

  import ExUnit.CaptureLog
  import FermixTestSupport.CodingDriver, only: [request: 3]
  import FermixTestSupport.ProgramTurns
  import FermixTestSupport.ThirdHarness, only: [chosen: 2, options!: 2]

  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Home.Service
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.FakeAgy
  alias FermixTestSupport.WireSchema

  @schema Application.app_dir(:fermix_core, "priv/companion/coding.schema.json")
          |> File.read!()
          |> Jason.decode!()
  @turn_ms turn_ms()
  @session session()
  @copy "11111111-aaaa-4aaa-8aaa-000000000002"
  @refused "The owner did not allow the command, so it was not run."

  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}
  setup ctx, do: computer!(ctx.agent, ctx.worker)

  test "a turn is in its own view while it runs, and in the session's history once it ended",
       ctx do
    first = [
      FakeAgy.thought(@session, "step-1", "Which can?"),
      ran("call-1", "completed"),
      FakeAgy.asks(@session, "ask-1", FakeAgy.command("call-2", "drain")),
      {:hear, ~s("optionId":"allow")},
      ran("call-2", "completed"),
      FakeAgy.reply(@session, "step-4", "All wet."),
      FakeAgy.ends("end_turn")
    ]

    plays(ctx, opens("session/new", @session) ++ first)
    id = start!(ctx, "Water it")
    assert_receive {:coding_activity, _, ^id, :needs_input}, @turn_ms

    # The program tells another reader that a step which still runs failed.
    before = [FakeAgy.asked(@session, "Water it"), FakeAgy.thought(@session, "step-1", "Which?")]
    plays(ctx, says(before ++ [ran("call-1", "completed"), ran("call-2", "failed")]))
    assert {:ok, %{"items" => [], "next_cursor" => nil}} = history(ctx, id)
    assert %{"pending" => [card], "items" => live} = view = view!(ctx, id)
    assert "call-1" in ids(live)
    answer!(ctx, view, card, "Allow")
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms

    done = [ran("call-1", "completed"), ran("call-2", "completed")]
    plays(ctx, says(before ++ done ++ [FakeAgy.reply(@session, "step-4", "All wet.")]))
    assert {:ok, %{"items" => read}} = history(ctx, id)
    assert ids(read) == ["message-0", "call-1", "call-2", "step-4"]
    # Each is the item the app already has, in the turn it has it in.
    refs = for %{"item_id" => item, "turn_ref" => ref} <- live, into: %{}, do: {item, ref}
    assert [ref] = read |> Enum.map(& &1["turn_ref"]) |> Enum.uniq()
    assert refs["call-1"] == ref

    # It is one that Fermix started, so who has it open is known, whatever a look says.
    plays(ctx, lists([FakeAgy.row(@session, ctx.dir, "Water", "2027-01-15T07:00:00Z")]))
    assert {:ok, _} = scan(ctx)
    assert %{"restriction" => nil, "allowed_actions" => actions} = row!(ctx, id)
    assert "turn" in actions and "fork" in actions
  end

  # Its program is started in the session's folder to say the session again, where that
  # folder's rules and hooks are its to read, so it is started there no sooner than for a turn.
  test "a history is read by no start of its program while the startup files wait for a review",
       ctx do
    id = watered(ctx)
    read = plays(ctx, says([FakeAgy.asked(@session, "Water it")]))
    :ok = CodingStore.lose_turn!(ctx.store, ctx.s.home, ctx.dir)
    File.write!(Path.join(ctx.dir, ".mcp.json"), ~s({"mcpServers":{"shelf":{}}}))

    assert history(ctx, id) == {:error, :vendor_config_changed}
    open = request(ctx.s, "open", %{"task_id" => id, "history" => true})

    assert {:ok, %{"history" => nil, "history_error" => "vendor_config_changed"}} =
             Service.call(ctx.s, open)

    assert FakeAgy.heard(read) == []
  end

  # The program has no list of models to ask for, so its own words for a session's model
  # are what the opening of a session says.
  test "a session names its model in the words its program has for it", ctx do
    ends = [FakeAgy.reply(@session, "step-1", "All wet."), FakeAgy.ends("end_turn")]
    plays(ctx, opens("session/new", @session) ++ ends)
    id = start!(ctx, "Water it")
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms

    assert %{"model" => "marble-2", "model_label" => "Marble 2"} = row = row!(ctx, id)
    assert %{"effective_model" => "marble-2", "effective_model_label" => "Marble 2"} = row

    # A name that is another by the session's next opening is the program's from then on,
    # and the apps are told to read the list again.
    assert {:ok, 1} = catalog(ctx, {:model_labels, ctx.agent, %{"marble-2" => "Slate"}})
    assert %{"model_label" => "Slate"} = row!(ctx, id)
    flush_index()
    plays(ctx, opens("session/resume", @session) ++ ends)
    sent!(ctx, row!(ctx, id), "continue", "Again")
    assert_receive {:coding_index, _executor}, @turn_ms
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
    assert %{"model_label" => "Marble 2"} = row!(ctx, id)
  end

  defp flush_index do
    receive do
      {:coding_index, _executor} -> flush_index()
    after
      0 -> :ok
    end
  end

  test "a session started outside goes on in a copy, which is Fermix's own", ctx do
    plays(ctx, lists([FakeAgy.row("slate", ctx.dir, "Slate", "2027-01-15T07:00:00Z")]))
    assert {:ok, %{changed: 1}} = scan(ctx)
    assert [%{"restriction" => "hold_unknown"} = slate] = rows(ctx)

    ends = [FakeAgy.reply(@copy, "step-1", "Copied."), FakeAgy.ends("end_turn")]
    turn = plays(ctx, opens("session/fork", @copy) ++ ends)
    id = sent!(ctx, slate, "fork", "Go on")
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
    assert id != slate["task_id"]
    assert ["initialize", "session/fork", "session/prompt"] = methods(turn)
    assert %{"params" => %{"sessionId" => "slate"}} = Enum.at(FakeAgy.heard(turn), 1)

    assert %{"restriction" => nil, "allowed_actions" => actions} = row!(ctx, id)
    assert "turn" in actions
    assert %{"restriction" => "hold_unknown"} = row!(ctx, slate["task_id"])
  end

  # What it says it can do goes before what its harness could.
  test "a program that says it copies no session has none that is offered as a copy", ctx do
    slate = FakeAgy.row("slate", ctx.dir, "Slate", "2027-01-15T07:00:00Z")
    plays(ctx, lists([slate], ["fork"]))
    assert {:ok, %{changed: 1}} = scan(ctx)
    assert [%{"restriction" => "hold_unknown", "allowed_actions" => actions} = row] = rows(ctx)
    assert "history" in actions and "fork" not in actions
    assert {:error, {:hold_unknown, said}} = sent(ctx, row, "Go on")
    assert said =~ "Continue it there." and not (said =~ "Fork")
  end

  test "a session of which too much is said, or whose program ends, shows none of its history",
       ctx do
    ends = [FakeAgy.reply(@session, "step-1", "Wet."), FakeAgy.ends("end_turn")]
    plays(ctx, opens("session/new", @session) ++ ends)
    id = start!(ctx, "Water it")
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms

    floods(ctx)
    assert history(ctx, id) == {:error, :history_too_large}
    plays(ctx, FakeAgy.greets() ++ [FakeAgy.hears("session/load"), {:exit, 3}])
    log = capture_log(fn -> assert history(ctx, id) == {:error, :history_unavailable} end)
    assert log =~ "The #{ctx.agent} CLI did not give a session's history: :cli_exited"
  end

  # What Fermix knows of its turns is in no other place.
  test "a session that Fermix ran a turn in stays, whatever its program lists", ctx do
    ends = [FakeAgy.reply(@session, "step-1", "Wet."), FakeAgy.ends("end_turn")]
    plays(ctx, opens("session/new", @session) ++ ends)
    id = start!(ctx, "Water it")
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
    plays(ctx, lists([]))
    assert {:ok, %{coverage: :complete}} = scan(ctx)
    assert [%{"task_id" => ^id, "allowed_actions" => actions}] = rows(ctx)
    assert "turn" in actions
  end

  # A lock that a terminal let go says that one terminal is done with the session, and one
  # that no terminal has made says nothing at all: a second one, or another app, may have it.
  test "a lock says of a session started outside who has it, and never that nobody does", ctx do
    plays(ctx, lists([FakeAgy.row("slate", ctx.dir, "Slate", "2027-01-15T07:00:00Z")]))
    assert {:ok, %{changed: 1}} = scan(ctx)
    assert [%{"restriction" => "hold_unknown"} = slate] = rows(ctx)
    assert {:error, {:hold_unknown, said}} = sent(ctx, slate, "Go on")
    assert said =~ "Fork it to continue here."

    terminal = terminal!(ctx, "slate")
    looked(ctx, 60)
    assert %{"restriction" => "held_elsewhere"} = row!(ctx, slate["task_id"])

    leaves!(terminal)
    looked(ctx, 120)
    assert %{"restriction" => "hold_unknown"} = slate = row!(ctx, slate["task_id"])
    assert {:error, {:hold_unknown, ^said}} = sent(ctx, slate, "Go on")
  end

  # It moves as another reader opens a session, and no word was said in it then.
  test "the time its program lists a session by moves no row, and says of nobody that they have it",
       ctx do
    [first, second] =
      for {session, text} <- [{@session, "Water it"}, {@copy, "Drain it"}] do
        ends = [FakeAgy.reply(session, "step-1", "Done."), FakeAgy.ends("end_turn")]
        plays(ctx, opens("session/new", session) ++ ends)
        id = start!(ctx, text)
        assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
        id
      end

    before = rows(ctx)
    assert first in Enum.map(before, & &1["task_id"])

    for time <- ["2199-01-15T07:00:00Z", "2001-01-15T07:00:00Z"], session <- [@session, @copy] do
      other = if session == @session, do: @copy, else: @session

      listed = [
        FakeAgy.row(session, ctx.dir, "Water", time),
        FakeAgy.row(other, ctx.dir, "Drain", "2027-01-15T07:00:00Z")
      ]

      plays(ctx, lists(listed))
      assert {:ok, _} = scan(ctx)
      seen = &Enum.map(&1, fn row -> Map.take(row, ~w(task_id updated_at restriction)) end)
      assert seen.(rows(ctx)) == seen.(before)
    end

    assert Enum.sort([first, second]) == before |> Enum.map(& &1["task_id"]) |> Enum.sort()
  end

  test "a program of another version is asked for no session, and its turn says why", ctx do
    greeting = %{FakeAgy.greeting() | "protocolVersion" => 2}
    turn = plays(ctx, FakeAgy.answers("initialize", greeting))
    id = start!(ctx, "Water it")
    assert_receive {:coding_activity, _, ^id, :failed}, @turn_ms
    assert %{"failure" => "invalid_event"} = view!(ctx, id)
    assert methods(turn) == ["initialize"]
  end

  # What another app wrote is in the session as the program opens it, so no turn goes to a
  # program that has it open from before.
  test "once another app let a session go, the next turn opens it anew", ctx do
    ends = &[FakeAgy.reply(@session, &1, "Wet."), FakeAgy.ends("end_turn")]
    first = plays(ctx, opens("session/new", @session) ++ ends.("step-1"))
    id = start!(ctx, "Water it")
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms

    terminal = terminal!(ctx, @session)
    looked(ctx, 60)
    assert %{"restriction" => "held_elsewhere", "allowed_actions" => actions} = row!(ctx, id)
    assert "fork" in actions and "turn" not in actions
    assert sent(ctx, row!(ctx, id), "Drain it") == {:error, :held_elsewhere}

    leaves!(terminal)
    looked(ctx, 120)
    second = plays(ctx, opens("session/resume", @session) ++ ends.("step-2"))
    sent!(ctx, row!(ctx, id), "continue", "Drain it")
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
    assert methods(first) == ["initialize", "session/new", "session/prompt"]
    assert methods(second) == ["initialize", "session/resume", "session/prompt"]
  end

  # Antigravity ends its turn there and says no word of its own on it, so the card says that
  # a no does. It is the owner's answer carried out, and no fault of the turn.
  test "a command the owner denies fails alone: its turn is done, and the next one works", ctx do
    refused = %{FakeAgy.printed("failed", @refused) | "rawOutput" => @refused}

    denied = [
      ran("call-1", "in_progress"),
      changed("call-1", %{"status" => "pending"}),
      FakeAgy.asks(@session, "ask-1", FakeAgy.command("call-1", "water")),
      {:hear, ~s("optionId":"deny")},
      changed("call-1", %{"status" => "in_progress"}),
      changed("call-1", refused),
      FakeAgy.ends("end_turn")
    ]

    plays(ctx, opens("session/new", @session) ++ denied)
    id = start!(ctx, "Water it")
    assert_receive {:coding_activity, _, ^id, :needs_input}, @turn_ms
    assert %{"pending" => [card]} = view = view!(ctx, id)
    assert ["Allow", ctx.no] == Enum.map(card["choices"], & &1["label"])
    assert List.last(card["choices"])["kind"] == ctx.kind
    answer!(ctx, view, card, ctx.no)
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms

    assert %{"failure" => nil, "vendor_message" => nil, "last_result" => "completed"} =
             view!(ctx, id)

    kept = [
      FakeAgy.asked(@session, "Water it"),
      FakeAgy.update(@session, "tool_call", FakeAgy.command("call-1", "water", refused))
    ]

    plays(ctx, says(kept))
    assert {:ok, %{"items" => read}} = history(ctx, id)
    assert [%{"kind" => "user"}, %{"item_id" => "call-1", "status" => "failed"}] = read

    ends = [FakeAgy.reply(@session, "step-2", "Dry then."), FakeAgy.ends("end_turn")]
    plays(ctx, opens("session/resume", @session) ++ ends)
    sent!(ctx, row!(ctx, id), "continue", "Leave it")
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
  end

  # A card is answered once. What the program could not take leaves it open.
  test "a form is answered with a number where it takes one, and without what may stay empty",
       ctx do
    form = %{
      "properties" => %{
        "rows" => %{"type" => "integer", "title" => "Rows"},
        "note" => %{"type" => "string", "title" => "Note"}
      },
      "required" => ["rows"]
    }

    steps = [
      FakeAgy.reply(@session, "step-1", "How many?"),
      FakeAgy.form(@session, "form-1", "What shall I sow?", form),
      {:hear, ~s("action":"accept")},
      FakeAgy.ends("end_turn")
    ]

    turn = plays(ctx, opens("session/new", @session) ++ steps)
    id = start!(ctx, "Sow it")
    assert_receive {:coding_activity, _, ^id, :needs_input}, @turn_ms
    assert %{"pending" => [card]} = view = view!(ctx, id)
    assert [%{"label" => "Note", "required" => false}, rows] = card["fields"]
    refute Map.has_key?(rows, "required")

    for {given, why} <- [{[], :answer_required}, {[{rows, "four"}], :invalid_answer}],
        do: assert(answered(ctx, view, card, "Answer", given) == {:error, why})

    answer!(ctx, view, card, "Answer", [{rows, "4"}])
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms

    assert %{"id" => "form-1", "result" => %{"content" => %{"rows" => 4} = content}} =
             List.last(FakeAgy.heard(turn))

    assert map_size(content) == 1
  end

  # A program that ends its own turn ends the command it had started too.
  test "a Stop asks the program to end its turn, and the session goes on in the next", ctx do
    steps = [ran("call-1", "in_progress"), FakeAgy.hears("session/cancel")]
    ended = [ran("call-1", "failed"), FakeAgy.ends("cancelled")]
    first = plays(ctx, opens("session/new", @session) ++ steps ++ ended)
    id = start!(ctx, "Water it")
    working(ctx, id, "call-1")
    stop!(ctx, id)
    assert_receive {:coding_activity, _, ^id, :interrupted}, @turn_ms
    assert List.last(methods(first)) == "session/cancel"

    ends = [FakeAgy.reply(@session, "step-1", "Wet."), FakeAgy.ends("end_turn")]
    plays(ctx, opens("session/resume", @session) ++ ends)
    sent!(ctx, row!(ctx, id), "continue", "Go on")
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
  end

  # The end of its processes misses a command the program put in a group of its own, so the
  # program has as long as its launch says, and the log says what may be left.
  test "a program that does not end its turn is ended once its own time is over", ctx do
    live = stopped(ctx, id = working(ctx))
    assert left(live) in 2_001..ctx.stop_ms
    state = :sys.get_state(live)

    log =
      capture_log(fn ->
        send(live, :stop_group)
        assert_receive {:coding_activity, _, ^id, :interrupted}, @turn_ms
      end)

    assert %{r: %{turn_id: turn}} = state
    assert [line] = for(line <- String.split(log, "\n"), line =~ turn, do: line)
    assert line =~ "may still run"
  end

  # All of them share the time an engine's stop has, whatever a launch says.
  test "an engine that stops gives a program no longer than it gives every other", ctx do
    id = working(ctx)
    live = live(ctx, id)
    send(live, :engine_stopping)
    assert left(live) in 0..2_000
    send(live, :stop_group)
    assert_receive {:coding_activity, _, ^id, :interrupted}, @turn_ms
  end

  test "an engine that stops shortens a Stop under way, which stays the owner's", ctx do
    live = stopped(ctx, id = working(ctx))
    send(live, :engine_stopping)
    assert left(live) in 0..2_000
    assert :sys.get_state(live).reason == "owner_stop"
    send(live, :stop_group)
    assert_receive {:coding_activity, _, ^id, :interrupted}, @turn_ms
  end

  # Its program says it as it opens a session, and is started for nothing else here.
  test "what its program offered as it last opened a session is what can be chosen", ctx do
    folder = %{"agent" => ctx.agent, "folder_id" => ctx.c.folder}
    assert %{"models" => []} = view = options!(ctx.s, folder)
    assert labels(view["permissions"]) == Enum.take(permissions(ctx.agent), 1)
    first = plays(ctx, opens("session/new", @session) ++ done("step-1"))
    id = start!(ctx, "Water it")
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
    assert methods(first) == ["initialize", "session/new", "session/prompt"]

    started = plays(ctx, [])
    levels = ["Low", "Medium", "High", "Extra high"]

    for place <- [folder, row!(ctx, id)], view = options!(ctx.s, place) do
      assert WireSchema.errors(view, WireSchema.ref("coding_options_result"), @schema) == []
      assert labels(view["permissions"]) == permissions(ctx.agent)
      assert labels(view["permission_fields"]) == if(ctx.agent == "chalk", do: [], else: ["Mode"])
      assert ["Marble 2", "Slate 4"] == labels(view["models"])
      assert [true, false] == Enum.map(view["models"], & &1["default"])
      for model <- view["models"], do: assert(Enum.map(model["efforts"], & &1["name"]) == levels)
    end

    assert %{"models" => [%{"id" => marble}, _slate]} = view = options!(ctx.s, row!(ctx, id))
    assert %{"effective_model" => "marble-2", "effective_model_id" => ^marble} = view
    refute is_map_key(view, "effective_effort_id")
    assert FakeAgy.heard(started) == []

    # What it offered another account is nothing that this one can choose.
    level = %{"kind" => "thought_level", "name" => "Level", "value" => "low", "choices" => []}
    assert {:ok, :changed} = catalog(ctx, {:offered, ctx.agent, "another", [level]})
    assert %{"models" => []} = options!(ctx.s, folder)
  end

  # The program keeps no choice with a session, so each of its turns sets it again.
  test "a model and a level that were chosen are set before the message of that turn and the next",
       ctx do
    id = watered(ctx)
    asked = ["session/set_config_option", "session/set_config_option", "session/prompt"]
    turn = plays(ctx, opens("session/resume", @session, slate(@session)) ++ done("step-2"))
    sent!(ctx, row!(ctx, id), "continue", "Again", {"Slate 4", "Low"})
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
    assert methods(turn) == ["initialize", "session/resume" | asked]

    assert %{"model" => "slate-4", "model_label" => "Slate 4"} = row = row!(ctx, id)
    assert %{"effective_model" => "slate-4", "effective_model_label" => "Slate 4"} = row
    assert %{"models" => [_marble, slate]} = view = options!(ctx.s, row)
    assert view["effective_model_id"] == slate["id"]
    assert view["effective_effort_id"] == hd(slate["efforts"])["id"]

    next = plays(ctx, opens("session/resume", @session, slate(@session)) ++ done("step-3"))
    sent!(ctx, row, "continue", "And again")
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
    assert methods(next) == ["initialize", "session/resume" | asked]

    ends = [FakeAgy.reply(@copy, "step-4", "Copied."), FakeAgy.ends("end_turn")]
    copied = plays(ctx, opens("session/fork", @copy, slate(@copy)) ++ ends)
    copy = sent!(ctx, row!(ctx, id), "fork", "Go on")
    assert_receive {:coding_activity, _, ^copy, :completed}, @turn_ms
    assert methods(copied) == ["initialize", "session/fork" | asked]
    assert %{"model" => "slate-4"} = row!(ctx, copy)
  end

  # What was offered is then not so any more, and the next opening says what is. Until then the
  # model that the session ran on is asked for no more, or none of its turns could run.
  test "a model the program refuses ends its turn in its words, and nothing is offered till the next",
       ctx do
    id = watered(ctx)
    plays(ctx, opens("session/resume", @session, slate(@session)) ++ done("step-2"))
    sent!(ctx, row!(ctx, id), "continue", "Again", {"Slate 4", "Low"})
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
    told_of(ctx)

    no = [FakeAgy.hears_choice(@session, "model", "slate-4"), FakeAgy.fails(-32_602, "Gone.")]
    turn = plays(ctx, opens("session/resume", @session, no))
    place = Map.take(row!(ctx, id), ~w(agent folder_id task_id))
    sent!(ctx, row!(ctx, id), "continue", "And again")
    assert_receive {:coding_activity, _, ^id, :failed}, @turn_ms
    assert %{"failure" => "model_unavailable", "vendor_message" => "Gone."} = view!(ctx, id)
    assert List.last(methods(turn)) == "session/set_config_option"
    assert told_of(ctx) == [ctx.c.folder]
    assert %{"models" => []} = options!(ctx.s, place)

    next = plays(ctx, opens("session/resume", @session) ++ done("step-3"))
    sent!(ctx, row!(ctx, id), "continue", "Go on")

    assert_receive {:coding_activity, _, ^id, outcome}
                   when outcome in [:completed, :failed],
                   @turn_ms

    assert {outcome, methods(next)} ==
             {:completed, ["initialize", "session/resume", "session/prompt"]}

    assert %{"model" => "marble-2"} = row!(ctx, id)
    assert %{"models" => [_marble, _slate]} = options!(ctx.s, place)
  end

  # Both programs say them, and what an entry is among a message's words is their harness's to
  # say. Chalk's has no answer to that.
  test "the commands its program lists are offered where its harness says how one is run", ctx do
    ctx = put_in(ctx.s.opts[:draws_commands], true)

    offered = fn ->
      folder = %{"agent" => ctx.agent, "folder_id" => ctx.c.folder}

      with {:ok, %{"commands" => entries}} <-
             Service.call(ctx.s, request(ctx.s, "commands", folder)),
           do: Enum.map(entries, & &1["insert"])
    end

    {before, later} =
      if ctx.agent == "chalk",
        do: {{:error, :unsupported_operation}, {:error, :unsupported_operation}},
        else: {[], ["/tidy "]}

    assert offered.() == before
    plays(ctx, opens("session/new", @session, [FakeAgy.commands(@session)]) ++ done("step-1"))
    id = start!(ctx, "Water it")
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
    assert offered.() == later
  end

  test "an app that shows what can be chosen is told once its program offers something else",
       ctx do
    id = watered(ctx)
    assert told_of(ctx) == [ctx.c.folder]
    plays(ctx, opens("session/resume", @session) ++ done("step-2"))
    sent!(ctx, row!(ctx, id), "continue", "Again")
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
    assert told_of(ctx) == []

    # Its owner made another model its own in the program itself. The session keeps the one it has.
    moved = FakeAgy.opened(@session, %{"model" => "slate-4"})
    back = FakeAgy.sets(@session, "model", "marble-2")
    steps = FakeAgy.greets() ++ FakeAgy.answers("session/resume", moved) ++ back
    plays(ctx, steps ++ [FakeAgy.hears("session/prompt")] ++ done("step-3"))
    sent!(ctx, row!(ctx, id), "continue", "And again")
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
    assert told_of(ctx) == [ctx.c.folder]
    assert %{"model" => "marble-2"} = row!(ctx, id)
    assert %{"models" => models} = options!(ctx.s, row!(ctx, id))
    assert [false, true] == Enum.map(models, & &1["default"])
  end

  # The program says nothing of a compaction: it counts its context anew and ends the turn.
  test "a session is shortened at its program's own command, and its history has the compaction where the command stood",
       ctx do
    ctx = put_in(ctx.s.opts[:draws_compact], true)
    id = watered(ctx)

    # What the program says it can do has no word for it, so a look at its list takes nothing away.
    plays(ctx, lists([FakeAgy.row(@session, ctx.dir, "Water", "2027-01-15T07:00:00Z")]))
    assert {:ok, _} = scan(ctx)
    assert "compact" in row!(ctx, id)["allowed_actions"]

    turn = plays(ctx, opens("session/resume", @session) ++ [FakeAgy.ends("end_turn")])
    shorten!(ctx, id)
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
    assert %{"method" => "session/prompt", "params" => params} = List.last(FakeAgy.heard(turn))
    command = [%{"type" => "text", "text" => "/compact"}]
    assert params == %{"sessionId" => @session, "prompt" => command}

    watered = [
      FakeAgy.asked(@session, "Water it"),
      FakeAgy.reply(@session, "step-1", "All wet."),
      FakeAgy.asked(@session, "/compact")
    ]

    plays(ctx, says(watered))
    assert {:ok, %{"items" => read}} = history(ctx, id)
    assert Enum.map(read, & &1["kind"]) == ~w(user reply compaction)
    refute inspect(read) =~ "/compact"

    # The plan is used up: it says so in words of its own, and counts nothing.
    refused = FakeAgy.refuses(@session, "step-2")
    plays(ctx, opens("session/resume", @session) ++ refused)
    shorten!(ctx, id)
    assert_receive {:coding_activity, _, ^id, :failed}, @turn_ms
    assert %{"failure" => "not_compacted", "vendor_message" => why} = view!(ctx, id)
    assert why == "The garden is closed for today. It opens in the morning."

    plays(ctx, says(watered ++ [FakeAgy.asked(@session, "/compact"), hd(refused)]))
    assert {:ok, %{"items" => read}} = history(ctx, id)
    assert Enum.map(read, & &1["kind"]) == ~w(user reply compaction user reply)
    assert ["/compact", ^why] = read |> Enum.take(-2) |> Enum.map(& &1["text"])
  end

  # The program is started for each turn and says nothing of them, so it is told the whole list
  # each time.
  test "the folders a session works in beside its own are named as each turn opens it", ctx do
    ctx = put_in(ctx.s.opts[:draws_folders], true)
    [shelves, labels] = both = for name <- ~w(shelves labels), do: approved!(ctx, name)
    turn = plays(ctx, opens("session/new", @session) ++ done("step-1"))
    id = worked!(ctx, place(ctx), "start", [shelves])
    assert {methods(turn), FakeAgy.folders(turn)} == {opened("session/new"), [shelves.cwd]}

    for {list, told} <- [{nil, [shelves]}, {both, both}, {nil, both}] do
      turn = plays(ctx, opens("session/resume", @session) ++ done("step-2"))
      assert worked!(ctx, row!(ctx, id), "continue", list) == id
      told = Enum.map(told, & &1.cwd)
      assert {methods(turn), FakeAgy.folders(turn)} == {opened("session/resume"), told}
    end

    shown = for f <- both, do: %{"folder_id" => f.folder_id, "approved" => true}
    assert shown == for(f <- view!(ctx, id)["extra_folders"], do: Map.delete(f, "folder_name"))

    ends = [FakeAgy.reply(@copy, "step-3", "Copied."), FakeAgy.ends("end_turn")]
    turn = plays(ctx, opens("session/fork", @copy) ++ ends)
    copy = worked!(ctx, row!(ctx, id), "fork", nil)
    told = [shelves.cwd, labels.cwd]
    assert {methods(turn), FakeAgy.folders(turn)} == {opened("session/fork"), told}
    assert view!(ctx, copy)["extra_folders"] == view!(ctx, id)["extra_folders"]
  end

  # The program keeps each with its session, whatever it is told later.
  test "a folder that a session was given stays on its list, and a list without it starts nothing",
       ctx do
    [shelves, labels] = for name <- ~w(shelves labels), do: approved!(ctx, name)
    plays(ctx, opens("session/new", @session) ++ done("step-1"))
    id = worked!(ctx, place(ctx), "start", [shelves])

    turn = plays(ctx, opens("session/resume", @session) ++ done("step-2"))
    kept = {:error, {:extra_folder, :folder_kept, shelves.folder_id}}
    for list <- [[], [labels]], do: assert(worked(ctx, row!(ctx, id), "continue", list) == kept)
    assert FakeAgy.heard(turn) == []

    worked!(ctx, row!(ctx, id), "continue", [labels, shelves])
    assert FakeAgy.folders(turn) == [labels.cwd, shelves.cwd]
  end

  # It would open the session in fewer folders than its owner chose.
  test "a program that says nothing of taking further folders is asked for no session in them",
       ctx do
    shelves = approved!(ctx, "shelves")
    turn = plays(ctx, FakeAgy.answers("initialize", FakeAgy.greeting(["additionalDirectories"])))
    assert {:ok, %{"task_id" => id}} = worked(ctx, place(ctx), "start", [shelves])
    assert_receive {:coding_activity, _, ^id, :failed}, @turn_ms
    assert %{"failure" => "folders_unconfirmed"} = view!(ctx, id)
    assert methods(turn) == ["initialize"]
  end

  # The program keeps what a session was given, so only what it was given stays.
  test "a folder that the program never took is no folder of the session's", ctx do
    ctx = put_in(ctx.s.opts[:draws_folders], true)
    shelves = approved!(ctx, "shelves")
    plays(ctx, opens("session/new", @session) ++ done("step-1"))
    id = worked!(ctx, place(ctx), "start", [])
    plays(ctx, FakeAgy.answers("initialize", FakeAgy.greeting(["additionalDirectories"])))
    assert {:ok, _} = worked(ctx, row!(ctx, id), "continue", [shelves])
    assert_receive {:coding_activity, _, ^id, :failed}, @turn_ms
    assert %{"failure" => "folders_unconfirmed", "extra_folders" => []} = view!(ctx, id)

    for list <- [nil, []] do
      turn = plays(ctx, opens("session/resume", @session) ++ done("step-2"))
      worked!(ctx, row!(ctx, id), "continue", list)
      assert FakeAgy.folders(turn) in [nil, []]
    end

    plays(ctx, opens("session/resume", @session) ++ done("step-3"))
    worked!(ctx, row!(ctx, id), "continue", [shelves])
    assert [%{"folder_name" => "shelves"}] = view!(ctx, id)["extra_folders"]
  end

  # --- the folders beside its own -------------------------------------------------

  # A folder of this computer that Code may work in.
  defp approved!(ctx, name) do
    path = Path.join(ctx.home, name)
    File.mkdir_p!(path)
    assert {:ok, folder} = Folders.folder(path, ctx.s, ctx.s.opts)
    assert {:ok, [_]} = catalog(ctx, {:folders, ctx.s, [folder]})
    assert {:ok, :approved} = catalog(ctx, {:grant, ctx.s, folder.folder_id, 1})
    folder
  end

  # Where a new session starts.
  defp place(ctx), do: %{"agent" => ctx.agent, "folder_id" => ctx.c.folder}

  # What a message is answered there, or on a row of the list, that has `folders` as its whole
  # list. Nil says nothing of them.
  defp worked(ctx, place, intent, folders) do
    at = if intent == "start", do: ~w(agent folder_id), else: ["task_id"]
    fields = %{"intent" => intent, "expected_rev" => place["revision"] || 0, "text" => "Label it"}
    fields = Map.merge(fields, Map.take(place, at))

    fields =
      if folders,
        do: Map.put(fields, "extra_folders", Enum.map(folders, & &1.folder_id)),
        else: fields

    turn = chosen(fields, options!(ctx.s, place))
    Service.call(ctx.s, request(ctx.s, "turn", turn))
  end

  # The same of one whose turn goes well. The answer is its session's ID.
  defp worked!(ctx, place, intent, folders) do
    assert {:ok, %{"task_id" => id}} = worked(ctx, place, intent, folders)
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
    id
  end

  defp opened(method), do: ["initialize", method, "session/prompt"]

  # --- what can be chosen ---------------------------------------------------------

  # A session with one turn behind it, in which nothing was chosen.
  defp watered(ctx) do
    plays(ctx, opens("session/new", @session) ++ done("step-1"))
    id = start!(ctx, "Water it")
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
    id
  end

  # The owner has the session shortened, as an app that can ask for it sends that.
  defp shorten!(ctx, id) do
    row = row!(ctx, id)
    fields = %{"intent" => "compact", "task_id" => id, "expected_rev" => row["revision"]}
    fields = Map.merge(fields, Map.take(options!(ctx.s, row), ["policy_revision"]))
    assert {:ok, %{"task_id" => ^id}} = Service.call(ctx.s, request(ctx.s, "turn", fields))
  end

  defp labels(rows), do: Enum.map(rows, & &1["label"])

  # What a turn may be let do, once a program of these modes opened a session.
  defp permissions("antigravity"),
    do: ["Use host settings", "Default", "Accept edits", "Auto", "Plan"]

  defp permissions("chalk"), do: []

  defp done(step), do: [FakeAgy.reply(@session, step, "All wet."), FakeAgy.ends("end_turn")]

  # The program hears that `session` is to run on Slate 4 at a low level, one after the other.
  defp slate(session) do
    FakeAgy.sets(session, "model", "slate-4") ++
      FakeAgy.sets(session, "thought_level", "low", %{"model" => "slate-4"})
  end

  # The folders this app was told that the choices changed in, since it was last asked here. A
  # turn tells of it before it ends, and the one that answers has then done so.
  defp told_of(ctx) do
    _told = :sys.get_state(ctx.s.opts[:agent_facts])
    folders(ctx.agent)
  end

  defp folders(agent) do
    receive do
      {:coding_options, _executor, ^agent, folder} -> [folder | folders(agent)]
    after
      0 -> []
    end
  end

  # --- a turn that is stopped -----------------------------------------------------

  # What the program says of a command it told of before.
  defp changed(id, more),
    do: FakeAgy.update(@session, "tool_call_update", FakeAgy.command(id, "water", more))

  # A turn whose program runs a command and answers no Stop.
  defp working(ctx) do
    silent = [ran("call-1", "in_progress"), FakeAgy.hears("session/cancel")]
    plays(ctx, opens("session/new", @session) ++ silent)
    id = start!(ctx, "Water it")
    working(ctx, id, "call-1")
  end

  defp working(ctx, id, item) do
    assert_receive {:coding_progress, _, ^id, _}, @turn_ms
    if item in ids(view!(ctx, id)["items"]), do: id, else: working(ctx, id, item)
  end

  defp stop!(ctx, id) do
    assert %{"turn_id" => turn, "revision" => rev} = view!(ctx, id)
    fields = %{"task_id" => id, "turn_id" => turn, "expected_rev" => rev}

    assert {:ok, %{"status" => "stopping"}} =
             Service.call(ctx.s, request(ctx.s, "cancel", fields))
  end

  defp stopped(ctx, id) do
    stop!(ctx, id)
    live(ctx, id)
  end

  defp live(ctx, id) do
    key = {ctx.s.home, ctx.s.executor_id, ctx.s.owner, id}
    assert [{live, _}] = Registry.lookup(ctx.s.opts[:active], key)
    live
  end

  # What is left of the time it gives the program, in milliseconds.
  defp left(live), do: Process.read_timer(:sys.get_state(live).stop_timer)
end
