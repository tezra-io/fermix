defmodule FermixCore.Coding.TerminalRequestsTest do
  @moduledoc """
  The requests for approval that sessions in the owner's terminals wait with: what
  is shown of them, who answers, and that each has one ending, whoever goes away.
  The test is the connection that asks, in most of them.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixCoding.Claude.Approvals
  alias FermixCore.Coding.Executor.TerminalRequests
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.TelemetryCapture
  alias FermixTestSupport.TerminalSession
  alias FermixTestSupport.WatchedProcess

  @moduletag :capture_log
  @event [:fermix, :code, :terminal_request]
  @nothing %{turn_id: nil, cards: [], unconfirmed: []}
  @by_app %{outcome: :allowed, by: :app, reason: nil}

  setup do
    ctx = TerminalSession.list!()
    registry = :"terminal-requests-#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    TelemetryCapture.attach([@event], task_id: ctx.task_id)
    # The monotonic ms, and the time of day in seconds.
    clock = :counters.new(2, [])
    scope = %{home: "home1", owner: "owner", executor_id: ctx.source.executor_id}
    ctx = Map.merge(ctx, %{registry: registry, clock: clock, scope: scope})
    :ok = TerminalRequests.listen(scope, registry: registry)
    Map.put(ctx, :holder, holder!(ctx))
  end

  defp holder!(ctx) do
    test = self()

    opts = [
      name: nil,
      store: ctx.store,
      registry: ctx.registry,
      now: fn -> :counters.get(ctx.clock, 1) end,
      clock: fn -> :counters.get(ctx.clock, 2) end,
      schedule: fn message, ms -> send(test, {:scheduled, message, ms}) end
    ]

    holder = start_supervised!({TerminalRequests, opts}, restart: :temporary)
    # Its first look at what an earlier one left is done once it answers.
    _ = :sys.get_state(holder)
    holder
  end

  defp session(ctx) do
    assert {:ok, session} =
             TerminalRequests.session("claude", ctx.native_id,
               store: ctx.store,
               enabled?: fn -> true end
             )

    session
  end

  # The card is the one a request of a real session gets.
  defp event(input, tool \\ "Bash", suggested \\ nil) do
    place = %{dir: "/orchard", home: "/home"}
    {:ok, event, _replies} = Approvals.terminal_card(tool, input, suggested, place)
    event
  end

  @question %{
    "questions" => [
      %{
        "question" => "Which rows?",
        "options" => [%{"label" => "Odd"}, %{"label" => "Even"}],
        "multiSelect" => true
      },
      %{"question" => "Which ladder?", "options" => [%{"label" => "The long one"}]}
    ]
  }

  # A command for which Claude Code suggests a rule for the session, and one to save.
  defp ruled(command) do
    suggested =
      for destination <- ["session", "localSettings"] do
        rule = %{"toolName" => "Bash", "ruleContent" => command}
        kept = %{"type" => "addRules", "behavior" => "allow", "destination" => destination}
        Map.put(kept, "rules", [rule])
      end

    event(%{"command" => command}, "Bash", suggested)
  end

  # What is asked about `what`, which no other request here has the words of.
  defp request(ctx, what, opts \\ []) do
    input = %{"command" => "wc -l #{what}.txt"}

    %{
      request_id: "request-" <> what,
      session: session(ctx),
      tool: "Bash",
      input: input,
      native_turn: Keyword.get(opts, :native_turn, TerminalSession.prompt_id()),
      event: Keyword.get_lazy(opts, :event, fn -> event(input) end),
      since: 0
    }
  end

  defp held(ctx, what, opts \\ []) do
    assert {:ok, id} = TerminalRequests.hold(ctx.holder, request(ctx, what, opts))
    id
  end

  defp open(ctx) do
    assert {:ok, view} = TerminalRequests.open(ctx.holder, ctx.scope, ctx.task_id)
    view
  end

  defp req(ctx, id, kind, opts \\ []) do
    %{cards: cards} = open(ctx)
    card = Enum.find(cards, &(&1.decision_id == id))

    %{
      "type" => "coding_answer",
      "task_id" => ctx.task_id,
      "turn_id" => card.turn_id,
      "decision_id" => id,
      "digest" => card.digest,
      "choice_id" => Enum.find(card.choices, &(&1.kind == kind)).id,
      "request_id" => "answer-1"
    }
    |> Map.merge(Map.new(opts))
  end

  # An app's answer, which waits until the record says what came of it.
  defp answering(ctx, req, actor \\ "phone") do
    Task.async(fn -> TerminalRequests.answer(ctx.holder, ctx.scope, actor, req) end)
  end

  # An ending with nobody's decision, of a card whose harness was given `given`.
  defp unanswered(reason, given),
    do: %{outcome: :unanswered, by: nil, reason: reason, given: given}

  defp stored(ctx) do
    sql = "SELECT decision_id,state FROM coding_questions ORDER BY rowid"
    {:ok, rows} = TerminalSession.read(ctx, sql)
    rows
  end

  test "a request is shown as a turn's own card is, and its session's cards share a turn", ctx do
    TelemetryCapture.attach([@event], request_id: "request-plums")
    assert open(ctx) == @nothing
    :counters.put(ctx.clock, 1, 150)
    pears = held(ctx, "pears")
    # The record names another turn by now: the cards that wait still have one.
    plums = held(ctx, "plums", native_turn: "4a10ffff-0b1c-4d2e-8f3a-9a7c5e1d000f")

    assert %{turn_id: turn, cards: [first, second]} = open(ctx)

    assert %{
             decision_id: ^pears,
             turn_id: ^turn,
             kind: "command",
             detail: detail,
             digest: digest,
             opened_at: at,
             item_id: nil,
             choices: [%{kind: "allow_once"}, %{kind: "deny"}]
           } = first

    assert detail =~ "wc -l pears.txt"
    assert is_integer(at) and byte_size(digest) > 0
    assert %{decision_id: ^plums, turn_id: ^turn} = second
    assert stored(ctx) == [[pears, "pending"], [plums, "pending"]]

    assert_receive {:telemetry, @event, %{waited_ms: 150}, %{decision_id: ^pears, state: :held}}
    assert_receive {:telemetry, @event, _, %{request_id: "request-plums", state: :held}}
    task = ctx.task_id
    assert_receive {:coding_terminal_request, %{state: :open, decision_id: ^pears} = told}
    assert %{task_id: ^task, turn_id: ^turn, waiting: true} = told
    assert_receive {:coding_terminal_request, %{state: :open, decision_id: ^plums}}
  end

  # An app shows the first, and the others behind it, so none may change places. The
  # store's clock counts seconds, and these all came in one.
  test "the cards of a session have one order at every read, whatever comes and goes", ctx do
    TerminalSession.change!(ctx, """
    CREATE TRIGGER at_once AFTER INSERT ON coding_questions BEGIN
      UPDATE coding_questions SET opened_at=5 WHERE decision_id=new.decision_id;
    END
    """)

    shown = fn -> for card <- open(ctx).cards, do: {card.decision_id, card.opened_at} end
    asked = for n <- 1..6, do: {held(ctx, "call-#{n}"), 5}
    assert shown.() == asked
    assert shown.() == asked

    another = held(ctx, "pears")
    assert shown.() == asked ++ [{another, 5}]
    ended = %{outcome: :denied, by: :terminal, reason: nil}
    :ok = TerminalRequests.ended(ctx.holder, another, ended)
    assert shown.() == asked
  end

  defp question(ctx, id),
    do: TerminalRequests.question(ctx.holder, ctx.scope, ctx.task_id, id)

  test "a card is given whole while it can be answered, and said to be over after", ctx do
    id = held(ctx, "pears")
    [card] = open(ctx).cards
    assert question(ctx, id) == {:ok, card}
    assert question(ctx, "another") == {:error, :expired_decision}
    other = %{ctx.scope | owner: "another"}
    refused = TerminalRequests.question(ctx.holder, other, ctx.task_id, id)
    assert refused == {:error, :expired_decision}

    answer = answering(ctx, req(ctx, id, "allow_once"))
    assert_receive {:terminal_request, ^id, {:answer, %{kind: :allow_once}}}
    assert question(ctx, id) == {:error, :already_resolved}
    :ok = TerminalRequests.unconfirmed(ctx.holder, id)
    assert Task.await(answer) == {:error, :outcome_unknown}
    assert question(ctx, id) == {:error, :already_resolved}
    :ok = TerminalRequests.ended(ctx.holder, id, @by_app)
    assert question(ctx, id) == {:error, :expired_decision}
  end

  # The row's revision, which an app reads again at.
  defp revision(ctx) do
    sql = "SELECT revision FROM coding_tasks WHERE task_id=?"
    {:ok, [[revision]]} = TerminalSession.read(ctx, sql, [ctx.task_id])
    revision
  end

  # What an app hears of, it reads the row for, so the row has moved by then. The home
  # reads what the store has for its inbox as it is asked to (`Home.Follow`).
  test "each change of a card is told once it is stored, and the home is asked to look", ctx do
    {:ok, _} = Registry.register(ctx.registry, :code_follow, nil)
    pears = held(ctx, "pears")
    assert_receive {:coding_terminal_request, %{state: :open, waiting: true}}
    assert_receive :reconcile
    plums = held(ctx, "plums")
    assert_receive {:coding_terminal_request, %{state: :open, decision_id: ^plums}}
    assert_receive :reconcile

    told = fn id, state, waiting, moved_from ->
      assert_receive {:coding_terminal_request, %{decision_id: ^id} = told}
      assert %{state: ^state, waiting: ^waiting} = told
      assert revision(ctx) == moved_from + 1
      moved_from + 1
    end

    at = revision(ctx)
    answer = answering(ctx, req(ctx, pears, "allow_once"))
    assert_receive {:terminal_request, ^pears, {:answer, %{kind: :allow_once}}}
    at = told.(pears, :answered, true, at)
    assert_receive :reconcile
    :ok = TerminalRequests.unconfirmed(ctx.holder, pears)
    at = told.(pears, :unconfirmed, true, at)
    assert Task.await(answer) == {:error, :outcome_unknown}
    :ok = TerminalRequests.unconfirmed(ctx.holder, pears)
    refute_received {:coding_terminal_request, _}
    :ok = TerminalRequests.ended(ctx.holder, pears, @by_app)
    at = told.(pears, :ended, true, at)
    assert_receive :reconcile

    # The last that waits, answered as well.
    answer = answering(ctx, req(ctx, plums, "deny", %{"request_id" => "answer-2"}))
    assert_receive {:terminal_request, ^plums, {:answer, %{kind: :deny}}}
    at = told.(plums, :answered, false, at)
    denied = %{outcome: :denied, by: :app, reason: nil}
    :ok = TerminalRequests.ended(ctx.holder, plums, denied)
    assert Task.await(answer) == {:ok, %{accepted: true}}
    told.(plums, :ended, false, at)
    refute_received {:coding_terminal_request, _}
  end

  test "a row that cannot be moved is told of all the same, and logged", ctx do
    id = held(ctx, "pears")
    answer = answering(ctx, req(ctx, id, "allow_once"))
    assert_receive {:terminal_request, ^id, {:answer, %{kind: :allow_once}}}
    TerminalSession.change!(ctx, "ALTER TABLE coding_questions RENAME TO away")

    log = capture_log(fn -> :ok = TerminalRequests.unconfirmed(ctx.holder, id) end)
    assert log =~ "did not move its session's row"
    assert Task.await(answer) == {:error, :outcome_unknown}
    assert_receive {:coding_terminal_request, %{state: :unconfirmed, decision_id: ^id}}
  end

  # Whether history says of `call` that an app denied it.
  defp known?(ctx, call) do
    denied = {:turn, {:terminal, {:denied, ctx.task_id, [call]}}}
    assert {:ok, calls} = MachineStore.operation(denied, server: ctx.store)
    calls == [call]
  end

  # The session's record says of a call that an app denied only that a hook refused it, and
  # which call that is only then: the asker says it with the ending.
  test "the call that an app denied is stored as its card ends, and no other is", ctx do
    known = &known?(ctx, &1)

    ways = [
      {"pears", "deny", %{outcome: :denied, by: :app, reason: nil}},
      {"plums", "deny", %{outcome: :allowed, by: :terminal, reason: nil}},
      {"damsons", "deny", %{outcome: :denied, by: :terminal, reason: nil}},
      {"figs", "allow_once", @by_app},
      {"sloes", "allow_once", unanswered(:unconfirmed, :allow_once)},
      {"quinces", "deny", unanswered(:unconfirmed, :deny)},
      # Taken here, and never given to the harness: its terminal asks on.
      {"cherries", "deny", unanswered(:limit, nil)}
    ]

    seen =
      for {call, kind, ending} <- ways do
        id = held(ctx, call)
        answer = answering(ctx, req(ctx, id, kind, %{"request_id" => "answer-" <> call}))
        assert_receive {:terminal_request, ^id, {:answer, _choice}}
        answered = known.(call)
        :ok = TerminalRequests.ended(ctx.holder, id, Map.put(ending, :call, call))
        _ = Task.await(answer, 10_000)
        {call, answered, known.(call)}
      end

    assert seen == [
             {"pears", false, true},
             {"plums", false, false},
             {"damsons", false, false},
             {"figs", false, false},
             {"sloes", false, false},
             {"quinces", false, true},
             {"cherries", false, false}
           ]

    by_terminal = held(ctx, "medlars")
    ending = %{outcome: :denied, by: :terminal, reason: nil, call: "medlars"}
    :ok = TerminalRequests.ended(ctx.holder, by_terminal, ending)
    refute known.("medlars")
  end

  # A record can go on without a word of which call it was, and an ID that history gives
  # no step is none.
  test "a no whose call nobody could tell names none", ctx do
    denied = %{outcome: :denied, by: :app, reason: nil}
    odd = for call <- [nil, "", String.duplicate("p", 129), 7], do: Map.put(denied, :call, call)

    for {ending, n} <- Enum.with_index([denied, unanswered(:gone, :deny) | odd]) do
      id = held(ctx, "row-#{n}")
      answer = answering(ctx, req(ctx, id, "deny", %{"request_id" => "answer-#{n}"}))
      assert_receive {:terminal_request, ^id, {:answer, _choice}}
      :ok = TerminalRequests.ended(ctx.holder, id, ending)
      _ = Task.await(answer, 10_000)
    end

    sql = "SELECT count(*) FROM coding_questions WHERE denied_call IS NOT NULL"
    assert TerminalSession.read(ctx, sql) == {:ok, [[0]]}
    states = for [_id, state] <- stored(ctx), do: state
    assert states == ~w(resolved expired resolved resolved resolved resolved)

    longest = String.duplicate("p", 128)
    id = held(ctx, "the longest")
    answer = answering(ctx, req(ctx, id, "deny", %{"request_id" => "answer-longest"}))
    assert_receive {:terminal_request, ^id, {:answer, _choice}}
    :ok = TerminalRequests.ended(ctx.holder, id, Map.put(denied, :call, longest))
    assert Task.await(answer, 10_000) == {:ok, %{accepted: true}}
    assert known?(ctx, longest)
  end

  test "another owner's session shows nothing and takes no answer", ctx do
    id = held(ctx, "pears")
    req = req(ctx, id, "allow_once")
    other = %{ctx.scope | owner: "another"}
    assert TerminalRequests.open(ctx.holder, other, ctx.task_id) == {:ok, @nothing}
    assert {:error, :inactive} = TerminalRequests.answer(ctx.holder, other, "phone", req)
    assert [%{decision_id: ^id}] = open(ctx).cards
  end

  test "the next card of a session is under its next turn once none waits", ctx do
    first = held(ctx, "pears")
    %{turn_id: turn} = open(ctx)
    ended = %{outcome: :denied, by: :terminal, reason: nil}
    assert :ok = TerminalRequests.ended(ctx.holder, first, ended)
    assert open(ctx) == @nothing
    held(ctx, "plums", native_turn: "4a10ffff-0b1c-4d2e-8f3a-9a7c5e1d000f")
    assert open(ctx).turn_id not in [nil, turn]
  end

  test "an app's allow is reported once the record says the call began", ctx do
    id = held(ctx, "pears")
    req = req(ctx, id, "allow_once")
    answer = answering(ctx, req)
    assert_receive {:terminal_request, ^id, {:answer, %{kind: :allow_once}}}
    # Nothing is reported yet, and nobody can answer it a second time.
    refute Task.yield(answer, 0)
    assert open(ctx) |> Map.fetch!(:cards) == []
    assert is_binary(open(ctx).turn_id)
    again = TerminalRequests.answer(ctx.holder, ctx.scope, "desk", %{req | "request_id" => "b"})
    assert again == {:error, :already_resolved}

    :counters.put(ctx.clock, 1, 9_000)
    ended = %{outcome: :allowed, by: :app, reason: nil}
    assert :ok = TerminalRequests.ended(ctx.holder, id, ended)
    assert Task.await(answer) == {:ok, %{accepted: true}}
    assert stored(ctx) == [[id, "resolved"]]

    assert_receive {:telemetry, @event, %{waited_ms: 9_000}, %{state: :ended} = point}
    assert %{decision_id: ^id, outcome: :allowed, by: :app, request_id: "request-pears"} = point
    assert_receive {:coding_terminal_request, %{state: :ended, decision_id: ^id} = told}
    assert %{outcome: :allowed, by: :app, waiting: false} = told
    # It ends once, whatever is said of it later.
    assert :ok = TerminalRequests.ended(ctx.holder, id, %{ended | outcome: :denied})
    refute_received {:coding_terminal_request, %{state: :ended}}

    assert TerminalRequests.answer(ctx.holder, ctx.scope, "phone", req) ==
             {:error, :already_resolved}
  end

  test "an answer that lost to the terminal, or that nothing confirms, says so", ctx do
    lost = held(ctx, "pears")
    answer = answering(ctx, req(ctx, lost, "deny"))
    assert_receive {:terminal_request, ^lost, {:answer, %{kind: :deny}}}
    ended = %{outcome: :allowed, by: :terminal, reason: nil}
    :ok = TerminalRequests.ended(ctx.holder, lost, ended)
    assert Task.await(answer) == {:error, :already_resolved}

    unsure = held(ctx, "plums")
    answer = answering(ctx, req(ctx, unsure, "allow_once", %{"request_id" => "answer-2"}))
    assert_receive {:terminal_request, ^unsure, {:answer, %{kind: :allow_once}}}
    ended = unanswered(:unconfirmed, :allow_once)
    :ok = TerminalRequests.ended(ctx.holder, unsure, ended)
    assert Task.await(answer) == {:error, :outcome_unknown}
    assert stored(ctx) == [[lost, "resolved"], [unsure, "expired"]]
  end

  # The app that comes second hears the same in both, and its answer goes to nobody.
  test "a second answer is too late while the first is on its way, and after it", ctx do
    id = held(ctx, "pears")
    req = req(ctx, id, "allow_once")
    first = answering(ctx, req)
    assert_receive {:terminal_request, ^id, {:answer, %{kind: :allow_once}}}

    second = fn actor, request ->
      req = %{req | "request_id" => request}
      TerminalRequests.answer(ctx.holder, ctx.scope, actor, req)
    end

    # From another device, and the same answer sent once more.
    assert second.("desk", "answer-2") == {:error, :already_resolved}
    assert second.("phone", req["request_id"]) == {:error, :already_resolved}
    refute Task.yield(first, 0)

    unconfirmed = unanswered(:unconfirmed, :allow_once)
    :ok = TerminalRequests.ended(ctx.holder, id, unconfirmed)
    assert Task.await(first) == {:error, :outcome_unknown}
    assert stored(ctx) == [[id, "expired"]]
    assert second.("desk", "answer-3") == {:error, :already_resolved}
    assert second.("phone", req["request_id"]) == {:error, :already_resolved}
    refute_received {:terminal_request, _, _}
  end

  # A call that only reads can run for minutes before the record says a word of it.
  test "an answer that nothing confirms yet is told so, and its card waits on for more", ctx do
    id = held(ctx, "pears")
    %{turn_id: turn, cards: [shown]} = open(ctx)
    req = req(ctx, id, "allow_once")
    :counters.put(ctx.clock, 2, 1_790_000_000)
    answer = answering(ctx, req)
    assert_receive {:terminal_request, ^id, {:answer, %{kind: :allow_once}}}
    # On its way still, and in neither list.
    assert open(ctx) == %{turn_id: turn, cards: [], unconfirmed: []}

    :counters.put(ctx.clock, 1, 10_000)
    :counters.put(ctx.clock, 2, 1_790_000_010)
    :ok = TerminalRequests.unconfirmed(ctx.holder, id)
    assert Task.await(answer) == {:error, :outcome_unknown}

    assert_receive {:telemetry, @event, %{waited_ms: 10_000},
                    %{state: :answer_unconfirmed} = point}

    assert %{request_id: "request-pears", decision_id: ^id, reason: nil} = point

    sent = %{choice: :allow_once, actor: "phone", answered_at: 1_790_000_000}
    waits = %{turn_id: turn, cards: [], unconfirmed: [Map.merge(shown, sent)]}
    assert open(ctx) == waits
    assert stored(ctx) == [[id, "answering"]]

    # Nobody answers it a second time, and nothing goes to the one who asked.
    for {actor, request} <- [{"desk", "answer-2"}, {"phone", req["request_id"]}] do
      again = %{req | "request_id" => request}

      assert TerminalRequests.answer(ctx.holder, ctx.scope, actor, again) ==
               {:error, :already_resolved}
    end

    refute_received {:terminal_request, _, _}
    refute_received {:coding_terminal_request, %{state: :ended}}
    assert open(ctx) == waits

    :ok = TerminalRequests.ended(ctx.holder, id, @by_app)
    assert open(ctx) == @nothing
    assert stored(ctx) == [[id, "resolved"]]
    assert_receive {:telemetry, @event, _, %{state: :ended, outcome: :allowed, by: :app}}
    assert_receive {:coding_terminal_request, %{state: :ended, decision_id: ^id, by: :app}}
  end

  # The app's call as `GenServer.call/3` makes it, but heard to its end: a second reply
  # to that function is dropped unseen.
  test "an app hears one word on its answer, whatever is said of the card after it", ctx do
    id = held(ctx, "pears")
    place = {ctx.scope.home, ctx.scope.owner, ctx.task_id}
    heard = make_ref()
    asked = {:answer, place, "phone", req(ctx, id, "deny")}
    send(ctx.holder, {:"$gen_call", {self(), heard}, asked})
    assert_receive {:terminal_request, ^id, {:answer, %{kind: :deny}}}

    for _ <- 1..2, do: :ok = TerminalRequests.unconfirmed(ctx.holder, id)
    assert_receive {^heard, {:error, :outcome_unknown}}
    assert_receive {:telemetry, @event, _, %{state: :answer_unconfirmed}}
    :ok = TerminalRequests.ended(ctx.holder, id, %{outcome: :denied, by: :app, reason: nil})
    :ok = TerminalRequests.unconfirmed(ctx.holder, id)
    refute_received {^heard, _}
    refute_received {:telemetry, @event, _, %{state: :answer_unconfirmed}}
  end

  test "cards that nothing confirms keep the order they were asked in, and the turn", ctx do
    [pears, plums, figs, quinces] = for call <- ~w(pears plums figs quinces), do: held(ctx, call)
    turn = open(ctx).turn_id
    # Those that are answered are said so in another order.
    for {id, kind, actor} <- [
          {figs, "deny", "desk"},
          {pears, "allow_once", "phone"},
          {plums, "allow_once", "desk"}
        ] do
      answer = answering(ctx, req(ctx, id, kind, %{"request_id" => "to-" <> id}), actor)
      assert_receive {:terminal_request, ^id, _}
      :ok = TerminalRequests.unconfirmed(ctx.holder, id)
      assert Task.await(answer) == {:error, :outcome_unknown}
    end

    # One that nobody answered has nothing to confirm.
    :ok = TerminalRequests.unconfirmed(ctx.holder, quinces)

    said = fn ->
      for one <- open(ctx).unconfirmed, do: {one.decision_id, one.choice, one.actor}
    end

    in_order = [
      {pears, :allow_once, "phone"},
      {plums, :allow_once, "desk"},
      {figs, :deny, "desk"}
    ]

    assert said.() == in_order
    assert said.() == in_order
    assert [%{decision_id: ^quinces}] = open(ctx).cards

    :ok = TerminalRequests.ended(ctx.holder, plums, @by_app)
    assert said.() == List.delete_at(in_order, 1)
    # No card is open, and the turn stays for the next.
    :ok = TerminalRequests.ended(ctx.holder, quinces, @by_app)
    held(ctx, "medlars", native_turn: "4a10ffff-0b1c-4d2e-8f3a-9a7c5e1d000f")
    assert %{turn_id: ^turn, cards: [_medlars]} = open(ctx)
  end

  # What the asker is given back is the card's own, as it handed it over: the ID of the
  # choice there, and each answer under its field's.
  test "an answer to a question goes to its asker whole, and to nobody otherwise", ctx do
    event = event(@question, "AskUserQuestion")
    id = held(ctx, "pears", event: event)
    assert [%{kind: "question", fields: [rows, ladder]} = card] = open(ctx).cards
    assert Enum.map(card.choices, & &1.kind) == ~w(submit deny)
    [odd, even] = rows.options

    say = fn values ->
      for {field, value} <- values, do: %{"field_id" => field, "value" => value}
    end

    both = [{rows.field_id, [odd.id, even.id]}, {ladder.field_id, "None of them"}]
    req = req(ctx, id, "submit", %{"answers" => say.(both)})

    refused =
      &TerminalRequests.answer(ctx.holder, ctx.scope, "phone", Map.put(req, "answers", &1))

    for {answers, reason} <- [
          {[], :answer_required},
          {say.(tl(both)), :answer_required},
          {say.([{rows.field_id, ["another"]}, {ladder.field_id, "None"}]), :invalid_answer},
          {say.([{"another", "None"}, {ladder.field_id, "None"}]), :invalid_answer}
        ] do
      assert {answers, refused.(answers)} == {answers, {:error, reason}}
      assert_receive {:telemetry, @event, _, %{state: :answer_refused, reason: ^reason}}
    end

    refute_received {:terminal_request, _, _}
    assert [%{decision_id: ^id}] = open(ctx).cards

    answer = answering(ctx, req)
    assert_receive {:terminal_request, ^id, {:answer, given}}
    submit = Enum.find(event["choices"], &(&1["kind"] == "submit"))["id"]
    answers = %{"Which rows?" => ["Odd", "Even"], "Which ladder?" => "None of them"}
    assert given == %{kind: :submit, choice: submit, answers: answers}
    :ok = TerminalRequests.ended(ctx.holder, id, @by_app)
    assert Task.await(answer) == {:ok, %{accepted: true}}
  end

  test "a rule is saved only by an answer that confirms the preview of it", ctx do
    event = ruled("wc -l pears.txt")
    id = held(ctx, "pears", event: event)
    [card] = open(ctx).cards
    assert Enum.map(card.choices, & &1.kind) == ~w(allow_once allow_session save_rule deny)
    needs = for %{requires_confirmation: true} = choice <- card.choices, do: choice.kind
    assert needs == ["save_rule"]
    seen = req(ctx, id, "save_rule", %{"expected_rev" => 3})
    answer = &TerminalRequests.answer(ctx.holder, ctx.scope, &1, Map.merge(seen, &2))
    assert answer.("phone", %{}) == {:error, :confirmation_required}

    asked = Map.put(seen, "type", "coding_rule_preview")
    preview = &TerminalRequests.preview(ctx.holder, ctx.scope, &1, asked)
    assert {:ok, %{rule: rule, confirmation_id: proof} = shown} = preview.("phone")
    assert rule["match"] == "Bash(wc -l pears.txt)"
    chosen = {id, seen["choice_id"], seen["digest"]}
    assert {shown.decision_id, shown.choice_id, shown.digest} == chosen

    # The proof is that device's.
    assert answer.("desk", %{"confirmation_id" => proof}) == {:error, :confirmation_required}
    assert {:ok, %{confirmation_id: other}} = preview.("desk")
    assert other != proof
    refute_received {:terminal_request, _, _}
    assert [%{decision_id: ^id}] = open(ctx).cards

    # Another card opens between the two, which moves the row that both name.
    held(ctx, "plums")
    confirmed = Map.merge(seen, %{"confirmation_id" => proof, "expected_rev" => 5})
    answered = answering(ctx, confirmed)
    assert_receive {:terminal_request, ^id, {:answer, given}}
    saved = Enum.find(event["choices"], &(&1["kind"] == "save_rule"))["id"]
    assert given == %{kind: :save_rule, choice: saved, answers: %{}}
    :ok = TerminalRequests.ended(ctx.holder, id, @by_app)
    assert Task.await(answered) == {:ok, %{accepted: true}}
  end

  test "a rule is previewed while its card can be answered, and only for that one", ctx do
    id = held(ctx, "pears", event: ruled("wc -l pears.txt"))
    asked = req(ctx, id, "save_rule")
    preview = &TerminalRequests.preview(ctx.holder, ctx.scope, "phone", Map.merge(asked, &1))
    once = req(ctx, id, "allow_once")["choice_id"]

    for {more, reason} <- [
          {%{"digest" => "another"}, :changed_action},
          {%{"choice_id" => "another"}, :invalid_choice},
          {%{"choice_id" => once}, :invalid_choice},
          {%{"turn_id" => "another"}, :wrong_turn}
        ] do
      assert {more, preview.(more)} == {more, {:error, reason}}

      assert_receive {:telemetry, @event, _,
                      %{state: :preview_refused, decision_id: ^id, reason: ^reason}}
    end

    assert preview.(%{"decision_id" => "another"}) == {:error, :inactive}
    other = %{ctx.scope | owner: "another"}

    assert TerminalRequests.preview(ctx.holder, other, "phone", asked) == {:error, :inactive}

    # It is answered with the one word, and then nothing of it is to be decided.
    answer = answering(ctx, %{asked | "choice_id" => once})
    assert_receive {:terminal_request, ^id, {:answer, %{kind: :allow_once}}}
    assert preview.(%{}) == {:error, :already_resolved}
    :ok = TerminalRequests.unconfirmed(ctx.holder, id)
    assert Task.await(answer) == {:error, :outcome_unknown}
    assert preview.(%{}) == {:error, :already_resolved}
    :ok = TerminalRequests.ended(ctx.holder, id, @by_app)
    assert preview.(%{}) == {:error, :already_resolved}
    refute_received {:telemetry, @event, _, %{state: :answer_refused}}

    plums = held(ctx, "plums", event: ruled("wc -l plums.txt"))
    asked = req(ctx, plums, "save_rule")
    assert :open = TerminalRequests.closing(ctx.holder, plums)

    assert TerminalRequests.preview(ctx.holder, ctx.scope, "phone", asked) ==
             {:error, :already_resolved}

    :ok = stop_supervised(TerminalRequests)
    assert TerminalRequests.preview(ctx.holder, ctx.scope, "phone", asked) == {:error, :inactive}
  end

  test "a card is previewed under its own session alone, not under the owner's other", ctx do
    held(ctx, "pears", event: ruled("wc -l pears.txt"))
    other = TerminalSession.add!(ctx, "7b0c2f1a-0000-4e19-9a52-000000000001")
    asked = req(other, held(other, "plums", event: ruled("wc -l plums.txt")), "save_rule")
    preview = &TerminalRequests.preview(ctx.holder, ctx.scope, "phone", Map.merge(asked, &1))
    assert preview.(%{"task_id" => ctx.task_id}) == {:error, :inactive}
    # It waits all the while, and nothing else was wrong with what was asked.
    assert {:ok, _shown} = preview.(%{})
  end

  # Both are points of the process that asks, and name no session. A holder that is there
  # and gives no reply is another matter than none.
  test "a preview that no holder answers is refused, and a point says why", ctx do
    TelemetryCapture.attach([@event], :emitter)
    asked = %{"task_id" => ctx.task_id, "turn_id" => "t", "decision_id" => "c"}
    mute = start_supervised!({Task, &mute/0})
    :ok = stop_supervised(TerminalRequests)

    for {holder, reason} <- [{mute, :holder_unavailable}, {ctx.holder, :inactive}] do
      assert TerminalRequests.preview(holder, ctx.scope, "phone", asked) == {:error, reason}
      assert_received {:telemetry, @event, %{waited_ms: 0}, %{reason: ^reason} = point}
      assert %{state: :preview_refused, request_id: nil} = point
      refute is_map_key(point, :decision_id)
    end
  end

  # It takes a call, and goes without a reply.
  defp mute do
    receive do
      {:"$gen_call", _from, _request} -> exit(:mute)
    end
  end

  test "an answer is for the card as it was shown, never for the row's revision", ctx do
    id = held(ctx, "pears")
    req = req(ctx, id, "allow_once")
    # Another card opens, which moves the row on.
    held(ctx, "plums")
    refuse = &TerminalRequests.answer(ctx.holder, ctx.scope, "phone", Map.merge(req, &1))

    assert refuse.(%{"digest" => "another"}) == {:error, :changed_action}
    assert refuse.(%{"choice_id" => "another"}) == {:error, :invalid_choice}
    assert refuse.(%{"turn_id" => "another"}) == {:error, :wrong_turn}
    assert refuse.(%{"decision_id" => "another"}) == {:error, :inactive}

    for reason <- [:changed_action, :invalid_choice, :wrong_turn] do
      assert_receive {:telemetry, @event, _, %{state: :answer_refused, reason: ^reason}}
    end

    refute_received {:terminal_request, _, _}
    answer = answering(ctx, req)
    assert_receive {:terminal_request, ^id, {:answer, %{kind: :allow_once}}}
    :ok = TerminalRequests.ended(ctx.holder, id, %{outcome: :allowed, by: :app, reason: nil})
    assert Task.await(answer) == {:ok, %{accepted: true}}
  end

  test "no answer goes to a session whose folder is no longer approved", ctx do
    id = held(ctx, "pears")
    req = req(ctx, id, "allow_once")
    TerminalSession.change!(ctx, "UPDATE coding_project_roots SET approved=0")

    assert TerminalRequests.answer(ctx.holder, ctx.scope, "phone", req) ==
             {:error, :access_required}

    refute_received {:terminal_request, _, _}
    assert_receive {:telemetry, @event, _, %{state: :answer_refused, reason: :access_required}}
  end

  # The terminal answers, and its script goes: what came of it is read next.
  test "a request whose caller hung up takes no answer", ctx do
    id = held(ctx, "pears")
    req = req(ctx, id, "allow_once")
    assert :open = TerminalRequests.closing(ctx.holder, id)
    # The row says that the session needs an answer until it has ended, so it is shown.
    assert [%{decision_id: ^id}] = open(ctx).cards
    assert question(ctx, id) == {:error, :already_resolved}

    assert TerminalRequests.answer(ctx.holder, ctx.scope, "phone", req) ==
             {:error, :already_resolved}

    :ok = TerminalRequests.ended(ctx.holder, id, %{outcome: :denied, by: :terminal, reason: nil})
    assert_receive {:coding_terminal_request, %{state: :ended, outcome: :denied, by: :terminal}}
    assert :gone = TerminalRequests.closing(ctx.holder, id)
  end

  # What becomes of one of two equal requests could be read as the other's.
  test "the same is asked once at a time in a session, by its tool and its input", ctx do
    first = held(ctx, "pears")
    whole = %{request(ctx, "pears") | request_id: "request-again"}
    hold = &TerminalRequests.hold(ctx.holder, &1)
    assert hold.(whole) == {:error, :already_asked}
    # Another card that would read the same says nothing of it.
    assert hold.(%{whole | event: event(%{"command" => "ls"})}) == {:error, :already_asked}
    assert [%{decision_id: ^first}] = open(ctx).cards

    assert {:ok, _} = hold.(%{whole | tool: "Orchard", request_id: "request-tool"})
    more = Map.put(whole.input, "description", "Count the pears")
    assert {:ok, _} = hold.(%{whole | input: more, request_id: "request-input"})
    other = TerminalSession.add!(ctx, "7b0c2f1a-0000-4e19-9a52-000000000001")
    assert {:ok, _} = hold.(%{request(other, "pears") | request_id: "request-other"})

    :ok = TerminalRequests.ended(ctx.holder, first, unanswered(:limit, nil))
    assert {:ok, _} = hold.(whole)
  end

  test "a session has at most eight cards, and all of them 32", ctx do
    first = held(ctx, "pears")

    # One whose answer nothing confirms has its place as long as it waits on.
    answer = answering(ctx, req(ctx, first, "allow_once"))
    assert_receive {:terminal_request, ^first, {:answer, %{kind: :allow_once}}}
    :ok = TerminalRequests.unconfirmed(ctx.holder, first)
    assert Task.await(answer) == {:error, :outcome_unknown}
    assert {:error, :already_asked} = TerminalRequests.hold(ctx.holder, request(ctx, "pears"))

    for n <- 2..8, do: held(ctx, "call-#{n}")
    assert {:error, :session_full} = TerminalRequests.hold(ctx.holder, request(ctx, "call-9"))

    others =
      for n <- 1..3 do
        TerminalSession.add!(ctx, "7b0c2f1a-0000-4e19-9a52-00000000000#{n}")
      end

    for other <- others, n <- 1..8, do: held(other, "call-#{n}")
    last = TerminalSession.add!(ctx, "7b0c2f1a-0000-4e19-9a52-000000000004")
    assert {:error, :full} = TerminalRequests.hold(ctx.holder, request(last, "call-1"))

    # A place is free again once one ends.
    ended = unanswered(:limit, nil)
    :ok = TerminalRequests.ended(ctx.holder, first, ended)
    held(last, "call-1")
  end

  test "what could not be shown whole, or answered here, gets no card", ctx do
    event = event(%{"command" => "wc -l pears.txt"})
    long = %{event | "detail" => String.duplicate("pears ", 6_000)}
    hold = &TerminalRequests.hold(ctx.holder, request(ctx, "pears", &1))
    assert hold.(event: long) == {:error, :too_long_to_show}

    # There is no turn of Fermix's to stop. Nor can one be answered whose field takes no
    # answer, or whose choice says nothing that an answer can be.
    for {kind, more} <- [{"cancel", %{}}, {"allow_always", %{}}, {"save_rule", %{"rule" => %{}}}] do
      choice = Map.merge(%{"id" => "more", "label" => "More", "kind" => kind}, more)
      offered = Map.update!(event, "choices", &[choice | &1])
      assert {kind, hold.(event: offered)} == {kind, {:error, :unsupported_card}}
    end

    mute = [%{"id" => "row", "label" => "Which row?", "options" => []}]
    assert hold.(event: Map.put(event, "fields", mute)) == {:error, :unsupported_card}
    assert hold.(native_turn: nil) == {:error, :no_turn}
    # The owner archived the session since its request came.
    request = request(ctx, "pears")
    TerminalSession.change!(ctx, "UPDATE coding_tasks SET archived=1")
    assert TerminalRequests.hold(ctx.holder, request) == {:error, :archived}
    assert stored(ctx) == []
  end

  # The holder reads all of it later, when other sessions' cards are with it.
  test "a request that is not whole fails its asker, and the holder never hears it", ctx do
    first = held(ctx, "pears")
    whole = request(ctx, "plums")
    unsendable = Map.put(whole.event, "detail", self())

    odd =
      [Map.delete(whole, :since), %{whole | since: "0"}, Map.delete(whole, :native_turn)] ++
        [Map.delete(whole, :tool), %{whole | tool: nil}] ++
        [Map.delete(whole, :input), %{whole | input: "wc -l plums.txt"}] ++
        [%{whole | native_turn: 7}, %{whole | event: unsendable}, %{whole | event: "wc"}] ++
        [%{whole | session: nil}] ++
        for key <- ~w(home owner executor_id task_id thread_id vendor native_id)a,
            do: update_in(whole.session, &Map.delete(&1, key))

    for ask <- odd do
      error = assert_raise ArgumentError, fn -> TerminalRequests.hold(ctx.holder, ask) end
      refute Exception.message(error) =~ "plums"
    end

    assert [%{decision_id: ^first}] = open(ctx).cards
    assert stored(ctx) == [[first, "pending"]]
  end

  test "a request whose connection goes is unanswered, and its card with it", ctx do
    test = self()
    request = request(ctx, "pears")

    asker =
      start_supervised!(
        {Task,
         fn ->
           send(test, {:held, TerminalRequests.hold(ctx.holder, request)})
           receive do: ({:terminal_request, _, _} = told -> send(test, told))
           receive do: (:never -> :ok)
         end},
        restart: :temporary
      )

    assert_receive {:held, {:ok, id}}
    answer = answering(ctx, req(ctx, id, "deny"))
    assert_receive {:terminal_request, ^id, {:answer, %{kind: :deny}}}
    down = WatchedProcess.monitor!(asker)
    Process.exit(asker, :kill)
    assert_receive {:DOWN, ^down, :process, _, _}
    assert Task.await(answer) == {:error, :outcome_unknown}
    assert_receive {:telemetry, @event, _, %{state: :ended, outcome: :unanswered} = point}
    assert %{by: nil, reason: :asker_lost} = point
    assert stored(ctx) == [[id, "expired"]]
  end

  describe "a holder that starts" do
    test "ends what an earlier one left, each told once", ctx do
      pears = held(ctx, "pears")
      plums = held(ctx, "plums")
      :ok = stop_supervised(TerminalRequests)
      assert stored(ctx) == [[pears, "pending"], [plums, "pending"]]
      flush()

      ctx = %{ctx | holder: holder!(ctx)}
      assert stored(ctx) == [[pears, "expired"], [plums, "expired"]]
      assert open(ctx) == @nothing

      for {id, request} <- [{pears, "request-pears"}, {plums, "request-plums"}] do
        assert_receive {:telemetry, @event, _, %{decision_id: ^id, state: :ended} = point}
        assert %{outcome: :unanswered, by: nil, reason: :lost, request_id: ^request} = point
        assert_receive {:coding_terminal_request, %{decision_id: ^id, state: :ended} = told}
        assert %{outcome: :unanswered, by: nil, waiting: false} = told
      end

      # An app that still shows one is told that it is over.
      late = %{"task_id" => ctx.task_id, "turn_id" => "t", "decision_id" => pears}
      late = Map.merge(late, %{"digest" => "d", "choice_id" => "c", "request_id" => "a"})

      assert TerminalRequests.answer(ctx.holder, ctx.scope, "phone", late) ==
               {:error, :already_resolved}
    end

    test "tries again when the store cannot be written, and says so once", ctx do
      pears = held(ctx, "pears")
      :ok = stop_supervised(TerminalRequests)
      TerminalSession.change!(ctx, "ALTER TABLE coding_questions RENAME TO away")

      log =
        capture_log(fn ->
          holder = holder!(ctx)
          assert_receive {:scheduled, first, 60_000}
          send(holder, first)
          assert_receive {:scheduled, second, 60_000}
          TerminalSession.change!(ctx, "ALTER TABLE away RENAME TO coding_questions")
          # One that is not the one waited for does nothing.
          send(holder, first)
          send(holder, second)
          _ = :sys.get_state(holder)
          refute_received {:scheduled, _, _}
        end)

      assert stored(ctx) == [[pears, "expired"]]
      assert [_, _] = String.split(log, "could not be ended")
    end

    test "gives up after thirty tries", ctx do
      :ok = stop_supervised(TerminalRequests)
      TerminalSession.change!(ctx, "ALTER TABLE coding_questions RENAME TO away")

      log =
        capture_log(fn ->
          holder = holder!(ctx)

          for _ <- 1..30 do
            assert_receive {:scheduled, retry, 60_000}
            send(holder, retry)
          end

          _ = :sys.get_state(holder)
          refute_received {:scheduled, _, _}
        end)

      assert log =~ "gave up"
      assert log =~ "stay as they are until Fermix starts again"
    end

    test "has nothing to end where no coding agent is set up", ctx do
      :ok = stop_supervised(TerminalRequests)
      none = Path.join(ctx.folder, "none.db")
      store = {MachineStore, name: nil, path: none, open?: false}
      absent = %{ctx | store: start_supervised!(store, id: :no_store)}
      holder!(absent)
      refute_received {:scheduled, _, _}
    end
  end

  # Until then the session's row says that it needs an answer, whatever an app is told.
  test "an end the store cannot take is told once it is stored, and once", ctx do
    ids = for call <- ["pears", "plums"], do: held(ctx, call)
    waits = held(ctx, "figs")
    [allowed, given_up] = Enum.sort(ids)
    answer = answering(ctx, req(ctx, allowed, "allow_once"))
    assert_receive {:terminal_request, ^allowed, {:answer, %{kind: :allow_once}}}
    # The holder asks the home to read once more for the answer, after it was sent here.
    _ = :sys.get_state(ctx.holder)
    {:ok, _} = Registry.register(ctx.registry, :code_follow, nil)
    no_end!(ctx, "new.state!='answering'")

    capture_log(fn ->
      assert :ok = TerminalRequests.ended(ctx.holder, allowed, @by_app)
      at_limit = unanswered(:limit, nil)
      assert :ok = TerminalRequests.ended(ctx.holder, given_up, at_limit)
    end)

    # The app that answered hears what came of it, and telemetry has both.
    assert Task.await(answer, 10_000) == {:ok, %{accepted: true}}
    assert_receive {:telemetry, @event, _, %{state: :ended, decision_id: ^allowed}}
    assert_receive {:telemetry, @event, _, %{state: :ended, decision_id: ^given_up}}
    refute_received {:coding_terminal_request, %{state: :ended}}
    refute_received :reconcile

    # The first try can write one of the two, which is told then and not again.
    assert_receive {:scheduled, first_try, 60_000}
    no_end!(ctx, "new.decision_id='#{given_up}'")
    send(ctx.holder, first_try)
    assert_receive {:scheduled, second_try, 60_000}
    task = ctx.task_id
    executor = ctx.scope.executor_id
    assert_received {:coding_terminal_request, %{state: :ended} = told}
    assert %{decision_id: ^allowed, outcome: :allowed, by: :app, waiting: true} = told
    assert %{task_id: ^task, turn_id: <<_, _::binary>>, executor_id: ^executor} = told
    assert_received :reconcile
    refute_received {:coding_terminal_request, %{state: :ended}}

    TerminalSession.change!(ctx, "DROP TRIGGER no_end")
    send(ctx.holder, second_try)
    _ = :sys.get_state(ctx.holder)
    assert_received {:coding_terminal_request, %{state: :ended} = told}
    assert %{decision_id: ^given_up, outcome: :unanswered, by: nil} = told
    assert_received :reconcile
    left = %{allowed => "resolved", given_up => "expired", waits => "pending"}
    assert Map.new(stored(ctx), &List.to_tuple/1) == left

    refute_received {:coding_terminal_request, %{state: :ended}}
    refute_received {:telemetry, @event, _, %{state: :ended}}
    refute_received {:scheduled, _, _}
  end

  defp no_end!(ctx, where) do
    TerminalSession.change!(ctx, """
    DROP TRIGGER IF EXISTS no_end;
    CREATE TRIGGER no_end BEFORE UPDATE OF state ON coding_questions WHEN #{where}
      BEGIN SELECT RAISE(ABORT,'no room'); END;
    """)
  end

  # The holder's store, which hears of the cards as well. What the holder sends to this one
  # process comes in the order it sent it, so an end that is told before it is written is
  # read here before it is.
  defmodule StoreThatListens do
    use GenServer

    def start_link(ctx), do: GenServer.start_link(__MODULE__, ctx)

    @impl true
    def init(ctx) do
      :ok = TerminalRequests.listen(ctx.scope, registry: ctx.registry)
      {:ok, ctx}
    end

    @impl true
    def handle_call(asked, _from, ctx),
      do: {:reply, GenServer.call(ctx.store, asked, :infinity), ctx}

    @impl true
    def handle_info({:coding_terminal_request, %{state: :ended, decision_id: id}}, ctx) do
      sql = "SELECT state,denied_call FROM coding_questions WHERE decision_id=?"
      send(ctx.test, {:read_as_told, id, TerminalSession.read(ctx, sql, [id])})
      {:noreply, ctx}
    end

    def handle_info({:coding_terminal_request, _}, ctx), do: {:noreply, ctx}
  end

  test "who hears that a card ended finds its row ended", ctx do
    :ok = stop_supervised(TerminalRequests)
    listens = start_supervised!({StoreThatListens, Map.put(ctx, :test, self())})
    ctx = %{ctx | holder: holder!(%{ctx | store: listens})}

    by_terminal = held(ctx, "pears")
    ended = %{outcome: :denied, by: :terminal, reason: nil}
    :ok = TerminalRequests.ended(ctx.holder, by_terminal, ended)
    assert_receive {:read_as_told, ^by_terminal, {:ok, [["resolved", nil]]}}

    # The same of one that an app answered, and of one that the sweep wrote, each with the
    # call that the app denied.
    by_app = held(ctx, "plums")
    answer = answering(ctx, req(ctx, by_app, "deny"))
    assert_receive {:terminal_request, ^by_app, _}
    denied = %{outcome: :denied, by: :app, reason: nil, call: "call-plums"}
    :ok = TerminalRequests.ended(ctx.holder, by_app, denied)
    assert {:ok, _} = Task.await(answer, 10_000)
    assert_receive {:read_as_told, ^by_app, {:ok, [["resolved", "call-plums"]]}}

    late = held(ctx, "figs")
    no_end!(ctx, "new.state='expired'")
    unsure = Map.put(unanswered(:unconfirmed, :deny), :call, "call-figs")
    capture_log(fn -> :ok = TerminalRequests.ended(ctx.holder, late, unsure) end)
    assert_receive {:scheduled, sweep, 60_000}
    TerminalSession.change!(ctx, "DROP TRIGGER no_end")
    send(ctx.holder, sweep)
    assert_receive {:read_as_told, ^late, {:ok, [["expired", "call-figs"]]}}
    refute_received {:read_as_told, _, _}
  end

  test "nothing is held where Code is off, and no holder is no answer", ctx do
    off = [store: ctx.store, enabled?: fn -> false end]
    assert {:error, :coding_off} = TerminalRequests.session("claude", ctx.native_id, off)

    request = request(ctx, "pears")
    :ok = stop_supervised(TerminalRequests)
    assert {:error, :holder_unavailable} = TerminalRequests.hold(ctx.holder, request)
    assert {:error, :holder_unavailable} = TerminalRequests.open(ctx.holder, ctx.scope, "any")
    assert {:error, :expired_decision} = question(ctx, "any")
    assert :gone = TerminalRequests.closing(ctx.holder, "any")
    assert :ok = TerminalRequests.unconfirmed(ctx.holder, "any")
    ended = unanswered(:limit, nil)
    assert :ok = TerminalRequests.ended(ctx.holder, "any", ended)
    late = %{"turn_id" => "t", "decision_id" => "c", "request_id" => "a"}
    late = Map.put(late, "task_id", ctx.task_id)
    assert {:error, :inactive} = TerminalRequests.answer(ctx.holder, ctx.scope, "phone", late)
  end

  # A crash report or `:sys.get_status/1` shows no command of the owner's.
  test "what is asked is in no status of its process", ctx do
    id = held(ctx, "pears")
    status = fn -> inspect(:sys.get_status(ctx.holder), limit: :infinity) end
    refute status.() =~ "pears"

    # Nor does one whose end the store has yet to take, of which no more is kept than it
    # takes to end it there and to say so.
    TerminalSession.change!(ctx, "ALTER TABLE coding_questions RENAME TO away")
    of_the_session = [ctx.native_id, ctx.folder, ctx.path]
    :ok = TerminalRequests.ended(ctx.holder, id, @by_app)
    kept = inspect(:sys.get_state(ctx.holder), limit: :infinity)
    for word <- ["pears" | of_the_session], do: refute(kept =~ word, word)
    assert kept =~ id

    for word <- ["pears", ~s("home1"), ~s("owner"), ctx.scope.executor_id | of_the_session],
        do: refute(status.() =~ word, word)

    assert status.() =~ id
  end

  defp flush do
    receive do
      _ -> flush()
    after
      0 -> :ok
    end
  end
end
