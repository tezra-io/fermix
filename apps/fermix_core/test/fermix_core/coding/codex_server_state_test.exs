defmodule FermixCore.Coding.CodexServerStateTest do
  @moduledoc """
  What follows from what Codex's shared server says. The recordings are of Codex 0.180.0
  with real terminals and a scripted model, less what nothing here reads, and with invented
  IDs and words (`test/fixtures/codex_server`). Each has both sides of a program that
  listened in. A test plays what the server said of itself, and answers each call that the
  state makes with the reply recorded for it, or with one of the same form.
  """
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.CodexServerState

  @fixtures Path.expand("../../fixtures/codex_server", __DIR__)
  @recorded ~w(command_denied change_denied helper_allowed question_at_rest question_at_work
               question_in_terminal)
  for name <- @recorded, do: @external_resource(Path.join(@fixtures, name <> ".jsonl"))

  @lines Map.new(@recorded, fn name ->
           lines = @fixtures |> Path.join(name <> ".jsonl") |> File.stream!()
           {name, Enum.map(lines, &Jason.decode!/1)}
         end)

  @thread "thread-orchard"
  @helper "thread-quince"
  @session %{task_id: "task-1", cwd: "/orchard/shelf"}
  @command "item/commandExecution/requestApproval"
  @wood "Should the shelf be pine or oak?"
  @by_app %{outcome: :allowed, by: :app, reason: nil}
  @by_terminal %{outcome: :allowed, by: :terminal, reason: nil}

  # --- a server and a holder of the test's own --------------------------------------

  # `done` is what the state wanted done, in order, and `replies` what the server answers.
  defp world(opts \\ []) do
    {recording, opts} = Keyword.pop(opts, :recording)

    %{
      state: CodexServerState.new("/orchard"),
      now: 1_000,
      done: [],
      cards: 0,
      replies: recorded(@lines[recording] || []),
      # The threads the state let go of.
      left: MapSet.new(),
      sessions: %{@thread => {:ok, @session}},
      hold: fn _ask -> :ok end
    }
    |> Map.merge(Map.new(opts))
  end

  # The replies of a recording, by the call they are to.
  defp recorded(lines) do
    asked =
      for %{"from" => "us", "m" => %{"id" => id, "method" => method} = m} <- lines,
          into: %{},
          do: {id, {method, m["params"]["threadId"]}}

    for %{"from" => "server", "m" => %{"id" => id} = m} <- lines,
        not is_map_key(m, "method"),
        into: %{},
        do: {asked[id], Map.take(m, ["result", "error"])}
  end

  defp opened(world), do: act(world, CodexServerState.opened(world.state))

  # Everything the server said unasked, or the part of it that `which?` takes.
  defp played(world, name, which? \\ fn _said -> true end) do
    said = for %{"from" => "server", "m" => %{"method" => _} = m} <- @lines[name], do: m
    said |> Enum.filter(which?) |> Enum.reduce(world, &heard(&2, &1))
  end

  # The part of a recording up to the first message of `method`, and what comes after it.
  defp parted(name, method) do
    said = for %{"from" => "server", "m" => %{"method" => _} = m} <- @lines[name], do: m
    {before, [found | later]} = Enum.split_while(said, &(&1["method"] != method))
    {before ++ [found], later}
  end

  defp heard(world, said) when is_list(said), do: Enum.reduce(said, world, &heard(&2, &1))

  # A program that let go of a thread is told of its status alone.
  defp heard(world, said) do
    unheard? =
      said["method"] != "thread/status/changed" and said["params"]["threadId"] in world.left

    if unheard?,
      do: world,
      else: act(world, CodexServerState.heard(world.state, said, world.now))
  end

  defp look(world), do: act(world, CodexServerState.look(world.state, world.now))

  defp timer(world, name) do
    assert Enum.any?(world.done, &match?({:timer, ^name, _ms}, &1))
    act(world, CodexServerState.timer(world.state, name, world.now))
  end

  # The owner's choice of `kind` on a card, in an app.
  defp answered(world, card, kind, answers \\ %{}) do
    {_key, ask} = Enum.at(holds(world), String.to_integer(String.trim_leading(card, "card-")) - 1)
    choice = Enum.find(ask.event["choices"], &(&1["kind"] == Atom.to_string(kind)))
    answer = %{kind: kind, choice: choice["id"], answers: answers}
    act(world, CodexServerState.answered(world.state, card, answer, world.now))
  end

  # Does what the state wants, as the process does, each after what was asked before.
  defp act(world, {state, actions}), do: run(%{world | state: state}, actions)

  defp run(world, []), do: world

  defp run(world, [action | rest]) do
    world = %{world | done: world.done ++ [action]}

    case done(world, action) do
      {world, {state, more}} -> run(%{world | state: state}, rest ++ more)
      world -> run(world, rest)
    end
  end

  defp done(world, {:send, %{"id" => id, "method" => method, "params" => params}}) do
    world = %{world | left: left(world.left, method, params["threadId"])}

    case reply(world.replies, method, params) do
      :none -> world
      reply -> {world, CodexServerState.heard(world.state, Map.put(reply, "id", id), world.now)}
    end
  end

  defp done(world, {:session, id}) do
    said = Map.get(world.sessions, id, {:error, :unknown_session})
    {world, CodexServerState.session(world.state, id, said)}
  end

  defp done(world, {:hold, key, ask}) do
    case world.hold.(ask) do
      :ok ->
        card = "card-#{world.cards + 1}"
        world = %{world | cards: world.cards + 1}
        {world, CodexServerState.held(world.state, key, {:ok, card})}

      {:error, _} = refused ->
        {world, CodexServerState.held(world.state, key, refused)}
    end
  end

  defp done(world, _told), do: world

  defp left(left, "thread/unsubscribe", thread), do: MapSet.put(left, thread)
  defp left(left, "thread/resume", thread), do: MapSet.delete(left, thread)
  defp left(left, _method, _thread), do: left

  defp reply(replies, method, params) do
    case Map.get(replies, {method, params["threadId"]}) || usual(method, params) do
      reply when is_function(reply, 1) -> reply.(params)
      reply -> reply
    end
  end

  defp usual("thread/loaded/list", _params), do: page([])
  defp usual("thread/items/list", _params), do: page([said("said-1", "turn-1", "Count them")])
  defp usual("thread/read", %{"threadId" => id}), do: %{"result" => %{"thread" => thread(id)}}
  defp usual(_any, _params), do: %{"result" => %{}}

  defp page(data, next \\ nil), do: %{"result" => %{"data" => data, "nextCursor" => next}}

  defp thread(id, more \\ %{}) do
    known = %{"id" => id, "parentThreadId" => nil, "ephemeral" => false, "agentNickname" => nil}
    known |> Map.put("status", %{"type" => "idle"}) |> Map.merge(more)
  end

  # --- what the server says, in the form of the recordings --------------------------

  defp note(method, params), do: %{"method" => method, "params" => params}

  defp status(thread, type) do
    note("thread/status/changed", %{"threadId" => thread, "status" => %{"type" => type}})
  end

  defp started(id, more \\ %{}), do: note("thread/started", %{"thread" => thread(id, more)})

  defp asks(id, more \\ %{}) do
    params = %{
      "kind" => "command",
      "threadId" => @thread,
      "turnId" => "turn-2",
      "itemId" => "c1",
      "command" => "wc -l rows.txt",
      "cwd" => "/orchard/shelf",
      "availableDecisions" => ["accept", "cancel"]
    }

    %{"id" => id, "method" => @command, "params" => Map.merge(params, more)}
  end

  defp resolved(id, thread \\ @thread),
    do: note("serverRequest/resolved", %{"threadId" => thread, "requestId" => id})

  defp completed(item, thread \\ @thread, turn \\ "turn-2") do
    note("item/completed", %{"threadId" => thread, "turnId" => turn, "item" => item})
  end

  defp turn_over(status, thread \\ @thread, turn \\ "turn-2") do
    note("turn/completed", %{"threadId" => thread, "turn" => %{"id" => turn, "status" => status}})
  end

  defp said(id, turn, text) do
    content = [%{"type" => "text", "text" => text, "text_elements" => []}]
    %{"turnId" => turn, "item" => %{"type" => "userMessage", "id" => id, "content" => content}}
  end

  defp question(id, turn, titles \\ [@wood]) do
    asked = for title <- titles, do: %{"title" => title, "options" => ["Pine", "Oak"]}
    item = %{"type" => "agentMessage", "id" => id, "text" => "?", "delivery" => "async"}
    %{"turnId" => turn, "item" => Map.put(item, "questions", asked)}
  end

  # The owner's answer to a part of a question, as Codex's terminal writes it.
  defp reply_to(id, part, answer) do
    place = Jason.encode!(["request_user_input_async", id, part])
    entry = %{"question" => @wood, "answer" => answer, "questionItemId" => place}

    "<send_user_message_question_reply>\n#{Jason.encode!([entry])}\n" <>
      "</send_user_message_question_reply>"
  end

  # A session of the owner's at work, and followed.
  defp at_work(opts \\ []) do
    opts |> world() |> opened() |> heard([started(@thread), status(@thread, "active")])
  end

  # --- what came of it --------------------------------------------------------------

  defp holds(world), do: for({:hold, key, ask} <- world.done, do: {key, ask})
  defp endings(world), do: for({:ended, card, ending} <- world.done, do: {card, ending})
  defp logs(world), do: for({:log, what} <- world.done, do: what)
  defp points(world), do: for({:point, point} <- world.done, do: point)

  defp calls(world, method) do
    for {:send, %{"method" => ^method, "params" => params}} <- world.done, do: params
  end

  defp results(world), do: for({:send, %{"result" => _} = sent} <- world.done, do: sent)
  defp threads(calls), do: Enum.map(calls, & &1["threadId"])

  describe "a real terminal's session" do
    test "asks to run a command, which the person there refuses" do
      world = [recording: "command_denied"] |> world() |> opened() |> played("command_denied")
      assert [{{:request, @thread, 0}, ask}] = holds(world)
      assert {ask.tool, ask.native_turn, ask.session} == {@command, "turn-1", @session}
      assert ask.input["request"] == 0
      assert ask.event["detail"] =~ "touch /orchard/made/made-by-hand"
      assert ask.event["detail"] =~ "Reason: May I make the file?"
      assert endings(world) == [{"card-1", %{@by_terminal | outcome: :denied}}]
      # The holder takes no answer from the moment the terminal has given one.
      assert {:closing, "card-1"} in world.done
      assert results(world) == []
      # Codex names each session in a thread of its own, which is none of the owner's.
      assert threads(calls(world, "thread/resume")) == [@thread]
      assert threads(calls(world, "thread/unsubscribe")) == [@thread]
      assert for({:session, id} <- world.done, uniq: true, do: id) == [@thread]
    end

    test "asks to change a file, and the card has the change" do
      world = [recording: "change_denied"] |> world() |> opened() |> played("change_denied")
      assert [{{:request, @thread, 0}, ask}] = holds(world)
      assert ask.event["title"] == "Create note.txt"
      assert ask.event["detail"] =~ "a first line"
      assert endings(world) == [{"card-1", %{@by_terminal | outcome: :denied}}]
    end

    # The session itself is at rest meanwhile, and the server sends the request twice.
    test "has a helper that asks, whose card stands in the session and names it" do
      world = [recording: "helper_allowed"] |> world() |> opened() |> played("helper_allowed")
      assert [{{:request, @helper, 0}, ask}] = holds(world)
      assert ask.session == @session
      assert ask.native_turn == "turn-1"
      assert ask.event["detail"] =~ ~r/\AAsked by the helper Quince\.\n\n/
      assert endings(world) == [{"card-1", @by_terminal}]
      assert threads(calls(world, "thread/resume")) == [@thread, @helper]
      # The server had this connection follow another thread's helper too, unasked.
      let_go = threads(calls(world, "thread/unsubscribe"))
      assert Enum.sort(let_go) == Enum.sort([@thread, @helper, "thread-title-helper"])
    end

    # The same message of the owner's, whoever sent it: another program did here.
    test "asks at rest what the owner's next message answers, and then asks again" do
      back = page([question("c1", "turn-9"), said("said-1", "turn-9", "asklater")])
      replies = recorded(@lines["question_at_rest"])
      replies = Map.put(replies, {"thread/items/list", @thread}, once(back))
      world = [replies: replies] |> world() |> opened() |> played("question_at_rest")
      assert [{{:question, @thread, "c1"}, first}, {{:question, @thread, "c1"}, _}] = holds(world)
      assert {first.tool, first.native_turn} == {"question", "turn-9"}
      assert [%{"label" => @wood}] = first.event["fields"]
      assert endings(world) == [{"card-1", @by_terminal}]
    end

    test "asks at rest what the person answers there" do
      back = page([question("c1", "turn-9"), said("said-1", "turn-9", "asklater")])
      replies = recorded(@lines["question_in_terminal"])
      replies = Map.put(replies, {"thread/items/list", @thread}, once(back))
      world = [replies: replies] |> world() |> opened() |> played("question_in_terminal")
      assert [_one] = holds(world)
      assert endings(world) == [{"card-1", @by_terminal}]
      # It was at work twice, and followed for that long alone.
      assert threads(calls(world, "thread/resume")) == [@thread, @thread]
      assert threads(calls(world, "thread/unsubscribe")) == [@thread, @thread]
    end

    # The answer goes into the turn, which the recorded server took, and comes back as a
    # message once the running command is over.
    test "asks at work what an app answers" do
      {before, later} = parted("question_at_work", "item/completed")
      {before, [_command_over | _] = later} = {Enum.drop(before, -1), [List.last(before) | later]}
      world = [recording: "question_at_work"] |> world() |> opened() |> heard(before)
      assert [{{:question, @thread, "c1"}, ask}] = holds(world)
      assert ask.native_turn == "turn-1"
      steered = {"turn/steer", @thread}
      assert %{"result" => %{"turnId" => "turn-1"}} = world.replies[steered]
      world = world |> answered("card-1", :submit, %{"1" => "Oak"}) |> heard(later)

      assert calls(world, "turn/steer") == [
               %{
                 "threadId" => @thread,
                 "expectedTurnId" => "turn-1",
                 "input" => [%{"type" => "text", "text" => reply_to("c1", 0, "Oak")}]
               }
             ]

      assert calls(world, "turn/start") == []
      assert endings(world) == [{"card-1", @by_app}]
      assert [_one] = holds(world)
    end
  end

  # One reply, and then the usual one: the owner's last message was answered.
  defp once(reply) do
    given = :counters.new(1, [])

    fn params ->
      :counters.add(given, 1, 1)
      if :counters.get(given, 1) == 1, do: reply, else: usual("thread/items/list", params)
    end
  end

  describe "an app's answer to a request" do
    test "is the reply to it, and the card ends as it said once the server says so" do
      for {kind, sent, outcome} <- [
            {:allow_once, "accept", :allowed},
            {:deny, "decline", :denied}
          ] do
        world = at_work() |> heard(asks(7)) |> answered("card-1", kind)
        assert results(world) == [%{"id" => 7, "result" => %{"decision" => sent}}]
        assert endings(world) == []
        world = heard(world, resolved(7))
        assert endings(world) == [{"card-1", %{@by_app | outcome: outcome}}]
        # What the step then says changes nothing.
        later = heard(world, completed(%{"type" => "commandExecution", "id" => "c1"}))
        assert endings(later) == endings(world)
      end
    end

    test "is a no where it saves a rule against what is asked" do
      rule = %{"host" => "pantry.example", "action" => "deny"}
      bar = %{"applyNetworkPolicyAmendment" => %{"network_policy_amendment" => rule}}
      world = at_work() |> heard(asks(7, %{"availableDecisions" => ["accept", bar]}))
      world = world |> answered("card-1", :save_rule) |> heard(resolved(7))
      assert results(world) == [%{"id" => 7, "result" => %{"decision" => bar}}]
      assert endings(world) == [{"card-1", %{@by_app | outcome: :denied}}]
    end

    test "is unconfirmed after ten seconds, and the card still ends as it said" do
      world = at_work() |> heard(asks(7)) |> answered("card-1", :allow_once)
      confirm = {:confirm, {:request, @thread, 7}}
      assert {:timer, confirm, 10_000} in world.done
      world = timer(world, confirm)
      assert List.last(world.done) == {:unconfirmed, "card-1"}
      world = heard(world, resolved(7))
      assert endings(world) == [{"card-1", @by_app}]
      # A time that is up once the card has ended says nothing.
      assert timer(world, confirm).done == world.done
    end

    test "counts no more once the terminal has given one" do
      world = at_work() |> heard([asks(7), resolved(7)]) |> answered("card-1", :allow_once)
      assert results(world) == []
      world = timer(world, {:closing, {:request, @thread, 7}})
      assert endings(world) == [{"card-1", @by_terminal}]
    end

    test "that the card does not offer is not given, and the terminal alone asks on" do
      world = at_work() |> heard(asks(7))
      answer = %{kind: :allow_once, choice: "another", answers: %{}}
      world = act(world, CodexServerState.answered(world.state, "card-1", answer, world.now))
      assert results(world) == []
      unusable = %{outcome: :unanswered, by: nil, reason: :answer_unusable, given: nil}
      assert endings(world) == [{"card-1", unusable}]
      assert {:unusable, :allow_once} in logs(world)
      world = world |> heard(asks(7)) |> look()
      assert [_one] = holds(world)
    end
  end

  describe "what the terminal decided" do
    test "is a no where the step is declined or the turn is stopped, and a yes else" do
      step = &completed(%{"type" => "commandExecution", "id" => &1, "status" => &2})

      for {said, outcome} <- [
            {step.("c1", "declined"), :denied},
            {step.("c1", "completed"), :allowed},
            {turn_over("interrupted"), :denied},
            {turn_over("completed"), :allowed}
          ] do
        world = at_work() |> heard([asks(7), resolved(7)])
        assert endings(world) == []
        world = heard(world, [step.("another", "declined"), said])
        assert endings(world) == [{"card-1", %{@by_terminal | outcome: outcome}}]
      end
    end

    test "is waited for a second at most, and the session is followed until then" do
      world = at_work() |> heard([asks(7), resolved(7), status(@thread, "idle")])
      closing = {:closing, {:request, @thread, 7}}
      assert {:timer, closing, 1_000} in world.done
      assert calls(world, "thread/unsubscribe") == []
      world = timer(world, closing)
      assert endings(world) == [{"card-1", @by_terminal}]
      assert threads(calls(world, "thread/unsubscribe")) == [@thread]
    end

    # Codex resolves what a turn asked before it ends the turn. Should it once not, the
    # card does not wait for ever.
    test "is unknown where the turn ends, or rests for long, with nothing said of it" do
      over = %{outcome: :unanswered, by: nil, reason: :call_over, given: nil}
      world = at_work() |> heard([asks(7), status(@thread, "idle"), turn_over("completed")])
      assert endings(world) == [{"card-1", over}]

      world = at_work() |> heard([asks(7), status(@thread, "idle")]) |> look()
      assert endings(world) == []
      world = look(world)
      assert endings(world) == [{"card-1", over}]
      assert threads(calls(world, "thread/unsubscribe")) == [@thread]
    end
  end

  describe "a request without a card" do
    test "is never answered, and its kind is logged once" do
      call = %{"threadId" => @thread, "turnId" => "turn-2", "itemId" => "c1", "tool" => "count"}
      tool = &%{"id" => &1, "method" => "item/tool/call", "params" => call}
      of_none = %{"id" => 9, "method" => "account/refresh", "params" => %{"reason" => "late"}}
      world = at_work() |> heard([tool.(7), tool.(8), of_none, of_none]) |> look()
      assert {results(world), holds(world)} == {[], []}
      assert logs(world) == [{:unshown, "item/tool/call"}, {:unshown, "account/refresh"}]
      assert [%{state: :asked}, one, %{state: :asked}, _] = points(world)

      assert %{state: :ended, outcome: :no_card, reason: :unsupported_decision, vendor: "codex"} =
               one
    end

    test "of a session that is not the owner's to answer leaves nothing behind" do
      world = world(sessions: %{@thread => {:error, :not_approved}})
      world = world |> opened() |> heard([started(@thread), status(@thread, "active")])
      world = heard(world, asks(7, %{"command" => "count the plums"}))
      assert {results(world), holds(world), logs(world), points(world)} == {[], [], [], []}
      assert calls(world, "thread/resume") == []
      # The server had it follow the thread, unasked.
      assert threads(calls(world, "thread/unsubscribe")) == [@thread]
      refute inspect(world.state) =~ "plums"
    end

    test "is tried again at each look while that can help, and never else" do
      for {reason, tries} <- [
            no_turn: 3,
            session_full: 3,
            full: 3,
            holder_unavailable: 3,
            too_long_to_show: 1,
            unsupported_card: 1
          ] do
        world = at_work(hold: fn _ask -> {:error, reason} end) |> heard(asks(7))
        world = world |> heard(asks(7)) |> look() |> look()
        assert {reason, length(holds(world))} == {reason, tries}
        world = heard(world, resolved(7))
        # It is told once, with the last reason.
        assert [%{state: :asked}, %{state: :ended, outcome: :no_card, reason: ^reason}] =
                 points(world)

        assert logs(world) == [{:no_card, reason}]
        assert endings(world) == []
      end
    end

    test "is told a store's fault by its name" do
      fault = {:error, {:store_unavailable, :timeout}}
      world = at_work(hold: fn _ask -> fault end) |> heard([asks(7), resolved(7)])
      assert [_asked, %{reason: :store_unavailable}] = points(world)
    end

    test "whose session changed hands meanwhile is that session's no more" do
      world = at_work(hold: fn _ask -> {:error, :archived} end) |> heard(asks(7))
      assert [_one] = holds(world)
      assert threads(calls(world, "thread/unsubscribe")) == [@thread]
    end
  end

  describe "a question that holds nothing" do
    defp open_question(opts \\ []) do
      back = page([question("q1", "turn-2"), said("said-1", "turn-2", "Build a shelf")])
      replies = Map.merge(%{{"thread/items/list", @thread} => back}, opts[:replies] || %{})
      world(replies: replies) |> opened() |> heard(started(@thread))
    end

    test "is answered by the next turn in a session at rest" do
      world = open_question() |> answered("card-1", :submit, %{"1" => "Oak"})
      input = [%{"type" => "text", "text" => reply_to("q1", 0, "Oak")}]
      assert calls(world, "turn/start") == [%{"threadId" => @thread, "input" => input}]
      assert endings(world) == [{"card-1", @by_app}]

      # Its message comes back, now or when the items are read again, and is known.
      message = said("said-2", "turn-3", reply_to("q1", 0, "Oak"))
      again = page([message, question("q1", "turn-2"), said("said-1", "turn-2", "Build a shelf")])
      world = put_in(world.replies[{"thread/items/list", @thread}], again)
      world = heard(world, [status(@thread, "active"), completed(message["item"])])
      assert [_one] = holds(world)
      assert [_one] = endings(world)
    end

    test "goes as a turn of its own where the turn it was for has ended" do
      refused = &%{"error" => %{"code" => -32_600, "message" => &1}}

      for why <- [
            "expected active turn id `turn-2` but found `turn-3`",
            "no active turn to steer"
          ] do
        world = open_question(replies: %{{"turn/steer", @thread} => refused.(why)})
        world = heard(world, [status(@thread, "active")])
        world = answered(world, "card-1", :submit, %{"1" => "Oak"})
        assert [%{"expectedTurnId" => "turn-2"}] = calls(world, "turn/steer")
        assert [%{"threadId" => @thread}] = calls(world, "turn/start")
        assert endings(world) == [{"card-1", @by_app}]
      end
    end

    test "ends unanswered where Codex takes the answer neither way" do
      refused = %{"error" => %{"code" => -32_600, "message" => "expected active turn id"}}
      replies = %{{"turn/steer", @thread} => refused, {"turn/start", @thread} => refused}
      world = open_question(replies: replies) |> heard([status(@thread, "active")])
      world = answered(world, "card-1", :submit, %{"1" => "Oak"})
      assert {length(calls(world, "turn/steer")), length(calls(world, "turn/start"))} == {1, 1}
      none = %{outcome: :unanswered, by: nil, reason: :answer_refused, given: nil}
      assert endings(world) == [{"card-1", none}]
      assert :refused in logs(world)
    end

    test "has a card for each message, and the message sent for one ends that one alone" do
      two = [question("q2", "turn-2", ["Which wall?"]), question("q1", "turn-2")]
      back = page(two ++ [said("said-1", "turn-2", "Build a shelf")])
      # Its reply never comes, its message does.
      silent = fn _params -> :none end
      replies = %{{"thread/items/list", @thread} => back, {"turn/start", @thread} => silent}
      world = world(replies: replies) |> opened() |> heard(started(@thread))
      # The oldest first.
      assert [{{_, _, "q1"}, _}, {{_, _, "q2"}, _}] = holds(world)
      world = answered(world, "card-2", :submit, %{"1" => "Left"})
      assert endings(world) == []
      world = heard(world, status(@thread, "active"))
      world = heard(world, completed(said("said-2", "turn-3", reply_to("q2", 0, "Left"))["item"]))
      assert endings(world) == [{"card-2", @by_app}]
      # One typed in the terminal ends what is left.
      world = heard(world, completed(said("said-3", "turn-3", "Oak")["item"]))
      assert [_, {"card-1", @by_terminal}] = endings(world)
    end

    # The terminal answers each part with a message of its own.
    test "is over once each part of it is answered there, and the others still wait" do
      two = [question("q2", "turn-2"), question("q1", "turn-2", [@wood, "Which wall?"])]
      back = page(two ++ [said("said-1", "turn-2", "Build a shelf")])
      world = world(replies: %{{"thread/items/list", @thread} => back}) |> opened()
      world = world |> heard(started(@thread)) |> heard(status(@thread, "active"))
      answer = &completed(said("said-2", "turn-2", reply_to("q1", &1, "Oak"))["item"])
      # A part that it does not have answers none.
      world = heard(world, [answer.(0), answer.(0), answer.(7)])
      assert endings(world) == []
      assert endings(heard(world, answer.(1))) == [{"card-1", @by_terminal}]

      # So it is where the items are read back: an answer is no message to stop at.
      newer = for part <- [1, 0], do: said("said-#{part}", "turn-3", reply_to("q1", part, "Oak"))
      back = page(newer ++ two ++ [said("said-1", "turn-2", "Build a shelf")])
      world = world(replies: %{{"thread/items/list", @thread} => back}) |> opened()
      assert [{{_, _, "q2"}, _}] = holds(heard(world, started(@thread)))
    end

    test "is not asked again by a page that was asked for before its answer" do
      later = fn _params -> :none end
      asked = completed(question("q1", "turn-2")["item"])
      world = at_work(replies: %{{"thread/items/list", @thread} => later}) |> heard(asked)
      [id] = for {:send, %{"method" => "thread/items/list", "id" => id}} <- world.done, do: id
      world = answered(world, "card-1", :submit, %{"1" => "Oak"})
      assert endings(world) == [{"card-1", @by_app}]
      old = page([question("q1", "turn-2"), said("said-1", "turn-2", "Build a shelf")])
      assert [_one] = holds(heard(world, Map.put(old, "id", id)))
    end

    test "is over once the owner has written, whatever a page says that was asked for before" do
      later = fn _params -> :none end
      world = at_work(replies: %{{"thread/items/list", @thread} => later})
      [id] = for {:send, %{"method" => "thread/items/list", "id" => id}} <- world.done, do: id
      world = heard(world, completed(said("said-2", "turn-2", "Oak")["item"]))
      old = page([question("q1", "turn-1"), said("said-1", "turn-1", "Build a shelf")])
      world = heard(world, Map.put(old, "id", id))
      assert holds(world) == []
      # So it is read again.
      assert length(calls(world, "thread/items/list")) == 2
    end

    test "is looked for back to the owner's last message, on ten pages at most" do
      none = %{"turnId" => "turn-2", "item" => %{"type" => "reasoning", "id" => "r1"}}
      deep = fn params -> page([none], "after-" <> (params["cursor"] || "start")) end
      world = world(replies: %{{"thread/items/list", @thread} => deep})
      world = world |> opened() |> heard(started(@thread))
      read = calls(world, "thread/items/list")
      assert length(read) == 10
      assert Enum.map(read, & &1["cursor"]) |> Enum.take(2) == [nil, "after-start"]
      assert Enum.all?(read, &(&1["limit"] == 20 and &1["sortDirection"] == "desc"))

      older = page([said("said-2", "turn-2", "Thank you"), question("q1", "turn-1")])
      world = world(replies: %{{"thread/items/list", @thread} => older})
      assert holds(world |> opened() |> heard(started(@thread))) == []
    end

    test "ends unanswered once the session is unloaded" do
      none = %{outcome: :unanswered, by: nil, reason: :session_closed, given: nil}

      for over <- [
            status(@thread, "notLoaded"),
            note("thread/closed", %{"threadId" => @thread})
          ] do
        world = heard(open_question(), over)
        assert endings(world) == [{"card-1", none}]
        assert CodexServerState.printable(world.state).threads == 0
      end
    end

    test "of a helper is none the owner is asked" do
      world = at_work()
      helper = started(@helper, %{"parentThreadId" => @thread})
      asked = completed(question("q1", "turn-5")["item"], @helper, "turn-5")
      assert holds(heard(world, [helper, status(@helper, "active"), asked])) == []
    end
  end

  describe "a thread" do
    test "is asked of again while the answer can change, and followed once it is the owner's" do
      world = world(sessions: %{}) |> opened() |> heard(started(@thread))
      world = heard(world, status(@thread, "active"))
      asked = fn world -> length(for {:session, @thread} <- world.done, do: 1) end
      before = asked.(world)
      world = look(world)
      assert asked.(world) == before + 1
      assert calls(world, "thread/resume") == []
      world = look(%{world | sessions: %{@thread => {:ok, @session}}})
      assert threads(calls(world, "thread/resume")) == [@thread]
      # From then on only a turn that begins asks it again.
      assert asked.(look(world)) == asked.(world)
    end

    test "stays the owner's through a store that cannot say" do
      world = at_work() |> heard(asks(7))
      fault = {:error, {:store_unavailable, :timeout}}
      world = %{world | sessions: %{@thread => fault}}
      world = heard(world, [status(@thread, "idle"), status(@thread, "active")])
      assert endings(world) == []
      assert List.last(for {:session, _} = asked <- world.done, do: asked) == {:session, @thread}
    end

    test "that is no longer the owner's to answer lets its cards go" do
      world = at_work() |> heard(asks(7))
      world = %{world | sessions: %{@thread => {:error, :archived}}}
      world = heard(world, [status(@thread, "idle"), status(@thread, "active")])
      gone = %{outcome: :unanswered, by: nil, reason: :archived, given: nil}
      assert endings(world) == [{"card-1", gone}]
      assert threads(calls(world, "thread/unsubscribe")) == [@thread]
    end

    test "is known from the server's list, which can have pages, and from what it is" do
      first = page(["a-thread"], "next")
      list = fn params -> if params["cursor"] == "next", do: page([@thread]), else: first end
      replies = %{{"thread/loaded/list", nil} => list}
      world = world(replies: replies) |> opened()
      assert threads(calls(world, "thread/read")) |> Enum.sort() == ["a-thread", @thread]
      assert calls(world, "thread/loaded/list") == [%{}, %{"cursor" => "next"}]
    end

    test "is followed again at the next look where the server refused" do
      refused = %{"error" => %{"code" => -32_600, "message" => "no rollout found"}}
      world = at_work(replies: %{{"thread/resume", @thread} => refused})
      assert length(calls(world, "thread/resume")) == 1
      assert logs(world) == [:not_followed]
      world = look(world)
      assert length(calls(world, "thread/resume")) == 2
      assert logs(world) == [:not_followed]
      # A question of it can be answered all the same.
      assert threads(calls(world, "thread/items/list")) != []
    end

    test "eight helpers down is the session's, and one further is nobody's" do
      chain = fn depth ->
        for n <- 1..depth do
          up = if n == 1, do: @thread, else: "helper-#{n - 1}"
          {{"thread/read", "helper-#{n}"}, helper("helper-#{n}", up)}
        end
      end

      for {depth, held} <- [{8, 1}, {9, 0}] do
        world = world(replies: Map.new(chain.(depth))) |> opened()
        last = "helper-#{depth}"
        world = heard(world, [status(last, "active"), asks(7, %{"threadId" => last})])
        assert {depth, length(holds(world))} == {depth, held}
      end
    end

    defp helper(id, parent) do
      more = %{"parentThreadId" => parent, "agentNickname" => "Quince"}
      %{"result" => %{"thread" => thread(id, more)}}
    end

    # The server unloads the session at rest and keeps the helper that waits.
    test "that waits outlives the session that started it" do
      replies = %{{"thread/read", @helper} => helper(@helper, @thread)}
      world = [replies: replies] |> world() |> opened()
      asked = asks(7, %{"threadId" => @helper})
      world = heard(world, [started(@thread), status(@helper, "active"), asked])
      assert [_one] = holds(world)
      world = world |> heard(status(@thread, "notLoaded")) |> look()
      assert endings(world) == []
      world = heard(world, [status(@helper, "idle"), turn_over("completed", @helper)])
      assert [{"card-1", %{reason: :call_over}}] = endings(world)
    end

    # A connection that starts while the helper waits has never heard of its session.
    test "that waits has its card where its session was unloaded before" do
      gone = %{
        "result" => %{"thread" => thread(@thread, %{"status" => %{"type" => "notLoaded"}})}
      }

      replies = %{
        {"thread/loaded/list", nil} => page([@helper]),
        {"thread/read", @helper} => helper(@helper, @thread),
        {"thread/read", @thread} => gone
      }

      asked = asks(7, %{"threadId" => @helper, "turnId" => "turn-5"})
      world = [replies: replies] |> world() |> opened()
      world = heard(world, [status(@helper, "active"), asked])
      assert [{{:request, @helper, 7}, %{native_turn: "turn-1"}}] = holds(world)
      assert threads(calls(world, "thread/items/list")) == [@thread]
      # Nothing of it is read again, and it is not loaded for that.
      world = world |> look() |> look()
      assert threads(calls(world, "thread/items/list")) == [@thread]
      assert threads(calls(world, "thread/resume")) == [@helper]
    end
  end

  describe "the holder" do
    test "that is gone is handed again what still waits" do
      world = at_work() |> heard([asks(7), asks(8, %{"itemId" => "c2"}), asks(9)])
      world = world |> answered("card-2", :allow_once) |> heard(resolved(9))
      world = act(world, CodexServerState.holder_gone(world.state))
      assert length(holds(world)) == 3
      world = look(world)
      assert [{{:request, @thread, 7}, _}] = Enum.drop(holds(world), 3)
      # An answer that was given stays one, with no card left to say it.
      assert [%{"id" => 8}] = results(world)
    end

    test "that is gone is why a request which is over by the next look has no card" do
      world = at_work() |> heard(asks(7))
      world = act(world, CodexServerState.holder_gone(world.state)) |> heard(resolved(7))
      assert %{state: :ended, outcome: :no_card, reason: why} = List.last(points(world))
      assert why == :holder_unavailable
    end
  end

  describe "the connection" do
    test "begins with what this program is and what it does not want to hear" do
      world = opened(world())
      assert [params] = calls(world, "initialize")
      assert params["clientInfo"]["name"] == "fermix"
      assert params["capabilities"]["experimentalApi"] == true
      unheard = params["capabilities"]["optOutNotificationMethods"]
      assert "item/agentMessage/delta" in unheard
      assert "item/commandExecution/outputDelta" in unheard
      sent = for {:send, sent} <- world.done, do: sent["method"]
      assert Enum.take(sent, 3) == ["initialize", "initialized", "thread/loaded/list"]
      assert :ready in world.done
    end

    test "is asked nothing before the server took it" do
      world = world(replies: %{{"initialize", nil} => fn _params -> :none end}) |> opened()
      world = heard(world, [started(@thread), status(@thread, "active")])
      assert for({:send, sent} <- world.done, do: sent["method"]) == ["initialize"]
    end

    test "is let go of where the server refuses it, or misses a reply" do
      refused = %{"error" => %{"code" => -32_600, "message" => "too old"}}
      world = world(replies: %{{"initialize", nil} => refused}) |> opened()
      assert List.last(world.done) == {:drop, :refused}

      world = world(replies: %{{"thread/resume", @thread} => fn _params -> :none end})
      world = world |> opened() |> heard([started(@thread), status(@thread, "active")])
      [id] = for {:send, %{"method" => "thread/resume", "id" => id}} <- world.done, do: id
      assert {:timer, {:reply, id}, 10_000} in world.done
      assert List.last(timer(world, {:reply, id}).done) == {:drop, :no_reply}
      # A reply that came is none that is missed.
      [read] = for {:send, %{"method" => "initialize", "id" => id}} <- world.done, do: id
      assert timer(world, {:reply, read}).done == world.done
    end

    test "that is lost leaves its cards unanswered, and the next one finds what waits" do
      silent = fn _params -> :none end
      back = page([question("q1", "turn-2"), said("said-1", "turn-2", "Build a shelf")])
      replies = %{{"thread/items/list", @thread} => back, {"turn/steer", @thread} => silent}
      world = at_work(replies: replies) |> heard([asks(7), asks(8)])
      assert [{{:question, _, _}, _}, _, _] = holds(world)
      world = world |> answered("card-1", :submit, %{"1" => "Oak"}) |> heard(resolved(8))
      lost = CodexServerState.closed(world.state, :connection_lost, world.now)
      world = act(world, lost)
      gone = &%{outcome: :unanswered, by: nil, reason: :connection_lost, given: &1}

      assert endings(world) == [
               {"card-1", gone.(:submit)},
               {"card-2", gone.(nil)},
               {"card-3", @by_terminal}
             ]

      # The request still waits. Whether the answer to the question arrived is in the items.
      again = [started(@thread), status(@thread, "active"), asks(7)]
      assert [_request, _question] = world |> opened() |> heard(again) |> holds() |> Enum.drop(3)

      items = [said("said-2", "turn-2", reply_to("q1", 0, "Oak")) | back["result"]["data"]]
      world = put_in(world.replies[{"thread/items/list", @thread}], page(items))
      world = world |> opened() |> heard(again)
      assert [{{:request, @thread, 7}, _}] = Enum.drop(holds(world), 3)
      assert length(calls(world, "turn/steer")) == 1
    end

    test "says nothing that stops this program, whatever it says" do
      later = fn _params -> :none end
      replies = %{{"thread/items/list", @thread} => later, {"thread/read", @thread} => later}
      world = at_work(replies: replies)
      [id] = for {:send, %{"method" => "thread/items/list", "id" => id}} <- world.done, do: id
      # The thread is unloaded and seen again before the page that was asked for comes.
      world = heard(world, [status(@thread, "notLoaded"), status(@thread, "active")])
      assert holds(heard(world, Map.put(page([question("q1", "turn-2")]), "id", id))) == []

      # A request that names no turn stands under the newest one of its session.
      assert [{_key, %{native_turn: "turn-1"}}] =
               at_work() |> heard(asks(7, %{"turnId" => 7})) |> holds()

      odd = for n <- 1..100, do: %{"id" => n, "method" => "odd/#{n}", "params" => %{}}
      assert length(logs(heard(at_work(), odd))) == 32
    end
  end
end
